import Foundation
import PrimerMachine
import PrimerMachineTestSupport
import UIKit

// FOR TESTS ONLY. This module exists only while the Nux machine's library is
// staged, and the runtime host app shows it for `--nuxie-machine-paywall`.

/// A plain app screen at the end of onboarding. "Finish onboarding" starts a
/// record with the event `onboarding_completed`, standing in for the SDK
/// seeing the app's own event, and the machine opens Stillwater's paywall
/// as a sheet. The paywall is drawn from `paywall.pr` and its
/// `plan-card.pr` alone, compiled on this phone, and the machine writes it
/// from inside the engine's step. Two lines say what the record holds: the
/// selected plan, read from the session's root slot, and the record's
/// state.
///
/// `--nuxie-machine-appearance dark` (or `light`) starts the app in that
/// appearance: it is set on the app's window, standing in for the phone's
/// own setting, and the paywall, which follows the phone, draws in it.
/// While the app runs, the Darwin notification
/// `dev.nuxie.machine.appearance.dark` (or `.light`) turns the window to
/// that appearance the same way, so a UI test can turn the phone while the
/// paywall is open: the simulator's own appearance setting does not reach a
/// running app on every simulator.
///
/// The person's text size is stood in for the same way, on the same window:
/// `--nuxie-machine-text-size UICTContentSizeCategoryXXXL` (any of UIKit's
/// size categories, by its raw value) starts the app at that size, and the
/// Darwin notification `dev.nuxie.machine.text-size.<raw value>`, for the
/// sizes in [`textSizeNotifications`], changes it while the app runs. Both
/// set the window's trait override, so they need iOS 17 or later; on an
/// older system they do nothing. Every environment the session was told is
/// shown as the element `nuxie-machine-environments`.
///
/// `--nuxie-machine-paywall-cover` presents the same paywall as a cover:
/// Stillwater's files as bundled, with the one word of the paywall's route
/// that says how it is presented swapped in memory ([`asCover`]). As a
/// sheet or a cover, the app also shows UIKit's own safe-area insets for
/// the screen, in a window above the paywall that takes no touches, as the
/// element `nuxie-machine-safe-area` ([`PrimerMachineSafeAreaWindow`]), so a
/// UI test can check the paywall's place against them, with every place the
/// session was told (`nuxie-machine-places`).
///
/// `--nuxie-machine-sheet-detent medium` turns the presented sheet to
/// UIKit's medium detent once it is up, here in the test host only: the
/// SDK presents a sheet at the large detent, and this lets a UI test record
/// what UIKit gives a sheet of another height.
///
/// `--nuxie-machine-clock 17:59,18:00,20:00` gives the session a clock of
/// its own, for a film of the evening ([`FilmClock`]): the record starts
/// with the machine's clock at the first time of day, and the Darwin
/// notification `dev.nuxie.machine.clock.<time>` for each later one moves
/// it there while the app runs, forward only. The times are of the day the
/// app was launched, in UTC, the day the machine reads `next 18:00` in; a
/// time written `09:00+1d` is that time a day later. Between moves the
/// clock runs at the wall clock's pace. A move goes through the
/// presenter's one seam for it, [`PrimerMachineSheetPresenter.clockAhead`],
/// so a wake it makes due fires through the presenter's own timer.
///
/// The Darwin notifications `dev.nuxie.machine.presence.away` and
/// `dev.nuxie.machine.presence.back` stand in for the person leaving the
/// app and coming back ([`presenceNotifications`]): each calls the
/// presenter's [`PrimerMachineSheetPresenter.presence(here:)`], the entry
/// the host's own observers of UIKit's background and foreground notices
/// call, as the SDK's lifecycle tells the Nux host, with the app still in
/// the foreground. A UI test cannot hold the app in the background across
/// a move of the clock, so it says away, moves the clock and says back.
/// Every presence the session took is shown as the element
/// `nuxie-machine-presences`.
///
/// `--nuxie-machine-scroll-sheet` opens a paywall whose page is a `scroll`,
/// as a sheet, in place of Stillwater's: the `views-scroll` paywall, under a
/// header and with a floating button over its page ([`PrimerMachineScrollSheetFixture`]).
/// "Finish onboarding" starts its record the same way.
///
/// `--nuxie-machine-router-sheet` plays the machine suite's `router-sheet`
/// in place of Stillwater ([`PrimerMachineRouterSheetFixture`]): "Finish
/// onboarding" opens its `home` cover, whose "Offer" opens the `plans`
/// sheet. That sheet rests at its row's detents, and what a swipe down on
/// it does is the machine's: it closes the sheet while no control is
/// showing, and presses its `close` once "Allow" has shown it.
///
/// `--nuxie-machine-push-stack` plays the machine suite's `router-push` in
/// its place: "Finish onboarding" opens its `home` page, a push shown as a
/// cover; "Next", "Deeper" and "Offer" push `step`, then `stuck`, then
/// open the `plans` sheet, where "Enter" pushes `detail` inside the sheet.
/// What a swipe back from the edge, or down on the sheet, does is the
/// machine's.
///
/// `--nuxie-machine-navigate` plays the machine suite's `router-navigate` in
/// its place: "Finish onboarding" opens its `home` page, a push shown as a
/// cover. The app sets the SDK up for it, and a link the app opens with the
/// `nuxie-machine-host` scheme goes to `NuxieSDK.navigate(to:)`, which hands
/// it to this record while its page shows: `nuxie-machine-host://plans?code=FRIEND`
/// pushes `plans`, which shows the code.
///
/// `--nuxie-machine-typing-sheet` plays the machine suite's `typing-sheet`
/// in its place ([`PrimerMachineTypingSheetFixture`]): "Finish onboarding"
/// opens its `home` cover, which holds the "Name" field, the name as text
/// under it, and "Write x", "Offer", "Cover" and "Long". "Offer" opens the
/// `plans` sheet, resting at 320 points, medium and large, with the "Code"
/// field at its top and the "Low" field reaching past its edge at 320
/// points. "Cover" opens the `over` cover, whose "Close" goes back. "Long"
/// opens the `long` sheet, medium and large, a `scroll` holding the "Note"
/// field at its top over 900 points of page. Each field is a platform text
/// field the screen reader finds by its label.
///
/// `--nuxie-machine-fade-stack` plays the machine suite's `fade-stack` in
/// its place: "Finish onboarding" opens its `welcome` cover; "Continue"
/// fades `goal` in inside the cover's page, whose "Back" fades it out again
/// and whose "Sleep better" cuts to `note` with no fade; "See plans" opens
/// the `plans` sheet, which rests at its content's height, where "Yearly
/// details" fades in the taller `details` inside the sheet's page and "Back
/// to plans" fades it out.
///
/// `--nuxie-machine-move-stack` plays the machine suite's `move-stack` in
/// its place: "Finish onboarding" opens its `plans` cover; "Continue" moves
/// `checkout` in inside the cover's page, the Yearly card flying into its
/// header while the progress bar holds still, and its "Back" moves it out;
/// "Questions?" fades `questions` in, sharing nothing with the plans;
/// "Redeem a code" shows `checkout` and `code` in one tap; "Start free
/// trial" puts `confirmed` in checkout's place.
///
/// `--nuxie-machine-carry-stack` plays the machine suite's `carry-stack` in
/// its place: "Finish onboarding" opens its `welcome` cover, whose "See
/// family plans" fades `plans` in inside the cover's page. Plans, `checkout`
/// and `confirmed` are `move` rows that each use the `transferable` Progress
/// and Family: "Continue" moves checkout in, carrying the one Family (its
/// count of people, and the family's name once "Name your family" shows its
/// field) while the Progress bar's fill grows; checkout's "Back" carries
/// them home, and its "Start free trial" puts `confirmed` in its place,
/// carrying them again.
///
/// `--nuxie-machine-fade-stack-input` plays the machine suite's
/// `fade-stack-input` in its place: "Finish onboarding" opens its `paywall`
/// cover, which holds the "Email" field; "Have a promo code?" fades `promo`
/// in inside the cover's page, with its own "Promo code" field, whose
/// "Apply code" and "Cancel" fade it out, and which fades itself out 800
/// milliseconds after SPRING is typed in it; "Send as a gift" cuts to `gift`
/// with no fade, with its own "Recipient" field, whose "Done" cuts it away.
/// 800 milliseconds after ada@mossbank.com is typed in Email, `team`, a
/// see-through offer (a dim scrim and a card), fades in over the paywall,
/// once; its "Join" and "Not now" fade it out. "Join with a team invite"
/// pushes `promo` and then `team` in one tap. Each field is a platform
/// text field the screen reader finds by its label, placed only over the
/// page's top presentation, and each row's field sends its edits to its
/// own row.
///
/// `--nuxie-machine-reduce-motion on` (or `off`) tells the session the
/// person asked to reduce motion (or did not), standing in for the phone's
/// setting from the start, and the Darwin notifications
/// `dev.nuxie.machine.reduce-motion.on` and `.off` change it while the
/// Experience is shown ([`reduceMotionNotifications`]). Neither touches the
/// device's own setting.
@MainActor
public final class PrimerMachineHostViewController: UIViewController {
    /// The Darwin notifications that turn the window, with the appearance
    /// each one turns it to.
    public static let appearanceNotifications: [String: UIUserInterfaceStyle] = [
        "dev.nuxie.machine.appearance.dark": .dark,
        "dev.nuxie.machine.appearance.light": .light,
    ]
    /// The Darwin notifications that change the window's text size, with the
    /// size category each one sets: the default, the largest standard and
    /// the largest accessibility size.
    public static let textSizeNotifications: [String: UIContentSizeCategory] = Dictionary(
        uniqueKeysWithValues: [UIContentSizeCategory.large, .extraExtraExtraLarge, .accessibilityExtraExtraExtraLarge]
            .map { ("dev.nuxie.machine.text-size.\($0.rawValue)", $0) })
    /// The Darwin notifications that stand in for the person leaving the
    /// app and coming back, with whether each says she is here.
    public static let presenceNotifications: [String: Bool] = [
        "dev.nuxie.machine.presence.away": false,
        "dev.nuxie.machine.presence.back": true,
    ]
    /// The Darwin notifications that stand in for the phone's Reduce Motion
    /// setting while an Experience is shown, with whether each turns it on.
    public static let reduceMotionNotifications: [String: Bool] = [
        "dev.nuxie.machine.reduce-motion.on": true,
        "dev.nuxie.machine.reduce-motion.off": false,
    ]
    /// The host the notifications turn: the one on screen.
    private static weak var shown: PrimerMachineHostViewController?
    /// The window this host appeared in. Held here, since a cover takes the
    /// host's view out of its window while it is up.
    private weak var appearedIn: UIWindow?

