import CryptoKit
import Foundation
#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import NuxMachine
#endif

private struct StrictSignatureCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

private func strictSignatureContainer<Key: CodingKey & CaseIterable>(
    from decoder: Decoder,
    keyedBy type: Key.Type
) throws -> KeyedDecodingContainer<Key> {
    let present = try decoder.container(keyedBy: StrictSignatureCodingKey.self).allKeys.map(\.stringValue)
    let allowed = Key.allCases.map(\.stringValue)
    guard present.count == allowed.count, Set(present) == Set(allowed) else {
        throw DecodingError.dataCorrupted(
            .init(codingPath: decoder.codingPath, debugDescription: "Unexpected signature envelope keys")
        )
    }
    return try decoder.container(keyedBy: type)
}

/// Pinned Ed25519 public key used to verify detached Nux bundle signatures (`nux.signature.v1`).
public struct NuxPublicKey: Equatable, Hashable, Sendable {
    /// Optional key identifier matched against `signature.json` entries (`^[A-Za-z0-9_.-]{1,64}$`).
    public let id: String?
    /// Canonical 32-byte non-small-order Ed25519 public key point.
    public let rawBytes: Data

    /// Formatted `nuxpub1:<base64>` representation.
    public var nuxpub: String {
        NuxSignatureVerifier.formatPublicKey(rawBytes)
    }

    /// SHA-256 hex fingerprint of `rawBytes`.
    public var fingerprintSha256: String {
        NuxSignatureVerifier.sha256Hex(rawBytes)
    }

    /// Creates a pinned public key from a `nuxpub1:<base64>`, raw 32-byte standard Base64,
    /// or PKCS#8 SPKI PEM string.
    public init(id: String? = nil, nuxpub: String) throws {
        if let id, !NuxSignatureVerifier.isValidKeyId(id) {
            throw NuxError.invalidPublicKey("keyId must match ^[A-Za-z0-9_.-]{1,64}$")
        }
        guard let raw = NuxSignatureVerifier.parsePublicKey(nuxpub) else {
            throw NuxError.invalidPublicKey("malformed or weak Ed25519 public key")
        }
        self.id = id
        self.rawBytes = raw
    }

    /// Creates a pinned public key from a canonical padded Base64-encoded 32-byte Ed25519 key.
    public init(id: String? = nil, ed25519Base64: String) throws {
        if let id, !NuxSignatureVerifier.isValidKeyId(id) {
            throw NuxError.invalidPublicKey("keyId must match ^[A-Za-z0-9_.-]{1,64}$")
        }
        guard let raw = NuxSignatureVerifier.decodeBase64Strict(ed25519Base64, maxDecodedBytes: 32),
              raw.count == 32,
              NuxSignatureVerifier.isCanonicalNonSmallOrderPoint(raw) else {
            throw NuxError.invalidPublicKey("ed25519Base64 must decode to a canonical 32-byte Ed25519 point")
        }
        self.id = id
        self.rawBytes = raw
    }

    /// Creates a pinned public key from raw 32-byte Ed25519 public key bytes.
    public init(id: String? = nil, rawBytes: Data) throws {
        if let id, !NuxSignatureVerifier.isValidKeyId(id) {
            throw NuxError.invalidPublicKey("keyId must match ^[A-Za-z0-9_.-]{1,64}$")
        }
        guard NuxSignatureVerifier.isCanonicalNonSmallOrderPoint(rawBytes) else {
            throw NuxError.invalidPublicKey("rawBytes must be a canonical 32-byte non-small-order Ed25519 point")
        }
        self.id = id
        self.rawBytes = rawBytes
    }
}

