import Foundation

/// Only normalized individual words and bounded counts may enter storage.
/// Never retain typed sentences, timestamps, keystroke logs, clipboard text, or context.
enum LearnedWordRules {
    static let maxLength = 24
    static let maxEntries = 750
    static let maxCount = 255
    private static let sensitiveTerms: Set<String> = [
        "password", "passcode", "passwd", "pwd", "pin", "otp", "secret", "token",
        "apikey", "credential", "credentials", "recovery", "verification", "cvv",
        "cvc", "aadhaar", "aadhar", "account", "cardnumber", "privatekey",
        "authorization", "bearer", "mnemonic", "seedphrase"
    ]

    static func isRomanLetter(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else { return false }
        return (65...90).contains(scalar.value) || (97...122).contains(scalar.value)
    }

    static func canonical(_ input: String) -> String? {
        guard (2...maxLength).contains(input.count),
              input.allSatisfy(isRomanLetter) else { return nil }
        let lower = input.lowercased()
        guard !sensitiveTerms.contains(lower) else { return nil }
        // Reject mixed-case key-like strings; allow normal sentence casing and
        // short uppercase abbreviations (CPU, API, etc.).
        let title = input.prefix(1).uppercased() + input.dropFirst().lowercased()
        guard input == lower || input == title ||
              (input.count <= 6 && input == input.uppercased()) else { return nil }
        // Repeated characters are often accidental key repeats or redacted values.
        guard Set(lower).count > 1 else { return nil }
        return lower
    }

    /// A transient safety check, never stored. Do not learn tokens typed near
    /// common credential prompts or sensitive identifiers in ordinary text boxes.
    static func sensitiveContext(_ before: String) -> Bool {
        let nearby = String(before.suffix(80)).lowercased()
        let tokens = Set(nearby.split(whereSeparator: { !$0.isLetter }).map(String.init))
        return !tokens.isDisjoint(with: sensitiveTerms) ||
            nearby.contains("api key") || nearby.contains("private key") ||
            nearby.contains("security code") || nearby.contains("credit card") ||
            nearby.contains("seed phrase") || nearby.contains("bank account")
    }
}

/// Tracks only contiguous own-key letter taps in volatile memory. Ordinary keys
/// do not read textDocumentProxy context; callers can pass a cached document UUID.
/// Document text is consulted only in coalesced observations and at boundaries.
struct LearnedWordTracker {
    private var candidate = ""
    private var punctuation = ""
    private var lastObservedDocument: UUID?
    private var candidateDocument: UUID?

    mutating func reset() {
        clearCandidate()
        lastObservedDocument = nil
    }

    private mutating func clearCandidate() {
        candidate = ""
        punctuation = ""
        candidateDocument = nil
    }

    mutating func appendOwnLetter(_ text: String, documentID: UUID? = nil) {
        guard text.count == 1, let letter = text.first, LearnedWordRules.isRomanLetter(letter),
              let document = documentID ?? lastObservedDocument else { clearCandidate(); return }
        if candidateDocument != document || !punctuation.isEmpty { clearCandidate() }
        candidateDocument = document
        guard candidate.count < LearnedWordRules.maxLength else { clearCandidate(); return }
        candidate.append(letter)
    }

    /// Call on coalesced post-edit updates. Selection, document switch, unsupported
    /// fields, and unexpected text invalidate the candidate without changing text.
    mutating func observe(before: String?, after: String?, selection: String?,
                          documentID: UUID, eligible: Bool) {
        guard eligible, (selection ?? "").isEmpty else { reset(); return }
        lastObservedDocument = documentID
        guard candidateDocument == documentID, matchesWholeCandidate(before: before, after: after)
        else { clearCandidate(); return }
    }

    /// Call before our own space/return/punctuation is inserted. The candidate
    /// must match the actual whole word now before the cursor, in the same
    /// document. Punctuation waits for whitespace to avoid learning foo from
    /// foo.com or credentials while the person is still entering them.
    mutating func finishBeforeBoundary(_ boundary: String, before: String?, after: String?,
                                       selection: String?, documentID: UUID, eligible: Bool) -> String? {
        guard eligible, (selection ?? "").isEmpty,
              candidateDocument == documentID,
              let before = before,
              matchesWholeCandidate(before: before, after: after),
              let word = LearnedWordRules.canonical(candidate) else {
            clearCandidate()
            lastObservedDocument = eligible ? documentID : nil
            return nil
        }
        let preceding = String(before.dropLast(candidate.count + punctuation.count))
        guard !LearnedWordRules.sensitiveContext(preceding) else { clearCandidate(); return nil }
        if !boundary.isEmpty && boundary.allSatisfy({ $0.isWhitespace }) {
            clearCandidate()
            lastObservedDocument = documentID
            return word
        }
        let allowed: Set<Character> = [".", "!", "?", ",", ";", ":", ")", "]", "}", "\"", "”", "’"]
        if boundary.count == 1, let char = boundary.first, allowed.contains(char), punctuation.count < 4 {
            punctuation.append(char)
        } else { clearCandidate() }
        return nil
    }

