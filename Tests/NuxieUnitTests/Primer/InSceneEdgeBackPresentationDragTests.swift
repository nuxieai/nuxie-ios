import Foundation
import XCTest
#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Metal
@testable import NuxEngine
@testable import NuxMachine
import QuartzCore
import UIKit

/// Regression tests for `NuxMachineEdge.forwardPresentationDrags`:
/// engine-claimed interactive `swipe="back edge-left"` drags on in-scene
/// `"custom"` and `"fade"` routes stacked over a `"cover"` native page must
/// target the page's top active in-scene row (`Self.rows(of:in:).last`) rather
/// than the root native page (`index == 0`).
final class InSceneEdgeBackPresentationDragTests: XCTestCase {
    private static let viewport = CGSize(width: 390, height: 844)
    private static let tick: Float = 1.0 / 60.0
    private static let tickMs: Int64 = 16

    func testEdgeLeftBackSwipeCommitPopsTopInSceneCustomRouteOverCover() async throws {
        let harness = try await makeHarness()
        do {
            try await harness.tapButton(labeled: "Open feel")
            try await harness.settleFrames(30)

            let stackBeforeDrag = await harness.edge.stack
            XCTAssertEqual(stackBeforeDrag.map(\.route), ["welcome", "feel"])
            let feelShown = try XCTUnwrap(stackBeforeDrag.last?.shown)
            XCTAssertNotEqual(feelShown, harness.rootShown)

            // Real pointer edge-left swipe across the viewport past commit threshold.
            try await harness.edgeLeftDrag(
                startX: 8,
                midXs: [24, 90, 180, 260],
                endX: 290,
                cancel: false
            )
            try await harness.settleFrames(90)

            let stackAfterCommit = await harness.edge.stack
            XCTAssertEqual(
                stackAfterCommit.map(\.route),
                ["welcome"],
                "Interactive edge-left back swipe commit must pop in-scene custom route 'feel'"
            )
            let activeAfter = await harness.edge.activeEngineDragShownForTesting
            XCTAssertNil(activeAfter)
            let fault = await harness.edge.fault
            XCTAssertNil(fault)
            try await harness.edge.close()
        } catch {
            try? await harness.edge.close()
            throw error
        }
    }

    func testEdgeLeftBackSwipeCancelKeepsInSceneCustomRouteOverCover() async throws {
        let harness = try await makeHarness()
        do {
            try await harness.tapButton(labeled: "Open feel")
            try await harness.settleFrames(30)

            let stackBeforeDrag = await harness.edge.stack
            XCTAssertEqual(stackBeforeDrag.map(\.route), ["welcome", "feel"])

            // Short edge-left drag below commit threshold that settles back (cancel).
            try await harness.edgeLeftDrag(
                startX: 8,
                midXs: [24, 48, 56],
                endX: 56,
                cancel: false,
                stepMs: 64
            )
            try await harness.settleFrames(90)

            let stackAfterCancel = await harness.edge.stack
            XCTAssertEqual(
                stackAfterCancel.map(\.route),
                ["welcome", "feel"],
                "Cancelled/short edge-left drag must settle back and keep 'feel' presented"
            )
            let activeAfter = await harness.edge.activeEngineDragShownForTesting
            XCTAssertNil(activeAfter)
            let fault = await harness.edge.fault
            XCTAssertNil(fault)
            try await harness.edge.close()
        } catch {
            try? await harness.edge.close()
            throw error
        }
    }

