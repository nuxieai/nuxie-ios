#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit
import XCTest
import NuxMachine
import NuxMachineTestSupport
import NuxEngine

/// The times a machine Screen's pointers carry, and who is told they are
/// real.
///
/// A pointer's time is seconds since its gesture began
/// ([`NuxMachineSurfaceView`]). The oracle is the touch times given to the
/// surface: each pointer it sends must carry its touch's time less the time
/// of the gesture's first touch, to a tenth of a millisecond. The times are
/// given at 600000 seconds since boot, about a week of uptime, where the
/// raw time in a `Float` cannot tell 4 milliseconds apart.
///
/// A player is told its pointers' times are real only by a Screen whose
/// surface sent them ([`NuxieNativeRuntime.trustsPointerTimes`]); an edge
/// driven with pointers of its own leaves its player as it opened.
final class PointerTimeTests: XCTestCase {
    /// About a week after boot, in seconds.
    private static let boot: TimeInterval = 600_000
    private static let tolerance: Float = 0.0001

    // MARK: The gesture's time

    /// Two moves seen 4 milliseconds apart, as a frame can hold, keep their
    /// spacing: the down is 0, the moves about 0.004 and 0.008. The raw
    /// times in a `Float` are one value.
    @MainActor
    func testMovesAFewMillisecondsApartKeepTheirSpacingAtAnyUptime() {
        XCTAssertEqual(Float(Self.boot), Float(Self.boot + 0.004),
                       "seconds since boot in a Float round 4 milliseconds away")
        let (surface, sent) = Self.surface()
        let finger = NSObject()
        surface.deliver([Self.touch(finger, y: 400, at: Self.boot)], as: .down)
        surface.deliver([Self.touch(finger, y: 396, at: Self.boot + 0.004)], as: .move)
        surface.deliver([Self.touch(finger, y: 392, at: Self.boot + 0.008)], as: .move)
        Self.expect(sent.take(), [(.down, 1, 0), (.move, 1, 0.004), (.move, 1, 0.008)])
        withExtendedLifetime(finger) {}
    }

    /// A second finger is on the first finger's clock, and stays on it
    /// after the first lifts: the zero is kept until no touch is down. The
    /// next touch after both have lifted starts again at 0.
    @MainActor
    func testTwoFingersShareTheFirstFingersZeroUntilBothHaveLifted() {
        let (surface, sent) = Self.surface()
        let first = NSObject()
        let second = NSObject()
        surface.deliver([Self.touch(first, y: 400, at: Self.boot)], as: .down)
        surface.deliver([Self.touch(second, y: 500, at: Self.boot + 0.1)], as: .down)
        surface.deliver([Self.touch(first, y: 410, at: Self.boot + 0.2)], as: .up)
        surface.deliver([Self.touch(second, y: 520, at: Self.boot + 0.3)], as: .move)
        surface.deliver([Self.touch(second, y: 540, at: Self.boot + 0.4)], as: .up)
        Self.expect(sent.take(), [(.down, 1, 0), (.down, 2, 0.1), (.up, 1, 0.2), (.move, 2, 0.3), (.up, 2, 0.4)])

        let next = NSObject()
        surface.deliver([Self.touch(next, y: 400, at: Self.boot + 5)], as: .down)
        surface.deliver([Self.touch(next, y: 380, at: Self.boot + 5.25)], as: .move)
        Self.expect(sent.take(), [(.down, 1, 0), (.move, 1, 0.25)])
        withExtendedLifetime([first, second, next]) {}
    }

    /// A cancelled touch counts as lifted, and leaving the window lets go of
    /// every touch: either way the next touch starts at 0.
    @MainActor
    func testACancelOrLeavingTheWindowEndsTheGesture() {
        let (surface, sent) = Self.surface()
        let window = UIWindow(frame: surface.frame)
        window.addSubview(surface)
        let cancelled = NSObject()
        surface.deliver([Self.touch(cancelled, y: 400, at: Self.boot)], as: .down)
        surface.deliver([Self.touch(cancelled, y: 400, at: Self.boot + 0.5)], as: .exit)
        Self.expect(sent.take(), [(.down, 1, 0), (.exit, 1, 0.5)])
        let after = NSObject()
        surface.deliver([Self.touch(after, y: 400, at: Self.boot + 2)], as: .down)
        Self.expect(sent.take(), [(.down, 1, 0)])

        surface.removeFromSuperview()
        window.addSubview(surface)
        let again = NSObject()
        surface.deliver([Self.touch(again, y: 400, at: Self.boot + 3)], as: .down)
        Self.expect(sent.take(), [(.down, 1, 0)])
        withExtendedLifetime([cancelled, after, again, window]) {}
    }

