import Foundation

struct EmojiEntry: Codable, Identifiable, Equatable {
    let emoji: String
    let name: String
    let keywords: String
    let version: Double
    var id: String { emoji }
}

final class EmojiAliases {
    static let shared = EmojiAliases()
    private let defaults: UserDefaults
    private let key = "emoji-aliases-v1"
    private(set) var values: [String: String] = [:]
    init() {
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: HistoryStore.group) != nil,
           let group = UserDefaults(suiteName: HistoryStore.group) {
            defaults = group
        } else { defaults = .standard }
        reload()
    }
    func reload() { values = defaults.dictionary(forKey: key) as? [String: String] ?? [:] }
    func set(_ emoji: String, name: String) {
        reload()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { values.removeValue(forKey: emoji) } else { values[emoji] = trimmed }
        defaults.set(values, forKey: key)
    }
    func replace(_ newValues: [String: String]) {
        values = newValues
        defaults.set(values, forKey: key)
    }
}

final class EmojiCatalog {
    static let shared = EmojiCatalog()
    let entries: [EmojiEntry]
    private let index: [(entry: EmojiEntry, title: String, keywords: [String], variant: Bool)]
    private static func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US"))
        return String(folded.map { $0.isLetter || $0.isNumber ? $0 : " " })
            .split(separator: " ").map(String.init).joined(separator: " ")
    }
    init(data: Data? = nil, maxVersion: Double? = nil) {
        let data = data ?? Bundle.main.url(forResource: "EmojiCatalog", withExtension: "json").flatMap { try? Data(contentsOf: $0) }
        let all = data.flatMap { try? JSONDecoder().decode([EmojiEntry].self, from: $0) } ?? [
            EmojiEntry(emoji: "😀", name: "grinning face", keywords: "happy smile laugh", version: 1),
            EmojiEntry(emoji: "❤️", name: "red heart", keywords: "love", version: 1),
            EmojiEntry(emoji: "👍", name: "thumbs up", keywords: "like yes okay", version: 1)
        ]
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let maxEmoji: Double = os.majorVersion > 18 || (os.majorVersion == 18 && os.minorVersion >= 4) ? 16 :
            os.majorVersion > 17 || (os.majorVersion == 17 && os.minorVersion >= 4) ? 15.1 :
            os.majorVersion > 16 || (os.majorVersion == 16 && os.minorVersion >= 4) ? 15 : 14
        entries = all.filter { $0.version <= (maxVersion ?? maxEmoji) }
        index = entries.map { entry in
            let terms = entry.keywords.components(separatedBy: "|").map(Self.normalize)
            let variant = entry.emoji.unicodeScalars.contains { (0x1F3FB...0x1F3FF).contains($0.value) }
            return (entry, Self.normalize(entry.name), terms, variant)
        }
    }
    func browsePage(offset: Int, limit: Int = 150) -> [EmojiEntry] {
        let start = min(max(0, offset), entries.count)
        let end = start + min(max(0, limit), entries.count-start)
        return Array(entries[start..<end])
    }
    func search(_ query: String, aliases: [String: String], limit: Int = 300) -> [EmojiEntry] {
        let normalized = Self.normalize(query)
        let tokens = normalized.split(separator: " ").map(String.init)
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return browsePage(offset: 0, limit: limit) }
        if tokens.isEmpty { return Array(entries.lazy.filter { $0.emoji.contains(query) }.prefix(max(0, limit))) }
        var results: [(Int, Int, EmojiEntry)] = []
        for (position, item) in index.enumerated() {
            let alias = Self.normalize(aliases[item.entry.emoji] ?? "")
            let words = item.keywords + [item.title, alias]
            guard tokens.allSatisfy({ token in words.contains(where: { $0.contains(token) }) }) else { continue }
            var score = item.variant ? -12 : 0
            if alias == normalized && !alias.isEmpty { score += 300 }
            else if alias.contains(normalized) { score += 120 }
            if item.title == normalized { score += 100 }
            else if item.title.hasPrefix(normalized) { score += 65 }
            if item.keywords.contains(normalized) { score += 50 }
            if item.title.contains(normalized) { score += 22 }
            score += tokens.reduce(0) { score, token in score + (words.contains(token) ? 8 : 0) }
            results.append((score, position, item.entry))
        }
        // Typo fallback for one-word searches; avoid flooding results with unrelated symbols.
        if results.isEmpty && tokens.count == 1, let token = tokens.first, token.count >= 3 {
            let distance = token.count >= 7 ? 2 : 1
            for (position, item) in index.enumerated() {
                let words = (item.keywords + [item.title, Self.normalize(aliases[item.entry.emoji] ?? "")])
                    .flatMap { $0.split(separator: " ").map(String.init) }
                if words.contains(where: { abs($0.count - token.count) <= distance && Self.editDistance($0, token) <= distance }) {
                    results.append((item.variant ? -12 : 0, position, item.entry))
                }
            }
        }
        return results.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 > $1.0 }.prefix(max(0, limit)).map { $0.2 }
    }
    private static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs), b = Array(rhs)
        var previous = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var row = [i + 1]
            for (j, y) in b.enumerated() {
                row.append(min(row[j] + 1, previous[j + 1] + 1, previous[j] + (x == y ? 0 : 1)))
            }
            previous = row
        }
        return previous.last ?? 0
    }
}
