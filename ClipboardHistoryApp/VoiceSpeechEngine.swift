import AVFoundation
import Foundation
import whisper

enum VoiceLanguage: String, CaseIterable, Identifiable {
    case automatic = "auto", english = "en", hinglish = "hi", gujlish = "gu"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .automatic: return "Auto"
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

    // Native app-only cache. The actual keyboard fallback uses compact=true and
    // always frees its tiny model so ordinary typing does not retain model memory.
    private static let inferenceLock = NSLock()
    private static var cachedModel: (path: String, context: OpaquePointer)?

    private static func makeContext(model: URL, compact: Bool) throws -> OpaquePointer {
        var params = whisper_context_default_params()
        #if os(macOS) || targetEnvironment(simulator)
        params.use_gpu = false
        #else
        params.use_gpu = !compact
        #endif
        guard let context = model.path.withCString({ whisper_init_from_file_with_params($0, params) }) else {
            throw Failure.loadFailed
        }
        return context
    }

    // Call on a background thread while the app opens the voice screen or records.
    // Nothing is recorded or uploaded by prewarming.
    static func prewarm(model: URL, cancellation: Cancellation = Cancellation()) throws {
        inferenceLock.lock()
        defer { inferenceLock.unlock() }
        if cancellation.isCancelled { throw Failure.cancelled }
        _ = try warmContext(model: model, cancellation: cancellation)
    }

    private static func warmContext(model: URL, cancellation: Cancellation) throws -> OpaquePointer {
        if let cachedModel = cachedModel, cachedModel.path == model.path {
            return cachedModel.context
        }
        if let old = cachedModel {
            whisper_free(old.context)
            cachedModel = nil
        }
        let context = try makeContext(model: model, compact: false)
        guard !cancellation.isCancelled else {
            whisper_free(context)
            throw Failure.cancelled
        }
        cachedModel = (path: model.path, context: context)
        return context
    }

    // Call off the main thread. It serializes with outstanding work, and frees
    // the cached high-quality app model when the voice screen is closed.
    static func releaseWarmModel() {
        inferenceLock.lock()
        defer { inferenceLock.unlock() }
        if let cached = cachedModel { whisper_free(cached.context) }
        cachedModel = nil
    }

    // Used by native smoke tests to ensure the warm path is actually reused.
    static func isModelWarm(_ model: URL) -> Bool {
        inferenceLock.lock()
        defer { inferenceLock.unlock() }
        return cachedModel?.path == model.path
    }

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

        let context = compact
            ? try makeContext(model: model, compact: true)
            : try warmContext(model: model, cancellation: cancellation)
        defer { if compact { whisper_free(context) } }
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
        // whisper_full auto-detects language and then transcribes when language
        // is "auto". detect_language=true would return BEFORE transcription.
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