    private let titleLabel = UILabel()
    private let bodyLabel = UILabel()
    private let finishButton = UIButton(configuration: .filled())
    private let planLabel = UILabel()
    private let recordLabel = UILabel()
    private var presenter: PrimerMachineSheetPresenter?
    private var safeArea: PrimerMachineSafeAreaWindow?

    /// Whether the paywall is presented as a cover.
    private static var presentsACover: Bool {
        ProcessInfo.processInfo.arguments.contains("--nuxie-machine-paywall-cover")
    }

    /// Whether the paywall is the `views-scroll` one shown as a sheet.
    private static var showsScrollSheet: Bool {
        ProcessInfo.processInfo.arguments.contains("--nuxie-machine-scroll-sheet")
    }

    /// Whether the plan is the machine suite's `router-sheet`.
    private static var showsRouterSheet: Bool {
        ProcessInfo.processInfo.arguments.contains("--nuxie-machine-router-sheet")
    }

    /// Whether the plan is the machine suite's `router-push`.
    private static var showsPushStack: Bool {
        ProcessInfo.processInfo.arguments.contains("--nuxie-machine-push-stack")
    }

    /// Whether the plan is the machine suite's `router-navigate`.
    private static var showsLinks: Bool {
        ProcessInfo.processInfo.arguments.contains("--nuxie-machine-navigate")
    }

    /// Whether the plan is the machine suite's `typing-sheet`.
    private static var showsTypingSheet: Bool {
        ProcessInfo.processInfo.arguments.contains("--nuxie-machine-typing-sheet")
    }

    /// Whether the plan is the machine suite's `fade-stack`.
    private static var showsFadeStack: Bool {
        ProcessInfo.processInfo.arguments.contains("--nuxie-machine-fade-stack")
    }

    /// Whether the plan is the machine suite's `move-stack`.
    private static var showsMoveStack: Bool {
        ProcessInfo.processInfo.arguments.contains("--nuxie-machine-move-stack")
    }

    /// Whether the plan is the machine suite's `carry-stack`.
    private static var showsCarryStack: Bool {
        ProcessInfo.processInfo.arguments.contains("--nuxie-machine-carry-stack")
    }

    /// Whether the plan is the machine suite's `fade-stack-input`.
    private static var showsRowInputs: Bool {
        ProcessInfo.processInfo.arguments.contains("--nuxie-machine-fade-stack-input")
    }

    /// Whether the plan is the machine suite's `swipe-card`.
    private static var showsSwipeCard: Bool {
        ProcessInfo.processInfo.arguments.contains("--nuxie-machine-swipe-card")
    }

