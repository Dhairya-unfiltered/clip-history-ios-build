import SwiftUI
import AVFoundation
import UIKit

@MainActor
final class VoiceRecorder: ObservableObject {
    @Published var transcript = ""
    @Published private(set) var recording = false
    @Published private(set) var processing = false
    @Published private(set) var requestingPermission = false
    @Published private(set) var status = "Ready"
    @Published private(set) var permissionGranted = false
    @Published private(set) var permissionDenied = false
    enum VoiceMode: String, CaseIterable, Identifiable {
        case enhanced = "Enhanced", quick = "Quick"
        var id: String { rawValue }
    }
    @Published private(set) var mode: VoiceMode = .quick
    @Published private(set) var enhancedInstalled = false
    @Published private(set) var enhancedResident = false
    @Published private(set) var enhancedReleaseCount = 0
    private var selectedManually = false
    private var enhancedService: Any?
    private var enhancedPrep: Task<Void, Never>?

    private let webVoice = KeyboardVoiceWASM(maximumFrames: 480000)
    private weak var surface: UIView?
    private var warmStarted = false
    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var processingURL: URL?
    private var timer: Timer?
    private var work: Task<Void, Never>?
    private var generation = UUID()

    var busy: Bool { recording || processing || requestingPermission }
    var hasModel: Bool {
        mode == .enhanced ? enhancedInstalled : KeyboardVoiceWASM.isBundled && VoiceLanguage(rawValue: "auto") != nil
    }
    func refreshModelChoice() {
        if #available(iOS 18.0, *) {
            enhancedInstalled = (try? IndicFlexModelFiles.modelDirectory()) != nil
        } else { enhancedInstalled = false }
        if !selectedManually && enhancedInstalled { mode = .enhanced }
        if !enhancedInstalled && mode == .enhanced && !busy {
            // Selection is explicit. Do not silently transcribe with a different model.
            status = "Enhanced model is not installed. Download it or choose Quick."
        }
    }
    func chooseMode(_ value: VoiceMode) {
        guard !busy else { return }
        selectedManually = true
        mode = value
        if value == .quick { releaseEnhanced() }
        status = hasModel ? "Ready" : "Download the enhanced model before recording."
    }
    @available(iOS 18.0, *)
    private func service() -> IndicFlexService {
        if let existing = enhancedService as? IndicFlexService { return existing }
        let created = IndicFlexService()
        enhancedService = created
        return created
    }
    private func releaseEnhanced() {
        enhancedPrep?.cancel()
        enhancedPrep = nil
        if #available(iOS 18.0, *), let service = enhancedService as? IndicFlexService {
            enhancedReleaseCount += 1
            Task { [weak self] in
                await service.release()
                self?.enhancedReleaseCount -= 1
            }
        }
        enhancedService = nil
        enhancedResident = false
    }
    func memoryWarning() {
        if mode == .enhanced && busy {
            cancel()
            status = "iPhone released the enhanced model. Try a shorter recording."
        } else { releaseEnhanced() }
    }

    func attachSurface(_ view: UIView) {
        surface = view
    }

    func detachSurface(_ view: UIView) {
        if surface === view {
            cancel()
            surface = nil
        }
    }

    func refreshPermission() {
        let permission: AVAudioSession.RecordPermission = AVAudioSession.sharedInstance().recordPermission
        permissionGranted = permission == .granted
        permissionDenied = permission == .denied
    }

    /// First-time setup is independent of dictation: no audio is recorded.
    func enableMicrophone() { requestPermission(recordAfterGrant: false) }

    func start() {
        guard !busy else { return }
        refreshModelChoice()
        guard hasModel else { status = mode == .enhanced ? "Download the enhanced model or choose Quick." : "Offline voice assets missing. Reinstall the full IPA."; return }
        if mode == .quick && surface?.window == nil { status = "Voice panel not ready. Tap Record again."; return }
        requestPermission(recordAfterGrant: true)
    }

    private func requestPermission(recordAfterGrant: Bool) {
        guard !busy else { return }
        requestingPermission = true
        status = "Checking microphone permission…"
        generation = UUID()
        let token = generation
        let answer: (Bool) -> Void = { allowed in
            Task { @MainActor [weak self] in
                guard let self = self, self.generation == token else { return }
                self.requestingPermission = false
                self.refreshPermission()
                if allowed {
                    if recordAfterGrant { self.beginRecording() }
                    else { self.status = "Microphone enabled. Return to your keyboard and tap its mic." }
                } else { self.status = "Enable ClipHistory in Settings → Privacy & Security → Microphone." }
            }
        }
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission(completionHandler: answer)
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission(answer)
        }
    }

    private func beginRecording() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        recordingURL = url
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            let capture = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ])
            guard capture.prepareToRecord() else { throw RecordingError.unreadable }
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            // Enforce the engine's 30-second batch limit even if the UI timer fires late.
            guard capture.record(forDuration: 30) else { throw RecordingError.unreadable }
            recorder = capture
            recording = true
            transcript = ""
            status = "Listening… Tap Stop when finished."
            timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.stop() }
            }
            let token = generation
            // Show model panel while recording, then warm weights/context in WebKit.
            // This is model preparation only; PCM is not transferred until Stop.
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.generation == token, self.recording else { return }
                if self.mode == .enhanced { self.warmEnhanced(token: token) }
                else { self.warmModel() }
            }
        } catch {
            endAudio()
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil
            status = "Microphone couldn't start. Try again."
        }
    }

    private func warmEnhanced(token: UUID) {
        guard #available(iOS 18.0, *), let directory = try? IndicFlexModelFiles.modelDirectory() else { return }
        let service = service()
        enhancedResident = true
        enhancedPrep = Task { [weak self] in
            do {
                try await service.prepare(directory: directory)
            } catch {
                guard let self, self.generation == token else { return }
                self.enhancedResident = false
            }
        }
    }

    private func warmModel() {
        guard let surface = surface, surface.window != nil,
              let automatic = VoiceLanguage(rawValue: "auto") else { return }
        let token = generation
        warmStarted = true
        webVoice.prepare(in: surface, language: automatic) { [weak self] result in
            guard let self = self, self.generation == token else { return }
            if case .failure = result {
                // Preserve the actual recording. Try a cold engine only after Stop.
                self.warmStarted = false
            }
        }
    }

    private func endAudio() {
        timer?.invalidate()
        timer = nil
        recorder?.stop()
        recorder = nil
        recording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func stop() {
        guard recording, let url = recordingURL else { return }
        endAudio()
        recordingURL = nil
        processingURL = url
        processing = true
        status = "Transcribing locally…"
        let token = generation
        work = Task { [weak self] in
            let audio = await Task.detached(priority: .userInitiated) { () -> Result<[Float], Error> in
                // No recording is retained. Remove the protected temporary file as soon as it is read.
                defer { try? FileManager.default.removeItem(at: url) }
                return Result { try Self.readAudio(url) }
            }.value
            guard let self = self, self.generation == token else { return }
            self.processingURL = nil
            self.work = nil
            switch audio {
            case .success(let samples): self.transcribe(samples, token: token)
            case .failure(let error): self.complete(.failure(error), token: token)
            }
        }
    }

    private func transcribe(_ samples: [Float], token: UUID) {
        if mode == .enhanced {
            transcribeEnhanced(samples, token: token)
            return
        }
        guard let surface = surface, surface.window != nil,
              let automatic = VoiceLanguage(rawValue: "auto") else {
            complete(.failure(RecordingError.modelUnavailable), token: token)
            return
        }
        let finish: (Result<VoiceRecognitionResult, Error>) -> Void = { [weak self] result in
            self?.complete(result, token: token)
        }
        if warmStarted {
            webVoice.transcribe(samples: samples, completion: finish)
        } else {
            webVoice.start(in: surface, samples: samples, language: automatic, completion: finish)
        }
    }

    private func transcribeEnhanced(_ samples: [Float], token: UUID) {
        guard #available(iOS 18.0, *) else {
            complete(.failure(IndicFlexInstallError.unsupported), token: token)
            return
        }
        guard let directory = try? IndicFlexModelFiles.modelDirectory() else {
            complete(.failure(IndicFlexInstallError.notInstalled), token: token)
            return
        }
        let service = service()
        enhancedResident = true
        work = Task { [weak self] in
            do {
                let response = try await service.transcribe(samples: samples, directory: directory) { phase in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.processing else { return }
                        switch phase {
                        case .preparing: self.status = "Preparing enhanced voice…"
                        case .transcribing(let fraction):
                            self.status = fraction > 0 ? "Transcribing locally… \(Int(fraction * 100))%" : "Transcribing locally…"
                        }
                    }
                }
                guard let self, self.generation == token, !Task.isCancelled else { return }
                let text = VoiceText.romanize(response.text, language: .automatic)
                let note = response.completedWindows < response.totalWindows
                    ? "Some of the recording may be missing. Review before sending."
                    : "Review your text before sending."
                self.complete(.success(VoiceRecognitionResult(text: text, requiresReview: true, reviewReason: note)), token: token)
            } catch {
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.releaseEnhanced()
                self.complete(.failure(error), token: token)
            }
        }
    }

    private func complete(_ result: Result<VoiceRecognitionResult, Error>, token: UUID) {
        guard generation == token else { return }
        work = nil
        webVoice.cancel()
        warmStarted = false
        processing = false
        switch result {
        case .success(let recognition):
            transcript = recognition.text
            status = recognition.reviewReason ?? "Review your text."
        case .failure(let error):
            status = error.localizedDescription
        }
    }

    func cancel() {
        let wasBusy = busy
        generation = UUID()
        work?.cancel()
        work = nil
        releaseEnhanced()
        webVoice.cancel()
        warmStarted = false
        requestingPermission = false
        processing = false
        if recorder != nil { endAudio() }
        if let url = recordingURL { try? FileManager.default.removeItem(at: url) }
        if let url = processingURL { try? FileManager.default.removeItem(at: url) }
        recordingURL = nil
        processingURL = nil
        if wasBusy { status = "Stopped. Tap Record again." }
    }

    func send() {
        guard !busy else { return }
        status = VoiceTransfer.send(transcript)
            ? "Sent. Return to your text field and tap Paste in the ClipHistory keyboard within 5 minutes."
            : "Couldn't send this text. Ensure it isn't empty or too long."
    }

    private enum RecordingError: LocalizedError {
        case unreadable, empty, tooLong, modelUnavailable
        var errorDescription: String? {
            switch self {
            case .unreadable: return "Couldn't read that recording. Please try again."
            case .empty: return "No clear speech detected. Try again."
            case .tooLong: return "Recording exceeded 30 seconds. Try a shorter one."
            case .modelUnavailable: return "Offline voice model couldn't open. Tap Record to retry."
            }
        }
    }

    nonisolated private static func readAudio(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.sampleRate == 16000, file.processingFormat.channelCount == 1,
              file.length > 0 else { throw RecordingError.unreadable }
        guard file.length <= 480000 else { throw RecordingError.tooLong }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw RecordingError.unreadable
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength >= 5600 else { throw RecordingError.empty }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        // The shared offline engine performs the same conservative silence check for both
        // keyboard and app. Do not reject quiet recordings using a stricter second threshold.
        return samples
    }
}