    func testEdgeLeftBackSwipeTargetsTopRowInDeepInSceneStackSequentially() async throws {
        let harness = try await makeHarness()
        do {
            try await harness.tapButton(labeled: "Open feel")
            try await harness.settleFrames(30)
            try await harness.tapButton(labeled: "Open wish")
            try await harness.settleFrames(30)

            let stackDeep = await harness.edge.stack
            XCTAssertEqual(stackDeep.map(\.route), ["welcome", "feel", "wish"])

            // First edge-left swipe pops only the top in-scene row (`wish`), leaving `[welcome, feel]`.
            try await harness.edgeLeftDrag(
                startX: 8,
                midXs: [24, 110, 210, 280],
                endX: 300,
                cancel: false
            )
            try await harness.settleFrames(90)

            let stackAfterFirstPop = await harness.edge.stack
            XCTAssertEqual(
                stackAfterFirstPop.map(\.route),
                ["welcome", "feel"],
                "First edge-left back swipe must pop only the top in-scene row 'wish'"
            )

            // Second edge-left swipe pops `feel`, returning to `[welcome]`.
            try await harness.edgeLeftDrag(
                startX: 8,
                midXs: [24, 110, 210, 280],
                endX: 300,
                cancel: false
            )
            try await harness.settleFrames(90)

            let stackAfterSecondPop = await harness.edge.stack
            XCTAssertEqual(
                stackAfterSecondPop.map(\.route),
                ["welcome"],
                "Second edge-left back swipe must pop 'feel' back to root cover 'welcome'"
            )
            let fault = await harness.edge.fault
            XCTAssertNil(fault)
            try await harness.edge.close()
        } catch {
            try? await harness.edge.close()
            throw error
        }
    }

    func testEdgeLeftBackSwipeCommitPopsInSceneFadeRouteOverCover() async throws {
        let harness = try await makeHarness()
        do {
            try await harness.tapButton(labeled: "Open fade")
            try await harness.settleFrames(30)

            let stackBeforeDrag = await harness.edge.stack
            XCTAssertEqual(stackBeforeDrag.map(\.route), ["welcome", "fade_step"])

            try await harness.edgeLeftDrag(
                startX: 8,
                midXs: [24, 110, 210, 280],
                endX: 300,
                cancel: false
            )
            try await harness.settleFrames(90)

            let stackAfterCommit = await harness.edge.stack
            XCTAssertEqual(
                stackAfterCommit.map(\.route),
                ["welcome"],
                "Interactive edge-left back swipe commit must pop in-scene fade route 'fade_step'"
            )
            let fault = await harness.edge.fault
            XCTAssertNil(fault)
            try await harness.edge.close()
        } catch {
            try? await harness.edge.close()
            throw error
        }
    }

