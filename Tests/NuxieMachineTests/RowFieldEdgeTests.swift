#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit
import XCTest
import NuxieMachine
import NuxieRuntime

/// Fields of rows drawn inside a native page, on a simulator with no
/// window, over `Fixtures/fade-stack-input`: a paywall, a cover, with its
/// Email field; `promo`, a `fade` row inside the cover's page with its own
/// Promo code field, whose Apply code and Cancel take it away; and `gift`,
/// a `none` row with its own Recipient field, whose Done takes it away. The
/// root holds `email`, `code` and `recipient`, each written by its field's
/// `change=` alone. A task of the root applies SPRING, this season's code,
/// 800 milliseconds after `code` becomes it, and closes the promo code.
///
/// Oracle for where each field sits: the fixture's layout, worked out by
/// hand at a phone's 390 points. Every page is a column 100% wide with
/// padding 120 at its top and 24 at its sides, and a gap of 12. Its first
/// child is a header block 64 points tall (96 on `promo`), then the
/// input, 100% wide, so 390 - 48 = 342 by 44. The paywall's and the gift's
/// inputs sit at (24, 120 + 64 + 12) = (24, 196), and the promo code's at
/// (24, 120 + 96 + 12) = (24, 228).
///
/// Oracle for the rest: the machine's header (`nux_machine.h`). ISLANDS: a
/// row drawn inside a page has islands of its own, and one asleep beneath
/// another reads `visible` 0. `nux_machine_control` answers
/// NUX_MACHINE_NOT_AN_ISLAND for a field no island of the presentation
/// named has. ROWS INSIDE A PAGE: an edit reported for a leaving row's
/// field is dropped. And the coordinator's ruling on UNIV-7550: a row that
/// begins to leave ends typing in its fields on the first frame of its
/// leaving, whatever popped it, and a page mid-step focuses nothing.
final class RowFieldEdgeTests: XCTestCase {
    /// The phone's width less the pages' 24 points of padding each side.
    private static let fieldWidth: CGFloat = 390 - 48

