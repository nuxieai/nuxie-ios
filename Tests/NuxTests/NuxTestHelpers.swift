import CryptoKit
import Foundation
import zlib
@testable import Nux

enum NuxTestFixtures {
    // Golden Ed25519 vector matching `nux-bundle-verify` and `PrimerBundleSignatureTests`.
    static let goldenManifest = Data(
        "{\"assets\":[],\"bundleId\":\"com.nuxie.golden\",\"mode\":\"standalone\",\"program\":{\"contentType\":\"application/octet-stream\",\"key\":\"plan.bin\",\"sha256\":\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\",\"sizeBytes\":0},\"schema\":\"nux.bundle.v2\",\"version\":1}\n".utf8
    )
    static let goldenPublicKeyNuxpub = "nuxpub1:9X56T9A886168w/88s/T/W85k3z3/jE5/387/z83/30="

    /// Builds a minimal valid `plan.bin` carrying `PRMP` magic and `PLAN_FORMAT_VERSION` (default 35).
    static func makePlanBytes(payload: String = "standalone-plan-v35", formatVersion: UInt16 = 35) -> Data {
        var data = Data([0x50, 0x52, 0x4D, 0x50]) // "PRMP"
        data.append(UInt8(formatVersion & 0xFF))
        data.append(UInt8((formatVersion >> 8) & 0xFF))
        data.append(Data(payload.utf8))
        return data
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func makeKeyPair(seedByte: UInt8) throws -> (privateKey: Curve25519.Signing.PrivateKey, publicKey: NuxPublicKey) {
        let seed = Data(repeating: seedByte, count: 32)
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let publicKey = try NuxPublicKey(rawBytes: privateKey.publicKey.rawRepresentation)
        return (privateKey, publicKey)
    }

    static func signManifest(
        manifestBytes: Data,
        signers: [(keyId: String, privateKey: Curve25519.Signing.PrivateKey, signedAt: String)]
    ) throws -> Data {
        let payload = NuxSignatureVerifier.buildSigningPayload(manifestBytes: manifestBytes)
        let entries = try signers.map { signer -> NuxSignatureEntry in
            let sig = try signer.privateKey.signature(for: payload)
            return NuxSignatureEntry(
                algorithm: "ed25519",
                keyId: signer.keyId,
                signedAt: signer.signedAt,
                signature: sig.base64EncodedString()
            )
        }
        let envelope = NuxSignatureEnvelope(
            manifestSha256: sha256Hex(manifestBytes),
            signatures: entries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(envelope)
    }

    struct AssetFixture {
        let path: String
        let kind: String
        let contentType: String
        let bytes: Data
        let shaderSpec: NuxShaderSpec?

        var sha256: String { NuxTestFixtures.sha256Hex(bytes) }
        var key: String { "sha256/\(sha256)" }
    }

    static func makeManifestBytes(
        bundleId: String? = "com.acme.onboarding",
        version: UInt64? = 1,
        mode: String? = "standalone",
        expiresAt: String? = nil,
        planFormat: Int? = 35,
        engineApi: Int? = 4,
        planBytes: Data,
        assets: [AssetFixture] = []
    ) throws -> Data {
        var root: [String: Any] = [
            "schema": "nux.bundle.v2",
            "program": [
                "key": "plan.bin",
                "sha256": sha256Hex(planBytes),
                "sizeBytes": planBytes.count,
                "contentType": "application/octet-stream",
            ],
            "assets": assets.map { asset -> [String: Any] in
                var entry: [String: Any] = [
                    "path": asset.path,
                    "kind": asset.kind,
                    "key": asset.key,
                    "sha256": asset.sha256,
                    "sizeBytes": asset.bytes.count,
                    "contentType": asset.contentType,
                ]
                if let spec = asset.shaderSpec {
                    entry["shaderSpec"] = [
                        "geometry": spec.geometry,
                        "hookKind": spec.hookKind,
                        "mode": spec.mode,
                    ]
                }
                return entry
            },
        ]
        if let bundleId { root["bundleId"] = bundleId }
        if let version { root["version"] = version }
        if let mode { root["mode"] = mode }
        if let expiresAt { root["expiresAt"] = expiresAt }
        if planFormat != nil || engineApi != nil {
            var rt: [String: Any] = [:]
            if let planFormat { rt["planFormat"] = planFormat }
            if let engineApi { rt["engineApi"] = engineApi }
            root["minRuntime"] = rt
        }
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    /// Writes an unpacked `.nux` directory bundle on disk.
    static func writeDirectoryBundle(
        at directory: URL,
        manifestBytes: Data,
        signatureBytes: Data?,
        planBytes: Data,
        assets: [AssetFixture] = []
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try manifestBytes.write(to: directory.appendingPathComponent("manifest.json"))
        if let signatureBytes {
            try signatureBytes.write(to: directory.appendingPathComponent("signature.json"))
        }
        try planBytes.write(to: directory.appendingPathComponent("plan.bin"))
        if !assets.isEmpty {
            let shaDir = directory.appendingPathComponent("sha256", isDirectory: true)
            try fm.createDirectory(at: shaDir, withIntermediateDirectories: true)
            for asset in assets {
                try asset.bytes.write(to: directory.appendingPathComponent(asset.key))
            }
        }
    }

    struct ZipEntryInput {
        let path: String
        let data: Data
        let deflate: Bool
        let versionMadeBy: UInt16
        let flags: UInt16
        let externalAttrs: UInt32
        let overrideCrc: UInt32?
        let overrideMethod: UInt16?
        let overrideLfhUncompressedLen: UInt32?
        let overrideCdUncompressedLen: UInt32?
        let extraTrailingLocalBytes: Data

        init(
            path: String,
            data: Data,
            deflate: Bool = false,
            versionMadeBy: UInt16 = (3 << 8) | 20,
            flags: UInt16 = 0x0800,
            externalAttrs: UInt32 = 0o100644 << 16,
            overrideCrc: UInt32? = nil,
            overrideMethod: UInt16? = nil,
            overrideLfhUncompressedLen: UInt32? = nil,
            overrideCdUncompressedLen: UInt32? = nil,
            extraTrailingLocalBytes: Data = Data()
        ) {
            self.path = path
            self.data = data
            self.deflate = deflate
            self.versionMadeBy = versionMadeBy
            self.flags = flags
            self.externalAttrs = externalAttrs
            self.overrideCrc = overrideCrc
            self.overrideMethod = overrideMethod
            self.overrideLfhUncompressedLen = overrideLfhUncompressedLen
            self.overrideCdUncompressedLen = overrideCdUncompressedLen
            self.extraTrailingLocalBytes = extraTrailingLocalBytes
        }
    }

    /// Deterministic ZIP archive builder for tests (supports both valid `.nux` archives
    /// and targeted malformed ZIP structures for security regression tests).
    static func buildZip(
        entries: [ZipEntryInput],
        eocdComment: Data = Data(),
        trailingGarbage: Data = Data()
    ) throws -> Data {
        var out = Data()
        struct CDRecord {
            let name: Data
            let versionMadeBy: UInt16
            let flags: UInt16
            let method: UInt16
            let crc: UInt32
            let compLen: UInt32
            let uncompLen: UInt32
            let externalAttrs: UInt32
            let localOffset: UInt32
        }
        var records: [CDRecord] = []

        func appendU16(_ v: UInt16) {
            out.append(UInt8(v & 0xFF))
            out.append(UInt8((v >> 8) & 0xFF))
        }
        func appendU32(_ v: UInt32) {
            out.append(UInt8(v & 0xFF))
            out.append(UInt8((v >> 8) & 0xFF))
            out.append(UInt8((v >> 16) & 0xFF))
            out.append(UInt8((v >> 24) & 0xFF))
        }

        for entry in entries {
            let nameBytes = Data(entry.path.utf8)
            let crc = entry.overrideCrc ?? computeCRC32(entry.data)
            let payload: Data
            let method: UInt16
            if let overrideMethod = entry.overrideMethod {
                method = overrideMethod
                payload = entry.data
            } else if entry.deflate {
                method = 8
                payload = try rawDeflate(entry.data)
            } else {
                method = 0
                payload = entry.data
            }
            let localOffset = UInt32(out.count)
            let compLen = UInt32(payload.count)
            let lfhUncomp = entry.overrideLfhUncompressedLen ?? UInt32(entry.data.count)
            let cdUncomp = entry.overrideCdUncompressedLen ?? UInt32(entry.data.count)

            appendU32(0x0403_4B50)
            appendU16(20)
            appendU16(entry.flags)
            appendU16(method)
            appendU16(0)
            appendU16(0x0021)
            appendU32(crc)
            appendU32(compLen)
            appendU32(lfhUncomp)
            appendU16(UInt16(nameBytes.count))
            appendU16(0)
            out.append(nameBytes)
            out.append(payload)
            out.append(entry.extraTrailingLocalBytes)

            records.append(CDRecord(
                name: nameBytes,
                versionMadeBy: entry.versionMadeBy,
                flags: entry.flags,
                method: method,
                crc: crc,
                compLen: compLen,
                uncompLen: cdUncomp,
                externalAttrs: entry.externalAttrs,
                localOffset: localOffset
            ))
        }

        let cdOffset = UInt32(out.count)
        for rec in records {
            appendU32(0x0201_4B50)
            appendU16(rec.versionMadeBy)
            appendU16(20)
            appendU16(rec.flags)
            appendU16(rec.method)
            appendU16(0)
            appendU16(0x0021)
            appendU32(rec.crc)
            appendU32(rec.compLen)
            appendU32(rec.uncompLen)
            appendU16(UInt16(rec.name.count))
            appendU16(0)
            appendU16(0)
            appendU16(0)
            appendU16(0)
            appendU32(rec.externalAttrs)
            appendU32(rec.localOffset)
            out.append(rec.name)
        }
        let cdSize = UInt32(out.count) - cdOffset

        appendU32(0x0605_4B50)
        appendU16(0)
        appendU16(0)
        appendU16(UInt16(records.count))
        appendU16(UInt16(records.count))
        appendU32(cdSize)
        appendU32(cdOffset)
        appendU16(UInt16(eocdComment.count))
        out.append(eocdComment)
        out.append(trailingGarbage)
        return out
    }

    static func makeBundleArchive(
        manifestBytes: Data,
        signatureBytes: Data?,
        planBytes: Data,
        assets: [AssetFixture] = [],
        extraEntries: [ZipEntryInput] = [],
        deflateText: Bool = true
    ) throws -> Data {
        var entries: [ZipEntryInput] = [
            ZipEntryInput(path: "manifest.json", data: manifestBytes, deflate: deflateText),
            ZipEntryInput(path: "plan.bin", data: planBytes, deflate: deflateText),
        ]
        if let signatureBytes {
            entries.append(ZipEntryInput(path: "signature.json", data: signatureBytes, deflate: deflateText))
        }
        for asset in assets {
            entries.append(ZipEntryInput(path: asset.key, data: asset.bytes, deflate: false))
        }
        entries.append(contentsOf: extraEntries)
        entries.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        return try buildZip(entries: entries)
    }

    static func computeCRC32(_ data: Data) -> UInt32 {
        var crc = zlib.crc32(0, nil, 0)
        data.withUnsafeBytes { buf in
            guard let base = buf.bindMemory(to: Bytef.self).baseAddress else { return }
            crc = zlib.crc32(crc, base, uInt(data.count))
        }
        return UInt32(truncatingIfNeeded: crc)
    }

    static func rawDeflate(_ data: Data) throws -> Data {
        var stream = z_stream()
        let status = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else {
            throw NuxError.invalidArchive("deflateInit2 failed")
        }
        defer { deflateEnd(&stream) }

        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        try data.withUnsafeBytes { buf in
            let base = buf.bindMemory(to: Bytef.self).baseAddress
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(data.count)
            while true {
                let res: Int32 = chunk.withUnsafeMutableBufferPointer { outBuf in
                    stream.next_out = outBuf.baseAddress
                    stream.avail_out = uInt(outBuf.count)
                    return zlib.deflate(&stream, Z_FINISH)
                }
                let produced = chunk.count - Int(stream.avail_out)
                if produced > 0 {
                    output.append(contentsOf: chunk[0..<produced])
                }
                if res == Z_STREAM_END {
                    break
                }
                if res != Z_OK && res != Z_BUF_ERROR {
                    throw NuxError.invalidArchive("deflate failed with \(res)")
                }
            }
        }
        return output
    }
}

/// Thread-safe mock `URLProtocol` for deterministic remote OTA loader tests.
final class NuxMockURLProtocol: URLProtocol, @unchecked Sendable {
    enum ResponseAction: Sendable {
        case status(Int, headers: [String: String] = [:], body: Data = Data())
        case redirect(Int = 302, location: String)
        case error(Error)
    }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var handlers: [String: @Sendable (URLRequest) -> ResponseAction] = [:]
        private var recordedRequests: [String: [URLRequest]] = [:]

        func configure(testID: String, handler: @escaping @Sendable (URLRequest) -> ResponseAction) {
            lock.lock()
            handlers[testID] = handler
            recordedRequests[testID] = []
            lock.unlock()
        }

        func cleanup(testID: String) {
            lock.lock()
            handlers.removeValue(forKey: testID)
            recordedRequests.removeValue(forKey: testID)
            lock.unlock()
        }

        func requests(for testID: String) -> [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recordedRequests[testID] ?? []
        }

        func recordAndLookup(testID: String, request: URLRequest) -> (@Sendable (URLRequest) -> ResponseAction)? {
            lock.lock()
            recordedRequests[testID, default: []].append(request)
            let handler = handlers[testID]
            lock.unlock()
            return handler
        }
    }

    private static let state = State()

    static func makeSessionConfiguration(
        testID: String,
        handler: @escaping @Sendable (URLRequest) -> ResponseAction
    ) -> URLSessionConfiguration {
        state.configure(testID: testID, handler: handler)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NuxMockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Nux-Test-ID": testID]
        return config
    }

    static func cleanup(testID: String) {
        state.cleanup(testID: testID)
    }

    static func requests(for testID: String) -> [URLRequest] {
        state.requests(for: testID)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let testID = request.value(forHTTPHeaderField: "X-Nux-Test-ID") else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let handler = Self.state.recordAndLookup(testID: testID, request: request)

        guard let handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        let capturedRequest = request
        DispatchQueue.global(qos: .userInitiated).async {
            switch handler(capturedRequest) {
            case .error(let error):
                self.client?.urlProtocol(self, didFailWithError: error)

            case .redirect(let status, let location):
                guard let targetURL = URL(string: location, relativeTo: url)?.absoluteURL,
                      let response = HTTPURLResponse(
                          url: url,
                          statusCode: status,
                          httpVersion: "HTTP/1.1",
                          headerFields: ["Location": location]
                      ) else {
                    self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                var nextRequest = URLRequest(url: targetURL)
                nextRequest.httpMethod = "GET"
                nextRequest.setValue(testID, forHTTPHeaderField: "X-Nux-Test-ID")
                self.client?.urlProtocol(self, wasRedirectedTo: nextRequest, redirectResponse: response)

            case .status(let code, let headers, let body):
                guard let response = HTTPURLResponse(
                    url: url,
                    statusCode: code,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                ) else {
                    self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !body.isEmpty {
                    // Deliver in small chunks to exercise streaming byte-cap enforcement.
                    let step = max(1, min(body.count, 4096))
                    var offset = 0
                    while offset < body.count {
                        let end = min(offset + step, body.count)
                        self.client?.urlProtocol(self, didLoad: body.subdata(in: offset..<end))
                        offset = end
                    }
                }
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {}
}
