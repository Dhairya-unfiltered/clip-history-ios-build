import Foundation
import CryptoKit

@main struct LocalClipSyncWireTests {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError("FAIL: " + message) }
        print("PASS: " + message)
    }
    static func main() throws {
        let pair = Data(repeating: 0x31, count: 32)
        let wrongPair = Data(repeating: 0x32, count: 32)
        require(LocalClipPairing.isConnectionContext(LocalClipPairing.connectionMarker, nil, nil), "Setup field at end")
        require(LocalClipPairing.isConnectionContext("ClipHistory ", "connect", nil), "Setup field split at cursor")
        require(LocalClipPairing.isConnectionContext(nil, nil, LocalClipPairing.connectionMarker), "Selected setup field")
        require(!LocalClipPairing.isConnectionContext("Other " + LocalClipPairing.connectionMarker, nil, nil), "Ordinary text does not open setup")
        require(!LocalClipPairing.isConnectionContext(LocalClipPairing.shortcutMarker, nil, nil), "Refresh does not open pairing")
        let token = LocalClipPairing.encode(pair)
        require(LocalClipPairing.decode(token) == pair, "Pairing token round-trips")
        require(LocalClipPairing.decode(token + " ") == nil, "Only exact pairing token format is recognized")
        let chance = Data(repeating: 0x41, count: 32)
        let key = try LocalClipSyncWire.sessionKey(pair: pair, challenge: chance)
        let wrongKey = try LocalClipSyncWire.sessionKey(pair: wrongPair, challenge: chance)
        let replayKey = try LocalClipSyncWire.sessionKey(pair: pair, challenge: Data(repeating: 0x42, count: 32))
        let secret = Data("test clipboard text".utf8)
        let sealed = try LocalClipSyncWire.seal(secret, key: key, role: .batch)
        require(sealed.range(of: secret) == nil, "Clip text not visible in ciphertext")
        let recovered = try LocalClipSyncWire.open(sealed, key: key, role: .batch)
        require(recovered == secret, "Authenticated encryption round trips")
        require((try? LocalClipSyncWire.open(sealed, key: wrongKey, role: .batch)) == nil, "Wrong pairing key fails")
        require((try? LocalClipSyncWire.open(sealed, key: replayKey, role: .batch)) == nil, "New random challenge rejects replay")
        require((try? LocalClipSyncWire.open(sealed, key: key, role: .ack)) == nil, "Role binding rejects batch as acknowledgement")
        var modified = sealed; modified[modified.index(before: modified.endIndex)] ^= 1
        require((try? LocalClipSyncWire.open(modified, key: key, role: .batch)) == nil, "Modified frame rejected")
        let clips = (0..<5).map { HistoryItem(id: UUID(), text: "clip-\($0)", capturedAt: .init()) }
        let (sent, bytes) = try LocalClipSyncWire.offer(clips)
        require(sent == Array(clips.prefix(4)), "Batch count capped at four")
        let roundTrip = try JSONDecoder().decode([HistoryItem].self, from: bytes)
        require(roundTrip == sent, "Stable identities and dates survive transport")
        let escaped = HistoryItem(id: UUID(), text: String(repeating: "\u{0000}", count: LocalClipSyncWire.maxClipBytes), capturedAt: .init())
        let (_, maxBytes) = try LocalClipSyncWire.offer([escaped])
        require(maxBytes.count <= LocalClipSyncWire.maxFrame - 32, "Escaped maximum clip fits frame cap")
        require(!LocalClipSyncWire.validBatch([HistoryItem(id: UUID(), text: token, capturedAt: .init())]), "Pairing credential excluded from batch")
        require(!LocalClipSyncWire.validBatch([clips[0], clips[0]]), "Duplicate identities rejected")
        require(!LocalClipSyncWire.validBatch([HistoryItem(id: UUID(), text: "preview", capturedAt: .init(), previewOnly: true)]), "Preview-only clip rejected")
        let snapshot = SpeechShortcutSnapshot(id: UUID(), createdAt: Date(), shortcuts: [SpeechShortcut(trigger: "email", value: "test@example.invalid")])
        let offered = try LocalClipSyncWire.shortcutOffer(snapshot, seen: nil)
        let box = try LocalClipSyncWire.seal(offered, key: key, role: .shortcutBatch)
        require((try? LocalClipSyncWire.open(box, key: key, role: .batch)) == nil, "Shortcuts cannot masquerade as clips")
        require((try? LocalClipSyncWire.open(box, key: wrongKey, role: .shortcutBatch)) == nil, "Shortcut confidentiality")
        let decoded = try JSONDecoder().decode(LocalClipSyncWire.ShortcutOffer.self, from: offered)
        require(decoded.snapshot == snapshot, "Shortcut snapshot exact")
        let empty = try LocalClipSyncWire.shortcutOffer(snapshot, seen: snapshot.id)
        let decodedEmpty = try JSONDecoder().decode(LocalClipSyncWire.ShortcutOffer.self, from: empty)
        require(decodedEmpty.snapshot == nil, "Known revision skipped")
        require(LocalClipSyncWire.shortcutDigest(empty) != LocalClipSyncWire.shortcutDigest(offered), "ACK bound to exact snapshot")
        print("Local clip wire checks passed.")
    }
}
