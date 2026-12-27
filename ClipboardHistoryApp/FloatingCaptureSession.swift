import Foundation

/// The floating batch is intentionally bounded independently of durable keyboard history.
struct FloatingCaptureBatch: Codable, Equatable {
    static let maximumItems = 100
    static let maximumItemBytes = 256 * 1024
    static let maximumTextBytes = 2 * 1024 * 1024
    static let maximumEncodedBytes = 8 * 1024 * 1024
    // Recover older oversized batches only within a separate, hard safety ceiling.
    // Anything beyond it stays untouched until the user explicitly clears it.
    static let recoveryEncodedBytes = 32 * 1024 * 1024
    static let recoveryItems = 5000

    var version: Int = 1
    var items: [HistoryItem] = []
    var transferPrepared = false

    enum Limit: LocalizedError, Equatable {
        case itemTooLarge, tooManyItems, totalTooLarge, encodedTooLarge
        var errorDescription: String? {
            switch self {
            case .itemTooLarge:
                return "Clip exceeds the 256 KB floating capture limit. Copy smaller text."
            case .tooManyItems:
                return "Floating batch is full (100 clips). Send or remove clips before capturing more."
            case .totalTooLarge:
                return "Floating batch reached its 2 MB text limit. Send or remove clips first."
            case .encodedTooLarge:
                return "Floating batch is too large to transfer safely. Remove clips first."
            }
        }
    }

    var limitProblem: Limit? {
        if items.count > Self.maximumItems { return .tooManyItems }
        var total = 0
        for item in items {
            let bytes = item.text.utf8.count
            if bytes > Self.maximumItemBytes { return .itemTooLarge }
            if bytes > Self.maximumTextBytes - total { return .totalTooLarge }
            total += bytes
        }
        return nil
    }

    /// For user-initiated resume/recovery checks; regular capture checks encoded bytes
    /// in the single atomic save rather than encoding twice per copied item.
    var persistedLimitProblem: Limit? {
        if let raw = limitProblem { return raw }
        guard let encoded = try? JSONEncoder().encode(self),
              encoded.count <= Self.maximumEncodedBytes else { return .encodedTooLarge }
        return nil
    }

    /// Exact UTF-8 is the identity for a copy, matching the keyboard semantics.
    /// Construct and validate a candidate without changing the prior committed batch.
    func capturing(_ text: String, at date: Date = Date()) throws -> Self {
        guard !text.isEmpty else { return self }
        guard text.utf8.count <= Self.maximumItemBytes else { throw Limit.itemTooLarge }
        var next = self
        let prior = items.first { $0.text.utf8.elementsEqual(text.utf8) }
        next.items.removeAll { $0.text.utf8.elementsEqual(text.utf8) }
        next.items.insert(HistoryItem(id: prior?.id ?? UUID(), text: text, capturedAt: date), at: 0)
        next.transferPrepared = false
        if let problem = next.limitProblem { throw problem }
        return next
    }

    func removing(_ ids: Set<UUID>) -> Self {
        var next = self
        next.items.removeAll { ids.contains($0.id) }
        // Editing the batch invalidates the prior transfer snapshot.
        if next.items != items { next.transferPrepared = false }
        return next
    }

    /// Retire only the exact snapshot durably imported by the keyboard store.
    /// A recopy reuses its UUID but changes its date and must remain queued.
    func acknowledging(_ snapshot: [HistoryItem]) -> Self {
        // Do not trap on malformed snapshots with duplicate IDs.
        var matched = Set<UUID>()
        for item in snapshot {
            if items.contains(item) { matched.insert(item.id) }
        }
        return removing(matched)
    }

    var isStructurallyValid: Bool {
        guard version == 1, items.count <= Self.recoveryItems else { return false }
        var ids = Set<UUID>()
        for item in items {
            guard !item.text.isEmpty, ids.insert(item.id).inserted,
                  item.capturedAt.timeIntervalSinceReferenceDate.isFinite else { return false }
        }
        return true
    }
}

/// Atomic private file; v2 UserDefaults is read-only legacy input until migration succeeds.
final class FloatingCaptureStore {
    static let sessionKey = "floating-capture-session-v2"
    static let transferKey = "floating-capture-transferred-v2"

    struct Loaded {
        let batch: FloatingCaptureBatch?
        /// Non-nil when a saved batch needs attention. A nil batch means original data was not altered.
        let notice: String?
    }

