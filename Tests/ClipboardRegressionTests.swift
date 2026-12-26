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
            let reopened = f.store()
            guard let persistedRow = reopened.items.first, let full = reopened.resolve(persistedRow) else {
                throw TestFailure(description: "long content was not persisted")
            }
            try check(exact(full.text, long), "persisted long content was truncated")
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

        test("Corrupt legacy preferences are quarantined, not silently rewritten") {
            let f = try Fixture()
            let bad = Data("not valid JSON".utf8)
            f.defaults.set(bad, forKey: "clipboard-history-v1")
            let store = f.store()
            try check(store.recoveryNotice != nil && store.capture("new"), "corrupt legacy prevented safe new storage")
            try check(f.defaults.data(forKey: "clipboard-history-v1") == bad, "corrupt source was destroyed")
            let recovery = f.folder.appendingPathComponent("History-Recovery")
            let preserved = try FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)
            try check(preserved.contains { (try? Data(contentsOf: $0)) == bad }, "missing exact recovery copy")
        }

        test("Malformed legacy file rolls back partial migration and preserves source") {
            let f = try Fixture()
            let bad = Data("[{malformed".utf8)
            try bad.write(to: f.url)
            let store = f.store()
            try check(store.recoveryNotice != nil && store.items.isEmpty, "missing legacy recovery notice")
            try check(store.capture("new safe history"), "fresh storage should remain usable")
            try check(try Data(contentsOf: f.url) == bad, "damaged legacy source changed")
            let reopened = f.store()
            try check(reopened.recoveryNotice != nil && reopened.items.first?.text == "new safe history", "migration repeated or recovery notice lost")
        }

        test("Corrupt SQLite remains untouched; no automatic destructive reset") {
            let f = try Fixture()
            let db = f.url.deletingPathExtension().appendingPathExtension("sqlite3")
            let bad = Data("not sqlite data".utf8)
            try bad.write(to: db)
            let store = f.store()
            try check(store.lastError != nil && !store.capture("must not overwrite"), "overwrote corrupt SQLite")
            try check(try Data(contentsOf: db) == bad, "damaged database bytes changed")
        }

        test("Confirmed corrupt SQLite can recover only by verified quarantine") {
            let f = try Fixture()
            let db = f.url.deletingPathExtension().appendingPathExtension("sqlite3")
            let bad = Data("damaged SQLite bytes".utf8)
            try bad.write(to: db)
            // A retired legacy file must not be restored on explicit reset.
            let old = HistoryItem(id: UUID(), text: "retired clip", capturedAt: Date(timeIntervalSince1970: 10))
            try JSONEncoder().encode([old]).write(to: f.url)
            let store = f.store()
            try check(store.canRecover && !store.capture("blocked"), "actual corruption not blocked")
            try check(store.recoverCorruptDatabase(), "confirmed recovery failed")
            try check(!store.canRecover && store.recoveryNotice != nil && store.items.isEmpty, "fresh recovery not initialized")
            let folder = f.folder.appendingPathComponent("History-Recovery")
            let copies = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            try check(copies.contains { (try? Data(contentsOf: $0.appendingPathComponent(db.lastPathComponent))) == bad }, "verified quarantined original absent")
            try check(FileManager.default.fileExists(atPath: f.url.path), "legacy source was unexpectedly destroyed")
            try check(store.capture("new history") && f.store().items.map(\.text) == ["new history"], "fresh history did not persist or replayed legacy")
            try check(!store.recoverCorruptDatabase(), "healthy store allowed destructive recovery")
        }

        test("Copy success with storage failure is reported separately from write failure") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            let large = String(repeating: "E", count: HistoryStore.maxClipBytes + 1)
            let engine = ClipboardEngine(store: store)
            try check(engine.copy(access: true, selection: large, clipboard: board) == .copiedNotSaved, "storage capacity hidden")
            if case .text(let value) = board.content { try check(value == large, "successful copy was not retained") }
            else { throw TestFailure(description: "copy disappeared") }
            try check(store.items.isEmpty, "large copy was silently truncated")
        }

        test("Paste still inserts exact text when history save exceeds clip limit") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            let large = String(repeating: "P", count: HistoryStore.maxClipBytes + 1)
            board.replace(.text(large))
            let engine = ClipboardEngine(store: store)
            var result = ""
            try check(engine.paste(access: true, clipboard: board) { result = $0 } == .pastedNotSaved, "save failure hidden")
            try check(result == large && store.items.isEmpty, "large paste was truncated or saved incorrectly")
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

        test("Deferred construction opens nothing until explicitly requested") {
            let f = try Fixture()
            let store = HistoryStore(defaults: f.defaults, fileURL: f.url, deferOpen: true)
            try check(store.items.isEmpty && !FileManager.default.fileExists(atPath: store.databaseURL!.path), "opened database during keyboard initialization")
            var result: Bool?
            store.reloadAsync { result = $0 }
            try check(result == nil, "async reload completed synchronously on UI")
            let deadline = Date().addingTimeInterval(5)
            while result == nil && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            try check(result == true && FileManager.default.fileExists(atPath: store.databaseURL!.path), "async initialization failed")
        }

        test("SQLite recopy identity and fresh process clipboard checkpoint") {
            let f = try Fixture(), store = f.store(), board = FakeClipboard()
            board.replace(.text("first"))
            let initial = ClipboardEngine(store: store)
            try check(initial.poll(access: true, clipboard: board) == .captured, "first copy missing")
            let firstID = store.items.first!.id
            // A new keyboard process must not trust a persisted changeCount.
            // Emulate device reset/new clipboard service with the same count.
            board.content = .text("new after restart")
            let resumed = ClipboardEngine(store: f.store())
            try check(resumed.poll(access: true, clipboard: board) == .captured, "equal old changeCount dropped a new copy")
            try check(store.reload() && store.items.count == 2, "restart copy missing")
            board.replace(.text("first"))
            try check(resumed.poll(access: true, clipboard: board) == .captured, "recopy failed")
            try check(store.reload() && store.items.count == 2 && store.items.first?.id == firstID, "recopy duplicated identity")
        }

        test("Thousands of clips persist while each page stays bounded") {
            let f = try Fixture(), store = f.store()
            let start = Date()
            let total = 2_500
            for offset in stride(from: 0, to: total, by: 250) {
                let rows = (offset..<offset + 250).map { index in
                    HistoryItem(id: UUID(), text: "clip-\(index)-" + String(repeating: "x", count: 96),
                                capturedAt: Date(timeIntervalSince1970: Double(index)))
                }
                try check(store.importHistory(rows), "bulk history import failed")
            }
            let importedAt = Date()
            let reopened = f.store()
            var seen = Set<UUID>()
            var pages = 0
            repeat {
                pages += 1
                try check(reopened.items.count <= HistoryStore.maxPageRows, "row page exceeded capacity")
                try check(reopened.items.reduce(0) { $0 + $1.text.utf8.count } <= HistoryStore.maxPageBytes, "page exceeded byte budget")
                for item in reopened.items { try check(seen.insert(item.id).inserted, "duplicate across pages") }
                if !reopened.hasOlder { break }
                try check(reopened.showOlder(), "failed to load older page")
                try check(pages <= 30, "page loop did not terminate")
            } while true
            try check(seen.count == total && pages == 25 && reopened.hasNewer, "archived older rows lost")
            try check(reopened.showNewer() && reopened.items.count == 100, "newer page navigation failed")
            try check(reopened.showNewest() && !reopened.hasNewer && reopened.hasOlder, "newest reset failed")
            for index in 0..<20 { try check(reopened.capture("fresh-\(index)"), "incremental capture failed") }
            let finished = Date()
            print("SQLite performance: \(total) batch imports \(importedAt.timeIntervalSince(start))s; bounded paging + 20 incremental writes \(finished.timeIntervalSince(importedAt))s")
            try check(reopened.items.first?.text == "fresh-19" && reopened.items.count <= HistoryStore.maxPageRows, "recent data or memory bounds invalid")
        }

        test("Long visible previews resolve to full exact bytes, never to shortened text") {
            let f = try Fixture(), store = f.store()
            let exactText = String(repeating: "👩🏽‍💻e\u{301}", count: 600)
            try check(store.capture(exactText), "long clip save failed")
            let displayed = store.items.first!
            try check(displayed.isPreviewOnly && displayed.text.utf8.count < exactText.utf8.count, "display used entire clip")
            try check(HistoryPresentation.resolve(displayed, in: store.items) == nil, "preview could be inserted directly")
            try check(store.resolve(displayed).map { exact($0.text, exactText) && !$0.isPreviewOnly } == true, "full exact value unavailable")
            try check(store.remove(ids: [displayed.id]), "delete preview by ID failed")
            try check(store.resolve(displayed) == nil, "deleted preview still resolved")
        }

        test("Oversized old legacy clip stays durable and is never partially inserted") {
            let f = try Fixture()
            let huge = HistoryItem(id: UUID(), text: String(repeating: "Z", count: HistoryStore.maxClipBytes + 1), capturedAt: Date(timeIntervalSince1970: 10))
            try JSONEncoder().encode([huge]).write(to: f.url)
            let store = f.store()
            try check(store.items.first?.id == huge.id && store.items.first?.isPreviewOnly == true, "large migrated clip lost")
            try check(store.resolve(store.items.first!) == nil && store.lastError != nil, "large clip was partially inserted")
            try check(store.capture("new"), "oversize recovery blocked unrelated saves")
            let reopened = f.store()
            try check(reopened.items.contains { $0.id == huge.id && $0.contentBytes == huge.text.utf8.count }, "large original was not preserved")
        }

        test("Async clipboard snapshot is exact and completes on main without blocking the tap") {
            let f = try Fixture()
            let store = HistoryStore(defaults: f.defaults, fileURL: f.url, deferOpen: true)
            let board = FakeClipboard()
            board.replace(.text("first snapshot"))
            let engine = ClipboardEngine(store: store)
            var result: ClipboardOutcome?
            var callbackOnMain = false
            var output = ""
            engine.pasteAsync(access: true, clipboard: board, insert: { output = $0 }) {
                callbackOnMain = Thread.isMainThread
                result = $0
            }
            try check(output == "first snapshot" && result == nil, "paste blocked on disk")
            board.replace(.text("second snapshot"))
            let deadline = Date().addingTimeInterval(5)
            while result == nil && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            try check(result == .pasted && callbackOnMain && store.items.first?.text == "first snapshot" && board.reads == 1, "async exact snapshot lost")
            var next: ClipboardOutcome?
            engine.pollAsync(access: true, clipboard: board) { next = $0 }
            while next == nil && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            try check(next == .captured && store.items.map(\.text) == ["second snapshot", "first snapshot"], "new copy missed during async save")
        }

        test("Credential scrub removes exact key only and survives reload") {
            let f = try Fixture(), store = f.store()
            let secret = "fixture-key-0123456789"
            try check(store.capture("prefix " + secret) && store.capture(secret) && store.capture("unrelated"), "fixture write")
            try check(store.scrubExactSecret(secret), "scrub failed")
            try check(store.items.map(\.text).contains("prefix " + secret) && store.items.map(\.text).contains("unrelated") && !store.items.map(\.text).contains(secret), "scrub changed unrelated item or kept exact secret")
            let reopened = f.store()
            try check(reopened.reload() && !reopened.items.map(\.text).contains(secret), "secret returned after reload")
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
            try check(catalog.search("", aliases: [:], limit: 2).count <= 2, "blank query flooded emoji grid")
            try check(catalog.search("😀", aliases: [:], limit: 0).isEmpty, "direct emoji ignored zero limit")
            let page1 = catalog.browsePage(offset: 0, limit: 12)
            let page2 = catalog.browsePage(offset: 12, limit: 12)
            try check(page1.count == 12 && page2.count == 12 && Set(page1.map(\.id)).isDisjoint(with: Set(page2.map(\.id))), "emoji page overlap or wrong size")
            try check(catalog.browsePage(offset: catalog.entries.count, limit: 20).isEmpty, "emoji page exceeded catalog bounds")
        }

        print("Clipboard regression tests: \(passed) passed, \(failures.count) failed")
        if !failures.isEmpty { exit(1) }
    }
}
