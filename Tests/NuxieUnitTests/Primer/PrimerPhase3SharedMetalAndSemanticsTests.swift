import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie
@testable import NuxieTestSupport
#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
import CoreGraphics
@testable import NuxEngine
#endif
#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
@testable import NuxMachine
import UIKit
#endif

final class PrimerPhase3SharedMetalAndSemanticsTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("primer-phase3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - Startup Metrics (`t_gfx_ready`) & Parallel Launch Prewarm

    func testStartupMetricsRecordsTGfxReadyOnceAndIncludesItInSummary() {
        let clock = Phase3FakeMonotonicClock(nanos: 3_000_000_000)
        let traces = Phase3LockedBox<[String]>([])
        let metrics = PrimerStartupMetrics(
            nowUptimeNanos: { clock.now() },
            onTrace: { line in traces.mutate { $0.append(line) } }
        )

        XCTAssertNil(metrics.snapshot().tGfxReadyMs)

        clock.advance(ms: 1.5)
        metrics.recordCacheHydrated(isWarmCache: true)

        clock.advance(ms: 11.0)
        metrics.recordGfxReady()

        // Idempotent: second call must not overwrite the first recorded timestamp.
        clock.advance(ms: 50.0)
        metrics.recordGfxReady()

        clock.advance(ms: 5.0)
        metrics.recordScreen1Opened()
        clock.advance(ms: 8.5)
        metrics.recordFirstVblankPainted()

        let snapshot = metrics.snapshot()
        XCTAssertEqual(snapshot.tGfxReadyMs ?? -1, 12.5, accuracy: 0.001)

        let emitted = traces.get()
        XCTAssertEqual(emitted.filter { $0.hasPrefix("t_gfx_ready=") }.count, 1)
        XCTAssertTrue(emitted.contains("t_gfx_ready=12.50ms"))
        let summary = emitted.last ?? ""
        XCTAssertTrue(summary.contains("t_gfx_ready=12.50ms"), "Summary trace missed t_gfx_ready: \(summary)")
    }

    func testNuxieCoreStartRunsGfxPrewarmInParallelWithForegroundSyncAndRecordsTGfxReady() async throws {
        let syncEntered = AsyncGate()
        let prewarmEntered = AsyncGate()
        let releaseBoth = AsyncGate()
        let prewarmCalls = Phase3LockedBox<Int>(0)

        let api = Phase3BlockingSyncApi(
            onSyncStarted: {
                await syncEntered.open()
                try? await releaseBoth.wait()
            }
        )
        let clock = Phase3FakeMonotonicClock(nanos: 7_000_000_000)
        let metrics = PrimerStartupMetrics(nowUptimeNanos: { clock.now() })

        let config = NuxieConfiguration(apiKey: "pk_test_phase3_parallel")
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = tempDir.appendingPathComponent("parallel-core", isDirectory: true)
        config.testingOverrides.suppressBackgroundWork = false
        config.nuxExperiences = Phase3NoopExperienceRunner()

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        overrides.startupMetrics = metrics
        overrides.prewarmGfx = {
            prewarmCalls.mutate { $0 += 1 }
            await prewarmEntered.open()
            try? await releaseBoth.wait()
            clock.advance(ms: 9.0)
            return true
        }

        let core = try NuxieCore(
            configuration: NuxieSetupConfiguration(from: config),
            featureInfo: FeatureInfo(),
            overrides: overrides
        )
        core.start()

        // Both tasks must reach their entry gates concurrently without waiting for each other.
        try await waitForGate(syncEntered, timeoutSeconds: 5, label: "syncCoordinator.startForeground")
        try await waitForGate(prewarmEntered, timeoutSeconds: 5, label: "prewarmGfx")

        await releaseBoth.open()

        let deadline = Date().addingTimeInterval(5)
        while metrics.snapshot().tGfxReadyMs == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(prewarmCalls.get(), 1)
        XCTAssertNotNil(metrics.snapshot().tGfxReadyMs, "t_gfx_ready must be recorded once prewarm finishes")
        await core.shutdown()
    }

    func testNuxieCoreStartSkipsGfxPrewarmWhenExperiencesDisabledOrBackgroundSuppressed() async throws {
        // 1. experiencesEnabled == false -> no prewarm even when background work runs.
        let disabledCalls = Phase3LockedBox<Int>(0)
        let disabledMetrics = PrimerStartupMetrics()
        let disabledConfig = NuxieConfiguration(apiKey: "pk_test_phase3_disabled")
        disabledConfig.experiencesEnabled = false
        disabledConfig.testingOverrides.customStoragePath = tempDir.appendingPathComponent("disabled-core", isDirectory: true)
        disabledConfig.testingOverrides.suppressBackgroundWork = false

        var disabledOverrides = NuxieCoreOverrides()
        disabledOverrides.api = Phase3BlockingSyncApi(onSyncStarted: {})
        disabledOverrides.startupMetrics = disabledMetrics
        disabledOverrides.prewarmGfx = {
            disabledCalls.mutate { $0 += 1 }
            return true
        }

        let disabledCore = try NuxieCore(
            configuration: NuxieSetupConfiguration(from: disabledConfig),
            featureInfo: FeatureInfo(),
            overrides: disabledOverrides
        )
        disabledCore.start()
        try await Task.sleep(nanoseconds: 50_000_000)
        await disabledCore.shutdown()
        XCTAssertEqual(disabledCalls.get(), 0)
        XCTAssertNil(disabledMetrics.snapshot().tGfxReadyMs)

        // 2. suppressBackgroundWork == true -> no background prewarm.
        let suppressedCalls = Phase3LockedBox<Int>(0)
        let suppressedMetrics = PrimerStartupMetrics()
        let suppressedConfig = NuxieConfiguration(apiKey: "pk_test_phase3_suppressed")
        suppressedConfig.experiencesEnabled = true
        suppressedConfig.testingOverrides.customStoragePath = tempDir.appendingPathComponent("suppressed-core", isDirectory: true)
        suppressedConfig.testingOverrides.suppressBackgroundWork = true
        suppressedConfig.nuxExperiences = Phase3NoopExperienceRunner()

        var suppressedOverrides = NuxieCoreOverrides()
        suppressedOverrides.api = Phase3BlockingSyncApi(onSyncStarted: {})
        suppressedOverrides.startupMetrics = suppressedMetrics
        suppressedOverrides.prewarmGfx = {
            suppressedCalls.mutate { $0 += 1 }
            return true
        }

        let suppressedCore = try NuxieCore(
            configuration: NuxieSetupConfiguration(from: suppressedConfig),
            featureInfo: FeatureInfo(),
            overrides: suppressedOverrides
        )
        suppressedCore.start()
        try await Task.sleep(nanoseconds: 50_000_000)
        await suppressedCore.shutdown()
        XCTAssertEqual(suppressedCalls.get(), 0)
        XCTAssertNil(suppressedMetrics.snapshot().tGfxReadyMs)

        // 3. When no experience runner exists (e.g. macOS or builds without NuxMachine),
        //    Gfx prewarm is skipped even when experiencesEnabled == true.
        #if !(NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64))
        let noRunnerCalls = Phase3LockedBox<Int>(0)
        let noRunnerMetrics = PrimerStartupMetrics()
        let noRunnerConfig = NuxieConfiguration(apiKey: "pk_test_phase3_no_runner")
        noRunnerConfig.experiencesEnabled = true
        noRunnerConfig.testingOverrides.customStoragePath = tempDir.appendingPathComponent("no-runner-core", isDirectory: true)
        noRunnerConfig.testingOverrides.suppressBackgroundWork = false

        var noRunnerOverrides = NuxieCoreOverrides()
        noRunnerOverrides.api = Phase3BlockingSyncApi(onSyncStarted: {})
        noRunnerOverrides.startupMetrics = noRunnerMetrics
        noRunnerOverrides.prewarmGfx = {
            noRunnerCalls.mutate { $0 += 1 }
            return true
        }

        let noRunnerCore = try NuxieCore(
            configuration: NuxieSetupConfiguration(from: noRunnerConfig),
            featureInfo: FeatureInfo(),
            overrides: noRunnerOverrides
        )
        XCTAssertNil(noRunnerCore.nuxExperiences)
        noRunnerCore.start()
        try await Task.sleep(nanoseconds: 50_000_000)
        await noRunnerCore.shutdown()
        XCTAssertEqual(noRunnerCalls.get(), 0)
        XCTAssertNil(noRunnerMetrics.snapshot().tGfxReadyMs)
        #endif
    }

    // MARK: - Process-Wide Shared Metal Renderer & `registerImage`

    #if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
    func testSharedRendererReusesOneThreadAndOneMetalRendererAcrossMultipleScreensAndRecovery() async throws {
        let shared = NuxieNativeSharedRenderer()
        do {
            let screen1 = try await NuxieNativeRuntime.openEmptySurface(
                width: 390,
                height: 844,
                assets: [],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            let screen2 = try await NuxieNativeRuntime.openEmptySurface(
                width: 390,
                height: 600,
                assets: [],
                pixelWidth: 780,
                pixelHeight: 1200,
                sharedRenderer: shared
            )

            let sharedThread = try await shared.executorThreadIdentity()
            let thread1 = try await screen1.executorThreadIdentity()
            let thread2 = try await screen2.executorThreadIdentity()
            XCTAssertEqual(thread1, sharedThread)
            XCTAssertEqual(thread2, sharedThread)

            let device1 = try await screen1.metalDevice().value
            let device2 = try await screen2.metalDevice().value
            XCTAssertTrue(device1 === device2, "Screens on sharedRenderer must share the exact same MTLDevice")
            let creationsAfterTwoOpens = try await shared.rendererCreationCount()
            XCTAssertEqual(creationsAfterTwoOpens, 1)
            XCTAssertTrue(shared.isReady)

            // Closing screen1 must close ONLY screen1's file/artboard/player — never the shared renderer or executor.
            try await screen1.close()
            XCTAssertTrue(shared.isReady)
            let creationsAfterClose1 = try await shared.rendererCreationCount()
            XCTAssertEqual(creationsAfterClose1, 1)
            let thread2AfterClose1 = try await screen2.executorThreadIdentity()
            XCTAssertEqual(thread2AfterClose1, sharedThread)
            _ = try await screen2.step(elapsedSeconds: 0)
            let resizeOutcome = try await screen2.resize(pixelWidth: 500, pixelHeight: 900)
            XCTAssertEqual(resizeOutcome.health, .healthy)

            // Opening screen3 after closing screen2 still reuses the warm shared renderer.
            try await screen2.close()
            XCTAssertTrue(shared.isReady)
            let screen3 = try await NuxieNativeRuntime.openEmptySurface(
                width: 390,
                height: 844,
                assets: [],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            let thread3 = try await screen3.executorThreadIdentity()
            XCTAssertEqual(thread3, sharedThread)
            let creationsAfterScreen3 = try await shared.rendererCreationCount()
            XCTAssertEqual(creationsAfterScreen3, 1)

            // Recovery after invalidation: screen3 closes safely while screen4 lazily creates a replacement renderer.
            try await shared.invalidateRendererForTesting()
            XCTAssertFalse(shared.isReady)

            let screen4 = try await NuxieNativeRuntime.openEmptySurface(
                width: 390,
                height: 844,
                assets: [],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            XCTAssertTrue(shared.isReady)
            let creationsAfterRecovery = try await shared.rendererCreationCount()
            XCTAssertEqual(creationsAfterRecovery, 2)
            let thread4 = try await screen4.executorThreadIdentity()
            XCTAssertEqual(thread4, sharedThread)

            try await screen3.close()
            try await screen4.close()
            try await shared.closeForTesting()
        } catch {
            try? await shared.closeForTesting()
            throw error
        }
    }

    func testDefaultOpenEmptySurfaceUsesProcessWideSharedSingletonAndAllowsIsolatedOptOut() async throws {
        let first = try await NuxieNativeRuntime.openEmptySurface(
            assets: [],
            pixelWidth: 390,
            pixelHeight: 844
        )
        let second = try await NuxieNativeRuntime.openEmptySurface(
            assets: [],
            pixelWidth: 390,
            pixelHeight: 844
        )
        let isolated = try await NuxieNativeRuntime.openEmptySurface(
            assets: [],
            pixelWidth: 390,
            pixelHeight: 844,
            sharedRenderer: nil
        )
        do {
            let singletonThread = try await NuxieNativeSharedRenderer.shared.executorThreadIdentity()
            let firstThread = try await first.executorThreadIdentity()
            let secondThread = try await second.executorThreadIdentity()
            let isolatedThread = try await isolated.executorThreadIdentity()

            XCTAssertEqual(firstThread, singletonThread)
            XCTAssertEqual(secondThread, singletonThread)
            XCTAssertNotEqual(isolatedThread, singletonThread)

            try await first.close()
            try await second.close()
            try await isolated.close()
            XCTAssertTrue(NuxieNativeSharedRenderer.shared.isReady)

            // Process-wide singleton remains alive after all screens close.
            let third = try await NuxieNativeRuntime.openEmptySurface(
                assets: [],
                pixelWidth: 390,
                pixelHeight: 844
            )
            let thirdThread = try await third.executorThreadIdentity()
            XCTAssertEqual(thirdThread, singletonThread)
            try await third.close()
        } catch {
            try? await first.close()
            try? await second.close()
            try? await isolated.close()
            throw error
        }
    }

    func testSharedRendererPrewarmIsIdempotentAndCoalescesConcurrentCallers() async throws {
        let shared = NuxieNativeSharedRenderer()
        do {
            #if canImport(UIKit)
            // Start with an evicted default system font so false -> true prewarm transition is strictly verified.
            struct FontNotCached: Error {}
            let identity = try ExperienceRuntimeSystemFontProvider.requestIdentity(weight: "400", style: "normal")
            if let existing = try? ExperienceRuntimeSystemFontCache.shared.prepare(weight: "400", style: "normal") {
                ExperienceRuntimeSystemFontCache.shared.didFailImport([existing])
            }
            #endif

            // 1. Renderer-only prewarm must NOT mark the system font warm.
            let rendererOnlyReady = await shared.prewarm(prewarmSystemFont: false)
            XCTAssertTrue(rendererOnlyReady)
            XCTAssertTrue(shared.isReady)
            let creationsAfterRendererOnly = try await shared.rendererCreationCount()
            XCTAssertEqual(creationsAfterRendererOnly, 1)
            #if canImport(UIKit)
            XCTAssertThrowsError(
                try ExperienceRuntimeSystemFontCache.shared.candidate(for: identity) {
                    throw FontNotCached()
                },
                "prewarm(prewarmSystemFont: false) must not cache or claim the system font is warm"
            )
            #endif

            // 2. Concurrent font-including prewarm callers coalesce and reuse the existing renderer.
            let results = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<6 {
                    group.addTask {
                        await shared.prewarm(prewarmSystemFont: true)
                    }
                }
                var collected: [Bool] = []
                for await ready in group {
                    collected.append(ready)
                }
                return collected
            }
            XCTAssertEqual(results, Array(repeating: true, count: 6))
            XCTAssertTrue(shared.isReady)
            let creationsAfterConcurrent = try await shared.rendererCreationCount()
            XCTAssertEqual(creationsAfterConcurrent, 1)

            // 3. Sequential repeat is a no-op fast path.
            let secondReady = await shared.prewarm(prewarmSystemFont: true)
            XCTAssertTrue(secondReady)
            let creationsAfterRepeat = try await shared.rendererCreationCount()
            XCTAssertEqual(creationsAfterRepeat, 1)

            #if canImport(UIKit)
            // On iOS, prewarm(prewarmSystemFont: true) validates and caches the default upright regular system font.
            let lease = try ExperienceRuntimeSystemFontCache.shared.candidate(for: identity) {
                throw FontNotCached()
            }
            XCTAssertFalse(lease.candidate.bytes.isEmpty)
            #endif

            try await shared.closeForTesting()
            let afterClose = await shared.prewarm()
            XCTAssertFalse(afterClose)
        } catch {
            try? await shared.closeForTesting()
            throw error
        }
    }

    func testQuarantineSharedExecutorRecoversImmediatelyWhenActiveThreadIsBlocked() async throws {
        let shared = NuxieNativeSharedRenderer()
        let blockedEntered = DispatchSemaphore(value: 0)
        let releaseBlocked = DispatchSemaphore(value: 0)
        var screen1: NuxieNativeRuntime?
        var screen2: NuxieNativeRuntime?
        var screen3: NuxieNativeRuntime?
        var screen4: NuxieNativeRuntime?
        do {
            let opened1 = try await NuxieNativeRuntime.openEmptySurface(
                assets: [],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            screen1 = opened1
            let opened2 = try await NuxieNativeRuntime.openEmptySurface(
                assets: [],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            screen2 = opened2

            let wedgedThread = try await shared.executorThreadIdentity()
            XCTAssertFalse(opened1.isExecutorQuarantined)
            XCTAssertFalse(opened2.isExecutorQuarantined)

            // Wedge the active lane's pinned OS thread to simulate a stuck native step.
            try shared.enqueueOnActiveLaneForTesting {
                blockedEntered.signal()
                _ = releaseBlocked.wait(timeout: .now() + 15)
            }
            XCTAssertEqual(blockedEntered.wait(timeout: .now() + 5), .success)

            // Quarantine immediately swaps to a fresh lane without waiting on the blocked thread.
            opened1.quarantineSharedExecutor()
            XCTAssertTrue(opened1.isExecutorQuarantined)
            XCTAssertTrue(
                opened2.isExecutorQuarantined,
                "Sibling players on the quarantined lane must also observe quarantine so teardown detaches them"
            )
            XCTAssertFalse(shared.isReady)

            // While the old thread is STILL blocked, new empty-surface opens and prewarm succeed on a new thread.
            let opened3 = try await NuxieNativeRuntime.openEmptySurface(
                assets: [],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            screen3 = opened3
            let freshThread = try await opened3.executorThreadIdentity()
            XCTAssertNotEqual(freshThread, wedgedThread)
            XCTAssertFalse(opened3.isExecutorQuarantined)
            XCTAssertTrue(shared.isReady)

            let opened4 = try await NuxieNativeRuntime.openEmptySurface(
                assets: [
                    .image(name: "assets/placeholder.png", bytes: Data(), width: 4, height: 4)
                ],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            screen4 = opened4
            let secondFreshThread = try await opened4.executorThreadIdentity()
            XCTAssertEqual(secondFreshThread, freshThread)
            let prewarmedFresh = await shared.prewarm(prewarmSystemFont: false)
            XCTAssertTrue(prewarmedFresh)
            let creationCount = try await shared.rendererCreationCount()
            XCTAssertEqual(creationCount, 2)

            // Unblock the quarantined thread and clean up all resources deterministically.
            releaseBlocked.signal()
            try await opened1.close()
            try await opened2.close()
            try await opened3.close()
            try await opened4.close()
            try await shared.closeForTesting()
        } catch {
            releaseBlocked.signal()
            try? await screen1?.close()
            try? await screen2?.close()
            try? await screen3?.close()
            try? await screen4?.close()
            try? await shared.closeForTesting()
            throw error
        }
    }

    func testQuarantineUnblocksQueuedOpenPrewarmAndSiblingCloseWhileOldThreadRemainsBlocked() async throws {
        let shared = NuxieNativeSharedRenderer()
        let blockedEntered = DispatchSemaphore(value: 0)
        let releaseBlocked = DispatchSemaphore(value: 0)
        var screen1: NuxieNativeRuntime?
        var screen2: NuxieNativeRuntime?
        var queuedScreen: NuxieNativeRuntime?
        do {
            let opened1 = try await NuxieNativeRuntime.openEmptySurface(
                assets: [],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            screen1 = opened1
            let opened2 = try await NuxieNativeRuntime.openEmptySurface(
                assets: [],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            screen2 = opened2
            let wedgedThread = try await shared.executorThreadIdentity()

            // Invalidate the renderer BEFORE wedging so `prewarm(prewarmSystemFont: false)`
            // actually enters the blocked executor queue rather than taking the fast path.
            try await shared.invalidateRendererForTesting()
            XCTAssertFalse(shared.isReady)

            // Wedge the active lane's pinned OS thread.
            try shared.enqueueOnActiveLaneForTesting {
                blockedEntered.signal()
                _ = releaseBlocked.wait(timeout: .now() + 15)
            }
            XCTAssertEqual(blockedEntered.wait(timeout: .now() + 5), .success)

            let payloadReleased = Phase3LockedBox<Bool>(false)
            let renderCompletionFired = Phase3LockedBox<Bool>(false)

            // Queue open, prewarm, state-bound runtime ops (enableSemantics, renderFrame),
            // and sibling close behind the blocked job BEFORE quarantine.
            let queuedOpenTask = Task<NuxieNativeRuntime, any Error> {
                try await NuxieNativeRuntime.openEmptySurface(
                    assets: [],
                    pixelWidth: 390,
                    pixelHeight: 844,
                    sharedRenderer: shared
                )
            }
            let queuedPrewarmTask = Task<Bool, Never> {
                await shared.prewarm(prewarmSystemFont: false)
            }
            let queuedEnableSemanticsTask = Task<Void, any Error> {
                try await opened2.enableSemantics()
            }
            var queuedRenderTask: Task<Void, any Error>? = {
                let token = Phase3DeinitToken {
                    payloadReleased.mutate { $0 = true }
                }
                return Task {
                    _ = try await opened2.renderFrame(
                        layoutScaleFactor: 2.0,
                        drawable: .occluded,
                        completion: {
                            _ = token
                            renderCompletionFired.mutate { $0 = true }
                        }
                    )
                }
            }()

            // Wait until the queued operations have actually entered the blocked lane's queue.
            let queueDeadline = Date().addingTimeInterval(2)
            while (try? shared.queuedJobCountForTesting()) ?? 0 < 4, Date() < queueDeadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertGreaterThanOrEqual(try shared.queuedJobCountForTesting(), 4)
            XCTAssertFalse(payloadReleased.get())

            // Quarantine while the original pinned thread is STILL blocked!
            opened1.quarantineSharedExecutor()

            // Every queued caller (including state-bound runtime ops on sibling `opened2`)
            // AND explicit close of both runtimes must complete immediately without waiting
            // for `releaseBlocked`.
            let openedOnFreshLane = try await waitForValue(
                timeoutSeconds: 5,
                label: "queued openEmptySurface after quarantine"
            ) {
                try await queuedOpenTask.value
            }
            queuedScreen = openedOnFreshLane
            let prewarmedOnFreshLane = try await waitForValue(
                timeoutSeconds: 5,
                label: "queued prewarm after quarantine"
            ) {
                await queuedPrewarmTask.value
            }
            let enableSemanticsFailedClosed = try await waitForValue(
                timeoutSeconds: 5,
                label: "queued enableSemantics abort after quarantine"
            ) {
                do {
                    try await queuedEnableSemanticsTask.value
                    return false
                } catch let error as NuxieNativeRuntimeError {
                    return error == .closed
                } catch {
                    return false
                }
            }
            let renderFailedClosed: Bool = try await {
                let task = try XCTUnwrap(queuedRenderTask)
                queuedRenderTask = nil
                return try await waitForValue(
                    timeoutSeconds: 5,
                    label: "queued renderFrame abort after quarantine"
                ) {
                    do {
                        _ = try await task.value
                        return false
                    } catch let error as NuxieNativeRuntimeError {
                        return error == .closed
                    } catch {
                        return false
                    }
                }
            }()
            try await waitForValue(
                timeoutSeconds: 5,
                label: "explicit close on sibling quarantined player"
            ) {
                try await opened2.close()
            }
            try await waitForValue(
                timeoutSeconds: 5,
                label: "explicit close on already-quarantined player"
            ) {
                try await opened1.close()
            }

            XCTAssertTrue(prewarmedOnFreshLane)
            XCTAssertTrue(enableSemanticsFailedClosed)
            XCTAssertTrue(renderFailedClosed)
            XCTAssertTrue(
                renderCompletionFired.get(),
                "Aborted renderFrame must still invoke completion token once"
            )
            XCTAssertTrue(
                payloadReleased.get(),
                "Quarantining a lane must immediately release queued operation closures/payloads"
            )
            let freshThread = try await openedOnFreshLane.executorThreadIdentity()
            XCTAssertNotEqual(freshThread, wedgedThread)
            XCTAssertTrue(shared.isReady)

            releaseBlocked.signal()
            try await openedOnFreshLane.close()
            try await shared.closeForTesting()
        } catch {
            releaseBlocked.signal()
            try? await screen1?.close()
            try? await screen2?.close()
            try? await queuedScreen?.close()
            try? await shared.closeForTesting()
            throw error
        }
    }

    func testSharedRendererReplacesClosedExecutorAutomatically() async throws {
        let shared = NuxieNativeSharedRenderer()
        var openedScreen1: NuxieNativeRuntime?
        var openedScreen2: NuxieNativeRuntime?
        do {
            // 1. Dead executor BEFORE first prewarm: `prewarm` replaces the lane automatically.
            let initialThread = try await shared.executorThreadIdentity()
            try await shared.shutDownActiveExecutorForTesting()
            XCTAssertFalse(shared.isReady)

            let initialReady = await shared.prewarm(prewarmSystemFont: false)
            XCTAssertTrue(initialReady)
            XCTAssertTrue(shared.isReady)
            let thread1 = try await shared.executorThreadIdentity()
            XCTAssertNotEqual(thread1, initialThread)

            // 2. Dead executor AFTER a live renderer exists: `isReady` immediately reflects it
            //    and `prewarm` retires the dead lane rather than taking the fast path.
            try await shared.shutDownActiveExecutorForTesting()
            XCTAssertFalse(shared.isReady)

            let recoveredPrewarm = await shared.prewarm(prewarmSystemFont: false)
            XCTAssertTrue(recoveredPrewarm)
            XCTAssertTrue(shared.isReady)
            let thread2 = try await shared.executorThreadIdentity()
            XCTAssertNotEqual(thread2, thread1)

            // 3. Shut down again and verify `openEmptySurface` also recovers automatically.
            try await shared.shutDownActiveExecutorForTesting()
            XCTAssertFalse(shared.isReady)
            let opened1 = try await NuxieNativeRuntime.openEmptySurface(
                assets: [],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            openedScreen1 = opened1
            let thread3 = try await opened1.executorThreadIdentity()
            XCTAssertNotEqual(thread3, thread2)
            XCTAssertTrue(shared.isReady)

            let opened2 = try await NuxieNativeRuntime.openEmptySurface(
                assets: [
                    .image(name: "assets/placeholder.png", bytes: Data(), width: 4, height: 4)
                ],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            openedScreen2 = opened2
            let thread4 = try await opened2.executorThreadIdentity()
            XCTAssertEqual(thread4, thread3)

            try await opened1.close()
            try await opened2.close()
            try await shared.closeForTesting()
        } catch {
            try? await openedScreen1?.close()
            try? await openedScreen2?.close()
            try? await shared.closeForTesting()
            throw error
        }
    }

    func testEmptySurfaceOpensReuseSharedRendererWithoutCreatingThrowawayRenderer() async throws {
        let shared = NuxieNativeSharedRenderer()
        var first: NuxieNativeRuntime?
        var second: NuxieNativeRuntime?
        do {
            let prewarmed = await shared.prewarm(prewarmSystemFont: false)
            XCTAssertTrue(prewarmed)
            let before = try await shared.rendererCreationCount()
            XCTAssertEqual(before, 1)
            let sharedThread = try await shared.executorThreadIdentity()

            let opened1 = try await NuxieNativeRuntime.openEmptySurface(
                assets: [],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            first = opened1
            let opened2 = try await NuxieNativeRuntime.openEmptySurface(
                assets: [
                    .image(name: "assets/placeholder.png", bytes: Data(), width: 4, height: 4)
                ],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            second = opened2

            let thread1 = try await opened1.executorThreadIdentity()
            let thread2 = try await opened2.executorThreadIdentity()
            XCTAssertEqual(thread1, sharedThread)
            XCTAssertEqual(thread2, sharedThread)
            let after = try await shared.rendererCreationCount()
            XCTAssertEqual(after, 1, "openEmptySurface must reuse the shared renderer rather than creating throwaway ones")
            XCTAssertTrue(shared.isReady)

            try await opened1.close()
            try await opened2.close()
            try await shared.closeForTesting()
        } catch {
            try? await first?.close()
            try? await second?.close()
            try? await shared.closeForTesting()
            throw error
        }
    }

    func testRegisterImageUpdatesEmptySurfacePlaceholderLiveOnOpenPlayer() async throws {
        let pngURL = try locateUnitFixture(named: "decoder-truecolor-alpha.bin")
        let pngBytes = try Data(contentsOf: pngURL)
        let shared = NuxieNativeSharedRenderer()
        do {
            let runtime = try await NuxieNativeRuntime.openEmptySurface(
                width: 390,
                height: 844,
                assets: [
                    .image(name: "assets/hero.png", bytes: Data(), width: 4, height: 4)
                ],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: shared
            )
            do {
                _ = try await runtime.step(elapsedSeconds: 0)

                // Hot-swap real decoded bytes into the live placeholder on the open player.
                try await runtime.registerImage(
                    name: "assets/hero.png",
                    bytes: pngBytes,
                    width: 4,
                    height: 4
                )

                _ = try await runtime.step(elapsedSeconds: 1.0 / 60.0)

                // Corrupt image bytes fail cleanly without tearing down the live player.
                do {
                    try await runtime.registerImage(
                        name: "assets/hero.png",
                        bytes: Data("not-a-valid-image".utf8),
                        width: 4,
                        height: 4
                    )
                    XCTFail("Expected corrupt image registration to throw")
                } catch {}
                _ = try await runtime.step(elapsedSeconds: 1.0 / 60.0)

                try await runtime.close()
                do {
                    try await runtime.registerImage(name: "assets/hero.png", bytes: pngBytes, width: 4, height: 4)
                    XCTFail("Expected registerImage on closed runtime to throw")
                } catch let error as NuxieNativeRuntimeError {
                    XCTAssertEqual(error, .closed)
                }
            } catch {
                try? await runtime.close()
                throw error
            }
            try await shared.closeForTesting()
        } catch {
            try? await shared.closeForTesting()
            throw error
        }
    }
    #endif

    // MARK: - VoiceOver / Assistive-Technology Gating on `NuxMachineScreenViewController`

    #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
    @MainActor
    func testScreenViewControllerGatesSemanticsOnAssistiveTechClientQueriesIslandsAndSheetScroll() async throws {
        let planURL = try locateViewsSlice1Plan()
        let planBytes = try Data(contentsOf: planURL)
        let session = try NuxMachineSession(plan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: Phase3EmptyStore(),
            bytes: Phase3EmptyByteSource(),
            engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
            onReport: { _ in }
        )
        let loop = NuxMachineScreenLoop(edge: edge)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        do {
            // Open the real views-slice-1 screen through NuxMachineEdge and verify it
            // runs on NuxieNativeSharedRenderer.shared.
            await edge.start(event: "opened", now: 1_000)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: 1_000)
            let openedScreen = await edge.screen()
            let runtime = try XCTUnwrap(openedScreen, "views-slice-1 must open a screen on 'opened'")
            let edgeThread = try await runtime.executorThreadIdentity()
            let sharedThread = try await NuxieNativeSharedRenderer.shared.executorThreadIdentity()
            XCTAssertEqual(
                edgeThread,
                sharedThread,
                "NuxMachineEdge.openRecords must reuse NuxieNativeSharedRenderer.shared"
            )

            // 1. Full-screen cover with VoiceOver OFF and no islands: skips semantic capture.
            var voiceOverRunning = false
            let coverPresented = NuxMachinePresented(
                shown: NuxMachineShown(journey: 1, instance: 1),
                route: "home",
                presentation: .cover
            )
            let coverVC = NuxMachineScreenViewController(presenting: coverPresented, loop: loop)
            coverVC.isAssistiveTechnologyRunning = { voiceOverRunning }
            window.rootViewController = coverVC
            window.isHidden = false
            coverVC.view.setNeedsLayout()
            window.layoutIfNeeded()

            XCTAssertFalse(coverVC.shouldCaptureSemantics(hasIslands: false))
            XCTAssertTrue(
                coverVC.shouldCaptureSemantics(hasIslands: true),
                "Screens with native islands must keep semantic capture active for control association"
            )

            try await runtime.setLayoutSize(width: 390, height: 844)
            await edge.frame(elapsedSeconds: 0, now: 1_016)
            let drew1 = try await coverVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drew1)
            XCTAssertEqual(coverVC.framesDrawn, 1)
            XCTAssertFalse(
                coverVC.lastDrawCapturedSemantics,
                "Cover without islands or assistive tech must skip capturesSemantics"
            )
            XCTAssertFalse(coverVC.accessibilityClientActiveForTesting)
            XCTAssertFalse(coverVC.hasPopulatedAccessibilityElementsForTesting)

            // 2. VoiceOver toggles ON live via notification: immediate on-demand capture populates semantics.
            voiceOverRunning = true
            NotificationCenter.default.post(name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
            await coverVC.waitForOnDemandSemanticsForTesting()
            XCTAssertTrue(coverVC.hasPopulatedAccessibilityElementsForTesting)
            XCTAssertTrue(coverVC.shouldCaptureSemantics(hasIslands: false))

            let drew2 = try await coverVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drew2)
            XCTAssertTrue(coverVC.lastDrawCapturedSemantics)

            // Queue a synthetic scrollable node focus while VoiceOver is ON, then turn VoiceOver OFF
            // and verify pending screen-reader requests are dropped so the display loop rests cleanly.
            let syntheticScrollableCapture = try NuxieNativeSemanticCapture(
                id: UUID(),
                tree: NuxieNativeSemanticTree(
                    renderRevision: 1,
                    treeVersion: 1,
                    nodes: [
                        NuxieNativeSemanticNode(
                            id: 1,
                            parentID: nil,
                            siblingIndex: 0,
                            role: NuxieNativeSemanticRole.button.rawValue,
                            stateFlags: 0,
                            traitFlags: 0,
                            headingLevel: 0,
                            actions: 1 << NuxieNativeSemanticAction.tap.rawValue,
                            bounds: CGRect(x: 20, y: 20, width: 120, height: 44),
                            label: "Continue",
                            value: "",
                            hint: "",
                            scrollRegion: 0
                        )
                    ]
                ),
                fieldsByTextRun: [:],
                scrollRegions: [
                    NuxieNativeScrollRegion(
                        bounds: CGRect(x: 0, y: 0, width: 390, height: 844),
                        canScroll: NuxieNativeScrollRegion.towardBottom,
                        parent: nil
                    )
                ]
            )
            coverVC.show(syntheticScrollableCapture)
            let contentView = try XCTUnwrap(coverVC.view.subviews.first)
            let syntheticElement = try XCTUnwrap(contentView.accessibilityElements?.first as? UIAccessibilityElement)
            syntheticElement.accessibilityElementDidBecomeFocused()
            XCTAssertNotNil(coverVC.screenReaderScrolling.target)
            XCTAssertTrue(coverVC.hasInput)

            // 3. VoiceOver toggles OFF live via notification: drops pending reader work and stops capture.
            voiceOverRunning = false
            NotificationCenter.default.post(name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
            XCTAssertFalse(coverVC.hasPopulatedAccessibilityElementsForTesting)
            XCTAssertFalse(coverVC.accessibilityClientActiveForTesting)
            XCTAssertFalse(coverVC.shouldCaptureSemantics(hasIslands: false))
            XCTAssertNil(
                coverVC.screenReaderScrolling.target,
                "Disabling VoiceOver must drop pending screen-reader scroll/focus work"
            )
            XCTAssertFalse(coverVC.hasInput, "Display loop must rest once VoiceOver disables semantics")

            let drew3 = try await coverVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drew3)
            XCTAssertFalse(coverVC.lastDrawCapturedSemantics)

            // 4. Retiring accessibility elements when the last island disappears:
            //    populate via synthetic island capture, then draw an island-free frame with VoiceOver OFF.
            coverVC.show(syntheticScrollableCapture)
            XCTAssertTrue(coverVC.hasPopulatedAccessibilityElementsForTesting)
            let drewAfterIslandRemoved = try await coverVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drewAfterIslandRemoved)
            XCTAssertFalse(coverVC.lastDrawCapturedSemantics)
            XCTAssertFalse(
                coverVC.hasPopulatedAccessibilityElementsForTesting,
                "Transitioning to an island-free frame with VoiceOver off must retire stale accessibility elements"
            )

            // 5. External accessibility client (e.g. XCUITest / Voice Control) performs its VERY FIRST
            //    synchronous read of `content.accessibilityElements` while VoiceOver is OFF:
            //    must return the current authored elements immediately on that first query!
            let firstClientRead = contentView.accessibilityElements
            XCTAssertTrue(coverVC.accessibilityClientActiveForTesting)
            XCTAssertTrue(
                coverVC.hasPopulatedAccessibilityElementsForTesting,
                "First synchronous accessibilityElements query must populate immediately via captureSemanticsSync"
            )
            XCTAssertFalse(
                (firstClientRead ?? []).isEmpty,
                "First synchronous accessibilityElements query on views-slice-1 must return authored elements"
            )
            XCTAssertFalse(
                (firstClientRead ?? []).contains { ($0 as? NSObject)?.accessibilityLabel == "Continue" },
                "Stale retired accessibility elements must not leak into subsequent client queries"
            )

            let drew4 = try await coverVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drew4)
            XCTAssertTrue(coverVC.lastDrawCapturedSemantics)

            // 6. Sheet presentation with VoiceOver OFF: captures scrollRegions for NuxMachineSheetPan
            //    while keeping UIKit accessibility element diffing lazy until queried.
            let sheetPresented = NuxMachinePresented(
                shown: NuxMachineShown(journey: 1, instance: 2),
                route: "paywall",
                presentation: .sheet
            )
            let sheetVC = NuxMachineScreenViewController(presenting: sheetPresented, loop: loop)
            sheetVC.isAssistiveTechnologyRunning = { false }
            let segment = NuxMachineSegmentController(pages: [sheetVC])
            window.rootViewController = segment
            segment.view.setNeedsLayout()
            window.layoutIfNeeded()

            XCTAssertTrue(
                sheetVC.shouldCaptureSemantics(hasIslands: false),
                "Sheets must capture scroll regions for sheet-vs-scroll gesture handoff"
            )
            let drewSheet = try await sheetVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drewSheet)
            XCTAssertTrue(sheetVC.lastDrawCapturedSemantics)
            XCTAssertNotNil(
                sheetVC.surfaceScrollRegionsForTesting,
                "Sheet surface must receive scrollRegions even when VoiceOver is off"
            )
            XCTAssertFalse(
                sheetVC.hasPopulatedAccessibilityElementsForTesting,
                "Sheet with VoiceOver off should defer UIKit accessibility element diffing until queried"
            )

            // Querying accessibility elements on the sheet populates synchronously from the cached capture
            // WITHOUT falsely marking `shownSinceFrame` (which tracks freshly drawn frames).
            sheetVC.frameEnded([], settled: true)
            XCTAssertFalse(sheetVC.shownSinceFrameForTesting)
            let sheetContent = try XCTUnwrap(sheetVC.view.subviews.first)
            let firstSheetRead = sheetContent.accessibilityElements
            XCTAssertTrue(sheetVC.accessibilityClientActiveForTesting)
            XCTAssertTrue(sheetVC.hasPopulatedAccessibilityElementsForTesting)
            XCTAssertFalse((firstSheetRead ?? []).isEmpty)
            XCTAssertFalse(
                sheetVC.shownSinceFrameForTesting,
                "On-demand accessibility publication must not falsely mark shownSinceFrame"
            )

            // 7. An edge configured WITHOUT `engineStepDeadline` must stay on an isolated executor so
            //    unbounded engine steps can never permanently wedge `NuxieNativeSharedRenderer.shared`.
            let isolatedSession = try NuxMachineSession(plan: planBytes)
            let isolatedEdge = NuxMachineEdge(
                session: isolatedSession,
                store: Phase3EmptyStore(),
                bytes: Phase3EmptyByteSource(),
                engineStepDeadline: nil,
                onReport: { _ in }
            )
            do {
                await isolatedEdge.start(event: "opened", now: 2_000)
                await isolatedEdge.assetsAnswered()
                await isolatedEdge.frame(elapsedSeconds: 0, now: 2_000)
                let isolatedOpened = await isolatedEdge.screen()
                let isolatedRuntime = try XCTUnwrap(isolatedOpened)
                let isolatedThread = try await isolatedRuntime.executorThreadIdentity()
                XCTAssertNotEqual(
                    isolatedThread,
                    sharedThread,
                    "NuxMachineEdge without engineStepDeadline must use an isolated executor"
                )
                try await isolatedEdge.close()
            } catch {
                try? await isolatedEdge.close()
                throw error
            }

            // 8. Repeated accessibility queries while a fallback on-demand capture is in flight
            //    must coalesce cleanly without stacking 50 ms synchronous timeouts.
            let busyShared = NuxieNativeSharedRenderer()
            let busyEntered = DispatchSemaphore(value: 0)
            let releaseBusy = DispatchSemaphore(value: 0)
            let busyRuntime = try await NuxieNativeRuntime.openEmptySurface(
                assets: [],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: busyShared
            )
            do {
                try await busyRuntime.enableSemantics()
                try await busyRuntime.setLayoutSize(width: 390, height: 844)
                _ = try await busyRuntime.step(elapsedSeconds: 0)

                let busyPresented = NuxMachinePresented(
                    shown: NuxMachineShown(journey: 2, instance: 1),
                    route: "busy",
                    presentation: .cover
                )
                let busyVC = NuxMachineScreenViewController(presenting: busyPresented, loop: loop)
                busyVC.isAssistiveTechnologyRunning = { false }
                window.rootViewController = busyVC
                busyVC.view.setNeedsLayout()
                window.layoutIfNeeded()
                let drewBusy = try await busyVC.applySizeAndDrawForTesting(busyRuntime)
                XCTAssertTrue(drewBusy)
                XCTAssertFalse(busyVC.hasPopulatedAccessibilityElementsForTesting)

                // Block the isolated test renderer briefly so the first synchronous query times out
                // and falls back to an async on-demand capture.
                try busyShared.enqueueOnActiveLaneForTesting {
                    busyEntered.signal()
                    _ = releaseBusy.wait(timeout: .now() + 5)
                }
                XCTAssertEqual(busyEntered.wait(timeout: .now() + 5), .success)

                let busyContent = try XCTUnwrap(busyVC.view.subviews.first)
                _ = busyContent.accessibilityElements
                XCTAssertTrue(
                    busyVC.hasPendingOnDemandSemanticsForTesting,
                    "Sync timeout must schedule a single async on-demand capture"
                )
                XCTAssertEqual(
                    try busyShared.queuedJobCountForTesting(),
                    1,
                    "Timed-out sync semantic read must be reused by the async fallback without queueing a second capture"
                )

                // Second immediate query while async fallback is pending must NOT block for another 50 ms.
                let repeatStart = DispatchTime.now().uptimeNanoseconds
                _ = busyContent.accessibilityElements
                let repeatElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - repeatStart) / 1_000_000.0
                XCTAssertLessThan(
                    repeatElapsedMs,
                    30.0,
                    "Repeated accessibility queries while fallback capture is in flight must coalesce immediately"
                )
                XCTAssertEqual(
                    try busyShared.queuedJobCountForTesting(),
                    1,
                    "Coalesced repeated accessibility queries must not queue additional captures"
                )

                releaseBusy.signal()
                await busyVC.waitForOnDemandSemanticsForTesting()
                XCTAssertTrue(busyVC.hasPopulatedAccessibilityElementsForTesting)
                XCTAssertFalse(busyVC.shownSinceFrameForTesting)

                try await busyRuntime.close()
                try await busyShared.closeForTesting()
            } catch {
                releaseBusy.signal()
                try? await busyRuntime.close()
                try? await busyShared.closeForTesting()
                throw error
            }

            // 9. An authored cover embedded inline inside a host-presented UIKit sheet
            //    must keep semantic scroll-region capture active for sheet-vs-scroll handoff.
            let hostRoot = UIViewController()
            window.rootViewController = hostRoot
            window.layoutIfNeeded()
            let presentedHostSheet = UIViewController()
            presentedHostSheet.modalPresentationStyle = .pageSheet
            let presentedInlineVC = NuxMachineScreenViewController(
                presenting: NuxMachinePresented(
                    shown: NuxMachineShown(journey: 3, instance: 1),
                    route: "inline-in-uikit-sheet",
                    presentation: .cover
                ),
                loop: loop
            )
            presentedInlineVC.isAssistiveTechnologyRunning = { false }
            presentedHostSheet.addChild(presentedInlineVC)
            presentedHostSheet.view.addSubview(presentedInlineVC.view)
            presentedInlineVC.didMove(toParent: presentedHostSheet)
            hostRoot.present(presentedHostSheet, animated: false)
            XCTAssertTrue(
                presentedInlineVC.shouldCaptureSemantics(hasIslands: false),
                "Inline cover inside a real UIKit-presented sheet must capture scroll regions"
            )
            hostRoot.dismiss(animated: false)

            // Also verify full Metal draw + surface.scrollRegions population inside a window-hosted
            // sheet container (logic-test windows lack a UIWindowScene transition coordinator).
            let drawableHostSheet = Phase3PresentedSheetHostViewController(presenter: hostRoot)
            let inlineCoverPresented = NuxMachinePresented(
                shown: NuxMachineShown(journey: 3, instance: 2),
                route: "inline-in-host-sheet",
                presentation: .cover
            )
            let inlineCoverVC = NuxMachineScreenViewController(presenting: inlineCoverPresented, loop: loop)
            inlineCoverVC.isAssistiveTechnologyRunning = { false }
            drawableHostSheet.addChild(inlineCoverVC)
            inlineCoverVC.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            drawableHostSheet.view.addSubview(inlineCoverVC.view)
            inlineCoverVC.didMove(toParent: drawableHostSheet)
            window.rootViewController = drawableHostSheet
            drawableHostSheet.view.setNeedsLayout()
            window.layoutIfNeeded()

            XCTAssertTrue(
                inlineCoverVC.shouldCaptureSemantics(hasIslands: false),
                "Inline cover inside a host-presented UIKit sheet must capture scroll regions"
            )
            let drewInlineSheet = try await inlineCoverVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drewInlineSheet)
            XCTAssertTrue(inlineCoverVC.lastDrawCapturedSemantics)
            XCTAssertNotNil(
                inlineCoverVC.surfaceScrollRegionsForTesting,
                "Inline cover in host sheet must populate surface.scrollRegions"
            )
            XCTAssertFalse(
                inlineCoverVC.hasPopulatedAccessibilityElementsForTesting,
                "Inline cover in host sheet with VoiceOver off should keep element diffing lazy"
            )

            // 10. During a page transition (`stepping == true`), even a screen that never
            //     published semantics must explicitly set `content.accessibilityElements = []`
            //     so mounted native controls are not exposed via UIKit subview traversal.
            let steppingPresented = NuxMachinePresented(
                shown: NuxMachineShown(journey: 4, instance: 1),
                route: "stepping-cover",
                presentation: .cover
            )
            let steppingVC = NuxMachineScreenViewController(presenting: steppingPresented, loop: loop)
            steppingVC.isAssistiveTechnologyRunning = { false }
            window.rootViewController = steppingVC
            steppingVC.view.setNeedsLayout()
            window.layoutIfNeeded()
            let steppingContent = try XCTUnwrap(steppingVC.view.subviews.first)
            let mountedControl = UITextField(frame: CGRect(x: 16, y: 16, width: 200, height: 44))
            mountedControl.accessibilityLabel = "Hidden During Step"
            steppingContent.addSubview(mountedControl)

            let drewStepping = try await steppingVC.applySizeAndDrawForTesting(runtime, stepping: true)
            XCTAssertTrue(drewStepping)
            XCTAssertFalse(steppingVC.hasPopulatedAccessibilityElementsForTesting)
            let steppingElements = steppingContent.accessibilityElements
            XCTAssertNotNil(
                steppingElements,
                "Stepping must install an explicit empty accessibilityElements array to suppress subviews"
            )
            XCTAssertEqual(
                steppingElements?.count,
                0,
                "Native controls mounted inside content must stay hidden during page steps"
            )

            // 11. Inline cover inside a host UIScrollView or custom draggable container (ancestor
            //     non-screen-edge UIPanGestureRecognizer) keeps scroll regions live, while a
            //     full-screen cover inside NuxMachineSegmentController (even with iOS 26+
            //     interactiveContentPopGestureRecognizer) still skips semantic capture.
            let coverSegmentVC = NuxMachineScreenViewController(
                presenting: NuxMachinePresented(
                    shown: NuxMachineShown(journey: 5, instance: 1),
                    route: "cover-in-segment",
                    presentation: .cover
                ),
                loop: loop
            )
            coverSegmentVC.isAssistiveTechnologyRunning = { false }
            let coverSegment = NuxMachineSegmentController(pages: [coverSegmentVC])
            window.rootViewController = coverSegment
            coverSegment.view.setNeedsLayout()
            window.layoutIfNeeded()
            XCTAssertFalse(
                coverSegmentVC.shouldCaptureSemantics(hasIslands: false),
                "Full-screen cover inside non-sheet NuxMachineSegmentController must still skip semantic capture"
            )

            let scrollHost = UIViewController()
            let hostScrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            scrollHost.view.addSubview(hostScrollView)
            let scrollCoverVC = NuxMachineScreenViewController(
                presenting: NuxMachinePresented(
                    shown: NuxMachineShown(journey: 5, instance: 2),
                    route: "inline-in-scrollview",
                    presentation: .cover
                ),
                loop: loop
            )
            scrollCoverVC.isAssistiveTechnologyRunning = { false }
            scrollHost.addChild(scrollCoverVC)
            scrollCoverVC.view.frame = hostScrollView.bounds
            hostScrollView.addSubview(scrollCoverVC.view)
            scrollCoverVC.didMove(toParent: scrollHost)
            window.rootViewController = scrollHost
            scrollHost.view.setNeedsLayout()
            window.layoutIfNeeded()

            XCTAssertTrue(
                scrollCoverVC.shouldCaptureSemantics(hasIslands: false),
                "Inline cover inside a host UIScrollView must capture scroll regions for pan handoff"
            )
            let drewScrollHosted = try await scrollCoverVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drewScrollHosted)
            XCTAssertTrue(scrollCoverVC.lastDrawCapturedSemantics)
            XCTAssertNotNil(scrollCoverVC.surfaceScrollRegionsForTesting)
            XCTAssertFalse(scrollCoverVC.hasPopulatedAccessibilityElementsForTesting)

            loop.stop()
            window.isHidden = true
            try await edge.close()
        } catch {
            loop.stop()
            window.isHidden = true
            try? await edge.close()
            throw error
        }
    }

    func testSharedRendererEdgeKeepsInputLiveWhileAwayAndQuarantinesWedgedStepsAfterCancellation() async throws {
        let planURL = try locateViewsSlice1Plan()
        let planBytes = try Data(contentsOf: planURL)

        // Part A: While `isHere == false` (including PrimerDevice's return-check window),
        // foreground frames still step normally without discarding input or arming the session
        // deadline clock, and `fault` stays nil.
        let sleepCalls = Phase3LockedBox<Int>(0)
        let awayStepCalls = Phase3LockedBox<Int>(0)
        let awaySession = try NuxMachineSession(plan: planBytes)
        let awayEdge = NuxMachineEdge(
            session: awaySession,
            store: Phase3EmptyStore(),
            bytes: Phase3EmptyByteSource(),
            engineStepDeadline: 0.5,
            sleep: { _ in
                sleepCalls.mutate { $0 += 1 }
                try await Task.sleep(nanoseconds: 60_000_000_000)
            },
            deliverPress: { try awaySession.scenePress($0, on: $1, now: $2) },
            stepDriver: { player, pointers, focusInputs, textEdits, elapsedSeconds in
                awayStepCalls.mutate { $0 += 1 }
                return try await player.step(
                    pointers: pointers,
                    focusInputs: focusInputs,
                    textEdits: textEdits,
                    elapsedSeconds: elapsedSeconds
                )
            },
            onReport: { _ in }
        )
        do {
            await awayEdge.start(event: "opened", now: 1_000)
            await awayEdge.assetsAnswered()
            let opened = await awayEdge.screen()
            XCTAssertNotNil(opened)

            await awayEdge.presence(here: false, now: 1_005)
            _ = await awayEdge.frame(elapsedSeconds: 0, now: 1_016)
            XCTAssertGreaterThan(
                awayStepCalls.get(),
                0,
                "Frames while Primer holds presence(here: true) must stay live and not drop input"
            )
            XCTAssertEqual(
                sleepCalls.get(),
                0,
                "Session deadline sleep timer must remain suppressed while isHere == false"
            )
            let awayFault = await awayEdge.fault
            XCTAssertNil(awayFault)
            try await awayEdge.close()
        } catch {
            try? await awayEdge.close()
            throw error
        }

        // Part B: If a frame task is cancelled after submitting a step on the shared lane,
        // the outer frame returns cleanly without faulting the session, while the detached
        // liveness watchdog still quarantines the shared lane if the native call ignores
        // Swift task cancellation and wedges past `engineStepDeadline`.
        let stepEntered = AsyncGate()
        let releaseWedgedStep = Phase3NonCancellableGate()
        let cancelSession = try NuxMachineSession(plan: planBytes)
        let cancelEdge = NuxMachineEdge(
            session: cancelSession,
            store: Phase3EmptyStore(),
            bytes: Phase3EmptyByteSource(),
            engineStepDeadline: 0.15,
            sleep: { _ in
                try await Task.sleep(nanoseconds: 60_000_000_000)
            },
            deliverPress: { try cancelSession.scenePress($0, on: $1, now: $2) },
            stepDriver: { _, _, _, _, _ in
                await stepEntered.open()
                await releaseWedgedStep.waitIgnoringCancellation()
                throw CancellationError()
            },
            onReport: { _ in }
        )
        do {
            await cancelEdge.start(event: "opened", now: 2_000)
            await cancelEdge.assetsAnswered()
            let opened = await cancelEdge.screen()
            let player = try XCTUnwrap(opened)
            XCTAssertFalse(player.isExecutorQuarantined)

            let frameTask = Task {
                await cancelEdge.frame(elapsedSeconds: 0, now: 2_016)
            }
            try await waitForGate(stepEntered, timeoutSeconds: 5, label: "wedged step entry")

            // Cancel the frame task while the step is still in flight.
            frameTask.cancel()
            _ = await frameTask.value
            let faultAfterCancel = await cancelEdge.fault
            XCTAssertNil(faultAfterCancel, "Cancelling a frame must not fault the session with engine.deadline")

            // Keep the step blocked past `engineStepDeadline` and verify the detached
            // watchdog quarantines the shared lane anyway.
            let quarantineDeadline = Date().addingTimeInterval(3)
            while !player.isExecutorQuarantined, Date() < quarantineDeadline {
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            XCTAssertTrue(
                player.isExecutorQuarantined,
                "Detached shared-lane watchdog must quarantine wedged steps even after frame cancellation"
            )

            releaseWedgedStep.open()
            try await cancelEdge.close()
        } catch {
            releaseWedgedStep.open()
            try? await cancelEdge.close()
            throw error
        }
    }

    func testInFlightFrameGateEnforcesTripleBufferingBackpressureAndDrain() async throws {
        let gate = NuxMachineInFlightFrameGate(maxInFlight: 3)
        XCTAssertEqual(gate.inFlightCount, 0)
        // Draining an idle gate returns immediately without suspending.
        await gate.drain()

        // Acquire all 3 permits synchronously (triple-buffered).
        await gate.acquire()
        await gate.acquire()
        await gate.acquire()
        XCTAssertEqual(gate.inFlightCount, 3)

        // 4th acquire must wait for backpressure until a release fires.
        let fourthStarted = AsyncGate()
        let fourthAcquired = AsyncGate()
        let fourthTask = Task {
            await fourthStarted.open()
            await gate.acquire()
            await fourthAcquired.open()
        }
        try await waitForGate(fourthStarted, timeoutSeconds: 2, label: "4th acquire entry")
        try await Task.sleep(nanoseconds: 25_000_000)
        XCTAssertEqual(gate.inFlightCount, 3)

        // Releasing one permit transfers directly to the waiting 4th acquire.
        gate.release()
        try await waitForGate(fourthAcquired, timeoutSeconds: 2, label: "4th acquire completion")
        await fourthTask.value
        XCTAssertEqual(gate.inFlightCount, 3)

        // Drain waits until all 3 active permits release.
        let drainStarted = AsyncGate()
        let drainFinished = AsyncGate()
        let drainTask = Task {
            await drainStarted.open()
            await gate.drain()
            await drainFinished.open()
        }
        try await waitForGate(drainStarted, timeoutSeconds: 2, label: "drain entry")
        gate.release()
        gate.release()
        XCTAssertEqual(gate.inFlightCount, 1)
        gate.release()
        try await waitForGate(drainFinished, timeoutSeconds: 2, label: "drain completion")
        await drainTask.value
        XCTAssertEqual(gate.inFlightCount, 0)

        // Gate remains reusable after drain.
        await gate.acquire()
        XCTAssertEqual(gate.inFlightCount, 1)
        gate.release()
        XCTAssertEqual(gate.inFlightCount, 0)
    }

    @MainActor
    func testSheetScrollRegionsOnlySemanticsPerFramePresentedCachingAndFramePacing() async throws {
        let planURL = try locateViewsSlice1Plan()
        let planBytes = try Data(contentsOf: planURL)
        let session = try NuxMachineSession(plan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: Phase3EmptyStore(),
            bytes: Phase3EmptyByteSource(),
            engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
            onReport: { _ in }
        )
        let loop = NuxMachineScreenLoop(edge: edge)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        do {
            await edge.start(event: "opened", now: 1_000)
            await edge.assetsAnswered()
            let initialResult = await edge.frameWithDrawings(elapsedSeconds: 0, now: 1_000)
            let presentedShown = try XCTUnwrap(initialResult.drawings.keys.first)
            let runtime = try XCTUnwrap(initialResult.drawings[presentedShown]?.player)

            // 1. Allocation-free `containsPresented` check and delivery-scoped `showing()` cache:
            //    steady-state frames must call `session.presented()` at most once per frame
            //    (down from 6-12x across stepPlayer, followRows, readIslands, readDrawnFields,
            //    sync, and waitsForFrame).
            XCTAssertTrue(try session.containsPresented(presentedShown))
            XCTAssertFalse(
                try session.containsPresented(NuxMachineShown(journey: 999, instance: 999))
            )
            let readsBefore = await edge.sessionPresentedReadCountForTesting
            for tickIndex in 1...10 {
                _ = await edge.frameWithDrawings(
                    elapsedSeconds: 1.0 / 120.0,
                    now: 1_000 + Int64(tickIndex * 8)
                )
            }
            let readsAfter = await edge.sessionPresentedReadCountForTesting
            let readsPerFrame = readsAfter - readsBefore
            XCTAssertLessThanOrEqual(
                readsPerFrame,
                10,
                "10 steady-state frames must issue at most 1 session.presented() read per frame (got \(readsPerFrame))"
            )

            // 2. Sheet presentation with VoiceOver OFF and no islands uses lightweight
            //    scroll-region-only capture on hot frames (skipping full node tree serialization)
            //    while still populating scrollRegions and serving immediate on-demand accessibility.
            let sheetVC = NuxMachineScreenViewController(
                presenting: NuxMachinePresented(
                    shown: presentedShown,
                    route: "paywall",
                    presentation: .sheet
                ),
                loop: loop
            )
            sheetVC.isAssistiveTechnologyRunning = { false }
            var firstFrameDrawnCount = 0
            sheetVC.onFirstFrameDrawn = {
                firstFrameDrawnCount += 1
            }
            let segment = NuxMachineSegmentController(pages: [sheetVC])
            window.rootViewController = segment
            window.isHidden = false
            segment.view.setNeedsLayout()
            window.layoutIfNeeded()

            try await runtime.setLayoutSize(width: 390, height: 844)
            let drew1 = try await sheetVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drew1)
            XCTAssertEqual(sheetVC.framesDrawn, 1)
            XCTAssertEqual(firstFrameDrawnCount, 1, "onFirstFrameDrawn must fire once on frame 1")
            XCTAssertNil(sheetVC.onFirstFrameDrawn)
            XCTAssertTrue(sheetVC.lastDrawCapturedSemantics)
            XCTAssertFalse(
                sheetVC.lastDrawCapturedFullSemanticsForTesting,
                "Sheet with VoiceOver OFF and no islands must use scrollRegionsOnly instead of full semantic tree capture"
            )
            XCTAssertNotNil(sheetVC.surfaceScrollRegionsForTesting)
            XCTAssertFalse(sheetVC.hasPopulatedAccessibilityElementsForTesting)

            // Subsequent steady-state frames run through the bounded 3-deep submission gate
            // without re-firing onFirstFrameDrawn or leaking permits.
            for frameIndex in 2...6 {
                _ = await edge.frameWithDrawings(
                    elapsedSeconds: 1.0 / 120.0,
                    now: 1_100 + Int64(frameIndex * 8)
                )
                let drew = try await sheetVC.applySizeAndDrawForTesting(runtime)
                XCTAssertTrue(drew)
                XCTAssertEqual(sheetVC.framesDrawn, frameIndex)
                XCTAssertFalse(sheetVC.lastDrawCapturedFullSemanticsForTesting)
            }
            XCTAssertEqual(firstFrameDrawnCount, 1, "onFirstFrameDrawn must remain single-shot across steady-state frames")

            // Resizing cleanly drains in-flight frames and updates drawable size.
            window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
            segment.view.setNeedsLayout()
            window.layoutIfNeeded()
            let drewResized = try await sheetVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drewResized)
            let expectedWidth = ceil(430.0 * sheetVC.surfaceFacts.contentsScale)
            let expectedHeight = ceil(932.0 * sheetVC.surfaceFacts.contentsScale)
            XCTAssertEqual(sheetVC.surfaceFacts.drawn, CGSize(width: expectedWidth, height: expectedHeight))

            // On-demand accessibility query on the scrollRegionsOnly sheet populates immediately
            // and enables full semantics on subsequent draws.
            let sheetContent = try XCTUnwrap(sheetVC.view.subviews.first)
            let elements = sheetContent.accessibilityElements
            XCTAssertTrue(sheetVC.accessibilityClientActiveForTesting)
            XCTAssertTrue(sheetVC.hasPopulatedAccessibilityElementsForTesting)
            XCTAssertFalse((elements ?? []).isEmpty)

            let drewAfterQuery = try await sheetVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drewAfterQuery)
            XCTAssertTrue(
                sheetVC.lastDrawCapturedFullSemanticsForTesting,
                "Active accessibility client must promote sheet draws to full semantic capture"
            )

            // Wait briefly for deferred C-API completions on the global queue to settle to zero.
            let drainDeadline = Date().addingTimeInterval(2)
            while sheetVC.inFlightFrameCountForTesting > 0, Date() < drainDeadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(
                sheetVC.inFlightFrameCountForTesting,
                0,
                "All submitted Metal frames must release their in-flight gate permits"
            )

            // 3. Drive NuxMachineScreenLoop.tick(at:) end-to-end across Frame 1,
            //    steady-state frames, and a multi-frame pointer drag to verify
            //    coalesced pre-step/post-step actor hops, onFirstFrameDrawn, and
            //    pointer-times caching.
            let loopCoverVC = NuxMachineScreenViewController(
                presenting: NuxMachinePresented(
                    shown: presentedShown,
                    route: "home",
                    presentation: .cover
                ),
                loop: loop
            )
            loopCoverVC.isAssistiveTechnologyRunning = { false }
            var loopFirstFrameCount = 0
            loopCoverVC.onFirstFrameDrawn = {
                loopFirstFrameCount += 1
            }
            window.rootViewController = loopCoverVC
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            loopCoverVC.view.setNeedsLayout()
            window.layoutIfNeeded()
            loop.screens = [loopCoverVC]

            let loopReadsBefore = await edge.sessionPresentedReadCountForTesting
            loop.tick(at: 10.0)
            await loop.lane.inLane {}
            XCTAssertEqual(loopCoverVC.framesDrawn, 1)
            XCTAssertEqual(loopFirstFrameCount, 1)
            XCTAssertFalse(loopCoverVC.lastDrawCapturedSemantics)
            XCTAssertFalse(loopCoverVC.lastDrawCapturedFullSemanticsForTesting)

            // Drive 5 steady-state 120 Hz ticks + a real 3-frame pointer drag (.down, .move, .up).
            for tick in 1...5 {
                loop.tick(at: 10.0 + Double(tick) / 120.0)
                await loop.lane.inLane {}
            }
            XCTAssertEqual(loopCoverVC.framesDrawn, 6)
            XCTAssertEqual(loopFirstFrameCount, 1)
            XCTAssertFalse(loopCoverVC.needsSizePreparationForTesting)
            XCTAssertTrue(loopCoverVC.needsTrustPointerTimesForTesting)

            let loopSurface = try XCTUnwrap(
                loopCoverVC.view.subviews.first?.subviews.first as? NuxMachineSurfaceView
            )
            let touchOwner = NSObject()
            let touchID = ObjectIdentifier(touchOwner)
            let dragSteps: [(NuxieNativePointerKind, CGPoint, TimeInterval)] = [
                (.down, CGPoint(x: 195, y: 400), 100.0),
                (.move, CGPoint(x: 195, y: 360), 100.008),
                (.up, CGPoint(x: 195, y: 320), 100.016),
            ]
            for (offset, step) in dragSteps.enumerated() {
                loopSurface.deliver([NuxMachineTouch(touchID, at: step.1, time: step.2)], as: step.0)
                loop.tick(at: 10.0 + Double(6 + offset) / 120.0)
                await loop.lane.inLane {}
                let trustedOnRuntime = await runtime.trustsPointerTimes
                XCTAssertTrue(trustedOnRuntime, "First pointer tick must trust pointer times on runtime")
                XCTAssertFalse(
                    loopCoverVC.needsTrustPointerTimesForTesting,
                    "Pointer-times trust must remain cached across subsequent drag frames"
                )
            }
            XCTAssertEqual(loopCoverVC.framesDrawn, 9)
            XCTAssertEqual(loopFirstFrameCount, 1)

            let loopReadsAfter = await edge.sessionPresentedReadCountForTesting
            XCTAssertLessThanOrEqual(
                loopReadsAfter - loopReadsBefore,
                9,
                "9 NuxMachineScreenLoop frames must perform at most 1 session.presented() read per frame"
            )

            // Verify runtime-mismatch recovery: if `sizedRuntime` mismatches the live player
            // returned by `edge.frameWithDrawings`, `runFrame` must invalidate cached preparation
            // so the next tick re-sizes and draws cleanly without livelocking.
            let mismatchShared = NuxieNativeSharedRenderer()
            let mismatchRuntime = try await NuxieNativeRuntime.openEmptySurface(
                assets: [],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: mismatchShared
            )
            do {
                try await mismatchRuntime.setLayoutSize(width: 390, height: 844)
                _ = try await mismatchRuntime.step(elapsedSeconds: 0)
                let drewMismatch = try await loopCoverVC.applySizeAndDrawForTesting(mismatchRuntime)
                XCTAssertTrue(drewMismatch)
                let framesBeforeMismatchTick = loopCoverVC.framesDrawn
                XCTAssertFalse(loopCoverVC.needsSizePreparationForTesting)

                // Tick 1 observes `after.player !== sizedRuntime`, invalidates preparation,
                // and requests a follow-up frame rather than spinning without re-sizing.
                loop.tick(at: 10.1)
                await loop.lane.inLane {}
                XCTAssertEqual(loopCoverVC.framesDrawn, framesBeforeMismatchTick)
                XCTAssertTrue(loopCoverVC.needsSizePreparationForTesting)
                XCTAssertTrue(loopCoverVC.needsTrustPointerTimesForTesting)

                // Tick 2 re-prepares for `edge`'s live runtime and draws cleanly.
                loop.tick(at: 10.1 + 1.0 / 120.0)
                await loop.lane.inLane {}
                XCTAssertEqual(loopCoverVC.framesDrawn, framesBeforeMismatchTick + 1)
                XCTAssertFalse(loopCoverVC.needsSizePreparationForTesting)

                try await mismatchRuntime.close()
                try await mismatchShared.closeForTesting()
            } catch {
                try? await mismatchRuntime.close()
                try? await mismatchShared.closeForTesting()
                throw error
            }

            // Wait for any deferred C-API completions on loopCoverVC to settle.
            let loopDrainDeadline = Date().addingTimeInterval(2)
            while loopCoverVC.inFlightFrameCountForTesting > 0, Date() < loopDrainDeadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(loopCoverVC.inFlightFrameCountForTesting, 0)

            loop.stop()
            window.isHidden = true
            try await edge.close()
        } catch {
            loop.stop()
            window.isHidden = true
            try? await edge.close()
            throw error
        }
    }

    @MainActor
    func testRenderFrameRecoversNonFatallyFromTransientPostPresentHandleMismatch() async throws {
        let planURL = try locateViewsSlice1Plan()
        let planBytes = try Data(contentsOf: planURL)
        let session = try NuxMachineSession(plan: planBytes)
        let edge = NuxMachineEdge(
            session: session,
            store: Phase3EmptyStore(),
            bytes: Phase3EmptyByteSource(),
            onReport: { _ in }
        )
        let loop = NuxMachineScreenLoop(edge: edge)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.makeKeyAndVisible()

        do {
            await edge.start(event: "opened", now: 1_000)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: 1_016)
            let mountedRuntime = await edge.screen()
            let runtime = try XCTUnwrap(mountedRuntime)

            // Part A: Direct NuxieNativeRuntime.renderFrame recovery for both `.full`
            // and `.scrollRegionsOnly` when post-present C semantic snapshot returns
            // real `NuxStatus::HandleMismatch` (status 9).
            let metalLayer = CAMetalLayer()
            metalLayer.device = try await runtime.metalDevice().value
            metalLayer.pixelFormat = .bgra8Unorm
            metalLayer.framebufferOnly = false
            metalLayer.contentsScale = 2.0
            metalLayer.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            metalLayer.drawableSize = CGSize(width: 780, height: 1688)
            try await runtime.setLayoutSize(width: 390, height: 844)
            _ = try await runtime.resize(pixelWidth: 780, pixelHeight: 1688)
            _ = try await runtime.step(elapsedSeconds: 0)

            for mode in [NuxieNativeSemanticsCaptureMode.full, .scrollRegionsOnly] {
                try await runtime.schedulePostPresentRenderRevisionInvalidationForTesting(count: 1)
                let completionCount = Phase3LockedBox<Int>(0)
                let completionLatch = DispatchSemaphore(value: 0)
                let drawable0 = try XCTUnwrap(metalLayer.nextDrawable())
                let staleFrame = try await runtime.renderFrame(
                    layoutScaleFactor: 2.0,
                    drawable: .available(NuxieNativeDrawable(drawable0)),
                    semanticsMode: mode,
                    completion: {
                        completionCount.mutate { $0 += 1 }
                        completionLatch.signal()
                    }
                )
                XCTAssertEqual(staleFrame.outcome.disposition, .presented)
                XCTAssertTrue(staleFrame.semanticsStale, "HandleMismatch on \(mode) must set semanticsStale = true")
                XCTAssertNil(staleFrame.semantics)
                XCTAssertNil(staleFrame.scrollRegions)
                XCTAssertEqual(completionLatch.wait(timeout: .now() + 2.0), .success)
                XCTAssertEqual(completionCount.get(), 1, "completion token must fire exactly once on stale recovery")

                // Next frame without revision skew recovers semantics cleanly.
                let nextLatch = DispatchSemaphore(value: 0)
                let drawable1 = try XCTUnwrap(metalLayer.nextDrawable())
                let cleanFrame = try await runtime.renderFrame(
                    layoutScaleFactor: 2.0,
                    drawable: .available(NuxieNativeDrawable(drawable1)),
                    semanticsMode: mode,
                    completion: { nextLatch.signal() }
                )
                XCTAssertEqual(cleanFrame.outcome.disposition, .presented)
                XCTAssertFalse(cleanFrame.semanticsStale)
                switch mode {
                case .full:
                    XCTAssertNotNil(cleanFrame.semantics, "Next frame must capture full semantics after HandleMismatch")
                    XCTAssertNotNil(cleanFrame.scrollRegions)
                case .scrollRegionsOnly:
                    XCTAssertNil(cleanFrame.semantics)
                    XCTAssertNotNil(cleanFrame.scrollRegions, "Next frame must capture scroll regions after HandleMismatch")
                case .none:
                    break
                }
                XCTAssertEqual(nextLatch.wait(timeout: .now() + 2.0), .success)
            }

            // Part B: End-to-end NuxMachineScreenViewController.draw resilience:
            // Frame 0 with VoiceOver (.full) hitting HandleMismatch must NOT throw/fault,
            // must mark stale, and Frame 1 must refresh semantics cleanly.
            let currentShown = await edge.shown
            let shown = try XCTUnwrap(currentShown)
            let presented = NuxMachinePresented(shown: shown, route: "stale-recovery", presentation: .cover)
            let screenVC = NuxMachineScreenViewController(presenting: presented, loop: loop)
            screenVC.isAssistiveTechnologyRunning = { true }
            window.rootViewController = screenVC
            screenVC.view.setNeedsLayout()
            window.layoutIfNeeded()

            try await runtime.schedulePostPresentRenderRevisionInvalidationForTesting(count: 1)
            loop.clearFrameRequestedForTesting()
            let drewStale = try await screenVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drewStale, "Transient HandleMismatch must recover without faulting")
            XCTAssertTrue(screenVC.lastDrawSemanticsStaleForTesting)
            XCTAssertFalse(screenVC.lastDrawCapturedSemantics)
            XCTAssertFalse(screenVC.lastDrawCapturedFullSemanticsForTesting)
            XCTAssertTrue(loop.hasFrameRequestedForTesting, "stale semantics frame must schedule a follow-up refresh")

            // Subsequent draw refreshes full semantics cleanly and resets the retry counter.
            loop.clearFrameRequestedForTesting()
            let drewClean = try await screenVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drewClean)
            XCTAssertFalse(screenVC.lastDrawSemanticsStaleForTesting)
            XCTAssertTrue(screenVC.lastDrawCapturedSemantics)
            XCTAssertTrue(screenVC.lastDrawCapturedFullSemanticsForTesting)
            XCTAssertTrue(screenVC.hasPopulatedAccessibilityElementsForTesting)
            XCTAssertFalse(loop.hasFrameRequestedForTesting)

            // Repeated consecutive stale frames remain non-fatal and request
            // follow-up refreshes only up to the bounded cap (3), stopping on the 4th.
            try await runtime.schedulePostPresentRenderRevisionInvalidationForTesting(count: 4)
            for attempt in 1...4 {
                loop.clearFrameRequestedForTesting()
                let drew = try await screenVC.applySizeAndDrawForTesting(runtime)
                XCTAssertTrue(drew)
                XCTAssertTrue(screenVC.lastDrawSemanticsStaleForTesting)
                XCTAssertEqual(
                    loop.hasFrameRequestedForTesting,
                    attempt <= 3,
                    "stale semantics frame #\(attempt) follow-up request mismatch"
                )
            }
            loop.clearFrameRequestedForTesting()
            let drewFinalClean = try await screenVC.applySizeAndDrawForTesting(runtime)
            XCTAssertTrue(drewFinalClean)
            XCTAssertFalse(screenVC.lastDrawSemanticsStaleForTesting)
            XCTAssertTrue(screenVC.lastDrawCapturedFullSemanticsForTesting)
            XCTAssertFalse(loop.hasFrameRequestedForTesting)

            let drainDeadline = Date().addingTimeInterval(2)
            while screenVC.inFlightFrameCountForTesting > 0, Date() < drainDeadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(screenVC.inFlightFrameCountForTesting, 0)

            let edgeFault = await edge.fault
            XCTAssertNil(edgeFault, "Transient HandleMismatch must never fault the edge")

            loop.stop()
            window.isHidden = true
            try await edge.close()
        } catch {
            loop.stop()
            window.isHidden = true
            try? await edge.close()
            throw error
        }
    }

    private func locateViewsSlice1Plan() throws -> URL {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Primer
            .deletingLastPathComponent() // NuxieUnitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let candidate = repoRoot.appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/views-slice-1/plan.bin")
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw XCTSkip("views-slice-1/plan.bin fixture not found at \(candidate.path)")
        }
        return candidate
    }
    #endif

    // MARK: - Helpers

    private func locateUnitFixture(named filename: String) throws -> URL {
        let nsName = filename as NSString
        let ext = nsName.pathExtension
        let stem = nsName.deletingPathExtension
        if let bundled = Bundle(for: Self.self).url(
            forResource: stem,
            withExtension: ext.isEmpty ? nil : ext,
            subdirectory: "Fixtures"
        ) ?? Bundle(for: Self.self).url(
            forResource: stem,
            withExtension: ext.isEmpty ? nil : ext
        ) {
            return bundled
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Primer
            .deletingLastPathComponent() // NuxieUnitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let candidate = repoRoot.appendingPathComponent("Tests/NuxieUnitTests/Fixtures/\(filename)")
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw XCTSkip("Fixture \(filename) not found in bundle or workspace")
        }
        return candidate
    }

    private func waitForGate(_ gate: AsyncGate, timeoutSeconds: TimeInterval, label: String) async throws {
        try await waitForValue(timeoutSeconds: timeoutSeconds, label: label) {
            try await gate.wait()
        }
    }

    /// Races `operation` against `timeoutSeconds` without waiting for a stuck
    /// `operation` to drain after timeout (unlike `withThrowingTaskGroup`).
    private func waitForValue<Value: Sendable>(
        timeoutSeconds: TimeInterval,
        label: String,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let box = Phase3TimeoutRaceBox<Value>()
        let nanos = UInt64((max(0.001, timeoutSeconds) * 1_000_000_000.0).rounded())
        return try await withCheckedThrowingContinuation { continuation in
            box.install(continuation)
            let opTask = Task {
                do {
                    box.settle(.success(try await operation()))
                } catch {
                    box.settle(.failure(error))
                }
            }
            let timerTask = Task {
                do {
                    try await Task.sleep(nanoseconds: nanos)
                } catch {
                    return
                }
                box.settle(.failure(Phase3TimeoutError(label: label)))
            }
            box.attach([opTask, timerTask])
        }
    }
}