    /// What `--nuxie-machine-reduce-motion` tells the session for Reduce
    /// Motion, `on` or `off`, if the host was launched with it.
    private static var launchReduceMotion: Bool? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "--nuxie-machine-reduce-motion"), at + 1 < arguments.count
        else { return nil }
        switch arguments[at + 1] {
        case "on": return true
        case "off": return false
        default: return nil
        }
    }

    /// Whether a presented sheet is turned to the medium detent once it is
    /// up (`--nuxie-machine-sheet-detent medium`).
    private static var turnsSheetsMedium: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "--nuxie-machine-sheet-detent"), at + 1 < arguments.count
        else { return false }
        return arguments[at + 1] == "medium"
    }
    /// Looks for a sheet up to turn, four times a second, while the app runs.
    private var detentTimer: Timer?
    /// The sheet last turned, so each is turned once.
    private weak var turnedSheet: UIViewController?

    public init() {
        super.init(nibName: nil, bundle: nil)
        title = "Stillwater"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        titleLabel.text = "You're all set"
        titleLabel.font = .preferredFont(forTextStyle: .largeTitle).withTraits(.traitBold)
        titleLabel.adjustsFontForContentSizeCategory = true
        bodyLabel.text = "Your evening reminder is on and your first session is ready."
        bodyLabel.font = .preferredFont(forTextStyle: .body)
        bodyLabel.textColor = .secondaryLabel
        bodyLabel.numberOfLines = 0

        finishButton.configuration?.title = "Finish onboarding"
        finishButton.configuration?.cornerStyle = .large
        finishButton.configuration?.buttonSize = .large
        finishButton.accessibilityIdentifier = "nuxie-machine-finish-onboarding"
        finishButton.addAction(UIAction { [weak self] _ in self?.finishOnboarding() }, for: .primaryActionTriggered)

        for (label, identifier) in [(planLabel, "nuxie-machine-plan"), (recordLabel, "nuxie-machine-record")] {
            label.font = .preferredFont(forTextStyle: .footnote)
            label.textColor = .secondaryLabel
            label.numberOfLines = 0
            label.accessibilityIdentifier = identifier
        }
        show(PrimerMachineSheetStatus(plan: nil, record: .notStarted))
        if Self.turnsSheetsMedium {
            detentTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.turnTheSheetMedium() }
            }
        }

        let lines = UIStackView(arrangedSubviews: [planLabel, recordLabel])
        lines.axis = .vertical
        lines.spacing = 4
        let stack = UIStackView(arrangedSubviews: [titleLabel, bodyLabel, finishButton, lines])
        stack.axis = .vertical
        stack.spacing = 16
        stack.setCustomSpacing(32, after: bodyLabel)
        stack.setCustomSpacing(28, after: finishButton)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let margins = view.layoutMarginsGuide
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
        ])
    }

    override public func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        if let appearance = Self.launchAppearance {
            view.window?.overrideUserInterfaceStyle = appearance
        }
        if let textSize = Self.launchTextSize {
            Self.set(textSize, on: view.window)
        }
        Self.listenForAppearance(turning: self)
        if safeArea == nil, let scene = view.window?.windowScene {
            safeArea = PrimerMachineSafeAreaWindow(windowScene: scene,
                                                  edge: { [weak self] in self?.presenter?.edge },
                                                  reducesMotion: { [weak self] in self?.presenter?.motionReduced })
        }
    }

    /// The paywall's sheet, once it is up and not moving, turned to the
    /// medium detent: its detents set to medium alone and that one chosen,
    /// as UIKit animates a change of detent.
    private func turnTheSheetMedium() {
        guard let segment = presentedViewController as? PrimerMachineSegmentController, segment.isSheet,
              segment !== turnedSheet, !segment.isBeingPresented, segment.transitionCoordinator == nil,
              let sheet = segment.sheetPresentationController else { return }
        turnedSheet = segment
        sheet.animateChanges {
            sheet.detents = [.medium()]
            sheet.selectedDetentIdentifier = .medium
        }
    }

    /// Turn the window `shown` appeared in when a test posts one of
    /// [`appearanceNotifications`], change its text size when it posts one
    /// of [`textSizeNotifications`], move the film clock, tell its
    /// presenter the person left or came back ([`presenceNotifications`]),
    /// or stand in for Reduce Motion ([`reduceMotionNotifications`]).
    /// Listens once per app run.
    private static var listening = false
    private static func listenForAppearance(turning host: PrimerMachineHostViewController) {
        shown = host
        host.appearedIn = host.view.window
        guard !listening else { return }
        listening = true
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let clockMoves = Array((FilmClock.launched?.moves ?? [:]).keys)
        let names = Array(appearanceNotifications.keys) + Array(textSizeNotifications.keys) + clockMoves
            + Array(presenceNotifications.keys) + Array(reduceMotionNotifications.keys)
        for name in names {
            CFNotificationCenterAddObserver(center, nil, { _, _, name, _, _ in
                guard let name else { return }
                let raw = name.rawValue as String
                Task { @MainActor in
                    let window = PrimerMachineHostViewController.shown?.appearedIn
                    if let style = PrimerMachineHostViewController.appearanceNotifications[raw] {
                        window?.overrideUserInterfaceStyle = style
                    } else if let textSize = PrimerMachineHostViewController.textSizeNotifications[raw] {
                        PrimerMachineHostViewController.set(textSize, on: window)
                    } else if let moment = FilmClock.launched?.moves[raw],
                              let presenter = PrimerMachineHostViewController.shown?.presenter {
                        FilmClock.move(presenter, to: moment)
                    } else if let here = PrimerMachineHostViewController.presenceNotifications[raw],
                              let presenter = PrimerMachineHostViewController.shown?.presenter {
                        await presenter.presence(here: here)
                    } else if let reduced = PrimerMachineHostViewController.reduceMotionNotifications[raw],
                              let presenter = PrimerMachineHostViewController.shown?.presenter {
                        presenter.reducesMotion = reduced
                    }
                }
            }, name as CFString, nil, .deliverImmediately)
        }
        // The presenter hears where the person is from its host, as the
        // SDK's lifecycle tells the Nux host: UIKit's background notice is
        // her leaving, told under a background task so it reaches the
        // session before the app is suspended, and its foreground notice is
        // her coming back.
        let notices = NotificationCenter.default
        notices.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                guard let presenter = PrimerMachineHostViewController.shown?.presenter else { return }
                let held = LeavingTask()
                Task { @MainActor in
                    await presenter.presence(here: false)
                    held.end()
                }
            }
        }
        notices.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                guard let presenter = PrimerMachineHostViewController.shown?.presenter else { return }
                Task { @MainActor in await presenter.presence(here: true) }
            }
        }
    }

    /// Set `window`'s text size to `category`, standing in for the person's
    /// setting: its trait override, which every view and presentation in it
    /// inherits. Needs iOS 17 or later.
    private static func set(_ category: UIContentSizeCategory, on window: UIWindow?) {
        guard #available(iOS 17.0, *) else { return }
        window?.traitOverrides.preferredContentSizeCategory = category
    }

    /// The text size `--nuxie-machine-text-size` names by its raw value, if
    /// any.
    private static var launchTextSize: UIContentSizeCategory? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "--nuxie-machine-text-size"), at + 1 < arguments.count
        else { return nil }
        let category = UIContentSizeCategory(rawValue: arguments[at + 1])
        return category == .unspecified ? nil : category
    }

    /// The appearance `--nuxie-machine-appearance` names, if any.
    private static var launchAppearance: UIUserInterfaceStyle? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "--nuxie-machine-appearance"), at + 1 < arguments.count
        else { return nil }
        switch arguments[at + 1] {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }

    private func finishOnboarding() {
        guard presenter == nil else { return }
        finishButton.isEnabled = false
        let presenter = PrimerMachineSheetPresenter(host: self) { [weak self] status in self?.show(status) }
        if let clock = FilmClock.launched {
            // Set before the start, so the record starts at the first time.
            presenter.clockAhead = clock.start - FilmClock.wallNow()
        }
        if let reduced = Self.launchReduceMotion {
            // Set before the start, so the first environment carries it.
            presenter.reducesMotion = reduced
        }
        self.presenter = presenter
        Task { @MainActor [weak self] in
            do {
                let plan: PrimerMachinePlanSource
                let named: String
                if Self.showsLinks {
                    plan = try PrimerMachineRouterSheetFixture.load(from: .main, folder: "router-navigate",
                                                                   files: ["main.pr", "pages.pr"])
                    named = "router-navigate"
                } else if Self.showsTypingSheet {
                    plan = try PrimerMachineTypingSheetFixture.load(from: .main)
                    named = PrimerMachineTypingSheetFixture.folder
                } else if Self.showsFadeStack {
                    plan = try PrimerMachineRouterSheetFixture.load(from: .main, folder: "fade-stack",
                                                                   files: ["main.pr", "pages.pr"])
                    named = "fade-stack"
                } else if Self.showsMoveStack {
                    plan = try PrimerMachineRouterSheetFixture.load(from: .main, folder: "move-stack",
                                                                   files: ["main.pr", "pages.pr"])
                    named = "move-stack"
                } else if Self.showsCarryStack {
                    plan = try PrimerMachineRouterSheetFixture.load(from: .main, folder: "carry-stack",
                                                                   files: ["main.pr", "pages.pr"])
                    named = "carry-stack"
                } else if Self.showsRowInputs {
                    plan = try PrimerMachineRouterSheetFixture.load(from: .main, folder: "fade-stack-input",
                                                                   files: ["main.pr", "pages.pr"])
                    named = "fade-stack-input"
                } else if Self.showsSwipeCard {
                    plan = try PrimerMachineRouterSheetFixture.load(from: .main, folder: "swipe-card",
                                                                   files: ["main.pr"])
                    named = "swipe-card"
                } else if Self.showsPushStack {
                    plan = try PrimerMachineRouterSheetFixture.load(from: .main, folder: "router-push",
                                                                   files: ["main.pr", "pages.pr"])
                    named = "router-push"
                } else if Self.showsRouterSheet {
                    plan = try PrimerMachineRouterSheetFixture.load(from: .main)
                    named = PrimerMachineRouterSheetFixture.folder
                } else if Self.showsScrollSheet {
                    plan = try PrimerMachineScrollSheetFixture.load(from: .main)
                    named = PrimerMachineScrollSheetFixture.folder
                } else {
                    plan = try PrimerMachineStillwaterFixture.load(from: .main, asCover: Self.presentsACover)
                    named = PrimerMachineStillwaterFixture.folder
                }
                let folder = try PrimerMachineFolder(named: named, in: .main)
                await presenter.start(plan: plan, store: PrimerMachineSlowStore(), bytes: folder.bytes,
                                      event: "onboarding_completed")
            } catch {
                self?.recordLabel.text = "Record: the fixture did not load (\(error))"
            }
        }
    }

    private func show(_ status: PrimerMachineSheetStatus) {
        planLabel.text = "Selected plan: \(status.plan ?? "none")"
        recordLabel.text = "Record: " + PrimerMachineSheetPresenter.describe(status.record)
    }
}

