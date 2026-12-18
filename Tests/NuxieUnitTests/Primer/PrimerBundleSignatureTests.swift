import CryptoKit
import Foundation
import SQLite3
import XCTest
@_spi(Companion) @testable import Nuxie
#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import NuxMachine
#endif

final class PrimerBundleSignatureTests: XCTestCase {
    private static let testOnlyDevKeyId = "TEST_ONLY_DEV_KEYPAIR"
    private static let testOnlyDevPublicKeyBase64 =
        "IVL40Zt5HSRFMkLhXy6rbLfP+ntqXtMAl5YOBpiB2xI="
    private static let stagingKeyId = "nuxie-staging-2026-10-31"
    private static let stagingPublicKeyBase64 =
        "vI27ZxKfAvvqhjRgU5U51sMVlXcIOBURtZTFRFPsFTU="
    private static let testDevTrustRoots: [PrimerPinnedPublicKey] = [
        PrimerPinnedPublicKey(keyId: stagingKeyId, publicKeyString: stagingPublicKeyBase64)!,
        PrimerPinnedPublicKey(keyId: testOnlyDevKeyId, publicKeyString: testOnlyDevPublicKeyBase64)!,
    ]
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
        XCTAssertFalse(prodKeys.contains { $0.keyId == Self.testOnlyDevKeyId })

        #if DEBUG
        XCTAssertEqual(stagingKeys.map(\.keyId), [PrimerTrustRoots.stagingKeyId])
        XCTAssertEqual(
            devKeys.map(\.keyId),
            [PrimerTrustRoots.stagingKeyId, PrimerTrustRoots.testOnlyDevKeyId]
        )

