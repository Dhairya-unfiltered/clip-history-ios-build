import Foundation

struct SpeechShortcut: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var trigger: String
    var value: String
}

enum SpeechShortcutRules {
    static let maximumEntries = 80
    static let maxBytes = 65_536
    static let maxExpandedBytes = 65_536

    static func normalizedTrigger(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func key(_ text: String) -> String {
        normalizedTrigger(text).folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Trigger is a word or phrase; replacement is never normalized or trimmed.
    static func validate(_ items: [SpeechShortcut]) -> [SpeechShortcut]? {
        guard items.count <= maximumEntries else { return nil }
        var seen = Set<String>(), ids = Set<UUID>(), result = [SpeechShortcut]()
        for item in items {
            let trigger = normalizedTrigger(item.trigger)
            let folded = key(trigger)
            guard !trigger.isEmpty, trigger.utf8.count <= 120,
                  folded != "literal", !folded.hasPrefix("literal "),
                  trigger.range(of: #"^[\p{L}\p{M}\p{N}]+(?:[ '\u2019-][\p{L}\p{M}\p{N}]+)*$"#, options: .regularExpression) != nil,
                  !item.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  item.value.utf8.count <= 2048,
                  seen.insert(folded).inserted, ids.insert(item.id).inserted else { return nil }
            result.append(SpeechShortcut(id: item.id, trigger: trigger, value: item.value))
        }
        guard let data = try? JSONEncoder().encode(result), data.count <= maxBytes else { return nil }
        return result
    }

    /// Match original text in source order. Longer phrases win at the same
    /// position. The reserved escape "literal <trigger>" removes only the
    /// escape prefix, leaving the original trigger spelling and punctuation.
    /// Replacement strings never form new matches (one nonrecursive pass).
    static func expand(_ original: String, shortcuts: [SpeechShortcut]) -> String? {
        guard original.utf8.count <= maxExpandedBytes else { return nil }
        guard !original.isEmpty, let shortcuts = validate(shortcuts), !shortcuts.isEmpty else { return original }
        let sorted = shortcuts.sorted {
            if $0.trigger.count != $1.trigger.count { return $0.trigger.count > $1.trigger.count }
            return key($0.trigger) < key($1.trigger)
        }
        let lookup = Dictionary(uniqueKeysWithValues: sorted.map { (key($0.trigger), $0.value) })
        let alternatives = sorted.map { shortcut in
            shortcut.trigger.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#)
        }.joined(separator: "|")
        let pattern = #"(?<![\p{L}\p{M}\p{N}_])(?:(literal\s+)?("# + alternatives + #"))(?![\p{L}\p{M}\p{N}_])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return original }
        let source = original as NSString
        // Do not expand a token inside an already-rendered URL/email/domain.
        let protectedPattern = #"(?i)(?:[a-z][a-z0-9+.-]*://|www\.)[^\s<>\"']+|[\p{L}\p{N}._%+-]+@[\p{L}\p{N}.-]+\.[\p{L}]{2,}|(?:[a-z0-9-]+\.)+[a-z]{2,}"#
        let protectedRanges = (try? NSRegularExpression(pattern: protectedPattern))?.matches(in: original, range: NSRange(location: 0, length: source.length)).map(\.range) ?? []
        var output = "", offset = 0
        for match in regex.matches(in: original, range: NSRange(location: 0, length: source.length)) {
            guard !protectedRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { continue }
            let recognized = source.substring(with: match.range(at: 2))
            guard let replacement = lookup[key(recognized)] else { continue }
            let prefix = source.substring(with: NSRange(location: offset, length: match.range.location-offset))
            let value = match.range(at: 1).location == NSNotFound ? replacement : recognized
            guard output.utf8.count + prefix.utf8.count + value.utf8.count <= maxExpandedBytes else { return nil }
            output += prefix
            output += value
            offset = NSMaxRange(match.range)
        }
        let suffix = source.substring(from: offset)
        guard output.utf8.count + suffix.utf8.count <= maxExpandedBytes else { return nil }
        output += suffix
        return output
    }
}

struct SpeechShortcutSnapshot: Codable, Equatable {
    var id: UUID
    var createdAt: Date
    var shortcuts: [SpeechShortcut]
    var valid: Bool { createdAt.timeIntervalSinceReferenceDate.isFinite && SpeechShortcutRules.validate(shortcuts) == shortcuts }
}

enum SpeechShortcutStore {
    struct State: Codable {
        var shortcuts = [SpeechShortcut]()
        var importedIDs = [UUID]()
        var lastImportedAt: Date?
        var revision: UUID?
        var revisedAt: Date?
    }
    enum LoadError: Error { case invalidFile }
    private static var sharedDirectory: URL? {
        #if os(iOS)
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.local.clipboardhistory.app")
        #else
        nil
        #endif
    }
    static var shared: Bool { sharedDirectory != nil }
    private static var fileURL: URL? {
        (sharedDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("ClipHistory", isDirectory: true))?
            .appendingPathComponent("speech-shortcuts-v1.json")
    }
    static func load() -> [SpeechShortcut]? {
        guard let url = fileURL else { return nil }
        return try? read(url).shortcuts
    }
    static func save(_ items: [SpeechShortcut]) -> Bool {
        guard let url = fileURL else { return false }
        return save(items, to: url)
    }
    static func save(_ items: [SpeechShortcut], to url: URL) -> Bool {
        guard let validated = SpeechShortcutRules.validate(items) else { return false }
        do {
            var state = try read(url)
            if state.revision != nil, state.shortcuts == validated { return true }
            state.shortcuts = validated
            state.revision = UUID()
            let now = Date()
            state.revisedAt = max(now, state.revisedAt?.addingTimeInterval(0.001) ?? now)
            try write(state, to: url)
            return true
        } catch { return false }
    }
    static func importSnapshot(_ items: [SpeechShortcut], id: UUID, createdAt: Date) -> Bool {
        guard let url = fileURL else { return false }
        return importSnapshot(items, id: id, createdAt: createdAt, to: url)
    }
    static func importSnapshot(_ items: [SpeechShortcut], id: UUID, createdAt: Date, to url: URL) -> Bool {
        guard let items = SpeechShortcutRules.validate(items) else { return false }
        do {
            var state = try read(url)
            guard createdAt.timeIntervalSinceReferenceDate.isFinite else { return false }
            if state.revision == id { return state.shortcuts == items }
            guard !state.importedIDs.contains(id), state.lastImportedAt.map({ createdAt > $0 }) ?? true else { return false }
            state.shortcuts = items
            state.importedIDs = Array((state.importedIDs + [id]).suffix(128))
            state.lastImportedAt = createdAt
            state.revision = id
            state.revisedAt = createdAt
            try write(state, to: url)
            return true
        } catch { return false }
    }
    /// Establish a revision even for an empty first-run dictionary. Never replaces unreadable data.
    static func ensureSnapshot() -> Bool {
        guard let items = load() else { return false }
        return save(items)
    }
    static func snapshot() -> SpeechShortcutSnapshot? {
        guard let url = fileURL, let state = try? read(url),
              let id = state.revision, let date = state.revisedAt else { return nil }
        return SpeechShortcutSnapshot(id: id, createdAt: date, shortcuts: state.shortcuts)
    }
    static func importSnapshot(_ snapshot: SpeechShortcutSnapshot) -> Bool {
        guard snapshot.valid else { return false }
        return importSnapshot(snapshot.shortcuts, id: snapshot.id, createdAt: snapshot.createdAt)
    }
    static func read(_ url: URL) throws -> State {
        guard FileManager.default.fileExists(atPath: url.path) else { return State() }
        let data = try Data(contentsOf: url)
        guard data.count <= SpeechShortcutRules.maxBytes + 8192,
              let state = try? JSONDecoder().decode(State.self, from: data),
              SpeechShortcutRules.validate(state.shortcuts) == state.shortcuts,
              state.importedIDs.count <= 128 else { throw LoadError.invalidFile }
        return state
    }
    private static func write(_ state: State, to url: URL) throws {
        let data = try JSONEncoder().encode(state)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var protectedURL = url
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? protectedURL.setResourceValues(values)
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }
}
