import AppKit
import WebKit
import Foundation

/// Synthetic WebKit microphone source: no permission or real microphone is used.
/// Verifies the exact page script, secure origin, Promise bridge, audio chunks and explicit stop.
final class CapturePageProbe: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    private let html: String
    private var window: NSWindow?
    private var web: WKWebView?
    private var heartbeat: Timer?
    private var deadline: Timer?
    private var started = false
    private var receivedBytes = 0
    private var stopping = false
    private var originOK = false
    private let id = "smoke-capture"
    init(html: String) { self.html = html }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(self, name: "clipVoice")
        // Install an explicitly synthetic audio source. It is a single plain diagnostic tone,
        // never the device microphone; the production code does not contain this test injection.
        let mock = """
        (() => {
          let ctx, oscillator;
          const synthetic = {getUserMedia: async () => {
            ctx = new AudioContext({latencyHint:'interactive'});
            const dest = ctx.createMediaStreamDestination();
            const gain = ctx.createGain();
            gain.gain.value = 0.15;
            oscillator = ctx.createOscillator();
            oscillator.frequency.value = 300;
            oscillator.connect(gain);
            gain.connect(dest);
            oscillator.start();
            await ctx.resume();
            setTimeout(() => { try { oscillator.stop(); ctx.close(); } catch(_){} }, 5000);
            return dest.stream;
          }};
          Object.defineProperty(navigator, 'mediaDevices', {value: synthetic, configurable:true});
          // This intentionally rejects audio session routing. Production capture must still try.
          Object.defineProperty(navigator, 'audioSession', {value: {
            get type() { return 'auto'; },
            set type(_) { throw new Error('Synthetic routing rejection'); }
          }, configurable:true});
        })();
        """
        config.userContentController.addUserScript(WKUserScript(source: mock, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 380, height: 80), configuration: config)
        view.navigationDelegate = self
        let win = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView = view
        win.orderFrontRegardless()
        window = win
        web = view
        deadline = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { _ in
            print("FAIL: synthetic capture timeout"); exit(1)
        }
        view.loadHTMLString(html, baseURL: URL(string:"https://cliphistory-voice.invalid/"))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.evaluateJavaScript("({ secure: window.isSecureContext, origin: location.origin })") { result, error in
            print("Inline document secure-context:", result as Any, "error:", error as Any)
        }
        // Show actual behavior for the former Promise-returning expression without starting mic.
        webView.evaluateJavaScript("(async () => 1)()") { [weak self] value, error in
            print("Old-style direct Promise bridge response:", value as Any, "error:", error as Any)
            guard let self = self else { return }
            self.heartbeat = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                self?.web?.evaluateJavaScript("window.clipHeartbeat('smoke-capture'); 0", completionHandler: nil)
            }
            webView.evaluateJavaScript("window.clipStart('smoke-capture'); 0") { value, error in
                if let error = error { print("FAIL primitive bridge:", error); exit(1) }
                print("PASS: primitive return:", value as Any)
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === web, message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.host == "cliphistory-voice.invalid",
              let packet = message.body as? [String: Any], packet["id"] as? String == id,
              let type = packet["type"] as? String else {
            print("FAIL origin/relay", message.frameInfo.securityOrigin.host, message.frameInfo.request.url as Any)
            exit(1)
        }
        originOK = true
        switch type {
        case "started": started = true; print("PASS: capture started after nonfatal audio-route rejection")
        case "pcm":
            if let value = packet["data"] as? String, let bytes = Data(base64Encoded: value) {
                receivedBytes += bytes.count
            }
            if receivedBytes >= 3200 && !stopping {
                stopping = true
                web?.evaluateJavaScript("window.clipStop('smoke-capture',true); 0", completionHandler: nil)
            }
        case "done":
            guard started, originOK, stopping, receivedBytes >= 3200 else {
                print("FAIL incomplete audio lifecycle"); exit(1)
            }
            print("PASS: secure-origin synthetic PCM bytes:", receivedBytes, "and explicit stop")
            deadline?.invalidate(); heartbeat?.invalidate(); exit(0)
        case "unavailable", "cancelled":
            print("FAIL capture event", type, packet["data"] as Any); exit(1)
        default: break
        }
    }
}

@main struct CaptureProbeMain {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { fatalError("requires exact extracted capture HTML") }
        let html = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let harness = CapturePageProbe(html: html)
        app.delegate = harness
        withExtendedLifetime(harness) { app.run() }
    }
}
