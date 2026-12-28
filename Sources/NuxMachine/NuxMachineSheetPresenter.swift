#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import CoreText
import Foundation
import NuxEngine
import os
import UIKit

/// How child routes (`push`, `sheet`, `cover`) are presented when a presenter
/// embeds its root segment inside an inline container.
package enum NuxMachinePresentationMode: Equatable, Sendable {
    case automatic
    case inlineOnly
    case nativeModals
}

/// Whether a presenter's record wants a native page (it is open and shows
/// one) and whether one is up, for a host that runs more than one.
package struct NuxMachineScreenClaim: Equatable, Sendable {
    package let wants: Bool
    package let showing: Bool

    package init(wants: Bool, showing: Bool) {
        self.wants = wants
        self.showing = showing
    }
}

/// What a host can show about the record a presenter runs.
package struct NuxMachineSheetStatus: Equatable, Sendable {
    package enum Record: Equatable, Sendable {
        /// No record has started.
        case notStarted
        /// The record is open, and asks for a wake at this moment (milliseconds
        /// since the Unix epoch) or at none.
        case open(wakeAt: Int64?)
        /// The record ended normally.
        case ended
        /// A fault stopped everything, with its code.
        case fault(String)
        /// The start did not happen, and nothing is wrong: the machine
        /// started no record for the event (no entry starts on it, or one
        /// declined it, `once` say). Nothing was shown, and the host can let
        /// go of the presenter. Heard on its own, never after `open`.
        case didNotStart
    }

    /// The record's root slot `plan`, as last read: an enum value's name.
    package var plan: String?
    package var record: Record

    package init(plan: String?, record: Record) {
        self.plan = plan
        self.record = record
    }
}

