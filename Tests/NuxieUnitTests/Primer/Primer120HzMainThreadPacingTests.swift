#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation
import UIKit
import XCTest
@testable import NuxEngine
@testable import NuxMachine

@MainActor
final class Primer120HzMainThreadPacingTests: XCTestCase {
    private struct EmptyStore: NuxMachineStore {
        func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error> {
            Task { throw NuxMachineStoreFault.unknownExtern(call.externName) }
        }
    }

    private struct EmptyByteSource: NuxMachineByteSource {
        func bytes(for path: String) async throws -> Data {
            throw NuxMachineByteSourceFault.noFile(path)
        }
    }

    private final class LockedState<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ initial: Value) { self.value = initial }

        func get() -> Value { lock.withLock { value } }

        @discardableResult
        func mutate<Result>(_ body: (inout Value) -> Result) -> Result {
            lock.withLock { body(&value) }
        }
    }

    private static func loadViewsSlice1Plan() throws -> Data {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Primer
            .deletingLastPathComponent() // NuxieUnitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let candidate = repoRoot.appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/views-slice-1/plan.bin")
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw XCTSkip("views-slice-1/plan.bin fixture not found at \(candidate.path)")
        }
        return try Data(contentsOf: candidate)
    }

    private func openEdgeAndRuntime() async throws -> (
        edge: NuxMachineEdge,
        loop: NuxMachineScreenLoop,
        shown: NuxMachineShown,
        runtime: NuxieNativeRuntime
    ) {
        let plan = try Self.loadViewsSlice1Plan()
        let session = try NuxMachineSession(plan: plan)
        let edge = NuxMachineEdge(
            session: session,
            store: EmptyStore(),
            bytes: EmptyByteSource(),
            engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
            onReport: { _ in }
        )
        let loop = NuxMachineScreenLoop(edge: edge)
        await edge.start(event: "opened", now: 1_000)
        await edge.assetsAnswered()
        let stepResult = await edge.frameWithDrawings(elapsedSeconds: 0, now: 1_000)
        let shown = try XCTUnwrap(stepResult.drawings.keys.first)
        let runtime = try XCTUnwrap(stepResult.drawings[shown]?.player)
        return (edge, loop, shown, runtime)
    }

    private func waitUntil(
        _ description: String,
        timeoutSeconds: TimeInterval = 5,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for: \(description)")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - 1. Off-Main `nextDrawable()` Acquisition & Safety Guards

    func testNextDrawableRunsOffMainThreadAndHandlesNilBackgroundStopAndResizeSafely() async throws {
        let (edge, loop, shown, runtime) = try await openEdgeAndRuntime()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let screenVC = NuxMachineScreenViewController(
            presenting: NuxMachinePresented(shown: shown, route: "home", presentation: .cover),
            loop: loop
        )
        screenVC.isAssistiveTechnologyRunning = { false }
        window.rootViewController = screenVC
        window.isHidden = false
        screenVC.view.setNeedsLayout()
        window.layoutIfNeeded()

        defer {
            loop.stop()
            window.isHidden = true
            window.rootViewController = nil
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            Task { try? await edge.close() }
        }

        // 1a. Acquire runs off Main Thread and does NOT block @MainActor while waiting.
        let enteredDrawable = DispatchSemaphore(value: 0)
        let releaseDrawable = DispatchSemaphore(value: 0)
        let calledOnMainThread = LockedState<Bool?>(nil)
        screenVC.acquireDrawableForTesting = { acquireReal in
            calledOnMainThread.mutate { $0 = Thread.isMainThread }
            enteredDrawable.signal()
            _ = releaseDrawable.wait(timeout: .now() + 5)
            return acquireReal()
        }

        let drawTask = Task { @MainActor in
            try await screenVC.applySizeAndDrawForTesting(runtime)
        }
        try await waitUntil("off-main drawable worker enters nextDrawable") {
            enteredDrawable.wait(timeout: .now()) == .success
        }
        // Prove @MainActor remains responsive while nextDrawable() is blocked off-main.
        var mainActorWorkRan = false
        await Task { @MainActor in mainActorWorkRan = true }.value
        XCTAssertTrue(mainActorWorkRan, "@MainActor must remain unblocked while nextDrawable() waits off-main")
        releaseDrawable.signal()

        let drew1 = try await drawTask.value
        XCTAssertTrue(drew1)
        XCTAssertEqual(calledOnMainThread.get(), false, "CAMetalLayer.nextDrawable() must never execute on Main Thread")
        XCTAssertEqual(screenVC.framesDrawn, 1)
        try await waitUntil("frame 1 permit releases") { screenVC.inFlightFrameCountForTesting == 0 }

        // 1b. `nil` drawable releases the in-flight permit and returns `.again` (false).
        screenVC.acquireDrawableForTesting = { _ in nil }
        let drewNil = try await screenVC.applySizeAndDrawForTesting(runtime)
        XCTAssertFalse(drewNil)
        XCTAssertEqual(screenVC.framesDrawn, 1)
        XCTAssertEqual(screenVC.inFlightFrameCountForTesting, 0, "nil drawable must not leak in-flight permit")

        // 1c. Entering background mid-acquisition drops the drawable without presenting or leaking permits.
        let bgEntered = DispatchSemaphore(value: 0)
        let bgRelease = DispatchSemaphore(value: 0)
        let bgHookCalls = LockedState(0)
        screenVC.acquireDrawableForTesting = { acquireReal in
            bgHookCalls.mutate { $0 += 1 }
            bgEntered.signal()
            _ = bgRelease.wait(timeout: .now() + 5)
            return acquireReal()
        }
        let bgDrawTask = Task { @MainActor in
            try await screenVC.applySizeAndDrawForTesting(runtime)
        }
        try await waitUntil("background test enters off-main drawable hook") {
            bgEntered.wait(timeout: .now()) == .success
        }
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        bgRelease.signal()
        let drewDuringBg = try await bgDrawTask.value
        XCTAssertFalse(drewDuringBg, "draw cancelled by backgrounding must return .again without presenting")
        XCTAssertEqual(screenVC.framesDrawn, 1)
        XCTAssertEqual(screenVC.inFlightFrameCountForTesting, 0)

        // While backgrounded, draw skips before ever invoking nextDrawable().
        let callsBeforeWhileBg = bgHookCalls.get()
        let drewWhileBg = try await screenVC.applySizeAndDrawForTesting(runtime)
        XCTAssertFalse(drewWhileBg)
        XCTAssertEqual(bgHookCalls.get(), callsBeforeWhileBg, "nextDrawable() must not be called while backgrounded")

        // Returning to foreground restores drawing.
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        screenVC.acquireDrawableForTesting = { acquireReal in
            XCTAssertFalse(Thread.isMainThread)
            return acquireReal()
        }
        let drewAfterFg = try await screenVC.applySizeAndDrawForTesting(runtime)
        XCTAssertTrue(drewAfterFg)
        XCTAssertEqual(screenVC.framesDrawn, 2)

        // 1d. Hidden window must never call nextDrawable(), and unhiding requests a frame.
        let hiddenCalls = LockedState(0)
        screenVC.acquireDrawableForTesting = { acquireReal in
            hiddenCalls.mutate { $0 += 1 }
            return acquireReal()
        }
        window.isHidden = true
        let drewHidden = try await screenVC.applySizeAndDrawForTesting(runtime)
        XCTAssertFalse(drewHidden)
        XCTAssertEqual(hiddenCalls.get(), 0, "nextDrawable() must not be called when window is hidden")
        loop.clearFrameRequestedForTesting()
        window.isHidden = false
        XCTAssertTrue(
            loop.hasFrameRequestedForTesting,
            "Showing a previously hidden window must request a frame so rendering resumes"
        )

        // 1e. Resize mid-acquisition cancels the stale-size frame, then draws cleanly at the new size.
        let resizeEntered = DispatchSemaphore(value: 0)
        let resizeRelease = DispatchSemaphore(value: 0)
        let framesBeforeMidResize = screenVC.framesDrawn
        screenVC.acquireDrawableForTesting = { acquireReal in
            resizeEntered.signal()
            _ = resizeRelease.wait(timeout: .now() + 5)
            return acquireReal()
        }
        let midResizeTask = Task { @MainActor in
            try await screenVC.applySizeAndDrawForTesting(runtime)
        }
        try await waitUntil("mid-resize test enters off-main drawable hook") {
            resizeEntered.wait(timeout: .now()) == .success
        }
        window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
        screenVC.view.setNeedsLayout()
        window.layoutIfNeeded()
        resizeRelease.signal()
        let drewStaleSize = try await midResizeTask.value
        XCTAssertFalse(drewStaleSize, "Geometry change during nextDrawable() must discard the stale-size drawable")
        XCTAssertEqual(screenVC.framesDrawn, framesBeforeMidResize)
        XCTAssertEqual(screenVC.inFlightFrameCountForTesting, 0)

        screenVC.acquireDrawableForTesting = { acquireReal in
            XCTAssertFalse(Thread.isMainThread)
            return acquireReal()
        }
        let drewResized = try await screenVC.applySizeAndDrawForTesting(runtime)
        XCTAssertTrue(drewResized)
        let expectedWidth = ceil(430.0 * screenVC.surfaceFacts.contentsScale)
        let expectedHeight = ceil(932.0 * screenVC.surfaceFacts.contentsScale)
        XCTAssertEqual(screenVC.surfaceFacts.drawableSize, CGSize(width: expectedWidth, height: expectedHeight))
        XCTAssertEqual(screenVC.surfaceFacts.drawn, CGSize(width: expectedWidth, height: expectedHeight))
        try await waitUntil("resized frame permit releases") { screenVC.inFlightFrameCountForTesting == 0 }

        // 1f. Stopping the loop mid-acquisition cancels cleanly without rendering or leaking permits.
        let stopEntered = DispatchSemaphore(value: 0)
        let stopRelease = DispatchSemaphore(value: 0)
        let framesBeforeStop = screenVC.framesDrawn
        screenVC.acquireDrawableForTesting = { acquireReal in
            stopEntered.signal()
            _ = stopRelease.wait(timeout: .now() + 5)
            return acquireReal()
        }
        let stopDrawTask = Task { @MainActor in
            try await screenVC.applySizeAndDrawForTesting(runtime)
        }
        try await waitUntil("stop test enters off-main drawable hook") {
            stopEntered.wait(timeout: .now()) == .success
        }
        loop.stop()
        stopRelease.signal()
        let drewAfterStop = try await stopDrawTask.value
        XCTAssertFalse(drewAfterStop, "draw interrupted by loop.stop() must not present")
        XCTAssertEqual(screenVC.framesDrawn, framesBeforeStop)
        XCTAssertEqual(screenVC.inFlightFrameCountForTesting, 0)
    }

    // MARK: - 2. Cached `colorScheme` & Zero Per-Tick Environment Churn

    func testSheetPresenterCachesColorSchemeAndSkipsPerTickEnvironmentReevaluation() async throws {
        let plan = try Self.loadViewsSlice1Plan()
        let container = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = container
        window.isHidden = false
        window.layoutIfNeeded()

        let presenter = NuxMachineSheetPresenter(
            inlineContainer: container,
            presentationMode: .inlineOnly,
            onStatus: { _ in }
        )
        presenter.reducesMotion = false
        XCTAssertEqual(presenter.cachedColorSchemeForTesting, .light)

        defer {
            presenter.end()
            window.isHidden = true
            window.rootViewController = nil
        }

        await presenter.start(event: "opened") { onReport in
            let session = try NuxMachineSession(plan: plan)
            let addresses = try NuxMachineSession(plan: plan)
            let edge = NuxMachineEdge(
                session: session,
                store: EmptyStore(),
                bytes: EmptyByteSource(),
                engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
                onReport: onReport
            )
            return (edge: edge, addresses: addresses)
        }
        let loop = try XCTUnwrap(presenter.screenLoop)
        XCTAssertEqual(presenter.cachedColorSchemeForTesting, .light)
        XCTAssertEqual(presenter.environment?.dark, false)

        // Drive one warm-up tick so initial segment layout/attachment settles.
        window.layoutIfNeeded()
        loop.tick(at: 1.0)
        await loop.lane.inLane {}

        // Drive 20 consecutive 120 Hz ticks with no trait changes:
        // environment (traitCollection / UIFont / CTFontCopyTraits) must NOT re-evaluate per tick.
        let evalsBeforeSteady = presenter.environmentEvaluationCountForTesting
        for idx in 1...20 {
            loop.tick(at: 1.0 + Double(idx) / 120.0)
            await loop.lane.inLane {}
        }
        XCTAssertEqual(
            presenter.environmentEvaluationCountForTesting,
            evalsBeforeSteady,
            "Steady-state 120 Hz ticks must not re-query UIViewController.traitCollection / CTFontCopyTraits"
        )

        // Flip dark mode via window trait override: cached scheme updates and tells the edge.
        window.overrideUserInterfaceStyle = .dark
        window.layoutIfNeeded()
        if #unavailable(iOS 17.0) {
            presenter.environmentChanged()
        }
        try await waitUntil("cached color scheme updates to dark on trait change") {
            presenter.cachedColorSchemeForTesting == .dark
        }
        loop.tick(at: 2.0)
        await loop.lane.inLane {}
        XCTAssertEqual(presenter.environment?.dark, true)

        // Subsequent 15 steady-state 120 Hz ticks in dark mode must again perform 0 re-evaluations.
        let evalsAfterDark = presenter.environmentEvaluationCountForTesting
        XCTAssertGreaterThan(evalsAfterDark, evalsBeforeSteady)
        for idx in 1...15 {
            loop.tick(at: 2.0 + Double(idx) / 120.0)
            await loop.lane.inLane {}
        }
        XCTAssertEqual(
            presenter.environmentEvaluationCountForTesting,
            evalsAfterDark,
            "Steady-state dark-mode 120 Hz ticks must not re-evaluate environment"
        )

        // Explicit colorSchemeMode override updates cached scheme synchronously and reaches edge.
        presenter.colorSchemeMode = .light
        XCTAssertEqual(presenter.cachedColorSchemeForTesting, .light)
        loop.tick(at: 3.0)
        await loop.lane.inLane {}
        XCTAssertEqual(presenter.environment?.dark, false)

        presenter.colorSchemeMode = .system
        XCTAssertEqual(presenter.cachedColorSchemeForTesting, .dark)
        loop.tick(at: 3.1)
        await loop.lane.inLane {}
        XCTAssertEqual(presenter.environment?.dark, true)

        // Locale change invalidates the environment cache without widening noticesObserved.
        XCTAssertEqual(presenter.noticesObserved, 2)
        let evalsBeforeLocale = presenter.environmentEvaluationCountForTesting
        NotificationCenter.default.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        loop.tick(at: 3.2)
        await loop.lane.inLane {}
        XCTAssertEqual(
            presenter.environmentEvaluationCountForTesting,
            evalsBeforeLocale + 1,
            "currentLocaleDidChangeNotification must trigger exactly one environment re-evaluation"
        )
        loop.tick(at: 3.3)
        await loop.lane.inLane {}
        XCTAssertEqual(
            presenter.environmentEvaluationCountForTesting,
            evalsBeforeLocale + 1,
            "Ticks after locale refresh must return to zero environment evaluations"
        )
    }

    // MARK: - 3. 120 Hz Tick Coalescing Without Dropped Frames or Concurrent Renders

    func testScreenLoopCoalescesFast120HzTicksWithoutDroppedFramesOrConcurrentRenders() async throws {
        let (edge, loop, shown, _) = try await openEdgeAndRuntime()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let screenVC = NuxMachineScreenViewController(
            presenting: NuxMachinePresented(shown: shown, route: "home", presentation: .cover),
            loop: loop
        )
        screenVC.isAssistiveTechnologyRunning = { false }
        window.rootViewController = screenVC
        window.isHidden = false
        screenVC.view.setNeedsLayout()
        window.layoutIfNeeded()
        loop.screens = [screenVC]

        defer {
            loop.stop()
            window.isHidden = true
            window.rootViewController = nil
            Task { try? await edge.close() }
        }

        // Warm frame 1 cleanly.
        loop.tick(at: 10.0)
        await loop.lane.inLane {}
        XCTAssertEqual(screenVC.framesDrawn, 1)

        // Instrument off-main acquisition to verify zero concurrent renders and pause Frame 2.
        let concurrency = LockedState<(active: Int, maxActive: Int, calls: Int)>((0, 0, 0))
        let frame2Entered = DispatchSemaphore(value: 0)
        let frame2Release = DispatchSemaphore(value: 0)
        let shouldPauseCallIndex = LockedState<Int?>(1) // 1-indexed call = Frame 2

        screenVC.acquireDrawableForTesting = { acquireReal in
            let callIndex = concurrency.mutate { state -> Int in
                state.active += 1
                state.maxActive = max(state.maxActive, state.active)
                state.calls += 1
                return state.calls
            }
            defer {
                concurrency.mutate { $0.active -= 1 }
            }
            if shouldPauseCallIndex.get() == callIndex {
                frame2Entered.signal()
                _ = frame2Release.wait(timeout: .now() + 5)
            }
            return acquireReal()
        }

        // Start Frame 2 and pause it in flight to simulate a slight overrun past 8.33 ms.
        loop.tick(at: 10.0 + 1.0 / 120.0)
        try await waitUntil("Frame 2 enters off-main drawable acquisition") {
            frame2Entered.wait(timeout: .now()) == .success
        }
        XCTAssertTrue(loop.isFrameInFlightForTesting)

        // While Frame 2 is in flight, request an active follow-up frame and deliver
        // 3 rapid 120 Hz CADisplayLink ticks: they must coalesce to exactly 1 pending tick.
        loop.requestFrame()
        loop.tick(at: 10.0 + 2.0 / 120.0)
        loop.tick(at: 10.0 + 3.0 / 120.0)
        loop.tick(at: 10.0 + 4.0 / 120.0)
        XCTAssertTrue(loop.hasPendingTickForTesting)
        XCTAssertEqual(screenVC.framesDrawn, 1, "Coalesced ticks must not race ahead of in-flight frame")

        // Release Frame 2: Frame 2 completes and immediately dispatches the single coalesced Frame 3.
        frame2Release.signal()
        try await waitUntil("Frame 2 and single coalesced Frame 3 both draw") {
            screenVC.framesDrawn >= 3 && !loop.isFrameInFlightForTesting
        }
        await loop.lane.inLane {}

        XCTAssertEqual(
            screenVC.framesDrawn,
            3,
            "3 ticks arriving during an in-flight frame must coalesce into exactly 1 follow-up frame"
        )
        XCTAssertEqual(concurrency.get().maxActive, 1, "Renderer must never overlap concurrent frames")
        XCTAssertFalse(loop.hasPendingTickForTesting)

        // Idle-rest check: if a stale tick arrives during an in-flight frame that settles idle
        // (no keepGoing, no frameRequested, no inputWaits), it must be dropped instead of spinning.
        let frame4Entered = DispatchSemaphore(value: 0)
        let frame4Release = DispatchSemaphore(value: 0)
        let nextCallIndex = concurrency.get().calls + 1
        shouldPauseCallIndex.mutate { $0 = nextCallIndex }
        screenVC.acquireDrawableForTesting = { acquireReal in
            let callIndex = concurrency.mutate { state -> Int in
                state.active += 1
                state.maxActive = max(state.maxActive, state.active)
                state.calls += 1
                return state.calls
            }
            defer { concurrency.mutate { $0.active -= 1 } }
            if shouldPauseCallIndex.get() == callIndex {
                frame4Entered.signal()
                _ = frame4Release.wait(timeout: .now() + 5)
            }
            return acquireReal()
        }

        loop.clearFrameRequestedForTesting()
        loop.tick(at: 10.0 + 5.0 / 120.0)
        try await waitUntil("Frame 4 enters off-main drawable acquisition") {
            frame4Entered.wait(timeout: .now()) == .success
        }
        // Deliver a tick while Frame 4 is in flight, WITHOUT requesting another frame.
        loop.tick(at: 10.0 + 6.0 / 120.0)
        XCTAssertTrue(loop.hasPendingTickForTesting)
        frame4Release.signal()
        try await waitUntil("Frame 4 settles idle") {
            screenVC.framesDrawn == 4 && !loop.isFrameInFlightForTesting
        }
        await loop.lane.inLane {}
        XCTAssertEqual(screenVC.framesDrawn, 4, "Idle frame must discard stale pending tick and rest")
        XCTAssertEqual(concurrency.get().maxActive, 1)
        try await waitUntil("all in-flight permits release") { screenVC.inFlightFrameCountForTesting == 0 }
    }
}
#endif
