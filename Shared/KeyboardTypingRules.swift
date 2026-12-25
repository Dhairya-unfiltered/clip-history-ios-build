import Foundation

/// Pure decisions reused by the actual keyboard. Typical letter taps never ask
/// the host for document context before committing text.
enum KeyboardTypingRules {
    enum Edit: Equatable {
        case insert(String)
        case replacePreviousSpaceWithPeriod
    }

    static func edit(for text: String, sentenceCapitalization: Bool,
                     context: () -> (before: String?, selection: String?)) -> Edit {
        guard text == " ", sentenceCapitalization else { return .insert(text) }
        let snapshot = context()
        if let before = snapshot.before, before.last == " ",
           before.dropLast().last?.isLetter == true, (snapshot.selection ?? "").isEmpty {
            return .replacePreviousSpaceWithPeriod
        }
        return .insert(text)
    }

    static func shiftAfterSingleLetter(_ text: String, allCharacters: Bool) -> Bool? {
        guard text.count == 1, text.first?.isLetter == true else { return nil }
        return allCharacters
    }
}