/// Shows what an edge shows with UIKit, and performs the rows it reports.
///
/// - What is shown is each report's stack, cut into segments
///   ([`NuxMachineSheetState.cut(_:)`]). Each segment is one native
///   presentation ([`NuxMachineSegmentController`]), a navigation
///   controller with its bar hidden, presented from the segment below it
///   (the host's view controller for the bottom one), holding one page for
///   each of its entries: a sheet presents its pages as a native sheet at
///   the heights its row writes (the large detent when it writes none); a
///   cover, or a first entry that says `push` or nothing, as a native cover
///   over the whole screen, which has no swipe down. Each later push is a
///   page pushed inside the segment below it, with the platform's push.
///   A row that says `fade`, `none` or `move` is not presented: it is drawn
///   inside the page beneath it, which plays its arrival and its leaving. A
///   first entry is a cover whatever it says.
/// - When a report no longer shows a segment, it is dismissed, with every
///   one above it; when a kept segment's pages differ, they are set in one
///   change, which UIKit animates as a push when the new top page is new
///   and as a pop when it is a kept one; and what is missing is presented,
///   one at a time, once UIKit has finished the transition before it
///   ([`NuxMachineSheetState`]).
/// - Nothing crosses a native push: each page has its own player and its
///   own instances, so an element on two pages is two instances, and the
///   page slides in with the platform's push. Going back is the platform's
///   pop to the page as it was left.
/// - What a swipe down on a sheet does is the machine's answer for the
///   sheet's own entry, which reads the page on top of it, read with what
///   is shown after every delivery and every round, and handed to the
///   segment with each report, since UIKit asks before a drag begins:
///   - stays: the native dismissal is held; UIKit's attempt is delivered as
///     a swipe once, and it does nothing;
///   - presses: the native dismissal is held (the control does not cleanly
///     dismiss the sheet, e.g. opens a confirmation dialog); UIKit's attempt
///     is delivered as a swipe once: the press of the control its row's
///     `swipe=` names, then whatever that does;
///   - closes or pressesInteractive: the native dismissal runs 1:1 under
///     the finger, and when it completes (not when the person lets go) the
///     swipe is delivered so the machine closes the entry or runs the clean
///     dismiss control handler.
///   The answer can change between the read and the delivery, so the
///   presenter acts on what the machine did, through what it then shows: a
///   held swipe that closes dismisses the sheet natively, and a completed
///   one that does not close or cleanly dismiss presents the sheet again
///   (`machine.swipe.changed`). A cancelled swipe sends nothing, and so
///   does a swipe or an escape on a sheet whose loading screen is up.
/// - What a swipe back from the edge on a pushed page does is the
///   machine's answer for that page, read and handed over the same way, and
///   asked when the navigation controller's own pop recognizer, which
///   keeps working with the bar hidden, is about to begin:
///   - stays or presses: the pop does not begin, and the swipe is
///     delivered once as held;
///   - closes or pressesInteractive: the native pop runs 1:1 under the
///     finger, and when it completes (not when the person lets go) the
///     swipe is delivered so the machine closes the page or runs the clean
///     back control handler. The answer can change in between: a held swipe
///     that closes gets the machine's pop, and a completed pop that no
///     longer cleanly pops is pushed back (`machine.swipe.changed`).
///   A page at the bottom of its segment takes no edge swipe. A pushed page
///   inside a sheet can take both gestures: each reads its own answer, and
///   UIKit gives the touch to one of the two recognizers.
/// - A link the person opened reaches the record as its address
///   ([`navigate(to:)`]). While the record is open and the edge's last
///   report shows a page, the presenter is the Experience on screen that
///   takes addresses ([`ExperienceAddresses.onScreen`]): it fills that slot
///   when a page is first shown and clears it when none is (the record
///   waits for a wake or an answer) or the record ends, and a freed
///   presenter leaves it empty. Whether an address is taken is answered at once from the
///   plan (`nux_machine_navigate_would`), and the address is then delivered
///   in the loop's lane, after every wake due by then. The answer can change
///   in between (the record ended): the delivery's answer is logged, and a
///   different one too (`machine.navigate.changed`).
/// - The screen reader's escape on a page is the gesture it stands for
///   ([`NuxMachineSegmentController.escape(from:)`]): a swipe back on a
///   pushed page, else a swipe down on a sheet, else nothing.
/// - `wake at` sets a timer that delivers `wake` if the app is still running
///   at that moment. A later `wake at` replaces it, and the record's end
///   cancels it. The machine takes a wake only at the moment it asked for,
///   and no event earlier than its last, so a due wake is delivered at its
///   own moment before any frame or close that comes after it, and a timer
///   that fires late (the app was suspended) catches up one wake at a time.
///   Waits that outlive the app are not built.
/// - `end` stops the loop, cancels the timer and closes the edge.
/// - A start the machine says did not happen, with nothing wrong (no entry
///   starts on the event, or one declined it, `once` say), is no fault: the
///   host hears `didNotStart` and never `open` first, nothing is presented,
///   the edge is closed as for an end, which cancels its asks of the byte
///   source, and the presenter lets go. The record is open only once the
///   edge's first answer to the start is not that one.
/// - Every fault takes one path: every segment is dismissed, the code is
///   logged, and everything stops.
/// - A page whose files have not arrived is presented all the same, over a
///   loading screen ([`NuxMachineScreenViewController.assets`]). After
///   [`recoveryAffordanceDelay`], or at once when a file fails, the recovery
///   screen and a close show; each failed file is logged by path. Try Again
///   asks the edge for the failed files again. The close tells the edge the
///   host's own fault, `first_frame.deadline`, and the fault's path takes
///   everything down.
/// - The session is drawn in light or dark as the SDK's experiences are:
///   the app's fixed scheme ([`colorSchemeMode`]) is forced on each native
///   presentation, `system` following the phone, and the scheme is read
///   from what UIKit then says ([`ExperienceColorScheme.init(drawnBy:host:)`]).
///   The session is told it before its start, so the first frame is drawn
///   in it, and again before the first frame (or close, or wake) after it
///   changes. One environment holds for the session: sheets and covers
///   over one another share it.
/// - The person's body text size is told on the same path, as one more
///   field of the environment: read from the same traits as the scheme
///   ([`textTraits`]), the way the SDK's experience screens read it
///   ([`bodyTextSize(in:)`]), and told with it, once per value, before the
///   start and before the first frame after it changes. One `rem` of the
///   session's pages is that size.
/// - Each of the phone's eleven text styles is told with it, from the same
///   traits ([`environment(dark:in:reduceMotion:)`]): the size and weight
///   UIKit gives the style there, which a page's `font=title1` draws at.
/// - Whether the person asked to reduce motion is told on the same path
///   ([`motionReduced`]), when the phone's setting changes
///   ([`observeNotices()`]) or a test stands in for it
///   ([`reducesMotion`]). The session reads it to choose a `move` row's
///   step; the presenter never chooses by it.
/// - Each page is told where it is shown, its place
///   ([`NuxMachineScreenViewController.place`]): the insets of the
///   segment it is in, which its Screen fills to every edge, a cover's the
///   screen's and a sheet's its own, for a pushed page too. Its place is
///   told before its first
///   frame is drawn, and again before the next frame after a rotation, a
///   change of size or of the safe area; the same place is told once, and
///   it goes when its presentation does ([`NuxMachineToldPlaces`]).
/// - Whether the person is in the app is told on the same path
///   ([`presence(here:)`]): she leaves when the app enters the background
///   and comes back when it is about to enter the foreground, as the SDK's
///   lifecycle tells the Nux host, whose device tells the presenter. An
///   inactive app
///   (the app switcher, a system alert over it) is still hers. Each notice
///   is kept as it is received, with the clock's moment then, in order
///   ([`NuxMachinePresence`]), and nothing is merged: away and back
///   received while the loop's lane is held are two changes. Each run of
///   the lane, whatever runs it (a notice's own, a frame, a close, the
///   timer), first tells each notice received by the run's moment, in
///   turn, at its own moment: for a departure, each wake due by its moment
///   first, as here, then away; for a return, here first, so the machine
///   delivers each wake she missed with her away inside that one call. A
///   notice received after the run's moment (while the run waited on a
///   delivery) is not told early: it waits for the next run, and its own
///   run is at no earlier moment than it, so none is left behind. A value
///   the same as the one last told is not told again. A wake the timer
///   delivers while she is away and the app still runs is delivered as
///   any other, and the machine judges it with her away.
///
/// What the presenter owns has one end of life. The edge with its session,
/// the loop that runs its frames, the Screens, and the wake timer are let
/// go of exactly once, when the state says `release`: the record is ended,
/// faulted or declined and no native presentation is on screen or in a
/// transition.
/// An open record keeps them all, with nothing shown too (waiting for its
/// wake after "Not now"). The presenter lets go at once, and work already in
/// the loop's lane (the edge's close among it) holds what it uses until it
/// is over, so they are freed when the lane drains. A presenter freed while
/// its record is still open leaves nothing scheduled behind: its wake timer
/// is cancelled and its loop stopped ([`NuxMachineSheetSchedule`]).
/// Events that arrive after the release (a UIKit completion, a late report)
/// find a final state and change nothing, and the status keeps the record's
/// end and the last plan read.
///
/// Where the presenter is lives in one [`NuxMachineSheetState`]; every
/// event (an edge report, a UIKit transition's start or end, the timer, a
/// failure) goes through [`send`], and the effects it returns are the only
/// UIKit, timer and edge work the presenter does. The presenter keeps one
/// segment controller for each segment the state holds and one Screen
/// controller for each of its pages, and nothing else about them. What the
/// host shows is derived from that state.
///
/// The presenter learns what the machine did only from the edge's reports,
/// which the edge's owner callback posts to an inbox and the presenter takes
/// right after the call that made them. Every call the presenter or the
/// loop makes to the edge runs in the loop's lane, one at a time, so a
/// wake, a frame and a close reach the edge in the order of their moments.
/// Rows can arrive after the last presentation is gone (a purchase answered
/// after a swipe down): they have nothing to draw into and are no fault.
@MainActor
package final class NuxMachineSheetPresenter: NSObject, UISheetPresentationControllerDelegate,
    ExperienceAddressTaker
{
    /// What the host shows: the plan last read from the record, and the
    /// record's state as the presenter's state has it.
    package var status: NuxMachineSheetStatus {
        NuxMachineSheetStatus(plan: plan, record: Self.record(state.record))
    }

    /// What the bottom page is presented from. A host that runs more than
    /// one presenter moves it to what is on top when it unblocks one that
    /// shows no page, since what was on top when the record started may be
    /// another record's page, gone by then.
    package weak var host: UIViewController? {
        didSet {
            guard host !== oldValue else { return }
            updateHostTraitObserver(active: !ended)
            refreshCachedColorScheme()
            environmentDirty = true
            loop?.requestFrame()
        }
    }
    private weak var observedHost: UIViewController?
    private var hostTraitRegistration: AnyObject?
    private var cachedColorScheme: ExperienceColorScheme = .light
    private var environmentDirty = true
    package private(set) var environmentEvaluationCountForTesting = 0
    package var cachedColorSchemeForTesting: ExperienceColorScheme { cachedColorScheme }
    private let onStatus: @MainActor (NuxMachineSheetStatus) -> Void
    private var state = NuxMachineSheetState()
    /// The root slot `plan` as last read from the edge, for the host to show.
    private var plan: String?
    /// The status the host was last told, so it hears only changes.
    private var told = NuxMachineSheetStatus(plan: nil, record: .notStarted)
    private var loop: NuxMachineScreenLoop?
    /// The Screen controller of each page the state holds, by its entry.
    private var controllers: [NuxMachineShown: NuxMachineScreenViewController] = [:]
    /// The controller of each segment the state holds, by the segment's
    /// identity.
    private var segments: [NuxMachineShown: NuxMachineSegmentController] = [:]
    private let reports = NuxMachineReportInbox()
    /// Events waiting for [`send`], which handles one at a time.
    private var events: [NuxMachineSheetState.Event] = []
    private var sending = false
    /// The wake timer and the loop, which outlive nothing of the
    /// presenter's.
    private let scheduled = NuxMachineSheetSchedule()
    private var started = false
    /// Opening its edge inside [`start(_:open:)`], before `loop` is installed:
    /// notices handed over by the device while lending are kept for the start.
    private var opening = false
    /// Its host ended it ([`end()`]): it moves no more.
    private var ended = false
    private let logger = Logger(subsystem: "io.nuxie.sdk", category: "NuxMachine")
    /// A session of the same plan with no record, which answers only
    /// whether an address would be taken, on the main actor. The edge's own
    /// session is in use on the edge's actor whenever the lane is, and a
    /// call into a session while another runs is refused (`busy`) on both
    /// sides, so the answer cannot be read from it at once. The answer
    /// depends on the plan alone, so this one gives the same. Compiled at
    /// the start beside the edge's own session, never when a link arrives.
    // UNIV-7494 makes `nux_machine_navigate_would` take the plan, not a session.
    private var addressSession: NuxMachineSession?
    /// Whether the presenter last filled the slot ([`takesAddresses`]).
    private var fillsSlot = false

    /// The machine's answer for each address the presenter delivered,
    /// oldest first, for checks.
    package private(set) var navigationsDelivered: [Bool] = []

    /// The wake timer while one is set, for checks.
    package var scheduledWake: (any DispatchSourceTimer)? { scheduled.wake }

    /// The moments of the wakes the presenter delivered itself (its timer's,
    /// or one due before a frame or a close), oldest first, for checks. A
    /// wake the machine delivers inside a presence call is not among them.
    package private(set) var wakesDelivered: [Int64] = []

    /// The notices that the person left or came back, as received and not
    /// yet told, oldest first ([`presence(here:at:)`]).
    private var received = NuxMachinePresenceNotices()

    /// The notices received and not yet told, oldest first, for checks.
    package var presencesWaiting: [NuxMachinePresence] { received.waiting }

    /// Each presence the session was told, with the moment it was told at,
    /// oldest first, for checks.
    package private(set) var presencesTold: [NuxMachinePresence] = []

    /// Whether the session was last told the person is in the app: the one
    /// told value. A session starts with her here.
    package private(set) var here = true

    /// A test seam, not public API.
    ///
    /// How far the clock the machine reads runs ahead of the wall clock, in
    /// milliseconds. Zero, the wall clock itself, unless a test host moves
    /// it: the SDK never sets it. Every moment the presenter and its loop
    /// hand the edge is read from that clock ([`machineNow`]), and the wake
    /// timer fires when that clock reaches the wake's moment. Moving it sets
    /// the timer again, so a wake the move made due fires at once, through
    /// the timer, as it would have at its moment.
    package var clockAhead: Int64 = 0 {
        didSet {
            guard clockAhead != oldValue, case .open(let moment?) = state.record else { return }
            schedule(moment)
        }
    }

    /// The clock the machine reads: the wall clock, [`clockAhead`] on.
    private func machineNow() -> Int64 {
        nuxieMachineNow() + clockAhead
    }

    /// A test seam, not public API.
    ///
    /// How long a page waits for its files on the loading screen before the
    /// recovery screen and the close show, in seconds. Five, as the SDK's
    /// experience screens wait; a test sets it to 0. Each Screen takes the
    /// value when it is presented.
    package var recoveryAffordanceDelay: TimeInterval = 5.0

    /// The scheme the app fixes for its experiences: `system` (the default)
    /// follows the phone, `light` or `dark` overrides it, on every native
    /// presentation, as the SDK's experience controller applies it.
    package var colorSchemeMode: ExperienceColorSchemeMode = .system {
        didSet {
            guard oldValue != colorSchemeMode else { return }
            for controller in controllers.values { applyColorSchemeMode(to: controller) }
            for segment in segments.values { applyColorSchemeMode(to: segment) }
            refreshCachedColorScheme()
            environmentDirty = true
            loop?.requestFrame()
        }
    }

    /// Whether the session is told the person asked to reduce motion: none
    /// (the default) follows the phone's Reduce Motion setting, and true or
    /// false stands in for it. A test sets it, since a simulator's setting
    /// does not reliably reach a running app; an app has no reason to. The
    /// session reads it to choose a `move` row's step, and a change is told
    /// before the next frame, as any change of the environment is.
    package var reducesMotion: Bool? {
        didSet {
            guard oldValue != reducesMotion else { return }
            environmentDirty = true
            loop?.requestFrame()
        }
    }

    /// Whether the session is told to reduce motion now: the stand-in when
    /// one is set, else the phone's setting.
    package var motionReduced: Bool {
        reducesMotion ?? phoneReducesMotion()
    }

    /// The phone's Reduce Motion setting as the presenter reads it, which a
    /// check replaces to change it the way the phone does, with only the
    /// notice to say so.
    package var phoneReducesMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled } {
        didSet { environmentDirty = true }
    }

    /// Optional stand-in for Reduce Transparency (tests); `nil` follows the phone setting.
    package var reducesTransparency: Bool? {
        didSet {
            guard oldValue != reducesTransparency else { return }
            environmentDirty = true
            loop?.requestFrame()
        }
    }

    /// Whether the session is told to reduce transparency now.
    package var transparencyReduced: Bool {
        reducesTransparency ?? phoneReducesTransparency()
    }

    /// The phone's Reduce Transparency setting as the presenter reads it.
    package var phoneReducesTransparency: () -> Bool = { UIAccessibility.isReduceTransparencyEnabled } {
        didSet { environmentDirty = true }
    }

    /// Optional stand-in for hardware haptic capability (tests); `nil` reads
    /// `CHHapticEngine.capabilitiesForHardware().supportsHaptics`.
    package var supportsHapticsOverride: Bool? {
        didSet {
            guard oldValue != supportsHapticsOverride else { return }
            environmentDirty = true
            loop?.requestFrame()
        }
    }

    /// Whether the session is told the device supports haptics now.
    package var hapticsSupported: Bool {
        supportsHapticsOverride ?? phoneSupportsHaptics()
    }

    /// Hardware haptic capability reader, replaceable in tests.
    package var phoneSupportsHaptics: () -> Bool = { NuxDefaultHapticEngine.hardwareSupportsHaptics } {
        didSet { environmentDirty = true }
    }

    /// Close reason recorded when this presenter stopped its edge, so concurrent
    /// host cleanup (`PrimerDevice.recordOver`) preserves `.finished` semantics.
    package private(set) var closeReason: NuxMachineCloseReason?

    /// The environment the session was last told, for checks. None before
    /// the start.
    package private(set) var environment: NuxMachineEnvironment?

    /// The place each presented Screen was last told: the one copy.
    private var toldPlaces = NuxMachineToldPlaces()

    /// The place each presented Screen was last told, for checks.
    package var places: [NuxMachineShown: NuxMachineScreenPlace] { toldPlaces.places }

    /// The edge while the presenter holds it, for checks.
    package var edge: NuxMachineEdge? { loop?.edge }

    /// The loop while the presenter holds it, for checks: a check can hold
    /// its lane.
    package var screenLoop: NuxMachineScreenLoop? { loop }

    /// Delivers a synthesized edge report directly into the presenter state
    /// machine, for deterministic unit tests.
    package func deliverReportForTesting(_ report: NuxMachineEdgeReport) {
        send(.report(report))
    }

    /// Whether the presenter may open a native page: while it is blocked,
    /// what the record shows is kept and nothing new is presented, and
    /// once it is not, what the record shows then is presented. Nothing is
    /// queued. A page already up stays. The host that runs more than one
    /// presenter sets it, so one page shows at a time.
    package var blocked = false {
        didSet {
            guard blocked != oldValue else { return }
            send(.blocked(blocked))
        }
    }

    /// Hears whether the record wants a native page and whether one is up,
    /// each time either changes.
    package var onScreenClaim: (@MainActor (NuxMachineScreenClaim) -> Void)?

    /// Told once per `(shown, box)` when an island on any presented Screen
    /// cannot be placed. Non-fatal; ends and dismisses nothing.
    package var onIslandUnplaced: (@MainActor (NuxMachineUnplacedIsland) -> Void)?

    /// Optional observer invoked on the main actor for every edge report
    /// applied by this presenter (exposing `.dismiss(reason:)`, `.end(...)`,
    /// and `.fault(...)` without duplicating presenter state).
    package var onEdgeReport: (@MainActor (NuxMachineEdgeReport) -> Void)?

    /// Told on the main actor when navigation crosses onto a hosted `surface="web"`
    /// route and the host should prepare/open the web surface session while keeping
    /// the native stack held.
    package var onOpenWebSurface: (@MainActor (NuxMachineOpenWebSurface) -> Void)?
    /// Told once when the first Screen view controller opens for this presenter.
    package var onFirstScreenOpened: (@MainActor () -> Void)?
    /// Told once when the first Screen presents its initial visible Metal frame,
    /// optionally carrying the drawable's monotonic presentation timestamp in
    /// uptime nanoseconds.
    package var onFirstVblankPainted: (@MainActor (UInt64?) -> Void)?
    /// Told when a Screen displays its loading shimmer.
    package var onLoadingShimmerShown: (@MainActor () -> Void)?

    private var reportedFirstScreenOpened = false
    private var reportedFirstVblankPainted = false

    /// Inline container controller when embedding the root segment directly
    /// inside a host view (`NuxView` / `NuxViewController`), or `nil` for
    /// standard modal presentation over `host`.
    private weak var inlineContainer: UIViewController?
    /// Presentation mode for child routes when `inlineContainer` is set.
    package var presentationMode: NuxMachinePresentationMode = .nativeModals
    /// Segment identifiers currently mounted as child view controllers of
    /// `inlineContainer` rather than modally presented.
    private var inlineSegmentIDs: Set<NuxMachineShown> = []
    /// Outgoing inline segments kept briefly underneath an incoming inline
    /// replacement until the replacement renders its first Metal frame, avoiding
    /// exposing the host background between root-replaced screens.
    private var retiringInlineSegments: [NuxMachineSegmentController] = []
    /// The inline replacement segment currently waiting on its top page's first
    /// Metal frame (or crossfade completion) before detaching `retiringInlineSegments`.
    private weak var awaitingInlineReplacement: NuxMachineSegmentController?
    /// Deferred `presentationSettled` pages for an inline replacement running
    /// the 180ms `UIView.animate` fade, flushed once the fade completes (or on
    /// early reveal while still mounted and on screen) and dropped if
    /// dismissed/replaced/ended first.
    private var pendingInlineFadeSettlement: (segment: NuxMachineSegmentController, pages: [NuxMachineShown])?
    /// Deferred `presentationSettled` pages for inline segments mounted into a
    /// detached container (`window == nil`, e.g. `NuxViewController.viewDidLoad`),
    /// flushed in bottom-to-top order once attached to a `UIWindow` and pruned
    /// if dismissed, replaced, or ended first.
    private var pendingInlineWindowSettlements: [(segment: NuxMachineSegmentController, pages: [NuxMachineShown])] = []
    /// Segments whose previous animated `setPages` was cancelled by UIKit, so
    /// the immediate reconciliation retry runs non-animated and converges in
    /// one step rather than looping if UIKit keeps cancelling animations.
    private var nonAnimatedRetrySegmentIDs: Set<NuxMachineShown> = []
    /// Optional hook invoked whenever native page settlements are emitted, for tests.
    package var onPresentationSettledForTesting: (@MainActor ([NuxMachineShown]) -> Void)?
    /// Whether any mounted segment still has a UIKit presentation, page change, or dismissal in flight.
    package var hasInFlightSegmentTransitionForTesting: Bool {
        state.segments.contains { $0.phase != .up }
    }
    /// Active UIKit native interactive transitions fenced via `presentationBeginNativeInteractive`.
    private var activeNativeInteractive: Set<NuxMachineShown> = []

    /// What the presenter last told [`onScreenClaim`].
    private var claimed = NuxMachineScreenClaim(wants: false, showing: false)

    /// Whether the record wants a native page and whether one is up, as
    /// [`onScreenClaim`] last heard.
    package var screenClaim: NuxMachineScreenClaim { claimed }

    /// The pages [`end()`] is taking down that UIKit has not yet said are down.
    private var pagesGoing = 0

    /// Tell [`onScreenClaim`] `claim` if it is not what it last heard.
    private func claim(_ claim: NuxMachineScreenClaim) {
        guard claim != claimed else { return }
        claimed = claim
        onScreenClaim?(claim)
    }

    /// UIKit has said a page [`end()`] is taking down is down: once the last
    /// is, no page shows.
    private func pageDown() {
        pagesGoing -= 1
        if pagesGoing == 0 { claim(NuxMachineScreenClaim(wants: false, showing: false)) }
    }

    /// What the session was last told of the screen and the connection, so
    /// the same is told once.
    private var toldWorld: [NuxMachineWorldWord] = []

    /// A presenter that presents from `host` and tells `onStatus` what the
    /// host can show.
    package init(host: UIViewController, onStatus: @escaping @MainActor (NuxMachineSheetStatus) -> Void) {
        self.host = host
        self.onStatus = onStatus
        super.init()
        refreshCachedColorScheme()
        updateHostTraitObserver(active: true)
    }

    /// A presenter that embeds its root segment directly inside `inlineContainer`
    /// as a child view controller, handling child `sheet`/`cover` routes according
    /// to `presentationMode`.
    package convenience init(
        inlineContainer: UIViewController,
        presentationMode: NuxMachinePresentationMode = .automatic,
        onStatus: @escaping @MainActor (NuxMachineSheetStatus) -> Void
    ) {
        self.init(host: inlineContainer, onStatus: onStatus)
        self.inlineContainer = inlineContainer
        self.presentationMode = presentationMode
    }

    /// Start a record on `event`, with its `values` by name, in the edge
    /// `open` makes (handed the inbox the presenter takes its reports
    /// from), beside a session of the same plan with no record that
    /// answers whether an address would be taken; each presentation the
    /// machine shows is drawn from the plan's own views and presented
    /// natively. A presenter starts once. An edge that would not open is a
    /// host fault.
    ///
    /// The start runs in the loop's lane but is no delivery of the loop's
    /// ([`NuxMachineDelivery`]): it runs before the loop does, and no
    /// record is open before it, so no wake is due to catch up on and no
    /// Screen has a place to tell. It tells the environment and the
    /// notices received before it itself, and takes its reports in its own
    /// way, the start first unless it did not happen ([`takeStartReports()`]).
    package func start(
        event: String,
        values: [NuxMachineNamedValue] = [],
        open: (_ onReport: @escaping @Sendable (NuxMachineEdgeReport) -> Void) throws
            -> (edge: NuxMachineEdge, addresses: NuxMachineSession)
    ) async {
        await start(.event(event, values: values), open: open)
    }

    /// Start a record on `beginning`, an event or a copy the server gave,
    /// as [`start(event:values:open:)`] starts one on an event. A copy the
    /// session does not take starts nothing, as an event no entry starts on.
    package func start(
        _ beginning: NuxMachineBeginning,
        open: (_ onReport: @escaping @Sendable (NuxMachineEdgeReport) -> Void) throws
            -> (edge: NuxMachineEdge, addresses: NuxMachineSession)
    ) async {
        guard !started else { return }
        started = true
        let edge: NuxMachineEdge
        do {
            let inbox = reports
            // Made where the edge's own session is, so an opened link is
            // answered without opening anything.
            opening = true
            defer { opening = false }
            let opened = try open { inbox.post($0) }
            edge = opened.edge
            addressSession = opened.addresses
        } catch {
            send(.hostFault(error as? NuxMachineEdgeFault
                ?? NuxMachineEdgeFault(code: "edge.open", detail: "\(error)")))
            return
        }
        // The loop's clock is the presenter's, and its two halves are the
        // presenter's part of every delivery to the edge, a frame's and
        // every other call's: catch up to its moment first, and after it
        // take its reports and read the plan. The loop is the presenter's,
        // so they hold the presenter weakly. A field holds them past the
        // presenter's release, so an edit made before the stop still
        // reaches the edge before the close; one that runs after the close
        // calls the closed edge and gets `.stopped`. Once the presenter is
        // gone the halves do nothing, and while it lives on without its
        // loop they find no edge to catch up or read the plan from, and the
        // reports they take come after the record's end, which moves the
        // state no more.
        let loop = NuxMachineScreenLoop(
            edge: edge,
            clock: { [weak self] in self?.machineNow() ?? nuxieMachineNow() },
            before: { [weak self] now in await self?.catchUp(to: now) },
            after: { [weak self] in
                self?.takeReports()
                await self?.readPlan()
            })
        loop.onFault = { [weak self] fault in
            self?.takeReports()
            self?.send(.hostFault(fault))
        }
        self.loop = loop
        observeNotices()
        logger.info("machine.start \(beginning.said, privacy: .public)")
        await loop.lane.inLane {
            // The environment goes first, so the start's first frame is
            // drawn in it; then where the person is, which the session
            // keeps for the start. With no record open the session keeps
            // both and its edge reports nothing for them. The start is the
            // lane run for every notice received before it, so its moment
            // is no earlier than any of theirs.
            let now = max(machineNow(), received.waiting.last?.at ?? .min)
            await tellEnvironment(at: now)
            await tellPresences(by: now)
            // Ended while the environment was told: the record never starts.
            guard !ended else { return }
            switch beginning {
            case .event(let event, let values): await edge.start(event: event, values: values, now: now)
            case .copy(let copy): await edge.copy(copy, now: now)
            case .resumeOrEvent(let event, let values):
                let resumed = await edge.resume(now: now)
                if !resumed && !ended {
                    if let event {
                        await edge.start(event: event, values: values, now: now)
                    } else {
                        send(.hostFault(NuxMachineEdgeFault(
                            code: "edge.start",
                            detail: "no resumable checkpoint and no valid fresh-start event"
                        )))
                    }
                }
            }
            takeStartReports()
            await readPlan()
        }
        guard case .open = state.record else { return }
        scheduled.loop = loop
        loop.start()
    }

    /// Sets a host-supplied `resource client` named `name` from UTF-8 JSON
    /// reactively on the running edge inside the presenter's delivery lane.
    package func setResourceJSON(
        name: String,
        json: String,
        completion: (@MainActor (Result<Void, any Error>) -> Void)? = nil
    ) {
        guard !ended, let loop else {
            completion?(.failure(NuxMachineError.noRecord))
            return
        }
        loop.delivery.post({ [weak self] now -> Result<Void, any Error> in
            guard let edge = self?.loop?.edge else { return .failure(NuxMachineError.noRecord) }
            do {
                try await edge.setResourceJSON(name: name, json: json, now: now)
                return .success(())
            } catch {
                return .failure(error)
            }
        }, then: { result in
            completion?(result)
        })
    }

    /// Tell the record what its host says of the world now: whether the
    /// screen is clear, the connection, or the person's clock. A delivery
    /// in the loop's lane. Before the start, and once the presenter has let
    /// go of its edge, it is dropped: the host tells the session the world
    /// as it opens it. The same clear or connection again is not told.
    package func world(_ word: NuxMachineWorldWord) {
        guard !ended, let loop else { return }
        switch word {
        case .clear, .online:
            guard !toldWorld.contains(word) else { return }
            toldWorld.removeAll { Self.sameKind($0, word) }
            toldWorld.append(word)
        case .clock:
            break
        }
        loop.delivery.post { [weak self] now in
            guard let edge = self?.loop?.edge else { return }
            await edge.world(word, now: now)
        }
    }

    private static func sameKind(_ one: NuxMachineWorldWord, _ other: NuxMachineWorldWord) -> Bool {
        switch (one, other) {
        case (.clear, .clear), (.online, .online), (.clock, .clock): true
        default: false
        }
    }

    /// Programmatically dismiss the currently presented Experience through the
    /// machine so the session produces a normal `Said::Ending` report whenever
    /// the Experience accepts dismissal. Waits for the delivery turn to finish.
    package func dismissPresented() async {
        guard !ended, let loop, let root = state.wanted.first?.shown else { return }
        send(.explicitDismissRequested)
        let edge = loop.edge
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            loop.delivery.post({ now -> NuxMachineSwipeDid in
                let did = await edge.swipe(.down, on: root, now: now)
                if did == .delivered(.stays) {
                    await edge.closed(root, now: now)
                }
                return did
            }, then: { [weak self] did in
                if let self, !self.ended {
                    self.swiped(root, did, native: false)
                }
                continuation.resume()
            })
        }
    }

    /// Whether the presenter's active machine record is currently waiting on a
    /// hosted `surface="web"` handoff.
    package func isWaitingWebSurface() async -> Bool {
        guard !ended, let edge = loop?.edge else { return false }
        return await edge.isWaitingWebSurface()
    }

    /// Resumes an active machine record waiting on a hosted `surface="web"` session
    /// inside the presenter's delivery lane.
    @discardableResult
    package func webSurfaceResume(
        route: String,
        params: [String] = [],
        stateJSON: String = "",
        mode: NuxMachineWebReturnMode = .replace
    ) async -> Bool {
        guard !ended, let loop else { return false }
        let edge = loop.edge
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            loop.delivery.post({ now -> Bool in
                await edge.webSurfaceResume(
                    route: route,
                    params: params,
                    stateJSON: stateJSON,
                    mode: mode,
                    now: now
                )
            }, then: { [weak self] resumed in
                if let self, !self.ended {
                    self.takeReports()
                }
                continuation.resume(returning: resumed)
            })
        }
    }

    /// Cancels an active machine record's pending hosted `surface="web"` handoff
    /// inside the presenter's delivery lane.
    @discardableResult
    package func webSurfaceCancel() async -> Bool {
        guard !ended, let loop else { return false }
        let edge = loop.edge
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            loop.delivery.post({ now -> Bool in
                await edge.webSurfaceCancel(now: now)
            }, then: { [weak self] cancelled in
                if let self, !self.ended {
                    self.takeReports()
                }
                continuation.resume(returning: cancelled)
            })
        }
    }

    /// End the record now, wherever it is, for a host that is shutting
    /// down: its pages go without animation, at once, or one still coming
    /// up as soon as it is up; the loop stops and the
    /// edge closes after the delivery in progress; and the presenter keeps
    /// nothing and moves no more. It tells its host only whether a page is
    /// still up: each page shows until UIKit has taken it down, so its host
    /// puts no other page up meanwhile. A presenter not yet started never
    /// starts.
    package func end() {
        guard !ended else { return }
        ended = true
        started = true
        events = []
        // Dismissing the lowest modal segment takes every modal one above it.
        // Inline segments are detached after any modal child presented on top of them dismisses.
        let inlineIDs = inlineSegmentIDs
        inlineSegmentIDs.removeAll()
        let modalSegments = segments.values.filter { !inlineIDs.contains($0.id) }
        let modalSet = Set(modalSegments.map(ObjectIdentifier.init))
        let lowest = modalSegments.filter {
            guard let below = $0.presentingViewController else { return false }
            return !modalSet.contains(ObjectIdentifier(below))
        }
        if let replacement = awaitingInlineReplacement {
            awaitingInlineReplacement = nil
            replacement.pages.last?.onFirstFrameDrawn = nil
        }
        pendingInlineFadeSettlement = nil
        pendingInlineWindowSettlements.removeAll()
        nonAnimatedRetrySegmentIDs.removeAll()
        let inlineSegments = inlineIDs.compactMap { segments[$0] } + retiringInlineSegments
        retiringInlineSegments.removeAll()
        let detachInline = {
            for segment in inlineSegments {
                let parent = segment.parent
                segment.willMove(toParent: nil)
                segment.viewIfLoaded?.removeFromSuperview()
                segment.removeFromParent()
                parent?.setNeedsStatusBarAppearanceUpdate()
                parent?.setNeedsUpdateOfHomeIndicatorAutoHidden()
            }
        }
        pagesGoing = lowest.count
        claim(NuxMachineScreenClaim(wants: false, showing: !lowest.isEmpty))
        if lowest.isEmpty {
            detachInline()
        } else {
            for segment in lowest {
                // A page is down once UIKit has finished taking it away, or
                // finds it no longer up.
                let away = { [weak self, weak segment] in
                    guard let below = segment?.presentingViewController, below.presentedViewController === segment else {
                        self?.pageDown()
                        if self == nil || self?.pagesGoing == 0 { detachInline() }
                        return
                    }
                    below.dismiss(animated: false) {
                        self?.pageDown()
                        if self == nil || self?.pagesGoing == 0 { detachInline() }
                    }
                }
                // UIKit ignores a dismissal while the segment is still being
                // presented or moved: it goes once that transition ends, if it
                // is still up then.
                if let transition = segment.transitionCoordinator,
                   transition.animate(alongsideTransition: nil, completion: { _ in
                       MainActor.assumeIsolated { away() }
                   }) {
                    continue
                }
                away()
            }
        }
        perform(.stop(nil, reason: .cancelled))
        perform(.release)
        if ExperienceAddresses.onScreen === self { ExperienceAddresses.onScreen = nil }
        logger.info("machine.end")
    }

    // MARK: Events

    /// Move the state for `event` and perform its effects, then for every
    /// event those effects raised, in order. The one way the presenter
    /// changes. Once the state has settled, the presenter keeps a segment
    /// controller for each segment the state holds and a Screen controller
    /// for each of their pages, and no other, and the loop draws those.
    private func send(_ event: NuxMachineSheetState.Event) {
        guard !ended else { return }
        events.append(event)
        guard !sending else { return }
        sending = true
        let previousBottomSegment = bottomSegment
        while !events.isEmpty {
            let next = events.removeFirst()
            switch next {
            case .swipeBegan(let shown), .edgeSwipeBegan(let shown):
                if activeNativeInteractive.insert(shown).inserted, let loop {
                    let edge = loop.edge
                    loop.delivery.post({ now in
                        await edge.presentationBeginNativeInteractive(for: shown, now: now)
                    }, then: { _ in })
                }
            case .swipeEnded(let shown, _), .edgeSwipeEnded(let shown, _):
                if activeNativeInteractive.remove(shown) != nil, let loop {
                    let edge = loop.edge
                    loop.delivery.post({ now in
                        await edge.presentationEndNativeInteractive(for: shown, now: now)
                    }, then: { _ in })
                }
            default:
                break
            }
            let effects = state.handle(next)
            // A Screen that no longer has reach is told before UIKit moves
            // anything, so its field gives up the keyboard before a cover
            // starts. One that gains reach is told after (below), once a
            // cover's dismissal has begun and its transition can be waited
            // for.
            let reached = state.reachable
            for (shown, controller) in controllers where shown != reached && controller.reachable {
                controller.reachable = false
            }
            for effect in effects {
                perform(effect)
            }
        }
        sending = false
        let held = state.segments.flatMap { $0.pages.map(\.shown) }
        controllers = controllers.filter { held.contains($0.key) }
        let kept = state.segments.map(\.id)
        segments = segments.filter { kept.contains($0.key) }
        prunePendingInlineWindowSettlements()
        if bottomSegment !== previousBottomSegment {
            refreshCachedColorScheme()
            environmentDirty = true
        }
        if !retiringInlineSegments.isEmpty {
            let waitingActive = awaitingInlineReplacement.map { seg in
                inlineSegmentIDs.contains(seg.id) && segments[seg.id] === seg && seg.parent != nil
            } ?? false
            if !waitingActive {
                revealAwaitingInlineReplacement(flushSettlement: false)
            }
        }
        // Each segment holds what a swipe down on its sheet does now, and
        // each page what a swipe back on it does, for UIKit to read when a
        // gesture begins. Topmost row per native page owns its system bars.
        var topSystemBarsByPage: [NuxMachineShown: NuxMachineSystemBars?] = [:]
        for presented in state.wanted {
            controllers[presented.shown]?.follow(presented)
            topSystemBarsByPage[presented.page] = presented.systemBars
            for segment in segments.values { segment.follow(presented) }
        }
        for (page, bars) in topSystemBarsByPage {
            controllers[page]?.applySystemBars(bars, animated: true)
        }
        toldPlaces.keep(held)
        loop?.screens = held.compactMap { controllers[$0] }
        let reached = state.reachable
        for (shown, controller) in controllers { controller.reachable = shown == reached }
        claim(NuxMachineScreenClaim(wants: state.wantsPage, showing: !state.segments.isEmpty))
        // The slot follows whether the presenter takes addresses: filled
        // when it starts to, and cleared when it stops, unless another
        // presenter has filled it since.
        let takes = takesAddresses
        if takes != fillsSlot {
            fillsSlot = takes
            if takes {
                ExperienceAddresses.onScreen = self
            } else if ExperienceAddresses.onScreen === self {
                ExperienceAddresses.onScreen = nil
            }
        }
        publish()
    }

    /// Whether the presenter takes addresses: its record is open and the
    /// edge's last report shows a page. An open record showing nothing (it
    /// waits for a wake or an answer) takes none.
    private var takesAddresses: Bool {
        guard case .open = state.record, !state.blocked else { return false }
        return !state.wanted.isEmpty
    }

    private func perform(_ effect: NuxMachineSheetState.Effect) {
        switch effect {
        case .present(let pages, let over):
            present(pages, over: over)
        case .dismiss(let id):
            dismiss(id)
        case .setPages(let id, let pages):
            setPages(id, pages)
        case .presentationSettled(let settledPages):
            if let pending = pendingInlineFadeSettlement,
               let awaiting = awaitingInlineReplacement,
               pending.segment === awaiting,
               settledPages.allSatisfy({ shown in awaiting.pages.contains(where: { $0.shown == shown }) })
            {
                pendingInlineFadeSettlement = (segment: awaiting, pages: pending.pages + settledPages)
            } else if let detached = detachedInlineSegment(owning: settledPages) {
                enqueuePendingInlineWindowSettlement(for: detached, pages: settledPages)
            } else {
                deliverPresentationSettled(settledPages)
            }
        case .swipe(let shown, let gesture):
            swipe(gesture, on: shown)
        case .schedule(let moment):
            schedule(moment)
        case .stop(let fault, let reason):
            if closeReason == nil {
                closeReason = reason
            }
            if let fault {
                logger.error("machine.fault \(fault.code, privacy: .public): \(fault.detail, privacy: .public)")
            }
            guard let loop else { return }
            loop.stop()
            let edge = loop.edge
            // The close is no delivery ([`NuxMachineDelivery`]): it takes
            // no moment, the record has ended or faulted so nothing is due
            // to it, and it reports nothing and applies no rows.
            loop.lane.post { try? await edge.close(reason: reason) }
        case .assets(let now):
            for controller in controllers.values { controller.assets = now }
            if now != .ready && (!retiringInlineSegments.isEmpty || awaitingInlineReplacement != nil) {
                revealAwaitingInlineReplacement()
            }
            if case .failed(let failures) = now {
                for failure in failures {
                    let reason = failure.reason == .offline ? "offline" : "unavailable"
                    logger.error("machine.assets failed \(failure.path, privacy: .public) \(reason, privacy: .public)")
                }
            }
        case .refresh:
            refresh()
        case .hostFault(let fault):
            tellHostFault(fault)
        case .openWebSurface(let surface):
            onOpenWebSurface?(surface)
        case .release:
            // The lane's own work keeps what it uses until it is over; the
            // presenter keeps nothing.
            logger.info("machine.release")
            updateHostTraitObserver(active: false)
            scheduled.cancelWake()
            scheduled.stopObserving()
            scheduled.loop = nil
            loop = nil
            controllers = [:]
            segments = [:]
            inlineSegmentIDs.removeAll()
            revealAwaitingInlineReplacement(flushSettlement: false)
            pendingInlineFadeSettlement = nil
            pendingInlineWindowSettlements.removeAll()
            nonAnimatedRetrySegmentIDs.removeAll()
            toldPlaces = NuxMachineToldPlaces()
            addressSession = nil
            environmentDirty = true
        }
    }

    /// Hand the state every report the edge has made since the last take,
    /// in order. Called right after each call to the edge.
    private func takeReports() {
        hand(reports.take())
    }

    /// Hand the state the start's reports, after the record's start unless
    /// the edge's first report says the start did not happen. So the host
    /// hears `open` only for a record that started, before anything it
    /// shows, and a start that did not happen once, as `didNotStart`. An
    /// edge that reported nothing for the start started a record that shows
    /// nothing yet.
    private func takeStartReports() {
        let taken = reports.take()
        switch taken.first {
        case .notStarted?: break
        default: send(.started)
        }
        hand(taken)
    }

    private func hand(_ taken: [NuxMachineEdgeReport]) {
        for report in taken {
            logger.info("machine.report \(String(describing: report), privacy: .public)")
            onEdgeReport?(report)
            send(.report(report))
        }
    }

    /// Read the record's plan for the host while the record is open.
    private func readPlan() async {
        guard case .open = state.record, let edge = loop?.edge,
              let value = try? await edge.slot("plan") else { return }
        plan = Self.name(value)
        publish()
    }

    /// Tell the host and each Screen's accessibility value the status, if it
    /// changed since they were last told.
    private func publish() {
        let now = status
        guard now != told else { return }
        told = now
        for controller in controllers.values { controller.statusText = Self.describe(now) }
        onStatus(now)
    }

    // MARK: Segments and their pages

    /// Present a segment holding `pages`, bottom first, each in a Screen
    /// controller of its own, from the segment `over`, or from the host for
    /// the bottom one.
    private func present(_ pages: [NuxMachinePresented], over: NuxMachineShown?) {
        let id = pages[0].shown
        let embedInline = (inlineContainer != nil) && (over == nil || presentationMode == .inlineOnly)
        if embedInline {
            guard let loop, let container = inlineContainer else {
                send(.presentFailed(id, NuxMachineEdgeFault(code: "edge.no-host",
                    detail: "nothing can embed \(pages[0].route): the inline container is gone")))
                return
            }
            if awaitingInlineReplacement != nil {
                revealAwaitingInlineReplacement()
            }
            let routes = pages.map(\.route).joined(separator: " ")
            logger.info("machine.embed \(routes, privacy: .public) \(id.journey).\(id.instance)")
            let segment = NuxMachineSegmentController(pages: pages.map { page($0, in: loop) })
            segment.onHeldSwipe = { [weak self] gesture, shown in
                self?.send(gesture == .back ? .edgeSwipeRefused(shown) : .swipeRefused(shown))
            }
            segment.onPopBegan = { [weak self] page in self?.send(.edgeSwipeBegan(page)) }
            segment.onPopEnded = { [weak self] page, completed in self?.send(.edgeSwipeEnded(page, completed: completed)) }
            segment.onEnvironmentChange = { [weak self] in self?.environmentChanged() }
            segment.onWindowAttached = { [weak self] in self?.flushPendingInlineWindowSettlements() }
            applyColorSchemeMode(to: segment)
            segments[id] = segment
            inlineSegmentIDs.insert(id)
            container.addChild(segment)
            segment.view.translatesAutoresizingMaskIntoConstraints = false
            container.view.addSubview(segment.view)
            NSLayoutConstraint.activate([
                segment.view.leadingAnchor.constraint(equalTo: container.view.leadingAnchor),
                segment.view.trailingAnchor.constraint(equalTo: container.view.trailingAnchor),
                segment.view.topAnchor.constraint(equalTo: container.view.topAnchor),
                segment.view.bottomAnchor.constraint(equalTo: container.view.bottomAnchor),
            ])
            segment.didMove(toParent: container)
            if !retiringInlineSegments.isEmpty {
                if let topPage = segment.pages.last, topPage.framesDrawn == 0, !topPage.waitsForFiles {
                    let shouldFade = topPage.presented.presentation == .fade && !motionReduced
                    awaitingInlineReplacement = segment
                    if shouldFade {
                        pendingInlineFadeSettlement = (segment: segment, pages: [])
                    }
                    segment.view.alpha = 0
                    topPage.onFirstFrameDrawn = { [weak self, weak segment] in
                        guard let self else { return }
                        guard let segment, self.awaitingInlineReplacement === segment, segment.parent != nil else {
                            if self.awaitingInlineReplacement === segment {
                                self.awaitingInlineReplacement = nil
                            }
                            if let pending = self.pendingInlineFadeSettlement, pending.segment === segment {
                                self.pendingInlineFadeSettlement = nil
                            }
                            if self.awaitingInlineReplacement == nil {
                                self.detachRetiringInlineSegments()
                            }
                            return
                        }
                        if shouldFade {
                            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                                segment.view.alpha = 1
                            } completion: { [weak self, weak segment] _ in
                                MainActor.assumeIsolated {
                                    guard let self, let segment, self.awaitingInlineReplacement === segment else { return }
                                    self.awaitingInlineReplacement = nil
                                    self.detachRetiringInlineSegments()
                                    self.flushPendingInlineFadeSettlement(for: segment)
                                }
                            }
                        } else {
                            self.awaitingInlineReplacement = nil
                            segment.view.alpha = 1
                            self.detachRetiringInlineSegments()
                        }
                    }
                } else {
                    awaitingInlineReplacement = nil
                    pendingInlineFadeSettlement = nil
                    detachRetiringInlineSegments()
                }
            }
            container.setNeedsStatusBarAppearanceUpdate()
            container.setNeedsUpdateOfHomeIndicatorAutoHidden()
            send(.presented(id))
            loop.requestFrame()
            return
        }
        let below: UIViewController?
        if let over { below = segments[over] } else { below = host }
        guard let loop, let below, below.viewIfLoaded?.window != nil, below.presentedViewController == nil else {
            send(.presentFailed(id, NuxMachineEdgeFault(code: "edge.no-host",
                detail: "nothing can present \(pages[0].route): the host is gone, off screen or already presenting")))
            return
        }
        if awaitingInlineReplacement != nil {
            revealAwaitingInlineReplacement()
        }
        let routes = pages.map(\.route).joined(separator: " ")
        logger.info("machine.present \(routes, privacy: .public) \(id.journey).\(id.instance)")
        let segment = NuxMachineSegmentController(pages: pages.map { page($0, in: loop) })
        segment.onHeldSwipe = { [weak self] gesture, shown in
            self?.send(gesture == .back ? .edgeSwipeRefused(shown) : .swipeRefused(shown))
        }
        segment.onPopBegan = { [weak self] page in self?.send(.edgeSwipeBegan(page)) }
        segment.onPopEnded = { [weak self] page, completed in self?.send(.edgeSwipeEnded(page, completed: completed)) }
        segment.onEnvironmentChange = { [weak self] in self?.environmentChanged() }
        applyColorSchemeMode(to: segment)
        segment.presentationController?.delegate = self
        segments[id] = segment
        // UIKit takes a sheet's detents shortest first. Until it resolves
        // one, the order is made for the height the window leaves a sheet;
        // then the sheet follows what UIKit resolves against.
        if let window = below.viewIfLoaded?.window {
            segment.orderDetents(estimatedMaximum: NuxMachineSegmentController.estimatedSheetMaximum(in: window))
        }
        below.present(segment, animated: true) { [weak self] in self?.send(.presented(id)) }
        loop.requestFrame()
    }

    /// The Screen controller of the page `presented`, drawn by `loop`: the
    /// one the presenter holds for it, or a new one.
    private func page(_ presented: NuxMachinePresented,
                      in loop: NuxMachineScreenLoop) -> NuxMachineScreenViewController {
        let shown = presented.shown
        if let held = controllers[shown] { return held }
        let controller = NuxMachineScreenViewController(presenting: presented, loop: loop, assets: state.assets,
                                                          recoveryDelay: recoveryAffordanceDelay)
        controller.onRefresh = { [weak self] in self?.send(.refreshTapped) }
        controller.onExit = { [weak self] in self?.send(.exitTapped) }
        controller.onIslandUnplaced = { [weak self] event in self?.onIslandUnplaced?(event) }
        controller.onLoadingShimmerShown = { [weak self] in self?.onLoadingShimmerShown?() }
        controller.onFirstFramePresented = { [weak self] presentedUptimeNanos in
            guard let self, !self.reportedFirstVblankPainted else { return }
            self.reportedFirstVblankPainted = true
            self.onFirstVblankPainted?(presentedUptimeNanos)
        }
        controller.statusText = Self.describe(status)
        applyColorSchemeMode(to: controller)
        controller.onEnvironmentChange = { [weak self] in self?.environmentChanged() }
        controllers[shown] = controller
        if !reportedFirstScreenOpened {
            reportedFirstScreenOpened = true
            onFirstScreenOpened?()
        }
        return controller
    }

    /// Set the pages of the segment `id` to `pages`, bottom first, in one
    /// change of UIKit's: the pages it already holds keep their Screens, and
    /// each new one gets a Screen of its own. UIKit animates it as a push
    /// when the new top page is new and as a pop when it is a kept one, and
    /// the change is followed to its end through its coordinator.
    private func setPages(_ id: NuxMachineShown, _ pages: [NuxMachinePresented]) {
        guard let loop, let segment = segments[id] else {
            if loop == nil {
                send(.pagesChanged(id, cancelled: true))
            }
            return
        }
        if awaitingInlineReplacement === segment {
            revealAwaitingInlineReplacement()
        }
        let allowAnimation = nonAnimatedRetrySegmentIDs.remove(id) == nil
        let routes = pages.map(\.route).joined(separator: " ")
        logger.info("machine.pages \(id.journey).\(id.instance) \(routes, privacy: .public)")
        segment.setPages(pages.map { page($0, in: loop) }, animated: allowAnimation) { [weak self] cancelled in
            guard let self else { return }
            if cancelled {
                self.nonAnimatedRetrySegmentIDs.insert(id)
            }
            defer {
                if cancelled {
                    self.nonAnimatedRetrySegmentIDs.remove(id)
                }
            }
            self.send(.pagesChanged(id, cancelled: cancelled))
        }
        loop.requestFrame()
    }

    /// Dismiss the segment `id`, with every one above it, from the one it
    /// was presented from.
    private func dismiss(_ id: NuxMachineShown) {
        logger.info("machine.dismiss \(id.journey).\(id.instance)")
        if inlineSegmentIDs.contains(id) {
            let startIdx = state.segments.firstIndex(where: { $0.id == id })
            let tailSegments = startIdx.map { Array(state.segments[$0...]) } ?? []
            let idsToDetach = tailSegments.map(\.id).filter { inlineSegmentIDs.contains($0) }
            let lowestOwnedModal = tailSegments
                .filter { !inlineSegmentIDs.contains($0.id) }
                .compactMap { segments[$0.id] }
                .first { $0.presentingViewController != nil }
            let cut = NuxMachineSheetState.cut(state.wanted)
            let hasInlineReplacement = startIdx.map { index in
                index < cut.count
                    && inlineContainer != nil
                    && (index == 0 || presentationMode == .inlineOnly)
            } ?? false
            let keepUntilReplacementDraws = hasInlineReplacement && lowestOwnedModal == nil
            let detach = { [weak self] in
                guard let self else { return }
                let targetIDs = idsToDetach.isEmpty ? [id] : idsToDetach
                let clearedAwaiting: NuxMachineSegmentController?
                if let awaiting = self.awaitingInlineReplacement, targetIDs.contains(awaiting.id) {
                    awaiting.pages.last?.onFirstFrameDrawn = nil
                    self.awaitingInlineReplacement = nil
                    if self.pendingInlineFadeSettlement?.segment === awaiting {
                        self.pendingInlineFadeSettlement = nil
                    }
                    clearedAwaiting = awaiting
                } else {
                    clearedAwaiting = nil
                }
                self.pendingInlineWindowSettlements.removeAll { targetIDs.contains($0.segment.id) }
                if keepUntilReplacementDraws {
                    for segID in targetIDs.reversed() {
                        self.inlineSegmentIDs.remove(segID)
                        guard let segment = self.segments[segID] else { continue }
                        let isUndrawnAwaiting = (segment === clearedAwaiting)
                            && ((segment.pages.last?.framesDrawn ?? 0) == 0)
                        if isUndrawnAwaiting {
                            self.detachInlineSegment(segment)
                        } else {
                            segment.viewIfLoaded?.isUserInteractionEnabled = false
                            self.retiringInlineSegments.append(segment)
                        }
                    }
                } else {
                    self.detachRetiringInlineSegments()
                    for segID in targetIDs.reversed() {
                        self.inlineSegmentIDs.remove(segID)
                        if let segment = self.segments[segID] {
                            self.detachInlineSegment(segment)
                        }
                    }
                }
                self.send(.dismissed(id))
            }
            if let modal = lowestOwnedModal, let below = modal.presentingViewController,
               below.presentedViewController === modal {
                below.dismiss(animated: true) { detach() }
            } else {
                detach()
            }
            return
        }
        guard let below = segments[id]?.presentingViewController else {
            send(.dismissed(id))
            return
        }
        below.dismiss(animated: true) { [weak self] in self?.send(.dismissed(id)) }
    }

    private func detachInlineSegment(_ segment: NuxMachineSegmentController) {
        let parent = segment.parent
        segment.willMove(toParent: nil)
        segment.viewIfLoaded?.removeFromSuperview()
        segment.removeFromParent()
        parent?.setNeedsStatusBarAppearanceUpdate()
        parent?.setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    private func detachRetiringInlineSegments() {
        guard !retiringInlineSegments.isEmpty else { return }
        let stale = retiringInlineSegments
        retiringInlineSegments.removeAll()
        for segment in stale {
            detachInlineSegment(segment)
        }
    }

    private func revealAwaitingInlineReplacement(flushSettlement: Bool = true) {
        if let replacement = awaitingInlineReplacement {
            awaitingInlineReplacement = nil
            replacement.pages.last?.onFirstFrameDrawn = nil
            replacement.viewIfLoaded?.layer.removeAllAnimations()
            replacement.viewIfLoaded?.alpha = 1
            if flushSettlement {
                flushPendingInlineFadeSettlement(for: replacement)
            } else if pendingInlineFadeSettlement?.segment === replacement {
                pendingInlineFadeSettlement = nil
            }
        }
        detachRetiringInlineSegments()
    }

    private func flushPendingInlineFadeSettlement(for segment: NuxMachineSegmentController) {
        guard let pending = pendingInlineFadeSettlement, pending.segment === segment else { return }
        pendingInlineFadeSettlement = nil
        let livePages = liveWantedSettlementPages(pending.pages, for: segment)
        guard !livePages.isEmpty else { return }
        if inlineSegmentIDs.contains(segment.id) && !segment.isSettledInWindow {
            enqueuePendingInlineWindowSettlement(for: segment, pages: livePages)
            segment.notifyWhenAppearanceSettles()
            return
        }
        deliverPresentationSettled(livePages)
    }

    private func liveWantedSettlementPages(
        _ pages: [NuxMachineShown],
        for segment: NuxMachineSegmentController
    ) -> [NuxMachineShown] {
        guard !ended, case .open = state.record else { return [] }
        guard let stateSegment = state.segments.first(where: { $0.id == segment.id }),
              stateSegment.phase != .leaving,
              segments[segment.id] === segment else { return [] }
        let wantedPages = Set(NuxMachineSheetState.cut(state.wanted).flatMap { $0.map(\.shown) })
        return pages.filter { wantedPages.contains($0) }
    }

    private func detachedInlineSegment(owning pages: [NuxMachineShown]) -> NuxMachineSegmentController? {
        guard !pages.isEmpty else { return nil }
        for stateSegment in state.segments where inlineSegmentIDs.contains(stateSegment.id) {
            guard let segment = segments[stateSegment.id], !segment.isSettledInWindow else { continue }
            if pages.allSatisfy({ shown in segment.pages.contains(where: { $0.shown == shown }) }) {
                return segment
            }
        }
        return nil
    }

    private func enqueuePendingInlineWindowSettlement(
        for segment: NuxMachineSegmentController,
        pages: [NuxMachineShown]
    ) {
        guard !pages.isEmpty else { return }
        if let index = pendingInlineWindowSettlements.firstIndex(where: { $0.segment === segment }) {
            let existing = pendingInlineWindowSettlements[index].pages
            let appended = pages.filter { !existing.contains($0) }
            pendingInlineWindowSettlements[index].pages = existing + appended
        } else {
            pendingInlineWindowSettlements.append((segment: segment, pages: pages))
        }
        if segment.viewIfLoaded?.window != nil {
            segment.notifyWhenAppearanceSettles()
        }
    }

    private func prunePendingInlineWindowSettlements() {
        guard !pendingInlineWindowSettlements.isEmpty else { return }
        pendingInlineWindowSettlements = pendingInlineWindowSettlements.compactMap { entry in
            let live = liveWantedSettlementPages(entry.pages, for: entry.segment)
            return live.isEmpty ? nil : (segment: entry.segment, pages: live)
        }
    }

    private func flushPendingInlineWindowSettlements() {
        guard !ended, !pendingInlineWindowSettlements.isEmpty else { return }
        prunePendingInlineWindowSettlements()
        guard !pendingInlineWindowSettlements.isEmpty else { return }
        var remaining: [(segment: NuxMachineSegmentController, pages: [NuxMachineShown])] = []
        var readyBySegmentID: [NuxMachineShown: [NuxMachineShown]] = [:]
        for entry in pendingInlineWindowSettlements {
            if entry.segment.isSettledInWindow {
                readyBySegmentID[entry.segment.id, default: []].append(contentsOf: entry.pages)
            } else {
                remaining.append(entry)
                if entry.segment.viewIfLoaded?.window != nil {
                    entry.segment.notifyWhenAppearanceSettles()
                }
            }
        }
        pendingInlineWindowSettlements = remaining
        guard !readyBySegmentID.isEmpty else { return }
        let ordered = state.segments.compactMap { readyBySegmentID[$0.id] }.filter { !$0.isEmpty }
        for pages in ordered {
            deliverPresentationSettled(pages)
        }
    }

    private func deliverPresentationSettled(_ pages: [NuxMachineShown]) {
        guard !ended, !pages.isEmpty, let loop else { return }
        onPresentationSettledForTesting?(pages)
        guard NuxMachineSession.supportsPresentationSettled else { return }
        let expectedLoop = loop
        let edge = loop.edge
        for shown in pages {
            logger.info("machine.presentation-settled \(shown.journey).\(shown.instance)")
            loop.delivery.post({ [weak self] now in
                guard let self, !self.ended, self.loop === expectedLoop else { return }
                await edge.presentationSettled(for: shown, now: now)
            }, then: { [weak self] _ in
                guard let self, !self.ended, self.loop === expectedLoop else { return }
                self.takeReports()
                self.loop?.requestFrame()
            })
        }
    }

    /// The person began swiping a sheet down. The swipe is followed to its
    /// end through the transition's coordinator: it takes the sheet, or it
    /// is cancelled and the sheet stays.
    package func presentationControllerWillDismiss(_ presentationController: UIPresentationController) {
        guard let segment = presentationController.presentedViewController as? NuxMachineSegmentController
        else { return }
        let id = segment.id
        send(.swipeBegan(id))
        _ = segment.transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] context in
            let completed = !context.isCancelled
            MainActor.assumeIsolated { self?.send(.swipeEnded(id, completed: completed)) }
        }
    }

    /// The person moved a sheet to another of its heights. UIKit says so
    /// only for the person's own moves, so the sheet keeps that height when
    /// typing ends ([`NuxMachineSegmentController.personMovedTheSheet()`]).
    package func sheetPresentationControllerDidChangeSelectedDetentIdentifier(
        _ sheetPresentationController: UISheetPresentationController) {
        (sheetPresentationController.presentedViewController as? NuxMachineSegmentController)?.personMovedTheSheet()
    }

    /// The person's swipe took the sheet. The coordinator says so too; the
    /// state takes whichever comes first.
    package func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard let segment = presentationController.presentedViewController as? NuxMachineSegmentController
        else { return }
        send(.swipeEnded(segment.id, completed: true))
    }

    /// The person swiped a sheet UIKit held, because the machine said the
    /// swipe presses a non-dismissing control or does nothing: the swipe is
    /// delivered. A sheet held by a page's loading screen takes no swipe:
    /// its close is the way out, and nothing is delivered.
    package func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
        guard let segment = presentationController.presentedViewController as? NuxMachineSegmentController,
              !segment.modalReasons.contains(.loading)
        else { return }
        send(.swipeRefused(segment.id))
    }

    /// The machine hears `gesture` on the presentation `shown`, as a
    /// delivery ([`NuxMachineDelivery`]): after every wake due by then,
    /// and its answer taken. What is shown says the rest. Down is the
    /// sheet's own entry, back the pushed page. `native` says whether the
    /// native dismissal or pop ran: when it did and the machine did not
    /// close the sheet or the page, it comes back.
    private func swipe(_ gesture: NuxMachineSwipeGesture, on shown: NuxMachineShown) {
        guard let loop else { return }
        let native = state.closing.contains(shown)
        let how = native ? "completed" : "held"
        let which = gesture == .back ? "back" : "down"
        logger.info("machine.swipe \(which, privacy: .public) \(shown.journey).\(shown.instance) \(how, privacy: .public)")
        let edge = loop.edge
        loop.delivery.post({ now in await edge.swipe(gesture, on: shown, now: now) },
                           then: { [weak self] did in self?.swiped(shown, did, native: native) })
    }

    // MARK: Addresses of opened links

    /// A link the person opened, whose address is `address` (the path,
    /// then an optional `?query`, as written): whether the Experience takes
    /// it. With no record open, or one that shows no page, it is not
    /// taken, and the machine is not asked. Otherwise the answer is read now from the plan
    /// (`nux_machine_navigate_would`): the root hears `navigate`, and the
    /// address matches a route or the routes have a `notfound` row. The
    /// address is then delivered in the loop's lane, after every wake due
    /// by then, and the machine's own answer is logged; when it differs
    /// from the one given here (the record ended in between), that is
    /// logged too. Nothing is kept for later.
    package func navigate(to address: String) -> Bool {
        guard takesAddresses, let loop, let addressSession else { return false }
        let would: Bool
        do {
            would = try addressSession.navigateWould(address)
        } catch {
            // A Swift string is always UTF-8, so the session refusing it
            // is a fault, and every fault takes one path.
            let code = (error as? NuxMachineError)?.code ?? "unknown"
            send(.hostFault(NuxMachineEdgeFault(
                code: "machine.\(code)", detail: "the session refused the address of an opened link: \(error)")))
            return false
        }
        logger.info("machine.navigate \(would, privacy: .public)")
        let edge = loop.edge
        loop.delivery.post({ now in await edge.navigate(to: address, now: now) },
                           then: { [weak self] taken in self?.navigated(taken, said: would) })
        return would
    }

    /// The edge delivered an address, its reports already taken: the
    /// machine took it or did not, and `said` is what the presenter
    /// answered.
    private func navigated(_ taken: Bool, said: Bool) {
        navigationsDelivered.append(taken)
        logger.info("machine.navigate.did \(taken, privacy: .public)")
        if taken != said {
            logger.info("machine.navigate.changed \(taken, privacy: .public)")
        }
    }

    /// The person tapped Try Again: the edge asks again for the files that
    /// failed, as a delivery, and its answer is taken. It catches up first,
    /// as every delivery does, though the ask takes no moment.
    private func refresh() {
        guard let loop else { return }
        let edge = loop.edge
        loop.delivery.post { _ in await edge.refreshAssets() }
    }

    /// The person closed a page that waits for its files: the edge is told
    /// the host's fault, as a delivery, after every wake due by then, and
    /// its answer is taken. The answer is the record's fault, which
    /// dismisses everything.
    private func tellHostFault(_ fault: NuxMachineHostFault) {
        guard let loop else { return }
        let edge = loop.edge
        loop.delivery.post { now in await edge.hostFault(fault, now: now) }
    }

    /// The edge answered the swipe on `shown`, its reports already taken:
    /// they go before `.swipeDelivered`, which takes `shown` out of the
    /// closing.
    private func swiped(_ shown: NuxMachineShown, _ did: NuxMachineSwipeDid, native: Bool) {
        let said = String(describing: did)
        logger.info("machine.swipe.did \(shown.journey).\(shown.instance) \(said, privacy: .public)")
        if native, case .delivered(let what) = did, !what.runsNatively {
            logger.info("machine.swipe.changed \(shown.journey).\(shown.instance) \(said, privacy: .public)")
        }
        send(.swipeDelivered(shown))
    }

    // MARK: Waking

    private func schedule(_ moment: Int64?) {
        guard let moment else {
            scheduled.cancelWake()
            return
        }
        logger.info("machine.wake-at \(moment)")
        // The timer runs on the wall clock: the moment is the machine's.
        // The wake's source is made on the main queue
        // (NuxMachineSheetSchedule.setWake's
        // `DispatchSource.makeTimerSource(queue: .main)`), so it fires on
        // the main actor; `assumeIsolated` traps if that ever changes.
        scheduled.setWake(at: moment - clockAhead) { [weak self] in
            MainActor.assumeIsolated { self?.wakeNow() }
        }
    }

    /// The timer fired: deliver what is due, as a delivery whose catching
    /// up is the whole of it, in the place the wake takes as it fires, at
    /// the clock's moment when the lane reaches it. The plan is read after
    /// it, so a wake that writes the plan and leaves no step owed is read.
    /// A wake that leaves work for a frame (a step owed, a store's answer
    /// to come) has the edge ask for it.
    private func wakeNow() {
        guard let loop else { return }
        loop.delivery.post { _ in }
    }

    /// Tell the session each notice received that the person left or came
    /// back, in order, each at its own moment, then deliver every wake the
    /// record asks for at or before `now`, each at its own moment, oldest
    /// first, then the client's environment at `now` if it changed, then
    /// each presented Screen's place that changed. While the record's Nux
    /// device holds its wakes ([`admitsWakes`]) none is delivered here; the
    /// device runs a delivery once it lets them through. The first half of every
    /// delivery ([`NuxMachineScreenLoop.before`]): runs inside the loop's
    /// lane, before each frame, edit, swipe and timer's wake, and for each
    /// notice.
    private func catchUp(to now: Int64) async {
        await tellPresences(by: now)
        if admitsWakes?() ?? true { await deliverWakes(dueBy: now) }
        await tellEnvironment(at: now)
        await tellPlaces(at: now)
    }

    /// Deliver every wake the record asks for at or before `moment`, each
    /// at its own moment, oldest first.
    private func deliverWakes(dueBy moment: Int64) async {
        while let due = state.dueWake(at: moment), let edge = loop?.edge {
            logger.info("machine.wake \(due)")
            send(.wakeTaken(due))
            wakesDelivered.append(due)
            await edge.wake(now: due)
            takeReports()
        }
    }

    // MARK: Where the person is

    /// The person left the app (`here` false) or came back to it: what the
    /// record's Nux device says as the SDK's lifecycle tells its host
    /// (`PrimerDevice`), and a test host's stand-in for it. The notice is kept
    /// at once, with the moment it was received at (`at`, the device's, or
    /// the clock's now when none is given), after any received before it,
    /// and told in the loop's lane ([`tellPresences(by:)`]). Before the
    /// start it is kept, and told before it; once the presenter has let go
    /// of its edge it is dropped ([`hearsPresence`]).
    package func presence(here: Bool, at moment: Int64? = nil) async {
        guard let kept = receivePresence(here: here, at: moment) else { return }
        await tellPresences(receivedAt: kept)
    }

    /// The first half of [`presence(here:at:)`], for a caller that keeps
    /// several notices in order before any is told: keep the notice now.
    /// Returns the moment it is kept at, or none when it is dropped.
    package func receivePresence(here: Bool, at moment: Int64? = nil) -> Int64? {
        receive(here: here, at: moment ?? machineNow())
    }

    /// The second half of [`presence(here:at:)`]: return once each notice
    /// kept at or before `moment` is told.
    package func tellPresences(receivedAt moment: Int64) async {
        await tellReceived(at: moment)
    }

    /// Whether a notice of where the person is reaches the session through
    /// this presenter ([`presence(here:)`]): until it has let go of its edge.
    package var hearsPresence: Bool { !ended && (!started || opening || loop != nil) }

    /// Whether a wake that came due may be delivered now: the record's Nux
    /// device's gate (`PrimerDevice.admit`), which holds wakes while the
    /// server is asked whether the copy is current. None, for a presenter
    /// with no device, delivers every wake as it comes due. A departure's
    /// wakes, due by the moment she left, are delivered as she is told
    /// she left ([`tellPresences(by:)`]).
    package var admitsWakes: (@MainActor () -> Bool)?

    /// A call of the record's Nux device on the session its edge holds
    /// ([`NuxMachineEdge.server(now:_:)`]), as a delivery in the loop's
    /// lane, so the reports it leaves are taken and the plan read after it,
    /// as after every delivery: a wake or an ending a server answer makes
    /// is heard at once, with no frame to carry it. None while the
    /// presenter holds no loop (before its start, or once it has let go):
    /// the device calls the edge itself.
    package func server<Value: Sendable>(
        _ body: @escaping @Sendable (NuxMachineSession, Int64) throws -> (Value, [NuxMachineRow])
    ) async -> Result<Value, any Error>? {
        guard let loop else { return nil }
        let edge = loop.edge
        return await loop.delivery.inLane { now in
            do {
                return .success(try await edge.server(now: now) { session in try body(session, now) })
            } catch {
                return .failure(error)
            }
        }
    }

    /// Like [`server(_:)`], but checks `admitted` after waiting on the
    /// presenter's lane and again inside the edge's turn before invoking
    /// `body`. Returns `.success(nil)` when dropped by `admitted()`, and `nil`
    /// only while the presenter holds no loop.
    package func server<Value: Sendable>(
        when admitted: @escaping @Sendable () -> Bool,
        _ body: @escaping @Sendable (NuxMachineSession, Int64) throws -> (Value, [NuxMachineRow])
    ) async -> Result<Value?, any Error>? {
        guard let loop else { return nil }
        let edge = loop.edge
        return await loop.delivery.inLane { now in
            guard admitted() else { return .success(nil) }
            do {
                return .success(try await edge.server(now: now, when: admitted) { session in try body(session, now) })
            } catch {
                return .failure(error)
            }
        }
    }

    /// Keep a notice as it is received: its value and `moment`, never
    /// earlier than the one before it. Returns the moment it is kept at, or
    /// none when the notice is dropped.
    private func receive(here: Bool, at moment: Int64) -> Int64? {
        guard !started || opening || loop != nil else { return nil }
        return received.receive(here: here, at: moment)
    }

    /// Run the delivery made for the notice received at `moment`, if the
    /// presenter holds a loop, and return once it has run; every notice has
    /// one. Its catching up is the whole of it, and its moment
    /// is the clock's when the lane is reached and never earlier than the
    /// notice's, so the notice is told in it at the latest, even when a run
    /// before it left the notice for later or the clock was set back. The
    /// plan is read after it, as after every delivery.
    private func tellReceived(at moment: Int64) async {
        guard let loop else { return }
        await loop.delivery.inLane(atLeast: moment) { _ in }
    }

    /// Tell the session each notice received at or before `now`, the lane
    /// run's moment, oldest first, each at its own moment. A notice
    /// received after `now` (while this run waited on a delivery) is not
    /// told early: it stays, with every one after it, for the next run of
    /// the lane, at the latest the one made for it ([`tellReceived(at:)`]).
    /// A departure first delivers each wake due by its moment, which came
    /// due while she was here; a return is told before any wake due by its
    /// moment, and the machine delivers each one she missed with her away
    /// inside that call: the wake the state holds as due is taken first, as
    /// the wake loop takes each one, and the rows, which say the record's
    /// next wake, give it its next. A value the same as the one last told
    /// is not told again. Runs inside the loop's lane.
    private func tellPresences(by now: Int64) async {
        while let next = received.next(by: now) {
            let moment = next.at
            if !next.here { await deliverWakes(dueBy: moment) }
            guard next.here != here, let edge = loop?.edge else { continue }
            here = next.here
            logger.info("machine.presence \(next.here ? "here" : "away", privacy: .public) \(moment)")
            if next.here, let due = state.dueWake(at: moment) { send(.wakeTaken(due)) }
            presencesTold.append(NuxMachinePresence(here: next.here, at: moment))
            await edge.presence(here: next.here, now: moment)
            takeReports()
        }
    }

    /// Hear the one notice the presenter takes from UIKit, once for the
    /// presenter, however many Screens it shows, registered here and
    /// nowhere else, and kept until the presenter lets go
    /// ([`NuxMachineSheetSchedule`]): that the phone's Reduce Motion
    /// setting changed. It is not a trait, so no Screen hears it as it hears
    /// the scheme and the text size; the environment is read again, and
    /// told if it changed, before the next frame ([`environmentChanged()`]).
    /// A step already playing goes on as it began, and the next one reads
    /// it.
    ///
    /// Where the person is comes from the host, not from UIKit here: the
    /// SDK's lifecycle tells the Nux host, whose device tells the record
    /// ([`presence(here:)`]).
    private func observeNotices() {
        let center = NotificationCenter.default
        scheduled.observe([
            center.addObserver(forName: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil,
                               queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.environmentChanged() }
            },
            center.addObserver(forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil,
                               queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.environmentChanged() }
            },
        ])
        scheduled.observeInternal(
            center.addObserver(forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.environmentChanged() }
            }
        )
    }

    /// How many of UIKit's notices the presenter observes now, for checks:
    /// every one [`observeNotices()`] registers while it runs, none once it
    /// has let go.
    package var noticesObserved: Int { scheduled.observing }

    // MARK: The environment: light and dark, and the text size

    /// The session's environment may have changed: the phone turned dark or
    /// light, or the person changed their text size or Bold Text. Each
    /// Screen calls this when UIKit says so; the environment is read again,
    /// and told if it changed, before the next frame.
    package func environmentChanged() {
        refreshCachedColorScheme()
        environmentDirty = true
        loop?.requestFrame()
    }

    private func updateHostTraitObserver(active: Bool) {
        if #available(iOS 17.0, *), let host = observedHost,
           let registration = hostTraitRegistration as? any UITraitChangeRegistration {
            host.unregisterForTraitChanges(registration)
        }
        observedHost = nil
        hostTraitRegistration = nil
        guard active, #available(iOS 17.0, *), !ended, let host else { return }
        observedHost = host
        hostTraitRegistration = host.registerForTraitChanges(
            [UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self]
        ) { [weak self] (_: UIViewController, _) in self?.environmentChanged() }
    }

    /// Tell the session the client's environment at `now`, when it is not
    /// the one it was last told. Runs inside the loop's lane, so it reaches
    /// the edge between frames, never inside a step. Steady-state frames
    /// short-circuit in O(1) when no trait, mode, segment, or notice changed.
    private func tellEnvironment(at now: Int64) async {
        guard let edge = loop?.edge else { return }
        let needsLegacyHostCheck: Bool
        if #available(iOS 17.0, *) {
            needsLegacyHostCheck = false
        } else {
            needsLegacyHostCheck = bottomSegment?.viewIfLoaded?.window == nil
        }
        guard environmentDirty || environment == nil || needsLegacyHostCheck else { return }
        environmentDirty = false
        refreshCachedColorScheme()
        environmentEvaluationCountForTesting += 1
        let current = Self.environment(
            dark: colorScheme == .dark,
            in: textTraits,
            reduceMotion: motionReduced,
            reduceTransparency: transparencyReduced,
            supportsHaptics: hapticsSupported
        )
        guard current != environment else { return }
        environment = current
        let scheme = current.dark ? "dark" : "light"
        logger.info("""
            machine.environment \(scheme, privacy: .public) \(current.textSize, privacy: .public) \
            sizes \(current.styleSizes, privacy: .public) weights \(current.styleWeights, privacy: .public) \
            reduce motion \(current.reduceMotion, privacy: .public) \
            reduce transparency \(current.reduceTransparency, privacy: .public) \
            locale \(current.locale, privacy: .public) platform \(current.platform, privacy: .public)
            """)
        await edge.environment(current, now: now)
        takeReports()
    }

    /// The bottom segment the presenter holds, on screen while any is.
    private var bottomSegment: NuxMachineSegmentController? {
        state.segments.first.flatMap { segments[$0.id] }
    }

    private var colorScheme: ExperienceColorScheme { cachedColorScheme }

    private func refreshCachedColorScheme() {
        let hostStyle = self.host?.traitCollection.userInterfaceStyle
        if let bottom = bottomSegment {
            cachedColorScheme = ExperienceColorScheme(drawnBy: bottom, host: hostStyle)
            return
        }
        let forced = colorSchemeMode.userInterfaceStyle
        cachedColorScheme = ExperienceColorScheme(own: forced, forced: forced, inWindow: false, host: hostStyle)
    }

    /// The traits the session's text sizes are read from, the ones the
    /// scheme is read from ([`colorScheme`]): the bottom segment's while it
    /// is in a window, as every one above it is presented over it and has
    /// the same; otherwise the host's, which a segment not yet in its window
    /// joins. The app forces no text size, so unlike the scheme there is no
    /// forced value to prefer.
    private var textTraits: UITraitCollection? {
        let bottom = bottomSegment
        return bottom.flatMap { $0.viewIfLoaded?.window == nil ? nil : $0.traitCollection }
            ?? host?.traitCollection ?? bottom?.traitCollection
    }

    /// The environment for the scheme `dark` and the text sizes of `traits`:
    /// the body text size ([`bodyTextSize(in:)`]), and for each of the
    /// eleven text styles the font UIKit gives the style in `traits`, its
    /// point size and its weight ([`cssWeight(of:)`]). With no traits, the
    /// app's own.
    ///
    /// The presenter places the platform's own text field over each `input`
    /// island, so the environment says it does, and the Experience hides its
    /// own copy of each field. `reduceMotion` is told as given: the caller
    /// reads it ([`motionReduced`]), so a check that builds an environment
    /// never reads the simulator's setting by accident.
    package static func environment(
        dark: Bool,
        in traits: UITraitCollection?,
        reduceMotion: Bool,
        reduceTransparency: Bool = false,
        locale: String = NuxMachineEnvironment.defaultLocale,
        platform: String = NuxMachineEnvironment.defaultPlatform,
        supportsHaptics: Bool = NuxDefaultHapticEngine.hardwareSupportsHaptics
    ) -> NuxMachineEnvironment {
        let fonts = NuxMachineTextStyle.allCases.map { style in
            UIFont.preferredFont(forTextStyle: style.uiKit, compatibleWith: traits)
        }
        var environment = NuxMachineEnvironment(
            dark: dark,
            textSize: bodyTextSize(in: traits),
            styleSizes: fonts.map { Double($0.pointSize) },
            styleWeights: fonts.map { cssWeight(of: $0) },
            locale: locale,
            platform: platform,
            supportsHaptics: supportsHaptics
        )
        environment.platformControls = true
        environment.reduceMotion = reduceMotion
        environment.reduceTransparency = reduceTransparency
        return environment
    }

    /// The body text size UIKit gives `traits`, in points, as the SDK's
    /// experience screens read it (`ExperienceScreenViewController.fontScale(for:)`):
    /// 17 at the default size, 23 at the largest standard one and 53 at the
    /// largest accessibility one. With no traits, the app's own.
    package static func bodyTextSize(in traits: UITraitCollection?) -> Double {
        Double(UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).pointSize)
    }

    /// `font`'s weight as CSS numbers it, 100 to 900: the weight its own
    /// traits give (`kCTFontWeightTrait`, the traits of its descriptor), as
    /// the nearest of UIKit's nine weights, ultra light 100 through regular
    /// 400 and semibold 600 to black 900. A font whose traits give no weight
    /// is regular.
    package static func cssWeight(of font: UIFont) -> Double {
        let traits = CTFontCopyTraits(font as CTFont) as NSDictionary
        guard let given = traits[kCTFontWeightTrait as String] as? NSNumber else { return 400 }
        let weight = CGFloat(given.doubleValue)
        let nearest = stride(from: 100, through: 900, by: 100).min { one, other in
            abs(ExperienceRuntimeSystemFontProvider.uiWeight(one).rawValue - weight)
                < abs(ExperienceRuntimeSystemFontProvider.uiWeight(other).rawValue - weight)
        }
        return Double(nearest ?? 400)
    }

    /// Force the app's fixed scheme on a segment or a page, as the SDK's
    /// experience controller forces it on itself: `system` forces nothing.
    /// Its traits take the style at once, so a frame before it reaches its
    /// window already reads it.
    private func applyColorSchemeMode(to controller: UIViewController) {
        controller.overrideUserInterfaceStyle = colorSchemeMode.userInterfaceStyle
        if #available(iOS 17.0, *) { controller.updateTraitsIfNeeded() }
    }

    // MARK: Places

    /// Tell the session where each page's Screen is shown, at `now`, bottom
    /// first, when it is not where it was last told. A page under another
    /// in its segment is off screen and has no place until it shows again. Runs inside the
    /// loop's lane, after the environment, so it reaches the edge between
    /// frames, never inside a step. The frame that draws a Screen first runs
    /// this, so its first frame is drawn in its place; a Screen with no size
    /// yet has no place, and is told once it has one. A rotation, a change
    /// of size or of the safe area asks for a frame, and that frame's run of
    /// this tells the new place.
    private func tellPlaces(at now: Int64) async {
        guard let loop else { return }
        let edge = loop.edge
        let changed = toldPlaces.changes(loop.screens.map { (shown: $0.shown, place: $0.place) })
        for (shown, place) in changed {
            let at = "\(place.top) \(place.right) \(place.bottom) \(place.left) \(place.width)x\(place.height)"
            logger.info("machine.place \(shown.journey).\(shown.instance) \(at, privacy: .public)")
            await edge.place(place, for: shown, now: now)
            takeReports()
        }
    }

    // MARK: Words

    private static func record(_ record: NuxMachineSheetState.Record) -> NuxMachineSheetStatus.Record {
        switch record {
        case .notStarted: .notStarted
        case .open(let moment): .open(wakeAt: moment)
        case .ended: .ended
        case .faulted(let fault): .fault(fault.code)
        case .declined: .didNotStart
        }
    }

    private static func name(_ value: NuxMachineValue) -> String {
        switch value {
        case .bool(let yes): yes ? "true" : "false"
        case .number(let number): "\(number)"
        case .text(let text), .enumeration(let text): text
        case .nothing: "none"
        }
    }

    /// The status in two short sentences, as the Screen's accessibility value.
    package static func describe(_ status: NuxMachineSheetStatus) -> String {
        "Selected plan: \(status.plan ?? "none"). Record: \(describe(status.record))."
    }

    /// The record's state in words: open, with its wake moment when one is
    /// set, ended, the fault's code, or that it did not start.
    package static func describe(_ record: NuxMachineSheetStatus.Record) -> String {
        switch record {
        case .notStarted: "not started"
        case .open(nil): "open"
        case .open(let moment?):
            "open, wakes at " + Date(timeIntervalSince1970: Double(moment) / 1000).ISO8601Format()
        case .ended: "ended"
        case .fault(let code): "fault \(code)"
        case .didNotStart: "did not start"
        }
    }
}

