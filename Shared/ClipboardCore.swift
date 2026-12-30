import Foundation
import CryptoKit

/// Deliberately distinct from Sarvam credentials. A one-time explicit local-pairing
/// copy must never enter the history database or floating capture outbox.
enum LocalClipPairing {
    static let prefix = "cliphistory-sync-v1:"
    // Nonsecret marker in the app’s dedicated connection field. Never carries a credential.
    static let connectionMarker = "ClipHistory connect"
    static let shortcutMarker = "ClipHistory update"
    static func isConnectionContext(_ before: String?, _ after: String?, _ selected: String?) -> Bool {
        return (before ?? "") + (selected ?? "") + (after ?? "") == connectionMarker
    }
    static func encode(_ key: Data) -> String { prefix + key.base64EncodedString() }
    static func decode(_ text: String) -> Data? {
        guard text.utf8.count == prefix.utf8.count + 44,
              text.hasPrefix(prefix),
              let key = Data(base64Encoded: String(text.dropFirst(prefix.count))),
              key.count == 32, encode(key).utf8.elementsEqual(text.utf8) else { return nil }
        return key
    }
}

struct HistoryItem: Codable, Equatable, Identifiable {
    let id: UUID
    let text: String
    let capturedAt: Date
    /// Display-only row preview; resolve against durable storage before inserting full text.
    let previewOnly: Bool?
    let contentDigest: String?
    let contentBytes: Int?
    var isPreviewOnly: Bool { previewOnly == true }

    init(id: UUID, text: String, capturedAt: Date, previewOnly: Bool? = nil,
         contentDigest: String? = nil, contentBytes: Int? = nil) {
        self.id = id; self.text = text; self.capturedAt = capturedAt; self.previewOnly = previewOnly
        self.contentDigest = contentDigest; self.contentBytes = contentBytes
    }

    static func == (lhs: HistoryItem, rhs: HistoryItem) -> Bool {
        lhs.id == rhs.id && lhs.capturedAt == rhs.capturedAt && lhs.isPreviewOnly == rhs.isPreviewOnly && lhs.contentDigest == rhs.contentDigest &&
        lhs.contentBytes == rhs.contentBytes && lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }
}

struct HistoryTransfer: Codable {
    let items: [HistoryItem]
    let emojiAliases: [String: String]
    let origin: String?
    let deletions: [String: Date]?
}

/// The authoritative on-device state. Exact UTF-8 equality avoids changing a copied
/// string merely because it is canonically equivalent to a previously saved string.
struct HistoryState: Codable, Equatable {
    var items: [HistoryItem] = []
    var deletions: [String: Date] = [:]

    private static func key(_ text: String) -> Data { Data(text.utf8) }
    private static func digest(_ text: String) -> String {
        SHA256.hash(data: key(text)).map { String(format: "%02x", $0) }.joined()
    }

    mutating func capture(_ text: String, at date: Date = Date()) {
        guard !text.isEmpty else { return }
        let exact = Self.key(text)
        let existing = items.first { Self.key($0.text) == exact }
        items.removeAll { Self.key($0.text) == exact }
        // Re-copying a saved item moves it, but never changes its identity.
        items.insert(HistoryItem(id: existing?.id ?? UUID(), text: text, capturedAt: date), at: 0)
        deletions.removeValue(forKey: Self.digest(text))
    }

    mutating func remove(ids: Set<UUID>, at date: Date = Date()) {
        for item in items where ids.contains(item.id) {
            deletions[Self.digest(item.text)] = max(deletions[Self.digest(item.text)] ?? .distantPast, date)
        }
        items.removeAll { ids.contains($0.id) }
    }

    mutating func merge(_ incoming: [HistoryItem], deleted: [String: Date] = [:]) {
        for (key, date) in deleted {
            deletions[key] = max(deletions[key] ?? .distantPast, date)
        }
        var exact: [Data: HistoryItem] = [:]
        // Preserve existing local identity even if a newer entry arrives from PiP.
        for item in items + incoming where !item.text.isEmpty {
            let key = Self.key(item.text)
            guard item.capturedAt > (deletions[Self.digest(item.text)] ?? .distantPast) else { continue }
            if let old = exact[key] {
                if old.capturedAt < item.capturedAt {
                    exact[key] = HistoryItem(id: old.id, text: item.text, capturedAt: item.capturedAt)
                }
            } else { exact[key] = item }
        }
        // A malformed/imported batch may contain one UUID associated with multiple strings.
        // Never let that create ambiguous UI identities.
        var used = Set<UUID>()
        items = exact.values.sorted {
            if $0.capturedAt == $1.capturedAt { return $0.id.uuidString < $1.id.uuidString }
            return $0.capturedAt > $1.capturedAt
        }.map { item in
            if used.insert(item.id).inserted { return item }
            let id = UUID()
            used.insert(id)
            return HistoryItem(id: id, text: item.text, capturedAt: item.capturedAt)
        }
    }
}

/// Snapshot used by visible rows. Updating the model cannot change the text that
/// an already-bound cell represents. A deleted or changed ID resolves to nil.
struct HistoryPresentation {
    private(set) var rows: [HistoryItem] = []

