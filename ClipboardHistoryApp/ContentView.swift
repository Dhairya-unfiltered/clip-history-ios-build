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
    @State private var confirmClear = false
    @State private var batchPage = 0
    @State private var showVoice = false
    @State private var showSpeechShortcuts = false
    @State private var micPermission = ClipMicAccess.current

    var body: some View {
        NavigationStack {
            List {
                Section {
                    captureCard
                } header: { Text("Floating capture") }
                if !monitor.sharedHistory {
                    Section("Keyboard sync") {
                        Text("Pair once to sync copies automatically while ClipHistory or its floating window is running. Everything stays on this phone.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button(monitor.localSyncConfigured ? "Copy pairing key again" : "Enable & copy pairing key") {
                            monitor.copyLocalPairingKey()
                        }
                        Text("Copy the setup key, open keyboard History → Auto sync, and paste it there. The key temporarily replaces your clipboard and expires after two minutes.")
                            .font(.caption).foregroundStyle(.secondary)
                        if monitor.localSyncConfigured {
                            Button("Retry local connection") { monitor.retryLocalSync() }
                            Button("Disable local sync", role: .destructive) { monitor.disableLocalSync() }
                        }
                        if let notice = monitor.localSyncNotice {
                            Text(notice).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                if monitor.isActive || monitor.hasUnreadableSession || monitor.requiresBatchAction || (!monitor.items.isEmpty && !monitor.transferPrepared) {
                    Section { batch } header: { Text("Captured clips") }
                } else if monitor.transferPrepared {
                    Section { transferred }
                }
                Section {
                    Button { showVoice = true } label: {
                        toolRow("Voice", detail: monitor.isActive || monitor.isStarting ? "Stop floating capture first" : "Sarvam dictation", icon: "mic")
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
                    Button { showSpeechShortcuts = true } label: {
                        toolRow("Speech shortcuts", detail: "Say a phrase to insert your saved text", icon: "text.badge.plus")
                    }.buttonStyle(.plain)
                    Button { showEmojiShortcuts = true } label: {
                        toolRow("Emoji shortcuts", detail: "Customize emoji search", icon: "face.smiling")
                    }
                    .buttonStyle(.plain)
                } header: { Text("Keyboard tools") }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("ClipHistory")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { preferences = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showSpeechShortcuts) { SpeechShortcutView(monitor: monitor) }
            .sheet(isPresented: $showEmojiShortcuts) {
                EmojiShortcutView(sharedHistory: monitor.sharedHistory, transfer: monitor.exportToKeyboard)
            }
            .sheet(isPresented: $preferences) { settings }
            .sheet(isPresented: $showVoice) { VoiceDictationView(scrubFloating: { monitor.scrubExactSecret($0) }) }
            .alert("Send captured clips?", isPresented: $confirmSend) {
                Button("Send") { monitor.exportToKeyboard() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Open the ClipHistory keyboard before copying anything else to import the prepared local transfer.")
            }
            .confirmationDialog("Clear saved capture batch?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear saved batch", role: .destructive) { monitor.clearSession(); batchPage = 0 }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Only the floating capture batch is cleared, not your keyboard history.") }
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
                    Text(monitor.isStarting ? "Starting…" : monitor.isActive ? ((monitor.requiresBatchAction || monitor.pausedForMedia) ? "Capture paused" : "Capture active") : "Capture off")
                        .font(.headline)
                    Text(monitor.automaticSync
                         ? "Copies wait safely for your keyboard while floating capture is on."
                         : "Collect copied items while the floating window is on.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            Button {
                monitor.togglePiP()
            } label: {
                Label(monitor.isStarting ? "Starting…" : monitor.isActive ? "Stop capture" : "Start capture",
                      systemImage: monitor.isActive ? "pip.exit" : "pip.enter")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity)
            .background(Color(uiColor: .label), in: RoundedRectangle(cornerRadius: 11))
            .opacity(monitor.isStarting ? 0.45 : 1)
            .disabled(monitor.isStarting)
            if let sync = monitor.autoSyncNotice, monitor.sharedHistory {
                Text(sync).font(.footnote).foregroundStyle(.secondary)
            }
            if let message = monitor.errorMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 8)
    }

    private var batch: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(monitor.automaticSync ? "Pending keyboard sync" : "Captured this session").font(.headline)
                Spacer()
                Text("\(monitor.items.count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            if monitor.items.isEmpty {
                Text("Copy something while the floating window is active.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(monitor.items.dropFirst(min(batchPage * 100, max(0, (monitor.items.count - 1) / 100 * 100))).prefix(100))) { clip in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: clip.text.hasPrefix("http") ? "link" : "text.alignleft")
                                .foregroundStyle(.secondary)
                            Text(clip.text)
                                .font(.body)
                                .lineSpacing(2)
                                .lineLimit(3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button(role: .destructive) { monitor.remove([clip.id]) } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove captured clip")
                            .disabled(monitor.autoSyncInFlight)
                        }
                        .padding(.vertical, 11)
                        if clip.id != monitor.items.last?.id { Divider() }
                    }
                }
                if monitor.items.count > 100 {
                    HStack {
                        Button("Previous") { batchPage = max(0, batchPage - 1) }.disabled(batchPage == 0)
                        Spacer()
                        Text("Page \(min(batchPage, (monitor.items.count - 1) / 100) + 1)").font(.caption)
                        Spacer()
                        Button("Next") { batchPage = min(batchPage + 1, (monitor.items.count - 1) / 100) }.disabled(batchPage >= (monitor.items.count - 1) / 100)
                    }.buttonStyle(.borderless)
                }
                Button {
                    if monitor.sharedHistory { monitor.exportToKeyboard() } else { confirmSend = true }
                } label: {
                    Label(monitor.sharedHistory ? "Retry automatic sync" : (monitor.localSyncConfigured ? "Send manually" : "Send to keyboard"),
                          systemImage: monitor.sharedHistory ? "arrow.triangle.2.circlepath" : "arrow.down.to.line")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.bordered)
                .tint(.primary)
                .disabled(monitor.autoSyncInFlight)
            }
            if monitor.hasUnreadableSession { Button("Retry saved batch") { monitor.retrySessionRead() } }
            if !monitor.items.isEmpty || monitor.hasUnreadableSession || monitor.requiresBatchAction {
                Button("Clear saved batch", role: .destructive) { confirmClear = true }.font(.subheadline)
                    .disabled(monitor.autoSyncInFlight)
            }
        }
        .padding(.vertical, 4)
    }

    private var transferred: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(monitor.sharedHistory ? "Sent to your keyboard" : "Transfer ready", systemImage: "checkmark.circle")
                .font(.headline)
                .foregroundStyle(.primary)
            Text(monitor.sharedHistory ? "Your captured batch is in keyboard history." : "Open the ClipHistory keyboard to import the batch before copying anything else.")
                .font(.subheadline).foregroundStyle(.secondary)
            if !monitor.sharedHistory {
                Button("Send again") { confirmSend = true }
                    .font(.subheadline.weight(.medium))
                Button("Clear saved batch", role: .destructive) { confirmClear = true }.font(.subheadline)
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
                    Text("The keyboard learns frequently typed individual words on your phone. Long-press the suggestion strip to manage or clear learning. No manual dictionary or sync is required.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Privacy") {
                    Label("On-device storage", systemImage: "lock")
                    Text("The main app captures only while floating capture is active. Full clipboard history lives in the keyboard. iOS may request clipboard permission and can restrict background capture; overwritten text cannot be recovered. Voice uses Sarvam cloud only when you tap the microphone; your API key stays in your device’s private Keychain.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { preferences = false } } }
        }
    }
}
