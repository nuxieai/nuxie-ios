#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit
import XCTest
import NuxieMachine
import NuxieRuntime

/// The page and the keyboard: a Screen in a window at a phone's 390 by 844
/// points, its one field placed from a hand-built frame and focused, told
/// the keyboard's frame as UIKit tells it.
///
/// Oracle: the rise the build map writes (S8), `max(0, bottom + 12 -
/// keyboardTop)`, worked out by hand from each field's corners. A field's
/// content box is (12, 12, 256, 20) unless a check says otherwise, so a box
/// placed at (20, y) has its field's bottom at y + 32.
final class IslandKeyboardTests: XCTestCase {
    /// A field whose bottom is at 700, and the keyboard's top at 500: the
    /// page rises 700 + 12 - 500 = 212 points.
    @MainActor
    func test_the_page_rises_twelve_points_above_the_keyboard() throws {
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 668))
        defer { page.close() }
        page.keyboard(top: 500)
        IslandEdgeTests.assertTransform(page.content.transform, CGAffineTransform(translationX: 0, y: -212))
    }

    /// A field whose bottom is at 400 is clear of a keyboard whose top is at
    /// 500: the page stays.
    @MainActor
    func test_a_field_above_the_keyboard_moves_nothing() throws {
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 368))
        defer { page.close() }
        page.keyboard(top: 500)
        IslandEdgeTests.assertTransform(page.content.transform, .identity)
    }

    /// The turned field of `IslandPlacementTests`: its lowest corner is its
    /// content box's (200, 44), at 200 + 0.5 x 200 + 0.8660254 x 44 =
    /// 338.10512, so with the keyboard's top at 300 the page rises
    /// 338.10512 + 12 - 300 = 50.10512 points.
    @MainActor
    func test_a_turned_field_rises_by_its_lowest_corner() throws {
        let page = try KeyboardPage(world: Hand.turned, content: Hand.turnedContent)
        defer { page.close() }
        page.keyboard(top: 300)
        XCTAssertEqual(page.content.transform.ty, -50.10512, accuracy: 0.001)
        XCTAssertEqual(page.content.transform.tx, 0, accuracy: 0.001)
        XCTAssertEqual(page.content.transform.a, 1, accuracy: 0.001)
        XCTAssertEqual(page.content.transform.d, 1, accuracy: 0.001)
    }

    /// When the keyboard goes, the page comes back to where it rests.
    @MainActor
    func test_the_page_comes_down_when_the_keyboard_goes() throws {
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 668))
        defer { page.close() }
        page.keyboard(top: 500)
        IslandEdgeTests.assertTransform(page.content.transform, CGAffineTransform(translationX: 0, y: -212))
        page.keyboardGoes()
        IslandEdgeTests.assertTransform(page.content.transform, .identity)
    }

    /// A Screen covered while its field had the keyboard, whose island then
    /// leaves the frame: when the cover goes, nothing takes the keyboard.
    @MainActor
    func test_a_field_that_left_while_covered_is_not_refocused() throws {
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 120))
        defer { page.close() }
        page.controller.reachable = false
        XCTAssertFalse(page.field.isFirstResponder, "covered, the field kept the keyboard")
        page.controller.placeFields([])
        page.controller.reachable = true
        XCTAssertFalse(page.field.isFirstResponder)
        XCTAssertNil(Self.firstResponder(in: page.window))
    }

    @MainActor
    private static func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        return view.subviews.lazy.compactMap { firstResponder(in: $0) }.first
    }
}

/// A Screen in a window with one field placed by `world` and focused. Its
/// loop holds an edge that presents nothing: no edit is sent here.
@MainActor
private final class KeyboardPage {
    let run: FieldRun
    let loop: NuxieMachineScreenLoop
    let controller: NuxieMachineScreenViewController
    let window: UIWindow
    let field: NuxieMachineIslandField

    /// The page as the person sees it, which the keyboard moves.
    var content: UIView {
        controller.view.subviews.first ?? controller.view
    }

    init(world: CGAffineTransform, content: CGRect = CGRect(x: 12, y: 12, width: 256, height: 20)) throws {
        run = try FieldRun(folder: "one-input")
        loop = NuxieMachineScreenLoop(edge: run.edge)
        let presented = NuxieMachinePresented(shown: NuxieMachineShown(journey: 1, instance: 1), route: "home",
                                              presentation: .cover)
        controller = NuxieMachineScreenViewController(presenting: presented, loop: loop)
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.setNeedsLayout()
        window.layoutIfNeeded()
        let read = Hand.read(frame: Hand.frame(world: world, content: content))
        controller.placeFields([read])
        field = try XCTUnwrap(controller.field(for: read.island.box), "no field over the island")
        try Typing.focus(field)
    }

    /// UIKit tells the Screen the keyboard will end with its top at `top`,
    /// across the window's width, at once.
    func keyboard(top: CGFloat) {
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil,
                                        userInfo: Self.info(CGRect(x: 0, y: top, width: 390, height: 844 - top)))
    }

    /// UIKit tells the Screen the keyboard will go, at once.
    func keyboardGoes() {
        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil,
                                        userInfo: Self.info(CGRect(x: 0, y: 844, width: 390, height: 336)))
    }

    private static func info(_ end: CGRect) -> [AnyHashable: Any] {
        [
            UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: end),
            UIResponder.keyboardAnimationDurationUserInfoKey: NSNumber(value: 0.0),
            UIResponder.keyboardAnimationCurveUserInfoKey: NSNumber(value: UIView.AnimationCurve.easeInOut.rawValue),
        ]
    }

    func close() {
        field.resignFirstResponder()
        loop.stop()
        window.isHidden = true
        let run = self.run
        Task { try? await run.close() }
    }
}
#endif
