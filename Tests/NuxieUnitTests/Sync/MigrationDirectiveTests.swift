import Foundation
import XCTest
@testable import Nuxie

private final class StubPurchaseDelegate: NuxiePurchaseDelegate, @unchecked Sendable {
    func purchase(product: StoreProduct) async -> PurchaseResult {
        .cancelled
    }

    func restorePurchases() async -> RestoreResult {
        .noPurchases
    }
}

final class MigrationDirectiveTests: XCTestCase {
    func testSyncResponseDecodesMigrationDirectiveAndHandlesUnknownOrMalformedPayloadsLossily() throws {
        let validJSON = """
        {
          "taken": 3,
          "now": "2026-12-31T12:00:00Z",
          "id": "user_42",
          "revision": 7,
          "migration": {
            "phase": "canary_cutover",
            "experience_canary_percent": 50,
            "experience_canary_in_cohort": true,
            "billing_authority": "nuxie"
          }
        }
        """.data(using: .utf8)!

        let decoded = try SyncJSONCodec.makeDecoder().decode(SyncResponse.self, from: validJSON)
        XCTAssertEqual(
            decoded.migration,
            NuxieMigrationState(
                phase: "canary_cutover",
                experienceCanaryPercent: 50,
                isInExperienceCanaryCohort: true,
                billingAuthority: .nuxie
            )
        )

        let unknownAuthorityJSON = """
        {
          "taken": 3,
          "now": "2026-12-31T12:00:00Z",
          "id": "user_42",
          "revision": 7,
          "migration": {
            "phase": "canary_cutover",
            "experience_canary_percent": 10,
            "experience_canary_in_cohort": false,
            "billing_authority": "future_mode"
          }
        }
        """.data(using: .utf8)!
        let decodedUnknown = try SyncJSONCodec.makeDecoder().decode(SyncResponse.self, from: unknownAuthorityJSON)
        XCTAssertEqual(decodedUnknown.migration?.phase, "canary_cutover")
        XCTAssertNil(decodedUnknown.migration?.billingAuthority)

        let malformedJSON = """
        {
          "taken": 3,
          "now": "2026-12-31T12:00:00Z",
          "id": "user_42",
          "revision": 7,
          "migration": "unexpected"
        }
        """.data(using: .utf8)!
        let decodedMalformed = try SyncJSONCodec.makeDecoder().decode(SyncResponse.self, from: malformedJSON)
        XCTAssertNil(decodedMalformed.migration)
    }

