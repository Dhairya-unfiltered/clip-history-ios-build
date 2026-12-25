import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var monitor = CaptureMonitor()
    @Environment(\.scenePhase) private var scenePhase
    @State private var preferences = false
    @State private var showEmojiShortcuts = false
    @State private var confirmSend = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    captureCard
                    if monitor.isActive || (!monitor.items.isEmpty && !monitor.transferPrepared) {
                        batch
                    } else if monitor.transferPrepared {
                        transferred
                    }
                    Button {
                        showEmojiShortcuts = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "face.smiling")
                                .font(.system(size: 24, weight: .medium))
                                .frame(width: 32)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Emoji shortcuts").font(.headline)
                                Text("Personalize emoji search").font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .foregroundStyle(.primary)
                        .padding(16)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 15))
                    }
                    .buttonStyle(.plain)
                }
                .padding(20)
            }
            .background(Color(uiColor: .systemGroupedBackground))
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
            .alert("Send captured clips?", isPresented: $confirmSend) {
                Button("Send") { monitor.exportToKeyboard() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Open the ClipHistory keyboard before copying anything else to import the prepared local transfer.")
            }
            .onAppear { monitor.setForeground(scenePhase == .active) }
            .onChange(of: scenePhase) { phase in monitor.setForeground(phase == .active) }
        }
    }

    private var captureCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Floating capture", systemImage: "pip")
                    .font(.title2.weight(.semibold))
                Spacer()
                Text(monitor.isStarting ? "Starting" : monitor.isActive ? "On" : "Off")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .foregroundStyle(monitor.isActive ? Color.green : Color.secondary)
                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            }
            PiPPreview(monitor: monitor)
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(Color(red: 0.10, green: 0.12, blue: 0.16), in: RoundedRectangle(cornerRadius: 13))
                .clipShape(RoundedRectangle(cornerRadius: 13))
                .accessibilityHidden(true)
            Text("Start the floating window, then copy text or links in other apps. Return here to send that batch to your keyboard.")
                .font(.subheadline).foregroundStyle(.secondary)
            Button {
                monitor.togglePiP()
            } label: {
                Label(monitor.isStarting ? "Starting…" : monitor.isActive ? "Stop capture" : "Start floating capture",
                      systemImage: monitor.isActive ? "pip.exit" : "pip.enter")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(monitor.isStarting)
            if let message = monitor.errorMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(17)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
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
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 15))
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
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 15))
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