    @discardableResult
    mutating func update(_ newRows: [HistoryItem]) -> Bool {
        guard rows != newRows else { return false }
        rows = newRows
        return true
    }

    func row(at index: Int) -> HistoryItem? {
        rows.indices.contains(index) ? rows[index] : nil
    }

    static func resolve(_ displayed: HistoryItem, in current: [HistoryItem]) -> HistoryItem? {
        guard !displayed.isPreviewOnly else { return nil }
        return current.first { !$0.isPreviewOnly && $0.id == displayed.id && $0.text.utf8.elementsEqual(displayed.text.utf8) }
    }
}

enum ClipboardContent {
    case text(String)
    case transfer(HistoryTransfer, plainText: String?)
    case empty
    case unsupported
    case unavailable
    case unstable
}

struct ClipboardRead {
    let count: Int
    let content: ClipboardContent
}

/// UIKit performs platform I/O. Correctness decisions here are tested using the
/// same engine with a deterministic clipboard, without touching personal data.
protocol ClipboardPort: AnyObject {
    var changeCount: Int { get }
    var canPasteText: Bool { get }
    func read() -> ClipboardRead
    // Return the verified change count, or nil when the write cannot be confirmed.
    func writeText(_ text: String) -> Int?
}

enum ClipboardOutcome: Equatable {
    case noChange, copied, pasted, captured, imported
    case empty, unsupported, unavailable, unstable, noSelection, copyFailed
    case storageFailed, copiedNotSaved, pastedNotSaved

    var failureMessage: String? {
        switch self {
        case .empty: return "Clipboard is empty."
        case .unsupported: return "Only text and links can be pasted."
        case .unavailable: return "Clipboard access unavailable. Check iOS paste permission."
        case .unstable: return "Clipboard changed. Try again."
        case .noSelection: return "Select text first."
        case .copyFailed: return "Copy could not be confirmed. Try again."
        case .storageFailed: return "History could not be saved. Previous clips are protected."
        case .copiedNotSaved: return "Copied, but history could not be saved."
        case .pastedNotSaved: return "Pasted, but history could not be saved."
        default: return nil
        }
    }
}

final class ClipboardEngine {
    private let store: HistoryStore
    private let onHandled: (Int) -> Void
    private let onAliases: ([String: String]) -> Void
    private(set) var handledCount: Int?
    private var blockedCount: Int?
    private var pending = Set<Int>()
    private var pendingBytes = 0

    init(store: HistoryStore, handledCount: Int? = nil, onHandled: @escaping (Int) -> Void = { _ in },
         onAliases: @escaping ([String: String]) -> Void = { _ in }) {
        self.store = store
        self.handledCount = handledCount
        self.onHandled = onHandled
        self.onAliases = onAliases
    }

    static func copyEnabled(access: Bool, selection: String?) -> Bool {
        access && !(selection ?? "").isEmpty
    }

    static func pasteEnabled(access: Bool, hasText: Bool) -> Bool {
        access && hasText
    }

    private func handled(_ count: Int) {
        handledCount = count
        blockedCount = nil
        onHandled(count)
    }

    private func save(_ read: ClipboardRead) -> ClipboardOutcome {
        switch read.content {
        case .text(let text):
            guard !text.isEmpty else { handled(read.count); return .empty }
            guard store.capture(text) else { blockedCount = read.count; return .storageFailed }
            handled(read.count)
            return .captured
        case .transfer(let transfer, _):
            if transfer.origin != "keyboard" {
                guard store.importHistory(transfer.items, deleted: transfer.deletions ?? [:]) else {
                    blockedCount = read.count
                    return .storageFailed
                }
                if transfer.origin != "legacy" { onAliases(transfer.emojiAliases) }
            }
            handled(read.count)
            return .imported
        case .empty: handled(read.count); return .empty
        case .unsupported: handled(read.count); return .unsupported
        case .unavailable:
            // Don't repeatedly prompt for the same denied clipboard. Explicit paste
            // still retries it, and a new copy gets a new change count.
            blockedCount = read.count
            return .unavailable
        case .unstable: return .unstable
        }
    }

    func poll(access: Bool, clipboard: ClipboardPort) -> ClipboardOutcome {
        guard access else { return .noChange }
        let current = clipboard.changeCount
        guard current != handledCount, current != blockedCount else { return .noChange }
        return save(clipboard.read())
    }

    func copy(access: Bool, selection: String?, clipboard: ClipboardPort) -> ClipboardOutcome {
        guard access else { return .unavailable }
        guard let text = selection, !text.isEmpty else { return .noSelection }
        guard let count = clipboard.writeText(text) else { return .copyFailed }
        guard store.capture(text) else { blockedCount = count; return .copiedNotSaved }
        handled(count)
        return .copied
    }

