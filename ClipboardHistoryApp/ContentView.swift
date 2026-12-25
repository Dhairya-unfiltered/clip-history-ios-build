import SwiftUI
import UIKit
import AVFoundation

private enum ClipMicAccess: Equatable {
    case allowed, undecided, denied
    static var current: Self {
        if #available(iOS 17.0, *) {
            let value = AVAudioApplication.shared.recordPermission
            if value == .granted { return .allowed }
            if value == .undetermined { return .undecided }
            return .denied
        }
        let value = AVAudioSession.sharedInstance().recordPermission
        if value == .granted { return .allowed }
        if value == .undetermined { return .undecided }
        return .denied
    }
    static func request(_ completion: @escaping () -> Void) {
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission { _ in DispatchQueue.main.async { completion() } }
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission { _ in DispatchQueue.main.async { completion() } }
        }
    }
}

struct ContentView: View {
    @StateObject private var monitor = CaptureMonitor()
    @Environment(\.scenePhase) private var scenePhase
    @State private var preferences = false
    @State private var showEmojiShortcuts = false
    @State private var confirmSend = false
    @State private var showVoice = false
    @State private var micPermission = ClipMicAccess.current

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { showVoice = true } label: {
                        toolRow("Offline voice", detail: monitor.isActive || monitor.isStarting ? "Stop floating capture first" : "Dictate without internet", icon: "mic")
                    }
                    .buttonStyle(.plain)
                    .disabled(monitor.isActive || monitor.isStarting)
                    if micPermission != .allowed {
                        Button {
                            if micPermission == .undecided {
                                ClipMicAccess.request { micPermission = ClipMicAccess.current }
                            } else if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            toolRow("Enable keyboard microphone", detail: "Allow access once", icon: "mic.circle")
                        }
                        .buttonStyle(.plain)
                    }
                    Button { showEmojiShortcuts = true } label: {
                        toolRow("Emoji shortcuts", detail: "Customize emoji search", icon: "face.smiling")
                    }
                    .buttonStyle(.plain)
                } header: { Text("Keyboard tools") }
                Section {
                    captureCard
                } header: { Text("Floating clipboard") }
                if monitor.isActive || (!monitor.items.isEmpty && !monitor.transferPrepared) {
                    Section { batch } header: { Text("Current session") }
                } else if monitor.transferPrepared {
                    Section { transferred }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("ClipHistory")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { preferences = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showEmojiShortcuts) {
                EmojiShortcutView(sharedHistory: monitor.sharedHistory, transfer: monitor.exportToKeyboard)
            }
            .sheet(isPresented: $preferences) { settings }
            .sheet(isPresented: $showVoice) { VoiceDictationView() }
            .alert("Send captured clips?", isPresented: $confirmSend) {
                Button("Send") { monitor.exportToKeyboard() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Open the ClipHistory keyboard before copying anything else to import the prepared local transfer.")
            }
            .onAppear {
                monitor.setForeground(scenePhase == .active)
                micPermission = ClipMicAccess.current
            }
            .onChange(of: scenePhase) { phase in
                monitor.setForeground(phase == .active)
                if phase == .active { micPermission = ClipMicAccess.current }
            }
        }
    }

    private func toolRow(_ title: String, detail: String, icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .foregroundStyle(.primary)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }

    private var captureCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                PiPPreview(monitor: monitor)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .frame(width: 112)
                    .background(Color.black, in: RoundedRectangle(cornerRadius: 8))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(monitor.isStarting ? "Starting…" : monitor.isActive ? "Capture active" : "Capture off")
                        .font(.headline)
                    Text("Collect copied items while the floating window is on.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            Button {
                monitor.togglePiP()
            } label: {
                Label(monitor.isStarting ? "Starting…" : monitor.isActive ? "Stop capture" : "Start floating capture",
                      systemImage: monitor.isActive ? "pip.exit" : "pip.enter")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(monitor.isStarting)
            if let message = monitor.errorMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 8)
    }

    private var batch: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Captured this session").font(.headline)
                Spacer()
                Text("\(monitor.items.count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            if monitor.items.isEmpty {
                Text("Copy something while the floating window is active.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(monitor.items) { clip in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: clip.text.hasPrefix("http") ? "link" : "text.alignleft")
                                .foregroundStyle(.secondary)
                            Text(clip.text)
                                .lineLimit(3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button(role: .destructive) { monitor.remove([clip.id]) } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove captured clip")
                        }
                        .padding(.vertical, 11)
                        if clip.id != monitor.items.last?.id { Divider() }
                    }
                }
                Button {
                    if monitor.sharedHistory { monitor.exportToKeyboard() } else { confirmSend = true }
                } label: {
                    Label("Send to keyboard", systemImage: "arrow.down.to.line")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.vertical, 4)
    }

    private var transferred: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(monitor.sharedHistory ? "Sent to your keyboard" : "Transfer ready", systemImage: "checkmark.circle.fill")
                .font(.headline)
                .foregroundStyle(.green)
            Text(monitor.sharedHistory ? "Your captured batch is in keyboard history." : "Open the ClipHistory keyboard to import the batch before copying anything else.")
                .font(.subheadline).foregroundStyle(.secondary)
            if !monitor.sharedHistory {
                Button("Send again") { confirmSend = true }
                    .font(.subheadline.weight(.medium))
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var settings: some View {
        NavigationStack {
            List {
                Section("Keyboard") {
                    Button("Open iPhone Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    Text("Add ClipHistory under General → Keyboard → Keyboards and enable Allow Full Access to capture copied text and paste using the keyboard.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Predictive text") {
                    Text("The keyboard learns frequently typed individual words on your phone. Tap Suggestions when its suggestion bar is empty to manage or clear learning. No manual dictionary or sync is required.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Privacy") {
                    Label("On-device storage", systemImage: "lock")
                    Text("The main app captures only while floating capture is active. Full clipboard history lives in the keyboard. iOS may request clipboard permission and can restrict background capture; overwritten text cannot be recovered.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { preferences = false } } }
        }
    }
}
