import Foundation

@main
struct WordDictionaryTests {
    static func main() throws {
        var checked = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            guard condition() else {
                fputs("FAIL: \(message)\n", stderr)
                exit(1)
            }
            checked += 1
        }
        let words = ["Qualcomm Research", "maja ma", "mari vaat", "CPU"]
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let normalized = WordDictionaryRules.normalize(["  Qualcomm Research  ", "QUALCOMM RESEARCH", "", "maja   ma", "mari vaat", "CPU"])
        check(normalized == words, "trim, preserve casing, normalize spaces and deduplicate")
        check(WordDictionaryRules.normalize(["test@example.com"]) == nil, "no email records")
        check(WordDictionaryRules.normalize(["123hello"]) == nil, "no digits")
        check(WordDictionaryRules.normalize(["a"]) == nil, "invalid short word")
        check(WordDictionaryRules.normalize([String(repeating: "a", count: 49)]) == nil, "oversize entry")
        check(WordDictionaryRules.normalize(Array(repeating: "word", count: 1_001)) == nil, "bounded input")
        check(WordDictionaryRules.normalize([]) == [], "empty dictionary allowed")
        let packet = WordDictionaryPacket.make(words, now: now)!
        let data = packet.encoded()!
        check(WordDictionaryPacket.decode(data, now: now) == packet, "round-trip packet")
        check(WordDictionaryPacket.decode(data, now: now.addingTimeInterval(300)) == packet, "transfer expiry edge")
        check(WordDictionaryPacket.decode(data, now: now.addingTimeInterval(301)) == nil, "expired transfer rejected")
        check(WordDictionaryPacket.decode(data, now: now.addingTimeInterval(-11)) == nil, "future transfer rejected")
        check(WordDictionaryPacket.decode(Data(repeating: 0, count: 70_000), now: now) == nil, "oversized transfer rejected")
        check(WordDictionaryPacket.decode(Data("trash".utf8), now: now) == nil, "malformed transfer rejected")
        let malformed = WordDictionaryPacket(version: 2, id: UUID(), createdAt: now, words: words)
        check(WordDictionaryPacket.decode(malformed.encoded()!, now: now) == nil, "unknown format rejected")
        let injection = WordDictionaryPacket(version: 1, id: UUID(), createdAt: now, words: ["x@y.com"])
        check(WordDictionaryPacket.decode(injection.encoded()!, now: now) == nil, "invalid entry rejected on receiving end")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = dir.appendingPathComponent("app", isDirectory: true).appendingPathComponent("dictionary.json")
        let keyboard = dir.appendingPathComponent("keyboard", isDirectory: true).appendingPathComponent("dictionary.json")
        check(WordDictionaryStore.load(from: app).isEmpty, "new app starts empty")
        check(WordDictionaryStore.save(words, to: app), "app saves local copy")
        check(WordDictionaryStore.load(from: app) == words, "app persistence")
        check(WordDictionaryStore.load(from: keyboard).isEmpty, "free signing starts with separate keyboard data")
        check(WordDictionaryStore.importPacket(packet, to: keyboard, now: now) == .imported(words), "explicit import saves dictionary")
        check(WordDictionaryStore.load(from: keyboard) == words, "keyboard reload after process restart")
        check(WordDictionaryStore.importPacket(packet, to: keyboard, now: now) == .alreadyImported, "replay safe")
        check(WordDictionaryStore.importPacket(injection, to: keyboard, now: now) == .invalidOrExpired, "bad packet leaves state untouched")
        check(WordDictionaryStore.load(from: keyboard) == words, "previous dictionary preserved after bad packet")
        let next = WordDictionaryPacket.make(["only this"], now: now)!
        check(WordDictionaryStore.importPacket(next, to: keyboard, now: now) == .imported(["only this"]), "new packet intentionally replaces dictionary")
        check(WordDictionaryStore.importPacket(packet, to: keyboard, now: now) == .alreadyImported, "old packet cannot replace newer dictionary")
        let empty = WordDictionaryPacket.make([], now: now)!
        check(WordDictionaryStore.importPacket(empty, to: keyboard, now: now) == .imported([]), "explicit empty import clears keyboard words")
        check(WordDictionaryStore.load(from: keyboard).isEmpty, "cleared state persists")
        check(WordDictionaryStore.load(from: app) == words, "independent app data unaffected")
        check(!WordDictionaryStore.save(["abc@xyz"], to: app), "invalid editor contents not saved")
        check(WordDictionaryStore.load(from: app) == words, "invalid editor save preserves previous dictionary")
        try Data("corrupted".utf8).write(to: app)
        check(!WordDictionaryStore.save(words, to: app), "do not overwrite corrupt/unreadable local file")
        print("PASS: \(checked) personal dictionary checks")
    }
}
