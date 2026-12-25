import Foundation

@main struct KeyboardTypingTests {
    static func main() {
        var reads = 0
        func context() -> (before: String?, selection: String?) {
            reads += 1
            return ("hello ", nil)
        }
        let fastString = "The quick brown fox jumps over the lazy dog."
        var output = ""
        for ch in fastString {
            guard case .insert(let text) = KeyboardTypingRules.edit(for: String(ch), sentenceCapitalization: false, context: context) else { fatalError("ordinary typing altered") }
            output.append(text)
        }
        precondition(output == fastString && reads == 0)
        for text in ["q", "A", "123", "👋", "કેમ છો", "paste\n  🚀", "hello world"] {
            precondition(KeyboardTypingRules.edit(for: text, sentenceCapitalization: true, context: context) == .insert(text))
        }
        precondition(reads == 0, "ordinary taps and voice/paste chunks must not pre-read context")
        precondition(KeyboardTypingRules.edit(for: " ", sentenceCapitalization: true, context: context) == .replacePreviousSpaceWithPeriod)
        precondition(reads == 1)
        precondition(KeyboardTypingRules.edit(for: " ", sentenceCapitalization: true, context: { ("hello", nil) }) == .insert(" "))
        precondition(KeyboardTypingRules.edit(for: " ", sentenceCapitalization: true, context: { ("hello ", "selection") }) == .insert(" "))
        precondition(KeyboardTypingRules.edit(for: " ", sentenceCapitalization: true, context: { (nil, nil) }) == .insert(" "))
        precondition(KeyboardTypingRules.shiftAfterSingleLetter("A", allCharacters: false) == false)
        precondition(KeyboardTypingRules.shiftAfterSingleLetter("A", allCharacters: true) == true)
        precondition(KeyboardTypingRules.shiftAfterSingleLetter(".", allCharacters: false) == nil)
        precondition(KeyboardTypingRules.shiftAfterSingleLetter("hi ", allCharacters: false) == nil)
        print("PASS: fast typing exact insertion, no pre-read for letters, safe space shortcut and shift decisions")
    }
}
