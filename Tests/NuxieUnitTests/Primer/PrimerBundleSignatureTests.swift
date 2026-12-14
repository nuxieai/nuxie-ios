import CryptoKit
import Foundation
import XCTest
@_spi(Companion) @testable import Nuxie

final class PrimerBundleSignatureTests: XCTestCase {
    private static let devSeed = Data(repeating: 0x42, count: 32)
    private static let goldenManifest = Data(
        "{\"assets\":[],\"bundleId\":\"com.nuxie.golden\",\"mode\":\"standalone\",\"program\":{\"contentType\":\"application/octet-stream\",\"key\":\"plan.bin\",\"sha256\":\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\",\"sizeBytes\":0},\"schema\":\"nux.bundle.v2\",\"version\":1}\n".utf8
    )
    private static let goldenManifestSha256 =
        "f8618c8c3dddea24e1374c994874bfaafaa5b808ae3bfdbd34764fb5f45d4992"
    private static let goldenSignatureBase64 =
        "U8gblBy98SIHabKIWRlsLHBjtlPhtfE6Fu6+x9BdgdKN/4Jk4j2+0V+nuY6ueujkrrAnvl6CbdPBY5HvoyOeAw=="
    private static let goldenPublicKeyNuxpub =
        "nuxpub1:IVL40Zt5HSRFMkLhXy6rbLfP+ntqXtMAl5YOBpiB2xI="

    func testMatchesCrossLanguageGoldenVectorByteForByte() throws {
        let envelope = PrimerSignatureEnvelope(
            manifestSha256: Self.goldenManifestSha256,
            signatures: [
                PrimerSignatureEntry(
                    algorithm: "ed25519",
                    keyId: "golden-1",
                    signedAt: "2026-12-14T00:00:00Z",
                    signature: Self.goldenSignatureBase64
                ),
            ]
        )

        let pin = try XCTUnwrap(
            PrimerPinnedPublicKey(keyId: "golden-1", publicKeyString: Self.goldenPublicKeyNuxpub)
        )
        let verified = try XCTUnwrap(
            PrimerBundleSignatureVerifier.verifyManifestSignature(
                manifestBytes: Self.goldenManifest,
                envelope: envelope,
                pinnedKeys: [pin]
            )
        )
        XCTAssertEqual(verified.keyId, "golden-1")
        XCTAssertEqual(verified.publicKey, Self.goldenPublicKeyNuxpub)
        XCTAssertEqual(verified.manifestSha256, Self.goldenManifestSha256)
        XCTAssertEqual(verified.pinnedIndex, 0)

        // Also accepts SPKI PEM encoding and wildcard keyId.
        let spkiPem = """
        -----BEGIN PUBLIC KEY-----
        MCowBQYDK2VwAyEAIVL40Zt5HSRFMkLhXy6rbLfP+ntqXtMAl5YOBpiB2xI=
        -----END PUBLIC KEY-----
        """
        let wildcardPin = try XCTUnwrap(PrimerPinnedPublicKey(publicKeyString: spkiPem))
        XCTAssertNotNil(
            PrimerBundleSignatureVerifier.verifyManifestSignature(
                manifestBytes: Self.goldenManifest,
                envelope: envelope,
                pinnedKeys: [wildcardPin]
            )
        )
    }

    func testEnvironmentTrustRootIsolationAndRealStagingKey() throws {
        let prodKeys = PrimerTrustRoots.keys(for: .production)
        let stagingKeys = PrimerTrustRoots.keys(for: .staging)
        let devKeys = PrimerTrustRoots.keys(for: .development)

        XCTAssertEqual(prodKeys.map(\.keyId), [PrimerTrustRoots.productionKeyId])
        XCTAssertEqual(stagingKeys.map(\.keyId), [PrimerTrustRoots.stagingKeyId])
        XCTAssertEqual(
            devKeys.map(\.keyId),
            [PrimerTrustRoots.stagingKeyId, PrimerTrustRoots.testOnlyDevKeyId]
        )

        // Neither production nor staging ever trusts TEST_ONLY_DEV_KEYPAIR.
        XCTAssertFalse(prodKeys.contains { $0.keyId == PrimerTrustRoots.testOnlyDevKeyId })
        XCTAssertFalse(stagingKeys.contains { $0.keyId == PrimerTrustRoots.testOnlyDevKeyId })

        // Verify the real rotated staging public key matches its known signature test vector.
        let stagingMessage = Data("nuxie staging trust root recovery test".utf8)
        let stagingSig = try XCTUnwrap(
            Data(base64Encoded: "t/49Nw7FY1BQs6oaIOgU9cTPtfv83HtkKx/iYjqLNV7kZHe1Yw2ALnERTwBaDslCC1or4Eyus9kUKCCjkcYQCg==")
        )
        let stagingPin = try XCTUnwrap(stagingKeys.first)
        XCTAssertTrue(
            PrimerBundleSignatureVerifier.verifyEd25519Strict(
                publicKey: stagingPin.publicKeyBytes,
                message: stagingMessage,
                signature: stagingSig
            )
        )
    }