/// Detached Ed25519 signature entry inside `nux.signature.v1`.
public struct NuxSignatureEntry: Codable, Equatable, Sendable {
    public let algorithm: String
    public let keyId: String
    public let signedAt: String
    public let signature: String

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case algorithm, keyId, signedAt, signature
    }

    public init(
        algorithm: String = "ed25519",
        keyId: String,
        signedAt: String,
        signature: String
    ) {
        self.algorithm = algorithm
        self.keyId = keyId
        self.signedAt = signedAt
        self.signature = signature
    }

    public init(from decoder: Decoder) throws {
        let container = try strictSignatureContainer(from: decoder, keyedBy: CodingKeys.self)
        algorithm = try container.decode(String.self, forKey: .algorithm)
        keyId = try container.decode(String.self, forKey: .keyId)
        signedAt = try container.decode(String.self, forKey: .signedAt)
        signature = try container.decode(String.self, forKey: .signature)
    }
}

/// Detached `nux.signature.v1` signature envelope over `"nux-bundle-sig-v1\0" || manifestBytes`.
public struct NuxSignatureEnvelope: Codable, Equatable, Sendable {
    public static let supportedSchema = "nux.signature.v1"

    public let schema: String
    public let manifestSha256: String
    public let signatures: [NuxSignatureEntry]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schema, manifestSha256, signatures
    }

    public init(
        schema: String = NuxSignatureEnvelope.supportedSchema,
        manifestSha256: String,
        signatures: [NuxSignatureEntry]
    ) {
        self.schema = schema
        self.manifestSha256 = manifestSha256
        self.signatures = signatures
    }

    public init(from decoder: Decoder) throws {
        let container = try strictSignatureContainer(from: decoder, keyedBy: CodingKeys.self)
        schema = try container.decode(String.self, forKey: .schema)
        manifestSha256 = try container.decode(String.self, forKey: .manifestSha256)
        signatures = try container.decode([NuxSignatureEntry].self, forKey: .signatures)
    }
}

/// Verified Ed25519 manifest signature metadata.
public struct NuxVerifiedSignature: Equatable, Sendable {
    public let keyId: String
    public let publicKey: String
    public let manifestSha256: String
    public let signedAt: String
    public let pinnedIndex: Int

    public init(
        keyId: String,
        publicKey: String,
        manifestSha256: String,
        signedAt: String,
        pinnedIndex: Int
    ) {
        self.keyId = keyId
        self.publicKey = publicKey
        self.manifestSha256 = manifestSha256
        self.signedAt = signedAt
        self.pinnedIndex = pinnedIndex
    }
}

/// Internal compatibility bridge for `Nuxie` cloud trust roots.
package struct PrimerPinnedPublicKey: Equatable, Sendable {
    package let keyId: String?
    package let publicKeyBytes: Data

    package init?(keyId: String? = nil, publicKeyString: String) {
        if let keyId, !NuxSignatureVerifier.isValidKeyId(keyId) {
            return nil
        }
        guard let raw = NuxSignatureVerifier.parsePublicKey(publicKeyString) else {
            return nil
        }
        self.keyId = keyId
        self.publicKeyBytes = raw
    }

    package init?(keyId: String? = nil, publicKeyBytes: Data) {
        if let keyId, !NuxSignatureVerifier.isValidKeyId(keyId) {
            return nil
        }
        guard NuxSignatureVerifier.isCanonicalNonSmallOrderPoint(publicKeyBytes) else {
            return nil
        }
        self.keyId = keyId
        self.publicKeyBytes = publicKeyBytes
    }

    package init(_ key: NuxPublicKey) {
        self.keyId = key.id
        self.publicKeyBytes = key.rawBytes
    }
}

