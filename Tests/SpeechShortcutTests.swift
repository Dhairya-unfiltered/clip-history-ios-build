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
        let now = Date(), secret = "synthetic-fixture-key-not-real"
        guard let sealed = SpeechShortcutCipher.seal(entries, secret: secret, now: now) else { throw NSError(domain: "seal", code: 1) }
        try check(!String(decoding: sealed, as: UTF8.self).contains(email.value), "no plaintext in encrypted transfer")
        try check(SpeechShortcutCipher.open(sealed, secret: secret, now: now)?.shortcuts == entries, "encrypted roundtrip")
        try check(SpeechShortcutCipher.open(sealed, secret: "wrong", now: now) == nil, "wrong secret")
        try check(SpeechShortcutCipher.open(sealed, secret: secret, now: now.addingTimeInterval(300)) == nil, "expiry")
        var tampered = sealed; tampered[tampered.startIndex] ^= 1
        try check(SpeechShortcutCipher.open(tampered, secret: secret, now: now) == nil, "tampering")
        print("Speech shortcut checks: \(count) passed")
    }
}
