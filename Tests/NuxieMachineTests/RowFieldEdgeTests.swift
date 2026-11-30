#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import XCTest
import NuxieMachine
import NuxieRuntime

/// Fields of rows drawn inside a native page, on a simulator with no
/// window, over `Fixtures/fade-stack-input`: a paywall, a cover, with its
/// Email field; `promo`, a `fade` row inside the cover's page with its own
/// Promo code field, whose Apply code and Cancel take it away; and `gift`,
/// a `none` row with its own Recipient field, whose Done takes it away. The
/// root holds `email`, `code` and `recipient`, each written by its field's
/// `change=` alone.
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
/// field is dropped.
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

    /// Cancel fades the promo code out. While it leaves, its field is still
    /// read, for drawing, naming the row; an edit in it is dropped and
    /// recorded as dropped, and `code` keeps what was typed before. Once
    /// it has left, the paywall's field is read alone, drawn again.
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
            XCTAssertEqual(kept, .text("SPRING"), "the leaving row's edit was written")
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
}
#endif