/// Strict RFC 8032 Ed25519 manifest signature verifier matching `nux-bundle-verify`.
///
/// On iOS architectures where `NuxMachine` is linked, manifest and Ed25519
/// verification delegates directly to `NuxMachineSignatureVerifier`.
/// On macOS and simulator architectures without `NuxMachine`, verification uses
/// an identical pure-Swift strict RFC 8032 pre-check (`Fe25519` canonical
/// decompression + small-order rejection + `S < L`) backed by `CryptoKit`.
package enum NuxSignatureVerifier {
    package static let domainPrefix = Data("nux-bundle-sig-v1\0".utf8)
    package static let publicKeyPrefix = "nuxpub1:"
    package static let maxManifestBytes = 1024 * 1024
    package static let maxSignatureBytes = 64 * 1024
    package static let maxSignatures = 8
    package static let maxPinnedKeys = 16
    package static let maxSignedAtBytes = 64
    package static let maxPublicKeyTextBytes = 256

    // RFC 8410 Ed25519 SubjectPublicKeyInfo prefix (12 bytes before 32-byte key).
    private static let spkiPrefix = Data([
        0x30, 0x2A, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65,
        0x70, 0x03, 0x21, 0x00,
    ])

    // Ed25519 prime modulus p = 2^255 - 19 (32 bytes little-endian).
    private static let ed25519P: [UInt8] = [
        0xED, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F,
    ]

    // Ed25519 group order L = 2^252 + 27742317777372353535851937790883648493 (32 bytes LE).
    private static let ed25519L: [UInt8] = [
        0xED, 0xD3, 0xF5, 0x5C, 0x1A, 0x63, 0x12, 0x58,
        0xD6, 0x9C, 0xF7, 0xA2, 0xDE, 0xF9, 0xDE, 0x14,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10,
    ]

    // Canonical y-coordinates (sign bit cleared) of all 8 small-order torsion points.
    private static let smallOrderYCoordinates: Set<Data> = [
        Data([0x01] + Array(repeating: UInt8(0x00), count: 31)),
        Data([0xEC] + Array(repeating: UInt8(0xFF), count: 30) + [0x7F]),
        Data(repeating: 0x00, count: 32),
        Data([
            0xC7, 0x17, 0x6A, 0x70, 0x3D, 0x4D, 0xD8, 0x4F,
            0xBA, 0x3C, 0x0B, 0x76, 0x0D, 0x10, 0x67, 0x0F,
            0x2A, 0x20, 0x53, 0xFA, 0x2C, 0x39, 0xCC, 0xC6,
            0x4E, 0xC7, 0xFD, 0x77, 0x92, 0xAC, 0x03, 0x7A,
        ]),
        Data([
            0x26, 0xE8, 0x95, 0x8F, 0xC2, 0xB2, 0x27, 0xB0,
            0x45, 0xC3, 0xF4, 0x89, 0xF2, 0xEF, 0x98, 0xF0,
            0xD5, 0xDF, 0xAC, 0x05, 0xD3, 0xC6, 0x33, 0x39,
            0xB1, 0x38, 0x02, 0x88, 0x6D, 0x53, 0xFC, 0x05,
        ]),
    ]

    package static func utf8Equal(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    package static func utf8Equal(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (.none, .none):
            return true
        case (.some(let a), .some(let b)):
            return a.utf8.elementsEqual(b.utf8)
        default:
            return false
        }
    }

    package static func isValidKeyId(_ keyId: String) -> Bool {
        guard !keyId.isEmpty, keyId.utf8.count <= 64 else { return false }
        return keyId.utf8.allSatisfy { byte in
            (0x30...0x39).contains(byte)
                || (0x41...0x5A).contains(byte)
                || (0x61...0x7A).contains(byte)
                || byte == 0x5F
                || byte == 0x2D
                || byte == 0x2E
        }
    }

    package static func decodeBase64Strict(_ value: String, maxDecodedBytes: Int? = nil) -> Data? {
        let utf8Count = value.utf8.count
        guard utf8Count > 0, utf8Count % 4 == 0 else { return nil }
        if let maxDecodedBytes {
            guard maxDecodedBytes >= 0 else { return nil }
            let maxQuartets = (maxDecodedBytes / 3) + (maxDecodedBytes % 3 == 0 ? 0 : 1)
            guard (utf8Count / 4) <= maxQuartets else { return nil }
        }
        guard value.utf8.allSatisfy({ byte in
            (0x41...0x5A).contains(byte)
                || (0x61...0x7A).contains(byte)
                || (0x30...0x39).contains(byte)
                || byte == 0x2B
                || byte == 0x2F
                || byte == 0x3D
        }) else {
            return nil
        }
        guard let decoded = Data(base64Encoded: value) else { return nil }
        if let maxDecodedBytes, decoded.count > maxDecodedBytes { return nil }
        guard utf8Equal(decoded.base64EncodedString(), value) else { return nil }
        return decoded
    }

    package static func parsePublicKey(_ input: String) -> Data? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxPublicKeyTextBytes else { return nil }
        let raw: Data
        if trimmed.hasPrefix(publicKeyPrefix) {
            let body = String(trimmed.dropFirst(publicKeyPrefix.count))
            guard let decoded = decodeBase64Strict(body, maxDecodedBytes: 32) else { return nil }
            raw = decoded
        } else if trimmed.hasPrefix("-----BEGIN PUBLIC KEY-----") {
            let lines = trimmed
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard lines.count >= 3,
                  utf8Equal(lines.first, "-----BEGIN PUBLIC KEY-----"),
                  utf8Equal(lines.last, "-----END PUBLIC KEY-----") else {
                return nil
            }
            let body = lines.dropFirst().dropLast().joined()
            guard let der = decodeBase64Strict(body, maxDecodedBytes: 44),
                  der.count == 44,
                  der.prefix(12) == spkiPrefix else {
                return nil
            }
            raw = Data(der.suffix(32))
        } else {
            guard let decoded = decodeBase64Strict(trimmed, maxDecodedBytes: 44) else { return nil }
            if decoded.count == 44, decoded.prefix(12) == spkiPrefix {
                raw = Data(decoded.suffix(32))
            } else {
                raw = decoded
            }
        }
        guard isCanonicalNonSmallOrderPoint(raw) else { return nil }
        return raw
    }

    package static func formatPublicKey(_ raw: Data) -> String {
        "\(publicKeyPrefix)\(raw.base64EncodedString())"
    }

    package static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    package static func buildSigningPayload(manifestBytes: Data) -> Data {
        var payload = Data(capacity: domainPrefix.count + manifestBytes.count)
        payload.append(domainPrefix)
        payload.append(manifestBytes)
        return payload
    }

    private static func isLittleEndianLessThan(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        precondition(lhs.count == 32 && rhs.count == 32)
        for index in stride(from: 31, through: 0, by: -1) {
            if lhs[index] != rhs[index] {
                return lhs[index] < rhs[index]
            }
        }
        return false
    }

    private struct Fe25519 {
        private static let mask51: UInt64 = (1 << 51) - 1
        private static let d = Fe25519(
            0x34dca135978a3, 0x1a8283b156ebd, 0x5e7a26001c029, 0x739c663a03cbb, 0x52036cee2b6ff
        )
        private static let one = Fe25519(1, 0, 0, 0, 0)
        private static let zero = Fe25519(0, 0, 0, 0, 0)

        let l0: UInt64
        let l1: UInt64
        let l2: UInt64
        let l3: UInt64
        let l4: UInt64

        init(_ l0: UInt64, _ l1: UInt64, _ l2: UInt64, _ l3: UInt64, _ l4: UInt64) {
            self.l0 = l0
            self.l1 = l1
            self.l2 = l2
            self.l3 = l3
            self.l4 = l4
        }

        static func fromBytes(_ b: [UInt8]) -> Fe25519 {
            func load64(_ o: Int) -> UInt64 {
                var v: UInt64 = 0
                for i in 0..<8 { v |= UInt64(b[o + i]) << (8 * i) }
                return v
            }
            return Fe25519(
                load64(0) & mask51,
                (load64(6) >> 3) & mask51,
                (load64(12) >> 6) & mask51,
                (load64(19) >> 1) & mask51,
                (load64(24) >> 12) & mask51
            )
        }

        func reduce() -> Fe25519 {
            var c0 = l0, c1 = l1, c2 = l2, c3 = l3, c4 = l4
            c1 += c0 >> 51; c0 &= Self.mask51
            c2 += c1 >> 51; c1 &= Self.mask51
            c3 += c2 >> 51; c2 &= Self.mask51
            c4 += c3 >> 51; c3 &= Self.mask51
            c0 += (c4 >> 51) * 19; c4 &= Self.mask51
            c1 += c0 >> 51; c0 &= Self.mask51
            return Fe25519(c0, c1, c2, c3, c4)
        }

        func canonicalBytes() -> [UInt8] {
            var c0 = l0, c1 = l1, c2 = l2, c3 = l3, c4 = l4
            for _ in 0..<2 {
                c1 += c0 >> 51; c0 &= Self.mask51
                c2 += c1 >> 51; c1 &= Self.mask51
                c3 += c2 >> 51; c2 &= Self.mask51
                c4 += c3 >> 51; c3 &= Self.mask51
                c0 += (c4 >> 51) * 19; c4 &= Self.mask51
            }
            var q = (c0 + 19) >> 51
            q = (c1 + q) >> 51
            q = (c2 + q) >> 51
            q = (c3 + q) >> 51
            q = (c4 + q) >> 51
            c0 += 19 * q
            c1 += c0 >> 51; c0 &= Self.mask51
            c2 += c1 >> 51; c1 &= Self.mask51
            c3 += c2 >> 51; c2 &= Self.mask51
            c4 += c3 >> 51; c3 &= Self.mask51
            c4 &= Self.mask51
            var out = [UInt8](repeating: 0, count: 32)
            let w0 = c0 | (c1 << 51)
            let w1 = (c1 >> 13) | (c2 << 38)
            let w2 = (c2 >> 26) | (c3 << 25)
            let w3 = (c3 >> 39) | (c4 << 12)
            for i in 0..<8 {
                out[i] = UInt8((w0 >> (8 * i)) & 0xFF)
                out[8 + i] = UInt8((w1 >> (8 * i)) & 0xFF)
                out[16 + i] = UInt8((w2 >> (8 * i)) & 0xFF)
                out[24 + i] = UInt8((w3 >> (8 * i)) & 0xFF)
            }
            return out
        }

        static func + (a: Fe25519, b: Fe25519) -> Fe25519 {
            Fe25519(a.l0 + b.l0, a.l1 + b.l1, a.l2 + b.l2, a.l3 + b.l3, a.l4 + b.l4).reduce()
        }

        static func - (a: Fe25519, b: Fe25519) -> Fe25519 {
            let ar = a.reduce()
            let br = b.reduce()
            return Fe25519(
                ar.l0 + 0xFFFFFFFFFFFDA - br.l0,
                ar.l1 + 0xFFFFFFFFFFFFE - br.l1,
                ar.l2 + 0xFFFFFFFFFFFFE - br.l2,
                ar.l3 + 0xFFFFFFFFFFFFE - br.l3,
                ar.l4 + 0xFFFFFFFFFFFFE - br.l4
            ).reduce()
        }

        static func * (a: Fe25519, b: Fe25519) -> Fe25519 {
            let ar = a.reduce()
            let br = b.reduce()
            let a0 = ar.l0, a1 = ar.l1, a2 = ar.l2, a3 = ar.l3, a4 = ar.l4
            let b0 = br.l0, b1 = br.l1, b2 = br.l2, b3 = br.l3, b4 = br.l4
            let b1_19 = b1 * 19, b2_19 = b2 * 19, b3_19 = b3 * 19, b4_19 = b4 * 19

            func mulAdd(_ acc: inout (high: UInt64, low: UInt64), _ x: UInt64, _ y: UInt64) {
                let p = x.multipliedFullWidth(by: y)
                let (low, ov) = acc.low.addingReportingOverflow(p.low)
                acc.low = low
                acc.high &+= p.high &+ (ov ? 1 : 0)
            }
            func shr51(_ v: (high: UInt64, low: UInt64)) -> UInt64 {
                (v.low >> 51) | (v.high << 13)
            }

            var t0: (high: UInt64, low: UInt64) = (0, 0)
            mulAdd(&t0, a0, b0); mulAdd(&t0, a1, b4_19); mulAdd(&t0, a2, b3_19); mulAdd(&t0, a3, b2_19); mulAdd(&t0, a4, b1_19)
            var t1: (high: UInt64, low: UInt64) = (0, 0)
            mulAdd(&t1, a0, b1); mulAdd(&t1, a1, b0); mulAdd(&t1, a2, b4_19); mulAdd(&t1, a3, b3_19); mulAdd(&t1, a4, b2_19)
            var t2: (high: UInt64, low: UInt64) = (0, 0)
            mulAdd(&t2, a0, b2); mulAdd(&t2, a1, b1); mulAdd(&t2, a2, b0); mulAdd(&t2, a3, b4_19); mulAdd(&t2, a4, b3_19)
            var t3: (high: UInt64, low: UInt64) = (0, 0)
            mulAdd(&t3, a0, b3); mulAdd(&t3, a1, b2); mulAdd(&t3, a2, b1); mulAdd(&t3, a3, b0); mulAdd(&t3, a4, b4_19)
            var t4: (high: UInt64, low: UInt64) = (0, 0)
            mulAdd(&t4, a0, b4); mulAdd(&t4, a1, b3); mulAdd(&t4, a2, b2); mulAdd(&t4, a3, b1); mulAdd(&t4, a4, b0)

            var r0 = t0.low & mask51
            var c = shr51(t0)
            let (l1a, ov1) = t1.low.addingReportingOverflow(c); t1.low = l1a; if ov1 { t1.high &+= 1 }
            var r1 = t1.low & mask51; c = shr51(t1)
            let (l2a, ov2) = t2.low.addingReportingOverflow(c); t2.low = l2a; if ov2 { t2.high &+= 1 }
            let r2 = t2.low & mask51; c = shr51(t2)
            let (l3a, ov3) = t3.low.addingReportingOverflow(c); t3.low = l3a; if ov3 { t3.high &+= 1 }
            let r3 = t3.low & mask51; c = shr51(t3)
            let (l4a, ov4) = t4.low.addingReportingOverflow(c); t4.low = l4a; if ov4 { t4.high &+= 1 }
            let r4 = t4.low & mask51; c = shr51(t4)
            r0 += c * 19
            r1 += r0 >> 51; r0 &= mask51
            return Fe25519(r0, r1, r2, r3, r4)
        }

        func sq(_ n: Int = 1) -> Fe25519 {
            var r = self
            for _ in 0..<n { r = r * r }
            return r
        }

        func pow2523() -> Fe25519 {
            let t0 = sq()
            let t1 = t0.sq(2)
            let t2 = self * t1
            let t3 = t0 * t2
            let t4 = t3.sq()
            let t5 = t2 * t4
            let t6 = t5.sq(5)
            let t7 = t6 * t5
            let t8 = t7.sq(10)
            let t9 = t8 * t7
            let t10 = t9.sq(20)
            let t11 = t10 * t9
            let t12 = t11.sq(10)
            let t13 = t12 * t7
            let t14 = t13.sq(50)
            let t15 = t14 * t13
            let t16 = t15.sq(100)
            let t17 = t16 * t15
            let t18 = t17.sq(50)
            let t19 = t18 * t13
            let t20 = t19.sq(2)
            return t20 * self
        }

        static func decompressesOnCurve(_ bytes: [UInt8]) -> Bool {
            let sign = (bytes[31] >> 7) & 1
            let y = Fe25519.fromBytes(bytes)
            let y2 = y.sq()
            let u = y2 - .one
            let v = (.d * y2) + .one
            let v3 = v.sq() * v
            let v7 = v3.sq() * v
            let x = (u * v3) * (u * v7).pow2523()
            let vx2 = (v * x.sq()).canonicalBytes()
            let uBytes = u.canonicalBytes()
            let negUBytes = (Fe25519.zero - u).canonicalBytes()
            if vx2 != uBytes && vx2 != negUBytes { return false }
            if x.canonicalBytes().allSatisfy({ $0 == 0 }) && sign == 1 { return false }
            return true
        }
    }

    package static func isCanonicalNonSmallOrderPoint(_ bytes: Data) -> Bool {
        guard bytes.count == 32 else { return false }
        let raw = [UInt8](bytes)
        var masked = raw
        masked[31] &= 0x7F
        guard isLittleEndianLessThan(masked, ed25519P) else { return false }
        if smallOrderYCoordinates.contains(Data(masked)) {
            return false
        }
        return Fe25519.decompressesOnCurve(raw)
    }

    package static func verifyEd25519Strict(
        publicKey: Data,
        message: Data,
        signature: Data
    ) -> Bool {
        #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        do {
            try NuxMachineSignatureVerifier.verifyEd25519Strict(
                message: message,
                signature: signature,
                publicKey: publicKey
            )
            return true
        } catch {
            return false
        }
        #else
        guard signature.count == 64 else { return false }
        guard isCanonicalNonSmallOrderPoint(publicKey) else { return false }

        let rBytes = Data(signature.prefix(32))
        guard isCanonicalNonSmallOrderPoint(rBytes) else { return false }

        let sBytes = [UInt8](signature.suffix(32))
        guard isLittleEndianLessThan(sBytes, ed25519L) else { return false }

        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else {
            return false
        }
        return key.isValidSignature(signature, for: message)
        #endif
    }

    /// Verifies a raw `signature.json` payload against raw `manifestBytes` BEFORE parsing
    /// `manifestBytes`. Enforces all size caps, duplicate-key rejection, `1...16` key cap,
    /// structural envelope validation, and strict RFC 8032 Ed25519 verification.
    package static func verifyManifestSignature(
        manifestBytes: Data,
        signatureJSON: Data,
        pinnedKeys: [NuxPublicKey]
    ) throws -> NuxVerifiedSignature {
        guard !manifestBytes.isEmpty else {
            throw NuxError.invalidManifest("manifest.json is empty")
        }
        if manifestBytes.count > maxManifestBytes {
            throw NuxError.limitExceeded(
                what: "manifest.json",
                limit: UInt64(maxManifestBytes),
                actual: UInt64(manifestBytes.count)
            )
        }
        guard !signatureJSON.isEmpty else {
            throw NuxError.invalidSignature("signature.json is empty")
        }
        if signatureJSON.count > maxSignatureBytes {
            throw NuxError.limitExceeded(
                what: "signature.json",
                limit: UInt64(maxSignatureBytes),
                actual: UInt64(signatureJSON.count)
            )
        }
        guard !pinnedKeys.isEmpty, pinnedKeys.count <= maxPinnedKeys else {
            throw NuxError.invalidTrustPolicy(
                "signed trust policy requires 1...\(maxPinnedKeys) pinned public keys"
            )
        }
        // Reject UTF-8 BOM on signature.json for parity with nux-bundle-verify.
        if signatureJSON.count >= 3,
           signatureJSON[signatureJSON.startIndex] == 0xEF,
           signatureJSON[signatureJSON.index(signatureJSON.startIndex, offsetBy: 1)] == 0xBB,
           signatureJSON[signatureJSON.index(signatureJSON.startIndex, offsetBy: 2)] == 0xBF {
            throw NuxError.invalidSignature("signature.json must not contain a UTF-8 BOM")
        }

        #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        let machinePins = pinnedKeys.map { NuxMachinePinnedKey(keyId: $0.id, publicKey: $0.rawBytes) }
        let matchedIndex: Int
        do {
            matchedIndex = try NuxMachineSignatureVerifier.verifyManifestSignature(
                manifestBytes: manifestBytes,
                signatureJSON: signatureJSON,
                pinnedKeys: machinePins
            )
        } catch let error as NuxMachineError where error == .keyInvalid {
            throw NuxError.invalidPublicKey("pinned key rejected by native verifier")
        } catch {
            throw NuxError.invalidSignature("Ed25519 signature verification failed")
        }
        guard matchedIndex >= 0, matchedIndex < pinnedKeys.count else {
            throw NuxError.invalidSignature("verifier returned out-of-range key index")
        }
        let matchedPin = pinnedKeys[matchedIndex]
        guard let validatedSigJSON = StrictJSONDuplicateKeyChecker.validatedUTF8JSON(in: signatureJSON),
              let envelope = try? JSONDecoder().decode(NuxSignatureEnvelope.self, from: validatedSigJSON) else {
            throw NuxError.invalidSignature("signature.json failed envelope decode")
        }
        let payload = buildSigningPayload(manifestBytes: manifestBytes)
        for entry in envelope.signatures {
            if let pinnedId = matchedPin.id, !utf8Equal(pinnedId, entry.keyId) {
                continue
            }
            if let sigBytes = decodeBase64Strict(entry.signature, maxDecodedBytes: 64),
               verifyEd25519Strict(publicKey: matchedPin.rawBytes, message: payload, signature: sigBytes) {
                return NuxVerifiedSignature(
                    keyId: entry.keyId,
                    publicKey: matchedPin.nuxpub,
                    manifestSha256: envelope.manifestSha256,
                    signedAt: entry.signedAt,
                    pinnedIndex: matchedIndex
                )
            }
        }
        throw NuxError.invalidSignature("could not identify matching verified signature entry")
        #else
        guard let validatedSigJSON = StrictJSONDuplicateKeyChecker.validatedUTF8JSON(in: signatureJSON),
              let envelope = try? JSONDecoder().decode(NuxSignatureEnvelope.self, from: validatedSigJSON) else {
            throw NuxError.invalidSignature("signature.json is malformed or contains duplicate keys")
        }
        let pins = pinnedKeys.map(PrimerPinnedPublicKey.init)
        guard let verified = verifyManifestSignature(
            manifestBytes: manifestBytes,
            envelope: envelope,
            pinnedKeys: pins
        ) else {
            throw NuxError.invalidSignature("Ed25519 signature verification failed")
        }
        return verified
        #endif
    }

    /// Verifies a pre-decoded `NuxSignatureEnvelope` over raw `manifestBytes` against `pinnedKeys`.
    package static func verifyManifestSignature(
        manifestBytes: Data,
        envelope: NuxSignatureEnvelope,
        pinnedKeys: [PrimerPinnedPublicKey]
    ) -> NuxVerifiedSignature? {
        guard !manifestBytes.isEmpty,
              manifestBytes.count <= maxManifestBytes,
              !pinnedKeys.isEmpty,
              pinnedKeys.count <= maxPinnedKeys,
              utf8Equal(envelope.schema, NuxSignatureEnvelope.supportedSchema),
              !envelope.signatures.isEmpty,
              envelope.signatures.count <= maxSignatures else {
            return nil
        }
        let actualSha256 = sha256Hex(manifestBytes)
        guard utf8Equal(envelope.manifestSha256, actualSha256) else {
            return nil
        }

        var parsedEntries: [(NuxSignatureEntry, Data)] = []
        parsedEntries.reserveCapacity(envelope.signatures.count)
        for entry in envelope.signatures {
            guard utf8Equal(entry.algorithm, "ed25519"),
                  isValidKeyId(entry.keyId),
                  entry.signedAt.utf8.count <= maxSignedAtBytes,
                  !entry.signedAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let sigBytes = decodeBase64Strict(entry.signature, maxDecodedBytes: 64),
                  sigBytes.count == 64,
                  isCanonicalNonSmallOrderPoint(Data(sigBytes.prefix(32))),
                  isLittleEndianLessThan([UInt8](sigBytes.suffix(32)), ed25519L) else {
                return nil
            }
            parsedEntries.append((entry, sigBytes))
        }

        let payload = buildSigningPayload(manifestBytes: manifestBytes)
        for (entry, sigBytes) in parsedEntries {
            for (index, pin) in pinnedKeys.enumerated() {
                if let pinnedKeyId = pin.keyId, !utf8Equal(pinnedKeyId, entry.keyId) {
                    continue
                }
                if verifyEd25519Strict(
                    publicKey: pin.publicKeyBytes,
                    message: payload,
                    signature: sigBytes
                ) {
                    return NuxVerifiedSignature(
                        keyId: entry.keyId,
                        publicKey: formatPublicKey(pin.publicKeyBytes),
                        manifestSha256: actualSha256,
                        signedAt: entry.signedAt,
                        pinnedIndex: index
                    )
                }
            }
        }
        return nil
    }
}
