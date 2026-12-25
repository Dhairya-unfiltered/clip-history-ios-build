import Foundation

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if !(try condition()) { throw TestFailure(description: message) }
}

private func exact(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }

private final class Fixture {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cliphistory-test-" + UUID().uuidString, isDirectory: true)
    let suite = "cliphistory-test-" + UUID().uuidString
    let defaults: UserDefaults
    var url: URL { folder.appendingPathComponent("history.json") }

    init() throws {
        defaults = UserDefaults(suiteName: suite)!
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    func store(shared: Bool = false) -> HistoryStore {
        HistoryStore(defaults: defaults, fileURL: url, sharedContainer: shared)
    }
    deinit {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
}

private final class FakeClipboard: ClipboardPort {
    var changeCount = 0
    var content: ClipboardContent = .empty
    var canPasteText: Bool {
        switch content {
        case .text(let value): return !value.isEmpty
        case .transfer(_, let value): return !(value ?? "").isEmpty
        case .unavailable: return true
        default: return false
        }
    }
    var reads = 0
    var writes = 0
    var failWrites = false
    var afterRead: (() -> Void)?

    func replace(_ content: ClipboardContent) {
        self.content = content
        changeCount += 1
    }
    func read() -> ClipboardRead {
        reads += 1
        let result = ClipboardRead(count: changeCount, content: content)
        let after = afterRead
        afterRead = nil
        after?()
        return result
    }
    func writeText(_ text: String) -> Int? {
        writes += 1
        guard !failWrites else { return nil }
        replace(.text(text))
        return changeCount
    }
}

@main
struct ClipboardRegressionTests {
    static func main() {
        var passed = 0
        var failures: [String] = []
        func test(_ name: String, _ body: () throws -> Void) {
            do { try body(); passed += 1; print("PASS: " + name) }
            catch { failures.append(name + ": " + String(describing: error)); print("FAIL: " + name + ": " + String(describing: error)) }
        }

        test("Copy/Paste button states reflect available selection, access and text") {
            try check(!ClipboardEngine.copyEnabled(access: true, selection: nil), "nil selection enabled")
            try check(!ClipboardEngine.copyEnabled(access: true, selection: ""), "empty selection enabled")
            try check(ClipboardEngine.copyEnabled(access: true, selection: " "), "whitespace selection must be valid")
            try check(!ClipboardEngine.copyEnabled(access: false, selection: "A"), "full access ignored")
            try check(ClipboardEngine.copyEnabled(access: true, selection: "A"), "valid copy disabled")
            try check(!ClipboardEngine.pasteEnabled(access: true, hasText: false), "empty paste enabled")
            try check(!ClipboardEngine.pasteEnabled(access: false, hasText: true), "permission ignored")
            try check(ClipboardEngine.pasteEnabled(access: true, hasText: true), "valid paste disabled")
        }

        test("Copy requires selection and Full Access; no clipboard write on failure") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            let engine = ClipboardEngine(store: store)
            try check(engine.copy(access: true, selection: nil, clipboard: board) == .noSelection, "nil selection")
            try check(engine.copy(access: false, selection: "A", clipboard: board) == .unavailable, "permission")
            try check(board.writes == 0 && store.items.isEmpty, "modified clipboard or storage")
        }

        test("Copy and paste exact single, multiline, Unicode and whitespace strings") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            let engine = ClipboardEngine(store: store)
            for value in ["alpha", "  line 1\nline 2\t ", "🇮🇳🙂👨‍👩‍👧‍👦 ગુજરાતી नमस्ते", " ", "\n", "e\u{0301}"] {
                var inserted: [String] = []
                try check(engine.copy(access: true, selection: value, clipboard: board) == .copied, "copy failed")
                try check(engine.copy(access: true, selection: value, clipboard: board) == .copied, "repeat copy failed")
                try check(engine.paste(access: true, clipboard: board) { inserted.append($0) } == .pasted, "paste failed")
                try check(inserted.count == 1 && exact(inserted[0], value), "clipboard bytes changed")
                try check(store.items.first.map { exact($0.text, value) } == true, "saved bytes changed")
            }
            try check(store.items.count == 6, "repeat copies introduced duplicates")
        }

        test("Very long clipboard content is not sliced or truncated") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            let engine = ClipboardEngine(store: store)
            let long = String(repeating: "line 😀\n", count: 18_000) + "END"
            var value = ""
            try check(engine.copy(access: true, selection: long, clipboard: board) == .copied, "long copy failed")
            try check(engine.paste(access: true, clipboard: board) { value = $0 } == .pasted, "long paste failed")
            try check(exact(value, long), "long text lost bytes")
            try check(f.store().items.first.map { exact($0.text, long) } == true, "long content was not persisted")
        }

