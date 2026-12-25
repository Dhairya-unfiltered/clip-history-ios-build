import Foundation

@main
struct WordSuggestionsTests {
    static func main() {
        var checked = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            guard condition() else {
                fputs("FAIL: \(message)\n", stderr)
                exit(1)
            }
            checked += 1
        }

        let engine = WordSuggestionEngine.shared
        func values(_ before: String?, after: String? = nil, selected: String? = nil, limit: Int = 3) -> [WordSuggestion] {
            engine.suggestions(before: before, after: after, selection: selected, limit: limit)
        }
        check(engine.vocabularyCount > 2_600, "broad bundled offline vocabulary")
        check(values("hel").map(\.title) == ["hello", "help", "helpful"], "ranked English completions")
        check(values("Meet at the off").contains { $0.title == "office" }, "English within a sentence")
        check(values("Qual", limit: 5).contains { $0.title == "Qualcomm" }, "common workplace names")
        check(values("kem").contains { $0.title == "kem cho" }, "Gujlish phrase completion")
        check(values("kai").contains { $0.title == "kaise ho" }, "Hinglish phrase completion")
        check(values("kale").contains { $0.title == "kale maliye" }, "Gujlish phrase with complete first word")
        check(values("shuk").contains { $0.title == "shukriya" }, "Roman Hindi word")
        check(values("mari", limit: 8).isEmpty || values("mari", limit: 8).allSatisfy { $0.title.hasPrefix("mari") }, "mixed dictionary never rewrites prefix")
        check(values("HEL").first?.title == "HELLO", "uppercase prefix preserved")
        check(values("Hel").first?.title == "Hello", "initial uppercase preserved")
        check(values("hEl").first?.title == "hEllo", "mixed casing left untouched")
        check(values("hello ").isEmpty, "no unsolicited next-word insertion")
        check(values(nil).isEmpty, "unavailable host context")
        check(values("hel", selected: "e").isEmpty, "do not suggest over selected text")
        check(values("hel", after: "lo").isEmpty, "never complete inside existing word")
        check(values("hel", after: "2").isEmpty, "no partial numeric token")
        check(values("test@hel").isEmpty, "avoid email")
        check(values("https://hel").isEmpty, "avoid URL")
        check(values("123hel").isEmpty, "avoid mixed alphanumeric token")
        check(values("こんにちはhel").isEmpty, "avoid non-Roman token completion")
        check(values(String(repeating: "a", count: 60)).isEmpty, "bounded prefix length")
        check(values("hel", limit: 0).isEmpty, "zero result limit")
        check(values("a", limit: 100).count <= 12, "hard cap on UI suggestions")
        check(values("hel").allSatisfy { $0.title == $0.prefix + $0.suffix && !$0.suffix.isEmpty }, "suffix-only contract")
        check(values("hel").first?.insertion(before: "hel", after: nil, selection: nil) == "lo ", "append suffix and space, without deleting typed prefix")
        check(values("hel", after: " world").first?.insertion(before: "hel", after: " world", selection: nil) == "lo", "existing whitespace avoids duplicate spaces")
        check(values("hel", after: "!").first?.insertion(before: "hel", after: "!", selection: nil) == "lo", "do not insert a space before punctuation")
        check(values("(hel").first?.title == "hello", "quoted or parenthesized word")
        check(values("don't").allSatisfy { $0.title.hasPrefix("don't") }, "apostrophes preserve prefix")
        let stale = values("Hi hel").first
        check(stale?.insertion(before: "Bye hel", after: nil, selection: nil) == nil, "reject changed context even when same prefix")
        check(stale?.insertion(before: "Hi hell", after: nil, selection: nil) == nil, "reject additional character typed after render")
        check(stale?.insertion(before: "Hi hel", after: "lo", selection: nil) == nil, "reject changed following text")
        check(stale?.insertion(before: "Hi hel", after: nil, selection: "hi") == nil, "reject new selection")
        check(stale?.insertion(before: nil, after: nil, selection: nil) == nil, "reject absent host context on tap")
        let mixed = values("kem").first
        check(mixed?.insertion(before: "kem", after: nil, selection: nil) == " cho ", "tap phrase completes only missing text")
        let custom = WordSuggestionEngine(additionalWords: ["Qualcomm Research", "QUALCOMM RESEARCH", "example@example.com", "hello!", "h3llo"])
        let suggestions = custom.suggestions(before: "Qual", after: nil, selection: nil)
        check(suggestions.first?.title == "Qualcomm Research", "explicit custom dictionary first")
        check(suggestions.filter { $0.title.lowercased() == "qualcomm research" }.count == 1, "deduplicate custom dictionary")
        check(custom.suggestions(before: "ex", after: nil, selection: nil, limit: 12).allSatisfy { !$0.title.contains("@") }, "reject invalid custom text")
        let stressStart = Date()
        for _ in 0..<2_000 {
            _ = engine.suggestions(before: "a", after: nil, selection: nil)
        }
        print("PASS: \(checked) word suggestion checks; \(engine.vocabularyCount) words/phrases; 2,000 prefix requests in \(Date().timeIntervalSince(stressStart)) seconds")
    }
}
