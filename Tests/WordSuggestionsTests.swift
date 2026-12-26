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
        let next = values("hello ")
        check(next.map(\.title) == ["there", "how", "everyone"], "contextual next-word defaults")
        check(next.first?.insertion(before: "hello ", after: nil, selection: nil) == "there ", "tap adds a whole word after existing space")
        check(next.first?.insertion(before: "hello  ", after: nil, selection: nil) == nil, "reject changed whitespace after render")
        check(next.first?.insertion(before: "hello ", after: "world", selection: nil) == nil, "reject changed next-word following context")
        check(next.first?.insertion(before: "hello ", after: nil, selection: "hello") == nil, "reject changed next-word selection")
        check(values("").map(\.title) == ["I", "The", "You"], "default predictions in empty field")
        check(values("").first?.insertion(before: "", after: "", selection: nil) == "I ", "tap inserts a sentence starter")
        check(values("Hello! ").first?.title == "I", "sentence boundary offers starters")
        check(values("thank you ").first?.title == "for", "two-word context")
        check(values("kem ").first?.title == "cho", "Gujlish contextual default")
        check(values("kaise ").first?.title == "ho", "Hinglish contextual default")
        check(values("unlisted ").count == 3, "fallback defaults after ordinary word")
        check(values("hello ", after: "world").isEmpty, "no next word inside existing text")
        check(values("hello ", selected: "hello").isEmpty, "no next word over selection")
        check(values("example@example.com ").isEmpty, "no next-word predictions after email")
        check(values("https://example.com ").isEmpty, "no next-word predictions after URL")
        check(values("123 ").isEmpty, "no next-word predictions after numbers")
        check(values("API key ").isEmpty, "no next-word predictions after API key cue")
        check(values("password abc").isEmpty, "no suggestions while entering credentials")
        check(values("otp ").isEmpty, "no next-word predictions after OTP cue")
        check(values("hello ", limit: 1).count == 1, "next-word requested limit respected")
        check(values("hello ", limit: 100).count == 3, "next words stay within three slots")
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
        let learned = WordSuggestionEngine(additionalWords: ["heliport", "hello", "helicopter"])
        check(learned.suggestions(before: "hel", after: nil, selection: nil).map(\.title) == ["heliport", "hello", "helicopter"], "ranked learned words win over built-in prefix matches")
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
