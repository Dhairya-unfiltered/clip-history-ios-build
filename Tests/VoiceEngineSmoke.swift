import Foundation
import AVFoundation

@main struct VoiceEngineSmoke {
    static func main() throws {
        guard CommandLine.arguments.count == 4 else { fatalError("usage: voice-test model audio silence") }
        let model = URL(fileURLWithPath: CommandLine.arguments[1])
        let audio = URL(fileURLWithPath: CommandLine.arguments[2])
        let silence = URL(fileURLWithPath: CommandLine.arguments[3])

        do {
            _ = try VoiceSpeechEngine.transcribe(file: silence, model: model, language: .automatic)
            fatalError("Silence must not produce a hallucinated transcript")
        } catch VoiceSpeechEngine.Failure.emptyAudio {
            print("PASS: silence rejected before inference")
        }
        let cancellation = VoiceSpeechEngine.Cancellation()
        cancellation.cancel()
        do {
            _ = try VoiceSpeechEngine.transcribe(file: audio, model: model, language: .automatic, cancellation: cancellation)
            fatalError("Cancelled job must not transcribe")
        } catch VoiceSpeechEngine.Failure.cancelled {
            print("PASS: cancelled inference rejected")
        }
        let english = "Hello, report tomorrow."
        precondition(VoiceSpeechEngine.romanize(english, language: .automatic) == english)
        let hindi = VoiceSpeechEngine.romanize("कल office जाना है", language: .automatic)
        let gujarati = VoiceSpeechEngine.romanize("કાલે office જવું છે", language: .automatic)
        precondition(hindi == "kal office jaana hai", "Expected casual Hinglish spelling")
        precondition(gujarati == "kale office javu chhe", "Expected casual Gujlish spelling")
        let triple = VoiceSpeechEngine.romanize("Café and कल ऑफिस, કાલે મીટિંગ!", language: .automatic)
        precondition(triple == "Café and kal office, kale meeting!", "Preserve Latin, exact mixed script words and punctuation")
        for text in [hindi, gujarati] {
            precondition(text.contains("office"))
            precondition(!text.unicodeScalars.contains {
                (0x0900...0x097F).contains($0.value) || (0x0A80...0x0AFF).contains($0.value)
            })
        }
        print("PASS: Latin transliteration leaves English words present")
        let result: String
        if model.lastPathComponent.contains("tiny") {
            let file = try AVAudioFile(forReading: audio, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: buffer)
            let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
            result = try VoiceSpeechEngine.transcribe(samples: samples, model: model, language: .automatic, compact: true)
        } else {
            let start = Date()
            try VoiceSpeechEngine.prewarm(model: model)
            print("Native cold model readiness: \(Date().timeIntervalSince(start))s")
            precondition(VoiceSpeechEngine.isModelWarm(model))
            let inferenceStart = Date()
            result = try VoiceSpeechEngine.transcribe(file: audio, model: model, language: .automatic)
            print("Native warm automatic inference: \(Date().timeIntervalSince(inferenceStart))s")
            precondition(VoiceSpeechEngine.isModelWarm(model), "App model must remain warm between recordings")
            VoiceSpeechEngine.releaseWarmModel()
            precondition(!VoiceSpeechEngine.isModelWarm(model), "App model must release on exit")
        }
        let lower = result.lowercased()
        print("Synthetic speech result: " + result)
        precondition(lower.trimmingCharacters(in: .punctuationCharacters) == "please send the blue report tomorrow", "Expected exact synthetic words, without repetition")
        print("PASS: real offline Whisper inference on synthetic 16 kHz mono speech")
    }
}