    func testActiveEngineDragTargetTrackingAndStaleLifecycleCleanup() async throws {
        let harness = try await makeHarness()
        do {
            // 1. On root cover with no in-scene rows, `.begin` is declined and
            //    leaves `activeEngineDragShown` nil; subsequent `.scrub`/`.release`
            //    are no-ops with zero faults.
            await harness.edge.forwardStepPresentationDrags(
                [
                    NuxieNativePresentationDrag(phase: .begin, progress: 0.9, velocity: 0, commit: false),
                    NuxieNativePresentationDrag(phase: .scrub, progress: 0.5, velocity: 0, commit: false),
                    NuxieNativePresentationDrag(phase: .release, progress: 0.5, velocity: -2, commit: true),
                ],
                on: harness.rootShown,
                now: harness.advanceNow()
            )
            let activeOnRoot = await harness.edge.activeEngineDragShownForTesting
            XCTAssertNil(activeOnRoot)
            let rootStack = await harness.edge.stack
            XCTAssertEqual(rootStack.map(\.route), ["welcome"])

            // 2. Push `feel`, begin synthetic drag on native root page `welcome`:
            //    `activeEngineDragShown` must record `feel` (NOT `welcome`).
            try await harness.tapButton(labeled: "Open feel")
            try await harness.settleFrames(30)
            let stackWithFeel = await harness.edge.stack
            let feelShown = try XCTUnwrap(stackWithFeel.last?.shown)
            XCTAssertEqual(stackWithFeel.map(\.route), ["welcome", "feel"])

            await harness.edge.forwardStepPresentationDrags(
                [NuxieNativePresentationDrag(phase: .begin, progress: 0.85, velocity: 0, commit: false)],
                on: harness.rootShown,
                now: harness.advanceNow()
            )
            let activeDuringDrag = await harness.edge.activeEngineDragShownForTesting
            XCTAssertEqual(
                activeDuringDrag,
                feelShown,
                "forwardPresentationDrags(.begin) must bind activeEngineDragShown to the top in-scene row"
            )

            // 3. Force-settling mid-drag must clear `activeEngineDragShown`, so a
            //    subsequent stale `.release(commit: true)` does not pop `feel`.
            await harness.edge.presentationForceSettleInteractive(now: harness.advanceNow())
            let activeAfterForceSettle = await harness.edge.activeEngineDragShownForTesting
            XCTAssertNil(activeAfterForceSettle)

            await harness.edge.forwardStepPresentationDrags(
                [
                    NuxieNativePresentationDrag(phase: .scrub, progress: .nan, velocity: 0, commit: false),
                    NuxieNativePresentationDrag(phase: .release, progress: 0.1, velocity: .infinity, commit: true),
                ],
                on: harness.rootShown,
                now: harness.advanceNow()
            )
            try await harness.settleFrames(30)
            let stackAfterForceSettle = await harness.edge.stack
            XCTAssertEqual(stackAfterForceSettle.map(\.route), ["welcome", "feel"])

            // 4. Backgrounding (`presence(here: false)`) mid-drag force-settles
            //    and clears `activeEngineDragShown`, so a subsequent stale
            //    `.release(commit: true)` does not pop `feel`.
            await harness.edge.forwardStepPresentationDrags(
                [NuxieNativePresentationDrag(phase: .begin, progress: 0.75, velocity: 0, commit: false)],
                on: harness.rootShown,
                now: harness.advanceNow()
            )
            let activeBeforeBackground = await harness.edge.activeEngineDragShownForTesting
            XCTAssertEqual(activeBeforeBackground, feelShown)

            await harness.edge.presence(here: false, now: harness.advanceNow())
            let activeAfterBackground = await harness.edge.activeEngineDragShownForTesting
            XCTAssertNil(activeAfterBackground)

            await harness.edge.forwardStepPresentationDrags(
                [NuxieNativePresentationDrag(phase: .release, progress: 0.1, velocity: -2, commit: true)],
                on: harness.rootShown,
                now: harness.advanceNow()
            )
            await harness.edge.presence(here: true, now: harness.advanceNow())
            try await harness.settleFrames(30)
            let stackAfterBackground = await harness.edge.stack
            XCTAssertEqual(stackAfterBackground.map(\.route), ["welcome", "feel"])

            // 5. Starting a drag and closing the edge clears `activeEngineDragShown` cleanly.
            await harness.edge.forwardStepPresentationDrags(
                [NuxieNativePresentationDrag(phase: .begin, progress: 0.8, velocity: 0, commit: false)],
                on: harness.rootShown,
                now: harness.advanceNow()
            )
            let activeBeforeClose = await harness.edge.activeEngineDragShownForTesting
            XCTAssertEqual(activeBeforeClose, feelShown)
            try await harness.edge.close()
            let activeAfterClose = await harness.edge.activeEngineDragShownForTesting
            XCTAssertNil(activeAfterClose)
            let fault = await harness.edge.fault
            XCTAssertNil(fault)
        } catch {
            try? await harness.edge.close()
            throw error
        }
    }

    // MARK: - Harness

    private final class Harness {
        let edge: NuxMachineEdge
        let player: NuxieNativeRuntime
        let rootShown: NuxMachineShown
        let device: any MTLDevice
        private var now: Int64

        init(edge: NuxMachineEdge, player: NuxieNativeRuntime, rootShown: NuxMachineShown, device: any MTLDevice, now: Int64) {
            self.edge = edge
            self.player = player
            self.rootShown = rootShown
            self.device = device
            self.now = now
        }

        func advanceNow(by ms: Int64 = InSceneEdgeBackPresentationDragTests.tickMs) -> Int64 {
            now += ms
            return now
        }

        func settleFrames(_ count: Int) async throws {
            for _ in 0..<count {
                _ = await edge.frame(
                    elapsedSeconds: InSceneEdgeBackPresentationDragTests.tick,
                    now: advanceNow()
                )
            }
        }

        func tapButton(labeled label: String) async throws {
            let drawableOpt: NuxieNativeDrawable? = await MainActor.run {
                let layer = CAMetalLayer()
                layer.device = device
                layer.pixelFormat = .bgra8Unorm
                layer.framebufferOnly = false
                layer.drawableSize = InSceneEdgeBackPresentationDragTests.viewport
                layer.maximumDrawableCount = 2
                layer.allowsNextDrawableTimeout = true
                return layer.nextDrawable().map(NuxieNativeDrawable.init)
            }
            let drawable = try XCTUnwrap(drawableOpt)
            let gate = DragTestRenderGate()
            let rendered = try await player.renderFrame(
                layoutScaleFactor: 1.0,
                drawable: .available(drawable),
                clearColor: 0xFF101518,
                capturesSemantics: true,
                completion: { Task { await gate.open() } }
            )
            await gate.wait()
            let semantics = try XCTUnwrap(rendered.semantics)
            let node = try XCTUnwrap(
                semantics.tree.nodes.first(where: { $0.label.contains(label) }),
                "Could not find semantic node containing '\(label)'; nodes=\(semantics.tree.nodes.map(\.label))"
            )
            _ = await edge.frame(
                semanticTaps: [NuxMachineSemanticTap(captureID: semantics.id, nodeID: node.id)],
                on: rootShown,
                elapsedSeconds: InSceneEdgeBackPresentationDragTests.tick,
                now: advanceNow()
            )
        }

