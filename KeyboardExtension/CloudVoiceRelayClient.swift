import Foundation

/// The deployment must configure this endpoint explicitly and supply an authenticated
/// installation credential via a secure enrollment flow. It is NOT an AI Gateway API key.
/// Do not add a static key to Info.plist, Swift source, an IPA, or a clipboard transfer.
/// No anonymous token minting or production relay is part of this sandbox.
final class CloudVoiceRelayClient: NSObject, URLSessionTaskDelegate {
    private let endpoint: URL
    private let credential: () async throws -> String

    init(endpoint: URL, credential: @escaping () async throws -> String) {
        self.endpoint = endpoint
        self.credential = credential
    }

    func grant() async throws -> CloudVoiceGrant {
        guard endpoint.scheme == "https", endpoint.host != nil,
              endpoint.user == nil, endpoint.password == nil, endpoint.fragment == nil,
              endpoint.query == nil else { throw CloudVoiceError.freeUnavailable }
        let proof = try await credential()
        guard !proof.isEmpty, proof.utf8.count <= 4096,
              proof.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7e }) else {
            throw CloudVoiceError.freeUnavailable
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("Bearer " + proof, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": CloudVoiceGrant.model, "maximumAudioSeconds": 30, "freeOnly": true
        ])
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 9
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        // Bound response bytes while reading; no token response is persisted or logged.
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == endpoint else { throw CloudVoiceError.freeUnavailable }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 16_384 else { throw CloudVoiceError.freeUnavailable }
            data.append(byte)
        }
        let grant = try JSONDecoder().decode(CloudVoiceGrant.self, from: data)
        try grant.validate()
        return grant
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Relay credentials must never be forwarded to another URL.
        completionHandler(nil)
    }
}
