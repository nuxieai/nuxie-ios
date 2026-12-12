#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit
import XCTest
import PrimerMachine
import NuxieRuntime

/// The page and the keyboard: a Screen in a window at a phone's 390 by 844
/// points, its one field placed from a hand-built frame and focused, told
/// the keyboard's frame as UIKit tells it.
///
/// Oracle: the rise the build map writes (S8), `max(0, bottom + 12 -
/// keyboardTop)`, worked out by hand from each field's corners. The field
/// is placed on its input's whole box, as Chrome scrolls an element's box
/// into view. A box is 280 by 44 (its content (12, 12, 256, 20)) unless a
/// check says otherwise, so a box placed at (20, y) has its field's bottom
/// at y + 44.
final class IslandKeyboardTests: XCTestCase {
    /// A field whose bottom is at 712, and the keyboard's top at 500: the
    /// page rises 712 + 12 - 500 = 224 points.
    @MainActor
    func test_the_page_rises_twelve_points_above_the_keyboard() throws {
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 668))
        defer { page.close() }
        page.keyboard(top: 500)
        IslandEdgeTests.assertTransform(page.content.transform, CGAffineTransform(translationX: 0, y: -224))
    }

    /// A field whose bottom is at 412 is clear of a keyboard whose top is at
    /// 500: the page stays.
    @MainActor
    func test_a_field_above_the_keyboard_moves_nothing() throws {
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 368))
        defer { page.close() }
        page.keyboard(top: 500)
        IslandEdgeTests.assertTransform(page.content.transform, .identity)
    }

    /// The turned field of `IslandPlacementTests`: its box is 213 by 53
    /// (its content (13, 9, 187, 35) with the same space after it), and its
    /// lowest corner is the box's (213, 53), at 200 + 0.5 x 213 +
    /// 0.8660254 x 53 = 352.39935, so with the keyboard's top at 300 the
    /// page rises 352.39935 + 12 - 300 = 64.39935 points.
    @MainActor
    func test_a_turned_field_rises_by_its_lowest_corner() throws {
        let page = try KeyboardPage(world: Hand.turned, content: Hand.turnedContent)
        defer { page.close() }
        page.keyboard(top: 300)
        XCTAssertEqual(page.content.transform.ty, -64.39935, accuracy: 0.001)
        XCTAssertEqual(page.content.transform.tx, 0, accuracy: 0.001)
        XCTAssertEqual(page.content.transform.a, 1, accuracy: 0.001)
        XCTAssertEqual(page.content.transform.d, 1, accuracy: 0.001)
    }

    /// The keyboard stays up with its top at 500 while frames move the
    /// focused field. Its bottom at 412 is clear: the page stays. A frame
    /// that moves it to 712 raises the page 712 + 12 - 500 = 224 points at
    /// once, with no word from the keyboard; one that moves it back to 412
    /// brings the page back to where it rests.
    @MainActor
    func test_the_page_follows_a_field_a_frame_moves_under_the_keyboard() throws {
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 368))
        defer { page.close() }
        page.keyboard(top: 500)
        IslandEdgeTests.assertTransform(page.content.transform, .identity)
        page.place(world: CGAffineTransform(translationX: 20, y: 668))
        IslandEdgeTests.assertTransform(page.content.transform, CGAffineTransform(translationX: 0, y: -224))
        page.place(world: CGAffineTransform(translationX: 20, y: 368))
        IslandEdgeTests.assertTransform(page.content.transform, .identity)
    }

    /// Two fields under a keyboard whose top stays at 500: the first's
    /// bottom at 412, the second's (island 9) at 712. With the focus on the
    /// first the page stays. The focus moving to the second, with no word
    /// from the keyboard and no frame, raises the page 712 + 12 - 500 =
    /// 224 points, in time with the keyboard's last move; the focus leaving
    /// it brings the page back to where it rests.
    @MainActor
    func test_the_page_follows_the_focus_moving_between_fields_under_the_keyboard() throws {
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 368))
        defer { page.close() }
        let lower = Hand.read(Hand.island(9), frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 668)))
        page.controller.placeFields([Hand.read(frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 368))),
                                     lower], covered: [])
        let second = try XCTUnwrap(page.controller.field(for: lower.island.box), "no field over island 9")
        page.keyboard(top: 500, duration: 0.25)
        IslandEdgeTests.assertTransform(page.content.transform, .identity)
        XCTAssertNil(page.content.layer.animationKeys(), "the page moved with nothing to move for")
        try Typing.focus(second)
        IslandEdgeTests.assertTransform(page.content.transform, CGAffineTransform(translationX: 0, y: -224))
        XCTAssertFalse(page.content.layer.animationKeys()?.isEmpty ?? true,
                       "the page jumped instead of moving in time with the keyboard")
        second.resignFirstResponder()
        IslandEdgeTests.assertTransform(page.content.transform, .identity)
    }

    /// When the keyboard goes, the page comes back to where it rests.
    @MainActor
    func test_the_page_comes_down_when_the_keyboard_goes() throws {
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 668))
        defer { page.close() }
        page.keyboard(top: 500)
        IslandEdgeTests.assertTransform(page.content.transform, CGAffineTransform(translationX: 0, y: -224))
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
        page.controller.placeFields([], covered: [])
        page.controller.reachable = true
        XCTAssertFalse(page.field.isFirstResponder)
        XCTAssertNil(Self.firstResponder(in: page.window))
    }

    /// A tap held on the field of a Screen that is covered before the
    /// frame carrying its lift focuses nothing. The field's box is at
    /// (20, 120), 280 by 44; its middle is (160, 142). Uncovered, the same
    /// tap focuses it.
    @MainActor
    func test_a_tap_held_on_a_screen_covered_before_its_lift_focuses_nothing() throws {
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 120))
        defer { page.close() }
        let islands = try XCTUnwrap(Self.islands(in: page.controller.view), "no islands view")
        let middle = CGPoint(x: 160, y: 142)
        page.field.resignFirstResponder()
        islands.tapped(pointer: 1, at: middle)
        islands.heard([IslandPlacementTests.pointer(.up, 1, y: 142)], taken: [], placed: true, forwarded: true)
        XCTAssertTrue(page.field.isFirstResponder, "uncovered, the tap did not focus the field")

        page.controller.reachable = false
        XCTAssertFalse(page.field.isFirstResponder, "covered, the field kept the keyboard")
        islands.tapped(pointer: 2, at: middle)
        islands.heard([IslandPlacementTests.pointer(.up, 2, y: 142)], taken: [], placed: true, forwarded: true)
        XCTAssertFalse(page.field.isFirstResponder, "covered, a held tap focused the field")
    }

    /// A direct touch on a covered Screen's field reaches no field. The
    /// field's box is at (20, 120), 280 by 44, so its middle is
    /// (20 + 280 / 2, 120 + 44 / 2) = (160, 142). Uncovered and focused,
    /// UIKit's hit test there lands in the field. Covered, and the field
    /// even focused again under the cover, the hit test there finds
    /// nothing and the point is no focus target, since both read the
    /// Screen's reach.
    @MainActor
    func test_a_direct_touch_on_a_covered_screen_s_field_reaches_nothing() throws {
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 120))
        defer { page.close() }
        let islands = try XCTUnwrap(Self.islands(in: page.controller.view), "no islands view")
        let middle = CGPoint(x: 160, y: 142)
        let uncovered = islands.hitTest(middle, with: nil)
        XCTAssertTrue(uncovered?.isDescendant(of: page.field) ?? false, "uncovered, the focused field was not hit")

        page.controller.reachable = false
        try Typing.focus(page.field)
        XCTAssertNil(islands.hitTest(middle, with: nil), "covered, a touch reached the field")
        XCTAssertNil(islands.focusTarget(at: middle), "covered, the field was a focus target")
    }

    /// The islands view under `view`, if any.
    @MainActor
    static func islands(in view: UIView) -> PrimerMachineIslandsView? {
        if let islands = view as? PrimerMachineIslandsView { return islands }
        for child in view.subviews {
            if let found = islands(in: child) { return found }
        }
        return nil
    }

    /// S10. A cover over the whole screen takes the Screen out of its
    /// window, and the Screen is reachable again the moment the cover
    /// starts to leave, before UIKit has put it back. The field takes the
    /// keyboard back when the cover's transition ends, not before.
    @MainActor
    func test_the_field_takes_the_keyboard_back_once_the_cover_has_gone() throws {
        let holder = TransitionHolder()
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 120), holder: holder)
        defer { page.close() }
        page.controller.reachable = false
        XCTAssertFalse(page.field.isFirstResponder, "covered, the field kept the keyboard")
        let screen = try XCTUnwrap(page.controller.viewIfLoaded)
        screen.removeFromSuperview()

        let leaving = FakeTransition()
        holder.running = leaving
        page.controller.reachable = true
        XCTAssertFalse(page.field.isFirstResponder, "the field took the keyboard before the cover had gone")
        holder.view.addSubview(screen)
        leaving.end(cancelled: false)
        holder.running = nil
        XCTAssertTrue(page.field.isFirstResponder, "the field did not take the keyboard back")
    }

    /// A sheet over the page; the person starts swiping it down, which
    /// makes the page reachable while the swipe runs, then lets go and the
    /// sheet stays. The field under the sheet does not take the keyboard,
    /// even if the swipe's end reaches the Screen before the presenter
    /// says the sheet is back. When the sheet does go, the field takes it.
    @MainActor
    func test_a_swipe_let_go_leaves_the_field_under_the_sheet_without_the_keyboard() throws {
        let holder = TransitionHolder()
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 120), holder: holder)
        defer { page.close() }
        page.controller.reachable = false

        let swipe = FakeTransition()
        holder.running = swipe
        page.controller.reachable = true
        XCTAssertFalse(page.field.isFirstResponder, "the field took the keyboard while the swipe ran")
        swipe.end(cancelled: true)
        holder.running = nil
        XCTAssertFalse(page.field.isFirstResponder, "the field under the sheet took the keyboard")

        page.controller.reachable = false
        page.controller.reachable = true
        XCTAssertTrue(page.field.isFirstResponder, "the field did not take the keyboard back once the sheet went")
    }

    /// A row inside the page covers the field that has the keyboard: a
    /// frame reads no island of its presentation, so the field goes and
    /// the keyboard with it. With nothing over the Screen, the frame that
    /// reads the box again once the row has left gives the field there the
    /// keyboard at once.
    @MainActor
    func test_a_field_a_row_covered_takes_the_keyboard_back_once_the_row_has_left() throws {
        let page = try KeyboardPage(world: CGAffineTransform(translationX: 20, y: 120))
        defer { page.close() }
        page.controller.placeFields([], covered: [Hand.page])
        XCTAssertNil(Self.firstResponder(in: page.window), "a field kept the keyboard under the row")
        page.place(world: CGAffineTransform(translationX: 20, y: 120))
        let returned = try XCTUnwrap(page.controller.field(for: page.field.island.box), "no field once the row left")
        XCTAssertTrue(returned.isFirstResponder, "the field did not take the keyboard back once the row left")
    }

    /// Row, sheet, row leaves, sheet leaves. A row inside the page covers
    /// the field that has the keyboard, a sheet then comes over the
    /// Screen, and the row leaves under the sheet. The field is back in the frame, but takes no keyboard under
    /// the sheet, nor while the sheet's leaving transition runs, even when
    /// a frame is drawn then; it takes the keyboard when that transition
    /// ends, as a field does whose own Screen was covered.
    @MainActor
    func test_a_field_whose_row_left_under_a_sheet_takes_the_keyboard_once_the_sheet_has_gone() throws {
        let holder = TransitionHolder()
        let world = CGAffineTransform(translationX: 20, y: 120)
        let page = try KeyboardPage(world: world, holder: holder)
        defer { page.close() }
        page.controller.placeFields([], covered: [Hand.page])
        page.controller.reachable = false
        page.place(world: world)
        let returned = try XCTUnwrap(page.controller.field(for: page.field.island.box), "no field once the row left")
        XCTAssertFalse(returned.isFirstResponder, "the field took the keyboard under the sheet")

        let leaving = FakeTransition()
        holder.running = leaving
        page.controller.reachable = true
        page.place(world: world)
        XCTAssertFalse(returned.isFirstResponder, "the field took the keyboard while the sheet was leaving")
        leaving.end(cancelled: false)
        holder.running = nil
        XCTAssertTrue(returned.isFirstResponder, "the field did not take the keyboard back once the sheet went")
    }

    /// Row, sheet, row leaves as the sheet leaves. A row inside the page
    /// covers the field that has the keyboard, a sheet comes over the
    /// Screen, and the row leaves while the sheet's leaving transition
    /// runs: the field waits for that transition to
    /// end before it takes the keyboard.
    @MainActor
    func test_a_field_whose_row_left_while_a_sheet_was_leaving_waits_for_the_sheet() throws {
        let holder = TransitionHolder()
        let world = CGAffineTransform(translationX: 20, y: 120)
        let page = try KeyboardPage(world: world, holder: holder)
        defer { page.close() }
        page.controller.placeFields([], covered: [Hand.page])
        page.controller.reachable = false

        let leaving = FakeTransition()
        holder.running = leaving
        page.controller.reachable = true
        page.place(world: world)
        let returned = try XCTUnwrap(page.controller.field(for: page.field.island.box), "no field once the row left")
        XCTAssertFalse(returned.isFirstResponder, "the field took the keyboard while the sheet was leaving")
        leaving.end(cancelled: false)
        holder.running = nil
        XCTAssertTrue(returned.isFirstResponder, "the field did not take the keyboard back once the sheet went")
    }

    /// Row, sheet, sheet leaves, row leaves. A row inside the page covers
    /// the field that has the keyboard, a sheet comes over the Screen, and
    /// the sheet goes while the row is still there: nothing takes the
    /// keyboard, the field's presentation having no island. The frame that
    /// reads its box again once the row has left gives the field the
    /// keyboard.
    @MainActor
    func test_a_field_a_row_covered_under_a_sheet_that_went_takes_the_keyboard_once_the_row_has_left() throws {
        let holder = TransitionHolder()
        let world = CGAffineTransform(translationX: 20, y: 120)
        let page = try KeyboardPage(world: world, holder: holder)
        defer { page.close() }
        page.controller.placeFields([], covered: [Hand.page])
        page.controller.reachable = false

        let leaving = FakeTransition()
        holder.running = leaving
        page.controller.reachable = true
        leaving.end(cancelled: false)
        holder.running = nil
        XCTAssertNil(Self.firstResponder(in: page.window), "something took the keyboard while the row was there")
        page.place(world: world)
        let returned = try XCTUnwrap(page.controller.field(for: page.field.island.box), "no field once the row left")
        XCTAssertTrue(returned.isFirstResponder, "the field did not take the keyboard back once the row left")
    }

    /// Sheet, row, row leaves, sheet leaves. A sheet covers the Screen
    /// while its field has the keyboard, then a row with a field of its own
    /// arrives over the field's presentation under the sheet, which takes
    /// the field away, and leaves again under the sheet. The field there
    /// takes no keyboard under the sheet, nor while the sheet's leaving
    /// transition runs; it takes it when that transition ends.
    @MainActor
    func test_a_field_a_sheet_covered_then_a_row_covered_takes_the_keyboard_once_both_have_gone() throws {
        let holder = TransitionHolder()
        let world = CGAffineTransform(translationX: 20, y: 120)
        let page = try KeyboardPage(world: world, holder: holder)
        defer { page.close() }
        page.controller.reachable = false
        page.controller.placeFields([Self.rowRead], covered: [Hand.page])
        XCTAssertNil(page.controller.field(for: page.field.island.box), "the field stayed under the row")
        page.place(world: world)
        let returned = try XCTUnwrap(page.controller.field(for: page.field.island.box), "no field once the row left")
        XCTAssertFalse(returned.isFirstResponder, "the field took the keyboard under the sheet")

        let leaving = FakeTransition()
        holder.running = leaving
        page.controller.reachable = true
        page.place(world: world)
        XCTAssertFalse(returned.isFirstResponder, "the field took the keyboard while the sheet was leaving")
        leaving.end(cancelled: false)
        holder.running = nil
        XCTAssertTrue(returned.isFirstResponder, "the field did not take the keyboard back once the sheet went")
    }

    /// Sheet, row, sheet leaves, row leaves. A sheet covers the Screen
    /// while its field has the keyboard, a row with a field of its own
    /// arrives over the field's presentation, and the sheet goes while the
    /// row is still there: neither the row's field nor any other takes the
    /// keyboard. The frame that reads the field's box again once the row
    /// has left gives it the keyboard.
    @MainActor
    func test_a_field_a_sheet_covered_then_a_row_covered_takes_the_keyboard_once_the_row_has_left() throws {
        let holder = TransitionHolder()
        let world = CGAffineTransform(translationX: 20, y: 120)
        let page = try KeyboardPage(world: world, holder: holder)
        defer { page.close() }
        page.controller.reachable = false
        page.controller.placeFields([Self.rowRead], covered: [Hand.page])

        let leaving = FakeTransition()
        holder.running = leaving
        page.controller.reachable = true
        page.controller.placeFields([Self.rowRead], covered: [Hand.page])
        leaving.end(cancelled: false)
        holder.running = nil
        page.controller.placeFields([Self.rowRead], covered: [Hand.page])
        XCTAssertNil(Self.firstResponder(in: page.window), "something took the keyboard while the row was there")
        page.place(world: world)
        let returned = try XCTUnwrap(page.controller.field(for: page.field.island.box), "no field once the row left")
        XCTAssertTrue(returned.isFirstResponder, "the field did not take the keyboard back once the row left")
    }

    /// Sheet, row, the sheet's leaving let go, row leaves, sheet leaves. A
    /// sheet covers the Screen while its field has the keyboard and a row
    /// arrives over the field's presentation; the person starts swiping
    /// the sheet down and lets go, the sheet staying, and the row leaves
    /// while the Screen is still in reach after the swipe. The field does
    /// not take the keyboard under the sheet that stayed; it takes it once
    /// the sheet goes.
    @MainActor
    func test_a_swipe_let_go_leaves_a_field_a_row_covered_without_the_keyboard_until_the_sheet_goes() throws {
        let holder = TransitionHolder()
        let world = CGAffineTransform(translationX: 20, y: 120)
        let page = try KeyboardPage(world: world, holder: holder)
        defer { page.close() }
        page.controller.reachable = false
        page.controller.placeFields([Self.rowRead], covered: [Hand.page])

        let swipe = FakeTransition()
        holder.running = swipe
        page.controller.reachable = true
        swipe.end(cancelled: true)
        holder.running = nil
        page.place(world: world)
        let returned = try XCTUnwrap(page.controller.field(for: page.field.island.box), "no field once the row left")
        XCTAssertFalse(returned.isFirstResponder, "the field under the sheet took the keyboard")

        page.controller.reachable = false
        page.controller.reachable = true
        XCTAssertTrue(returned.isFirstResponder, "the field did not take the keyboard back once the sheet went")
    }

    /// The presentation's last input is removed while its field has the
    /// keyboard, a keyed list's item deleted, with no row over it: the frame
    /// reads no island and the edge says nothing covers the presentation.
    /// The field goes and nothing is owed, so when an item with the same
    /// key comes back, its new field takes no keyboard.
    @MainActor
    func test_a_field_whose_input_was_removed_takes_no_keyboard_when_the_same_key_comes_back() throws {
        let world = CGAffineTransform(translationX: 20, y: 120)
        let page = try KeyboardPage(world: world)
        defer { page.close() }
        page.controller.placeFields([], covered: [])
        XCTAssertNil(page.controller.field(for: page.field.island.box), "the removed input's field stayed")
        page.place(world: world)
        let returned = try XCTUnwrap(page.controller.field(for: page.field.island.box), "no field once the key came back")
        XCTAssertFalse(returned.isFirstResponder, "the field for the key that came back took the keyboard")
        XCTAssertNil(Self.firstResponder(in: page.window))
    }

    /// The same under a sheet: the Screen is covered while its field has
    /// the keyboard, the presentation's last input is removed under the
    /// sheet with no row over it, the same key comes back, and the sheet
    /// goes. Nothing takes the keyboard, as a field that left while covered.
    @MainActor
    func test_a_field_whose_input_was_removed_under_a_sheet_takes_no_keyboard_when_the_sheet_goes() throws {
        let world = CGAffineTransform(translationX: 20, y: 120)
        let page = try KeyboardPage(world: world)
        defer { page.close() }
        page.controller.reachable = false
        page.controller.placeFields([], covered: [])
        page.place(world: world)
        page.controller.reachable = true
        let returned = try XCTUnwrap(page.controller.field(for: page.field.island.box), "no field once the key came back")
        XCTAssertFalse(returned.isFirstResponder, "the field for the key that came back took the keyboard")
        XCTAssertNil(Self.firstResponder(in: page.window))
    }

    /// The island of a row arriving over the page's presentation, a field
    /// of its own on another box, lower on the page.
    @MainActor
    private static var rowRead: PrimerMachineIslandRead {
        Hand.read(Hand.island(20), of: PrimerMachineShown(journey: 1, instance: 2),
                  frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 300)))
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
    let loop: PrimerMachineScreenLoop
    let controller: PrimerMachineScreenViewController
    let window: UIWindow
    let field: PrimerMachineIslandField

    /// The page as the person sees it, which the keyboard moves.
    var content: UIView {
        controller.view.subviews.first ?? controller.view
    }

    /// With `holder`, the Screen is its child and `holder` the window's
    /// root; otherwise the Screen is the root.
    init(world: CGAffineTransform, content: CGRect = CGRect(x: 12, y: 12, width: 256, height: 20),
         holder: UIViewController? = nil) throws {
        run = try FieldRun(folder: "one-input")
        loop = PrimerMachineScreenLoop(edge: run.edge)
        let presented = PrimerMachinePresented(shown: PrimerMachineShown(journey: 1, instance: 1), route: "home",
                                              presentation: .cover)
        controller = PrimerMachineScreenViewController(presenting: presented, loop: loop)
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        if let holder {
            window.rootViewController = holder
            holder.addChild(controller)
            controller.view.frame = holder.view.bounds
            holder.view.addSubview(controller.view)
            controller.didMove(toParent: holder)
        } else {
            window.rootViewController = controller
        }
        window.isHidden = false
        controller.view.setNeedsLayout()
        window.layoutIfNeeded()
        let read = Hand.read(frame: Hand.frame(world: world, content: content))
        controller.placeFields([read], covered: [])
        field = try XCTUnwrap(controller.field(for: read.island.box), "no field over the island")
        try Typing.focus(field)
    }

    /// A frame places the field by `world`, its content box unchanged.
    func place(world: CGAffineTransform, content: CGRect = CGRect(x: 12, y: 12, width: 256, height: 20)) {
        controller.placeFields([Hand.read(frame: Hand.frame(world: world, content: content))], covered: [])
    }

    /// UIKit tells the Screen the keyboard will end with its top at `top`,
    /// across the window's width, over `duration` seconds (at once by
    /// default).
    func keyboard(top: CGFloat, duration: Double = 0) {
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil,
                                        userInfo: Self.info(CGRect(x: 0, y: top, width: 390, height: 844 - top),
                                                            duration: duration))
    }

    /// UIKit tells the Screen the keyboard will go, at once.
    func keyboardGoes() {
        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil,
                                        userInfo: Self.info(CGRect(x: 0, y: 844, width: 390, height: 336)))
    }

    private static func info(_ end: CGRect, duration: Double = 0) -> [AnyHashable: Any] {
        [
            UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: end),
            UIResponder.keyboardAnimationDurationUserInfoKey: NSNumber(value: duration),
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
/// A parent for a Screen whose transition is the test's: UIKit runs no
/// presentation in this suite, which has no app and so no scene.
@MainActor
private final class TransitionHolder: UIViewController {
    var running: FakeTransition?

    override var transitionCoordinator: (any UIViewControllerTransitionCoordinator)? {
        if let running { return running }
        return super.transitionCoordinator
    }
}

/// A transition that runs until the test ends it, cancelled or not, and
/// then calls each completion it was given, as UIKit's coordinator does.
@MainActor
private final class FakeTransition: NSObject, UIViewControllerTransitionCoordinator {
    private var completions: [(any UIViewControllerTransitionCoordinatorContext) -> Void] = []
    private(set) var isCancelled = false

    func end(cancelled: Bool) {
        isCancelled = cancelled
        let waiting = completions
        completions = []
        for completion in waiting { completion(self) }
    }

    func animate(alongsideTransition animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
                 completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?) -> Bool {
        if let completion { completions.append(completion) }
        return true
    }

    func animateAlongsideTransition(in view: UIView?,
                                    animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
                                    completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?)
        -> Bool {
        animate(alongsideTransition: animation, completion: completion)
    }

    func notifyWhenInteractionEnds(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}

    func notifyWhenInteractionChanges(
        _ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}

    var isAnimated: Bool { true }
    var presentationStyle: UIModalPresentationStyle { .fullScreen }
    var initiallyInteractive: Bool { false }
    var isInterruptible: Bool { false }
    var isInteractive: Bool { false }
    var transitionDuration: TimeInterval { 0.3 }
    var percentComplete: CGFloat { 0 }
    var completionVelocity: CGFloat { 1 }
    var completionCurve: UIView.AnimationCurve { .easeInOut }
    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? { nil }
    func view(forKey key: UITransitionContextViewKey) -> UIView? { nil }
    var containerView: UIView { UIView() }
    var targetTransform: CGAffineTransform { .identity }
}
#endif
