#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Metal
import NuxEngine
import QuartzCore
import UIKit

/// One page of what an edge shows: the Metal surface the engine draws one
/// presentation's Screen into, a page of a segment
/// ([`NuxMachineSegmentController`]), the native presentation that holds
/// it, and filling it to every edge. It is made for one presentation and
/// lives as long as that presentation does, so nothing of one presentation
/// reaches another: a route shown again is a new presentation and gets a
/// new controller. How it is presented (its style, a sheet's heights,
/// whether a swipe may take it away) is the segment's; the page carries
/// only its Screen, and what a swipe back from the edge on it does.
///
/// What it draws is the edge's Screen for its presentation
/// ([`NuxMachineEdge.screen(for:)`]), at each frame of the loop it belongs
/// to ([`NuxMachineScreenLoop`]). Once the edge no longer shows that
/// presentation it draws nothing more, so a Screen leaving the screen keeps
/// its last frame and never shows the presentation that replaced it. The
/// Screen is laid out by the engine at its surface's size, as the SDK's
/// Screens are, and drawn at the display's scale. Where it is shown (its
/// surface's safe-area insets and size) is its place ([`place`]), which the
/// presenter tells the session.
///
/// A Screen presented before its page's files are in shows the SDK's
/// loading screen over its surface, the moved views of `Nux`
/// ([`assets`]): the shimmer at once, then the recovery screen and a close
/// after the delay, or at once when a file fails. Once the files are in,
/// the loading screen stays until the first frame is drawn under it, and
/// then goes, with no fade. While it is up, the sheet that holds the page
/// cannot be swiped away.
@MainActor
package final class NuxMachineScreenViewController: UIViewController {
    /// The presentation this controller shows.
    package let presented: NuxMachinePresented
    package var shown: NuxMachineShown { presented.shown }

    /// What the host knows about the record, as the accessibility value of
    /// this Screen's view once its first frame is drawn, followed by how
    /// many frames have been drawn. The view is no element of its own: a
    /// check finds it by its identifier, and a screen reader reads only the
    /// Screen's lines and buttons.
    package var statusText = "" {
        didSet { updateAccessibility() }
    }

    /// Whether a screen reader can reach this Screen: false while another
    /// presentation is over it, from the moment that one starts to arrive.
    /// The Screen under a sheet keeps its elements, hidden, so its place is
    /// kept for when the sheet has gone, and none of them takes an action
    /// until then.
    /// Covered, it drops what the screen reader asked of it and has not
    /// been sent ([`dropScreenReaderRequests`]): the reader's focus is on
    /// what covers it, and a held tap must not press a node under a sheet.
    ///
    /// Covered, the Screen's field gives up the keyboard and is owed it
    /// ([`owed`]). When the cover goes, the field takes it back, unless
    /// something else took the focus: once the cover's transition has
    /// ended, when one is running, since a cover over the whole screen has
    /// the Screen out of its window until then; at once otherwise
    /// ([`payOwed(transitionEnded:)`]).
    package var reachable = true {
        didSet {
            viewIfLoaded?.accessibilityElementsHidden = !reachable
            if !reachable { dropScreenReaderRequests() }
            guard reachable != oldValue else { return }
            if !reachable {
                owedWaitsForCover = false
                if let field = focusedField, let shown = fieldOwners[field.box] {
                    let hadEngineFocus = (field as? NuxMachineDrawnField)?.hadEngineFocus ?? false
                    owed = (box: field.box, shown: shown, hadEngineFocus: hadEngineFocus)
                    field.resignFirstResponderWithoutBlur()
                }
            } else {
                retryPendingDeclarativeFocus()
                payOwed()
            }
        }
    }

    /// Frames drawn to the screen.
    package private(set) var framesDrawn = 0
    /// Whether the most recent presented `draw(...)` captured any semantic data
    /// (full semantic tree or lightweight scroll regions).
    package private(set) var lastDrawCapturedSemantics = false
    /// Whether the most recent presented `draw(...)` captured the full semantic
    /// node tree (as opposed to `.none` or `.scrollRegionsOnly`), for unit tests.
    package private(set) var lastDrawCapturedFullSemanticsForTesting = false
    /// Whether the most recent presented `draw(...)` skipped post-present
    /// semantic capture due to a transient `HandleMismatch` revision skew, for unit tests.
    package private(set) var lastDrawSemanticsStaleForTesting = false
    private var consecutiveStaleSemanticsFrames = 0
    private static let maxConsecutiveStaleSemanticsRefreshes = 3
    /// Current number of uncompleted Metal frames in flight on this surface,
    /// for unit tests verifying bounded 3-deep submission and drain behavior.
    package var inFlightFrameCountForTesting: Int { inFlightFrames.inFlightCount }
    /// Test seam invoked on `drawableQueue` to observe/override off-main drawable acquisition.
    package var acquireDrawableForTesting: (@Sendable (@Sendable () -> NuxieNativeDrawable?) -> NuxieNativeDrawable?)?
    /// Whether this Screen currently needs pre-step size preparation, for unit tests.
    package var needsSizePreparationForTesting: Bool { needsSizePreparation }
    /// Whether this Screen currently needs `trustPointerTimes` before stepping pointers, for unit tests.
    package var needsTrustPointerTimesForTesting: Bool { needsTrustPointerTimes }
    /// Whether an external accessibility client has queried accessibility elements.
    package var accessibilityClientActiveForTesting: Bool { accessibilityClientActive }
    /// Whether UIKit accessibility elements are currently populated for the latest frame.
    package var hasPopulatedAccessibilityElementsForTesting: Bool { hasPopulatedAccessibilityElements }
    /// The surface's currently published scroll regions, for unit tests.
    package var surfaceScrollRegionsForTesting: [NuxieNativeScrollRegion]? { surface.scrollRegions }
    /// Whether a drawn frame has published semantics since the last `frameEnded`, for unit tests.
    package var shownSinceFrameForTesting: Bool { shownSinceFrame }
    /// Whether an asynchronous on-demand semantic capture is currently in flight, for unit tests.
    package var hasPendingOnDemandSemanticsForTesting: Bool { onDemandSemanticsTask != nil }
    /// Returns whether iOS assistive technology currently requires semantic capture.
    /// Overridable by tests to verify live VoiceOver / Switch Control / AssistiveTouch
    /// transitions without mutating system accessibility settings.
    package var isAssistiveTechnologyRunning: @MainActor () -> Bool = {
        UIAccessibility.isVoiceOverRunning
            || UIAccessibility.isSwitchControlRunning
            || UIAccessibility.isAssistiveTouchRunning
    }

    /// What a swipe back from the edge on this page does now, as the
    /// machine last answered it: `nil` for anything not shown as a push.
    /// The presenter sets it from every report ([`follow`]), so it is never
    /// older than the frame on screen, and UIKit's pop recognizer reads it
    /// through the segment when the person starts a swipe from the edge
    /// ([`NuxMachineSegmentController.popMayBegin()`]).
    package private(set) var swipeBack: NuxMachineSwipeWould?

    /// Effective status bar and home indicator appearance for the topmost row
    /// rendered on this page (`status-bar=` / `home-bar=`), updated on every
    /// machine report.
    package private(set) var systemBars: NuxMachineSystemBars?

    /// Whether this page waits for its files: while the edge says they are
    /// not all in ([`assets`]), coming or failed. It follows the files, not
    /// what the page drew, so a page under another in its segment, which
    /// draws nothing, stops waiting when the files arrive, as the page on
    /// top does. The segment that holds the page reads it: a sheet with a
    /// page that waits cannot be swiped away, since the close is the way
    /// out ([`NuxMachineModalReason.loading`]).
    package var waitsForFiles: Bool { assets != .ready }

    /// Told when the session's environment would change with this Screen's
    /// traits: its colors (the phone turned dark or light, or a style was
    /// forced on it or lifted), the person's text size, or Bold Text, which
    /// the text styles' weights follow. The presenter reads the session's
    /// environment again then.
    package var onEnvironmentChange: (@MainActor () -> Void)?

    /// Pointers that arrived and wait for the next frame.
    fileprivate var pointers: [NuxieNativePointerEvent] = []
    /// Targeted UTF-16 text edits queued by custom drawn inputs for the next frame.
    fileprivate var textEdits: [NuxieNativeTextEdit] = []
    /// Per-box counts of queued text edits in `textEdits`, used to settle echo suppression.
    fileprivate var pendingTextEditCounts: [NuxieNativeSceneObject: Int] = [:]
    /// Per-box counts of text edits buffered by `NuxMachineEdge` while deferred-
    /// picture recovery paused player stepping; settled only when the preserved
    /// player consumes and renders them after recovery.
    private var deferredTextEditCounts: [NuxieNativeSceneObject: Int] = [:]
    /// Synthetic `.exit` events for gestures interrupted when a shell covered
    /// the page, flushed to the preserved player on `reveal()` while their
    /// surface pointer IDs are released immediately to prevent slot leaks.
    private var deferredPointerExits: [Int32: NuxieNativePointerEvent] = [:]
    /// Focus/key inputs queued by custom drawn inputs (such as Return) for the next frame.
    fileprivate var focusInputs: [NuxieNativeFocusInput] = []
    /// A screen reader's tap that waits for the next frame ([`activate`]).
    /// At most one: a tap is asked of the snapshot shown now, and queuing it
    /// spends that snapshot, so a second activation of the same snapshot is
    /// refused and one of a newer snapshot replaces it (the engine would
    /// refuse the older one anyway).
    fileprivate var semanticTap: NuxMachineSemanticTap?
    /// What the screen reader asked of this Screen's `scroll`s and is not
    /// done: a reveal of the node it focused, a tap waiting behind it,
    /// pages, a page line to tell, and whether the Screen is at rest
    /// ([`NuxMachineScreenReaderScrolling`]).
    fileprivate var scrolling = NuxMachineScreenReaderScrolling()
    /// Whether a snapshot was shown since the last frame ended: the frame
    /// that ends next drew it ([`frameEnded`]).
    private var shownSinceFrame = false
    /// Told when the screen reader's scroll gesture moved a page, with the
    /// argument posted: the page line, "Page n of m". The post itself,
    /// unless a check listens instead.
    package var pageScrolled: (Any?) -> Void = { UIAccessibility.post(notification: .pageScrolled, argument: $0) }
    /// The size the engine lays this presentation's Screen out at and draws,
    /// once applied.
    fileprivate var sized: Size?
    /// The runtime instance `sized` was last applied to, allowing steady-state
    /// frames to skip redundant pre-step `NuxMachineEdge` actor hops.
    private weak var sizedRuntime: NuxieNativeRuntime?
    /// Runtime whose pointer times have already been trusted, avoiding
    /// repeated `edge.drawings` / `trustPointerTimes` actor hops on frames
    /// 2..N of a drag gesture without `ObjectIdentifier` heap-reuse ABA.
    private weak var pointerTimesTrustedRuntime: NuxieNativeRuntime?
    /// Bounded 3-deep Metal submission gate matching
    /// `CAMetalLayer.maximumDrawableCount = 3` and `nux-renderer`'s 3-slot ring
    /// buffers. Eliminates per-frame `await completion.wait()` stalls on steady-
    /// state 120 Hz frames while bounding GPU queue depth and draining on resize.
    private let inFlightFrames = NuxMachineInFlightFrameGate(maxInFlight: 3)
    /// Dedicated `.userInteractive` serial queue for off-main `CAMetalLayer.nextDrawable()`.
    private let drawableQueue = DispatchQueue(label: "com.nuxie.machine.drawable", qos: .userInteractive)
    fileprivate let drawableGate: DrawableAcquisitionGate
    /// The size the last frame that reached the screen was drawn at.
    private var drawnAt: Size?
    /// The color the surface is cleared to before each draw: the
    /// presentation's canvas, as the edge holds it. Initialized from
    /// `presented.canvas` so the container and shell match before frame 1,
    /// and kept synchronized by the loop ([`NuxMachineScreenLoop`]) before
    /// each frame draws. Opaque when `(canvas >> 24) == 0xff`.
    fileprivate var canvas: UInt32 = 0 {
        didSet {
            guard canvas != oldValue, isViewLoaded else { return }
            applyCanvasBackground()
        }
    }

    /// Where the files the page draws stand, as the presenter was last told
    /// ([`NuxMachineAssets`]). A Screen presented with its files in shows
    /// no loading screen. One presented before they are in shows it, and
    /// follows each change until its first frame is drawn:
    ///
    /// - waiting: the shimmer; the recovery screen and the close show once
    ///   the delay has passed, as the SDK's experience screens show them;
    /// - failed: the recovery screen and the close at once, offline only
    ///   when every failed file failed offline;
    /// - ready: the recovery screen and the close go, and the loading screen
    ///   stays until the first frame drawn under it.
    ///
    /// Once its first frame is drawn the loading screen never comes back.
    package var assets: NuxMachineAssets {
        didSet {
            guard assets != oldValue else { return }
            if (oldValue != .ready) != waitsForFiles {
                (navigationController as? NuxMachineSegmentController)?.pageLoadingChanged()
            }
            guard isViewLoaded else { return }
            showAssets()
        }
    }

    /// Told when the person taps Try Again on the recovery screen.
    package var onRefresh: (@MainActor () -> Void)?
    /// Told when the person taps the close on the recovery screen.
    package var onExit: (@MainActor () -> Void)?
    /// Told once per `(shown, box)` when an island on this Screen cannot be
    /// placed. Non-fatal; carries only presentation and scene-object identifiers.
    package var onIslandUnplaced: (@MainActor (NuxMachineUnplacedIsland) -> Void)?
    /// Told when a native platform control reports a changed intrinsic size
    /// (in points) for `box`. Invoked alongside edge natural-size updates.
    package var onIslandNaturalSize: (@MainActor (NuxieNativeSceneObject, CGSize) -> Void)?
    /// Told when the loading shimmer becomes visible for this Screen.
    package var onLoadingShimmerShown: (@MainActor () -> Void)?
    /// Told once when this Screen presents its first visible Metal frame (after
    /// any loading shell is dismissed), optionally carrying the drawable's
    /// monotonic presentation timestamp in uptime nanoseconds.
    package var onFirstFramePresented: (@MainActor (UInt64?) -> Void)?
    /// Told once when this Screen finishes drawing its first Metal frame
    /// (`framesDrawn` transitions `0 -> 1`).
    package var onFirstFrameDrawn: (@MainActor () -> Void)?

    /// What shows over the surface.
    private enum Shell {
        /// Nothing: the page is drawn.
        case none
        /// The loading view, with the shimmer.
        case loading
        /// The recovery screen and the close.
        case recovery
    }

    private var shell = Shell.none {
        didSet {
            if (oldValue == .none) != (shell == .none) {
                setNeedsStatusBarAppearanceUpdate()
                setNeedsUpdateOfHomeIndicatorAutoHidden()
            }
        }
    }
    private var firstVisibleFrameReported = false
    private var firstDrawablePresented = false
    private var firstDrawablePresentedUptimeNanos: UInt64?
    private var shellCoveredSurface = false
    /// Set when the recovery view replaces an already-drawn placeholder page so
    /// a subsequent Try Again waits for a fresh rendered frame before revealing.
    private var needsFreshDrawAfterRecovery = false
    private var shellDismissalDisplayed = true
    private var shellDismissedDisplayUptimeNanos: UInt64?
    private var shellRevealObserver: DisplayBoundaryObserver?
    private var shimmerDisplayObserver: DisplayBoundaryObserver?
    #if targetEnvironment(simulator)
    private var simulatorDrawableObserver: DisplayBoundaryObserver?
    #endif
    private var reportedShimmerVisible = false
    /// How long the shimmer shows before the recovery screen and the close.
    private let recoveryDelay: TimeInterval
    /// The wait for that delay, while one runs.
    private var recoveryReveal: Task<Void, Never>?
    private let loadingView = UIView()
    private let shimmer = ExperienceShellShimmerView()
    private lazy var recovery = ExperienceShellRecoveryView(onRetry: { [weak self] in self?.retry() })
    private let closeControl = ExperienceGlassControl(systemImageName: "xmark", accessibilityLabel: "Close")
    private var palette = ExperienceShellPalette(prefersLightContent: true)

    private weak var loop: NuxMachineScreenLoop?
    /// The loop's deliveries, held from this Screen's start, which its
    /// fields send their edits through.
    private let delivery: NuxMachineDelivery
    /// What the page's rise for the keyboard is worked out from
    /// ([`keyboardRise()`]). Each of its three inputs has one writer: the
    /// keyboard ([`keyboardChanged(_:)`]), the fields' boxes
    /// ([`placeFields(_:covered:)`]) and the focus ([`editing(_:in:)`]). Assigning
    /// it is the only thing that moves the page ([`followKeyboard(from:)`]),
    /// so no input can change without the rise being worked out again.
    private var riseInputs = RiseInputs() {
        didSet { followKeyboard(from: oldValue) }
    }
    private let surface = NuxMachineSurfaceView()
    private let container = UIView()
    /// The page as the person sees it: the surface, and the islands' fields
    /// over it. The keyboard moves it ([`keyboardChanged(_:)`]).
    private let content = SemanticContentView()
    /// The platform's fields over the input islands of every presentation
    /// the Screen's page draws, its rows' among them, at the surface's size.
    /// Only a focused field takes its own touches; a tap on any other is
    /// heard on the surface, which the islands view listens on, and a tap on
    /// no field ends the focused one's editing.
    private let islands: NuxMachineIslandsView
    /// The platform text field over each `.input` island the last frame read, by its box.
    private var fields: [NuxieNativeSceneObject: NuxMachineIslandField] = [:]
    /// The custom engine-drawn input proxy over each drawn field the last frame read, by its box.
    private var drawnFields: [NuxieNativeSceneObject: NuxMachineDrawnField] = [:]
    /// The native platform control over each `.button`/`.toggle`/`.slider`/`.select` island, by its box.
    private var platformControls: [NuxieNativeSceneObject: any NuxMachinePlatformControlView] = [:]
    /// Last intrinsic size reported per platform control box, for deduplication.
    private var reportedNaturalSizes: [NuxieNativeSceneObject: CGSize] = [:]
    /// Most recently drawn runtime, used for synchronous `UITextInput` geometry reads.
    private weak var currentRuntime: NuxieNativeRuntime?
    /// Each island's frame as the last frame read it, by its box.
    private var islandFrames: [NuxieNativeSceneObject: NuxieNativeIslandFrame] = [:]
    /// The faces the presentation's fields draw with, by their place in the
    /// records' assets. The loop sets them from the edge with the canvas.
    fileprivate var faces: [UInt32: NuxMachineFace] = [:]
    /// The field owed the keyboard, by its box and the presentation it
    /// belongs to: the one that had it when something came over it, a
    /// native cover over the Screen ([`reachable`]) or a row inside the page
    /// over its presentation, as the edge says with the frame, which takes
    /// every island of that presentation away ([`placeFields(_:covered:)`]).
    /// Held by identity, not by the field, since a row over the
    /// presentation removes the field and the frame that reads the box
    /// again makes a new one. Both covers may come and go in any order; the
    /// claim is paid once, by one rule ([`payOwed(transitionEnded:)`]). It
    /// lapses when a field begins editing, and when a frame reads no island
    /// on its box while no row is over its presentation: the input is gone,
    /// or its own row was popped.
    private var owed: (box: NuxieNativeSceneObject, shown: NuxMachineShown, hadEngineFocus: Bool)?
    /// A cover's leaving was cancelled (a swipe down let go, the sheet
    /// staying): the claim waits for the cover to come and go again.
    private var owedWaitsForCover = false
    /// The transition the claim waits for, so that one completion is asked
    /// of it however many frames are drawn while it runs.
    private weak var owedTransition: AnyObject?
    /// The presentation each field's island belongs to, by its box, as the
    /// last frame read it.
    private var fieldOwners: [NuxieNativeSceneObject: NuxMachineShown] = [:]
    /// The Screen's lines and buttons, and its fields in their nodes'
    /// places, as the page's accessibility elements: the engine's semantic
    /// snapshot of each frame drawn, shown the way every Screen the engine
    /// draws shows it. They are the page's, not the surface's, so the
    /// fields over it are read once, in the one reading order, and move with
    /// it.
    private lazy var semantics = ExperienceSemanticAccessibilityContainer(
        view: content, pageScrolled: { [weak self] argument in self?.pageScrolled(argument) })
    /// The snapshot the elements show now; an activation acts on it only.
    private var latest: NuxieNativeSemanticCapture?
    /// Whether an external accessibility client (such as XCUITest, Voice Control,
    /// or Accessibility Inspector) has queried `content.accessibilityElements`.
    private var accessibilityClientActive = false
    /// Whether `semantics` currently exposes elements for the latest drawn frame.
    private var hasPopulatedAccessibilityElements = false
    /// Re-entry guard while synchronously fulfilling an accessibility query.
    private var isServingAccessibilityQuery = false
    /// Island boxes from the most recent `draw(...)`, reused if assistive tech
    /// turns on mid-screen and triggers an on-demand semantic capture.
    private var lastIslandBoxes: [NuxieNativeSceneObject] = []
    /// In-flight on-demand semantic capture triggered when assistive tech or an
    /// accessibility client becomes active after a frame skipped semantics.
    private var onDemandSemanticsTask: Task<Void, Never>?
    private var onDemandSemanticsToken: UUID?
    /// Whether the surface's layer has been given the engine's Metal device,
    /// which every Screen the engine opens shares.
    private var deviceConfigured = false
    /// Whether the last frame drawn showed a step playing inside the page,
    /// so its elements were cleared ([`draw`]).
    private var steppingInPage = false

    fileprivate struct Size: Equatable {
        let pixelWidth: UInt32
        let pixelHeight: UInt32
        let scale: Float
    }

    /// A page for `presented`, whose frames `loop` runs. It fills what it
    /// is shown in, to every edge, under the status bar and the home
    /// indicator where they reach it, and is told those insets so its page
    /// keeps its content clear of them ([`place`]). Inside a segment that is
    /// the segment's: a cover's the screen's, and a sheet's the sheet's own,
    /// whose top inset is 0, as the sheet starts below the status bar, and
    /// whose bottom is the home indicator's. A pushed page gets the insets
    /// of the segment it is pushed in.
    ///
    /// `assets` is where the page's files stand when it is presented, and
    /// `recoveryDelay` how long the shimmer shows before the recovery screen
    /// ([`assets`]).
    package init(presenting presented: NuxMachinePresented, loop: NuxMachineScreenLoop,
                 assets: NuxMachineAssets = .ready, recoveryDelay: TimeInterval = 5.0) {
        self.presented = presented
        self.loop = loop
        self.assets = assets
        self.recoveryDelay = recoveryDelay
        self.canvas = presented.canvas
        self.swipeBack = presented.swipeBack
        self.systemBars = presented.systemBars
        self.islands = NuxMachineIslandsView()
        self.delivery = loop.delivery
        self.drawableGate = DrawableAcquisitionGate(
            backgrounded: UIApplication.shared.applicationState == .background,
            loopStopSignal: loop.stopSignal
        )
        super.init(nibName: nil, bundle: nil)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(applicationDidEnterBackground(_:)),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(applicationWillEnterForeground(_:)),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(windowDidBecomeHidden(_:)),
                           name: UIWindow.didBecomeHiddenNotification, object: nil)
        center.addObserver(self, selector: #selector(windowDidBecomeVisible(_:)),
                           name: UIWindow.didBecomeVisibleNotification, object: nil)
        if #available(iOS 17.0, *) {
            registerForTraitChanges(
                [UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self]
            ) { (self: NuxMachineScreenViewController, previous: UITraitCollection) in
                self.handleEnvironmentTraitChange(from: previous)
            }
        }
        self.islands.onUnplaced = { [weak self] event in
            self?.onIslandUnplaced?(event)
        }
    }

    deinit {
        drawableGate.setStopped(true)
        NotificationCenter.default.removeObserver(self)
    }

    /// Take what the session shows of this presentation now: what a swipe
    /// back from the edge does and its surface canvas color. System bar
    /// appearance is applied separately by the presenter
    /// (`applySystemBars(_:animated:)`) using the topmost active row on this
    /// native page.
    package func follow(_ now: NuxMachinePresented) {
        guard now.shown == shown else { return }
        if swipeBack != now.swipeBack {
            swipeBack = now.swipeBack
        }
        if canvas != now.canvas {
            canvas = now.canvas
        }
    }

    /// Applies resolved status bar and home indicator preferences, notifying
    /// UIKit only when a status bar or home indicator preference actually changed.
    package func applySystemBars(_ next: NuxMachineSystemBars?, animated: Bool) {
        guard systemBars != next else { return }
        let old = systemBars
        systemBars = next
        if isViewLoaded && canvas == 0xFFFF_FFFF && old?.statusLightInk != next?.statusLightInk {
            container.backgroundColor = containerCanvasColor
        }
        let statusChanged = old?.statusLightInk != next?.statusLightInk
            || old?.statusVisible != next?.statusVisible
        let homeChanged = old?.homeAutoHide != next?.homeAutoHide
        if statusChanged {
            if animated, viewIfLoaded?.window != nil {
                UIView.animate(withDuration: 0.2) {
                    self.setNeedsStatusBarAppearanceUpdate()
                }
            } else {
                setNeedsStatusBarAppearanceUpdate()
            }
        }
        if homeChanged {
            setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
    }

    override package var preferredStatusBarStyle: UIStatusBarStyle {
        if shell != .none {
            guard shellCanvasColor != nil else { return .default }
            return palette.prefersLightContent ? .lightContent : .darkContent
        }
        guard let bars = systemBars else { return .default }
        return bars.statusLightInk ? .lightContent : .darkContent
    }

    override package var prefersStatusBarHidden: Bool {
        guard shell == .none, let bars = systemBars else { return false }
        return !bars.statusVisible
    }

    override package var preferredStatusBarUpdateAnimation: UIStatusBarAnimation {
        .fade
    }

    override package var prefersHomeIndicatorAutoHidden: Bool {
        guard shell == .none else { return false }
        return systemBars?.homeAutoHide ?? false
    }

    /// The screen reader's escape (the two-finger Z) on this page: the
    /// gesture it stands for, as the segment that holds the page works it
    /// out ([`NuxMachineSegmentController.escape(from:)`]); a swipe back
    /// on a pushed page, a swipe down on a sheet, and nothing on a cover's
    /// first page. A page in no segment passes it on.
    override package func accessibilityPerformEscape() -> Bool {
        guard let segment = navigationController as? NuxMachineSegmentController else { return false }
        return segment.escape(from: self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override package func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        observeShimmerDisplayIfNeeded()
        observeShellDismissalIfNeeded()
        #if targetEnvironment(simulator)
        observeSimulatorDrawablePresentationIfNeeded()
        #endif
        if needsAncestorScrollRegions && surface.scrollRegions == nil && framesDrawn > 0 {
            loop?.requestFrame()
        }
    }

    override package func loadView() {
        container.accessibilityIdentifier = "nuxie-machine-screen"
        container.accessibilityLabel = "Screen"
        container.accessibilityElementsHidden = !reachable
        surface.isAccessibilityElement = false
        semantics.setActive(true)
        content.onAccessibilityRequested = { [weak self] in
            self?.handleAccessibilityClientRequest()
        }
        surface.onPointers = { [weak self] incoming in
            guard let self else { return }
            if self.shell != .none {
                // Release terminal pointer IDs immediately so none of the 64
                // surface slots can leak while recovery/loading covers the page,
                // and queue synthetic exits for any previously active gesture.
                self.heard(incoming, taken: [], placed: false, forwarded: false)
                let downHere = Set(incoming.filter { $0.kind == .down }.map(\.pointerID))
                for event in incoming where (event.kind == .up || event.kind == .exit) && !downHere.contains(event.pointerID) {
                    self.deferredPointerExits[event.pointerID] = NuxieNativePointerEvent(
                        kind: .exit,
                        x: event.x,
                        y: event.y,
                        pointerID: event.pointerID,
                        timestamp: event.timestamp
                    )
                }
                return
            }
            guard let loop = self.loop, !loop.stopped else { return }
            self.pointers += incoming
            loop.requestFrame()
        }
        surface.onGeometryChange = { [weak self] in
            guard let self else { return }
            if surface.window == nil || surface.isHidden || surface.metalLayer.isHidden || measured != sized {
                drawableGate.invalidate()
            }
            // Out of its window the Screen is stepped no more: what the
            // screen reader asked of it goes, so nothing waits for frames.
            if surface.window == nil {
                dropScreenReaderRequests()
                cancelShimmerObservation()
                cancelShellRevealObservation()
                #if targetEnvironment(simulator)
                cancelSimulatorDrawableObservation()
                #endif
            } else {
                observeShimmerDisplayIfNeeded()
                observeShellDismissalIfNeeded()
                #if targetEnvironment(simulator)
                observeSimulatorDrawablePresentationIfNeeded()
                #endif
            }
            loop?.requestFrame()
        }
        surface.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        islands.translatesAutoresizingMaskIntoConstraints = false
        content.backgroundColor = .clear
        content.addSubview(surface)
        content.addSubview(islands)
        islands.listen(on: surface)
        // The islands read the Screen's reach, which stays the Screen's: a
        // covered Screen's fields (including one behind recovery or loading)
        // are no focus target and take no touch.
        islands.reach = { [weak self] in
            guard let self else { return false }
            return self.reachable && self.shell == .none
        }
        container.addSubview(content)
        view = container
        // The page, and the surface in it, reach every edge of what the
        // Screen is presented in, a cover's screen or a sheet; its place is
        // the safe-area insets that gives it. The islands lie over the
        // surface at its size. (`addShell()` sets `container.backgroundColor`
        // via `applyCanvasBackground()`.)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.topAnchor.constraint(equalTo: container.topAnchor),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            surface.topAnchor.constraint(equalTo: content.topAnchor),
            surface.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            islands.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            islands.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            islands.topAnchor.constraint(equalTo: surface.topAnchor),
            islands.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
        ])
        for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardWillHideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged(_:)), name: name,
                                                   object: nil)
        }
        for name in [
            UIAccessibility.voiceOverStatusDidChangeNotification,
            UIAccessibility.switchControlStatusDidChangeNotification,
            UIAccessibility.assistiveTouchStatusDidChangeNotification,
        ] {
            NotificationCenter.default.addObserver(self, selector: #selector(accessibilityStatusChanged(_:)),
                                                   name: name, object: nil)
        }
        addShell()
        updateAccessibility()
    }

    // MARK: The loading screen

    /// The loading view with its shimmer, the recovery screen and the close,
    /// over the surface, hidden, each set up and pinned as the SDK's
    /// experience screens set them up; no activity indicator. Then the
    /// loading screen shows when the page is presented before its files are
    /// in.
    /// Explicit non-white opaque canvas color (`alpha == 0xff`, excluding the
    /// compiler's unconditional default white `0xFFFF_FFFF`), used to tint the
    /// loading/recovery shell and determine its status-bar contrast. Default
    /// white and transparent/translucent canvases keep adaptive
    /// `.systemBackground` so Dark Mode shells and status-bar legibility stay
    /// intact.
    private var shellCanvasColor: UIColor? {
        (canvas >> 24) == 0xff && canvas != 0xFFFF_FFFF
            ? NuxMachineIslandField.color(canvas)
            : nil
    }

    /// Pre-frame-1 background for `container`:
    /// - Transparent/translucent canvases (`alpha < 0xff`) stay `.clear`.
    /// - Explicit non-white opaque canvases paint that canvas color.
    /// - Compiler default white (`0xFFFF_FFFF`) consults `systemBars`:
    ///   `statusLightInk == false` (light scene) paints `#FFFFFF` even inside
    ///   dark-mode hosts; `statusLightInk == true` (dark scene) paints a dark
    ///   ground so dark experiences do not flash white; `nil` adapts via
    ///   `.systemBackground`.
    private var containerCanvasColor: UIColor {
        guard (canvas >> 24) == 0xff else { return .clear }
        if canvas != 0xFFFF_FFFF {
            return NuxMachineIslandField.color(canvas)
        }
        guard let bars = systemBars else { return .systemBackground }
        return bars.statusLightInk
            ? UIColor.systemBackground.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
            : NuxMachineIslandField.color(canvas)
    }

    private func applyCanvasBackground() {
        container.backgroundColor = containerCanvasColor
        let shellGround = shellCanvasColor ?? .systemBackground
        loadingView.backgroundColor = shellGround
        recovery.backgroundColor = shellGround
        applyPalette()
    }

    private func addShell() {
        loadingView.isHidden = true
        loadingView.accessibilityIdentifier = "nuxie-experience-loading-shell"
        loadingView.accessibilityLabel = "Experience loading"
        loadingView.isAccessibilityElement = true
        shimmer.accessibilityIdentifier = "nuxie-experience-shimmer"
        recovery.isHidden = true
        closeControl.accessibilityIdentifier = "nuxie-experience-close"
        closeControl.isHidden = true
        closeControl.addAction(UIAction { [weak self] _ in self?.onExit?() }, for: .touchUpInside)
        loadingView.addSubview(shimmer)
        container.addSubview(loadingView)
        container.addSubview(recovery)
        container.addSubview(closeControl)
        for view in [loadingView, shimmer, recovery, closeControl] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            loadingView.topAnchor.constraint(equalTo: container.topAnchor),
            loadingView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            loadingView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            loadingView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            shimmer.topAnchor.constraint(equalTo: loadingView.topAnchor),
            shimmer.leadingAnchor.constraint(equalTo: loadingView.leadingAnchor),
            shimmer.trailingAnchor.constraint(equalTo: loadingView.trailingAnchor),
            shimmer.bottomAnchor.constraint(equalTo: loadingView.bottomAnchor),
            recovery.topAnchor.constraint(equalTo: container.topAnchor),
            recovery.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            recovery.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            recovery.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            closeControl.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 12),
            closeControl.trailingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.trailingAnchor,
                                                   constant: -16),
        ])
        applyCanvasBackground()
        switch assets {
        case .ready: break
        case .waiting: showLoading()
        case .failed(let failures): showRecovery(Self.reason(failures))
        }
    }

    /// Follow a change of where the files stand, while the loading screen
    /// is up ([`assets`]).
    private func showAssets() {
        switch assets {
        case .failed(let failures):
            showRecovery(Self.reason(failures))
        case .waiting:
            // Once the delay has shown the recovery screen it stays: the
            // files are still coming, and Try Again is there.
            guard shell != .none, shell != .recovery else { return }
            showLoading()
        case .ready:
            guard shell != .none else { return }
            recoveryReveal?.cancel()
            recoveryReveal = nil
            if framesDrawn > 0 && !needsFreshDrawAfterRecovery {
                reveal()
            } else {
                showLoading(waitingForRecovery: false)
                loop?.requestFrame()
            }
        }
    }

    /// Suspends underlying page touch handling, editing/keyboard focus, and
    /// accessibility elements while a loading or recovery shell covers the page.
    private func suspendContentForShell() {
        content.isUserInteractionEnabled = false
        content.accessibilityElementsHidden = true
        let discarded = pointers
        pointers.removeAll()
        let downInDiscarded = Set(discarded.filter { $0.kind == .down }.map(\.pointerID))
        let activeExits = surface.cancelActivePointers()
        if !discarded.isEmpty {
            heard(discarded, taken: [], placed: false, forwarded: false)
        }
        if !activeExits.isEmpty {
            heard(activeExits, taken: [], placed: false, forwarded: false)
        }
        for event in discarded where (event.kind == .up || event.kind == .exit) && !downInDiscarded.contains(event.pointerID) {
            deferredPointerExits[event.pointerID] = NuxieNativePointerEvent(
                kind: .exit,
                x: event.x,
                y: event.y,
                pointerID: event.pointerID,
                timestamp: event.timestamp
            )
        }
        for event in activeExits where !downInDiscarded.contains(event.pointerID) {
            deferredPointerExits[event.pointerID] = event
        }
        onDemandSemanticsTask?.cancel()
        onDemandSemanticsTask = nil
        onDemandSemanticsToken = nil
        retirePublishedAccessibilityTree(clearLatest: true, suppressSubviews: true)
        owedWaitsForCover = false
        if let field = focusedField, let shown = fieldOwners[field.box] {
            let hadEngineFocus = (field as? NuxMachineDrawnField)?.hadEngineFocus ?? false
            owed = (box: field.box, shown: shown, hadEngineFocus: hadEngineFocus)
            field.resignFirstResponderWithoutBlur()
        } else {
            content.endEditing(true)
        }
    }

    /// The loading view with the shimmer running, the recovery screen and
    /// the close hidden; and, unless the files are in, one wait for the
    /// delay, after which the recovery screen and the close show.
    private func showLoading(waitingForRecovery: Bool = true) {
        shell = .loading
        shellCoveredSurface = true
        shellDismissalDisplayed = false
        shellDismissedDisplayUptimeNanos = nil
        cancelShellRevealObservation()
        suspendContentForShell()
        recovery.isHidden = true
        closeControl.isHidden = true
        loadingView.isHidden = false
        shimmer.configure(backgroundColor: shellCanvasColor ?? .systemBackground, palette: palette,
                          reduceMotion: UIAccessibility.isReduceMotionEnabled)
        container.bringSubviewToFront(loadingView)
        if shimmer.isAnimating, !shimmer.isHidden {
            observeShimmerDisplayIfNeeded()
        } else {
            cancelShimmerObservation()
        }
        guard waitingForRecovery, recoveryReveal == nil else { return }
        let delay = max(0, recoveryDelay)
        recoveryReveal = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self, !Task.isCancelled, self.shell == .loading, self.assets != .ready else { return }
            self.recoveryReveal = nil
            // Nothing has failed yet: the files are only slow.
            self.showRecovery(.unavailable)
        }
    }

    /// The recovery screen for `reason`, with the close over it, in place
    /// of the loading view.
    private func showRecovery(_ reason: ExperienceShellRecoveryReason) {
        recoveryReveal?.cancel()
        recoveryReveal = nil
        shell = .recovery
        shellCoveredSurface = true
        needsFreshDrawAfterRecovery = true
        shellDismissalDisplayed = false
        shellDismissedDisplayUptimeNanos = nil
        cancelShellRevealObservation()
        cancelShimmerObservation()
        suspendContentForShell()
        shimmer.stopAnimating()
        loadingView.isHidden = true
        recovery.isRetrying = false
        recovery.apply(reason: reason)
        recovery.isHidden = false
        closeControl.isHidden = false
        container.bringSubviewToFront(recovery)
        container.bringSubviewToFront(closeControl)
    }

    /// Try Again: the loading view comes back at once with the close hidden,
    /// and the delay starts over, as the SDK's experience screens retry;
    /// then the presenter is told.
    private func retry() {
        showLoading()
        onRefresh?()
    }

    /// The first frame is drawn under the loading screen and the files are
    /// in: the loading screen goes, with no fade. The route's own swipe
    /// came back when the files did ([`waitsForFiles`]).
    private func reveal() {
        shell = .none
        content.isUserInteractionEnabled = true
        content.accessibilityElementsHidden = false
        semantics.setActive(true)
        cancelShimmerObservation()
        shimmer.stopAnimating()
        loadingView.isHidden = true
        recovery.isHidden = true
        closeControl.isHidden = true
        if reachable {
            retryPendingDeclarativeFocus()
            payOwed()
        }
        if !deferredPointerExits.isEmpty {
            let exits = deferredPointerExits.keys.sorted().compactMap { deferredPointerExits[$0] }
            deferredPointerExits.removeAll()
            pointers.insert(contentsOf: exits, at: 0)
            loop?.requestFrame()
        }
        if !firstVisibleFrameReported {
            if shellCoveredSurface {
                shellDismissalDisplayed = false
                shellDismissedDisplayUptimeNanos = nil
                observeShellDismissalIfNeeded()
            } else {
                shellDismissalDisplayed = true
            }
        }
        reportFirstVisibleFrameIfReady()
    }

    private var isShimmerDisplayEligible: Bool {
        !reportedShimmerVisible
            && shell == .loading
            && !loadingView.isHidden
            && shimmer.isAnimating
            && !shimmer.isHidden
            && isViewLoaded
            && view.window != nil
    }

    private func observeShimmerDisplayIfNeeded() {
        guard isShimmerDisplayEligible, shimmerDisplayObserver == nil else { return }
        shimmerDisplayObserver = DisplayBoundaryObserver { [weak self] _ in
            guard let self else { return }
            self.shimmerDisplayObserver = nil
            guard self.isShimmerDisplayEligible else { return }
            self.reportedShimmerVisible = true
            self.onLoadingShimmerShown?()
        }
    }

    private func cancelShimmerObservation() {
        shimmerDisplayObserver?.cancel()
        shimmerDisplayObserver = nil
    }

    private func observeShellDismissalIfNeeded() {
        guard !firstVisibleFrameReported,
              shell == .none,
              shellCoveredSurface,
              !shellDismissalDisplayed,
              shellRevealObserver == nil,
              isViewLoaded,
              view.window != nil else {
            return
        }
        shellRevealObserver = DisplayBoundaryObserver { [weak self] displayUptimeNanos in
            guard let self else { return }
            self.shellRevealObserver = nil
            guard !self.firstVisibleFrameReported,
                  self.shell == .none,
                  self.view.window != nil else {
                return
            }
            self.shellDismissalDisplayed = true
            self.shellDismissedDisplayUptimeNanos = displayUptimeNanos
            self.reportFirstVisibleFrameIfReady()
        }
    }

    private func cancelShellRevealObservation() {
        shellRevealObserver?.cancel()
        shellRevealObserver = nil
    }

    #if targetEnvironment(simulator)
    private func observeSimulatorDrawablePresentationIfNeeded() {
        guard !firstVisibleFrameReported,
              !firstDrawablePresented,
              framesDrawn > 0,
              simulatorDrawableObserver == nil,
              isViewLoaded,
              view.window != nil else {
            return
        }
        simulatorDrawableObserver = DisplayBoundaryObserver { [weak self] displayUptimeNanos in
            guard let self else { return }
            self.simulatorDrawableObserver = nil
            guard !self.firstVisibleFrameReported, self.view.window != nil else { return }
            self.firstDrawablePresented = true
            if self.firstDrawablePresentedUptimeNanos == nil {
                self.firstDrawablePresentedUptimeNanos = displayUptimeNanos
            }
            self.reportFirstVisibleFrameIfReady()
        }
    }

    private func cancelSimulatorDrawableObservation() {
        simulatorDrawableObserver?.cancel()
        simulatorDrawableObserver = nil
    }
    #else
    private func markDrawablePresented(uptimeNanos: UInt64) {
        firstDrawablePresented = true
        if firstDrawablePresentedUptimeNanos == nil {
            firstDrawablePresentedUptimeNanos = uptimeNanos
        }
        reportFirstVisibleFrameIfReady()
    }
    #endif

    private func reportFirstVisibleFrameIfReady() {
        guard !firstVisibleFrameReported,
              shell == .none,
              shellDismissalDisplayed,
              framesDrawn > 0,
              firstDrawablePresented else {
            return
        }
        firstVisibleFrameReported = true
        let effectiveUptimeNanos: UInt64?
        switch (firstDrawablePresentedUptimeNanos, shellDismissedDisplayUptimeNanos) {
        case (let presented?, let dismissed?):
            effectiveUptimeNanos = max(presented, dismissed)
        case (let presented?, nil):
            effectiveUptimeNanos = presented
        case (nil, let dismissed?):
            effectiveUptimeNanos = dismissed
        case (nil, nil):
            effectiveUptimeNanos = nil
        }
        onFirstFramePresented?(effectiveUptimeNanos)
    }

    /// Offline only when every failed file failed offline: one that failed
    /// for another reason is not the connection's.
    private static func reason(_ failures: [NuxMachineAssetFailure]) -> ExperienceShellRecoveryReason {
        failures.allSatisfy { $0.reason == .offline } ? .offline : .unavailable
    }

    /// The loading screen's colors from its ground: the system background in
    /// this Screen's own traits, the scheme the presenter forces on it.
    private func applyPalette() {
        let baseGround = shellCanvasColor ?? UIColor.systemBackground
        let ground = baseGround.resolvedColor(with: traitCollection)
        palette = ExperienceShellPalette(backgroundCandidates: [ground])
        recovery.apply(palette)
        closeControl.apply(palette)
        if shell != .none {
            setNeedsStatusBarAppearanceUpdate()
        }
        if shell == .loading {
            shimmer.configure(backgroundColor: baseGround, palette: palette,
                              reduceMotion: UIAccessibility.isReduceMotionEnabled)
            if shimmer.isAnimating, !shimmer.isHidden {
                observeShimmerDisplayIfNeeded()
            } else {
                cancelShimmerObservation()
            }
        }
    }

    override package func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #available(iOS 17.0, *) { return }
        handleEnvironmentTraitChange(from: previousTraitCollection)
    }

    private func handleEnvironmentTraitChange(from previousTraitCollection: UITraitCollection?) {
        let colors = traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection)
        let textSize = traitCollection.preferredContentSizeCategory
            != previousTraitCollection?.preferredContentSizeCategory
        // Bold Text: the text styles' fonts, and so their weights, follow it.
        let boldText = traitCollection.legibilityWeight != previousTraitCollection?.legibilityWeight
        if colors, isViewLoaded { applyPalette() }
        guard colors || textSize || boldText else { return }
        onEnvironmentChange?()
    }

    @objc private func applicationDidEnterBackground(_ notification: Notification) { drawableGate.setBackgrounded(true) }
    @objc private func applicationWillEnterForeground(_ notification: Notification) {
        drawableGate.setBackgrounded(false)
        loop?.requestFrame()
    }
    @objc private func windowDidBecomeHidden(_ notification: Notification) {
        if let window = notification.object as? UIWindow, window === surface.window { drawableGate.invalidate() }
    }
    @objc private func windowDidBecomeVisible(_ notification: Notification) {
        if let window = notification.object as? UIWindow, window === surface.window { loop?.requestFrame() }
    }

    /// The safe area changed with no change of size (the status bar came or
    /// went): the place is read again before the next frame, as a change of
    /// size or rotation reads it through the surface's geometry.
    override package func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        loop?.requestFrame()
    }

    /// Where this Screen is shown, as the session is told it: its surface's
    /// safe-area insets and the size the engine lays it out at. The surface
    /// fills what it is presented in, so its insets are that presentation's:
    /// a cover's the screen's, a sheet's the sheet's own as UIKit gives
    /// them. None until the surface is in a window with a size.
    package var place: NuxMachineScreenPlace? {
        guard let size = measured else { return nil }
        let insets = surface.safeAreaInsets
        return NuxMachineScreenPlace(
            top: Double(insets.top), right: Double(insets.right), bottom: Double(insets.bottom),
            left: Double(insets.left), width: Double(size.pixelWidth) / Double(size.scale),
            height: Double(size.pixelHeight) / Double(size.scale))
    }

    /// What the surface is and what it last drew, read now, for checks.
    package var surfaceFacts: NuxMachineSurfaceFacts {
        let layer = surface.metalLayer
        return NuxMachineSurfaceFacts(
            bounds: surface.bounds.size, place: place, drawableSize: layer.drawableSize,
            contentsScale: layer.contentsScale,
            drawn: drawnAt.map { CGSize(width: Int($0.pixelWidth), height: Int($0.pixelHeight)) })
    }

    /// Whether this Screen's view is in a window, with a size: what the
    /// engine lays it out at.
    fileprivate var hasSize: Bool {
        surface.window != nil && surface.bounds.width > 0 && surface.bounds.height > 0
            && surface.displayScale.isFinite && surface.displayScale > 0
    }

    /// Whether this Screen is in a window of a scene in the foreground,
    /// with a size: whether it is drawn.
    fileprivate var isDrawable: Bool {
        guard hasSize, isSurfacePresentable(requireWindowScene: true) else { return false }
        return !surface.metalLayer.isHidden
    }

    private func isSurfacePresentable(requireWindowScene: Bool) -> Bool {
        guard !drawableGate.isBackgrounded, UIApplication.shared.applicationState != .background,
              let window = surface.window, !window.isHidden, !surface.isHidden, !view.isHidden else { return false }
        if let state = window.windowScene?.activationState {
            return state == .foregroundActive || state == .foregroundInactive
        }
        return !requireWindowScene
    }

    private func canAcquireDrawable(for runtime: NuxieNativeRuntime, expectedSize: Size) -> Bool {
        guard loop?.stopped != true, isSurfacePresentable(requireWindowScene: false),
              measured == expectedSize, sized == expectedSize, sizedRuntime === runtime else { return false }
        let layer = surface.metalLayer
        return !layer.isHidden && layer.device != nil && layer.drawableSize.width > 0 && layer.drawableSize.height > 0
    }

    /// The surface's size in pixels and the scale it is drawn at, while it
    /// has a size ([`hasSize`]). The sizes follow the SDK's Screen: pixels
    /// are the points times the scale, rounded up, and the layout size is
    /// the pixels over the scale.
    private var measured: Size? {
        guard hasSize else { return nil }
        let scale = surface.displayScale
        return Size(pixelWidth: Self.pixels(surface.bounds.width, scale),
                    pixelHeight: Self.pixels(surface.bounds.height, scale), scale: Float(scale))
    }

    /// Whether this Screen needs pre-step player lookup and `applySize` before
    /// the next frame steps (Frame 1, post-resize, or after a held player opens).
    fileprivate var needsSizePreparation: Bool {
        guard let size = measured else { return false }
        return sized != size || sizedRuntime == nil
    }

    /// Whether `runtime` has already been sized to `measured`.
    fileprivate func isSized(for runtime: NuxieNativeRuntime) -> Bool {
        sized != nil && sizedRuntime === runtime
    }

    /// Whether pointer times have not yet been marked real on this Screen's
    /// current runtime.
    fileprivate var needsTrustPointerTimes: Bool {
        guard let runtime = sizedRuntime else { return true }
        return pointerTimesTrustedRuntime !== runtime
    }

    /// Clears cached runtime preparation state so the next display tick
    /// re-queries `edge.drawings(for:)` and re-applies size/pointer-times if
    /// the live player ever changed unexpectedly.
    fileprivate func invalidateRuntimePreparation() {
        sizedRuntime = nil
        pointerTimesTrustedRuntime = nil
    }

    /// Tell `runtime`, this Screen's player, that its pointers' times are
    /// real: every pointer it is stepped with comes from this Screen's
    /// surface, stamped with the gesture's time
    /// ([`NuxMachineSurfaceView`]), so a `scroll` times a drag by them and
    /// not by the step that carries them. The loop asks it before each
    /// frame that carries this Screen's pointers, and the player hears it
    /// once, before its first ([`NuxieNativeRuntime.trustPointerTimes`]).
    /// A presentation whose pointers come from anywhere else is never told,
    /// and its player times a drag by its steps. A refusal is the frame's
    /// fault, `engine.pointer-times`.
    fileprivate func trustPointerTimes(of runtime: NuxieNativeRuntime) async throws {
        if pointerTimesTrustedRuntime === runtime { return }
        do {
            try await runtime.trustPointerTimes()
        } catch {
            throw NuxMachineEdgeFault(code: "engine.pointer-times", detail: "\(error)")
        }
        pointerTimesTrustedRuntime = runtime
    }

    /// Lay the Screen out at its surface's size and size the renderer to
    /// its pixels ([`measured`]), before the step that lays it out: at its
    /// first frame, and again whenever the surface's size changes.
    fileprivate func applySize(_ runtime: NuxieNativeRuntime) async throws {
        guard let initialSize = measured, sized != initialSize || sizedRuntime !== runtime else { return }
        if sized != nil {
            drawableGate.invalidate()
            await inFlightFrames.drain()
        }
        guard let size = measured, sized != size || sizedRuntime !== runtime else { return }
        if !deviceConfigured {
            let device = try await runtime.metalDevice().value
            let layer = surface.metalLayer
            layer.device = device
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = true
            layer.maximumDrawableCount = 3
            layer.allowsNextDrawableTimeout = true
            layer.presentsWithTransaction = false
            deviceConfigured = true
        }
        try await runtime.setLayoutSize(width: Float(size.pixelWidth) / size.scale,
                                        height: Float(size.pixelHeight) / size.scale)
        let outcome = try await runtime.resize(pixelWidth: size.pixelWidth, pixelHeight: size.pixelHeight)
        try Self.requireHealthy(outcome, doing: "resize")
        surface.metalLayer.drawableSize = CGSize(width: Int(size.pixelWidth), height: Int(size.pixelHeight))
        sized = size
        sizedRuntime = runtime
    }

    /// Draw the Screen as the last step left it, and wait for the GPU.
    /// What came of it ([`NuxMachineDrawn`]): placed when it reached the
    /// screen with its fields, again when it needs another frame.
    ///
    /// The Screen is read again with every frame drawn: the frame's step
    /// settled every write the machine made, its settle passes included, so
    /// the snapshot taken with the frame is what the frame shows ([`show`]).
    /// The fields over the islands of every presentation the page draws
    /// (`reads`, bottom first, its rows' after its own), read after the same
    /// step, are placed with the frame, before the snapshot is shown, so the
    /// snapshot and the fields are of one frame.
    ///
    /// While a step plays inside the page (`stepping`), the screen reader is
    /// shown nothing, as a step between two Screens of one page shows it
    /// nothing, and a sheet that rests at its content's height keeps the
    /// height it had. The first frame drawn after the step reads the page
    /// again, with the reader's focus moved to the row now on top, and
    /// measures the content again, forward and back. The fields are placed
    /// from every frame, a step's included.
    /// Whether assistive technology (VoiceOver, Switch Control, AssistiveTouch)
    /// is currently running.
    private var isAssistiveTechnologyActive: Bool {
        isAssistiveTechnologyRunning()
    }

    /// Whether this Screen is presented in a sheet or embedded inline inside a
    /// host container whose ancestor pan recognizer (`UISheetPresentationController`,
    /// `UIScrollView`, `UIPageViewController`, or custom draggable container)
    /// consults `NuxMachineSurfaceView.gestureRecognizerShouldBegin` and needs
    /// live `surface.scrollRegions`.
    private var needsAncestorScrollRegions: Bool {
        if presented.presentation == .sheet {
            return true
        }
        var ignoredPop: UIGestureRecognizer?
        var ignoredContentPop: UIGestureRecognizer?
        var overflowIgnored: [UIGestureRecognizer]?
        var ancestorVC: UIViewController? = self
        while let current = ancestorVC {
            if let segment = current as? NuxMachineSegmentController {
                if segment.isSheet {
                    return true
                }
                if let pop = segment.interactivePopGestureRecognizer {
                    if ignoredPop == nil {
                        ignoredPop = pop
                    } else {
                        overflowIgnored = (overflowIgnored ?? []) + [pop]
                    }
                }
                if #available(iOS 26.0, *),
                   let contentPop = segment.interactiveContentPopGestureRecognizer {
                    if ignoredContentPop == nil {
                        ignoredContentPop = contentPop
                    } else {
                        overflowIgnored = (overflowIgnored ?? []) + [contentPop]
                    }
                }
            }
            if current.presentingViewController != nil {
                if current.presentationController is UISheetPresentationController {
                    return true
                }
                switch current.modalPresentationStyle {
                case .pageSheet, .formSheet:
                    return true
                default:
                    break
                }
            }
            ancestorVC = current.parent
        }
        var ancestorView = surface.superview
        while let view = ancestorView {
            if let recognizers = view.gestureRecognizers,
               recognizers.contains(where: { recognizer in
                   recognizer.isEnabled
                       && recognizer is UIPanGestureRecognizer
                       && !(recognizer is UIScreenEdgePanGestureRecognizer)
                       && recognizer !== ignoredPop
                       && recognizer !== ignoredContentPop
                       && !(overflowIgnored?.contains(where: { $0 === recognizer }) ?? false)
               }) {
                return true
            }
            ancestorView = view.superview
        }
        return false
    }

    /// Whether full accessibility elements and island node associations should
    /// be published to UIKit.
    private func wantsAccessibilityTree(hasIslands: Bool) -> Bool {
        isAssistiveTechnologyActive || accessibilityClientActive || hasIslands
    }

    /// Semantic capture mode for `draw(...)`:
    /// - `.none` during transitions (`stepping`) or on idle non-sheet covers
    ///   without islands or assistive technology;
    /// - `.scrollRegionsOnly` on sheets or ancestor-pan containers when
    ///   assistive tech and islands are absent (skips per-node FFI marshaling,
    ///   string copies, and `NuxieNativeSemanticTree` construction);
    /// - `.full` when assistive tech, an external accessibility client, or
    ///   native islands need node-level semantics.
    private func semanticsCaptureMode(
        hasIslands: Bool,
        stepping: Bool
    ) -> NuxieNativeSemanticsCaptureMode {
        guard !stepping else { return .none }
        if wantsAccessibilityTree(hasIslands: hasIslands) {
            return .full
        }
        if needsAncestorScrollRegions {
            return .scrollRegionsOnly
        }
        return .none
    }

    /// Whether `draw(...)` should capture semantic data on this frame (either
    /// the full accessibility tree or lightweight scroll regions).
    ///
    /// Skips per-frame semantic FFI copies when no assistive technology or
    /// accessibility client is observing, no native islands require node-to-control
    /// association, and no enclosing sheet or ancestor pan gesture needs scroll regions.
    package func shouldCaptureSemantics(hasIslands: Bool) -> Bool {
        semanticsCaptureMode(hasIslands: hasIslands, stepping: false) != .none
    }

    /// Runs `applySize` + `draw` directly on `runtime` for unit tests verifying
    /// semantic gating without compiling a `.pr` plan.
    package func applySizeAndDrawForTesting(
        _ runtime: NuxieNativeRuntime,
        islands reads: [NuxMachineIslandRead] = [],
        drawnFields drawnReads: [NuxMachineDrawnFieldRead] = [],
        stepping: Bool = false
    ) async throws -> Bool {
        try await applySize(runtime)
        let drawn = try await draw(
            runtime,
            islands: reads,
            drawnFields: drawnReads,
            covered: [],
            stepping: stepping
        )
        return drawn == .placed
    }

    /// Waits for any in-flight on-demand semantic capture triggered by a live
    /// accessibility transition or query, for deterministic unit tests.
    package func waitForOnDemandSemanticsForTesting() async {
        await onDemandSemanticsTask?.value
    }

    @objc private func accessibilityStatusChanged(_ notification: Notification) {
        if isAssistiveTechnologyActive {
            captureSemanticsOnDemand(preferSynchronous: false)
        } else {
            accessibilityClientActive = false
            if !wantsAccessibilityTree(hasIslands: !lastIslandBoxes.isEmpty) {
                retirePublishedAccessibilityTree(clearLatest: !needsAncestorScrollRegions)
            }
        }
    }

    private func handleAccessibilityClientRequest() {
        guard shell == .none, !isServingAccessibilityQuery else { return }
        isServingAccessibilityQuery = true
        defer { isServingAccessibilityQuery = false }
        let alreadyActive = accessibilityClientActive
        accessibilityClientActive = true
        if !hasPopulatedAccessibilityElements || !alreadyActive {
            captureSemanticsOnDemand(preferSynchronous: true)
        }
    }

    /// Clears published UIKit accessibility elements and drops pending
    /// screen-reader actions/scroll requests so the display loop rests cleanly
    /// whenever semantic element publication is withdrawn.
    ///
    /// Pass `suppressSubviews: true` during transitions (`stepping`) so UIKit
    /// sets `content.accessibilityElements = []` unconditionally rather than
    /// falling back to default subview traversal over mounted native controls.
    private func retirePublishedAccessibilityTree(clearLatest: Bool, suppressSubviews: Bool = false) {
        dropScreenReaderRequests()
        if hasPopulatedAccessibilityElements || suppressSubviews {
            hasPopulatedAccessibilityElements = false
            semantics.clear()
        }
        if clearLatest {
            latest = nil
        }
    }

    private func captureSemanticsOnDemand(
        preferSynchronous: Bool,
        allowRefreshWhenPopulated: Bool = false
    ) {
        guard shell == .none,
              framesDrawn > 0,
              !steppingInPage,
              (allowRefreshWhenPopulated || !hasPopulatedAccessibilityElements),
              let runtime = currentRuntime else {
            return
        }
        if !allowRefreshWhenPopulated, let capture = latest {
            semantics.setActive(true)
            show(capture, markDrawnFrame: false)
            return
        }
        // Check for a pending async capture BEFORE attempting a synchronous
        // read so repeated accessibility queries after a timeout never stack
        // redundant 50 ms main-thread waits or queue duplicate captures.
        guard onDemandSemanticsTask == nil else { return }
        let islandBoxes = lastIslandBoxes
        var pendingSyncCapture: Task<NuxieNativeSemanticCapture, Error>?
        if preferSynchronous {
            switch runtime.captureSemanticsSyncOrAsync(islands: islandBoxes) {
            case .immediate(let capture):
                semantics.setActive(true)
                show(capture, markDrawnFrame: false)
                return
            case .pending(let pending):
                // Reuse the exact single in-flight capture rather than
                // submitting a second semantic traversal on the executor.
                pendingSyncCapture = pending
            case nil:
                return
            }
        }
        let token = UUID()
        onDemandSemanticsToken = token
        let reusedCapture = pendingSyncCapture
        onDemandSemanticsTask = Task { @MainActor [weak self] in
            defer {
                if self?.onDemandSemanticsToken == token {
                    self?.onDemandSemanticsTask = nil
                    self?.onDemandSemanticsToken = nil
                }
            }
            guard let self else { return }
            let capture: NuxieNativeSemanticCapture?
            if let reusedCapture {
                capture = try? await reusedCapture.value
            } else {
                capture = try? await runtime.captureSemantics(islands: islandBoxes)
            }
            guard let capture else {
                self.loop?.requestFrame()
                return
            }
            guard !Task.isCancelled,
                  self.currentRuntime === runtime,
                  !self.steppingInPage,
                  (allowRefreshWhenPopulated || !self.hasPopulatedAccessibilityElements),
                  self.wantsAccessibilityTree(hasIslands: !self.lastIslandBoxes.isEmpty)
            else {
                return
            }
            self.semantics.setActive(true)
            self.show(capture, markDrawnFrame: false)
        }
    }

    private nonisolated static func acquireDrawableAndRender(
        runtime: NuxieNativeRuntime, layerBox: UncheckedMetalLayerBox, queue: DispatchQueue,
        gate: DrawableAcquisitionGate, generation: UInt64, scale: Float, clearColor: UInt32,
        semanticsMode: NuxieNativeSemanticsCaptureMode, islands: [NuxieNativeSceneObject],
        inFlightGate: NuxMachineInFlightFrameGate, firstFrameCompletion: NuxMachineFrameCompletion?,
        testHook: (@Sendable (@Sendable () -> NuxieNativeDrawable?) -> NuxieNativeDrawable?)?,
        onFirstPresented: (@Sendable (UInt64) -> Void)?
    ) async throws -> NuxieNativeRenderedFrame? {
        let acquired: NuxieNativeDrawable? = await withCheckedContinuation { continuation in
            queue.async {
                guard gate.isAllowed(generation: generation) else { return continuation.resume(returning: nil) }
                let acquireRaw: @Sendable () -> NuxieNativeDrawable? = {
                    guard let raw = layerBox.layer.nextDrawable(), gate.isAllowed(generation: generation) else { return nil }
                    #if !targetEnvironment(simulator)
                    if let onFirstPresented {
                        raw.addPresentedHandler { presented in
                            if presented.presentedTime.isFinite, presented.presentedTime > 0 {
                                onFirstPresented(UInt64((presented.presentedTime * 1_000_000_000.0).rounded()))
                            }
                        }
                    }
                    #else
                    _ = onFirstPresented
                    #endif
                    return NuxieNativeDrawable(raw)
                }
                let candidate: NuxieNativeDrawable? = if let testHook { testHook(acquireRaw) } else { acquireRaw() }
                continuation.resume(returning: gate.isAllowed(generation: generation) ? candidate : nil)
            }
        }
        guard let drawable = acquired, gate.isAllowed(generation: generation) else {
            inFlightGate.release(); return nil
        }
        let frame = try await runtime.renderFrame(
            layoutScaleFactor: scale, drawable: .available(drawable), clearColor: clearColor,
            semanticsMode: semanticsMode, islands: islands,
            completion: { inFlightGate.release(); firstFrameCompletion?.fire() }
        )
        if let firstFrameCompletion { await firstFrameCompletion.wait() }
        return frame
    }

    fileprivate func draw(_ runtime: NuxieNativeRuntime, islands reads: [NuxMachineIslandRead],
                          drawnFields drawnReads: [NuxMachineDrawnFieldRead] = [],
                          completedTextEdits: [NuxieNativeSceneObject: Int] = [:],
                          covered: Set<NuxMachineShown>, stepping: Bool) async throws -> NuxMachineDrawn {
        currentRuntime = runtime
        guard let size = sized else { return .unsized }
        guard canAcquireDrawable(for: runtime, expectedSize: size),
              drawableGate.currentGenerationIfAllowed() != nil else { return .again }
        await inFlightFrames.acquire()
        guard canAcquireDrawable(for: runtime, expectedSize: size),
              let generation = drawableGate.currentGenerationIfAllowed() else {
            inFlightFrames.release()
            return .again
        }
        let islandBoxes = reads.isEmpty && drawnReads.isEmpty
            ? [] : (reads.map(\.island.box) + drawnReads.map(\.field.box))
        lastIslandBoxes = islandBoxes
        let hasIslands = !islandBoxes.isEmpty
        let semanticsMode = semanticsCaptureMode(hasIslands: hasIslands, stepping: stepping)
        let firstFrameCompletion = (framesDrawn == 0 || needsFreshDrawAfterRecovery)
            ? NuxMachineFrameCompletion() : nil
        var onFirstPresented: (@Sendable (UInt64) -> Void)?
        #if !targetEnvironment(simulator)
        if !firstVisibleFrameReported {
            onFirstPresented = { [weak self] nanos in
                Task { @MainActor in if let self { self.markDrawablePresented(uptimeNanos: nanos) } }
            }
        }
        #endif
        guard let frame = try await Self.acquireDrawableAndRender(
            runtime: runtime, layerBox: UncheckedMetalLayerBox(layer: surface.metalLayer),
            queue: drawableQueue, gate: drawableGate, generation: generation,
            scale: size.scale, clearColor: canvas, semanticsMode: semanticsMode,
            islands: semanticsMode == .full ? islandBoxes : [], inFlightGate: inFlightFrames,
            firstFrameCompletion: firstFrameCompletion, testHook: acquireDrawableForTesting,
            onFirstPresented: onFirstPresented
        ) else { return .again }
        try Self.requireHealthy(frame.outcome, doing: "render")
        guard frame.outcome.disposition == .presented else { return .again }
        framesDrawn += 1
        needsFreshDrawAfterRecovery = false
        lastDrawCapturedSemantics = frame.semantics != nil || frame.scrollRegions != nil
        lastDrawCapturedFullSemanticsForTesting = frame.semantics != nil
        lastDrawSemanticsStaleForTesting = frame.semanticsStale
        #if targetEnvironment(simulator)
        observeSimulatorDrawablePresentationIfNeeded()
        #endif
        let needsIslandTransaction = !completedTextEdits.isEmpty
            || !reads.isEmpty
            || !drawnReads.isEmpty
            || !fields.isEmpty
            || !drawnFields.isEmpty
            || !platformControls.isEmpty
            || !islandFrames.isEmpty
            || owed != nil
            || !riseInputs.boxes.isEmpty
        if needsIslandTransaction {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            completePendingTextEdits(completedTextEdits)
            placeIslands(reads, drawnFields: drawnReads, covered: covered)
            CATransaction.commit()
        }
        drawnAt = size
        if shell != .none, assets == .ready { reveal() }
        if framesDrawn == 1 {
            let callback = onFirstFrameDrawn
            onFirstFrameDrawn = nil
            callback?()
        }
        reportFirstVisibleFrameIfReady()
        updateAccessibility()
        if stepping {
            consecutiveStaleSemanticsFrames = 0
            if !steppingInPage {
                steppingInPage = true
                retirePublishedAccessibilityTree(clearLatest: true, suppressSubviews: true)
            }
            return .placed
        }
        if steppingInPage {
            steppingInPage = false
            semantics.setActive(true)
            semantics.requestFocusOnNextPresentation()
        }
        if let capture = frame.semantics {
            consecutiveStaleSemanticsFrames = 0
            onDemandSemanticsTask?.cancel()
            onDemandSemanticsTask = nil
            onDemandSemanticsToken = nil
            if shell == .none && wantsAccessibilityTree(hasIslands: hasIslands) {
                show(capture, markDrawnFrame: true)
            } else {
                retirePublishedAccessibilityTree(clearLatest: false, suppressSubviews: shell != .none)
                latest = capture
                surface.scrollRegions = capture.scrollRegions
            }
        } else if let scrollRegions = frame.scrollRegions {
            consecutiveStaleSemanticsFrames = 0
            surface.scrollRegions = scrollRegions
            if shell == .none && wantsAccessibilityTree(hasIslands: hasIslands) {
                // An accessibility client or assistive tech became active while
                // this scroll-regions-only draw was in flight. Preserve any
                // elements already published on demand and refresh to the newly
                // presented frame's full semantic tree.
                onDemandSemanticsTask?.cancel()
                onDemandSemanticsTask = nil
                onDemandSemanticsToken = nil
                captureSemanticsOnDemand(preferSynchronous: false, allowRefreshWhenPopulated: true)
            } else {
                retirePublishedAccessibilityTree(clearLatest: true, suppressSubviews: shell != .none)
            }
        } else if frame.semanticsStale {
            // Post-present semantic capture observed a transient render-revision
            // skew (HandleMismatch). Preserve existing accessibility/scroll state
            // and request a bounded follow-up frame so semantics refresh cleanly.
            if consecutiveStaleSemanticsFrames < Self.maxConsecutiveStaleSemanticsRefreshes {
                consecutiveStaleSemanticsFrames += 1
                loop?.requestFrame()
            }
        } else if semanticsMode == .none {
            consecutiveStaleSemanticsFrames = 0
            if shell == .none && wantsAccessibilityTree(hasIslands: hasIslands) {
                // An accessibility client or assistive tech became active while
                // this draw was in flight. Preserve any elements already
                // published on demand (and any queued taps/scrolls) and refresh
                // in place to the newly presented frame's semantic tree.
                onDemandSemanticsTask?.cancel()
                onDemandSemanticsTask = nil
                onDemandSemanticsToken = nil
                captureSemanticsOnDemand(preferSynchronous: false, allowRefreshWhenPopulated: true)
            } else {
                retirePublishedAccessibilityTree(clearLatest: true)
                if needsAncestorScrollRegions && surface.scrollRegions == nil {
                    loop?.requestFrame()
                }
            }
        }
        // A sheet that rests at its content's height reads it from the
        // page on top.
        if let segment = navigationController as? NuxMachineSegmentController, segment.fitsContent,
           segment.topViewController === self {
            segment.measured(contentHeight: try? await runtime.contentHeight())
        }
        return .placed
    }

    /// Show `capture`, the semantic snapshot of a frame this Screen drew,
    /// as its surface's accessibility elements, in the order it is read:
    /// each line as static text, each button as a button named by the words
    /// beneath it, each where the frame drew it. An element the frame no
    /// longer has goes; one it still has is the same element, read anew.
    /// When elements appear, go or move, the reader is told the layout
    /// changed.
    ///
    /// Each island's field stands for the node its box owns in the capture
    /// ([`NuxieNativeSemanticCapture.islandNodes`]), in that node's place:
    /// it is named by the node's label, and the reader's focus and scroll
    /// gestures on it reach this Screen as they do from the node's element
    /// ([`NuxMachineIslandField.read(as:focused:scroll:)`]).
    package func show(_ capture: NuxieNativeSemanticCapture) {
        show(capture, markDrawnFrame: true)
    }

    private func show(_ capture: NuxieNativeSemanticCapture, markDrawnFrame: Bool) {
        latest = capture
        hasPopulatedAccessibilityElements = true
        if markDrawnFrame {
            shownSinceFrame = true
        }
        semantics.setActive(true)
        // A sheet's swipe asks the surface about the scroll regions of the
        // frame on screen ([`NuxMachineSheetPan`]).
        surface.scrollRegions = capture.scrollRegions
        let focused: ExperienceSemanticAccessibilityElement.Focused = { [weak self] nodeID, gained in
            self?.focused(nodeID, gained)
        }
        let scroll: ExperienceSemanticAccessibilityElement.Scroll = { [weak self] nodeID, direction in
            self?.scroll(from: nodeID, direction) ?? false
        }
        var controls: [UInt32: UIView] = [:]
        for (box, field) in fields {
            guard let node = capture.islandNodes[box] else {
                field.read(as: nil, focused: nil, scroll: nil)
                continue
            }
            controls[node] = field
            field.read(as: capture.tree.nodes.first(where: { $0.id == node }), focused: focused, scroll: scroll)
        }
        for (box, drawn) in drawnFields {
            guard let node = capture.islandNodes[box] else {
                drawn.read(as: nil, focused: nil, scroll: nil)
                continue
            }
            controls[node] = drawn
            drawn.read(as: capture.tree.nodes.first(where: { $0.id == node }), focused: focused, scroll: scroll)
        }
        for (box, control) in platformControls {
            guard let node = capture.islandNodes[box] else {
                control.read(as: nil, focused: nil, scroll: nil)
                continue
            }
            controls[node] = control
            control.read(as: capture.tree.nodes.first(where: { $0.id == node }), focused: focused, scroll: scroll)
        }
        semantics.update(capture: capture, nativeControls: controls, project: { [surface] node in
            Self.projection(for: node, on: surface.bounds)
        }, submit: { [weak self] captureID, nodeID, action in
            self?.activate(nodeID, in: captureID, action) ?? false
        }, focused: focused, scroll: scroll)
    }

    /// How a machine Screen whose surface has `bounds` shows `node`, or none
    /// for a node no element stands for: one with no role UIKit reads, or
    /// one drawn nowhere on the surface and under no `scroll`. A node on the
    /// surface stands where it is drawn on it. One a `scroll` has moved off
    /// the surface keeps its own box, off the surface, as a scroll view's
    /// subview out of view does, so the reader can reach it and bring it
    /// into view ([`focused`]).
    ///
    /// A button or a link takes a tap when its node offers one. The engine
    /// offers none for a disabled button or one a `scroll` clips wholly
    /// away; a button inside a `scroll` that is not disabled still takes an
    /// activation, which waits for it to be brought into view
    /// ([`activate`]). A radio is a button, selected while its check state
    /// is checked; one not checked, or mixed, is not selected.
    package static func projection(
        for node: NuxieNativeSemanticNode,
        on bounds: CGRect
    ) -> ExperienceSemanticAccessibilityContainer.Projection? {
        guard var traits = ExperienceSemanticAccessibilityContainer.traits(for: node) else { return nil }
        // The artboard is laid out at the surface's size with its origin
        // at zero: a point on it is the same point on the surface.
        var frame = node.bounds.intersection(bounds)
        if frame.isNull || frame.isInfinite || frame.isEmpty {
            guard node.scrollRegion != nil, !node.bounds.isNull, !node.bounds.isInfinite,
                  node.bounds.width.isFinite, node.bounds.height.isFinite else { return nil }
            frame = node.bounds
        }
        if node.role == NuxieNativeSemanticRole.radioButton.rawValue,
           node.stateFlags & checkState == NuxieNativeSemanticNode.checked {
            traits.insert(.selected)
        }
        let presses = traits.contains(.button) || traits.contains(.link)
        let tap: UInt32 = 1 << NuxieNativeSemanticAction.tap.rawValue
        let revealable = node.scrollRegion != nil && node.stateFlags & NuxieNativeSemanticNode.disabled == 0
        return .init(frame: frame, traits: traits, value: node.value.isEmpty ? nil : node.value,
                     actions: presses ? (revealable ? tap : node.actions & tap) : 0)
    }

    /// The engine's check state: two bits of a node's state, unchecked,
    /// checked (`NuxieNativeSemanticNode.checked`) or mixed
    /// (`NuxieNativeSemanticNode.mixed`).
    private static let checkState = NuxieNativeSemanticNode.checked | NuxieNativeSemanticNode.mixed

    /// Activating an element is the node's own semantic tap, never a touch
    /// at a point: the tap waits for the next frame, which queues it on the
    /// player before it steps ([`NuxMachineEdge.frame`]), so the listener
    /// that hears a press hears it once, for this node, whatever is drawn at
    /// its place. An element whose node offers no tap never gets here (it
    /// refuses), nor does an activation of a snapshot already replaced, nor
    /// one while this Screen is out of reach or its loop has stopped. A
    /// snapshot takes one tap ([`semanticTap`]).
    ///
    /// The engine takes no tap on a node a `scroll` clips wholly away. So a
    /// tap on a node that is being brought into view, or that does not
    /// show and offers no tap, waits behind its reveal, and goes in the
    /// first frame at rest after, if the node then offers one
    /// ([`NuxMachineScreenReaderScrolling`]). Focus normally brought it
    /// into view before the person taps, as it does in a scroll view.
    private func activate(_ nodeID: UInt32, in captureID: UUID, _ action: NuxieNativeSemanticAction) -> Bool {
        guard reachable, action == .tap, let loop, !loop.stopped, let capture = latest, capture.id == captureID,
              let node = capture.tree.nodes.first(where: { $0.id == nodeID }) else { return false }
        let tap: UInt32 = 1 << NuxieNativeSemanticAction.tap.rawValue
        // The newest activation wins: a held tap replaces a tap not yet
        // sent, and a tap pressed at once replaces a held one.
        if scrolling.revealPending(for: nodeID)
            || (node.actions & tap == 0 && node.scrollRegion != nil
                && !NuxMachineScreenReaderScroll.isShown(node, in: capture.scrollRegions)) {
            guard scrolling.hold(tap: nodeID) else { return false }
            semanticTap = nil
            loop.requestFrame()
            return true
        }
        guard node.actions & tap != 0, semanticTap?.captureID != captureID else { return false }
        semanticTap = NuxMachineSemanticTap(captureID: captureID, nodeID: nodeID)
        scrolling.dropHeldTap()
        loop.requestFrame()
        return true
    }

    /// The screen reader's focus reached (`gained`) or left the element of
    /// `nodeID`. A node inside a `scroll` is brought into view once the
    /// Screen is at rest; focus on a node under none, or leaving the node,
    /// lets a reveal still waiting for it go
    /// ([`NuxMachineScreenReaderScrolling`]).
    private func focused(_ nodeID: UInt32, _ gained: Bool) {
        guard reachable, let loop, !loop.stopped else { return }
        guard gained else {
            scrolling.focusLeft(nodeID)
            return
        }
        if latest?.tree.nodes.first(where: { $0.id == nodeID })?.scrollRegion != nil {
            scrolling.focus(nodeID)
            loop.requestFrame()
        } else {
            scrolling.focusOutside()
        }
    }

    /// A scroll gesture with the reader on the element of `nodeID`: the
    /// first `scroll` around the node that can move that way moves one page
    /// in the next frame, and once it moved the reader is told which page
    /// shows ([`frameEnded`]). False when none can, so the reader sounds the
    /// end.
    private func scroll(from nodeID: UInt32, _ direction: UIAccessibilityScrollDirection) -> Bool {
        guard reachable, let loop, !loop.stopped, let capture = latest,
              let node = capture.tree.nodes.first(where: { $0.id == nodeID }),
              let wanted = Self.direction(direction, from: node, in: capture.scrollRegions),
              NuxMachineScreenReaderScroll.page(wanted, from: node, in: capture.scrollRegions) != nil
        else { return false }
        scrolling.page(wanted, from: nodeID)
        loop.requestFrame()
        return true
    }

    /// What a scroll gesture asks to show, from `node`, by UIKit's
    /// documented meaning of each direction. Up and down name the way the
    /// view moves through its content, as its scroll indicator does: down
    /// shows what is below, up what is above (a three-finger swipe up
    /// arrives as down). Left and right name the way the fingers move: left
    /// shows what is to the right, further on, and right what is before.
    /// Next and previous go down and up the page, or, in a `scroll` that
    /// moves only sideways, further on and back
    /// ([`NuxMachineScreenReaderScroll.onward`]).
    package static func direction(_ direction: UIAccessibilityScrollDirection, from node: NuxieNativeSemanticNode,
                                  in regions: [NuxieNativeScrollRegion]) -> NuxMachineScrollDirection? {
        switch direction {
        case .down: return .showBelow
        case .up: return .showAbove
        case .left: return .showRight
        case .right: return .showLeft
        case .next: return NuxMachineScreenReaderScroll.onward(true, from: node, in: regions)
        case .previous: return NuxMachineScreenReaderScroll.onward(false, from: node, in: regions)
        @unknown default: return nil
        }
    }

    /// The screen reader's moves of a `scroll` and a tap that waited behind
    /// one, for the next frame, asked of the snapshot shown now. The tap
    /// goes beside any other the frame carries.
    package func takeScrolls() -> [NuxMachineScrollRequest] {
        let taken = scrolling.take(latest)
        if let tap = taken.tap, semanticTap == nil { semanticTap = tap }
        return taken.scrolls
    }

    /// A frame that stepped this Screen ended: `scrolled` is what came of
    /// the moves it carried for it, and `settled` whether its step reported
    /// itself settled. It drew the snapshot shown since the last frame
    /// ended, if one was: a frame not drawn leaves the snapshot from before
    /// its step on screen, so it is not at rest, and a page that moved is
    /// told only after a drawn frame, with the line read from that frame's
    /// snapshot, which reads where the region is going, or with nothing to
    /// say when the pages cannot be counted. Asks for another frame while
    /// anything waits.
    package func frameEnded(_ scrolled: [NuxMachineScrolled], settled: Bool) {
        let drawn = shownSinceFrame ? latest : nil
        shownSinceFrame = false
        if let told = scrolling.ended(scrolled, settled: settled, drawn: drawn) {
            semantics.announcePageScrolled(told.line)
        }
        if hasSize, scrolling.wantsFrames { loop?.requestFrame() }
    }

    /// The Screen left its window, was covered or left the loop: the tap it
    /// queued and everything it asked of its `scroll`s go, so nothing of the
    /// screen reader's keeps a frame coming. Answers to requests already in
    /// a frame still arrive and change nothing.
    fileprivate func dropScreenReaderRequests() {
        onDemandSemanticsTask?.cancel()
        onDemandSemanticsTask = nil
        onDemandSemanticsToken = nil
        semanticTap = nil
        scrolling.detach()
    }

    /// The pointers that arrived for this Screen since the last frame took
    /// them, oldest first; the next frame carries them.
    package func takePointers() -> [NuxieNativePointerEvent] {
        defer { pointers = [] }
        return pointers
    }

    /// The screen reader's tap waiting for this Screen, if any, as the list
    /// the edge takes; the next frame carries it beside the pointers
    /// ([`takePointers`]).
    package func takeSemanticTaps() -> [NuxMachineSemanticTap] {
        defer { semanticTap = nil }
        return semanticTap.map { [$0] } ?? []
    }

    /// The targeted UTF-16 text edits queued by custom drawn fields since the
    /// last frame, along with per-box edit counts for echo-suppression settlement.
    package func takeTextEdits() -> (edits: [NuxieNativeTextEdit], counts: [NuxieNativeSceneObject: Int]) {
        defer {
            textEdits = []
            pendingTextEditCounts = [:]
        }
        return (textEdits, pendingTextEditCounts)
    }

    /// The focus/key inputs queued by custom drawn fields (such as Return).
    package func takeFocusInputs() -> [NuxieNativeFocusInput] {
        defer { focusInputs = [] }
        return focusInputs
    }

    /// Settle pending edit counts on drawn fields after a frame carrying them finishes.
    package func completePendingTextEdits(_ counts: [NuxieNativeSceneObject: Int]) {
        for (box, count) in counts {
            drawnFields[box]?.completePendingEdits(count)
        }
    }

    /// Retains pending text-edit counts deferred while recovery paused stepping
    /// so reconciliation does not overwrite the user's edits before the engine
    /// consumes them after recovery.
    package func retainDeferredTextEdits(_ counts: [NuxieNativeSceneObject: Int]) {
        for (box, count) in counts where count > 0 {
            deferredTextEditCounts[box, default: 0] += count
        }
    }

    package func takeDeferredTextEditCounts() -> [NuxieNativeSceneObject: Int] {
        defer { deferredTextEditCounts = [:] }
        return deferredTextEditCounts
    }

    /// What the screen reader has asked of this Screen's `scroll`s and has
    /// not been sent, for checks.
    package var screenReaderScrolling: NuxMachineScreenReaderScrolling { scrolling }

    /// The screen reader's tap queued for the next frame, for checks.
    package var queuedTap: NuxMachineSemanticTap? { semanticTap }

    /// Whether input waits for the next frame: pointers, a tap, drawn-field
    /// text edits/keys, or, while the Screen can be stepped, a move of a
    /// `scroll` the screen reader asked for.
    package var hasInput: Bool {
        !pointers.isEmpty || semanticTap != nil || !textEdits.isEmpty || !focusInputs.isEmpty
            || (hasSize && scrolling.wantsFrames)
    }

    // MARK: The islands

    /// Convenience entry point for placing platform islands alone.
    package func placeFields(_ reads: [NuxMachineIslandRead], covered: Set<NuxMachineShown>) {
        placeIslands(reads, drawnFields: [], covered: covered)
    }

    /// Mount, update, and remove all platform islands (`input`, `button`,
    /// `toggle`, `slider`, `select`) and custom engine-drawn inputs
    /// (`appearance="custom"`), feeding changed platform control intrinsic
    /// sizes back to the engine and preserving keyboard rise, sheet detents,
    /// and owed-focus recovery across covers and rows.
    package func placeIslands(
        _ reads: [NuxMachineIslandRead],
        drawnFields drawnReads: [NuxMachineDrawnFieldRead] = [],
        covered: Set<NuxMachineShown>
    ) {
        let inputBoxes = Set(reads.filter { $0.island.controlKind == .input }.map(\.island.box))
        let controlBoxes = Set(reads.filter { $0.island.controlKind != .input }.map(\.island.box))
        let drawnBoxes = Set(drawnReads.map(\.field.box))
        let editableBoxes = inputBoxes.union(drawnBoxes)

        if let focused = focusedField, focused.isFirstResponder, !editableBoxes.contains(focused.box),
           let owner = fieldOwners[focused.box], covered.contains(owner) {
            let hadEngineFocus = (focused as? NuxMachineDrawnField)?.hadEngineFocus ?? false
            owed = (box: focused.box, shown: owner, hadEngineFocus: hadEngineFocus)
        }
        if let claim = owed, !editableBoxes.contains(claim.box), !covered.contains(claim.shown) {
            owed = nil
        }

        for box in Array(fields.keys) where !inputBoxes.contains(box) {
            fields[box] = nil
            if !editableBoxes.contains(box) { fieldOwners[box] = nil }
        }
        for box in Array(drawnFields.keys) where !drawnBoxes.contains(box) {
            drawnFields[box] = nil
            if !editableBoxes.contains(box) { fieldOwners[box] = nil }
        }
        for box in Array(platformControls.keys) where !controlBoxes.contains(box) {
            platformControls[box] = nil
            reportedNaturalSizes[box] = nil
        }

        islandFrames = [:]
        var placed: [(box: NuxieNativeSceneObject, field: UIView, frame: NuxieNativeIslandFrame,
                      shown: NuxMachineShown)] = []

        for read in reads {
            let box = read.island.box
            switch read.island.controlKind {
            case .input:
                let field = fields[box] ?? makeField(for: read.island, of: read.shown)
                fields[box] = field
                fieldOwners[box] = read.shown
                field.follow(read.island)
                field.apply(look: read.look, placeholder: read.placeholder, kind: read.island.kind,
                            face: faces[read.look.fontAsset]?.font)
                field.takeFocusPolicy(read.focus)
                field.write(read.text)
                islandFrames[box] = read.frame
                placed.append((box: box, field: field as UIView, frame: read.frame, shown: read.shown))
            case .button, .toggle, .slider, .select:
                let existing = platformControls[box]
                let control: any NuxMachinePlatformControlView
                if let existing, existing.controlKind == read.island.controlKind {
                    control = existing
                } else {
                    control = makePlatformControl(for: read.island, of: read.shown)
                    reportedNaturalSizes[box] = nil
                }
                platformControls[box] = control
                control.follow(read.island)
                control.takeFocusPolicy(read.focus)
                if let state = read.state {
                    control.apply(state: state)
                }
                let measured = control.measureIntrinsicSize()
                if (measured.width > 0 || measured.height > 0), reportedNaturalSizes[box] != measured {
                    reportedNaturalSizes[box] = measured
                    reportNaturalSize(measured, for: box)
                }
                islandFrames[box] = read.frame
                placed.append((box: box, field: control as UIView, frame: read.frame, shown: read.shown))
            }
        }

        for read in drawnReads {
            let box = read.field.box
            let drawn = drawnFields[box] ?? makeDrawnField(for: read.field)
            drawnFields[box] = drawn
            fieldOwners[box] = read.shown
            drawn.follow(read.field)
            drawn.apply(look: read.look, placeholder: read.placeholder, kind: read.field.kind, frame: read.frame)
            drawn.takeFocusPolicy(read.focus)
            drawn.reconcile(text: read.text, state: read.state)
            islandFrames[box] = read.frame
            placed.append((box: box, field: drawn as UIView, frame: read.frame, shown: read.shown))
        }

        islands.place(placed)
        // Phase 1: process outgoing declarative blurs first (suppressing user `.blur`
        // and canceling any owed keyboard restoration on covered screens, including
        // remounted replacement fields whose binding turned `false` while covered).
        for read in reads where read.island.controlKind == .input {
            if let field = fields[read.island.box] {
                let blurred = field.applyDeclarativeBlur(read.state?.focusDesired)
                if (blurred || read.state?.focusDesired == false), owed?.box == read.island.box {
                    owed = nil
                }
            }
        }
        for read in drawnReads {
            if let drawn = drawnFields[read.field.box] {
                let blurred = drawn.applyEngineBlur(focused: read.state.focused)
                if (blurred || (!read.state.focused && owed?.hadEngineFocus == true)),
                   owed?.box == read.field.box {
                    owed = nil
                }
            }
        }
        // Phase 2: acquire rising declarative focus only when the screen is
        // reachable, uncovered by loading/recovery shells, and the island is
        // visible and placeable; suppress blur on any outgoing responder.
        let screenInteractive = reachable && shell == .none
        let resignOutgoingWithoutBlur: () -> Void = { [weak self] in
            self?.focusedField?.resignFirstResponderWithoutBlur()
        }
        for read in reads where read.island.controlKind == .input {
            let canAcquire = screenInteractive && read.frame.visible && read.frame.placeable
            if let field = fields[read.island.box],
               field.applyDeclarativeFocusAcquisition(
                   read.state?.focusDesired,
                   coveredByOverlay: read.frame.coveredByOverlay,
                   canAcquireFocus: canAcquire,
                   beforeBecomingFirstResponder: resignOutgoingWithoutBlur
               ) {
                islands.noteDeclarativeFocusApplied()
            }
        }
        for read in drawnReads {
            let canAcquire = screenInteractive && read.frame.visible && read.frame.placeable
            if let drawn = drawnFields[read.field.box],
               drawn.applyEngineFocusAcquisition(
                   focused: read.state.focused,
                   coveredByOverlay: read.frame.coveredByOverlay,
                   canAcquireFocus: canAcquire,
                   beforeBecomingFirstResponder: resignOutgoingWithoutBlur
               ) {
                islands.noteDeclarativeFocusApplied()
            }
        }
        var boxesForRise: [NuxieNativeSceneObject: CGRect] = [:]
        for (box, field) in fields {
            boxesForRise[box] = field.convert(field.bounds, to: content)
        }
        for (box, drawn) in drawnFields {
            boxesForRise[box] = drawn.convert(drawn.bounds, to: content)
        }
        riseInputs.boxes = boxesForRise
        payOwed()
    }

    /// Re-attempts any declarative/engine focus acquisitions that were deferred
    /// while the screen was covered by a loading/recovery shell or native sheet.
    private func retryPendingDeclarativeFocus() {
        guard reachable && shell == .none else { return }
        let resignOutgoingWithoutBlur: () -> Void = { [weak self] in
            self?.focusedField?.resignFirstResponderWithoutBlur()
        }
        for (box, field) in fields where field.hasPendingDeclarativeFocus {
            guard let frame = islandFrames[box], frame.visible, frame.placeable else { continue }
            if field.applyDeclarativeFocusAcquisition(
                true,
                coveredByOverlay: frame.coveredByOverlay,
                canAcquireFocus: true,
                beforeBecomingFirstResponder: resignOutgoingWithoutBlur
            ) {
                islands.noteDeclarativeFocusApplied()
            }
        }
        for (box, drawn) in drawnFields where drawn.hasPendingEngineFocus {
            guard let frame = islandFrames[box], frame.visible, frame.placeable else { continue }
            if drawn.applyEngineFocusAcquisition(
                focused: true,
                coveredByOverlay: frame.coveredByOverlay,
                canAcquireFocus: true,
                beforeBecomingFirstResponder: resignOutgoingWithoutBlur
            ) {
                islands.noteDeclarativeFocusApplied()
            }
        }
    }

    /// A frame carried `pointers` from this Screen to the engine, a scroll
    /// took `taken`, the frame placed this Screen's fields or not
    /// (`placed`), and the pointers reached the page's step or not
    /// (`forwarded`): a tap held on a field focuses it or goes
    /// ([`NuxMachineIslandsView.heard(_:taken:placed:forwarded:)`]), and then the
    /// id of each pointer that lifted is free for the next touch
    /// ([`NuxMachineSurfaceView.released(_:)`]), placed or not.
    fileprivate func heard(_ pointers: [NuxieNativePointerEvent], taken: [Int32], placed: Bool,
                           forwarded: Bool) {
        islands.heard(pointers, taken: taken, placed: placed, forwarded: forwarded)
        surface.released(pointers)
    }

    /// The field over the island whose box is `box`, as the last frame
    /// placed it. For checks.
    package func field(for box: NuxieNativeSceneObject) -> NuxMachineIslandField? {
        fields[box]
    }

    /// The custom drawn field over `box`, as the last frame placed it. For checks.
    package func drawnField(for box: NuxieNativeSceneObject) -> NuxMachineDrawnField? {
        drawnFields[box]
    }

    /// The native platform control over `box`, as the last frame placed it. For checks.
    package func platformControl(for box: NuxieNativeSceneObject) -> (any NuxMachinePlatformControlView)? {
        platformControls[box]
    }

    private func makePlatformControl(
        for island: NuxMachineIsland,
        of shown: NuxMachineShown
    ) -> any NuxMachinePlatformControlView {
        let edge = loop?.edge
        let call: @MainActor (NuxMachineControl, NuxieNativeSceneObject, Int64) async -> Void = { edit, object, now in
            await edge?.control(edit, field: object, on: shown, now: now)
        }
        let control: any NuxMachinePlatformControlView
        switch island.controlKind {
        case .button, .input:
            control = NuxMachineIslandButton(island: island, delivery: delivery, call: call)
        case .toggle:
            control = NuxMachineIslandToggle(island: island, delivery: delivery, call: call)
        case .slider:
            control = NuxMachineIslandSlider(island: island, delivery: delivery, call: call)
        case .select:
            control = NuxMachineIslandSelect(island: island, delivery: delivery, call: call)
        }
        control.onInteract = { [weak self] in
            self?.blurFocusedFieldForControlInteraction()
        }
        return control
    }

    private func blurFocusedFieldForControlInteraction() {
        if let field = focusedField, field.isFirstResponder {
            field.resignFirstResponder()
        } else {
            content.endEditing(false)
        }
    }

    private func makeDrawnField(for descriptor: NuxMachineDrawnFieldDescriptor) -> NuxMachineDrawnField {
        let box = descriptor.box
        let targetField = descriptor.field
        let geometry = NuxMachineDrawnFieldGeometryProvider(
            caretRect: { [weak self] offset in
                guard let self else { return nil }
                let liveField = self.drawnFields[box]?.field.field ?? targetField
                return self.currentRuntime?.textInputCaretRectSync(for: liveField, utf16Offset: offset)
            },
            selectionRects: { [weak self] start, end in
                guard let self else { return [] }
                let liveField = self.drawnFields[box]?.field.field ?? targetField
                return self.currentRuntime?.textInputSelectionRectsSync(for: liveField, start: start, end: end) ?? []
            },
            offsetAt: { [weak self] worldPoint in
                guard let self else { return nil }
                let liveField = self.drawnFields[box]?.field.field ?? targetField
                return self.currentRuntime?.textInputOffsetSync(for: liveField, at: worldPoint)
            }
        )
        let drawn = NuxMachineDrawnField(
            field: descriptor,
            geometryProvider: geometry,
            onTextEdit: { [weak self] edit in
                guard let self, let loop = self.loop, !loop.stopped else { return false }
                self.textEdits.append(edit)
                self.pendingTextEditCounts[box, default: 0] += 1
                loop.requestFrame()
                return true
            },
            onFocusInput: { [weak self] focusInput in
                guard let self, let loop = self.loop, !loop.stopped else { return }
                self.focusInputs.append(focusInput)
                loop.requestFrame()
            }
        )
        drawn.onEditing = { [weak self] began in self?.editing(began, in: box) }
        return drawn
    }

    private func reportNaturalSize(_ size: CGSize, for box: NuxieNativeSceneObject) {
        onIslandNaturalSize?(box, size)
        guard let edge = loop?.edge else { return }
        let page = shown
        delivery.post { now in
            await edge.setIslandNaturalSize(box, size: size, on: page, now: now)
        }
    }

    /// A field for `island` of the presentation `shown`, the page's bottom
    /// entry or a row drawn inside it, whose edits go to that presentation
    /// in the loop's lane, and whose editing raises a sheet that holds the
    /// page. Once the row is popped, its field's edits are dropped
    /// ([`NuxMachineEdge.control`]).
    ///
    /// Each edit is a delivery of the loop's ([`NuxMachineScreenLoop.delivery`]),
    /// in the place it took in the lane when the person made it, as its own
    /// call, so none is merged with another: the owner catches up to its
    /// moment first and takes what it left after. It holds the edge and the
    /// delivery itself, not this Screen or the loop: an edit still waiting
    /// when the presenter lets go of them reaches the edge, before the
    /// close posted after it.
    private func makeField(for island: NuxMachineIsland, of shown: NuxMachineShown) -> NuxMachineIslandField {
        let edge = loop?.edge
        let field = NuxMachineIslandField(island: island, delivery: delivery) { edit, object, now in
            await edge?.control(edit, field: object, on: shown, now: now)
        }
        let box = island.box
        field.onEditing = { [weak self] began in self?.editing(began, in: box) }
        return field
    }

    /// The person began (`began`) or ended editing in the field over `box`:
    /// it has the focus the page rises for, or no longer has it
    /// ([`riseInputs`]), and the sheet that holds the page rises to its
    /// tallest height, and goes back once typing ends
    /// ([`NuxMachineSegmentController.raiseForTyping()`]).
    private func editing(_ began: Bool, in box: NuxieNativeSceneObject) {
        if began {
            riseInputs.focus = box
            owed = nil
            owedWaitsForCover = false
        } else if riseInputs.focus == box {
            riseInputs.focus = nil
        }
        guard let segment = navigationController as? NuxMachineSegmentController else { return }
        if began { segment.raiseForTyping() } else { segment.typingEnded() }
    }

    /// The editable field (platform or custom drawn) for `box`.
    private func editableField(for box: NuxieNativeSceneObject) -> (any NuxMachineEditableFieldView)? {
        fields[box] ?? drawnFields[box]
    }

    /// The field of this Screen that has the keyboard, if one has.
    private var focusedField: (any NuxMachineEditableFieldView)? {
        riseInputs.focus.flatMap { editableField(for: $0) }
    }

    /// Pay the keyboard to the field owed it ([`owed`]), the one rule for
    /// every order in which a native cover and a row inside the page come
    /// over it and go: when the Screen is in reach, no transition runs for
    /// it, what presents it or what covers it, and the field is placed
    /// again for its presentation. Called as the Screen comes back in reach
    /// ([`reachable`]), as a transition it waited for ends
    /// (`transitionEnded`), and after each frame places the fields
    /// ([`placeFields(_:covered:)`]).
    ///
    /// While a transition runs, the claim waits for it to end, a cover
    /// over the whole screen having the Screen out of its window until
    /// then. A transition cancelled (a swipe down let go, the sheet
    /// staying) leaves the claim waiting for the cover to come and go
    /// again. While the field's presentation has no island, a row over it,
    /// the claim waits for a frame that reads it. Once all that holds, the
    /// claim is spent whether or not the field can take the keyboard then
    /// ([`refocus(_:)`]).
    private func payOwed(transitionEnded: Bool = false) {
        guard let claim = owed, reachable, shell == .none, !owedWaitsForCover else { return }
        if !transitionEnded, let transition = runningTransition {
            wait(for: transition)
            return
        }
        guard let field = editableField(for: claim.box), fieldOwners[claim.box] == claim.shown else { return }
        owed = nil
        refocus(field)
    }

    /// Ask `transition` to pay the claim when it ends, once for each
    /// transition, or to leave it waiting for the cover when it is
    /// cancelled ([`payOwed(transitionEnded:)`]). A transition that takes
    /// no completion has ended.
    private func wait(for transition: UIViewControllerTransitionCoordinator) {
        guard owedTransition !== transition as AnyObject else { return }
        owedTransition = transition as AnyObject
        let waiting = transition.animate(alongsideTransition: nil, completion: { [weak self] context in
            let cancelled = context.isCancelled
            MainActor.assumeIsolated {
                guard let self else { return }
                self.owedTransition = nil
                if cancelled {
                    // Covered again by then, the claim is paid as the cover goes.
                    if self.owed != nil, self.reachable { self.owedWaitsForCover = true }
                } else {
                    self.payOwed(transitionEnded: true)
                }
            }
        })
        if !waiting {
            owedTransition = nil
            payOwed(transitionEnded: true)
        }
    }

    /// The transition running for this Screen or what presents it, or for
    /// what is presented over it: a cover arriving or leaving.
    private var runningTransition: UIViewControllerTransitionCoordinator? {
        var controller: UIViewController? = self
        while let current = controller {
            if let running = current.transitionCoordinator ?? current.presentedViewController?.transitionCoordinator {
                return running
            }
            controller = current.parent
        }
        return nil
    }

    /// The field owed the keyboard takes it back, if its island is still
    /// in the last frame, drawn and placeable, nothing in the window has
    /// the focus, and its presentation's fields may take it
    /// ([`NuxMachineIslandField.canBecomeFirstResponder`]).
    private func refocus(_ field: any NuxMachineEditableFieldView) {
        let box = field.box
        guard editableField(for: box) === field, let frame = islandFrames[box], frame.visible, frame.placeable,
              let window = container.window, Self.firstResponder(in: window) == nil else { return }
        field.becomeFirstResponder()
    }

    /// The view in `view`'s tree that is first responder, if one is.
    private static func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for subview in view.subviews {
            if let found = firstResponder(in: subview) { return found }
        }
        return nil
    }

    // MARK: The keyboard

    /// While the keyboard is up, the page moves so the focused field sits
    /// 12 points above it, in time with the keyboard.
    ///
    /// The page moves up by the focused field's lowest point, with the
    /// page where it rests, plus 12, less the keyboard's top in the
    /// Screen's view, and never down ([`rise(of:keyboardTop:)`]). When the
    /// keyboard goes, or leaves the Screen's view, or no field of this
    /// Screen has it, the page comes back to where it rests.
    @objc private func keyboardChanged(_ notification: Notification) {
        let info = notification.userInfo ?? [:]
        let duration = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0
        let curve = (info[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.uintValue
            ?? UInt(UIView.AnimationCurve.easeInOut.rawValue)
        let end = notification.name == UIResponder.keyboardWillHideNotification
            ? nil : (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        riseInputs.keyboard = RiseInputs.Keyboard(end: end, duration: duration, curve: curve)
    }

    /// The page takes the rise worked out from the inputs now, which were
    /// `old`: in time with the keyboard, its duration and curve as UIKit
    /// last told them, when the keyboard or the focus changed; at once
    /// when only the fields' boxes did, since a frame placed them.
    private func followKeyboard(from old: RiseInputs) {
        let moved = keyboardRise()
        guard content.transform != moved else { return }
        guard riseInputs.keyboard != old.keyboard || riseInputs.focus != old.focus else {
            content.transform = moved
            return
        }
        let keyboard = riseInputs.keyboard
        UIView.animate(withDuration: keyboard.duration, delay: 0,
                       options: [UIView.AnimationOptions(rawValue: keyboard.curve << 16), .beginFromCurrentState],
                       animations: { self.content.transform = moved })
    }

    /// Where the page stands for the inputs ([`riseInputs`]): risen by
    /// [`rise(of:keyboardTop:)`] for the focused field's box, or where it
    /// rests.
    private func keyboardRise() -> CGAffineTransform {
        guard let end = riseInputs.keyboard.end, let focus = riseInputs.focus,
              let box = riseInputs.boxes[focus] else { return .identity }
        let keyboard: CGRect
        if let screen = container.window?.windowScene?.screen {
            keyboard = container.convert(end, from: screen.coordinateSpace)
        } else {
            keyboard = container.convert(end, from: nil as UIView?)
        }
        guard keyboard.intersects(container.bounds) else { return .identity }
        let rise = Self.rise(of: box, keyboardTop: keyboard.minY)
        return rise == 0 ? .identity : CGAffineTransform(translationX: 0, y: -rise)
    }

    /// How far the page rises for the keyboard with its top at
    /// `keyboardTop`: `max(0, box.maxY + 12 - keyboardTop)`, where `box`
    /// bounds a field's four corners in the page with no rise applied, so
    /// its greatest y is the field's lowest corner.
    package static func rise(of box: CGRect, keyboardTop: CGFloat) -> CGFloat {
        max(0, box.maxY + 12 - keyboardTop)
    }

    private func updateAccessibility() {
        container.accessibilityValue = framesDrawn > 0 ? "\(statusText) Frames drawn: \(framesDrawn)." : "loading"
    }

    private static func requireHealthy(_ outcome: NuxieNativeRendererOutcome, doing what: String) throws {
        guard outcome.health == .healthy else {
            throw NuxMachineEdgeFault(code: "engine.\(what)", detail: "the renderer reported \(outcome.health)")
        }
    }

    private static func pixels(_ points: CGFloat, _ scale: CGFloat) -> UInt32 {
        guard points.isFinite, scale.isFinite, points > 0, scale > 0 else { return 0 }
        let value = ceil(Double(points * scale))
        return value < Double(UInt32.max) ? UInt32(value) : UInt32.max
    }
}

/// Page content container that notifies its controller when an accessibility
/// client (such as VoiceOver, Voice Control, Accessibility Inspector, or XCUITest)
/// reads its accessibility elements while per-frame semantic capture is gated off.
@MainActor
private final class SemanticContentView: UIView {
    var onAccessibilityRequested: (@MainActor () -> Void)?
    private var isUpdatingAccessibilityElements = false

    override var accessibilityElements: [Any]? {
        get {
            if !isUpdatingAccessibilityElements {
                onAccessibilityRequested?()
            }
            return super.accessibilityElements
        }
        set {
            isUpdatingAccessibilityElements = true
            defer { isUpdatingAccessibilityElements = false }
            super.accessibilityElements = newValue
        }
    }

    override func accessibilityElementCount() -> Int {
        if !isUpdatingAccessibilityElements {
            onAccessibilityRequested?()
        }
        return super.accessibilityElementCount()
    }
}

/// What a Screen's rise for the keyboard is worked out from: the keyboard
/// as UIKit last told it, each field's box in the page, and the field that
/// has the focus.
private struct RiseInputs {
    /// The keyboard's frame, in the screen's space, while it is up (none
    /// once it goes), and the duration and curve of its last move.
    struct Keyboard: Equatable {
        var end: CGRect?
        var duration: TimeInterval
        var curve: UInt
    }

    var keyboard = Keyboard(end: nil, duration: 0, curve: UInt(UIView.AnimationCurve.easeInOut.rawValue))
    /// Each field's box in the page as the last frame placed it, with no
    /// rise applied, by its island's box.
    var boxes: [NuxieNativeSceneObject: CGRect] = [:]
    /// The island's box whose field has the focus, if one has.
    var focus: NuxieNativeSceneObject?
}

/// Why a segment does not let the person swipe it away now
/// ([`NuxMachineSegmentController.modalReasons`]).
package enum NuxMachineModalReason: Hashable, Sendable {
    /// A swipe down would not close it: it is a cover, which has no swipe,
    /// or the machine says the swipe presses a control or does nothing.
    case swipeRefused
    /// A page of the segment waits for its files, coming or failed: the
    /// loading or recovery screen is its, and the close is the way out.
    case loading
}

/// A Screen's surface as it is and as it last drew, for checks: its bounds
/// in points, its place as the session is told it ([`place`], none before
/// it has a size), its Metal layer's drawable size in pixels and its scale,
/// and the pixel size of the last frame that reached the screen (none
/// before the first). After a change of size, the drawable is the bounds
/// times the scale, rounded up, and the next frame drawn is that size.
package struct NuxMachineSurfaceFacts: Equatable, Sendable {
    package let bounds: CGSize
    package let place: NuxMachineScreenPlace?
    package let drawableSize: CGSize
    package let contentsScale: CGFloat
    package let drawn: CGSize?
}

/// The display loop that runs one edge's frames and draws every native
/// presentation of it ([`screens`]).
///
/// Each display tick is one frame: the pointers and the screen reader's tap
/// that arrived, with the presentation they touched (the edge drops them
/// when it no longer shows it), the edge's frame (each presentation's engine
/// step, which carries the machine, and the store's answers), then a draw of
/// each Screen the frame stepped. Frames run in the loop's lane ([`lane`]),
/// where the person's edits and the owner's own calls to the edge run too,
/// so the edge hears a frame, an edit, a wake and a close in the order they
/// were asked for. One frame is
/// in flight at a time, and a frame's draws wait for the GPU, so a frame
/// never starts before the last one is on screen. Before the edge steps a
/// Screen's player with that Screen's pointers, the Screen has told the
/// player their times are real
/// ([`NuxMachineScreenViewController.trustPointerTimes`]); this loop is
/// the only path by which a surface's pointers reach the edge.
///
/// The loop rests when nothing asks for a frame. The edge asks for one
/// whenever it leaves work only a frame consumes (a step owed, a store's
/// answer to deliver), wherever that work came from: a frame, a wake, a
/// close, a start or the store ([`NuxMachineEdge.frameAsks`]). The views
/// ask for their own reasons: a touch, a new size, coming back to the
/// foreground, a drawable not got, and on screen the engine's step saying it
/// needs another. The loop keeps no record of the edge's work. With nothing
/// on screen (every presentation gone, or the scene in the background), it
/// draws nothing and runs frames only when the edge asks, so rows that
/// arrive after the last presentation is gone are still delivered.
@MainActor
package final class NuxMachineScreenLoop {
    /// The edge this loop runs frames for. It owns the session.
    package let edge: NuxMachineEdge
    /// The one queue to the edge: frames, the person's edits from every
    /// field of every Screen this loop drives, and the owner's calls reach
    /// it one at a time, in the order they took their places. It outlives
    /// the loop: an owner may still call the edge after [`stop`].
    package let lane: NuxMachineLane

    /// The owner's first half of every delivery to the edge, frames and
    /// the rest ([`NuxMachineDelivery`]): told the moment the delivery
    /// runs at, before its call, so the owner can deliver what is due by
    /// then first (a wake the machine asked for at an earlier moment).
    private let before: @MainActor (Int64) async -> Void
    /// The owner's second half of every delivery, after its call: for a
    /// frame, once its turn is over and its draws are done. The owner takes
    /// what the call left for it there.
    private let after: @MainActor () async -> Void
    /// Told once when drawing fails; the loop has stopped by then.
    package var onFault: (@MainActor (NuxMachineEdgeFault) -> Void)?
    /// The moment each frame and delivery runs at.
    private let clock: @MainActor () -> Int64

    /// Every call to the edge but a frame, wrapped in the owner's halves at
    /// the loop's clock and put in its lane: made once, with the loop, from
    /// what the owner gave it, and held by each Screen from its own start.
    /// It holds the lane, the clock and the halves, not the loop, so a
    /// field's edit still waiting when the owner lets go of the loop
    /// reaches the edge.
    package let delivery: NuxMachineDelivery

    /// The native presentations the loop draws, bottom first, as the owner
    /// holds them.
    /// A Screen that leaves the list drops what the screen reader asked of
    /// it ([`NuxMachineScreenViewController.dropScreenReaderRequests`]).
    package var screens: [NuxMachineScreenViewController] = [] {
        didSet {
            for screen in oldValue where !screens.contains(where: { $0 === screen }) {
                screen.drawableGate.invalidate()
                screen.dropScreenReaderRequests()
            }
            updateDisplayLinkFrameRate()
            requestFrame()
        }
    }

    /// Whether any Screen has input waiting for a frame
    /// ([`NuxMachineScreenViewController.hasInput`]): while none has, and
    /// nothing else asks, the loop rests.
    package var inputWaits: Bool { screens.contains { $0.hasInput } }

    package private(set) var stopped = false
    fileprivate let stopSignal = LoopStopSignal()
    // Touched off the main actor only by `deinit`, after every other use.
    private nonisolated(unsafe) var displayLink: CADisplayLink?
    private var appliedMaxFramesPerSecond: Int = 0
    private var frameInFlight = false
    private var pendingTickTimestamp: CFTimeInterval?
    private var frameRequested = true
    /// The display time of the last frame; none after a rest, so the frame
    /// that wakes the loop advances by zero, not by the time it rested.
    private var lastTimestamp: CFTimeInterval?
    // Touched off the main actor only by `deinit`, after every other use.
    private nonisolated(unsafe) var notificationTokens: [NSObjectProtocol] = []

    /// A loop for `edge` whose frames and deliveries run at `clock` (the
    /// wall clock when none is given), each between the owner's halves
    /// `before` and `after` (nothing when none is given). They are the
    /// loop's for good: nothing sets them later.
    package init(edge: NuxMachineEdge, clock: (@MainActor () -> Int64)? = nil,
                 before: @escaping @MainActor (Int64) async -> Void = { _ in },
                 after: @escaping @MainActor () async -> Void = {}) {
        self.edge = edge
        let lane = NuxMachineLane()
        self.lane = lane
        let chosen = clock ?? { nuxieMachineNow() }
        self.clock = chosen
        self.before = before
        self.after = after
        delivery = NuxMachineDelivery(lane: lane, clock: chosen, before: before, after: after)
        edge.frameAsks.listen { [weak self] in
            Task { @MainActor in self?.requestFrame() }
        }
    }

    deinit {
        stopSignal.markStopped()
        displayLink?.invalidate()
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
    }

    /// Start the display loop. The first frame steps each Screen as the
    /// machine has written it so far and draws it once its view has a size.
    package func start() {
        guard displayLink == nil, !stopped else { return }
        let link = CADisplayLink(target: DisplayLinkTarget(self), selector: #selector(DisplayLinkTarget.tick(_:)))
        displayLink = link
        appliedMaxFramesPerSecond = 0
        updateDisplayLinkFrameRate()
        link.add(to: .main, forMode: .common)
        // Coming back to the foreground draws again: whether the scene is in
        // the foreground is read from UIKit at each frame.
        notificationTokens = [
            NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak self] _ in Task { @MainActor in self?.requestFrame() } },
        ]
        requestFrame()
    }

    /// The `CAFrameRateRange` requested on iOS 15+ so scrolling and animations
    /// drive ProMotion displays at their top refresh rate (120 Hz) rather than
    /// capping at 60 Hz, matching `UIScrollView`'s display-link cadence.
    ///
    /// Note: on ProMotion iPhones, iOS also requires the host application's
    /// `Info.plist` to set `CADisableMinimumFrameDurationOnPhone = true` for
    /// `CADisplayLink` callbacks above 60 Hz to take effect.
    @available(iOS 15.0, *)
    package static func preferredFrameRateRange(maxFramesPerSecond: Int) -> CAFrameRateRange {
        let maxFPS = Float(max(60, maxFramesPerSecond))
        return CAFrameRateRange(minimum: 60, maximum: maxFPS, preferred: maxFPS)
    }

    private func updateDisplayLinkFrameRate() {
        guard let link = displayLink else { return }
        let attachedMax = screens.lazy
            .compactMap { $0.viewIfLoaded?.window?.windowScene?.screen.maximumFramesPerSecond }
            .max()
        let maxFPS = max(60, attachedMax ?? UIScreen.main.maximumFramesPerSecond)
        guard maxFPS != appliedMaxFramesPerSecond else { return }
        appliedMaxFramesPerSecond = maxFPS
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = Self.preferredFrameRateRange(maxFramesPerSecond: maxFPS)
        } else {
            link.preferredFramesPerSecond = maxFPS
        }
    }

    /// Ask for a frame. Every ask the edge makes comes here.
    package func requestFrame() {
        guard !stopped else { return }
        frameRequested = true
        updateDisplayLinkFrameRate()
        displayLink?.isPaused = false
    }

    package var hasFrameRequestedForTesting: Bool { frameRequested }
    package var isFrameInFlightForTesting: Bool { frameInFlight }
    package var hasPendingTickForTesting: Bool { pendingTickTimestamp != nil }

    package func clearFrameRequestedForTesting() {
        frameRequested = false
    }

    /// Stop the loop for good. A frame in flight finishes; none follows.
    /// What the loop scheduled goes with it: the display link and the
    /// foreground observer. What waits in the lane stays and runs in turn:
    /// an edit the person made before the stop still reaches the edge,
    /// and a frame waiting there finds the loop stopped and does nothing.
    package func stop() {
        stopped = true
        stopSignal.markStopped()
        pendingTickTimestamp = nil
        displayLink?.invalidate()
        displayLink = nil
        appliedMaxFramesPerSecond = 0
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        notificationTokens = []
        for screen in screens {
            screen.completePendingTextEdits(screen.pendingTextEditCounts)
            screen.pointers = []
            screen.textEdits = []
            screen.pendingTextEditCounts = [:]
            screen.focusInputs = []
            screen.semanticTap = nil
            screen.scrolling = NuxMachineScreenReaderScrolling()
        }
    }

    // MARK: Frames

    /// One display tick: the frame takes the input waiting now and its
    /// place in the lane at once ([`NuxMachineLane.post(_:)`]), after
    /// every edit made before the tick and before every edit made after it.
    /// When a frame is already in flight, coalesces at most one pending tick to
    /// dispatch immediately on completion. The display link calls it; checks call it by hand.
    package func tick(at timestamp: CFTimeInterval) {
        guard !stopped else { return }
        if frameInFlight {
            pendingTickTimestamp = pendingTickTimestamp.map { max($0, timestamp) } ?? timestamp
            return
        }
        startFrame(at: timestamp)
    }

    private func startFrame(at timestamp: CFTimeInterval) {
        frameRequested = false
        frameInFlight = true
        let input = takeInput()
        let elapsed = lastTimestamp.map { Float(max(0, timestamp - $0)) } ?? 0
        lastTimestamp = lastTimestamp.map { max($0, timestamp) } ?? timestamp
        lane.post { [weak self] in
            await self?.runFrame(pointers: input.pointers, semanticTaps: input.semanticTaps,
                                 scrolls: input.scrolls, focusInputs: input.focusInputs,
                                 textEdits: input.textEdits, textEditCounts: input.textEditCounts,
                                 touched: input.touching?.shown,
                                 touching: input.touching, elapsedSeconds: elapsed)
        }
    }

    /// What the next frame carries, taken from the Screens now. The
    /// pointers and the screen reader's requests go with the presentation
    /// they touched, the top one that has any; the rest wait for the next
    /// frame. The frame's wakes run first and may end it, and the edge then
    /// drops them. A Screen that cannot be stepped (no window or size) is
    /// sent no screen reader request, since its answer would not reach it,
    /// and the tap it queued is dropped, so it cannot keep the loop from
    /// resting; its pointers go as before.
    package func takeInput() -> (touching: NuxMachineScreenViewController?, pointers: [NuxieNativePointerEvent],
                                 scrolls: [NuxMachineScrollRequest], semanticTaps: [NuxMachineSemanticTap],
                                 focusInputs: [NuxieNativeFocusInput], textEdits: [NuxieNativeTextEdit],
                                 textEditCounts: [NuxieNativeSceneObject: Int]) {
        guard let touching = screens.last(where: { $0.hasInput }) else {
            return (nil, [], [], [], [], [], [:])
        }
        let pointers = touching.takePointers()
        let takenText = touching.takeTextEdits()
        let focusInputs = touching.takeFocusInputs()
        guard touching.hasSize else {
            _ = touching.takeSemanticTaps()
            return (touching, pointers, [], [], focusInputs, takenText.edits, takenText.counts)
        }
        // The scrolls first: a tap that waited behind a reveal joins the
        // queued tap there.
        let scrolls = touching.takeScrolls()
        return (touching, pointers, scrolls, touching.takeSemanticTaps(),
                focusInputs, takenText.edits, takenText.counts)
    }

    private func runFrame(pointers: [NuxieNativePointerEvent], semanticTaps: [NuxMachineSemanticTap],
                          scrolls: [NuxMachineScrollRequest],
                          focusInputs: [NuxieNativeFocusInput] = [],
                          textEdits: [NuxieNativeTextEdit] = [],
                          textEditCounts: [NuxieNativeSceneObject: Int] = [:],
                          touched: NuxMachineShown?,
                          touching: NuxMachineScreenViewController?, elapsedSeconds: Float) async {
        let frame: NuxMachineFrame
        var doing = "resize"
        let now = clock()
        await before(now)
        guard !stopped else {
            if let touching {
                touching.completePendingTextEdits(textEditCounts)
                let deferred = touching.takeDeferredTextEditCounts()
                if !deferred.isEmpty {
                    touching.completePendingTextEdits(deferred)
                }
            }
            pendingTickTimestamp = nil
            frameInFlight = false
            return
        }
        var drawing = false
        // Whether this frame placed the fields of the Screen whose pointers
        // it carries.
        var touchingPlaced = false
        var touchingEditsSettled = false
        do {
            // Each presentation's Screen this frame can step (its view has a
            // size), sized before the step lays it out on Frame 1 or whenever
            // its size changes. On steady-state 120 Hz frames where every
            // screen is already sized and pointer times are already trusted,
            // skip the pre-step actor hop completely and run a single
            // `edge.frameWithDrawings(...)` turn.
            let sizedCandidates = screens.filter(\.hasSize)
            var prepareShowns: [NuxMachineShown] = []
            let touchingNeedsTrust = touching != nil && !pointers.isEmpty && (touching?.needsTrustPointerTimes ?? false)
            if touchingNeedsTrust, let touching {
                prepareShowns.append(touching.shown)
            }
            for screen in sizedCandidates where screen.needsSizePreparation {
                if !prepareShowns.contains(screen.shown) {
                    prepareShowns.append(screen.shown)
                }
            }
            if !prepareShowns.isEmpty {
                let prepared = await edge.drawings(for: prepareShowns)
                if touchingNeedsTrust, let touching, let drawing = prepared[touching.shown] {
                    try await touching.trustPointerTimes(of: drawing.player)
                }
                for screen in sizedCandidates where screen.needsSizePreparation {
                    guard let drawing = prepared[screen.shown] else { continue }
                    screen.canvas = drawing.canvas
                    screen.faces = drawing.faces
                    try await screen.applySize(drawing.player)
                }
            }
            let stepResult = await edge.frameWithDrawings(
                pointers: pointers,
                semanticTaps: semanticTaps,
                scrolls: scrolls,
                focusInputs: focusInputs,
                textEdits: textEdits,
                on: touched,
                elapsedSeconds: elapsedSeconds,
                now: now
            )
            frame = stepResult.frame
            var stepped: [(screen: NuxMachineScreenViewController, runtime: NuxieNativeRuntime)] = []
            stepped.reserveCapacity(sizedCandidates.count)
            for screen in sizedCandidates {
                if let preRuntime = stepResult.preStepPlayers[screen.shown] {
                    stepped.append((screen, preRuntime))
                }
            }
            doing = "render"
            for (screen, runtime) in stepped where screen.isDrawable && !stopped {
                drawing = true
                // A delivery in the frame may have ended the presentation:
                // only the Screen the frame sized and stepped is drawn.
                let after = stepResult.drawings[screen.shown]
                if let after, after.player === runtime, screen.isSized(for: after.player) {
                    screen.canvas = after.canvas
                    screen.faces = after.faces
                    let deferredForScreen = frame.textEditsDeferred ? [:] : screen.takeDeferredTextEditCounts()
                    var completed = screen === touching ? textEditCounts : [:]
                    for (box, count) in deferredForScreen {
                        completed[box, default: 0] += count
                    }
                    let drawn = try await screen.draw(after.player, islands: frame.islands[screen.shown] ?? [],
                                                      drawnFields: frame.drawnFields[screen.shown] ?? [],
                                                      completedTextEdits: completed,
                                                      covered: frame.covered[screen.shown] ?? [],
                                                      stepping: frame.stepping.contains(screen.shown))
                    if drawn == .again {
                        if !deferredForScreen.isEmpty {
                            screen.retainDeferredTextEdits(deferredForScreen)
                        }
                        frameRequested = true
                    }
                    if drawn == .placed, screen === touching {
                        touchingPlaced = true
                        touchingEditsSettled = true
                    }
                } else if after != nil {
                    screen.invalidateRuntimePreparation()
                    frameRequested = true
                }
            }
            if let touching, !touchingEditsSettled, !textEditCounts.isEmpty {
                if frame.textEditsDeferred {
                    touching.retainDeferredTextEdits(textEditCounts)
                } else {
                    touching.completePendingTextEdits(textEditCounts)
                }
            }
            // Each Screen the frame stepped hears what came of the screen
            // reader's moves it carried, and whether it settled, after its
            // draw: a Screen not drawn this frame still shows the snapshot
            // from before the step ([`frameEnded`]).
            for (screen, _) in stepped where !stopped {
                screen.frameEnded(screen === touching ? frame.scrolled : [],
                                  settled: frame.settled.contains(screen.shown))
            }
            // The Screen whose requests the frame carried hears what came of
            // them though it was not stepped (it lost its size, or its
            // presentation ended): every request gets its answer.
            if let touching, !stopped, !stepped.contains(where: { $0.screen === touching }) {
                touching.frameEnded(frame.scrolled, settled: false)
            }
        } catch {
            if let touching {
                if !touchingEditsSettled, !textEditCounts.isEmpty {
                    touching.completePendingTextEdits(textEditCounts)
                }
                let deferred = touching.takeDeferredTextEditCounts()
                if !deferred.isEmpty {
                    touching.completePendingTextEdits(deferred)
                }
            }
            pendingTickTimestamp = nil
            frameInFlight = false
            let fault = error as? NuxMachineEdgeFault
                ?? NuxMachineEdgeFault(code: "engine.\(doing)", detail: "\(error)")
            stop()
            onFault?(fault)
            return
        }
        await after()
        // The Screen whose pointers the frame carried hears which of them
        // a scroll took once the whole frame has landed: its fields placed,
        // and what its deliveries presented applied by the owner, so a
        // cover the frame opened has already taken the Screen's reach. The
        // lane runs this frame to its end before the next begins
        // ([`NuxMachineLane`]), so taps are heard in frame order. It
        // hears whether this frame placed its fields and whether the
        // pointers reached the page's step: a tap focuses only from a frame
        // that did both.
        if let touching, !stopped, !pointers.isEmpty {
            touching.heard(pointers, taken: frame.takenPointers, placed: touchingPlaced,
                           forwarded: frame.touchesForwarded)
        }
        let pending = pendingTickTimestamp
        pendingTickTimestamp = nil
        frameInFlight = false
        guard !stopped else { return }
        if let pending, shouldContinue(after: frame, drawing: drawing) {
            displayLink?.isPaused = false
            startFrame(at: pending)
            return
        }
        rest(after: frame, drawing: drawing)
    }

    private func shouldContinue(after frame: NuxMachineFrame, drawing: Bool) -> Bool {
        frameRequested || inputWaits || (drawing && frame.keepGoing)
    }

    /// Rest unless something asks for another frame: an ask since this
    /// frame began (the edge's or a view's own), a pointer or a screen
    /// reader's tap waiting, or on screen the engine's step.
    private func rest(after frame: NuxMachineFrame, drawing: Bool) {
        guard !stopped else { return }
        let another = shouldContinue(after: frame, drawing: drawing)
        displayLink?.isPaused = !another
        if !another && !frameInFlight { lastTimestamp = nil }
    }
}

