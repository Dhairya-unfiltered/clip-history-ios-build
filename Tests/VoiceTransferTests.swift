import Foundation

@main struct VoiceTransferTests {
    static func main() {
        let now = Date(timeIntervalSince1970: 123456)
        let samples = ["I'll come tomorrow.", "Kal office jaana hai.", "Kale office javanu chhe.", "A café 👋\n— exact."]
        for text in samples {
            let data = VoiceTransferPacket.encode(text, at: now)!
            precondition(VoiceTransferPacket.decode(data, at: now) == text)
            precondition(VoiceTransferPacket.decode(data, at: now.addingTimeInterval(299)) == text)
            precondition(VoiceTransferPacket.decode(data, at: now.addingTimeInterval(300)) == nil)
            precondition(VoiceTransferPacket.decode(data, at: now.addingTimeInterval(-1)) == nil)
        }
        precondition(VoiceTransferPacket.encode("", at: now) == nil)
        precondition(VoiceTransferPacket.encode("  \n", at: now) == nil)
        precondition(VoiceTransferPacket.encode(String(repeating: "a", count: 16385), at: now) == nil)
        precondition(VoiceTransferPacket.decode(Data([0xff, 0x1]), at: now) == nil)
        print("Voice transfer: all checks passed")
    }
}
