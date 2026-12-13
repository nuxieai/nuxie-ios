#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import QuartzCore
import UIKit
import XCTest
import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime

/// Where the platform's field over an island is placed, on a simulator with
/// no window: the islands view at a phone's 390 by 844 points, fed the
/// frames the engine reads (`Fixtures/one-input` and
/// `Fixtures/inputs-in-and-out-of-scroll`, as `IslandEdgeTests` describes
/// them) or frames built here by hand.
///
/// Oracle: the placement's rules, worked out by hand. A field sits on its
/// input's whole box, its text in the box's content. Its layer has its
/// anchor at its top left, so its position is where the box's top left
/// lands in the space of the holder it is in: the box's origin, through
/// the box's world transform, then back through the innermost clip's
/// transform. A holder's position is its clip's rectangle's origin through
/// the clip's transform relative to the clip outside it.
///
/// Touches: only a focused field is hit, and a tap on one that is not
/// focused focuses it once a frame carries its lift with no scroll having
/// taken its pointer, as the build map writes it (BUILD-23, route (b)).
final class IslandPlacementTests: XCTestCase {
    /// The one input of `one-input`, its box at (20, 120), 280 by 44, with
    /// its content 12 in from each side: the field's bounds are the box at
    /// the origin, its top left lands at (20, 120), under no holder, and its
    /// text keeps to the content, (12, 12, 256, 20) in the field.
    @MainActor
    func test_a_field_sits_on_its_box_its_text_in_the_content_box() async throws {
        let run = try FieldRun(folder: "one-input")
        do {
            let frame = try await run.begin()
            let shown = try await run.shown()
            let read = try XCTUnwrap(frame.islands[shown]?.first, "the frame read no islands: \(frame.islands)")
            let islands = Hand.islands()
            let (field, _) = IslandFieldTests.field()
            islands.place([(read.island.box, field, read.frame, shown)])
            let wrapper = try XCTUnwrap(islands.transformWrapper(for: read.island.box))
            XCTAssertTrue(wrapper.superview === islands, "a wrapper under no clip is in a holder: \(String(describing: wrapper.superview))")
            XCTAssertTrue(field.superview === wrapper, "a field is not inside its transform wrapper: \(String(describing: field.superview))")
            XCTAssertEqual(islands.holders(for: read.island.box).count, 0)
            IslandEdgeTests.assertRect(wrapper.bounds, CGRect(x: 0, y: 0, width: 280, height: 44))
            Hand.assertPoint(wrapper.layer.position, CGPoint(x: 20, y: 120))
            IslandEdgeTests.assertTransform(wrapper.transform, .identity)
            XCTAssertEqual(wrapper.layer.anchorPoint, .zero)
            IslandEdgeTests.assertRect(field.frame, CGRect(x: 0, y: 0, width: 280, height: 44))
            IslandEdgeTests.assertRect(field.editingRect(forBounds: field.bounds),
                                       CGRect(x: 12, y: 12, width: 256, height: 20))
            IslandEdgeTests.assertTransform(field.transform, .identity)
            XCTAssertFalse(field.isHidden)
            XCTAssertEqual(field.alpha, 1)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// `name`, in the live scroll, draws under the scroll's clip: one
    /// holder, the scroll's box at (0, 100), cutting at its bounds. The
    /// field's top left is its box's world (20, 120), less the holder's
    /// 100: (20, 20). `mail`, below the scroll, has no holder and sits at
    /// (20, 420).
    @MainActor
    func test_the_field_in_the_live_scroll_has_one_holder() async throws {
        let run = try FieldRun(folder: "inputs-in-and-out-of-scroll")
        do {
            let frame = try await run.begin()
            let shown = try await run.shown()
            let reads = try XCTUnwrap(frame.islands[shown], "the frame read no islands: \(frame.islands)")
            let name = try IslandEdgeTests.island(at: 120, in: reads)
            let mail = try IslandEdgeTests.island(at: 420, in: reads)
            Self.assertClipIsTheScroll(name.frame.clips)
            let islands = Hand.islands()
            let nameField = UIView()
            let mailField = UIView()
            islands.place([(name.island.box, nameField, name.frame, shown),
                           (mail.island.box, mailField, mail.frame, shown)])

            let holders = islands.holders(for: name.island.box)
            XCTAssertEqual(holders.count, 1)
            let holder = try XCTUnwrap(holders.first)
            let nameWrapper = try XCTUnwrap(islands.transformWrapper(for: name.island.box))
            XCTAssertTrue(holder.superview === islands)
            XCTAssertTrue(nameWrapper.superview === holder)
            XCTAssertTrue(nameField.superview === nameWrapper)
            IslandEdgeTests.assertRect(holder.bounds, CGRect(x: 0, y: 0, width: 390, height: 300))
            Hand.assertPoint(holder.layer.position, CGPoint(x: 0, y: 100))
            IslandEdgeTests.assertTransform(holder.transform, .identity)
            XCTAssertTrue(holder.clipsToBounds)
            Hand.assertPoint(nameWrapper.layer.position, CGPoint(x: 20, y: 20))
            IslandEdgeTests.assertTransform(nameField.transform, .identity)

            XCTAssertEqual(islands.holders(for: mail.island.box).count, 0)
            let mailWrapper = try XCTUnwrap(islands.transformWrapper(for: mail.island.box))
            XCTAssertTrue(mailWrapper.superview === islands)
            XCTAssertTrue(mailField.superview === mailWrapper)
            Hand.assertPoint(mailWrapper.layer.position, CGPoint(x: 20, y: 420))
            IslandEdgeTests.assertTransform(mailField.transform, .identity)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A box at world (20, 380), 280 by 44, under a scroll's clip at (0,
    /// 100), 390 by 300: its holder spans the clip, and the field's top
    /// left is at (20, 280) in it, so its bottom 24 points, from 300 to
    /// 324, lie past the holder's bounds, which cut them.
    @MainActor
    func test_a_field_is_cut_by_a_scroll_edge() {
        let islands = Hand.islands()
        let field = UIView()
        let box = Hand.box(7)
        islands.place([(box, field, Hand.frame(world: CGAffineTransform(translationX: 20, y: 380),
                                               clips: [Hand.clip(CGAffineTransform(translationX: 0, y: 100),
                                                                 CGRect(x: 0, y: 0, width: 390, height: 300))]),
                        Hand.page)])
        XCTAssertEqual(islands.holders(for: box).count, 1)
        guard let holder = islands.holders(for: box).first,
              let wrapper = islands.transformWrapper(for: box) else {
            return XCTFail("missing holder or transform wrapper")
        }
        IslandEdgeTests.assertRect(holder.bounds, CGRect(x: 0, y: 0, width: 390, height: 300))
        Hand.assertPoint(holder.layer.position, CGPoint(x: 0, y: 100))
        XCTAssertTrue(holder.clipsToBounds)
        XCTAssertTrue(wrapper.superview === holder)
        XCTAssertTrue(field.superview === wrapper)
        Hand.assertPoint(wrapper.layer.position, CGPoint(x: 20, y: 280))
        IslandEdgeTests.assertRect(field.frame, CGRect(x: 0, y: 0, width: 280, height: 44))
        XCTAssertEqual(wrapper.layer.position.y + wrapper.bounds.height, 324, accuracy: 0.01)
    }

    /// A box turned 30 degrees about its origin at (100, 200), its content
    /// at (13, 9), 187 by 35: the transform wrapper takes the turn whole and
    /// sits at (100, 200), while the field keeps identity transform and local
    /// frame origin at zero.
    @MainActor
    func test_a_turned_field_is_placed_with_its_turn() throws {
        let islands = Hand.islands()
        let field = UIView()
        let box = Hand.box(7)
        islands.place([(box, field, Hand.frame(world: Hand.turned, content: Hand.turnedContent), Hand.page)])
        let wrapper = try XCTUnwrap(islands.transformWrapper(for: box))
        XCTAssertTrue(field.superview === wrapper)
        XCTAssertEqual(wrapper.transform.a, 0.8660254, accuracy: 0.00001)
        XCTAssertEqual(wrapper.transform.b, 0.5, accuracy: 0.00001)
        XCTAssertEqual(wrapper.transform.c, -0.5, accuracy: 0.00001)
        XCTAssertEqual(wrapper.transform.d, 0.8660254, accuracy: 0.00001)
        XCTAssertEqual(wrapper.layer.position.x, 100, accuracy: 0.0001)
        XCTAssertEqual(wrapper.layer.position.y, 200, accuracy: 0.0001)
        IslandEdgeTests.assertTransform(field.transform, .identity)
        IslandEdgeTests.assertRect(field.frame, CGRect(origin: .zero, size: wrapper.bounds.size))
        XCTAssertFalse(field.isHidden)
    }

    /// UNIV-7279: Non-uniform scale (sx: 1.5, sy: 0.75) lives on the transform
    /// wrapper while the text field keeps `transform == .identity` and
    /// `frame == CGRect(origin: .zero, size: box.size)`, and local-point
    /// conversion accurately maps scaled island coordinates back into the field.
    @MainActor
    func test_non_uniform_scale_isolates_transform_on_wrapper_and_preserves_local_point_conversion() throws {
        let islands = Hand.islands()
        let (field, _) = IslandFieldTests.field(text: "hello world")
        let box = Hand.box(7)
        let scaled = CGAffineTransform(a: 1.5, b: 0, c: 0, d: 0.75, tx: 20, ty: 120)
        islands.place([(box, field, Hand.frame(world: scaled), Hand.page)])

        let wrapper = try XCTUnwrap(islands.transformWrapper(for: box))
        XCTAssertTrue(wrapper.superview === islands)
        XCTAssertTrue(field.superview === wrapper)
        XCTAssertEqual(wrapper.layer.anchorPoint, .zero)
        IslandEdgeTests.assertRect(wrapper.bounds, CGRect(x: 0, y: 0, width: 280, height: 44))
        Hand.assertPoint(wrapper.layer.position, CGPoint(x: 20, y: 120))
        IslandEdgeTests.assertTransform(wrapper.transform, CGAffineTransform(a: 1.5, b: 0, c: 0, d: 0.75, tx: 0, ty: 0))

        IslandEdgeTests.assertTransform(field.transform, .identity)
        IslandEdgeTests.assertRect(field.frame, CGRect(x: 0, y: 0, width: 280, height: 44))

        // Local (100, 20) -> world (20 + 1.5*100, 120 + 0.75*20) = (170, 135).
        let worldPoint = CGPoint(x: 170, y: 135)
        Hand.assertPoint(islands.convert(worldPoint, to: field), CGPoint(x: 100, y: 20))
        XCTAssertTrue(islands.focusTarget(at: worldPoint) === field)
        // Scaled height is 44 * 0.75 = 33 (y 120..153), so y = 160 is outside even though unscaled y 164 would be inside.
        XCTAssertNil(islands.focusTarget(at: CGPoint(x: 170, y: 160)))
    }

    /// UNIV-7279: Skew transform lives on the transform wrapper while the text
    /// field keeps `transform == .identity`, and local-point conversion maps
    /// skewed island coordinates accurately into the field.
    @MainActor
    func test_skew_transform_isolates_transform_on_wrapper_and_preserves_local_point_conversion() throws {
        let islands = Hand.islands()
        let (field, _) = IslandFieldTests.field(text: "skewed")
        let box = Hand.box(7)
        let skew = CGAffineTransform(a: 1, b: 0.25, c: 0.5, d: 1, tx: 40, ty: 80)
        islands.place([(box, field, Hand.frame(world: skew), Hand.page)])

        let wrapper = try XCTUnwrap(islands.transformWrapper(for: box))
        XCTAssertTrue(field.superview === wrapper)
        IslandEdgeTests.assertTransform(wrapper.transform, CGAffineTransform(a: 1, b: 0.25, c: 0.5, d: 1, tx: 0, ty: 0))
        Hand.assertPoint(wrapper.layer.position, CGPoint(x: 40, y: 80))
        IslandEdgeTests.assertTransform(field.transform, .identity)
        IslandEdgeTests.assertRect(field.frame, CGRect(x: 0, y: 0, width: 280, height: 44))

        // Local (100, 20) -> x = 1*100 + 0.5*20 + 40 = 150, y = 0.25*100 + 1*20 + 80 = 125.
        let worldPoint = CGPoint(x: 150, y: 125)
        Hand.assertPoint(islands.convert(worldPoint, to: field), CGPoint(x: 100, y: 20))
        XCTAssertTrue(islands.focusTarget(at: worldPoint) === field)
        // Local (100, -10) -> x = 135, y = 95 (outside field bounds).
        XCTAssertNil(islands.focusTarget(at: CGPoint(x: 135, y: 95)))
    }

    /// Two clips: a square one over (0, 100, 390, 300) on the page, and
    /// inside it one turned 10 degrees at (50, 150), 200 by 100, with round
    /// corners. Each gets its holder, the second inside the first, in the
    /// first's space. The box is placed by the inner clip's transform,
    /// then moved (20, 30) in its space, so in the inner holder the field's
    /// top left is (20, 30), with no turn of its own.
    @MainActor
    func test_two_clips_nest_their_holders() {
        let islands = Hand.islands()
        let field = UIView()
        let box = Hand.box(7)
        let inner = CGAffineTransform(a: 0.9848078, b: 0.1736482, c: -0.1736482, d: 0.9848078, tx: 50, ty: 150)
        let clips = [
            Hand.clip(.identity, CGRect(x: 0, y: 100, width: 390, height: 300)),
            Hand.clip(inner, CGRect(x: 0, y: 0, width: 200, height: 100), radius: CGSize(width: 12, height: 12)),
        ]
        islands.place([(box, field, Hand.frame(world: CGAffineTransform(translationX: 20, y: 30).concatenating(inner),
                                               content: CGRect(x: 12, y: 12, width: 120, height: 20),
                                               clips: clips), Hand.page)])
        let holders = islands.holders(for: box)
        XCTAssertEqual(holders.count, 2)
        guard holders.count == 2 else { return }
        IslandEdgeTests.assertRect(holders[0].bounds, CGRect(x: 0, y: 100, width: 390, height: 300))
        Hand.assertPoint(holders[0].layer.position, CGPoint(x: 0, y: 100))
        IslandEdgeTests.assertTransform(holders[0].transform, .identity)
        XCTAssertTrue(holders[0].superview === islands)

        XCTAssertTrue(holders[1].superview === holders[0], "the inner holder is not inside the outer one")
        IslandEdgeTests.assertRect(holders[1].bounds, CGRect(x: 0, y: 0, width: 200, height: 100))
        Hand.assertPoint(holders[1].layer.position, CGPoint(x: 50, y: 150))
        XCTAssertEqual(holders[1].transform.a, 0.9848078, accuracy: 0.00001)
        XCTAssertEqual(holders[1].transform.b, 0.1736482, accuracy: 0.00001)
        XCTAssertEqual(holders[1].transform.c, -0.1736482, accuracy: 0.00001)
        XCTAssertEqual(holders[1].transform.d, 0.9848078, accuracy: 0.00001)
        XCTAssertTrue(holders[1].layer.mask is CAShapeLayer, "the round clip has no path mask")

        guard let wrapper = islands.transformWrapper(for: box) else {
            return XCTFail("missing transform wrapper")
        }
        XCTAssertTrue(wrapper.superview === holders[1])
        XCTAssertTrue(field.superview === wrapper)
        Hand.assertPoint(wrapper.layer.position, CGPoint(x: 20, y: 30))
        IslandEdgeTests.assertTransform(wrapper.transform, .identity)
        IslandEdgeTests.assertTransform(field.transform, .identity)
    }

    /// A clip over (0, 0, 300, 200) with corners 30 wide and 20 tall cuts
    /// by a path that spans it. (1, 1) is outside the top left corner, since
    /// ((1 - 30) / 30)² + ((1 - 20) / 20)² = 1.84 > 1, and the middle,
    /// (150, 100), is inside.
    @MainActor
    func test_a_round_clip_masks_the_field() throws {
        let islands = Hand.islands()
        let field = UIView()
        let box = Hand.box(7)
        islands.place([(box, field, Self.roundFrame, Hand.page)])
        let holder = try XCTUnwrap(islands.holders(for: box).first)
        let mask = try XCTUnwrap(holder.layer.mask as? CAShapeLayer, "the round clip has no path mask")
        let path = try XCTUnwrap(mask.path)
        IslandEdgeTests.assertRect(path.boundingBox, CGRect(x: 0, y: 0, width: 300, height: 200))
        XCTAssertFalse(holder.point(inside: CGPoint(x: 1, y: 1), with: nil))
        XCTAssertTrue(holder.point(inside: CGPoint(x: 150, y: 100), with: nil))
    }

    /// A clip that does not cut the x axis, and cuts y from 50 to 250: on x
    /// its holder spans the surface, 0 to 390.
    @MainActor
    func test_an_unbounded_axis_takes_the_screen_s_extent() throws {
        let islands = Hand.islands()
        let field = UIView()
        let box = Hand.box(7)
        let clip = NuxieNativeIslandClip(transform: .identity, boundedX: false, boundedY: true,
                                         rect: CGRect(x: 0, y: 50, width: 0, height: 200),
                                         radii: Array(repeating: .zero, count: 4))
        islands.place([(box, field, Hand.frame(world: CGAffineTransform(translationX: 20, y: 100), clips: [clip]),
                        Hand.page)])
        let holder = try XCTUnwrap(islands.holders(for: box).first)
        IslandEdgeTests.assertRect(holder.bounds, CGRect(x: 0, y: 50, width: 390, height: 200))
        XCTAssertTrue(holder.clipsToBounds)
    }

    /// A box scaled to nothing has no area to place a field on: hidden, and
    /// nothing is reported, since the engine could place it.
    @MainActor
    func test_a_field_hides_at_zero_scale() {
        let islands = Hand.islands()
        var reports: [String] = []
        islands.report = { reports.append($0) }
        let field = UIView()
        islands.place([(Hand.box(7), field, Hand.frame(world: CGAffineTransform(a: 0, b: 0, c: 0, d: 0,
                                                                                 tx: 20, ty: 120)), Hand.page)])
        XCTAssertTrue(field.isHidden)
        XCTAssertEqual(reports, [])
    }

    /// A box the engine drew nowhere is hidden before anything else of its
    /// frame is read: it is not placeable either, and that is not reported.
    @MainActor
    func test_a_field_drawn_nowhere_is_hidden_and_not_reported() {
        let islands = Hand.islands()
        var reports: [String] = []
        islands.report = { reports.append($0) }
        let field = UIView()
        islands.place([(Hand.box(7), field, Hand.frame(visible: false, placeable: false), Hand.page)])
        XCTAssertTrue(field.isHidden)
        XCTAssertEqual(reports, [])
    }

    /// A box at world (20, 830), 44 tall, on an 844 point surface reaches
    /// past its bottom: the field is shown, at (20, 830), its bottom at 874,
    /// and the islands view, the surface's size, cuts it at 844.
    @MainActor
    func test_the_islands_are_cut_at_the_surface_s_edge() throws {
        let islands = Hand.islands()
        let field = UIView()
        let box = Hand.box(7)
        islands.place([(box, field, Hand.frame(world: CGAffineTransform(translationX: 20, y: 830)), Hand.page)])
        let wrapper = try XCTUnwrap(islands.transformWrapper(for: box))
        XCTAssertTrue(islands.clipsToBounds)
        IslandEdgeTests.assertRect(islands.bounds, CGRect(x: 0, y: 0, width: 390, height: 844))
        Hand.assertPoint(wrapper.layer.position, CGPoint(x: 20, y: 830))
        XCTAssertEqual(wrapper.layer.position.y + wrapper.bounds.height, 874, accuracy: 0.01)
        XCTAssertFalse(field.isHidden)
    }

    /// Under the round clip, the field is at (20, 30), 280 by 44, and is not
    /// focused, so no touch meets it: its middle (160, 52) goes on to the
    /// surface, as do (1, 1), outside the clip's path, and (150, 150),
    /// inside it and below the field. The focus target, which ignores
    /// focus, is the field at its middle and in its padding at (24, 34).
    ///
    /// Then the same field moves up to (20, 0), so its top right reaches
    /// into the clip's top right corner. That corner is a quarter ellipse
    /// 30 wide and 20 tall, centered at (300 - 30, 0 + 20) = (270, 20); it
    /// cuts the points with x above 270 and y below 20 for which
    /// ((x - 270) / 30)² + ((y - 20) / 20)² > 1. At (295, 4), inside the
    /// field's bounds (x 20 to 300, y 0 to 44), that is (25 / 30)² +
    /// (16 / 20)² = 0.69 + 0.64 = 1.33 > 1: cut, so nothing. At (280, 10)
    /// it is (10 / 30)² + (10 / 20)² = 0.11 + 0.25 = 0.36 < 1: inside the
    /// curve, so the field.
    @MainActor
    func test_a_touch_that_meets_no_field_reaches_the_surface() {
        let islands = Hand.islands()
        let (field, _) = IslandFieldTests.field()
        islands.place([(Hand.box(7), field, Self.roundFrame, Hand.page)])
        XCTAssertNil(islands.hitTest(CGPoint(x: 1, y: 1), with: nil))
        XCTAssertNil(islands.hitTest(CGPoint(x: 150, y: 150), with: nil))
        XCTAssertNil(islands.hitTest(CGPoint(x: 160, y: 52), with: nil), "a field that is not focused was hit")
        XCTAssertTrue(islands.focusTarget(at: CGPoint(x: 160, y: 52)) === field)
        XCTAssertTrue(islands.focusTarget(at: CGPoint(x: 24, y: 34)) === field, "the padding is not the field's")
        XCTAssertNil(islands.focusTarget(at: CGPoint(x: 150, y: 150)))

        islands.place([(Hand.box(7), field, Hand.frame(world: CGAffineTransform(translationX: 20, y: 0), clips: [
            Hand.clip(.identity, CGRect(x: 0, y: 0, width: 300, height: 200), radius: CGSize(width: 30, height: 20)),
        ]), Hand.page)])
        XCTAssertNil(islands.focusTarget(at: CGPoint(x: 295, y: 4)), "the clip's corner did not cut the field")
        XCTAssertTrue(islands.focusTarget(at: CGPoint(x: 280, y: 10)) === field, "the corner cut inside its curve")
    }

    /// A focused field, in a window, is hit in its padding: the box is at
    /// (20, 120), 280 by 44, and (24, 124) is 4 points in from its top
    /// left, outside its content (32, 132, 256, 20).
    @MainActor
    func test_a_focused_field_is_hit_in_its_padding() throws {
        let page = try TapPage()
        defer { page.close() }
        try Typing.focus(page.field)
        let hit = page.islands.hitTest(CGPoint(x: 24, y: 124), with: nil)
        XCTAssertTrue(hit?.isDescendant(of: page.field) ?? false, "the padding of the focused field was not hit: \(String(describing: hit))")
    }

    /// A hidden field and a disabled field are no focus target, at the
    /// middle of their box, (160, 142).
    @MainActor
    func test_a_hidden_or_disabled_field_is_no_focus_target() throws {
        let page = try TapPage()
        defer { page.close() }
        let middle = CGPoint(x: 160, y: 142)
        XCTAssertTrue(page.islands.focusTarget(at: middle) === page.field)
        page.field.isHidden = true
        XCTAssertNil(page.islands.focusTarget(at: middle), "a hidden field is a focus target")
        page.field.isHidden = false
        page.field.apply(look: Hand.look(disabled: true), placeholder: nil, kind: .text, face: nil)
        XCTAssertNil(page.islands.focusTarget(at: middle), "a disabled field is a focus target")
    }

    // MARK: The tap and the engine's scroll

    /// A tap recognized on the field, its touch pointer 1, focuses nothing
    /// yet. A frame that lists pointer 1 as taken by a scroll drops the
    /// tap, and the frame that then carries its lift focuses nothing.
    @MainActor
    func test_a_frame_naming_the_held_tap_s_pointer_fails_it_and_nothing_focuses() throws {
        let page = try TapPage()
        defer { page.close() }
        page.islands.tapped(pointer: 1, at: CGPoint(x: 160, y: 142))
        XCTAssertFalse(page.field.isFirstResponder, "the field was focused as the tap was recognized")
        page.islands.heard([Self.pointer(.move, 1, y: 130)], taken: [1], placed: true, forwarded: true)
        page.islands.heard([Self.pointer(.up, 1, y: 130)], taken: [], placed: true, forwarded: true)
        XCTAssertFalse(page.field.isFirstResponder, "a press a scroll took focused the field")
    }

    /// One quick flick can start the scroll and lift in the same step: a
    /// frame that carries the lift and names the pointer focuses nothing.
    @MainActor
    func test_a_lift_in_the_frame_that_names_the_pointer_focuses_nothing() throws {
        let page = try TapPage()
        defer { page.close() }
        page.islands.tapped(pointer: 1, at: CGPoint(x: 160, y: 142))
        page.islands.heard([Self.pointer(.move, 1, y: 120), Self.pointer(.up, 1, y: 120)],
                           taken: [1], placed: true, forwarded: true)
        XCTAssertFalse(page.field.isFirstResponder, "a press a scroll took focused the field")
    }

    /// A pointer a scroll took before the tap is recognized is never held,
    /// so its lift focuses nothing.
    @MainActor
    func test_a_tap_on_a_pointer_already_taken_focuses_nothing() throws {
        let page = try TapPage()
        defer { page.close() }
        page.islands.heard([Self.pointer(.move, 1, y: 130)], taken: [1], placed: true, forwarded: true)
        page.islands.tapped(pointer: 1, at: CGPoint(x: 160, y: 142))
        page.islands.heard([Self.pointer(.up, 1, y: 130)], taken: [], placed: true, forwarded: true)
        XCTAssertFalse(page.field.isFirstResponder, "a press a scroll took focused the field")
    }

    /// A tap held on the field waits through a frame that does not carry
    /// its lift. The frame that carries the lift without naming the pointer
    /// focuses the field.
    @MainActor
    func test_a_frame_with_the_lift_and_no_scroll_focuses_the_field() throws {
        let page = try TapPage()
        defer { page.close() }
        page.islands.tapped(pointer: 1, at: CGPoint(x: 160, y: 142))
        page.islands.heard([], taken: [], placed: true, forwarded: true)
        page.islands.heard([Self.pointer(.up, 2, y: 400)], taken: [], placed: true, forwarded: true)
        XCTAssertFalse(page.field.isFirstResponder, "another pointer's lift focused the field")
        page.islands.heard([Self.pointer(.up, 1, y: 142)], taken: [], placed: true, forwarded: true)
        XCTAssertTrue(page.field.isFirstResponder, "the tap's lift did not focus the field")
    }

    /// A tap whose touch went down and lifted while an earlier frame was
    /// still running reaches the islands in one frame, its down and its
    /// lift together; the tap held at its lift focuses the field.
    @MainActor
    func test_a_frame_carrying_the_tap_s_down_and_lift_focuses_the_field() throws {
        let page = try TapPage()
        defer { page.close() }
        page.islands.tapped(pointer: 1, at: CGPoint(x: 160, y: 142))
        page.islands.heard([Self.pointer(.down, 1, y: 142), Self.pointer(.up, 1, y: 142)],
                           taken: [], placed: true, forwarded: true)
        XCTAssertTrue(page.field.isFirstResponder, "the tap's lift did not focus the field")
    }

    /// A scroll took pointer 1, and its touch left with no lift heard. A
    /// new touch that goes down as pointer 1 is not taken: its tap focuses
    /// the field.
    @MainActor
    func test_a_new_touch_on_a_taken_pointer_s_id_is_not_taken() throws {
        let page = try TapPage()
        defer { page.close() }
        page.islands.heard([Self.pointer(.move, 1, y: 130)], taken: [1], placed: true, forwarded: true)
        page.islands.heard([Self.pointer(.down, 1, y: 142)], taken: [], placed: true, forwarded: true)
        page.islands.tapped(pointer: 1, at: CGPoint(x: 160, y: 142))
        page.islands.heard([Self.pointer(.up, 1, y: 142)], taken: [], placed: true, forwarded: true)
        XCTAssertTrue(page.field.isFirstResponder, "a new touch's tap on a taken id did not focus the field")
    }

    /// Two fields on the same box, (20, 120) 280 by 44: the one placed
    /// second is in front, so a touch at (160, 142) meets it; hidden, the
    /// touch meets the one behind.
    @MainActor
    func test_the_focus_target_is_the_frontmost_field() throws {
        let islands = Hand.islands()
        let window = IslandFieldTests.window(holding: islands)
        defer { window.isHidden = true }
        let (back, _) = IslandFieldTests.field()
        let (front, _) = IslandFieldTests.field()
        let frame = Hand.frame(world: CGAffineTransform(translationX: 20, y: 120))
        islands.place([(Hand.box(7), back, frame, Hand.page), (Hand.box(9), front, frame, Hand.page)])
        let middle = CGPoint(x: 160, y: 142)
        XCTAssertTrue(islands.focusTarget(at: middle) === front, "the field behind was the focus target")
        front.isHidden = true
        XCTAssertTrue(islands.focusTarget(at: middle) === back, "the field behind was not the focus target")
    }

    /// A touch's id stays its own until the frame carrying its lift has
    /// been heard: touch a goes down as 1 and lifts; b, down before that
    /// frame is heard, takes 2; once it is heard, c takes 1.
    @MainActor
    func test_a_lifted_pointer_id_waits_for_its_frame_to_be_heard() {
        let surface = PrimerMachineSurfaceView(frame: .zero)
        let (a, b, c) = (NSObject(), NSObject(), NSObject())
        XCTAssertEqual(surface.pointerID(of: ObjectIdentifier(a), as: .down), 1)
        XCTAssertEqual(surface.pointerID(of: ObjectIdentifier(a), as: .up), 1)
        XCTAssertEqual(surface.pointerID(of: ObjectIdentifier(b), as: .down), 2)
        surface.released([Self.pointer(.up, 1, y: 0)])
        XCTAssertEqual(surface.pointerID(of: ObjectIdentifier(c), as: .down), 1)
    }

    /// A cancelled touch, as when a sheet rises mid-press, ends as an
    /// exit and gives its id back the way a lift does: a goes down as 1 and
    /// is cancelled; b, down before that frame is heard, takes 2; once it
    /// is heard, c takes 1.
    @MainActor
    func test_a_cancelled_pointer_id_waits_for_its_frame_to_be_heard() {
        let surface = PrimerMachineSurfaceView(frame: .zero)
        let (a, b, c) = (NSObject(), NSObject(), NSObject())
        XCTAssertEqual(surface.pointerID(of: ObjectIdentifier(a), as: .down), 1)
        XCTAssertEqual(surface.pointerID(of: ObjectIdentifier(a), as: .exit), 1)
        XCTAssertEqual(surface.pointerID(of: ObjectIdentifier(b), as: .down), 2)
        surface.released([Self.pointer(.exit, 1, y: 0)])
        XCTAssertEqual(surface.pointerID(of: ObjectIdentifier(c), as: .down), 1)
    }

    /// A tap whose lift lands in a frame that placed no fields (no
    /// drawable, or not presented) focuses nothing, and nothing of it is
    /// kept: its pointer is forgotten as any lift's is. The next tap, its
    /// touch given the same id once the surface has freed it, lands in a
    /// frame that placed the fields and focuses the field.
    @MainActor
    func test_a_lift_in_a_frame_that_placed_nothing_focuses_nothing_and_the_next_tap_does() throws {
        let page = try TapPage()
        defer { page.close() }
        let middle = CGPoint(x: 160, y: 142)
        page.islands.tapped(pointer: 1, at: middle)
        page.islands.heard([Self.pointer(.down, 1, y: 142), Self.pointer(.up, 1, y: 142)],
                           taken: [], placed: false, forwarded: true)
        XCTAssertFalse(page.field.isFirstResponder, "a frame that placed nothing focused the field")
        page.islands.heard([], taken: [], placed: true, forwarded: true)
        XCTAssertFalse(page.field.isFirstResponder, "the tap was kept for a later frame")
        page.islands.tapped(pointer: 1, at: middle)
        page.islands.heard([Self.pointer(.down, 1, y: 142), Self.pointer(.up, 1, y: 142)],
                           taken: [], placed: true, forwarded: true)
        XCTAssertTrue(page.field.isFirstResponder, "the next tap did not focus the field")
    }

    /// A tap whose touches the page did not take, because a step played
    /// inside it ([`PrimerMachineFrame.touchesForwarded`]), focuses nothing,
    /// though its frame placed the field; the same tap in a frame whose
    /// touches reached the page focuses it.
    ///
    /// Oracle: the field's box is 280 by 44 points (content 12 + 256 + 12
    /// by 12 + 20 + 12) moved to (20, 120), so it spans x 20 to 300 and y
    /// 120 to 164, and (160, 142) is its center.
    @MainActor
    func test_a_tap_whose_touches_did_not_reach_the_page_focuses_nothing_and_the_same_tap_that_did_focuses()
        throws {
        let page = try TapPage()
        defer { page.close() }
        let middle = CGPoint(x: 160, y: 142)
        page.islands.tapped(pointer: 1, at: middle)
        page.islands.heard([Self.pointer(.down, 1, y: 142), Self.pointer(.up, 1, y: 142)],
                           taken: [], placed: true, forwarded: false)
        XCTAssertFalse(page.field.isFirstResponder, "a tap the page did not take focused the field")
        page.islands.tapped(pointer: 1, at: middle)
        page.islands.heard([Self.pointer(.down, 1, y: 142), Self.pointer(.up, 1, y: 142)],
                           taken: [], placed: true, forwarded: true)
        XCTAssertTrue(page.field.isFirstResponder, "the same tap, taken by the page, did not focus the field")
    }

    /// A frame that draws the field nowhere after its tap is recognized
    /// hides it, and the frame that then carries the tap's lift focuses
    /// nothing.
    @MainActor
    func test_a_field_hidden_before_the_tap_s_lift_is_heard_is_not_focused() throws {
        let page = try TapPage()
        defer { page.close() }
        page.islands.tapped(pointer: 1, at: CGPoint(x: 160, y: 142))
        page.islands.place([(Hand.box(7), page.field, Hand.frame(visible: false), Hand.page)])
        page.islands.heard([Self.pointer(.up, 1, y: 142)], taken: [], placed: true, forwarded: true)
        XCTAssertFalse(page.field.isFirstResponder, "a hidden field was focused")
    }

    // MARK: A tap off the focused field

    // The field's box is 280 by 44 points (content 12 + 256 + 12 by 12 +
    // 20 + 12) at (20, 120): x 20 to 300, y 120 to 164. The second field's
    // is the same box at (20, 220): y 220 to 264, its center (160, 242).
    // (160, 400) is inside the 390 by 844 islands view and 136 points
    // below the second box, so it meets no field.

    /// A tap on no field ends the focused field's editing.
    @MainActor
    func test_a_tap_off_the_focused_field_ends_its_editing() throws {
        let page = try TapPage()
        defer { page.close() }
        try Typing.focus(page.field)
        page.islands.tapped(pointer: 1, at: CGPoint(x: 160, y: 400))
        page.islands.heard([Self.pointer(.down, 1, y: 400), Self.pointer(.up, 1, y: 400)],
                           taken: [], placed: true, forwarded: true)
        XCTAssertFalse(page.field.isFirstResponder, "a tap on no field left the field focused")
    }

    /// A press off the field that a scroll took is no tap: the field keeps
    /// its editing.
    @MainActor
    func test_a_press_off_the_focused_field_a_scroll_took_keeps_its_editing() throws {
        let page = try TapPage()
        defer { page.close() }
        try Typing.focus(page.field)
        page.islands.tapped(pointer: 1, at: CGPoint(x: 160, y: 400))
        page.islands.heard([Self.pointer(.move, 1, y: 380)], taken: [1], placed: true, forwarded: true)
        page.islands.heard([Self.pointer(.up, 1, y: 380)], taken: [], placed: true, forwarded: true)
        XCTAssertTrue(page.field.isFirstResponder, "a press a scroll took ended the editing")
    }

    /// A tap on another field moves the focus to it, and the first field
    /// is not resigned on its own.
    @MainActor
    func test_a_tap_on_another_field_moves_the_focus_to_it() throws {
        let page = try TapPage(second: true)
        defer { page.close() }
        let other = try XCTUnwrap(page.other)
        try Typing.focus(page.field)
        page.islands.tapped(pointer: 1, at: CGPoint(x: 160, y: 242))
        page.islands.heard([Self.pointer(.down, 1, y: 242), Self.pointer(.up, 1, y: 242)],
                           taken: [], placed: true, forwarded: true)
        XCTAssertTrue(other.isFirstResponder, "the tapped field did not take the focus")
        XCTAssertFalse(page.field.isFirstResponder, "the first field kept the focus")
    }

    /// A tap off the field whose touches the page did not take, because a
    /// step played inside it, ends nothing.
    @MainActor
    func test_a_tap_off_the_field_the_page_did_not_take_keeps_its_editing() throws {
        let page = try TapPage()
        defer { page.close() }
        try Typing.focus(page.field)
        page.islands.tapped(pointer: 1, at: CGPoint(x: 160, y: 400))
        page.islands.heard([Self.pointer(.down, 1, y: 400), Self.pointer(.up, 1, y: 400)],
                           taken: [], placed: true, forwarded: false)
        XCTAssertTrue(page.field.isFirstResponder, "a tap the page did not take ended the editing")
    }

    /// A tap off the field from a frame that placed no fields ends nothing.
    @MainActor
    func test_a_tap_off_the_field_in_a_frame_that_placed_nothing_keeps_its_editing() throws {
        let page = try TapPage()
        defer { page.close() }
        try Typing.focus(page.field)
        page.islands.tapped(pointer: 1, at: CGPoint(x: 160, y: 400))
        page.islands.heard([Self.pointer(.down, 1, y: 400), Self.pointer(.up, 1, y: 400)],
                           taken: [], placed: false, forwarded: true)
        XCTAssertTrue(page.field.isFirstResponder, "a frame that placed nothing ended the editing")
    }

    /// The tap takes a touch off every field only while one is focused: on
    /// a page with nothing focused, such a touch is no tap of the islands'.
    @MainActor
    func test_a_touch_off_every_field_is_a_tap_only_while_one_is_focused() throws {
        let page = try TapPage()
        defer { page.close() }
        let off = CGPoint(x: 160, y: 400)
        XCTAssertTrue(page.islands.takesTap(at: CGPoint(x: 160, y: 142)), "a touch on the field is no tap")
        XCTAssertFalse(page.islands.takesTap(at: off), "a touch off every field is a tap with nothing focused")
        try Typing.focus(page.field)
        XCTAssertTrue(page.islands.takesTap(at: off), "a touch off the focused field is no tap")
    }

    /// A pointer's event at `y`, x 160.
    static func pointer(_ kind: NuxieNativePointerKind, _ id: Int32, y: Float) -> NuxieNativePointerEvent {
        NuxieNativePointerEvent(kind: kind, x: 160, y: y, pointerID: id, timestamp: 1)
    }

    /// One island whose box the engine draws but cannot place for three
    /// frames, then can: hidden three times, then shown, and reported once,
    /// naming the presentation and the box. A second page's islands, the
    /// same box of another presentation given the same frames, report it
    /// once more.
    @MainActor
    func test_an_unplaceable_field_is_hidden_and_reported_once() {
        var reports: [String] = []
        let box = Hand.box(7)
        let frames = [
            Hand.frame(placeable: false), Hand.frame(placeable: false), Hand.frame(placeable: false),
            Hand.frame(world: CGAffineTransform(translationX: 20, y: 120)),
        ]
        for (index, shown) in [PrimerMachineShown(journey: 1, instance: 2),
                               PrimerMachineShown(journey: 1, instance: 3)].enumerated() {
            let islands = Hand.islands()
            islands.report = { reports.append($0) }
            let field = UIView()
            var hidden: [Bool] = []
            for frame in frames {
                islands.place([(box, field, frame, shown)])
                hidden.append(field.isHidden)
            }
            XCTAssertEqual(hidden, [true, true, true, false])
            XCTAssertEqual(reports.count, index + 1, "\(reports)")
        }
        XCTAssertEqual(reports, ["machine.island.unplaced 1.2 7", "machine.island.unplaced 1.3 7"])
    }

    /// A page's islands hold its own field and a field of a row drawn
    /// inside it, presentation 1.4. The row's box the engine cannot place
    /// is reported once, naming the row, not the page; the page's own field
    /// is placed and nothing is reported for it.
    ///
    /// Oracle: the report's form, `machine.island.unplaced
    /// <journey>.<instance> <path>`, names the presentation the island
    /// belongs to; a box with no path is its local id alone.
    @MainActor
    func test_an_unplaceable_field_of_a_row_is_reported_with_the_row() {
        var reports: [String] = []
        let islands = Hand.islands()
        islands.report = { reports.append($0) }
        let row = PrimerMachineShown(journey: 1, instance: 4)
        let own = UIView()
        let rows = UIView()
        for _ in 0..<2 {
            islands.place([
                (Hand.box(7), own, Hand.frame(world: CGAffineTransform(translationX: 20, y: 120)), Hand.page),
                (Hand.box(9), rows, Hand.frame(placeable: false), row),
            ])
        }
        XCTAssertFalse(own.isHidden)
        XCTAssertTrue(rows.isHidden)
        XCTAssertEqual(reports, ["machine.island.unplaced 1.4 9"])
    }

    // MARK: Double-tap on unfocused field (UNIV-7536)

    /// UNIV-7536 (Case A): First tap on an unfocused field lands in frame 1 and
    /// places a caret; a rapid second tap on the now-focused field within the
    /// double-tap window and distance selects the word under the tap.
    @MainActor
    func test_double_tap_on_unfocused_field_selects_word_on_focused_follow_up() throws {
        let page = try TapPage()
        defer { page.close() }
        var clock: TimeInterval = 100.0
        page.islands.now = { clock }
        page.field.write("hello world again")
        page.window.layoutIfNeeded()

        // Field is at (20, 120) with 12pt content inset; x = 20 + 12 + 56.1 = 88.1 hits "world" (6..<11).
        let tapPoint = CGPoint(x: 88.1, y: 142)
        page.islands.tapped(pointer: 1, at: tapPoint)
        page.islands.heard([Self.pointer(.down, 1, y: 142), Self.pointer(.up, 1, y: 142)],
                           taken: [], placed: true, forwarded: true)
        XCTAssertTrue(page.field.isFirstResponder)
        let firstSelection = try XCTUnwrap(Typing.selection(in: page.field))
        XCTAssertEqual(firstSelection.0, firstSelection.1, "single tap must place a caret, not select a word")

        clock += 0.15
        XCTAssertTrue(page.islands.focusedTap(at: CGPoint(x: tapPoint.x + 2, y: tapPoint.y)))
        let secondSelection = try XCTUnwrap(Typing.selection(in: page.field))
        XCTAssertEqual(secondSelection.0, 6)
        XCTAssertEqual(secondSelection.1, 11)
        // A third tap does not re-consume the grant.
        clock += 0.10
        XCTAssertFalse(page.islands.focusedTap(at: tapPoint))
    }

    /// UNIV-7536 (Case B): Both taps arrive on the surface before the first
    /// tap's frame lands (pointer 1 and pointer 2 processed in order): the
    /// field focuses and selects the word under the second tap.
    @MainActor
    func test_double_tap_on_unfocused_field_selects_word_when_second_tap_precedes_first_frame() throws {
        let page = try TapPage()
        defer { page.close() }
        var clock: TimeInterval = 200.0
        page.islands.now = { clock }
        page.field.write("hello world again")
        page.window.layoutIfNeeded()

        let tapPoint = CGPoint(x: 88.1, y: 142)
        page.islands.tapped(pointer: 1, at: tapPoint)
        clock += 0.12
        page.islands.tapped(pointer: 2, at: CGPoint(x: tapPoint.x + 3, y: tapPoint.y))

        page.islands.heard([
            Self.pointer(.down, 1, y: 142), Self.pointer(.up, 1, y: 142),
            Self.pointer(.down, 2, y: 142), Self.pointer(.up, 2, y: 142),
        ], taken: [], placed: true, forwarded: true)

        XCTAssertTrue(page.field.isFirstResponder)
        let selection = try XCTUnwrap(Typing.selection(in: page.field))
        XCTAssertEqual(selection.0, 6)
        XCTAssertEqual(selection.1, 11)
    }

    /// UNIV-7536: Slow taps (> doubleTapInterval) and distant taps (> doubleTapMaxDistance)
    /// do NOT select a word.
    @MainActor
    func test_slow_or_distant_second_tap_does_not_select_word() throws {
        let page = try TapPage()
        defer { page.close() }
        var clock: TimeInterval = 300.0
        page.islands.now = { clock }
        page.field.write("hello world again")
        page.window.layoutIfNeeded()

        let tapPoint = CGPoint(x: 88.1, y: 142)
        // Slow second tap: elapsed 0.50s > 0.35s.
        page.islands.tapped(pointer: 1, at: tapPoint)
        page.islands.heard([Self.pointer(.down, 1, y: 142), Self.pointer(.up, 1, y: 142)],
                           taken: [], placed: true, forwarded: true)
        clock += 0.50
        XCTAssertFalse(page.islands.focusedTap(at: tapPoint))
        let slowSelection = try XCTUnwrap(Typing.selection(in: page.field))
        XCTAssertEqual(slowSelection.0, slowSelection.1, "slow second tap must not select a word")

        // Distant second tap: 60pt away > 45pt within 0.10s.
        page.field.resignFirstResponder()
        clock += 1.0
        page.islands.tapped(pointer: 2, at: tapPoint)
        page.islands.heard([Self.pointer(.down, 2, y: 142), Self.pointer(.up, 2, y: 142)],
                           taken: [], placed: true, forwarded: true)
        clock += 0.10
        XCTAssertFalse(page.islands.focusedTap(at: CGPoint(x: tapPoint.x + 60, y: tapPoint.y)))
        let farSelection = try XCTUnwrap(Typing.selection(in: page.field))
        XCTAssertEqual(farSelection.0, farSelection.1, "distant second tap must not select a word")
    }

    /// UNIV-7536: If a second tap begins inside the 0.35s window but lifts
    /// after the window expires, `PrimerMachineFollowUpTap` fails explicitly in
    /// `touchesEnded` instead of transitioning to `.ended` and swallowing the tap.
    @MainActor
    func test_follow_up_tap_fails_when_window_expires_before_touch_up() throws {
        let page = try TapPage()
        defer { page.close() }
        var clock: TimeInterval = 400.0
        page.islands.now = { clock }
        page.field.write("hello world again")
        page.window.layoutIfNeeded()

        let tapPoint = CGPoint(x: 88.1, y: 142)
        page.islands.tapped(pointer: 1, at: tapPoint)
        page.islands.heard([Self.pointer(.down, 1, y: 142), Self.pointer(.up, 1, y: 142)],
                           taken: [], placed: true, forwarded: true)
        let followUp = try XCTUnwrap(page.islands.followUpTap)
        var requestedStates: [UIGestureRecognizer.State] = []
        followUp.onStateChange = { requestedStates.append($0) }
        defer { followUp.onStateChange = nil }

        clock += 0.30
        XCTAssertTrue(followUp.stillValid?(tapPoint) ?? false)

        // Window expires before touch-up: recognizer must fail rather than swallow the tap.
        // On iOS 27+, UIKit immediately resets `.failed` back to `.possible` outside active
        // touch tracking, so verify the explicit `.failed` state transition directly.
        clock += 0.10
        XCTAssertFalse(followUp.stillValid?(tapPoint) ?? true)
        followUp.touchesEnded([], with: UIEvent())
        XCTAssertEqual(requestedStates.first, .failed)
        XCTAssertFalse(requestedStates.contains(.ended))
        XCTAssertTrue(
            followUp.state == .failed || followUp.state == .possible,
            "expected .failed or post-reset .possible, got \(followUp.state.rawValue)"
        )
        let selection = try XCTUnwrap(Typing.selection(in: page.field))
        XCTAssertEqual(selection.0, selection.1, "expired follow-up tap must not select a word")
    }

    /// UNIV-7536: `shouldBeRequiredToFailBy` matches non-`UITapGestureRecognizer`
    /// text tap recognizers (such as UIKit's `UITextMultiTapRecognizer`), excludes
    /// pan/long-press/pinch/swipe recognizers, and skips secure password fields.
    @MainActor
    func test_follow_up_tap_gates_custom_text_tap_recognizers_and_skips_secure_fields() throws {
        final class FakeTextMultiTapRecognizer: UIGestureRecognizer {}

        let page = try TapPage()
        defer { page.close() }
        var clock: TimeInterval = 450.0
        page.islands.now = { clock }
        page.field.write("hello world again")
        page.window.layoutIfNeeded()

        let multiTap = FakeTextMultiTapRecognizer()
        let pan = UIPanGestureRecognizer()
        let longPress = UILongPressGestureRecognizer()
        let pinch = UIPinchGestureRecognizer()
        let swipe = UISwipeGestureRecognizer()
        page.field.addGestureRecognizer(multiTap)
        page.field.addGestureRecognizer(pan)
        page.field.addGestureRecognizer(longPress)
        page.field.addGestureRecognizer(pinch)
        page.field.addGestureRecognizer(swipe)

        let tapPoint = CGPoint(x: 88.1, y: 142)
        page.islands.tapped(pointer: 1, at: tapPoint)
        page.islands.heard([Self.pointer(.down, 1, y: 142), Self.pointer(.up, 1, y: 142)],
                           taken: [], placed: true, forwarded: true)
        let followUp = try XCTUnwrap(page.islands.followUpTap)

        clock += 0.10
        XCTAssertTrue(page.islands.gestureRecognizer(followUp, shouldBeRequiredToFailBy: multiTap))
        XCTAssertFalse(page.islands.gestureRecognizer(followUp, shouldBeRequiredToFailBy: pan))
        XCTAssertFalse(page.islands.gestureRecognizer(followUp, shouldBeRequiredToFailBy: longPress))
        XCTAssertFalse(page.islands.gestureRecognizer(followUp, shouldBeRequiredToFailBy: pinch))
        XCTAssertFalse(page.islands.gestureRecognizer(followUp, shouldBeRequiredToFailBy: swipe))

        // Secure password fields never record a focus grant or gate UIKit recognizers.
        page.field.resignFirstResponder()
        page.field.apply(look: Hand.look(obscured: true), placeholder: nil, kind: .password, face: nil)
        clock += 1.0
        page.islands.tapped(pointer: 2, at: tapPoint)
        page.islands.heard([Self.pointer(.down, 2, y: 142), Self.pointer(.up, 2, y: 142)],
                           taken: [], placed: true, forwarded: true)
        XCTAssertTrue(page.field.isFirstResponder)
        clock += 0.10
        XCTAssertFalse(page.islands.gestureRecognizer(followUp, shouldBeRequiredToFailBy: multiTap))
        XCTAssertFalse(page.islands.focusedTap(at: tapPoint))
    }

    /// UNIV-7536: Focus -> resign (Return/Done/cover/programmatic) -> single tap
    /// within 0.35s is a fresh single tap that places a caret, not a word-selecting
    /// double-tap.
    @MainActor
    func test_single_tap_after_resign_within_double_tap_window_places_caret_not_word_selection() throws {
        let page = try TapPage()
        defer { page.close() }
        var clock: TimeInterval = 500.0
        page.islands.now = { clock }
        page.field.write("hello world again")
        page.window.layoutIfNeeded()

        let tapPoint = CGPoint(x: 88.1, y: 142)
        page.islands.tapped(pointer: 1, at: tapPoint)
        page.islands.heard([Self.pointer(.down, 1, y: 142), Self.pointer(.up, 1, y: 142)],
                           taken: [], placed: true, forwarded: true)
        XCTAssertTrue(page.field.isFirstResponder)

        // Resign focus before the 0.35s double-tap window expires.
        page.field.resignFirstResponder()
        XCTAssertFalse(page.field.isFirstResponder)

        // A fresh tap within 0.35s must focus with a collapsed caret, not select "world".
        clock += 0.15
        page.islands.tapped(pointer: 2, at: tapPoint)
        page.islands.heard([Self.pointer(.down, 2, y: 142), Self.pointer(.up, 2, y: 142)],
                           taken: [], placed: true, forwarded: true)
        XCTAssertTrue(page.field.isFirstResponder)
        let selection = try XCTUnwrap(Typing.selection(in: page.field))
        XCTAssertEqual(selection.0, selection.1, "single tap after resign must place a caret, not select a word")
    }

    // MARK: Structured island.unplaced event (UNIV-7301)

    /// UNIV-7301: An unplaceable island emits both the warning report and the
    /// structured `onUnplaced` event once per `(shown, box)`, resets for a new
    /// showing on the same islands view, never leaks field text, and keeps
    /// sibling placeable islands intact.
    @MainActor
    func test_unplaceable_field_emits_structured_event_once_per_showing_and_never_leaks_text() {
        let islands = Hand.islands()
        var logs: [String] = []
        var events: [PrimerMachineUnplacedIsland] = []
        islands.report = { logs.append($0) }
        islands.onUnplaced = { events.append($0) }

        let (secretField, _) = IslandFieldTests.field(text: "super-secret-password-999")
        let (siblingField, _) = IslandFieldTests.field(text: "visible")
        let box = Hand.box(7)
        let siblingBox = Hand.box(9)
        let firstShowing = PrimerMachineShown(journey: 2, instance: 1)
        let secondShowing = PrimerMachineShown(journey: 2, instance: 2)

        for _ in 0..<3 {
            islands.place([
                (box, secretField, Hand.frame(placeable: false), firstShowing),
                (siblingBox, siblingField, Hand.frame(world: CGAffineTransform(translationX: 20, y: 220)), firstShowing),
            ])
        }
        XCTAssertEqual(events, [PrimerMachineUnplacedIsland(shown: firstShowing, box: box, path: "7")])
        XCTAssertEqual(logs, ["machine.island.unplaced 2.1 7"])
        XCTAssertTrue(secretField.isHidden)
        XCTAssertFalse(siblingField.isHidden)

        // New showing resets deduplication on the same islands view.
        islands.place([(box, secretField, Hand.frame(placeable: false), secondShowing)])
        XCTAssertEqual(events, [
            PrimerMachineUnplacedIsland(shown: firstShowing, box: box, path: "7"),
            PrimerMachineUnplacedIsland(shown: secondShowing, box: box, path: "7"),
        ])
        XCTAssertEqual(logs, ["machine.island.unplaced 2.1 7", "machine.island.unplaced 2.2 7"])
        XCTAssertFalse(logs.joined().contains("super-secret-password-999"))
        XCTAssertFalse("\(events)".contains("super-secret-password-999"))
    }

    // MARK: PrimerMachineIslandView direct-interaction protocol (Wave 3 prep)

    /// Direct-interaction island views (`requiresFirstResponderForHitTest == false`)
    /// are hit directly without becoming first responder while reachable, still
    /// respect `reach()`, and receive content insets on placement.
    @MainActor
    func test_direct_interaction_island_view_is_hit_without_first_responder_and_receives_content_inset() {
        final class DirectControlIsland: UIButton, PrimerMachineIslandView {
            var requiresFirstResponderForHitTest: Bool { false }
            private(set) var appliedInset: UIEdgeInsets = .zero
            private(set) var focusPolicy: PrimerMachineFieldFocus = .open

            func applyContentInset(_ insets: UIEdgeInsets) {
                appliedInset = insets
            }

            func takeFocusPolicy(_ focus: PrimerMachineFieldFocus) {
                focusPolicy = focus
            }
        }

        let islands = Hand.islands()
        let control = DirectControlIsland(frame: .zero)
        let box = Hand.box(11)
        islands.place([(box, control, Hand.frame(world: CGAffineTransform(translationX: 20, y: 120),
                                                 content: CGRect(x: 8, y: 6, width: 200, height: 32)), Hand.page)])

        XCTAssertEqual(control.appliedInset, UIEdgeInsets(top: 6, left: 8, bottom: 6, right: 8))
        XCTAssertFalse(control.isFirstResponder)
        XCTAssertTrue(islands.hitTest(CGPoint(x: 100, y: 140), with: nil) === control)

        var reachable = false
        islands.reach = { reachable }
        XCTAssertNil(islands.hitTest(CGPoint(x: 100, y: 140), with: nil))
        reachable = true
        XCTAssertTrue(islands.hitTest(CGPoint(x: 100, y: 140), with: nil) === control)
    }

    /// Disabled direct-interaction `UIControl`s pass hits through to the surface,
    /// and an overlapping unfocused text field falls through to an enabled
    /// direct-interaction control beneath it until the field becomes focused.
    @MainActor
    func test_disabled_direct_control_passes_through_and_unfocused_field_falls_through_to_lower_control() throws {
        final class DirectControlIsland: UIButton, PrimerMachineIslandView {
            var requiresFirstResponderForHitTest: Bool { false }
            func applyContentInset(_ insets: UIEdgeInsets) {}
            func takeFocusPolicy(_ focus: PrimerMachineFieldFocus) {}
        }

        let islands = Hand.islands()
        let window = IslandFieldTests.window(holding: islands)
        defer { window.isHidden = true }

        let control = DirectControlIsland(frame: .zero)
        let (field, _) = IslandFieldTests.field(text: "overlap")
        let frame = Hand.frame(world: CGAffineTransform(translationX: 20, y: 120))
        let hitPoint = CGPoint(x: 100, y: 140)

        // 1. Disabled direct-interaction UIControl passes hit-testing through to the surface.
        control.isEnabled = false
        islands.place([(Hand.box(11), control, frame, Hand.page)])
        XCTAssertNil(islands.hitTest(hitPoint, with: nil), "disabled direct control must not swallow touches")

        // 2. Enabled direct-interaction control below an unfocused text field still receives hits.
        control.isEnabled = true
        islands.place([
            (Hand.box(11), control, frame, Hand.page),
            (Hand.box(12), field, frame, Hand.page),
        ])
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertTrue(islands.hitTest(hitPoint, with: nil) === control,
                      "unfocused overlapping field must fall through to lower enabled direct control")

        // 3. Once focused, the frontmost text field takes hits ahead of the lower control.
        try Typing.focus(field)
        defer { field.resignFirstResponder() }
        let hit = islands.hitTest(hitPoint, with: nil)
        XCTAssertTrue(hit?.isDescendant(of: field) ?? false,
                      "focused frontmost field must receive hits ahead of lower control")
    }

    // MARK: Helpers

    /// One clip, identity, over (0, 0, 300, 200), each corner 30 wide and
    /// 20 tall, and a field at world (20, 30) with its content at (12, 12),
    /// 256 by 20.
    static let roundFrame = Hand.frame(world: CGAffineTransform(translationX: 20, y: 30), clips: [
        Hand.clip(.identity, CGRect(x: 0, y: 0, width: 300, height: 200), radius: CGSize(width: 30, height: 20)),
    ])

    private static func assertClipIsTheScroll(_ clips: [NuxieNativeIslandClip],
                                              file: StaticString = #filePath, line: UInt = #line) {
        IslandEdgeTests.assertClips(clips, [IslandEdgeTests.scrollClip], file: file, line: line)
    }
}

// MARK: - Shared helpers for the island suites

/// Islands, frames, looks and reads built by hand.
enum Hand {
    /// A box with no path, its field the next local id.
    static func box(_ localID: Int) -> NuxieNativeSceneObject {
        NuxieNativeSceneObject(localID: localID, path: [], rowKeys: [])
    }

    /// An island over `box(localID)` of `kind`.
    static func island(_ localID: Int = 7, kind: PrimerMachineFieldKind = .text) -> PrimerMachineIsland {
        PrimerMachineIsland(box: box(localID), field: box(localID + 1), placeholder: nil, kind: kind)
    }

    /// The presentation hand-built islands belong to: a page's bottom
    /// entry.
    static let page = PrimerMachineShown(journey: 1, instance: 1)

    /// An islands view at a phone's 390 by 844 points.
    @MainActor
    static func islands() -> PrimerMachineIslandsView {
        let view = PrimerMachineIslandsView()
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        return view
    }

    /// The turn of `test_a_turned_field_is_placed_with_its_turn`: 30
    /// degrees, at (100, 200).
    static let turned = CGAffineTransform(a: 0.8660254, b: 0.5, c: -0.5, d: 0.8660254, tx: 100, ty: 200)
    static let turnedContent = CGRect(x: 13, y: 9, width: 187, height: 35)

    /// A frame for a box placed by `world`, its content box `content` (an
    /// input 280 by 44 with padding 12 by default), under `clips`.
    static func frame(world: CGAffineTransform = .identity,
                      content: CGRect = CGRect(x: 12, y: 12, width: 256, height: 20),
                      clips: [NuxieNativeIslandClip] = [], visible: Bool = true, opacity: Float = 1,
                      placeable: Bool = true) -> NuxieNativeIslandFrame {
        NuxieNativeIslandFrame(renderRevision: 1, worldTransform: world,
                               frame: CGRect(x: 0, y: 0, width: content.maxX + content.minX,
                                             height: content.maxY + content.minY),
                               content: content, visible: visible, opacity: opacity, clips: placeable ? clips : [],
                               placeable: placeable)
    }

    /// A clip bounded on both axes, with every corner `radius`.
    static func clip(_ transform: CGAffineTransform, _ rect: CGRect, radius: CGSize = .zero) -> NuxieNativeIslandClip {
        NuxieNativeIslandClip(transform: transform, boundedX: true, boundedY: true, rect: rect,
                              radii: Array(repeating: radius, count: 4))
    }

    /// A look with the system font at 17, black text, left aligned, no
    /// placeholder and no limit, unless given.
    static func look(fontAsset: UInt32 = UInt32.max, fontSize: Float = 17, letterSpacing: Float = 0,
                     color: UInt32 = 0xff00_0000, hasPlaceholder: Bool = false, placeholderColor: UInt32 = 0,
                     align: UInt32 = 0, obscured: Bool = false, maxCharacters: UInt32 = 0,
                     disabled: Bool = false) -> NuxieNativeTextFieldLook {
        NuxieNativeTextFieldLook(renderRevision: 1, fontAsset: fontAsset, fontFromHost: false, fontSize: fontSize,
                                 hasWeight: false, weight: 0, letterSpacing: letterSpacing, color: color,
                                 hasPlaceholder: hasPlaceholder, placeholderColor: placeholderColor, align: align,
                                 obscured: obscured, maxCharacters: maxCharacters, disabled: disabled,
                                 valueLength: 0, placeholderLength: 0)
    }

    /// One island's read: `island` of `shown`, whose fields may hold the
    /// focus as `focus` says (a page at rest unless given), placed by
    /// `frame`, in `look`, holding `text`.
    static func read(_ island: PrimerMachineIsland = Hand.island(), of shown: PrimerMachineShown = Hand.page,
                     focus: PrimerMachineFieldFocus = .open, frame: NuxieNativeIslandFrame,
                     look: NuxieNativeTextFieldLook = Hand.look(), text: String = "") -> PrimerMachineIslandRead {
        PrimerMachineIslandRead(shown: shown, focus: focus, island: island, frame: frame, look: look, text: text,
                               placeholder: nil)
    }

    static func assertPoint(_ actual: CGPoint, _ expected: CGPoint, file: StaticString = #filePath,
                            line: UInt = #line) {
        XCTAssertEqual(actual.x, expected.x, accuracy: 0.01, "\(actual) is not \(expected)", file: file, line: line)
        XCTAssertEqual(actual.y, expected.y, accuracy: 0.01, "\(actual) is not \(expected)", file: file, line: line)
    }
}

/// An islands view in a window at a phone's size, with one platform field
/// placed on a box at (20, 120), 280 by 44, its content (12, 12, 256, 20).
@MainActor
final class TapPage {
    let window: UIWindow
    let islands: PrimerMachineIslandsView
    let field: PrimerMachineIslandField
    /// With `second`, another field, box 8, on the same box at (20, 220).
    let other: PrimerMachineIslandField?

    init(second: Bool = false) throws {
        islands = Hand.islands()
        window = IslandFieldTests.window(holding: islands)
        (field, _) = IslandFieldTests.field()
        var placing: [(box: NuxieNativeSceneObject, field: UIView, frame: NuxieNativeIslandFrame,
                       shown: PrimerMachineShown)] = [
            (Hand.box(7), field, Hand.frame(world: CGAffineTransform(translationX: 20, y: 120)), Hand.page),
        ]
        if second {
            let (other, _) = IslandFieldTests.field()
            placing.append((Hand.box(8), other, Hand.frame(world: CGAffineTransform(translationX: 20, y: 220)),
                            Hand.page))
            self.other = other
        } else {
            other = nil
        }
        islands.place(placing)
        window.layoutIfNeeded()
    }

    func close() {
        field.resignFirstResponder()
        other?.resignFirstResponder()
        window.isHidden = true
    }
}

/// One run of a fixture folder's plan on an edge with no window, as
/// `IslandEdgeTests` runs one: the stand-in store, no files but the
/// sources, and a clock moved by hand.
final class FieldRun: @unchecked Sendable {
    let owner = CounterOwner()
    let edge: PrimerMachineEdge
    private(set) var now: Int64 = 1_000

    init(folder: String) throws {
        let owner = self.owner
        edge = try PrimerMachineEdge(plan: FieldFolder.plan(folder), store: PrimerMachineStandInStore(),
                                    bytes: NoFolderFiles(), onReport: { owner.heard($0) })
    }

    func advance() -> Int64 {
        now += 1000
        return now
    }

    /// Start on "opened", with the environment saying the app places its
    /// own fields when `platformControls`, lay the presented page out at
    /// 390 by 844 points, and run its first frame.
    func begin(platformControls: Bool = false) async throws -> PrimerMachineFrame {
        if platformControls {
            var environment = PrimerMachineEnvironment(dark: false, textSize: 17)
            environment.platformControls = true
            await edge.environment(environment, now: now)
        }
        await edge.start(event: "opened", now: now)
        let screen = try await player()
        try await screen.setLayoutSize(width: 390, height: 844)
        _ = try await screen.resize(pixelWidth: 780, pixelHeight: 1688)
        return try await frame()
    }

    /// One frame with no touch. It must not fault.
    func frame() async throws -> PrimerMachineFrame {
        let frame = await edge.frame(elapsedSeconds: IslandEdgeTests.tick, now: advance())
        let fault = await edge.fault
        XCTAssertNil(fault, "the frame faulted")
        return frame
    }

    func shown() async throws -> PrimerMachineShown {
        let shown = await edge.shown
        return try XCTUnwrap(shown, "nothing is presented")
    }

    func presented() async throws -> PrimerMachinePresented {
        let stack = await edge.stack
        return try XCTUnwrap(stack.last, "nothing is presented")
    }

    func player() async throws -> NuxieNativeRuntime {
        let screen = await edge.screen()
        return try XCTUnwrap(screen, "nothing is presented")
    }

    /// The person's acts the edge sent for `shown`, in order.
    func controls(on shown: PrimerMachineShown) async -> [PrimerMachineControlEvent] {
        await edge.log.compactMap { entry -> PrimerMachineControlEvent? in
            if case .control(let on, let event) = entry, on == shown { return event }
            return nil
        }
    }

    func close() async throws {
        try await edge.close()
    }
}

/// A fixture folder the test bundle carries, with its `main.pr` as the
/// plan's one source file.
enum FieldFolder {
    private final class Anchor {}

    static func url(_ folder: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Anchor.self).url(forResource: folder, withExtension: nil),
                      "the test bundle carries \(folder)/")
    }

    static func plan(_ folder: String) throws -> PrimerMachinePlanSource {
        let text = try String(contentsOf: url(folder).appendingPathComponent("main.pr"), encoding: .utf8)
        return PrimerMachinePlanSource(files: [PrimerMachineSourceFile(path: "main.pr", text: text)],
                                      assets: [], root: "main", app: "app", experience: "typing", version: 1)
    }
}
#endif