        // Neither production nor staging ever trusts TEST_ONLY_DEV_KEYPAIR.
        XCTAssertFalse(stagingKeys.contains { $0.keyId == Self.testOnlyDevKeyId })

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
        #else
        // Release builds compile out development and staging trust roots.
        XCTAssertTrue(stagingKeys.isEmpty)
        XCTAssertTrue(devKeys.isEmpty)
        #endif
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
        let shaderHash = String(repeating: "c", count: 64)
        let signedManifestJSON = """
        {"assets":[{"contentType":"application/octet-stream","key":"nux/assets/sha256/\(shaderHash)","kind":"shader","path":"fx.shader","sha256":"\(shaderHash)","sizeBytes":64}],"experienceId":"exp_signed","experienceVersionId":"ver_1","plan":{"key":"nux/plan/sha256/\(planHash).bin","sha256":"\(planHash)","sizeBytes":128},"schema":"nuxie.nux-publication.v1"}
        """
        let signedManifestBytes = Data(signedManifestJSON.utf8)
        let signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Self.devSeed)
        let payload = PrimerBundleSignatureVerifier.buildSigningPayload(manifestBytes: signedManifestBytes)
        let rawSignature = try signingKey.signature(for: payload)
        let envelope = PrimerSignatureEnvelope(
            manifestSha256: PrimerBundleSignatureVerifier.sha256Hex(signedManifestBytes),
            signatures: [
                PrimerSignatureEntry(
                    keyId: Self.testOnlyDevKeyId,
                    signedAt: "2026-12-14T12:00:00Z",
                    signature: rawSignature.base64EncodedString()
                ),
            ]
        )

        // Wire JSON carrying a conflicting or malformed untrusted sibling `manifest`
        // still decodes cleanly and PrimerPublication uses verified `manifestBytesBase64`.
        let signedEntry = SyncPublishedExperience(
            experience: "exp_signed",
            version: "ver_1",
            manifestBytesBase64: signedManifestBytes.base64EncodedString(),
            signature: envelope
        )
        let encoded = try JSONEncoder().encode(signedEntry)
        let envelopeJSON = String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self)
        let wireWithMalformedSibling = """
        {
            "experience": "exp_signed",
            "version": "ver_1",
            "manifest": {"schema": "decoy.v0", "plan": "malformed-decoy"},
            "manifestBytesBase64": "\(signedManifestBytes.base64EncodedString())",
            "signature": \(envelopeJSON)
        }
        """
        let decoded = try JSONDecoder().decode(SyncPublishedExperience.self, from: Data(wireWithMalformedSibling.utf8))
        XCTAssertEqual(decoded, signedEntry)
        XCTAssertEqual(try JSONDecoder().decode(SyncPublishedExperience.self, from: encoded), signedEntry)

        // Valid verification under development trust roots decodes from signed bytes
        // and unlocks `hasVerifiedEd25519Signature`.
        let verifiedPub = try XCTUnwrap(
            PrimerPublication(
                syncEntry: decoded,
                defaultEnvironment: "live",
                trustedKeys: Self.testDevTrustRoots
            )
        )
        XCTAssertTrue(verifiedPub.hasVerifiedEd25519Signature)
        XCTAssertEqual(verifiedPub.plan.sha256, planHash)
        XCTAssertEqual(verifiedPub.assets.first?.path, "fx.shader")

        // Cross-Experience and cross-version manifest substitution MUST fail closed.
        let wrongExperienceEntry = SyncPublishedExperience(
            experience: "exp_other",
            version: "ver_1",
            manifestBytesBase64: signedManifestBytes.base64EncodedString(),
            signature: envelope
        )
        XCTAssertNil(
            PrimerPublication(
                syncEntry: wrongExperienceEntry,
                defaultEnvironment: "live",
                trustedKeys: Self.testDevTrustRoots
            )
        )
        let wrongVersionEntry = SyncPublishedExperience(
            experience: "exp_signed",
            version: "ver_other",
            manifestBytesBase64: signedManifestBytes.base64EncodedString(),
            signature: envelope
        )
        XCTAssertNil(
            PrimerPublication(
                syncEntry: wrongVersionEntry,
                defaultEnvironment: "live",
                trustedKeys: Self.testDevTrustRoots
            )
        )

        // Two-pass strict envelope validation: a malformed sibling signature
        // rejects the entire envelope even when placed after a valid one.
        let validSigEntry = try XCTUnwrap(envelope.signatures.first)
        let malformedSigEntry = PrimerSignatureEntry(
            algorithm: "rsa",
            keyId: "bad key!",
            signedAt: "2026-12-14T12:00:00Z",
            signature: "not-base64"
        )
        XCTAssertNil(
            PrimerBundleSignatureVerifier.verifyManifestSignature(
                manifestBytes: signedManifestBytes,
                envelope: PrimerSignatureEnvelope(
                    manifestSha256: envelope.manifestSha256,
                    signatures: [validSigEntry, malformedSigEntry]
                ),
                pinnedKeys: Self.testDevTrustRoots
            )
        )
        let envelopeWithUnknownKey = """
        {"schema":"nux.signature.v1","manifestSha256":"\(envelope.manifestSha256)","signatures":[\(String(decoding: try JSONEncoder().encode(validSigEntry), as: UTF8.self))],"unexpected":true}
        """
        XCTAssertThrowsError(
            try JSONDecoder().decode(PrimerSignatureEnvelope.self, from: Data(envelopeWithUnknownKey.utf8))
        )

        // Production trust roots MUST reject a dev-signed manifest (fail closed).
        XCTAssertNil(
            PrimerPublication(
                syncEntry: decoded,
                defaultEnvironment: "live",
                trustedKeys: PrimerTrustRoots.keys(for: .production)
            )
        )

        // Tampered manifest bytes MUST fail closed.
        var tamperedBytes = signedManifestBytes
        tamperedBytes[0] ^= 0x20
        let tamperedEntry = SyncPublishedExperience(
            experience: "exp_signed",
            version: "ver_1",
            manifestBytesBase64: tamperedBytes.base64EncodedString(),
            signature: envelope
        )
        XCTAssertNil(
            PrimerPublication(
                syncEntry: tamperedEntry,
                defaultEnvironment: "live",
                trustedKeys: Self.testDevTrustRoots
            )
        )

        // Whitespace-padded Base64 and oversized payloads fail closed.
        let paddedEntry = SyncPublishedExperience(
            experience: "exp_signed",
            version: "ver_1",
            manifestBytesBase64: " \(signedManifestBytes.base64EncodedString()) ",
            signature: envelope
        )
        XCTAssertNil(
            PrimerPublication(
                syncEntry: paddedEntry,
                defaultEnvironment: "live",
                trustedKeys: Self.testDevTrustRoots
            )
        )
        XCTAssertNil(
            PrimerBundleSignatureVerifier.decodeBase64Strict(
                String(repeating: "A", count: 1_400_000),
                maxDecodedBytes: PrimerBundleSignatureVerifier.maxManifestBytes
            )
        )
        let oversizedSignedAtEnvelope = PrimerSignatureEnvelope(
            manifestSha256: envelope.manifestSha256,
            signatures: [
                PrimerSignatureEntry(
                    keyId: Self.testOnlyDevKeyId,
                    signedAt: String(repeating: "2", count: 65),
                    signature: rawSignature.base64EncodedString()
                ),
            ]
        )
        XCTAssertNil(
            PrimerBundleSignatureVerifier.verifyManifestSignature(
                manifestBytes: signedManifestBytes,
                envelope: oversizedSignedAtEnvelope,
                pinnedKeys: Self.testDevTrustRoots
            )
        )

        // Wire JSON missing `manifestBytesBase64` or `signature` fails decoding
        // and sets `SyncPublished.hasDroppedEntries = true`.
        let mixedWireJSON = """
        {
            "tag": "pub_mixed",
            "experiences": [
                \(String(decoding: encoded, as: UTF8.self)),
                {"experience": "exp_unsigned", "version": "ver_1", "manifest": {"schema": "nuxie.nux-publication.v1", "plan": {"key": "p", "sha256": "\(planHash)", "sizeBytes": 1}, "assets": []}},
                {"experience": "exp_partial", "version": "ver_1", "manifestBytesBase64": "\(signedManifestBytes.base64EncodedString())"}
            ],
            "counted_events": ["ev_1"]
        }
        """
        let decodedPublished = try JSONDecoder().decode(SyncPublished.self, from: Data(mixedWireJSON.utf8))
        XCTAssertEqual(decodedPublished.experiences.count, 1)
        XCTAssertEqual(decodedPublished.experiences.first?.experience, "exp_signed")
        XCTAssertTrue(decodedPublished.hasDroppedEntries)
    }

    func testSyncStoreFiltersUnverifiedPublicationsClearsIncompleteTagAndRevalidatesOnTrustRotation() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sync-store-ed25519-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("sync.db")

        let planHash = String(repeating: "d", count: 64)
        let manifestBytes = Data(
            "{\"assets\":[],\"experienceId\":\"exp_valid\",\"experienceVersionId\":\"ver_1\",\"plan\":{\"key\":\"nux/plan.bin\",\"sha256\":\"\(planHash)\",\"sizeBytes\":32},\"schema\":\"nuxie.nux-publication.v1\"}".utf8
        )
        let signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Self.devSeed)
        let payload = PrimerBundleSignatureVerifier.buildSigningPayload(manifestBytes: manifestBytes)
        let sig = try signingKey.signature(for: payload)
        let validEntry = SyncPublishedExperience(
            experience: "exp_valid",
            version: "ver_1",
            manifestBytesBase64: manifestBytes.base64EncodedString(),
            signature: PrimerSignatureEnvelope(
                manifestSha256: PrimerBundleSignatureVerifier.sha256Hex(manifestBytes),
                signatures: [
                    PrimerSignatureEntry(
                        keyId: Self.testOnlyDevKeyId,
                        signedAt: "2026-12-14T12:00:00Z",
                        signature: sig.base64EncodedString()
                    ),
                ]
            )
        )
        var badBytes = manifestBytes
        badBytes[0] ^= 0x01
        let badEntry = SyncPublishedExperience(
            experience: "exp_tampered",
            version: "ver_1",
            manifestBytesBase64: badBytes.base64EncodedString(),
            signature: validEntry.signature
        )

        let devStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_1",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        let installId = await devStore.installState().installId

        // 1. Mixed catalog keeps verified sibling, drops tampered sibling, and suppresses tag/ETag.
        let mixed = SyncPublished(tag: "tag-1", experiences: [validEntry, badEntry], countedEvents: ["ev"])
        let afterMixed = try await devStore.applyPublished(mixed, etag: "\"tag-1\"", installId: installId)
        XCTAssertEqual(afterMixed.published?.experiences.map(\.experience), ["exp_valid"])
        XCTAssertEqual(afterMixed.published?.hasDroppedEntries, true)
        XCTAssertNil(afterMixed.publishedTag)
        XCTAssertNil(afterMixed.publishedETag)

        // 2. Clean catalog preserves tag/ETag.
        let clean = SyncPublished(tag: "tag-1", experiences: [validEntry], countedEvents: ["ev"])
        let afterClean = try await devStore.applyPublished(clean, etag: "\"tag-1\"", installId: installId)
        XCTAssertEqual(afterClean.published?.experiences.map(\.experience), ["exp_valid"])
        XCTAssertEqual(afterClean.published?.hasDroppedEntries, false)
        XCTAssertEqual(afterClean.publishedTag, "tag-1")
        XCTAssertEqual(afterClean.publishedETag, "\"tag-1\"")
        await devStore.close()

        // 3. Reopening with the same trust roots fast-verifies cached publications synchronously
        // during setup so Frame 0 receives the verified catalog and validators immediately.
        let warmDevStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_1",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        XCTAssertEqual(warmDevStore.initialSynchronousState.published?.experiences.map(\.experience), ["exp_valid"])
        XCTAssertEqual(warmDevStore.initialSynchronousState.publishedTag, "tag-1")
        XCTAssertEqual(warmDevStore.initialSynchronousState.publishedETag, "\"tag-1\"")
        XCTAssertNotNil(warmDevStore.initialSynchronousState.published?.verifiedCatalog)
        let warmHydrated = await warmDevStore.snapshot()
        XCTAssertEqual(warmHydrated.published?.experiences.map(\.experience), ["exp_valid"])
        XCTAssertEqual(warmHydrated.publishedTag, "tag-1")
        await warmDevStore.close()

        // 4. Reopening the same DB with production trust roots fails closed synchronously
        // during setup: dev-signed entries are dropped, validators cleared, and cached disks preserved.
        let prodStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_1",
            publicationTrustRoots: PrimerTrustRoots.keys(for: .production)
        )
        XCTAssertEqual(prodStore.initialSynchronousState.published?.experiences, [])
        XCTAssertEqual(prodStore.initialSynchronousState.published?.hasDroppedEntries, true)
        XCTAssertNil(prodStore.initialSynchronousState.publishedTag)
        XCTAssertNil(prodStore.initialSynchronousState.publishedETag)
        XCTAssertTrue(prodStore.initialSynchronousState.preserveCachedDisksUntilSync)
        let hydrated = await prodStore.snapshot()
        XCTAssertEqual(hydrated.published?.experiences, [])
        XCTAssertEqual(hydrated.published?.hasDroppedEntries, true)
        XCTAssertNil(hydrated.publishedTag)
        XCTAssertNil(hydrated.publishedETag)
        await prodStore.close()
    }

    func testStartupFetchPublishedSkipsEdgeOnceSyncRepairsCatalog() async throws {
        actor MockRepairApi: NuxieSyncApiProtocol {
            nonisolated let apiKey = "pk_test_repair"
            nonisolated let baseURL = URL(string: "https://sdk.nuxie.dev")!
            let repairedPublished: SyncPublished
            let staleEdgePublished: SyncPublished
            var edgeFetchCount = 0

            init(repaired: SyncPublished, staleEdge: SyncPublished) {
                self.repairedPublished = repaired
                self.staleEdgePublished = staleEdge
            }

            func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
                SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 1,
                    published: repairedPublished
                )
            }

            func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
                SyncEventsBatchResponse(accepted: request.events.count, now: Date())
            }

            func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
                SyncPurchaseResponse(now: Date())
            }

            func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
                throw NuxieSyncApiError.notFound(message: "unused")
            }

            func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
                SyncCallResponse(now: Date(), asked: "", statusCode: 200)
            }

            func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
                edgeFetchCount += 1
                return .modified(staleEdgePublished, etag: "\"\(staleEdgePublished.tag)\"")
            }

            func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
                SyncWaitResponse(changed: false)
            }
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sync-repair-order-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let planHash = String(repeating: "e", count: 64)
        let manifestBytes = Data(
            "{\"assets\":[],\"experienceId\":\"exp_repaired\",\"experienceVersionId\":\"ver_2\",\"plan\":{\"key\":\"nux/plan.bin\",\"sha256\":\"\(planHash)\",\"sizeBytes\":32},\"schema\":\"nuxie.nux-publication.v1\"}".utf8
        )
        let signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Self.devSeed)
        let sig = try signingKey.signature(for: PrimerBundleSignatureVerifier.buildSigningPayload(manifestBytes: manifestBytes))
        let validEntry = SyncPublishedExperience(
            experience: "exp_repaired",
            version: "ver_2",
            manifestBytesBase64: manifestBytes.base64EncodedString(),
            signature: PrimerSignatureEnvelope(
                manifestSha256: PrimerBundleSignatureVerifier.sha256Hex(manifestBytes),
                signatures: [
                    PrimerSignatureEntry(
                        keyId: Self.testOnlyDevKeyId,
                        signedAt: "2026-12-14T12:00:00Z",
                        signature: sig.base64EncodedString()
                    ),
                ]
            )
        )
        let partialFromSync = SyncPublished(tag: "tag-repaired", experiences: [validEntry], hasDroppedEntries: true)
        let staleEdge = SyncPublished(tag: "tag-stale", experiences: [])
        let api = MockRepairApi(repaired: partialFromSync, staleEdge: staleEdge)
        let store = try SyncStore(
            databaseURL: dir.appendingPathComponent("sync.db"),
            initialDistinctId: "anon_repair",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        let coordinator = SyncCoordinator(api: api, store: store)

        // Fresh install: `/v1/sync` lands first and installs a newer (even partial) catalog.
        let afterSync = try await coordinator.sync()
        XCTAssertEqual(afterSync.published?.experiences.map(\.experience), ["exp_repaired"])
        XCTAssertEqual(afterSync.published?.hasDroppedEntries, true)

        // Queued startup Edge fetch (`onlyIfEmpty: true`) must see `state.published?.hasUsableCatalog == true`
        // and skip the Edge GET instead of overwriting `/v1/sync`'s newer catalog.
        let afterStartupEdge = try await coordinator.fetchPublished(onlyIfEmpty: true)
        let edgeFetches = await api.edgeFetchCount
        XCTAssertEqual(edgeFetches, 0)
        XCTAssertEqual(afterStartupEdge?.tag, "tag-repaired")
        XCTAssertEqual(afterStartupEdge?.experiences.map(\.experience), ["exp_repaired"])
        XCTAssertEqual(
            afterStartupEdge?.verifiedCatalog?.matches(
                defaultEnvironment: "live",
                trustRoots: Self.testDevTrustRoots
            ),
            true
        )
        XCTAssertEqual(afterStartupEdge?.verifiedCatalog?.publications.map(\.experienceId), ["exp_repaired"])

        // When verification drops EVERY row (`experiences.isEmpty && hasDroppedEntries`),
        // `hasUsableCatalog` is `false` so startup Edge fetch is allowed to repair from Edge,
        // while preserving sync's `countedEvents` and keeping the recovered catalog provisional.
        let emptyDropped = SyncPublished(
            tag: "tag-all-dropped",
            experiences: [],
            countedEvents: ["sync_counted_event"],
            hasDroppedEntries: true
        )
        let repairedEdge = SyncPublished(
            tag: "tag-edge-good",
            experiences: [validEntry],
            countedEvents: ["edge_counted_event"]
        )
        let repairApi = MockRepairApi(repaired: emptyDropped, staleEdge: repairedEdge)
        let repairStore = try SyncStore(
            databaseURL: dir.appendingPathComponent("sync-all-dropped.db"),
            initialDistinctId: "anon_all_dropped",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        let repairCoordinator = SyncCoordinator(api: repairApi, store: repairStore)
        let afterAllDroppedSync = try await repairCoordinator.sync()
        XCTAssertEqual(afterAllDroppedSync.published?.experiences.isEmpty, true)
        XCTAssertEqual(afterAllDroppedSync.published?.hasDroppedEntries, true)
        XCTAssertEqual(afterAllDroppedSync.published?.hasUsableCatalog, false)
        let afterRepairEdge = try await repairCoordinator.fetchPublished(onlyIfEmpty: true)
        let repairEdgeFetches = await repairApi.edgeFetchCount
        XCTAssertEqual(repairEdgeFetches, 1)
        XCTAssertEqual(afterRepairEdge?.tag, "tag-edge-good")
        XCTAssertEqual(afterRepairEdge?.experiences.map(\.experience), ["exp_repaired"])
        // Edge fallback over a dropped-rows catalog stays provisional (`hasDroppedEntries == true`,
        // `isProvisional == true`, no cached ETag) and preserves sync `countedEvents` so events
        // counted by sync stay queued for `/v1/sync` even after `/v1/events` acknowledges them.
        XCTAssertEqual(afterRepairEdge?.hasDroppedEntries, true)
        XCTAssertEqual(afterRepairEdge?.isProvisional, true)
        XCTAssertEqual(afterRepairEdge?.countedEvents, ["sync_counted_event", "edge_counted_event"])
        let repairSnapshot = await repairStore.snapshot()
        XCTAssertNil(repairSnapshot.publishedETag)
        let repairInstall = await repairStore.installState()
        let eventSeq = try await repairStore.enqueueTrackedEvent(
            id: UUID().uuidString.lowercased(),
            name: "sync_counted_event",
            at: Date()
        )
        try await repairStore.acknowledgeEdgeEvents(sequences: [eventSeq], installId: repairInstall.installId)
        let pendingSyncAfterEdgeAck = try await repairStore.pendingSyncItemCount()
        XCTAssertEqual(pendingSyncAfterEdgeAck, 1)

        // A stale empty Edge fallback MUST NOT overwrite an incomplete catalog with a
        // complete-empty one (which would otherwise authorize cache/session pruning).
        let staleEmptyEdge = SyncPublished(tag: "tag-edge-empty", experiences: [], hasDroppedEntries: false)
        let staleEdgeApi = MockRepairApi(repaired: emptyDropped, staleEdge: staleEmptyEdge)
        let staleEdgeStore = try SyncStore(
            databaseURL: dir.appendingPathComponent("sync-stale-empty-edge.db"),
            initialDistinctId: "anon_stale_empty",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        let staleEdgeCoordinator = SyncCoordinator(api: staleEdgeApi, store: staleEdgeStore)
        _ = try await staleEdgeCoordinator.sync()
        let afterStaleEmptyEdge = try await staleEdgeCoordinator.fetchPublished(onlyIfEmpty: true)
        let staleEdgeFetches = await staleEdgeApi.edgeFetchCount
        XCTAssertEqual(staleEdgeFetches, 1)
        XCTAssertEqual(afterStaleEmptyEdge?.hasDroppedEntries, true)
        XCTAssertEqual(afterStaleEmptyEdge?.experiences.isEmpty, true)
        let persistedAfterStale = await staleEdgeStore.snapshot()
        XCTAssertEqual(persistedAfterStale.published?.hasDroppedEntries, true)
        XCTAssertNil(persistedAfterStale.publishedETag)
        await staleEdgeStore.close()

        // Complete empty catalog (`experiences.isEmpty && !hasDroppedEntries`) IS usable and skips Edge.
        let completeEmpty = SyncPublished(tag: "tag-empty-ok", experiences: [], hasDroppedEntries: false)
        XCTAssertTrue(completeEmpty.hasUsableCatalog)

        // Stalled startup Edge GET (`onlyIfEmpty: true`) runs off the serialized sync lane
        // so `/v1/sync` completes immediately and discards the stale Edge response on return.
        actor StalledEdgeApi: NuxieSyncApiProtocol {
            let apiKey = "pk_test_stalled_edge"
            let baseURL = URL(string: "https://sdk.nuxie.dev")!
            let syncPublished: SyncPublished
            let edgePublished: SyncPublished
            private var edgeEnteredContinuation: CheckedContinuation<Void, Never>?
            private var edgeReleaseContinuation: CheckedContinuation<Void, Never>?
            private var edgeEntered = false
            private var edgeReleased = false

            init(syncPublished: SyncPublished, edgePublished: SyncPublished) {
                self.syncPublished = syncPublished
                self.edgePublished = edgePublished
            }

            func waitForEdgeStart() async {
                if edgeEntered { return }
                await withCheckedContinuation { cont in
                    edgeEnteredContinuation = cont
                }
            }

            func releaseEdge() {
                edgeReleased = true
                edgeReleaseContinuation?.resume()
                edgeReleaseContinuation = nil
            }

            func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
                SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 2,
                    published: syncPublished
                )
            }

            func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
                SyncEventsBatchResponse(accepted: request.events.count, now: Date())
            }

            func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
                SyncPurchaseResponse(now: Date())
            }

            func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
                throw NuxieSyncApiError.notFound(message: "unused")
            }

            func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
                SyncCallResponse(now: Date(), asked: "", statusCode: 200)
            }

            func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
                edgeEntered = true
                edgeEnteredContinuation?.resume()
                edgeEnteredContinuation = nil
                if !edgeReleased {
                    await withCheckedContinuation { cont in
                        edgeReleaseContinuation = cont
                    }
                }
                return .modified(edgePublished, etag: "\"\(edgePublished.tag)\"")
            }

            func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
                SyncWaitResponse(changed: false)
            }
        }

        let stalledApi = StalledEdgeApi(
            syncPublished: SyncPublished(tag: "tag-sync-wins", experiences: [validEntry]),
            edgePublished: SyncPublished(tag: "tag-edge-stale", experiences: [])
        )
        let stalledStore = try SyncStore(
            databaseURL: dir.appendingPathComponent("sync-stalled-edge.db"),
            initialDistinctId: "anon_stalled",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        let stalledCoordinator = SyncCoordinator(api: stalledApi, store: stalledStore)
        let edgeTask = Task { try await stalledCoordinator.fetchPublished(onlyIfEmpty: true) }
        await stalledApi.waitForEdgeStart()

        // `/v1/sync` must complete without waiting on the stalled Edge GET.
        let syncResult = try await stalledCoordinator.sync()
        XCTAssertEqual(syncResult.published?.tag, "tag-sync-wins")
        XCTAssertEqual(syncResult.published?.experiences.map(\.experience), ["exp_repaired"])

        await stalledApi.releaseEdge()
        let edgeAfterRelease = try await edgeTask.value
        XCTAssertEqual(edgeAfterRelease?.tag, "tag-sync-wins")
        let finalStalledSnap = await stalledStore.snapshot()
        XCTAssertEqual(finalStalledSnap.published?.tag, "tag-sync-wins")
        XCTAssertEqual(finalStalledSnap.published?.experiences.map(\.experience), ["exp_repaired"])
        await stalledStore.close()

        // Reverse race: slow origin `/v1/sync` holds the serialized lane while fast Edge
        // warms experiences immediately BEFORE `/v1/sync` completes, then `/v1/sync` upgrades cleanly.
        actor SlowSyncApi: NuxieSyncApiProtocol {
            let apiKey = "pk_test_slow_sync"
            let baseURL = URL(string: "https://sdk.nuxie.dev")!
            let syncPublished: SyncPublished
            let edgePublished: SyncPublished
            private var syncEnteredContinuation: CheckedContinuation<Void, Never>?
            private var syncReleaseContinuation: CheckedContinuation<Void, Never>?
            private var syncEntered = false
            private var syncReleased = false

            init(syncPublished: SyncPublished, edgePublished: SyncPublished) {
                self.syncPublished = syncPublished
                self.edgePublished = edgePublished
            }

            func waitForSyncStart() async {
                if syncEntered { return }
                await withCheckedContinuation { cont in
                    syncEnteredContinuation = cont
                }
            }

            func releaseSync() {
                syncReleased = true
                syncReleaseContinuation?.resume()
                syncReleaseContinuation = nil
            }

            func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
                syncEntered = true
                syncEnteredContinuation?.resume()
                syncEnteredContinuation = nil
                if !syncReleased {
                    await withCheckedContinuation { cont in
                        syncReleaseContinuation = cont
                    }
                }
                return SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 3,
                    published: syncPublished
                )
            }

            func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
                SyncEventsBatchResponse(accepted: request.events.count, now: Date())
            }

            func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
                SyncPurchaseResponse(now: Date())
            }

            func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
                throw NuxieSyncApiError.notFound(message: "unused")
            }

            func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
                SyncCallResponse(now: Date(), asked: "", statusCode: 200)
            }

            func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
                .modified(edgePublished, etag: "\"\(edgePublished.tag)\"")
            }

            func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
                SyncWaitResponse(changed: false)
            }
        }

        let slowSyncApi = SlowSyncApi(
            syncPublished: SyncPublished(tag: "tag-origin-authoritative", experiences: [validEntry]),
            edgePublished: SyncPublished(tag: "tag-edge-fast", experiences: [validEntry])
        )
        let slowSyncStore = try SyncStore(
            databaseURL: dir.appendingPathComponent("sync-slow-origin.db"),
            initialDistinctId: "anon_slow_sync",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        let slowSyncCoordinator = SyncCoordinator(api: slowSyncApi, store: slowSyncStore)
        let syncTask = Task { try await slowSyncCoordinator.sync() }
        await slowSyncApi.waitForSyncStart()

        // Fast Edge must commit and warm experiences immediately while `/v1/sync` is still blocked.
        let fastEdgeResult = try await slowSyncCoordinator.fetchPublished(onlyIfEmpty: true)
        XCTAssertEqual(fastEdgeResult?.tag, "tag-edge-fast")
        XCTAssertEqual(fastEdgeResult?.experiences.map(\.experience), ["exp_repaired"])

        await slowSyncApi.releaseSync()
        let authoritativeSync = try await syncTask.value
        XCTAssertEqual(authoritativeSync.published?.tag, "tag-origin-authoritative")
        await slowSyncStore.close()

        // Concurrent bootstrap race: `drainEdgeEvents` starts `/v1/published` first, then
        // off-lane `fetchPublished(onlyIfEmpty: true)` finishes first with a valid catalog,
        // and the slower drain Edge response returns a stale empty catalog — the slower drain
        // MUST NOT overwrite the valid catalog installed by the startup fetch.
        actor ReversedDrainEdgeApi: NuxieSyncApiProtocol {
            let apiKey = "pk_test_reversed_drain"
            let baseURL = URL(string: "https://sdk.nuxie.dev")!
            let validPublished: SyncPublished
            let staleEmpty: SyncPublished
            private var callCount = 0
            private var firstEntered = false
            private var firstEnteredCont: CheckedContinuation<Void, Never>?
            private var firstReleaseCont: CheckedContinuation<Void, Never>?
            private var firstReleased = false

            init(validPublished: SyncPublished, staleEmpty: SyncPublished) {
                self.validPublished = validPublished
                self.staleEmpty = staleEmpty
            }

            func waitForFirstFetch() async {
                if firstEntered { return }
                await withCheckedContinuation { cont in
                    firstEnteredCont = cont
                }
            }

            func releaseFirstFetch() {
                firstReleased = true
                firstReleaseCont?.resume()
                firstReleaseCont = nil
            }

            func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
                SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 1,
                    published: validPublished
                )
            }

            func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
                SyncEventsBatchResponse(accepted: request.events.count, now: Date())
            }

            func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
                SyncPurchaseResponse(now: Date())
            }

            func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
                throw NuxieSyncApiError.notFound(message: "unused")
            }

            func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
                SyncCallResponse(now: Date(), asked: "", statusCode: 200)
            }

            func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
                callCount += 1
                if callCount == 1 {
                    firstEntered = true
                    firstEnteredCont?.resume()
                    firstEnteredCont = nil
                    if !firstReleased {
                        await withCheckedContinuation { cont in
                            firstReleaseCont = cont
                        }
                    }
                    return .modified(staleEmpty, etag: "\"tag-stale-empty\"")
                }
                return .modified(validPublished, etag: "\"\(validPublished.tag)\"")
            }

            func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
                SyncWaitResponse(changed: false)
            }
        }

        let reversedApi = ReversedDrainEdgeApi(
            validPublished: SyncPublished(tag: "tag-startup-valid", experiences: [validEntry], countedEvents: ["ev_counted"]),
            staleEmpty: SyncPublished(tag: "tag-stale-empty", experiences: [])
        )
        let reversedStore = try SyncStore(
            databaseURL: dir.appendingPathComponent("sync-reversed-drain.db"),
            initialDistinctId: "anon_reversed",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        let reversedCoordinator = SyncCoordinator(api: reversedApi, store: reversedStore)
        _ = try await reversedCoordinator.trackEvent(name: "ev_counted")
        let drainTask = Task { try await reversedCoordinator.flushEvents() }
        await reversedApi.waitForFirstFetch()

        // Second fetch (off-lane startup fetch) finishes FIRST with valid catalog.
        let startupResult = try await reversedCoordinator.fetchPublished(onlyIfEmpty: true)
        XCTAssertEqual(startupResult?.tag, "tag-startup-valid")

        // Now release slower drain Edge fetch returning stale empty catalog.
        await reversedApi.releaseFirstFetch()
        _ = try await drainTask.value
        let afterReversedDrain = await reversedStore.snapshot()
        XCTAssertEqual(afterReversedDrain.published?.tag, "tag-startup-valid")
        XCTAssertEqual(afterReversedDrain.published?.experiences.map(\.experience), ["exp_repaired"])

        // Same-tag partial `/v1/sync` (dropping every row) preserves already-verified
        // Edge rows for that tag while keeping `hasDroppedEntries == true` and
        // withholding validators until a complete catalog arrives.
        let sameTagDropped = SyncPublished(
            tag: "tag-startup-valid",
            experiences: [],
            countedEvents: ["ev_counted"],
            hasDroppedEntries: true
        )
        _ = try await reversedStore.applySyncResponseAndAcknowledge(
            SyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_reversed",
                heard: Date(),
                revision: 2,
                published: sameTagDropped
            ),
            installId: (await reversedStore.installState()).installId,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        )
        let afterSameTagPartialSync = await reversedStore.snapshot()
        XCTAssertEqual(afterSameTagPartialSync.published?.experiences.map(\.experience), ["exp_repaired"])
        XCTAssertEqual(afterSameTagPartialSync.published?.hasDroppedEntries, true)
        XCTAssertNil(afterSameTagPartialSync.publishedETag)
        await reversedStore.close()

        // Unconfirmed empty Edge response (`revision == nil`, empty experiences & countedEvents)
        // MUST be upgradeable by a fresher Edge response carrying verified entries & countedEvents.
        let upgradeStore = try SyncStore(
            databaseURL: dir.appendingPathComponent("sync-edge-empty-upgrade.db"),
            initialDistinctId: "anon_upgrade",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        let upgradeInstall = await upgradeStore.installState().installId
        let firstEmpty = try await upgradeStore.applyPublishedIfEmpty(
            SyncPublished(tag: "tag-empty-edge", experiences: [], countedEvents: []),
            etag: "\"tag-empty-edge\"",
            installId: upgradeInstall
        )
        XCTAssertTrue(firstEmpty.didApply)
        let secondPopulated = try await upgradeStore.applyPublishedIfEmpty(
            SyncPublished(tag: "tag-populated-edge", experiences: [validEntry], countedEvents: ["ev_counted"]),
            etag: "\"tag-populated-edge\"",
            installId: upgradeInstall
        )
        XCTAssertTrue(secondPopulated.didApply)
        XCTAssertEqual(secondPopulated.snapshot.published?.experiences.map(\.experience), ["exp_repaired"])
        XCTAssertEqual(secondPopulated.snapshot.published?.countedEvents, ["ev_counted"])

        // When a racing Edge fetch arrives after a usable Edge catalog is already installed
        // (`!isFromOrigin`), keep the installed experiences/tag while atomically unioning
        // newly counted event names AND promoting pending Edge events before Edge ack.
        let newlyCountedSeq = try await upgradeStore.enqueueTrackedEvent(
            id: UUID().uuidString.lowercased(),
            name: "ev_newly_counted",
            at: Date()
        )
        let racingNewCounted = try await upgradeStore.applyPublishedIfEmpty(
            SyncPublished(tag: "tag-newer-counted", experiences: [], countedEvents: ["ev_counted", "ev_newly_counted"]),
            etag: "\"tag-newer-counted\"",
            installId: upgradeInstall
        )
        XCTAssertTrue(racingNewCounted.didApply)
        XCTAssertEqual(racingNewCounted.snapshot.published?.tag, "tag-populated-edge")
        XCTAssertEqual(racingNewCounted.snapshot.published?.experiences.map(\.experience), ["exp_repaired"])
        XCTAssertEqual(racingNewCounted.snapshot.published?.countedEvents, ["ev_counted", "ev_newly_counted"])
        XCTAssertEqual(racingNewCounted.snapshot.published?.isProvisional, true)
        XCTAssertEqual(racingNewCounted.snapshot.published?.hasDroppedEntries, true)
        XCTAssertNil(racingNewCounted.snapshot.publishedTag)
        XCTAssertNil(racingNewCounted.snapshot.publishedETag)
        try await upgradeStore.acknowledgeEdgeEvents(sequences: [newlyCountedSeq], installId: upgradeInstall)
        let promotedPendingSync = try await upgradeStore.pendingSyncItemCount()
        XCTAssertEqual(promotedPendingSync, 1)

        // When `/v1/sync` receives our Edge tag and omits `published` because the empty
        // catalog is unchanged on origin, `isFromOrigin` flips to `true` so a delayed Edge
        // response cannot overwrite the origin-confirmed empty catalog.
        let originConfirmStore = try SyncStore(
            databaseURL: dir.appendingPathComponent("sync-origin-confirm-tag.db"),
            initialDistinctId: "anon_origin_confirm",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        let originConfirmInstall = await originConfirmStore.installState().installId
        _ = try await originConfirmStore.applyPublishedIfEmpty(
            SyncPublished(tag: "tag-edge-empty-match", experiences: [], countedEvents: []),
            etag: "\"tag-edge-empty-match\"",
            installId: originConfirmInstall
        )
        _ = try await originConfirmStore.applySyncResponseAndAcknowledge(
            SyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_origin_confirm",
                heard: Date(),
                revision: 1,
                published: nil
            ),
            installId: originConfirmInstall,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: "tag-edge-empty-match",
            wasOpen: true
        )
        let confirmedSnap = await originConfirmStore.snapshot()
        XCTAssertEqual(confirmedSnap.published?.isFromOrigin, true)
        let blockedDelayedEdge = try await originConfirmStore.applyPublishedIfEmpty(
            SyncPublished(tag: "tag-stale-nonempty", experiences: [validEntry]),
            etag: "\"tag-stale-nonempty\"",
            installId: originConfirmInstall
        )
        XCTAssertFalse(blockedDelayedEdge.didApply)
        XCTAssertEqual(blockedDelayedEdge.snapshot.published?.experiences.isEmpty, true)
        await originConfirmStore.close()

        // Same-tag partial `/v1/sync` dropping A while keeping B MUST preserve [A, B] order.
        let manifestBytesB = Data(
            "{\"assets\":[],\"experienceId\":\"exp_second\",\"experienceVersionId\":\"ver_2\",\"plan\":{\"key\":\"nux/plan_b.bin\",\"sha256\":\"\(planHash)\",\"sizeBytes\":32},\"schema\":\"nuxie.nux-publication.v1\"}".utf8
        )
        let sigB = try signingKey.signature(for: PrimerBundleSignatureVerifier.buildSigningPayload(manifestBytes: manifestBytesB))
        let validEntryB = SyncPublishedExperience(
            experience: "exp_second",
            version: "ver_2",
            manifestBytesBase64: manifestBytesB.base64EncodedString(),
            signature: PrimerSignatureEnvelope(
                manifestSha256: PrimerBundleSignatureVerifier.sha256Hex(manifestBytesB),
                signatures: [
                    PrimerSignatureEntry(
                        keyId: Self.testOnlyDevKeyId,
                        signedAt: "2026-12-14T12:00:00Z",
                        signature: sigB.base64EncodedString()
                    ),
                ]
            )
        )
        let orderStore = try SyncStore(
            databaseURL: dir.appendingPathComponent("sync-order-origin.db"),
            initialDistinctId: "anon_order",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        let orderInstall = await orderStore.installState().installId
        _ = try await orderStore.applyPublishedIfEmpty(
            SyncPublished(tag: "tag-ab", experiences: [validEntry, validEntryB]),
            etag: "\"tag-ab\"",
            installId: orderInstall
        )
        _ = try await orderStore.applySyncResponseAndAcknowledge(
            SyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_order",
                heard: Date(),
                revision: 1,
                published: SyncPublished(tag: "tag-ab", experiences: [validEntryB], hasDroppedEntries: true)
            ),
            installId: orderInstall,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        )
        let preservedOrder = await orderStore.snapshot()
        XCTAssertEqual(preservedOrder.published?.experiences.map(\.experience), ["exp_repaired", "exp_second"])

        // Origin-confirmed empty catalog (`isFromOrigin == true`) MUST NOT be overwritten
        // by delayed Edge even if a `409` gap clears person-scoped `revision`.
        _ = try await orderStore.applySyncResponseAndAcknowledge(
            SyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_order",
                heard: Date(),
                revision: 2,
                published: SyncPublished(tag: "tag-origin-empty", experiences: [], countedEvents: [])
            ),
            installId: orderInstall,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        )
        _ = try await orderStore.enqueueSyncItem(.identify(id: "user_after_gap"))
        _ = try await orderStore.prepareSyncBatch(limit: 10, maxBytes: 1_000_000)
        _ = try await orderStore.acknowledgeGap(through: 1, installId: orderInstall)
        let afterGap = await orderStore.snapshot()
        XCTAssertNil(afterGap.revision)
        XCTAssertEqual(afterGap.published?.isFromOrigin, true)
        let delayedEdgeOverOriginEmpty = try await orderStore.applyPublishedIfEmpty(
            SyncPublished(tag: "tag-stale-edge", experiences: [validEntry]),
            etag: "\"tag-stale-edge\"",
            installId: orderInstall
        )
        XCTAssertFalse(delayedEdgeOverOriginEmpty.didApply)
        XCTAssertEqual(delayedEdgeOverOriginEmpty.snapshot.published?.experiences.isEmpty, true)
        await orderStore.close()

        // Off-curve R (`y = 2`, which has no square root mod p) in a sibling signature
        // MUST reject the entire envelope during Pass 1 even when paired with a valid signature.
        var offCurveSig = Data(count: 64)
        offCurveSig[0] = 2
        XCTAssertFalse(PrimerBundleSignatureVerifier.isCanonicalNonSmallOrderPoint(Data(offCurveSig.prefix(32))))
        let validSigEntry = validEntry.signature.signatures[0]
        let offCurveSibling = PrimerSignatureEntry(
            algorithm: "ed25519",
            keyId: "other-key",
            signedAt: "2026-12-14T12:00:00Z",
            signature: offCurveSig.base64EncodedString()
        )
        let offCurveEnvelope = PrimerSignatureEnvelope(
            manifestSha256: validEntry.signature.manifestSha256,
            signatures: [validSigEntry, offCurveSibling]
        )
        XCTAssertNil(
            PrimerBundleSignatureVerifier.verifyManifestSignature(
                manifestBytes: manifestBytes,
                envelope: offCurveEnvelope,
                pinnedKeys: Self.testDevTrustRoots
            )
        )

        // Duplicate verified rows for the same experience ID MUST NOT trap during
        // same-tag partial `/v1/sync` merge, and provisional Edge rows carried over
        // across a partial sync remain provisional until origin confirms.
        let dupProvisionalStore = try SyncStore(
            databaseURL: dir.appendingPathComponent("sync-dup-provisional.db"),
            initialDistinctId: "anon_dup_prov",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        let dupInstall = await dupProvisionalStore.installState().installId
        _ = try await dupProvisionalStore.applySyncResponseAndAcknowledge(
            SyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_dup_prov",
                heard: Date(),
                revision: 1,
                published: SyncPublished(tag: "tag-dup", experiences: [], hasDroppedEntries: true)
            ),
            installId: dupInstall,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        )
        let provEdge = try await dupProvisionalStore.applyPublishedIfEmpty(
            SyncPublished(tag: "tag-dup", experiences: [validEntry, validEntry], countedEvents: ["ev_counted"]),
            etag: "\"tag-dup\"",
            installId: dupInstall
        )
        XCTAssertTrue(provEdge.didApply)
        XCTAssertEqual(provEdge.snapshot.published?.isProvisional, true)
        _ = try await dupProvisionalStore.applySyncResponseAndAcknowledge(
            SyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_dup_prov",
                heard: Date(),
                revision: 2,
                published: SyncPublished(tag: "tag-dup", experiences: [], hasDroppedEntries: true)
            ),
            installId: dupInstall,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        )
        let afterDupMerge = await dupProvisionalStore.snapshot()
        XCTAssertEqual(afterDupMerge.published?.experiences.map(\.experience), ["exp_repaired"])
        XCTAssertEqual(afterDupMerge.published?.isProvisional, true)
        XCTAssertEqual(afterDupMerge.published?.hasDroppedEntries, true)
        await dupProvisionalStore.close()

        // Warm-cache recovery with unreadable `state_json` keeps `published == nil` so
        // Edge classification can still succeed during an origin outage while keeping
        // the resulting catalog provisional (`hasDroppedEntries == true, isProvisional == true`).
        let corruptDbURL = dir.appendingPathComponent("sync-corrupt-edge-classify.db")
        let seedStore = try SyncStore(
            databaseURL: corruptDbURL,
            initialDistinctId: "anon_corrupt",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        await seedStore.close()
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(corruptDbURL.path, &rawDB), SQLITE_OK)
        let dupStateSQL = "UPDATE install_meta SET state_json = CAST('{\"revision\":1,\"revision\":2}' AS BLOB) WHERE id = 1;"
        XCTAssertEqual(sqlite3_exec(rawDB, dupStateSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB)

        actor OriginDownEdgeClassifyApi: NuxieSyncApiProtocol {
            let apiKey = "pk_test_origin_down"
            let baseURL = URL(string: "https://sdk.nuxie.dev")!
            private(set) var edgeSentCount = 0

            func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
                throw NuxieSyncApiError.serviceUnavailable(retryAfter: 30, message: "origin down")
            }

            func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
                edgeSentCount += request.events.count
                return SyncEventsBatchResponse(accepted: request.events.count, now: Date())
            }

            func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
                SyncPurchaseResponse(now: Date())
            }

            func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
                throw NuxieSyncApiError.notFound(message: "unused")
            }

            func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
                SyncCallResponse(now: Date(), asked: "", statusCode: 200)
            }

            func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
                .modified(
                    SyncPublished(tag: "tag-edge-empty-counted", experiences: [], countedEvents: ["ev_counted"]),
                    etag: "\"tag-edge-empty-counted\""
                )
            }

            func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
                SyncWaitResponse(changed: false)
            }
        }

        let corruptStore = try SyncStore(
            databaseURL: corruptDbURL,
            initialDistinctId: "anon_corrupt",
            publicationTrustRoots: Self.testDevTrustRoots
        )
        let hydratedCorrupt = await corruptStore.snapshot()
        XCTAssertNil(hydratedCorrupt.published)
        XCTAssertTrue(hydratedCorrupt.preserveCachedDisksUntilSync)
        let originDownApi = OriginDownEdgeClassifyApi()
        let originDownCoord = SyncCoordinator(api: originDownApi, store: corruptStore)
        _ = try await originDownCoord.trackEvent(name: "ev_counted")
        _ = try await originDownCoord.trackEvent(name: "ev_uncounted")
        _ = try await originDownCoord.flushEvents()
        let edgeSent = await originDownApi.edgeSentCount
        XCTAssertEqual(edgeSent, 2)
        let pendingSyncAfterOutage = try await corruptStore.pendingSyncItemCount()
        XCTAssertEqual(pendingSyncAfterOutage, 1)
        let snapAfterEdgeClassify = await corruptStore.snapshot()
        XCTAssertEqual(snapAfterEdgeClassify.published?.hasDroppedEntries, true)
        XCTAssertEqual(snapAfterEdgeClassify.published?.isProvisional, true)
        XCTAssertNil(snapAfterEdgeClassify.publishedETag)
        await corruptStore.close()

        await upgradeStore.close()

        await repairStore.close()
        await store.close()
    }

    func testPrimerKeptFilesPartialPruningPreservesBaselineAndPrunesSupersededFetches() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("primer-partial-prune-\(UUID().uuidString)", isDirectory: true)
        let shaDir = dir.appendingPathComponent("sha256", isDirectory: true)
        try FileManager.default.createDirectory(at: shaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let baselineSharedHash = String(repeating: "1", count: 64)
        let baselineOmittedHash = String(repeating: "2", count: 64)
        let newV2Hash = String(repeating: "3", count: 64)
        let newV3Hash = String(repeating: "4", count: 64)
        for h in [baselineSharedHash, baselineOmittedHash] {
            try Data("preexisting".utf8).write(to: shaDir.appendingPathComponent(h))
        }

        let files = PrimerFiles(directory: dir, session: .shared)
        let kept = PrimerKeptFiles()

        // Enter partial mode: snapshots preexisting files into baseline (protecting shared assets).
        kept.namePartial([baselineSharedHash])
        await files.keep(kept)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shaDir.appendingPathComponent(baselineSharedHash).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: shaDir.appendingPathComponent(baselineOmittedHash).path))

        // Verified experience updates to v2 (drops baselineSharedHash, adds newV2Hash).
        try Data("v2".utf8).write(to: shaDir.appendingPathComponent(newV2Hash))
        kept.namePartial([newV2Hash])
        await files.keep(kept)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shaDir.appendingPathComponent(baselineSharedHash).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: shaDir.appendingPathComponent(baselineOmittedHash).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: shaDir.appendingPathComponent(newV2Hash).path))

        // Verified experience updates to v3 (supersedes newV2Hash): newV2Hash IS pruned, baseline stays protected.
        try Data("v3".utf8).write(to: shaDir.appendingPathComponent(newV3Hash))
        kept.namePartial([newV3Hash])
        await files.keep(kept)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shaDir.appendingPathComponent(baselineSharedHash).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: shaDir.appendingPathComponent(baselineOmittedHash).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shaDir.appendingPathComponent(newV2Hash).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: shaDir.appendingPathComponent(newV3Hash).path))

        // Complete catalog arrives: normal pruning removes unreferenced baseline files.
        kept.name([newV3Hash])
        await files.keep(kept)
        XCTAssertFalse(FileManager.default.fileExists(atPath: shaDir.appendingPathComponent(baselineSharedHash).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shaDir.appendingPathComponent(baselineOmittedHash).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: shaDir.appendingPathComponent(newV3Hash).path))

        // Starting partial mode BEFORE `sha256/` exists must record an empty baseline
        // so first-downloaded files are NOT captured into baseline and are pruned on v2.
        let freshDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("primer-partial-empty-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: freshDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: freshDir) }
        let freshShaDir = freshDir.appendingPathComponent("sha256", isDirectory: true)
        let freshFiles = PrimerFiles(directory: freshDir, session: .shared)
        let freshKept = PrimerKeptFiles()
        freshKept.namePartial([newV2Hash])
        await freshFiles.keep(freshKept)
        try FileManager.default.createDirectory(at: freshShaDir, withIntermediateDirectories: true)
        try Data("v1".utf8).write(to: freshShaDir.appendingPathComponent(newV2Hash))
        try Data("v2".utf8).write(to: freshShaDir.appendingPathComponent(newV3Hash))
        freshKept.namePartial([newV3Hash])
        await freshFiles.keep(freshKept)
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshShaDir.appendingPathComponent(newV2Hash).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshShaDir.appendingPathComponent(newV3Hash).path))
    }

    func testSharedPublishedExperienceAdmissionFixture() throws {
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/signing/published-experience-admission.json")
        let rawData = try Data(contentsOf: fixtureURL)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        XCTAssertEqual(root["suite"] as? String, "signing/published-experience-admission")
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)

        let devKeys = Self.testDevTrustRoots
        let prodKeys = PrimerTrustRoots.keys(for: .production)
        let decoder = JSONDecoder()

        for vector in cases {
            let name = try XCTUnwrap(vector["name"] as? String)
            let expectDecode = try XCTUnwrap(vector["expectDecode"] as? Bool, name)
            let expectDev = try XCTUnwrap(vector["expectAdmittedUnderDevelopment"] as? Bool, name)
            let expectProd = try XCTUnwrap(vector["expectAdmittedUnderProduction"] as? Bool, name)
            let entryObj = try XCTUnwrap(vector["entry"], name)
            let entryData = try JSONSerialization.data(withJSONObject: entryObj)

            let decoded = try? decoder.decode(SyncPublishedExperience.self, from: entryData)
            if !expectDecode {
                XCTAssertNil(decoded, "Expected wire decode rejection for \(name)")
                continue
            }
            let entry = try XCTUnwrap(decoded, "Expected wire decode success for \(name)")
            let devPub = PrimerPublication(
                syncEntry: entry,
                defaultEnvironment: "live",
                trustedKeys: devKeys
            )
            let prodPub = PrimerPublication(
                syncEntry: entry,
                defaultEnvironment: "live",
                trustedKeys: prodKeys
            )
            XCTAssertEqual(devPub != nil, expectDev, "Development admission mismatch for \(name)")
            XCTAssertEqual(prodPub != nil, expectProd, "Production admission mismatch for \(name)")
            if let expectedPlanSha = vector["expectedPlanSha256"] as? String {
                XCTAssertEqual(devPub?.plan.sha256, expectedPlanSha, name)
                XCTAssertEqual(devPub?.hasVerifiedEd25519Signature, true, name)
            }
        }

        // Verify mixed-catalog duplicate-key isolation & raw-UTF8 key scanning.
        let mixedCases = try XCTUnwrap(root["mixedCatalogCases"] as? [[String: Any]])
        XCTAssertFalse(mixedCases.isEmpty)
        for vector in mixedCases {
            let name = try XCTUnwrap(vector["name"] as? String)
            let endpoint = try XCTUnwrap(vector["endpoint"] as? String, name)
            let rawJson = try XCTUnwrap(vector["rawJson"] as? String, name)
            let expectError = try XCTUnwrap(vector["expectEnvelopeError"] as? Bool, name)
            let expectedExperiences = try XCTUnwrap(vector["expectedExperiences"] as? [String], name)
            let expectedDropped = try XCTUnwrap(vector["expectedHasDroppedEntries"] as? Bool, name)
            let data = Data(rawJson.utf8)

            let scan = StrictJSONDuplicateKeyChecker.scanCatalog(
                in: data,
                insidePublishedObject: endpoint == "sync"
            )
            if expectError {
                XCTAssertEqual(scan, .envelopeDuplicate, name)
                continue
            }
            guard case .valid(let sanitizedData) = scan else {
                XCTFail("Expected non-envelope scan result for \(name)")
                continue
            }
            let caseDecoder = SyncJSONCodec.makeDecoder()
            let published: SyncPublished
            if endpoint == "sync" {
                let response = try caseDecoder.decode(SyncResponse.self, from: sanitizedData)
                XCTAssertNotNil(response.facts, "Valid /v1/sync facts must survive malformed sibling experience row for \(name)")
                published = try XCTUnwrap(response.published, name)
            } else {
                published = try caseDecoder.decode(SyncPublished.self, from: sanitizedData)
            }
            XCTAssertEqual(published.experiences.map(\.experience), expectedExperiences, name)
            XCTAssertEqual(published.hasDroppedEntries, expectedDropped, name)
        }

        // UTF-8 BOM-prefixed valid /v1/sync JSON normalizes to BOM-free UTF-8,
        // while UTF-16 / UTF-32 and embedded-NUL payloads fail closed before decoding.
        let bomInner = Data("{\"taken\":0,\"now\":\"2026-12-14T12:00:00Z\",\"id\":\"anon_1\",\"revision\":1}".utf8)
        let bomPayload = Data([0xEF, 0xBB, 0xBF]) + bomInner
        XCTAssertEqual(
            StrictJSONDuplicateKeyChecker.scanCatalog(in: bomPayload, insidePublishedObject: true),
            .valid(sanitizedData: bomInner)
        )
        let utf16LEPayload = try XCTUnwrap("{\"tag\":\"a\",\"tag\":\"b\"}".data(using: .utf16LittleEndian))
        XCTAssertEqual(
            StrictJSONDuplicateKeyChecker.scanCatalog(in: utf16LEPayload, insidePublishedObject: false),
            .envelopeDuplicate
        )
        XCTAssertNil(StrictJSONDuplicateKeyChecker.validatedUTF8JSON(in: utf16LEPayload))
        let utf16BEWithBOM = Data([0xFE, 0xFF]) + (try XCTUnwrap("{\"tag\":\"a\"}".data(using: .utf16BigEndian)))
        XCTAssertEqual(
            StrictJSONDuplicateKeyChecker.scanCatalog(in: utf16BEWithBOM, insidePublishedObject: false),
            .envelopeDuplicate
        )
    }

    #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
    func testNuxMachineSignatureVerifierMatchesGoldenVectorAndRejectsInvalidInputs() throws {
        let pin = try XCTUnwrap(
            PrimerPinnedPublicKey(keyId: "golden-1", publicKeyString: Self.goldenPublicKeyNuxpub)
        )
        let signatureBytes = try XCTUnwrap(Data(base64Encoded: Self.goldenSignatureBase64))
        let payload = PrimerBundleSignatureVerifier.buildSigningPayload(manifestBytes: Self.goldenManifest)

        // Strict raw Ed25519 verification matches golden vector.
        try NuxMachineSignatureVerifier.verifyEd25519Strict(
            message: payload,
            signature: signatureBytes,
            publicKey: pin.publicKeyBytes
        )

        // Mutated message fails closed with signatureInvalid.
        var mutatedPayload = payload
        mutatedPayload[mutatedPayload.count - 1] ^= 0x01
        XCTAssertThrowsError(
            try NuxMachineSignatureVerifier.verifyEd25519Strict(
                message: mutatedPayload,
                signature: signatureBytes,
                publicKey: pin.publicKeyBytes
            )
        ) { error in
            XCTAssertEqual(error as? NuxMachineError, .signatureInvalid)
        }

        // Small-order identity point fails closed with keyInvalid.
        let smallOrderKey = Data([0x01] + Array(repeating: UInt8(0x00), count: 31))
        XCTAssertThrowsError(
            try NuxMachineSignatureVerifier.verifyEd25519Strict(
                message: payload,
                signature: signatureBytes,
                publicKey: smallOrderKey
            )
        ) { error in
            XCTAssertEqual(error as? NuxMachineError, .keyInvalid)
        }

        // Non-canonical S >= L fails closed with signatureInvalid.
        var malleableSig = signatureBytes
        for index in 32..<64 { malleableSig[index] = 0xFF }
        XCTAssertThrowsError(
            try NuxMachineSignatureVerifier.verifyEd25519Strict(
                message: payload,
                signature: malleableSig,
                publicKey: pin.publicKeyBytes
            )
        ) { error in
            XCTAssertEqual(error as? NuxMachineError, .signatureInvalid)
        }

        // Detached nux.signature.v1 verification returns the matched pin index.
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
        let signatureJSON = try JSONEncoder().encode(envelope)
        let otherKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let matched = try NuxMachineSignatureVerifier.verifyManifestSignature(
            manifestBytes: Self.goldenManifest,
            signatureJSON: signatureJSON,
            pinnedKeys: [
                NuxMachinePinnedKey(keyId: "other-key", publicKey: otherKey),
                NuxMachinePinnedKey(keyId: "golden-1", publicKey: pin.publicKeyBytes),
            ]
        )
        XCTAssertEqual(matched, 1)

        // Empty keyId string must not silently act as a wildcard.
        XCTAssertThrowsError(
            try NuxMachineSignatureVerifier.verifyManifestSignature(
                manifestBytes: Self.goldenManifest,
                signatureJSON: signatureJSON,
                pinnedKeys: [
                    NuxMachinePinnedKey(keyId: "", publicKey: pin.publicKeyBytes),
                ]
            )
        ) { error in
            XCTAssertEqual(error as? NuxMachineError, .keyInvalid)
        }

        // Wildcard nil keyId succeeds.
        let wildcardMatched = try NuxMachineSignatureVerifier.verifyManifestSignature(
            manifestBytes: Self.goldenManifest,
            signatureJSON: signatureJSON,
            pinnedKeys: [
                NuxMachinePinnedKey(keyId: nil, publicKey: pin.publicKeyBytes),
            ]
        )
        XCTAssertEqual(wildcardMatched, 0)

        // Tampered manifest fails closed with signatureInvalid.
        var tamperedManifest = Self.goldenManifest
        tamperedManifest[0] ^= 0x01
        XCTAssertThrowsError(
            try NuxMachineSignatureVerifier.verifyManifestSignature(
                manifestBytes: tamperedManifest,
                signatureJSON: signatureJSON,
                pinnedKeys: [
                    NuxMachinePinnedKey(keyId: "golden-1", publicKey: pin.publicKeyBytes),
                ]
            )
        ) { error in
            XCTAssertEqual(error as? NuxMachineError, .signatureInvalid)
        }
    }
    #endif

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
