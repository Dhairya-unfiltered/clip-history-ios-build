import UIKit
import WebKit
import AVFoundation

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
    private var onResult: ((VoiceRecognitionResult) -> Void)?
    private var webView: WKWebView?
    private weak var hostContainer: UIView?
    private weak var voiceStack: UIStackView?
    private weak var captureSlot: UIView?
    private weak var warmSlot: UIView?
    private var wasmEngine: KeyboardVoiceWASM?
    private var cloudStream: CloudVoiceStream?
    private var cloudPreparing = false
    private var cloudStopRequested = false
    private var heartbeat: Timer?
    private var timer: Timer?
    private var stopTimer: Timer?
    private var memoryObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var id = UUID()
    private var language: VoiceLanguage = .english
    private var frames = [Float]()
    private var stopping = false
    private var initialNavigationAllowed = false
    private var permissionWasRequested = false
    private let host = "cliphistory-voice.invalid"
    private let maximumFrames = 480000 // 30 seconds at 16 kHz, mono; explicit Stop can finish earlier.

    /// Separate experimental cloud path: only call from a visible cloud-consent confirmation.
    /// The supplied relay MUST be authenticated and free-only, with no paid method.
    func startCloud(in container: UIView, explicitConsent: Bool,
                    grantProvider: @escaping CloudVoiceStream.GrantProvider,
                    onState: @escaping (State) -> Void, onResult: @escaping (VoiceRecognitionResult) -> Void) {
        guard !busy, cloudStream == nil else { return }
        self.onState = onState
        self.onResult = onResult
        guard explicitConsent else { fail(CloudVoiceError.consentRequired.localizedDescription); return }
        guard container.window != nil else { fail("Keyboard not visible. Try the mic again."); return }
        guard !microphoneDenied else { fail("Mic denied. Open ClipHistory → Voice → Enable microphone."); return }
        let stream = CloudVoiceStream()
        cloudStream = stream
        cloudPreparing = true
        cloudStopRequested = false
        transition(.starting)
        stream.start(explicitConsent: explicitConsent, grantProvider: grantProvider, onReady: { [weak self, weak stream, weak container] in
            guard let self, let stream, self.cloudStream === stream else { return }
            guard let container, container.window != nil else { self.fail("Keyboard hidden. Recording cancelled."); return }
            self.cloudPreparing = false
            // The transport is ready before opening the microphone; no early words dropped.
            self.state = .idle
            self.start(in: container, language: .automatic, onState: onState, onResult: onResult)
        }, completion: { [weak self, weak stream] result in
            guard let self, let stream, self.cloudStream === stream else { return }
            switch result {
            case .success(let text):
                let roman = VoiceText.romanize(text, language: .automatic)
                guard !VoiceText.hasNativeScript(roman), !roman.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.fail("Cloud transcript could not be rendered. Nothing inserted."); return
                }
                // Always review cloud output until accuracy and device tests pass.
                self.deliver(VoiceRecognitionResult(text: roman, requiresReview: true, reviewReason: "Review cloud transcript before inserting."))
            case .failure(let error): self.fail(error.localizedDescription)
            }
        })
    }

    /// Invoke on the main thread in direct response to tapping the keyboard mic.
    /// The provided container must be visible, with room for the consent/recording status.
    func start(in container: UIView, language: VoiceLanguage,
               onState: @escaping (State) -> Void, onResult: @escaping (VoiceRecognitionResult) -> Void) {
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
        guard cloudStream != nil || KeyboardVoiceWASM.isBundled else {
            fail("Offline voice model assets missing. Reinstall the full IPA."); return
        }
        // Use the audio recording permission (the same API as the working
        // public WebKit keyboard demo), not camera/capture-session authorization.
        // A user may grant the containing app's microphone permission once.
        guard !microphoneDenied else {
            fail("Mic denied. Open ClipHistory → Voice → Enable microphone, then return here."); return
        }
        // An extension may be unable to observe the containing app permission state.
        // Do not turn .undetermined into a permanent block: WebKit and iOS still
        // enforce the system grant, and this attempt requires a deliberate mic tap.
        // Two visible slots inside the reserved panel. Start with only capture;
        // reveal model preparation after microphone reports started.
        let stack = UIStackView(frame: container.bounds)
        stack.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stack.axis = .vertical
        stack.distribution = .fillEqually
        let captureSlot = UIView()
        let warmSlot = UIView()
        stack.addArrangedSubview(captureSlot)
        stack.addArrangedSubview(warmSlot)
        warmSlot.isHidden = true
        container.addSubview(stack)
        self.voiceStack = stack
        self.captureSlot = captureSlot
        self.warmSlot = warmSlot
        stack.layoutIfNeeded()
        let config = WKWebViewConfiguration()
        config.processPool = WKProcessPool()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(WeakVoiceHandler(owner: self), name: "clipVoice")
        let view = WKWebView(frame: captureSlot.bounds, configuration: config)
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        // No web focus or tap is required. The native mic button is the explicit recording gesture.
        view.isUserInteractionEnabled = true
        view.navigationDelegate = self
        view.uiDelegate = self
        captureSlot.addSubview(view)
        self.webView = view
        self.initialNavigationAllowed = true
        transition(.starting)
        let token = id
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self = self, self.id == token else { return }
            // If optional warming caused pressure, drop it and preserve the actual
            // recording; try a cold model only after Stop.
            if self.state == .recording, let warm = self.wasmEngine {
                warm.cancel()
                self.wasmEngine = nil
                self.warmSlot?.isHidden = true
                self.voiceStack?.layoutIfNeeded()
                return
            }
            self.fail("Not enough memory for keyboard voice. Try a shorter recording.")
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notice in
            guard let self = self, self.id == token,
                  notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            self.fail("Microphone interrupted. Tap the mic to try again.")
        }
        // Tear down if permission or WebContent startup stalls. Do not wait indefinitely.
        timer = Timer.scheduledTimer(withTimeInterval: 9, repeats: false) { [weak self] _ in
            guard let self = self, self.id == token, self.state == .starting else { return }
            self.fail("No microphone audio received. Retry, or use Voice in ClipHistory.")
        }
        view.loadHTMLString(Self.localPage, baseURL: URL(string: "https://\(host)/")!)
    }

    private var microphoneGranted: Bool {
        if #available(iOS 17.0, *) { return AVAudioApplication.shared.recordPermission == .granted }
        return AVAudioSession.sharedInstance().recordPermission == .granted
    }

    private var microphoneDenied: Bool {
        if #available(iOS 17.0, *) {
            return AVAudioApplication.shared.recordPermission == .denied
        }
        return AVAudioSession.sharedInstance().recordPermission == .denied
    }

    func stop() {
        guard state == .recording, !stopping else {
            if state == .starting { cancel() }
            return
        }
        stopping = true
        if cloudStream != nil { cloudStopRequested = true }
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
        cloudStream?.cancel()
        cloudStream = nil
        cloudPreparing = false
        cloudStopRequested = false
        voiceStack?.removeFromSuperview()
        voiceStack = nil
        captureSlot = nil
        warmSlot = nil
        hostContainer = nil
        id = UUID()
        stopping = false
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
        wasmEngine?.cancel()
        cloudStream?.cancel()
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
        // An async JS function returns a Promise, which evaluateJavaScript
        // cannot always bridge. Return a primitive immediately, as the demo does.
        webView.evaluateJavaScript("window.clipStart('\(token.uuidString)',\(cloudStream == nil ? 16000 : 24000)); 0") { [weak self] _, error in
            if let error = error, let self = self, self.id == token {
                self.fail("Mic page start failed [\((error as NSError).code)]. Tap Retry.")
            }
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
        // Only this immutable local page, one native user tap, and a mic-only
        // request can reach here. Avoid an unpresentable per-origin web popup.
        // This decision does not change or override iOS-level microphone permission.
        decisionHandler(microphoneDenied ? .deny : .grant)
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
            timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
                if let self = self, self.id == token {
                    if self.cloudStream != nil { self.fail(CloudVoiceError.limit.localizedDescription) }
                    else { self.stop() }
                }
            }
            if cloudStream == nil { startWarming() }
        case "pcm":
            guard state == .recording, let encoded = body["data"] as? String,
                  encoded.utf8.count <= 12000,
                  let data = Data(base64Encoded: encoded), data.count % 2 == 0 else { return }
            if let cloudStream { cloudStream.append(data); return }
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
            let reason = (body["data"] as? String ?? "UnknownError").prefix(60)
            if microphoneDenied || !microphoneGranted {
                fail("Mic permission missing. Open ClipHistory → Voice → Enable microphone.")
            } else if reason.contains("NotAllowedError") || reason.contains("SecurityError") {
                fail("iOS blocked keyboard recording [\(reason)]. Use Voice in ClipHistory, or retry here.")
            } else {
                fail("Mic couldn't start [\(reason)]. Tap Retry.")
            }
        case "cancelled":
            let reason = (body["data"] as? String ?? "inactive").prefix(60)
            fail("Recording stopped [\(reason)]. Tap Retry.")
        default: break
        }
    }

    /// Model preparation begins only after the actual microphone reports started.
    /// If warming fails, the recording continues; there is no forced app switch.
    private func startWarming() {
        guard state == .recording, KeyboardVoiceWASM.isBundled, wasmEngine == nil,
              let panel = warmSlot, panel.window != nil else { return }
        let token = id
        let engine = KeyboardVoiceWASM()
        wasmEngine = engine
        panel.isHidden = false
        voiceStack?.layoutIfNeeded()
        engine.prepare(in: panel, language: language) { [weak self, weak engine] result in
            guard let self = self, let engine = engine, self.id == token,
                  self.wasmEngine === engine, self.state == .recording else { return }
            if case .failure = result {
                self.wasmEngine = nil
                self.warmSlot?.isHidden = true
                self.voiceStack?.layoutIfNeeded()
            }
            // On success, keep the context ready while this visible capture remains active.
        }
    }

    private func process() {
        closeWebCapture()
        stopping = false
        if let cloudStream {
            guard cloudStopRequested else { fail(CloudVoiceError.incomplete.localizedDescription); return }
            transition(.processing)
            cloudStream.stop()
            return
        }
        guard frames.count >= 5600 else { fail("No clear speech detected. Try again."); return }
        let utterance = frames
        frames.removeAll(keepingCapacity: false)
        // Prefer the same prewarmed WebKit model. If warming failed or wasn't available,
        // start a cold model only now, after all microphone capture has stopped.
        if KeyboardVoiceWASM.isBundled, let panel = warmSlot, panel.window != nil {
            let token = id
            captureSlot?.isHidden = true
            panel.isHidden = false
            voiceStack?.layoutIfNeeded()
            transition(.processing)
            let completion: (Result<VoiceRecognitionResult, Error>) -> Void = { [weak self] result in
                guard let self = self, self.id == token else { return }
                self.wasmEngine = nil
                switch result {
                case .success(let recognition):
                    self.deliver(recognition)
                case .failure(let error):
                    // Empty audio or engine failure is an error, not an uncertain transcription.
                    self.fail(error.localizedDescription)
                }
            }
            if let engine = wasmEngine {
                engine.transcribe(samples: utterance, completion: completion)
            } else {
                let engine = KeyboardVoiceWASM()
                wasmEngine = engine
                engine.start(in: panel, samples: utterance, language: language, completion: completion)
            }
        } else {
            fail("Offline voice model could not open. Tap Retry.")
        }
    }

    private func deliver(_ text: VoiceRecognitionResult) {
        let callback = self.onResult
        self.dispose()
        self.transition(.idle)
        self.onState = nil
        self.onResult = nil
        callback?(text)
    }

    private static let localPage = """
<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'none'; media-src 'none'; img-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'">
<style>html,body{margin:0;padding:0;background:transparent;color:#555;font:13px -apple-system,sans-serif;height:100%;overflow:hidden}button{border:0;border-radius:7px;padding:5px 10px;font:600 12px -apple-system,sans-serif;background:#007aff;color:white}button[hidden]{display:none}body{display:flex;align-items:center;justify-content:center}#label{display:flex;align-items:center;gap:8px}.dot{width:9px;height:9px;border-radius:100%;background:#f24b48} @media(prefers-color-scheme:dark){body{color:#ddd}}</style>
</head><body><div id="label"><span class="dot"></span><span id="status">Preparing microphone…</span><button id="resume" hidden>Start mic</button></div>
<script>
(() => {
  'use strict';
  let active = null, stream = null, ctx = null, source = null, processor = null, gain = null;
  let beat = 0, started = 0, watch = null, hardStop = null, phase = 0, sum = 0, count = 0;
  let audioSession = null, previousAudioType = 'auto';
  const resumeButton=document.getElementById("resume");
  const set = s => { document.getElementById('status').textContent = s; };
  const send = (id,type,data) => { try { window.webkit.messageHandlers.clipVoice.postMessage({id,type,data}); } catch(_){} };
  function end(id, reason, detail = null) {
    if (active !== id) return;
    active = null;
    clearInterval(watch); clearTimeout(hardStop); watch = null; hardStop = null;
    if (processor) { processor.onaudioprocess = null; try{processor.disconnect()}catch(_){} }
    if (source) try{source.disconnect()}catch(_){}
    if (gain) try{gain.disconnect()}catch(_){}
    if (stream) stream.getTracks().forEach(t => t.stop());
    if (ctx) { ctx.onstatechange = null; try{ctx.close().catch(()=>{})}catch(_){} }
    if (audioSession) try { audioSession.onstatechange = null; audioSession.type = previousAudioType; } catch(_) {}
    stream = ctx = source = processor = gain = audioSession = null;
    resumeButton.hidden=true; resumeButton.onclick=null;
    set('Microphone closed');
    if (reason) send(id,reason,detail);
  }
  window.clipHeartbeat = id => { if(active === id) beat = performance.now(); };
  window.clipStop = (id, finish) => end(id, finish ? 'done' : null);
  window.clipStart = async (id, targetRate = 16000) => {
    if(targetRate !== 16000 && targetRate !== 24000) return;
    if (active !== null) return;
    active = id; beat = performance.now(); started = 0; phase = sum = count = 0;
    // The native 15-second startup deadline controls any pending permission.
    // Start the dead-man clock only after WebKit actually opens the microphone.
    try {
      if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) throw new Error('MediaDevices unavailable');
      audioSession = navigator.audioSession;
      previousAudioType = audioSession?.type ?? 'auto';
      // Some WebKit versions reject audioSession.type; that must not block getUserMedia.
      try { if (audioSession) audioSession.type = 'play-and-record'; } catch(_) {}
      const acquired = await navigator.mediaDevices.getUserMedia({audio:{echoCancellation:true,noiseSuppression:true,autoGainControl:true},video:false});
      if (active !== id) { acquired.getTracks().forEach(t=>t.stop()); return; }
      stream = acquired;
      const Audio = window.AudioContext || window.webkitAudioContext;
      if (!Audio) throw new Error('Unavailable');
      ctx = new Audio({latencyHint:'interactive'});
      const resume = () => ctx?.resume().catch(()=>{});
      // A native tap may not count as a web user gesture on some iOS builds.
      // Only show the explicit web gesture if resume has not completed.
      const resumePromise = ctx.resume();
      const gestureTimer = setTimeout(()=>{
        if(active===id && ctx?.state !== 'running') {
          set('Tap to enable audio'); resumeButton.hidden=false; resumeButton.onclick=resume;
        }
      }, 1250);
      try { await resumePromise; } finally {clearTimeout(gestureTimer);resumeButton.hidden=true;resumeButton.onclick=null;}
      if (active !== id) return;
      if (ctx.sampleRate < targetRate || ctx.sampleRate > 192000) throw new Error('Unsupported sample rate');
      source = ctx.createMediaStreamSource(stream);
      processor = ctx.createScriptProcessor(1024,1,1);
      gain = ctx.createGain(); gain.gain.value = 0;
      processor.onaudioprocess = e => {
        if (active !== id) return;
        const input = e.inputBuffer.getChannelData(0);
        const out = [];
        for (let i=0;i<input.length;i++) {
          sum += input[i]; count++; phase += targetRate;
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
        if(bytes.length) {
          // A real audio callback, not just getUserMedia success, confirms the mic is usable.
          if(!started) {
            started=performance.now(); beat=started;
            hardStop=setTimeout(()=>end(id,targetRate === 24000 ? 'cancelled' : 'done', 'session-limit'),30000);
            set(targetRate === 24000 ? 'Cloud voice • Stop anytime' : 'Listening • Stop anytime (30s max)'); send(id,'started',null);
          }
          send(id,'pcm',btoa(String.fromCharCode.apply(null,bytes)));
        }
      };
      stream.getTracks().forEach(t => t.onended = () => end(id,'cancelled','track-ended'));
      processor.connect(gain); gain.connect(ctx.destination); source.connect(processor);
      ctx.onstatechange = () => { if(active === id && ctx && ctx.state !== 'running') end(id,'cancelled','context-'+ctx.state); };
      if (audioSession) audioSession.onstatechange = () => {
        if(active === id && audioSession.state === 'interrupted') end(id,'cancelled','audio-interrupted');
      };
      beat = performance.now();
      watch = setInterval(() => {
        if(active === id && performance.now()-beat > 3500) end(id,'cancelled','heartbeat-expired');
      }, 500);
      set('Waiting for microphone audio…');
    } catch(error) {
      // Do not log voice data; surface only the browser error class.
      end(id,'unavailable',String(error?.name || 'UnknownError').slice(0,60));
    }
  };
  window.addEventListener('pagehide',()=> { if(active) end(active,'cancelled','page-hidden'); });
  document.addEventListener('visibilitychange',()=>{ if(document.hidden && active && started) end(active,'cancelled','panel-hidden'); });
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