    func paste(access: Bool, clipboard: ClipboardPort, insert: (String) -> Void) -> ClipboardOutcome {
        guard access else { return .unavailable }
        // Read exactly once. The same snapshot is inserted and recorded, even if
        // another process changes the clipboard after the read.
        let read = clipboard.read()
        let text: String?
        switch read.content {
        case .text(let value): text = value
        case .transfer(_, let value): text = value
        default: return save(read)
        }
        guard let text = text, !text.isEmpty else {
            let result = save(read)
            return result == .storageFailed ? result : .empty
        }
        insert(text)
        if handledCount != read.count || blockedCount == read.count {
            let result = save(read)
            if result == .storageFailed { return .pastedNotSaved }
        }
        return .pasted
    }
    // UIKit clipboard access and text insertion remain on the caller's (main)
    // thread. The database work runs on the store's serial worker queue.
    func pollAsync(access: Bool, clipboard: ClipboardPort, completion: @escaping (ClipboardOutcome) -> Void) {
        guard access else { completion(.noChange); return }
        let count = clipboard.changeCount
        guard count != handledCount, count != blockedCount, !pending.contains(count) else {
            completion(.noChange); return
        }
        saveAsync(clipboard.read(), clipboard: clipboard, completion: completion)
    }

    func copyAsync(access: Bool, selection: String?, clipboard: ClipboardPort, completion: @escaping (ClipboardOutcome) -> Void) {
        guard access else { completion(.unavailable); return }
        guard let text = selection, !text.isEmpty else { completion(.noSelection); return }
        guard let count = clipboard.writeText(text) else { completion(.copyFailed); return }
        saveAsync(ClipboardRead(count: count, content: .text(text)), clipboard: clipboard) { result in
            completion(result == .captured ? .copied : .copiedNotSaved)
        }
    }

    func pasteAsync(access: Bool, clipboard: ClipboardPort, insert: (String) -> Void,
                    completion: @escaping (ClipboardOutcome) -> Void) {
        guard access else { completion(.unavailable); return }
        let read = clipboard.read()
        let text: String?
        switch read.content {
        case .text(let value): text = value
        case .transfer(_, let value): text = value
        default: saveAsync(read, clipboard: clipboard, completion: completion); return
        }
        guard let text = text, !text.isEmpty else {
            saveAsync(read, clipboard: clipboard) { completion($0 == .storageFailed ? .storageFailed : .empty) }
            return
        }
        // Always insert exactly the explicitly requested clipboard snapshot,
        // even if persistence fails or another process changes the clipboard.
        insert(text)
        if (handledCount != read.count || blockedCount == read.count), !pending.contains(read.count) {
            saveAsync(read, clipboard: clipboard) { completion($0 == .storageFailed ? .pastedNotSaved : .pasted) }
        } else { completion(.pasted) }
    }

    private func saveAsync(_ read: ClipboardRead, clipboard: ClipboardPort,
                           completion: @escaping (ClipboardOutcome) -> Void) {
        let payloadBytes: Int
        switch read.content {
        case .text(let text): payloadBytes = text.utf8.count
        case .transfer(let transfer, _):
            payloadBytes = transfer.items.reduce(into: 0) { total, item in
                total = min(HistoryStore.maxTransferBytes + 1, total + min(item.text.utf8.count, HistoryStore.maxTransferBytes + 1))
            }
        default: completion(save(read)); return // no storage in these cases
        }
        if pending.contains(read.count) { completion(.noChange); return }
        if payloadBytes > HistoryStore.maxTransferBytes {
            // Permanently oversized for this snapshot. Suppress repeated
            // giant reads on the same polling count; explicit paste still works.
            blockedCount = read.count
            completion(.storageFailed)
            return
        }
        guard pending.count < 16 && pendingBytes + payloadBytes <= HistoryStore.maxTransferBytes else {
            // Do not declare a busy or oversized capture saved, nor mark the
            // current count handled. A later poll may retry a still-live copy.
            completion(.storageFailed); return
        }
        switch read.content {
        case .text(let text) where text.isEmpty:
            handled(read.count); completion(.empty); return
        case .transfer(let transfer, _) where transfer.origin == "keyboard":
            handled(read.count); completion(.imported); return
        default: break
        }
        pending.insert(read.count)
        pendingBytes += payloadBytes
        let finished: (Bool, ClipboardOutcome) -> Void = { [weak self] ok, success in
            guard let self = self else { completion(ok ? success : .storageFailed); return }
            self.pending.remove(read.count)
            self.pendingBytes = max(0, self.pendingBytes - payloadBytes)
            // A late completion must not overwrite the checkpoint of a newer copy.
            if clipboard.changeCount == read.count {
                if ok { self.handled(read.count) } else { self.blockedCount = read.count }
            }
            completion(ok ? success : .storageFailed)
        }
        switch read.content {
        case .text(let text):
            store.captureAsync(text) { ok in finished(ok, .captured) }
        case .transfer(let transfer, _):
            store.importHistoryAsync(transfer.items, deleted: transfer.deletions ?? [:]) { [weak self] ok in
                if ok && transfer.origin != "legacy" { self?.onAliases(transfer.emojiAliases) }
                finished(ok, .imported)
            }
        default: finished(false, .storageFailed)
        }
    }
}
