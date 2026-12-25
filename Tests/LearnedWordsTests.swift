import Foundation

@main
struct LearnedWordsTests {
    static func main() {
        var checked = 0
        func check(_ condition: @autoclosure () -> Bool, _ reason: String) {
            guard condition() else {
                fputs("FAIL: \(reason)\n", stderr)
                exit(1)
            }
            checked += 1
        }

        let doc = UUID(), other = UUID()
        var tracker = LearnedWordTracker()
        func begin(_ before: String? = "", document: UUID = doc, after: String? = nil,
                   selection: String? = nil, eligible: Bool = true) {
            tracker.reset()
            tracker.observe(before: before, after: after, selection: selection, documentID: document, eligible: eligible)
        }
        func type(_ word: String, document: UUID? = nil) {
            for character in word { tracker.appendOwnLetter(String(character), documentID: document) }
        }
        func finish(_ before: String?, boundary: String = " ", after: String? = nil,
                    selection: String? = nil, document: UUID = doc, eligible: Bool = true) -> String? {
            tracker.finishBeforeBoundary(boundary, before: before, after: after, selection: selection,
                                         documentID: document, eligible: eligible)
        }

        check(LearnedWordRules.canonical("Qualcomm") == "qualcomm", "normalize sentence case")
        check(LearnedWordRules.canonical("CPU") == "cpu", "short uppercase acronym")
        check(LearnedWordRules.canonical("M1key") == nil, "digits rejected")
        check(LearnedWordRules.canonical("aBcdef") == nil, "mixed case key-like strings rejected")
        check(LearnedWordRules.canonical("test@example.com") == nil, "email rejected")
        check(LearnedWordRules.canonical("maja ma") == nil, "never store phrases")
        check(LearnedWordRules.canonical("password") == nil, "credential terms excluded")
        check(LearnedWordRules.canonical("aaaa") == nil, "accidental repeated keys excluded")
        check(LearnedWordRules.canonical(String(repeating: "a", count: 25)) == nil, "word length bounded")

        begin()
        type("kemcho")
        check(finish("kemcho") == "kemcho", "only own taps become learning candidates")
        begin("Let's meet at ")
        type("Qualcomm")
        check(finish("Let's meet at Qualcomm") == "qualcomm", "complete unknown workplace word")
        begin()
        type("hel")
        tracker.observe(before: "hel", after: nil, selection: nil, documentID: doc, eligible: true)
        type("lo")
        check(finish("hello") == "hello", "coalesced observation across multiple own taps")
        begin()
        type("hello")
        check(finish("hello", boundary: ".") == nil, "period defers commit")
        tracker.observe(before: "hello.", after: nil, selection: nil, documentID: doc, eligible: true)
        check(finish("hello.") == "hello", "punctuated word commits at following whitespace")
        begin()
        type("wow")
        check(finish("wow", boundary: "!") == nil, "exclamation defers commit")
        check(finish("wow!", boundary: "!") == nil, "multiple punctuation marks allowed")
        check(finish("wow!!", boundary: "\n") == "wow", "return completes punctuated word")
        begin()
        type("foo")
        _ = finish("foo", boundary: ".")
        type("com")
        check(finish("foo.com") == nil, "do not learn parts of domain")
        begin()
        type("someone")
        _ = finish("someone", boundary: "@")
        type("mail")
        check(finish("someone@mail") == nil, "email-like token excluded")
        begin()
        type("hello")
        check(finish("password is hello") == nil, "no learning near credential prompts")
        begin()
        type("mystery")
        check(finish("my verification code mystery") == nil, "verification prompt context")
        begin()
        type("word")
        check(finish("word", after: "tail") == nil, "mid-word edit rejected")
        begin()
        type("tail")
        check(finish("existingtail") == nil, "suffix not whole word")
        begin()
        type("hello")
        check(finish("hello", document: other) == nil, "cross-document candidate rejected")
        begin()
        type("hello")
        check(finish("hello", selection: "x") == nil, "selected text rejected")
        begin()
        type("hello")
        check(finish("hello", eligible: false) == nil, "unsupported fields rejected")
        begin()
        type("hello")
        check(finish(nil) == nil, "unavailable context rejected")
        begin()
        type("hello")
        tracker.reset()
        check(finish("hello") == nil, "voice/paste/cursor/deletion reset prevents learning")
        begin()
        type("hello")
        tracker.observe(before: "external", after: nil, selection: nil, documentID: doc, eligible: true)
        check(finish("hello") == nil, "unexpected external change resets candidate")
        begin()
        type("hello")
        tracker.observe(before: "hello", after: nil, selection: "x", documentID: doc, eligible: true)
        check(finish("hello") == nil, "selection observation resets candidate")
        begin()
        type("hello")
        tracker.observe(before: "hello", after: nil, selection: nil, documentID: other, eligible: true)
        check(finish("hello", document: other) == nil, "document observation invalidates previous candidate")
        tracker.reset()
        type("hello", document: doc)
        check(finish("hello") == "hello", "cached document UUID supports first key without reading context")

        var vocabulary = LearnedVocabulary()
        check(vocabulary.record("kemcho"), "first complete unknown word counted")
        check(vocabulary.rankedWords.isEmpty, "one-off word not surfaced")
        check(vocabulary.record("kemcho"), "second complete word counted")
        check(vocabulary.rankedWords == ["kemcho"], "frequent custom word surfaces")
        _ = vocabulary.record("mate"); _ = vocabulary.record("mate"); _ = vocabulary.record("mate")
        check(vocabulary.rankedWords == ["mate", "kemcho"], "frequency ordering")
        check(!vocabulary.record("word7"), "invalid input never enters storage")
        let bounded = LearnedVocabulary(counts: ["aBc": 7, "bad": -1, "valid": 12, "another": 900])
        check(bounded.counts == ["valid": 12], "sanitize malformed persisted counts")
        var saturated = LearnedVocabulary(counts: ["word": LearnedWordRules.maxCount])
        check(!saturated.record("word"), "counts saturate")
        let many = Dictionary(uniqueKeysWithValues: (0..<900).map { i -> (String, Int) in
            let a = String(UnicodeScalar(97 + i / 26 / 26)!)
            let b = String(UnicodeScalar(97 + i / 26 % 26)!)
            let c = String(UnicodeScalar(97 + i % 26)!)
            return ("word" + a + b + c, i % 20 + 1)
        })
        var capped = LearnedVocabulary(counts: many)
        check(capped.counts.count == LearnedWordRules.maxEntries, "storage model capacity")
        _ = capped.record("newword")
        check(capped.counts.count == LearnedWordRules.maxEntries, "eviction keeps bounded capacity")

        let suite = "learned-words-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LearnedWordsStore(defaults: defaults)
        check(store.enabled, "enabled by default per explicit user preference")
        check(!store.record("majam"), "first use doesn't rerank")
        check(store.record("majam"), "second use changes ranking")
        check(store.rankedWords == ["majam"], "in-memory learned suggestions")
        check(LearnedWordsStore(defaults: defaults).rankedWords.isEmpty, "no per-word synchronous writes")
        check(!store.recordAccepted("maja ma", eligible: true), "accepted phrases not saved as phrases")
        check(!store.recordAccepted("secretword", eligible: false), "accepted suggestion in blocked field ignored")
        check(!store.recordAccepted("secretword", eligible: true, before: "password is sec"), "accepted suggestion near credential prompt ignored")
        store.flush()
        check(LearnedWordsStore(defaults: defaults).rankedWords == ["majam"], "coalesced count persistence")
        store.setEnabled(false)
        check(store.rankedWords.isEmpty, "off hides learned words")
        check(!store.record("ignored"), "off stops learning")
        check(!LearnedWordsStore(defaults: defaults).enabled, "off preference persists")
        store.setEnabled(true)
        check(store.rankedWords == ["majam"], "reenable restores existing local rankings")
        store.reset()
        check(store.enabled && store.rankedWords.isEmpty, "reset preserves opt-in but clears dictionary")
        check(LearnedWordsStore(defaults: defaults).rankedWords.isEmpty, "reset clears persistence")
        print("PASS: \(checked) learned-word checks")
    }
}
