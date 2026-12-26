import Foundation

/// Verified against official Sarvam Dictate v2 manual stream schema. User-owned BYOK only.
enum SarvamEnvelope {
    static let url = URL(string: "wss://api.sarvam.ai/v2/dictate/ws?language_code=auto&mode=translit&model=dictate-v1&endpointing=manual&stream_type=fast&encoding=linear16&sample_rate=16000")!
    static let speechStart = #"{"event":"speech_start"}"#
    static let speechEnd = #"{"event":"speech_end"}"#
    static let stop = #"{"event":"end"}"#
    static func audio(_ pcm: Data) -> String {
        #"{"event":"audio_input","audio":""# + pcm.base64EncodedString() + #""}"#
    }
    enum Event: Equatable { case begin(String), intermediate, final(String), end(String, Int?), failed, auth, quota, rateLimit, invalid, ignored }
    static func parse(_ message: String) -> Event {
        guard message.utf8.count <= 131_072, let data = message.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["event"] as? String else { return .invalid }
        switch type {
        case "session.begin":
            guard let id = obj["request_id"] as? String, !id.isEmpty else { return .invalid }
            return .begin(id)
        case "transcript.partial", "transcript.final": return .intermediate
        case "error":
            let code = obj["code"] as? String ?? ""
            switch code {
            case "insufficient_quota_error", "insufficient_quota", "quota_exceeded": return .quota
            case "authentication_error", "invalid_api_key", "unauthorized", "invalid_subscription_key": return .auth
            case "rate_limit_error", "rate_limit_exceeded": return .rateLimit
            default: return .failed
            }
        case "dictation.final":
            guard (obj["degraded"] == nil || obj["degraded"] is NSNull),
                  obj["utterance_idx"] as? Int == 0,
                  let text = obj["text"] as? String, text.utf8.count <= 65_536 else { return .invalid }
            return .final(text.trimmingCharacters(in: .whitespacesAndNewlines))
        case "session.end":
            guard let id = obj["request_id"] as? String else { return .invalid }
            return .end(id, obj["total_utterances"] as? Int)
        default: return .ignored
        }
    }
}

enum SarvamVoiceError: LocalizedError {
    case consentRequired, unavailable, auth, quota, rateLimit, network, overloaded, timeout, incomplete, empty, limit
    var errorDescription: String? {
        switch self {
        case .consentRequired: return "Choose Sarvam voice and confirm before recording."
        case .unavailable: return "Sarvam could not finish. Tap the mic to retry."
        case .auth: return "Sarvam rejected your API key. Replace it in setup."
        case .quota: return "Sarvam credits exhausted. Check Billing, then retry or replace your key."
        case .rateLimit: return "Sarvam rate limit reached. Try again shortly."
        case .network: return "Sarvam voice connection failed. Nothing inserted."
        case .overloaded: return "Network too slow for live voice. Nothing inserted."
        case .timeout: return "Sarvam voice timed out. Nothing inserted."
        case .incomplete: return "Sarvam voice ended without a complete transcript. Nothing inserted."
        case .empty: return "No clear speech detected. Try again."
        case .limit: return "30-second session limit reached. Start a shorter recording."
        }
    }
}

/// All methods and callbacks run on main. URLSession delegate queue is main.
/// Sessions exist only for an explicit user tap; no retry, no background capture.
/// No local files, logs or persistent credential/transcript retention in transport.
final class SarvamVoiceStream: NSObject, URLSessionWebSocketDelegate {
    private enum State { case idle, connecting, ready, finishing, closed }
    private var state: State = .idle
    private var generation = UUID()
    private var socket: URLSessionWebSocketTask?
    private var session: URLSession?
    private var setup: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var timer: Timer?
    private var queue = [Data]()
    private var queuedBytes = 0
    private var totalBytes = 0
    private let byteLimit = 30 * 16_000 * 2
    private var requestID: String?
    private var finalText: String?
    private var stopSent = false
    private var readyCallback: (() -> Void)?
    private var completion: ((Result<String, Error>) -> Void)?

    func start(explicitConsent: Bool, key: String,
               onReady: @escaping () -> Void, completion: @escaping (Result<String, Error>) -> Void) {
        guard state == .idle else { return }
        guard explicitConsent else { completion(.failure(SarvamVoiceError.consentRequired)); return }
        guard SarvamKeyStore.valid(key) else { completion(.failure(SarvamVoiceError.unavailable)); return }
        self.readyCallback = onReady
        self.completion = completion
        generation = UUID()
        state = .connecting
        deadline(8, id: generation)
        var request = URLRequest(url: SarvamEnvelope.url)
        request.setValue(key, forHTTPHeaderField: "api-subscription-key")
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        self.session = session
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 131_072
        self.socket = socket
        socket.resume()
    }

