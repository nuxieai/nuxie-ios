import CryptoKit
import Foundation

/// Detached Ed25519 signature entry inside `nux.signature.v1`.
package struct PrimerSignatureEntry: Codable, Equatable, Sendable {
    package let algorithm: String
    package let keyId: String
    package let signedAt: String
    package let signature: String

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
}

/// Detached `nux.signature.v1` signature envelope over `"nux-bundle-sig-v1\0" || manifestBytes`.
package struct PrimerSignatureEnvelope: Codable, Equatable, Sendable {
    package static let supportedSchema = "nux.signature.v1"

    package let schema: String
    package let manifestSha256: String
    package let signatures: [PrimerSignatureEntry]

    package init(
        schema: String = PrimerSignatureEnvelope.supportedSchema,
        manifestSha256: String,
        signatures: [PrimerSignatureEntry]
    ) {
        self.schema = schema
        self.manifestSha256 = manifestSha256
        self.signatures = signatures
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
/// Production and staging never trust the deterministic development keypair.
package enum PrimerTrustRoots {
    package static let testOnlyDevKeyId = "TEST_ONLY_DEV_KEYPAIR"
    package static let testOnlyDevPublicKeyBase64 =
        "IVL40Zt5HSRFMkLhXy6rbLfP+ntqXtMAl5YOBpiB2xI="

    package static let stagingKeyId = "nuxie-staging-2026-10-31"
    package static let stagingPublicKeyBase64 =
        "vI27ZxKfAvvqhjRgU5U51sMVlXcIOBURtZTFRFPsFTU="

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
            return [
                mustPin(keyId: stagingKeyId, base64: stagingPublicKeyBase64),
            ]
        case .development:
            // Development defaults to SyncEndpoints.staging and also supports
            // local dev (`pnpm run dev`) signed with TEST_ONLY_DEV_KEYPAIR.
            return [
                mustPin(keyId: stagingKeyId, base64: stagingPublicKeyBase64),
                mustPin(keyId: testOnlyDevKeyId, base64: testOnlyDevPublicKeyBase64),
            ]
        }
    }

    private static func mustPin(keyId: String, base64: String) -> PrimerPinnedPublicKey {
        guard let pin = PrimerPinnedPublicKey(keyId: keyId, publicKeyString: base64) else {
            preconditionFailure("Malformed built-in Nuxie trust root for \(keyId)")
        }
        return pin
    }
}

/// Strict RFC 8032 Ed25519 manifest signature verifier matching
/// `tools/nuxie-editor/crates/nux-bundle-verify` and `@nuxie/models/nux-bundle-signing`.
package enum PrimerBundleSignatureVerifier {
    package static let domainPrefix = Data("nux-bundle-sig-v1\0".utf8)
    package static let publicKeyPrefix = "nuxpub1:"
    package static let maxManifestBytes = 1024 * 1024
    package static let maxSignatures = 8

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

    package static func decodeBase64Strict(_ value: String) -> Data? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count % 4 == 0 else { return nil }
        guard let decoded = Data(base64Encoded: trimmed) else { return nil }
        guard decoded.base64EncodedString() == trimmed else { return nil }
        return decoded
    }

    package static func parsePublicKey(_ input: String) -> Data? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw: Data
        if trimmed.hasPrefix(publicKeyPrefix) {
            let body = String(trimmed.dropFirst(publicKeyPrefix.count))
            guard let decoded = decodeBase64Strict(body) else { return nil }
            raw = decoded
        } else if trimmed.hasPrefix("-----BEGIN PUBLIC KEY-----") {
            let lines = trimmed
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard lines.count >= 3,
                  lines.first == "-----BEGIN PUBLIC KEY-----",
                  lines.last == "-----END PUBLIC KEY-----" else {
                return nil
            }
            let body = lines.dropFirst().dropLast().joined()
            guard let der = decodeBase64Strict(body),
                  der.count == 44,
                  der.prefix(12) == spkiPrefix else {
                return nil
            }
            raw = Data(der.suffix(32))
        } else {
            guard let decoded = decodeBase64Strict(trimmed) else { return nil }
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

    package static func isCanonicalNonSmallOrderPoint(_ bytes: Data) -> Bool {
        guard bytes.count == 32 else { return false }
        var masked = [UInt8](bytes)
        masked[31] &= 0x7F
        guard isLittleEndianLessThan(masked, ed25519P) else { return false }
        if smallOrderYCoordinates.contains(Data(masked)) {
            return false
        }
        return true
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
              envelope.schema == PrimerSignatureEnvelope.supportedSchema,
              !envelope.signatures.isEmpty,
              envelope.signatures.count <= maxSignatures else {
            return nil
        }
        let actualSha256 = sha256Hex(manifestBytes)
        guard envelope.manifestSha256 == actualSha256 else {
            return nil
        }

        let payload = buildSigningPayload(manifestBytes: manifestBytes)
        for entry in envelope.signatures {
            guard entry.algorithm == "ed25519",
                  isValidKeyId(entry.keyId),
                  !entry.signedAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let sigBytes = decodeBase64Strict(entry.signature),
                  sigBytes.count == 64 else {
                continue
            }
            for (index, pin) in pinnedKeys.enumerated() {
                if let pinnedKeyId = pin.keyId, pinnedKeyId != entry.keyId {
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
