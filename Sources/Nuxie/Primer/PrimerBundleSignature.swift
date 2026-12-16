import CryptoKit
import Foundation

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

/// Detached Ed25519 signature entry inside `nux.signature.v1`.
package struct PrimerSignatureEntry: Codable, Equatable, Sendable {
    package let algorithm: String
    package let keyId: String
    package let signedAt: String
    package let signature: String

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case algorithm, keyId, signedAt, signature
    }

    package init(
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

    package init(from decoder: Decoder) throws {
        let container = try strictSignatureContainer(from: decoder, keyedBy: CodingKeys.self)
        algorithm = try container.decode(String.self, forKey: .algorithm)
        keyId = try container.decode(String.self, forKey: .keyId)
        signedAt = try container.decode(String.self, forKey: .signedAt)
        signature = try container.decode(String.self, forKey: .signature)
    }
}

/// Detached `nux.signature.v1` signature envelope over `"nux-bundle-sig-v1\0" || manifestBytes`.
package struct PrimerSignatureEnvelope: Codable, Equatable, Sendable {
    package static let supportedSchema = "nux.signature.v1"

    package let schema: String
    package let manifestSha256: String
    package let signatures: [PrimerSignatureEntry]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schema, manifestSha256, signatures
    }

    package init(
        schema: String = PrimerSignatureEnvelope.supportedSchema,
        manifestSha256: String,
        signatures: [PrimerSignatureEntry]
    ) {
        self.schema = schema
        self.manifestSha256 = manifestSha256
        self.signatures = signatures
    }

    package init(from decoder: Decoder) throws {
        let container = try strictSignatureContainer(from: decoder, keyedBy: CodingKeys.self)
        schema = try container.decode(String.self, forKey: .schema)
        manifestSha256 = try container.decode(String.self, forKey: .manifestSha256)
        signatures = try container.decode([PrimerSignatureEntry].self, forKey: .signatures)
    }
}

/// Pinned Ed25519 public key used to verify Nux bundle manifests.
package struct PrimerPinnedPublicKey: Equatable, Sendable {
    package let keyId: String?
    package let publicKeyBytes: Data

    package init?(keyId: String? = nil, publicKeyString: String) {
        if let keyId, !PrimerBundleSignatureVerifier.isValidKeyId(keyId) {
            return nil
        }
        guard let raw = PrimerBundleSignatureVerifier.parsePublicKey(publicKeyString) else {
            return nil
        }
        self.keyId = keyId
        self.publicKeyBytes = raw
    }

    package init?(keyId: String? = nil, publicKeyBytes: Data) {
        if let keyId, !PrimerBundleSignatureVerifier.isValidKeyId(keyId) {
            return nil
        }
        guard PrimerBundleSignatureVerifier.isCanonicalNonSmallOrderPoint(publicKeyBytes) else {
            return nil
        }
        self.keyId = keyId
        self.publicKeyBytes = publicKeyBytes
    }
}

/// Verified Ed25519 manifest signature metadata.
package struct PrimerVerifiedSignature: Equatable, Sendable {
    package let keyId: String
    package let publicKey: String
    package let manifestSha256: String
    package let signedAt: String
    package let pinnedIndex: Int
}