    /// A touch whose pointers are taken by two frames far apart keeps its
    /// zero: the second frame's pointers are timed from the same first
    /// down, not from the first frame or from that frame's own first touch.
    @MainActor
    func testATouchTakenAcrossAGapOfFramesKeepsItsZero() throws {
        let loop = try Self.quietLoop()
        let controller = NuxMachineScreenViewController(presenting: Self.cover, loop: loop)
        let surface = try XCTUnwrap(Self.surface(in: controller.view), "the Screen's surface")
        let finger = NSObject()
        surface.deliver([Self.touch(finger, y: 400, at: Self.boot)], as: .down)
        surface.deliver([Self.touch(finger, y: 398, at: Self.boot + 0.004)], as: .move)
        Self.expect(controller.takePointers(), [(.down, 1, 0), (.move, 1, 0.004)])

        surface.deliver([Self.touch(finger, y: 300, at: Self.boot + 1.5)], as: .move)
        surface.deliver([Self.touch(finger, y: 296, at: Self.boot + 1.504)], as: .up)
        Self.expect(controller.takePointers(), [(.move, 1, 1.5), (.up, 1, 1.504)])
        XCTAssertTrue(controller.takePointers().isEmpty)
        withExtendedLifetime((finger, loop)) {}
    }

    // MARK: Who is told