/// One notice that the person left the app (`here` false) or came back,
/// with the moment of the presenter's clock when it was received
/// (milliseconds since the Unix epoch): the moment it is told at.
package struct NuxMachinePresence: Equatable, Sendable {
    package let here: Bool
    package let at: Int64

    package init(here: Bool, at: Int64) {
        self.here = here
        self.at = at
    }
}

/// The notices that the person left or came back, as received and not yet
/// told, oldest first: what a presenter keeps for its edge's session, and
/// what a Nux device keeps for its own (`PrimerDevice`). Each is kept with
/// the moment it was received, never earlier than one still waiting, so
/// they are told in the order received, each at its own moment.
package struct NuxMachinePresenceNotices: Sendable {
    /// The notices received and not yet told, oldest first.
    package private(set) var waiting: [NuxMachinePresence] = []

    package init() {}

    /// Keep a notice received at `moment`, or at the moment of the last one
    /// waiting if that is later (the clock set back). Returns the moment it
    /// is kept at.
    package mutating func receive(here: Bool, at moment: Int64) -> Int64 {
        let kept = max(moment, waiting.last?.at ?? .min)
        waiting.append(NuxMachinePresence(here: here, at: kept))
        return kept
    }

    /// The oldest notice received at or before `now`, taken out; none when
    /// there is none.
    package mutating func next(by now: Int64) -> NuxMachinePresence? {
        guard let first = waiting.first, first.at <= now else { return nil }
        waiting.removeFirst()
        return first
    }

    /// Drop each notice before her first leave: she left after them.
    /// Nothing is dropped when no leave waits.
    package mutating func dropBeforeFirstLeave() {
        guard let first = waiting.firstIndex(where: { !$0.here }) else { return }
        waiting.removeFirst(first)
    }

    /// The oldest notice, taken out, whatever its moment; none when there
    /// is none.
    package mutating func takeFirst() -> NuxMachinePresence? {
        waiting.isEmpty ? nil : waiting.removeFirst()
    }
}

