import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Only words the user explicitly enters in the personal dictionary are stored.
/// No host document text, keystrokes or accepted-word tracking is persisted.
enum WordDictionaryRules {
    static let maxWords = 1_000
    static let maxPacketBytes = 65_536
    static let maxAge: TimeInterval = 300

    static func normalize(_ input: [String]) -> [String]? {
        guard input.count <= maxWords else { return nil }
        var result: [String] = []
        var seen = Set<String>()
        for line in input {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            // Reject oversized data before processing more Unicode or whitespace.
            guard trimmed.utf8.count <= 96 else { return nil }
            let word = trimmed.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
            func letter(_ character: Character) -> Bool {
                guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else { return false }
                return (65...90).contains(scalar.value) || (97...122).contains(scalar.value)
            }
            guard (2...48).contains(word.count),
                  word.first.map(letter) == true, word.last.map(letter) == true,
                  word.allSatisfy({ letter($0) || $0 == "'" || $0 == " " || $0 == "-" })
            else { return nil }
            if seen.insert(word.lowercased()).inserted { result.append(word) }
        }
        return result
    }
}

struct WordDictionaryPacket: Codable, Equatable {
    let version: Int
    let id: UUID
    let createdAt: Date
    let words: [String]

    static func make(_ words: [String], now: Date = Date()) -> WordDictionaryPacket? {
        guard let words = WordDictionaryRules.normalize(words) else { return nil }
        return WordDictionaryPacket(version: 1, id: UUID(), createdAt: now, words: words)
    }

    func isValid(now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(createdAt)
        return version == 1 && age >= -10 && age <= WordDictionaryRules.maxAge &&
            WordDictionaryRules.normalize(words) == words
    }

    func encoded() -> Data? {
        guard let data = try? JSONEncoder().encode(self),
              data.count <= WordDictionaryRules.maxPacketBytes else { return nil }
        return data
    }

    static func decode(_ data: Data, now: Date = Date()) -> WordDictionaryPacket? {
        guard data.count <= WordDictionaryRules.maxPacketBytes,
              let packet = try? JSONDecoder().decode(Self.self, from: data),
              packet.isValid(now: now) else { return nil }
        return packet
    }
}

enum WordDictionaryImportResult: Equatable {
    case imported([String]), noPending, invalidOrExpired, alreadyImported, storageFailed
}

/// App Group is used only if the current signing supports it. Free-signed apps
/// and keyboards keep private separate files, with explicit transfer below.
enum WordDictionaryStore {
    private struct State: Codable {
        var words: [String] = []
        var importedIDs: [UUID] = []
    }

    private static var sharedDirectory: URL? {
        #if os(iOS)
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.local.clipboardhistory.app")
        #else
        nil
        #endif
    }

    static var usesSharedContainer: Bool { sharedDirectory != nil }

    private static var fileURL: URL? {
        let directory = sharedDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("ClipHistory", isDirectory: true)
        return directory?.appendingPathComponent("word-dictionary-v1.json")
    }

    static func load() -> [String] {
        guard let url = fileURL else { return [] }
        return load(from: url)
    }
    static func load(from url: URL) -> [String] {
        (try? readState(url).words) ?? []
    }

    @discardableResult
    static func save(_ words: [String]) -> Bool {
        guard let url = fileURL else { return false }
        return save(words, to: url)
    }

    @discardableResult
    static func save(_ words: [String], to url: URL) -> Bool {
        guard let words = WordDictionaryRules.normalize(words) else { return false }
        do {
            var state = try readState(url)
            state.words = words
            try writeState(state, url)
            return true
        } catch { return false }
    }

    static func importPacket(_ packet: WordDictionaryPacket) -> WordDictionaryImportResult {
        guard let url = fileURL else { return .storageFailed }
        return importPacket(packet, to: url)
    }

    static func importPacket(_ packet: WordDictionaryPacket, to url: URL,
                             now: Date = Date()) -> WordDictionaryImportResult {
        guard packet.isValid(now: now) else { return .invalidOrExpired }
        do {
            var state = try readState(url)
            guard !state.importedIDs.contains(packet.id) else { return .alreadyImported }
            state.words = packet.words
            state.importedIDs.append(packet.id)
            if state.importedIDs.count > 128 { state.importedIDs = Array(state.importedIDs.suffix(128)) }
            try writeState(state, url)
            return .imported(state.words)
        } catch { return .storageFailed }
    }

    private enum StorageError: Error { case invalidState }

    private static func readState(_ url: URL) throws -> State {
        guard FileManager.default.fileExists(atPath: url.path) else { return State() }
        let data = try Data(contentsOf: url)
        guard data.count <= WordDictionaryRules.maxPacketBytes + 8_192,
              let state = try? JSONDecoder().decode(State.self, from: data),
              WordDictionaryRules.normalize(state.words) == state.words,
              state.importedIDs.count <= 128 else { throw StorageError.invalidState }
        return state
    }

    private static func writeState(_ state: State, _ url: URL) throws {
        let data = try JSONEncoder().encode(state)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var protectedURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? protectedURL.setResourceValues(values)
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }
}

#if canImport(UIKit)
enum WordDictionaryTransfer {
    static let pasteboardType = "com.clipboardhistory.personal-word-dictionary"
    // A short-lived per-keyboard-process hint only. Packet UUIDs persist in the
    // dictionary file, so replay is rejected after a restart too.
    private static var lastHandledCount: Int?

    static var hasPending: Bool {
        let board = UIPasteboard.general
        return board.changeCount != lastHandledCount && board.contains(pasteboardTypes: [pasteboardType])
    }

    @discardableResult
    static func send(_ words: [String]) -> Bool {
        guard let packet = WordDictionaryPacket.make(words), let data = packet.encoded() else { return false }
        let board = UIPasteboard.general
        // No text flavor, never inserted into clipboard history; a user-requested
        // transfer replaces the current pasteboard. This is local-only and expires.
        board.setItems([[pasteboardType: data]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(WordDictionaryRules.maxAge)])
        let count = board.changeCount
        let actual = board.data(forPasteboardType: pasteboardType)
        return actual == data && board.changeCount == count
    }

    /// Call only in response to the user's explicit Import tap; iOS may request
    /// paste permission. Never read the user's clipboard speculatively.
    static func importPending() -> WordDictionaryImportResult {
        let board = UIPasteboard.general
        let count = board.changeCount
        guard board.contains(pasteboardTypes: [pasteboardType]) else { return .noPending }
        guard let data = board.data(forPasteboardType: pasteboardType),
              count == board.changeCount,
              let packet = WordDictionaryPacket.decode(data) else { return .invalidOrExpired }
        let result = WordDictionaryStore.importPacket(packet)
        switch result {
        case .imported, .alreadyImported:
            lastHandledCount = count
        default: break
        }
        // UIPasteboard provides no atomic compare-and-clear. Never clear it:
        // that could destroy a newer user copy. The packet expires after five
        // minutes and the persisted UUID prevents applying the same one again.
        return result
    }
}
#endif
