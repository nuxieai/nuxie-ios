import CryptoKit
import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie
@testable import NuxieTestSupport
#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
@testable import NuxMachine
@testable import NuxEngine
import Metal
import QuartzCore
import UIKit
#endif

final class PrimerPhase3ZeroShimmerPlaceholdersPriorityTests: XCTestCase {
    private static let testOnlyDevKeyId = "TEST_ONLY_DEV_KEYPAIR"
    private static let devSeed = Data(repeating: 0x42, count: 32)
    private static let testDevTrustRoots: [PrimerPinnedPublicKey] = PrimerTrustRoots.keys(for: .development)

    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("primer-p3-3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Primer
            .deletingLastPathComponent() // NuxieUnitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    private static func signedExperience(
        experienceId: String,
        versionId: String = "ver_1",
        planBytes: Data,
        assets: [(path: String, kind: String, key: String, contentType: String, bytes: Data)] = [],
        environment: String = "test"
    ) throws -> SyncPublishedExperience {
        let planSha = sha256Hex(planBytes)
        let assetObjects: [[String: Any]] = assets.map { asset in
            [
                "path": asset.path,
                "kind": asset.kind,
                "key": asset.key,
                "sha256": sha256Hex(asset.bytes),
                "sizeBytes": asset.bytes.count,
                "contentType": asset.contentType,
            ]
        }
        let manifestObject: [String: Any] = [
            "schema": "nuxie.nux-publication.v1",
            "experienceId": experienceId,
            "experienceVersionId": versionId,
            "versionNumber": 1,
            "environment": environment,
            "appPlatformId": "app_ios_test",
            "buildId": "bld_1",
            "plan": [
                "key": "plans/\(experienceId)/plan.bin",
                "sha256": planSha,
                "sizeBytes": planBytes.count,
            ],
            "assets": assetObjects,
        ]
        let manifestBytes = try JSONSerialization.data(
            withJSONObject: manifestObject,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        let manifestSha = PrimerBundleSignatureVerifier.sha256Hex(manifestBytes)
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: devSeed)
        let signingInput = PrimerBundleSignatureVerifier.buildSigningPayload(manifestBytes: manifestBytes)
        let sig = try privateKey.signature(for: signingInput)
        return SyncPublishedExperience(
            experience: experienceId,
            version: versionId,
            manifestBytesBase64: manifestBytes.base64EncodedString(),
            signature: PrimerSignatureEnvelope(
                manifestSha256: manifestSha,
                signatures: [
                    PrimerSignatureEntry(
                        algorithm: "ed25519",
                        keyId: testOnlyDevKeyId,
                        signedAt: "2026-12-14T00:00:00Z",
                        signature: sig.base64EncodedString()
                    ),
                ]
            )
        )
    }

    // MARK: - 1. PrimerMediaScheduler Priority Ordering, Concurrency Caps, Active Preemption & Cancel

    func testMediaSchedulerStrictlyEnforcesPriorityOrderCapsAndPausesP2WhileP0OrP1Active() async throws {
        let scheduler = PrimerMediaScheduler(maxCritical: 2, maxVisible: 2, maxPrefetch: 2)
        let p0Gate = P33Gate()
        let p0cEntered = P33Gate()
        let p0cGate = P33Gate()
        let p1Gate = P33Gate()
        let p2Gate = P33Gate()
        let p0Started = P33CounterGate(target: 2)
        let p1Started = P33CounterGate(target: 2)
        let p2Started = P33CounterGate(target: 2)

        func waitForStats(_ label: String, predicate: @Sendable ((activeP0: Int, activeP1: Int, activeP2: Int, pendingP0: Int, pendingP1: Int, pendingP2: Int)) -> Bool) async throws {
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                let s = await scheduler.stats()
                if predicate(s) { return }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            let final = await scheduler.stats()
            XCTFail("Timed out waiting for scheduler state '\(label)'; actual=\(final)")
        }

        // Start 2 P0 tasks (saturating maxCritical = 2).
        let p0a = Task {
            try await scheduler.run(key: "p0a", priority: .critical) {
                await p0Started.increment()
                await p0Gate.wait()
            }
        }
        let p0b = Task {
            try await scheduler.run(key: "p0b", priority: .critical) {
                await p0Started.increment()
                await p0Gate.wait()
            }
        }
        await p0Started.wait()

        // Enqueue 1 more P0 (p0c), 2 P1 (p1a, p1b), and 3 P2 (p2a, p2b, p2c),
        // waiting deterministically until EVERY task is seated in its queue!
        let p0c = Task {
            try await scheduler.run(key: "p0c", priority: .critical) {
                await p0cEntered.open()
                await p0cGate.wait()
            }
        }
        try await waitForStats("p0c queued") { $0.pendingP0 == 1 }

        let p1a = Task {
            try await scheduler.run(key: "p1a", priority: .visible) {
                await p1Started.increment()
                await p1Gate.wait()
            }
        }
        let p1b = Task {
            try await scheduler.run(key: "p1b", priority: .visible) {
                await p1Started.increment()
                await p1Gate.wait()
            }
        }
        try await waitForStats("p1a+p1b queued") { $0.pendingP1 == 2 }

        let p2a = Task {
            try await scheduler.run(key: "p2a", priority: .prefetch) {
                await p2Started.increment()
                await p2Gate.wait()
            }
        }
        let p2b = Task {
            try await scheduler.run(key: "p2b", priority: .prefetch) {
                await p2Started.increment()
                await p2Gate.wait()
            }
        }
        let p2c = Task {
            try await scheduler.run(key: "p2c", priority: .prefetch) {
                await p2Started.increment()
                await p2Gate.wait()
            }
        }
        try await waitForStats("all 3 P2 queued") { $0.pendingP2 == 3 }

        // While P0 is saturated and p0c is pending: ZERO P1 and ZERO P2 may start.
        let whileP0Active = await scheduler.stats()
        XCTAssertEqual(whileP0Active.activeP0, 2)
        XCTAssertEqual(whileP0Active.activeP1, 0, "P1 must wait while P0 queue is non-empty")
        XCTAssertEqual(whileP0Active.activeP2, 0, "P2 must remain paused while P0/P1 work exists")

        // Release P0a & P0b -> p0c starts cleanly while P2 remains paused.
        await p0Gate.open()
        try await p0a.value
        try await p0b.value
        await p0cEntered.wait()
        // Wait for p1a & p1b (now permitted since pendingP0 == 0!) and confirm P2 is STILL paused.
        await p1Started.wait()
        let whileP0cAndP1Active = await scheduler.stats()
        XCTAssertEqual(whileP0cAndP1Active.activeP0, 1)
        XCTAssertEqual(whileP0cAndP1Active.activeP1, 2)
        XCTAssertEqual(whileP0cAndP1Active.activeP2, 0, "P2 must remain strictly paused while P0/P1 are active")

        // Finish p0c; P1 is still active -> P2 must STILL be paused!
        await p0cGate.open()
        try await p0c.value
        let whileOnlyP1Active = await scheduler.stats()
        XCTAssertEqual(whileOnlyP1Active.activeP0, 0)
        XCTAssertEqual(whileOnlyP1Active.activeP1, 2)
        XCTAssertEqual(whileOnlyP1Active.activeP2, 0, "P2 must remain paused while P1 is active")

        // Release P1 -> exactly 2 P2 tasks start (capped at maxPrefetch=2) and 1 stays pending!
        await p1Gate.open()
        try await p1a.value
        try await p1b.value
        await p2Started.wait()

        let whileP2Active = await scheduler.stats()
        XCTAssertEqual(whileP2Active.activeP2, 2, "P2 concurrency must be capped at maxPrefetch=2")
        XCTAssertEqual(whileP2Active.pendingP2, 1, "3rd P2 job must wait while 2 P2 slots are active")

        await p2Gate.open()
        try await p2a.value
        try await p2b.value
        try await p2c.value
    }

    func testMediaSchedulerActivelyPreemptsRunningP2PrefetchesWhenForegroundMediaArrives() async throws {
        let scheduler = PrimerMediaScheduler(maxCritical: 2, maxVisible: 2, maxPrefetch: 2)
        let p2Attempts = P33LockedBox<[String: Int]>([:])
        let p2PreemptedCount = P33CounterGate(target: 2)
        let p2Started = P33CounterGate(target: 2)
        let p1Running = P33Gate()
        let p1Gate = P33Gate()

        // Reverse arrival order: start 2 long-running P2 prefetches FIRST!
        func makePrefetchTask(_ key: String) -> Task<String, Error> {
            Task {
                try await scheduler.run(key: key, priority: .prefetch) {
                    let attempt = p2Attempts.mutate { map -> Int in
                        let next = (map[key] ?? 0) + 1
                        map[key] = next
                        return next
                    }
                    if attempt == 1 {
                        await p2Started.increment()
                        do {
                            try await Task.sleep(nanoseconds: 10_000_000_000)
                        } catch is CancellationError {
                            await p2PreemptedCount.increment()
                            throw CancellationError()
                        }
                    }
                    return "\(key):attempt\(attempt)"
                }
            }
        }

        let p2a = makePrefetchTask("bg_a")
        let p2b = makePrefetchTask("bg_b")
        await p2Started.wait()

        let beforePreempt = await scheduler.stats()
        XCTAssertEqual(beforePreempt.activeP2, 2)

        // Foreground P1 visible image arrives while both P2 prefetches are running!
        let p1 = Task {
            try await scheduler.run(key: "hero_visible", priority: .visible) {
                await p1Running.open()
                await p1Gate.wait()
                return "hero_done"
            }
        }

        await p1Running.wait()
        // Both active P2 prefetches MUST be preempted (cancelled immediately to yield connections).
        await p2PreemptedCount.wait()
        let deadline = Date().addingTimeInterval(3)
        while await scheduler.stats().activeP2 > 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let duringP1 = await scheduler.stats()
        XCTAssertEqual(duringP1.activeP1, 1)
        XCTAssertEqual(duringP1.activeP2, 0, "Active P2 prefetches must yield immediately when P1 arrives")

        // Release P1 -> P1 completes and both preempted P2 prefetches automatically resume and finish!
        await p1Gate.open()
        let p1Result = try await p1.value
        XCTAssertEqual(p1Result, "hero_done")
        let p2aResult = try await p2a.value
        let p2bResult = try await p2b.value
        XCTAssertEqual(p2aResult, "bg_a:attempt2")
        XCTAssertEqual(p2bResult, "bg_b:attempt2")
    }