/// The place each presented Screen was last told: one entry for each
/// presentation, and the only copy of its insets the presenter keeps. A
/// place is told when it differs from the one last told for the same
/// presentation, so the same place is told once however many frames read
/// it; it goes when its presentation does, so a presentation shown again
/// (a new presentation) is told its own.
package struct NuxMachineToldPlaces: Equatable, Sendable {
    /// The place last told for each presentation.
    package private(set) var places: [NuxMachineShown: NuxMachineScreenPlace] = [:]

    package init() {}

    /// The places to tell now, in the order given (bottom first): each
    /// presentation's whose place is known and is not the one last told.
    /// Each is taken as told.
    package mutating func changes(
        _ screens: [(shown: NuxMachineShown, place: NuxMachineScreenPlace?)]
    ) -> [(shown: NuxMachineShown, place: NuxMachineScreenPlace)] {
        var changed: [(shown: NuxMachineShown, place: NuxMachineScreenPlace)] = []
        for (shown, place) in screens {
            guard let place, places[shown] != place else { continue }
            places[shown] = place
            changed.append((shown, place))
        }
        return changed
    }

    /// Keep only the places of the presentations `held`: the others have
    /// gone, and their places with them.
    package mutating func keep(_ held: [NuxMachineShown]) {
        places = places.filter { held.contains($0.key) }
    }
}

