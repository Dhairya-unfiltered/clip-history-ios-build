import Foundation
import CryptoKit

@main struct InstallerTests {
    static func main() throws {
        let manifest = try JSONDecoder().decode(IndicFlexManifest.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        try manifest.validate()
        precondition(manifest.url(for: manifest.files[0]).absoluteString.hasPrefix("https://huggingface.co/simple-voice/indic-transcribe-flex-coreml/resolve/9fd3d003b999fad572aeb1d54c5f954118d9c63d/"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        precondition(!IndicFlexModelFiles.ready(manifest: manifest, at: root))
        try Data(manifest.revision.utf8).write(to: root.appendingPathComponent(".verified"))
        precondition(!IndicFlexModelFiles.ready(manifest: manifest, at: root))
        let bytes = Data("known local asset".utf8)
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let file = root.appendingPathComponent("fixture")
        let asset = IndicFlexManifest.Asset(path: "fixture", size: Int64(bytes.count), sha256: sha)
        try bytes.write(to: file)
        try IndicFlexModelFiles.verify(file, asset: asset)
        try Data(repeating: 0, count: bytes.count).write(to: file)
        do { try IndicFlexModelFiles.verify(file, asset: asset); fatalError("same-size corruption accepted") }
        catch IndicFlexInstallError.corruptAsset {}
        try Data(repeating: 0, count: bytes.count + 1).write(to: file)
        do { try IndicFlexModelFiles.verify(file, asset: asset); fatalError("oversized corrupt file accepted") }
        catch IndicFlexInstallError.corruptAsset {}
        let bad = IndicFlexManifest(repository: manifest.repository, revision: manifest.revision,
            files: manifest.files + [.init(path: "DecoderKV.mlmodelc/../oops", size: 1, sha256: sha)])
        do { try bad.validate(); fatalError("traversal accepted") }
        catch IndicFlexInstallError.invalidManifest {}
        print("PASS: immutable manifest, HTTPS source, readiness gate, verified SHA256, same-size corruption, oversized file, path traversal")
    }
}
