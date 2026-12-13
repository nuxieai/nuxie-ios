#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import XCTest
import PrimerMachine
import NuxieRuntime

/// `move` rows that carry one living instance of a `transferable`
/// component, on a simulator with no window, over `Fixtures/carry-stack`: a
/// family plan. `welcome`, a cover, whose "See family plans" fades `plans`
/// in over it (the two share no `id`); `plans`, `checkout` and `confirmed`,
/// `move` rows that each use the `transferable` Progress, as `progress`,
/// and the `transferable` Family, as `family`. Family holds its own count
/// of people, 2 to start, which "Add a person" raises by one, and the
/// family's name, typed in its "Family name" field once "Name your family"
/// shows it. Checkout's "Back" goes back to plans, its "Start free trial"
/// puts `confirmed` in its place, and its "Add a promo code" moves in
/// `code`, which uses Family too, but whose promo line checkout also names
/// is collapsed to no height, so the engine refuses the step between the
/// two at take-off; its "Apply" goes back.
///
/// The oracle for the order of the calls is the header's (`primer_machine.h`,
/// ROWS INSIDE A PAGE, and `primer_machine_scene_row_begun`): right after the
/// engine accepts the begin of a `move` step, the host says the step began,
/// for the arriving row forward and for the leaving row on Back, and never
/// after a refused begin. With Reduce Motion on, a step that carries is the
/// plain fade, and before it, in one round, the step between the two rows
/// is begun, said to have begun and ended. The counts are taps counted by
/// hand from Family's starting 2 (`pages.pr`).
///
/// The frame clock moves one sixtieth of a second a frame, as the engine
/// does, so the watchdog reads the time the step plays in.
final class CarryStackEdgeTests: XCTestCase {
    // Oracle for the words: `Fixtures/carry-stack/pages.pr` as written.
    private static let plansHeading = "Choose your family plan"
    private static let checkoutHeading = "Review your plan"
    private static let codeHeading = "A code for your family plan"
    private static let confirmedHeading = "You're all set"
    /// The family's name the checks type.
    private static let typedName = "The Okafors"

    /// The words Family shows for `count` people.
    private static func people(_ count: Int) -> String {
        "\(count) people"
    }

    /// A carry forward and back, call by call: each way is said to have
    /// begun exactly once, for Checkout, right after the step between the
    /// two rows began, and before anything else is called.
    ///
    /// Oracle: the header's move forward and move back, which call
    /// `primer_machine_scene_row_begun` once, for the arriving row forward and
    /// the leaving row back, right after the begin is accepted.
    func testACarryIsSaidToBeginOnceEachWay() async throws {
        let run = try Fades(folder: "carry-stack")
        do {
            let (page, plans) = try await toPlans(run)

            var written = await run.edge.log.count
            _ = try await run.tap("Continue", on: page)
            let checkout = try await run.top()
            _ = try await run.untilStill(page)
            var since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(checkout, .entering, held: true), .rowStepBetweenBegan(from: plans, to: checkout),
                .rowBegun(checkout), .rowPhase(checkout, .idle, held: true),
                .rowStepBetweenEnded(from: plans, to: checkout, watchdog: false),
                .rowAsleep(plans, true),
            ])
            XCTAssertEqual(since.filter { if case .rowBegun = $0 { true } else { false } }.count, 1,
                           "the carry forward was not said to begin exactly once: \(since)")