/// What a presenter scheduled that something else keeps running: the wake
/// timer, which the main queue keeps until its moment, and the display
/// loop, which runs while UIKit or a frame keeps it. The presenter cancels
/// the timer when the record moves it and when it lets go of what it owns.
/// Freed with the presenter, whatever the record's state, this cancels the
/// timer and stops the loop, so neither outlives the presenter that
/// scheduled it.
private final class NuxMachineSheetSchedule {
    /// The wake timer, while one is set.
    private(set) var wake: (any DispatchSourceTimer)?
    /// The loop the presenter started.
    weak var loop: NuxMachineScreenLoop?
    /// The presenter's observers of UIKit's notices, which the
    /// notification center keeps: every one the presenter registered,
    /// until it lets go of them all at once.
    private var observers: [NSObjectProtocol] = []
    private var internalObservers: [NSObjectProtocol] = []

    /// Keep `added` with the observers already kept. It never removes one:
    /// only [`stopObserving()`] and the presenter's release do.
    func observe(_ added: [NSObjectProtocol]) {
        observers += added
    }

    func observeInternal(_ observer: NSObjectProtocol) {
        internalObservers.append(observer)
    }

    /// How many observers are kept.
    var observing: Int { observers.count }

    func stopObserving() {
        observers.forEach(NotificationCenter.default.removeObserver)
        internalObservers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        internalObservers = []
    }

