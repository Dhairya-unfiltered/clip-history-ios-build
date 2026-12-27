import Foundation
import CryptoKit
import Security
import Network

/// Independent device-only secret. No secret, clip, or endpoint is logged.
enum LocalClipSyncKeyStore {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "ClipHistory.LocalSync.v1",
        kSecAttrAccount as String: "pair",
        kSecAttrSynchronizable as String: false
    ]
    static func load() -> Data? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data, data.count == 32 else { return nil }
        return data
    }
    static func random() -> Data? {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let address = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, buffer.count, address)
        }
        return status == errSecSuccess ? Data(bytes) : nil
    }
    static func save(_ key: Data) -> Bool {
        guard key.count == 32 else { return false }
        let update = [kSecValueData as String: key]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var attrs = query
        attrs[kSecValueData as String] = key
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }
    @discardableResult static func remove() -> Bool {
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// One authenticated exchange per TCP connection. Each random server challenge
/// derives a different session key; role-bound AEAD prevents replay/reflection.
/// Only a successful durable import may cause an acknowledgement.
enum LocalClipSyncWire {
    static let maxFrame = 2 * 1024 * 1024
    static let maxClipBytes = 256 * 1024
    static let maxItems = 4
    static let port = NWEndpoint.Port(rawValue: 49179)!
    static let host = NWEndpoint.Host.ipv4(.loopback)

    enum Failure: Error { case invalid, tooLarge }
    enum Role: String { case request, batch, ack, receipt, shortcutBatch, shortcutAck, shortcutReceipt }
    static func sessionKey(pair: Data, challenge: Data) throws -> SymmetricKey {
        guard pair.count == 32, challenge.count == 32 else { throw Failure.invalid }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: pair),
            salt: challenge, info: Data("ClipHistory local-sync protocol v1".utf8), outputByteCount: 32)
    }
    static func seal(_ data: Data, key: SymmetricKey, role: Role) throws -> Data {
        guard !data.isEmpty, data.count <= maxFrame - 32 else { throw Failure.tooLarge }
        return try ChaChaPoly.seal(data, using: key, authenticating: Data(role.rawValue.utf8)).combined
    }
    static func open(_ data: Data, key: SymmetricKey, role: Role) throws -> Data {
        guard data.count >= 28, data.count <= maxFrame else { throw Failure.invalid }
        return try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: data), using: key,
                                  authenticating: Data(role.rawValue.utf8))
    }
    static func validBatch(_ clips: [HistoryItem]) -> Bool {
        guard clips.count <= maxItems, Set(clips.map(\.id)).count == clips.count else { return false }
        return clips.allSatisfy { !$0.text.isEmpty && !$0.isPreviewOnly &&
            $0.text.utf8.count <= maxClipBytes && $0.capturedAt.timeIntervalSinceReferenceDate.isFinite &&
            LocalClipPairing.decode($0.text) == nil }
    }
    /// Oldest pending entries first; trim for escaped text, never truncate a clip.
    static func offer(_ pending: [HistoryItem]) throws -> ([HistoryItem], Data) {
        var offered: [HistoryItem] = []
        var encoded = try JSONEncoder().encode(offered)
        for item in pending.prefix(maxItems) {
            let next = offered + [item]
            guard validBatch(next) else { break }
            let bytes = try JSONEncoder().encode(next)
            guard bytes.count <= maxFrame - 32 else { break }
            offered = next; encoded = bytes
        }
        return (offered, encoded)
    }
    static let maxShortcutFrame = SpeechShortcutRules.maxBytes + 2048
    struct ShortcutOffer: Codable { var snapshot: SpeechShortcutSnapshot? }
    static func shortcutOffer(_ snapshot: SpeechShortcutSnapshot?, seen: UUID?) throws -> Data {
        if let snapshot, !snapshot.valid { throw Failure.invalid }
        let bytes = try JSONEncoder().encode(ShortcutOffer(snapshot: snapshot?.id == seen ? nil : snapshot))
        guard bytes.count <= maxShortcutFrame - 32 else { throw Failure.tooLarge }
        return bytes
    }
    static func shortcutDigest(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
    static func params() -> NWParameters {
        let p = NWParameters.tcp
        p.requiredInterfaceType = .loopback
        return p
    }
    static func listener() throws -> NWListener {
        let p = params()
        p.requiredLocalEndpoint = .hostPort(host: host, port: port)
        // No wildcard, no Bonjour, no LAN address, no DNS discovery.
        return try NWListener(using: p)
    }
}