    func testMediaSchedulerDoesNotPreemptSameKeyPrefetchWhenForegroundRequestsIt() async throws {
        let scheduler = PrimerMediaScheduler(maxCritical: 2, maxVisible: 2, maxPrefetch: 2)
        let sameKeyStarts = P33LockedBox<Int>(0)
        let sameKeyCancelled = P33LockedBox<Bool>(false)
        let otherPreempted = P33Gate()
        let bothP2Started = P33CounterGate(target: 2)
        let sameKeyGate = P33Gate()
        let sharedTransfer = P33SingleFlightTransfer(gate: sameKeyGate, starts: sameKeyStarts)

        let p2Same = Task {
            try await scheduler.run(key: "sha_hero", priority: .prefetch) {
                await bothP2Started.increment()
                do {
                    return try await sharedTransfer.fetch()
                } catch is CancellationError {
                    sameKeyCancelled.set(true)
                    throw CancellationError()
                }
            }
        }
        let p2Other = Task {
            try await scheduler.run(key: "sha_other", priority: .prefetch) {
                await bothP2Started.increment()
                do {
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                    return "other_done"
                } catch is CancellationError {
                    await otherPreempted.open()
                    throw CancellationError()
                }
            }
        }
        await bothP2Started.wait()

        // Foreground P1 requests the EXACT same key `"sha_hero"` while both P2 jobs run!
        let p1Same = Task {
            try await scheduler.run(key: "sha_hero", priority: .visible) {
                try await sharedTransfer.fetch()
            }
        }

        // Unrelated `"sha_other"` MUST still be preempted immediately, while
        // `"sha_hero"` MUST NOT be cancelled so P1 joins the single in-flight transfer!
        await otherPreempted.wait()
        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertFalse(sameKeyCancelled.get(), "Active P2 prefetch for the requested foreground key must not be cancelled")
        XCTAssertEqual(sameKeyStarts.get(), 1, "Foreground P1 must join the existing single-flight transfer with 1 fetch")

        await sameKeyGate.open()
        let p1Value = try await p1Same.value
        let p2SameValue = try await p2Same.value
        XCTAssertEqual(p1Value, "transfer_ok")
        XCTAssertEqual(p2SameValue, "transfer_ok")
        XCTAssertEqual(sameKeyStarts.get(), 1, "Same-key prefetch-to-visible transition must never start a second transfer")

        // Cancel p2Other cleanly after verifying preemption.
        await scheduler.cancelAll()
        _ = try? await p2Other.value
    }

    func testMediaSchedulerPromotesQueuedP2ToP1AndCancelsQueuedWaitersOnCancelAll() async throws {
        let scheduler = PrimerMediaScheduler(maxCritical: 1, maxVisible: 1, maxPrefetch: 1)
        let p0Gate = P33Gate()
        let p0Running = P33Gate()
        let promotedStarted = P33Gate()
        let promotedGate = P33Gate()
        let order = P33LockedBox<[String]>([])

        let p0 = Task {
            try await scheduler.run(key: "p0", priority: .critical) {
                await p0Running.open()
                await p0Gate.wait()
            }
        }
        await p0Running.wait()

        let p2First = Task {
            try await scheduler.run(key: "bg_first", priority: .prefetch) {
                order.mutate { $0.append("bg_first") }
            }
        }
        let p2Promoted = Task {
            try await scheduler.run(key: "hero_img", priority: .prefetch) {
                order.mutate { $0.append("hero_img") }
                await promotedStarted.open()
                await promotedGate.wait()
            }
        }
        let deadline = Date().addingTimeInterval(3)
        while await scheduler.stats().pendingP2 < 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        // Promote `hero_img` from P2 -> P1 while P0 holds the slot.
        await scheduler.promote(key: "hero_img", to: .visible)
        await p0Gate.open()
        try await p0.value
        await promotedStarted.wait()
        // While promoted P1 `hero_img` is running, `bg_first` (P2) MUST NOT run yet.
        XCTAssertEqual(order.get(), ["hero_img"])
        await promotedGate.open()
        try await p2Promoted.value
        try await p2First.value

        XCTAssertEqual(order.get(), ["hero_img", "bg_first"], "Promoted P2 item must run ahead of unpromoted P2 items")

        // Verify cancelAll cancels pending waiters immediately.
        let holdGate = P33Gate()
        let holdRunning = P33Gate()
        let holder = Task {
            try await scheduler.run(key: "hold", priority: .critical) {
                await holdRunning.open()
                await holdGate.wait()
            }
        }
        await holdRunning.wait()
        let queued = Task {
            try await scheduler.run(key: "queued", priority: .prefetch) {
                return 42
            }
        }
        let cancelDeadline = Date().addingTimeInterval(3)
        while await scheduler.stats().pendingP2 < 1, Date() < cancelDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        await scheduler.cancelAll()
        do {
            _ = try await queued.value
            XCTFail("Expected CancellationError after cancelAll()")
        } catch is CancellationError {
            // expected
        }
        await holdGate.open()
        _ = try? await holder.value
    }

    func testMediaSchedulerPromotesActiveP2InPlacePreemptsUnrelatedP2AndBalancesStats() async throws {
        let scheduler = PrimerMediaScheduler(maxCritical: 2, maxVisible: 2, maxPrefetch: 2)
        let activeStarted = P33CounterGate(target: 2)
        let promotedGate = P33Gate()
        let promotedAttempts = P33LockedBox<Int>(0)
        let unrelatedPreempted = P33Gate()
        let unrelatedAttempts = P33LockedBox<Int>(0)
        let dispatchOrder = P33LockedBox<[String]>([])
        let queuedPromotedStarted = P33Gate()
        let queuedPromotedGate = P33Gate()

        let activePromoted = Task {
            try await scheduler.run(key: "active_promoted", priority: .prefetch) {
                promotedAttempts.mutate { $0 += 1 }
                await activeStarted.increment()
                await promotedGate.wait()
                try Task.checkCancellation()
                return "promoted_ok"
            }
        }
        let activeUnrelated = Task {
            try await scheduler.run(key: "active_unrelated", priority: .prefetch) {
                let attempt = unrelatedAttempts.mutate { n -> Int in
                    n += 1
                    return n
                }
                if attempt == 1 {
                    await activeStarted.increment()
                    do {
                        try await Task.sleep(nanoseconds: 10_000_000_000)
                    } catch is CancellationError {
                        await unrelatedPreempted.open()
                        throw CancellationError()
                    }
                }
                dispatchOrder.mutate { $0.append("active_unrelated") }
                return "unrelated_ok"
            }
        }
        await activeStarted.wait()

        // Queue two more P2 jobs in FIFO order behind the 2 saturated P2 slots.
        let queuedOther = Task {
            try await scheduler.run(key: "queued_other", priority: .prefetch) {
                dispatchOrder.mutate { $0.append("queued_other") }
                return "queued_other_ok"
            }
        }
        let queuedPromoted = Task {
            try await scheduler.run(key: "queued_promoted", priority: .prefetch) {
                dispatchOrder.mutate { $0.append("queued_promoted") }
                await queuedPromotedStarted.open()
                await queuedPromotedGate.wait()
                return "queued_promoted_ok"
            }
        }
        let queueDeadline = Date().addingTimeInterval(3)
        while await scheduler.stats().pendingP2 < 2, Date() < queueDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        // Promote the active P2 transfer in place to P0: it MUST NOT be cancelled,
        // its active tier MUST reclassify to P0, and the unrelated active P2 MUST
        // be preempted immediately.
        await scheduler.promote(key: "active_promoted", to: .critical)
        await unrelatedPreempted.wait()

        let preemptDeadline = Date().addingTimeInterval(3)
        while await scheduler.stats().activeP2 > 0, Date() < preemptDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let duringActivePromotion = await scheduler.stats()
        XCTAssertEqual(duringActivePromotion.activeP0, 1, "Promoted active P2 job must reclassify into activeP0")
        XCTAssertEqual(duringActivePromotion.activeP2, 0, "Unrelated active P2 must yield when sibling P2 promotes to P0")
        XCTAssertEqual(promotedAttempts.get(), 1, "Active P2 promoted in place must never restart")

        // Promote `queued_promoted` (which queued AFTER `queued_other`) to P1:
        // it must dispatch immediately ahead of `queued_other` and `active_unrelated`.
        await scheduler.promote(key: "queued_promoted", to: .visible)
        await queuedPromotedStarted.wait()
        XCTAssertEqual(
            dispatchOrder.get(),
            ["queued_promoted"],
            "Promoted queued P2 item must jump ahead of remaining P2 items"
        )
        let duringBothForeground = await scheduler.stats()
        XCTAssertEqual(duringBothForeground.activeP0, 1)
        XCTAssertEqual(duringBothForeground.activeP1, 1)
        XCTAssertEqual(duringBothForeground.activeP2, 0)

        await promotedGate.open()
        await queuedPromotedGate.open()
        let activePromotedResult = try await activePromoted.value
        let queuedPromotedResult = try await queuedPromoted.value
        let queuedOtherResult = try await queuedOther.value
        let unrelatedResult = try await activeUnrelated.value
        XCTAssertEqual(activePromotedResult, "promoted_ok")
        XCTAssertEqual(queuedPromotedResult, "queued_promoted_ok")
        XCTAssertEqual(queuedOtherResult, "queued_other_ok")
        XCTAssertEqual(unrelatedResult, "unrelated_ok")
        XCTAssertEqual(promotedAttempts.get(), 1, "Promoted active job must complete in a single attempt")
        XCTAssertEqual(dispatchOrder.get().first, "queued_promoted")

        let finalStats = await scheduler.stats()
        XCTAssertEqual(finalStats.activeP0, 0)
        XCTAssertEqual(finalStats.activeP1, 0)
        XCTAssertEqual(finalStats.activeP2, 0)
        XCTAssertEqual(finalStats.pendingP0, 0)
        XCTAssertEqual(finalStats.pendingP1, 0)
        XCTAssertEqual(finalStats.pendingP2, 0)

        // Verify cancelAll() on an in-place promoted P2->P0 job preserves exact tier
        // accounting so activeP0 drains back to 0 cleanly.
        let cancelScheduler = PrimerMediaScheduler(maxCritical: 1, maxVisible: 1, maxPrefetch: 1)
        let startedForCancel = P33Gate()
        let taskToCancel = Task {
            try await cancelScheduler.run(key: "promoted_cancel", priority: .prefetch) {
                await startedForCancel.open()
                try await Task.sleep(nanoseconds: 10_000_000_000)
                return "never"
            }
        }
        await startedForCancel.wait()
        await cancelScheduler.promote(key: "promoted_cancel", to: .critical)
        let beforeCancel = await cancelScheduler.stats()
        XCTAssertEqual(beforeCancel.activeP0, 1)
        XCTAssertEqual(beforeCancel.activeP2, 0)

        await cancelScheduler.cancelAll()
        do {
            _ = try await taskToCancel.value
            XCTFail("Expected CancellationError after cancelAll() on promoted active job")
        } catch is CancellationError {
            // expected
        }
        let afterCancel = await cancelScheduler.stats()
        XCTAssertEqual(afterCancel.activeP0, 0, "cancelAll() must release promoted activeP0 tier accurately")
        XCTAssertEqual(afterCancel.activeP1, 0)
        XCTAssertEqual(afterCancel.activeP2, 0)
    }

