import UIKit
import WebKit

/// Native result from the local speech engine. Confidence is advisory: an uncertain
/// transcript can be reviewed and explicitly inserted, but must never auto-insert.
struct VoiceRecognitionResult {
    let text: String
    let requiresReview: Bool
    let reviewReason: String?
}

/// All large model/inference allocations are in WebKit's separate process.
/// A model may be warmed while a user is visibly recording, but this page never captures audio.
final class KeyboardVoiceWASM: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static var pageURL: URL? {
        // A single signed assets folder lives inside the keyboard .appex. The
        // containing app can load those same bundled resources read-only, avoiding
        // a second 60 MB model copy. Inside the extension, Bundle.main already is
        // the extension bundle.
        let direct = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "VoiceWASMAssets")
        let embedded = Bundle.main.builtInPlugInsURL?
            .appendingPathComponent("ClipboardHistoryKeyboard.appex", isDirectory: true)
            .appendingPathComponent("VoiceWASMAssets", isDirectory: true)
            .appendingPathComponent("index.html")
        for page in [direct, embedded].compactMap({ $0 }) {
            let folder = page.deletingLastPathComponent()
            func contains(_ names: [String]) -> Bool {
                names.allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
            }
            let primary = contains(["needle.js", "shruti-wasm-bytes.js", "shruti-hi-bytes.js", "shruti-gu-bytes.js", "shruti.js"])
            if FileManager.default.fileExists(atPath: page.path), primary { return page }
        }
        return nil
    }
    static var isBundled: Bool { pageURL != nil }

    private let maximumFrames: Int
    init(maximumFrames: Int = 480000) {
        self.maximumFrames = max(5600, min(480000, maximumFrames))
        super.init()
    }

    private var view: WKWebView?
    private var token = UUID()
    private var pcm: String?
    private var language: VoiceLanguage = .english
    private var prepared: ((Result<Void, Error>) -> Void)?
    private var callback: ((Result<VoiceRecognitionResult, Error>) -> Void)?
    private var timeout: Timer?
    private var navigationAllowed = false
    private var evaluation: Task<Void, Never>?
    private var ready = false
    private var preparing = false

    /// A cold start is also supported if prewarming did not complete during recording.
    func start(in container: UIView, samples: [Float], language: VoiceLanguage,
               completion: @escaping (Result<VoiceRecognitionResult, Error>) -> Void) {
        prepare(in: container, language: language) { result in
            if case .failure(let error) = result { completion(.failure(error)) }
        }
        guard view != nil else { return }
        transcribe(samples: samples, completion: completion)
    }

    /// Call only while the visible voice UI is active. Prepare a persistent local WASM model context,
    /// without giving model page microphone permission or sending any audio.
    func prepare(in container: UIView, language: VoiceLanguage,
                 completion: @escaping (Result<Void, Error>) -> Void) {
        cancel()
        guard let page = Self.pageURL, container.window != nil else {
            completion(.failure(Failure(message: "Local keyboard voice isn't available.")))
            return
        }
        token = UUID()
        self.language = language
        prepared = completion
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // WebKit owns process assignment; fresh pool and separate file origin avoid intentionally
        // sharing the microphone's inline page. The keyboard never loads weights into its process.
        config.processPool = WKProcessPool()
        config.userContentController.add(WeakWASMHandler(owner: self), name: "clipWasm")
        let panel = WKWebView(frame: container.bounds, configuration: config)
        panel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.scrollView.backgroundColor = .clear
        panel.scrollView.isScrollEnabled = false
        panel.navigationDelegate = self
        panel.uiDelegate = self
        panel.isUserInteractionEnabled = false
        view = panel
        container.addSubview(panel)
        navigationAllowed = true
        scheduleTimeout(seconds: 15, message: "Local voice model couldn't prepare in time. Try a shorter recording.")
        panel.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    }

    /// The user has stopped the microphone. If model preparation is still in flight,
    /// queue this bounded PCM until the same context is ready; never start a second model load.
    func transcribe(samples: [Float], completion: @escaping (Result<VoiceRecognitionResult, Error>) -> Void) {
        guard view != nil, callback == nil, samples.count >= 5600, samples.count <= maximumFrames else {
            cancel()
            completion(.failure(Failure(message: "Local keyboard voice isn't available or no clear speech.")))
            return
        }
        callback = completion
        // Never place the model in native memory; only a bounded ≤960KB PCM buffer crosses.
        var bytes = Data(capacity: samples.count * 2)
        for frame in samples {
            let clipped = frame.isFinite ? min(32767, max(-32768, (frame * 32768).rounded())) : 0
            let value = UInt16(bitPattern: Int16(clipped))
            bytes.append(UInt8(truncatingIfNeeded: value))
            bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        }
        pcm = bytes.base64EncodedString()
        runPending()
    }

    private func scheduleTimeout(seconds: TimeInterval, message: String) {
        let current = token
        timeout?.invalidate()
        timeout = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            guard let self = self, self.token == current else { return }
            self.fail(message)
        }
    }

    private func runPending() {
        guard ready, let panel = view, let audio = pcm else { return }
        pcm = nil
        let current = token, lang = language.rawValue
        scheduleTimeout(seconds: 20, message: "Local voice took too long. Try a shorter dictation.")
        evaluation = Task { @MainActor [weak self] in
            do {
                _ = try await panel.callAsyncJavaScript("await window.clipWasmRun(id, pcm, lang); return true;",
                    arguments: ["id": current.uuidString, "pcm": audio, "lang": lang], in: nil, contentWorld: .page)
            } catch {
                guard let self = self, self.token == current else { return }
                self.fail("Local voice engine couldn't run in WebKit.")
            }
        }
    }

    func cancel() {
        token = UUID()
        timeout?.invalidate()
        timeout = nil
        evaluation?.cancel()
        evaluation = nil
        if let panel = view {
            panel.stopLoading()
            panel.configuration.userContentController.removeScriptMessageHandler(forName: "clipWasm")
            panel.navigationDelegate = nil
            panel.uiDelegate = nil
            panel.removeFromSuperview()
        }
        view = nil
        pcm = nil
        callback = nil
        prepared = nil
        ready = false
        preparing = false
        navigationAllowed = false
    }

    private func finish(_ text: VoiceRecognitionResult) {
        let send = callback
        cancel()
        send?(.success(text))
    }

    private func fail(_ message: String) {
        let result = callback
        let prep = prepared
        let error = Failure(message: message)
        cancel()
        // If Stop already queued audio, only report the transcription failure;
        // otherwise the caller can keep recording and retry a cold load after Stop.
        if let result = result { result(.failure(error)) }
        else { prep?(.failure(error)) }
    }

    deinit {
        timeout?.invalidate()
        evaluation?.cancel()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let allowed = view === webView && navigationAllowed &&
            action.request.url?.standardizedFileURL == Self.pageURL?.standardizedFileURL
        navigationAllowed = false
        decisionHandler(allowed ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.deny) // inference page must never access the microphone
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard view === webView, !preparing, !ready else { return }
        preparing = true
        let current = token
        evaluation = Task { @MainActor [weak self] in
            do {
                _ = try await webView.callAsyncJavaScript("await window.clipWasmPrepare(id); return true;",
                    arguments: ["id": current.uuidString], in: nil, contentWorld: .page)
            } catch {
                guard let self = self, self.token == current else { return }
                self.fail("Local voice model couldn't prepare in WebKit.")
            }
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if view === webView { fail("Local voice assets couldn't open.") }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if view === webView { fail("Local voice assets couldn't open.") }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if view === webView { fail("iOS stopped local voice processing. Try a shorter dictation.") }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let panel = view, message.webView === panel, message.frameInfo.isMainFrame,
              message.frameInfo.request.url?.standardizedFileURL == Self.pageURL?.standardizedFileURL,
              let event = message.body as? [String: Any], event["id"] as? String == token.uuidString,
              let type = event["type"] as? String else { return }
        if type == "ready" {
            guard preparing, !ready else { return }
            preparing = false
            ready = true
            timeout?.invalidate()
            timeout = nil
            let notify = prepared
            prepared = nil
            notify?(.success(()))
            runPending()
        } else if type == "result" || type == "review" {
            guard ready, callback != nil, let value = event["text"] as? String,
                  value.utf8.count <= 16384 else { return }
            let result = VoiceText.romanize(value, language: language)
            if result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fail("No clear speech detected. Try again.")
            } else {
                let reasons: Set<String> = [
                    "Only a partial confidence check was possible. Review before inserting.",
                    "Language was uncertain. Review before inserting.",
                    "Some words may be inaccurate or missing. Review before inserting.",
                    "Some of the recording could not be transcribed. Review before inserting."
                ]
                let supplied = event["reason"] as? String ?? ""
                let reviewReason = type == "review" ? (reasons.contains(supplied) ? supplied : "Review before inserting.") : nil
                finish(VoiceRecognitionResult(text: result, requiresReview: type == "review", reviewReason: reviewReason))
            }
        } else if type == "error" {
            // Only preserve known short human-facing messages from our signed local
            // page. Never expose raw engine errors, audio, or arbitrary JS strings.
            let allowed: Set<String> = [
                "No clear speech detected.",
                "No clear speech detected. Try again.",
                "No speech could be transcribed. Try again.",
                "Could not confidently recognize the language. Try speaking again.",
                "Speech was unclear or incomplete. Try speaking again.",
                "Offline voice models could not load.",
                "Offline voice failed.",
                "Offline model asset missing.",
                "Offline model asset invalid.",
                "Offline model asset incomplete.",
                "Offline language model not bundled.",
                "Offline inference engine not bundled.",
                "Not enough memory for offline voice.",
                "Not enough memory to transcribe.",
                "Offline speech model unavailable.",
                "Offline voice fallback unavailable.",
                "Please try a shorter recording."
            ]
            let value = event["text"] as? String ?? ""
            fail(allowed.contains(value) ? value : "Offline voice failed. Tap Retry.")
        }
    }
}

private final class WeakWASMHandler: NSObject, WKScriptMessageHandler {
    weak var owner: KeyboardVoiceWASM?
    init(owner: KeyboardVoiceWASM) { self.owner = owner }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.userContentController(userContentController, didReceive: message)
    }
}
