import CryptoKit
import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie

final class SyncModelsTests: XCTestCase {
    private let encoder = SyncJSONCodec.makeEncoder()
    private let decoder = SyncJSONCodec.makeDecoder()

    func testTimestampRoundTripWithMicrosecondsAndOffsets() throws {
        let date = Date(timeIntervalSince1970: 1_735_689_601.123456)
        let formatted = SyncTimestamp.format(date)
        XCTAssertEqual(formatted, "2025-01-01T00:00:01.123456Z")
        let parsed = try XCTUnwrap(SyncTimestamp.parse(formatted))
        XCTAssertEqual(parsed.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.000001)

        let withOffset = try XCTUnwrap(SyncTimestamp.parse("2025-01-01T02:00:01+02:00"))
        XCTAssertEqual(withOffset.timeIntervalSince1970, 1_735_689_601, accuracy: 0.000001)
        XCTAssertNil(SyncTimestamp.parse("not-a-timestamp"))
        XCTAssertNil(SyncTimestamp.parse("2025-02-30T00:00:00Z"))
    }

    func testHexRoundTrip() {
        let bytes = Data([0x00, 0x50, 0x52, 0x4d, 0x43, 0xff])
        let hex = SyncHex.encode(bytes)
        XCTAssertEqual(hex, "0050524d43ff")
        XCTAssertEqual(SyncHex.decode(hex), bytes)
        XCTAssertEqual(SyncHex.decode("0050524D43FF"), bytes)
        XCTAssertNil(SyncHex.decode("abc"))
        XCTAssertNil(SyncHex.decode("zzzz"))
    }

    func testEndpointsValidation() {
        XCTAssertEqual(SyncEndpoints.validatedOrigin("https://eu.sdk.nuxie.ai")?.absoluteString, "https://eu.sdk.nuxie.ai")
        XCTAssertEqual(SyncEndpoints.validatedOrigin("http://localhost:8787")?.absoluteString, "http://localhost:8787")
        XCTAssertEqual(SyncEndpoints.validatedOrigin("http://127.0.0.1:9000")?.absoluteString, "http://127.0.0.1:9000")
        XCTAssertNil(SyncEndpoints.validatedOrigin("http://evil.example.com"))
        XCTAssertNil(SyncEndpoints.validatedOrigin("https://user:pass@sdk.nuxie.ai"))
        XCTAssertNil(SyncEndpoints.validatedOrigin("https://sdk.nuxie.ai?foo=bar"))
        XCTAssertNil(SyncEndpoints.validatedOrigin("javascript:alert(1)"))
    }

    func testSyncItemAllPayloadsRoundTrip() throws {
        let at = Date(timeIntervalSince1970: 1_735_689_600.25)
        let startSaid = Data([0x50, 0x52, 0x4d, 0x43, 1, 5, 0, 3, 0xaa])
        let wordSaid = Data([0x50, 0x52, 0x4d, 0x43, 1, 5, 0, 1, 0xbb])
        let toldSaid = Data([0x50, 0x52, 0x4d, 0x43, 1, 5, 0, 2, 0xcc])
        let items: [SyncItem] = [
            SyncItem(n: 1, payload: .event(name: "purchase_tap", at: at, properties: ["plan": AnyCodable("pro")], edgeSent: true)),
            SyncItem(n: 2, payload: .set(set: ["tier": AnyCodable("gold")], setOnce: ["first": AnyCodable(true)])),
            SyncItem(n: 3, payload: .identify(id: "user_42")),
            SyncItem(n: 4, payload: .identify(id: "user_43", proof: "v1.1800000060." + String(repeating: "a", count: 64))),
            SyncItem(n: 5, payload: .reset(id: "$anon_99")),
            SyncItem(n: 6, payload: .nux(kind: .start, experience: "exp_1", plan: "plan_sha", said: startSaid)),
            SyncItem(n: 7, payload: .nux(kind: .word, experience: nil, plan: nil, said: wordSaid)),
            SyncItem(n: 8, payload: .nux(kind: .told, experience: "exp_1", plan: "plan_sha", said: toldSaid)),
        ]
        let data = try encoder.encode(items)
        let decoded = try decoder.decode([SyncItem].self, from: data)
        XCTAssertEqual(decoded.count, items.count)
        XCTAssertEqual(decoded[0].n, 1)
        XCTAssertEqual(decoded[2].payload, .identify(id: "user_42"))
        XCTAssertEqual(decoded[3].payload, .identify(id: "user_43", proof: "v1.1800000060." + String(repeating: "a", count: 64)))
        XCTAssertEqual(decoded[4].payload, .reset(id: "$anon_99"))
        XCTAssertEqual(decoded[5].payload, .nux(kind: .start, experience: "exp_1", plan: "plan_sha", said: startSaid))
        XCTAssertEqual(decoded[6].payload, .nux(kind: .word, experience: nil, plan: nil, said: wordSaid))
        XCTAssertEqual(decoded[7].payload, .nux(kind: .told, experience: "exp_1", plan: "plan_sha", said: toldSaid))
    }