/// Milliseconds since the Unix epoch, the clock the machine reads.
package func nuxieMachineNow() -> Int64 {
    Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
}

/// One delivery to the edge from outside a frame: the person's edit in a
/// field, a swipe, a host's fault, a wake, a presence notice, Try Again.
/// Each runs in the lane, in the place it takes when it is made, and in the
/// order a frame runs: the clock's moment, the owner's first half
/// (`before`, which catches up to that moment), the call at that moment,
/// then the owner's second half (`after`, which takes what the call left).
/// A frame runs the same two halves around its own body
/// ([`NuxMachineScreenLoop.before`], [`NuxMachineScreenLoop.after`]).
/// There is one body for both forms ([`run(atLeast:_:)`]).
@MainActor
package struct NuxMachineDelivery {
    /// The lane the deliveries run in.
    package let lane: NuxMachineLane
    private let clock: @MainActor () -> Int64
    private let before: @MainActor (Int64) async -> Void
    private let after: @MainActor () async -> Void

    /// Deliveries in `lane` at `clock` (the wall clock when none is
    /// given), wrapped in `before` and `after`; with neither, each delivery
    /// is its call alone.
    package init(lane: NuxMachineLane, clock: (@MainActor () -> Int64)? = nil,
                 before: @escaping @MainActor (Int64) async -> Void = { _ in },
                 after: @escaping @MainActor () async -> Void = {}) {
        self.lane = lane
        self.clock = clock ?? { nuxieMachineNow() }
        self.before = before
        self.after = after
    }

    /// Run `call` as a delivery in the place it takes in the lane now
    /// ([`NuxMachineLane.post(_:)`]), and hand what it returns to `then`
    /// once the owner's second half has run, so `then` sees what the call
    /// left already taken. For a caller that starts from synchronous code.
    /// Its moment is the clock's when the lane reaches it, and no earlier
    /// than `moment`.
    package func post<Value>(atLeast moment: Int64? = nil, _ call: @escaping @MainActor (Int64) async -> Value,
                             then: @escaping @MainActor (Value) -> Void) {
        lane.post { then(await run(atLeast: moment, call)) }
    }

    /// Run `call` as a delivery in the place it takes in the lane now.
    package func post(atLeast moment: Int64? = nil, _ call: @escaping @MainActor (Int64) async -> Void) {
        post(atLeast: moment, call, then: { _ in })
    }

    /// Run `call` as a delivery in the lane, after everything that took its
    /// place before this call, and return what it returns once the owner's
    /// second half has run. For an async caller that awaits it
    /// ([`NuxMachineLane.inLane(_:)`]).
    package func inLane<Value>(atLeast moment: Int64? = nil,
                               _ call: @MainActor (Int64) async -> Value) async -> Value {
        await lane.inLane { await run(atLeast: moment, call) }
    }

    /// The one body of a delivery, the lane held for it.
    private func run<Value>(atLeast moment: Int64?, _ call: @MainActor (Int64) async -> Value) async -> Value {
        let now = max(clock(), moment ?? .min)
        await before(now)
        let value = await call(now)
        await after()
        return value
    }
}