            written = await run.edge.log.count
            _ = try await run.tap("Back", on: page)
            _ = try await run.untilStill(page)
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowAsleep(plans, false), .rowPhase(checkout, .exiting, held: true),
                .rowStepBetweenBegan(from: checkout, to: plans), .rowBegun(checkout),
                .rowStepBetweenEnded(from: checkout, to: plans, watchdog: false), .rowLeft(checkout),
            ])
            XCTAssertEqual(since.filter { if case .rowBegun = $0 { true } else { false } }.count, 1,
                           "the carry back was not said to begin exactly once: \(since)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// One Family the whole way: the count added on Plans is on Checkout,
    /// the one added on Checkout is on Plans again after Back, and Start
    /// free trial carries it into Confirmed, where it keeps counting. The
    /// replace is said to have begun once, for Confirmed.
    ///
    /// Oracle: the taps counted by hand from Family's starting 2
    /// (`pages.pr`); the header's replace inside a page, one forward step
    /// from the replaced row.
    func testTheFamilyKeepsItsCountForwardBackAndOnTheReplace() async throws {
        let run = try Fades(folder: "carry-stack")
        do {
            let (page, _) = try await toPlans(run)
            var shown = try await run.read(page, name: "plans")
            XCTAssertTrue(shown.contains(Self.people(2)), "Family does not start at 2: \(shown)")
            _ = try await run.tap("Add a person", on: page)
            shown = try await run.read(page, name: "plans-3")
            XCTAssertTrue(shown.contains(Self.people(3)), "Add a person did not count: \(shown)")

            _ = try await run.tap("Continue", on: page)
            let checkout = try await run.top()
            _ = try await run.untilStill(page)
            shown = try await run.read(page, name: "checkout-3")
            XCTAssertTrue(shown.contains(Self.checkoutHeading), "Checkout is not read: \(shown)")
            XCTAssertTrue(shown.contains(Self.people(3)), "the count did not go with Family: \(shown)")
            _ = try await run.tap("Add a person", on: page)
            shown = try await run.read(page, name: "checkout-4")
            XCTAssertTrue(shown.contains(Self.people(4)), "the carried Family does not count on Checkout: \(shown)")

            _ = try await run.tap("Back", on: page)
            _ = try await run.untilStill(page)
            shown = try await run.read(page, name: "plans-4")
            XCTAssertTrue(shown.contains(Self.plansHeading), "Plans is not read again: \(shown)")
            XCTAssertTrue(shown.contains(Self.people(4)), "the count did not come back with Family: \(shown)")

            _ = try await run.tap("Continue", on: page)
            _ = try await run.untilStill(page)
            let written = await run.edge.log.count
            _ = try await run.tap("Start free trial", on: page)
            let confirmed = try await run.top()
            XCTAssertNotEqual(confirmed, checkout)
            _ = try await run.untilStill(page)
            let stack = await run.edge.stack
            XCTAssertEqual(stack.map(\.route), ["welcome", "plans", "confirmed"], "the replaced row is still shown")
            let since = await run.rowCalls(since: written)
            XCTAssertEqual(since.filter { if case .rowBegun = $0 { true } else { false } }, [.rowBegun(confirmed)],
                           "the replace was not said to begin once, for Confirmed: \(since)")
            shown = try await run.read(page, name: "confirmed-4")
            XCTAssertTrue(shown.contains(Self.confirmedHeading), "Confirmed is not read: \(shown)")
            XCTAssertTrue(shown.contains(Self.people(4)), "the replace did not carry Family: \(shown)")
            _ = try await run.tap("Add a person", on: page)
            shown = try await run.read(page, name: "confirmed-5")
            XCTAssertTrue(shown.contains(Self.people(5)), "the carried Family does not count on Confirmed: \(shown)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// With Reduce Motion told before the start, the carry lands in the
    /// tap's own frame, both ways: the step between Plans and Checkout is
    /// begun, said to have begun and ended in that frame, nothing flying,
    /// and only then does the plain fade begin, on Checkout forward and on
    /// Plans back. Checkout arrives showing the count added on Plans, and
    /// Plans the one added on Checkout.
    ///
    /// The family's name is typed on Plans first. From the tap's frame, the
    /// one whose round mounts Checkout, the field the carry brought is
    /// Checkout's, the top of the page, and every frame of the fade reads it
    /// alone: Plans, beneath, has no field. On Back, Checkout has no field
    /// from the tap's frame, and Plans none while Checkout is drawn over
    /// it, until the frame that tells Checkout it left, which reads Plans'
    /// field with the name. The fresh Family the row beneath shows during
    /// the fade is the accepted behavior of UNIV-7593 and is not read.
    ///
    /// Oracle: the header's Reduce Motion order for a step that carries (in
    /// one round: begin the step between the two rows as a move does, call
    /// `primer_machine_scene_row_begun`, end the step, then play the fade on a
    /// row step); ISLANDS and `primer_machine_scene_row_begun` (a carried
    /// field's island is read through the use it went into while that
    /// use's presentation is the top of its page); the taps counted by
    /// hand, and the name typed.
    func testWithReduceMotionTheCarryLandsInOneFrameThenTheFadePlays() async throws {
        let run = try Fades(folder: "carry-stack")
        do {
            await run.edge.environment(Self.environment(reduced: true), now: run.now)
            let (page, plans) = try await toPlans(run)
            _ = try await run.tap("Add a person", on: page)
            _ = try await run.tap("Name your family", on: page)
            let shownField = await run.frame()
            let field = try XCTUnwrap(shownField.islands[page]?.last { $0.shown == plans && $0.frame.visible },
                                      "Name your family did not show the field: \(shownField.islands)")
            let sent = await run.edge.control(.change(Self.typedName), field: field.island.field, on: plans,
                                              now: run.advance())
            XCTAssertEqual(sent, .delivered)
            _ = await run.frame()

            var written = await run.edge.log.count
            let forward = try await run.tap("Continue", on: page)
            let checkout = try await run.top()
            var since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(checkout, .entering, held: true), .rowStepBetweenBegan(from: plans, to: checkout),
                .rowBegun(checkout), .rowStepBetweenEnded(from: plans, to: checkout, watchdog: false),
                .rowStepBegan(checkout),
            ], "the tap's frame did not carry at once and then begin the fade")
            XCTAssertTrue(forward.stepping.contains(page), "the fade did not begin in the tap's frame")
            XCTAssertEqual(forward.islands[page]?.map(\.shown), [checkout],
                           "the frame that mounts Checkout does not read the carried field alone")
            for _ in 0..<240 {
                let frame = await run.frame()
                XCTAssertEqual(frame.islands[page]?.map(\.shown), [checkout],
                               "a frame of the fade does not read the carried field alone")
                if !frame.stepping.contains(page) { break }
            }
            let arrived = await run.frame()
            XCTAssertEqual(arrived.islands[page]?.map(\.text), [Self.typedName],
                           "the name did not go with Family to Checkout")
            since = await run.rowCalls(since: written)
            XCTAssertEqual(Array(since.dropFirst(5)), [
                .rowPhase(checkout, .idle, held: true), .rowStepEnded(checkout, watchdog: false),
                .rowAsleep(plans, true),
            ])
            var shown = try await run.read(page, name: "reduced-checkout")
            XCTAssertTrue(shown.contains(Self.people(3)), "Checkout did not arrive showing the count: \(shown)")
            _ = try await run.tap("Add a person", on: page)

            written = await run.edge.log.count
            let backward = try await run.tap("Back", on: page)
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowAsleep(plans, false), .rowPhase(checkout, .exiting, held: true),
                .rowStepBetweenBegan(from: checkout, to: plans), .rowBegun(checkout),
                .rowStepBetweenEnded(from: checkout, to: plans, watchdog: false), .rowStepBegan(plans),
            ], "the tap's frame did not carry back at once and then begin the fade")
            XCTAssertNil(backward.islands[page], "a field is read as Checkout begins to leave")
            let left = try await run.untilLeft(checkout, in: page)
            since = await run.rowCalls(since: written)
            XCTAssertEqual(Array(since.dropFirst(6)), [.rowStepEnded(plans, watchdog: false), .rowLeft(checkout)])
            XCTAssertEqual(left.islands[page]?.map(\.shown), [plans],
                           "Plans' field is not read in the frame that removes Checkout")
            XCTAssertEqual(left.islands[page]?.map(\.text), [Self.typedName],
                           "the name did not come back with Family to Plans")
            shown = try await run.read(page, name: "reduced-plans")
            XCTAssertTrue(shown.contains(Self.people(4)), "Plans did not get the count back: \(shown)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A begin the engine refuses is shown as a cut, both ways, is said to
    /// have begun for no row, and carries nothing: Code arrives with its own
    /// Family, at 2, while Checkout keeps the count added on it.
    ///
    /// Oracle: the header's order for a refused begin, and
    /// `primer_machine_scene_row_begun`, which a refused begin does not call;
    /// the engine refuses a flight whose box is empty at take-off, which
    /// Code's promo line, `height=applied` with `applied` 0, is
    /// (`pages.pr`); the taps counted by hand.
    func testARefusedBeginIsSaidToBeginForNoRowAndCarriesNothing() async throws {
        let run = try Fades(folder: "carry-stack")
        do {
            let (page, _) = try await toPlans(run)
            _ = try await run.tap("Continue", on: page)
            let checkout = try await run.top()
            _ = try await run.untilStill(page)
            _ = try await run.tap("Add a person", on: page)

            // Zero-`.riv` empty surfaces treat legacy `.riv` `stepBeginBetween`
            // and `stepBeginRow` as no-ops in `nux-capi` (and `Session` picks
            // plain fade on exit when arrival never carried), so inject the
            // refused begin on the edge for both directions of `Code`.
            await run.edge.setRowStepBeginRefuser { _, _ in true }
            var written = await run.edge.log.count
            _ = try await run.tap("Add a promo code", on: page)
            let code = try await run.top()
            var since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowPhase(code, .entering, held: true), .rowStepRefused(code),
                                   .rowPhase(code, .idle, held: true), .rowAsleep(checkout, true)])
            XCTAssertFalse(since.contains(.rowBegun(code)), "a refused begin was said to have begun: \(since)")
            var shown = try await run.read(page, name: "refused-code")
            XCTAssertTrue(shown.contains(Self.codeHeading), "Code is not read: \(shown)")
            XCTAssertTrue(shown.contains(Self.people(2)), "Code's own Family is not fresh: \(shown)")

            written = await run.edge.log.count
            _ = try await run.tap("Apply", on: page)
            since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowAsleep(checkout, false), .rowPhase(code, .exiting, held: true),
                                   .rowStepRefused(code), .rowLeft(code)])
            XCTAssertFalse(since.contains(.rowBegun(code)), "a refused begin was said to have begun: \(since)")
            shown = try await run.read(page, name: "refused-checkout")
            XCTAssertTrue(shown.contains(Self.checkoutHeading), "Checkout is not read again: \(shown)")
            XCTAssertTrue(shown.contains(Self.people(3)), "Checkout did not keep its count: \(shown)")
            let fault = await run.edge.fault
            XCTAssertNil(fault, "a refused begin is a fault")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// With Reduce Motion on, a carrying step whose begin the engine refuses
    /// is the fade, with nothing carried and nothing said to have begun:
    /// the step between Checkout and Code is refused, and the plain fade
    /// plays on Code forward and on Checkout back. Code shows its own
    /// Family, at 2, and Checkout keeps its count.
    ///
    /// Oracle: the coordinator's ruling on UNIV-7104 (a refused carrying
    /// begin under Reduce Motion is the fade, nothing carried, no call);
    /// the header's fade order; the engine's refusal of Code's empty promo
    /// line at take-off; the taps counted by hand.
    func testWithReduceMotionARefusedCarryIsTheFadeWithNothingCarried() async throws {
        let run = try Fades(folder: "carry-stack")
        do {
            await run.edge.environment(Self.environment(reduced: true), now: run.now)
            let (page, _) = try await toPlans(run)
            _ = try await run.tap("Continue", on: page)
            let checkout = try await run.top()
            _ = try await run.untilStill(page)
            _ = try await run.tap("Add a person", on: page)

            // Zero-`.riv` empty surfaces treat legacy `.riv` `stepBeginBetween`
            // as a no-op in `nux-capi`, so inject the refused begin on the edge
            // to keep exercising reduced-motion fallback to plain fade.
            await run.edge.setRowStepBeginRefuser { _, isBetween in isBetween }
            let written = await run.edge.log.count
            _ = try await run.tap("Add a promo code", on: page)
            let code = try await run.top()
            _ = try await run.untilStill(page)
            var shown = try await run.read(page, name: "reduced-refused-code")
            XCTAssertTrue(shown.contains(Self.codeHeading), "Code is not read: \(shown)")
            XCTAssertTrue(shown.contains(Self.people(2)), "Code's own Family is not fresh: \(shown)")
            _ = try await run.tap("Apply", on: page)
            _ = try await run.untilStill(page)
            let since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [
                .rowPhase(code, .entering, held: true), .rowStepBegan(code),
                .rowPhase(code, .idle, held: true), .rowStepEnded(code, watchdog: false),
                .rowAsleep(checkout, true),
                .rowAsleep(checkout, false), .rowPhase(code, .exiting, held: true), .rowStepBegan(checkout),
                .rowStepEnded(checkout, watchdog: false), .rowLeft(code),
            ])
            shown = try await run.read(page, name: "reduced-refused-checkout")
            XCTAssertTrue(shown.contains(Self.people(3)), "Checkout did not keep its count: \(shown)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// The family's name typed on Plans goes with Family: on Checkout its
    /// field is Checkout's island and reads the name, and after Back it is
    /// Plans' again and still reads it. Motion is on.
    ///
    /// Oracle: the text typed; the header's `primer_machine_scene_row_begun`
    /// (the session moves a carried instance's fields' text to the use it
    /// went into, and its island is read through that use from then on).
    func testTheTypedFamilyNameIsKeptForwardAndBack() async throws {
        let run = try Fades(folder: "carry-stack")
        let typed = "The Okafors"
        do {
            let (page, plans) = try await toPlans(run)
            _ = try await run.tap("Name your family", on: page)
            let shownField = await run.frame()
            let field = try XCTUnwrap(shownField.islands[page]?.last { $0.shown == plans && $0.frame.visible },
                                      "Name your family did not show the field: \(shownField.islands)")
            let sent = await run.edge.control(.change(typed), field: field.island.field, on: plans, now: run.advance())
            XCTAssertEqual(sent, .delivered)
            let onPlans = await run.frame()
            XCTAssertEqual(onPlans.islands[page]?.filter { $0.shown == plans }.map(\.text), [typed])

            _ = try await run.tap("Continue", on: page)
            let checkout = try await run.top()
            _ = try await run.untilStill(page)
            let arrived = await run.frame()
            let onCheckout = try XCTUnwrap(arrived.islands[page], "the frame read no islands: \(arrived.islands)")
            XCTAssertEqual(onCheckout.filter { $0.shown == checkout }.map(\.text), [typed],
                           "the name did not go with Family to Checkout: \(onCheckout.map(\.text))")

            _ = try await run.tap("Back", on: page)
            _ = try await run.untilStill(page)
            let returned = await run.frame()
            let back = try XCTUnwrap(returned.islands[page], "the frame read no islands: \(returned.islands)")
            XCTAssertEqual(back.map(\.shown), [plans], "Checkout's field is read after it has left")
            XCTAssertEqual(back.map(\.text), [typed], "the name did not come back with Family to Plans")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    // MARK: Driving the edge

    /// Start, and fade Plans in over Welcome with "See family plans": the
    /// cover's page and Plans, once the fade has ended.
    private func toPlans(_ run: Fades) async throws -> (page: PrimerMachineShown, plans: PrimerMachineShown) {
        await run.start()
        let page = try await run.page()
        _ = try await run.tap("See family plans", on: page)
        let plans = try await run.top()
        XCTAssertNotEqual(plans, page, "Plans is not shown over the welcome")
        _ = try await run.untilStill(page)
        return (page, plans)
    }

    /// A phone's environment at the default text size, motion reduced or
    /// not.
    private static func environment(reduced: Bool) -> PrimerMachineEnvironment {
        var environment = PrimerMachineEnvironment(dark: false, textSize: 17)
        environment.reduceMotion = reduced
        return environment
    }
}
#endif
