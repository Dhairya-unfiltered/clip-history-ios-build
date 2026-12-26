import SwiftUI
import UIKit

@MainActor final class SarvamAppVoiceModel: ObservableObject {
    @Published var status = "Set up your personal Sarvam key."
    @Published var hasKey = SarvamKeyStore.load() != nil
    @Published var state: KeyboardVoiceSession.State = .idle
    @Published var transcript = ""
    weak var container: UIView?
    private var session: KeyboardVoiceSession?
    var busy: Bool { state == .starting || state == .recording || state == .processing }
    func save(_ key: String) {
        hasKey = SarvamKeyStore.save(key)
        status = hasKey ? "Key saved privately for this app." : "Invalid key or Keychain unavailable."
    }
    func remove() {
        cancel()
        if SarvamKeyStore.remove() { hasKey = false; status = "App key removed." }
        else { status = "Could not remove key." }
    }
    func start() {
        guard !busy, let container, let key = SarvamKeyStore.load() else { return }
        transcript = ""
        let session = KeyboardVoiceSession()
        self.session = session
        session.startSarvam(in: container, explicitConsent: true, key: key, onState: { [weak self] state in
            guard let self else { return }
            self.state = state
            switch state {
            case .idle: self.status = "Ready"
            case .starting: self.status = "Connecting to Sarvam…"
            case .recording: self.status = "Listening · Tap Stop"
            case .processing: self.status = "Sarvam · Finishing transcript…"
            case .failed(let error): self.status = error
            }
        }, onResult: { [weak self] result in
            self?.transcript = result.text
            self?.status = "Review before sending."
        })
    }
    func stop() { session?.stop() }
    func cancel() { session?.cancel(); session = nil; state = .idle }
    func send() {
        status = VoiceTransfer.send(transcript) ? "Sent. Return to your text field and tap Paste." : "Could not send. Check the transcript."
    }
}

private struct SarvamAppSurface: UIViewRepresentable {
    let model: SarvamAppVoiceModel
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.clipsToBounds = true
        model.container = view
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) { model.container = uiView }
}

struct SarvamAppVoiceView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = SarvamAppVoiceModel()
    @State private var draft = ""
    @State private var removeConfirm = false
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(SarvamKeyStore.consent).font(.footnote)
                    Text("The keyboard may have separate private storage on a free-signed install. Set up the same key inside the keyboard for direct typing; the app key stays here.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !model.hasKey {
                        SecureField("Sarvam API key", text: $draft)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                        Button("Save private key") { model.save(draft); draft = "" }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Remove app key", role: .destructive) { removeConfirm = true }.disabled(model.busy)
                        Button(model.state == .recording ? "Stop" : "Record with Sarvam") {
                            if model.state == .recording { model.stop() } else { model.start() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.state == .starting || model.state == .processing)
                        if model.busy { Button("Cancel") { model.cancel() } }
                    }
                    Text(model.status).font(.footnote)
                    SarvamAppSurface(model: model).frame(height: model.busy ? 52 : 0)
                    if !model.transcript.isEmpty {
                        TextEditor(text: $model.transcript).frame(minHeight: 100)
                        Button("Send to keyboard") { model.send() }.buttonStyle(.bordered).disabled(model.busy)
                    }
                }.padding()
            }
            .navigationTitle("Sarvam cloud voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { model.cancel(); dismiss() } } }
        }
        .confirmationDialog("Remove this app's Sarvam key?", isPresented: $removeConfirm) {
            Button("Remove", role: .destructive) { model.remove() }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: scenePhase) { phase in if phase == .background { draft = ""; model.cancel() } }
        .onDisappear { draft = ""; model.cancel() }
    }
}