private final class Phase3TimeoutRaceBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var settled = false
    private var continuation: CheckedContinuation<Value, any Error>?
    private var pendingResult: Result<Value, any Error>?
    private var tasks: [Task<Void, Never>] = []

    func install(_ continuation: CheckedContinuation<Value, any Error>) {
        let immediate: Result<Value, any Error>? = lock.withLock {
            if let pendingResult {
                return pendingResult
            }
            self.continuation = continuation
            return nil
        }
        if let immediate {
            continuation.resume(with: immediate)
        }
    }

    func attach(_ newTasks: [Task<Void, Never>]) {
        let cancelNow: Bool = lock.withLock {
            if settled { return true }
            tasks = newTasks
            return false
        }
        if cancelNow {
            for task in newTasks { task.cancel() }
        }
    }

    func settle(_ result: Result<Value, any Error>) {
        let (cont, toCancel): (CheckedContinuation<Value, any Error>?, [Task<Void, Never>]) = lock.withLock {
            guard !settled else { return (nil, []) }
            settled = true
            pendingResult = result
            let c = continuation
            continuation = nil
            let t = tasks
            tasks = []
            return (c, t)
        }
        for task in toCancel { task.cancel() }
        cont?.resume(with: result)
    }
}

private struct Phase3TimeoutError: Error, LocalizedError {
    let label: String
    var errorDescription: String? { "Timed out waiting for \(label)" }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters.values
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async throws {
        if isOpen { return }
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if isOpen {
                    continuation.resume()
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }
}

private final class Phase3LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.withLock { value }
    }

    func mutate(_ body: (inout Value) -> Void) {
        lock.withLock { body(&value) }
    }
}