        test("Canonically equivalent but byte-distinct text stays distinct") {
            let f = try Fixture(), store = f.store()
            let composed = "\u{00e9}", decomposed = "e\u{0301}"
            try check(store.capture(composed) && store.capture(decomposed), "capture failed")
            try check(store.items.count == 2, "distinct UTF-8 values collapsed")
            try check(exact(store.items[0].text, decomposed) && exact(store.items[1].text, composed), "text normalized")
        }

        test("Regression: same-count duplicate reorder refreshes displayed rows") {
            let f = try Fixture(), store = f.store()
            try check(store.capture("B") && store.capture("A"), "seed failed")
            var view = HistoryPresentation()
            try check(view.update(store.items), "initial presentation")
            let displayedA = view.row(at: 0)!
            let displayedB = view.row(at: 1)!
            try check(store.capture("B"), "recopy failed")
            try check(store.items.count == 2 && store.items[0].id == displayedB.id, "B did not move with stable identity")
            try check(view.update(store.items), "same count reorder was not refreshed")
            try check(view.row(at: 0)?.text == "B" && view.row(at: 1)?.text == "A", "wrong order")
            try check(HistoryPresentation.resolve(displayedA, in: store.items)?.text == "A", "old displayed A mapped to B")
            try check(HistoryPresentation.resolve(displayedB, in: store.items)?.text == "B", "old displayed B mapped to A")
        }

        test("A deleted visible cell never resolves to another clip") {
            let f = try Fixture(), store = f.store()
            _ = store.capture("B"); _ = store.capture("A")
            let old = store.items[0]
            try check(store.remove(ids: [old.id]), "delete failed")
            try check(HistoryPresentation.resolve(old, in: store.items) == nil, "deleted row resolved to wrong content")
        }

