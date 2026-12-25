import SwiftUI
import UIKit

struct ContentView: View {
    @State private var testText = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    limitationCard
                    setupCard
                    testCard
                    privacyCard
                }
                .padding(20)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Clip History")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(.blue)

            Text("Your clipboard, inside a keyboard")
                .font(.title2.bold())

            Text("Copy text, open the Clip History keyboard, then tap a saved item to insert it.")
                .foregroundStyle(.secondary)
        }
    }

    private var limitationCard: some View {
        CardView {
            Label("Important iOS limitation", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)

            Text("iOS does not notify third-party apps whenever another app copies something. Clip History captures the current clipboard when its keyboard opens; it cannot recover intermediate items that were already overwritten while the keyboard was closed.")
                .font(.subheadline)
        }
    }

    private var setupCard: some View {
        CardView {
            Label("One-time setup", systemImage: "keyboard")
                .font(.headline)

            SetupRow(number: 1, text: "Open iPhone Settings, then go to General > Keyboard > Keyboards.")
            SetupRow(number: 2, text: "Tap Add New Keyboard and choose Clip History.")
            SetupRow(number: 3, text: "Tap Clip History again and enable Allow Full Access.")
            SetupRow(number: 4, text: "In a text field, hold the globe key and choose Clip History.")

            Button {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            } label: {
                Label("Open Settings", systemImage: "gear")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var testCard: some View {
        CardView {
            Label("Try the keyboard", systemImage: "text.cursor")
                .font(.headline)

            TextField("Tap here after setup", text: $testText, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(3...6)

            if !testText.isEmpty {
                Button("Clear test field") {
                    testText = ""
                }
                .font(.subheadline)
            }
        }
    }

    private var privacyCard: some View {
        CardView {
            Label("Local and offline", systemImage: "lock.shield")
                .font(.headline)
                .foregroundStyle(.green)

            Text("History is stored only in the keyboard extension's private container on this iPhone. The app has no account, analytics, cloud sync, or network code. Full Access is requested solely because iOS requires it for a custom keyboard to read the system clipboard.")
                .font(.subheadline)
        }
    }
}

private struct SetupRow: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.caption.bold())
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(.blue, in: Circle())

            Text(text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct CardView<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}

#Preview {
    ContentView()
}