        func edgeLeftDrag(
            startX: Float,
            midXs: [Float],
            endX: Float,
            cancel: Bool,
            y: Float = 420,
            stepMs: Int64 = InSceneEdgeBackPresentationDragTests.tickMs
        ) async throws {
            let dt = Float(stepMs) / 1000.0
            let downTime = Float(advanceNow(by: stepMs)) / 1000.0
            _ = await edge.frame(
                pointers: [
                    NuxieNativePointerEvent(kind: .down, x: startX, y: y, pointerID: 1, timestamp: downTime),
                ],
                on: rootShown,
                elapsedSeconds: dt,
                now: now
            )
            for x in midXs {
                let moveTime = Float(advanceNow(by: stepMs)) / 1000.0
                _ = await edge.frame(
                    pointers: [
                        NuxieNativePointerEvent(kind: .move, x: x, y: y, pointerID: 1, timestamp: moveTime),
                    ],
                    on: rootShown,
                    elapsedSeconds: dt,
                    now: now
                )
            }
            let endTime = Float(advanceNow(by: stepMs)) / 1000.0
            let endKind: NuxieNativePointerKind = cancel ? .exit : .up
            _ = await edge.frame(
                pointers: [
                    NuxieNativePointerEvent(kind: endKind, x: endX, y: y, pointerID: 1, timestamp: endTime),
                ],
                on: rootShown,
                elapsedSeconds: dt,
                now: now
            )
        }
    }

    private func makeHarness() async throws -> Harness {
        let planData = try loadFixturePlan()
        let session = try NuxMachineSession(standalonePlan: planData)
        let edge = NuxMachineEdge(
            session: session,
            store: DragTestEmptyStore(),
            bytes: DragTestEmptyByteSource(),
            engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
            onReport: { _ in }
        )
        var now: Int64 = 1_000
        await edge.start(event: "opened", now: now)
        await edge.assetsAnswered()
        let rawRootShown = await edge.shown
        let rootShown = try XCTUnwrap(rawRootShown)
        let place = NuxMachineScreenPlace(
            top: 0,
            right: 0,
            bottom: 0,
            left: 0,
            width: Double(Self.viewport.width),
            height: Double(Self.viewport.height)
        )
        now += Self.tickMs
        await edge.place(place, for: rootShown, now: now)
        let rawPlayer = await edge.screen(for: rootShown)
        let player = try XCTUnwrap(rawPlayer)
        try await player.setLayoutSize(width: Float(Self.viewport.width), height: Float(Self.viewport.height))
        _ = try await player.resize(
            pixelWidth: UInt32(Self.viewport.width),
            pixelHeight: UInt32(Self.viewport.height)
        )
        now += Self.tickMs
        _ = await edge.frame(elapsedSeconds: 0, now: now)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        return Harness(edge: edge, player: player, rootShown: rootShown, device: device, now: now)
    }

    private func loadFixturePlan() throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Primer
            .deletingLastPathComponent() // NuxieUnitTests
            .appendingPathComponent("Fixtures/inscene-edge-back/plan.bin")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Fixture not found at \(url.path)")
        }
        return try Data(contentsOf: url)
    }
}

private actor DragTestRenderGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private struct DragTestEmptyStore: NuxMachineStore {
    func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error> {
        Task { throw NuxMachineStoreFault.unknownExtern(call.externName) }
    }
}

private struct DragTestEmptyByteSource: NuxMachineByteSource {
    func bytes(for path: String) async throws -> Data {
        throw NuxMachineByteSourceFault.noFile(path)
    }
}
#endif
