import Foundation
import AVFoundation

@main struct VoiceEngineSmoke {
    static func main() throws {
        guard CommandLine.arguments.count == 4 else { fatalError("usage: voice-test model audio silence") }
        let model = URL(fileURLWithPath: CommandLine.arguments[1])
        let audio = URL(fileURLWithPath: CommandLine.arguments[2])
        let silence = URL(fileURLWithPath: CommandLine.arguments[3])

        do {
            _ = try VoiceSpeechEngine.transcribe(file: silence, model: model, language: .english)
            fatalError("Silence must not produce a hallucinated transcript")
        } catch VoiceSpeechEngine.Failure.emptyAudio {
            print("PASS: silence rejected before inference")
        }
        let cancellation = VoiceSpeechEngine.Cancellation()
        cancellation.cancel()
        do {
            _ = try VoiceSpeechEngine.transcribe(file: audio, model: model, language: .english, cancellation: cancellation)
            fatalError("Cancelled job must not transcribe")
        } catch VoiceSpeechEngine.Failure.cancelled {
            print("PASS: cancelled inference rejected")
        }
        let english = "Hello, report tomorrow."
        precondition(VoiceSpeechEngine.romanize(english, language: .english) == english)
        let hindi = VoiceSpeechEngine.romanize("कल office जाना है", language: .hinglish)
        let gujarati = VoiceSpeechEngine.romanize("કાલે office જવું છે", language: .gujlish)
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
            result = try VoiceSpeechEngine.transcribe(samples: samples, model: model, language: .english, compact: true)
        } else {
            result = try VoiceSpeechEngine.transcribe(file: audio, model: model, language: .english)
        }
        let lower = result.lowercased()
        print("Synthetic speech result: " + result)
        precondition(lower.trimmingCharacters(in: .punctuationCharacters) == "please send the blue report tomorrow", "Expected exact synthetic words, without repetition")
        print("PASS: real offline Whisper inference on synthetic 16 kHz mono speech")
    }
}