    private func matchesWholeCandidate(before: String?, after: String?) -> Bool {
        guard !candidate.isEmpty, let before = before else { return false }
        let suffix = candidate + punctuation
        guard before.hasSuffix(suffix) else { return false }
        let preceding = before.dropLast(suffix.count)
        let openings: Set<Character> = ["(", "[", "{", "\"", "“", "‘"]
        if let previous = preceding.last, !previous.isWhitespace && !openings.contains(previous) {
            return false
        }
        if let next = after?.first, !next.isWhitespace {
            let closing: Set<Character> = ["!", "?", ",", ";", ")", "]", "}", "\"", "”"]
            guard closing.contains(next) else { return false }
        }
        return true
    }
}

/// Pure bounded word-frequency model. Counts decay only via deterministic capacity
/// eviction; no last-use timestamps or sequence of words is ever persisted.
struct LearnedVocabulary {
    private(set) var counts: [String: Int]

    init(counts: [String: Int] = [:]) {
        let sanitized = counts.filter { word, count in
            LearnedWordRules.canonical(word) == word && (1...LearnedWordRules.maxCount).contains(count)
        }
        self.counts = Dictionary(uniqueKeysWithValues: sanitized.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.prefix(LearnedWordRules.maxEntries).map { ($0.key, $0.value) })
    }

    var rankedWords: [String] {
        // A one-off word doesn't crowd out the bundled dictionaries.
        counts.filter { $0.value >= 2 }.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.map(\.key)
    }

    @discardableResult
    mutating func record(_ raw: String) -> Bool {
        guard let word = LearnedWordRules.canonical(raw) else { return false }
        if let count = counts[word] {
            guard count < LearnedWordRules.maxCount else { return false }
            counts[word] = count + 1
        } else {
            if counts.count >= LearnedWordRules.maxEntries,
               let evict = counts.min(by: {
                   $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value
               })?.key {
                counts.removeValue(forKey: evict)
            }
            counts[word] = 1
        }
        return true
    }
}

/// Main-thread owned, keyboard-private settings and coalesced persistence.
/// Read once on keyboard creation. Typing and cursor movement perform no I/O.
final class LearnedWordsStore {
    static let shared = LearnedWordsStore()
    private let defaults: UserDefaults
    private let countsKey = "cliphistory-learned-words-v1"
    private let enabledKey = "cliphistory-learned-words-enabled-v1"
    private var vocabulary: LearnedVocabulary
    private var cachedRanking: [String]
    private var flushWork: DispatchWorkItem?
    private var dirty = false
    private(set) var enabled: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.enabled = defaults.object(forKey: enabledKey) as? Bool ?? true
        let data = defaults.data(forKey: countsKey)
        let counts = data.flatMap { data -> [String: Int]? in
            guard data.count <= 40_000 else { return nil }
            return try? JSONDecoder().decode([String: Int].self, from: data)
        } ?? [:]
        let clean = LearnedVocabulary(counts: counts)
        self.vocabulary = clean
        self.cachedRanking = clean.rankedWords
    }

    var rankedWords: [String] { enabled ? cachedRanking : [] }

    /// Returns true only when the priority list changes.
    @discardableResult
    func record(_ word: String) -> Bool {
        guard enabled, vocabulary.record(word) else { return false }
        let updated = vocabulary.rankedWords
        let changed = updated != cachedRanking
        cachedRanking = updated
        dirty = true
        scheduleFlush()
        return changed
    }

    /// Explicit suggestion taps may strengthen only individual Roman words.
    /// Multi-word phrase selections are never saved as phrases or sequences.
    @discardableResult
    func recordAccepted(_ title: String, eligible: Bool, before: String? = nil) -> Bool {
        guard eligible, !LearnedWordRules.sensitiveContext(before ?? "") else { return false }
        return record(title)
    }

    func setEnabled(_ on: Bool) {
        // Disabling stops collection and removes learned rankings immediately.
        // Previously learned words remain local until the explicit Reset action.
        enabled = on
        defaults.set(on, forKey: enabledKey)
        flush()
    }

    func reset() {
        flushWork?.cancel()
        flushWork = nil
        dirty = false
        vocabulary = LearnedVocabulary()
        cachedRanking = []
        defaults.removeObject(forKey: countsKey)
    }

    private func scheduleFlush() {
        // Do not reschedule on every word during a long writing session.
        guard flushWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        flushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    /// Call when hiding the keyboard. Coalesced writing never stores host text.
    func flush() {
        flushWork?.cancel()
        flushWork = nil
        guard dirty, let data = try? JSONEncoder().encode(vocabulary.counts) else { return }
        defaults.set(data, forKey: countsKey)
        dirty = false
    }
}
