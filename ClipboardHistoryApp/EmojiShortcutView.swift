import SwiftUI

struct EmojiShortcutView: View {
    let sharedHistory: Bool
    let transfer: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var aliases = EmojiAliases.shared.values
    @State private var chosen: EmojiEntry?
    @State private var name = ""
    @State private var showEditor = false
    @State private var confirmTransfer = false
    private let catalog = EmojiCatalog.shared

    private var visible: [EmojiEntry] {
        if query.isEmpty {
            let saved = catalog.entries.filter { aliases[$0.emoji] != nil }
            let other = catalog.entries.filter { aliases[$0.emoji] == nil }
            return Array((saved + other).prefix(150))
        }
        return catalog.search(query, aliases: aliases, limit: 150)
    }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Add your own words or nicknames to find any emoji. Search by name, common phrases, or your shortcut.")
                        .foregroundStyle(.secondary).font(.subheadline)
                    if !sharedHistory {
                        Button("Send shortcuts to keyboard") { confirmTransfer = true }
                    }
                }
                Section("Emoji") {
                    ForEach(visible) { entry in
                        Button {
                            chosen = entry
                            name = aliases[entry.emoji] ?? ""
                            showEditor = true
                        } label: {
                            HStack(spacing: 14) {
                                Text(entry.emoji).font(.system(size: 32))
                                    .frame(width: 44)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.name.capitalized).foregroundStyle(.primary)
                                    if let alias = aliases[entry.emoji] { Text(alias).font(.subheadline).foregroundStyle(.secondary) }
                                }
                                Spacer()
                                Image(systemName: aliases[entry.emoji] == nil ? "plus.circle" : "pencil")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Emoji shortcuts")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Find emoji")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { EmojiAliases.shared.reload(); aliases = EmojiAliases.shared.values }
            .alert("Emoji shortcut", isPresented: $showEditor) {
                TextField("e.g. chill, mast, cool", text: $name)
                Button("Save") {
                    guard let entry = chosen else { return }
                    EmojiAliases.shared.set(entry.emoji, name: name)
                    aliases = EmojiAliases.shared.values
                }
                Button("Cancel", role: .cancel) {}
                if let entry = chosen, aliases[entry.emoji] != nil {
                    Button("Remove shortcut", role: .destructive) {
                        EmojiAliases.shared.set(entry.emoji, name: "")
                        aliases = EmojiAliases.shared.values
                    }
                }
            } message: {
                Text("Type one or more words for \(chosen?.emoji ?? "").")
            }
            .alert("Send to keyboard?", isPresented: $confirmTransfer) {
                Button("Send") { transfer() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This replaces the system clipboard with a local transfer. Open Clip History keyboard to import your changes.")
            }
        }
    }
}