private final class Phase3DeinitToken: @unchecked Sendable {
    private let onDeinit: @Sendable () -> Void

    init(onDeinit: @escaping @Sendable () -> Void) {
        self.onDeinit = onDeinit
    }

    deinit {
        onDeinit()
    }
}

private final class Phase3NonCancellableGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !isOpen else { return [] }
            isOpen = true
            let all = waiters
            waiters.removeAll()
            return all
        }
        for waiter in pending {
            waiter.resume()
        }
    }

    func waitIgnoringCancellation() async {
        await withCheckedContinuation { continuation in
            let openNow: Bool = lock.withLock {
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if openNow {
                continuation.resume()
            }
        }
    }
}

private final class Phase3FakeMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64

    init(nanos: UInt64) {
        self.nanos = nanos
    }

    func now() -> UInt64 {
        lock.withLock { nanos }
    }

    func advance(ms: Double) {
        lock.withLock {
            nanos += UInt64((ms * 1_000_000.0).rounded())
        }
    }
}

private actor Phase3BlockingSyncApi: NuxieSyncApiProtocol {
    nonisolated let apiKey = "pk_test_phase3"
    nonisolated let baseURL = SyncEndpoints.staging
    private let onSyncStarted: @Sendable () async -> Void

    init(onSyncStarted: @escaping @Sendable () async -> Void) {
        self.onSyncStarted = onSyncStarted
    }

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        await onSyncStarted()
        return SyncResponse(
            taken: request.items.last?.n ?? 0,
            now: Date(),
            id: request.person.id,
            heard: Date(),
            revision: 1,
            published: SyncPublished(tag: "pub_1", experiences: [], countedEvents: []),
            facts: SyncFacts(revision: 1, access: [:])
        )
    }

    func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        SyncPurchaseResponse(now: Date(), facts: SyncFacts(revision: 1, access: [:]))
    }

    func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
        SyncSpendResponse(
            now: Date(),
            operation: request.operation,
            feature: request.feature,
            amount: request.amount,
            spent: true,
            balance: 0,
            unlimited: true,
            facts: SyncFacts(revision: 1, access: [:])
        )
    }

    func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
        SyncCallResponse(now: Date(), asked: "ok", statusCode: 200)
    }

    func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return SyncWaitResponse(changed: false)
    }

    func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
        SyncEventsBatchResponse(accepted: request.events.count, now: Date())
    }

    func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
        .modified(SyncPublished(tag: "pub_1", experiences: [], countedEvents: []), etag: "\"pub_1\"")
    }
}

