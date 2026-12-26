import Foundation

@main struct SarvamVoiceEnvelopeTests {
    static func main() throws {
        precondition(SarvamEnvelope.url.host == "api.sarvam.ai")
        precondition(SarvamEnvelope.url.query?.contains("sample_rate=16000") == true)
        precondition(SarvamEnvelope.url.query?.contains("mode=translit") == true)
        precondition(SarvamEnvelope.url.query?.contains("endpointing=manual") == true)
        let pcm = Data([0,1,2,3])
        let wire = try JSONSerialization.jsonObject(with: Data(SarvamEnvelope.audio(pcm).utf8)) as! [String: String]
        precondition(wire["event"] == "audio_input" && Data(base64Encoded: wire["audio"]!) == pcm)
        precondition(SarvamEnvelope.parse(#"{"event":"session.begin","request_id":"x"}"#) == .begin("x"))
        precondition(SarvamEnvelope.parse(#"{"event":"transcript.final","text":"rough"}"#) == .intermediate)
        precondition(SarvamEnvelope.parse(#"{"event":"dictation.final","utterance_idx":0,"text":"kal meeting hai","degraded":null}"#) == .final("kal meeting hai"))
        precondition(SarvamEnvelope.parse(#"{"event":"dictation.final","utterance_idx":0,"text":"rough","degraded":"llm_timeout"}"#) == .invalid)
        precondition(SarvamEnvelope.parse(#"{"event":"dictation.final","utterance_idx":1,"text":"bad"}"#) == .invalid)
        precondition(SarvamEnvelope.parse(#"{"event":"session.end","request_id":"x","total_utterances":1}"#) == .end("x", 1))
        precondition(SarvamEnvelope.parse(#"{"event":"error","code":"audio_lost"}"#) == .failed)
        precondition(SarvamEnvelope.parse(#"{"event":"error","code":"insufficient_quota_error"}"#) == .quota)
        precondition(SarvamEnvelope.parse(#"{"event":"error","code":"invalid_api_key"}"#) == .auth)
        precondition(SarvamEnvelope.parse(#"{"event":"error","code":"rate_limit_exceeded"}"#) == .rateLimit)
        precondition(!SarvamKeyStore.valid("short") && !SarvamKeyStore.valid("abc\r\n123456") && SarvamKeyStore.valid("fixture-123456"))
        print("PASS: Sarvam 16k manual wire, safe header shape, final transcript and degraded/incomplete errors")
    }
}
