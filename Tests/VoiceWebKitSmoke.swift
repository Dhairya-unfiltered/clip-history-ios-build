import AppKit
import WebKit
import Foundation

// Exact packaged local page test using Apple's WebKit, not a Node-only surrogate.
final class WebVoiceHarness: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    private let page: URL
    private let pcm: String
    private let id = UUID().uuidString
    private var window: NSWindow?
    private var web: WKWebView?
    private var deadline: Timer?
    private var navigationAllowed = true

    init(page: URL, pcm: Data) {
        self.page = page.standardizedFileURL
        self.pcm = pcm.base64EncodedString()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(self, name: "clipWasm")
        let panel = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 100), configuration: config)
        panel.navigationDelegate = self
        let win = NSWindow(contentRect: panel.frame, styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView = panel
        win.orderFrontRegardless()
        window = win
        web = panel
        deadline = Timer.scheduledTimer(withTimeInterval: 40, repeats: false) { _ in
            print("FAIL: local WebKit page timed out")
            exit(1)
        }
        panel.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let allowed = navigationAllowed && action.request.url?.standardizedFileURL == page
        navigationAllowed = false
        decisionHandler(allowed ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            do {
                _ = try await webView.callAsyncJavaScript("await window.clipWasmRun(id, pcm, lang); return true;",
                    arguments: ["id": id, "pcm": pcm, "lang": "en"], in: nil, contentWorld: .page)
            } catch {
                print("FAIL evaluating local WebKit assets:", error)
                exit(1)
            }
        }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        print("FAIL: WebKit process terminated"); exit(1)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        print("FAIL navigation:", error); exit(1)
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === web, message.frameInfo.isMainFrame,
              message.frameInfo.request.url?.standardizedFileURL == page,
              let event = message.body as? [String: Any],
              event["id"] as? String == id,
              let type = event["type"] as? String,
              let text = event["text"] as? String else {
            print("FAIL unexpected WebKit bridge frame:", message.frameInfo.request.url as Any)
            exit(1)
        }
        print("Local WebKit response:", type, text)
        guard type == "result",
              text.lowercased().trimmingCharacters(in: .punctuationCharacters) == "please send the blue report tomorrow" else { exit(1) }
        deadline?.invalidate()
        print("PASS: Apple's WebKit loaded bundled file assets with restrictive CSP and ran actual offline speech")
        exit(0)
    }
}

@main struct VoiceWebKitSmoke {
    static func main() throws {
        guard CommandLine.arguments.count == 3 else { fatalError("usage: smoke index.html speech.pcm") }
        let page = URL(fileURLWithPath: CommandLine.arguments[1])
        let pcm = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let harness = WebVoiceHarness(page: page, pcm: pcm)
        app.delegate = harness
        withExtendedLifetime(harness) { app.run() }
    }
}