/// What came of drawing a Screen in a frame.
enum NuxMachineDrawn: Equatable {
    /// It reached the screen, and its fields were placed with it.
    case placed
    /// It has no size yet, so there was nothing to draw.
    case unsized
    /// It did not reach the screen (no drawable, or not presented), so its
    /// fields were not placed and it needs another frame.
    case again
}

/// One queue of work to an edge: the loop's frames, the person's edits and
/// the owner's calls run in it one at a time, each after everything that
/// took its place before it.
@MainActor
package final class NuxMachineLane {
    /// What waits for the lane, oldest first: an async caller of
    /// [`inLane`], resumed in its turn, or work posted, run in its turn.
    private enum Entry {
        case resume(CheckedContinuation<Void, Never>)
        case run(@MainActor () async -> Void)
    }

    /// Whether something holds the lane now.
    private var held = false
    private var waiting: [Entry] = []

    /// Number of entries currently waiting behind the lane holder, for tests.
    package var waitingCount: Int { waiting.count }

    package init() {}

    /// Run `work` in the lane after everything that took its place before
    /// this call, and return at once. Its place is taken now, in the call:
    /// a caller that starts from synchronous code (a field's delegate
    /// callback, the display link's tick, a UIKit or timer callback) takes
    /// its place here, and never from a Task it starts, whose place would be
    /// taken only when the Task first runs. [`inLane`] is for an async
    /// caller that awaits the lane's result. Both take their place through
    /// [`take(_:)`], the only place the lane's order is fixed.
    package func post(_ work: @escaping @MainActor () async -> Void) {
        take(.run(work))
    }

    /// Run `body` holding the lane, after everything that took its place
    /// before this call, and return what it returns. For an async caller
    /// that awaits the result; one that starts from synchronous code posts
    /// ([`post(_:)`]).
    package func inLane<Value>(_ body: () async throws -> Value) async rethrows -> Value {
        await withCheckedContinuation { take(.resume($0)) }
        defer { handOver() }
        return try await body()
    }

    /// The one place the lane's order is fixed: `entry` holds the lane now
    /// if nothing does, or waits after everything waiting already.
    private func take(_ entry: Entry) {
        if held {
            waiting.append(entry)
        } else {
            held = true
            begin(entry)
        }
    }

    /// `entry`'s turn, the lane held for it.
    private func begin(_ entry: Entry) {
        switch entry {
        case .resume(let caller):
            caller.resume()
        case .run(let work):
            Task { @MainActor in
                await work()
                self.handOver()
            }
        }
    }

    /// What held the lane is done: the next waiting takes it over still
    /// held, or it is free.
    private func handOver() {
        if waiting.isEmpty {
            held = false
        } else {
            begin(waiting.removeFirst())
        }
    }
}

