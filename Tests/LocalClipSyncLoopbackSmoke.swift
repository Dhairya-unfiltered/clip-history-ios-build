import Foundation

@main struct LocalClipSyncLoopbackSmoke {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError("FAIL: " + message) }
        print("PASS: " + message)
    }
    static func wait(_ predicate: () -> Bool, maxSeconds: TimeInterval = 12) {
        let end = Date().addingTimeInterval(maxSeconds)
        while !predicate(), Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        }
    }
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ClipSyncSmoke-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "ClipSyncSmoke-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let history = HistoryStore(defaults: defaults, fileURL: root.appendingPathComponent("history.json"))
        let server = LocalClipSyncServer()
        let client = LocalClipSyncClient()
        defer { client.stop(); server.stop() }
        let pair = LocalClipSyncKeyStore.random()!
        let wrong = LocalClipSyncKeyStore.random()!
        let a = Date().addingTimeInterval(-3)
        var batch = try FloatingCaptureBatch().capturing("A", at: a)
        let original = batch.items[0]
        batch = try batch.capturing("B", at: a.addingTimeInterval(1))
        batch = try batch.capturing("C", at: a.addingTimeInterval(2))
        var offerCount = 0
        var ackCount = 0
        var unavailable = false
        let shortcut = SpeechShortcut(trigger: "email", value: "test@example.invalid")
        let initial = SpeechShortcutSnapshot(id: UUID(), createdAt: Date(), shortcuts: [shortcut])
        var shortcutOffer = initial
        var shortcutAcks = 0
        let shortcutFile = root.appendingPathComponent("keyboard-shortcuts.json")
        server.start(pair: pair, pending: {
            offerCount += 1
            return Array(batch.items.reversed())
        }, acknowledge: { clips in
            ackCount += 1
            batch = batch.acknowledging(clips)
            return true
        }, shortcuts: { shortcutOffer }, shortcutAcknowledged: { _ in shortcutAcks += 1 }, unavailable: { unavailable = true })
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        require(!unavailable, "Loopback listener started")
        var wrongDone: Bool?
        client.pull(pair: wrong, durableImport: { _, finish in
            fatalError("Unauthenticated peer received clips")
        }, completed: { wrongDone = $0 })
        wait { wrongDone != nil }
        require(wrongDone == false && offerCount == 0 && ackCount == 0, "Wrong secret never accesses outbox")
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        var shortcutDone: Bool?
        client.pullShortcuts(pair: wrong, seen: nil, durableImport: { _, _ in fatalError("Unauthenticated shortcut") }, completed: { shortcutDone = $0 })
        wait { shortcutDone != nil }
        require(shortcutDone == false && shortcutAcks == 0, "Wrong secret never gets shortcut")
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        shortcutDone = nil
        client.pullShortcuts(pair: pair, seen: nil, durableImport: { snapshot, finish in
            require(snapshot == initial, "authenticated shortcut snapshot exact")
            finish(false)
        }, completed: { shortcutDone = $0 })
        wait { shortcutDone != nil }
        require(shortcutDone == false && shortcutAcks == 0 && batch.items.count == 3, "Shortcut failed import retains clips")
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        shortcutDone = nil
        client.pullShortcuts(pair: pair, seen: nil, durableImport: { snapshot, finish in
            guard let snapshot else { finish(false); return }
            finish(SpeechShortcutStore.importSnapshot(snapshot.shortcuts, id: snapshot.id, createdAt: snapshot.createdAt, to: shortcutFile))
        }, completed: { shortcutDone = $0 })
        wait { shortcutDone != nil && shortcutAcks == 1 }
        require(shortcutDone == true && ackCount == 0 && batch.items.count == 3, "Durable shortcut ACK never retires clips")
        require((try? SpeechShortcutStore.read(shortcutFile).shortcuts) == [shortcut], "shortcut durable exact")
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        shortcutDone = nil
        client.pullShortcuts(pair: pair, seen: initial.id, durableImport: { snapshot, finish in finish(snapshot == nil) }, completed: { shortcutDone = $0 })
        wait { shortcutDone != nil && shortcutAcks == 2 }
        require(shortcutDone == true && shortcutAcks == 2, "Known revision omitted but acknowledged")
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        var failDone: Bool?
        client.pull(pair: pair, durableImport: { clips, finish in
            require(clips.map(\.text) == ["A", "B", "C"], "One authenticated pull receives A, B, C oldest first")
            finish(false)
        }, completed: { failDone = $0 })
        wait { failDone != nil }
        require(failDone == false && ackCount == 0 && batch.items.count == 3, "Failed import retains all pending clips")
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        var successDone: Bool?
        let later = Date().addingTimeInterval(60)
        client.pull(pair: pair, durableImport: { clips, finish in
            batch = try! batch.capturing("A", at: later)
            history.importHistoryAsync(clips, completion: finish)
        }, completed: { successDone = $0 })
        wait { successDone != nil && ackCount > 0 }
        require(successDone == true && ackCount == 1, "ACK follows actual durable SQLite import")
        require(history.items.map(\.text) == ["C", "B", "A"], "All three clips saved in newest-first keyboard history")
        require(batch.items.count == 1 && batch.items[0].id == original.id && batch.items[0].capturedAt == later, "Recopy in-flight survives old acknowledgement")
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        var finalDone: Bool?
        client.pull(pair: pair, durableImport: { clips, finish in history.importHistoryAsync(clips, completion: finish) },
                    completed: { finalDone = $0 })
        wait { finalDone != nil && ackCount == 2 }
        require(finalDone == true && batch.items.isEmpty && history.items.map(\.text) == ["A", "C", "B"], "Retry drains queue and preserves new recopy order without duplicates")
        print("Local loopback smoke passed.")
    }
}
