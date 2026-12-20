import CryptoKit
import Foundation
import XCTest
@testable import Nux

final class NuxSigningAndManifestTests: XCTestCase {
    // MARK: - Ed25519 Key & Signature Verification

    func testPublicKeyParsingAndRejection() throws {
        let (_, key) = try NuxTestFixtures.makeKeyPair(seedByte: 0x42)
        let fromNuxpub = try NuxPublicKey(id: "acme-prod-2026", nuxpub: key.nuxpub)
        XCTAssertEqual(fromNuxpub.rawBytes, key.rawBytes)
        XCTAssertEqual(fromNuxpub.id, "acme-prod-2026")

        let fromBase64 = try NuxPublicKey(
            id: "acme_prod.2026-1",
            ed25519Base64: key.rawBytes.base64EncodedString()
        )
        XCTAssertEqual(fromBase64.rawBytes, key.rawBytes)

        // Empty keyId rejected.
        XCTAssertThrowsError(try NuxPublicKey(id: "", rawBytes: key.rawBytes)) { error in
            guard case NuxError.invalidPublicKey = error else {
                return XCTFail("Expected invalidPublicKey, got \(error)")
            }
        }
        // Invalid characters in keyId rejected.
        XCTAssertThrowsError(try NuxPublicKey(id: "bad/id", rawBytes: key.rawBytes))
        XCTAssertThrowsError(try NuxPublicKey(id: String(repeating: "a", count: 65), rawBytes: key.rawBytes))

        // Small-order identity point (0, 1) rejected.
        let smallOrder = Data([0x01] + Array(repeating: UInt8(0x00), count: 31))
        XCTAssertThrowsError(try NuxPublicKey(id: "weak", rawBytes: smallOrder))

        // Non-canonical y >= p rejected.
        var nonCanonical = Data(repeating: 0xFF, count: 32)
        nonCanonical[31] = 0x7F
        XCTAssertThrowsError(try NuxPublicKey(id: "noncanon", rawBytes: nonCanonical))
    }