    func testMediaSchedulerTwoStepP2ToP1ToP0PromotionAndPriorityHandleMonotonicity() async throws {
        // 1. Two-step P2 -> P1 -> P0 active promotion without a jobHandle keeps counters exact.
        let scheduler = PrimerMediaScheduler(maxCritical: 2, maxVisible: 2, maxPrefetch: 2)
        let started = P33Gate()
        let finishGate = P33Gate()
        let task = Task {
            try await scheduler.run(key: "two_step", priority: .prefetch) {
                await started.open()
                await finishGate.wait()
                return "done"
            }
        }
        await started.wait()
        let atP2 = await scheduler.stats()
        XCTAssertEqual(atP2.activeP2, 1)

        await scheduler.promote(key: "two_step", to: .visible)
        let atP1 = await scheduler.stats()
        XCTAssertEqual(atP1.activeP1, 1)
        XCTAssertEqual(atP1.activeP2, 0)

        await scheduler.promote(key: "two_step", to: .critical)
        let atP0 = await scheduler.stats()
        XCTAssertEqual(atP0.activeP0, 1)
        XCTAssertEqual(atP0.activeP1, 0)
        XCTAssertEqual(atP0.activeP2, 0)

        // Calling promote with a lower tier must never downgrade.
        await scheduler.promote(key: "two_step", to: .visible)
        let stillP0 = await scheduler.stats()
        XCTAssertEqual(stillP0.activeP0, 1)
        XCTAssertEqual(stillP0.activeP1, 0)

        await finishGate.open()
        let result = try await task.value
        XCTAssertEqual(result, "done")
        let drained = await scheduler.stats()
        XCTAssertEqual(drained.activeP0, 0)
        XCTAssertEqual(drained.activeP1, 0)
        XCTAssertEqual(drained.activeP2, 0)

        // 2. BoundedHTTPDownloadPriorityHandle never downgrades URLSessionTask.priority
        //    under concurrent attach() and promote() calls.
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "https://example.invalid/asset.bin"))
        for _ in 0..<25 {
            let handle = BoundedHTTPDownloadPriorityHandle(initialPriority: URLSessionTask.lowPriority)
            let dataTask = session.dataTask(with: url)
            await withTaskGroup(of: Void.self) { group in
                group.addTask { handle.attach(dataTask) }
                group.addTask { handle.promote(to: URLSessionTask.defaultPriority) }
                group.addTask { handle.promote(to: URLSessionTask.highPriority) }
                group.addTask { handle.promote(to: URLSessionTask.lowPriority) }
            }
            XCTAssertEqual(handle.priority, URLSessionTask.highPriority)
            XCTAssertEqual(dataTask.priority, URLSessionTask.highPriority)
            dataTask.cancel()
        }
        // 3. In-transit P1 -> P0 promotion via `jobHandle` must pump `pendingVisible`
        //    so a sibling queued P1 waiter is never stranded when activeVisible drops to 0.
        let p1PumpScheduler = PrimerMediaScheduler(maxCritical: 2, maxVisible: 1, maxPrefetch: 1)
        let v0Started = P33Gate()
        let v0Gate = P33Gate()
        let v1Started = P33Gate()
        let v1Gate = P33Gate()
        let v2Started = P33LockedBox<Bool>(false)
        let v1Handle = PrimerMediaJobHandle(initialPriority: .visible)

        let v0 = Task {
            try await p1PumpScheduler.run(key: "v0", priority: .visible) {
                await v0Started.open()
                await v0Gate.wait()
            }
        }
        await v0Started.wait()

        // Ensure deterministic FIFO order `[v1, v2]` in `pendingVisible`.
        let v1 = Task {
            try await p1PumpScheduler.run(key: "v1", priority: .visible, jobHandle: v1Handle) {
                await v1Started.open()
                await v1Gate.wait()
            }
        }
        let v1QueueDeadline = Date().addingTimeInterval(3)
        while await p1PumpScheduler.stats().pendingP1 < 1, Date() < v1QueueDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let v2 = Task {
            try await p1PumpScheduler.run(key: "v2", priority: .visible) {
                v2Started.set(true)
            }
        }
        let v2QueueDeadline = Date().addingTimeInterval(3)
        while await p1PumpScheduler.stats().pendingP1 < 2, Date() < v2QueueDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        // Promote `v1` via `jobHandle` right as `v0` finishes (without calling
        // `scheduler.promote` so the reclassification happens inside `run()`'s
        // in-transit check): `v1` moves to P0 and `pump()` must immediately wake `v2`!
        v1Handle.promote(to: .critical)
        await v0Gate.open()
        try await v0.value
        await v1Started.wait()

        let v2DispatchDeadline = Date().addingTimeInterval(3)
        while !v2Started.get(), Date() < v2DispatchDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let v2DispatchedWhileV1Held = v2Started.get()
        XCTAssertTrue(v2DispatchedWhileV1Held, "In-transit P1->P0 reclassification must pump pendingVisible immediately")
        if !v2DispatchedWhileV1Held {
            await v1Gate.open()
        }
        try await v2.value

        if v2DispatchedWhileV1Held {
            let whileV1StillHeld = await p1PumpScheduler.stats()
            XCTAssertEqual(whileV1StillHeld.activeP0, 1, "v1 must occupy activeP0 after in-transit P1->P0 reclassification")
            XCTAssertEqual(whileV1StillHeld.activeP1, 0, "v2 must have already run and released activeP1 while v1 stays held")
            XCTAssertEqual(whileV1StillHeld.pendingP1, 0, "v2 must not be stranded in pendingVisible")
        }

        await v1Gate.open()
        try await v1.value
        let p1PumpDrained = await p1PumpScheduler.stats()
        XCTAssertEqual(p1PumpDrained.activeP0, 0)
        XCTAssertEqual(p1PumpDrained.activeP1, 0)
        XCTAssertEqual(p1PumpDrained.pendingP1, 0)
    }

    func testMediaSchedulerActiveVisiblePromotionInTransitCapacityAndCatalogIsolation() async throws {
        // 1. Active P1 job promoted to P0 immediately frees its P1 permit for queued P1 work.
        let activeVisScheduler = PrimerMediaScheduler(maxCritical: 2, maxVisible: 1, maxPrefetch: 1)
        let activeV1Started = P33Gate()
        let activeV1Gate = P33Gate()
        let activeV2Ran = P33LockedBox<Bool>(false)
        let activeV1Handle = PrimerMediaJobHandle(initialPriority: .visible)

        let activeV1 = Task {
            try await activeVisScheduler.run(key: "img_a", priority: .visible, jobHandle: activeV1Handle) {
                await activeV1Started.open()
                await activeV1Gate.wait()
            }
        }
        await activeV1Started.wait()
        let activeV2 = Task {
            try await activeVisScheduler.run(key: "img_b", priority: .visible) {
                activeV2Ran.set(true)
            }
        }
        let waitActiveV2Queue = Date().addingTimeInterval(3)
        while await activeVisScheduler.stats().pendingP1 < 1, Date() < waitActiveV2Queue {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        activeV1Handle.promote(to: .critical)
        await activeVisScheduler.promoteJobs([
            PrimerMediaScheduler.JobPromotion(handleId: activeV1Handle.id, key: "img_a", priority: .critical)
        ])
        let waitActiveV2Dispatch = Date().addingTimeInterval(3)
        while !activeV2Ran.get(), Date() < waitActiveV2Dispatch {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let activeV2Dispatched = activeV2Ran.get()
        XCTAssertTrue(activeV2Dispatched, "Promoting running P1 job to P0 must free P1 slot immediately")
        if !activeV2Dispatched {
            await activeV1Gate.open()
        }
        try await activeV2.value
        if activeV2Dispatched {
            let afterActiveV1Promo = await activeVisScheduler.stats()
            XCTAssertEqual(afterActiveV1Promo.activeP0, 1)
            XCTAssertEqual(afterActiveV1Promo.activeP1, 0)
        }

        await activeV1Gate.open()
        try await activeV1.value
        let activeVisDrained = await activeVisScheduler.stats()
        XCTAssertEqual(activeVisDrained.activeP0, 0)
        XCTAssertEqual(activeVisDrained.activeP1, 0)

        // 2. In-transit P1 -> P0 promotion must strictly enforce maxCritical capacity
        //    AND enqueue `capV1` in pendingCritical BEFORE pumping `pendingVisible`,
        //    so a sibling queued P1 (`capV2`) never jumps ahead of promoted P0 `capV1`.
        let capScheduler = PrimerMediaScheduler(maxCritical: 1, maxVisible: 1, maxPrefetch: 1)
        let c0Started = P33Gate()
        let c0Gate = P33Gate()
        let capV0Started = P33Gate()
        let capV0Gate = P33Gate()
        let capV1Started = P33LockedBox<Bool>(false)
        let capV2Started = P33LockedBox<Bool>(false)
        let capV1Handle = PrimerMediaJobHandle(initialPriority: .visible)

        let c0 = Task {
            try await capScheduler.run(key: "c0", priority: .critical) {
                await c0Started.open()
                await c0Gate.wait()
            }
        }
        let capV0 = Task {
            try await capScheduler.run(key: "cap_v0", priority: .visible) {
                await capV0Started.open()
                await capV0Gate.wait()
            }
        }
        await c0Started.wait()
        await capV0Started.wait()

        let capV1 = Task {
            try await capScheduler.run(key: "cap_v1", priority: .visible, jobHandle: capV1Handle) {
                capV1Started.set(true)
            }
        }
        let capV1QueueDeadline = Date().addingTimeInterval(3)
        while await capScheduler.stats().pendingP1 < 1, Date() < capV1QueueDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let capV2 = Task {
            try await capScheduler.run(key: "cap_v2", priority: .visible) {
                capV2Started.set(true)
            }
        }
        let capV2QueueDeadline = Date().addingTimeInterval(3)
        while await capScheduler.stats().pendingP1 < 2, Date() < capV2QueueDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        capV1Handle.promote(to: .critical)
        await capV0Gate.open()
        try await capV0.value

        let capPendingDeadline = Date().addingTimeInterval(3)
        while await capScheduler.stats().pendingP0 < 1, Date() < capPendingDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let capStats = await capScheduler.stats()
        XCTAssertEqual(capStats.activeP0, 1, "In-transit P1->P0 promotion must not exceed maxCritical == 1")
        XCTAssertEqual(capStats.pendingP0, 1, "Saturated P0 destination must queue the in-transit promoted waiter")
        XCTAssertEqual(capStats.activeP1, 0, "Queued P1 sibling must not start ahead of promoted pending P0")
        XCTAssertEqual(capStats.pendingP1, 1, "Queued P1 sibling must remain queued while pendingCritical is non-empty")
        XCTAssertFalse(capV1Started.get(), "capV1 must not execute while c0 holds the sole P0 slot")
        XCTAssertFalse(capV2Started.get(), "capV2 must not jump ahead of promoted pending P0 capV1")

        await c0Gate.open()
        try await c0.value
        try await capV1.value
        try await capV2.value
        XCTAssertTrue(capV1Started.get())
        XCTAssertTrue(capV2Started.get())
        let capDrained = await capScheduler.stats()
        XCTAssertEqual(capDrained.activeP0, 0)
        XCTAssertEqual(capDrained.activeP1, 0)
        XCTAssertEqual(capDrained.pendingP0, 0)
        XCTAssertEqual(capDrained.pendingP1, 0)

        // 3. Promoting a running P1 job while maxCritical is ALREADY saturated
        //    must preserve maxCritical AND retain the desired tier so once P0
        //    frees up, the running P1 immediately shifts to P0 and unblocks queued P1.
        let satScheduler = PrimerMediaScheduler(maxCritical: 1, maxVisible: 1, maxPrefetch: 1)
        let satP0Started = P33Gate()
        let satP0Gate = P33Gate()
        let satP1Started = P33Gate()
        let satP1Gate = P33Gate()
        let satQueuedP1Ran = P33LockedBox<Bool>(false)
        let satP1Handle = PrimerMediaJobHandle(initialPriority: .visible)

        let satP0 = Task {
            try await satScheduler.run(key: "sat_p0", priority: .critical) {
                await satP0Started.open()
                await satP0Gate.wait()
            }
        }
        let satP1 = Task {
            try await satScheduler.run(key: "sat_p1", priority: .visible, jobHandle: satP1Handle) {
                await satP1Started.open()
                await satP1Gate.wait()
            }
        }
        await satP0Started.wait()
        await satP1Started.wait()

        let satQueuedP1 = Task {
            try await satScheduler.run(key: "sat_p1_queued", priority: .visible) {
                satQueuedP1Ran.set(true)
            }
        }
        let satQueueDeadline = Date().addingTimeInterval(3)
        while await satScheduler.stats().pendingP1 < 1, Date() < satQueueDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        satP1Handle.promote(to: .critical)
        await satScheduler.promoteJobs([
            PrimerMediaScheduler.JobPromotion(handleId: satP1Handle.id, key: "sat_p1", priority: .critical)
        ])
        let satStats = await satScheduler.stats()
        XCTAssertEqual(satStats.activeP0, 1, "Promoting running P1 while maxCritical == 1 is saturated must not exceed maxCritical")
        XCTAssertEqual(satStats.activeP1, 1, "Running P1 must retain its P1 permit while P0 is at capacity")
        XCTAssertEqual(satStats.pendingP1, 1, "Queued P1 must not be admitted beyond configured concurrency caps")
        XCTAssertFalse(satQueuedP1Ran.get())

        // Release P0 while `satP1` is STILL running -> `satP1` must immediately
        // shift into the freed P0 slot and unblock `satQueuedP1` in P1!
        await satP0Gate.open()
        try await satP0.value
        let satReconcileDeadline = Date().addingTimeInterval(3)
        while !satQueuedP1Ran.get(), Date() < satReconcileDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let satQueuedDispatched = satQueuedP1Ran.get()
        XCTAssertTrue(satQueuedDispatched, "Once P0 capacity frees up, deferred active P1->P0 promotion must reconcile and unblock pendingVisible")
        if !satQueuedDispatched {
            await satP1Gate.open()
        }
        try await satQueuedP1.value
        if satQueuedDispatched {
            let whileSatP1StillHeld = await satScheduler.stats()
            XCTAssertEqual(whileSatP1StillHeld.activeP0, 1, "satP1 must now occupy activeP0")
            XCTAssertEqual(whileSatP1StillHeld.activeP1, 0, "satQueuedP1 must have run and released activeP1 while satP1 stays held")
        }

        await satP1Gate.open()
        try await satP1.value
        let satDrained = await satScheduler.stats()
        XCTAssertEqual(satDrained.activeP0, 0)
        XCTAssertEqual(satDrained.activeP1, 0)
        XCTAssertEqual(satDrained.pendingP1, 0)

        // 3b. Back-to-back promote(key:to:.visible) + promote(key:to:.critical)
        //     without mutating a jobHandle must track the visible handoff and
        //     execute the job at P0 rather than losing the second promotion.
        let handoffScheduler = PrimerMediaScheduler(maxCritical: 1, maxVisible: 1, maxPrefetch: 1)
        let hBlockerStarted = P33Gate()
        let hBlockerGate = P33Gate()
        let hJobStarted = P33Gate()
        let hJobGate = P33Gate()

        let hBlocker = Task {
            try await handoffScheduler.run(key: "h_blocker", priority: .prefetch) {
                await hBlockerStarted.open()
                await hBlockerGate.wait()
            }
        }
        await hBlockerStarted.wait()

        let hJob = Task {
            try await handoffScheduler.run(key: "h_target", priority: .prefetch) {
                await hJobStarted.open()
                await hJobGate.wait()
            }
        }
        let hQueueDeadline = Date().addingTimeInterval(3)
        while await handoffScheduler.stats().pendingP2 < 1, Date() < hQueueDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        // First promote moves `h_target` from pendingPrefetch -> pendingVisible ->
        // immediately handed off into `startingHandoffs` (`.visible`). Second
        // promote immediately upgrades it to `.critical` across the visible handoff!
        await handoffScheduler.promote(key: "h_target", to: .visible)
        await handoffScheduler.promote(key: "h_target", to: .critical)
        await hJobStarted.wait()
        let handoffStats = await handoffScheduler.stats()
        XCTAssertEqual(handoffStats.activeP0, 1, "Visible-handoff promotion to P0 must account the job in activeP0")
        XCTAssertEqual(handoffStats.activeP1, 0)

        await hJobGate.open()
        try await hJob.value
        await hBlockerGate.open()
        await handoffScheduler.cancelAll()
        _ = try? await hBlocker.value
        let handoffDrained = await handoffScheduler.stats()
        XCTAssertEqual(handoffDrained.activeP0, 0)
        XCTAssertEqual(handoffDrained.activeP1, 0)
        XCTAssertEqual(handoffDrained.activeP2, 0)

        // 4. Per-job `promoteJobs` must NEVER elevate independent catalog P2 jobs
        //    sharing the same SHA-256: only edge jobs consume P0 permits, catalog
        //    jobs remain exempt only while foreground demand lasts, and a new
        //    critical plan preempts them immediately after edge cancellation.
        let isoScheduler = PrimerMediaScheduler(maxCritical: 2, maxVisible: 2, maxPrefetch: 2)
        let catalogStarted = P33CounterGate(target: 2)
        let catalogPreempted = P33CounterGate(target: 2)
        let edgeStarted = P33CounterGate(target: 2)
        let edgeGate = P33Gate()
        let h1 = PrimerMediaJobHandle(initialPriority: .prefetch)
        let h2 = PrimerMediaJobHandle(initialPriority: .prefetch)

        func makeCatalogJob(_ key: String) -> Task<Void, Error> {
            let attempts = P33LockedBox<Int>(0)
            return Task {
                try await isoScheduler.run(key: key, priority: .prefetch) {
                    let attempt = attempts.mutate { n -> Int in
                        n += 1
                        return n
                    }
                    if attempt == 1 {
                        await catalogStarted.increment()
                        do {
                            try await Task.sleep(nanoseconds: 10_000_000_000)
                        } catch is CancellationError {
                            await catalogPreempted.increment()
                            throw CancellationError()
                        }
                    }
                }
            }
        }

        let catalog1 = makeCatalogJob("shared_sha_1")
        let catalog2 = makeCatalogJob("shared_sha_2")
        await catalogStarted.wait()

        let edge1 = Task {
            try await isoScheduler.run(key: "shared_sha_1", priority: .prefetch, jobHandle: h1) {
                await edgeStarted.increment()
                await edgeGate.wait()
                try Task.checkCancellation()
            }
        }
        let edge2 = Task {
            try await isoScheduler.run(key: "shared_sha_2", priority: .prefetch, jobHandle: h2) {
                await edgeStarted.increment()
                await edgeGate.wait()
                try Task.checkCancellation()
            }
        }
        let isoQueueDeadline = Date().addingTimeInterval(3)
        while await isoScheduler.stats().pendingP2 < 2, Date() < isoQueueDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        h1.promote(to: .critical)
        h2.promote(to: .critical)
        await isoScheduler.promoteJobs([
            PrimerMediaScheduler.JobPromotion(handleId: h1.id, key: "shared_sha_1", priority: .critical),
            PrimerMediaScheduler.JobPromotion(handleId: h2.id, key: "shared_sha_2", priority: .critical),
        ])
        await edgeStarted.wait()

        let duringEdgeForeground = await isoScheduler.stats()
        XCTAssertEqual(duringEdgeForeground.activeP0, 2, "Only the 2 edge jobs may occupy P0 (not 4 with catalog jobs)")
        XCTAssertEqual(duringEdgeForeground.activeP2, 2, "Catalog P2 jobs stay protected while edge foreground demand is active")

        // Cancel the edge jobs -> P0 permits drop to 0, catalog jobs stay at P2 (NOT elevated).
        edge1.cancel()
        edge2.cancel()
        await edgeGate.open()
        _ = try? await edge1.value
        _ = try? await edge2.value

        let afterEdgeCancelDeadline = Date().addingTimeInterval(3)
        while await isoScheduler.stats().activeP0 > 0, Date() < afterEdgeCancelDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let afterEdgeCancel = await isoScheduler.stats()
        XCTAssertEqual(afterEdgeCancel.activeP0, 0, "Cancelling edge jobs must release all P0 permits")

        // A new critical plan must start IMMEDIATELY and preempt both background catalog P2 jobs!
        let criticalPlanStarted = P33Gate()
        let criticalPlanGate = P33Gate()
        let criticalPlan = Task {
            try await isoScheduler.run(key: "new_critical_plan", priority: .critical) {
                await criticalPlanStarted.open()
                await criticalPlanGate.wait()
            }
        }
        await criticalPlanStarted.wait()
        await catalogPreempted.wait()
        let preemptDrainDeadline = Date().addingTimeInterval(3)
        while await isoScheduler.stats().activeP2 > 0, Date() < preemptDrainDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let duringNewPlan = await isoScheduler.stats()
        XCTAssertEqual(duringNewPlan.activeP0, 1)
        XCTAssertEqual(duringNewPlan.activeP2, 0, "Background catalog jobs must not remain elevated after edge closes")

        await criticalPlanGate.open()
        try await criticalPlan.value
        await isoScheduler.cancelAll()
        _ = try? await catalog1.value
        _ = try? await catalog2.value

        // 5. While a preempted P2 job promoted to P0 is still unwinding, queued
        //    unrelated P2 work MUST remain paused even if the original foreground
        //    job finishes first.
        let unwindScheduler = PrimerMediaScheduler(maxCritical: 1, maxVisible: 1, maxPrefetch: 2)
        let unwindStarted = P33Gate()
        let unwindCancelCaught = P33Gate()
        let unwindRelease = P33Gate()
        let unwindAttempts = P33LockedBox<Int>(0)
        let bgStartedWhileUnwinding = P33LockedBox<Bool>(false)
        let unwindHandle = PrimerMediaJobHandle(initialPriority: .prefetch)

        let unwindingJob = Task {
            try await unwindScheduler.run(key: "unwind_target", priority: .prefetch, jobHandle: unwindHandle) {
                let attempt = unwindAttempts.mutate { n -> Int in
                    n += 1
                    return n
                }
                if attempt == 1 {
                    await unwindStarted.open()
                    do {
                        try await Task.sleep(nanoseconds: 10_000_000_000)
                    } catch is CancellationError {
                        await unwindCancelCaught.open()
                        // Hold unwinding open until the test verifies queued P2 stays paused.
                        await unwindRelease.wait()
                        throw CancellationError()
                    }
                }
                return "recovered_at_p0"
            }
        }
        await unwindStarted.wait()

        // Preempt `unwindingJob` with a short P0 job, then queue an unrelated P2 job.
        let preemptorStarted = P33Gate()
        let preemptorGate = P33Gate()
        let preemptor = Task {
            try await unwindScheduler.run(key: "preemptor", priority: .critical) {
                await preemptorStarted.open()
                await preemptorGate.wait()
            }
        }
        await preemptorStarted.wait()
        await unwindCancelCaught.wait()

        let unrelatedBg = Task {
            try await unwindScheduler.run(key: "bg_unrelated", priority: .prefetch) {
                bgStartedWhileUnwinding.set(true)
            }
        }
        let unwindQueueDeadline = Date().addingTimeInterval(3)
        while await unwindScheduler.stats().pendingP2 < 1, Date() < unwindQueueDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        // Promote the unwinding job to P0, then finish `preemptor` BEFORE unwinding completes!
        unwindHandle.promote(to: .critical)
        await unwindScheduler.promoteJobs([
            PrimerMediaScheduler.JobPromotion(handleId: unwindHandle.id, key: "unwind_target", priority: .critical)
        ])
        await preemptorGate.open()
        try await preemptor.value

        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(
            bgStartedWhileUnwinding.get(),
            "Unrelated queued P2 work must remain paused while a promoted P0 retry is still unwinding"
        )

        await unwindRelease.open()
        let recovered = try await unwindingJob.value
        XCTAssertEqual(recovered, "recovered_at_p0")
        try await unrelatedBg.value
        XCTAssertTrue(bgStartedWhileUnwinding.get())
    }

    // MARK: - 2. PrimerProductDiskCache Complete Warm Ownership Check

    func testProductDiskCacheCompleteWarmSnapshotGatesOnClearEntitlements() {
        let cache = PrimerProductDiskCache(directory: tempDir)
        XCTAssertFalse(cache.hasCompleteWarmSnapshot(), "Empty cache is not warm")

        let annual = PrimerStoreProduct(
            id: "pro_annual",
            title: "Pro Annual",
            price: "$49.99",
            period: "year",
            perMonth: "$4.17",
            owned: false,
            offer: nil
        )
        cache.store(product: annual)
        XCTAssertTrue(cache.hasCompleteWarmSnapshot(), "Warm product + entitlement snapshot should pass")

        // Signing out / switching users calls clearEntitlements(), which preserves
        // catalog metadata but clears ownership snapshots -> MUST return false!
        cache.clearEntitlements()
        XCTAssertEqual(cache.cachedProductIDs(), ["pro_annual"])
        XCTAssertFalse(
            cache.hasCompleteWarmSnapshot(),
            "After clearEntitlements(), wait_reads must conservatively wait for live ownership hydration"
        )

        // Once live ownership is hydrated for the current epoch, complete warm snapshot returns true again.
        cache.store(entitlement: "pro_annual", owned: false)
        XCTAssertTrue(cache.hasCompleteWarmSnapshot())

        // Clearing unowned entitlements after restore() drops unowned entries -> returns false until refreshed.
        cache.clearUnownedEntitlements()
        XCTAssertFalse(cache.hasCompleteWarmSnapshot())
    }

    func testProductDiskCacheEntitlementRevisionFencePreventsStalePrewarmClobberingPurchase() {
        let cache = PrimerProductDiskCache(directory: tempDir)
        let epoch = cache.currentEpoch()
        let unownedAnnual = PrimerStoreProduct(
            id: "pro_annual",
            title: "Pro Annual",
            price: "$49.99",
            period: "year",
            perMonth: "$4.17",
            owned: false,
            offer: nil
        )
        cache.store(product: unownedAnnual, expectedEpoch: epoch)

        // Background StoreKit prewarm starts and captures the current entitlement revision.
        let prewarmRev = cache.entitlementRevision(for: "pro_annual")

        // User completes a purchase while the background prewarm read is still in flight!
        cache.store(entitlement: "pro_annual", owned: true, expectedEpoch: epoch)
        XCTAssertEqual(cache.has(entitlement: "pro_annual"), true)

        // Slower background prewarm returns stale `owned: false` with the same epoch but older revision -> MUST be discarded!
        cache.store(
            product: unownedAnnual,
            expectedEpoch: epoch,
            expectedEntitlementRevision: prewarmRev
        )
        XCTAssertEqual(cache.has(entitlement: "pro_annual"), true, "Stale background prewarm must not overwrite a newer purchase")
        XCTAssertEqual(cache.product(for: "pro_annual")?.owned, true)

        // After `clearEntitlements()`, a product has NO entitlement entry. A restore calling
        // `clearUnownedEntitlements()` must STILL advance its revision so an in-flight `owned: false`
        // prewarm cannot recreate a stale negative entry and mark the cache complete!
        cache.clearEntitlements()
        let postClearEpoch = cache.currentEpoch()
        let postClearRev = cache.entitlementRevision(for: "pro_annual")
        cache.clearUnownedEntitlements(expectedEpoch: postClearEpoch)
        cache.store(
            product: unownedAnnual,
            expectedEpoch: postClearEpoch,
            expectedEntitlementRevision: postClearRev
        )
        XCTAssertNil(cache.has(entitlement: "pro_annual"), "clearUnownedEntitlements must fence in-flight negative reads even without an existing entry")
        XCTAssertFalse(cache.hasCompleteWarmSnapshot())
    }

    #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)

    // MARK: - 3. Warm-Cache Synchronous Fast Path (Zero Shimmer, Zero Empty VSYNC #1)

    func testWarmCachedImageOpensSynchronouslyWithZeroShimmerAndZeroAsyncAssetFetches() async throws {
        let planBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/views-picture/plan.bin"))
        let heroBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/views-picture/assets/hero.png"))
        let heroSha = Self.sha256Hex(heroBytes)

        // Pre-populate PrimerFiles with verified hero.png on disk.
        let filesDir = tempDir.appendingPathComponent("warm-files", isDirectory: true)
        let files = PrimerFiles(directory: filesDir, session: .shared)
        _ = try await files.ingestVerifiedBlob(sha256: heroSha, bytes: heroBytes, expectedSize: heroBytes.count)

        let entry = try Self.signedExperience(
            experienceId: "exp_warm_picture",
            planBytes: planBytes,
            assets: [(path: "assets/hero.png", kind: "image", key: "assets/hero.png", contentType: "image/png", bytes: heroBytes)]
        )
        let publication = try XCTUnwrap(
            PrimerPublication(syncEntry: entry, defaultEnvironment: "test", trustedKeys: Self.testDevTrustRoots)
        )

        // Use a PrimerByteSource backed by PrimerFiles and track async fetches (must be ZERO!).
        let asyncAskCount = P33LockedBox<Int>(0)
        let byteSource = PrimerByteSource(
            publication: publication,
            base: URL(string: "https://cdn.nuxie.dev")!,
            files: files
        ) { asking in
            if asking {
                asyncAskCount.mutate { $0 += 1 }
            }
        }

        let metrics = PrimerStartupMetrics()
        metrics.recordCacheHydrated(isWarmCache: true)

        let reports = P33LockedBox<[NuxMachineEdgeReport]>([])
        let mediaComplete = P33LockedBox<Bool>(false)
        let session = try NuxMachineSession(plan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: P33NoopStore(),
            bytes: byteSource,
            allowPlaceholderImages: true,
            onScreen1MediaComplete: {
                mediaComplete.set(true)
                metrics.recordScreen1MediaComplete()
            },
            onReport: { report in
                reports.mutate { $0.append(report) }
            }
        )

        await edge.start(event: "opened", now: 1_000)

        let stack = await edge.stack
        let shown = try XCTUnwrap(stack.last?.shown, "Warm start must present Screen 1 immediately")
        let player = await edge.screen(for: shown)
        XCTAssertNotNil(player, "Warm cached launch must open player synchronously on start (zero empty VSYNC #1)")
        let log = await edge.log
        XCTAssertTrue(log.contains(.opened(shown)), "Warm start must open immediately")
        XCTAssertFalse(log.contains(.held(shown)), "Warm cached launch must NEVER enter .held")
        XCTAssertEqual(asyncAskCount.get(), 0, "Warm Tier-0 sync hit must not trigger async byte fetches")
        XCTAssertTrue(mediaComplete.get(), "Warm cached Screen 1 has all media ready immediately")

        // Verify no `.assets(.waiting(...))` report was ever emitted (zero shimmer!).
        let waitingReported = reports.get().contains { report in
            if case .delivered(_, let rows) = report {
                return rows.contains { row in
                    if case .assets(.waiting) = row { return true }
                    return false
                }
            }
            return false
        }
        XCTAssertFalse(waitingReported, "Warm cached launch must not emit .assets(.waiting) / shimmer")
        XCTAssertFalse(metrics.snapshot().warmCacheShimmerShown)
        XCTAssertNotNil(metrics.snapshot().tScreen1MediaCompleteMs)

        // Single VSYNC #1 steps the already-open player immediately (zero wasted empty VSYNC!).
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_016)
        let stillWaiting = await edge.waitingForFrame()
        XCTAssertFalse(stillWaiting, "Single frame tick on warm Screen 1 must step and settle cleanly")

        try await edge.close()
        await files.close()
    }

    // MARK: - 4. Uncached Sized Picture Opens With Placeholder, Goes Idle, Hot-Swaps & Wakes Frame Loop

    func testUncachedSizedPictureOpensImmediatelyGoesIdleThenHotSwapsAndWakesFrameLoop() async throws {
        let planBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/views-picture/plan.bin"))
        let heroBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/views-picture/assets/hero.png"))

        let gatedSource = P33GatedByteSource(files: ["assets/hero.png": heroBytes])
        let reports = P33LockedBox<[NuxMachineEdgeReport]>([])
        let mediaComplete = P33LockedBox<Bool>(false)
        let session = try NuxMachineSession(plan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: P33NoopStore(),
            bytes: gatedSource,
            allowPlaceholderImages: true,
            onScreen1MediaComplete: { mediaComplete.set(true) },
            onReport: { report in reports.mutate { $0.append(report) } }
        )
        let frameAsked = P33LockedBox<Int>(0)
        edge.frameAsks.listen {
            frameAsked.mutate { $0 += 1 }
        }

        // Start while `assets/hero.png` is still blocked in flight!
        await edge.start(event: "opened", now: 1_000)

        let stack = await edge.stack
        let shown = try XCTUnwrap(stack.last?.shown)
        let initialPlayerOpt = await edge.screen(for: shown)
        let initialPlayer = try XCTUnwrap(
            initialPlayerOpt,
            "Uncached positive-dimension picture must NOT block Screen 1 open"
        )
        let log = await edge.log
        XCTAssertTrue(log.contains(.opened(shown)))
        XCTAssertFalse(log.contains(.held(shown)))
        XCTAssertFalse(mediaComplete.get(), "Media complete must wait until placeholder image finishes downloading")

        // Wait until the background P1 fetch for `assets/hero.png` has been requested.
        await gatedSource.waitUntilRequested("assets/hero.png")
        XCTAssertEqual(gatedSource.requestedPriority(for: "assets/hero.png"), .visible)

        // Step the screen until the static screen settles and goes completely IDLE (paused CADisplayLink).
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_016)
        let idleBeforeImage = await edge.waitingForFrame()
        XCTAssertFalse(idleBeforeImage, "Static placeholder Screen 1 must go idle before late image arrives")
        let asksBeforeArrival = frameAsked.get()

        // NOW release the real hero.png bytes while the screen is IDLE!
        await gatedSource.release("assets/hero.png")

        // Wait for `assetArrived` to wake the idle frame loop.
        let deadline = Date().addingTimeInterval(3)
        while frameAsked.get() == asksBeforeArrival, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertGreaterThan(
            frameAsked.get(),
            asksBeforeArrival,
            "Late placeholder image arrival MUST wake the idle frame loop"
        )
        let waitingAfterArrival = await edge.waitingForFrame()
        XCTAssertTrue(waitingAfterArrival, "Edge must report waitsForFrame == true after late image arrival")

        // Run the single woken frame: hot-swaps texture via `player.registerImage(...)` and steps in place!
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_050)
        let fault = await edge.fault
        XCTAssertNil(fault, "Live placeholder image upgrade must succeed without fault")
        let upgradedOpt = await edge.screen(for: shown)
        let playerAfterUpgrade = try XCTUnwrap(upgradedOpt)
        XCTAssertTrue(playerAfterUpgrade === initialPlayer, "Live image hot-swap must reuse the open player without teardown")
        XCTAssertTrue(mediaComplete.get(), "onScreen1MediaComplete must fire once deferred picture upgrades")

        try await edge.close()
    }

    // MARK: - 4b. Deferred Picture Failure Enters Recovery, Closes Player & Try Again Recovers

    func testDeferredPictureFailureDemotesToRecoveryAndRefreshAssetsRecovers() async throws {
        let planBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/views-picture/plan.bin"))
        let heroBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/views-picture/assets/hero.png"))

        let flakeySource = P33FlakeyByteSource(files: ["assets/hero.png": heroBytes], failNextPaths: ["assets/hero.png"])
        let reports = P33LockedBox<[NuxMachineEdgeReport]>([])
        let session = try NuxMachineSession(plan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: NuxMachineStandInStorePlaceholder(),
            bytes: flakeySource,
            allowPlaceholderImages: true,
            onReport: { report in reports.mutate { $0.append(report) } }
        )

        await edge.start(event: "opened", now: 1_000)
        let stack = await edge.stack
        let shown = try XCTUnwrap(stack.last?.shown)
        // Opens initially with placeholder while hero.png is in flight, then steps to idle.
        let openedInitiallyOpt = await edge.screen(for: shown)
        let openedInitially = try XCTUnwrap(openedInitiallyOpt)
        try await openedInitially.enableSemantics()
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_008)
        let idleBeforeFailure = await edge.waitingForFrame()
        XCTAssertFalse(idleBeforeFailure, "Placeholder screen must settle idle before late failure arrives")

        // Release failing attempt #1 -> wakes idle edge, suspends external player behind recovery, and reports `.assets(.failed(...))`!
        await flakeySource.release(attempt: 1)
        await edge.assetsAnswered()
        let wokenByFailure = await edge.waitingForFrame()
        XCTAssertTrue(wokenByFailure, "Deferred picture failure must wake idle frame loop for recovery")
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_016)

        let playerAfterFailure = await edge.screen(for: shown)
        XCTAssertNil(playerAfterFailure, "Failed deferred picture must hide placeholder player behind recovery view")
        let idleDuringRecovery = await edge.waitingForFrame()
        XCTAssertFalse(idleDuringRecovery, "Suspended screen behind recovery must not spin frame requests")
        let sawFailure = reports.get().contains { report in
            if case .delivered(_, let rows) = report {
                return rows.contains { row in
                    if case .assets(.failed(let failures)) = row {
                        return failures.map(\.path) == ["assets/hero.png"]
                    }
                    return false
                }
            }
            return false
        }
        XCTAssertTrue(sawFailure, "Deferred picture failure must propagate .assets(.failed) to presenter/recovery UI")

        // Tap "Try Again" (`refreshAssets()`) -> attempt #2 succeeds -> hot-swaps verified bytes onto
        // the PRESERVED mounted player (preserving session-consumed scene writes, controls, and layout)!
        await edge.refreshAssets()
        await flakeySource.release(attempt: 2)
        await edge.assetsAnswered()
        let wokenByRecovery = await edge.waitingForFrame()
        XCTAssertTrue(wokenByRecovery, "Retry asset arrival must wake frame loop to resume mounted player")
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_050)
        let playerAfterRecoveryOpt = await edge.screen(for: shown)
        let playerAfterRecovery = try XCTUnwrap(playerAfterRecoveryOpt, "Successful Try Again retry must restore mounted player")
        XCTAssertTrue(
            playerAfterRecovery === openedInitially,
            "Try Again recovery must preserve the mounted player so session-consumed scene writes are not discarded"
        )

        // Render a frame offscreen with semantics capture AND pixel readback to verify
        // the recovered screen genuinely renders the mounted scene (NOT blank clear color)!
        try await playerAfterRecovery.setLayoutSize(width: 390, height: 844)
        try await playerAfterRecovery.resize(pixelWidth: 390, pixelHeight: 844)
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_066)
        if let device = MTLCreateSystemDefaultDevice() {
            let drawingOpt = await edge.drawing(for: shown)
            let drawing = try XCTUnwrap(drawingOpt)
            let (width, height) = (390, 844)
            let drawableOpt: NuxieNativeDrawable? = await MainActor.run {
                let layer = CAMetalLayer()
                layer.device = device
                layer.pixelFormat = .bgra8Unorm
                layer.framebufferOnly = false
                layer.drawableSize = CGSize(width: width, height: height)
                layer.maximumDrawableCount = 2
                layer.allowsNextDrawableTimeout = true
                return layer.nextDrawable().map(NuxieNativeDrawable.init)
            }
            if let nativeDrawable = drawableOpt {
                let bytesPerRow = (width * 4 + 255) & ~255
                let buffer = try XCTUnwrap(device.makeBuffer(length: bytesPerRow * height, options: .storageModeShared))
                let renderedGate = P33Gate()
                let rendered = try await drawing.player.renderFrame(
                    layoutScaleFactor: 1.0,
                    drawable: .available(nativeDrawable),
                    clearColor: 0x00000000,
                    readback: NuxieNativeFrameReadback(buffer: buffer, bytesPerRow: bytesPerRow),
                    capturesSemantics: true,
                    completion: { Task { await renderedGate.open() } }
                )
                await renderedGate.wait()
                XCTAssertEqual(rendered.outcome.disposition, .presented)
                let semanticsAfterRecovery = try XCTUnwrap(rendered.semantics)
                XCTAssertFalse(
                    semanticsAfterRecovery.tree.nodes.isEmpty,
                    "Recovered player must retain mounted scene nodes (buttons/images) rather than an empty blank scene"
                )
                let ptr = buffer.contents().assumingMemoryBound(to: UInt8.self)
                var hasNonClearPixel = false
                for y in stride(from: 0, to: height, by: 4) where !hasNonClearPixel {
                    let row = ptr + y * bytesPerRow
                    for x in stride(from: 0, to: width, by: 4) {
                        let px = row + x * 4
                        if px[0] != 0 || px[1] != 0 || px[2] != 0 || px[3] != 0 {
                            hasNonClearPixel = true
                            break
                        }
                    }
                }
                XCTAssertTrue(hasNonClearPixel, "Recovered frame must draw real non-clear scene/image pixels after Try Again")
            }
        }

        try await edge.close()
    }

    @MainActor
    func testScreenViewControllerSuspendsInputAndAccessibilityDuringLateRecovery() async throws {
        let planBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/views-picture/plan.bin"))
        let heroBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/views-picture/assets/hero.png"))
        let gatedSource = P33GatedByteSource(files: ["assets/hero.png": heroBytes])
        let session = try NuxMachineSession(plan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: P33NoopStore(),
            bytes: gatedSource,
            allowPlaceholderImages: true,
            onReport: { _ in }
        )
        await edge.start(event: "opened", now: 1_000)
        let stack = await edge.stack
        let presented = try XCTUnwrap(stack.last)
        let loop = NuxMachineScreenLoop(edge: edge)
        let vc = NuxMachineScreenViewController(presenting: presented, loop: loop, assets: .ready)
        vc.loadViewIfNeeded()

        // Initially ready: underlying content view is interactive and accessible.
        let contentView = try XCTUnwrap(vc.view.subviews.first)
        XCTAssertTrue(contentView.isUserInteractionEnabled)
        XCTAssertFalse(contentView.accessibilityElementsHidden)

        // Late deferred-picture failure transitions directly from .ready -> .failed:
        // recovery shell takes over and suspends underlying content input & accessibility!
        vc.assets = .failed([NuxMachineAssetFailure(path: "assets/hero.png", reason: .unavailable)])
        XCTAssertFalse(contentView.isUserInteractionEnabled, "Underlying page input must be suspended while recovery covers the page")
        XCTAssertTrue(contentView.accessibilityElementsHidden, "Underlying page accessibility must be hidden while recovery covers the page")

        await gatedSource.release("assets/hero.png")
        loop.stop()
        try await edge.close()
    }

    func testEdgeCanStartDeferralPreventsSessionStartWhenAdmissionInvalidates() async throws {
        let planBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/two-starts-first/plan.bin"))
        let session = try NuxMachineSession(plan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: P33NoopStore(),
            bytes: P33GatedByteSource(files: [:]),
            canStart: { false },
            onReport: { _ in }
        )

        await edge.start(event: "opened", now: 1_000)
        let stack = await edge.stack
        XCTAssertTrue(stack.isEmpty, "Invalidated server admission must prevent session.start from presenting")
        let recordOpen = try await edge.recordOpen()
        XCTAssertFalse(recordOpen, "Invalidated server admission must not execute entry actions or open a record")
        try await edge.close()
    }

    @MainActor
    func testSurfaceCancelActivePointersFreesAll64PointerSlotsWithoutLeaking() {
        let surface = NuxMachineSurfaceView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        var delivered: [NuxieNativePointerEvent] = []
        surface.onPointers = { delivered.append(contentsOf: $0) }

        // Occupy all 64 active pointer slots simultaneously.
        let tokens = (0..<64).map { _ in NSObject() }
        let touches = tokens.enumerated().map { idx, obj in
            NuxMachineTouch(ObjectIdentifier(obj), at: CGPoint(x: Double(idx), y: 10), time: 1.0)
        }
        surface.deliver(touches, as: .down)
        XCTAssertEqual(delivered.count, 64)

        // Cancel all active pointers (as recovery shell takeover does) and release them.
        let exits = surface.cancelActivePointers()
        XCTAssertEqual(exits.count, 64)
        XCTAssertTrue(exits.allSatisfy { $0.kind == .exit })
        surface.released(exits)

        // Slot 1 MUST be immediately available again (zero leaked pointer IDs!).
        delivered.removeAll()
        let fresh = NSObject()
        surface.deliver([NuxMachineTouch(ObjectIdentifier(fresh), at: CGPoint(x: 20, y: 20), time: 2.0)], as: .down)
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered.first?.pointerID, 1)
    }

    func testEdgeDefersTextEditsDuringRecoveryAndConsumesAfterRetry() async throws {
        let planBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/views-picture/plan.bin"))
        let heroBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/views-picture/assets/hero.png"))

        let flakeySource = P33FlakeyByteSource(files: ["assets/hero.png": heroBytes], failNextPaths: ["assets/hero.png"])
        let session = try NuxMachineSession(plan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: P33NoopStore(),
            bytes: flakeySource,
            allowPlaceholderImages: true,
            onReport: { _ in }
        )

        await edge.start(event: "opened", now: 1_000)
        let stack = await edge.stack
        let shown = try XCTUnwrap(stack.last?.shown)
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_008)

        // Trigger deferred-picture failure -> enters recovery suspension.
        await flakeySource.release(attempt: 1)
        await edge.assetsAnswered()
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_016)

        // A text edit arriving while recovery pauses stepping must be deferred (not dropped/settled prematurely).
        let edit = NuxieNativeTextEdit(
            target: NuxieNativeSceneObject(localID: 1, path: [], rowKeys: []),
            kind: .replace,
            rangeStart: 0,
            rangeEnd: 0,
            selectionStart: 5,
            selectionEnd: 5,
            text: "hello"
        )
        let duringRecovery = await edge.frame(
            textEdits: [edit],
            on: shown,
            elapsedSeconds: 1.0 / 60.0,
            now: 1_024
        )
        XCTAssertTrue(duringRecovery.textEditsDeferred, "Text edits during recovery must be buffered and marked deferred")

        // Recover via Try Again -> post-recovery frame consumes buffered edits and reports textEditsDeferred == false!
        await edge.refreshAssets()
        await flakeySource.release(attempt: 2)
        await edge.assetsAnswered()
        let afterRecovery = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_050)
        XCTAssertFalse(afterRecovery.textEditsDeferred, "Post-recovery frame must consume buffered edits")

        try await edge.close()
    }

    // MARK: - 5. Default allowPlaceholderImages == false Preserves Blocking Wait Contract

    func testDefaultEdgeStillBlocksUncachedPictureWhenPlaceholdersDisabled() async throws {
        let planBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/views-picture/plan.bin"))
        let heroBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/views-picture/assets/hero.png"))

        let gatedSource = P33GatedByteSource(files: ["assets/hero.png": heroBytes])
        let session = try NuxMachineSession(plan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: P33NoopStore(),
            bytes: gatedSource,
            onReport: { _ in }
        )

        await edge.start(event: "opened", now: 1_000)
        let defaultStack = await edge.stack
        let shown = try XCTUnwrap(defaultStack.last?.shown)
        let heldPlayer = await edge.screen(for: shown)
        XCTAssertNil(heldPlayer, "Default allowPlaceholderImages=false must keep blocking legacy behavior")
        let log = await edge.log
        XCTAssertTrue(log.contains(.held(shown)))

        await gatedSource.release("assets/hero.png")
        try await edge.close()
    }

    // MARK: - 6. Bounded Sync Tier-0 Caps, Corrupt Rejection & Zero-Read Video Policy

    func testPrimerByteSourceSyncCacheCapsAndFailClosedChecks() async throws {
        let filesDir = tempDir.appendingPathComponent("byte-source-caps", isDirectory: true)
        let files = PrimerFiles(directory: filesDir, session: .shared)

        let smallImage = Data(repeating: 0x11, count: 1_024)
        let bigImage = Data(repeating: 0x22, count: 4_096)
        let shaderBytes = Data(repeating: 0x33, count: 512)
        let videoBytes = Data(repeating: 0x44, count: 2_048)

        _ = try await files.ingestVerifiedBlob(sha256: Self.sha256Hex(smallImage), bytes: smallImage, expectedSize: smallImage.count)
        _ = try await files.ingestVerifiedBlob(sha256: Self.sha256Hex(bigImage), bytes: bigImage, expectedSize: bigImage.count)
        _ = try await files.ingestVerifiedBlob(sha256: Self.sha256Hex(shaderBytes), bytes: shaderBytes, expectedSize: shaderBytes.count)
        // Write video file directly to sha256/ WITHOUT pre-creating video/<sha>.mp4
        // (simulating the initially-missing alias case after restart or cold download!).
        let videoSha = Self.sha256Hex(videoBytes)
        let shaDir = filesDir.appendingPathComponent("sha256", isDirectory: true)
        let storedVideo = shaDir.appendingPathComponent(videoSha)
        try videoBytes.write(to: storedVideo)

        let planBytes = Data("caps-plan".utf8)
        let entry = try Self.signedExperience(
            experienceId: "exp_caps",
            planBytes: planBytes,
            assets: [
                (path: "assets/small.png", kind: "image", key: "a/small.png", contentType: "image/png", bytes: smallImage),
                (path: "assets/big.png", kind: "image", key: "a/big.png", contentType: "image/png", bytes: bigImage),
                (path: "shaders/fx.rstb", kind: "shader", key: "a/fx.rstb", contentType: "application/octet-stream", bytes: shaderBytes),
                (path: "assets/clip.mp4", kind: "video", key: "a/clip.mp4", contentType: "video/mp4", bytes: videoBytes),
            ]
        )
        let pub = try XCTUnwrap(
            PrimerPublication(syncEntry: entry, defaultEnvironment: "test", trustedKeys: Self.testDevTrustRoots)
        )
        let source = PrimerByteSource(
            publication: pub,
            base: URL(string: "https://cdn.nuxie.dev")!,
            files: files
        ) { _ in }

        XCTAssertEqual(source.cachedBytesSync(for: "assets/small.png", maxBytes: 2_048), smallImage)
        XCTAssertNil(source.cachedBytesSync(for: "assets/big.png", maxBytes: 2_048), "Oversized cached image must bypass sync Tier 0")
        XCTAssertEqual(source.cachedShaderBytesSync(for: "shaders/fx.rstb", maxBytes: 2_048), shaderBytes)
        XCTAssertNil(source.cachedShaderBytesSync(for: "assets/small.png", maxBytes: 2_048), "Non-shader asset must fail closed in cachedShaderBytesSync")
        XCTAssertNil(source.cachedBytesSync(for: "assets/clip.mp4", maxBytes: 8_192), "Videos must never be read synchronously via cachedBytesSync")
        XCTAssertNil(
            source.cachedFileURLSync(for: "assets/clip.mp4"),
            "Unverified-in-process video must return nil from cachedFileURLSync so async P1 verifies SHA-256"
        )

        // Corrupt small.png in place on disk -> cachedBytesSync must fail closed and return nil,
        // AND `cachedBytesSyncWithCost` must report exact bytes read so failed verifications count
        // against the 4 MiB synchronous turn budget!
        let corruptPath = shaDir.appendingPathComponent(Self.sha256Hex(smallImage))
        try Data(repeating: 0xFF, count: smallImage.count).write(to: corruptPath)
        let corruptLookup = source.cachedBytesSyncWithCost(for: "assets/small.png", maxBytes: 2_048)
        XCTAssertNil(corruptLookup.data, "Corrupt cached file must fail closed on sync read")
        XCTAssertEqual(corruptLookup.bytesRead, smallImage.count, "Failed verification must charge bytesRead against sync budget")

        // Verify video asynchronously via ensureVideoFile (which creates the missing
        // hardlink alias and refreshes its ctime fingerprint!) -> cachedFileURLSync MUST
        // succeed immediately on the very first call afterwards!
        _ = try await files.ensureVideoFile(
            key: "a/clip.mp4",
            sha256: videoSha,
            sizeBytes: videoBytes.count,
            base: URL(string: "https://cdn.nuxie.dev")!,
            fileExtension: "mp4"
        )
        XCTAssertEqual(
            source.cachedFileURLSync(for: "assets/clip.mp4")?.lastPathComponent,
            "\(videoSha).mp4",
            "cachedFileURLSync must succeed immediately after first ensureVideoFile creates hardlink alias"
        )

        // Modify the canonical video file in place with SAME length (preserving inode & size) ->
        // stat ctime/mtime fingerprint changes, so cachedFileURLSync MUST invalidate immediately!
        try await Task.sleep(nanoseconds: 5_000_000)
        let fh = try FileHandle(forWritingTo: storedVideo)
        try fh.seek(toOffset: 0)
        try fh.write(contentsOf: Data(repeating: 0xEE, count: videoBytes.count))
        try fh.close()
        XCTAssertNil(
            source.cachedFileURLSync(for: "assets/clip.mp4"),
            "In-place same-length modification of verified video must invalidate cachedFileURLSync"
        )

        await files.close()
    }

    // MARK: - 7. Real PrimerHost: Server-Gated Fail-Closed on Delayed/Rejected Sync vs Client-Ready Zero-Hold

    @MainActor
    func testServerGatedStartFailsClosedOnTimeoutAndRejectionThenStartsOnLiveAnswer() async throws {
        let planBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/two-starts-first/plan.bin"))
        let planSha = Self.sha256Hex(planBytes)
        let answerCurrentHex = "50524d4304050001000001070000000000000000000000"

        let entry = try Self.signedExperience(experienceId: "exp_server_gated", planBytes: planBytes)
        let published = SyncPublished(
            tag: "tag-sg-1",
            experiences: [entry],
            countedEvents: [],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )

        let storagePath = tempDir.appendingPathComponent("server-gated-core", isDirectory: true)
        let endpoint = URL(string: "https://sdk.nuxie.dev")!
        let apiKey = "pk_test_server_gated"

        // Pre-seed warm catalog in sync.db + warm plan.bin in PrimerFiles so launch is cache-warm!
        let dbURL = PrimerInstall.syncDatabaseURL(storagePath: storagePath, apiKey: apiKey, endpoint: endpoint)
        let seedStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_sg",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let seedInstallId = await seedStore.installState().installId
        _ = try await seedStore.applyPublished(published, etag: "\"tag-sg-1\"", installId: seedInstallId)
        await seedStore.close()

        let primerDir = PrimerInstall.directory(storagePath: storagePath, apiKey: apiKey, endpoint: endpoint)
        let seedFiles = PrimerFiles(directory: primerDir, session: .shared)
        _ = try await seedFiles.ingestVerifiedBlob(sha256: planSha, bytes: planBytes, expectedSize: planBytes.count)
        await seedFiles.close()

        // Sync #1 fails with 503; Sync #2 waits until released and then delivers a valid live answer.
        let failSync = P33LockedBox<Bool>(true)
        let api = P33MockSyncApi(
            apiKey: apiKey,
            syncHandler: { request, _ in
                if failSync.get() {
                    throw NuxieSyncApiError.serviceUnavailable(retryAfter: nil, message: "origin down")
                }
                return SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 2,
                    records: [],
                    answers: ["exp_server_gated": SyncPlanAnswer(plan: planSha, answer: answerCurrentHex)],
                    published: nil
                )
            }
        )

        let presenting = UIViewController()
        // Short askWait (0.05s) + explicit `.serverGated` policy.
        let host = PrimerHost(
            presentingFrom: { presenting },
            askWait: 0.05,
            launchStartPolicy: { _, _ in .serverGated }
        )
        let config = NuxieConfiguration(apiKey: apiKey)
        config.environment = .development
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = storagePath
        config.testingOverrides.suppressBackgroundWork = true
        config.nuxExperiences = host

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        overrides.prewarmGfx = { true }

        let core = try NuxieCore(
            configuration: NuxieSetupConfiguration(from: config),
            featureInfo: FeatureInfo(),
            overrides: overrides
        )
        core.start()

        // Offer start event and wait well past askWait (0.05s) while sync is failing with 503.
        try await Task.sleep(nanoseconds: 50_000_000)
        await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(1), values: [:], person: 1))
        try await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertEqual(
            host.recordsStarted,
            0,
            "Server-gated start MUST fail closed when launch sync rejects/times out (never execute entry actions with empty answers)"
        )

        // Now allow sync to succeed with a real live answer -> deferred server-gated start fires!
        failSync.set(false)
        _ = try await core.syncCoordinator.sync(open: true)

        let deadline = Date().addingTimeInterval(3)
        while host.recordsStarted == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(host.recordsStarted, 1, "Deferred server-gated start must launch once live answer arrives")

        await core.shutdown()
    }

    @MainActor
    func testClientReadyWarmLaunchStartsImmediatelyWithoutBlockingOnSyncOrAskWait() async throws {
        let planBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/two-starts-first/plan.bin"))
        let planSha = Self.sha256Hex(planBytes)

        let entry = try Self.signedExperience(experienceId: "exp_client_ready", planBytes: planBytes)
        let published = SyncPublished(
            tag: "tag-cr-1",
            experiences: [entry],
            countedEvents: [],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )

        let storagePath = tempDir.appendingPathComponent("client-ready-core", isDirectory: true)
        let endpoint = URL(string: "https://sdk.nuxie.dev")!
        let apiKey = "pk_test_client_ready"

        let dbURL = PrimerInstall.syncDatabaseURL(storagePath: storagePath, apiKey: apiKey, endpoint: endpoint)
        let seedStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_cr",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let seedInstallId = await seedStore.installState().installId
        _ = try await seedStore.applyPublished(published, etag: "\"tag-cr-1\"", installId: seedInstallId)
        await seedStore.close()

        let primerDir = PrimerInstall.directory(storagePath: storagePath, apiKey: apiKey, endpoint: endpoint)
        let seedFiles = PrimerFiles(directory: primerDir, session: .shared)
        _ = try await seedFiles.ingestVerifiedBlob(sha256: planSha, bytes: planBytes, expectedSize: planBytes.count)
        await seedFiles.close()

        // Hold `/v1/sync` open indefinitely (simulating slow network) with a 10s askWait!
        let holdSync = P33Gate()
        let api = P33MockSyncApi(
            apiKey: apiKey,
            syncHandler: { request, _ in
                await holdSync.wait()
                return SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 1,
                    records: [],
                    answers: [:]
                )
            }
        )

        let metrics = PrimerStartupMetrics()
        let presenting = UIViewController()
        let host = PrimerHost(
            presentingFrom: { presenting },
            askWait: 10.0,
            launchStartPolicy: { _, _ in .clientReady }
        )
        let config = NuxieConfiguration(apiKey: apiKey)
        config.environment = .development
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = storagePath
        config.testingOverrides.suppressBackgroundWork = false
        config.nuxExperiences = host

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        overrides.prewarmGfx = { true }
        overrides.startupMetrics = metrics

        let core = try NuxieCore(
            configuration: NuxieSetupConfiguration(from: config),
            featureInfo: FeatureInfo(),
            overrides: overrides
        )
        core.start()

        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(2.0)
        while host.recordsStarted == 0, Date() < deadline {
            await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(1), values: [:], person: 1))
            if host.recordsStarted > 0 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let elapsed = Date().timeIntervalSince(startedAt)

        XCTAssertEqual(host.recordsStarted, 1, "Client-ready warm launch must start immediately without waiting for sync")
        XCTAssertLessThan(elapsed, 2.0, "Client-ready warm launch must not block on 10s launchAskWait")
        XCTAssertFalse(metrics.snapshot().warmCacheShimmerShown)

        await holdSync.open()
        await core.shutdown()
    }

    @MainActor
    func testDefaultLaunchWaitPolicyStartsWhenSyncReturnsEmptyAnswers() async throws {
        let planBytes = try Data(contentsOf: Self.repoRoot()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/two-starts-first/plan.bin"))
        let planSha = Self.sha256Hex(planBytes)

        let entry = try Self.signedExperience(experienceId: "exp_default_wait", planBytes: planBytes)
        let published = SyncPublished(
            tag: "tag-dw-1",
            experiences: [entry],
            countedEvents: [],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )

        let storagePath = tempDir.appendingPathComponent("default-wait-core", isDirectory: true)
        let endpoint = URL(string: "https://sdk.nuxie.dev")!
        let apiKey = "pk_test_default_wait"

        let dbURL = PrimerInstall.syncDatabaseURL(storagePath: storagePath, apiKey: apiKey, endpoint: endpoint)
        let seedStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_dw",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let seedInstallId = await seedStore.installState().installId
        _ = try await seedStore.applyPublished(published, etag: "\"tag-dw-1\"", installId: seedInstallId)
        await seedStore.close()

        let primerDir = PrimerInstall.directory(storagePath: storagePath, apiKey: apiKey, endpoint: endpoint)
        let seedFiles = PrimerFiles(directory: primerDir, session: .shared)
        _ = try await seedFiles.ingestVerifiedBlob(sha256: planSha, bytes: planBytes, expectedSize: planBytes.count)
        await seedFiles.close()

        // Return 200 with empty `answers: [:]` (matching `PrimerFolderNetwork` in PrimerSDKPathTests).
        let api = P33MockSyncApi(
            apiKey: apiKey,
            syncHandler: { request, _ in
                SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 1,
                    records: [],
                    answers: [:]
                )
            }
        )

        let presenting = UIViewController()
        // Default PrimerHost() with no custom classifier uses `.defaultLaunchWait`.
        let host = PrimerHost(presentingFrom: { presenting }, askWait: 0.2)
        let config = NuxieConfiguration(apiKey: apiKey)
        config.environment = .development
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = storagePath
        config.testingOverrides.suppressBackgroundWork = false
        config.nuxExperiences = host

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        overrides.prewarmGfx = { true }

        let core = try NuxieCore(
            configuration: NuxieSetupConfiguration(from: config),
            featureInfo: FeatureInfo(),
            overrides: overrides
        )
        core.start()

        let deadline = Date().addingTimeInterval(3.0)
        while host.recordsStarted == 0, Date() < deadline {
            await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(1), values: [:], person: 1))
            if host.recordsStarted > 0 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(
            host.recordsStarted,
            1,
            "Default PrimerHost() must not block indefinitely when /v1/sync returns empty answers"
        )

        await core.shutdown()
    }
    #endif
}

