import Foundation
import CryptoKit

struct HistoryItem: Codable, Equatable, Identifiable {
    let id: UUID
    let text: String
    let capturedAt: Date

    static func == (lhs: HistoryItem, rhs: HistoryItem) -> Bool {
        lhs.id == rhs.id && lhs.capturedAt == rhs.capturedAt &&
        lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }
}

struct HistoryTransfer: Codable {
    let items: [HistoryItem]
    let emojiAliases: [String: String]
    let origin: String?
    let deletions: [String: Date]?
}

/// The authoritative on-device state. Exact UTF-8 equality avoids changing a copied
/// string merely because it is canonically equivalent to a previously saved string.
struct HistoryState: Codable, Equatable {
    var items: [HistoryItem] = []
    var deletions: [String: Date] = [:]

    private static func key(_ text: String) -> Data { Data(text.utf8) }
    private static func digest(_ text: String) -> String {
        SHA256.hash(data: key(text)).map { String(format: "%02x", $0) }.joined()
    }

    mutating func capture(_ text: String, at date: Date = Date()) {
        guard !text.isEmpty else { return }
        let exact = Self.key(text)
        let existing = items.first { Self.key($0.text) == exact }
        items.removeAll { Self.key($0.text) == exact }
        // Re-copying a saved item moves it, but never changes its identity.
        items.insert(HistoryItem(id: existing?.id ?? UUID(), text: text, capturedAt: date), at: 0)
        deletions.removeValue(forKey: Self.digest(text))
    }

    mutating func remove(ids: Set<UUID>, at date: Date = Date()) {
        for item in items where ids.contains(item.id) {
            deletions[Self.digest(item.text)] = max(deletions[Self.digest(item.text)] ?? .distantPast, date)
        }
        items.removeAll { ids.contains($0.id) }
    }

    mutating func merge(_ incoming: [HistoryItem], deleted: [String: Date] = [:]) {
        for (key, date) in deleted {
            deletions[key] = max(deletions[key] ?? .distantPast, date)
        }
        var exact: [Data: HistoryItem] = [:]
        // Preserve existing local identity even if a newer entry arrives from PiP.
        for item in items + incoming where !item.text.isEmpty {
            let key = Self.key(item.text)
            guard item.capturedAt > (deletions[Self.digest(item.text)] ?? .distantPast) else { continue }
            if let old = exact[key] {
                if old.capturedAt < item.capturedAt {
                    exact[key] = HistoryItem(id: old.id, text: item.text, capturedAt: item.capturedAt)
                }
            } else { exact[key] = item }
        }
        // A malformed/imported batch may contain one UUID associated with multiple strings.
        // Never let that create ambiguous UI identities.
        var used = Set<UUID>()
        items = exact.values.sorted {
            if $0.capturedAt == $1.capturedAt { return $0.id.uuidString < $1.id.uuidString }
            return $0.capturedAt > $1.capturedAt
        }.map { item in
            if used.insert(item.id).inserted { return item }
            let id = UUID()
            used.insert(id)
            return HistoryItem(id: id, text: item.text, capturedAt: item.capturedAt)
        }
    }
}

/// Snapshot used by visible rows. Updating the model cannot change the text that
/// an already-bound cell represents. A deleted or changed ID resolves to nil.
struct HistoryPresentation {
    private(set) var rows: [HistoryItem] = []

    @discardableResult
    mutating func update(_ newRows: [HistoryItem]) -> Bool {
        guard rows != newRows else { return false }
        rows = newRows
        return true
    }

    func row(at index: Int) -> HistoryItem? {
        rows.indices.contains(index) ? rows[index] : nil
    }

    static func resolve(_ displayed: HistoryItem, in current: [HistoryItem]) -> HistoryItem? {
        current.first { $0.id == displayed.id && $0.text.utf8.elementsEqual(displayed.text.utf8) }
    }
}

enum ClipboardContent {
    case text(String)
    case transfer(HistoryTransfer, plainText: String?)
    case empty
    case unsupported
    case unavailable
    case unstable
}

struct ClipboardRead {
    let count: Int
    let content: ClipboardContent
}

/// UIKit performs platform I/O. Correctness decisions here are tested using the
/// same engine with a deterministic clipboard, without touching personal data.
protocol ClipboardPort: AnyObject {
    var changeCount: Int { get }
    var canPasteText: Bool { get }
    func read() -> ClipboardRead
    // Return the verified change count, or nil when the write cannot be confirmed.
    func writeText(_ text: String) -> Int?
}