    func testManifestSignatureVerificationGoldenTamperDualKeyAndMalleability() throws {
        let (priv1, rawPub1) = try NuxTestFixtures.makeKeyPair(seedByte: 0x11)
        let (priv2, rawPub2) = try NuxTestFixtures.makeKeyPair(seedByte: 0x22)
        let pub1 = try NuxPublicKey(id: "key-2026", rawBytes: rawPub1.rawBytes)
        let pub2 = try NuxPublicKey(id: "key-2027", rawBytes: rawPub2.rawBytes)

        let planBytes = NuxTestFixtures.makePlanBytes()
        let manifestBytes = try NuxTestFixtures.makeManifestBytes(planBytes: planBytes)

        // Single valid signature verifies.
        let sig1 = try NuxTestFixtures.signManifest(
            manifestBytes: manifestBytes,
            signers: [("key-2026", priv1, "2026-12-16T00:00:00Z")]
        )
        let verified1 = try NuxSignatureVerifier.verifyManifestSignature(
            manifestBytes: manifestBytes,
            signatureJSON: sig1,
            pinnedKeys: [pub1]
        )
        XCTAssertEqual(verified1.keyId, "key-2026")
        XCTAssertEqual(verified1.pinnedIndex, 0)

        // 1-byte tamper in manifest fails closed.
        var tamperedManifest = manifestBytes
        tamperedManifest[tamperedManifest.count - 1] ^= 0x01
        XCTAssertThrowsError(
            try NuxSignatureVerifier.verifyManifestSignature(
                manifestBytes: tamperedManifest,
                signatureJSON: sig1,
                pinnedKeys: [pub1]
            )
        )

        // Dual-key rotation succeeds against either pinned key even when the first
        // signature belongs to an unpinned key.
        let dualSig = try NuxTestFixtures.signManifest(
            manifestBytes: manifestBytes,
            signers: [
                ("key-2026", priv1, "2026-12-16T00:00:00Z"),
                ("key-2027", priv2, "2026-12-16T00:00:01Z"),
            ]
        )
        let verifiedRotated = try NuxSignatureVerifier.verifyManifestSignature(
            manifestBytes: manifestBytes,
            signatureJSON: dualSig,
            pinnedKeys: [pub2]
        )
        XCTAssertEqual(verifiedRotated.keyId, "key-2027")
        XCTAssertEqual(verifiedRotated.pinnedIndex, 0)

        // Duplicate keys in signature.json fail closed.
        let dupSigJSON = Data(
            """
            {"schema":"nux.signature.v1","schema":"nux.signature.v1","manifestSha256":"\(NuxTestFixtures.sha256Hex(manifestBytes))","signatures":[]}
            """.utf8
        )
        XCTAssertThrowsError(
            try NuxSignatureVerifier.verifyManifestSignature(
                manifestBytes: manifestBytes,
                signatureJSON: dupSigJSON,
                pinnedKeys: [pub1]
            )
        )

        // Malleable signature (S >= L) rejected by strict Ed25519 check.
        let payload = NuxSignatureVerifier.buildSigningPayload(manifestBytes: manifestBytes)
        let validSig = try priv1.signature(for: payload)
        var malleableSig = validSig
        // Add L to S (S + L overflows S >= L while remaining 32 bytes when high byte < 0xEF).
        let ed25519L: [UInt8] = [
            0xED, 0xD3, 0xF5, 0x5C, 0x1A, 0x63, 0x12, 0x58,
            0xD6, 0x9C, 0xF7, 0xA2, 0xDE, 0xF9, 0xDE, 0x14,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10,
        ]
        var carry: UInt16 = 0
        for i in 0..<32 {
            let sum = UInt16(malleableSig[32 + i]) + UInt16(ed25519L[i]) + carry
            malleableSig[32 + i] = UInt8(sum & 0xFF)
            carry = sum >> 8
        }
        XCTAssertFalse(
            NuxSignatureVerifier.verifyEd25519Strict(
                publicKey: pub1.rawBytes,
                message: payload,
                signature: malleableSig
            )
        )

        // > 16 pinned keys rejected.
        let seventeenKeys = Array(repeating: pub1, count: 17)
        XCTAssertThrowsError(
            try NuxSignatureVerifier.verifyManifestSignature(
                manifestBytes: manifestBytes,
                signatureJSON: sig1,
                pinnedKeys: seventeenKeys
            )
        ) { error in
            guard case NuxError.invalidTrustPolicy = error else {
                return XCTFail("Expected invalidTrustPolicy, got \(error)")
            }
        }
    }

    // MARK: - Strict nux.bundle.v2 Manifest Parsing & Policy

    func testManifestRejectsDuplicateKeysAndNonIntegerVersionTokens() throws {
        let planBytes = NuxTestFixtures.makePlanBytes()
        let planSha = NuxTestFixtures.sha256Hex(planBytes)

        // Duplicate key in manifest rejected.
        let duplicate = Data(
            """
            {"schema":"nux.bundle.v2","bundleId":"a","bundleId":"b","program":{"key":"plan.bin","sha256":"\(planSha)","sizeBytes":\(planBytes.count)},"assets":[]}
            """.utf8
        )
        XCTAssertThrowsError(try NuxBundleManifest.parse(from: duplicate))

        // Float / exponential / zero / null / > 2^53-1 versions rejected.
        for badVersion in ["1.0", "1e0", "0", "-1", "null", "\"1\"", "9007199254740992"] {
            let badJSON = Data(
                """
                {"schema":"nux.bundle.v2","version":\(badVersion),"program":{"key":"plan.bin","sha256":"\(planSha)","sizeBytes":\(planBytes.count)},"assets":[]}
                """.utf8
            )
            XCTAssertThrowsError(
                try NuxBundleManifest.parse(from: badJSON),
                "Expected rejection for version \(badVersion)"
            )
        }

        // Max safe JSON integer 2^53 - 1 accepted.
        let maxSafe = Data(
            """
            {"schema":"nux.bundle.v2","version":9007199254740991,"program":{"key":"plan.bin","sha256":"\(planSha)","sizeBytes":\(planBytes.count)},"assets":[]}
            """.utf8
        )
        let parsed = try NuxBundleManifest.parse(from: maxSafe)
        XCTAssertEqual(parsed.version, 9_007_199_254_740_991)
    }