    // Send only raw, signed little-endian 16 kHz mono PCM. Bounded queue:
    // if network falls behind one second we fail rather than drop speech.
    func append(_ pcm: Data) {
        guard state == .ready else { return }
        guard !pcm.isEmpty, pcm.count % 2 == 0, pcm.count <= 16_000,
              totalBytes + pcm.count <= byteLimit else { fail(.limit); return }
        guard queuedBytes + pcm.count <= 32_000 else { fail(.overloaded); return }
        totalBytes += pcm.count
        queuedBytes += pcm.count
        queue.append(pcm)
        pump()
    }

    /// Explicit user Stop; send speech_end/end only after every pending byte has left.
    func stop() {
        guard state == .ready else { cancel(); return }
        guard totalBytes >= 11_200 else { fail(.empty); return }
        state = .finishing
        deadline(12, id: generation)
        pump()
    }
    func cancel() { close(); completion = nil; readyCallback = nil }

    private func deadline(_ seconds: TimeInterval, id: UUID) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            guard let self, self.generation == id else { return }
            self.fail(.timeout)
        }
    }
    private func pump() {
        guard writer == nil, let socket, state == .ready || state == .finishing else { return }
        let id = generation
        writer = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                while self.generation == id, !self.queue.isEmpty {
                    let next = self.queue.removeFirst()
                    try await socket.send(.string(SarvamEnvelope.audio(next)))
                    guard self.generation == id else { return }
                    self.queuedBytes -= next.count
                }
                guard self.generation == id else { return }
                if self.state == .finishing && !self.stopSent {
                    // Mark before await: a fast terminal finish can arrive while send is resuming.
                    try await socket.send(.string(SarvamEnvelope.speechEnd))
                    guard self.generation == id else { return }
                    self.stopSent = true
                    try await socket.send(.string(SarvamEnvelope.stop))
                }
                if self.generation == id { self.writer = nil }
            } catch {
                if self.generation == id { self.fail(.network) }
            }
        }
    }
    private func read(_ active: URLSessionWebSocketTask) {
        let id = generation
        reader = Task { @MainActor [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await active.receive()
                    guard let self, self.generation == id else { return }
                    guard case .string(let text) = message else { self.fail(.incomplete); return }
                    switch SarvamEnvelope.parse(text) {
                    case .intermediate, .ignored: continue
                    case .failed: self.fail(.unavailable); return
                    case .auth: self.fail(.auth); return
                    case .quota: self.fail(.quota); return
                    case .rateLimit: self.fail(.rateLimit); return
                    case .invalid: self.fail(.incomplete); return
                    case .begin(let requestID):
                        guard self.state == .connecting, self.requestID == nil else { self.fail(.incomplete); return }
                        self.requestID = requestID
                        try await active.send(.string(SarvamEnvelope.speechStart))
                        guard self.generation == id, self.state == .connecting else { return }
                        self.state = .ready
                        self.deadline(40, id: id)
                        let callback = self.readyCallback
                        self.readyCallback = nil
                        callback?()
                    case .final(let text):
                        guard self.state == .finishing, self.finalText == nil else { self.fail(.incomplete); return }
                        self.finalText = text
                    case .end(let requestID, let count):
                        guard self.state == .finishing, self.stopSent, self.requestID == requestID,
                              count == nil || count == 1, let final = self.finalText else { self.fail(.incomplete); return }
                        guard !final.isEmpty else { self.fail(.empty); return }
                        self.finish(.success(final)); return
                    }
                }
            } catch {
                if let self, self.generation == id { self.fail(.network) }
            }
        }
    }
    private func fail(_ error: SarvamVoiceError) { finish(.failure(error)) }
    private func finish(_ result: Result<String, Error>) {
        let callback = completion
        if case .success = result { close(success: true) } else { close() }
        completion = nil; readyCallback = nil
        callback?(result)
    }
    private func close(success: Bool = false) {
        generation = UUID()
        state = .closed
        timer?.invalidate(); timer = nil
        setup?.cancel(); setup = nil
        reader?.cancel(); reader = nil
        writer?.cancel(); writer = nil
        socket?.cancel(with: success ? .normalClosure : .goingAway, reason: nil); socket = nil
        session?.invalidateAndCancel(); session = nil
        queue.removeAll(keepingCapacity: false); queuedBytes = 0
        totalBytes = 0
        finalText = nil; requestID = nil
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocolName: String?) {
        guard socket === webSocketTask, state == .connecting else { return }
        read(webSocketTask) // Wait for session.begin, not merely the HTTP upgrade.
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        if socket === webSocketTask { fail(.incomplete) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if socket === task, error != nil {
            let status = (task.response as? HTTPURLResponse)?.statusCode
            switch status ?? 0 {
            case 401, 403: fail(.auth)
            case 402: fail(.quota)
            case 429: fail(.rateLimit)
            default: fail(.network)
            }
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never allow an ephemeral bearer token to follow a redirect.
        completionHandler(nil)
    }
}
