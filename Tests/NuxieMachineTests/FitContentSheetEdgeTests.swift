#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit
import XCTest
import NuxieMachine
import NuxieRuntime

/// A sheet whose row says `detent=fit-content` rests at its content's
/// height, as the engine measures it on the page the sheet's player plays:
/// every presentation's player opens on the page, whose one row is the
/// presented component, and the engine answers the content's height for a
/// page. Short content gives its own height; content taller than the most
/// the sheet can be gives its own height too, and the host rests the sheet
/// at the most.
///
/// This runner has no window scene, so a Screen's view never draws here
/// (`isDrawable` is false) and its draw never measures the content. Each
/// check does what that draw does, on the edge's own player: the session's
/// records opened on the engine, laid out at a sheet's size, stepped until
/// it rests, then `contentHeight()` read and handed to the sheet's segment,
/// as `NuxieMachineScreenViewController.draw` hands it.
///
/// Oracle: the Sheet's column is 24 points of padding at each end, `boxes`
/// columns 100 points tall and a button 48 points tall, 12 points apart:
/// 24 + 100n + 12n + 48 + 24, so 320 for two and 1216 for ten. The sheet
/// can be at most 751 points, a phone 844 points tall less 59 at the top
/// and 34 at the bottom, as the presenter tests take it.
final class FitContentSheetEdgeTests: XCTestCase {
    private static let nine: Int64 = 9 * 3_600_000
    /// The most the sheet can be, in points.
    private static let maximum: CGFloat = 844 - 59 - 34
    /// The size the sheet's Screen is laid out at: the phone's width, and
    /// the most the sheet can be.
    private static let size = CGSize(width: 390, height: 751)

    /// Two boxes: the content is 320 points, below the most the sheet can
    /// be and below the page it is drawn on, so the engine answers the
    /// content's height, not the page's, and the sheet rests at it.
    @MainActor
    func testAShortFitContentSheetRestsAtItsContentsHeight() async throws {
        let (segment, measured, window) = try await Self.measuredSheet(boxes: 2)
        XCTAssertEqual(measured, 320, accuracy: 0.5, "the engine's content height is not the column's")
        let height = try XCTUnwrap(segment.contentHeight, "the segment took no content height")
        XCTAssertEqual(height, 320, accuracy: 0.5)
        let rests = try XCTUnwrap(NuxieMachineSegmentController.height(of: .fitContent, maximum: Self.maximum,
                                                                     contentHeight: segment.contentHeight))
        XCTAssertEqual(rests, 320, accuracy: 0.5, "the fit-content detent does not rest at the content's height")
        withExtendedLifetime(window) {}
    }

    /// Ten boxes: the content is 1216 points, taller than the most the
    /// sheet can be and than the page. The engine still answers the whole
    /// content's height, and the host rests the sheet at the most it can
    /// be.
    @MainActor
    func testATallFitContentSheetRestsAtTheMostItCanBe() async throws {
        let (segment, measured, window) = try await Self.measuredSheet(boxes: 10)
        XCTAssertEqual(measured, 1216, accuracy: 0.5, "the engine's content height is not the whole column's")
        let height = try XCTUnwrap(segment.contentHeight, "the segment took no content height")
        XCTAssertEqual(height, 1216, accuracy: 0.5)
        let rests = try XCTUnwrap(NuxieMachineSegmentController.height(of: .fitContent, maximum: Self.maximum,
                                                                     contentHeight: segment.contentHeight))
        XCTAssertEqual(rests, Self.maximum, "the fit-content detent is not held to the most the sheet can be")
        withExtendedLifetime(window) {}
    }

    // MARK: Helpers