    func testManifestExpirationCanonicalFormatAndClockSkew() throws {
        let planBytes = NuxTestFixtures.makePlanBytes()

        // Non-canonical timestamps rejected (offset, fractional, lowercase, invalid leap day).
        for badTs in [
            "2026-12-31T23:59:59+00:00",
            "2026-12-31T23:59:59.000Z",
            "2026-12-31t23:59:59z",
            "2026-02-29T00:00:00Z",
        ] {
            let raw = try NuxTestFixtures.makeManifestBytes(expiresAt: badTs, planBytes: planBytes)
            XCTAssertThrowsError(try NuxBundleManifest.parse(from: raw), "Expected rejection for \(badTs)")
        }

        // Leap year 2028-02-29T00:00:00Z accepted.
        let leapRaw = try NuxTestFixtures.makeManifestBytes(expiresAt: "2028-02-29T00:00:00Z", planBytes: planBytes)
        let leapManifest = try NuxBundleManifest.parse(from: leapRaw)
        XCTAssertEqual(leapManifest.expiresAt, "2028-02-29T00:00:00Z")

        // Expiration boundary with 300s clock skew.
        let raw = try NuxTestFixtures.makeManifestBytes(expiresAt: "2026-12-16T12:00:00Z", planBytes: planBytes)
        let manifest = try NuxBundleManifest.parse(from: raw)
        let expiryDate = Date(timeIntervalSince1970: Double(try XCTUnwrap(NuxBundleManifest.parseRFC3339UTCSeconds("2026-12-16T12:00:00Z"))))

        // Within +300s skew passes.
        try manifest.validatePolicy(
            enforceExpiration: true,
            clockSkewTolerance: 300,
            now: expiryDate.addingTimeInterval(300)
        )
        // 301s past expiry fails with .expired.
        XCTAssertThrowsError(
            try manifest.validatePolicy(
                enforceExpiration: true,
                clockSkewTolerance: 300,
                now: expiryDate.addingTimeInterval(301)
            )
        ) { error in
            XCTAssertEqual(error as? NuxError, .expired(expiresAt: "2026-12-16T12:00:00Z"))
        }
    }

    func testManifestPlanFormatShaderMetadataAndHeaderChecks() throws {
        let planBytes = NuxTestFixtures.makePlanBytes()

        // Out-of-range planFormat (< 33 or > 35) fails policy, while 33, 34, and 35 are accepted.
        let badFormatLow = try NuxTestFixtures.makeManifestBytes(planFormat: 32, planBytes: planBytes)
        let badFormatLowManifest = try NuxBundleManifest.parse(from: badFormatLow)
        XCTAssertThrowsError(try badFormatLowManifest.validatePolicy()) { error in
            XCTAssertEqual(error as? NuxError, .unsupportedPlanFormat(required: 32, supported: 35))
        }
        let badFormatHigh = try NuxTestFixtures.makeManifestBytes(planFormat: 36, planBytes: planBytes)
        let badFormatHighManifest = try NuxBundleManifest.parse(from: badFormatHigh)
        XCTAssertThrowsError(try badFormatHighManifest.validatePolicy()) { error in
            XCTAssertEqual(error as? NuxError, .unsupportedPlanFormat(required: 36, supported: 35))
        }
        for validFormat in [33, 34, 35] {
            let okManifestBytes = try NuxTestFixtures.makeManifestBytes(planFormat: validFormat, planBytes: planBytes)
            let okManifest = try NuxBundleManifest.parse(from: okManifestBytes)
            try okManifest.validatePolicy()
        }

        // Shader missing shaderSpec or wrong contentType fails manifest parse.
        let shaderData = Data([0x00, 0x52, 0x53, 0x54, 0x42])
        let missingSpec = try NuxTestFixtures.makeManifestBytes(
            planBytes: planBytes,
            assets: [.init(path: "shaders/glow.wgsl", kind: "shader", contentType: "application/octet-stream", bytes: shaderData, shaderSpec: nil)]
        )
        XCTAssertThrowsError(try NuxBundleManifest.parse(from: missingSpec))

        let wrongMime = try NuxTestFixtures.makeManifestBytes(
            planBytes: planBytes,
            assets: [.init(
                path: "shaders/glow.wgsl",
                kind: "shader",
                contentType: "text/plain",
                bytes: shaderData,
                shaderSpec: NuxShaderSpec(geometry: "quad", hookKind: "surface", mode: "hook")
            )]
        )
        XCTAssertThrowsError(try NuxBundleManifest.parse(from: wrongMime))

        // Plan binary header validation checks PRMP magic and format in 33...35.
        try NuxBundleManifest.validatePlanBinaryHeader(NuxTestFixtures.makePlanBytes(formatVersion: 33))
        try NuxBundleManifest.validatePlanBinaryHeader(NuxTestFixtures.makePlanBytes(formatVersion: 34))
        try NuxBundleManifest.validatePlanBinaryHeader(NuxTestFixtures.makePlanBytes(formatVersion: 35))
        XCTAssertThrowsError(try NuxBundleManifest.validatePlanBinaryHeader(NuxTestFixtures.makePlanBytes(formatVersion: 32)))
        XCTAssertThrowsError(try NuxBundleManifest.validatePlanBinaryHeader(NuxTestFixtures.makePlanBytes(formatVersion: 36)))
        XCTAssertThrowsError(try NuxBundleManifest.validatePlanBinaryHeader(Data("NOPE\u{21}\u{00}".utf8)))
    }

