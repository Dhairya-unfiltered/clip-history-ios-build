import Foundation

/// Protocol verified against @ai-sdk/gateway 4.0.180 and @ai-sdk/provider-utils 5.0.99.
/// Opt-in only; caller must obtain this model-bound, single-use grant from an
/// authenticated relay that enforces free-only team, no billing and hard quota.
/// There is deliberately no default relay, endpoint credential or paid fallback.
struct CloudVoiceGrant: Decodable {
    let token: String
    let url: URL
    let expiresAt: Double // Unix seconds
    let freeOnly: Bool
    let maximumAudioSeconds: Int
    static let model = "microsoft/mai-transcribe-2-streaming"
    static let consentText = "Cloud voice sends microphone audio to Vercel AI Gateway and Microsoft for transcription. Only use available free credits. Audio is sent while you speak."

    func validate(now: Date = Date()) throws {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_`|~")
        guard freeOnly, maximumAudioSeconds > 0, maximumAudioSeconds <= 30,
              expiresAt > now.timeIntervalSince1970 + 2, expiresAt <= now.timeIntervalSince1970 + 300,
              !token.isEmpty, token.utf8.count <= 4096, token.unicodeScalars.allSatisfy(allowed.contains),
              components?.scheme == "wss", components?.host == "ai-gateway.vercel.sh",
              components?.port == nil, components?.user == nil, components?.password == nil,
              components?.fragment == nil, components?.path == "/v4/ai/transcription-model",
              components?.queryItems?.count == 1,
              components?.queryItems?.first?.name == "ai-model-id",
              components?.queryItems?.first?.value == Self.model else {
            throw CloudVoiceError.freeUnavailable
        }
    }
    var protocols: [String] { ["ai-gateway-transcription.v1", "ai-gateway-auth." + token] }
}

enum CloudVoiceError: LocalizedError {
    case consentRequired, freeUnavailable, network, overloaded, timeout, incomplete, empty, limit
    var errorDescription: String? {
        switch self {
        case .consentRequired: return "Choose Cloud voice and confirm before recording."
        case .freeUnavailable: return "Free cloud voice is unavailable. Nothing inserted."
        case .network: return "Cloud voice connection failed. Nothing inserted."
        case .overloaded: return "Network too slow for live voice. Nothing inserted."
        case .timeout: return "Cloud voice timed out. Nothing inserted."
        case .incomplete: return "Cloud voice ended without a complete transcript. Nothing inserted."
        case .empty: return "No clear speech detected. Try again."
        case .limit: return "Free session limit reached. Start a shorter recording."
        }
    }
}

/// Pure envelope codec. A partial/delta/final-segment is never a complete
/// result; only valid terminal finish after explicit Stop can be inserted.
enum CloudVoiceEnvelope {
    static let start = #"{"type":"transcription-stream.start","inputAudioFormat":{"type":"audio/pcm","rate":24000}}"#
    static let stop = #"{"type":"transcription-stream.audio-done"}"#
    enum Event: Equatable { case intermediate, finish(String), failed, invalid, ignored }
    static func parse(_ message: String) -> Event {
        guard message.utf8.count <= 65_536, let data = message.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return .invalid }
        switch type {
        case "transcript-delta", "transcript-partial", "transcript-final": return .intermediate
        case "error": return .failed
        case "finish":
            guard let text = obj["text"] as? String, text.utf8.count <= 32_768,
                  let segments = obj["segments"] as? [[String: Any]],
                  segments.allSatisfy({ $0["text"] is String && $0["startSecond"] is NSNumber && $0["endSecond"] is NSNumber })
            else { return .invalid }
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return .finish(clean)
        default: return .ignored
        }
    }
}

/// All methods and callbacks run on main. URLSession delegate queue is main.
/// Sessions exist only for an explicit user tap; no retry, no background capture.
/// No local files, logs, account credential, or transcript retention in transport.
final class CloudVoiceStream: NSObject, URLSessionWebSocketDelegate {
    typealias GrantProvider = () async throws -> CloudVoiceGrant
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
    private var byteLimit = 0
    private var stopSent = false
    private var readyCallback: (() -> Void)?
    private var completion: ((Result<String, Error>) -> Void)?

    func start(explicitConsent: Bool, grantProvider: @escaping GrantProvider,
               onReady: @escaping () -> Void, completion: @escaping (Result<String, Error>) -> Void) {
        guard state == .idle else { return }
        guard explicitConsent else { completion(.failure(CloudVoiceError.consentRequired)); return }
        self.readyCallback = onReady
        self.completion = completion
        generation = UUID()
        let id = generation
        state = .connecting
        deadline(10, id: id)
        setup = Task { @MainActor [weak self] in
            do {
                let grant = try await grantProvider()
                try grant.validate()
                guard let self, self.generation == id, self.state == .connecting else { return }
                self.byteLimit = grant.maximumAudioSeconds * 24_000 * 2
                let config = URLSessionConfiguration.ephemeral
                config.urlCredentialStorage = nil
                config.httpCookieStorage = nil
                config.urlCache = nil
                config.timeoutIntervalForRequest = 10
                config.timeoutIntervalForResource = 45
                let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
                self.session = session
                let socket = session.webSocketTask(with: grant.url, protocols: grant.protocols)
                socket.maximumMessageSize = 65_536
                self.socket = socket
                socket.resume()
            } catch {
                guard let self, self.generation == id else { return }
                self.fail(.freeUnavailable)
            }
        }
    }

    // Send only raw, signed little-endian 24 kHz mono PCM. Bounded queue:
    // if network falls behind one second we fail rather than drop speech.
    func append(_ pcm: Data) {
        guard state == .ready else { return }
        guard !pcm.isEmpty, pcm.count % 2 == 0, pcm.count <= 65_536,
              totalBytes + pcm.count <= byteLimit else { fail(.limit); return }
        guard queuedBytes + pcm.count <= 48_000 else { fail(.overloaded); return }
        totalBytes += pcm.count
        queuedBytes += pcm.count
        queue.append(pcm)
        pump()
    }

    /// Explicit user Stop; send audio-done only after every pending byte has left.
    func stop() {
        guard state == .ready else { cancel(); return }
        guard totalBytes >= 16_800 else { fail(.empty); return }
        state = .finishing
        deadline(8, id: generation)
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
                    try await socket.send(.data(next))
                    guard self.generation == id else { return }
                    self.queuedBytes -= next.count
                }
                guard self.generation == id else { return }
                if self.state == .finishing && !self.stopSent {
                    // Mark before await: a fast terminal finish can arrive while send is resuming.
                    self.stopSent = true
                    try await socket.send(.string(CloudVoiceEnvelope.stop))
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
                    switch CloudVoiceEnvelope.parse(text) {
                    case .intermediate, .ignored: continue
                    case .failed: self.fail(.freeUnavailable); return
                    case .invalid: self.fail(.incomplete); return
                    case .finish(let text):
                        guard self.state == .finishing, self.stopSent else { self.fail(.incomplete); return }
                        guard !text.isEmpty else { self.fail(.empty); return }
                        self.finish(.success(text)); return
                    }
                }
            } catch {
                if let self, self.generation == id { self.fail(.network) }
            }
        }
    }
    private func fail(_ error: CloudVoiceError) { finish(.failure(error)) }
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
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocolName: String?) {
        guard socket === webSocketTask, state == .connecting else { return }
        guard protocolName == "ai-gateway-transcription.v1" else { fail(.network); return }
        let id = generation
        read(webSocketTask)
        setup = Task { @MainActor [weak self] in
            do {
                try await webSocketTask.send(.string(CloudVoiceEnvelope.start))
                guard let self, self.generation == id, self.state == .connecting else { return }
                self.state = .ready
                // Upper bound while the mic starts and captures; no idle session.
                self.deadline(Double(self.byteLimit) / 48_000 + 10, id: id)
                let callback = self.readyCallback
                self.readyCallback = nil
                callback?()
            } catch { if let self, self.generation == id { self.fail(.network) } }
        }
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        if socket === webSocketTask { fail(.incomplete) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if socket === task, error != nil { fail(.network) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never allow an ephemeral bearer token to follow a redirect.
        completionHandler(nil)
    }
}
