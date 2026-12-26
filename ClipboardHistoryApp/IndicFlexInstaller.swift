import Foundation
import CryptoKit
import SwiftUI

/// Resource manifest is generated at build time from the exact public immutable revision.
/// No model data, audio, or transcript is ever uploaded by this installer.
struct IndicFlexManifest: Codable {
    static let source = "simple-voice/indic-transcribe-flex-coreml"
    static let revisionID = "9fd3d003b999fad572aeb1d54c5f954118d9c63d"
    static let attribution = "Built with Indic-Transcribe-Flex from Bodhan AI / AI4Bharat."
    static let directories = ["Preprocessor.mlmodelc", "EncoderInt4.mlmodelc", "DecoderKV.mlmodelc"]
    static let looseFiles = ["vocab.json", "metadata.json", "NOTICE.md", "Indic_Open_Model_License.md"]

    struct Asset: Codable {
        let path: String
        let size: Int64
        let sha256: String
    }
    let repository: String
    let revision: String
    let files: [Asset]
    var total: Int64 { files.reduce(0) { $0 + $1.size } }

    func validate() throws {
        guard repository == Self.source, revision == Self.revisionID, !files.isEmpty, files.count <= 500,
              Set(files.map(\.path)).count == files.count else { throw IndicFlexInstallError.invalidManifest }
        for file in files {
            let parts = file.path.components(separatedBy: "/")
            guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\\") || $0.contains(":") }),
                  (Self.looseFiles.contains(file.path) || (parts.count > 1 && Self.directories.contains(parts[0]))),
                  file.path.utf8.count < 512, file.size > 0, file.size < 800_000_000,
                  file.sha256.utf8.count == 64, file.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw IndicFlexInstallError.invalidManifest
            }
        }
        guard (500_000_000...800_000_000).contains(total),
              Self.looseFiles.allSatisfy({ name in files.contains { $0.path == name } }),
              Self.directories.allSatisfy({ dir in files.contains { $0.path.hasPrefix(dir + "/") } }) else {
            throw IndicFlexInstallError.invalidManifest
        }
    }
    func url(for asset: Asset) -> URL {
        asset.path.components(separatedBy: "/").reduce(
            URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)")!
        ) { $0.appendingPathComponent($1) }
    }
    static func bundled() throws -> Self {
        let url = Bundle.main.url(forResource: "IndicFlexManifest", withExtension: "json", subdirectory: "IndicFlexResources")
            ?? Bundle.main.url(forResource: "IndicFlexManifest", withExtension: "json")
        guard let url else { throw IndicFlexInstallError.invalidManifest }
        let manifest = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        try manifest.validate()
        return manifest
    }
}

enum IndicFlexInstallError: LocalizedError {
    case invalidManifest, insufficientStorage, corruptAsset, network, unsupported, notInstalled
    var errorDescription: String? {
        switch self {
        case .invalidManifest: return "Model manifest is missing or invalid. Update ClipHistory."
        case .insufficientStorage: return "Not enough free space. Free about 1 GB and retry."
        case .corruptAsset: return "A model file failed verification. Nothing was installed. Retry."
        case .network: return "Model download was interrupted. Connect to the internet and retry."
        case .unsupported: return "This model needs iOS 18 or later."
        case .notInstalled: return "Download the offline model first."
        }
    }
}

