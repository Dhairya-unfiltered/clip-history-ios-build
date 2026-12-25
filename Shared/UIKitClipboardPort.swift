import UIKit
import UniformTypeIdentifiers

/// Single-read clipboard adapter. Never returns a mixed snapshot if another app
/// changes the pasteboard while iOS is vending the content.
final class UIKitClipboardPort: ClipboardPort {
    private var board: UIPasteboard { .general }
    var changeCount: Int { board.changeCount }
    var canPasteText: Bool { board.hasStrings || board.hasURLs }

    func read() -> ClipboardRead {
        let pasteboard = board
        let before = pasteboard.changeCount
        let hasTransfer = pasteboard.contains(pasteboardTypes: [HistoryStore.transferType])
        let hasText = pasteboard.hasStrings || pasteboard.hasURLs
        var content: ClipboardContent
        if hasTransfer {
            guard let data = pasteboard.data(forPasteboardType: HistoryStore.transferType) else {
                return ClipboardRead(count: before, content: pasteboard.changeCount == before ? .unavailable : .unstable)
            }
            let transfer: HistoryTransfer?
            if let modern = try? JSONDecoder().decode(HistoryTransfer.self, from: data) {
                transfer = modern
            } else if let rows = try? JSONDecoder().decode([HistoryItem].self, from: data) {
                transfer = HistoryTransfer(items: rows, emojiAliases: [:], origin: "legacy", deletions: nil)
            } else { transfer = nil }
            let text = hasText ? (pasteboard.string ?? pasteboard.url?.absoluteString) : nil
            if let transfer = transfer {
                // If the plain text isn't available, import the batch on a poll
                // but never invent an ordinary paste value from it.
                content = .transfer(transfer, plainText: text)
            } else if let text = text, !text.isEmpty {
                content = .text(text)
            } else { content = .unavailable }
        } else if hasText {
            if let text = pasteboard.string ?? pasteboard.url?.absoluteString {
                content = text.isEmpty ? .empty : .text(text)
            } else { content = .unavailable }
        } else {
            content = pasteboard.numberOfItems == 0 ? .empty : .unsupported
        }
        guard pasteboard.changeCount == before else { return ClipboardRead(count: before, content: .unstable) }
        return ClipboardRead(count: before, content: content)
    }

    func writeText(_ text: String) -> Int? {
        let pasteboard = board
        pasteboard.string = text
        let count = pasteboard.changeCount
        guard let readBack = pasteboard.string,
              readBack.utf8.elementsEqual(text.utf8),
              pasteboard.changeCount == count else { return nil }
        return count
    }

    /// Free-signed app/keyboard transfers are explicitly requested. Verify the
    /// entire payload before declaring it ready; never claim the keyboard imported it.
    func writeTransfer(_ transfer: HistoryTransfer) -> Int? {
        guard let data = try? JSONEncoder().encode(transfer) else { return nil }
        let pasteboard = board
        var entry: [String: Any] = [HistoryStore.transferType: data]
        if let first = transfer.items.first { entry[UTType.utf8PlainText.identifier] = first.text }
        pasteboard.setItems([entry], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
        let count = pasteboard.changeCount
        guard pasteboard.data(forPasteboardType: HistoryStore.transferType) == data,
              pasteboard.changeCount == count else { return nil }
        return count
    }
}
