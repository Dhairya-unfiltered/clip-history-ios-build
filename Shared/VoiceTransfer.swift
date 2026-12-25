import Foundation

/// Short-lived text prepared by the user. No voice audio or ordinary clipboard text is transferred.
struct VoiceTransferPacket: Codable {
    let version: Int
    let created: Date
    let id: UUID
    let text: String

    static let type = "com.clipboardhistory.voice-transcript"
    static let lifetime: TimeInterval = 300
    static let maxBytes = 16384

    static func encode(_ text: String, at date: Date = Date()) -> Data? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= maxBytes else { return nil }
        return try? JSONEncoder().encode(Self(version: 1, created: date, id: UUID(), text: text))
    }

    static func decode(_ data: Data, at date: Date = Date()) -> String? {
        guard data.count <= maxBytes * 6,
              let packet = try? JSONDecoder().decode(Self.self, from: data),
              packet.version == 1,
              packet.created <= date,
              date.timeIntervalSince(packet.created) < lifetime,
              packet.text.utf8.count <= maxBytes,
              !packet.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return packet.text
    }
}

#if canImport(UIKit)
import UIKit

enum VoiceTransfer {
    /// The app creates a typed-only, local transfer. Do not replace the ordinary
    /// Paste action if any ordinary text or URL is present.
    static var hasPending: Bool {
        let board = UIPasteboard.general
        let handled = UserDefaults.standard.object(forKey: "cliphistory-last-voice-transfer-count") as? Int
        return board.changeCount != handled && !board.hasStrings && !board.hasURLs &&
            board.contains(pasteboardTypes: [VoiceTransferPacket.type])
    }

    @discardableResult
    static func send(_ text: String) -> Bool {
        guard let data = VoiceTransferPacket.encode(text) else { return false }
        let board = UIPasteboard.general
        board.setItems(
            [[VoiceTransferPacket.type: data]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(VoiceTransferPacket.lifetime)]
        )
        let change = board.changeCount
        return board.data(forPasteboardType: VoiceTransferPacket.type) == data && board.changeCount == change
    }

    /// Call only as a direct response to a user tapping the voice import button.
    static func take() -> String? {
        let board = UIPasteboard.general
        let change = board.changeCount
        guard board.contains(pasteboardTypes: [VoiceTransferPacket.type]),
              let data = board.data(forPasteboardType: VoiceTransferPacket.type),
              let text = VoiceTransferPacket.decode(data),
              board.changeCount == change else { return nil }
        // Consume by packet ID in local keyboard storage. Do not write to or clear
        // the system clipboard: another app may have copied text meanwhile.
        guard let packet = try? JSONDecoder().decode(VoiceTransferPacket.self, from: data) else { return nil }
        let key = "cliphistory-last-voice-transfer-id"
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: key) != packet.id.uuidString,
              board.changeCount == change else { return nil }
        defaults.set(packet.id.uuidString, forKey: key)
        defaults.set(change, forKey: "cliphistory-last-voice-transfer-count")
        return text
    }
}
#endif