enum IndicFlexModelFiles {
    static func root() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent("IndicFlex", isDirectory: true)
    }
    static func installedDirectory() throws -> URL {
        try root().appendingPathComponent(IndicFlexManifest.revisionID, isDirectory: true)
    }
    /// The installer wrote and verified every byte before publishing this directory.
    /// Cheap subsequent checks detect missing or truncated files; no network access.
    static func ready(manifest: IndicFlexManifest, at directory: URL) -> Bool {
        guard let revisionBytes = try? Data(contentsOf: directory.appendingPathComponent(".verified")),
              revisionBytes == Data(manifest.revision.utf8) else { return false }
        for asset in manifest.files {
            guard let attrs = try? directory.appendingPathComponent(asset.path).resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  attrs.isRegularFile == true, Int64(attrs.fileSize ?? -1) == asset.size else { return false }
        }
        return true
    }
    static func modelDirectory() throws -> URL {
        let manifest = try IndicFlexManifest.bundled(), directory = try installedDirectory()
        guard ready(manifest: manifest, at: directory) else { throw IndicFlexInstallError.notInstalled }
        return directory
    }
    static func verify(_ url: URL, asset: IndicFlexManifest.Asset) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var sha = SHA256()
        var count: Int64 = 0
        while let bytes = try file.read(upToCount: 1_048_576), !bytes.isEmpty {
            try Task.checkCancellation()
            count += Int64(bytes.count)
            guard count <= asset.size else { throw IndicFlexInstallError.corruptAsset }
            sha.update(data: bytes)
        }
        let digest = sha.finalize().map { String(format: "%02x", $0) }.joined()
        guard count == asset.size, digest == asset.sha256 else { throw IndicFlexInstallError.corruptAsset }
    }
}

private final class IndicFlexDownloadProgress: NSObject, URLSessionDownloadDelegate {
    let report: (Int64) -> Void
    init(report: @escaping (Int64) -> Void) { self.report = report }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) { report(totalBytesWritten) }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Public model CDNs may redirect. TLS + pinned file hashes remain authoritative.
        guard request.url?.scheme == "https" else { completionHandler(nil); return }
        completionHandler(request)
    }
}

@MainActor
final class IndicFlexInstaller: ObservableObject {
    static let shared = IndicFlexInstaller()
    enum State: Equatable { case unavailable, notInstalled, downloading, verifying, installed, cancelling, failed(String) }
    @Published private(set) var state: State = .notInstalled
    @Published private(set) var progress = 0.0
    @Published private(set) var verifiedBytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0
    private var operation: Task<Void, Never>?
    private var generation = UUID()
    private var fileIndex = -1

