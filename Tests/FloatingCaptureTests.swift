import Foundation

@main struct FloatingCaptureTests {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError("FAIL: \(message)") }
        print("PASS: \(message)")
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FloatingCaptureTests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "FloatingCaptureTests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let url = root.appendingPathComponent("floating.json")
        let store = FloatingCaptureStore(defaults: defaults, fileURL: url)
        var batch = FloatingCaptureBatch()
        batch = try batch.capturing("é")
        let first = batch.items[0].id
        batch = try batch.capturing("e\u{301}")
        require(batch.items.count == 2, "Canonically equivalent but distinct UTF-8 clips remain distinct")
        batch = try batch.capturing("é")
        require(batch.items[0].id == first && batch.items.count == 2, "Re-copy preserves exact identity and moves to front")
        require(batch.items[0].text.utf8.elementsEqual("é".utf8), "Text bytes remain exact")
        try store.save(batch)
        require(store.load().batch == batch, "Atomic session reload matches")
        require(defaults.object(forKey: FloatingCaptureStore.sessionKey) == nil, "No session payload stored in UserDefaults")

        // An acknowledged snapshot must not discard copies made after the request.
        let oldSent = batch.items
        let recopyAt = Date().addingTimeInterval(60)
        var concurrent = try batch.capturing("é", at: recopyAt)
        concurrent = try concurrent.capturing("new while syncing")
        let pending = concurrent.acknowledging(oldSent)
        require(pending.items.count == 2 && pending.items.contains { $0.text == "new while syncing" },
                "Acknowledgement preserves newer copies")
        require(pending.items.contains { $0.id == first && $0.capturedAt == recopyAt },
                "Recopy retains identity but newer date is not acknowledged")
        require(pending.acknowledging(oldSent) == pending, "Duplicate acknowledgement is idempotent")
        let drained = batch.acknowledging(batch.items)
        require(drained.items.isEmpty, "Exact successfully imported batch retires")
        try store.save(pending)
        require(store.load().batch == pending, "Remaining outbox persists after acknowledgement")
        try store.save(batch)

        let pairing = LocalClipPairing.encode(Data(repeating: 0x24, count: 32))
        let localHistory = HistoryStore(defaults: defaults, fileURL: root.appendingPathComponent("history.json"))
        require(localHistory.capture(pairing) && localHistory.items.isEmpty, "Pairing token never enters keyboard history")
        require(localHistory.importHistory([HistoryItem(id: UUID(), text: pairing, capturedAt: Date())]) &&
                localHistory.items.isEmpty, "Imported pairing token never enters keyboard history")

        var full = FloatingCaptureBatch()
        for i in 0..<FloatingCaptureBatch.maximumItems { full = try full.capturing("clip-\(i)") }
        do {
            _ = try full.capturing("new clip")
            fatalError("Expected item limit rejection")
        } catch FloatingCaptureBatch.Limit.tooManyItems {
            require(full.items.count == FloatingCaptureBatch.maximumItems, "Count limit rejects new clip without changing prior items")
        }
        let recopy = try full.capturing("clip-0")
        require(recopy.items.count == FloatingCaptureBatch.maximumItems && recopy.items.first?.text == "clip-0", "Full batch can still reorder an exact existing clip")
        do {
            _ = try batch.capturing(String(repeating: "x", count: FloatingCaptureBatch.maximumItemBytes + 1))
            fatalError("Expected single clip limit rejection")
        } catch FloatingCaptureBatch.Limit.itemTooLarge {
            require(batch.items.count == 2, "Oversized single clip rejected without truncation")
        }
        var rawFull = FloatingCaptureBatch()
        let body = String(repeating: "a", count: FloatingCaptureBatch.maximumItemBytes - 1)
        for i in 0..<8 { rawFull = try rawFull.capturing("\(i)" + body) }
        require(rawFull.limitProblem == nil, "Exact UTF-8 total limit is inclusive")
        do {
            _ = try rawFull.capturing("overflow")
            fatalError("Expected raw budget rejection")
        } catch FloatingCaptureBatch.Limit.totalTooLarge {
            require(rawFull.items.count == 8, "Total bytes reject without losing existing clips")
        }

        var escaped = FloatingCaptureBatch()
        let escapedBody = String(repeating: "\u{0000}", count: FloatingCaptureBatch.maximumItemBytes - 1)
        for i in 0..<8 { escaped = try escaped.capturing("\(i)" + escapedBody) }
        require(escaped.persistedLimitProblem == .encodedTooLarge, "Escaped Unicode/controls obey actual encoded-size cap")
        do {
            try store.save(escaped)
            fatalError("Expected encoded budget rejection")
        } catch FloatingCaptureBatch.Limit.encodedTooLarge {
            require(store.load().batch == batch, "Failed encoded save leaves prior durable batch intact")
        }

        let legacyURL = root.appendingPathComponent("legacy.json")
        let legacyStore = FloatingCaptureStore(defaults: defaults, fileURL: legacyURL)
        defaults.set(try JSONEncoder().encode(batch.items), forKey: FloatingCaptureStore.sessionKey)
        defaults.set(true, forKey: FloatingCaptureStore.transferKey)
        let migrated = legacyStore.load()
        require(migrated.batch?.items == batch.items && migrated.batch?.transferPrepared == true, "Legacy items and prepared-transfer flag migrate")
        require(defaults.object(forKey: FloatingCaptureStore.sessionKey) == nil, "Legacy bytes removed only after valid replacement")
        require(FileManager.default.fileExists(atPath: legacyURL.path), "Migrated data exists as private file")
        let oversize = HistoryItem(id: UUID(), text: String(repeating: "x", count: FloatingCaptureBatch.maximumItemBytes + 1), capturedAt: Date())
        defaults.set(try JSONEncoder().encode([oversize]), forKey: FloatingCaptureStore.sessionKey)
        let recovery = FloatingCaptureStore(defaults: defaults, fileURL: root.appendingPathComponent("recovery.json"))
        let recovered = recovery.load()
        require(recovered.batch?.items == [oversize] && recovered.notice != nil, "Previously oversized legacy clip is preserved and flagged")
        let removed = recovered.batch!.removing([oversize.id])
        try recovery.save(removed, allowRecovery: true)
        require(recovery.load().batch?.items.isEmpty == true, "Explicit removal recovers an oversized batch")

        let corruptURL = root.appendingPathComponent("corrupt.json")
        let corrupt = Data([0x01, 0x02, 0xff])
        try corrupt.write(to: corruptURL)
        let corruptStore = FloatingCaptureStore(defaults: defaults, fileURL: corruptURL)
        require(corruptStore.load().batch == nil, "Corrupt data is not presented as an empty valid session")
        let after = try Data(contentsOf: corruptURL)
        require(after == corrupt, "Corrupt original bytes stay untouched on read")
        try corruptStore.save(FloatingCaptureBatch())
        require(corruptStore.load().batch?.items.isEmpty == true, "Explicit clear creates valid empty replacement")

        let obstruction = root.appendingPathComponent("blocked-parent")
        try Data([1]).write(to: obstruction)
        let blockedURL = obstruction.appendingPathComponent("floating.json")
        defaults.set(try JSONEncoder().encode(batch.items), forKey: FloatingCaptureStore.sessionKey)
        let blocked = FloatingCaptureStore(defaults: defaults, fileURL: blockedURL)
        let loaded = blocked.load()
        require(loaded.batch?.items == batch.items && loaded.notice != nil, "Failed migration leaves prior clips readable")
        require(defaults.data(forKey: FloatingCaptureStore.sessionKey) != nil, "Failed migration keeps original UserDefaults")
        print("Floating capture checks passed.")
    }
}