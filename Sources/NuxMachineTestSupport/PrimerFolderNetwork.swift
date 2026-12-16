#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import CryptoKit
import Foundation
import Nuxie

/// The network an app reaches when its Nux Experiences are bundled
/// `nux build` folders: `/v1/published` and `/v1/sync` list the folders'
/// publications in the order named under `https://<host>/`, and each file a
/// publication names is served from its folder there. Every other request has
/// no connection.
package final class PrimerFolderNetwork: URLProtocol {
    /// The host of the API endpoint and the asset base.
    package static let host = "nux.sdk-fixtures.nuxie.test"
    package static let apiEndpoint = URL(string: "https://\(host)")!

    private static let served = Served()

    private static let testOnlyDevKeyId = "TEST_ONLY_DEV_KEYPAIR"

    /// Signs a publication manifest using the deterministic `TEST_ONLY_DEV_KEYPAIR`
    /// trusted by `PrimerTrustRoots.keys(for: .development)` in Debug builds.
    package static func signDevEntry(for pub: PrimerPublication) throws -> SyncPublishedExperience {
        let manifest = SyncPublishedManifest(
            schema: pub.schema,
            plan: SyncPublishedFile(
                key: pub.plan.key,
                sha256: pub.plan.sha256,
                sizeBytes: pub.plan.sizeBytes
            ),
            assets: pub.assets.map {
                SyncPublishedAsset(
                    path: $0.path,
                    kind: $0.kind,
                    key: $0.key,
                    sha256: $0.sha256,
                    sizeBytes: $0.sizeBytes,
                    contentType: $0.contentType
                )
            },
            experienceId: pub.experienceId,
            experienceVersionId: pub.experienceVersionId,
            versionNumber: pub.versionNumber,
            environment: pub.environment,
            appPlatformId: pub.appPlatformId,
            buildId: pub.buildId
        )
        let manifestBytes = try JSONEncoder().encode(manifest)
        let devKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x42, count: 32))
        let payload = PrimerBundleSignatureVerifier.buildSigningPayload(manifestBytes: manifestBytes)
        let signature = try devKey.signature(for: payload)
        let envelope = PrimerSignatureEnvelope(
            manifestSha256: PrimerBundleSignatureVerifier.sha256Hex(manifestBytes),
            signatures: [
                PrimerSignatureEntry(
                    keyId: Self.testOnlyDevKeyId,
                    signedAt: "2026-12-14T00:00:00Z",
                    signature: signature.base64EncodedString()
                ),
            ]
        )
        return SyncPublishedExperience(
            experience: pub.experienceId,
            version: pub.experienceVersionId,
            manifestBytesBase64: manifestBytes.base64EncodedString(),
            signature: envelope
        )
    }

    /// Serve the folders `names` under `base` (a `file:` folder).
    package static func serve(_ names: [String], under base: URL) throws {
        let publications = try PrimerFixture.publications(names, under: base)
        let assetBase = "https://\(host)/"
        let entries = try publications.map { try Self.signDevEntry(for: $0) }
        let tagInput = names.joined(separator: ",")
        let tag = "folders-\(SHA256.hash(data: Data(tagInput.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined())"
        let published = SyncPublished(
            tag: tag,
            experiences: entries,
            countedEvents: [],
            assetBaseUrl: assetBase
        )
        let publishedBytes = try JSONEncoder().encode(published)
        let publishedObj = (try JSONSerialization.jsonObject(with: publishedBytes) as? [String: Any]) ?? [:]
        served.value = ServedPayload(
            publishedObject: publishedObj,
            publishedBytes: publishedBytes,
            assetBase: assetBase,
            base: base.standardizedFileURL
        )
    }

    override package class func canInit(with request: URLRequest) -> Bool { true }
    override package class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override package func stopLoading() {}

    override package func startLoading() {
        do {
            guard let url = request.url, url.host == Self.host, let served = Self.served.value else {
                throw URLError(.notConnectedToInternet)
            }
            let bytes: Data
            var headers: [String: String] = [:]
            let nowISO = SyncTimestamp.format(Date())

            switch url.path {
            case "/v1/published":
                bytes = served.publishedBytes
                headers = [
                    "Content-Type": "application/json",
                    "ETag": "\"\(SHA256.hash(data: bytes).prefix(8).map { String(format: "%02x", $0) }.joined())\"",
                ]

            case "/v1/sync":
                let body = Self.readRequestBody(request)
                let reqJSON = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                let person = reqJSON?["person"] as? [String: Any]
                let personId = (person?["id"] as? String) ?? "anon_folder"
                let items = reqJSON?["items"] as? [[String: Any]] ?? []
                let lastN = (items.last?["n"] as? Int) ?? 0
                let responseObj: [String: Any] = [
                    "taken": lastN,
                    "now": nowISO,
                    "id": personId,
                    "heard": nowISO,
                    "revision": 1,
                    "published": served.publishedObject,
                    "asset_base_url": served.assetBase,
                    "records": [Any](),
                    "answers": [String: Any](),
                    "facts": [
                        "revision": 1,
                        "properties": [String: Any](),
                        "access": [String: Any](),
                        "assignments": [String: Any](),
                    ],
                ]
                bytes = try JSONSerialization.data(withJSONObject: responseObj)
                headers = ["Content-Type": "application/json"]

            case "/v1/events":
                let body = Self.readRequestBody(request)
                let reqJSON = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                let events = reqJSON?["events"] as? [[String: Any]] ?? []
                let responseObj: [String: Any] = ["accepted": events.count, "now": nowISO]
                bytes = try JSONSerialization.data(withJSONObject: responseObj)
                headers = ["Content-Type": "application/json"]

            case "/v1/wait":
                // Fixture server has no long-poll wait stream; return 404 so the
                // coordinator's wait loop backs off instead of busy-polling.
                let body = Data(#"{"error":"wait unsupported in folder fixture"}"#.utf8)
                guard let response = HTTPURLResponse(
                    url: url,
                    statusCode: 404,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Type": "application/json",
                        "Content-Length": String(body.count),
                    ]
                ) else {
                    throw URLError(.badServerResponse)
                }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
                return

            default:
                let file = served.base.appendingPathComponent(String(url.path.dropFirst())).standardizedFileURL
                guard file.path.hasPrefix(served.base.path + "/"),
                      FileManager.default.fileExists(atPath: file.path) else {
                    throw URLError(.notConnectedToInternet)
                }
                bytes = try Data(contentsOf: file)
                headers["Content-Type"] = Self.contentType(for: file)
            }
            headers["Content-Length"] = String(bytes.count)
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers) else {
                throw URLError(.badServerResponse)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private static func readRequestBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return data
    }

    private static func contentType(for file: URL) -> String {
        switch file.pathExtension.lowercased() {
        case "mp4": "video/mp4"
        case "mov": "video/quicktime"
        case "webm": "video/webm"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "webp": "image/webp"
        case "ttf": "font/ttf"
        case "otf": "font/otf"
        default: "application/octet-stream"
        }
    }
}

private struct ServedPayload: @unchecked Sendable {
    let publishedObject: [String: Any]
    let publishedBytes: Data
    let assetBase: String
    let base: URL
}

private final class Served: @unchecked Sendable {
    private let lock = NSLock()
    private var held: ServedPayload?

    var value: ServedPayload? {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }
}
#endif
