import UIKit
import WebKit

/// Optional direct voice path; all large model/inference allocations are in WebKit's
/// WebContent process, not the keyboard extension. The microphone has already stopped.
final class KeyboardVoiceWASM: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static var pageURL: URL? {
        let page = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "VoiceWASMAssets")
        guard let page = page else { return nil }
        let folder = page.deletingLastPathComponent()
        for name in ["clip-voice.js", "clip-model.js", "infer.js"] {
            guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) else { return nil }
        }
        return page
    }
    static var isBundled: Bool { pageURL != nil }

    private var view: WKWebView?
    private var token = UUID()
    private var pcm: String?
    private var language: VoiceLanguage = .english
    private var callback: ((Result<String, Error>) -> Void)?
    private var timeout: Timer?
    private var navigationAllowed = false
    private var evaluation: Task<Void, Never>?

    func start(in container: UIView, samples: [Float], language: VoiceLanguage,
               completion: @escaping (Result<String, Error>) -> Void) {
        cancel()
        guard let page = Self.pageURL, container.window != nil,
              samples.count >= 5600, samples.count <= 160000 else {
            completion(.failure(Failure(message: "Local keyboard voice isn't available.")))
            return
        }
        token = UUID()
        let current = token
        self.language = language
        callback = completion
        // Never place the model in native memory; only a bounded ≤320 KB PCM buffer crosses.
        var bytes = Data(capacity: samples.count * 2)
        for frame in samples {
            let clipped = frame.isFinite ? min(32767, max(-32768, (frame * 32768).rounded())) : 0
            let value = UInt16(bitPattern: Int16(clipped))
            bytes.append(UInt8(truncatingIfNeeded: value))
            bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        }
        pcm = bytes.base64EncodedString()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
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
        // Native timeout remains responsive even while the WebContent process is computing.
        timeout = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
            guard let self = self, self.token == current else { return }
            self.finish(.failure(Failure(message: "Local voice took too long. Try a shorter dictation.")))
        }
        panel.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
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
        navigationAllowed = false
    }

    private func finish(_ result: Result<String, Error>) {
        let send = callback
        cancel()
        send?(result)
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
        guard view === webView, let audio = pcm else { return }
        let current = token
        pcm = nil
        let lang = language.rawValue
        evaluation = Task { @MainActor [weak self] in
            do {
                _ = try await webView.callAsyncJavaScript("await window.clipWasmRun(id, pcm, lang); return true;",
                    arguments: ["id": current.uuidString, "pcm": audio, "lang": lang], in: nil, contentWorld: .page)
            } catch {
                guard let self = self, self.token == current else { return }
                self.finish(.failure(Failure(message: "Local voice engine couldn't start in WebKit.")))
            }
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if view === webView { finish(.failure(Failure(message: "Local voice assets couldn't open."))) }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if view === webView { finish(.failure(Failure(message: "Local voice assets couldn't open."))) }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if view === webView { finish(.failure(Failure(message: "iOS stopped local voice processing. Try a shorter dictation."))) }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let panel = view, message.webView === panel, message.frameInfo.isMainFrame,
              message.frameInfo.request.url?.standardizedFileURL == Self.pageURL?.standardizedFileURL,
              let event = message.body as? [String: Any], event["id"] as? String == token.uuidString,
              let type = event["type"] as? String,
              let value = event["text"] as? String, value.utf8.count <= 16384 else { return }
        if type == "result" {
            let result = VoiceSpeechEngine.romanize(value, language: language)
            if result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finish(.failure(Failure(message: "No clear speech detected. Try again.")))
            } else {
                finish(.success(result))
            }
        } else if type == "error" {
            finish(.failure(Failure(message: "Offline voice could not finish. Try again or use ClipHistory Voice.")))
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