    enum Failure: LocalizedError {
        case unavailable, invalid, oversized
        var errorDescription: String? {
            switch self {
            case .unavailable: return "Floating capture storage is unavailable."
            case .invalid: return "Saved floating batch could not be read safely."
            case .oversized: return "Saved floating batch exceeds the safe recovery limit."
            }
        }
    }

    private let defaults: UserDefaults
    private let fileURL: URL?
    private let files: FileManager

    convenience init() {
        let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ClipHistory", isDirectory: true)
            .appendingPathComponent("floating-capture.json")
        self.init(defaults: .standard, fileURL: file)
    }

    init(defaults: UserDefaults, fileURL: URL?, files: FileManager = .default) {
        self.defaults = defaults
        self.fileURL = fileURL
        self.files = files
    }

    func load() -> Loaded {
        do {
            guard let url = fileURL else { throw Failure.unavailable }
            if files.fileExists(atPath: url.path) {
                let attrs = try files.attributesOfItem(atPath: url.path)
                guard let size = attrs[.size] as? NSNumber,
                      size.int64Value <= Int64(FloatingCaptureBatch.recoveryEncodedBytes) else { throw Failure.oversized }
                let data = try Data(contentsOf: url)
                guard data.count <= FloatingCaptureBatch.recoveryEncodedBytes,
                      let batch = try? JSONDecoder().decode(FloatingCaptureBatch.self, from: data),
                      batch.isStructurallyValid else { throw Failure.invalid }
                // A valid atomic file is authoritative; finish interrupted legacy cleanup.
                defaults.removeObject(forKey: Self.sessionKey)
                defaults.removeObject(forKey: Self.transferKey)
                let excess = batch.limitProblem != nil || data.count > FloatingCaptureBatch.maximumEncodedBytes
                return Loaded(batch: batch, notice: excess ? "Previous floating batch exceeds capture limits. Remove clips before starting a new capture." : nil)
            }

            // No file yet: migrate the older app encoded array and transfer flag.
            guard let legacy = defaults.data(forKey: Self.sessionKey) else {
                guard defaults.object(forKey: Self.sessionKey) == nil else { throw Failure.invalid }
                return Loaded(batch: FloatingCaptureBatch(), notice: nil)
            }
            guard legacy.count <= FloatingCaptureBatch.recoveryEncodedBytes else { throw Failure.oversized }
            guard let items = try? JSONDecoder().decode([HistoryItem].self, from: legacy) else { throw Failure.invalid }
            let batch = FloatingCaptureBatch(items: items, transferPrepared: defaults.bool(forKey: Self.transferKey))
            guard batch.isStructurallyValid else { throw Failure.invalid }
            do {
                // Never drop an old, recoverable oversized batch during app upgrade.
                try save(batch, allowRecovery: true)
                let excess = batch.limitProblem != nil || legacy.count > FloatingCaptureBatch.maximumEncodedBytes
                return Loaded(batch: batch, notice: excess ? "Previous floating batch exceeds capture limits. Remove clips before starting a new capture." : nil)
            } catch {
                // Data remains in the legacy UserDefaults. Keep the decoded items visible,
                // but any future change must succeed durably before the UI advances.
                return Loaded(batch: batch, notice: "Could not migrate the previous floating batch. Original copies are kept. Try removing or sending clips.")
            }
        } catch {
            return Loaded(batch: nil, notice: error.localizedDescription + " Original data is kept. You can clear the batch explicitly.")
        }
    }

    /// allowRecovery is for migrating or explicitly shrinking an already oversized legacy
    /// batch; regular capture must pass every normal bound.
    func save(_ batch: FloatingCaptureBatch, allowRecovery: Bool = false) throws {
        guard let url = fileURL else { throw Failure.unavailable }
        guard batch.isStructurallyValid else { throw Failure.invalid }
        if !allowRecovery, let problem = batch.limitProblem { throw problem }
        let data = try JSONEncoder().encode(batch)
        let cap = allowRecovery ? FloatingCaptureBatch.recoveryEncodedBytes : FloatingCaptureBatch.maximumEncodedBytes
        guard data.count <= cap else { throw FloatingCaptureBatch.Limit.encodedTooLarge }
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var privateURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? privateURL.setResourceValues(values)
        #else
        try data.write(to: url, options: .atomic)
        #endif
        // Never remove legacy data until the atomic replacement has succeeded.
        defaults.removeObject(forKey: Self.sessionKey)
        defaults.removeObject(forKey: Self.transferKey)
    }
}
