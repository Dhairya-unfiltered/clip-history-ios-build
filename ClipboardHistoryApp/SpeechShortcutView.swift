import SwiftUI

struct SpeechShortcutView: View {
    @ObservedObject var monitor: CaptureMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var shortcuts = SpeechShortcutStore.load() ?? []
    @State private var status = ""
    @State private var saved = SpeechShortcutStore.load() ?? []
    @State private var reveal = false
    @State private var discard = false
    @State private var syncText = ""
    @FocusState private var syncFocus: Bool
    @State private var unreadable = SpeechShortcutStore.load() == nil

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Say “email” to insert your saved address. Say “literal email” to keep the word email.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Shortcuts") {
                    Toggle("Show saved values", isOn: $reveal)
                    ForEach($shortcuts) { $shortcut in
                        VStack(alignment: .leading, spacing: 8) {
                            TextField("Say (e.g. email)", text: $shortcut.trigger)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            SecureField("Insert exact text", text: $shortcut.value)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            if reveal && !shortcut.value.isEmpty {
                                Text(shortcut.value).font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 4)
                    }.onDelete { shortcuts.remove(atOffsets: $0) }
                    Button { shortcuts.append(SpeechShortcut(trigger: "", value: "")) } label: {
                        Label("Add shortcut", systemImage: "plus.circle")
                    }.disabled(unreadable || shortcuts.count >= SpeechShortcutRules.maximumEntries)
                }
                Section {
                    if !SpeechShortcutStore.shared {
                        Text(LocalClipSyncKeyStore.load() == nil
                             ? "Pair once: Keyboard sync → Enable & copy pairing key. Then keyboard History → Auto sync → Paste pairing key."
                             : "Once paired, shortcuts update automatically when ClipHistory keyboard opens while the app or floating clipboard is active.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Save & open keyboard") {
                            guard save() else { return }
                            syncFocus = true
                        }.disabled(unreadable || LocalClipSyncKeyStore.load() == nil)
                        if shortcuts == saved, let revision = SpeechShortcutStore.snapshot()?.id,
                           monitor.confirmedShortcutRevision == revision {
                            Label("Keyboard up to date", systemImage: "checkmark.circle")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        TextField("Tap to open ClipHistory keyboard", text: $syncText)
                            .focused($syncFocus)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("ShortcutSyncField")
                            .disabled(LocalClipSyncKeyStore.load() == nil)
                    } else {
                        Text("Shortcuts are shared directly with your keyboard.").font(.caption).foregroundStyle(.secondary)
                    }
                    if shortcuts != saved {
                        Button("Discard unsaved changes", role: .destructive) { discard = true }
                    }
                    if unreadable { Text("Stored shortcuts could not be read. Original data is kept.").foregroundStyle(.secondary) }
                    if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Speech shortcuts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { if shortcuts == saved || save() { dismiss() } } } }
            .confirmationDialog("Discard changes?", isPresented: $discard) {
                Button("Discard", role: .destructive) { shortcuts = saved; dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
        }.interactiveDismissDisabled(shortcuts != saved)
    }

    @discardableResult private func save() -> Bool {
        guard !unreadable, let validated = SpeechShortcutRules.validate(shortcuts) else {
            status = "Use distinct word or phrase triggers and nonempty values. The word literal is reserved."
            return false
        }
        guard SpeechShortcutStore.save(validated) else { status = "Could not save shortcuts. Previous data retained."; return false }
        shortcuts = validated
        saved = validated
        status = SpeechShortcutStore.shared ? "Saved on this device." : "Saved in the app. Open ClipHistory keyboard to sync."
        return true
    }
}
