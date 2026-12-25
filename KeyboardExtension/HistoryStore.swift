import Foundation

struct HistoryItem: Codable, Equatable {
    let id: UUID
    let text: String
    let capturedAt: Date
}

final class HistoryStore {
    static let shared = HistoryStore()

    private let defaults: UserDefaults
    private let storageKey = "clipboard-history-v1"
    private let maximumItems = 100

    private(set) var items: [HistoryItem] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        reload()
    }

    func reload() {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([HistoryItem].self, from: data) else {
            items = []
            return
        }

        items = Array(decoded.prefix(maximumItems))
    }

    @discardableResult
    func capture(_ rawText: String) -> Bool {
        guard !rawText.isEmpty else { return false }

        if items.first?.text == rawText {
            return false
        }

        items.removeAll { $0.text == rawText }
        items.insert(
            HistoryItem(id: UUID(), text: rawText, capturedAt: Date()),
            at: 0
        )
        items = Array(items.prefix(maximumItems))
        persist()
        return true
    }

    func remove(at index: Int) {
        guard items.indices.contains(index) else { return }
        items.remove(at: index)
        persist()
    }

    func clear() {
        items = []
        defaults.removeObject(forKey: storageKey)
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: storageKey)
    }
}

