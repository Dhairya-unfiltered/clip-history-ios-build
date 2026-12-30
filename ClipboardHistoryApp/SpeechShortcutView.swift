import SwiftUI

struct SpeechShortcutView: View {
    @ObservedObject var monitor: CaptureMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var shortcuts = SpeechShortcutStore.load() ?? []
    @State private var editItem: SpeechShortcut?
    @State private var status = ""
    @State private var showConnection = false
    @State private var updateAfterEdit = false
    @State private var unreadable = SpeechShortcutStore.load() == nil

    var body: some View {
        NavigationStack {
            List {
                if unreadable {
                    Text("Your saved shortcuts couldn't be read. Nothing has been deleted.")
                        .foregroundStyle(.secondary)
                } else {
                    Section {
                        if shortcuts.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Say it. Insert it.").font(.headline)
                                Text("Turn a spoken phrase into your email address, phone number or any other text.")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }.padding(.vertical, 8)
                        }
                        ForEach(shortcuts) { item in
                            Button { editItem = item } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.trigger).font(.body.weight(.medium)).foregroundStyle(.primary)
                                        Text(item.value).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }.padding(.vertical, 4)
                            }.buttonStyle(.plain)
                        }
                        .onDelete { offsets in
                            var draft = shortcuts
                            draft.remove(atOffsets: offsets)
                            persist(draft)
                        }
                        Button {
                            editItem = SpeechShortcut(trigger: "", value: "")
                        } label: {
                            Label("New shortcut", systemImage: "plus")
                        }.disabled(shortcuts.count >= SpeechShortcutRules.maximumEntries)
                    } footer: {
                        Text("Say “literal email” to type the word email without expanding it.")
                    }
                    if needsUpdate {
                        Section {
                            Button("Update keyboard") { showConnection = true }
                        } footer: {
                            Text("Saved on this iPhone. Open ClipHistory keyboard here to use the changes.")
                        }
                    }
                }
                if !status.isEmpty {
                    Section { Text(status).font(.footnote).foregroundStyle(.secondary) }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Speech shortcuts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(item: $editItem, onDismiss: {
                if updateAfterEdit {
                    updateAfterEdit = false
                    showConnection = needsUpdate
                }
            }) { item in
                ShortcutEditor(item: item, existing: shortcuts) { changed in
                    var draft = shortcuts
                    if let index = draft.firstIndex(where: { $0.id == changed.id }) {
                        draft[index] = changed
                    } else {
                        draft.append(changed)
                    }
                    return persist(draft)
                }
            }
            .sheet(isPresented: $showConnection) { KeyboardConnectionView(monitor: monitor, updateOnly: true) }
        }
    }

    private var needsUpdate: Bool {
        guard !SpeechShortcutStore.shared, let revision = SpeechShortcutStore.snapshot()?.id else { return false }
        return monitor.confirmedShortcutRevision != revision
    }

    @discardableResult private func persist(_ draft: [SpeechShortcut]) -> Bool {
        guard !unreadable, let validated = SpeechShortcutRules.validate(draft) else {
            status = "Use a unique phrase and nonempty replacement."
            return false
        }
        guard SpeechShortcutStore.save(validated) else {
            status = "Could not save. Your previous shortcuts are unchanged."
            return false
        }
        shortcuts = validated
        status = ""
        if needsUpdate {
            if editItem != nil { updateAfterEdit = true }
            else { showConnection = true }
        }
        return true
    }
}

private struct ShortcutEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var item: SpeechShortcut
    let existing: [SpeechShortcut]
    let save: (SpeechShortcut) -> Bool
    @State private var error = false

    private var valid: Bool {
        SpeechShortcutRules.validate(existing.filter { $0.id != item.id } + [item]) != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("When I say") {
                    TextField("e.g. my email", text: $item.trigger)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("Insert") {
                    TextField("e.g. name@example.com", text: $item.value, axis: .vertical)
                        .lineLimit(2...6)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if error {
                    Text("Couldn't save this shortcut. Your previous data is safe.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(existing.contains(where: { $0.id == item.id }) ? "Edit shortcut" : "New shortcut")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if save(item) { dismiss() } else { error = true }
                    }.disabled(!valid)
                }
            }
        }
    }
}

/// Free-signed builds have separate app and keyboard containers. The existing
/// authenticated local connection is retained, but no key is displayed or typed.
struct KeyboardConnectionView: View {
    @ObservedObject var monitor: CaptureMonitor
    let updateOnly: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var marker = ""
    @State private var connecting = false
    @FocusState private var focused: Bool

    private var current: Bool {
        guard let revision = SpeechShortcutStore.snapshot()?.id else { return false }
        return monitor.sharedHistory || monitor.confirmedShortcutRevision == revision
    }

    var body: some View {
        NavigationStack {
            List {
                if current {
                    Section {
                        Label("Shortcuts synced", systemImage: "checkmark.circle")
                        if !monitor.sharedHistory && !updateOnly {
                            Button("Reconnect keyboard") {
                                if monitor.prepareKeyboardConnection() {
                                    connecting = true
                                    focusKeyboard()
                                }
                            }
                        }
                    }
                } else {
                    Section {
                        Text(monitor.localSyncConfigured ? "Open ClipHistory keyboard to finish updating." : "Connect once to use your saved shortcuts and automatic clipboard history.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        if connecting || monitor.localSyncConfigured {
                            TextField("Open keyboard", text: $marker)
                                .focused($focused)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .accessibilityIdentifier("ShortcutSyncField")
                            Button("Open keyboard") { focusKeyboard() }
                        }
                        Button(monitor.localSyncConfigured ? "Reconnect keyboard" : "Connect keyboard") {
                            if monitor.prepareKeyboardConnection() {
                                connecting = true
                                focusKeyboard()
                            }
                        }
                        if connecting {
                            Text("Choose ClipHistory using the globe, then tap Paste in the connection panel. If needed, open History → Connect keyboard.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    } footer: {
                        Text("Connecting once temporarily uses the clipboard for a private device-only invitation. Your shortcuts are never sent to a server.")
                    }
                    if let notice = monitor.localSyncNotice, !connecting {
                        Section { Text(notice).font(.footnote).foregroundStyle(.secondary) }
                    }
                }
            }
            .navigationTitle(updateOnly ? "Update keyboard" : "Keyboard connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear {
                _ = SpeechShortcutStore.ensureSnapshot()
                if updateOnly && monitor.localSyncConfigured && !current { focusKeyboard() }
            }
            .onChange(of: monitor.confirmedShortcutRevision) { _ in
                if current {
                    focused = false
                    if updateOnly { dismiss() }
                }
            }
        }
    }

    private func focusKeyboard() {
        marker = connecting ? LocalClipPairing.connectionMarker : LocalClipPairing.shortcutMarker
        // Give SwiftUI a render pass to create the field before requesting focus.
        DispatchQueue.main.async { focused = true }
    }
}