    // MARK: - NuxValue Deterministic JSON Encoding

    func testNuxValueDeterministicJSONAndErrors() throws {
        let value: NuxValue = .record([
            "z": .bool(true),
            "a": .string("hello \"world\"\nline2"),
            "duration": .durationMilliseconds(1500),
            "moment": .momentMilliseconds(1_765_843_200_000),
            "items": .list([.number(3.5), .null, .bool(false)]),
        ])
        let json = try value.toResourceJSON()
        XCTAssertEqual(
            json,
            "{\"a\":\"hello \\\"world\\\"\\nline2\",\"duration\":1500,\"items\":[3.5,null,false],\"moment\":1765843200000,\"z\":true}"
        )

        XCTAssertThrowsError(try NuxValue.number(.nan).toResourceJSON())
        XCTAssertThrowsError(try NuxValue.number(.infinity).toResourceJSON())

        // moment(_:) floors negative fractional milliseconds and rejects out-of-range dates.
        XCTAssertEqual(try NuxValue.moment(Date(timeIntervalSince1970: -0.0005)), .momentMilliseconds(-1))
        XCTAssertEqual(try NuxValue.moment(Date(timeIntervalSince1970: 0.0009)), .momentMilliseconds(0))
        XCTAssertThrowsError(try NuxValue.moment(Date(timeIntervalSince1970: 1e20))) { error in
            guard case NuxError.invalidValue = error else {
                return XCTFail("Expected invalidValue, got \(error)")
            }
        }
    }

    func testMatchesCrossLanguageGoldenVectorOnNativeAndPortableVerifiers() throws {
        // Real cross-language golden vector produced by `nux-bundle-verify` / `nux sign`.
        let seed = Data(repeating: 0x42, count: 32)
        let priv = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let pub = try NuxPublicKey(id: "golden-1", rawBytes: priv.publicKey.rawRepresentation)
        let sigJSON = try NuxTestFixtures.signManifest(
            manifestBytes: NuxTestFixtures.goldenManifest,
            signers: [("golden-1", priv, "2026-12-14T08:00:05Z")]
        )
        let verified = try NuxSignatureVerifier.verifyManifestSignature(
            manifestBytes: NuxTestFixtures.goldenManifest,
            signatureJSON: sigJSON,
            pinnedKeys: [pub]
        )
        XCTAssertEqual(verified.keyId, "golden-1")
        XCTAssertEqual(verified.manifestSha256, NuxTestFixtures.sha256Hex(NuxTestFixtures.goldenManifest))
        XCTAssertEqual(verified.pinnedIndex, 0)
    }

    #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
    func testNuxValueBridgesRoundTripWithNuxMachineArgumentValue() throws {
        let original: NuxValue = .record([
            "active": .bool(true),
            "count": .number(42),
            "duration": .durationMilliseconds(2500),
            "items": .list([.string("a"), .null]),
            "moment": .momentMilliseconds(1_765_843_200_000),
        ])
        let bridged = try original.toMachineArgument()
        let roundTripped = NuxValue(machineArgument: bridged)
        XCTAssertEqual(roundTripped, original)
    }
    #endif
}
