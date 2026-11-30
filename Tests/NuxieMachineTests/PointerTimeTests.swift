#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit
import XCTest
import NuxieMachine
import NuxieRuntime

/// The times a machine Screen's pointers carry, and who is told they are
/// real.
///
/// A pointer's time is seconds since its gesture began
/// ([`NuxieMachineSurfaceView`]). The oracle is the touch times given to the
/// surface: each pointer it sends must carry its touch's time less the time
/// of the gesture's first touch, to a tenth of a millisecond. The times are
/// given at 600000 seconds since boot, about a week of uptime, where the
/// raw time in a `Float` cannot tell 4 milliseconds apart.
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
        let controller = NuxieMachineScreenViewController(presenting: Self.cover, loop: loop)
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

    // MARK: Helpers

    /// What a surface sent, in order, until taken. A take is a frame
    /// heard: the ids of the pointers it carried that lifted are free
    /// again, as a Screen frees them once its frame is heard.
    @MainActor
    private final class Sent {
        private var events: [NuxieNativePointerEvent] = []
        weak var surface: NuxieMachineSurfaceView?

        func heard(_ more: [NuxieNativePointerEvent]) { events += more }

        func take() -> [NuxieNativePointerEvent] {
            defer { events = [] }
            surface?.released(events)
            return events
        }
    }

    /// A surface at a phone's size, out of any window, and what it sends.
    @MainActor
    private static func surface() -> (NuxieMachineSurfaceView, Sent) {
        let surface = NuxieMachineSurfaceView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let sent = Sent()
        sent.surface = surface
        surface.onPointers = { [sent] in sent.heard($0) }
        return (surface, sent)
    }

    /// `touch` seen at `time` seconds since boot, at the surface's middle
    /// across and `y` down.
    private static func touch(_ touch: AnyObject, y: CGFloat, at time: TimeInterval) -> NuxieMachineTouch {
        NuxieMachineTouch(ObjectIdentifier(touch), at: CGPoint(x: 195, y: y), time: time)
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
    private static func surface(in view: UIView) -> NuxieMachineSurfaceView? {
        if let surface = view as? NuxieMachineSurfaceView { return surface }
        for subview in view.subviews {
            if let surface = surface(in: subview) { return surface }
        }
        return nil
    }

    private static let cover = NuxieMachinePresented(shown: NuxieMachineShown(journey: 1, instance: 1),
                                                     route: "screen", presentation: .cover)

    /// A loop over an edge whose session presents nothing: a Screen needs
    /// one, and its pointers are taken from its surface alone.
    @MainActor
    private static func quietLoop() throws -> NuxieMachineScreenLoop {
        let plan = NuxieMachinePlanSource(
            files: [NuxieMachineSourceFile(path: "main.nux", text: """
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
        let edge = try NuxieMachineEdge(plan: plan, store: NuxieMachineStandInStore(),
                                        bytes: NoFolderFiles(), onReport: { _ in })
        return NuxieMachineScreenLoop(edge: edge)
    }
}
#endif
