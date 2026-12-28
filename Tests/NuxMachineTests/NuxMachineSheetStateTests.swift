#if os(iOS) && !targetEnvironment(macCatalyst)
import XCTest
import NuxMachine
import NuxEngine

/// The presenter's state machine with no UIKit: events in, the state and the
/// UIKit, timer and edge work it asks for out. Each expectation is what a
/// person would see: a presentation the machine no longer shows is gone, a
/// sheet the person swiped away does not come back, a sheet over a cover is
/// two native presentations, and the host says what happened to the record.
final class NuxMachineSheetStateTests: XCTestCase {
    private typealias State = NuxMachineSheetState

    private let paywall = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 2), route: "paywall",
                                                presentation: .sheet)
    private let offer = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 5), route: "offer",
                                              presentation: .cover)
    private let cover = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 1), route: "first",
                                              presentation: .cover)
    private let sheet = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 3), route: "second",
                                              presentation: .sheet)
    private let evening: Int64 = 18 * 3_600_000
    private let noView = NuxMachineEdgeFault(code: "edge.no-view", detail: "present offer")

    private func shows(_ shown: [NuxMachinePresented], _ rows: [NuxMachineHostRow] = []) -> State.Event {
        .report(.delivered(shown: shown, rows: rows))
    }

    /// Started, presented, and up, as after "Finish onboarding".
    private func sheetUp() -> State {
        var state = State()
        XCTAssertEqual(state.handle(.started), [])
        XCTAssertEqual(state.handle(shows([paywall])), [.present([paywall], over: nil)])
        XCTAssertEqual(state.segments, [State.Segment(pages: [paywall], phase: .arriving, arrivingPages: [paywall.shown])])
        XCTAssertEqual(state.handle(.presented(paywall.shown)), [.presentationSettled([paywall.shown])])
        XCTAssertEqual(state.segments, [State.Segment(pages: [paywall], phase: .up)])
        XCTAssertEqual(state.record, .open(wakeAt: nil))
        return state
    }

    /// After "Not now": the sheet is gone and the record waits for 18:00.
    private func waitingForEvening() -> State {
        var state = sheetUp()
        XCTAssertEqual(state.handle(shows([], [.dismiss(reason: "paywall_closed"), .wakeAt(evening)])),
                       [.schedule(evening), .dismiss(paywall.shown)])
        XCTAssertEqual(state.handle(.dismissed(paywall.shown)), [])
        XCTAssertEqual(state.segments, [])
        XCTAssertEqual(state.record, .open(wakeAt: evening))
        return state
    }

    /// A cover up, then a sheet presented over it and up.
    private func sheetOverCover() -> State {
        var state = State()
        _ = state.handle(.started)
        XCTAssertEqual(state.handle(shows([cover])), [.present([cover], over: nil)])
        XCTAssertEqual(state.handle(.presented(cover.shown)), [.presentationSettled([cover.shown])])
        XCTAssertEqual(state.handle(shows([cover, sheet])), [.present([sheet], over: cover.shown)])
        XCTAssertEqual(state.handle(.presented(sheet.shown)), [.presentationSettled([sheet.shown])])
        XCTAssertEqual(state.segments.map(\.id), [cover.shown, sheet.shown])
        return state
    }

    // MARK: Who a screen reader reaches

    /// A screen reader reaches the top presentation that is not leaving: a
    /// cover is out of reach from the moment a sheet starts to arrive over
    /// it, and in reach again from the moment the sheet starts to leave. A
    /// sheet being swiped is still in reach.
    func testAScreenReaderReachesOnlyTheTopPresentation() {
        var state = State()
        XCTAssertNil(state.reachable)
        _ = state.handle(.started)
        XCTAssertEqual(state.handle(shows([cover])), [.present([cover], over: nil)])
        XCTAssertEqual(state.reachable, cover.shown, "a cover is in reach as it arrives")
        _ = state.handle(.presented(cover.shown))
        XCTAssertEqual(state.handle(shows([cover, sheet])), [.present([sheet], over: cover.shown)])
        XCTAssertEqual(state.reachable, sheet.shown, "the cover is out of reach as the sheet arrives")
        _ = state.handle(.presented(sheet.shown))
        XCTAssertEqual(state.reachable, sheet.shown)
        _ = state.handle(.swipeBegan(sheet.shown))
        XCTAssertEqual(state.reachable, sheet.shown, "a sheet being swiped is still in reach")
        _ = state.handle(.swipeEnded(sheet.shown, completed: false))
        XCTAssertEqual(state.handle(shows([cover])), [.dismiss(sheet.shown)])
        XCTAssertEqual(state.reachable, cover.shown, "the cover is in reach again as the sheet leaves")
        _ = state.handle(.dismissed(sheet.shown))
        XCTAssertEqual(state.reachable, cover.shown)
        XCTAssertEqual(state.handle(shows([])), [.dismiss(cover.shown)])
        XCTAssertNil(state.reachable, "nothing is in reach as the last presentation leaves")
    }

    // MARK: A fault the log never shows

    /// The evening wake presents a route whose component has no view: the
    /// edge reports only the fault. The record is faulted, the timer is cancelled, and
    /// everything stops, with nothing to dismiss.
    func testAFaultReportedWithNoRowsFaultsTheRecord() {
        var state = waitingForEvening()
        XCTAssertEqual(state.dueWake(at: evening), evening)
        XCTAssertEqual(state.handle(.wakeTaken(evening)), [.schedule(nil)])
        XCTAssertEqual(state.record, .open(wakeAt: nil))
        XCTAssertEqual(state.handle(.report(.fault(noView))), [.schedule(nil), .stop(noView, reason: .fault), .release])
        XCTAssertEqual(state.record, .faulted(noView))
        XCTAssertEqual(state.segments, [])
        XCTAssertNil(state.dueWake(at: .max))
    }

    /// An engine step that fails while the sheet is up: the sheet goes.
    func testAFaultWhileTheSheetIsUpDismissesIt() {
        var state = sheetUp()
        let step = NuxMachineEdgeFault(code: "engine.step", detail: "closed")
        XCTAssertEqual(state.handle(.report(.fault(step))), [.schedule(nil), .stop(step, reason: .fault), .dismiss(paywall.shown)])
        XCTAssertEqual(state.segments, [State.Segment(pages: [paywall], phase: .leaving)])
        XCTAssertEqual(state.handle(.dismissed(paywall.shown)), [.release])
        XCTAssertEqual(state.segments, [])
        XCTAssertEqual(state.record, .faulted(step))
    }

    /// A fault with a sheet over a cover dismisses both at once, from the
    /// cover, and lets go once UIKit is done.
    func testAFaultWithASheetOverACoverDismissesBothOnce() {
        var state = sheetOverCover()
        let step = NuxMachineEdgeFault(code: "engine.step", detail: "closed")
        XCTAssertEqual(state.handle(.report(.fault(step))), [.schedule(nil), .stop(step, reason: .fault), .dismiss(cover.shown)])
        XCTAssertEqual(state.segments.map(\.phase), [.leaving, .leaving])
        XCTAssertEqual(state.handle(.dismissed(cover.shown)), [.release])
        XCTAssertEqual(state.segments, [])
    }

    // MARK: A page that waits for its files

    private let hero = "assets/hero.png"

    /// The paywall up, its page waiting for its picture.
    private func sheetWaiting() -> State {
        var state = State()
        _ = state.handle(.started)
        XCTAssertEqual(state.handle(shows([paywall], [.assets(.waiting([hero]))])),
                       [.assets(.waiting([hero])), .present([paywall], over: nil)])
        _ = state.handle(.presented(paywall.shown))
        return state
    }

    /// A report that shows a page waiting for its files presents it all
    /// the same, and says where the files stand: she sees the sheet at once,
    /// over the loading screen. Every later change is passed on.
    func testAPageThatWaitsForItsFilesIsPresentedAtOnce() {
        var state = sheetWaiting()
        XCTAssertEqual(state.assets, .waiting([hero]))
        XCTAssertEqual(state.segments, [State.Segment(pages: [paywall], phase: .up)])
        let failed = NuxMachineAssets.failed([NuxMachineAssetFailure(path: hero, reason: .offline)])
        XCTAssertEqual(state.handle(shows([paywall], [.assets(failed)])), [.assets(failed)])
        XCTAssertEqual(state.assets, failed)
        XCTAssertEqual(state.handle(shows([paywall], [.assets(.ready)])), [.assets(.ready)])
        XCTAssertEqual(state.assets, .ready)
    }

    /// The close shows only with the loading and recovery screens: tapped
    /// while the page waits or a file failed, it is the host's own fault,
    /// `first_frame.deadline`. Once the files are in, or once the record is
    /// final, a tap that arrives late does nothing.
    func testExitWhileAPageWaitsIsTheHostsFault() {
        var waiting = sheetWaiting()
        XCTAssertEqual(waiting.handle(.exitTapped), [.hostFault(.firstFrameDeadline)])

        var failed = sheetWaiting()
        _ = failed.handle(shows([paywall], [.assets(.failed([NuxMachineAssetFailure(path: hero,
                                                                                       reason: .unavailable)]))]))
        XCTAssertEqual(failed.handle(.exitTapped), [.hostFault(.firstFrameDeadline)])

        var ready = sheetWaiting()
        _ = ready.handle(shows([paywall], [.assets(.ready)]))
        XCTAssertEqual(ready.handle(.exitTapped), [])

        var ended = sheetWaiting()
        _ = ended.handle(.report(.fault(NuxMachineEdgeFault(code: "engine.step", detail: "closed"))))
        XCTAssertEqual(ended.handle(.exitTapped), [])
    }

    /// Try Again asks the edge again only while a file failed: a file still
    /// coming is already asked for, and nothing is missing once they are in.
    func testTryAgainAsksOnlyWhileAFileFailed() {
        var state = sheetWaiting()
        XCTAssertEqual(state.handle(.refreshTapped), [])
        _ = state.handle(shows([paywall], [.assets(.failed([NuxMachineAssetFailure(path: hero,
                                                                                      reason: .offline)]))]))
        XCTAssertEqual(state.handle(.refreshTapped), [.refresh])
        _ = state.handle(shows([paywall], [.assets(.ready)]))
        XCTAssertEqual(state.handle(.refreshTapped), [])
    }

    /// The fault the close brings back takes the one fault path, as a fault
    /// while a sheet is up always has
    /// (`testAFaultWhileTheSheetIsUpDismissesIt`): the record is faulted,
    /// the sheet is dismissed, and everything is let go once UIKit is done.
    func testTheCloseFaultDismissesTheSheetAndLetsGo() {
        var state = sheetWaiting()
        let deadline = NuxMachineEdgeFault(code: "first_frame.deadline", detail: "the record ended in a fault")
        XCTAssertEqual(state.handle(.report(.fault(deadline))),
                       [.schedule(nil), .stop(deadline, reason: .fault), .dismiss(paywall.shown)])
        XCTAssertEqual(state.handle(.dismissed(paywall.shown)), [.release])
        XCTAssertEqual(state.record, .faulted(deadline))
    }

    // MARK: A machine dismissal during a swipe

    /// The machine dismisses while the person is swiping, and the person
    /// lets go: the swipe is cancelled and the sheet comes back, so the sync
    /// dismisses it then. The machine is not told the swipe.
    func testAMachineDismissalDuringACancelledSwipeIsPerformedAfterIt() {
        var state = sheetUp()
        XCTAssertEqual(state.handle(.swipeBegan(paywall.shown)), [])
        XCTAssertEqual(state.handle(shows([], [.dismiss(reason: "paywall_closed")])), [],
                       "nothing is dismissed while UIKit runs the swipe")
        XCTAssertEqual(state.segments, [State.Segment(pages: [paywall], phase: .swiping)])
        XCTAssertEqual(state.handle(.swipeEnded(paywall.shown, completed: false)), [.dismiss(paywall.shown)])
        XCTAssertEqual(state.handle(.dismissed(paywall.shown)), [])
        XCTAssertEqual(state.segments, [])
        XCTAssertEqual(state.record, .open(wakeAt: nil))
    }

    /// The machine dismisses while the person is swiping, and the swipe
    /// takes the sheet: it is gone once, and the machine, which already
    /// dismissed it, is not told the swipe.
    func testAMachineDismissalDuringACompletedSwipeClosesNothing() {
        var state = sheetUp()
        _ = state.handle(.swipeBegan(paywall.shown))
        _ = state.handle(shows([], [.dismiss(reason: "paywall_closed")]))
        XCTAssertEqual(state.handle(.swipeEnded(paywall.shown, completed: true)), [])
        XCTAssertEqual(state.segments, [])
        // UIKit's second word on the same swipe changes nothing.
        XCTAssertEqual(state.handle(.swipeEnded(paywall.shown, completed: true)), [])
        XCTAssertEqual(state.record, .open(wakeAt: nil))
    }

    /// The mirror: the person's swipe takes the sheet first, and the
    /// machine's dismissal arrives just after (from a delivery already under
    /// way). The machine hears the swipe on the presentation it took, and
    /// the late report dismisses nothing.
    func testAMachineDismissalJustAfterASwipeDismissesNothing() {
        var state = sheetUp()
        _ = state.handle(.swipeBegan(paywall.shown))
        XCTAssertEqual(state.handle(.swipeEnded(paywall.shown, completed: true)), [.swipe(paywall.shown, .down)])
        XCTAssertEqual(state.segments, [])
        XCTAssertEqual(state.handle(shows([], [.dismiss(reason: "paywall_closed")])), [])
        XCTAssertEqual(state.handle(shows([], [.end(.finished)])), [.schedule(nil), .stop(nil, reason: .dismissed), .release])
        XCTAssertEqual(state.segments, [])
        XCTAssertEqual(state.record, .ended)
    }

    /// A swipe the person lets go of, with nothing else asking, leaves the
    /// sheet up, and a later machine dismissal still dismisses it.
    func testACancelledSwipeLeavesTheSheetUp() {
        var state = sheetUp()
        _ = state.handle(.swipeBegan(paywall.shown))
        XCTAssertEqual(state.handle(.swipeEnded(paywall.shown, completed: false)), [])
        XCTAssertEqual(state.segments, [State.Segment(pages: [paywall], phase: .up)])
        XCTAssertEqual(state.handle(shows([], [.dismiss(reason: nil)])), [.dismiss(paywall.shown)])
    }

    /// A swiped sheet the edge still shows, before the machine has answered
    /// the close, is not presented again; once the edge's report no longer
    /// shows it, what it shows comes up.
    func testASwipedSheetIsNotPresentedAgainBeforeTheCloseIsAnswered() {
        var state = sheetOverCover()
        _ = state.handle(.swipeBegan(sheet.shown))
        XCTAssertEqual(state.handle(.swipeEnded(sheet.shown, completed: true)), [.swipe(sheet.shown, .down)])
        XCTAssertEqual(state.segments.map(\.id), [cover.shown])
        // A report from a delivery that was under way still shows the sheet.
        XCTAssertEqual(state.handle(shows([cover, sheet])), [], "the swiped sheet came back")
        XCTAssertEqual(state.handle(shows([cover])), [])
        XCTAssertEqual(state.closing, [])
        XCTAssertEqual(state.segments.map(\.id), [cover.shown])
    }

    // MARK: A swipe the machine decides

    /// A swipe UIKit held (the machine said it presses a control or does
    /// nothing) is sent to the edge once, and the sheet stays up; a swipe
    /// that took the sheet is sent once too, at its completion. Either is
    /// the same effect, so the edge has one path.
    func testARefusedSwipeAndACompletedSwipeEachSendTheSwipeOnce() {
        var held = sheetUp()
        XCTAssertEqual(held.handle(.swipeRefused(paywall.shown)), [.swipe(paywall.shown, .down)])
        XCTAssertEqual(held.segments, [State.Segment(pages: [paywall], phase: .up)], "a held swipe moved the sheet")
        XCTAssertEqual(held.closing, [], "a held sheet is still up")

        var taken = sheetUp()
        XCTAssertEqual(taken.handle(.swipeBegan(paywall.shown)), [])
        XCTAssertEqual(taken.handle(.swipeEnded(paywall.shown, completed: true)), [.swipe(paywall.shown, .down)])
        XCTAssertEqual(taken.handle(.swipeEnded(paywall.shown, completed: true)), [], "UIKit's second word sent it again")
    }

    /// Nothing is sent for a swipe after the record ended, after a fault,
    /// for a presentation the edge no longer shows, or for a swipe the
    /// person let go of.
    func testNoSwipeIsSentOnceItBelongsToNoOne() {
        var ended = sheetUp()
        _ = ended.handle(.swipeBegan(paywall.shown))
        _ = ended.handle(shows([], [.end(.finished)]))
        XCTAssertEqual(ended.handle(.swipeEnded(paywall.shown, completed: true)), [.release])
        XCTAssertEqual(ended.handle(.swipeRefused(paywall.shown)), [])

        var faulted = sheetUp()
        let step = NuxMachineEdgeFault(code: "engine.step", detail: "closed")
        _ = faulted.handle(.swipeBegan(paywall.shown))
        _ = faulted.handle(.report(.fault(step)))
        XCTAssertEqual(faulted.handle(.swipeEnded(paywall.shown, completed: true)), [.release])

        var faultedUp = sheetUp()
        _ = faultedUp.handle(.report(.fault(step)))
        XCTAssertEqual(faultedUp.handle(.swipeRefused(paywall.shown)), [], "a swipe went to a stopped edge")

        var unwanted = sheetOverCover()
        _ = unwanted.handle(.swipeBegan(sheet.shown))
        _ = unwanted.handle(shows([cover]))
        XCTAssertEqual(unwanted.handle(.swipeEnded(sheet.shown, completed: true)), [],
                       "a swipe went for a sheet the edge no longer shows")
        var leaving = sheetOverCover()
        XCTAssertEqual(leaving.handle(shows([cover])), [.dismiss(sheet.shown)])
        XCTAssertEqual(leaving.handle(.swipeRefused(sheet.shown)), [], "a swipe went for a sheet on its way out")

        var cancelled = sheetUp()
        _ = cancelled.handle(.swipeBegan(paywall.shown))
        XCTAssertEqual(cancelled.handle(.swipeEnded(paywall.shown, completed: false)), [])
        XCTAssertEqual(cancelled.segments, [State.Segment(pages: [paywall], phase: .up)])
    }

    /// A native swipe that completed while the machine still keeps the sheet
    /// (a round between the last read and the completion showed the control
    /// the row's `swipe=` names, and the swipe pressed it, or the control is
    /// disabled and it stayed): the edge's answer leaves the sheet in what
    /// is shown, and the sheet is presented again, over the cover, once the
    /// edge has answered.
    func testACompletedSwipeTheMachineKeptPresentsTheSheetAgain() {
        var state = sheetOverCover()
        _ = state.handle(.swipeBegan(sheet.shown))
        XCTAssertEqual(state.handle(.swipeEnded(sheet.shown, completed: true)), [.swipe(sheet.shown, .down)])
        XCTAssertEqual(state.segments.map(\.id), [cover.shown])
        let kept = NuxMachinePresented(shown: sheet.shown, route: sheet.route, presentation: .sheet,
                                         swipeDown: .stays)
        XCTAssertEqual(state.handle(shows([cover, kept])), [], "the sheet came back before the edge answered")
        XCTAssertEqual(state.handle(.swipeDelivered(sheet.shown)), [.present([kept], over: cover.shown)])
        XCTAssertEqual(state.closing, [])
        XCTAssertEqual(state.handle(.presented(sheet.shown)), [])
        XCTAssertEqual(state.segments.map(\.id), [cover.shown, sheet.shown])
    }

    /// A held swipe the machine closed: the edge's report no longer shows
    /// the sheet, and the sync dismisses it natively.
    func testAHeldSwipeTheMachineClosedDismissesTheSheet() {
        var state = sheetOverCover()
        XCTAssertEqual(state.handle(.swipeRefused(sheet.shown)), [.swipe(sheet.shown, .down)])
        XCTAssertEqual(state.handle(shows([cover])), [.dismiss(sheet.shown)])
        XCTAssertEqual(state.handle(.swipeDelivered(sheet.shown)), [])
        XCTAssertEqual(state.handle(.dismissed(sheet.shown)), [])
        XCTAssertEqual(state.segments.map(\.id), [cover.shown])
    }

    /// The swipe that empties what is shown ends the Experience in the same
    /// delivery: the edge reports nothing shown and the end, and the
    /// presenter lets go once the swipe is over.
    func testASwipeThatEmptiesWhatIsShownEndsTheRecord() {
        var state = sheetUp()
        _ = state.handle(.swipeBegan(paywall.shown))
        XCTAssertEqual(state.handle(.swipeEnded(paywall.shown, completed: true)), [.swipe(paywall.shown, .down)])
        XCTAssertEqual(state.handle(shows([], [.end(.finished)])), [.schedule(nil), .stop(nil, reason: .dismissed), .release])
        XCTAssertEqual(state.handle(.swipeDelivered(paywall.shown)), [])
        assertReleasedForGood(state)
    }

    /// A dismissal that arrives while the sheet is still going up waits for
    /// it to be up.
    func testADismissalWhileTheSheetArrivesWaitsForIt() {
        var state = State()
        _ = state.handle(.started)
        _ = state.handle(shows([paywall]))
        XCTAssertEqual(state.handle(shows([], [.dismiss(reason: nil)])), [])
        XCTAssertEqual(state.handle(.presented(paywall.shown)), [.dismiss(paywall.shown)])
        XCTAssertEqual(state.segments, [State.Segment(pages: [paywall], phase: .leaving)])
    }

    // MARK: A failed presentation stays a fault

    /// The host cannot present the sheet: the record is faulted and stays
    /// faulted, whatever comes after.
    func testAPresentationThatFailsStaysAFault() {
        var state = State()
        _ = state.handle(.started)
        XCTAssertEqual(state.handle(shows([paywall], [.wakeAt(evening)])),
                       [.schedule(evening), .present([paywall], over: nil)])
        let noHost = NuxMachineEdgeFault(code: "edge.no-host", detail: "the host is off screen")
        XCTAssertEqual(state.handle(.presentFailed(paywall.shown, noHost)), [.schedule(nil), .stop(noHost, reason: .fault), .release])
        XCTAssertEqual(state.record, .faulted(noHost))
        XCTAssertEqual(state.segments, [])

        // Nothing later moves it.
        XCTAssertEqual(state.handle(shows([paywall], [.wakeAt(evening)])), [])
        XCTAssertEqual(state.handle(.presented(paywall.shown)), [])
        XCTAssertEqual(state.handle(shows([], [.end(.finished)])), [])
        XCTAssertEqual(state.handle(.hostFault(noView)), [])
        XCTAssertEqual(state.handle(.started), [])
        XCTAssertEqual(state.record, .faulted(noHost))
    }

    /// A cover is presented as a sheet is, over the whole screen, and the
    /// machine's dismissal takes it away again.
    func testACoverIsPresentedAndTheMachineDismissesIt() {
        var state = State()
        _ = state.handle(.started)
        XCTAssertEqual(state.handle(shows([offer])), [.present([offer], over: nil)])
        XCTAssertEqual(state.handle(.presented(offer.shown)), [.presentationSettled([offer.shown])])
        XCTAssertEqual(state.handle(shows([], [.dismiss(reason: "closed"), .end(.exited)])),
                       [.schedule(nil), .stop(nil, reason: .dismissed), .dismiss(offer.shown)])
        XCTAssertEqual(state.handle(.dismissed(offer.shown)), [.release])
        XCTAssertEqual(state.record, .ended)
    }

    /// A first entry that says `move` has no page beneath it, so it is its
    /// own native page and arrives as a cover, as a first `fade` does; the
    /// record stays open.
    ///
    /// Oracle: the header's ROWS INSIDE A PAGE: a first entry that says
    /// `move` has no page beneath and arrives as a cover.
    func testAFirstEntryThatSaysMoveIsPresentedAsACover() {
        var state = State()
        _ = state.handle(.started)
        let alone = NuxMachinePresented(shown: paywall.shown, route: "paywall", presentation: .custom)
        XCTAssertEqual(state.handle(shows([alone])), [.present([alone], over: nil)])
        XCTAssertEqual(state.handle(.presented(alone.shown)), [.presentationSettled([alone.shown])])
        XCTAssertEqual(state.segments, [State.Segment(pages: [alone], phase: .up)])
        XCTAssertEqual(state.record, .open(wakeAt: nil))
    }

    /// A `fade`, `none` or `move` row drawn inside the page beneath it is
    /// that page's row, not a native presentation: it starts no segment,
    /// adds no page to the segment it is drawn in, and opens no view
    /// controller. Its arrival and its leaving change nothing UIKit holds.
    ///
    /// Oracle: the header's ROWS INSIDE A PAGE: a presentation that says
    /// `fade`, `none` or `move` is drawn inside the native page beneath it.
    func testARowDrawnInsideAPageIsNoSegmentAndNoPage() {
        for how in [NuxMachinePresentation.fade, .none, .custom] {
            var state = sheetUp()
            let row = NuxMachinePresented(shown: offer.shown, route: "offer", presentation: how, page: paywall.shown)
            XCTAssertEqual(state.handle(shows([paywall, row])), [], "\(how)")
            XCTAssertEqual(state.segments, [State.Segment(pages: [paywall], phase: .up)], "\(how)")
            XCTAssertEqual(state.reachable, paywall.shown, "\(how): the page is what a screen reader reaches")
            XCTAssertEqual(state.handle(shows([paywall])), [], "\(how)")
            XCTAssertEqual(state.segments, [State.Segment(pages: [paywall], phase: .up)], "\(how)")
            XCTAssertEqual(state.record, .open(wakeAt: nil), "\(how)")
        }
        let fade = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 7), route: "goal",
                                         presentation: .fade, page: cover.shown)
        let none = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 8), route: "note",
                                         presentation: .none, page: sheet.shown)
        XCTAssertEqual(State.cut([cover, fade, sheet, none]).map { $0.map(\.shown) },
                       [[cover.shown], [sheet.shown]])
    }

    /// The first entry is a native page whatever its row says: one that
    /// says `fade` is its own page, so it arrives as a cover does.
    func testAFirstEntryThatSaysFadeArrivesAsItsOwnPage() {
        var state = State()
        _ = state.handle(.started)
        let first = NuxMachinePresented(shown: offer.shown, route: "offer", presentation: .fade)
        XCTAssertEqual(state.handle(shows([first])), [.present([first], over: nil)])
        XCTAssertEqual(state.handle(.presented(first.shown)), [.presentationSettled([first.shown])])
        XCTAssertEqual(state.segments, [State.Segment(pages: [first], phase: .up)])
    }

    // MARK: Several presentations

    /// A sheet over a cover is presented from the cover, and a pop of the
    /// sheet dismisses only the sheet.
    func testASheetOverACoverIsPresentedFromItAndPoppedAlone() {
        var state = sheetOverCover()
        XCTAssertEqual(state.handle(shows([cover])), [.dismiss(sheet.shown)])
        XCTAssertEqual(state.segments.map(\.phase), [.up, .leaving])
        XCTAssertEqual(state.handle(.dismissed(sheet.shown)), [])
        XCTAssertEqual(state.segments, [State.Segment(pages: [cover], phase: .up)])
    }

    /// Two presentations shown in one report come up one at a time, each
    /// over the one below, once UIKit has finished the one before.
    func testTwoPresentationsShownTogetherComeUpOneAtATime() {
        var state = State()
        _ = state.handle(.started)
        XCTAssertEqual(state.handle(shows([cover, sheet])), [.present([cover], over: nil)])
        XCTAssertEqual(state.handle(.presented(cover.shown)), [.presentationSettled([cover.shown]), .present([sheet], over: cover.shown)])
        XCTAssertEqual(state.handle(.presented(sheet.shown)), [.presentationSettled([sheet.shown])])
        XCTAssertEqual(state.segments.map(\.phase), [.up, .up])
    }

    /// A late completion names its own presentation, so it never moves a
    /// newer one: the paywall's dismissal heard twice, the second time after
    /// the offer that replaced it is arriving, leaves the offer arriving.
    func testALateCompletionNeverRemovesANewerPresentation() {
        var state = sheetUp()
        XCTAssertEqual(state.handle(shows([offer], [.dismiss(reason: "swapped")])), [.dismiss(paywall.shown)])
        XCTAssertEqual(state.handle(.dismissed(paywall.shown)), [.present([offer], over: nil)])
        XCTAssertEqual(state.handle(.dismissed(paywall.shown)), [], "the late completion moved something")
        XCTAssertEqual(state.handle(.swipeEnded(paywall.shown, completed: true)), [])
        XCTAssertEqual(state.segments, [State.Segment(pages: [offer], phase: .arriving, arrivingPages: [offer.shown])])
        XCTAssertEqual(state.handle(.presented(offer.shown)), [.presentationSettled([offer.shown])])
        XCTAssertEqual(state.segments, [State.Segment(pages: [offer], phase: .up)])
    }

    // MARK: Pushed pages

    private let home = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 10), route: "home",
                                             presentation: .push)
    private let step = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 11), route: "step",
                                             presentation: .push)
    private let plans = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 12), route: "plans",
                                              presentation: .sheet)
    private let detail = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 13), route: "detail",
                                               presentation: .push)
    private let stuck = NuxMachinePresented(shown: NuxMachineShown(journey: 1, instance: 14), route: "stuck",
                                              presentation: .push)

    /// Home presented as a cover over the whole screen, and Step pushed on
    /// it as a page of the same segment.
    private func pushedOnce() -> State {
        var state = State()
        _ = state.handle(.started)
        XCTAssertEqual(state.handle(shows([home])), [.present([home], over: nil)])
        XCTAssertEqual(state.handle(.presented(home.shown)), [.presentationSettled([home.shown])])
        XCTAssertEqual(state.handle(shows([home, step])), [.setPages(home.shown, [home, step])])
        XCTAssertEqual(state.segments, [State.Segment(pages: [home, step], phase: .changing, arrivingPages: [step.shown])])
        XCTAssertEqual(state.handle(.pagesChanged(home.shown, cancelled: false)), [.presentationSettled([step.shown])])
        XCTAssertEqual(state.segments, [State.Segment(pages: [home, step], phase: .up)])
        XCTAssertEqual(state.reachable, step.shown)
        return state
    }

    /// Settle every step the sync asks for, as UIKit would.
    private func settle(_ state: inout State, _ effects: [State.Effect]) {
        var effects = effects
        while let effect = effects.first {
            effects.removeFirst()
            switch effect {
            case .present(let pages, _): effects += state.handle(.presented(pages[0].shown))
            case .dismiss(let id): effects += state.handle(.dismissed(id))
            case .setPages(let id, _): effects += state.handle(.pagesChanged(id, cancelled: false))
            default: break
            }
        }
    }

    /// What is shown is cut where a sheet or a cover starts; each later
    /// push is a page of the segment below it.
    func testWhatIsShownIsCutIntoSegments() {
        XCTAssertEqual(State.cut([home]), [[home]])
        XCTAssertEqual(State.cut([home, step]), [[home, step]])
        XCTAssertEqual(State.cut([home, step, detail]), [[home, step, detail]])
        XCTAssertEqual(State.cut([home, plans, detail]), [[home], [plans, detail]])
        XCTAssertEqual(State.cut([cover, step, plans]), [[cover, step], [plans]])
        XCTAssertEqual(State.cut([]), [])
    }

    /// A push over a sheet is a page of the sheet, and the cover under it
    /// keeps its pages.
    func testAPushOverASheetIsAPageOfTheSheet() {
        var state = State()
        _ = state.handle(.started)
        settle(&state, state.handle(shows([cover, step, plans])))
        XCTAssertEqual(state.segments, [State.Segment(pages: [cover, step], phase: .up),
                                        State.Segment(pages: [plans], phase: .up)])
        XCTAssertEqual(state.handle(shows([cover, step, plans, detail])), [.setPages(plans.shown, [plans, detail])])
        XCTAssertEqual(state.segments.map(\.phase), [.up, .changing])
        XCTAssertEqual(state.reachable, detail.shown)
    }

    /// A replace of the page on top is one change of the segment's pages,
    /// which UIKit animates as a push: its new top page is new.
    func testAReplaceIsOneChangeOfPages() {
        var state = pushedOnce()
        XCTAssertEqual(state.handle(shows([home, stuck])), [.setPages(home.shown, [home, stuck])])
        XCTAssertEqual(state.handle(.pagesChanged(home.shown, cancelled: false)), [.presentationSettled([stuck.shown])])
        XCTAssertEqual(state.segments, [State.Segment(pages: [home, stuck], phase: .up)])
    }

    /// A pop to the page two below is one change of pages, which UIKit
    /// animates as a pop: its new top page is a kept one.
    func testAPopToAPageIsOneChangeOfPages() {
        var state = pushedOnce()
        settle(&state, state.handle(shows([home, step, detail])))
        XCTAssertEqual(state.handle(shows([home])), [.setPages(home.shown, [home])])
        XCTAssertEqual(state.handle(.pagesChanged(home.shown, cancelled: false)), [])
        XCTAssertEqual(state.segments, [State.Segment(pages: [home], phase: .up)])
    }

    /// A clear and a push on the first segment keeps the cover and changes
    /// only its pages, in one change; the segment keeps its identity.
    func testAClearAndAPushOfTheFirstPageKeepsTheCover() {
        var state = pushedOnce()
        XCTAssertEqual(state.handle(shows([stuck])), [.setPages(home.shown, [stuck])])
        XCTAssertEqual(state.handle(.pagesChanged(home.shown, cancelled: false)), [.presentationSettled([stuck.shown])])
        XCTAssertEqual(state.segments, [State.Segment(id: home.shown, pages: [stuck], phase: .up)])
        XCTAssertEqual(state.handle(shows([])), [.dismiss(home.shown)], "a clear of everything takes the cover")
    }

    /// A first page that is a cover is its segment's own entry: a page that
    /// replaces it is a new presentation, not a change of pages.
    func testACoverReplacedIsPresentedAgain() {
        var state = State()
        _ = state.handle(.started)
        settle(&state, state.handle(shows([cover, step])))
        XCTAssertEqual(state.handle(shows([home])), [.dismiss(cover.shown)])
        XCTAssertEqual(state.handle(.dismissed(cover.shown)), [.present([home], over: nil)])
    }

    /// The machine's pop across a segment's edge dismisses the sheet first,
    /// then changes the pages below it in one change.
    func testAMachinePopAcrossASegmentsEdge() {
        var state = pushedOnce()
        settle(&state, state.handle(shows([home, step, plans, detail])))
        XCTAssertEqual(state.segments.map(\.pages), [[home, step], [plans, detail]])
        XCTAssertEqual(state.handle(shows([home])), [.dismiss(plans.shown)])
        XCTAssertEqual(state.handle(.dismissed(plans.shown)), [.setPages(home.shown, [home])])
        XCTAssertEqual(state.handle(.pagesChanged(home.shown, cancelled: false)), [])
        XCTAssertEqual(state.segments, [State.Segment(pages: [home], phase: .up)])
    }

    /// A swipe back from the edge that the person lets go of sends nothing,
    /// and the page stays.
    func testAnEdgeSwipeLetGoSendsNothing() {
        var state = pushedOnce()
        XCTAssertEqual(state.handle(.edgeSwipeBegan(step.shown)), [])
        XCTAssertEqual(state.segments.map(\.phase), [.popping])
        XCTAssertEqual(state.handle(shows([home, step, detail])), [], "a change waits for the swipe")
        XCTAssertEqual(state.handle(.edgeSwipeEnded(step.shown, completed: false)),
                       [.setPages(home.shown, [home, step, detail])])
        XCTAssertEqual(state.closing, [])
    }

    /// A swipe back that popped the page is sent once, as a swipe back on
    /// that page. The machine kept it: the page is pushed again once the
    /// edge has answered.
    func testAnEdgeSwipeThatPoppedAKeptPagePushesItAgain() {
        var state = pushedOnce()
        _ = state.handle(.edgeSwipeBegan(step.shown))
        XCTAssertEqual(state.handle(.edgeSwipeEnded(step.shown, completed: true)), [.swipe(step.shown, .back)])
        XCTAssertEqual(state.segments, [State.Segment(pages: [home], phase: .up)])
        XCTAssertEqual(state.closing, [step.shown])
        XCTAssertEqual(state.handle(.edgeSwipeEnded(step.shown, completed: true)), [], "UIKit's second word sent it again")
        XCTAssertEqual(state.handle(shows([home, step])), [], "pushed again before the edge answered")
        XCTAssertEqual(state.handle(.swipeDelivered(step.shown)), [.setPages(home.shown, [home, step])])
    }

    /// A swipe back that popped the page the machine closes leaves the
    /// pages as they are.
    func testAnEdgeSwipeThatPoppedAClosedPageChangesNothing() {
        var state = pushedOnce()
        _ = state.handle(.edgeSwipeBegan(step.shown))
        _ = state.handle(.edgeSwipeEnded(step.shown, completed: true))
        XCTAssertEqual(state.handle(shows([home])), [])
        XCTAssertEqual(state.handle(.swipeDelivered(step.shown)), [])
        XCTAssertEqual(state.closing, [])
        XCTAssertEqual(state.segments, [State.Segment(pages: [home], phase: .up)])
    }

    /// An interactive-press edge swipe (`swipeBack == .pressesInteractive`):
    /// cancelling sends nothing, committing delivers once with zero double
    /// transition when the handler pops cleanly, and if the handler's behavior
    /// changed mid-drag to keep the page and push a confirmation modal, the
    /// page is pushed back and the modal is presented once delivery finishes.
    func testAnInteractivePressEdgeSwipeCancelsCommitsAndHandlesMidDragChange() {
        let interactiveStep = NuxMachinePresented(
            shown: step.shown, route: step.route, presentation: .push, swipeBack: .pressesInteractive
        )
        var cancelled = State()
        _ = cancelled.handle(.started)
        settle(&cancelled, cancelled.handle(shows([home, interactiveStep])))
        XCTAssertEqual(cancelled.handle(.edgeSwipeBegan(interactiveStep.shown)), [])
        XCTAssertEqual(cancelled.handle(.edgeSwipeEnded(interactiveStep.shown, completed: false)), [])
        XCTAssertEqual(cancelled.closing, [])
        XCTAssertEqual(cancelled.segments, [State.Segment(pages: [home, interactiveStep], phase: .up)])

        var committed = State()
        _ = committed.handle(.started)
        settle(&committed, committed.handle(shows([home, interactiveStep])))
        _ = committed.handle(.edgeSwipeBegan(interactiveStep.shown))
        XCTAssertEqual(committed.handle(.edgeSwipeEnded(interactiveStep.shown, completed: true)),
                       [.swipe(interactiveStep.shown, .back)])
        XCTAssertEqual(committed.handle(shows([home])), [])
        XCTAssertEqual(committed.handle(.swipeDelivered(interactiveStep.shown)), [])
        XCTAssertEqual(committed.segments, [State.Segment(pages: [home], phase: .up)])

        // Mid-drag change: handler now stays on `step` and pushes confirmation sheet `plans`.
        var changed = State()
        _ = changed.handle(.started)
        settle(&changed, changed.handle(shows([home, interactiveStep])))
        _ = changed.handle(.edgeSwipeBegan(interactiveStep.shown))
        XCTAssertEqual(changed.handle(.edgeSwipeEnded(interactiveStep.shown, completed: true)),
                       [.swipe(interactiveStep.shown, .back)])
        let nonInteractiveStep = NuxMachinePresented(
            shown: step.shown, route: step.route, presentation: .push, swipeBack: .presses
        )
        XCTAssertEqual(changed.handle(shows([home, nonInteractiveStep, plans])), [],
                       "must wait for swipeDelivered before pushing step back")
        XCTAssertEqual(changed.handle(.swipeDelivered(interactiveStep.shown)),
                       [.setPages(home.shown, [home, nonInteractiveStep])])
        XCTAssertEqual(changed.handle(.pagesChanged(home.shown, cancelled: false)),
                       [.present([plans], over: home.shown)])
    }

    /// A swipe back UIKit held is sent once, on the page on top, and the
    /// page stays; one on a segment's first page is no one's.
    func testAHeldEdgeSwipeIsSentOnce() {
        var state = pushedOnce()
        XCTAssertEqual(state.handle(.edgeSwipeRefused(step.shown)), [.swipe(step.shown, .back)])
        XCTAssertEqual(state.segments, [State.Segment(pages: [home, step], phase: .up)])
        XCTAssertEqual(state.closing, [])
        XCTAssertEqual(state.handle(.edgeSwipeRefused(home.shown)), [], "the first page has nothing beneath it")
        XCTAssertEqual(state.handle(.edgeSwipeBegan(home.shown)), [])
    }

    /// A late change of pages names its own segment, so it never moves
    /// another: the cover's change heard while the sheet over it changes
    /// leaves the sheet changing.
    func testALateChangeOfPagesMovesOnlyItsOwnSegment() {
        var state = pushedOnce()
        settle(&state, state.handle(shows([home, step, plans])))
        XCTAssertEqual(state.handle(shows([home, step, plans, detail])), [.setPages(plans.shown, [plans, detail])])
        XCTAssertEqual(state.handle(.pagesChanged(home.shown, cancelled: false)), [], "the late change moved something")
        XCTAssertEqual(state.segments.map(\.phase), [.up, .changing])
        XCTAssertEqual(state.handle(.pagesChanged(plans.shown, cancelled: false)), [.presentationSettled([detail.shown])])
        XCTAssertEqual(state.segments.map(\.phase), [.up, .up])
    }

    /// A swipe down on a sheet over pushed pages is the sheet's, at its own
    /// entry, whatever page is on top of it.
    func testASwipeDownOnASheetWithPagesIsTheSheets() {
        var state = pushedOnce()
        settle(&state, state.handle(shows([home, step, plans, detail])))
        XCTAssertEqual(state.handle(.swipeRefused(plans.shown)), [.swipe(plans.shown, .down)])
        _ = state.handle(.swipeBegan(plans.shown))
        XCTAssertEqual(state.handle(.swipeEnded(plans.shown, completed: true)), [.swipe(plans.shown, .down)])
        XCTAssertEqual(state.segments, [State.Segment(pages: [home, step], phase: .up)])
    }

    // MARK: One Screen replaced by another in one delivery

    /// The machine dismisses the paywall and presents the next Screen in
    /// one delivery. The sheet goes down once, and the next one comes up
    /// when it has gone, and the record does not fault.
    func testAReplacementComesUpOnceTheSheetItReplacesHasGone() {
        var state = sheetUp()
        XCTAssertEqual(state.handle(shows([offer], [.dismiss(reason: "swapped")])), [.dismiss(paywall.shown)])
        XCTAssertEqual(state.segments, [State.Segment(pages: [paywall], phase: .leaving)])
        XCTAssertEqual(state.record, .open(wakeAt: nil))
        XCTAssertEqual(state.handle(.dismissed(paywall.shown)), [.present([offer], over: nil)])
        XCTAssertEqual(state.segments, [State.Segment(pages: [offer], phase: .arriving, arrivingPages: [offer.shown])])
        XCTAssertEqual(state.handle(.presented(offer.shown)), [.presentationSettled([offer.shown])])
        XCTAssertEqual(state.segments, [State.Segment(pages: [offer], phase: .up)])
    }

    /// The same while the person is swiping the paywall: the replacement
    /// waits for the swipe to finish either way, and the machine, which
    /// ended the paywall itself, hears no close.
    func testAReplacementWaitsForTheSwipe() {
        var taken = sheetUp()
        _ = taken.handle(.swipeBegan(paywall.shown))
        XCTAssertEqual(taken.handle(shows([offer])), [])
        XCTAssertEqual(taken.handle(.swipeEnded(paywall.shown, completed: true)), [.present([offer], over: nil)])
        XCTAssertEqual(taken.segments, [State.Segment(pages: [offer], phase: .arriving, arrivingPages: [offer.shown])])

        var kept = sheetUp()
        _ = kept.handle(.swipeBegan(paywall.shown))
        _ = kept.handle(shows([offer]))
        XCTAssertEqual(kept.handle(.swipeEnded(paywall.shown, completed: false)), [.dismiss(paywall.shown)])
        XCTAssertEqual(kept.handle(.dismissed(paywall.shown)), [.present([offer], over: nil)])
    }

    /// A replacement the machine ends before the sheet it replaces has
    /// gone, or a fault meanwhile: it is never presented, and a fault lets
    /// go once the sheet has gone.
    func testAReplacementEndedBeforeItComesUpIsNeverPresented() {
        var popped = sheetUp()
        _ = popped.handle(shows([offer], [.dismiss(reason: "swapped")]))
        XCTAssertEqual(popped.handle(shows([])), [])
        XCTAssertEqual(popped.handle(.dismissed(paywall.shown)), [])
        XCTAssertEqual(popped.segments, [])
        XCTAssertEqual(popped.record, .open(wakeAt: nil))

        var faulted = sheetUp()
        _ = faulted.handle(shows([offer], [.dismiss(reason: "swapped")]))
        XCTAssertEqual(faulted.handle(.report(.fault(noView))), [.schedule(nil), .stop(noView, reason: .fault)])
        XCTAssertEqual(faulted.handle(.dismissed(paywall.shown)), [.release])
        XCTAssertEqual(faulted.segments, [])
    }

    // MARK: Waking and ending

    /// The record's wake moment follows its last `wake at`; a wake is taken
    /// only at that moment; the end cancels the timer and stops.
    func testWakesAndTheEnd() {
        var state = waitingForEvening()
        XCTAssertNil(state.dueWake(at: evening - 1))
        XCTAssertEqual(state.handle(.wakeTaken(evening + 1)), [], "a wake at another moment is not the one asked for")
        XCTAssertEqual(state.record, .open(wakeAt: evening))
        XCTAssertEqual(state.handle(shows([], [.wakeAt(nil)])), [.schedule(nil)])
        XCTAssertNil(state.dueWake(at: .max))
        XCTAssertEqual(state.handle(shows([], [.end(.exited)])), [.schedule(nil), .stop(nil, reason: .dismissed), .release])
        XCTAssertEqual(state.record, .ended)
        XCTAssertEqual(state.handle(.report(.fault(noView))), [], "an ended record stays ended")
        XCTAssertEqual(state.record, .ended)
    }

    /// The record ends while the person swipes (a store answer that ends
    /// it), and the swipe is cancelled: the sheet still goes.
    func testAnEndDuringACancelledSwipeStillDismisses() {
        var state = sheetUp()
        _ = state.handle(.swipeBegan(paywall.shown))
        XCTAssertEqual(state.handle(shows([], [.end(.finished)])), [.schedule(nil), .stop(nil, reason: .finished)])
        XCTAssertEqual(state.handle(.swipeEnded(paywall.shown, completed: false)), [.dismiss(paywall.shown)])
        XCTAssertEqual(state.segments, [State.Segment(pages: [paywall], phase: .leaving)])
        XCTAssertEqual(state.handle(.dismissed(paywall.shown)), [.release])
    }

    // MARK: Letting go

    /// Every event a presenter can still hear once it has let go. None of
    /// them says `release` again or moves the record.
    private func lateEvents() -> [State.Event] {
        [.dismissed(paywall.shown), .presented(paywall.shown), .swipeBegan(paywall.shown),
         .swipeEnded(paywall.shown, completed: true), .swipeEnded(paywall.shown, completed: false),
         shows([paywall], [.dismiss(reason: nil), .wakeAt(evening), .end(.finished)]),
         .report(.fault(noView)), .hostFault(noView), .wakeTaken(evening), .started,
         .presentFailed(paywall.shown, noView), .report(.notStarted(reason: "once")),
         .pagesChanged(paywall.shown, cancelled: false), .pagesChanged(paywall.shown, cancelled: true), .swipeRefused(paywall.shown),
         .edgeSwipeBegan(paywall.shown), .edgeSwipeEnded(paywall.shown, completed: true),
         .edgeSwipeEnded(paywall.shown, completed: false), .edgeSwipeRefused(paywall.shown)]
    }

    private func assertReleasedForGood(_ state: State, file: StaticString = #filePath, line: UInt = #line) {
        var state = state
        XCTAssertTrue(state.released, file: file, line: line)
        let record = state.record
        for event in lateEvents() {
            let effects = state.handle(event)
            XCTAssertFalse(effects.contains(.release), "\(event)", file: file, line: line)
            XCTAssertFalse(effects.contains { if case .present = $0 { true } else { false } }, "\(event)",
                           file: file, line: line)
        }
        XCTAssertEqual(state.record, record, file: file, line: line)
    }

    /// The record ends while the sheet is up: the edge stops at once, and
    /// the presenter lets go only once UIKit has finished the dismissal.
    func testAnEndReleasesOnceTheDismissalIsOver() {
        var state = sheetUp()
        XCTAssertEqual(state.handle(shows([], [.end(.finished)])), [.schedule(nil), .stop(nil, reason: .finished), .dismiss(paywall.shown)])
        XCTAssertFalse(state.released, "the sheet is still leaving")
        XCTAssertEqual(state.handle(.dismissed(paywall.shown)), [.release])
        assertReleasedForGood(state)
    }

    /// The person's swipe takes the sheet, the machine hears the swipe, and
    /// its answer ends the record: the presenter lets go then, with the end.
    func testASwipeThatTookTheSheetThenTheEndReleasesWithTheEnd() {
        var state = sheetUp()
        _ = state.handle(.swipeBegan(paywall.shown))
        XCTAssertEqual(state.handle(.swipeEnded(paywall.shown, completed: true)), [.swipe(paywall.shown, .down)])
        XCTAssertFalse(state.released, "the record is still open")
        XCTAssertEqual(state.handle(shows([], [.end(.finished)])), [.schedule(nil), .stop(nil, reason: .dismissed), .release])
        assertReleasedForGood(state)
    }

    /// The record ends while the person swipes, and the swipe takes the
    /// sheet: the presenter lets go when the swipe is over.
    func testAnEndDuringASwipeThatTakesTheSheetReleasesAfterIt() {
        var state = sheetUp()
        _ = state.handle(.swipeBegan(paywall.shown))
        XCTAssertEqual(state.handle(shows([], [.end(.finished)])), [.schedule(nil), .stop(nil, reason: .finished)])
        XCTAssertFalse(state.released, "UIKit is still running the swipe")
        XCTAssertEqual(state.handle(.swipeEnded(paywall.shown, completed: true)), [.release])
        assertReleasedForGood(state)
    }

    /// A fault while the sheet is still going up: it goes once it is up,
    /// and the presenter lets go after that.
    func testAFaultWhileTheSheetArrivesReleasesAfterItHasGone() {
        var state = State()
        _ = state.handle(.started)
        _ = state.handle(shows([paywall]))
        XCTAssertEqual(state.handle(.report(.fault(noView))), [.schedule(nil), .stop(noView, reason: .fault)])
        XCTAssertFalse(state.released)
        XCTAssertEqual(state.handle(.presented(paywall.shown)), [.dismiss(paywall.shown)])
        XCTAssertFalse(state.released)
        XCTAssertEqual(state.handle(.dismissed(paywall.shown)), [.release])
        assertReleasedForGood(state)
    }

    /// A fault while the person swipes: the presenter lets go when the swipe
    /// takes the sheet, or, when the person lets go of it, after the
    /// dismissal the fault asked for.
    func testAFaultDuringASwipeReleasesWhenTheSheetHasGone() {
        let step = NuxMachineEdgeFault(code: "engine.step", detail: "closed")
        var taken = sheetUp()
        _ = taken.handle(.swipeBegan(paywall.shown))
        XCTAssertEqual(taken.handle(.report(.fault(step))), [.schedule(nil), .stop(step, reason: .fault)])
        XCTAssertEqual(taken.handle(.swipeEnded(paywall.shown, completed: true)), [.release])
        assertReleasedForGood(taken)

        var kept = sheetUp()
        _ = kept.handle(.swipeBegan(paywall.shown))
        _ = kept.handle(.report(.fault(step)))
        XCTAssertEqual(kept.handle(.swipeEnded(paywall.shown, completed: false)), [.dismiss(paywall.shown)])
        XCTAssertFalse(kept.released)
        XCTAssertEqual(kept.handle(.dismissed(paywall.shown)), [.release])
        assertReleasedForGood(kept)
    }

    /// A fault with nothing shown (the evening wake's route has no view),
    /// a presentation that failed, and an edge that never opened: the
    /// presenter lets go with the fault.
    func testAFaultWithNoSheetReleasesWithTheFault() {
        var waiting = waitingForEvening()
        XCTAssertEqual(waiting.handle(.report(.fault(noView))), [.schedule(nil), .stop(noView, reason: .fault), .release])
        assertReleasedForGood(waiting)

        var failed = State()
        _ = failed.handle(.started)
        _ = failed.handle(shows([paywall]))
        let noHost = NuxMachineEdgeFault(code: "edge.no-host", detail: "the host is off screen")
        XCTAssertEqual(failed.handle(.presentFailed(paywall.shown, noHost)), [.schedule(nil), .stop(noHost, reason: .fault), .release])
        assertReleasedForGood(failed)

        var neverOpened = State()
        let open = NuxMachineEdgeFault(code: "edge.open", detail: "the plan did not compile")
        XCTAssertEqual(neverOpened.handle(.hostFault(open)), [.schedule(nil), .stop(open, reason: .fault), .release])
        assertReleasedForGood(neverOpened)
    }

    /// An open record keeps everything, with nothing shown as with
    /// something: after "Not now", across its wake, and while nothing is
    /// presented.
    func testAnOpenRecordWithNoSheetIsNotReleased() {
        var state = waitingForEvening()
        XCTAssertFalse(state.released)
        XCTAssertEqual(state.handle(.wakeTaken(evening)), [.schedule(nil)])
        XCTAssertEqual(state.handle(shows([], [.wakeAt(evening + 1)])), [.schedule(evening + 1)])
        XCTAssertEqual(state.handle(.dismissed(paywall.shown)), [])
        XCTAssertEqual(state.handle(.swipeEnded(paywall.shown, completed: true)), [])
        XCTAssertEqual(state.segments, [])
        XCTAssertEqual(state.record, .open(wakeAt: evening + 1))
        XCTAssertFalse(state.released)

        var started = State()
        XCTAssertEqual(started.handle(.started), [])
        XCTAssertFalse(started.released)
    }

    // MARK: A start that did not happen

    /// The machine said the start did not happen, and nothing is wrong: the
    /// record is declined, nothing is shown, the edge is stopped and closed
    /// as for an end, with no fault to log, and the presenter lets go at
    /// once. So it is whether the report comes first, as the presenter
    /// sends it, or after the record's start, before anything is shown or
    /// asked for.
    func testAStartThatDidNotHappenReleasesWithNoSegmentsAndNoFault() {
        var first = State()
        XCTAssertEqual(first.handle(.report(.notStarted(reason: "once"))), [.stop(nil, reason: .cancelled), .release])
        XCTAssertEqual(first.record, .declined)
        XCTAssertEqual(first.segments, [])
        XCTAssertEqual(first.wanted, [])
        assertReleasedForGood(first)

        var afterStart = State()
        _ = afterStart.handle(.started)
        XCTAssertEqual(afterStart.handle(.report(.notStarted(reason: "unstarted"))), [.stop(nil, reason: .cancelled), .release])
        XCTAssertEqual(afterStart.record, .declined)
        XCTAssertEqual(afterStart.segments, [])
        assertReleasedForGood(afterStart)
    }

    /// A start that did not happen changes nothing for a record that is
    /// open and shows something, or waits for its wake, or for one that is
    /// final.
    func testAStartThatDidNotHappenChangesNothingForARecordThatIsOpenOrFinal() {
        var up = sheetUp()
        let shown = up
        XCTAssertEqual(up.handle(.report(.notStarted(reason: "once"))), [])
        XCTAssertEqual(up, shown, "a start that did not happen moved the open record")

        var waiting = waitingForEvening()
        let asked = waiting
        XCTAssertEqual(waiting.handle(.report(.notStarted(reason: "once"))), [])
        XCTAssertEqual(waiting, asked, "a start that did not happen moved the record that waits")

        var ended = sheetUp()
        _ = ended.handle(shows([], [.end(.finished)]))
        _ = ended.handle(.dismissed(paywall.shown))
        let over = ended
        XCTAssertEqual(ended.handle(.report(.notStarted(reason: "once"))), [])
        XCTAssertEqual(ended, over)
        XCTAssertEqual(ended.record, .ended)
    }
}
#endif
