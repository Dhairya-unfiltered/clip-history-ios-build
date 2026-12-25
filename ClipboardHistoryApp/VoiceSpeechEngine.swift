import AVFoundation
import Foundation
import whisper

enum VoiceLanguage: String, CaseIterable, Identifiable {
    case english = "en", hinglish = "hi", gujlish = "gu"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .english: return "English"
        case .hinglish: return "Hinglish"
        case .gujlish: return "Gujlish"
        }
    }
}

/// The app owns inference to keep large allocations outside the keyboard extension.
enum VoiceSpeechEngine {
    enum Failure: LocalizedError {
        case missingModel, unreadableAudio, emptyAudio, loadFailed, transcriptionFailed, cancelled
        var errorDescription: String? {
            switch self {
            case .missingModel: return "The offline voice model is missing. Reinstall the complete IPA."
            case .unreadableAudio: return "Couldn't read this recording."
            case .emptyAudio: return "No clear speech detected. Try again."
            case .loadFailed: return "Couldn't load the offline voice model."
            case .transcriptionFailed: return "Couldn't recognize the recording. Try again."
            case .cancelled: return "Recording cancelled."
            }
        }
    }

    final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    }

    private static let inferenceLock = NSLock()

    static func transcribe(file url: URL, model: URL, language: VoiceLanguage,
                           cancellation: Cancellation = Cancellation()) throws -> String {
        if cancellation.isCancelled { throw Failure.cancelled }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.sampleRate == 16000,
              file.processingFormat.channelCount == 1, file.length > 0,
              file.length <= 31 * 16000,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(file.length)) else {
            throw Failure.unreadableAudio
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength >= 5600 else {
            throw Failure.emptyAudio
        }
        let count = Int(buffer.frameLength)
        let samples = Array(UnsafeBufferPointer(start: channel, count: count))
        return try transcribe(samples: samples, model: model, language: language, cancellation: cancellation)
    }

    static func transcribe(samples: [Float], model: URL, language: VoiceLanguage,
                           cancellation: Cancellation = Cancellation(), compact: Bool = false) throws -> String {
        inferenceLock.lock()
        defer { inferenceLock.unlock() }
        if cancellation.isCancelled { throw Failure.cancelled }
        let count = samples.count
        guard count >= 5600 && count <= 31 * 16000 else { throw Failure.emptyAudio }
        let rms = sqrt(samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(count))
        guard rms.isFinite && rms > 0.001 else { throw Failure.emptyAudio }

        var contextParams = whisper_context_default_params()
        // Foreground-only Metal inference for speed. The framework also contains CPU kernels.
        #if os(macOS) || targetEnvironment(simulator)
        contextParams.use_gpu = false
        #else
        contextParams.use_gpu = !compact
        #endif
        guard let context = model.path.withCString({ whisper_init_from_file_with_params($0, contextParams) }) else {
            throw Failure.loadFailed
        }
        defer { whisper_free(context) }
        if cancellation.isCancelled { throw Failure.cancelled }

        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = Int32(max(1, min(compact ? 2 : 4, ProcessInfo.processInfo.activeProcessorCount)))
        // Retain the original encoder context and fallback settings. A reduced audio_ctx
        // caused repeated phrases during the actual tiny-model smoke test.
        params.translate = false
        params.no_context = true
        params.no_timestamps = true
        params.print_realtime = false
        params.print_progress = false
        params.print_timestamps = false
        params.print_special = false
        params.suppress_blank = true
        params.suppress_nst = true
        params.detect_language = false
        params.abort_callback = { pointer in
            guard let pointer = pointer else { return true }
            return Unmanaged<Cancellation>.fromOpaque(pointer).takeUnretainedValue().isCancelled
        }
        params.abort_callback_user_data = Unmanaged.passUnretained(cancellation).toOpaque()
        let status = language.rawValue.withCString { tag in
            params.language = tag
            return samples.withUnsafeBufferPointer { input in
                whisper_full(context, params, input.baseAddress, Int32(input.count))
            }
        }
        if cancellation.isCancelled { throw Failure.cancelled }
        guard status == 0 else { throw Failure.transcriptionFailed }
        var output = ""
        for i in 0..<whisper_full_n_segments(context) {
            if let segment = whisper_full_get_segment_text(context, i) {
                output += String(cString: segment)
            }
        }
        let result = romanize(output.trimmingCharacters(in: .whitespacesAndNewlines), language: language)
        guard !result.isEmpty else { throw Failure.emptyAudio }
        return result
    }

    /// Offline native-to-Latin transliteration. Keep explicit English mode exact.
    /// Mixed-script results may require review; this is not a learned colloquial spellchecker.
    static func romanize(_ text: String, language: VoiceLanguage) -> String {
        guard language != .english else { return text }
        return text.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? text
    }
}