// MARK: - Test Doubles

private final class P33LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }

    @discardableResult
    func mutate<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&value) }
    }
}

private actor P33SingleFlightTransfer {
    private let gate: P33Gate
    private let starts: P33LockedBox<Int>
    private var inFlight: Task<String, Error>?
    private var waiters = 0

    init(gate: P33Gate, starts: P33LockedBox<Int>) {
        self.gate = gate
        self.starts = starts
    }

    func fetch() async throws -> String {
        waiters += 1
        let task: Task<String, Error>
        if let existing = inFlight {
            task = existing
        } else {
            starts.mutate { $0 += 1 }
            let gate = self.gate
            let created = Task {
                await gate.wait()
                try Task.checkCancellation()
                return "transfer_ok"
            }
            inFlight = created
            task = created
        }
        return try await withTaskCancellationHandler {
            let value = try await task.value
            waiters = max(0, waiters - 1)
            return value
        } onCancel: {
            Task { await self.cancelWaiter() }
        }
    }

    private func cancelWaiter() {
        waiters = max(0, waiters - 1)
        if waiters == 0 {
            inFlight?.cancel()
            inFlight = nil
        }
    }
}

private actor P33Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            if isOpen { continuation.resume() } else { waiters.append(continuation) }
        }
    }
}

private actor P33CounterGate {
    private let target: Int
    private var count = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(target: Int) { self.target = target }

    func increment() {
        count += 1
        guard count >= target else { return }
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        guard count < target else { return }
        await withCheckedContinuation { continuation in
            if count >= target { continuation.resume() } else { waiters.append(continuation) }
        }
    }
}

