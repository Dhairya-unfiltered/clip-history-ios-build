import Foundation

@main struct CloudVoiceEnvelopeTests {
    static func main() throws {
        let now = Date()
        let targetURL = URL(string: "wss://ai-gateway.vercel.sh/v4/ai/transcription-model?ai-model-id=microsoft%2Fmai-transcribe-2-streaming")!
        func grant(url: URL? = nil, token: String = "single-use-test", free: Bool = true, expires: Double = 60, limit: Int = 30) -> CloudVoiceGrant {
            CloudVoiceGrant(token: token, url: url ?? targetURL, expiresAt: now.timeIntervalSince1970 + expires, freeOnly: free, maximumAudioSeconds: limit)
        }
        try grant().validate(now: now)
        precondition(grant().protocols == ["ai-gateway-transcription.v1", "ai-gateway-auth.single-use-test"])
        for bad in [grant(free: false), grant(expires: -1), grant(expires: 301), grant(limit: 31),
                    grant(token: "header, injection"), grant(url: URL(string: "wss://evil.example/v4/ai/transcription-model?ai-model-id=microsoft%2Fmai-transcribe-2-streaming")!),
                    grant(url: URL(string: "wss://ai-gateway.vercel.sh/v4/ai/transcription-model?ai-model-id=other%2Fpaid")!)] {
            do { try bad.validate(now: now); fatalError("unsafe grant accepted") }
            catch CloudVoiceError.freeUnavailable {}
        }
        let start = try JSONSerialization.jsonObject(with: Data(CloudVoiceEnvelope.start.utf8)) as! [String: Any]
        precondition(start["type"] as? String == "transcription-stream.start")
        precondition((start["inputAudioFormat"] as? [String: Any])?["rate"] as? Int == 24_000)
        precondition(CloudVoiceEnvelope.parse(#"{"type":"transcript-delta","delta":"hello"}"#) == .intermediate)
        precondition(CloudVoiceEnvelope.parse(#"{"type":"transcript-final","text":"hello"}"#) == .intermediate)
        precondition(CloudVoiceEnvelope.parse(#"{"type":"finish","text":"hello world","segments":[]}"#) == .finish("hello world"))
        precondition(CloudVoiceEnvelope.parse(#"{"type":"finish","text":"partial"}"#) == .invalid)
        precondition(CloudVoiceEnvelope.parse(#"{"type":"error","error":"quota"}"#) == .failed)
        precondition(CloudVoiceEnvelope.parse("not json") == .invalid)
        print("PASS: pinned model, free-only and expiring grant, safe token/host, 24k PCM envelope, partial vs terminal")
    }
}
