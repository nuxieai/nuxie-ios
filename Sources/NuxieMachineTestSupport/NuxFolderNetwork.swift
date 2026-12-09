#if os(iOS) && !targetEnvironment(macCatalyst)
import CryptoKit
import Foundation
import Nuxie

/// The network an app reaches when its Nux Experiences are bundled
/// `nux build` folders: the profile lists the folders' publications, in the
/// order named, under the asset base `https://<host>/`, and each file a
/// publication names is served from its folder there. Every other request
/// has no connection.
///
/// The SDK reads that profile through its own profile channel, so it hands
/// the publications to its Nux runner as an admitted profile does, and its
/// events reach the runner as they would in an app.
package final class NuxFolderNetwork: URLProtocol {
    /// The host of the API endpoint and the asset base.
    package static let host = "nux.sdk-fixtures.nuxie.test"
    package static let apiEndpoint = URL(string: "https://\(host)")!

    private static let served = Served()

    /// Serve the folders `names` under `base` (a `file:` folder).
    package static func serve(_ names: [String], under base: URL) throws {
        let publications = try NuxFixture.publications(names, under: base)
        let listed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(publications))
        let assetBase = "https://\(host)/"
        let profile = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": "nuxie.journey-plane-profile.v2", "status": "ok",
            "delivery": ["renderBaseUrl": assetBase, "assetBaseUrl": assetBase],
            "features": [Any](),
            "facts": ["properties": [String: Any](), "memberships": [String: Any](), "assignments": [String: Any]()],
            "releases": [Any](), "armedLegs": [Any](),
            "nuxExperiences": listed,
        ] as [String: Any])
        served.value = (profile, base.standardizedFileURL)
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
            if url.path == "/profile" {
                // A profile names the app and environment it is for, and its
                // version, as the server's does.
                bytes = served.profile
                headers = ["Content-Type": "application/json", "Nuxie-App-Id": "nux-folders",
                           "Nuxie-App-Environment": "test",
                           "ETag": "\"\(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())\""]
            } else {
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

/// What the network serves: the profile and the folder its files are under,
/// read on the loading threads URLSession picks.
private final class Served: @unchecked Sendable {
    private let lock = NSLock()
    private var held: (profile: Data, base: URL)?

    var value: (profile: Data, base: URL)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return held
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            held = newValue
        }
    }
}
#endif