/// Bounded length-prefixed transport. All methods called only from a dedicated
/// utility queue. Reject oversized frames before allocating their payload.
private final class ClipSyncChannel {
    let connection: NWConnection
    private var done = false
    private let queue: DispatchQueue
    private let ended: () -> Void
    init(_ connection: NWConnection, queue: DispatchQueue, ended: @escaping () -> Void) {
        self.connection = connection; self.queue = queue; self.ended = ended
    }
    func start(_ ready: @escaping () -> Void) {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.done else { return }
            switch state {
            case .ready: ready()
            case .failed, .cancelled: self.close()
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in self?.close() }
    }
    func close() {
        guard !done else { return }
        done = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        ended()
    }
    func send(_ data: Data, completion: @escaping () -> Void) {
        guard !done else { return }
        guard !data.isEmpty, data.count <= LocalClipSyncWire.maxFrame else { close(); return }
        let n = UInt32(data.count)
        var frame = Data([UInt8((n >> 24) & 255), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)])
        frame.append(data)
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self, !self.done else { return }
            if error == nil { completion() } else { self.close() }
        })
    }
    func read(limit: Int, completion: @escaping (Data) -> Void) {
        receiveExactly(4, buffer: Data()) { [weak self] head in
            guard let self, !self.done else { return }
            let n = head.reduce(0) { ($0 << 8) | Int($1) }
            guard n > 0, n <= limit, n <= LocalClipSyncWire.maxFrame else { self.close(); return }
            self.receiveExactly(n, buffer: Data(), completion)
        }
    }
    private func receiveExactly(_ count: Int, buffer: Data, _ completion: @escaping (Data) -> Void) {
        guard !done else { return }
        let left = count - buffer.count
        if left == 0 { completion(buffer); return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: min(left, 64 * 1024)) {
            [weak self] data, _, complete, error in
            guard let self, !self.done else { return }
            guard error == nil, let data, !data.isEmpty, data.count <= left else { self.close(); return }
            var next = buffer; next.append(data)
            if next.count == count { completion(next) }
            else if complete { self.close() }
            else { self.receiveExactly(count, buffer: next, completion) }
        }
    }
}

