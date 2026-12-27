import SwiftUI
import UIKit
import AVFoundation

@MainActor final class SarvamAppVoiceModel: ObservableObject {
    @Published var status = ""
    @Published var hasKey = SarvamKeyStore.load() != nil
    @Published var editingKey = SarvamKeyStore.load() == nil
    @Published var savingKey = false
    @Published var state: KeyboardVoiceSession.State = .idle
    @Published var transcript = ""
    weak var container: UIView?
    private var session: KeyboardVoiceSession?
    var busy: Bool { state == .starting || state == .recording || state == .processing || savingKey }
    func save(_ key: String, scrubFloating: @escaping (String) -> Bool) {
        guard !savingKey, SarvamKeyStore.save(key) else { status = "Invalid key or Keychain unavailable."; return }
        savingKey = true
        status = "Saving privately…"
        HistoryStore.shared.scrubExactSecretAsync(key) { [weak self] ok in
            let scrubbed = ok && scrubFloating(key)
            if !scrubbed { _ = SarvamKeyStore.remove() }
            guard let self else { return }
            self.savingKey = false
            guard scrubbed else {
                self.status = "Could not remove matching history. Key not enabled."
                self.hasKey = false
                self.editingKey = true
                return
            }
            self.hasKey = true
            self.editingKey = false
            self.status = ""
        }
    }
    func start() {
        guard !busy, let container else { return }
        guard let key = SarvamKeyStore.load() else { hasKey = false; editingKey = true; return }
        transcript = ""
        state = .starting
        status = "Connecting…"
        let granted: (Bool) -> Void = { [weak self, weak container] allowed in
            Task { @MainActor in
                guard let self, let container, self.state == .starting else { return }
                guard allowed else { self.state = .idle; self.status = "Enable microphone in Settings and retry."; return }
                let session = KeyboardVoiceSession()
                self.session = session
                session.startSarvam(in: container, explicitConsent: true, key: key, onState: { [weak self] state in
                    guard let self else { return }
                    self.state = state
                    switch state {
                    case .idle: self.status = ""
                    case .starting: self.status = "Connecting…"
                    case .recording: self.status = "Listening…"
                    case .processing: self.status = "Transcribing…"
                    case .failed(let error):
                        self.status = error
                        if error == SarvamVoiceError.auth.localizedDescription { self.editingKey = true }
                    }
                }, onResult: { [weak self] result in
                    self?.transcript = result.text
                    self?.status = result.reviewReason ?? "Review before sending."
                })
            }
        }
        if #available(iOS 17.0, *) { AVAudioApplication.requestRecordPermission(completionHandler: granted) }
        else { AVAudioSession.sharedInstance().requestRecordPermission(granted) }
    }
    func stop() { session?.stop() }
    func cancel() { session?.cancel(); session = nil; state = .idle; status = "" }
    func send() {
        status = VoiceTransfer.send(transcript) ? "Sent. Return to the text field and tap Paste." : "Could not send. Check transcript."
    }
}

private struct SarvamAppSurface: UIViewRepresentable {
    let model: SarvamAppVoiceModel
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.clipsToBounds = true; model.container = view; return view
    }
    func updateUIView(_ uiView: UIView, context: Context) { model.container = uiView }
}

struct VoiceDictationView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = SarvamAppVoiceModel()
    @State private var draft = ""
    let scrubFloating: (String) -> Bool
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if model.editingKey {
                        Text(SarvamKeyStore.consent).font(.footnote)
                        Text("On free signing, keyboard storage may be separate. Paste your key in its one-time setup too. Keep floating capture off during setup.")
                            .font(.caption).foregroundStyle(.secondary)
                        SecureField("Sarvam API key", text: $draft)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                        Button("Paste API key") {
                            if let value = UIPasteboard.general.string, SarvamKeyStore.valid(value) { draft = value }
                            else { model.status = "Clipboard does not contain a valid API key." }
                        }.disabled(model.savingKey)
                        Button("Save private key") {
                            model.save(draft, scrubFloating: scrubFloating); draft = ""
                        }.buttonStyle(.borderedProminent).disabled(model.savingKey)
                    } else {
                        Text("Sarvam · English, Hinglish, Gujlish").font(.headline)
                        HStack(spacing: 14) {
                            Button { model.cancel() } label: {
                                Image(systemName: "xmark").frame(maxWidth: .infinity).padding(8)
                            }.buttonStyle(.bordered).accessibilityLabel("Cancel voice")
                            Button {
                                if model.state == .recording { model.stop() } else { model.start() }
                            } label: {
                                Image(systemName: model.state == .recording ? "checkmark" : "mic.fill")
                                    .frame(maxWidth: .infinity).padding(8)
                            }.buttonStyle(.borderedProminent)
                                .disabled(model.state == .starting || model.state == .processing)
                                .accessibilityLabel(model.state == .recording ? "Confirm voice" : "Record")
                        }
                        if model.status == SarvamVoiceError.quota.localizedDescription {
                            Button("Change key") { model.editingKey = true }
                        }
                    }
                    if model.state == .starting || model.state == .processing { ProgressView().controlSize(.small) }
                    if !model.status.isEmpty { Text(model.status).font(.footnote) }
                    SarvamAppSurface(model: model).frame(height: model.busy ? 52 : 0)
                    if !model.transcript.isEmpty {
                        TextEditor(text: $model.transcript).frame(minHeight: 100)
                        Button("Send to keyboard") { model.send() }.buttonStyle(.bordered).disabled(model.busy)
                    }
                }.padding()
            }
            .navigationTitle("Voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { model.cancel(); dismiss() } } }
        }
        .onChange(of: scenePhase) { phase in if phase == .background { draft = ""; model.cancel() } }
        .onDisappear { draft = ""; model.cancel() }
    }
}