    func testNuxSettingsEnforcesStrictDecisionD6OptInForRemoteBillingAuthority() {
        let delegate = StubPurchaseDelegate()

        // Opt-in disabled (default): remote `billing_authority: "nuxie"` is ignored.
        let optedOut = NuxSettings(
            purchaseDelegate: delegate,
            purchaseHandlingMode: .observer,
            passiveStoreSync: true,
            allowRemoteBillingAuthoritySwitch: false
        )
        let changedOptedOut = optedOut.setMigrationState(
            NuxieMigrationState(
                phase: "canary_cutover",
                experienceCanaryPercent: 100,
                isInExperienceCanaryCohort: true,
                billingAuthority: .nuxie
            ),
            forDistinctId: "user_a"
        )
        XCTAssertFalse(changedOptedOut)
        XCTAssertTrue(optedOut.purchaseDelegate() === delegate)
        XCTAssertEqual(optedOut.purchaseHandlingMode(), .observer)
        XCTAssertNotNil(optedOut.migrationState(forDistinctId: "user_a"))
        XCTAssertNil(optedOut.migrationState(forDistinctId: "user_b"))

        // Opt-in enabled: switching to `.nuxie` bypasses delegate & enters `.full`,
        // and reverting to `.incumbent` restores `.observer` + the exact delegate!
        let optedIn = NuxSettings(
            purchaseDelegate: delegate,
            purchaseHandlingMode: .observer,
            passiveStoreSync: true,
            allowRemoteBillingAuthoritySwitch: true
        )
        let switchedToNuxie = optedIn.setMigrationState(
            NuxieMigrationState(
                phase: "canary_cutover",
                experienceCanaryPercent: 50,
                isInExperienceCanaryCohort: true,
                billingAuthority: .nuxie
            ),
            forDistinctId: "user_a"
        )
        XCTAssertTrue(switchedToNuxie)
        XCTAssertNil(optedIn.purchaseDelegate())
        XCTAssertEqual(optedIn.purchaseHandlingMode(), .full)
        XCTAssertFalse(optedIn.isIncumbentAuthorityBlocked())

        let rolledBack = optedIn.setMigrationState(
            NuxieMigrationState(
                phase: "shadow_parity_soak",
                experienceCanaryPercent: 0,
                isInExperienceCanaryCohort: false,
                billingAuthority: .incumbent
            ),
            forDistinctId: "user_a"
        )
        XCTAssertTrue(rolledBack)
        XCTAssertTrue(optedIn.purchaseDelegate() === delegate)
        XCTAssertEqual(optedIn.purchaseHandlingMode(), .observer)
        XCTAssertFalse(optedIn.isIncumbentAuthorityBlocked())

        // Clearing delegate while incumbent authority is active blocks native checkout atomically.
        optedIn.setPurchaseDelegate(nil)
        XCTAssertTrue(optedIn.isIncumbentAuthorityBlocked())
        if case .incumbentBlocked = optedIn.checkoutAuthorityRoute() {
            // expected
        } else {
            XCTFail("Expected atomic .incumbentBlocked route when incumbent authority has no delegate")
        }

        // Byte-exact UTF-8 identity comparison distinguishes canonically equivalent forms.
        let composed = "user_\u{00E9}"
        let decomposed = "user_e\u{0301}"
        optedIn.setMigrationState(
            NuxieMigrationState(
                phase: "canary_cutover",
                experienceCanaryPercent: 25,
                isInExperienceCanaryCohort: true,
                billingAuthority: .incumbent
            ),
            forDistinctId: composed
        )
        XCTAssertNotNil(optedIn.migrationState(forDistinctId: composed))
        XCTAssertNil(optedIn.migrationState(forDistinctId: decomposed))

        // Clearing migration state (e.g. reset / 410 tombstone) restores configured mode.
        let cleared = optedIn.setMigrationState(nil, forDistinctId: nil)
        XCTAssertTrue(cleared)
        XCTAssertFalse(optedIn.isIncumbentAuthorityBlocked())
        if case .native = optedIn.checkoutAuthorityRoute() {
            // expected
        } else {
            XCTFail("Expected .native route after clearing incumbent migration state")
        }
        XCTAssertNil(optedIn.migrationState(forDistinctId: composed))
    }

    func testSyncStorePersistsMigrationStateAcrossReload() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nuxie-migration-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("sync.db")
        let expected = NuxieMigrationState(
            phase: "canary_cutover",
            experienceCanaryPercent: 50,
            isInExperienceCanaryCohort: true,
            billingAuthority: .nuxie
        )

        do {
            let store = try SyncStore(databaseURL: dbURL, initialDistinctId: "anon_1")
            let installId = await store.installState().installId
            let response = SyncResponse(
                taken: 0,
                now: Date(timeIntervalSince1970: 1_767_182_400),
                id: "anon_1",
                heard: nil,
                revision: 1,
                migration: expected
            )
            let applied = try await store.applySyncResponseAndAcknowledge(
                response,
                installId: installId,
                sentHave: [],
                omittedHave: false,
                sentPublishedTag: nil,
                wasOpen: true
            )
            XCTAssertEqual(applied.snapshot.migration, expected)
            XCTAssertEqual(applied.snapshot.migrationDistinctId, "anon_1")
            await store.close()
        }

        let reloaded = try SyncStore(databaseURL: dbURL, initialDistinctId: "anon_1")
        XCTAssertEqual(reloaded.initialSynchronousState.migration, expected)
        XCTAssertEqual(reloaded.initialSynchronousState.migrationDistinctId, "anon_1")
        await reloaded.close()
    }
}
