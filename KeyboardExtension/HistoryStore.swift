import Foundation
import CryptoKit
import SQLite3
import Darwin

/// Indexed, durable history. Only one page is retained by the keyboard; older
/// clips remain on disk until an explicit delete. All public Async methods do
/// SQLite work on a serial worker queue and deliver completion on main.
final class HistoryStore {
    static let group = "group.local.clipboardhistory.app"
    static let transferType = "com.clipboardhistory.history-transfer"
    static let maxClipBytes = 1_048_576
    static let maxPageBytes = 2_097_152
    static let maxPageRows = 100
    static let maxTransferBytes = 8_388_608
    private static let previewBytes = 2_048

    static let shared: HistoryStore = {
        let shared = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: HistoryStore.group)?.appendingPathComponent("history.json")
        let local = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ClipHistory", isDirectory: true).appendingPathComponent("history.json")
        return HistoryStore(defaults: .standard, fileURL: shared ?? local, sharedContainer: shared != nil, deferOpen: true)
    }()
    private let defaults: UserDefaults
    private let legacyURL: URL?
    let databaseURL: URL?
    let usesSharedContainer: Bool
    private let worker = DispatchQueue(label: "cliphistory.sqlite", qos: .userInitiated)
    private var connection: OpaquePointer?
    private var connectionLock: Int32 = -1
    private var dataVersion: Int64?
    private var anchor: Anchor?
    private var olderAnchors: [Anchor?] = []
    private var nextAnchor: Anchor?

    private struct Anchor { let time: Double; let id: String }
    private struct Snapshot {
        var rows: [HistoryItem] = []
        var older = false
        var newer = false
        var error: String?
        var recovery: String?
        var recoverable = false
    }
    private var snapshot = Snapshot()
    private let snapshotLock = NSLock()

    private func readSnapshot<T>(_ field: (Snapshot) -> T) -> T {
        snapshotLock.lock(); defer { snapshotLock.unlock() }
        return field(snapshot)
    }
    private func updateSnapshot(_ change: (inout Snapshot) -> Void) {
        snapshotLock.lock(); defer { snapshotLock.unlock() }
        change(&snapshot)
    }

    var items: [HistoryItem] { readSnapshot { $0.rows } }
    var hasOlder: Bool { readSnapshot { $0.older } }
    var hasNewer: Bool { readSnapshot { $0.newer } }
    var lastError: String? { readSnapshot { $0.error } }
    var recoveryNotice: String? { readSnapshot { $0.recovery } }
    var canRecover: Bool { readSnapshot { $0.recoverable } }

    /// The shared production instance is entirely lazy. Eager mode is useful
    /// only for deterministic non-UI clients/tests that need immediate results.
    init(defaults: UserDefaults, fileURL: URL?, sharedContainer: Bool = false, deferOpen: Bool = false) {
        self.defaults = defaults
        self.legacyURL = fileURL
        self.databaseURL = fileURL?.deletingPathExtension().appendingPathExtension("sqlite3")
        self.usesSharedContainer = sharedContainer
        if !deferOpen { _ = reload() }
    }
    deinit { closeConnection() }

    private func lockDatabase(exclusive: Bool) throws -> Int32 {
        guard let url = databaseURL else { throw StoreError.unavailable }
        let path = url.path + ".lock"
        // BSD open acquires the advisory file lock atomically. Closing the
        // descriptor releases it; unlike POSIX record locks it is per-open.
        let flags = O_CREAT | O_RDWR | O_NONBLOCK | (exclusive ? O_EXLOCK : O_SHLOCK)
        let fd = Darwin.open(path, flags, mode_t(0o600))
        guard fd >= 0 else { throw StoreError.unavailable }
        return fd
    }
    private func unlockDatabase(_ fd: Int32) {
        if fd >= 0 { _ = Darwin.close(fd) }
    }
    private func closeConnection() {
        if let connection = connection { sqlite3_close_v2(connection) }
        connection = nil
        unlockDatabase(connectionLock)
        connectionLock = -1
        dataVersion = nil
    }
    private var recoveryMarker: URL? {
        databaseURL?.deletingLastPathComponent().appendingPathComponent("history-recovery-v1")
    }

    private enum StoreError: Error {
        case unavailable, sqlite(Int32), invalidLegacy, legacyTooLarge, invalidInput, oversized, previewOnly
    }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let storageKey = "clipboard-history-v1"
    private let deletionsKey = "clipboard-deletions-v1"

    private func db() throws -> OpaquePointer {
        if let connection = connection { return connection }
        guard let url = databaseURL else { throw StoreError.unavailable }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        // Keep private history available after the first device unlock. WAL and
        // SHM sidecars inherit protection from this directory.
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                              ofItemAtPath: url.deletingLastPathComponent().path)
        #endif
        let lock = try lockDatabase(exclusive: false)
        var pointer: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let pointer = pointer else {
            if let pointer = pointer { sqlite3_close_v2(pointer) }
            unlockDatabase(lock)
            throw StoreError.sqlite(result)
        }
        connection = pointer
        connectionLock = lock
        sqlite3_busy_timeout(pointer, 1500)
        do {
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA synchronous=FULL")
            try execute("PRAGMA cache_size=-512")
            try execute("PRAGMA temp_store=FILE")
            try execute("PRAGMA wal_autocheckpoint=200")
            try execute("PRAGMA secure_delete=ON")
            try execute("CREATE TABLE IF NOT EXISTS clips (id TEXT PRIMARY KEY, body BLOB NOT NULL, captured REAL NOT NULL, digest TEXT NOT NULL)")
            try execute("CREATE INDEX IF NOT EXISTS clips_order ON clips(captured DESC, id ASC)")
            try execute("CREATE INDEX IF NOT EXISTS clips_digest ON clips(digest)")
            try execute("CREATE TABLE IF NOT EXISTS tombstones (digest TEXT PRIMARY KEY, deleted REAL NOT NULL)")
            try execute("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            try migrate()
            if let recovery = try meta("recovery") {
                updateSnapshot {
                    $0.recovery = recovery == "sqlite-recovered"
                        ? "The damaged database was preserved in a recovery folder. New history is ready."
                        : "An unreadable older history file was preserved separately. New clips can still be saved."
                }
            }
            return pointer
        } catch {
            closeConnection()
            throw error
        }
    }

    private func execute(_ sql: String) throws {
        guard let connection = connection else { throw StoreError.unavailable }
        let result = sqlite3_exec(connection, sql, nil, nil, nil)
        guard result == SQLITE_OK else { throw StoreError.sqlite(result) }
    }
    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        guard let connection = connection else { throw StoreError.unavailable }
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(connection, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement = statement else { throw StoreError.sqlite(result) }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }
    private func bind(_ value: String, _ at: Int32, _ statement: OpaquePointer) throws {
        guard sqlite3_bind_text(statement, at, value, -1, Self.transient) == SQLITE_OK else { throw StoreError.invalidInput }
    }
    private func bind(_ value: Data, _ at: Int32, _ statement: OpaquePointer) throws {
        guard value.count <= Int(Int32.max) else { throw StoreError.oversized }
        let result = value.withUnsafeBytes { buffer in
            sqlite3_bind_blob(statement, at, buffer.baseAddress, Int32(buffer.count), Self.transient)
        }
        guard result == SQLITE_OK else { throw StoreError.sqlite(result) }
    }
    private func bind(_ value: Double, _ at: Int32, _ statement: OpaquePointer) throws {
        guard value.isFinite, sqlite3_bind_double(statement, at, value) == SQLITE_OK else { throw StoreError.invalidInput }
    }
    private func bind(_ value: Int, _ at: Int32, _ statement: OpaquePointer) throws {
        guard sqlite3_bind_int64(statement, at, Int64(value)) == SQLITE_OK else { throw StoreError.invalidInput }
    }
    private func string(_ statement: OpaquePointer, _ col: Int32) throws -> String {
        guard let value = sqlite3_column_text(statement, col) else { throw StoreError.invalidInput }
        return String(cString: value)
    }
    private func blob(_ statement: OpaquePointer, _ col: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(statement, col))
        guard count > 0, let value = sqlite3_column_blob(statement, col) else { return Data() }
        return Data(bytes: value, count: count)
    }
    private func stepDone(_ statement: OpaquePointer) throws {
        let status = sqlite3_step(statement)
        guard status == SQLITE_DONE else { throw StoreError.sqlite(status) }
    }
    private func stepRow(_ statement: OpaquePointer) throws -> Bool {
        let status = sqlite3_step(statement)
        if status == SQLITE_ROW { return true }
        if status == SQLITE_DONE { return false }
        throw StoreError.sqlite(status)
    }
    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do { try body(); try execute("COMMIT") }
        catch { try? execute("ROLLBACK"); throw error }
    }
    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private func meta(_ key: String) throws -> String? {
        try statement("SELECT value FROM meta WHERE key=?") { s in
            try bind(key, 1, s); return try stepRow(s) ? string(s, 0) : nil
        }
    }
    private func setMeta(_ key: String, _ value: String) throws {
        try statement("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)") { s in
            try bind(key, 1, s); try bind(value, 2, s); try stepDone(s)
        }
    }

    private func quarantine(_ data: Data, name: String) throws {
        guard let root = databaseURL?.deletingLastPathComponent() else { throw StoreError.unavailable }
        let folder = root.appendingPathComponent("History-Recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(name + "-" + UUID().uuidString + ".json")
        #if os(iOS)
        try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: target, options: .atomic)
        #endif
    }
    private func quarantineFile(_ source: URL) throws {
        guard let root = databaseURL?.deletingLastPathComponent() else { throw StoreError.unavailable }
        let folder = root.appendingPathComponent("History-Recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Copy, never remove the only damaged source; migration marker prevents
        // repeated reads. Preserve exact bytes even if no rows can be decoded.
        try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent("legacy-" + UUID().uuidString + ".json"))
    }

    private func migrate() throws {
        if let marker = recoveryMarker, FileManager.default.fileExists(atPath: marker.path) {
            // Explicit recovery already preserved the previous database. Never
            // replay old legacy/deletion files that were retired before damage.
            try transaction {
                if try meta("file-migrated") == nil { try setMeta("file-migrated", "recovered-skip") }
                let owner = Bundle.main.bundleIdentifier ?? "tests"
                let key = "defaults-migrated:" + owner
                if try meta(key) == nil { try setMeta(key, "recovered-skip") }
                try setMeta("recovery", "sqlite-recovered")
            }
            return
        }
        // Each source is atomically converted once. The old source survives any
        // failed transaction, including force quit, disk full or decode failure.
        if try meta("file-migrated") == nil {
            do {
                try transaction {
                    // Another process may have migrated while we waited for lock.
                    guard try meta("file-migrated") == nil else { return }
                    if let source = legacyURL, FileManager.default.fileExists(atPath: source.path) {
                        let reader = try LegacyHistoryReader(source)
                        try reader.read(items: { item in try self.merge(item, recopy: false) },
                                        deletions: { digest, date in try self.mergeTombstone(digest, date: date.timeIntervalSince1970) })
                    }
                    try setMeta("file-migrated", "1")
                }
            } catch StoreError.invalidLegacy {
                try transaction {
                    guard try meta("file-migrated") == nil else { return }
                    if let source = legacyURL, FileManager.default.fileExists(atPath: source.path) { try quarantineFile(source) }
                    try setMeta("recovery", "legacy-file")
                    try setMeta("file-migrated", "corrupt-preserved")
                }
            }
            // Retire successfully imported plaintext only after a committed
            // database transaction. Never delete an unreadable source.
            if try meta("file-migrated") == "1", let source = legacyURL {
                try? FileManager.default.removeItem(at: source)
            }
        }
        // Scope preferences marker to this process's app/extension container:
        // shared-container users may have a distinct old defaults history here.
        let owner = Bundle.main.bundleIdentifier ?? "tests"
        let key = "defaults-migrated:" + owner
        if try meta(key) == nil {
            let old = defaults.data(forKey: storageKey)
            do {
                try transaction {
                    guard try meta(key) == nil else { return }
                    if let old = old {
                        // Old UserDefaults arrays cannot be streamed without first
                        // loading the Data. Never risk an unbounded migration.
                        guard old.count <= 8_388_608 else { throw StoreError.legacyTooLarge }
                        guard let rows = try? JSONDecoder().decode([HistoryItem].self, from: old) else { throw StoreError.invalidLegacy }
                        for item in rows { try merge(item, recopy: false) }
                    } else if defaults.object(forKey: storageKey) != nil {
                        throw StoreError.invalidLegacy
                    }
                    let removed = defaults.dictionary(forKey: deletionsKey) as? [String: Date] ?? [:]
                    for (digest, date) in removed { try mergeTombstone(digest, date: date.timeIntervalSince1970) }
                    try setMeta(key, "1")
                }
            } catch StoreError.invalidLegacy {
                try transaction {
                    guard try meta(key) == nil else { return }
                    if let old = old { try quarantine(old, name: "preferences") }
                    try setMeta("recovery", "legacy-preferences")
                    try setMeta(key, "corrupt-preserved")
                }
            }
            if try meta(key) == "1" {
                defaults.removeObject(forKey: storageKey)
                defaults.removeObject(forKey: deletionsKey)
            }
        }
    }

    private func mergeTombstone(_ digest: String, date: Double) throws {
        guard digest.count == 64, digest.allSatisfy({ "0123456789abcdef".contains($0) }), date.isFinite else { throw StoreError.invalidInput }
        try statement("INSERT INTO tombstones(digest,deleted) VALUES(?,?) ON CONFLICT(digest) DO UPDATE SET deleted=max(deleted,excluded.deleted)") { s in
            try bind(digest, 1, s); try bind(date, 2, s); try stepDone(s)
        }
        try statement("DELETE FROM clips WHERE digest=? AND captured <= (SELECT deleted FROM tombstones WHERE digest=?)") { s in
            try bind(digest, 1, s); try bind(digest, 2, s); try stepDone(s)
        }
    }
    private func merge(_ item: HistoryItem, recopy: Bool) throws {
        if LocalClipPairing.decode(item.text) != nil { return }
        #if os(iOS)
        if SarvamKeyStore.matchesSavedKey(item.text) { return }
        #endif
        guard !item.isPreviewOnly else { throw StoreError.previewOnly }
        let body = Data(item.text.utf8)
        guard !body.isEmpty else { return }
        let digest = Self.digest(body)
        let time = item.capturedAt.timeIntervalSince1970
        guard time.isFinite else { throw StoreError.invalidInput }
        if recopy {
            try statement("DELETE FROM tombstones WHERE digest=?") { s in try bind(digest, 1, s); try stepDone(s) }
        } else {
            let deleted: Double? = try statement("SELECT deleted FROM tombstones WHERE digest=?") { s in
                try bind(digest, 1, s); return try stepRow(s) ? sqlite3_column_double(s, 0) : nil
            }
            if let deleted = deleted, deleted >= time { return }
        }
        // The digest index limits lookup; BLOB equality still decides identity.
        let oldID: String? = try statement("SELECT id FROM clips WHERE digest=? AND body=? LIMIT 1") { s in
            try bind(digest, 1, s); try bind(body, 2, s); return try stepRow(s) ? string(s, 0) : nil
        }
        if let oldID = oldID {
            try statement("UPDATE clips SET captured=max(captured,?) WHERE id=?") { s in
                try bind(time, 1, s); try bind(oldID, 2, s); try stepDone(s)
            }
        } else {
            var id = item.id.uuidString
            let collision: Bool = try statement("SELECT 1 FROM clips WHERE id=?") { s in
                try bind(id, 1, s); return try stepRow(s)
            }
            if collision { id = UUID().uuidString }
            try statement("INSERT INTO clips(id,body,captured,digest) VALUES(?,?,?,?)") { s in
                try bind(id, 1, s); try bind(body, 2, s); try bind(time, 3, s); try bind(digest, 4, s); try stepDone(s)
            }
        }
    }

    private func refresh(force: Bool) throws {
        _ = try db()
        let version: Int64 = try statement("PRAGMA data_version") { s in
            guard try stepRow(s) else { throw StoreError.unavailable }
            return sqlite3_column_int64(s, 0)
        }
        guard force || version != dataVersion else { return }
        var rows: [HistoryItem] = []
        var bytes = 0
        var hasOlder = false
        var lastAnchor: Anchor?
        let base = "SELECT id,captured,length(body),CASE WHEN length(body)>? THEN substr(body,1,?) ELSE body END,digest FROM clips"
        let whereSQL = anchor == nil ? "" : " WHERE captured<? OR (captured=? AND id>?)"
        try statement(base + whereSQL + " ORDER BY captured DESC,id ASC LIMIT ?") { s in
            try bind(Self.previewBytes, 1, s); try bind(Self.previewBytes, 2, s)
            if let anchor = anchor {
                try bind(anchor.time, 3, s); try bind(anchor.time, 4, s); try bind(anchor.id, 5, s)
                try bind(Self.maxPageRows + 1, 6, s)
            } else { try bind(Self.maxPageRows + 1, 3, s) }
            while try stepRow(s) {
                let count = Int(sqlite3_column_int64(s, 2))
                let preview = count > Self.previewBytes
                let charge = preview ? Self.previewBytes + 128 : count + 128
                if rows.count >= Self.maxPageRows || bytes + charge > Self.maxPageBytes {
                    hasOlder = true; break
                }
                let rawID = try string(s, 0)
                guard let id = UUID(uuidString: rawID) else { throw StoreError.invalidInput }
                let data = blob(s, 3)
                let text: String
                if preview { 
                    text = String(decoding: data.prefix(Self.previewBytes), as: UTF8.self) +
                        (count > Self.maxClipBytes ? "… [Too large to paste on keyboard]" : "…")
                }
                else {
                    guard data.count == count, let decoded = String(data: data, encoding: .utf8) else { throw StoreError.invalidInput }
                    text = decoded
                }
                let time = sqlite3_column_double(s, 1)
                lastAnchor = Anchor(time: time, id: rawID)
                rows.append(HistoryItem(id: id, text: text, capturedAt: Date(timeIntervalSince1970: time),
                    previewOnly: preview ? true : nil, contentDigest: preview ? try string(s, 4) : nil,
                    contentBytes: preview ? count : nil))
                bytes += charge
            }
        }
        nextAnchor = hasOlder ? lastAnchor : nil
        dataVersion = version
        updateSnapshot { $0.rows = rows; $0.older = hasOlder; $0.newer = !olderAnchors.isEmpty; $0.error = nil }
    }

    private func handle(_ error: Error) {
        var message = "History storage is temporarily unavailable. Previous clips are protected."
        switch error {
        case StoreError.oversized: message = "This clip is larger than 1 MB and was not saved to history. The original clipboard is unchanged."
        case StoreError.legacyTooLarge: message = "Older history is too large to migrate safely. It remains intact; no old data was deleted."
        case StoreError.previewOnly: message = "This large saved clip cannot be pasted safely by the keyboard. The original is preserved."
        case StoreError.sqlite(let result) where (result & 0xFF) == SQLITE_CORRUPT || (result & 0xFF) == SQLITE_NOTADB:
            // Never unlink/replace a corrupt SQLite database or WAL. Existing
            // memory rows remain intact; stop writes until recovery is explicit.
            message = "History database appears damaged. The database and journal were preserved; no reset was performed."
            updateSnapshot { $0.recoverable = true }
            closeConnection()
        default: break
        }
        updateSnapshot { $0.error = message }
    }

    private func perform(_ body: () throws -> Void) -> Bool {
        // Once actual corruption was detected, normal requests cannot reopen or
        // rewrite these files. Only an explicit recovery action may proceed.
        guard !canRecover else { return false }
        do { try body(); return true }
        catch { handle(error); return false }
    }
    @discardableResult
    func reload() -> Bool { worker.sync { perform { try refresh(force: false) } } }
    @discardableResult
    func capture(_ text: String) -> Bool { worker.sync { captureWork(text) } }
    @discardableResult
    func remove(ids: Set<UUID>) -> Bool { worker.sync { removeWork(ids) } }
    @discardableResult
    func importHistory(_ incoming: [HistoryItem], deleted: [String: Date] = [:]) -> Bool {
        worker.sync { importWork(incoming, deleted) }
    }
    private func captureWork(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if LocalClipPairing.decode(text) != nil { return true }
        #if os(iOS)
        if SarvamKeyStore.matchesSavedKey(text) { return true }
        #endif
        return perform {
            guard text.utf8.count <= Self.maxClipBytes else { throw StoreError.oversized }
            _ = try db()
            try transaction { try merge(HistoryItem(id: UUID(), text: text, capturedAt: Date()), recopy: true) }
            try refresh(force: true)
        }
    }
    /// Remove only exact credential bytes from all pages. No secret tombstone.
    @discardableResult func scrubExactSecret(_ text: String) -> Bool { worker.sync { scrubExactSecretWork(text) } }
    func scrubExactSecretAsync(_ text: String, completion: @escaping (Bool) -> Void) {
        asynchronous({ self.scrubExactSecretWork(text) }, completion)
    }
    private func scrubExactSecretWork(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 512 else { return false }
        return perform {
            _ = try db()
            let bytes = Data(text.utf8), digest = Self.digest(bytes)
            try transaction {
                try statement("DELETE FROM clips WHERE digest=? AND body=?") { statement in
                    try bind(digest, 1, statement)
                    try bind(bytes, 2, statement)
                    try stepDone(statement)
                }
                try statement("DELETE FROM tombstones WHERE digest=?") { statement in
                    try bind(digest, 1, statement)
                    try stepDone(statement)
                }
            }
            // secure_delete already enabled; checkpoint old WAL pages best effort.
            try? execute("PRAGMA wal_checkpoint(TRUNCATE)")
            try refresh(force: true)
        }
    }
    private func removeWork(_ ids: Set<UUID>) -> Bool {
        perform {
            _ = try db()
            try transaction {
                for id in ids {
                    let digest: String? = try statement("SELECT digest FROM clips WHERE id=?") { s in
                        try bind(id.uuidString, 1, s); return try stepRow(s) ? string(s, 0) : nil
                    }
                    if let digest = digest {
                        try mergeTombstone(digest, date: Date().timeIntervalSince1970)
                        try statement("DELETE FROM clips WHERE id=?") { s in try bind(id.uuidString, 1, s); try stepDone(s) }
                    }
                }
            }
            try refresh(force: true)
        }
    }
    private func importWork(_ incoming: [HistoryItem], _ deleted: [String: Date]) -> Bool {
        perform {
            guard incoming.count <= 1_000, deleted.count <= 10_000 else { throw StoreError.oversized }
            var size = 0
            for item in incoming {
                let count = item.text.utf8.count
                guard !item.isPreviewOnly, count <= Self.maxClipBytes else { throw StoreError.oversized }
                size += count
                guard size <= Self.maxTransferBytes else { throw StoreError.oversized }
            }
            _ = try db()
            try transaction {
                for (digest, date) in deleted { try mergeTombstone(digest, date: date.timeIntervalSince1970) }
                for item in incoming { try merge(item, recopy: false) }
            }
            try refresh(force: true)
        }
    }
    private func resolveWork(_ displayed: HistoryItem) -> HistoryItem? {
        var found: HistoryItem?
        _ = perform {
            _ = try db()
            found = try statement("SELECT CASE WHEN length(body)<=? THEN body ELSE NULL END,captured,length(body),digest FROM clips WHERE id=?") { s in
                try bind(Self.maxClipBytes, 1, s)
                try bind(displayed.id.uuidString, 2, s)
                guard try stepRow(s) else { return nil }
                let count = Int(sqlite3_column_int64(s, 2))
                guard count <= Self.maxClipBytes else { throw StoreError.previewOnly }
                let data = blob(s, 0)
                guard data.count == count, let text = String(data: data, encoding: .utf8) else { return nil }
                if displayed.isPreviewOnly {
                    guard displayed.contentBytes == count, let digest = displayed.contentDigest,
                          digest == (try string(s, 3)), digest == Self.digest(data) else { return nil }
                } else { guard text.utf8.elementsEqual(displayed.text.utf8) else { return nil } }
                return HistoryItem(id: displayed.id, text: text, capturedAt: Date(timeIntervalSince1970: sqlite3_column_double(s, 1)))
            }
            updateSnapshot { $0.error = nil }
        }
        return found
    }
    func resolve(_ displayed: HistoryItem) -> HistoryItem? { worker.sync { resolveWork(displayed) } }

    private func pageWork(_ direction: Int) -> Bool {
        perform {
            _ = try db()
            let originalAnchor = anchor, originalStack = olderAnchors
            do {
                if direction == 0 { anchor = nil; olderAnchors.removeAll() }
                else if direction > 0 {
                    guard let next = nextAnchor else { return }
                    olderAnchors.append(anchor); anchor = next
                } else {
                    guard let previous = olderAnchors.popLast() else { return }
                    anchor = previous
                }
                try refresh(force: true)
            } catch { anchor = originalAnchor; olderAnchors = originalStack; throw error }
        }
    }
    @discardableResult func showOlder() -> Bool { worker.sync { pageWork(1) } }
    @discardableResult func showNewer() -> Bool { worker.sync { pageWork(-1) } }
    @discardableResult func showNewest() -> Bool { worker.sync { pageWork(0) } }

    /// Verify the original and copied bytes in bounded chunks before allowing
    /// any source removal. The user must explicitly confirm recovery in the UI.
    private func fileDigest(_ url: URL) throws -> (Int, SHA256.Digest) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        var count = 0
        while let chunk = try file.read(upToCount: 65_536), !chunk.isEmpty {
            hash.update(data: chunk)
            count += chunk.count
        }
        return (count, hash.finalize())
    }
    private func recoverWork() -> Bool {
        guard canRecover, let db = databaseURL, let marker = recoveryMarker else { return false }
        closeConnection()
        do {
            let lock = try lockDatabase(exclusive: true)
            do {
                defer { unlockDatabase(lock) }
                let fm = FileManager.default
                let sources = [db, URL(fileURLWithPath: db.path + "-wal"), URL(fileURLWithPath: db.path + "-shm")]
                    .filter { fm.fileExists(atPath: $0.path) }
                guard sources.contains(db) else { throw StoreError.unavailable }
                let recovery = db.deletingLastPathComponent().appendingPathComponent("History-Recovery", isDirectory: true)
                try fm.createDirectory(at: recovery, withIntermediateDirectories: true)
                let identifier = "sqlite-" + UUID().uuidString
                let stage = recovery.appendingPathComponent(identifier + ".staging", isDirectory: true)
                let destination = recovery.appendingPathComponent(identifier, isDirectory: true)
                try fm.createDirectory(at: stage, withIntermediateDirectories: false)
                for source in sources {
                    let copy = stage.appendingPathComponent(source.lastPathComponent)
                    try fm.copyItem(at: source, to: copy)
                    let originalHash = try fileDigest(source), copiedHash = try fileDigest(copy)
                    guard originalHash.0 == copiedHash.0 && originalHash.1 == copiedHash.1 else { throw StoreError.unavailable }
                    let handle = try FileHandle(forWritingTo: copy)
                    do { try handle.synchronize(); try handle.close() }
                    catch { try? handle.close(); throw error }
                }
                // Move a complete verified group atomically on the same volume.
                // Only once promoted and marked may the verified originals be
                // retired. Never discard the quarantine on any later failure.
                try fm.moveItem(at: stage, to: destination)
                #if os(iOS)
                try Data(identifier.utf8).write(to: marker, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                #else
                try Data(identifier.utf8).write(to: marker, options: .atomic)
                #endif
                for source in sources.reversed() { try fm.removeItem(at: source) }
            }
            anchor = nil; olderAnchors = []; nextAnchor = nil
            updateSnapshot { $0 = Snapshot(recovery: "The damaged database was preserved in a recovery folder. New history is ready.") }
            try refresh(force: true)
            return true
        } catch {
            // The source was never overwritten, and a promoted quarantine is
            // retained if a later stage failed. Do not claim fresh history.
            updateSnapshot {
                $0.recoverable = true
                $0.error = "Recovery could not be completed safely. Close other ClipHistory sessions or free storage; the preserved data has not been discarded."
            }
            return false
        }
    }
    func recoverCorruptDatabaseAsync(_ completion: @escaping (Bool) -> Void) {
        asynchronous({ self.recoverWork() }, completion)
    }
    @discardableResult func recoverCorruptDatabase() -> Bool { worker.sync { recoverWork() } }

    private func asynchronous<T>(_ body: @escaping () -> T, _ completion: @escaping (T) -> Void) {
        worker.async {
            let result = body()
            DispatchQueue.main.async { completion(result) }
        }
    }
    func reloadAsync(_ completion: @escaping (Bool) -> Void) {
        asynchronous({ self.perform { try self.refresh(force: false) } }, completion)
    }
    func captureAsync(_ text: String, completion: @escaping (Bool) -> Void) {
        asynchronous({ self.captureWork(text) }, completion)
    }
    func removeAsync(ids: Set<UUID>, completion: @escaping (Bool) -> Void) {
        asynchronous({ self.removeWork(ids) }, completion)
    }
    func importHistoryAsync(_ incoming: [HistoryItem], deleted: [String: Date] = [:], completion: @escaping (Bool) -> Void) {
        asynchronous({ self.importWork(incoming, deleted) }, completion)
    }
    func resolveAsync(_ displayed: HistoryItem, completion: @escaping (HistoryItem?) -> Void) {
        asynchronous({ self.resolveWork(displayed) }, completion)
    }
    func showOlderAsync(_ completion: @escaping (Bool) -> Void) { asynchronous({ self.pageWork(1) }, completion) }
    func showNewerAsync(_ completion: @escaping (Bool) -> Void) { asynchronous({ self.pageWork(-1) }, completion) }
    func showNewestAsync(_ completion: @escaping (Bool) -> Void) { asynchronous({ self.pageWork(0) }, completion) }

    // Streaming migration parser, bounded to one legacy item at a time. It
    // accepts the old array or HistoryState object and delegates each record to
    // the transactional SQLite importer. A malformed document rolls back all.
    private final class LegacyHistoryReader {
        private let file: FileHandle
        private var buffer: [UInt8] = []
        private var index = 0
        init(_ url: URL) throws { file = try FileHandle(forReadingFrom: url) }
        deinit { try? file.close() }

        private func peek() throws -> UInt8? {
            if index == buffer.count {
                buffer = Array(try file.read(upToCount: 65_536) ?? Data())
                index = 0
            }
            return index < buffer.count ? buffer[index] : nil
        }
        private func next() throws -> UInt8? { guard let value = try peek() else { return nil }; index += 1; return value }
        private func ws() throws {
            while let value = try peek(), [9, 10, 13, 32].contains(value) { _ = try next() }
        }
        private func expect(_ value: UInt8) throws {
            try ws(); guard try next() == value else { throw StoreError.invalidLegacy }
        }
        private func value() throws -> Data {
            try ws()
            guard let first = try peek() else { throw StoreError.invalidLegacy }
            var output = Data()
            var depth = 0, quoted = false, escaped = false
            let compound = first == 123 || first == 91
            let stringValue = first == 34
            while let byte = try peek() {
                if !quoted, depth == 0, !output.isEmpty, !compound, !stringValue,
                   [9, 10, 13, 32, 44, 93, 125].contains(byte) { break }
                _ = try next(); output.append(byte)
                guard output.count <= 8_388_608 else { throw StoreError.legacyTooLarge }
                if quoted {
                    if escaped { escaped = false }
                    else if byte == 92 { escaped = true }
                    else if byte == 34 { quoted = false; if !compound { break } }
                } else if byte == 34 { quoted = true }
                else if byte == 123 || byte == 91 { depth += 1 }
                else if byte == 125 || byte == 93 { depth -= 1; if compound && depth == 0 { break } }
            }
            guard !quoted, depth == 0, !output.isEmpty else { throw StoreError.invalidLegacy }
            return output
        }
        private func decode<T: Decodable>(_ type: T.Type) throws -> T {
            let data = try value()
            guard let object = try? JSONDecoder().decode(type, from: data) else { throw StoreError.invalidLegacy }
            return object
        }
        private func array(_ items: (HistoryItem) throws -> Void) throws {
            try expect(91); try ws()
            if try peek() == 93 { _ = try next(); return }
            while true {
                let item = try decode(HistoryItem.self)
                guard !item.isPreviewOnly else { throw StoreError.invalidLegacy }
                try items(item); try ws()
                if try peek() == 93 { _ = try next(); return }
                try expect(44)
            }
        }
        private func dictionary(_ deletions: (String, Date) throws -> Void) throws {
            try expect(123); try ws()
            if try peek() == 125 { _ = try next(); return }
            while true {
                let key = try decode(String.self); try expect(58)
                let date = try decode(Date.self)
                guard key.count == 64, key.allSatisfy({ "0123456789abcdef".contains($0) }) else { throw StoreError.invalidLegacy }
                try deletions(key, date); try ws()
                if try peek() == 125 { _ = try next(); return }
                try expect(44)
            }
        }
        func read(items: (HistoryItem) throws -> Void, deletions: (String, Date) throws -> Void) throws {
            try ws()
            if try peek() == 91 { try array(items) }
            else {
                try expect(123); try ws()
                var foundItems = false
                while true {
                    let key = try decode(String.self); try expect(58)
                    if key == "items" && !foundItems { try array(items); foundItems = true }
                    else if key == "deletions" { try dictionary(deletions) }
                    else { throw StoreError.invalidLegacy }
                    try ws()
                    if try peek() == 125 { _ = try next(); break }
                    try expect(44)
                }
                guard foundItems else { throw StoreError.invalidLegacy }
            }
            try ws(); guard try peek() == nil else { throw StoreError.invalidLegacy }
        }
    }
}