#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
private final class P33GatedByteSource: NuxMachineByteSource, @unchecked Sendable {
    private let lock = NSLock()
    private let files: [String: Data]
    private var priorities: [String: NuxMachineAssetPriority] = [:]
    private var requestWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var requested: Set<String> = []
    private var releaseGates: [String: P33Gate] = [:]

    init(files: [String: Data]) {
        self.files = files
        for key in files.keys {
            releaseGates[key] = P33Gate()
        }
    }

    func requestedPriority(for path: String) -> NuxMachineAssetPriority? {
        lock.withLock { priorities[path] }
    }

    func waitUntilRequested(_ path: String) async {
        let already = lock.withLock { requested.contains(path) }
        guard !already else { return }
        await withCheckedContinuation { continuation in
            let resumeNow: Bool = lock.withLock {
                if requested.contains(path) {
                    return true
                }
                requestWaiters[path, default: []].append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release(_ path: String) async {
        let gate = lock.withLock { releaseGates[path] }
        await gate?.open()
    }

    func bytes(for path: String) async throws -> Data {
        try await bytes(for: path, priority: .critical)
    }

    func bytes(for path: String, priority: NuxMachineAssetPriority) async throws -> Data {
        let (gate, waiters): (P33Gate?, [CheckedContinuation<Void, Never>]) = lock.withLock {
            priorities[path] = priority
            requested.insert(path)
            let w = requestWaiters.removeValue(forKey: path) ?? []
            return (releaseGates[path], w)
        }
        for waiter in waiters { waiter.resume() }
        await gate?.wait()
        guard let data = files[path] else {
            throw NuxMachineByteSourceFault.noFile(path)
        }
        return data
    }
}
#endif

private actor P33MockSyncApi: NuxieSyncApiProtocol {
    nonisolated let apiKey: String
    nonisolated let baseURL = URL(string: "https://sdk.nuxie.dev")!

    private let syncHandler: @Sendable (SyncRequest, URL?) async throws -> SyncResponse

    init(
        apiKey: String,
        syncHandler: @escaping @Sendable (SyncRequest, URL?) async throws -> SyncResponse
    ) {
        self.apiKey = apiKey
        self.syncHandler = syncHandler
    }

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        try await syncHandler(request, baseURL)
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

    func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return SyncWaitResponse(changed: false)
    }

    func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
        SyncEventsBatchResponse(accepted: request.events.count, now: Date())
    }

    func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
        .notModified(etag: nil)
    }
}

