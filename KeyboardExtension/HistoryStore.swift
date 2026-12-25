import Foundation

final class HistoryStore {
    static let group = "group.local.clipboardhistory.app"
    static let transferType = "com.clipboardhistory.history-transfer"
    static let shared: HistoryStore = {
        let shared = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: HistoryStore.group)?.appendingPathComponent("history.json")
        let local = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ClipHistory", isDirectory: true).appendingPathComponent("history.json")
        return HistoryStore(defaults: .standard, fileURL: shared ?? local, sharedContainer: shared != nil)
    }()
    private let defaults: UserDefaults
    private let storageKey = "clipboard-history-v1"
    private let deletionsKey = "clipboard-deletions-v1"
    private let fileURL: URL?
    let usesSharedContainer: Bool
    private var state = HistoryState()
    private(set) var lastError: String?
    var items: [HistoryItem] { state.items }
    var deletionRecords: [String: Date] { state.deletions }

    /// The injectable directory and defaults suite also let CI exercise the actual store.
    init(defaults: UserDefaults, fileURL: URL?, sharedContainer: Bool = false) {
        self.defaults = defaults
        self.fileURL = fileURL
        self.usesSharedContainer = sharedContainer
        reload()
    }

    private enum StorageError: Error { case unavailable, invalidData, coordinationFailed }

    private func legacyState() throws -> HistoryState {
        let deletions = defaults.dictionary(forKey: deletionsKey) as? [String: Date] ?? [:]
        guard let data = defaults.data(forKey: storageKey) else {
            if defaults.object(forKey: storageKey) != nil { throw StorageError.invalidData }
            return HistoryState(items: [], deletions: deletions)
        }
        guard let rows = try? JSONDecoder().decode([HistoryItem].self, from: data) else { throw StorageError.invalidData }
        return HistoryState(items: rows, deletions: deletions)
    }

    private func load(from url: URL) throws -> HistoryState {
        if !FileManager.default.fileExists(atPath: url.path) { return try legacyState() }
        let data = try Data(contentsOf: url)
        var current: HistoryState
        if let decoded = try? JSONDecoder().decode(HistoryState.self, from: data) {
            current = decoded
        } else if let rows = try? JSONDecoder().decode([HistoryItem].self, from: data) {
            // Upgrade older shared-container history files without erasing the old format.
            current = HistoryState(items: rows, deletions: [:])
        } else {
            throw StorageError.invalidData
        }
        // A signing profile upgrade can expose an existing shared file and an old local
        // history. Merge the legacy state until the upgraded file is written successfully.
        if usesSharedContainer, defaults.data(forKey: storageKey) != nil {
            let legacy = try legacyState()
            current.merge(legacy.items, deleted: legacy.deletions)
        }
        return current
    }

    @discardableResult
    func reload() -> Bool {
        do {
            guard let url = fileURL else { throw StorageError.unavailable }
            if usesSharedContainer && FileManager.default.fileExists(atPath: url.path) {
                var result: Result<HistoryState, Error>?
                var error: NSError?
                NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { actual in
                    result = Result { try load(from: actual) }
                }
                guard let result = result, error == nil else { throw StorageError.coordinationFailed }
                state = try result.get()
            } else { state = try load(from: url) }
            lastError = nil
            return true
        } catch {
            // Do not replace the last known good state with [] on a temporary read failure.
            lastError = "History could not be read safely."
            return false
        }
    }

    private func write(_ next: HistoryState, to url: URL) throws {
        let data = try JSONEncoder().encode(next)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    @discardableResult
    private func mutate(_ change: (inout HistoryState) -> Void) -> Bool {
        do {
            guard let url = fileURL else { throw StorageError.unavailable }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var next: HistoryState?
            if usesSharedContainer {
                var result: Result<HistoryState, Error>?
                var error: NSError?
                NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { actual in
                    result = Result {
                        var fresh = try load(from: actual)
                        change(&fresh)
                        try write(fresh, to: actual)
                        return fresh
                    }
                }
                guard let result = result, error == nil else { throw StorageError.coordinationFailed }
                next = try result.get()
            } else {
                var fresh = try load(from: url)
                change(&fresh)
                try write(fresh, to: url)
                next = fresh
            }
            guard let next = next else { throw StorageError.unavailable }
            state = next
            // Only remove the legacy storage after the new atomic file exists.
            defaults.removeObject(forKey: storageKey)
            defaults.removeObject(forKey: deletionsKey)
            lastError = nil
            return true
        } catch {
            lastError = "History could not be saved safely."
            return false
        }
    }

    @discardableResult
    func capture(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return mutate { $0.capture(text) }
    }

    @discardableResult
    func remove(ids: Set<UUID>) -> Bool {
        mutate { $0.remove(ids: ids) }
    }

    @discardableResult
    func importHistory(_ incoming: [HistoryItem], deleted: [String: Date] = [:]) -> Bool {
        mutate { $0.merge(incoming, deleted: deleted) }
    }
}
