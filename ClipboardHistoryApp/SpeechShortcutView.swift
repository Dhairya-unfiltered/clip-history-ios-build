import SwiftUI

struct SpeechShortcutView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var shortcuts = SpeechShortcutStore.load() ?? []
    @State private var status = ""
    @State private var saved = SpeechShortcutStore.load() ?? []
    @State private var reveal = false
    @State private var discard = false
    @State private var unreadable = SpeechShortcutStore.load() == nil

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Say a trigger to insert its full value. For example, say “email” to type your address. Say “literal email” to keep the word email.")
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
                    Button("Save shortcuts") { _ = save() }
                        .disabled(unreadable)
                    if !SpeechShortcutStore.shared {
                        Button("Send shortcuts to keyboard") {
                            guard save() else { return }
                            if SpeechShortcutSync.send(shortcuts) {
                                status = "Encrypted transfer prepared for 5 minutes. Open ClipHistory keyboard, hold the suggestions strip, and tap Import speech shortcuts."
                            } else {
                                status = "Transfer unavailable. Set the same Sarvam key in the app and keyboard. Your app shortcuts are saved; ordinary clipboard is unchanged."
                            }
                        }.disabled(unreadable)
                        Text("Free signing may separate app and keyboard storage. The private transfer uses the same Sarvam key in both and never changes the ordinary clipboard. Keyboard import confirms whether your signing supports it.")
                            .font(.caption).foregroundStyle(.secondary)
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
        if validated != saved && !SpeechShortcutStore.shared { SpeechShortcutSync.cancelPending() }
        shortcuts = validated
        saved = validated
        status = SpeechShortcutStore.shared ? "Saved on this device." : "Saved in the app. Send shortcuts to update the keyboard."
        return true
    }
}
