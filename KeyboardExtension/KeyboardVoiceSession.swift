import UIKit
import WebKit
import AVFoundation
import os

/// Experimental, consent-gated WebKit microphone. No remote web content, recording file, or network inference.
final class KeyboardVoiceSession: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    enum State: Equatable {
        case idle
        case starting
        case recording
        case processing
        case failed(String)
    }

    private(set) var state: State = .idle
    var busy: Bool {
        state == .starting || state == .recording || state == .processing
    }
    private var onState: ((State) -> Void)?
    private var onResult: ((String) -> Void)?
    private var webView: WKWebView?
    private weak var hostContainer: UIView?
    private var wasmEngine: KeyboardVoiceWASM?
    private var heartbeat: Timer?
    private var timer: Timer?
    private var stopTimer: Timer?
    private var memoryObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var id = UUID()
    private var language: VoiceLanguage = .english
    private var frames = [Float]()
    private var stopping = false
    private var work: Task<Void, Never>?
    private var cancellation: VoiceSpeechEngine.Cancellation?
    private var initialNavigationAllowed = false
    private var permissionWasRequested = false
    private let host = "cliphistory-voice.invalid"
    private let maximumFrames = 160000
    // Advisory, deliberately conservative: quantized weights are not the total working set.
    private let minimumAvailableMemory = 260 * 1024 * 1024

    /// Invoke on the main thread in direct response to tapping the keyboard mic.
    /// The provided container must be visible, with room for the consent/recording status.
    func start(in container: UIView, language: VoiceLanguage,
               onState: @escaping (State) -> Void, onResult: @escaping (String) -> Void) {
        guard !busy else { return }
        self.onState = onState
        self.onResult = onResult
        self.language = language
        self.hostContainer = container
        self.id = UUID()
        self.frames.removeAll(keepingCapacity: false)
        self.stopping = false
        self.permissionWasRequested = false
        guard container.window != nil else { fail("Keyboard not visible. Try the mic again."); return }
        guard Bundle.main.url(forResource: "ggml-tiny-q5_1", withExtension: "bin") != nil else {
            fail("Keyboard voice model is missing. Reinstall the preview IPA."); return
        }
        // The extension can report notDetermined even when permission belongs to
        // the containing app. Let the explicit WebKit prompt handle consent;
        // never override a denied or restricted microphone.
        let permission = AVCaptureDevice.authorizationStatus(for: .audio)
        guard permission != .denied && permission != .restricted else {
            fail("Grant microphone permission in ClipHistory once, then return to the keyboard."); return
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(WeakVoiceHandler(owner: self), name: "clipVoice")
        let view = WKWebView(frame: container.bounds, configuration: config)
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.navigationDelegate = self
        view.uiDelegate = self
        container.addSubview(view)
        self.webView = view
        self.initialNavigationAllowed = true
        transition(.starting)
        let token = id
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self = self, self.id == token else { return }
            self.fail("Not enough memory for keyboard voice. Use offline Voice in ClipHistory.")
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notice in
            guard let self = self, self.id == token,
                  notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            self.fail("Microphone interrupted. Tap the mic to try again.")
        }
        // Tear down if permission or WebContent startup stalls. Do not wait indefinitely.
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
            guard let self = self, self.id == token, self.state == .starting else { return }
            self.fail("Microphone didn't start. Try ClipHistory's offline Voice screen.")
        }
        view.loadHTMLString(Self.localPage, baseURL: URL(string: "https://\(host)/")!)
    }

    func stop() {
        guard state == .recording, !stopping else {
            if state == .starting { cancel() }
            return
        }
        stopping = true
        timer?.invalidate()
        timer = nil
        let token = id
        webView?.evaluateJavaScript("window.clipStop('\(token.uuidString)',true)") { [weak self] _, error in
            if error != nil, let self = self, self.id == token { self.fail("Couldn't close the microphone safely. Try again.") }
        }
        stopTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            guard let self = self, self.id == token, self.stopping else { return }
            self.fail("Microphone didn't stop cleanly. Recording discarded.")
        }
    }

    func cancel() {
        dispose()
        transition(.idle)
        onResult = nil
        onState = nil
    }

    private func fail(_ message: String) {
        dispose()
        transition(.failed(message))
        onResult = nil
        onState = nil
    }

    private func transition(_ newValue: State) {
        state = newValue
        onState?(newValue)
    }

    private func closeWebCapture() {
        heartbeat?.invalidate()
        heartbeat = nil
        timer?.invalidate()
        timer = nil
        stopTimer?.invalidate()
        stopTimer = nil
        if let view = webView {
            view.evaluateJavaScript("window.clipStop && window.clipStop('\(id.uuidString)',false)", completionHandler: nil)
            // Public WebKit API explicitly stops microphone capture, even if the JS process is unresponsive.
            view.setMicrophoneCaptureState(.none, completionHandler: nil)
            view.stopLoading()
            view.configuration.userContentController.removeScriptMessageHandler(forName: "clipVoice")
            view.uiDelegate = nil
            view.navigationDelegate = nil
            view.removeFromSuperview()
        }
        webView = nil
    }

    private func dispose() {
        closeWebCapture()
        wasmEngine?.cancel()
        wasmEngine = nil
        hostContainer = nil
        id = UUID()
        stopping = false
        cancellation?.cancel()
        work?.cancel()
        work = nil
        cancellation = nil
        frames.removeAll(keepingCapacity: false)
        if let observer = memoryObserver { NotificationCenter.default.removeObserver(observer) }
        memoryObserver = nil
        if let observer = interruptionObserver { NotificationCenter.default.removeObserver(observer) }
        interruptionObserver = nil
    }

    deinit {
        heartbeat?.invalidate()
        timer?.invalidate()
        stopTimer?.invalidate()
        cancellation?.cancel()
        work?.cancel()
        wasmEngine?.cancel()
        if let observer = memoryObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = interruptionObserver { NotificationCenter.default.removeObserver(observer) }
        // The web view owns the stream; its JS heartbeat also closes capture if the extension disappears.
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard self.webView === webView, state == .starting, heartbeat == nil else { return }
        let token = id
        heartbeat = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, self.id == token else { return }
            guard let view = self.webView, view.window != nil else { self.cancel(); return }
            view.evaluateJavaScript("window.clipHeartbeat && window.clipHeartbeat('\(token.uuidString)')", completionHandler: nil)
        }
        webView.evaluateJavaScript("window.clipStart('\(token.uuidString)')") { [weak self] _, error in
            if error != nil, let self = self, self.id == token { self.fail("Microphone unavailable in this keyboard. Use ClipHistory's offline Voice screen.") }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if self.webView === webView { fail("Microphone panel couldn't open. Try again.") }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if self.webView === webView { fail("Microphone panel couldn't open. Try again.") }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if self.webView === webView { fail("Microphone process stopped. Recording discarded.") }
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard self.webView === webView, initialNavigationAllowed else { decisionHandler(.cancel); return }
        let url = action.request.url
        // Only inline initial document. No external navigation, network fetch or new window.
        let allowed = url?.absoluteString == "about:blank" || (url?.scheme == "https" && url?.host == host && url?.path == "/")
        initialNavigationAllowed = false
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard self.webView === webView, state == .starting, !permissionWasRequested,
              frame.isMainFrame, origin.protocol == "https", origin.host == host, type == .microphone else {
            decisionHandler(.deny); return
        }
        permissionWasRequested = true
        // A native mic tap is explicit consent for this single local page. An
        // authorized system microphone needs no duplicate WebKit origin dialog.
        // If system authorization isn't known, use the ordinary permission prompt.
        decisionHandler(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized ? .grant : .prompt)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let view = webView, message.webView === view,
              message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.host == host,
              let body = message.body as? [String: Any], body["id"] as? String == id.uuidString,
              let type = body["type"] as? String else { return }
        switch type {
        case "started":
            guard state == .starting else { return }
            timer?.invalidate()
            transition(.recording)
            let token = id
            timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
                if let self = self, self.id == token { self.stop() }
            }
        case "pcm":
            guard state == .recording, let encoded = body["data"] as? String,
                  encoded.utf8.count <= 12000,
                  let data = Data(base64Encoded: encoded), data.count % 2 == 0 else { return }
            let bytes = [UInt8](data)
            let limit = min(bytes.count / 2, maximumFrames - frames.count)
            for i in 0..<max(0, limit) {
                let value = UInt16(bytes[i * 2]) | (UInt16(bytes[i * 2 + 1]) << 8)
                frames.append(Float(Int16(bitPattern: value)) / 32768)
            }
            if frames.count >= maximumFrames { stop() }
        case "done":
            guard state == .recording else { return }
            process()
        case "unavailable":
            fail("Microphone not supported or permission denied. Use the Voice screen in ClipHistory.")
        case "cancelled":
            fail("Recording stopped because the keyboard was inactive.")
        default: break
        }
    }

    private func process() {
        closeWebCapture()
        stopping = false
        guard frames.count >= 5600 else { fail("No clear speech detected. Try again."); return }
        let utterance = frames
        frames.removeAll(keepingCapacity: false)
        // Preferred path: WebKit process owns model memory; native keyboard only bridges the bounded PCM.
        if KeyboardVoiceWASM.isBundled, let panel = hostContainer, panel.window != nil {
            let token = id
            let engine = KeyboardVoiceWASM()
            wasmEngine = engine
            transition(.processing)
            engine.start(in: panel, samples: utterance, language: language) { [weak self] result in
                guard let self = self, self.id == token else { return }
                self.wasmEngine = nil
                switch result {
                case .success(let text):
                    self.deliver(text)
                case .failure(let error):
                    // No forced low-memory allocation. Native fallback only when clearly within budget.
                    if os_proc_available_memory() >= self.minimumAvailableMemory {
                        self.processNative(utterance)
                    } else {
                        self.fail(error.localizedDescription)
                    }
                }
            }
        } else {
            processNative(utterance)
        }
    }

    private func deliver(_ text: String) {
        let callback = self.onResult
        self.dispose()
        self.transition(.idle)
        self.onState = nil
        self.onResult = nil
        callback?(text)
    }

    private func processNative(_ utterance: [Float]) {
        guard os_proc_available_memory() >= minimumAvailableMemory else {
            fail("iOS didn't give this keyboard enough memory for local voice. Use ClipHistory's Voice screen."); return
        }
        guard let model = Bundle.main.url(forResource: "ggml-tiny-q5_1", withExtension: "bin") else {
            fail("Keyboard model unavailable. Reinstall the preview."); return
        }
        let selectedLanguage = language
        let token = id
        let flag = VoiceSpeechEngine.Cancellation()
        cancellation = flag
        transition(.processing)
        work = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<String, Error> in
                if os_proc_available_memory() < 260 * 1024 * 1024 {
                    return .failure(VoiceSpeechEngine.Failure.loadFailed)
                }
                return Result {
                    try VoiceSpeechEngine.transcribe(samples: utterance, model: model, language: selectedLanguage,
                                                     cancellation: flag, compact: true)
                }
            }.value
            guard let self = self, self.id == token else { return }
            self.cancellation = nil
            self.work = nil
            switch result {
            case .success(let text):
                self.deliver(text)
            case .failure(let error):
                self.fail(error.localizedDescription)
            }
        }
    }

    private static let localPage = """
<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'none'; media-src 'none'; img-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'">
<style>html,body{margin:0;padding:0;background:transparent;color:#555;font:13px -apple-system,sans-serif;height:100%;overflow:hidden}body{display:flex;align-items:center;justify-content:center}#label{display:flex;align-items:center;gap:8px}.dot{width:9px;height:9px;border-radius:100%;background:#f24b48} @media(prefers-color-scheme:dark){body{color:#ddd}}</style>
</head><body><div id="label"><span class="dot"></span><span id="status">Preparing microphone…</span></div>
<script>
(() => {
  'use strict';
  let active = null, stream = null, ctx = null, source = null, processor = null, gain = null;
  let beat = 0, started = 0, watch = null, hardStop = null, phase = 0, sum = 0, count = 0;
  const set = s => { document.getElementById('status').textContent = s; };
  const send = (id,type,data) => { try { window.webkit.messageHandlers.clipVoice.postMessage({id,type,data}); } catch(_){} };
  function end(id, reason) {
    if (active !== id) return;
    active = null;
    clearInterval(watch); clearTimeout(hardStop); watch = null; hardStop = null;
    if (processor) { processor.onaudioprocess = null; try{processor.disconnect()}catch(_){} }
    if (source) try{source.disconnect()}catch(_){}
    if (gain) try{gain.disconnect()}catch(_){}
    if (stream) stream.getTracks().forEach(t => t.stop());
    if (ctx) try{ctx.close().catch(()=>{})}catch(_){}
    stream = ctx = source = processor = gain = null;
    set('Microphone closed');
    if (reason) send(id,reason,null);
  }
  window.clipHeartbeat = id => { if(active === id) beat = Date.now(); };
  window.clipStop = (id, finish) => end(id, finish ? 'done' : null);
  window.clipStart = async id => {
    if (active !== null) return;
    active = id; beat = Date.now(); started = 0; phase = sum = count = 0;
    watch = setInterval(() => { if (active === id && (Date.now()-beat > 2200 || (started && Date.now()-started > 10500))) end(id, 'cancelled'); }, 300);
    try {
      if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) throw new Error('Unavailable');
      if (navigator.audioSession) navigator.audioSession.type = 'play-and-record';
      const acquired = await navigator.mediaDevices.getUserMedia({audio:{channelCount:1,echoCancellation:true,noiseSuppression:true},video:false});
      if (active !== id) { acquired.getTracks().forEach(t=>t.stop()); return; }
      stream = acquired;
      const Audio = window.AudioContext || window.webkitAudioContext;
      if (!Audio) throw new Error('Unavailable');
      ctx = new Audio();
      await ctx.resume();
      if (active !== id) return;
      if (ctx.sampleRate < 16000 || ctx.sampleRate > 192000) throw new Error('Unsupported sample rate');
      source = ctx.createMediaStreamSource(stream);
      processor = ctx.createScriptProcessor(2048,1,1);
      gain = ctx.createGain(); gain.gain.value = 0;
      processor.onaudioprocess = e => {
        if (active !== id) return;
        const input = e.inputBuffer.getChannelData(0);
        const out = [];
        for (let i=0;i<input.length;i++) {
          sum += input[i]; count++; phase += 16000;
          if (phase >= ctx.sampleRate) {
            phase -= ctx.sampleRate;
            let val = Math.max(-1, Math.min(1, sum/count));
            out.push(Math.round(val < 0 ? val*32768 : val*32767));
            sum = 0; count = 0;
          }
        }
        const bytes = new Uint8Array(out.length*2);
        const dv = new DataView(bytes.buffer);
        out.forEach((v,i)=>dv.setInt16(i*2,v,true));
        if(bytes.length) send(id,'pcm',btoa(String.fromCharCode.apply(null,bytes)));
      };
      stream.getTracks().forEach(t => t.onended = () => end(id,'cancelled'));
      source.connect(processor); processor.connect(gain); gain.connect(ctx.destination);
      started = Date.now();
      hardStop = setTimeout(()=>end(id,'done'),10000);
      set('Listening • Tap mic to stop'); send(id,'started',null);
    } catch(_) { end(id,'unavailable'); }
  };
  window.addEventListener('pagehide',()=> { if(active) end(active,'cancelled'); });
  document.addEventListener('visibilitychange',()=>{ if(document.hidden && active) end(active,'cancelled'); });
})();
</script></body></html>
"""
}

private final class WeakVoiceHandler: NSObject, WKScriptMessageHandler {
    weak var owner: KeyboardVoiceSession?
    init(owner: KeyboardVoiceSession) { self.owner = owner }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.userContentController(controller, didReceive: message)
    }
}