    var busy: Bool { state == .downloading || state == .verifying || state == .cancelling }
    init() { refresh() }
    func refresh() {
        guard !busy else { return }
        do {
            let manifest = try IndicFlexManifest.bundled()
            totalBytes = manifest.total
            let directory = try IndicFlexModelFiles.installedDirectory()
            state = IndicFlexModelFiles.ready(manifest: manifest, at: directory) ? .installed : .notInstalled
            verifiedBytes = state == .installed ? totalBytes : 0
            progress = state == .installed ? 1 : 0
        } catch { state = .unavailable }
    }
    func start() {
        guard !busy, state != .installed else { return }
        guard #available(iOS 18.0, *) else { state = .failed(IndicFlexInstallError.unsupported.localizedDescription); return }
        let token = UUID()
        generation = token
        state = .downloading
        progress = 0
        verifiedBytes = 0
        operation = Task { [weak self] in await self?.install(token: token) }
    }
    func cancel() {
        guard busy, state != .cancelling else { return }
        state = .cancelling
        operation?.cancel()
    }
    /// Call only after explicit user confirmation and when no speech model is loaded.
    func delete() {
        guard !busy else { return }
        do {
            let directory = try IndicFlexModelFiles.installedDirectory()
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
            refresh()
        } catch { state = .failed("Could not remove downloaded model. Try again.") }
    }
    private func install(token: UUID) async {
        let fm = FileManager.default
        var staging: URL?
        defer {
            if let staging { try? fm.removeItem(at: staging) }
            if generation == token { operation = nil; fileIndex = -1 }
        }
        do {
            let manifest = try IndicFlexManifest.bundled()
            let root = try IndicFlexModelFiles.root()
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            var unbacked = root
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try unbacked.setResourceValues(values)
            // Remove abandoned staging only for this model, never a published installation.
            for orphan in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where orphan.lastPathComponent.hasPrefix(".staging-") {
                try fm.removeItem(at: orphan)
            }
            totalBytes = manifest.total
            let capacity = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            guard capacity.map({ $0 >= manifest.total + 150_000_000 }) ?? true else { throw IndicFlexInstallError.insufficientStorage }
            let stage = root.appendingPathComponent(".staging-" + token.uuidString, isDirectory: true)
            staging = stage
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 1800
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            var complete: Int64 = 0
            for (index, asset) in manifest.files.enumerated() {
                try Task.checkCancellation()
                state = .downloading
                fileIndex = index
                let before = complete, total = manifest.total
                let delegate = IndicFlexDownloadProgress { [weak self] bytes in
                    Task { @MainActor in
                        guard let self, self.generation == token, self.fileIndex == index, self.state == .downloading else { return }
                        self.progress = max(self.progress, Double(before + min(asset.size, max(0, bytes))) / Double(total))
                    }
                }
                let (temporary, response) = try await session.download(from: manifest.url(for: asset), delegate: delegate)
                defer { try? fm.removeItem(at: temporary) }
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https" else { throw IndicFlexInstallError.network }
                state = .verifying
                let background = Task.detached(priority: .utility) { try IndicFlexModelFiles.verify(temporary, asset: asset) }
                try await withTaskCancellationHandler(operation: { try await background.value }, onCancel: { background.cancel() })
                try Task.checkCancellation()
                let destination = stage.appendingPathComponent(asset.path)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: temporary, to: destination)
                complete += asset.size
                verifiedBytes = complete
                progress = Double(complete) / Double(total)
            }
            try Task.checkCancellation()
            try Data(manifest.revision.utf8).write(to: stage.appendingPathComponent(".verified"), options: .atomic)
            guard IndicFlexModelFiles.ready(manifest: manifest, at: stage) else { throw IndicFlexInstallError.corruptAsset }
            let installed = try IndicFlexModelFiles.installedDirectory()
            // Atomic publish: all inputs and notice files are verified before the folder becomes visible.
            if fm.fileExists(atPath: installed.path) {
                _ = try fm.replaceItemAt(installed, withItemAt: stage)
            } else { try fm.moveItem(at: stage, to: installed) }
            staging = nil
            state = .installed
            progress = 1
        } catch {
            progress = 0; verifiedBytes = 0
            if Task.isCancelled { state = .notInstalled }
            else if let local = error as? IndicFlexInstallError { state = .failed(local.localizedDescription) }
            else { state = .failed("Download could not finish. Check connection and free space, then retry.") }
        }
    }
}

/// Integrate in main-app Voice settings only. Never instantiate in a keyboard extension.
struct IndicFlexDownloadPanel: View {
    @ObservedObject var installer = IndicFlexInstaller.shared
    @State private var confirmingDelete = false
    /// The integrating audio engine must hold this true while loading or using the model.
    var modelInUse = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Enhanced offline voice").font(.headline)
            Text(IndicFlexManifest.attribution).font(.caption)
            if installer.totalBytes > 0 {
                Text("\(ByteCountFormatter.string(fromByteCount: installer.totalBytes, countStyle: .file)) · Once downloaded, no internet needed")
                    .font(.caption).foregroundStyle(.secondary)
            }
            switch installer.state {
            case .installed:
                Label("Model ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Button("Remove downloaded model", role: .destructive) { confirmingDelete = true }.disabled(modelInUse)
            case .downloading, .verifying, .cancelling:
                ProgressView(value: installer.progress)
                Text(installer.state == .verifying ? "Verifying model files…" : installer.state == .cancelling ? "Cancelling…" : "Downloading \(Int(installer.progress * 100))%")
                    .font(.caption)
                Button("Cancel download") { installer.cancel() }.disabled(installer.state == .cancelling)
            case .unavailable:
                Text("Enhanced model unavailable in this build.").font(.caption).foregroundStyle(.secondary)
            case .failed(let error):
                Text(error).font(.caption).foregroundStyle(.secondary)
                Button("Retry download") { installer.start() }
            case .notInstalled:
                Button("Download offline model") { installer.start() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .confirmationDialog("Remove downloaded voice model?", isPresented: $confirmingDelete) {
            Button("Remove model", role: .destructive) { if !modelInUse { installer.delete() } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("You can download it again later. Clipboard history stays unchanged.") }
    }
}