    /// The loop tells a Screen's player that its pointers' times are real
    /// before the frame that carries the first of them, and not before: a
    /// frame with no pointer tells it nothing. The same page driven on its
    /// edge alone, pointers and all, leaves its player timing drags by its
    /// steps.
    @MainActor
    func testOnlyAScreensPointersMakeItsPlayerTrustTheirTimes() async throws {
        let alone = try Counter(plan: SheetPanTests.viewsScroll())
        do {
            await alone.edge.start(event: "onboarding_completed", now: alone.now)
            try await alone.layOut()
            let touched = await alone.edge.shown
            let press = [NuxieNativePointerKind.down, .up].map {
                NuxieNativePointerEvent(kind: $0, x: 195, y: 600, pointerID: 1, timestamp: 1)
            }
            await alone.edge.frame(pointers: press, on: touched, elapsedSeconds: CounterDriverEdgeTests.tick,
                                   now: alone.advance())
            let fault = await alone.edge.fault
            XCTAssertNil(fault)
            let screen = await alone.edge.screen()
            let player = try XCTUnwrap(screen, "nothing is presented")
            let trusts = await player.trustsPointerTimes
            XCTAssertFalse(trusts, "an edge driven alone leaves its player as it opened")
            try await alone.close()
        } catch {
            try? await alone.close()
            throw error
        }

        let run = try Counter(plan: SheetPanTests.viewsScroll())
        await run.edge.start(event: "onboarding_completed", now: run.now)
        let stack = await run.edge.stack
        let presented = try XCTUnwrap(stack.last, "the start presents a Screen")
        let loop = NuxMachineScreenLoop(edge: run.edge)
        let controller = NuxMachineScreenViewController(presenting: presented, loop: loop)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: CounterDriverEdgeTests.width,
                                            height: CounterDriverEdgeTests.height))
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        loop.screens = [controller]
        do {
            let screen = await run.edge.screen(for: presented.shown)
            let player = try XCTUnwrap(screen, "the presentation has a player")
            loop.tick(at: 1)
            await loop.lane.inLane {}
            var trusts = await player.trustsPointerTimes
            XCTAssertFalse(trusts, "a frame with no pointer tells the player nothing")

            let surface = try XCTUnwrap(Self.surface(in: controller.view), "the Screen's surface")
            let finger = NSObject()
            surface.deliver([Self.touch(finger, y: 600, at: Self.boot)], as: .down)
            XCTAssertTrue(controller.hasInput, "the down waits for the next frame")
            loop.tick(at: 2)
            await loop.lane.inLane {}
            trusts = await player.trustsPointerTimes
            XCTAssertTrue(trusts, "the frame that carried the Screen's first pointer told its player")
            surface.deliver([Self.touch(finger, y: 600, at: Self.boot + 0.1)], as: .up)
            loop.tick(at: 3)
            await loop.lane.inLane {}
            // A fault in a frame, the ask's included, stops the loop.
            XCTAssertFalse(loop.stopped, "a frame faulted")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            withExtendedLifetime(finger) {}
            loop.stop()
            try await run.close()
        } catch {
            loop.stop()
            try? await run.close()
            throw error
        }
        withExtendedLifetime(window) {}
    }

    // MARK: Helpers

    /// What a surface sent, in order, until taken. A take is a frame
    /// heard: the ids of the pointers it carried that lifted are free
    /// again, as a Screen frees them once its frame is heard.
    @MainActor
    private final class Sent {
        private var events: [NuxieNativePointerEvent] = []
        weak var surface: NuxMachineSurfaceView?

        func heard(_ more: [NuxieNativePointerEvent]) { events += more }

        func take() -> [NuxieNativePointerEvent] {
            defer { events = [] }
            surface?.released(events)
            return events
        }
    }

    /// A surface at a phone's size, out of any window, and what it sends.
    @MainActor
    private static func surface() -> (NuxMachineSurfaceView, Sent) {
        let surface = NuxMachineSurfaceView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let sent = Sent()
        sent.surface = surface
        surface.onPointers = { [sent] in sent.heard($0) }
        return (surface, sent)
    }

    /// `touch` seen at `time` seconds since boot, at the surface's middle
    /// across and `y` down.
    private static func touch(_ touch: AnyObject, y: CGFloat, at time: TimeInterval) -> NuxMachineTouch {
        NuxMachineTouch(ObjectIdentifier(touch), at: CGPoint(x: 195, y: y), time: time)
    }

    /// `events` are, in order, of these kinds, pointers and times, each
    /// time within a tenth of a millisecond.
    private static func expect(_ events: [NuxieNativePointerEvent],
                               _ wanted: [(kind: NuxieNativePointerKind, pointer: Int32, time: Float)],
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(events.map(\.kind), wanted.map(\.kind), "kinds", file: file, line: line)
        XCTAssertEqual(events.map(\.pointerID), wanted.map(\.pointer), "pointers", file: file, line: line)
        guard events.count == wanted.count else { return }
        for (index, (event, want)) in zip(events, wanted).enumerated() {
            XCTAssertEqual(event.timestamp, want.time, accuracy: tolerance,
                           "pointer \(index) (\(event.kind))", file: file, line: line)
        }
    }

    /// The machine Screen's surface inside `view`.
    @MainActor
    private static func surface(in view: UIView) -> NuxMachineSurfaceView? {
        if let surface = view as? NuxMachineSurfaceView { return surface }
        for subview in view.subviews {
            if let surface = surface(in: subview) { return surface }
        }
        return nil
    }

    private static let cover = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 1),
                                                     route: "screen", presentation: .cover)

    /// A loop over an edge whose session presents nothing: a Screen needs
    /// one, and its pointers are taken from its surface alone.
    @MainActor
    private static func quietLoop() throws -> NuxMachineScreenLoop {
        let plan = NuxMachinePlanSource(
            files: [NuxMachineSourceFile(path: "main.pr", text: """
                event client started()

                component App
                  state due = false
                  on started
                    arm
                  action arm
                    due = true
                  task later  when due
                    after(next 18:00, fire)
                  action fire
                    due = false

                """)],
            assets: [], root: "main", app: "app", experience: "evening", version: 1)
        let edge = try NuxMachineEdge(plan: plan, store: NuxMachineStandInStore(),
                                        bytes: NoFolderFiles(), onReport: { _ in })
        return NuxMachineScreenLoop(edge: edge)
    }

    @MainActor
    func testDisplayLinkPreferredFrameRateRangeTargetsScreenMax() {
        if #available(iOS 15.0, *) {
            let proMotion = NuxMachineScreenLoop.preferredFrameRateRange(maxFramesPerSecond: 120)
            XCTAssertEqual(proMotion.minimum, 60)
            XCTAssertEqual(proMotion.maximum, 120)
            XCTAssertEqual(proMotion.preferred, 120)

            let standard = NuxMachineScreenLoop.preferredFrameRateRange(maxFramesPerSecond: 60)
            XCTAssertEqual(standard.minimum, 60)
            XCTAssertEqual(standard.maximum, 60)
            XCTAssertEqual(standard.preferred, 60)

            let floored = NuxMachineScreenLoop.preferredFrameRateRange(maxFramesPerSecond: 30)
            XCTAssertEqual(floored.minimum, 60)
            XCTAssertEqual(floored.maximum, 60)
            XCTAssertEqual(floored.preferred, 60)
        }
    }
}
#endif