#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
private struct P33NoopStore: NuxMachineStore {
    func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error> {
        Task { throw NuxMachineStoreFault.unknownExtern(call.externName) }
    }
}

private typealias NuxMachineStandInStorePlaceholder = P33NoopStore

private final class P33FlakeyByteSource: NuxMachineByteSource, @unchecked Sendable {
    private let lock = NSLock()
    private let files: [String: Data]
    private var failNextPaths: Set<String>
    private var attemptCount: [String: Int] = [:]
    private var gates: [Int: P33Gate] = [1: P33Gate(), 2: P33Gate()]

    init(files: [String: Data], failNextPaths: Set<String>) {
        self.files = files
        self.failNextPaths = failNextPaths
    }

    func release(attempt: Int) async {
        let gate = lock.withLock { gates[attempt] }
        await gate?.open()
    }

    func bytes(for path: String) async throws -> Data {
        try await bytes(for: path, priority: .critical)
    }

    func bytes(for path: String, priority: NuxMachineAssetPriority) async throws -> Data {
        let (attempt, shouldFail, gate): (Int, Bool, P33Gate?) = lock.withLock {
            let next = (attemptCount[path] ?? 0) + 1
            attemptCount[path] = next
            let fail = failNextPaths.remove(path) != nil
            return (next, fail, gates[next])
        }
        _ = attempt
        await gate?.wait()
        if shouldFail {
            throw NuxMachineByteSourceFault.integrityMismatch(path: path)
        }
        guard let data = files[path] else {
            throw NuxMachineByteSourceFault.noFile(path)
        }
        return data
    }
}
#endif
