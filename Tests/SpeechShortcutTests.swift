import Foundation

@main struct SpeechShortcutTests {
    static func main() throws {
        var count = 0
        func check(_ condition: @autoclosure () throws -> Bool, _ label: String) throws {
            guard try condition() else { throw NSError(domain: label, code: 1) }
            count += 1
        }
        let email = SpeechShortcut(trigger: "email", value: "person@example.invalid")
        let work = SpeechShortcut(trigger: "work email", value: "  work@example.invalid\n")
        let literal = SpeechShortcut(trigger: "next", value: "email")
        let gu = SpeechShortcut(trigger: "મારું નામ", value: "Dhairya")
        let hi = SpeechShortcut(trigger: "मेरा नाम", value: "name")
        let entries = [email, work, literal, gu, hi]
        func expand(_ text: String) -> String? { SpeechShortcutRules.expand(text, shortcuts: entries) }
        try check(expand("Email, EMAIL! (email).") == "person@example.invalid, person@example.invalid! (person@example.invalid).", "case punctuation")
        try check(expand("my work email; email.") == "my   work@example.invalid\n; person@example.invalid.", "longest and exact whitespace")
        try check(expand("work  email") == work.value, "space flexibility")
        try check(expand("literal EMAIL and literal work email!") == "EMAIL and work email!", "literal escape longest")
        try check(expand("literal unknown") == "literal unknown", "unknown literal stays")
        try check(expand("literal literal email") == "literal email", "ambiguous literal stays deterministic")
        try check(expand("literal email email") == "email person@example.invalid", "escape only one occurrence")
        try check(expand("john@email.com https://email.com email.com email") == "john@email.com https://email.com email.com person@example.invalid", "protect URLs and addresses")
        try check(expand("emails preemail emailish email_2") == "emails preemail emailish email_2", "whole word")
        try check(expand("next and email") == "email and person@example.invalid", "nonrecursive")
        try check(expand("મારું નામ, मेरा नाम!") == "Dhairya, name!", "mixed language")
        try check(expand("😀 email 😀") == "😀 person@example.invalid 😀", "unicode ranges")
        try check(expand("") == "", "empty text")
        let huge = SpeechShortcut(trigger: "x", value: String(repeating: "z", count: 2048))
        try check(SpeechShortcutRules.expand(String(repeating: "x ", count: 100), shortcuts: [huge]) == nil, "bounded expansion fails without truncation")
        try check(SpeechShortcutRules.expand("email", shortcuts: []) == "email", "empty dictionary")
        try check(SpeechShortcutRules.validate([email, SpeechShortcut(trigger: " EMAIL ", value: "different")]) == nil, "duplicate case")
        try check(SpeechShortcutRules.validate([SpeechShortcut(trigger: "literal email", value: "x")]) == nil, "reserved escape")
        try check(SpeechShortcutRules.validate([SpeechShortcut(trigger: " ", value: "x")]) == nil, "empty trigger")
        try check(SpeechShortcutRules.validate([SpeechShortcut(trigger: "foo", value: "")]) == nil, "empty value")
        try check(SpeechShortcutRules.validate([SpeechShortcut(trigger: "work\t email", value: " x ")])?.first?.value == " x ", "value untouched")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("shortcuts.json")
        try check(SpeechShortcutStore.save(entries, to: file), "save")
        try check(SpeechShortcutStore.read(file).shortcuts == entries, "exact roundtrip")
        try check(!SpeechShortcutStore.save([email,email], to: file), "reject invalid save")
        try check(SpeechShortcutStore.read(file).shortcuts == entries, "old data intact")
        let state = try SpeechShortcutStore.read(file)
        try check(state.revision != nil && state.revisedAt != nil, "persisted revision")
        try check(SpeechShortcutStore.save(entries, to: file), "unchanged save")
        try check(SpeechShortcutStore.read(file).revision == state.revision, "unchanged Save doesn’t create an unsynced revision")
        try check(SpeechShortcutStore.save([email], to: file), "edited shortcut list saves")
        let edited = try SpeechShortcutStore.read(file)
        try check(edited.revision != state.revision && edited.revisedAt! > state.revisedAt!, "changed revisions advance monotonically")
        try check(SpeechShortcutStore.save([], to: file), "delete all shortcuts")
        let deleted = try SpeechShortcutStore.read(file)
        try check(deleted.shortcuts.isEmpty && deleted.revisedAt! > edited.revisedAt!, "deletions get a revision")
        let emptyFile = folder.appendingPathComponent("empty.json")
        try check(SpeechShortcutStore.save([], to: emptyFile), "empty first-run dictionary has a revision")
        try check(SpeechShortcutStore.read(emptyFile).revision != nil, "connection can acknowledge empty dictionary")
        let other = folder.appendingPathComponent("keyboard.json")
        let id = UUID(), date = Date()
        try check(SpeechShortcutStore.importSnapshot(entries, id: id, createdAt: date, to: other), "snapshot durable import")
        try check(SpeechShortcutStore.importSnapshot(entries, id: id, createdAt: date, to: other), "same immutable revision idempotent")
        try check(!SpeechShortcutStore.importSnapshot([email], id: id, createdAt: date, to: other), "changed same revision rejected")
        try check(!SpeechShortcutStore.importSnapshot([], id: UUID(), createdAt: date.addingTimeInterval(-1), to: other), "stale snapshot rejected")
        try check(SpeechShortcutStore.read(other).shortcuts == entries, "older revisions cannot overwrite")
        let keyboardShortcuts = try SpeechShortcutStore.read(other).shortcuts
        try check(SpeechShortcutRules.expand("My EMAIL, literal email.", shortcuts: keyboardShortcuts) == "My person@example.invalid, email.", "imported keyboard dictionary expands exact voice text")
        try check(SpeechShortcutStore.importSnapshot([], id: UUID(), createdAt: date.addingTimeInterval(1), to: other), "deletion propagates")
        try check(SpeechShortcutStore.read(other).shortcuts.isEmpty, "all deleted")
        let afterDeletion = try SpeechShortcutStore.read(other).shortcuts
        try check(SpeechShortcutRules.expand("email", shortcuts: afterDeletion) == "email", "deleted shortcut no longer expands")
        print("Speech shortcut checks: \(count) passed")
    }
}
