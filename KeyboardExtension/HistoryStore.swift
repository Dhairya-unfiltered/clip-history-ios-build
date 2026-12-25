import Foundation
import CryptoKit

struct HistoryItem: Codable, Equatable, Identifiable {
    let id: UUID
    let text: String
    let capturedAt: Date
}

final class HistoryStore {
    static let shared = HistoryStore()
    static let group = "group.local.clipboardhistory.app"
    static let transferType = "com.clipboardhistory.history-transfer"
    private let defaults = UserDefaults.standard
    private let storageKey = "clipboard-history-v1"
    private let deletionsKey = "clipboard-deletions-v1"
    var deletionRecords: [String: Date] { defaults.dictionary(forKey: deletionsKey) as? [String: Date] ?? [:] }
    private func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    private let sharedURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: HistoryStore.group)?.appendingPathComponent("history.json")
    var usesSharedContainer: Bool { sharedURL != nil }
    private(set) var items: [HistoryItem] = []

    init() {
        reload()
        if sharedURL != nil, defaults.data(forKey: storageKey) != nil {
            mutate { _ in }
        }
    }

    private func decode(_ data: Data?) -> [HistoryItem] {
        guard let data = data, let decoded = try? JSONDecoder().decode([HistoryItem].self, from: data) else { return [] }
        return decoded
    }

    func reload() {
        if let url = sharedURL {
            var error: NSError?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { actual in
                items = decode(try? Data(contentsOf: actual))
            }
        } else {
            items = decode(defaults.data(forKey: storageKey))
        }
    }

    private func mutate(_ change: (inout [HistoryItem]) -> Void) {
        if let url = sharedURL {
            var error: NSError?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { actual in
                var latest = decode(try? Data(contentsOf: actual))
                // Migrate the earlier local history when a shared signing profile becomes available.
                let legacy = decode(defaults.data(forKey: storageKey))
                let texts = Set(latest.map(\.text))
                latest.append(contentsOf: legacy.filter { !texts.contains($0.text) })
                change(&latest)
                if let data = try? JSONEncoder().encode(latest),
                   (try? data.write(to: actual, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil {
                    defaults.removeObject(forKey: storageKey)
                    items = latest
                }
            }
        } else {
            reload()
            change(&items)
            if let data = try? JSONEncoder().encode(items) {
                defaults.set(data, forKey: storageKey)
            }
        }
    }

    @discardableResult
    func capture(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        var added = false
        mutate { list in
            guard list.first?.text != text else { return }
            list.removeAll { $0.text == text }
            list.insert(HistoryItem(id: UUID(), text: text, capturedAt: Date()), at: 0)
            var deletions = deletionRecords
            deletions.removeValue(forKey: digest(text))
            defaults.set(deletions, forKey: deletionsKey)
            added = true
        }
        return added
    }

    func remove(ids: Set<UUID>) {
        mutate { list in
            var deletions = deletionRecords
            let now = Date()
            for item in list where ids.contains(item.id) { deletions[digest(item.text)] = now }
            defaults.set(deletions, forKey: deletionsKey)
            list.removeAll { ids.contains($0.id) }
        }
    }

    // Explicit transfers merge both histories by capture time and propagate deletion
    // timestamps. Only hashes of deleted text are retained, never the deleted content.
    func importHistory(_ incoming: [HistoryItem], deleted: [String: Date] = [:]) {
        mutate { list in
            var deletions = deletionRecords
            for (key, date) in deleted {
                deletions[key] = max(deletions[key] ?? .distantPast, date)
            }
            var newest: [String: HistoryItem] = [:]
            for item in list + incoming where !item.text.isEmpty {
                guard item.capturedAt > (deletions[digest(item.text)] ?? .distantPast) else { continue }
                if let existing = newest[item.text], existing.capturedAt >= item.capturedAt { continue }
                newest[item.text] = item
            }
            list = newest.values.sorted { $0.capturedAt > $1.capturedAt }
            defaults.set(deletions, forKey: deletionsKey)
        }
    }
}
