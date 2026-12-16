import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie

final class SyncStoreTests: XCTestCase {
    private var tempDir: URL!
    private var trackedStores: [SyncStore] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        trackedStores = []
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for store in trackedStores {
            await store.close()
        }
        trackedStores = []
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try await super.tearDown()
    }

    private func makeStore(
        name: String = "sync.db",
        initialDistinctId: String? = "anon_1",
        installId: UUID? = nil
    ) throws -> SyncStore {
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent(name),
            initialDistinctId: initialDistinctId,
            installId: installId
        )
        trackedStores.append(store)
        return store
    }

    func testLazyImmutableWireNAssignmentAndPersistenceAcrossReopen() async throws {
        let store = try makeStore()
        let installId = await store.installState().installId

        _ = try await store.enqueueSyncItem(.set(set: ["a": AnyCodable(1)], setOnce: [:]))
        _ = try await store.enqueueSyncItem(.set(set: ["b": AnyCodable(2)], setOnce: [:]))

        // Before prepareSyncBatch, nextSequenceNumber is still 1 (lazy assignment).
        let beforePrepare = await store.installState()
        XCTAssertEqual(beforePrepare.nextSequenceNumber, 1)

        // Prepare batch assigns immutable wire_n = 1, 2.
        let rawBatch1 = try await store.prepareSyncBatch(limit: 10, maxBytes: 100_000).batch
        let batch1 = try XCTUnwrap(rawBatch1)
        XCTAssertEqual(batch1.items.map(\.n), [1, 2])

        // Preparing again with a smaller limit (e.g. 413 split) returns the exact same wire_n = 1.
        let rawSplitBatch = try await store.prepareSyncBatch(limit: 1, maxBytes: 100_000).batch
        let splitBatch = try XCTUnwrap(rawSplitBatch)
        XCTAssertEqual(splitBatch.items.map(\.n), [1])

        // Atomic sync response + ack commits both state and outbox together.
        let response = SyncResponse(
            taken: 1,
            now: Date(),
            id: "anon_1",
            heard: Date(),
            revision: 3,
            records: [],
            answers: [:],
            facts: SyncFacts(revision: 2)
        )
        _ = try await store.applySyncResponseAndAcknowledge(
            response,
            installId: installId,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        )
        await store.close()

        // Reopen from disk and verify exact durability.
        let reopened = try makeStore()
        let reInstall = await reopened.installState()
        let reState = await reopened.snapshot()
        XCTAssertEqual(reInstall.installId, installId)
        XCTAssertEqual(reInstall.lastTaken, 1)
        XCTAssertEqual(reInstall.nextSequenceNumber, 3)
        XCTAssertEqual(reState.revision, 3)
        XCTAssertEqual(reState.facts?.revision, 2)
        XCTAssertEqual(reState.answersSyncSequence, 0, "answersSyncSequence resets to 0 on disk reload")
        let rawRemaining = try await reopened.prepareSyncBatch(limit: 10, maxBytes: 100_000).batch
        let remainingBatch = try XCTUnwrap(rawRemaining)
        XCTAssertEqual(remainingBatch.items.map(\.n), [2])
    }

    func testIdentityBoundarySlicingKeepsEachBatchSinglePerson() async throws {
        let store = try makeStore(initialDistinctId: "user_A")
        let installId = await store.installState().installId

        _ = try await store.enqueueSyncItem(.set(set: ["step": AnyCodable(1)], setOnce: [:]))
        _ = try await store.enqueueSyncItem(.identify(id: "user_B"))
        _ = try await store.enqueueSyncItem(.set(set: ["step": AnyCodable(2)], setOnce: [:]))
        _ = try await store.enqueueSyncItem(.reset(id: "anon_C"))

        // Batch 1: only pre-identify items for user_A.
        let rawBatch1 = try await store.prepareSyncBatch(limit: 10, maxBytes: 100_000).batch
        let batch1 = try XCTUnwrap(rawBatch1)
        XCTAssertEqual(batch1.items.map(\.payload.kindName), ["set"])
        XCTAssertEqual(batch1.targetDistinctId, "user_A")
        XCTAssertFalse(batch1.containsIdentityChange)
        XCTAssertTrue(batch1.hasIdentityChangeAfterBatch)
        _ = try await store.applySyncResponseAndAcknowledge(
            SyncResponse(taken: 1, now: Date(), id: "user_A", heard: nil, revision: 1),
            installId: installId,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        )

        // Batch 2: identify(user_B) + user_B's set, stopping before reset(anon_C).
        let rawBatch2 = try await store.prepareSyncBatch(limit: 10, maxBytes: 100_000).batch
        let batch2 = try XCTUnwrap(rawBatch2)
        XCTAssertEqual(batch2.items.map(\.payload.kindName), ["identify", "set"])
        XCTAssertEqual(batch2.targetDistinctId, "user_B")
        XCTAssertTrue(batch2.containsIdentityChange)
        XCTAssertTrue(batch2.hasIdentityChangeAfterBatch)
        _ = try await store.applySyncResponseAndAcknowledge(
            SyncResponse(taken: 3, now: Date(), id: "user_B", heard: nil, revision: 2),
            installId: installId,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        )

        // Batch 3: reset(anon_C).
        let rawBatch3 = try await store.prepareSyncBatch(limit: 10, maxBytes: 100_000).batch
        let batch3 = try XCTUnwrap(rawBatch3)
        XCTAssertEqual(batch3.items.map(\.payload.kindName), ["reset"])
        XCTAssertEqual(batch3.targetDistinctId, "anon_C")
        XCTAssertTrue(batch3.containsIdentityChange)
        XCTAssertFalse(batch3.hasIdentityChangeAfterBatch)
    }

    func testDualLaneReconcileAnd404FallbackPreserveOrderWithoutDuplicates() async throws {
        let store = try makeStore(initialDistinctId: "user_1")
        let installId = await store.installState().installId

        // Track 2 events BEFORE published arrives (unclassified) with `$set` on the second.
        _ = try await store.enqueueTrackedEvent(
            id: "ev_1",
            name: "plain_before",
            at: Date(),
            properties: [:],
            singleLaneFallback: false
        )
        _ = try await store.enqueueTrackedEvent(
            id: "ev_2",
            name: "paywall_viewed",
            at: Date(),
            properties: ["$set": AnyCodable(["plan": "pro"])],
            singleLaneFallback: false
        )
        _ = try await store.enqueueSyncItem(.identify(id: "user_2"))

        let hasUnclassified = try await store.hasUnclassifiedEdgeEvents()
        XCTAssertTrue(hasUnclassified)

        // Published arrives marking `paywall_viewed` as counted and atomically promotes it.
        _ = try await store.applyPublished(
            SyncPublished(tag: "t1", experiences: [], countedEvents: ["paywall_viewed"]),
            etag: "t1",
            installId: installId
        )
        let pendingSyncAfterPublished = try await store.pendingSyncItemCount()
        XCTAssertEqual(pendingSyncAfterPublished, 3)
        let promotedCounted = try await store.reconcileEdgeEventsWithPublished()
        XCTAssertEqual(promotedCounted, 0)
        let stillUnclassified = try await store.hasUnclassifiedEdgeEvents()
        XCTAssertFalse(stillUnclassified)

        // Now `/v1/events` returns 404 -> promote all edge events in place without duplicates!
        let promotedFallback = try await store.promoteAllEdgeEventsToSync(installId: installId)
        XCTAssertEqual(promotedFallback, 2)
        let remainingEdge = try await store.pendingEdgeEventCount()
        XCTAssertEqual(remainingEdge, 0)

        // First batch stops before identify("user_2"): plain_before, set, paywall_viewed (all edge_sent=false, $set stripped from paywall_viewed!).
        let rawBatch1 = try await store.prepareSyncBatch(limit: 10, maxBytes: 100_000).batch
        let batch1 = try XCTUnwrap(rawBatch1)
        XCTAssertEqual(batch1.items.map(\.payload.kindName), ["event", "set", "event"])
        if case .event(let name, _, let props, let edgeSent) = batch1.items[2].payload {
            XCTAssertEqual(name, "paywall_viewed")
            XCTAssertFalse(edgeSent)
            XCTAssertNil(props["$set"], "$set already emitted as dedicated set item must be stripped")
        } else {
            XCTFail("Expected paywall_viewed event")
        }
    }

    func testNuxReportDedupAndAreTakenSurviveReopen() async throws {
        let store = try makeStore(initialDistinctId: "user_nux")
        let installId = await store.installState().installId
        let noteBytes = Data([0x50, 0x52, 0x4d, 0x43, 1, 5, 0, 6])

        let first = try await store.enqueueNuxReport(
            sessionId: "s1",
            experience: "exp_1",
            plan: "plan_1",
            reportNumber: 1,
            kind: .note,
            saidExperience: "exp_1",
            saidPlan: nil,
            said: noteBytes,
            ifInstallId: installId,
            ifDistinctIds: ["user_nux"]
        )
        XCTAssertTrue(first.didInsert)
        XCTAssertTrue(first.isPending)

        // Duplicate enqueue is idempotent.
        let dup = try await store.enqueueNuxReport(
            sessionId: "s1",
            experience: "exp_1",
            plan: "plan_1",
            reportNumber: 1,
            kind: .note,
            saidExperience: "exp_1",
            saidPlan: nil,
            said: noteBytes,
            ifInstallId: installId,
            ifDistinctIds: ["user_nux"]
        )
        XCTAssertFalse(dup.didInsert)
        XCTAssertEqual(dup.outboxSequence, first.outboxSequence)
        let takenBefore = try await store.areNuxReportsTaken(
            sessionId: "s1",
            experience: "exp_1",
            plan: "plan_1",
            through: 1,
            expectAnySyncItem: true,
            ifInstallId: installId
        )
        XCTAssertFalse(takenBefore)

        // Sync and acknowledge.
        let rawBatch = try await store.prepareSyncBatch(limit: 10, maxBytes: 100_000).batch
        let batch = try XCTUnwrap(rawBatch)
        XCTAssertEqual(batch.items.count, 1)
        _ = try await store.applySyncResponseAndAcknowledge(
            SyncResponse(taken: 1, now: Date(), id: "user_nux", heard: nil, revision: 1),
            installId: installId,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        )
        await store.close()

        let reopened = try makeStore()
        let takenAfter = try await reopened.areNuxReportsTaken(
            sessionId: "s1",
            experience: "exp_1",
            plan: "plan_1",
            through: 1,
            expectAnySyncItem: true,
            ifInstallId: installId
        )
        XCTAssertTrue(takenAfter)
        try await reopened.pruneNuxReportDedup(
            sessionId: "s1",
            experience: "exp_1",
            plan: "plan_1",
            through: 1,
            ifInstallId: installId
        )
        let takenAfterPrune = try await reopened.areNuxReportsTaken(
            sessionId: "s1",
            experience: "exp_1",
            plan: "plan_1",
            through: 1,
            expectAnySyncItem: true,
            ifInstallId: installId
        )
        XCTAssertFalse(takenAfterPrune)
    }

    func testAtomicTombstoneAndResetInstall() async throws {
        let store = try makeStore(initialDistinctId: "user_1")
        let install1 = await store.installState().installId
        _ = try await store.enqueueSyncItem(.set(set: ["k": AnyCodable(1)], setOnce: [:]))

        let wiped = try await store.markTombstoned(ifInstallId: install1)
        XCTAssertEqual(wiped?.isTombstoned, true)
        let tombInstall = await store.installState()
        XCTAssertTrue(tombInstall.isTombstoned)
        let pendingAfterTomb = try await store.pendingSyncItemCount()
        XCTAssertEqual(pendingAfterTomb, 0)

        do {
            _ = try await store.enqueueSyncItem(.set(set: ["k": AnyCodable(2)], setOnce: [:]))
            XCTFail("Expected tombstoned error")
        } catch let error as SyncStoreError {
            XCTAssertEqual(error, .tombstoned)
        }

        let (freshInstall, freshState) = try await store.resetInstall(newDistinctId: "anon_new")
        XCTAssertNotEqual(freshInstall.installId, install1)
        XCTAssertEqual(freshInstall.nextSequenceNumber, 1)
        XCTAssertEqual(freshInstall.lastTaken, 0)
        XCTAssertFalse(freshInstall.isTombstoned)
        XCTAssertFalse(freshState.isTombstoned)
    }

    func testOutageResetPreventsCrossPerson404Promotion() async throws {
        let store = try makeStore(initialDistinctId: "user_A")
        let installId = await store.installState().installId

        // Track an event for user_A while Edge is down, then reset to anon_B and sync the reset.
        _ = try await store.enqueueTrackedEvent(id: "ev_a", name: "a_only", at: Date(), singleLaneFallback: false)
        _ = try await store.enqueueSyncItem(.reset(id: "anon_B"))
        let rawResetBatch = try await store.prepareSyncBatch(limit: 10, maxBytes: 100_000).batch
        let resetBatch = try XCTUnwrap(rawResetBatch)
        XCTAssertEqual(resetBatch.items.map(\.payload.kindName), ["reset"])
        _ = try await store.applySyncResponseAndAcknowledge(
            SyncResponse(taken: 1, now: Date(), id: "anon_B", heard: nil, revision: 1),
            installId: installId,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        )

        // Track an event for anon_B, then Edge returns 404 -> promoteAllEdgeEventsToSync.
        _ = try await store.enqueueTrackedEvent(id: "ev_b", name: "b_only", at: Date(), singleLaneFallback: false)
        let promoted = try await store.promoteAllEdgeEventsToSync(installId: installId)
        XCTAssertEqual(promoted, 1, "Stale user_A edge event must NOT be promoted into anon_B's sync stream")
        let fallbackActive = await store.isSingleLaneFallbackActive()
        XCTAssertTrue(fallbackActive)

        let rawNextBatch = try await store.prepareSyncBatch(limit: 10, maxBytes: 100_000).batch
        let nextBatch = try XCTUnwrap(rawNextBatch)
        XCTAssertEqual(nextBatch.items.count, 1)
        if case .event(let name, _, _, let edgeSent) = nextBatch.items[0].payload {
            XCTAssertEqual(name, "b_only")
            XCTAssertFalse(edgeSent)
        } else {
            XCTFail("Expected only anon_B's event")
        }
    }

    func testPendingEdgeEventsRespectsMaxBytes() async throws {
        let store = try makeStore(initialDistinctId: "user_1")
        let bigValue = String(repeating: "x", count: 800)
        _ = try await store.enqueueTrackedEvent(id: "ev_1", name: "big", at: Date(), properties: ["p": AnyCodable(bigValue)])
        _ = try await store.enqueueTrackedEvent(id: "ev_2", name: "big", at: Date(), properties: ["p": AnyCodable(bigValue)])

        let bounded = try await store.pendingEdgeEvents(limit: 10, maxBytes: 1_200)
        XCTAssertEqual(bounded.count, 1, "Byte cap must split Edge batch before exceeding maxBytes")
    }

    func testUnackedNumberedResetBlocksPreResetEdgePromotionOn404() async throws {
        let store = try makeStore(initialDistinctId: "user_A")
        let installId = await store.installState().installId

        // Track user_A event, enqueue reset(anon_B), and number reset(anon_B) WITHOUT acking it (simulating timeout).
        _ = try await store.enqueueTrackedEvent(id: "ev_a", name: "a_only", at: Date(), singleLaneFallback: false)
        _ = try await store.enqueueSyncItem(.reset(id: "anon_B"))
        let numberedReset = try await store.prepareSyncBatch(limit: 10, maxBytes: 100_000).batch
        XCTAssertEqual(numberedReset?.items.map(\.n), [1])

        // Edge returns 404 -> user_A's un-numbered event would execute AFTER wire_n=1 reset(anon_B),
        // so it MUST NOT be promoted into anon_B's stream.
        let promoted = try await store.promoteAllEdgeEventsToSync(installId: installId)
        XCTAssertEqual(promoted, 0)
        let remainingEdge = try await store.pendingEdgeEventCount()
        XCTAssertEqual(remainingEdge, 0)
    }

    func testPrepareSyncBatchAtomicallyChecksPreSyncEdgeDrain() async throws {
        let store = try makeStore(initialDistinctId: "user_A")
        let installId = await store.installState().installId
        _ = try await store.applyPublished(
            SyncPublished(tag: "t1", countedEvents: ["counted"]),
            etag: "t1",
            installId: installId
        )
        _ = try await store.enqueueTrackedEvent(id: "ev_1", name: "counted", at: Date(), singleLaneFallback: false)

        let outcome = try await store.prepareSyncBatch(
            limit: 10,
            maxBytes: 100_000,
            requireEmptyEdgeBeforeDrainSensitive: true
        )
        if case .needsPreSyncEdgeDrain = outcome {
            let install = await store.installState()
            XCTAssertEqual(install.nextSequenceNumber, 1, "Must not assign wire_n when Edge drain is required")
        } else {
            XCTFail("Expected .needsPreSyncEdgeDrain")
        }
    }

    func testAcknowledgeGapAdvancesServerIdentityWhenRetiringIdentify() async throws {
        let store = try makeStore(initialDistinctId: "user_A")
        let installId = await store.installState().installId
        let noteBytes = Data([0x50, 0x52, 0x4d, 0x43, 1, 5, 0, 6])

        _ = try await store.enqueueSyncItem(.identify(id: "user_B"))
        _ = try await store.enqueueNuxReport(
            sessionId: "s1",
            experience: "exp_1",
            plan: "plan_1",
            reportNumber: 1,
            kind: .note,
            saidExperience: "exp_1",
            saidPlan: nil,
            said: noteBytes,
            ifInstallId: installId,
            ifDistinctIds: ["user_B"]
        )

        let rawBatch = try await store.prepareSyncBatch(limit: 10, maxBytes: 100_000).batch
        let batch = try XCTUnwrap(rawBatch)
        XCTAssertEqual(batch.items.map(\.n), [1, 2])

        // 409 gap acknowledges identify(user_B) (wire_n=1), leaving Nux report (wire_n=2).
        let isContiguous = try await store.acknowledgeGap(through: 1, installId: installId)
        XCTAssertTrue(isContiguous)
        let snap = await store.snapshot()
        XCTAssertEqual(snap.distinctId, "user_B")

        // Next prepareSyncBatch targets user_B and matches user_B's held copies.
        let retry = try await store.prepareSyncBatch(
            limit: 10,
            maxBytes: 100_000,
            scopedHave: HeldCopies(installId: installId, distinctIds: ["user_B"], copies: []),
            deferForegroundNuxIfOutOfScope: true
        )
        XCTAssertEqual(retry.batch?.targetDistinctId, "user_B")
        XCTAssertEqual(retry.batch?.items.map(\.n), [2])
    }

    func testPrepareSyncBatchSendsIdentityPrefixBeforeDeferringOutOfScopeNux() async throws {
        let store = try makeStore(initialDistinctId: "user_A")
        let installId = await store.installState().installId
        let noteBytes = Data([0x50, 0x52, 0x4d, 0x43, 1, 5, 0, 6])

        _ = try await store.enqueueSyncItem(.identify(id: "user_B"))
        _ = try await store.enqueueNuxReport(
            sessionId: "s1",
            experience: "exp_1",
            plan: "plan_1",
            reportNumber: 1,
            kind: .note,
            saidExperience: "exp_1",
            saidPlan: nil,
            said: noteBytes,
            ifInstallId: installId,
            ifDistinctIds: ["user_B"]
        )

        // Held copies still scoped to user_A -> identify(user_B) prefix must still go out.
        let result = try await store.prepareSyncBatch(
            limit: 10,
            maxBytes: 100_000,
            scopedHave: HeldCopies(installId: installId, distinctIds: ["user_A"], copies: []),
            deferForegroundNuxIfOutOfScope: true
        )
        let batch = try XCTUnwrap(result.batch)
        XCTAssertEqual(batch.items.map(\.payload.kindName), ["identify"])
        XCTAssertEqual(batch.targetDistinctId, "user_B")
        XCTAssertFalse(batch.containsNux)
    }

    func testNuxCapturedTracksDeduplicatesAcrossDrainAndSingleLaneFallback() async throws {
        let store = try makeStore(initialDistinctId: "user_1")
        let installId = await store.installState().installId

        let first = try await store.enqueueNuxTrackedEvent(
            trackId: "track-uuid-1",
            name: "step_completed",
            at: Date(),
            singleLaneFallback: true
        )
        XCTAssertTrue(first)

        // Immediate duplicate returns false cleanly without throwing SQLite error.
        let second = try await store.enqueueNuxTrackedEvent(
            trackId: "track-uuid-1",
            name: "step_completed",
            at: Date(),
            singleLaneFallback: true
        )
        XCTAssertFalse(second)

        // Drain the outbox row -> replay of the same trackId STILL returns false!
        let prepared = try await store.prepareSyncBatch(limit: 10, maxBytes: 100_000)
        let batch = try XCTUnwrap(prepared.batch)
        _ = try await store.applySyncResponseAndAcknowledge(
            SyncResponse(taken: batch.items.last?.n ?? 0, now: Date(), id: "user_1", heard: nil, revision: 1),
            installId: installId,
            sentHave: [],
            omittedHave: true,
            sentPublishedTag: nil,
            wasOpen: false
        )
        let afterDrain = try await store.enqueueNuxTrackedEvent(
            trackId: "track-uuid-1",
            name: "step_completed",
            at: Date(),
            singleLaneFallback: true
        )
        XCTAssertFalse(afterDrain, "Drained Nux track must remain durably deduplicated")
    }

    func testEnqueueNuxReportAcceptsToldAndOriginatingPlanOnPlanDependentReports() async throws {
        let store = try makeStore(initialDistinctId: "user_plan_tags")
        let installId = await store.installState().installId
        func makeSaid(_ kind: SyncPrimerSaidKind) -> Data {
            Data([0x50, 0x52, 0x4d, 0x43, 1, 5, 0, kind.wireTag])
        }

        // Told requires matching experience and originating plan.
        let told = try await store.enqueueNuxReport(
            sessionId: "s_plan",
            experience: "exp_1",
            plan: "plan_v1",
            reportNumber: 1,
            kind: .told,
            saidExperience: "exp_1",
            saidPlan: "plan_v1",
            said: makeSaid(.told),
            ifInstallId: installId,
            ifDistinctIds: ["user_plan_tags"]
        )
        XCTAssertTrue(told.didInsert)

        do {
            _ = try await store.enqueueNuxReport(
                sessionId: "s_plan",
                experience: "exp_1",
                plan: "plan_v1",
                reportNumber: 2,
                kind: .told,
                saidExperience: "exp_1",
                saidPlan: nil,
                said: makeSaid(.told),
                ifInstallId: installId,
                ifDistinctIds: ["user_plan_tags"]
            )
            XCTFail("Expected told report without plan to fail validation")
        } catch SyncStoreError.invalidState {
            // Expected
        }

        // Plan-dependent reports accept matching originating plan and reject mismatched plans.
        for (offset, kind) in [SyncPrimerSaidKind.saved, .note, .send, .ending].enumerated() {
            let result = try await store.enqueueNuxReport(
                sessionId: "s_plan",
                experience: "exp_1",
                plan: "plan_v1",
                reportNumber: UInt64(10 + offset),
                kind: kind,
                saidExperience: "exp_1",
                saidPlan: "plan_v1",
                said: makeSaid(kind),
                ifInstallId: installId,
                ifDistinctIds: ["user_plan_tags"]
            )
            XCTAssertTrue(result.didInsert)

            do {
                _ = try await store.enqueueNuxReport(
                    sessionId: "s_plan",
                    experience: "exp_1",
                    plan: "plan_v1",
                    reportNumber: UInt64(20 + offset),
                    kind: kind,
                    saidExperience: "exp_1",
                    saidPlan: "plan_other",
                    said: makeSaid(kind),
                    ifInstallId: installId,
                    ifDistinctIds: ["user_plan_tags"]
                )
                XCTFail("Expected \(kind.rawValue) report with mismatched plan to fail validation")
            } catch SyncStoreError.invalidState {
                // Expected
            }
        }

        // Opened rejects non-nil plan.
        do {
            _ = try await store.enqueueNuxReport(
                sessionId: "s_plan",
                experience: "exp_1",
                plan: "plan_v1",
                reportNumber: 30,
                kind: .opened,
                saidExperience: "exp_1",
                saidPlan: "plan_v1",
                said: makeSaid(.opened),
                ifInstallId: installId,
                ifDistinctIds: ["user_plan_tags"]
            )
            XCTFail("Expected opened report with plan to fail validation")
        } catch SyncStoreError.invalidState {
            // Expected
        }

        let rawBatch = try await store.prepareSyncBatch(limit: 20, maxBytes: 100_000).batch
        let batch = try XCTUnwrap(rawBatch)
        XCTAssertEqual(batch.items.count, 5)
        for item in batch.items {
            guard case .nux(_, let exp, let plan, _) = item.payload else {
                XCTFail("Expected nux payload")
                continue
            }
            XCTAssertEqual(exp, "exp_1")
            XCTAssertEqual(plan, "plan_v1")
        }
    }
}