    func testSyncNuxSaidKindMatchesV5ConversationWireTags() {
        let cases: [(SyncPrimerSaidKind, UInt8)] = [
            (.word, 1),
            (.told, 2),
            (.start, 3),
            (.opened, 4),
            (.saved, 5),
            (.note, 6),
            (.send, 7),
            (.ending, 8),
        ]
        for (kind, tag) in cases {
            XCTAssertEqual(kind.wireTag, tag)
        }
    }

    private static let testOnlyDevKeyId = "TEST_ONLY_DEV_KEYPAIR"
    private static let testOnlyDevPublicKeyBase64 = "IVL40Zt5HSRFMkLhXy6rbLfP+ntqXtMAl5YOBpiB2xI="
    private static let testDevTrustRoots: [PrimerPinnedPublicKey] = [
        PrimerPinnedPublicKey(keyId: testOnlyDevKeyId, publicKeyString: testOnlyDevPublicKeyBase64)!,
    ]

    private func signManifest(_ manifest: SyncPublishedManifest, experience: String, version: String) throws -> SyncPublishedExperience {
        let bytes = try JSONEncoder().encode(manifest)
        let devKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x42, count: 32))
        let payload = PrimerBundleSignatureVerifier.buildSigningPayload(manifestBytes: bytes)
        let sig = try devKey.signature(for: payload)
        let envelope = PrimerSignatureEnvelope(
            manifestSha256: PrimerBundleSignatureVerifier.sha256Hex(bytes),
            signatures: [
                PrimerSignatureEntry(
                    keyId: Self.testOnlyDevKeyId,
                    signedAt: "2026-12-14T00:00:00Z",
                    signature: sig.base64EncodedString()
                ),
            ]
        )
        return SyncPublishedExperience(
            experience: experience,
            version: version,
            manifestBytesBase64: bytes.base64EncodedString(),
            signature: envelope
        )
    }

    func testSyncResponseAndLossyPublishedDecoding() throws {
        let validHash = String(repeating: "a", count: 64)
        let validManifest = SyncPublishedManifest(
            plan: SyncPublishedFile(key: "p", sha256: validHash, sizeBytes: 100),
            experienceId: "exp_1",
            experienceVersionId: "ver_1"
        )
        let signedEntry = try signManifest(validManifest, experience: "exp_1", version: "ver_1")
        let signedEntryJSON = String(decoding: try JSONEncoder().encode(signedEntry), as: UTF8.self)
        let json = """
        {
            "taken": 3,
            "now": "2025-01-01T00:00:00Z",
            "id": "user_1",
            "heard": "2025-01-01T00:00:00Z",
            "revision": 7,
            "records": [{"experience": "exp_1", "id": 1, "generation": 2, "alive": true, "copy": "aabb"}],
            "answers": {"exp_1": {"plan": "\(validHash)", "answer": "ccdd"}},
            "asset_base_url": "https://cdn.nuxie.ai",
            "home": "https://eu.sdk.nuxie.ai",
            "published": {
                "tag": "pub_1",
                "counted_events": ["app_opened"],
                "asset_base_url": "https://cdn.nuxie.ai",
                "experiences": [
                    \(signedEntryJSON),
                    {
                        "experience": "exp_unsigned",
                        "version": "ver_unsigned",
                        "manifest": {
                            "schema": "nuxie.nux-publication.v1",
                            "plan": {"key": "p", "sha256": "\(validHash)", "sizeBytes": 100},
                            "assets": []
                        }
                    }
                ]
            },
            "facts": {
                "revision": 4,
                "properties": {"tier": {"value": "pro", "changed": "2025-01-01T00:00:00Z"}},
                "access": {"credits": {"ends": null, "changed": "2025-01-01T00:00:00Z", "balance": 50, "unlimited": false}},
                "assignments": {"exp_ab": {"variant": "B", "is_holdout": false, "changed": "2025-01-01T00:00:00Z"}}
            }
        }
        """
        let response = try decoder.decode(SyncResponse.self, from: Data(json.utf8))
        XCTAssertEqual(response.taken, 3)
        XCTAssertEqual(response.id, "user_1")
        XCTAssertEqual(response.revision, 7)
        XCTAssertEqual(response.records?.first?.copyData, Data([0xaa, 0xbb]))
        XCTAssertEqual(response.answerData(for: "exp_1", planSha256: validHash), Data([0xcc, 0xdd]))
        XCTAssertNil(response.answerData(for: "exp_1", planSha256: "wrong_plan"))
        XCTAssertEqual(response.homeURL?.absoluteString, "https://eu.sdk.nuxie.ai")
        XCTAssertEqual(response.assetBaseURL?.absoluteString, "https://cdn.nuxie.ai")
        XCTAssertEqual(response.published?.experiences.count, 1, "Unsigned experience entry should be dropped lossily")
        XCTAssertEqual(response.published?.hasDroppedEntries, true)
        XCTAssertEqual(response.published?.experiences.first?.experience, "exp_1")
        XCTAssertEqual(response.published?.countedEvents, ["app_opened"])
        XCTAssertEqual(response.facts?.access["credits"]?.balance, 50)
        XCTAssertEqual(response.facts?.assignments["exp_ab"]?.variant, "B")

        let entry = try XCTUnwrap(response.published?.experiences.first)
        let pub = try XCTUnwrap(
            PrimerPublication(
                syncEntry: entry,
                defaultEnvironment: "live",
                trustedKeys: Self.testDevTrustRoots
            )
        )
        XCTAssertTrue(pub.hasVerifiedEd25519Signature)
        XCTAssertEqual(pub.experienceId, "exp_1")
        XCTAssertEqual(pub.experienceVersionId, "ver_1")
        XCTAssertEqual(pub.environment, "live")
        XCTAssertEqual(pub.appPlatformId, "ios")
        XCTAssertEqual(pub.plan.sha256, validHash)
    }

    func testNuxPublicationRejectsMismatchedOrInvalidSyncEntry() throws {
        let validHash = String(repeating: "b", count: 64)
        let badManifest = SyncPublishedManifest(
            plan: SyncPublishedFile(key: "p", sha256: "not-a-sha", sizeBytes: 10),
            experienceId: "exp_1",
            experienceVersionId: "v1"
        )
        let badEntry = try signManifest(badManifest, experience: "exp_1", version: "v1")
        XCTAssertNil(
            PrimerPublication(
                syncEntry: badEntry,
                defaultEnvironment: "test",
                trustedKeys: Self.testDevTrustRoots
            )
        )

        let missingIdentityManifest = SyncPublishedManifest(
            plan: SyncPublishedFile(key: "p", sha256: validHash, sizeBytes: 10)
        )
        let missingIdentity = try signManifest(missingIdentityManifest, experience: "exp_1", version: "v1")
        XCTAssertNil(
            PrimerPublication(
                syncEntry: missingIdentity,
                defaultEnvironment: "test",
                trustedKeys: Self.testDevTrustRoots
            )
        )

        let mismatchedManifest = SyncPublishedManifest(
            plan: SyncPublishedFile(key: "p", sha256: validHash, sizeBytes: 10),
            experienceId: "other_exp",
            experienceVersionId: "v1"
        )
        let mismatched = try signManifest(mismatchedManifest, experience: "exp_1", version: "v1")
        XCTAssertNil(
            PrimerPublication(
                syncEntry: mismatched,
                defaultEnvironment: "test",
                trustedKeys: Self.testDevTrustRoots
            )
        )
    }
}