/// Environment-scoped Nuxie Cloud Ed25519 trust roots.
///
/// Release builds compile out development and staging keys so shipping apps
/// embed only production Nuxie public keys.
package enum PrimerTrustRoots {
    #if DEBUG
    package static let testOnlyDevKeyId = "TEST_ONLY_DEV_KEYPAIR"
    package static let testOnlyDevPublicKeyBase64 =
        "IVL40Zt5HSRFMkLhXy6rbLfP+ntqXtMAl5YOBpiB2xI="

    package static let stagingKeyId = "nuxie-staging-2026-10-31"
    package static let stagingPublicKeyBase64 =
        "vI27ZxKfAvvqhjRgU5U51sMVlXcIOBURtZTFRFPsFTU="
    #endif

    package static let productionKeyId = "nuxie-experience-2026-07"
    package static let productionPublicKeyBase64 =
        "tcoCFOAFJLj7A5LJ+T/jWfnvpgvmP7vhDoaHZitBpiY="

    package static func keys(for environment: Environment) -> [PrimerPinnedPublicKey] {
        switch environment {
        case .production:
            return [
                mustPin(keyId: productionKeyId, base64: productionPublicKeyBase64),
            ]
        case .staging:
            #if DEBUG
            return [
                mustPin(keyId: stagingKeyId, base64: stagingPublicKeyBase64),
            ]
            #else
            return []
            #endif
        case .development:
            #if DEBUG
            // Development defaults to SyncEndpoints.staging and also supports
            // local dev (`pnpm run dev`) signed with TEST_ONLY_DEV_KEYPAIR.
            return [
                mustPin(keyId: stagingKeyId, base64: stagingPublicKeyBase64),
                mustPin(keyId: testOnlyDevKeyId, base64: testOnlyDevPublicKeyBase64),
            ]
            #else
            return []
            #endif
        }
    }

    private static func mustPin(keyId: String, base64: String) -> PrimerPinnedPublicKey {
        guard let pin = PrimerPinnedPublicKey(keyId: keyId, publicKeyString: base64) else {
            preconditionFailure("Malformed built-in Nuxie trust root for \(keyId)")
        }
        return pin
    }
}