/// Listener only while user-enabled app is actually active/playing. One client
/// at a time and eight-second total deadline cap buffers/callbacks.
final class LocalClipSyncServer {
    private let queue = DispatchQueue(label: "cliphistory.local-sync.server", qos: .utility)
    private var listener: NWListener?
    private var channel: ClipSyncChannel?
    private var generation = UUID()
    func start(pair: Data, pending: @escaping () -> [HistoryItem],
               acknowledge: @escaping ([HistoryItem]) -> Bool, shortcuts: @escaping () -> SpeechShortcutSnapshot? = { nil }, shortcutAcknowledged: @escaping (UUID) -> Void = { _ in }, unavailable: @escaping () -> Void) {
        queue.async {
            self.stopWork()
            guard pair.count == 32 else { return }
            let token = self.generation
            do {
                let listener = try LocalClipSyncWire.listener()
                self.listener = listener
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self, self.generation == token else { return }
                    if case .failed = state {
                        self.stopWork()
                        DispatchQueue.main.async { unavailable() }
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self, self.generation == token, self.channel == nil else { connection.cancel(); return }
                    guard case .hostPort(let host, _) = connection.endpoint,
                          host == LocalClipSyncWire.host else { connection.cancel(); return }
                    let channel = ClipSyncChannel(connection, queue: self.queue) { [weak self] in
                        if self?.generation == token { self?.channel = nil }
                    }
                    self.channel = channel
                    channel.start { [weak self, weak channel] in
                        guard let self, let channel, self.generation == token,
                              let challenge = LocalClipSyncKeyStore.random(),
                              let key = try? LocalClipSyncWire.sessionKey(pair: pair, challenge: challenge) else { channel?.close(); return }
                        channel.send(challenge) {
                            channel.read(limit: 256) { request in
                                guard let request = try? LocalClipSyncWire.open(request, key: key, role: .request),
                                      let command = String(data: request, encoding: .utf8) else { channel.close(); return }
                                if command.hasPrefix("shortcut-pull:") {
                                    let raw = String(command.dropFirst(14))
                                    guard raw == "-" || UUID(uuidString: raw) != nil else { channel.close(); return }
                                    DispatchQueue.main.async {
                                        let snapshot = shortcuts()
                                        self.queue.async {
                                            guard self.generation == token, self.channel === channel,
                                                  let plain = try? LocalClipSyncWire.shortcutOffer(snapshot, seen: UUID(uuidString: raw)),
                                                  let sealed = try? LocalClipSyncWire.seal(plain, key: key, role: .shortcutBatch) else { channel.close(); return }
                                            let digest = LocalClipSyncWire.shortcutDigest(plain)
                                            channel.send(sealed) {
                                                channel.read(limit: 256) { ack in
                                                    guard (try? LocalClipSyncWire.open(ack, key: key, role: .shortcutAck)) == digest,
                                                          let receipt = try? LocalClipSyncWire.seal(digest, key: key, role: .shortcutReceipt) else { channel.close(); return }
                                                    // A shortcut receipt NEVER retires a clip or modifies the app snapshot.
                                                    channel.send(receipt) {
                                                        if let snapshot, snapshot.id != UUID(uuidString: raw) {
                                                            DispatchQueue.main.async { shortcutAcknowledged(snapshot.id) }
                                                        }
                                                        channel.close()
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    return
                                }
                                guard command == "pull" else { channel.close(); return }
                                // Read the outbox on its owning main queue only after authentication.
                                DispatchQueue.main.async {
                                    let offered = pending()
                                    self.queue.async {
                                        guard self.generation == token, self.channel === channel,
                                              let (clips, plain) = try? LocalClipSyncWire.offer(offered),
                                              let sealed = try? LocalClipSyncWire.seal(plain, key: key, role: .batch) else { channel.close(); return }
                                        channel.send(sealed) {
                                            channel.read(limit: 256) { ack in
                                                guard (try? LocalClipSyncWire.open(ack, key: key, role: .ack)) == Data("durable".utf8) else { channel.close(); return }
                                                DispatchQueue.main.async {
                                                    let saved = acknowledge(clips)
                                                    self.queue.async {
                                                        guard self.generation == token, self.channel === channel else { return }
                                                        guard saved, let receipt = try? LocalClipSyncWire.seal(Data("retired".utf8), key: key, role: .receipt) else { channel.close(); return }
                                                        channel.send(receipt) { channel.close() }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                listener.start(queue: self.queue)
            } catch { DispatchQueue.main.async { unavailable() } }
        }
    }
    func stop() { queue.async { self.stopWork() } }
    private func stopWork() {
        generation = UUID()
        channel?.close(); channel = nil
        listener?.newConnectionHandler = nil; listener?.stateUpdateHandler = nil
        listener?.cancel(); listener = nil
    }
}

/// Poll only from an idle visible keyboard; caller never supplies clipboard
/// content or Sarvam credentials. No network activity in the typing hot path.
final class LocalClipSyncClient {
    private let queue = DispatchQueue(label: "cliphistory.local-sync.client", qos: .utility)
    private var channel: ClipSyncChannel?
    private var generation = UUID()
    func pull(pair: Data, durableImport: @escaping ([HistoryItem], @escaping (Bool) -> Void) -> Void,
              completed: @escaping (Bool) -> Void) {
        queue.async {
            guard self.channel == nil, pair.count == 32 else {
                DispatchQueue.main.async { completed(false) }; return
            }
            let token = UUID(); self.generation = token
            let endpoint = NWEndpoint.hostPort(host: LocalClipSyncWire.host, port: LocalClipSyncWire.port)
            let conn = NWConnection(to: endpoint, using: LocalClipSyncWire.params())
            var didImport = false
            let transport = ClipSyncChannel(conn, queue: self.queue) { [weak self] in
                guard let self, self.generation == token else { return }
                self.channel = nil
                DispatchQueue.main.async { completed(didImport) }
            }
            self.channel = transport
            transport.start { [weak transport] in
                guard let transport else { return }
                transport.read(limit: 32) { challenge in
                    guard let key = try? LocalClipSyncWire.sessionKey(pair: pair, challenge: challenge),
                          let request = try? LocalClipSyncWire.seal(Data("pull".utf8), key: key, role: .request) else { transport.close(); return }
                    transport.send(request) {
                        transport.read(limit: LocalClipSyncWire.maxFrame) { wire in
                            guard let plain = try? LocalClipSyncWire.open(wire, key: key, role: .batch),
                                  let clips = try? JSONDecoder().decode([HistoryItem].self, from: plain),
                                  LocalClipSyncWire.validBatch(clips) else { transport.close(); return }
                            DispatchQueue.main.async {
                                durableImport(clips) { ok in
                                    self.queue.async {
                                        guard self.generation == token, self.channel === transport else { return }
                                        guard ok, let ack = try? LocalClipSyncWire.seal(Data("durable".utf8), key: key, role: .ack) else { transport.close(); return }
                                        transport.send(ack) {
                                            // A receipt confirms the app actually saved its retired outbox.
                                            // If the connection is lost before receipt, retry is idempotent.
                                            transport.read(limit: 256) { receipt in
                                                didImport = (try? LocalClipSyncWire.open(receipt, key: key, role: .receipt)) == Data("retired".utf8)
                                                transport.close()
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    func pullShortcuts(pair: Data, seen: UUID?, durableImport: @escaping (SpeechShortcutSnapshot?, @escaping (Bool) -> Void) -> Void,
              completed: @escaping (Bool) -> Void) {
        queue.async {
            guard self.channel == nil, pair.count == 32 else {
                DispatchQueue.main.async { completed(false) }; return
            }
            let token = UUID(); self.generation = token
            let endpoint = NWEndpoint.hostPort(host: LocalClipSyncWire.host, port: LocalClipSyncWire.port)
            let conn = NWConnection(to: endpoint, using: LocalClipSyncWire.params())
            var didImport = false
            let transport = ClipSyncChannel(conn, queue: self.queue) { [weak self] in
                guard let self, self.generation == token else { return }
                self.channel = nil
                DispatchQueue.main.async { completed(didImport) }
            }
            self.channel = transport
            transport.start { [weak transport] in
                guard let transport else { return }
                transport.read(limit: 32) { challenge in
                    guard let key = try? LocalClipSyncWire.sessionKey(pair: pair, challenge: challenge),
                          let request = try? LocalClipSyncWire.seal(Data(("shortcut-pull:" + (seen?.uuidString ?? "-")).utf8), key: key, role: .request) else { transport.close(); return }
                    transport.send(request) {
                        transport.read(limit: LocalClipSyncWire.maxShortcutFrame) { wire in
                            guard let plain = try? LocalClipSyncWire.open(wire, key: key, role: .shortcutBatch),
                                  let offer = try? JSONDecoder().decode(LocalClipSyncWire.ShortcutOffer.self, from: plain),
                                  (offer.snapshot?.valid ?? true) else { transport.close(); return }
                            DispatchQueue.main.async {
                                durableImport(offer.snapshot) { ok in
                                    self.queue.async {
                                        guard self.generation == token, self.channel === transport else { return }
                                        guard ok, let ack = try? LocalClipSyncWire.seal(LocalClipSyncWire.shortcutDigest(plain), key: key, role: .shortcutAck) else { transport.close(); return }
                                        transport.send(ack) {
                                            // A receipt confirms the app actually saved its retired outbox.
                                            // If the connection is lost before receipt, retry is idempotent.
                                            transport.read(limit: 256) { receipt in
                                                didImport = (try? LocalClipSyncWire.open(receipt, key: key, role: .shortcutReceipt)) == LocalClipSyncWire.shortcutDigest(plain)
                                                transport.close()
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    func stop() {
        queue.async { self.channel?.close() }
    }
}