/// Visible app model status. The same engine class and signed .appex assets are reused;
/// the view itself never requests microphone access.
private struct AppVoiceModelSurface: UIViewRepresentable {
    let recorder: VoiceRecorder
    final class Coordinator {
        weak var recorder: VoiceRecorder?
        init(_ recorder: VoiceRecorder) { self.recorder = recorder }
    }
    func makeCoordinator() -> Coordinator { Coordinator(recorder) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.clipsToBounds = true
        recorder.attachSurface(view)
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) { recorder.attachSurface(uiView) }
    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.recorder?.detachSurface(uiView)
    }
}

struct VoiceDictationView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = VoiceRecorder()
    @ObservedObject private var installer = IndicFlexInstaller.shared

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Label("Auto language · Offline", systemImage: "waveform")
                        .font(.headline)
                    Text("English · Hinglish · Gujlish")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    IndicFlexDownloadPanel(modelInUse: model.busy || model.enhancedResident || model.enhancedReleaseCount > 0)
                    Picker("Voice model", selection: Binding(get: { model.mode }, set: { model.chooseMode($0) })) {
                        ForEach(VoiceRecorder.VoiceMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.busy || installer.busy)
                    Text(model.mode == .enhanced ? "Enhanced voice is processed in the app. Review and send to the keyboard when finished." : "Quick voice uses the small bundled model. Keyboard voice always uses Quick.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !model.permissionGranted {
                        Button {
                            if model.permissionDenied {
                                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                            } else { model.enableMicrophone() }
                        } label: {
                            Label(model.permissionDenied ? "Open microphone settings" : "Enable microphone", systemImage: "mic.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.requestingPermission)
                        Text("One-time setup for the keyboard. No recording starts when you enable access.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 12) {
                        Button {
                            if model.recording { model.stop() } else { model.start() }
                        } label: {
                            Label(model.recording ? "Stop" : "Record", systemImage: model.recording ? "stop.fill" : "mic.fill")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(model.recording ? .red : .accentColor)
                        .disabled(model.processing || model.requestingPermission || installer.busy || !model.hasModel || !model.permissionGranted)
                        if model.busy {
                            Button("Cancel") { model.cancel() }
                                .buttonStyle(.bordered)
                        }
                    }
                    HStack(spacing: 8) {
                        if model.processing || model.requestingPermission { ProgressView().controlSize(.small) }
                        Text(model.hasModel ? model.status : model.mode == .enhanced ? "Download the enhanced model or choose Quick." : "Offline voice assets missing. Reinstall the full IPA.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    // Keep this container attached so prewarming can begin as soon as
                    // recording actually starts. It has no content or capture when idle.
                    AppVoiceModelSurface(recorder: model)
                        .frame(height: model.recording || model.processing ? 32 : 0)
                    if !model.transcript.isEmpty {
                        Text("Transcript").font(.headline)
                        TextEditor(text: $model.transcript)
                            .frame(minHeight: 125)
                            .padding(6)
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.25)))
                            .disabled(model.busy)
                        Button {
                            model.send()
                        } label: {
                            Label("Send to keyboard", systemImage: "keyboard")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy || model.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Text("Review before sending. Sending replaces the clipboard with a local, expiring transfer.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(20)
            }
            .navigationTitle("Voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { model.cancel(); dismiss() } } }
        }
        .onAppear { model.refreshPermission(); model.refreshModelChoice() }
        .onChange(of: scenePhase) { phase in
            if phase == .background { model.cancel() }
            if phase == .active { model.refreshPermission(); model.refreshModelChoice() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notice in
            let raw = notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if raw == AVAudioSession.InterruptionType.began.rawValue { model.cancel() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in model.memoryWarning() }
        .onChange(of: installer.state) { _ in model.refreshModelChoice() }
        .onDisappear { model.cancel() }
    }
}
