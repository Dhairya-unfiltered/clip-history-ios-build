import Foundation
@preconcurrency import CoreML

/// Experimental app-host-only Core ML pipeline. Never instantiate in keyboard extension.
/// Model assets: simple-voice/indic-transcribe-flex-coreml (Indic Open Model License).
/// Model attribution is required in UI before distributing.
@available(iOS 18.0, macOS 15.0, *)
actor IndicFlexEngine {
    enum Failure: LocalizedError {
        case invalidAudio, missingAsset(String), unexpected(String), emptyTranscript
        var errorDescription: String? {
            switch self {
            case .invalidAudio: return "No clear speech or recording exceeds 30 seconds."
            case .missingAsset(let name): return "Offline voice asset missing: \(name)"
            case .unexpected(let name): return "Offline model returned unexpected \(name)."
            case .emptyTranscript: return "No speech could be transcribed."
            }
        }
    }
    struct Output: Sendable {
        let text: String
        let languages: [String]
        let languageProbability: [Double]
        let needsReview: Bool
        let completedWindows: Int
        let totalWindows: Int
    }
    let frontend: MLModel, encoder: MLModel, fill: MLModel, step: MLModel, prompt: MLModel
    let vocab: [String: String], ids: [String: Int]
    init(directory: URL) throws {
        func load(_ name: String, _ units: MLComputeUnits, function: String? = nil) throws -> MLModel {
            let url = directory.appendingPathComponent(name + ".mlmodelc", isDirectory: true)
            guard FileManager.default.fileExists(atPath: url.path) else { throw Failure.missingAsset(name) }
            let cfg = MLModelConfiguration()
            cfg.computeUnits = units
            if let function { cfg.functionName = function }
            return try MLModel(contentsOf: url, configuration: cfg)
        }
        frontend = try load("Preprocessor", .cpuOnly)
        // CPU/GPU is deliberately supported for machines whose ANE cannot execute per-block int4 weights.
        encoder = try load("EncoderInt4", .cpuAndGPU)
        fill = try load("DecoderKV", .cpuAndNeuralEngine, function: "fill")
        prompt = try load("DecoderKV", .cpuAndNeuralEngine, function: "prompt")
        step = try load("DecoderKV", .cpuAndNeuralEngine, function: "step")
        vocab = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: directory.appendingPathComponent("vocab.json")))
        var lookup: [String: Int] = [:]
        for (index, piece) in vocab { if let i = Int(index) { lookup[piece] = i } }
        ids = lookup
    }
    private func array(_ shape: [Int], _ type: MLMultiArrayDataType, value: Double = 0) throws -> MLMultiArray {
        let out = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: type)
        for i in 0..<out.count { out[i] = NSNumber(value: value) }
        return out
    }
    private func features(_ vals: [String: MLMultiArray]) throws -> MLDictionaryFeatureProvider {
        try MLDictionaryFeatureProvider(dictionary: vals.mapValues { MLFeatureValue(multiArray: $0) })
    }
    private func require(_ output: MLFeatureProvider, _ key: String) throws -> MLMultiArray {
        guard let v = output.featureValue(for: key)?.multiArrayValue else { throw Failure.unexpected(key) }
        return v
    }
    private func tag(_ code: String) throws -> Int {
        guard let id = ids["<|\(code)|>"] ?? ids["▁<|\(code)|>"] else { throw Failure.unexpected("language tag \(code)") }
        return id
    }
    private func argmax(_ a: MLMultiArray) -> Int {
        var best = 0
        for i in 1..<a.count where a[i].doubleValue > a[best].doubleValue { best = i }
        return best
    }

    /// Input is finite mono 16 kHz samples. Per-window LID constrained to English, Hindi, Gujarati.
    /// Explicit override optional only for benchmark and fallback; normal use is automatic.
    func transcribe(samples: [Float], language: String? = nil, progress: @Sendable (Double) -> Void = { _ in }) throws -> Output {
        let peak = samples.reduce(Float(0), { max($0, abs($1)) })
        guard samples.count >= 5600, samples.count <= 480000, samples.allSatisfy({ $0.isFinite }),
              peak >= 0.006 else { throw Failure.invalidAudio }
        var start = 0, parts: [String] = [], languages: [String] = [], probabilities: [Double] = []
        var windows = 0, completed = 0
        progress(0)
        while start < samples.count {
            try Task.checkCancellation()
            var end = min(start + 240000, samples.count)
            // For a 30s utterance, cut at a genuine quiet pause nearest the 15s boundary.
            if end < samples.count {
                let lo = start + 160000
                var quietEnergy = Float.greatestFiniteMagnitude
                var cut = end
                for pos in stride(from: lo, to: end - 3200, by: 1600) {
                    let e = samples[pos..<pos+3200].reduce(Float(0)) { $0 + $1*$1 } / 3200
                    if e < quietEnergy { quietEnergy = e; cut = pos + 1600 }
                }
                if quietEnergy < peak*peak*0.0004 { end = cut }
            }
            let part = Array(samples[start..<end])
            let localPeak = part.reduce(Float(0)) { max($0, abs($1)) }
            if localPeak >= 0.006 && part.count >= 1600 {
                windows += 1
                let result = try window(part, language: language)
                if !result.0.isEmpty { parts.append(result.0); languages.append(result.1); probabilities.append(result.2) }
                if result.3 { completed += 1 }
            }
            start = end
            progress(Double(start)/Double(samples.count))
        }
        let text = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.emptyTranscript }
        return Output(text: text, languages: languages, languageProbability: probabilities, needsReview: true, completedWindows: completed, totalWindows: windows)
    }

    private func window(_ samples: [Float], language: String?) throws -> (String, String, Double, Bool) {
        let signal = try array([1,240000], .float32)
        for (i,s) in samples.enumerated() { signal[i] = NSNumber(value: min(1,max(-1,s))) }
        let length = try array([1], .int32, value: Double(samples.count))
        let pre = try frontend.prediction(from: features(["audio_signal":signal,"audio_length":length]))
        let enc = try encoder.prediction(from: features(["features": try require(pre,"processed"), "features_length":try require(pre,"processed_length")]))
        let context = try require(enc,"encoder")
        let n = min(188,max(1,try require(enc,"encoder_length")[0].intValue))
        let cross = try array([1,1,1,188], .float16, value: -10000)
        for i in 0..<n { cross[i] = 0 }
        let state = step.makeState()
        // Normalize dtype and preserve CoreML layout via indexed reads, not raw dense buffer assumptions.
        let halfContext = try array([1,1024,188], .float16)
        for d in 0..<1024 { for t in 0..<188 {
            let index = [0,d,t].map { NSNumber(value:$0) }
            halfContext[index] = context[index]
        }}
        _ = try fill.prediction(from: features(["encoder":halfContext]), using: state)
        let position = try array([1,256,1], .float16)
        let selfMask = try array([1,1,1,256], .float16, value: -10000)
        let token = try array([1,1], .int32)
        func feed(_ id: Int, at i: Int) throws -> MLMultiArray {
            try Task.checkCancellation()
            token[0] = NSNumber(value:id)
            if i > 0 { position[i-1] = 0 }
            position[i] = 1
            selfMask[i] = 0
            let output = try step.prediction(from: features(["input_id":token,"position":position,"self_mask":selfMask,"cross_mask":cross]), using:state)
            return try require(output,"logits")
        }
        let prefix = [7,4,18]
        for i in 0..<2 { _ = try feed(prefix[i],at:i) }
        let lid = try feed(prefix[2],at:2)
        let candidates = try ["en","hi","gu"].map { ($0, try tag($0)) }
        let maximum = candidates.map { lid[$0.1].doubleValue }.max() ?? 0
        let values = candidates.map { exp(lid[$0.1].doubleValue - maximum) }
        let bestIndex = values.indices.max(by:{values[$0]<values[$1]}) ?? 0
        let selected = language ?? candidates[bestIndex].0
        let probability = values[bestIndex]/values.reduce(0,+)
        let chosen = try tag(selected)
        // Explicit Latin romanized mode for Hindi and Gujarati, native script for English (Latin).
        let remaining = [chosen,chosen,5,9,selected=="en" ? 11 : 10,13,15]
        var logits = lid
        for (i,id) in remaining.enumerated() { logits = try feed(id,at:i+3) }
        var generated: [String] = []
        var reachedEOS = false
        for i in 10..<255 {
            let next = argmax(logits)
            if next == 3 { reachedEOS = true; break }
            if let piece=vocab[String(next)], !piece.hasPrefix("<|") { generated.append(piece) }
            logits = try feed(next,at:i)
        }
        let decoded = generated.joined().replacingOccurrences(of:"▁",with:" ").trimmingCharacters(in:.whitespacesAndNewlines)
        return (decoded,selected,probability,reachedEOS)
    }
}

/// Cache only in the foreground containing app. The keyboard never links or loads this engine.
/// The caller must supply verified pinned assets; no download or implicit fallback occurs here.
@available(iOS 18.0, macOS 15.0, *)
actor IndicFlexService {
    enum Phase: Sendable { case preparing, transcribing(Double) }
    private var engine: IndicFlexEngine?
    private var directory: URL?
    func transcribe(samples: [Float], directory: URL,
                    progress: @escaping @Sendable (Phase) -> Void) async throws -> IndicFlexEngine.Output {
        progress(.preparing)
        try prepare(directory: directory)
        guard let engine else { throw IndicFlexEngine.Failure.unexpected(" model readiness") }
        progress(.transcribing(0))
        let output = try await engine.transcribe(samples: samples) { fraction in
            progress(.transcribing(fraction))
        }
        try Task.checkCancellation()
        return output
    }
    func prepare(directory: URL) throws {
        try Task.checkCancellation()
        if engine == nil || self.directory != directory {
            let ready = try IndicFlexEngine(directory: directory)
            try Task.checkCancellation()
            engine = ready
            self.directory = directory
        }
    }
    func release() { engine = nil; directory = nil }
}