    func testRejectsSmallOrderKeysNonCanonicalYAndMalleableSignatures() throws {
        let weakHexValues = [
            "0100000000000000000000000000000000000000000000000000000000000000",
            "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
            "0000000000000000000000000000000000000000000000000000000000000000",
            "0000000000000000000000000000000000000000000000000000000000000080",
            "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a",
            "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa",
            "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05",
            "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc85",
            "edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
        ]
        for hex in weakHexValues {
            let bytes = try XCTUnwrap(hexData(hex))
            XCTAssertNil(PrimerPinnedPublicKey(publicKeyBytes: bytes), "Must reject weak key \(hex)")
            XCTAssertFalse(
                PrimerBundleSignatureVerifier.verifyEd25519Strict(
                    publicKey: bytes,
                    message: Data([1, 2, 3]),
                    signature: Data(count: 64)
                )
            )
        }

        // Malleable signature with S = S + L (little-endian addition).
        let validSig = try XCTUnwrap(Data(base64Encoded: Self.goldenSignatureBase64))
        var malleable = [UInt8](validSig)
        let lBytes: [UInt8] = [
            0xED, 0xD3, 0xF5, 0x5C, 0x1A, 0x63, 0x12, 0x58,
            0xD6, 0x9C, 0xF7, 0xA2, 0xDE, 0xF9, 0xDE, 0x14,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10,
        ]
        var carry: UInt16 = 0
        for index in 0..<32 {
            let sum = UInt16(malleable[32 + index]) + UInt16(lBytes[index]) + carry
            malleable[32 + index] = UInt8(sum & 0xFF)
            carry = sum >> 8
        }
        let pub = try XCTUnwrap(PrimerBundleSignatureVerifier.parsePublicKey(Self.goldenPublicKeyNuxpub))
        let payload = PrimerBundleSignatureVerifier.buildSigningPayload(manifestBytes: Self.goldenManifest)
        XCTAssertTrue(
            PrimerBundleSignatureVerifier.verifyEd25519Strict(
                publicKey: pub,
                message: payload,
                signature: validSig
            )
        )
        XCTAssertFalse(
            PrimerBundleSignatureVerifier.verifyEd25519Strict(
                publicKey: pub,
                message: payload,
                signature: Data(malleable)
            )
        )
        // Missing domain separation must also fail.
        XCTAssertFalse(
            PrimerBundleSignatureVerifier.verifyEd25519Strict(
                publicKey: pub,
                message: Self.goldenManifest,
                signature: validSig
            )
        )
    }

    func testSyncEntryPreParseVerificationAndNativeShaderProvenanceGate() throws {
        let planHash = String(repeating: "a", count: 64)
        let viewsHash = String(repeating: "b", count: 64)
        let shaderHash = String(repeating: "c", count: 64)
        let signedManifestJSON = """
        {"assets":[{"contentType":"application/octet-stream","key":"nux/assets/sha256/\(shaderHash)","kind":"shader","path":"fx.shader","sha256":"\(shaderHash)","sizeBytes":64}],"plan":{"key":"nux/plan/sha256/\(planHash).bin","sha256":"\(planHash)","sizeBytes":128},"schema":"nuxie.nux-publication.v1","views":{"key":"nux/views/sha256/\(viewsHash).bin","sha256":"\(viewsHash)","sizeBytes":32}}
        """
        let signedManifestBytes = Data(signedManifestJSON.utf8)
        let signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Self.devSeed)
        let payload = PrimerBundleSignatureVerifier.buildSigningPayload(manifestBytes: signedManifestBytes)
        let rawSignature = try signingKey.signature(for: payload)
        let envelope = PrimerSignatureEnvelope(
            manifestSha256: PrimerBundleSignatureVerifier.sha256Hex(signedManifestBytes),
            signatures: [
                PrimerSignatureEntry(
                    keyId: PrimerTrustRoots.testOnlyDevKeyId,
                    signedAt: "2026-12-14T12:00:00Z",
                    signature: rawSignature.base64EncodedString()
                ),
            ]
        )