/// The film clock `--nuxie-machine-clock` names: times of day (`HH:MM`,
/// comma separated) on the day the app was launched, in UTC, or with `+Nd`
/// (`09:00+1d`) that many days later. The record starts at the first; each
/// later one is a move a test asks for with the Darwin notification
/// `dev.nuxie.machine.clock.<time as written>`.
struct FilmClock {
    private static let day: Int64 = 24 * 3_600_000

    /// The machine's clock when the record starts, in milliseconds since the
    /// Unix epoch.
    let start: Int64
    /// Each later time, by the notification that moves the clock to it.
    let moves: [String: Int64]

    /// The clock the launch arguments name, if any. Read once, so every
    /// time is on the same day.
    static let launched: FilmClock? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "--nuxie-machine-clock"), at + 1 < arguments.count else { return nil }
        let midnight = wallNow() / day * day
        let times = arguments[at + 1].split(separator: ",").map(String.init)
        let moments = times.compactMap { written -> Int64? in
            let halves = written.split(separator: "+", maxSplits: 1).map(String.init)
            var days: Int64 = 0
            if halves.count == 2 {
                guard halves[1].hasSuffix("d"), let count = Int64(halves[1].dropLast()) else { return nil }
                days = count
            }
            let parts = halves[0].split(separator: ":").compactMap { Int64($0) }
            guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return nil }
            return midnight + days * day + (parts[0] * 60 + parts[1]) * 60_000
        }
        guard moments.count == times.count, let start = moments.first else { return nil }
        let moves = Dictionary(zip(times.dropFirst().map { "dev.nuxie.machine.clock.\($0)" }, moments.dropFirst()),
                               uniquingKeysWith: { first, _ in first })
        return FilmClock(start: start, moves: moves)
    }()

    /// Milliseconds since the Unix epoch on the wall clock.
    static func wallNow() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
    }

    /// Move `presenter`'s clock to `moment`, if that is later than it reads
    /// now: the machine takes nothing earlier than its last step.
    @MainActor
    static func move(_ presenter: PrimerMachineSheetPresenter, to moment: Int64) {
        let ahead = moment - wallNow()
        guard ahead > presenter.clockAhead else { return }
        presenter.clockAhead = ahead
    }
}

/// A purchase that takes a moment, as a store's own sheet does: the
/// stand-in store's answer (a `Purchase` whose status is `failed`), given
/// four seconds after the call, so a person sees the paywall while it buys
/// and a check has time to keep a still and a reading of it. Every other
/// call, each `product` read among them, is answered at once, as the
/// stand-in answers it.
struct PrimerMachineSlowStore: PrimerMachineStore {
    private let answering = PrimerMachineStandInStore()

    /// The stand-in takes the call as the edge hands it over, so its order
    /// is the rows' order; only a purchase's or a restore's answer waits.
    func perform(_ call: PrimerMachineCall) -> Task<PrimerMachineReply, any Error> {
        let answer = answering.perform(call)
        guard call.externName == "purchase" || call.externName == "restore" else { return answer }
        return Task {
            try await Task.sleep(nanoseconds: 4_000_000_000)
            return try await answer.value
        }
    }
}

/// Stillwater as the staged host app bundles it under `stillwater/`: its
/// five program files, the plan's header, and the rows of the folder's
/// other files. The same files the machine's simulator suite uses. The
/// bundled `main.test.pr` is there for provenance only; `load` names the
/// program files, so it is never loaded.
enum PrimerMachineStillwaterFixture {
    /// The folder in the app bundle.
    static let folder = "stillwater"

    private struct Provenance: Decodable {
        struct Plan: Decodable {
            let root: String
            let app: String
            let experience: String
            let version: UInt32
        }
        let plan: Plan
    }

    struct Missing: Error, CustomStringConvertible {
        let name: String
        var description: String { "stillwater/\(name) is not in the app bundle" }
    }

    /// The end of the paywall's row of the stack as bundled, and as a
    /// cover, which has no swipe.
    static let sheetRoute = "close=close)  presentation=\"sheet\" swipe=\"close\"\n"
    static let coverRoute = "close=close)  presentation=\"cover\"\n"

    struct NoSheetRoute: Error, CustomStringConvertible {
        var description: String { "stillwater/main.pr does not have the paywall's route exactly once" }
    }

