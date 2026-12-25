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

    enum Capitalization { case none, all, words, sentences }

    static func shouldShift(before: String, mode: Capitalization) -> Bool {
        switch mode {
        case .none: return false
        case .all: return true
        case .words: return before.isEmpty || before.last?.isWhitespace == true
        case .sentences:
            let trimmed = before.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty || trimmed.last == "\n" ||
                (before.last?.isWhitespace == true && (trimmed.last == "." || trimmed.last == "?" || trimmed.last == "!"))
        }
    }

    static func inferredBefore(after edit: Edit, before: String?, selected: String?) -> String? {
        guard let before = before, (selected ?? "").isEmpty else { return nil }
        switch edit {
        case .insert(let text): return before + text
        case .replacePreviousSpaceWithPeriod:
            guard before.last == " " else { return nil }
            return String(before.dropLast()) + ". "
        }
    }

    static func shiftAfterSingleLetter(_ text: String, allCharacters: Bool) -> Bool? {
        guard text.count == 1, text.first?.isLetter == true else { return nil }
        return allCharacters
    }
}