    /// Preserve words already written in Roman/Latin script, including accents,
    /// spelling, names and English. Only transliterate Hindi/Gujarati runs.
    /// A small exact native-word lexicon improves familiar chat spellings, and
    /// ICU provides a non-generative fallback for unknown words.
    static func romanize(_ text: String, language: VoiceLanguage) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"[\u0900-\u0963\u0971-\u097F]+|[\u0A80-\u0AE5\u0AF0-\u0AFF]+"#) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let result = NSMutableString(string: text)
        for match in regex.matches(in: text, range: range).reversed() {
            guard let swiftRange = Range(match.range, in: text) else { continue }
            let word = String(text[swiftRange])
            result.replaceCharacters(in: match.range, with: romanWord(word))
        }
        // Indic sentence marks are not part of the word matches.
        return (result as String).replacingOccurrences(of: "।", with: ".")
            .replacingOccurrences(of: "॥", with: ".")
    }

    private static func romanWord(_ word: String) -> String {
        if let known = casualRomanWords[word] { return known }
        guard var roman = word.applyingTransform(.toLatin, reverse: false) else { return word }
        // ICU scholarly long a is often typed aa in ordinary Hindi/Gujarati
        // chats; retain it, and preserve the other Latin spelling choices.
        roman = roman.replacingOccurrences(of: "ā", with: "aa")
        roman = roman.applyingTransform(.stripDiacritics, reverse: false) ?? roman
        // A bare final consonant usually has no spoken schwa in these languages.
        if let scalar = word.unicodeScalars.last,
           ((0x0915...0x0939).contains(scalar.value) || (0x0A95...0x0AB9).contains(scalar.value)),
           roman.hasSuffix("a"), !roman.hasSuffix("aa") {
            roman.removeLast()
        }
        return roman.isEmpty ? word : roman
    }

    // Exact spelling mappings, not arbitrary text substitution or translation.
    private static let casualRomanWords: [String: String] = [
        "कल":"kal", "आज":"aaj", "अभी":"abhi", "मैं":"main", "में":"mein", "आप":"aap", "तुम":"tum", "हम":"hum",
        "है":"hai", "हैं":"hain", "हूँ":"hoon", "हूं":"hoon", "हां":"haan", "हाँ":"haan", "नहीं":"nahi", "ना":"na",
        "यह":"yeh", "वह":"woh", "ये":"ye", "वो":"wo", "क्या":"kya", "क्यों":"kyun", "कैसे":"kaise", "कब":"kab",
        "कहाँ":"kahan", "कहां":"kahan", "कौन":"kaun", "करना":"karna", "करता":"karta", "करती":"karti", "करो":"karo",
        "कर":"kar", "जाना":"jaana", "जाते":"jaate", "जा":"ja", "आया":"aaya", "आ":"aa", "चलो":"chalo",
        "सकता":"sakta", "सकती":"sakti", "होगा":"hoga", "होगी":"hogi", "ठीक":"theek", "अच्छा":"achha",
        "बहुत":"bahut", "थोड़ा":"thoda", "चाहिए":"chahiye", "रहेगा":"rahega", "रहे":"rahe", "रहा":"raha",
        "रही":"rahi", "वाला":"wala", "वाली":"wali", "मुझे":"mujhe", "मेरा":"mera", "तेरा":"tera", "तुम्हारा":"tumhara",
        "अपना":"apna", "अपने":"apne", "उसको":"usko", "उसने":"usne", "किया":"kiya", "बात":"baat", "बताना":"batana",
        "समझ":"samajh", "पता":"pata", "अगला":"agla", "ऑफिस":"office", "ऑफ़िस":"office", "मीटिंग":"meeting",
        "प्रोजेक्ट":"project", "रिपोर्ट":"report", "टीम":"team", "फोन":"phone", "फ़ोन":"phone", "कॉल":"call",
        "कंपनी":"company", "कम्पनी":"company", "मैसेज":"message", "मेसेज":"message", "प्लान":"plan", "अपडेट":"update",
        "કાલે":"kale", "આજે":"aaje", "અત્યારે":"atyare", "હું":"hu", "તમે":"tame", "તું":"tu", "અમે":"ame", "આપણે":"aapne",
        "છે":"chhe", "છો":"chho", "છું":"chhu", "હા":"ha", "ના":"na", "નહીં":"nahi", "નથી":"nathi",
        "શું":"shu", "કેમ":"kem", "ક્યારે":"kyare", "ક્યાં":"kya", "કોણ":"kon", "કરવું":"karvu", "કરવાનું":"karvanu",
        "કરો":"karo", "કરું":"karu", "કર્યો":"karyo", "કરી":"kari", "કરે":"kare", "જવું":"javu", "જવાનું":"javanu",
        "જવાનો":"javano", "જઈએ":"jaie", "જાઓ":"jao", "ગયો":"gayo", "ગઈ":"gai", "ગયા":"gaya", "આવો":"aavo",
        "સારું":"saru", "સરસ":"saras", "બહુ":"bahu", "ઘણું":"ghanu", "થોડું":"thodu", "જોઈએ":"joie", "મને":"mane",
        "મારી":"mari", "મારું":"maru", "મારો":"maro", "તારી":"tari", "તારું":"taru", "તારો":"taro",
        "બોલો":"bolo", "બોલું":"bolu", "પછી":"pachhi", "પહેલા":"pehla", "હવે":"have", "માટે":"mate", "અને":"ane",
        "પણ":"pan", "તો":"to", "કહે":"kahe", "કહ્યું":"kahyu", "વાત":"vaat", "બસ":"bas", "જેમ":"jem", "એવું":"evu",
        "તમને":"tamne", "તમારું":"tamaru", "આપનો":"aapno", "ઓફિસ":"office", "મીટિંગ":"meeting", "પ્રોજેક્ટ":"project",
        "રિપોર્ટ":"report", "ટીમ":"team", "ફોન":"phone", "કૉલ":"call", "કોલ":"call", "કંપની":"company",
        "મેસેજ":"message", "પ્લાન":"plan", "અપડેટ":"update"
    ]
}