    /// Stillwater's files, or with `asCover` the same files with the
    /// paywall's row presenting a cover: only that row's presentation of
    /// `main.pr` changes, in memory. The bundled files are not touched.
    static func load(from bundle: Bundle, asCover: Bool = false) throws -> PrimerMachinePlanSource {
        func data(_ name: String) throws -> Data {
            let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
            guard let url = bundle.url(forResource: parts[0], withExtension: parts[1],
                                       subdirectory: folder) else { throw Missing(name: name) }
            return try Data(contentsOf: url)
        }
        let provenance = try JSONDecoder().decode(Provenance.self, from: data("provenance.json"))
        let files = try ["main.pr", "paywall.pr", "plan-card.pr", "screens.pr", "done.pr"].map { name in
            let text = String(decoding: try data(name), as: UTF8.self)
            let swapped = asCover && name == "main.pr" ? try Self.asCover(text) : text
            return PrimerMachineSourceFile(path: name, text: swapped)
        }
        let found = try PrimerMachineFolder(named: folder, in: bundle)
        return PrimerMachinePlanSource(files: files, assets: try found.assets(), drawings: try found.drawings(),
                                      root: provenance.plan.root,
                                      app: provenance.plan.app, experience: provenance.plan.experience,
                                      version: provenance.plan.version)
    }
}

extension PrimerMachineStillwaterFixture {
    /// `main` with the paywall's row presenting a cover.
    static func asCover(_ main: String) throws -> String {
        guard main.components(separatedBy: sheetRoute).count == 2 else { throw NoSheetRoute() }
        return main.replacingOccurrences(of: sheetRoute, with: coverRoute)
    }
}

/// The machine suite's `router-sheet` as the staged host app bundles it
/// under `router-sheet/`: its two program files and the plan's header, as
/// bundled. The bundled `main.test.pr` is there for provenance only.
enum PrimerMachineRouterSheetFixture {
    /// The folder in the app bundle.
    static let folder = "router-sheet"

    private struct Provenance: Decodable {
        struct Plan: Decodable {
            let root: String
            let app: String
            let experience: String
            let version: UInt32
        }
        let plan: Plan
    }

    struct Missing: Error, CustomStringConvertible {
        let folder: String
        let name: String
        var description: String { "\(folder)/\(name) is not in the app bundle" }
    }

    /// The plan of the router fixture in `folder` (`router-sheet` unless
    /// another is named), from its program `files` and its provenance.
    static func load(from bundle: Bundle, folder: String = PrimerMachineRouterSheetFixture.folder,
                     files programFiles: [String] = ["main.pr", "sheets.pr"]) throws -> PrimerMachinePlanSource {
        func data(_ name: String) throws -> Data {
            let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
            guard let url = bundle.url(forResource: parts[0], withExtension: parts[1],
                                       subdirectory: folder) else { throw Missing(folder: folder, name: name) }
            return try Data(contentsOf: url)
        }
        let provenance = try JSONDecoder().decode(Provenance.self, from: data("provenance.json"))
        let files = try programFiles.map { name in
            PrimerMachineSourceFile(path: name, text: String(decoding: try data(name), as: UTF8.self))
        }
        let found = try PrimerMachineFolder(named: folder, in: bundle)
        return PrimerMachinePlanSource(files: files, assets: try found.assets(), drawings: try found.drawings(),
                                      root: provenance.plan.root, app: provenance.plan.app,
                                      experience: provenance.plan.experience, version: provenance.plan.version)
    }
}

/// The machine suite's `typing-sheet` as the staged host app bundles it
/// under `typing-sheet/`: its two program files, `main.pr` and
/// `pages.pr`, and the plan's header, as bundled. The bundled
/// `main.test.pr` is there for provenance only.
enum PrimerMachineTypingSheetFixture {
    /// The folder in the app bundle.
    static let folder = "typing-sheet"

    static func load(from bundle: Bundle) throws -> PrimerMachinePlanSource {
        try PrimerMachineRouterSheetFixture.load(from: bundle, folder: folder, files: ["main.pr", "pages.pr"])
    }
}

/// The `views-scroll` paywall as the staged host app bundles it under
/// `views-scroll/`, changed in memory into a page that scrolls on a sheet.
/// The bundled files are not touched. As bundled, the paywall is a cover
/// whose page is a `scroll` filling it. Here:
///
/// - its route presents a sheet;
/// - the page is a `stack` the size of the sheet. Its first layer is a
///   `column` that holds a header 120 points tall, with the app's name,
///   and the same `scroll` below it, taking the rest (`flex=1`); everything
///   inside the `scroll` is as bundled, indented two steps. A drag that
///   starts on the header starts outside the `scroll`;
/// - its second layer is a button floating over the page, pinned near its
///   bottom right, that presses the paywall's `restore`. A drag that starts
///   on it starts over the `scroll`, though not inside it.
///
/// The rows of the folder's other files are as bundled.
enum PrimerMachineScrollSheetFixture {
    /// The folder in the app bundle.
    static let folder = "views-scroll"

    struct Missing: Error, CustomStringConvertible {
        let what: String
        var description: String { "views-scroll: \(what)" }
    }

    static let coverRoute = "close=close)  presentation=\"cover\"\n"
    static let sheetRoute = "close=close)  presentation=\"sheet\" swipe=\"close\"\n"
    static let page = "    scroll width=\"100%\" height=\"100%\" background-color=\"night\" id=\"page\""

    static func load(from bundle: Bundle) throws -> PrimerMachinePlanSource {
        func text(_ name: String) throws -> String {
            guard let url = bundle.url(forResource: name, withExtension: "nux", subdirectory: folder)
            else { throw Missing(what: "\(name).pr is not in the app bundle") }
            return String(decoding: try Data(contentsOf: url), as: UTF8.self)
        }
        let main = try text("main")
        guard main.components(separatedBy: coverRoute).count == 2 else {
            throw Missing(what: "main.pr does not have the paywall's route exactly once")
        }
        var lines = try text("paywall").components(separatedBy: "\n")
        guard let at = lines.firstIndex(of: page) else { throw Missing(what: "the paywall's page is not a scroll") }
        guard let end = lines.firstIndex(of: "component Reminder"),
              let last = lines[..<end].lastIndex(where: { !$0.isEmpty }), last > at
        else { throw Missing(what: "the paywall's Reminder does not follow its page") }
        for index in (at + 1)...last where !lines[index].isEmpty {
            lines[index] = "    " + lines[index]
        }
        lines.insert(contentsOf: [
            "      button height=52 padding=\"0 24\" right=24 bottom=48 border-radius=26 background-color=\"panel\""
                + " border-width=1 border-color=\"edge\" align-items=\"center\" justify-content=\"center\" press=restore"
                + " id=\"floating\"",
            "        text \"Restore\" class=RemindLabel",
        ], at: last + 1)
        lines.replaceSubrange(at...at, with: [
            "    stack width=\"100%\" height=\"100%\" background-color=\"night\" id=\"layers\"",
            "      column width=\"100%\" height=\"100%\" id=\"frame\"",
            "        column height=120 padding=\"0 24\" justify-content=\"center\" id=\"header\"",
            "          text \"Quietly\" color=\"ink\" font-size=\"1.25rem\" font-weight=700 id=\"heading\"",
            "        scroll width=\"100%\" flex=1 id=\"page\"",
        ])
        return PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: main.replacingOccurrences(of: coverRoute,
                                                                                            with: sheetRoute)),
                    PrimerMachineSourceFile(path: "paywall.pr", text: lines.joined(separator: "\n")),
                    PrimerMachineSourceFile(path: "plan-card.pr", text: try text("plan-card"))],
            assets: try PrimerMachineFolder(named: folder, in: bundle).assets(),
            drawings: try PrimerMachineFolder(named: folder, in: bundle).drawings(), root: "main", app: "app",
            experience: "quietly", version: 1)
    }
}