    /// Promo fades in over the paywall: the page's islands are its own and
    /// then the row's, bottom first, each naming its presentation, and the
    /// paywall's, asleep beneath the row, is not drawn. An edit in the
    /// Promo code field, sent to the row, writes `code` and leaves `email`
    /// as it was; the same edit sent to the paywall is no island's of it,
    /// so it is dropped and writes nothing.
    func testAnEditInAFadeRowsFieldReachesThatRowAndNotThePage() async throws {
        let run = try Fades(folder: "fade-stack-input")
        do {
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            let first = await run.frame()
            let alone = try XCTUnwrap(first.islands[paywall], "the frame read no islands: \(first.islands)")
            XCTAssertEqual(alone.map(\.shown), [paywall])
            let email = try XCTUnwrap(alone.first)

            _ = try await run.tap("Have a promo code", on: paywall)
            let promo = try await run.top()
            XCTAssertNotEqual(promo, paywall, "the promo code is not shown over the paywall")
            _ = try await run.untilStill(paywall)
            let arrived = await run.frame()
            let reads = try XCTUnwrap(arrived.islands[paywall], "the frame read no islands: \(arrived.islands)")
            XCTAssertEqual(reads.map(\.shown), [paywall, promo], "the islands are not the page's, then the row's")
            XCTAssertNil(arrived.islands[promo], "the row's islands are listed apart from its page's")
            let beneath = try XCTUnwrap(reads.first)
            XCTAssertEqual(beneath.island.box, email.island.box)
            XCTAssertFalse(beneath.frame.visible, "the paywall asleep beneath the row is drawn")
            let code = try XCTUnwrap(reads.last)
            XCTAssertTrue(code.frame.visible)
            XCTAssertEqual(code.frame.opacity, 1)
            IslandEdgeTests.assertTransform(code.frame.worldTransform, CGAffineTransform(translationX: 24, y: 228))
            IslandEdgeTests.assertRect(code.frame.frame, CGRect(x: 0, y: 0, width: Self.fieldWidth, height: 44))

            let sent = await run.edge.control(.change("SPRING"), field: code.island.field, on: promo,
                                              now: run.advance())
            XCTAssertEqual(sent, .delivered)
            let next = await run.frame()
            let written = try await run.edge.slot("code")
            let untouched = try await run.edge.slot("email")
            XCTAssertEqual(written, .text("SPRING"))
            XCTAssertEqual(untouched, .text(""), "the row's edit reached the paywall's email")
            XCTAssertEqual(next.islands[paywall]?.map(\.text), ["", "SPRING"])

            let misnamed = await run.edge.control(.change("WINTER"), field: code.island.field, on: paywall,
                                                  now: run.advance())
            XCTAssertEqual(misnamed, .dropped, "the row's field took an edit named for the paywall")
            let log = await run.edge.log
            XCTAssertTrue(log.contains(.droppedControl(paywall)), "the drop is not recorded: \(log)")
            _ = await run.frame()
            let still = try await run.edge.slot("code")
            XCTAssertEqual(still, .text("SPRING"))
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// The gift cuts in over the paywall with no fade: its Recipient field
    /// is read after the paywall's, naming the gift, at (24, 196), and an
    /// edit in it writes `recipient` and leaves `email` as it was.
    func testAnEditInANoneRowsFieldReachesThatRowAndNotThePage() async throws {
        let run = try Fades(folder: "fade-stack-input")
        do {
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            _ = await run.frame()

            let cut = try await run.tap("Send as a gift", on: paywall)
            XCTAssertFalse(cut.stepping.contains(paywall), "a none row waits on something")
            let gift = try await run.top()
            XCTAssertNotEqual(gift, paywall, "the gift is not shown over the paywall")
            let arrived = await run.frame()
            let reads = try XCTUnwrap(arrived.islands[paywall], "the frame read no islands: \(arrived.islands)")
            XCTAssertEqual(reads.map(\.shown), [paywall, gift], "the islands are not the page's, then the row's")
            XCTAssertFalse(try XCTUnwrap(reads.first).frame.visible, "the paywall asleep beneath the row is drawn")
            let recipient = try XCTUnwrap(reads.last)
            XCTAssertTrue(recipient.frame.visible)
            IslandEdgeTests.assertTransform(recipient.frame.worldTransform,
                                            CGAffineTransform(translationX: 24, y: 196))

            let sent = await run.edge.control(.change("Sam"), field: recipient.island.field, on: gift,
                                              now: run.advance())
            XCTAssertEqual(sent, .delivered)
            let next = await run.frame()
            let written = try await run.edge.slot("recipient")
            let untouched = try await run.edge.slot("email")
            XCTAssertEqual(written, .text("Sam"))
            XCTAssertEqual(untouched, .text(""), "the row's edit reached the paywall's email")
            XCTAssertEqual(next.islands[paywall]?.map(\.text), ["", "Sam"])
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// Cancel fades the promo code out and drops what was typed in it, so
    /// `code` is empty again. While it leaves, its field is still read,
    /// for drawing, naming the row; an edit in it is dropped and recorded
    /// as dropped, and `code` stays as Cancel left it. Once it has left,
    /// the paywall's field is read alone, drawn again.
    func testALeavingRowsFieldTakesNoEdit() async throws {
        let run = try Fades(folder: "fade-stack-input")
        do {
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            _ = await run.frame()
            _ = try await run.tap("Have a promo code", on: paywall)
            let promo = try await run.top()
            _ = try await run.untilStill(paywall)
            let arrived = await run.frame()
            let code = try XCTUnwrap(arrived.islands[paywall]?.last, "the frame read no islands: \(arrived.islands)")
            XCTAssertEqual(code.shown, promo)
            let sent = await run.edge.control(.change("SPRING"), field: code.island.field, on: promo,
                                              now: run.advance())
            XCTAssertEqual(sent, .delivered)
            _ = await run.frame()

            let written = await run.edge.log.count
            let leaving = try await run.tap("Cancel", on: paywall)
            XCTAssertTrue(leaving.stepping.contains(paywall), "the promo code's leaving did not begin")
            XCTAssertEqual(leaving.islands[paywall]?.map(\.shown), [paywall, promo],
                           "the leaving row's field is not read for drawing")
            let late = await run.edge.control(.change("SPRINGTIME"), field: code.island.field, on: promo,
                                              now: run.advance())
            XCTAssertEqual(late, .dropped, "the leaving row's field took an edit")
            let since = await Array(run.edge.log.dropFirst(written))
            XCTAssertTrue(since.contains(.droppedControl(promo)), "the drop is not recorded: \(since)")
            XCTAssertFalse(since.contains(.control(promo, .change)), "the edit was recorded as sent: \(since)")

            _ = try await run.untilStill(paywall)
            let kept = try await run.edge.slot("code")
            XCTAssertEqual(kept, .text(""), "the leaving row's edit was written")
            let after = await run.frame()
            let reads = try XCTUnwrap(after.islands[paywall], "the frame read no islands: \(after.islands)")
            XCTAssertEqual(reads.map(\.shown), [paywall], "the row's field is read after it has left")
            XCTAssertTrue(try XCTUnwrap(reads.first).frame.visible, "the paywall is not drawn again")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// Whether a presentation's fields may hold the focus, frame by frame,
    /// over the season code's story. While the promo code fades in, the
    /// paywall's field and the row's keep a focus they have and take none:
    /// a page mid-step focuses nothing. At rest, both may take it. SPRING
    /// sent to the row arms the task, and the first frame after it has run,
    /// the frame whose step begins the row's leaving, reads the row's field
    /// as ended and the paywall's as kept. Once the row has left, the
    /// paywall's field may take the focus again.
    func testATaskClosingTheRowEndsItsFieldsFocusOnTheFirstFrameOfItsLeaving() async throws {
        let run = try Fades(folder: "fade-stack-input")
        do {
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            let opened = await run.frame()
            XCTAssertEqual(opened.islands[paywall]?.map(\.focus), [.open])

            let tapped = try await run.tap("Have a promo code", on: paywall)
            let promo = try await run.top()
            XCTAssertTrue(tapped.stepping.contains(paywall), "the promo code's fade did not begin in the tap's frame")
            let fading = try XCTUnwrap(tapped.islands[paywall], "the frame read no islands: \(tapped.islands)")
            XCTAssertTrue(fading.allSatisfy { $0.focus == .kept },
                          "a field of a page mid-step may take the focus: \(fading.map(\.focus))")
            _ = try await run.untilStill(paywall)
            let arrived = await run.frame()
            let reads = try XCTUnwrap(arrived.islands[paywall], "the frame read no islands: \(arrived.islands)")
            XCTAssertEqual(reads.map(\.shown), [paywall, promo])
            XCTAssertEqual(reads.map(\.focus), [.open, .open], "the page at rest keeps its fields from the focus")
            let code = try XCTUnwrap(reads.last)

            let sent = await run.edge.control(.change("SPRING"), field: code.island.field, on: promo,
                                              now: run.advance())
            XCTAssertEqual(sent, .delivered)
            let written = await run.edge.log.count
            var leaving: NuxieMachineFrame?
            for _ in 0..<60 {
                let frame = await run.frame()
                if frame.islands[paywall]?.map(\.focus) != [.open, .open] {
                    leaving = frame
                    break
                }
            }
            let first = try XCTUnwrap(leaving, "the task did not close the promo code within a second")
            XCTAssertEqual(first.islands[paywall]?.map(\.shown), [paywall, promo],
                           "the leaving row's field is not read for drawing")
            XCTAssertEqual(first.islands[paywall]?.map(\.focus), [.kept, .ended])
            XCTAssertTrue(first.stepping.contains(paywall), "the promo code's leaving did not begin")
            let since = await run.rowCalls(since: written)
            XCTAssertEqual(since, [.rowAsleep(paywall, false), .rowPhase(promo, .exiting, held: true),
                                   .rowStepBegan(paywall)],
                           "the frame that ended the row's focus is not the first of its leaving")
            let applied = try await run.edge.slot("applied")
            XCTAssertEqual(applied, .text("SPRING"), "the task did not apply the season's code")

            _ = try await run.untilStill(paywall)
            let after = await run.frame()
            XCTAssertEqual(after.islands[paywall]?.map(\.focus), [.open])
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// The same story on a Screen in a window, with the Promo code field
    /// focused and SPRING still being composed in it, as an input method
    /// that spells a word before committing it holds it. The field keeps
    /// the keyboard while the row is at rest, and gives it up on the frame
    /// the task's pop begins the row's leaving, before the row has left:
    /// the keyboard goes as the fade begins.
    ///
    /// Ending the editing commits the marked text, and the commit is an
    /// edit for the leaving row like any other, so the edge drops it and
    /// records it as dropped. With no app to dispatch UIKit's actions, the
    /// check sends the change UIKit sends for the commit itself, as the
    /// field suites do (`Typing.commit`).
    @MainActor
    func testATaskClosingTheRowTakesTheKeyboardFromItsFieldAsItsLeavingBegins() async throws {
        let run = try Fades(folder: "fade-stack-input")
        let loop = NuxieMachineScreenLoop(edge: run.edge, clock: { run.advance() })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        var field: NuxieMachineIslandField?
        do {
            await run.start()
            let paywall = try await run.page()
            _ = try await run.player(paywall)
            _ = await run.frame()
            _ = try await run.tap("Have a promo code", on: paywall)
            let promo = try await run.top()
            _ = try await run.untilStill(paywall)
            let arrived = await run.frame()
            let stack = await run.edge.stack
            let presented = try XCTUnwrap(stack.first { $0.shown == paywall }, "the paywall is not shown")
            let controller = NuxieMachineScreenViewController(presenting: presented, loop: loop)
            window.rootViewController = controller
            window.isHidden = false
            controller.view.setNeedsLayout()
            window.layoutIfNeeded()
            let reads = try XCTUnwrap(arrived.islands[paywall], "the frame read no islands: \(arrived.islands)")
            controller.placeFields(reads)
            let code = try XCTUnwrap(reads.last)
            XCTAssertEqual(code.shown, promo)
            let typing = try XCTUnwrap(controller.field(for: code.island.box), "no field over the promo code")
            field = typing
            try Typing.focus(typing)
            try Typing.mark("SPRING", in: typing)
            await typing.editsDelivered()
            let typed = try await run.edge.slot("code")
            XCTAssertEqual(typed, .text("SPRING"), "the composed text did not reach the row")

            let written = await run.edge.log.count
            var leaving: NuxieMachineFrame?
            for _ in 0..<60 {
                let frame = await run.frame()
                controller.placeFields(frame.islands[paywall] ?? [])
                if frame.islands[paywall]?.last?.focus == .ended {
                    leaving = frame
                    break
                }
                XCTAssertTrue(typing.isFirstResponder, "the field gave up the keyboard before its row began to leave")
            }
            let first = try XCTUnwrap(leaving, "the task did not close the promo code within a second")
            XCTAssertTrue(first.stepping.contains(paywall), "the promo code's leaving did not begin")
            XCTAssertFalse(typing.isFirstResponder, "the keyboard stayed up as the row began to leave")
            // Committing marked text when a field resigns is UIKit's, done by
            // the keyboard's input system, which a bare window in the unit
            // bundle does not have, so the field's marked range is not
            // asserted here; the commit is sent by hand below.
            let calls = await run.rowCalls(since: written)
            XCTAssertTrue(calls.contains(.rowPhase(promo, .exiting, held: true)), "the leaving has not begun: \(calls)")
            XCTAssertFalse(calls.contains(.rowLeft(promo)), "the keyboard went only once the row had left")

            typing.editingChanged()
            await typing.editsDelivered()
            let since = await Array(run.edge.log.dropFirst(written))
            XCTAssertTrue(since.contains(.droppedControl(promo)), "the commit was not dropped: \(since)")
            XCTAssertFalse(since.contains(.control(promo, .change)), "the commit was sent to the leaving row")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            loop.stop()
            window.isHidden = true
            try await run.close()
        } catch {
            field?.resignFirstResponder()
            loop.stop()
            window.isHidden = true
            try? await run.close()
            throw error
        }
    }
}
#endif