private final class Phase3NoopExperienceRunner: PrimerExperienceRunner, @unchecked Sendable {
    var handlesSyncStateDirectly: Bool { true }
    func begin(_ services: PrimerExperienceServices) async {}
    @MainActor func personIs(_ person: UInt64) {}
    @MainActor func personIs(_ person: UInt64, distinctId: String) {}
    func profile(_ publications: [PrimerPublication], assetBase: URL, person: UInt64, admission: UInt64) async {}
    func withdraw(admission: UInt64, reason: PrimerWithdrawal) async {}
    @MainActor func presence(here: Bool) {}
    func offer(_ event: PrimerEvent) async {}
    func end() async {}
}

#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
private struct Phase3EmptyStore: NuxMachineStore {
    func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error> {
        Task { throw NuxMachineStoreFault.unknownExtern(call.externName) }
    }
}

private struct Phase3EmptyByteSource: NuxMachineByteSource {
    func bytes(for path: String) async throws -> Data {
        throw NuxMachineByteSourceFault.noFile(path)
    }
}

private final class Phase3PresentedSheetHostViewController: UIViewController {
    private weak var simulatedPresenter: UIViewController?

    init(presenter: UIViewController) {
        self.simulatedPresenter = presenter
        super.init(nibName: nil, bundle: nil)
        self.modalPresentationStyle = .pageSheet
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var presentingViewController: UIViewController? {
        simulatedPresenter
    }
}
#endif