    /// Call `fire` on the main queue at `moment` (milliseconds since the
    /// Unix epoch) on the wall clock, in place of any wake set before. A
    /// moment already past fires at once, and one passed while the app was
    /// suspended fires when it runs again.
    func setWake(at moment: Int64, _ fire: @escaping @Sendable () -> Void) {
        cancelWake()
        let at = max(0, moment)
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.setEventHandler { fire() }
        source.schedule(wallDeadline: DispatchWallTime(
            timespec: timespec(tv_sec: Int(at / 1000), tv_nsec: Int(at % 1000) * 1_000_000)))
        source.resume()
        wake = source
    }

    func cancelWake() {
        wake?.cancel()
        wake = nil
    }

    deinit {
        // Cancelling a dispatch timer is safe from any thread; the loop is
        // stopped on the main actor, where it lives. Removing an observer
        // is safe from any thread.
        wake?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
        internalObservers.forEach(NotificationCenter.default.removeObserver)
        if let loop {
            Task { @MainActor in loop.stop() }
        }
    }
}

/// A background task held while a Nux device tells its session the person
/// left and posts it (`PrimerDevice`), so UIKit lets the app finish that walk
/// before it is suspended. Ended once: when the walk is done, or when UIKit
/// says the time is up.
@MainActor
package final class NuxMachineBackgroundTask {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    package init(named name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    /// Whether it is still held: neither ended nor taken back by the system.
    package var held: Bool { identifier != .invalid }

    package func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

/// Where the edge's owner callback leaves its reports, from inside the
/// edge's turn, for the presenter to take on the main actor in order.
private final class NuxMachineReportInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [NuxMachineEdgeReport] = []

    func post(_ report: NuxMachineEdgeReport) {
        lock.withLock { reports.append(report) }
    }

    func take() -> [NuxMachineEdgeReport] {
        lock.withLock {
            defer { reports = [] }
            return reports
        }
    }
}

extension NuxMachineTextStyle {
    /// UIKit's name for the style.
    var uiKit: UIFont.TextStyle {
        switch self {
        case .largeTitle: .largeTitle
        case .title1: .title1
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .body: .body
        case .callout: .callout
        case .subheadline: .subheadline
        case .footnote: .footnote
        case .caption1: .caption1
        case .caption2: .caption2
        }
    }
}

/// What a record begins on: an event the host saw, with its values by name,
/// or the copy the server gave a device that held none.
package enum NuxMachineBeginning: Equatable, Sendable {
    case event(String, values: [NuxMachineNamedValue])
    case copy(Data)
    case resumeOrEvent(String?, values: [NuxMachineNamedValue])

    /// What it is, for the log.
    package var said: String {
        switch self {
        case .event(let event, _): event
        case .copy: "a copy"
        case .resumeOrEvent(let event, _): "resume|\(event ?? "<none>")"
        }
    }
}
#endif