/// UIKit's safe-area insets for the whole screen, shown to a UI test: a
/// window over the scene, above the app's own and its cover, that takes no
/// touches and draws nothing. Its one element, `nuxie-machine-safe-area`,
/// is labeled with the window's `safeAreaInsets` as `top right bottom left`
/// in points, read again whenever they change (a rotation, the status bar).
/// Beside it, `nuxie-machine-surface` is labeled with the presented
/// Screen's surface as the app sees it ([`PrimerMachineSurfaceFacts`]):
/// `bounds W H drawable W H scale S drawn W H`, then `view T R B L W H`
/// (the safe-area insets UIKit gives the Screen's view, and the view's
/// size, which a sheet drawn smaller keeps), then `place T R B L W H`
/// once it has a place (the insets and size the session is told). And
/// `nuxie-machine-places` is labeled with every place the session took, in
/// order, from the edge's log (`edge`): `T R B L W H` each, `; ` between, or
/// `none`. `nuxie-machine-environments` is labeled the same way with every
/// environment the session took, `light 17.0` or `dark 23.0` each, with
/// ` reduced` after it when it said to reduce motion, and
/// `nuxie-machine-presences` with every presence, `here` or `away`.
/// `nuxie-machine-segment` is labeled with the top segment, the native
/// presentation on top: `segment X Y W H` (its view's frame in its window),
/// `insets T R B L` (the safe-area insets UIKit gives its view), `pages N`,
/// for a sheet `detent ID height H` (the detent UIKit has it at, and the
/// height that detent resolves to, or `none` for medium and large), then
/// `place T R B L W H` once its page on top has a place; or `none`.
/// `nuxie-machine-fields` is labeled with the top segment's island fields,
/// `LABEL X Y W H` each in the window, `; ` between, or `none`.
/// `nuxie-machine-row-steps` is labeled with every call of a step inside a
/// page, in order, from the edge's log: `phase <instance> <phase> held` or
/// `phase <instance> <phase> unheld`, `began <instance>`, `ended <instance>`
/// or `ended <instance> watchdog`, `between <from> <to>` and `ended between
/// <from> <to>` or `ended between <from> <to> watchdog` for a step between
/// two rows, `begun <instance>` once the session is told that step began
/// for that row, `refused <instance>` for a begin the engine refused,
/// `asleep <instance>`, `awake <instance>` and `left <instance>`, `; `
/// between, or `none`. And `nuxie-machine-reduce-motion` is labeled `on`
/// or `off`, as the session is told it: the stand-in a test set, else the
/// system's Reduce Motion setting, which the host reads only to show it
/// here.
/// `nuxie-machine-keyboard` is labeled `hides N`: how many times UIKit has
/// said the keyboard will hide since launch, so a UI test can tell the
/// keyboard moving from one field to another from it going down and up.
/// `nuxie-machine-keyboard-row-steps` is labeled `hide N: ` and then the
/// row steps the edge had logged as the keyboard last said it will hide,
/// read from the edge's log at once, as `nuxie-machine-row-steps` lists
/// them; or `none`. A step's leaving lasts many frames, so a UI test can
/// tell the keyboard going as a row begins to leave from it going once the
/// row has left.
/// `nuxie-machine-marked` is labeled `marked <text>` with the focused
/// field's marked text, as UIKit's `markedTextRange` holds it, or `marked
/// none` when no field is focused or nothing in it is marked.
/// `nuxie-machine-process` is labeled with the app's process id and
/// `nuxie-machine-scene` with this window's scene's session id, so a UI
/// test can tell that a link opened into the app it already showed, not a
/// relaunched app or a new scene.
/// All are read four times a second, so a UI test can tell a frame the app drew
/// wrong from a screenshot taken wrong, and see each place and environment
/// told.
@MainActor
final class PrimerMachineSafeAreaWindow: UIWindow {
    init(windowScene: UIWindowScene, edge: @escaping @MainActor () -> PrimerMachineEdge? = { nil },
         reducesMotion: @escaping @MainActor () -> Bool? = { nil }) {
        super.init(windowScene: windowScene)
        windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        rootViewController = Reader(scene: windowScene.session.persistentIdentifier, edge: edge,
                                    reducesMotion: reducesMotion)
        isHidden = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Every touch goes through to the app's own window.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }

    /// The view controller whose view's label reads the window's insets. It
    /// leaves the status bar and the orientations to the app's own.
    private final class Reader: UIViewController {
        private let label = UILabel()
        private let surfaceLabel = UILabel()
        private let placesLabel = UILabel()
        private let environmentsLabel = UILabel()
        private let presencesLabel = UILabel()
        private let segmentLabel = UILabel()
        private let fieldsLabel = UILabel()
        private let rowStepsLabel = UILabel()
        private let reduceMotionLabel = UILabel()
        private let keyboardLabel = UILabel()
        /// How many times UIKit said the keyboard will hide.
        private var keyboardHides = 0
        private let keyboardStepsLabel = UILabel()
        private let markedLabel = UILabel()
        private let processLabel = UILabel()
        private let sceneLabel = UILabel()
        private let scene: String
        private let edge: @MainActor () -> PrimerMachineEdge?
        /// Whether the session is told to reduce motion, as the presenter
        /// tells it; none with no presenter, when the system's setting is
        /// shown.
        private let reducesMotion: @MainActor () -> Bool?
        /// Kept for the app's run, as the window is; it holds this weakly.
        private var timer: Timer?

        init(scene: String, edge: @escaping @MainActor () -> PrimerMachineEdge?,
             reducesMotion: @escaping @MainActor () -> Bool?) {
            self.scene = scene
            self.edge = edge
            self.reducesMotion = reducesMotion
            super.init(nibName: nil, bundle: nil)
        }

        /// `on` or `off`, as the session is told Reduce Motion, else as the
        /// system's setting is.
        private var reduceMotionWord: String {
            (reducesMotion() ?? UIAccessibility.isReduceMotionEnabled) ? "on" : "off"
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func loadView() {
            let view = UIView()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            label.textColor = .clear
            label.font = .systemFont(ofSize: 1)
            label.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
            label.isAccessibilityElement = true
            label.accessibilityIdentifier = "nuxie-machine-safe-area"
            view.addSubview(label)
            surfaceLabel.textColor = .clear
            surfaceLabel.font = .systemFont(ofSize: 1)
            surfaceLabel.frame = CGRect(x: 1, y: 0, width: 1, height: 1)
            surfaceLabel.isAccessibilityElement = true
            surfaceLabel.accessibilityIdentifier = "nuxie-machine-surface"
            surfaceLabel.accessibilityLabel = "no Screen"
            view.addSubview(surfaceLabel)
            placesLabel.textColor = .clear
            placesLabel.font = .systemFont(ofSize: 1)
            placesLabel.frame = CGRect(x: 2, y: 0, width: 1, height: 1)
            placesLabel.isAccessibilityElement = true
            placesLabel.accessibilityIdentifier = "nuxie-machine-places"
            placesLabel.accessibilityLabel = "none"
            view.addSubview(placesLabel)
            environmentsLabel.textColor = .clear
            environmentsLabel.font = .systemFont(ofSize: 1)
            environmentsLabel.frame = CGRect(x: 3, y: 0, width: 1, height: 1)
            environmentsLabel.isAccessibilityElement = true
            environmentsLabel.accessibilityIdentifier = "nuxie-machine-environments"
            environmentsLabel.accessibilityLabel = "none"
            view.addSubview(environmentsLabel)
            presencesLabel.textColor = .clear
            presencesLabel.font = .systemFont(ofSize: 1)
            presencesLabel.frame = CGRect(x: 4, y: 0, width: 1, height: 1)
            presencesLabel.isAccessibilityElement = true
            presencesLabel.accessibilityIdentifier = "nuxie-machine-presences"
            presencesLabel.accessibilityLabel = "none"
            view.addSubview(presencesLabel)
            segmentLabel.textColor = .clear
            segmentLabel.font = .systemFont(ofSize: 1)
            segmentLabel.frame = CGRect(x: 5, y: 0, width: 1, height: 1)
            segmentLabel.isAccessibilityElement = true
            segmentLabel.accessibilityIdentifier = "nuxie-machine-segment"
            segmentLabel.accessibilityLabel = "none"
            view.addSubview(segmentLabel)
            fieldsLabel.textColor = .clear
            fieldsLabel.font = .systemFont(ofSize: 1)
            fieldsLabel.frame = CGRect(x: 6, y: 0, width: 1, height: 1)
            fieldsLabel.isAccessibilityElement = true
            fieldsLabel.accessibilityIdentifier = "nuxie-machine-fields"
            fieldsLabel.accessibilityLabel = "none"
            view.addSubview(fieldsLabel)
            rowStepsLabel.textColor = .clear
            rowStepsLabel.font = .systemFont(ofSize: 1)
            rowStepsLabel.frame = CGRect(x: 7, y: 0, width: 1, height: 1)
            rowStepsLabel.isAccessibilityElement = true
            rowStepsLabel.accessibilityIdentifier = "nuxie-machine-row-steps"
            rowStepsLabel.accessibilityLabel = "none"
            view.addSubview(rowStepsLabel)
            reduceMotionLabel.textColor = .clear
            reduceMotionLabel.font = .systemFont(ofSize: 1)
            reduceMotionLabel.frame = CGRect(x: 8, y: 0, width: 1, height: 1)
            reduceMotionLabel.isAccessibilityElement = true
            reduceMotionLabel.accessibilityIdentifier = "nuxie-machine-reduce-motion"
            reduceMotionLabel.accessibilityLabel = reduceMotionWord
            view.addSubview(reduceMotionLabel)
            keyboardLabel.textColor = .clear
            keyboardLabel.font = .systemFont(ofSize: 1)
            keyboardLabel.frame = CGRect(x: 9, y: 0, width: 1, height: 1)
            keyboardLabel.isAccessibilityElement = true
            keyboardLabel.accessibilityIdentifier = "nuxie-machine-keyboard"
            keyboardLabel.accessibilityLabel = "hides 0"
            view.addSubview(keyboardLabel)
            keyboardStepsLabel.textColor = .clear
            keyboardStepsLabel.font = .systemFont(ofSize: 1)
            keyboardStepsLabel.frame = CGRect(x: 13, y: 0, width: 1, height: 1)
            keyboardStepsLabel.isAccessibilityElement = true
            keyboardStepsLabel.accessibilityIdentifier = "nuxie-machine-keyboard-row-steps"
            keyboardStepsLabel.accessibilityLabel = "none"
            view.addSubview(keyboardStepsLabel)
            markedLabel.textColor = .clear
            markedLabel.font = .systemFont(ofSize: 1)
            markedLabel.frame = CGRect(x: 12, y: 0, width: 1, height: 1)
            markedLabel.isAccessibilityElement = true
            markedLabel.accessibilityIdentifier = "nuxie-machine-marked"
            markedLabel.accessibilityLabel = "marked none"
            view.addSubview(markedLabel)
            for (at, probe, identifier, value) in [
                (10, processLabel, "nuxie-machine-process", String(ProcessInfo.processInfo.processIdentifier)),
                (11, sceneLabel, "nuxie-machine-scene", scene),
            ] {
                probe.textColor = .clear
                probe.font = .systemFont(ofSize: 1)
                probe.frame = CGRect(x: CGFloat(at), y: 0, width: 1, height: 1)
                probe.isAccessibilityElement = true
                probe.accessibilityIdentifier = identifier
                probe.accessibilityLabel = value
                view.addSubview(probe)
            }
            self.view = view
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide),
                                                   name: UIResponder.keyboardWillHideNotification, object: nil)
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.readSurface()
                    self.readSegment()
                    self.readPlaces()
                    self.readMarked()
                    self.reduceMotionLabel.accessibilityLabel = self.reduceMotionWord
                }
            }
        }

        @objc private func keyboardWillHide() {
            keyboardHides += 1
            keyboardLabel.accessibilityLabel = "hides \(keyboardHides)"
            guard let edge = edge() else { return }
            let hide = keyboardHides
            Task { @MainActor [weak self] in
                let log = await edge.log
                self?.keyboardStepsLabel.accessibilityLabel = "hide \(hide): " + Self.rowSteps(log)
            }
        }

        /// The focused field's marked text, as UIKit holds it, from any of
        /// the scene's windows.
        private func readMarked() {
            let windows = view.window?.windowScene?.windows ?? []
            let field = windows.lazy.compactMap { Self.focusedField(in: $0) }.first
            let marked = field.flatMap { field in field.markedTextRange.flatMap { field.text(in: $0) } }
            markedLabel.accessibilityLabel = "marked " + (marked ?? "none")
        }

        private static func focusedField(in view: UIView) -> UITextField? {
            if let field = view as? UITextField, field.isFirstResponder { return field }
            for subview in view.subviews {
                if let field = focusedField(in: subview) { return field }
            }
            return nil
        }

        /// The presented Screen's surface, from the first Screen presented
        /// in any of the scene's other windows.
        private func readSurface() {
            guard let screen = Self.presentedScreen(in: view.window?.windowScene) else {
                surfaceLabel.accessibilityLabel = "no Screen"
                return
            }
            let facts = screen.surfaceFacts
            let drawn = facts.drawn ?? .zero
            let insets = screen.viewIfLoaded?.safeAreaInsets ?? .zero
            let size = screen.viewIfLoaded?.bounds.size ?? .zero
            let numbers = [facts.bounds.width, facts.bounds.height, facts.drawableSize.width,
                           facts.drawableSize.height, facts.contentsScale, drawn.width, drawn.height]
                .map { "\(Double($0))" }
            let viewInsets = " view " + [insets.top, insets.right, insets.bottom, insets.left, size.width, size.height]
                .map { "\(Double($0))" }.joined(separator: " ")
            let place = facts.place.map {
                " place " + [$0.top, $0.right, $0.bottom, $0.left, $0.width, $0.height].map { "\($0)" }
                    .joined(separator: " ")
            } ?? ""
            surfaceLabel.accessibilityLabel = "bounds \(numbers[0]) \(numbers[1]) drawable \(numbers[2]) \(numbers[3]) "
                + "scale \(numbers[4]) drawn \(numbers[5]) \(numbers[6])" + viewInsets + place
        }

        /// The top segment: the last native presentation in any of the
        /// scene's other windows, its frame and insets as UIKit gives them,
        /// and the place its page on top is told.
        private func readSegment() {
            var top: PrimerMachineSegmentController?
            for window in view.window?.windowScene?.windows ?? [] where !(window is PrimerMachineSafeAreaWindow) {
                var controller = window.rootViewController
                while let next = controller?.presentedViewController {
                    if let segment = next as? PrimerMachineSegmentController { top = segment }
                    controller = next
                }
            }
            guard let segment = top, let shown = segment.viewIfLoaded else {
                segmentLabel.accessibilityLabel = "none"
                fieldsLabel.accessibilityLabel = "none"
                return
            }
            fieldsLabel.accessibilityLabel = Self.fields(in: shown)
            func words(_ numbers: [CGFloat]) -> String { numbers.map { "\(Double($0))" }.joined(separator: " ") }
            let frame = shown.convert(shown.bounds, to: nil)
            let insets = shown.safeAreaInsets
            var text = "segment " + words([frame.minX, frame.minY, frame.width, frame.height])
                + " insets " + words([insets.top, insets.right, insets.bottom, insets.left])
                + " pages \(segment.pages.count)"
            if let resting = segment.restingDetent {
                text += " detent \(resting.identifier) height " + (resting.height.map { "\(Double($0))" } ?? "none")
            }
            if let page = segment.pages.last, page === segment.topViewController, let place = page.place {
                text += " place " + [place.top, place.right, place.bottom, place.left, place.width, place.height]
                    .map { "\($0)" }.joined(separator: " ")
            }
            segmentLabel.accessibilityLabel = text
        }

        /// Each island field in `view`'s tree, as `LABEL X Y W H` (its
        /// bounds in its window, which a turn or a scale above it moves),
        /// `; ` between, or `none`: where UIKit has the field itself, not
        /// the line of text the screen reader reports for it.
        private static func fields(in view: UIView) -> String {
            var found: [String] = []
            func walk(_ view: UIView) {
                if let field = view as? PrimerMachineIslandField {
                    let frame = field.convert(field.bounds, to: nil)
                    found.append("\(field.accessibilityLabel ?? "") " + [frame.minX, frame.minY, frame.width,
                                                                           frame.height].map { "\(Double($0))" }
                        .joined(separator: " "))
                }
                view.subviews.forEach(walk)
            }
            walk(view)
            return found.isEmpty ? "none" : found.joined(separator: "; ")
        }

        /// Every place, environment and presence the session took, from
        /// the edge's log. Kept as they were once the edge is let go of.
        private func readPlaces() {
            guard let edge = edge() else { return }
            Task { @MainActor [weak self] in
                let log = await edge.log
                let told = log.compactMap { entry -> PrimerMachineScreenPlace? in
                    if case .place(_, let place) = entry { return place }
                    return nil
                }
                self?.placesLabel.accessibilityLabel = told.isEmpty ? "none" : told.map { place in
                    [place.top, place.right, place.bottom, place.left, place.width, place.height]
                        .map { "\($0)" }.joined(separator: " ")
                }.joined(separator: "; ")
                let environments = log.compactMap { entry -> String? in
                    guard case .environment(let environment) = entry else { return nil }
                    return "\(environment.dark ? "dark" : "light") \(environment.textSize)"
                        + (environment.reduceMotion ? " reduced" : "")
                }
                self?.environmentsLabel.accessibilityLabel = environments.isEmpty
                    ? "none" : environments.joined(separator: "; ")
                let presences = log.compactMap { entry -> String? in
                    guard case .presence(let here) = entry else { return nil }
                    return here ? "here" : "away"
                }
                self?.presencesLabel.accessibilityLabel = presences.isEmpty ? "none" : presences.joined(separator: "; ")
                self?.rowStepsLabel.accessibilityLabel = Self.rowSteps(log)
            }
        }

        /// Every call of a step inside a page in `log`, in order, as
        /// `nuxie-machine-row-steps` lists them, or `none`.
        private static func rowSteps(_ log: [PrimerMachineEdgeEntry]) -> String {
            let steps = log.compactMap { entry -> String? in
                switch entry {
                case .rowPhase(let row, let phase, let held):
                    return "phase \(row.instance) \(phase) \(held ? "held" : "unheld")"
                case .rowStepBegan(let row):
                    return "began \(row.instance)"
                case .rowStepEnded(let row, let watchdog):
                    return "ended \(row.instance)" + (watchdog ? " watchdog" : "")
                case .rowStepBetweenBegan(let from, let to):
                    return "between \(from.instance) \(to.instance)"
                case .rowBegun(let row):
                    return "begun \(row.instance)"
                case .rowStepBetweenEnded(let from, let to, let watchdog):
                    return "ended between \(from.instance) \(to.instance)" + (watchdog ? " watchdog" : "")
                case .rowStepRefused(let row):
                    return "refused \(row.instance)"
                case .rowAsleep(let row, let asleep):
                    return "\(asleep ? "asleep" : "awake") \(row.instance)"
                case .rowLeft(let row):
                    return "left \(row.instance)"
                default:
                    return nil
                }
            }
            return steps.isEmpty ? "none" : steps.joined(separator: "; ")
        }

        private static func presentedScreen(in scene: UIWindowScene?) -> PrimerMachineScreenViewController? {
            for window in scene?.windows ?? [] where !(window is PrimerMachineSafeAreaWindow) {
                var controller = window.rootViewController
                while let next = controller?.presentedViewController {
                    if let segment = next as? PrimerMachineSegmentController,
                       let screen = segment.topViewController as? PrimerMachineScreenViewController { return screen }
                    controller = next
                }
            }
            return nil
        }

        override func viewSafeAreaInsetsDidChange() {
            super.viewSafeAreaInsetsDidChange()
            read()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            read()
        }

        private func read() {
            let insets = view.window?.safeAreaInsets ?? .zero
            let words = [insets.top, insets.right, insets.bottom, insets.left].map { "\(Double($0))" }
            label.accessibilityLabel = words.joined(separator: " ")
        }
    }
}

/// A background task held while the host tells its presenter the person
/// left, so UIKit lets the app finish that call before it is suspended, as
/// the Nux device holds one while it tells and posts her leaving. Ended
/// once: when the call is done, or when UIKit says the time is up.
@MainActor
private final class LeavingTask {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "nuxie.machine.host.presence") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

private extension UIFont {
    func withTraits(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        guard let descriptor = fontDescriptor.withSymbolicTraits(traits) else { return self }
        return UIFont(descriptor: descriptor, size: 0)
    }
}
