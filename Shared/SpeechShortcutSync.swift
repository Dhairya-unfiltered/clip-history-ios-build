import Foundation
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif

struct SpeechShortcutSnapshot: Codable {
    let version: Int
    let id: UUID
    let createdAt: Date
    let shortcuts: [SpeechShortcut]
}
enum SpeechShortcutCipher {
    static let lifetime: TimeInterval = 300
    private struct Packet: Codable { let salt: Data; let sealed: Data }
    private static func key(_ secret: String, salt: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(secret.utf8)),
                              salt: salt, info: Data("ClipHistory speech shortcuts v1".utf8), outputByteCount: 32)
    }
    static func seal(_ shortcuts: [SpeechShortcut], secret: String, now: Date = Date()) -> Data? {
        guard !secret.isEmpty, let shortcuts = SpeechShortcutRules.validate(shortcuts) else { return nil }
        let snapshot = SpeechShortcutSnapshot(version: 1, id: UUID(), createdAt: now, shortcuts: shortcuts)
        let salt = Data(UUID().uuidString.utf8)
        guard let encoded = try? JSONEncoder().encode(snapshot),
              let encrypted = try? AES.GCM.seal(encoded, using: key(secret, salt: salt)),
              let sealed = encrypted.combined else { return nil }
        return try? JSONEncoder().encode(Packet(salt: salt, sealed: sealed))
    }
    static func open(_ data: Data, secret: String, now: Date = Date()) -> SpeechShortcutSnapshot? {
        guard !secret.isEmpty, data.count <= 100_000, let packet = try? JSONDecoder().decode(Packet.self, from: data),
              packet.salt.count == 36,
              let box = try? AES.GCM.SealedBox(combined: packet.sealed),
              let clear = try? AES.GCM.open(box, using: key(secret, salt: packet.salt)),
              let snapshot = try? JSONDecoder().decode(SpeechShortcutSnapshot.self, from: clear),
              snapshot.version == 1, snapshot.createdAt <= now, now.timeIntervalSince(snapshot.createdAt) < lifetime,
              SpeechShortcutRules.validate(snapshot.shortcuts) == snapshot.shortcuts else { return nil }
        return snapshot
    }
}

#if canImport(UIKit)
enum SpeechShortcutSync {
    private static let name = UIPasteboard.Name(rawValue: "com.clipboardhistory.private-speech-shortcuts")
    private static let type = "com.clipboardhistory.encrypted-speech-shortcuts"
    /// Dedicated named board only. It may not be shared by all sideload signing
    /// configurations. The UI reports queued, never imported, until keyboard confirms.
    static func send(_ shortcuts: [SpeechShortcut]) -> Bool {
        guard let secret = SarvamKeyStore.load(), let data = SpeechShortcutCipher.seal(shortcuts, secret: secret),
              let board = UIPasteboard(name: name, create: true) else { return false }
        board.setItems([[type: data]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(SpeechShortcutCipher.lifetime)])
        return board.data(forPasteboardType: type) == data
    }
    /// Explicit user import only. Never reads/writes the system general clipboard.
    static func cancelPending() { UIPasteboard.remove(withName: name) }
    static func receive() -> Bool {
        guard let secret = SarvamKeyStore.load(), let board = UIPasteboard(name: name, create: false) else { return false }
        let change = board.changeCount
        guard let data = board.data(forPasteboardType: type), board.changeCount == change else { return false }
        guard let snapshot = SpeechShortcutCipher.open(data, secret: secret),
              board.changeCount == change,
              SpeechShortcutStore.importSnapshot(snapshot.shortcuts, id: snapshot.id, createdAt: snapshot.createdAt) else { return false }
        if board.changeCount == change { UIPasteboard.remove(withName: name) }
        return true
    }
}
#endif
