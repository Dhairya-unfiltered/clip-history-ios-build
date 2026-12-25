import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var monitor = CaptureMonitor()
    @Environment(\.scenePhase) private var scenePhase
    @State private var query = ""
    @State private var selecting = false
    @State private var selected = Set<UUID>()
    @State private var settings = false
    @State private var showEmojiShortcuts = false
    @State private var showTransferHelp = false

    private var visible: [HistoryItem] {
        query.isEmpty ? monitor.items : monitor.items.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                captureHeader
                if visible.isEmpty {
                    Spacer()
                    VStack(spacing: 10) {
                        Image(systemName: query.isEmpty ? "doc.on.clipboard" : "magnifyingglass")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(.secondary)
                        Text(query.isEmpty ? "Nothing copied yet" : "No matches")
                            .font(.headline)
                        Text(query.isEmpty ? "Copy text or links to start your collection." : "Try another search.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(24)
                    .multilineTextAlignment(.center)
                    Spacer()
                } else {
                    List {
                        ForEach(visible) { clip in
                            Button {
                                if selecting {
                                    if selected.contains(clip.id) { selected.remove(clip.id) } else { selected.insert(clip.id) }
                                } else {
                                    monitor.copy(clip.text)
                                }
                            } label: {
                                HStack(alignment: .top, spacing: 12) {
                                    if selecting {
                                        Image(systemName: selected.contains(clip.id) ? "checkmark.circle.fill" : "circle")
                                            .font(.title3)
                                            .foregroundStyle(selected.contains(clip.id) ? Color.accentColor : Color.secondary)
                                    } else {
                                        Image(systemName: clip.text.hasPrefix("https://") || clip.text.hasPrefix("http://") ? "link" : "text.alignleft")
                                            .foregroundStyle(.secondary)
                                            .frame(width: 22)
                                    }
                                    Text(clip.text)
                                        .foregroundStyle(.primary)
                                        .font(.body)
                                        .lineLimit(3)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) { monitor.remove([clip.id]) } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
                if selecting { selectionBar }
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("Clipboard")
            .searchable(text: $query, prompt: "Search clips")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { settings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showEmojiShortcuts = true } label: { Image(systemName: "face.smiling") }
                        .accessibilityLabel("Emoji shortcuts")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(selecting ? "Done" : "Select") {
                        selecting.toggle()
                        selected.removeAll()
                    }
                    .disabled(monitor.items.isEmpty && !selecting)
                }
            }
            .sheet(isPresented: $settings) { settingsSheet }
            .sheet(isPresented: $showEmojiShortcuts) { EmojiShortcutView(sharedHistory: monitor.sharedHistory, transfer: monitor.exportToKeyboard) }
            .alert("Send clips to keyboard", isPresented: $showTransferHelp) {
                Button("Send", action: monitor.exportToKeyboard)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This replaces your current system clipboard with a transfer of your saved clips and emoji shortcuts. Open the Clip History keyboard to import them.")
            }
            .onAppear { monitor.setForeground(scenePhase == .active) }
            .onChange(of: scenePhase) { phase in monitor.setForeground(phase == .active) }
            .onChange(of: monitor.items) { items in selected.formIntersection(Set(items.map(\.id))) }
        }
    }

    private var captureHeader: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 14) {
                PiPPreview(monitor: monitor)
                    .frame(width: 100, height: 58)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Floating capture").font(.headline)
                    Text(monitor.isStarting ? "Starting…" : monitor.isActive ? "On" : "Off")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    monitor.togglePiP()
                } label: {
                    Image(systemName: monitor.isActive ? "pip.exit" : "pip.enter")
                        .font(.system(size: 23, weight: .medium))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.bordered)
                .disabled(monitor.isStarting)
                .accessibilityLabel(monitor.isActive ? "Stop floating capture" : "Start floating capture")
            }
            if let message = monitor.errorMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("\(monitor.items.count) saved")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if !monitor.sharedHistory {
                    Button("Send to keyboard") { showTransferHelp = true }
                        .font(.caption.weight(.medium))
                }
            }
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private var selectionBar: some View {
        HStack {
            Button(selected.count == visible.count ? "Deselect all" : "Select all") {
                selected = selected.count == visible.count ? [] : Set(visible.map(\.id))
            }
            Spacer()
            if !selected.isEmpty {
                Button {
                    let all = monitor.items.filter { selected.contains($0.id) }.reversed().map(\.text).joined(separator: "\n")
                    monitor.copy(all)
                    selecting = false
                    selected.removeAll()
                } label: { Label("Copy", systemImage: "doc.on.doc") }
                Button(role: .destructive) {
                    monitor.remove(selected)
                    selecting = false
                    selected.removeAll()
                } label: { Label("Delete (\(selected.count))", systemImage: "trash") }
            }
        }
        .padding()
        .background(.bar)
    }

    private var settingsSheet: some View {
        NavigationStack {
            List {
                Section("Keyboard") {
                    Button("Open iPhone Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    Text("Add Clip History in General → Keyboard → Keyboards and turn on Allow Full Access. The system globe key switches between keyboards.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Privacy") {
                    Label("On-device storage", systemImage: "lock")
                    Text("No account, analytics or cloud sync. iOS may ask before reading copied text. Floating capture only checks new clipboard content while iOS permits it and cannot recover overwritten clips.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text(monitor.sharedHistory ? "Shared app and keyboard history is enabled." : "This signing profile has separate app and keyboard storage. Send to keyboard transfers the app history; the keyboard's floating capture menu can send its history back. Reopen the other side to import.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { settings = false } } }
        }
    }
}
