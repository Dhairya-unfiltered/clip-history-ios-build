import SwiftUI
import AVFoundation

@MainActor
final class VoiceRecorder: ObservableObject {
    @Published var transcript = ""
    @Published private(set) var recording = false
    @Published private(set) var processing = false
    @Published private(set) var requestingPermission = false
    @Published private(set) var status = "Ready"
    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var timer: Timer?
    private var work: Task<Void, Never>?
    private var cancellation: VoiceSpeechEngine.Cancellation?
    private var generation = UUID()
    private var warmWork: Task<Void, Never>?
    private var warmCancellation: VoiceSpeechEngine.Cancellation?

    var busy: Bool { recording || processing || requestingPermission }
    var hasModel: Bool { Bundle.main.url(forResource: "ggml-small-q5_1", withExtension: "bin") != nil }

    // Model I/O happens off the UI thread, while this view is open. Successful
    // prewarm eliminates loading the model from the post-recording wait.
    func prewarm() {
        guard warmWork == nil,
              let model = Bundle.main.url(forResource: "ggml-small-q5_1", withExtension: "bin") else { return }
        let flag = VoiceSpeechEngine.Cancellation()
        warmCancellation = flag
        warmWork = Task { 
            await Task.detached(priority: .userInitiated) {
                try? VoiceSpeechEngine.prewarm(model: model, cancellation: flag)
            }.value
        }
    }

    func releaseModel() {
        warmCancellation?.cancel()
        warmWork?.cancel()
        warmCancellation = nil
        warmWork = nil
        Task.detached(priority: .utility) { VoiceSpeechEngine.releaseWarmModel() }
    }

    func start() {
        guard !busy else { return }
        guard hasModel else { status = "Offline model missing. Reinstall the full IPA."; return }
        prewarm()
        requestingPermission = true
        status = "Checking microphone permission…"
        generation = UUID()
        let token = generation
        AVAudioSession.sharedInstance().requestRecordPermission { allowed in
            Task { @MainActor [weak self] in
                guard let self = self, self.generation == token else { return }
                self.requestingPermission = false
                if allowed { self.beginRecording() }
                else { self.status = "Allow microphone access in Settings → Privacy & Security → Microphone." }
            }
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
            guard capture.prepareToRecord() else { throw VoiceSpeechEngine.Failure.unreadableAudio }
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            guard capture.record() else { throw VoiceSpeechEngine.Failure.unreadableAudio }
            recorder = capture
            recording = true
            transcript = ""
            status = "Listening… (up to 30 seconds)"
            timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.stop() }
            }
        } catch {
            endAudio()
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil
            status = "Microphone couldn't start. Try again."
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
        guard let model = Bundle.main.url(forResource: "ggml-small-q5_1", withExtension: "bin") else {
            try? FileManager.default.removeItem(at: url)
            status = "Offline model missing. Reinstall the full IPA."
            return
        }
        let token = generation
        let flag = VoiceSpeechEngine.Cancellation()
        cancellation = flag
        processing = true
        status = "Transcribing on this iPhone…"
        work = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<String, Error> in
                defer { try? FileManager.default.removeItem(at: url) }
                return Result {
                    try VoiceSpeechEngine.transcribe(file: url, model: model, language: .automatic, cancellation: flag)
                }
            }.value
            guard let self = self, self.generation == token else { return }
            self.processing = false
            self.cancellation = nil
            self.work = nil
            switch result {
            case .success(let text):
                self.transcript = text
                self.status = "Review before inserting."
            case .failure(let error):
                self.status = error.localizedDescription
            }
        }
    }

    func cancel() {
        let wasBusy = busy
        generation = UUID()
        cancellation?.cancel()
        cancellation = nil
        work?.cancel()
        work = nil
        requestingPermission = false
        processing = false
        if recorder != nil { endAudio() }
        if let url = recordingURL { try? FileManager.default.removeItem(at: url) }
        recordingURL = nil
        if wasBusy { status = "Stopped. Tap Record to try again." }
    }

    func send() {
        guard !busy else { return }
        status = VoiceTransfer.send(transcript)
            ? "Sent. Return to your text field and tap Paste in the ClipHistory keyboard within 5 minutes."
            : "Couldn't send this text. Ensure it isn't empty or too long."
    }
}

struct VoiceDictationView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = VoiceRecorder()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Label("Offline voice typing", systemImage: "waveform")
                        .font(.title2.weight(.semibold))
                    Text("Record in English, Hindi or Gujarati without selecting a language. Hindi and Gujarati are written with Roman letters. Nothing is uploaded.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Label("Auto language • English, Hindi, Gujarati", systemImage: "globe")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        Button {
                            if model.recording { model.stop() } else { model.start() }
                        } label: {
                            Label(model.recording ? "Stop" : "Record", systemImage: model.recording ? "stop.fill" : "mic.fill")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(model.recording ? .red : .accentColor)
                        .disabled(model.processing || model.requestingPermission || !model.hasModel)
                        if model.busy {
                            Button("Cancel") { model.cancel() }
                                .buttonStyle(.bordered)
                        }
                    }
                    HStack {
                        if model.processing || model.requestingPermission { ProgressView().controlSize(.small) }
                        Text(model.status).font(.footnote).foregroundStyle(.secondary)
                    }
                    if !model.transcript.isEmpty {
                        Text("Transcript").font(.headline)
                        TextEditor(text: $model.transcript)
                            .frame(minHeight: 140)
                            .padding(6)
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.25)))
                        Button {
                            model.send()
                        } label: {
                            Label("Send to keyboard", systemImage: "keyboard")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy || model.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Text("Sending replaces the clipboard with an expiring, device-local transfer. No recording is saved.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("Speech recognition and Roman spellings may vary, especially when languages switch within a sentence. Review names before inserting.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .navigationTitle("Voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { model.cancel(); model.releaseModel(); dismiss() } } }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { model.cancel(); model.releaseModel() }
            if phase == .active { model.prewarm() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notice in
            let raw = notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if raw == AVAudioSession.InterruptionType.began.rawValue { model.cancel() }
        }
        .onAppear { model.prewarm() }
        .onDisappear { model.cancel(); model.releaseModel() }
    }
}