    /// The sheet of `plan(boxes:)` presented, told its place, laid out and
    /// stepped until it rests (one frame, and more only while the engine
    /// asks), with the content's height the engine measured handed to its
    /// segment:
    /// the segment, that height, and the window the segment is the root of.
    @MainActor
    private static func measuredSheet(boxes: Int) async throws
        -> (NuxieMachineSegmentController, CGFloat, UIWindow) {
        let edge = try NuxieMachineEdge(plan: plan(boxes: boxes), store: NuxieMachineStandInStore(),
                                        bytes: NoFolderFiles(), onReport: { _ in })
        do {
            await edge.start(event: "opened", now: nine)
            let fault = await edge.fault
            XCTAssertNil(fault, "the start faulted")
            let stack = await edge.stack
            let presented = try XCTUnwrap(stack.last, "nothing is presented")
            XCTAssertEqual(stack.map(\.route), ["plans"])
            XCTAssertEqual(presented.presentation, .sheet)
            XCTAssertEqual(presented.detents, [.fitContent])

            // As the Screen's view does: told its place, laid out at its
            // surface's size, then stepped.
            let place = NuxieMachineScreenPlace(top: 0, right: 0, bottom: 0, left: 0,
                                                width: Double(size.width), height: Double(size.height))
            await edge.place(place, for: presented.shown, now: nine)
            let screen = await edge.screen(for: presented.shown)
            let player = try XCTUnwrap(screen, "the sheet has no player")
            try await player.setLayoutSize(width: Float(size.width), height: Float(size.height))
            _ = try await player.resize(pixelWidth: UInt32(2 * size.width), pixelHeight: UInt32(2 * size.height))
            var now = nine
            for _ in 0..<8 {
                now += 1000
                let frame = await edge.frame(elapsedSeconds: CounterDriverEdgeTests.tick, now: now)
                if !frame.keepGoing { break }
            }
            let stepped = await edge.fault
            XCTAssertNil(stepped, "the frame faulted")
            let laidOut = try await player.layoutSize()
            XCTAssertEqual(laidOut.width, size.width, accuracy: 0.5, "the page is not the sheet's width")
            XCTAssertEqual(laidOut.height, size.height, accuracy: 0.5, "the page is not the sheet's height")
            let content = try await player.contentHeight()

            let loop = NuxieMachineScreenLoop(edge: edge)
            let page = NuxieMachineScreenViewController(presenting: presented, loop: loop)
            let segment = NuxieMachineSegmentController(pages: [page])
            let host = Self.window(segment)
            XCTAssertTrue(segment.fitsContent)
            XCTAssertNil(segment.contentHeight, "the segment has a height before it is measured")
            // What the Screen's draw hands its segment after a frame.
            segment.measured(contentHeight: try? await player.contentHeight())
            try await edge.close()
            return (segment, content, host)
        } catch {
            try? await edge.close()
            throw error
        }
    }

    /// A router whose one route, `plans`, is a sheet that rests at
    /// `fit-content`, opened on `opened`. The Sheet is a column of `boxes`
    /// columns 100 points tall, then a close button 48 points tall.
    private static func plan(boxes: Int) -> NuxieMachinePlanSource {
        let columns = (0..<boxes).map { _ in "      column height=100 background-color=#232c30" }
            .joined(separator: "\n")
        let main = """
            routes nav
              plans "/plans"

            component App
              platforms ios android

              entry
                on event "opened"
                do open

              action open
                nav = push(nav, path("plans"))

              action close
                nav = clear(nav)
                exit

              view
                for e in stack(nav) key=e.id
                  match e.name
                    case plans
                      Sheet(close=close)  presentation=sheet detent=fit-content swipe="close"

            component Sheet
              props
                close: action

              view
                column padding=24 gap=12 background-color=#0d1214
            \(columns)
                  button height=48 justify-content=center press=close id="close"
                    text "Close" color=#eef3f1 font-size=16

            """
        return NuxieMachinePlanSource(files: [NuxieMachineSourceFile(path: "main.nux", text: main)],
                                      assets: [], root: "main", app: "app", experience: "fit-content", version: 1)
    }

    /// A window at a phone's size with `root` as its root, shown and laid
    /// out.
    @MainActor
    private static func window(_ root: UIViewController) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = root
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }
}
#endif