        // Deliberately supply a different untrusted sibling `manifest` to prove
        // PrimerPublication decodes strictly from verified `manifestBytesBase64`.
        let decoyHash = String(repeating: "f", count: 64)
        let decoyManifest = SyncPublishedManifest(
            schema: "nuxie.nux-publication.v1",
            plan: SyncPublishedFile(key: "decoy/plan.bin", sha256: decoyHash, sizeBytes: 1),
            views: SyncPublishedFile(key: "decoy/views.bin", sha256: decoyHash, sizeBytes: 1),
            assets: []
        )
        let signedEntry = SyncPublishedExperience(
            experience: "exp_signed",
            version: "ver_1",
            manifest: decoyManifest,
            manifestBytesBase64: signedManifestBytes.base64EncodedString(),
            signature: envelope
        )

        // Round-trip through JSON Codable (mirrors SQLite cache persistence).
        let encoded = try JSONEncoder().encode(signedEntry)
        let decoded = try JSONDecoder().decode(SyncPublishedExperience.self, from: encoded)
        XCTAssertEqual(decoded, signedEntry)

        // Valid verification under development trust roots decodes from signed bytes
        // and unlocks `hasVerifiedEd25519Signature`.
        let verifiedPub = try XCTUnwrap(
            PrimerPublication(
                syncEntry: decoded,
                defaultEnvironment: "live",
                trustedKeys: PrimerTrustRoots.keys(for: .development)
            )
        )
        XCTAssertTrue(verifiedPub.hasVerifiedEd25519Signature)
        XCTAssertEqual(verifiedPub.plan.sha256, planHash)
        XCTAssertEqual(verifiedPub.assets.first?.path, "fx.shader")

        // Production trust roots MUST reject a dev-signed manifest (fail closed).
        XCTAssertNil(
            PrimerPublication(
                syncEntry: decoded,
                defaultEnvironment: "live",
                trustedKeys: PrimerTrustRoots.keys(for: .production)
            )
        )

        // Tampered manifest bytes MUST fail closed (never fall back to unsigned sibling).
        var tamperedBytes = signedManifestBytes
        tamperedBytes[0] ^= 0x20
        let tamperedEntry = SyncPublishedExperience(
            experience: "exp_signed",
            version: "ver_1",
            manifest: decoyManifest,
            manifestBytesBase64: tamperedBytes.base64EncodedString(),
            signature: envelope
        )
        XCTAssertNil(
            PrimerPublication(
                syncEntry: tamperedEntry,
                defaultEnvironment: "live",
                trustedKeys: PrimerTrustRoots.keys(for: .development)
            )
        )

        // Partial signature fields fail closed.
        let partialBytesOnly = SyncPublishedExperience(
            experience: "exp_signed",
            version: "ver_1",
            manifest: decoyManifest,
            manifestBytesBase64: signedManifestBytes.base64EncodedString(),
            signature: nil
        )
        let partialSigOnly = SyncPublishedExperience(
            experience: "exp_signed",
            version: "ver_1",
            manifest: decoyManifest,
            manifestBytesBase64: nil,
            signature: envelope
        )
        XCTAssertNil(
            PrimerPublication(
                syncEntry: partialBytesOnly,
                defaultEnvironment: "live",
                trustedKeys: PrimerTrustRoots.keys(for: .development)
            )
        )
        XCTAssertNil(
            PrimerPublication(
                syncEntry: partialSigOnly,
                defaultEnvironment: "live",
                trustedKeys: PrimerTrustRoots.keys(for: .development)
            )
        )

        // Legacy unsigned entry never unlocks native shaders and fails when required.
        let unsignedEntry = SyncPublishedExperience(
            experience: "exp_legacy",
            version: "ver_1",
            manifest: decoyManifest
        )
        let legacyPub = try XCTUnwrap(
            PrimerPublication(
                syncEntry: unsignedEntry,
                defaultEnvironment: "live",
                trustedKeys: PrimerTrustRoots.keys(for: .production)
            )
        )
        XCTAssertFalse(legacyPub.hasVerifiedEd25519Signature)
        XCTAssertNil(
            PrimerPublication(
                syncEntry: unsignedEntry,
                defaultEnvironment: "live",
                trustedKeys: PrimerTrustRoots.keys(for: .production),
                requireSignedManifests: true
            )
        )
    }

    private func hexData(_ hex: String) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }
}