/// Waits for the current Core Animation transaction to commit (via a post-commit
/// main runloop observer) and then observes the next `CADisplayLink` refresh
/// boundary after commit, reporting the display timestamp in uptime nanoseconds.
@MainActor
private final class DisplayBoundaryObserver {
    private var onDisplay: (@MainActor (UInt64) -> Void)?
    private var commitMediaTime: CFTimeInterval = 0
    private var ticksAfterCommit = 0
    // Touched off the main actor only by `deinit`, after every other use.
    private nonisolated(unsafe) var runLoopObserver: CFRunLoopObserver?
    private nonisolated(unsafe) var displayLink: CADisplayLink?

    init(onDisplay: @escaping @MainActor (UInt64) -> Void) {
        self.onDisplay = onDisplay
        let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
        // Core Animation commits implicit transactions at `beforeWaiting`/`exit`
        // with order 2_000_000 (`0x1e8480`); ordering at `CFIndex.max` guarantees
        // our handler runs strictly after the current transaction commits.
        if let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            activities,
            false,
            CFIndex.max,
            { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.handlePostCommit()
                }
            }
        ) {
            self.runLoopObserver = observer
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        } else {
            handlePostCommit()
        }
    }

    deinit {
        if let runLoopObserver {
            CFRunLoopObserverInvalidate(runLoopObserver)
        }
        displayLink?.invalidate()
    }

    func cancel() {
        onDisplay = nil
        if let observer = runLoopObserver {
            runLoopObserver = nil
            CFRunLoopObserverInvalidate(observer)
        }
        displayLink?.invalidate()
        displayLink = nil
    }

    private func handlePostCommit() {
        if let observer = runLoopObserver {
            runLoopObserver = nil
            CFRunLoopObserverInvalidate(observer)
        }
        guard onDisplay != nil, displayLink == nil else { return }
        commitMediaTime = CACurrentMediaTime()
        ticksAfterCommit = 0
        let link = CADisplayLink(
            target: DisplayBoundaryLinkTarget(self),
            selector: #selector(DisplayBoundaryLinkTarget.tick(_:))
        )
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    fileprivate func tick(_ link: CADisplayLink) {
        guard let callback = onDisplay else {
            cancel()
            return
        }
        ticksAfterCommit += 1
        if link.timestamp < commitMediaTime, ticksAfterCommit < 2 {
            return
        }
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        let displayNanos: UInt64
        if link.timestamp.isFinite, link.timestamp > 0, link.timestamp >= commitMediaTime {
            displayNanos = min(UInt64((link.timestamp * 1_000_000_000.0).rounded()), nowNanos)
        } else {
            displayNanos = nowNanos
        }
        cancel()
        callback(displayNanos)
    }
}