enum ClipboardOutcome: Equatable {
    case noChange, copied, pasted, captured, imported
    case empty, unsupported, unavailable, unstable, noSelection, copyFailed
    case storageFailed, copiedNotSaved, pastedNotSaved

    var failureMessage: String? {
        switch self {
        case .empty: return "Clipboard is empty."
        case .unsupported: return "Only text and links can be pasted."
        case .unavailable: return "Clipboard access unavailable. Check iOS paste permission."
        case .unstable: return "Clipboard changed. Try again."
        case .noSelection: return "Select text first."
        case .copyFailed: return "Copy could not be confirmed. Try again."
        case .storageFailed: return "History could not be saved. Previous clips are protected."
        case .copiedNotSaved: return "Copied, but history could not be saved."
        case .pastedNotSaved: return "Pasted, but history could not be saved."
        default: return nil
        }
    }
}

final class ClipboardEngine {
    private let store: HistoryStore
    private let onHandled: (Int) -> Void
    private let onAliases: ([String: String]) -> Void
    private(set) var handledCount: Int?
    private var blockedCount: Int?

    init(store: HistoryStore, handledCount: Int? = nil, onHandled: @escaping (Int) -> Void = { _ in },
         onAliases: @escaping ([String: String]) -> Void = { _ in }) {
        self.store = store
        self.handledCount = handledCount
        self.onHandled = onHandled
        self.onAliases = onAliases
    }

    static func copyEnabled(access: Bool, selection: String?) -> Bool {
        access && !(selection ?? "").isEmpty
    }

    static func pasteEnabled(access: Bool, hasText: Bool) -> Bool {
        access && hasText
    }

    private func handled(_ count: Int) {
        handledCount = count
        blockedCount = nil
        onHandled(count)
    }

    private func save(_ read: ClipboardRead) -> ClipboardOutcome {
        switch read.content {
        case .text(let text):
            guard !text.isEmpty else { handled(read.count); return .empty }
            guard store.capture(text) else { blockedCount = read.count; return .storageFailed }
            handled(read.count)
            return .captured
        case .transfer(let transfer, _):
            if transfer.origin != "keyboard" {
                guard store.importHistory(transfer.items, deleted: transfer.deletions ?? [:]) else {
                    blockedCount = read.count
                    return .storageFailed
                }
                if transfer.origin != "legacy" { onAliases(transfer.emojiAliases) }
            }
            handled(read.count)
            return .imported
        case .empty: handled(read.count); return .empty
        case .unsupported: handled(read.count); return .unsupported
        case .unavailable:
            // Don't repeatedly prompt for the same denied clipboard. Explicit paste
            // still retries it, and a new copy gets a new change count.
            blockedCount = read.count
            return .unavailable
        case .unstable: return .unstable
        }
    }

    func poll(access: Bool, clipboard: ClipboardPort) -> ClipboardOutcome {
        guard access else { return .noChange }
        let current = clipboard.changeCount
        guard current != handledCount, current != blockedCount else { return .noChange }
        return save(clipboard.read())
    }

    func copy(access: Bool, selection: String?, clipboard: ClipboardPort) -> ClipboardOutcome {
        guard access else { return .unavailable }
        guard let text = selection, !text.isEmpty else { return .noSelection }
        guard let count = clipboard.writeText(text) else { return .copyFailed }
        guard store.capture(text) else { blockedCount = count; return .copiedNotSaved }
        handled(count)
        return .copied
    }

    func paste(access: Bool, clipboard: ClipboardPort, insert: (String) -> Void) -> ClipboardOutcome {
        guard access else { return .unavailable }
        // Read exactly once. The same snapshot is inserted and recorded, even if
        // another process changes the clipboard after the read.
        let read = clipboard.read()
        let text: String?
        switch read.content {
        case .text(let value): text = value
        case .transfer(_, let value): text = value
        default: return save(read)
        }
        guard let text = text, !text.isEmpty else {
            let result = save(read)
            return result == .storageFailed ? result : .empty
        }
        insert(text)
        if handledCount != read.count || blockedCount == read.count {
            let result = save(read)
            if result == .storageFailed { return .pastedNotSaved }
        }
        return .pasted
    }
}
