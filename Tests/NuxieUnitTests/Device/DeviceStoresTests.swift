import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie

final class DeviceStoresTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DeviceStoresTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - DeviceOutboxStore Tests

    func testOutboxPersistsMonotonicSequenceAndInstallAcrossReopen() async throws {
        let dbURL = tempDir.appendingPathComponent("outbox.db")
        let fixedInstall = UUID(uuidString: "0190a1b2-0000-7000-8000-000000000010")!

        do {
            let store = try DeviceOutboxStore(
                databaseURL: dbURL,
                initialDistinctId: "anon_1",
                installId: fixedInstall
            )
            let initial = try await store.installState()
            XCTAssertEqual(initial.installId, fixedInstall)
            XCTAssertEqual(initial.nextSequenceNumber, 1)
            XCTAssertEqual(initial.lastTaken, 0)
            XCTAssertEqual(initial.initialDistinctId, "anon_1")
            XCTAssertEqual(initial.currentDistinctId, "anon_1")
            XCTAssertFalse(initial.isTombstoned)

            let i1 = try await store.enqueueSyncItem(.event(name: "e1", at: Date(), properties: [:], edgeSent: false))
            let i2 = try await store.enqueueSyncItem(.identify(id: "user_1"))
            let i3 = try await store.enqueueSyncItem(.set(set: ["plan": AnyCodable("pro")], setOnce: [:]))

            XCTAssertEqual(i1.n, 1)
            XCTAssertEqual(i2.n, 2)
            XCTAssertEqual(i3.n, 3)

            // Acknowledge up to 2; item 3 remains pending and next_n stays 4
            try await store.acknowledgeSync(through: 2, serverDistinctId: "user_1")
            await store.close()
        }

        // Reopen from disk and verify full durability
        let reopened = try DeviceOutboxStore(databaseURL: dbURL)
        let state = try await reopened.installState()
        XCTAssertEqual(state.installId, fixedInstall)
        XCTAssertEqual(state.nextSequenceNumber, 4)
        XCTAssertEqual(state.lastTaken, 2)
        XCTAssertEqual(state.initialDistinctId, "anon_1")
        XCTAssertEqual(state.currentDistinctId, "user_1")

        let pending = try await reopened.pendingSyncItems()
        XCTAssertEqual(pending.map(\.n), [3])

        let i4 = try await reopened.enqueueSyncItem(.reset(id: "anon_2"))
        XCTAssertEqual(i4.n, 4)

        // Acknowledge through 3 with older serverDistinctId must NOT overwrite newer pending reset("anon_2")
        try await reopened.acknowledgeSync(through: 3, serverDistinctId: "user_1")
        let afterAck = try await reopened.installState()
        XCTAssertEqual(afterAck.currentDistinctId, "anon_2")
        XCTAssertEqual(afterAck.nextSequenceNumber, 5)
        await reopened.close()
    }

    func testOutboxDualLaneEnqueueAnd404Promotion() async throws {
        let dbURL = tempDir.appendingPathComponent("outbox_dual.db")
        let store = try DeviceOutboxStore(databaseURL: dbURL, initialDistinctId: "anon_dual")
        let now = try XCTUnwrap(DeviceTimestamp.parse("2026-12-01T12:00:00Z"))

        // 1. Plain analytics event -> Edge only
        let plain = try await store.enqueueDualLaneEvent(
            id: "evt_plain",
            name: "screen_viewed",
            at: now,
            properties: ["screen": AnyCodable("home")],
            isCounted: false,
            routeDirectlyToSync: false
        )
        XCTAssertNil(plain.syncItem)
        XCTAssertNotNil(plain.edgeEvent)

        // 2. Event with $set/$set_once (not counted) -> Edge + kind:"set" sync item
        let withProps = try await store.enqueueDualLaneEvent(
            id: "evt_props",
            name: "profile_updated",
            at: now,
            properties: [
                "source": AnyCodable("settings"),
                "$set": AnyCodable(["plan": "annual"]),
                "$set_once": AnyCodable(["signup_channel": "organic"]),
            ],
            isCounted: false,
            routeDirectlyToSync: false
        )
        XCTAssertEqual(withProps.syncItem?.n, 1)
        if case .set(let setDict, let setOnceDict)? = withProps.syncItem?.payload {
            XCTAssertEqual(setDict["plan"]?.value as? String, "annual")
            XCTAssertEqual(setOnceDict["signup_channel"]?.value as? String, "organic")
        } else {
            XCTFail("Expected kind: set sync item")
        }
        XCTAssertEqual(withProps.edgeEvent?.propertiesAlreadySynced, true)

        // 3. Counted event -> Edge + kind:"event", edge_sent:true
        let counted = try await store.enqueueDualLaneEvent(
            id: "evt_counted",
            name: "paywall_viewed",
            at: now,
            properties: ["placement": AnyCodable("home")],
            isCounted: true,
            routeDirectlyToSync: false
        )
        XCTAssertEqual(counted.syncItem?.n, 2)
        if case .event(let name, _, _, let edgeSent)? = counted.syncItem?.payload {
            XCTAssertEqual(name, "paywall_viewed")
            XCTAssertTrue(edgeSent)
        } else {
            XCTFail("Expected kind: event with edge_sent: true")
        }
        XCTAssertEqual(counted.edgeEvent?.syncItemN, 2)

        // Promote all Edge events on 404 fallback
        let promoted = try await store.promoteAllEdgeEventsToSync()
        XCTAssertEqual(promoted.count, 3)
        let edgeCount = try await store.pendingEdgeEventCount()
        XCTAssertEqual(edgeCount, 0)

        let allSync = try await store.pendingSyncItems()
        // Expected chronological capture order after splice:
        // n=1: screen_viewed (promoted before n=1 set, edge_sent: false)
        // n=2: set (shifted cleanly, still unsent)
        // n=3: profile_updated (promoted after set, edge_sent: false, $set/$set_once stripped)
        // n=4: paywall_viewed (flipped in place to edge_sent: false, no duplicate!)
        XCTAssertEqual(allSync.map(\.n), [1, 2, 3, 4])

        if case .event(let name, _, _, let edgeSent) = allSync[0].payload {
            XCTAssertEqual(name, "screen_viewed")
            XCTAssertFalse(edgeSent)
        } else {
            XCTFail("Expected n=1 to be promoted screen_viewed")
        }

        if case .set = allSync[1].payload {} else {
            XCTFail("Expected n=2 to be shifted set item")
        }

        if case .event(let name, _, let props, let edgeSent) = allSync[2].payload {
            XCTAssertEqual(name, "profile_updated")
            XCTAssertFalse(edgeSent)
            XCTAssertEqual(props["source"]?.value as? String, "settings")
            XCTAssertNil(props["$set"])
            XCTAssertNil(props["$set_once"])
        } else {
            XCTFail("Expected n=3 to be promoted profile_updated with stripped $set/$set_once")
        }

        if case .event(let name, _, _, let edgeSent) = allSync[3].payload {
            XCTAssertEqual(name, "paywall_viewed")
            XCTAssertFalse(edgeSent)
        } else {
            XCTFail("Expected n=4 to be flipped to edge_sent: false")
        }

        await store.close()
    }

    func testOutboxFallbackPromotionPreservesCaptureTimeIdentityAcrossReset() async throws {
        let dbURL = tempDir.appendingPathComponent("outbox_identity_splice.db")
        let store = try DeviceOutboxStore(databaseURL: dbURL, initialDistinctId: "user_A")
        let now = Date()

        _ = try await store.enqueueDualLaneEvent(
            id: "ev_before",
            name: "before_reset",
            at: now,
            isCounted: false,
            routeDirectlyToSync: false
        )
        _ = try await store.enqueueSyncItem(.reset(id: "anon_B"))
        _ = try await store.enqueueDualLaneEvent(
            id: "ev_after",
            name: "after_reset",
            at: now,
            isCounted: false,
            routeDirectlyToSync: false
        )

        _ = try await store.promoteAllEdgeEventsToSync()
        let items = try await store.pendingSyncItems()
        XCTAssertEqual(items.map(\.n), [1, 2, 3])
        if case .event(let name, _, _, let edgeSent) = items[0].payload {
            XCTAssertEqual(name, "before_reset")
            XCTAssertFalse(edgeSent)
        } else {
            XCTFail("Expected before_reset spliced BEFORE reset(anon_B)")
        }
        XCTAssertEqual(items[1].payload, .reset(id: "anon_B"))
        if case .event(let name, _, _, let edgeSent) = items[2].payload {
            XCTAssertEqual(name, "after_reset")
            XCTAssertFalse(edgeSent)
        } else {
            XCTFail("Expected after_reset spliced AFTER reset(anon_B)")
        }
        await store.close()
    }

    func testStateStoreRejectsOlderFactsAndMutationsWhileTombstoned() async throws {
        let dbURL = tempDir.appendingPathComponent("state_fencing.db")
        let store = try DeviceStateStore(databaseURL: dbURL)
        let t1 = Date()
        let t2 = t1.addingTimeInterval(5)

        let factsRev2 = DeviceFacts(
            revision: 2,
            access: ["credits": DeviceFactAccess(ends: nil, changed: t2, balance: 20, unlimited: false)]
        )
        let factsRev1 = DeviceFacts(
            revision: 1,
            access: ["credits": DeviceFactAccess(ends: nil, changed: t1, balance: 30, unlimited: false)]
        )
        let factsNewUserRev0 = DeviceFacts(revision: 0)

        _ = try await store.applySyncResponse(
            DeviceSyncResponse(taken: 0, now: t2, id: "user_1", heard: nil, revision: 2, records: [], answers: [:], facts: factsRev2)
        )

        // Out-of-order older facts from concurrent spend/purchase must NOT regress revision 2 -> 1
        let lateApply = try await store.applyFacts(factsRev1, serverNow: t1, expectedDistinctId: "user_1")
        XCTAssertFalse(lateApply.didUpdateFacts)
        XCTAssertEqual(lateApply.snapshot.facts?.revision, 2)
        XCTAssertEqual(lateApply.snapshot.facts?.access["credits"]?.balance, 20)

        // Identity switch on sync DOES accept new person's lower revision (e.g. 0)
        let switched = try await store.applySyncResponse(
            DeviceSyncResponse(taken: 1, now: t2, id: "anon_2", heard: nil, revision: 3, records: [], answers: [:], facts: factsNewUserRev0)
        )
        XCTAssertEqual(switched.distinctId, "anon_2")
        XCTAssertEqual(switched.facts?.revision, 0)

        // Late spend for previous distinctId must be ignored
        let wrongUserApply = try await store.applyFacts(factsRev2, serverNow: t2, expectedDistinctId: "user_1")
        XCTAssertFalse(wrongUserApply.didUpdateFacts)
        XCTAssertEqual(wrongUserApply.snapshot.facts?.revision, 0)

        // Tombstoned store rejects mutations until resetForNewInstall()
        _ = try await store.wipeForGone()
        do {
            _ = try await store.applyFacts(factsRev2, serverNow: t2, expectedDistinctId: nil)
            XCTFail("Expected DeviceStateStoreError.tombstoned")
        } catch let error as DeviceStateStoreError {
            XCTAssertEqual(error, .tombstoned)
        }
        await store.close()
    }

    func testOutboxTombstoneAndResetInstallRecovery() async throws {
        let dbURL = tempDir.appendingPathComponent("outbox_tombstone.db")
        let oldInstall = UUID(uuidString: "0190a1b2-0000-7000-8000-000000000020")!
        let store = try DeviceOutboxStore(databaseURL: dbURL, initialDistinctId: "user_deleted", installId: oldInstall)

        _ = try await store.enqueueSyncItem(.event(name: "e1", at: Date(), properties: [:], edgeSent: false))
        try await store.markTombstoned()

        let tombstonedState = try await store.installState()
        XCTAssertTrue(tombstonedState.isTombstoned)
        let pendingCount = try await store.pendingSyncItemCount()
        XCTAssertEqual(pendingCount, 0)

        // Enqueue must fail while tombstoned
        do {
            _ = try await store.enqueueSyncItem(.event(name: "e2", at: Date(), properties: [:], edgeSent: false))
            XCTFail("Expected DeviceOutboxError.tombstoned")
        } catch let error as DeviceOutboxError {
            XCTAssertEqual(error, .tombstoned)
        }

        // Reset mints new install UUID, resets n=1, clears tombstoned
        let resetState = try await store.resetInstall(newDistinctId: "anon_fresh")
        XCTAssertNotEqual(resetState.installId, oldInstall)
        XCTAssertEqual(resetState.nextSequenceNumber, 1)
        XCTAssertEqual(resetState.lastTaken, 0)
        XCTAssertEqual(resetState.initialDistinctId, "anon_fresh")
        XCTAssertEqual(resetState.currentDistinctId, "anon_fresh")
        XCTAssertFalse(resetState.isTombstoned)

        let freshItem = try await store.enqueueSyncItem(.event(name: "fresh_event", at: Date(), properties: [:], edgeSent: false))
        XCTAssertEqual(freshItem.n, 1)
        await store.close()

        // Reopen and verify reset persisted
        let reopened = try DeviceOutboxStore(databaseURL: dbURL)
        let persisted = try await reopened.installState()
        XCTAssertEqual(persisted.installId, resetState.installId)
        XCTAssertFalse(persisted.isTombstoned)
        XCTAssertEqual(persisted.nextSequenceNumber, 2)
        await reopened.close()
    }

    // MARK: - DeviceStateStore Tests

    func testStateStorePersistsAcrossReopenAndPreservesStillOpenOmissions() async throws {
        let dbURL = tempDir.appendingPathComponent("state.db")
        let t1 = try XCTUnwrap(DeviceTimestamp.parse("2026-12-01T10:00:00Z"))
        let t2 = try XCTUnwrap(DeviceTimestamp.parse("2026-12-01T10:00:30Z"))
        let planHash = String(repeating: "a", count: 64)

        let published = DevicePublished(
            tag: "pub_tag_1",
            experiences: [
                DevicePublishedExperience(
                    experience: "exp_1",
                    version: "ver_1",
                    manifest: DevicePublishedManifest(
                        plan: DevicePublishedFile(key: "p", sha256: planHash, sizeBytes: 10),
                        views: DevicePublishedFile(key: "v", sha256: planHash, sizeBytes: 20)
                    )
                )
            ],
            countedEvents: ["purchase_clicked"],
            assetBaseUrl: "https://cdn.nuxie.ai"
        )
        let facts = DeviceFacts(
            revision: 5,
            properties: ["tier": DeviceFactProperty(value: AnyCodable("pro"), changed: t1)],
            access: ["pro": DeviceFactAccess(ends: nil, changed: t1)],
            assignments: ["exp_ab": DeviceFactAssignment(variant: "B", isHoldout: false, changed: t1)]
        )
        let records = [DeviceSyncRecord(experience: "exp_1", id: 1, generation: 0, alive: true, copy: "aabb")]
        let answers = ["exp_1": DevicePlanAnswer(plan: planHash, answer: "ccdd")]

        do {
            let store = try DeviceStateStore(databaseURL: dbURL)
            let fullResponse = DeviceSyncResponse(
                taken: 1,
                now: t1,
                id: "user_1",
                heard: t1,
                revision: 10,
                records: records,
                answers: answers,
                published: published,
                facts: facts,
                home: "https://us.sdk.nuxie.ai",
                assetBaseUrl: "https://cdn.nuxie.ai"
            )
            let snap1 = try await store.applySyncResponse(fullResponse)
            XCTAssertEqual(snap1.revision, 10)
            XCTAssertEqual(snap1.records, records)
            XCTAssertEqual(snap1.answers, answers)
            XCTAssertEqual(snap1.answerData(for: "exp_1", planSha256: planHash), Data([0xcc, 0xdd]))
            XCTAssertNil(snap1.answerData(for: "exp_1", planSha256: "other_plan"))
            XCTAssertEqual(snap1.published, published)
            XCTAssertEqual(snap1.facts, facts)
            XCTAssertEqual(snap1.home, URL(string: "https://us.sdk.nuxie.ai"))
            XCTAssertEqual(snap1.assetBaseUrl, URL(string: "https://cdn.nuxie.ai"))

            // Apply still_open shortcut response: omits records/answers/published/facts, updates top-level asset_base_url
            let stillOpenResponse = DeviceSyncResponse(
                taken: 1,
                now: t2,
                id: "user_1",
                heard: t1,
                revision: 10,
                records: nil,
                answers: nil,
                published: nil,
                facts: nil,
                home: nil,
                assetBaseUrl: "https://cdn2.nuxie.ai"
            )
            let snap2 = try await store.applySyncResponse(stillOpenResponse)
            XCTAssertEqual(snap2.lastServerNow, t2)
            XCTAssertEqual(snap2.records, records)
            XCTAssertEqual(snap2.answers, answers)
            XCTAssertEqual(snap2.published, published)
            XCTAssertEqual(snap2.facts, facts)
            XCTAssertEqual(snap2.home, URL(string: "https://us.sdk.nuxie.ai"))
            XCTAssertEqual(snap2.assetBaseUrl, URL(string: "https://cdn2.nuxie.ai"))
            await store.close()
        }

        // Reopen from disk and verify
        let reopened = try DeviceStateStore(databaseURL: dbURL)
        let loaded = await reopened.snapshot()
        XCTAssertEqual(loaded.distinctId, "user_1")
        XCTAssertEqual(loaded.revision, 10)
        XCTAssertEqual(loaded.records, records)
        XCTAssertEqual(loaded.answers, answers)
        XCTAssertEqual(loaded.published, published)
        XCTAssertEqual(loaded.facts, facts)
        XCTAssertEqual(loaded.home, URL(string: "https://us.sdk.nuxie.ai"))
        XCTAssertEqual(loaded.assetBaseUrl, URL(string: "https://cdn2.nuxie.ai"))

        // Wipe for 410 Gone
        let maybeWiped = try await reopened.wipeForGone()
        let wiped = try XCTUnwrap(maybeWiped)
        XCTAssertTrue(wiped.isTombstoned)
        XCTAssertNil(wiped.revision)
        XCTAssertNil(wiped.facts)
        XCTAssertNil(wiped.published)
        XCTAssertTrue(wiped.records.isEmpty)
        XCTAssertTrue(wiped.answers.isEmpty)
        XCTAssertNil(wiped.home)
        XCTAssertNil(wiped.assetBaseUrl)
        await reopened.close()

        let afterWipe = try DeviceStateStore(databaseURL: dbURL)
        let afterWipeSnap = await afterWipe.snapshot()
        XCTAssertTrue(afterWipeSnap.isTombstoned)
        await afterWipe.close()
    }

    func testOutboxMutationsRejectStaleInstallIdAtomically() async throws {
        let store = try DeviceOutboxStore(
            databaseURL: tempDir.appendingPathComponent("outbox-stale-cas.db"),
            initialDistinctId: "user_A"
        )
        defer { Task { await store.close() } }

        let oldInstallId = try await store.installState().installId
        let newState = try await store.resetInstall(newDistinctId: "user_B")
        XCTAssertNotEqual(oldInstallId, newState.installId)

        do {
            _ = try await store.enqueueSyncItem(.identify(id: "user_A"), ifInstallId: oldInstallId)
            XCTFail("Expected installMismatch")
        } catch let error as DeviceOutboxError {
            XCTAssertEqual(error, .installMismatch)
        }

        do {
            _ = try await store.enqueueDualLaneEvent(
                id: "ev_stale",
                name: "old_event",
                at: Date(),
                isCounted: false,
                routeDirectlyToSync: false,
                ifInstallId: oldInstallId
            )
            XCTFail("Expected installMismatch")
        } catch let error as DeviceOutboxError {
            XCTAssertEqual(error, .installMismatch)
        }

        do {
            _ = try await store.reconcileEdgeEventsWithCountedNames(["old_event"], ifInstallId: oldInstallId)
            XCTFail("Expected installMismatch")
        } catch let error as DeviceOutboxError {
            XCTAssertEqual(error, .installMismatch)
        }

        do {
            _ = try await store.selectAndFreezeSyncBatch(
                limit: 10,
                maxBytes: 1024,
                requireEmptyEdgeBeforeDrainSensitive: false,
                ifInstallId: oldInstallId
            )
            XCTFail("Expected installMismatch")
        } catch let error as DeviceOutboxError {
            XCTAssertEqual(error, .installMismatch)
        }

        do {
            _ = try await store.promoteAllEdgeEventsToSync(ifInstallId: oldInstallId)
            XCTFail("Expected installMismatch")
        } catch let error as DeviceOutboxError {
            XCTAssertEqual(error, .installMismatch)
        }

        let finalInstall = try await store.installState()
        XCTAssertEqual(finalInstall.installId, newState.installId)
        XCTAssertEqual(finalInstall.currentDistinctId, "user_B")
        let pendingSyncCount = try await store.pendingSyncItemCount()
        let pendingEdgeCount = try await store.pendingEdgeEventCount()
        XCTAssertEqual(pendingSyncCount, 0)
        XCTAssertEqual(pendingEdgeCount, 0)
    }

    func testOutboxRejectsOversizedPayloadsBeforeAssigningSequence() async throws {
        let store = try DeviceOutboxStore(
            databaseURL: tempDir.appendingPathComponent("outbox-max-bytes.db"),
            initialDistinctId: "anon_1",
            maxItemBytes: 256
        )
        defer { Task { await store.close() } }

        let hugeValue = String(repeating: "x", count: 400)

        // Oversized `.set` item must fail BEFORE consuming n = 1
        do {
            _ = try await store.enqueueSyncItem(.set(set: ["blob": AnyCodable(hugeValue)], setOnce: [:]))
            XCTFail("Expected payloadTooLarge for oversized .set")
        } catch let error as DeviceOutboxError {
            guard case .payloadTooLarge(_, let limit) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(limit, 256)
        }

        // Oversized `.nux` item must fail BEFORE consuming n = 1
        do {
            _ = try await store.enqueueSyncItem(
                .nux(kind: .word, experience: "exp_1", plan: nil, said: Data(repeating: 0xAB, count: 200))
            )
            XCTFail("Expected payloadTooLarge for oversized .nux")
        } catch let error as DeviceOutboxError {
            guard case .payloadTooLarge = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        // Oversized counted dual-lane event must roll back BOTH sync_items and edge_events
        do {
            _ = try await store.enqueueDualLaneEvent(
                id: "ev_huge_counted",
                name: "big_counted",
                at: Date(),
                properties: ["blob": AnyCodable(hugeValue)],
                isCounted: true,
                routeDirectlyToSync: false
            )
            XCTFail("Expected payloadTooLarge for oversized counted event")
        } catch let error as DeviceOutboxError {
            guard case .payloadTooLarge = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        // Oversized plain edge event must also be rejected cleanly
        do {
            _ = try await store.enqueueDualLaneEvent(
                id: "ev_huge_plain",
                name: "big_plain",
                at: Date(),
                properties: ["blob": AnyCodable(hugeValue)],
                isCounted: false,
                routeDirectlyToSync: false
            )
            XCTFail("Expected payloadTooLarge for oversized plain event")
        } catch let error as DeviceOutboxError {
            guard case .payloadTooLarge = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        let installBeforeValid = try await store.installState()
        XCTAssertEqual(installBeforeValid.nextSequenceNumber, 1)
        let pendingSyncBefore = try await store.pendingSyncItemCount()
        let pendingEdgeBefore = try await store.pendingEdgeEventCount()
        XCTAssertEqual(pendingSyncBefore, 0)
        XCTAssertEqual(pendingEdgeBefore, 0)

        // Subsequent valid item receives n = 1 with no gap
        let valid = try await store.enqueueSyncItem(.identify(id: "user_ok"))
        XCTAssertEqual(valid.n, 1)
    }
}