@MainActor
private final class DisplayBoundaryLinkTarget: NSObject {
    private weak var owner: DisplayBoundaryObserver?

    init(_ owner: DisplayBoundaryObserver) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        owner?.tick(link)
    }
}

/// The display link's target, holding the loop weakly so the link does not
/// keep it alive.
@MainActor
private final class DisplayLinkTarget: NSObject {
    private weak var loop: NuxMachineScreenLoop?

    init(_ loop: NuxMachineScreenLoop) {
        self.loop = loop
    }

    @objc func tick(_ link: CADisplayLink) {
        loop?.tick(at: link.targetTimestamp)
    }
}

/// Bounded async permit gate matching `CAMetalLayer.maximumDrawableCount` so
/// steady-state frames can submit to Metal without blocking MainActor on the
/// previous frame's deferred completion callback, while keeping total in-flight
/// GPU frames strictly bounded and allowing clean synchronous drains on resize.
package final class NuxMachineInFlightFrameGate: @unchecked Sendable {
    package let maxInFlight: Int
    private let lock = NSLock()
    private var inFlight = 0
    private var acquireWaiters: [CheckedContinuation<Void, Never>] = []
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []

    package init(maxInFlight: Int = 3) {
        precondition(maxInFlight > 0, "maxInFlight must be positive")
        self.maxInFlight = maxInFlight
    }

    package var inFlightCount: Int {
        lock.withLock { inFlight }
    }

    /// Acquires one in-flight frame permit. Returns synchronously without
    /// suspending whenever `inFlight < maxInFlight`.
    package func acquire() async {
        let acquiredImmediately = lock.withLock { () -> Bool in
            if inFlight < maxInFlight {
                inFlight += 1
                return true
            }
            return false
        }
        if acquiredImmediately { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumedImmediately = lock.withLock { () -> Bool in
                if inFlight < maxInFlight {
                    inFlight += 1
                    return true
                }
                acquireWaiters.append(continuation)
                return false
            }
            if resumedImmediately {
                continuation.resume()
            }
        }
    }

    /// Releases one in-flight frame permit, waking the oldest waiter waiting
    /// to acquire, or waking all drain waiters once `inFlight` reaches zero.
    package func release() {
        let toResume = lock.withLock {
            () -> (acquire: CheckedContinuation<Void, Never>?, drains: [CheckedContinuation<Void, Never>]) in
            precondition(inFlight > 0, "NuxMachineInFlightFrameGate.release() called with zero in-flight frames")
            if !acquireWaiters.isEmpty {
                // Transfer the permit directly to the next acquire waiter
                // without decrementing `inFlight`.
                return (acquireWaiters.removeFirst(), [])
            }
            inFlight -= 1
            if inFlight == 0, !drainWaiters.isEmpty {
                let drains = drainWaiters
                drainWaiters.removeAll()
                return (nil, drains)
            }
            return (nil, [])
        }
        toResume.acquire?.resume()
        for drain in toResume.drains {
            drain.resume()
        }
    }

    /// Suspends until all currently in-flight frames have released their
    /// permits. Returns synchronously without suspending when `inFlight == 0`.
    package func drain() async {
        let alreadyDrained = lock.withLock { inFlight == 0 }
        if alreadyDrained { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let immediate = lock.withLock { () -> Bool in
                if inFlight == 0 { return true }
                drainWaiters.append(continuation)
                return false
            }
            if immediate {
                continuation.resume()
            }
        }
    }
}