        test("New system clipboard content is pasted, not the first history row") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            _ = store.capture("old history")
            board.replace(.text("current clipboard"))
            let engine = ClipboardEngine(store: store)
            var result = ""
            try check(engine.paste(access: true, clipboard: board) { result = $0 } == .pasted, "paste failed")
            try check(result == "current clipboard" && store.items.first?.text == result, "wrong content")
        }

        test("Paste takes one snapshot even if clipboard changes during insertion") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            board.replace(.text("FIRST"))
            board.afterRead = { [weak board] in board?.replace(.text("SECOND")) }
            let engine = ClipboardEngine(store: store)
            var output: [String] = []
            try check(engine.paste(access: true, clipboard: board) { output.append($0) } == .pasted, "paste failed")
            try check(board.reads == 1 && output == ["FIRST"] && store.items.first?.text == "FIRST", "read changed during paste")
            try check(engine.poll(access: true, clipboard: board) == .captured, "next copy missed")
            try check(store.items.map(\.text) == ["SECOND", "FIRST"], "incorrect stored snapshots")
        }

        test("Empty, unsupported and denied clipboard never insert stale history") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            _ = store.capture("old")
            let engine = ClipboardEngine(store: store)
            var count = 0
            try check(engine.paste(access: true, clipboard: board) { _ in count += 1 } == .empty, "empty status")
            board.replace(.unsupported)
            try check(engine.paste(access: true, clipboard: board) { _ in count += 1 } == .unsupported, "unsupported status")
            board.replace(.unavailable)
            try check(engine.paste(access: true, clipboard: board) { _ in count += 1 } == .unavailable, "denial status")
            try check(count == 0 && store.items.map(\.text) == ["old"], "inserted stale or mutated history")
        }

        test("Denied reads do not re-prompt every poll and explicit paste can retry") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            board.replace(.unavailable)
            let engine = ClipboardEngine(store: store)
            try check(engine.poll(access: true, clipboard: board) == .unavailable, "no denial")
            for _ in 0..<10 { try check(engine.poll(access: true, clipboard: board) == .noChange, "repeated denied read") }
            try check(board.reads == 1 && engine.handledCount == nil, "denied count marked as captured")
            board.content = .text("allowed now")
            var pasted = ""
            try check(engine.paste(access: true, clipboard: board) { pasted = $0 } == .pasted, "retry failed")
            try check(pasted == "allowed now" && store.items.first?.text == pasted, "retry did not save")
        }

        test("Unstable clipboard does not insert or mark handled; next stable read succeeds") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            board.replace(.unstable)
            let engine = ClipboardEngine(store: store)
            var inserted = ""
            try check(engine.paste(access: true, clipboard: board) { inserted = $0 } == .unstable, "unstable status")
            try check(inserted.isEmpty && engine.handledCount == nil, "unstable data inserted or marked")
            board.content = .text("stable")
            try check(engine.poll(access: true, clipboard: board) == .captured && store.items.first?.text == "stable", "stable retry failed")
        }

        test("Unchanged change counts are not repeatedly captured; new count does capture") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            let engine = ClipboardEngine(store: store)
            board.replace(.text("A"))
            try check(engine.poll(access: true, clipboard: board) == .captured, "first capture")
            for _ in 0..<12 { try check(engine.poll(access: true, clipboard: board) == .noChange, "duplicate polling") }
            try check(board.reads == 1, "unnecessary reads")
            board.replace(.text("B"))
            try check(engine.poll(access: true, clipboard: board) == .captured, "second capture")
            try check(store.items.map(\.text) == ["B", "A"], "lost or duplicated clips")
        }

        test("Full Access disabled does not read clipboard or insert") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            board.replace(.text("private"))
            let engine = ClipboardEngine(store: store)
            try check(engine.poll(access: false, clipboard: board) == .noChange, "polled without permission")
            try check(engine.paste(access: false, clipboard: board) { _ in fatalError("insert without access") } == .unavailable, "paste permission")
            try check(board.reads == 0 && store.items.isEmpty, "private clipboard read")
        }

        test("Failed write cannot claim copy or alter history") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            board.replace(.text("prior"))
            board.failWrites = true
            let engine = ClipboardEngine(store: store)
            try check(engine.copy(access: true, selection: "new", clipboard: board) == .copyFailed, "failed write reported as copy")
            try check(store.items.isEmpty && engine.handledCount == nil, "saved unverified text")
        }

        test("Persist and reopen after migration from old UserDefaults history") {
            let f = try Fixture()
            let old = HistoryItem(id: UUID(), text: "legacy 🇮🇳", capturedAt: Date(timeIntervalSince1970: 100))
            f.defaults.set(try JSONEncoder().encode([old]), forKey: "clipboard-history-v1")
            let store = f.store()
            try check(store.items == [old], "legacy history disappeared")
            try check(store.capture("new"), "migration write failed")
            try check(f.defaults.data(forKey: "clipboard-history-v1") == nil, "legacy not cleared after successful write")
            let reopened = f.store()
            try check(reopened.items.map(\.text) == ["new", old.text] && reopened.items[1].id == old.id, "migration lost data or identity")
        }

        test("Legacy file with array upgrades without losing clips") {
            let f = try Fixture()
            let old = HistoryItem(id: UUID(), text: "legacy file", capturedAt: Date(timeIntervalSince1970: 100))
            try JSONEncoder().encode([old]).write(to: f.url)
            let store = f.store()
            try check(store.items == [old], "legacy file unreadable")
            try check(store.capture("next"), "file migration failed")
            try check(f.store().items.map(\.text) == ["next", "legacy file"], "failed to persist upgraded file")
        }

        test("Two coordinated store instances merge fresh data rather than overwrite") {
            let f = try Fixture()
            // An existing file makes coordination deterministic on the macOS host.
            try JSONEncoder().encode(HistoryState()).write(to: f.url)
            let first = f.store(shared: true), second = f.store(shared: true)
            try check(first.capture("from first"), "first shared write failed")
            try check(second.capture("from second"), "second shared write failed")
            try check(first.reload() && Set(first.items.map(\.text)) == ["from first", "from second"], "lost a concurrent writer")
        }

        test("Corrupt legacy preferences are preserved, not silently rewritten") {
            let f = try Fixture()
            let bad = Data("not valid JSON".utf8)
            f.defaults.set(bad, forKey: "clipboard-history-v1")
            let store = f.store()
            try check(store.lastError != nil && !store.capture("new"), "overwrote corrupt legacy")
            try check(f.defaults.data(forKey: "clipboard-history-v1") == bad && !FileManager.default.fileExists(atPath: f.url.path), "corrupt source was destroyed")
        }

        test("Corrupt file retains last good memory and prevents destructive writes") {
            let f = try Fixture(), store = f.store()
            _ = store.capture("saved before failure")
            let bad = Data("malformed".utf8)
            try bad.write(to: f.url)
            try check(!store.reload() && store.items.first?.text == "saved before failure", "reload dropped known data")
            try check(!store.capture("must not overwrite"), "overwrote damaged state")
            try check(try Data(contentsOf: f.url) == bad, "the damaged source changed")
        }

        test("Copy success with storage failure is reported separately from write failure") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            try Data("bad".utf8).write(to: f.url)
            let engine = ClipboardEngine(store: store)
            try check(engine.copy(access: true, selection: "exact", clipboard: board) == .copiedNotSaved, "storage failure hidden")
            if case .text(let value) = board.content { try check(value == "exact", "successful copy was not retained") }
            else { throw TestFailure(description: "copy disappeared") }
        }

        test("Paste can still insert exact text when history save fails, with honest result") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            try Data("bad".utf8).write(to: f.url)
            board.replace(.text("safe paste"))
            let engine = ClipboardEngine(store: store)
            var result = ""
            try check(engine.paste(access: true, clipboard: board) { result = $0 } == .pastedNotSaved, "save failure hidden")
            try check(result == "safe paste", "text was not pasted")
        }

        test("Multi-delete is by UUID; deletion does not target reordered neighboring rows") {
            let f = try Fixture(), store = f.store()
            for value in ["a", "b", "c", "d"] { _ = store.capture(value) }
            let first = store.items.first { $0.text == "a" }!
            let third = store.items.first { $0.text == "c" }!
            _ = store.capture("a")
            try check(store.remove(ids: [first.id, third.id]), "multi-delete failed")
            try check(Set(store.items.map(\.text)) == ["b", "d"], "deleted wrong rows")
            try check(Set(f.store().items.map(\.text)) == ["b", "d"], "delete not persisted")
        }

        test("Deleted historical transfer is rejected; a newly copied value can return") {
            var state = HistoryState()
            let old = Date(timeIntervalSince1970: 10)
            state.capture("delete me", at: old)
            let row = state.items[0]
            state.remove(ids: [row.id], at: Date(timeIntervalSince1970: 20))
            state.merge([row])
            try check(state.items.isEmpty, "deleted clip resurrected")
            state.capture("delete me", at: Date(timeIntervalSince1970: 30))
            try check(state.items.first?.text == "delete me", "new explicit copy was prevented")
        }

        test("PiP transfer imports all items and aliases; normal paste uses its actual plain text") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            let rows = ["one", "two", "three", "four"].enumerated().map { HistoryItem(id: UUID(), text: $0.element, capturedAt: Date(timeIntervalSince1970: Double($0.offset + 1))) }
            let transfer = HistoryTransfer(items: rows, emojiAliases: ["😀": "chill"], origin: "app", deletions: nil)
            board.replace(.transfer(transfer, plainText: "four"))
            var aliases: [String: String] = [:]
            let engine = ClipboardEngine(store: store, onAliases: { aliases = $0 })
            var output = ""
            try check(engine.paste(access: true, clipboard: board) { output = $0 } == .pasted, "transfer paste failed")
            try check(output == "four" && Set(store.items.map(\.text)) == ["one", "two", "three", "four"], "not all clips imported")
            try check(aliases == ["😀": "chill"], "alias transfer failed")
            try check(engine.poll(access: true, clipboard: board) == .noChange, "transfer repeated")
        }

        test("Alias-only transfer never invents a paste value") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            board.replace(.transfer(HistoryTransfer(items: [], emojiAliases: ["❤️": "love"], origin: "app", deletions: nil), plainText: nil))
            var aliases: [String: String] = [:]
            let engine = ClipboardEngine(store: store, onAliases: { aliases = $0 })
            var inserts = 0
            try check(engine.paste(access: true, clipboard: board) { _ in inserts += 1 } == .empty, "alias-only paste should be empty")
            try check(inserts == 0 && aliases["❤️"] == "love" && store.items.isEmpty, "invented text or dropped alias")
        }

        test("Malformed duplicate IDs cannot create ambiguous rows") {
            var state = HistoryState()
            let id = UUID(), timestamp = Date(timeIntervalSince1970: 10)
            state.merge([
                HistoryItem(id: id, text: "A", capturedAt: timestamp),
                HistoryItem(id: id, text: "B", capturedAt: timestamp)
            ])
            try check(state.items.count == 2 && Set(state.items.map(\.id)).count == 2, "duplicate row identity")
        }

        test("Emoji catalog search, keywords, custom alias and typo fallback") {
            let data = try Data(contentsOf: URL(fileURLWithPath: "SharedResources/EmojiCatalog.json"))
            let catalog = EmojiCatalog(data: data, maxVersion: 16)
            try check(catalog.entries.count > 3000, "bundled catalog missing")
            try check(catalog.search("laugh", aliases: [:]).contains { $0.emoji == "😂" }, "keyword missing")
            try check(catalog.search("namaste", aliases: [:]).contains { $0.emoji == "🙏" }, "user-language keyword missing")
            try check(catalog.search("my private nickname", aliases: ["🚀": "my private nickname"]).first?.emoji == "🚀", "custom alias not first")
            try check(catalog.search("grining", aliases: [:]).contains { $0.emoji == "😀" }, "typo fallback missing")
            try check(catalog.search("love", aliases: [:], limit: -1).isEmpty, "invalid result limit")
        }

        print("Clipboard regression tests: \(passed) passed, \(failures.count) failed")
        if !failures.isEmpty { exit(1) }
    }
}