/// Strict RFC 8032 Ed25519 manifest signature verifier matching the
/// `nux-bundle-sig-v1` detached bundle signing specification.
package enum PrimerBundleSignatureVerifier {
    package static let domainPrefix = Data("nux-bundle-sig-v1\0".utf8)
    package static let publicKeyPrefix = "nuxpub1:"
    package static let maxManifestBytes = 1024 * 1024
    package static let maxSignatures = 8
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
        // Order 1: (0, 1)
        Data([0x01] + Array(repeating: UInt8(0x00), count: 31)),
        // Order 2: (0, -1) = p - 1
        Data([0xEC] + Array(repeating: UInt8(0xFF), count: 30) + [0x7F]),
        // Order 4: (+/-sqrt(-1), 0)
        Data(repeating: 0x00, count: 32),
        // Order 8: y and p - y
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

    /// Strict RFC 4648 §4 canonical padded Base64 decoder rejecting any
    /// whitespace, non-ASCII characters, non-canonical padding bits, or inputs
    /// exceeding `maxDecodedBytes` before allocation/decoding.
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

    /// Compares two 32-byte little-endian unsigned integers: returns `true` iff `lhs < rhs`.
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

        /// RFC 8032 §5.1.3 Edwards25519 decompression check: verifies that
        /// `x^2 = (y^2 - 1) / (d*y^2 + 1) mod p` has a square root and rejects
        /// non-canonical `(x == 0, signBit == 1)`.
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

    /// Strict RFC 8032 Ed25519 verification rejecting small-order `A`/`R`,
    /// non-canonical `y >= p`, and malleable `S >= L` scalars before calling CryptoKit.
    package static func verifyEd25519Strict(
        publicKey: Data,
        message: Data,
        signature: Data
    ) -> Bool {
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
    }

    /// Verifies a detached `nux.signature.v1` envelope over raw `manifestBytes`
    /// against `pinnedKeys` BEFORE parsing the manifest JSON.
    package static func verifyManifestSignature(
        manifestBytes: Data,
        envelope: PrimerSignatureEnvelope,
        pinnedKeys: [PrimerPinnedPublicKey]
    ) -> PrimerVerifiedSignature? {
        guard !manifestBytes.isEmpty,
              manifestBytes.count <= maxManifestBytes,
              !pinnedKeys.isEmpty,
              utf8Equal(envelope.schema, PrimerSignatureEnvelope.supportedSchema),
              !envelope.signatures.isEmpty,
              envelope.signatures.count <= maxSignatures else {
            return nil
        }
        let actualSha256 = sha256Hex(manifestBytes)
        guard utf8Equal(envelope.manifestSha256, actualSha256) else {
            return nil
        }

        // Pass 1: validate every signature entry structurally before attempting
        // cryptographic matching so a malformed rotation entry rejects the
        // entire envelope regardless of entry order.
        var parsedEntries: [(PrimerSignatureEntry, Data)] = []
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
        // Pass 2: cryptographic verification across well-formed entries.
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
                    return PrimerVerifiedSignature(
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

/// Result of scanning a `/v1/sync` or `/v1/published` response for duplicate JSON
/// keys and catalog nesting depth violations.
package enum CatalogDuplicateKeyScan: Equatable, Sendable {
    /// No duplicate keys or depth violations appeared in the outer response/catalog
    /// envelope. Any malformed `experiences[i]` row (duplicate key or over-depth)
    /// has been replaced with `null` in `sanitizedData` BEFORE JSON decoding so
    /// Foundation's decoder never rejects valid siblings or `/v1/sync` facts/ACKs.
    case valid(sanitizedData: Data)
    /// A duplicate key (or syntax / envelope-depth violation) appeared outside `experiences[]`.
    case envelopeDuplicate
}

/// Strict RFC 8259 duplicate-key and catalog-depth scanner for raw JSON bytes.
///
/// Foundation's `JSONDecoder` silently keeps the last value when a JSON object
/// repeats a member name (including Unicode-escaped equivalents such as `"a"`
/// vs `"\u0061"`). Keys are compared by raw decoded UTF-8 bytes (never Unicode
/// canonical equivalence) using uniquely owned frame storage so scanning runs
/// in linear `O(n)` time.
package enum StrictJSONDuplicateKeyChecker {
    private static let catalogDepthLimit = 64
    private static let envelopeDepthLimit = 512
    private static let publishedKeyBytes = Data("published".utf8)
    private static let experiencesKeyBytes = Data("experiences".utf8)
    private static let nullBytes: [UInt8] = [0x6E, 0x75, 0x6C, 0x6C] // "null"

    private enum ObjectState: UInt8 {
        case afterOpen
        case afterKey
        case afterColon
        case afterValue
        case afterComma
    }

    private enum ArrayState: UInt8 {
        case afterOpen
        case afterValue
        case afterComma
    }

    private enum OverflowState: UInt8 {
        case objAfterOpen
        case objAfterKey
        case objAfterColon
        case objAfterValue
        case objAfterComma
        case arrAfterOpen
        case arrAfterValue
        case arrAfterComma
    }

    private final class ObjectFrame {
        var keys: Set<Data> = []
        var state: ObjectState = .afterOpen
        var activeKey: Data?
    }

    private final class ArrayFrame {
        let isExperiencesArray: Bool
        var state: ArrayState = .afterOpen
        init(isExperiencesArray: Bool) {
            self.isExperiencesArray = isExperiencesArray
        }
    }

    private enum Frame {
        case object(ObjectFrame)
        case array(ArrayFrame)
    }

    /// Validates that `data` is strict NUL-free UTF-8 JSON with no duplicate
    /// object keys and returns BOM-free UTF-8 bytes for `JSONDecoder`.
    package static func validatedUTF8JSON(in data: Data) -> Data? {
        switch scan(in: data, isolateExperiencesMode: .none) {
        case .valid(let sanitized):
            return sanitized
        case .envelopeDuplicate:
            return nil
        }
    }

    package static func hasDuplicateKeys(in data: Data) -> Bool {
        validatedUTF8JSON(in: data) == nil
    }

    /// Scans a `/v1/sync` (`insidePublishedObject: true`) or `/v1/published`
    /// (`insidePublishedObject: false`) payload.
    ///
    /// - Enforces strict RFC 8259 JSON syntax across the entire input (including
    ///   inside discarded `experiences[i]` rows and over-depth subtrees).
    /// - Enforces duplicate-key rejection across the entire response envelope.
    /// - Enforces the 64-level catalog nesting limit strictly within `published`
    ///   (leaving non-catalog `/v1/sync` data such as `facts` at Foundation's
    ///   512-level depth ceiling).
    /// - Isolates duplicate keys, lone-surrogate strings, and over-depth subtrees
    ///   inside `experiences[i]` by replacing those valid-JSON element spans with
    ///   `null` in `sanitizedData` before `JSONDecoder` runs, so a single bad row
    ///   never drops valid siblings or blocks `/v1/sync` facts and outbox ACKs.
    package static func scanCatalog(
        in data: Data,
        insidePublishedObject: Bool
    ) -> CatalogDuplicateKeyScan {
        scan(
            in: data,
            isolateExperiencesMode: insidePublishedObject ? .syncPublished : .rootPublished
        )
    }

    private enum IsolateExperiencesMode {
        case none
        case rootPublished
        case syncPublished
    }

    private struct ScannedString {
        let start: Int
        let end: Int
        let hasEscape: Bool
        let hasLoneSurrogate: Bool
    }

    private static func hexDigitValue(_ byte: UInt8) -> UInt16? {
        switch byte {
        case 0x30...0x39: return UInt16(byte - 0x30)
        case 0x41...0x46: return UInt16(byte - 0x41 + 10)
        case 0x61...0x66: return UInt16(byte - 0x61 + 10)
        default: return nil
        }
    }

    private static func parseHex4(_ bytes: [UInt8], at offset: Int) -> UInt16? {
        guard offset + 4 <= bytes.count,
              let h0 = hexDigitValue(bytes[offset]),
              let h1 = hexDigitValue(bytes[offset + 1]),
              let h2 = hexDigitValue(bytes[offset + 2]),
              let h3 = hexDigitValue(bytes[offset + 3]) else {
            return nil
        }
        return (h0 << 12) | (h1 << 8) | (h2 << 4) | h3
    }

    /// Scans a strict RFC 8259 JSON string starting at `bytes[index] == '"'`.
    private static func scanJSONString(
        _ bytes: [UInt8],
        index: inout Int
    ) -> ScannedString? {
        let start = index
        guard start < bytes.count, bytes[start] == 0x22 else { return nil }
        index += 1
        var hasEscape = false
        var hasLoneSurrogate = false
        while index < bytes.count {
            let c = bytes[index]
            if c < 0x20 { return nil }
            if c == 0x22 {
                index += 1
                return ScannedString(
                    start: start,
                    end: index,
                    hasEscape: hasEscape,
                    hasLoneSurrogate: hasLoneSurrogate
                )
            }
            if c == 0x5C { // '\\'
                hasEscape = true
                index += 1
                guard index < bytes.count else { return nil }
                let esc = bytes[index]
                index += 1
                switch esc {
                case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                    continue
                case 0x75: // 'u'
                    guard let codeUnit = parseHex4(bytes, at: index) else { return nil }
                    index += 4
                    if (0xD800...0xDBFF).contains(codeUnit) {
                        if index + 6 <= bytes.count,
                           bytes[index] == 0x5C,
                           bytes[index + 1] == 0x75,
                           let low = parseHex4(bytes, at: index + 2),
                           (0xDC00...0xDFFF).contains(low) {
                            index += 6
                        } else {
                            hasLoneSurrogate = true
                        }
                    } else if (0xDC00...0xDFFF).contains(codeUnit) {
                        hasLoneSurrogate = true
                    }
                default:
                    return nil
                }
                continue
            }
            index += 1
        }
        return nil
    }

    private static func isJSONDelimiter(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
            || byte == 0x2C || byte == 0x7D || byte == 0x5D
    }

    /// Scans a strict RFC 8259 literal (`true`, `false`, `null`) or number.
    private static func scanJSONPrimitive(
        _ bytes: [UInt8],
        index: inout Int
    ) -> Bool {
        guard index < bytes.count else { return false }
        let b = bytes[index]
        if b == 0x74 { // "true"
            guard index + 4 <= bytes.count,
                  bytes[index + 1] == 0x72,
                  bytes[index + 2] == 0x75,
                  bytes[index + 3] == 0x65 else { return false }
            index += 4
            return index == bytes.count || isJSONDelimiter(bytes[index])
        }
        if b == 0x66 { // "false"
            guard index + 5 <= bytes.count,
                  bytes[index + 1] == 0x61,
                  bytes[index + 2] == 0x6C,
                  bytes[index + 3] == 0x73,
                  bytes[index + 4] == 0x65 else { return false }
            index += 5
            return index == bytes.count || isJSONDelimiter(bytes[index])
        }
        if b == 0x6E { // "null"
            guard index + 4 <= bytes.count,
                  bytes[index + 1] == 0x75,
                  bytes[index + 2] == 0x6C,
                  bytes[index + 3] == 0x6C else { return false }
            index += 4
            return index == bytes.count || isJSONDelimiter(bytes[index])
        }
        // RFC 8259 number: -?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?
        var cursor = index
        if bytes[cursor] == 0x2D { // '-'
            cursor += 1
            guard cursor < bytes.count else { return false }
        }
        let firstDigit = bytes[cursor]
        if firstDigit == 0x30 { // '0'
            cursor += 1
            if cursor < bytes.count, (0x30...0x39).contains(bytes[cursor]) {
                return false // leading zero not allowed
            }
        } else if (0x31...0x39).contains(firstDigit) {
            cursor += 1
            while cursor < bytes.count, (0x30...0x39).contains(bytes[cursor]) {
                cursor += 1
            }
        } else {
            return false
        }
        if cursor < bytes.count, bytes[cursor] == 0x2E { // '.'
            cursor += 1
            let fracStart = cursor
            while cursor < bytes.count, (0x30...0x39).contains(bytes[cursor]) {
                cursor += 1
            }
            guard cursor > fracStart else { return false }
        }
        if cursor < bytes.count, (bytes[cursor] == 0x65 || bytes[cursor] == 0x45) { // 'e' / 'E'
            cursor += 1
            if cursor < bytes.count, (bytes[cursor] == 0x2B || bytes[cursor] == 0x2D) {
                cursor += 1
            }
            let expStart = cursor
            while cursor < bytes.count, (0x30...0x39).contains(bytes[cursor]) {
                cursor += 1
            }
            guard cursor > expStart else { return false }
        }
        index = cursor
        return index == bytes.count || isJSONDelimiter(bytes[index])
    }

    private static func scan(
        in data: Data,
        isolateExperiencesMode: IsolateExperiencesMode
    ) -> CatalogDuplicateKeyScan {
        let bytes = [UInt8](data)
        // Enforce a single strict NUL-free UTF-8 encoding across duplicate-key
        // scanning and Foundation's `JSONDecoder` (which otherwise auto-detects
        // UTF-16/UTF-32 BOMs or embedded NUL bytes).
        guard !bytes.contains(0), String(data: data, encoding: .utf8) != nil else {
            return .envelopeDuplicate
        }
        var index = 0
        var bomOffset = 0
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            index = 3
            bomOffset = 3
        }
        var stack: [Frame] = []
        var overflowStack: [OverflowState] = []
        var rootCompleted = false
        var publishedObjectDepth: Int?
        var experiencesArrayDepth: Int?
        var elementStart: Int?
        var elementEnd = 0
        var elementRejected = false
        var rejectedSpans: [(Int, Int)] = []

        func expectsValue() -> Bool {
            if let top = overflowStack.last {
                return top == .objAfterColon || top == .arrAfterOpen || top == .arrAfterComma
            }
            guard let top = stack.last else {
                return !rootCompleted
            }
            switch top {
            case .object(let obj):
                return obj.state == .afterColon
            case .array(let arr):
                return arr.state == .afterOpen || arr.state == .afterComma
            }
        }

        func markExperiencesElementStartIfAtBoundary(_ offset: Int) {
            if overflowStack.isEmpty,
               let expDepth = experiencesArrayDepth,
               stack.count - 1 == expDepth,
               elementStart == nil {
                elementStart = offset
            }
        }

        func completeValue(at endIndex: Int) -> Bool {
            if !overflowStack.isEmpty {
                let lastIdx = overflowStack.count - 1
                switch overflowStack[lastIdx] {
                case .objAfterColon:
                    overflowStack[lastIdx] = .objAfterValue
                    return true
                case .arrAfterOpen, .arrAfterComma:
                    overflowStack[lastIdx] = .arrAfterValue
                    return true
                default:
                    return false
                }
            }
            guard let top = stack.last else {
                guard !rootCompleted else { return false }
                rootCompleted = true
                return true
            }
            switch top {
            case .object(let obj):
                guard obj.state == .afterColon else { return false }
                obj.state = .afterValue
                return true
            case .array(let arr):
                guard arr.state == .afterOpen || arr.state == .afterComma else { return false }
                arr.state = .afterValue
                if arr.isExperiencesArray {
                    elementEnd = endIndex
                }
                return true
            }
        }

        while index < bytes.count {
            let b = bytes[index]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                index += 1
                continue
            }

            if b == 0x7B { // '{'
                guard expectsValue() else { return .envelopeDuplicate }
                markExperiencesElementStartIfAtBoundary(index)
                if !overflowStack.isEmpty {
                    overflowStack.append(.objAfterOpen)
                    index += 1
                    continue
                }
                let enteringPublishedObject: Bool
                switch isolateExperiencesMode {
                case .none:
                    enteringPublishedObject = false
                case .rootPublished:
                    enteringPublishedObject = stack.isEmpty
                case .syncPublished:
                    if stack.count == 1,
                       case .object(let root) = stack[0],
                       root.activeKey == publishedKeyBytes {
                        enteringPublishedObject = true
                    } else {
                        enteringPublishedObject = false
                    }
                }
                if experiencesArrayDepth != nil, let pubDepth = publishedObjectDepth {
                    if (stack.count - pubDepth) >= catalogDepthLimit {
                        elementRejected = true
                        overflowStack.append(.objAfterOpen)
                        index += 1
                        continue
                    }
                } else if let pubDepth = publishedObjectDepth {
                    guard (stack.count - pubDepth) < catalogDepthLimit else {
                        return .envelopeDuplicate
                    }
                } else if isolateExperiencesMode == .none {
                    guard stack.count < catalogDepthLimit else {
                        return .envelopeDuplicate
                    }
                } else {
                    guard stack.count < envelopeDepthLimit else {
                        return .envelopeDuplicate
                    }
                }
                if enteringPublishedObject {
                    publishedObjectDepth = stack.count
                }
                stack.append(.object(ObjectFrame()))
                index += 1
                continue
            }

            if b == 0x7D { // '}'
                if let top = overflowStack.last {
                    guard top == .objAfterOpen || top == .objAfterValue else {
                        return .envelopeDuplicate
                    }
                    overflowStack.removeLast()
                    index += 1
                    guard completeValue(at: index) else { return .envelopeDuplicate }
                    continue
                }
                guard case .object(let obj) = stack.last,
                      obj.state == .afterOpen || obj.state == .afterValue else {
                    return .envelopeDuplicate
                }
                if publishedObjectDepth == stack.count - 1 {
                    publishedObjectDepth = nil
                }
                stack.removeLast()
                index += 1
                guard completeValue(at: index) else { return .envelopeDuplicate }
                continue
            }

            if b == 0x5B { // '['
                guard expectsValue() else { return .envelopeDuplicate }
                markExperiencesElementStartIfAtBoundary(index)
                if !overflowStack.isEmpty {
                    overflowStack.append(.arrAfterOpen)
                    index += 1
                    continue
                }
                if let pubDepth = publishedObjectDepth, experiencesArrayDepth != nil {
                    if (stack.count - pubDepth) >= catalogDepthLimit {
                        elementRejected = true
                        overflowStack.append(.arrAfterOpen)
                        index += 1
                        continue
                    }
                } else if let pubDepth = publishedObjectDepth {
                    guard (stack.count - pubDepth) < catalogDepthLimit else {
                        return .envelopeDuplicate
                    }
                } else if isolateExperiencesMode == .none {
                    guard stack.count < catalogDepthLimit else {
                        return .envelopeDuplicate
                    }
                } else {
                    guard stack.count < envelopeDepthLimit else {
                        return .envelopeDuplicate
                    }
                }
                let isExperiences: Bool
                switch isolateExperiencesMode {
                case .none:
                    isExperiences = false
                case .rootPublished:
                    if stack.count == 1,
                       case .object(let root) = stack[0],
                       root.activeKey == experiencesKeyBytes {
                        isExperiences = true
                    } else {
                        isExperiences = false
                    }
                case .syncPublished:
                    if stack.count == 2,
                       case .object(let root) = stack[0],
                       root.activeKey == publishedKeyBytes,
                       case .object(let pub) = stack[1],
                       pub.activeKey == experiencesKeyBytes {
                        isExperiences = true
                    } else {
                        isExperiences = false
                    }
                }
                if isExperiences {
                    experiencesArrayDepth = stack.count
                    elementStart = nil
                    elementEnd = 0
                    elementRejected = false
                }
                stack.append(.array(ArrayFrame(isExperiencesArray: isExperiences)))
                index += 1
                continue
            }

            if b == 0x5D { // ']'
                if let top = overflowStack.last {
                    guard top == .arrAfterOpen || top == .arrAfterValue else {
                        return .envelopeDuplicate
                    }
                    overflowStack.removeLast()
                    index += 1
                    guard completeValue(at: index) else { return .envelopeDuplicate }
                    continue
                }
                guard case .array(let arr) = stack.last,
                      arr.state == .afterOpen || arr.state == .afterValue else {
                    return .envelopeDuplicate
                }
                if arr.isExperiencesArray {
                    if elementRejected, let start = elementStart, elementEnd > start {
                        rejectedSpans.append((start, elementEnd))
                    }
                    experiencesArrayDepth = nil
                    elementStart = nil
                    elementEnd = 0
                    elementRejected = false
                }
                stack.removeLast()
                index += 1
                guard completeValue(at: index) else { return .envelopeDuplicate }
                continue
            }

            if b == 0x3A { // ':'
                if !overflowStack.isEmpty {
                    let lastIdx = overflowStack.count - 1
                    guard overflowStack[lastIdx] == .objAfterKey else {
                        return .envelopeDuplicate
                    }
                    overflowStack[lastIdx] = .objAfterColon
                    index += 1
                    continue
                }
                guard case .object(let obj) = stack.last, obj.state == .afterKey else {
                    return .envelopeDuplicate
                }
                obj.state = .afterColon
                index += 1
                continue
            }

            if b == 0x2C { // ','
                if !overflowStack.isEmpty {
                    let lastIdx = overflowStack.count - 1
                    switch overflowStack[lastIdx] {
                    case .objAfterValue:
                        overflowStack[lastIdx] = .objAfterComma
                    case .arrAfterValue:
                        overflowStack[lastIdx] = .arrAfterComma
                    default:
                        return .envelopeDuplicate
                    }
                    index += 1
                    continue
                }
                if case .object(let obj) = stack.last {
                    guard obj.state == .afterValue else { return .envelopeDuplicate }
                    obj.state = .afterComma
                    obj.activeKey = nil
                    index += 1
                    continue
                }
                if case .array(let arr) = stack.last {
                    guard arr.state == .afterValue else { return .envelopeDuplicate }
                    if arr.isExperiencesArray {
                        if elementRejected, let start = elementStart, elementEnd > start {
                            rejectedSpans.append((start, elementEnd))
                        }
                        elementStart = nil
                        elementEnd = 0
                        elementRejected = false
                    }
                    arr.state = .afterComma
                    index += 1
                    continue
                }
                return .envelopeDuplicate
            }

            if b == 0x22 { // '"'
                if !overflowStack.isEmpty {
                    let lastIdx = overflowStack.count - 1
                    let top = overflowStack[lastIdx]
                    if top == .objAfterOpen || top == .objAfterComma {
                        guard scanJSONString(bytes, index: &index) != nil else {
                            return .envelopeDuplicate
                        }
                        overflowStack[lastIdx] = .objAfterKey
                        continue
                    }
                    guard expectsValue() else { return .envelopeDuplicate }
                    guard scanJSONString(bytes, index: &index) != nil else {
                        return .envelopeDuplicate
                    }
                    guard completeValue(at: index) else { return .envelopeDuplicate }
                    continue
                }

                if case .object(let obj) = stack.last,
                   obj.state == .afterOpen || obj.state == .afterComma {
                    guard let scanned = scanJSONString(bytes, index: &index) else {
                        return .envelopeDuplicate
                    }
                    if scanned.hasLoneSurrogate {
                        if experiencesArrayDepth != nil {
                            elementRejected = true
                            obj.activeKey = nil
                            obj.state = .afterKey
                            continue
                        }
                        return .envelopeDuplicate
                    }
                    let keyBytes: Data
                    if !scanned.hasEscape {
                        keyBytes = Data(bytes[(scanned.start + 1)..<(scanned.end - 1)])
                    } else {
                        var wrapped = Data([0x5B])
                        wrapped.append(contentsOf: bytes[scanned.start..<scanned.end])
                        wrapped.append(0x5D)
                        guard let decodedArr = try? JSONDecoder().decode([String].self, from: wrapped),
                              let decodedKey = decodedArr.first else {
                            if experiencesArrayDepth != nil {
                                elementRejected = true
                                obj.activeKey = nil
                                obj.state = .afterKey
                                continue
                            }
                            return .envelopeDuplicate
                        }
                        keyBytes = Data(decodedKey.utf8)
                    }
                    obj.activeKey = keyBytes
                    obj.state = .afterKey
                    if !obj.keys.insert(keyBytes).inserted {
                        if experiencesArrayDepth != nil {
                            elementRejected = true
                        } else {
                            return .envelopeDuplicate
                        }
                    }
                    continue
                }

                guard expectsValue() else { return .envelopeDuplicate }
                markExperiencesElementStartIfAtBoundary(index)
                guard let scanned = scanJSONString(bytes, index: &index) else {
                    return .envelopeDuplicate
                }
                if scanned.hasLoneSurrogate {
                    if experiencesArrayDepth != nil {
                        elementRejected = true
                    } else {
                        return .envelopeDuplicate
                    }
                }
                guard completeValue(at: index) else { return .envelopeDuplicate }
                continue
            }

            // Primitive token (strict RFC 8259 number, true, false, or null).
            guard expectsValue() else { return .envelopeDuplicate }
            markExperiencesElementStartIfAtBoundary(index)
            guard scanJSONPrimitive(bytes, index: &index) else {
                return .envelopeDuplicate
            }
            guard completeValue(at: index) else { return .envelopeDuplicate }
        }

        guard rootCompleted, stack.isEmpty, overflowStack.isEmpty else {
            return .envelopeDuplicate
        }
        if rejectedSpans.isEmpty {
            return .valid(sanitizedData: bomOffset == 0 ? data : Data(bytes[bomOffset...]))
        }
        var sanitized = Data(capacity: bytes.count - bomOffset)
        var cursor = bomOffset
        for (start, end) in rejectedSpans {
            if start > cursor {
                sanitized.append(contentsOf: bytes[cursor..<start])
            }
            sanitized.append(contentsOf: nullBytes)
            cursor = end
        }
        if cursor < bytes.count {
            sanitized.append(contentsOf: bytes[cursor..<bytes.count])
        }
        return .valid(sanitizedData: sanitized)
    }
}