private struct UncheckedMetalLayerBox: @unchecked Sendable { let layer: CAMetalLayer }

private final class LoopStopSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var isStopped: Bool { lock.withLock { stopped } }
    func markStopped() { lock.withLock { stopped = true } }
}

private final class DrawableAcquisitionGate: @unchecked Sendable {
    private let lock = NSLock()
    private let loopStopSignal: LoopStopSignal
    private var backgrounded: Bool
    private var stopped = false
    private var generation: UInt64 = 0

    init(backgrounded: Bool, loopStopSignal: LoopStopSignal) {
        self.backgrounded = backgrounded
        self.loopStopSignal = loopStopSignal
    }

    var isBackgrounded: Bool { lock.withLock { backgrounded } }
    func setBackgrounded(_ value: Bool) { lock.withLock { if backgrounded != value { backgrounded = value; generation &+= 1 } } }
    func setStopped(_ value: Bool) { lock.withLock { if stopped != value { stopped = value; generation &+= 1 } } }
    func invalidate() { lock.withLock { generation &+= 1 } }
    func currentGenerationIfAllowed() -> UInt64? {
        loopStopSignal.isStopped ? nil : lock.withLock { (!backgrounded && !stopped) ? generation : nil }
    }
    func isAllowed(generation expected: UInt64) -> Bool {
        !loopStopSignal.isStopped && lock.withLock { !backgrounded && !stopped && generation == expected }
    }
}

/// The renderer's completion for one frame, called once from any thread,
/// awaited by the frame that drew it.
private final class NuxMachineFrameCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiting: CheckedContinuation<Void, Never>?

    func fire() {
        let resume = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            fired = true
            defer { waiting = nil }
            return waiting
        }
        resume?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = lock.withLock { () -> Bool in
                if fired { return true }
                waiting = continuation
                return false
            }
            if now { continuation.resume() }
        }
    }
}
#endif
