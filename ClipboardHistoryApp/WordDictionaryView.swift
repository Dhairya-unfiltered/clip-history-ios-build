import SwiftUI

struct WordDictionaryView: View {
    @State private var draft = ""
    @State private var status = ""
    @State private var error = false

    var body: some View {
        Form {
            Section {
                TextEditor(text: $draft)
                    .frame(minHeight: 190)
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .accessibilityLabel("Personal dictionary, one word or short phrase per line")
            } header: {
                Text("Your words")
            } footer: {
                Text("One word or short phrase per line. For example, names, Hinglish, Gujlish or frequently used technical terms. Only English letters, spaces, apostrophes and hyphens. Nothing is learned automatically.")
            }
            Section {
                Button {
                    save(send: false)
                } label: {
                    Label("Save dictionary", systemImage: "checkmark")
                }
                if !WordDictionaryStore.usesSharedContainer {
                    Button {
                        save(send: true)
                    } label: {
                        Label("Save & send to keyboard", systemImage: "arrow.turn.down.right")
                    }
                }
            } footer: {
                if WordDictionaryStore.usesSharedContainer {
                    Text("Your dictionary is stored locally in the app and keyboard's shared container. Tap a suggestion to complete it; nothing is autocorrected.")
                } else {
                    Text("With free signing, the app and keyboard store dictionaries separately. Sending replaces the current system clipboard with a private, local-only five-minute transfer. Open the ClipHistory keyboard and tap Import dictionary within five minutes to apply it. Send an empty dictionary to remove your imported words.")
                }
            }
            if !status.isEmpty {
                Section {
                    Label(status, systemImage: error ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(error ? Color.red : Color.secondary)
                        .accessibilityLabel(status)
                }
            }
        }
        .navigationTitle("Personal dictionary")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            draft = WordDictionaryStore.load().joined(separator: "\n")
        }
    }

    private func save(send: Bool) {
        let lines = draft.components(separatedBy: .newlines)
        guard let words = WordDictionaryRules.normalize(lines) else {
            status = "Use up to 1,000 words or short phrases, 2–48 letters or spaces per line. Remove numbers, punctuation or unsupported characters."
            error = true
            return
        }
        guard WordDictionaryStore.save(words) else {
            status = "Couldn't save the dictionary. Your previous dictionary has not been replaced."
            error = true
            return
        }
        draft = words.joined(separator: "\n")
        if send {
            if WordDictionaryTransfer.send(words) {
                status = "Sent \(words.count) entries. Now open the keyboard and tap Import dictionary."
                error = false
            } else {
                status = "Saved locally, but the transfer couldn't be confirmed. Tap Send again."
                error = true
            }
        } else {
            status = "Saved \(words.count) entries locally."
            error = false
        }
    }
}
