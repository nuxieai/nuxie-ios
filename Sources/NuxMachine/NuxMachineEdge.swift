#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation
import NuxEngine
import os
import UIKit

/// Why the edge tells its owner a dismissal.
package enum NuxMachineEdgeDismissal: Equatable, Sendable {
    /// The machine's `dismiss` row, with its reason or none.
    case machine(reason: String?)
    /// The edge stopped on a fault.
    case fault(NuxMachineEdgeFault)
}

/// One presentation's identity, which the session never gives again: the
/// Journey that presented it (the session's count of Journeys started) and
/// its instance (which the record numbers afresh and never reuses). Two
/// Journeys can present the same instance number; the Journey tells them
/// apart.
package struct NuxMachineShown: Hashable, Sendable {
    package let journey: UInt64
    package let instance: UInt64

    package init(journey: UInt64, instance: UInt64) {
        self.journey = journey
        self.instance = instance
    }
}

/// Resolved system status bar and home indicator appearance for a presented
/// screen, matching `NuxMachineSystemBars` in `nux_machine.h`.
package struct NuxMachineSystemBars: Equatable, Sendable {
    /// `true` => white/light ink (`.lightContent`); `false` => dark ink (`.darkContent`).
    package let statusLightInk: Bool
    /// `true` => status bar shown; `false` => status bar hidden.
    package let statusVisible: Bool
    /// `true` => white/light pill ink; `false` => dark ink (unused on iOS where
    /// UIKit adapts Home Indicator contrast dynamically).
    package let homeLightInk: Bool
    /// `true` => `prefersHomeIndicatorAutoHidden = true`.
    package let homeAutoHide: Bool

    package init(
        statusLightInk: Bool,
        statusVisible: Bool = true,
        homeLightInk: Bool = false,
        homeAutoHide: Bool = false
    ) {
        self.statusLightInk = statusLightInk
        self.statusVisible = statusVisible
        self.homeLightInk = homeLightInk
        self.homeAutoHide = homeAutoHide
    }
}

/// One presentation of what is shown: its identity, its route, how the
/// route is presented, the native page it is drawn in, the heights a sheet
/// may rest at, what a swipe down on a sheet does now, and what a swipe
/// back from the edge on a pushed page does now.
package struct NuxMachinePresented: Equatable, Sendable {
    package let shown: NuxMachineShown
    package let route: String
    package let presentation: NuxMachinePresentation
    /// The heights the presentation may rest at, in the order its row of
    /// the router's table writes them. None when the row writes none, and
    /// for every presentation of a plan with `routes`.
    package let detents: [NuxMachineDetent]
    /// What a swipe down on the sheet does now, as the machine answers it
    /// (`nux_machine_swipe_would`), read with what is shown after every
    /// delivery and every round. `nil` for anything that is not a sheet.
    package let swipeDown: NuxMachineSwipeWould?
    /// What a swipe back from the edge on the page does now, as the machine
    /// answers it (`nux_machine_swipe_would` with the back gesture), read
    /// with what is shown after every delivery and every round. `nil` for
    /// anything not shown as a push: a sheet, a cover, and the first page
    /// of the Experience, which arrives as a cover.
    package let swipeBack: NuxMachineSwipeWould?
    /// The native page the presentation is drawn in, by its bottom entry,
    /// as the session names it (`nux_machine_scene_native_page`): the
    /// presentation itself for a page's own bottom entry, which the platform
    /// presents, and the page beneath for a row drawn inside it.
    package let page: NuxMachineShown
    /// Resolved status bar and home indicator appearance for this presentation
    /// (`nux_machine_scene_system_bars`), or `nil` when unavailable.
    package let systemBars: NuxMachineSystemBars?
    /// The surface clear/canvas color (`nux_machine_scene_canvas`) in ARGB, or
    /// `0` when transparent / unspecified.
    package let canvas: UInt32

    package init(shown: NuxMachineShown, route: String, presentation: NuxMachinePresentation,
                 detents: [NuxMachineDetent] = [], swipeDown: NuxMachineSwipeWould? = nil,
                 swipeBack: NuxMachineSwipeWould? = nil, page: NuxMachineShown? = nil,
                 systemBars: NuxMachineSystemBars? = nil, canvas: UInt32 = 0) {
        self.shown = shown
        self.route = route
        self.presentation = presentation
        self.detents = detents
        self.swipeDown = swipeDown
        self.swipeBack = swipeBack
        self.page = page ?? shown
        self.systemBars = systemBars
        self.canvas = canvas
    }

    /// Whether the presentation is a native page's own bottom entry.
    package var isPage: Bool { page == shown }
}

/// What came of a swipe the edge was asked to deliver.
package enum NuxMachineSwipeDid: Equatable, Sendable {
    /// It was delivered, and this is what the machine did with it, which
    /// can differ from what the presentation's `swipeDown` or `swipeBack`
    /// last said.
    case delivered(NuxMachineSwipeWould)
    /// The edge no longer holds the presentation: nothing was delivered.
    case dropped
    /// Nothing was delivered: the edge had stopped or closed, or the
    /// session refused the swipe, which stopped it.
    case stopped
}

/// What came of an edit the edge was asked to send ([`NuxMachineEdge.control`]).
package enum NuxMachineControlDid: Equatable, Sendable {
    /// It was sent to the machine, and the rows it left were applied.
    case delivered
    /// The session no longer shows the presentation (a row popped from its
    /// page among them), or the field is no island of it: nothing was sent.
    case dropped
    /// Nothing was sent: the edge had stopped or closed, or the session
    /// refused the edit, which stopped it.
    case stopped
}

/// Which of a person's acts in a platform control an edit was, as the
/// log records it: never its text.
package enum NuxMachineControlEvent: Equatable, Sendable {
    case change
    case submit
    case press
    case toggle
    case slide
    case select
    case blur
}

/// Whether a presentation's fields may take the keyboard's focus, as a
/// frame leaves it: the edge's one answer ([`NuxMachineEdge.focus(in:)`]),
/// carried on each island's read. Every way a field takes the focus reads
/// it ([`NuxMachineIslandField.canBecomeFirstResponder`],
/// [`NuxMachineIslandField.take(_:)`]). Only the top presentation of a
/// native page has islands, so a field whose presentation is covered by a
/// row, or is a row leaving, is not read at all: the frame takes it away,
/// and the keyboard with it.
package enum NuxMachineFieldFocus: Equatable, Sendable {
    /// The fields may take the focus and keep it: their page is at rest.
    case open
    /// The fields keep a focus one of them has and take none: a step plays
    /// inside their page, so a page mid-step focuses nothing.
    case kept
}

/// One platform island of a presentation, read after its last step in a frame:
/// the presentation it belongs to, whether that presentation's fields may hold
/// the focus, the control it is, where its box sits and the clips over it,
/// its text-field look/text (for `.input`), or its live control state (for
/// `.button`, `.toggle`, `.slider`, `.select`).
package struct NuxMachineIslandRead: Equatable, Sendable {
    /// Empty text-field look placeholder used for non-input platform controls.
    package static let emptyLook = NuxieNativeTextFieldLook(
        renderRevision: 0, fontAsset: UInt32.max, fontFromHost: false, fontSize: 0,
        hasWeight: false, weight: 0, letterSpacing: 0, color: 0, hasPlaceholder: false,
        placeholderColor: 0, align: 0, obscured: false, maxCharacters: 0, disabled: false,
        valueLength: 0, placeholderLength: 0
    )

    /// The presentation the island belongs to: the native page's bottom
    /// entry, or a row drawn inside the page. Its control events go to it
    /// ([`NuxMachineEdge.control`]).
    package let shown: NuxMachineShown
    /// Whether the fields of `shown` may hold the focus after this frame
    /// ([`NuxMachineEdge.focus(in:)`]).
    package let focus: NuxMachineFieldFocus
    package let island: NuxMachineIsland
    package let frame: NuxieNativeIslandFrame
    package let look: NuxieNativeTextFieldLook
    package let text: String
    package let placeholder: String?
    /// Live evaluated state for `.button`, `.toggle`, `.slider`, and `.select`
    /// platform controls; `nil` for `.input`.
    package let state: NuxMachineIslandState?

    package init(shown: NuxMachineShown, focus: NuxMachineFieldFocus, island: NuxMachineIsland,
                 frame: NuxieNativeIslandFrame, look: NuxieNativeTextFieldLook, text: String, placeholder: String?,
                 state: NuxMachineIslandState? = nil) {
        self.shown = shown
        self.focus = focus
        self.island = island
        self.frame = frame
        self.look = look
        self.text = text
        self.placeholder = placeholder
        self.state = state
    }

    package init(shown: NuxMachineShown, focus: NuxMachineFieldFocus, island: NuxMachineIsland,
                 frame: NuxieNativeIslandFrame, state: NuxMachineIslandState) {
        self.shown = shown
        self.focus = focus
        self.island = island
        self.frame = frame
        self.look = Self.emptyLook
        self.text = ""
        self.placeholder = state.placeholder
        self.state = state
    }
}

/// One custom engine-drawn `input` (`appearance="custom"`), read after the
/// last step of a frame: its box/field/placeholder addresses, placement frame,
/// text-field look, live UTF-16 editing state, and text.
package struct NuxMachineDrawnFieldRead: Equatable, Sendable {
    package let shown: NuxMachineShown
    package let focus: NuxMachineFieldFocus
    package let field: NuxMachineDrawnFieldDescriptor
    package let frame: NuxieNativeIslandFrame
    package let look: NuxieNativeTextFieldLook
    package let state: NuxieNativeTextInputState
    package let text: String
    package let placeholder: String?

    package init(
        shown: NuxMachineShown,
        focus: NuxMachineFieldFocus,
        field: NuxMachineDrawnFieldDescriptor,
        frame: NuxieNativeIslandFrame,
        look: NuxieNativeTextFieldLook,
        state: NuxieNativeTextInputState,
        text: String,
        placeholder: String?
    ) {
        self.shown = shown
        self.focus = focus
        self.field = field
        self.frame = frame
        self.look = look
        self.state = state
        self.text = text
        self.placeholder = placeholder
    }
}

/// A row the edge tells its owner, as the edge applied it.
package enum NuxMachineHostRow: Equatable, Sendable {
    /// The machine's `dismiss`, with its reason or none, told when the
    /// delivery closed a presentation the owner was shown. What is shown is
    /// the report's stack; this row says why it changed.
    case dismiss(reason: String?)
    /// The record asks for a `wake` at this moment, or at none.
    case wakeAt(Int64?)
    /// The record ended normally: finished or exited.
    case end(NuxMachineEnding)
    /// Where the files the shown pages need stand, told when it changes
    /// ([`NuxMachineAssets`]).
    case assets(NuxMachineAssets)
    /// Navigation crossed onto a hosted `surface="web"` route; the host opens
    /// the web surface session while keeping the native stack mounted underneath.
    case openWebSurface(NuxMachineOpenWebSurface)
}

/// Where the folder's files that the shown pages draw stand, by path: what
/// the loading and recovery screens show.
package enum NuxMachineAssets: Equatable, Sendable {
    /// A page is held for these paths, whose bytes have not arrived.
    case waiting([String])
    /// Every file is in, and no page is held.
    case ready
    /// A page is held, and these paths failed; the rest are kept or still
    /// coming.
    case failed([NuxMachineAssetFailure])
}

/// One file the byte source could not give, and why.
package struct NuxMachineAssetFailure: Equatable, Sendable {
    /// Its path in the folder (`assets/hero.png`).
    package let path: String
    package let reason: ExperienceShellRecoveryReason

    package init(path: String, reason: ExperienceShellRecoveryReason) {
        self.path = path
        self.reason = reason
    }
}

/// What one delivery tells the edge's owner, once, when it is over: what is
/// shown and the rows the owner performs, the fault that stopped the edge,
/// or that a start did not happen. A fault replaces the rest, since nothing
/// survives it: nothing is shown once the edge has stopped.
package enum NuxMachineEdgeReport: Equatable, Sendable {
    /// What the edge shows now that the delivery is over, bottom first, and
    /// the delivery's rows for the owner, in order. At most one row is a
    /// `dismiss`: the machine's first in the delivery.
    case delivered(shown: [NuxMachinePresented], rows: [NuxMachineHostRow])
    /// The edge stopped on this fault in the delivery.
    case fault(NuxMachineEdgeFault)
    /// The start did not happen, and nothing is wrong: no entry starts on
    /// the event (no reason), or the machine declined it for a reason that
    /// says nothing is wrong (`once`, `if`, `unstarted` and the rest). The
    /// session holds what it held, nothing was applied, and the edge goes
    /// on: a later start is delivered. With a record already open, what it
    /// shows is as the owner was last told, and the delivery tells nothing
    /// else: where the files stand, if that changed meanwhile, is told by
    /// the next delivery.
    case notStarted(reason: String?)

    /// The one dismissal this report tells, if any: the fault's, or the
    /// machine's `dismiss`. A start that did not happen tells none.
    package var dismissal: NuxMachineEdgeDismissal? {
        switch self {
        case .fault(let fault):
            return .fault(fault)
        case .delivered(_, let rows):
            for case .dismiss(let reason) in rows { return .machine(reason: reason) }
            return nil
        case .notStarted:
            return nil
        }
    }
}

/// What stopped the edge: a code, and what the edge was doing.
package struct NuxMachineEdgeFault: Error, Equatable, Sendable {
    /// `machine.<status>` for a call the session refused, the row's own code
    /// for a record that ended in a fault, `store.<why>` for a call the store
    /// could not perform, `engine.<why>` for the engine, and `edge.<why>` for
    /// a row or an event this edge cannot perform.
    package let code: String
    package let detail: String

    package init(code: String, detail: String) {
        self.code = code
        self.detail = detail
    }
}

/// One thing the edge did, in order.
package enum NuxMachineEdgeEntry: Equatable, Sendable {
    /// The machine's `present` row: it presented `route` as `instance`.
    /// The row is recorded and not acted on; what is opened is what the
    /// session shows when the delivery is over ([`opened`]).
    case present(route: String, instance: UInt64, presentation: NuxMachinePresentation)
    /// The machine's `pop` row, recorded and not acted on.
    case pop(instance: UInt64)
    /// The machine's `dismiss` row, recorded; its reason is told to the
    /// owner when the delivery closed something.
    case dismiss(reason: String?)
    /// The sync opened this presentation: the session shows it and the edge
    /// did not hold it. A presentation held for its files is opened when
    /// they are in.
    case opened(NuxMachineShown)
    /// The sync took this presentation with no player: a file its page
    /// draws has no bytes yet.
    case held(NuxMachineShown)
    /// The owner was told where the files stand.
    case assets(NuxMachineAssets)
    /// The host reported its own fault with no presentation held for its
    /// files: every page had opened, so there was nothing to give up on.
    case droppedExit
    /// The sync closed this presentation: the edge held it and the session
    /// no longer shows it, or a fault closed everything.
    case gone(NuxMachineShown)
    /// A call went to the store.
    case call(NuxMachineCall)
    /// The store's reply to a call (the answer's fields or a failure),
    /// delivered in its own delivery after the frame that took it (an
    /// awaited call's to the session).
    case reply(NuxMachineCallID, NuxMachineReply)
    /// The store answered a call whose send is no longer out: the record
    /// that issued it has ended, and the machine dropped the call with it,
    /// or a newer send into the same mutation (or `none` assigned to it)
    /// let it go. The reply is dropped, whatever record is open by then.
    /// `reply` is none when the store could not perform a retired call.
    case dropped(NuxMachineCallID, reply: NuxMachineReply?)
    /// The person closed a presentation the edge no longer holds. The close
    /// belongs to it, so it goes to no one.
    case droppedClose(NuxMachineShown)
    /// A swipe on this presentation was delivered, and the machine did
    /// this with it.
    case swipe(NuxMachineShown, NuxMachineSwipeGesture, did: NuxMachineSwipeWould)
    /// A swipe on a presentation the edge no longer holds. It belongs to
    /// that presentation, so it goes to no one.
    case droppedSwipe(NuxMachineShown)
    /// The address of a link the person opened was delivered, and the
    /// machine took it or did not.
    case navigate(String, taken: Bool)
    /// A person's edit in the platform's field over an island of this
    /// presentation was sent to the machine. Its text is never recorded.
    case control(NuxMachineShown, NuxMachineControlEvent)
    /// An edit in a field that is no island of the presentation named, or
    /// of one the session no longer shows, a row leaving its page among
    /// them. It goes to no one, and it is no fault.
    case droppedControl(NuxMachineShown)
    /// Pointers or a screen reader's taps that touched the presentation
    /// named (none when nothing was shown) arrived in a frame where the edge
    /// does not hold it. They belong to the Screen the person touched, so
    /// they go to no one; the frame still runs.
    case droppedTouches(NuxMachineShown?)
    /// Pointers or a screen reader's requests that touched the native page
    /// named arrived while a step plays inside it. No input reaches a page
    /// during a step, so they go to no one; the frame still runs.
    case touchesDuringStep(NuxMachineShown)
    /// The phase of the row named was written (`nux_machine_scene_row_phase`),
    /// and whether the session held anything for it: false for a row that
    /// cuts, whose step is then one batch with no wait.
    case rowPhase(NuxMachineShown, NuxMachineRowPhase, held: Bool)
    /// A row step began on the row named (`nux_player_step_begin_row`): the
    /// arriving row forward, the row beneath back.
    case rowStepBegan(NuxMachineShown)
    /// The row step on the row named ended (`nux_player_step_end_row`): its
    /// half was over, or, when `watchdog` is true, its watchdog ran out.
    case rowStepEnded(NuxMachineShown, watchdog: Bool)
    /// A step between two rows began (`nux_player_step_begin_between`),
    /// from the row it leaves to the row it arrives at: the row beneath to
    /// the arriving row forward, the leaving row to the row it returns to
    /// back. The step's name is the session's, and is not recorded.
    case rowStepBetweenBegan(from: NuxMachineShown, to: NuxMachineShown)
    /// The session was told the step between two rows of the row named
    /// began (`nux_machine_scene_row_begun`): the arriving row forward, the
    /// leaving row back. What the step carries moved with it, and the rows
    /// the call gave were applied after this entry.
    case rowBegun(NuxMachineShown)
    /// The step between the two rows named ended
    /// (`nux_player_step_end_between`): its half was over, or, when
    /// `watchdog` is true, its watchdog ran out.
    case rowStepBetweenEnded(from: NuxMachineShown, to: NuxMachineShown, watchdog: Bool)
    /// The engine refused to begin the step of the row named (a flight
    /// whose box is empty at take-off, for one), so the step was shown as a
    /// cut: an arriving row put at rest at once and the row beneath put to
    /// sleep, or a leaving row told left at once. No end call follows.
    case rowStepRefused(NuxMachineShown)
    /// The row named was put to sleep (`asleep` true) or woken
    /// (`nux_player_set_keyed_row_collapsed`).
    case rowAsleep(NuxMachineShown, Bool)
    /// The session was told the row named has left its page
    /// (`nux_machine_scene_row_left`).
    case rowLeft(NuxMachineShown)
    /// The engine refused a screen reader's tap on node `node` of the
    /// presentation named: the snapshot it was asked of is no longer the
    /// player's, or the node is gone or no longer offers a tap. The tap is
    /// dropped and never sent again as a touch; the frame still runs.
    case refusedSemanticTap(NuxMachineShown, node: UInt32)
    /// The engine refused a screen reader's move of a `scroll` of the
    /// presentation named ([`NuxMachineScrollRequest`]): its snapshot is
    /// no longer the player's, or the node or region is gone. The frame
    /// still runs, and the outcome goes back to the component that asked
    /// ([`NuxMachineFrame.scrolled`]).
    case refusedScroll(NuxMachineShown, NuxMachineScrollRequest)
    /// The session took the client's environment ([`environment`]): before
    /// a start, kept for its first frame; with a record open, delivered to
    /// it.
    case environment(NuxMachineEnvironment)
    /// The session took where the person is, in the app or away
    /// ([`presence`]): before a start, kept for it; with a record open,
    /// delivered to it.
    case presence(here: Bool)
    /// The session took where the presentation is shown ([`place`]),
    /// delivered to the record.
    case place(NuxMachineShown, NuxMachineScreenPlace)
    /// A place for a presentation the edge no longer holds. It belongs to
    /// that presentation, so it goes to no one.
    case droppedPlace(NuxMachineShown)
    /// The record asks for a `wake` at this moment, or at none. The host's
    /// timer delivers it ([`wake`]).
    case wakeAt(Int64?)
    case end(reason: NuxMachineEnding, fault: String?)
    case note(NuxMachineNote)
    /// The machine's `hand over` row: this copy's part on this device is
    /// over (it shows nothing, owes nothing and awaits nothing), and the
    /// record has not ended. The ending it owes the server changed the disk,
    /// so the device says it and posts it after this delivery; once the
    /// server takes it the session lets the copy go, and the device's host
    /// ends the record (`PrimerDevice`). The edge records the row.
    case handOver
    /// The machine's `save` row: the slots the step changed that the record
    /// saves, by name. The device says them to the server; this host keeps
    /// nothing of its own from them.
    case save([NuxMachineField])
    /// The session took what the host said of the world ([`world`]).
    case world(NuxMachineWorldWord)
    /// The machine asked the host to open a hosted `surface="web"` route.
    case openWebSurface(NuxMachineOpenWebSurface)
    /// The host resumed the waiting native session from a completed web surface.
    case webSurfaceResume(route: String, params: [String], mode: NuxMachineWebReturnMode)
    /// The host cancelled a waiting hosted web surface handoff.
    case webSurfaceCancel
    /// The machine emitted an ephemeral client haptic (`NUX_MACHINE_ROW_HAPTIC`).
    case haptic(preset: String, intensity: Float)
}

/// What a host says of the world (`nux_machine.h`, THE WORLD), besides
/// whether the person is in the app and the client's environment.
package enum NuxMachineWorldWord: Equatable, Sendable {
    /// Whether nothing else is in the way: false while another Experience's
    /// page is showing.
    case clear(Bool)
    /// Whether the device has a connection.
    case online(Bool)
    /// The person's clock.
    case clock(PrimerClock)
}

/// A screen reader's tap on one node of a presentation's semantic snapshot:
/// the snapshot it was asked of and the node. A frame queues it on that
/// presentation's player before the step ([`NuxMachineEdge.frame`]), so
/// the node's own listener hears it, never what is drawn at its place.
package struct NuxMachineSemanticTap: Equatable, Sendable {
    package let captureID: UUID
    package let nodeID: UInt32

    package init(captureID: UUID, nodeID: UInt32) {
        self.captureID = captureID
        self.nodeID = nodeID
    }
}

/// Live drawing resources for one open presentation, returned by
/// [`NuxMachineEdge.drawings(for:)`] and [`NuxMachineEdge.frameWithDrawings`].
package struct NuxMachineScreenDrawing: Sendable {
    package let player: NuxieNativeRuntime
    package let canvas: UInt32
    package let faces: [UInt32: NuxMachineFace]

    package init(player: NuxieNativeRuntime, canvas: UInt32, faces: [UInt32: NuxMachineFace]) {
        self.player = player
        self.canvas = canvas
        self.faces = faces
    }
}

/// Coalesced result of one display-loop frame turn: the frame report plus
/// the live player snapshots before and after the frame's deliveries, saving
/// redundant per-screen `NuxMachineEdge` actor hops on every 120 Hz tick.
package struct NuxMachineFrameStepResult: Sendable {
    package let frame: NuxMachineFrame
    /// Live players present before the frame's step ran (empty while closed or
    /// blocked on deferred-picture recovery).
    package let preStepPlayers: [NuxMachineShown: NuxieNativeRuntime]
    /// Live drawing resources remaining after the frame's step, asset settle,
    /// and store answers finished.
    package let drawings: [NuxMachineShown: NuxMachineScreenDrawing]
}

/// What one frame did.
package struct NuxMachineFrame: Equatable, Sendable {
    /// The engine events and press taps the Screen reported in this frame, in
    /// order, reserved events included.
    package let reported: [String]
    /// The engine's step: whether the engine itself needs another frame (an
    /// animation still running). Whatever the edge has waiting for a frame
    /// it asks for on its own ([`NuxMachineEdge.frameAsks`]).
    package let keepGoing: Bool
    /// What came of each screen reader's move of a `scroll` the frame
    /// carried, in order; a frame that dropped them answers each refused.
    package let scrolled: [NuxMachineScrolled]
    /// The presentations whose last step in this frame reported itself
    /// settled: nothing in its player, a settling scroller included, needs
    /// another step.
    package let settled: Set<NuxMachineShown>
    /// Each native page's islands, by its bottom entry, read after its last
    /// step in this frame, so they match what is drawn: the islands of the
    /// page's top presentation, its bottom entry or the row mounted last
    /// while it is not leaving, which alone has any (`nux_machine.h`,
    /// ISLANDS), each naming the presentation it belongs to and whether
    /// that presentation's fields may hold the focus, where it sits, the
    /// clips over it, its look and its text. A password's text is here too,
    /// so nothing logs a frame's islands.
    package let islands: [NuxMachineShown: [NuxMachineIslandRead]]
    /// Each native page's custom engine-drawn `input` fields, by its bottom
    /// entry, read after its last step in this frame. Password text is never
    /// logged.
    package let drawnFields: [NuxMachineShown: [NuxMachineDrawnFieldRead]]
    /// Each native page's presentations that a row is drawn over, by the
    /// page's bottom entry, as the frame's islands were read: every
    /// presentation of the page beneath its top, and the top too while a
    /// row leaving is drawn over it or a round the session holds for the
    /// page has not yet given it its islands back (`nux_machine.h`,
    /// ISLANDS). A covered presentation has no islands for that reason
    /// alone; one not here that has none has no input placed. A page with
    /// none covered is not here.
    package let covered: [NuxMachineShown: Set<NuxMachineShown>]
    /// The native pages, by their bottom entries, inside which a step still
    /// plays when the frame is over. Such a page takes no input, and its
    /// Screen shows the screen reader nothing until the step ends.
    package let stepping: Set<NuxMachineShown>
    /// The pointers of the frame's touches that a scroll took in the
    /// presentation they touched, each once, in the order the engine listed
    /// them across its steps in this frame: each such press is no longer a
    /// tap. A pointer is listed in the frame whose move started the scroll,
    /// and in none after it.
    package let takenPointers: [Int32]
    /// Whether the frame's touches reached the step of the presentation
    /// they touched. Not when they were dropped: no presentation held them,
    /// a step played inside its page, or it ended earlier in the frame.
    /// Only a tap whose touches reached its page is focus
    /// ([`NuxMachineIslandsView.heard(_:taken:placed:forwarded:)`]).
    package let touchesForwarded: Bool
    /// `true` when `textEdits` / `focusInputs` carried by this frame were
    /// buffered by the edge because deferred-picture recovery paused player
    /// stepping; the host retains their pending edit counts until the post-
    /// recovery draw actually consumes them.
    package let textEditsDeferred: Bool

    package init(reported: [String], keepGoing: Bool, scrolled: [NuxMachineScrolled] = [],
                 settled: Set<NuxMachineShown> = [],
                 islands: [NuxMachineShown: [NuxMachineIslandRead]] = [:],
                 drawnFields: [NuxMachineShown: [NuxMachineDrawnFieldRead]] = [:],
                 covered: [NuxMachineShown: Set<NuxMachineShown>],
                 stepping: Set<NuxMachineShown> = [],
                 takenPointers: [Int32] = [], touchesForwarded: Bool = false,
                 textEditsDeferred: Bool = false) {
        self.reported = reported
        self.keepGoing = keepGoing
        self.scrolled = scrolled
        self.settled = settled
        self.islands = islands
        self.drawnFields = drawnFields
        self.covered = covered
        self.stepping = stepping
        self.takenPointers = takenPointers
        self.touchesForwarded = touchesForwarded
        self.textEditsDeferred = textEditsDeferred
    }
}

/// Where an edge asks its host for a frame. The edge asks whenever it leaves
/// work that only a frame consumes ([`NuxMachineEdge`]'s rule for frames);
/// the host runs a frame for each ask, on its own schedule. An ask made
/// before a host listens is heard when it starts to, so none is lost to the
/// order the two are made in.
package final class NuxMachineFrameAsks: @unchecked Sendable {
    private let lock = NSLock()
    private var listener: (@Sendable () -> Void)?
    private var unheard = false

    package init() {}

    /// Hear every ask from now on, on whatever thread the edge asks on, in
    /// place of any listener before.
    package func listen(_ listener: @escaping @Sendable () -> Void) {
        let missed = lock.withLock { () -> Bool in
            self.listener = listener
            defer { unheard = false }
            return unheard
        }
        if missed { listener() }
    }

    fileprivate func ask() {
        let listener = lock.withLock { () -> (@Sendable () -> Void)? in
            if self.listener == nil { unheard = true }
            return self.listener
        }
        listener?()
    }
}

/// What a `call_arrival` post came to for the call it carried: the one rule
/// shared by `NuxMachineEdge` and `PrimerDevice`.
///
/// - `answer`: the server answered with conversation `Asked` bytes to hand to
///   `nux_machine_asked`.
/// - `keepOut`: nothing proved a refusal (timeout, disconnect
///   mid-request, 404, 409 merge, 429, 5xx, malformed 200). Keep the call out
///   without marking its arrival taken so the next walk posts `call_arrival`
///   again (`Arrived::Again`).
/// - `offline`: a proven refusal or never posted (no connection before any post).
///   Settle `offline` at once.
/// - `handled`: the host (`PrimerDevice`) already applied the outcome through its
///   own admission gate (`admit(.askedReply)`) and lane.
package enum NuxMachineServerCallOutcome: Equatable, Sendable {
    case answer(Data)
    case keepOut
    case offline
    case handled
}

/// The edge between one session of the Nux machine and the engine, with no
/// window. Each presentation the session shows is drawn from the plan's own
/// compiled views: a player of its own on the compiled records, at the
/// records' page, whose one row is the presented component, mounted by the
/// driver's first round, with the platform's own font loaded into the
/// records' font asset and the session's driver for that presentation set
/// on it once, when the sync opens it. From then on the step itself carries
/// the machine: the engine's reports go to the driver, tap presses from the
/// step result go to `nux_machine_scene_press`, and held writes land in the
/// frame's settling passes, so the frame drawn after a step shows them. The
/// sync frees a presentation's player when the session no longer shows it.
///
/// One frame: step each presentation's player with the pointers that
/// arrived; start each `call` at the store; record `wake at`, `end` and
/// `note`. The edge has no window and no clock: its owner draws
/// [`screen(for:)`] for each presentation it shows, schedules frames,
/// performs the rows each delivery reports and delivers `wake` when the
/// moment comes. The log is the record of what the edge did, for checks; an
/// owner acts only on what it is told.
///
/// Two rules make a delivery (a start, a frame, a wake, a close,
/// a store's answer) one whole thing:
///
/// 1. Deliveries never overlap. Every entry point runs inside one turn
///    ([`inTurn`], the edge's only serial mechanism), and a [`Delivery`] is
///    made only by [`deliver`], which takes the turn's token. A delivery
///    runs from its first row to its last, its owner told, before the next
///    turn begins; requests that arrive meanwhile wait in arrival order.
///    The session reads and [`close`] take a turn too, so they never see a
///    delivery half applied.
/// 2. A delivery never waits on the store. A `call` row hands the call to
///    the store at once, in row order, and the store's work runs in a task
///    of its own while the delivery goes on. When the store
///    answers, the answer waits in the edge's mailbox
///    ([`arrived`], which applies nothing, tells the owner nothing and asks
///    the host for the frame that will deliver it). Each frame's
///    turn takes the answers that arrived before it began, delivers the
///    frame, then delivers each answer as its own delivery, in arrival
///    order. So an answer is applied right after the step of the first frame
///    that begins after it arrived: that step draws what the call's own
///    writes show (a busy button) before the answer's writes replace it, on
///    the step after.
///
///    The byte source is waited on the same way. The start asks it for every
///    file the views draw, each in a task of its own ([`ask`]), and goes on.
///    A presentation the session shows before every file is in is held with
///    no player ([`Screen.player`]), and the owner is told where the files
///    stand ([`NuxMachineAssets`]). Each answer is kept as it arrives
///    ([`assetArrived`], which applies nothing and asks for a frame), and the
///    next frame's turn opens the held players once every file is in
///    ([`settleAssets`]). A file the source could not give is a failed path,
///    told by path; [`refreshAssets`] asks again for those, and only those.
///
/// A third says what is shown: what the session's record presents, never
/// what the rows say one by one. A delivery's rows are a log of what the
/// machine did during it, and the record's presented stack is where they
/// left it. So the rows are applied in order, `present`, `pop` and
/// `dismiss` only recorded, and when the delivery is over one sync
/// ([`sync`]) compares that stack with the presentations the edge holds, by
/// identity ([`NuxMachineShown`]): it closes the ones that are gone, from
/// the top, and opens the ones that are missing, bottom first. The edge
/// keeps nothing about a presentation that the sync did not open. So a
/// presentation begun and ended in one delivery is never opened; one shown
/// again is a new presentation, opened from nothing; and a fault, which
/// leaves nothing shown, closes everything once.
///
/// What arrives later belongs to what it was for, never to whatever is open
/// by then:
///
/// - An answer belongs to the record that issued its call. The edge keeps
///   the open record's calls it has started and not yet answered
///   ([`unanswered`]); the record's `end` row retires them all, as the
///   machine drops them. An answer to a retired call is recorded as
///   [`dropped`](NuxMachineEdgeEntry.dropped): nothing applied, no one
///   told, no fault. So is one the session no longer has out (a newer send
///   into the same mutation let it go), which only the session can tell.
/// - A touch belongs to the presentation the person touched, and a close to
///   the one the host names. Once the session no longer shows that
///   presentation, each is recorded as dropped and goes to no one.
///
/// A host may rest between frames, so one rule says when it must not: only a
/// frame consumes some of the edge's work, and the edge asks for a frame
/// ([`frameAsks`]) wherever it leaves such work waiting ([`waitsForFrame`]:
/// at the end of each delivery and when a store's answer arrives). A host
/// keeps no record of what the edge has waiting; it runs a frame for each
/// ask, and otherwise only for its own reasons (a touch, the engine's
/// `keepGoing`, a new size).
///
/// Nothing is ignored silently. A call the session refuses, a row this edge
/// cannot perform and a call the store cannot perform are faults, and every fault takes one path
/// ([`fail`]): the edge stops and records the code. A stopped edge, or a
/// closed one, delivers nothing more. A start the machine says did not
/// happen, with nothing wrong, is not a refusal: it is reported, and the
/// edge goes on ([`start`]).
///
/// The owner hears one report per delivery that did something for it, told
/// once when the delivery is over ([`deliver`], the only place the owner is
/// called): what is shown and the rows it performs (`wake at`, a normal
/// `end`, and the machine's first `dismiss`, for its reason), the fault, or
/// that a start did not happen.
/// A fault in the delivery, from the machine, the store, the engine or this
/// edge, makes the report the fault, whatever rows came before it, so every
/// fault reaches the owner and as the fault. The log keeps every row either
/// way.
package actor NuxMachineEdge {
    /// Default pre-start hold timeout while waiting for `wait_reads` client
    /// reads (`UNIV-6488`), so slow/offline StoreKit never hangs entry start.
    package static let defaultClientReadHoldTimeout: TimeInterval = 2.5
    /// Default deadline for a single engine step before reporting
    /// `HostFault::EngineDeadline`.
    package static let defaultEngineStepDeadline: TimeInterval = 10.0
    /// Bounded Tier-0 synchronous cache read caps (per asset / per turn) so
    /// cached small structural/visual assets open synchronously on VSYNC #1
    /// while oversized cached media stays off the synchronous open path.
    package static let maxSyncAssetBytes: Int = 2 * 1_024 * 1_024
    package static let maxSyncTurnBytes: Int = 4 * 1_024 * 1_024

    private let session: NuxMachineSession
    private let store: any NuxMachineStore
    /// Where the bytes of the folder's files a view shows come from.
    private let bytes: any NuxMachineByteSource
    /// Whether shader bytes returned by `bytes` carry host-verified Nuxie
    /// exporter provenance authorizing native Metal MSL execution via
    /// `nux_product_file_register_shader`. Defaults to `false` (untrusted
    /// portable registration via `nux_file_register_shader`).
    private let trustsNativeShaders: Bool
    /// Whether built-in audio playback (`"nux/audio"` and `"scene3d.audio"`) is
    /// permitted by host trust policy. Defaults to `true`; standalone untrusted
    /// bundles (`.unsignedRemoteUnsafe(allowHostExterns: false)`) pass `false`.
    private let allowsAudioPlayback: Bool
    /// When `true` and `records.isEmpty`, uncached `.picture` assets with
    /// positive intrinsic `(width, height)` register sized placeholders
    /// (`Data()`) in exact ordinal order so Screen 1 paints immediately without
    /// waiting on image downloads, then hot-swap via `player.registerImage(...)`
    /// upon arrival (waking an idle frame loop).
    private let allowPlaceholderImages: Bool
    /// Optional one-shot callback invoked once Screen 1 has opened and every
    /// deferred Tier-2 picture has settled (supplied or failed).
    private let onScreen1MediaComplete: (@Sendable () -> Void)?
    /// The owner, told only by [`deliver`].
    private let owner: @Sendable (NuxMachineEdgeReport) -> Void
    /// Where the device's disk is kept, handed its bytes after every
    /// delivery ([`deliver`]), and true once they are written; none for an
    /// edge whose host keeps nothing.
    private let keepDisk: (@Sendable (Data) -> Bool)?
    /// Where the tracks the session lists go, after every delivery whose
    /// disk was written ([`deliver`]).
    private let tracked: (@Sendable ([NuxMachineTrack]) -> Void)?
    /// Where a server-placed send into a mutation posts its arrival bytes
    /// (`POST /nux`, kind `call_arrival`); none for an edge with no connection
    /// to a server, which answers every server call `offline` at once.
    private let serverCall: (@Sendable (NuxMachineCallID, Data) async -> NuxMachineServerCallOutcome)?
    /// Injectable URL opener for `nux/app`'s `open_link(url)` (`UNIV-7558`).
    private let openLink: @Sendable (URL) async -> Bool
    /// Optional pre-start client-read waiter (`UNIV-6488`), invoked before
    /// `session.start(...)` when an event's start entry declares `wait_reads`.
    private let prepareClientReads: (@Sendable ([UInt32]) async -> Void)?
    /// Optional admission revalidation check invoked immediately before
    /// executing `session.start(...)` inside the start turn (after any async
    /// `prepareClientReads` suspension) so a server-gated start whose live
    /// answer was invalidated mid-preparation defers instead of firing.
    private let canStart: (@Sendable () async -> Bool)?
    /// Upper bound on how long pre-start `wait_reads` may hold entry start.
    private let clientReadHoldTimeout: TimeInterval
    /// Optional upper bound on a single `player.step(...)` before reporting
    /// `NuxMachineHostFault.engineDeadline`.
    private let engineStepDeadline: TimeInterval?
    /// Sleep primitive for deadline timers (injectable for deterministic tests).
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    /// The engine's scene writer table handed to each page's driver.
    private let writers: NuxieNativeSceneWriterFunctions
    /// Delivers one tap press from a step result to `nux_machine_scene_press`.
    private let deliverPress: @Sendable (NuxieNativePress, NuxMachineShown, Int64) throws -> [NuxMachineRow]
    /// Delivers one slider press from a step result to `nux_machine_scene_slide`.
    private let deliverSlide: @Sendable (NuxieNativePress, NuxMachineShown, Int64) throws -> [NuxMachineRow]
    /// Optional standalone client-call router invoked before built-in
    /// `open_link` / `store` handling when a client `call` row arrives.
    private let callHandler: (@Sendable (NuxMachineCall) -> Task<NuxMachineReply, any Error>?)?
    /// Optional local server-call router invoked before `serverCall` / offline
    /// fallback when a `call.place == .server` row arrives (for example, local
    /// review/preview hosts mocking `nuxie/person:access`).
    private let localServerCallHandler: (@Sendable (NuxMachineCall) -> Task<NuxMachineReply, any Error>?)?
    /// Optional override for `player.step(...)` used by tests verifying
    /// `HostFault::EngineDeadline`.
    private let stepDriver: (@Sendable (NuxieNativeRuntime, [NuxieNativePointerEvent], [NuxieNativeFocusInput], [NuxieNativeTextEdit], Float) async throws -> NuxieNativePlayerStepResult)?
    /// Optional override for `player.materializeComponentArtboards(...)` used
    /// by tests verifying `HostFault::EngineDeadline` on template steps.
    private let componentMaterializer: (@Sendable (NuxieNativeRuntime, [NuxieNativeRuntime.EmptySurfaceComponentArtboard]) async throws -> Void)?

    /// Where this edge asks its host for a frame ([`waitsForFrame`]).
    package nonisolated let frameAsks = NuxMachineFrameAsks()

    /// Everything that belongs to one native page, in one value: made
    /// whole by the sync that opens it and dropped whole by the sync that
    /// closes it ([`sync`]). What outlives a page (the session, the
    /// record's calls, the mailbox, the log) is kept outside it. The rows
    /// drawn inside the page over its bottom entry are its own: they arrive
    /// and leave by steps its player plays ([`followRows`]), and go with it.
    private struct Screen {
        /// What the session last showed of the page's bottom entry: its
        /// identity never changes, and the sync takes its `swipeDown` and
        /// `swipeBack` afresh after every delivery.
        var presented: NuxMachinePresented
        /// The presentation's player, with the session's driver for this
        /// presentation set on it. None while the presentation is held for
        /// its files: nothing is stepped or drawn for it until they are in.
        var player: NuxieNativeRuntime?
        /// The color the presentation's surface is cleared to before each
        /// draw, read with its artboard when its player opened, and set with
        /// it. 0 while it is held for its files, when nothing is drawn.
        var canvas: UInt32
        /// The faces of the records, by their place in the session's list of
        /// assets, each made once when the player opened and freed with the
        /// presentation. None while it is held for its files.
        var faces: [UInt32: NuxMachineFace]
        /// Whether the player has not stepped since it opened, so it has
        /// drawn nothing yet. A step clears it. The writes the session holds
        /// for the presentation are not here: the session is asked for them
        /// ([`owesStep`]). Set again by a call on the engine that changes
        /// the page outside a round (a row step begun or ended, a row put
        /// to sleep or woken), so the frame steps it before it is drawn.
        var undrawn: Bool
        /// The rows drawn inside the page over its bottom entry, bottom
        /// first, as the edge last followed them: a row is here from its
        /// first phase write, which releases its mount, and gone from the
        /// moment its leaving begins. A row the session shows past these
        /// waits, unmounted, until the step playing ends.
        var rows: [NuxMachinePresented] = []
        /// The step playing inside the page, if one is.
        var step: RowStep?
        /// The video playback host for `Video` occurrences in `player`, or
        /// `nil` when the records declare no video assets or the page is held
        /// for its required files.
        var videoPlayback: NuxMachineVideoPlayback?
        /// Last host-measured natural size sent per island box, for deduplication.
        var naturalSizes: [NuxieNativeSceneObject: CGSize] = [:]
        /// Active `<scene3d>` `(ownerId, path)` voices started by this page so
        /// popping or dismissing the page stops its voices cleanly.
        var activeAudioKeys: Set<Scene3dAudioVoiceKey> = []
        /// Whether this page ever played `<scene3d>` clip audio, so tearing
        /// the page down can immediately end any post-clip idle session grace.
        var usedScene3dAudio = false
        /// Retained Luau audio processor mixer for this page's player when it
        /// carries `.script` assets and the runtime supports audio processors.
        var audioProcessorMixer: NuxAudioProcessorMixer?
        /// Monotonic identifier keying `audioProcessorMixer` in `Scene3dAudioPlayer`
        /// so popping or closing this page detaches only its own `AVAudioSourceNode`.
        var audioProcessorId: UInt64 = 0
        /// Whether this page's mixer has been handed to `scene3dAudio`. Stays
        /// false for script pages that never invoke `Audio.start(...)`.
        var audioProcessorAttached = false
        /// Monotonic per-player identifier namespacing engine haptic owner IDs
        /// so concurrent screen players never collide in the shared actuator.
        var hapticPlayerId: UInt64 = 0
        /// Deferred picture paths whose real bytes have already been registered
        /// on `player` (either at open time or via live `registerImage` upgrade).
        var upgradedPictures: Set<String> = []
        /// Per-page asset dependency scope resolved via
        /// `nux_machine_scene_screen_assets(session, presented.route)` (failing
        /// closed to all plan assets when unresolved).
        let assetScope: ScreenAssetScope
        /// Most recent finite positive layout size reported by `place(_:for:now:)`
        /// for this screen (retained while held for assets so component artboards
        /// materialize against the real viewport size when opened).
        var lastPlaceSize: (width: Float, height: Float)? = nil
        /// Whether `Input<Component>` artboards have been materialized on
        /// `player` before its first step. Deferred until right before the
        /// first `stepPlayer` so warm-open pages absorb their initial `place`
        /// and `environment` deliveries before registering artboard sizes once.
        var componentArtboardsMaterialized = false
        /// Fallback viewport size last used to materialize `Input<Component>`
        /// artboards on `player` (`nil` when no component artboards exist or
        /// before initial materialization runs).
        var materializedComponentArtboardsSize: (width: Float, height: Float)? = nil
    }

    /// The native pages the edge holds, bottom first: after every
    /// delivery, the pages the session shows.
    private var screens: [Screen] = []
    /// Most recent accessibility flags forwarded to each `NuxPlayer` so newly
    /// opened pages inherit them before their first frame.
    private var lastReduceMotion: Bool?
    private var lastReduceTransparency: Bool?
    /// Most recent client environment accepted by the session, used to avoid
    /// redundant component-artboard re-materialization on unchanged updates.
    private var lastEnvironment: NuxMachineEnvironment?
    /// Most recent finite positive viewport size reported via `place(_:for:now:)`
    /// across pages on this edge, used as fallback dimensions when materializing
    /// `Input<Component>` artboards before a page receives its own `place`.
    private var lastKnownViewportSize: (width: Float, height: Float)?

    /// The bottom entry of the native page on top, while one is shown: the
    /// presentation a host names when the person closes it ([`closed`]) or
    /// touches it ([`frame`]).
    package var shown: NuxMachineShown? { screens.last?.presented.shown }
    /// What the edge shows, bottom first: each native page's bottom entry,
    /// then the rows drawn inside it.
    package var stack: [NuxMachinePresented] { screens.flatMap { [$0.presented] + $0.rows } }
    /// The open record's calls the edge has started at the store and not
    /// yet delivered an answer for. The record's `end` row retires them all.
    private var unanswered: Set<NuxMachineCallID> = []
    /// Everything the edge did, in order.
    package private(set) var log: [NuxMachineEdgeEntry] = []
    /// What stopped the edge, once something has.
    package private(set) var fault: NuxMachineEdgeFault?
    /// Whether [`close`] has run.
    private var closedScreen = false
    /// Active target presentation (and its owning native page) for
    /// engine-claimed interactive presentation drags.
    private var activeEngineDragShown: NuxMachineShown?
    private var activeEngineDragPage: NuxMachineShown?

    /// Active interactive drag target for unit tests verifying top in-scene row
    /// resolution and lifecycle cleanup.
    var activeEngineDragShownForTesting: NuxMachineShown? { activeEngineDragShown }

    private func clearActiveEngineDrag() {
        activeEngineDragShown = nil
        activeEngineDragPage = nil
    }

    /// Whether a turn is held, and the turns waiting for it in arrival
    /// order.
    private var turnHeld = false
    private var waitingTurns: [CheckedContinuation<Void, Never>] = []

    /// The store's answers that arrived and wait for the next frame's turn,
    /// in arrival order.
    private var mailbox: [Answer] = []
    /// The store's work in flight, by call, until its answer arrives.
    private var working: [NuxMachineCallID: Task<Void, Never>] = [:]
    /// The underlying tasks returned by `store.perform(_:)`, canceled when the
    /// edge closes so pending deadlines do not outlive a closed session.
    private var storeTasks: [NuxMachineCallID: Task<NuxMachineReply, any Error>] = [:]
    /// In-flight `call_arrival` posts, canceled when the edge closes.
    private var serverTasks: [NuxMachineCallID: Task<Void, Never>] = [:]
    /// Number of in-flight `call_arrival` posts, for tests.
    package var serverCallsInFlight: Int { serverTasks.count }
    /// Optional test seam to simulate engine refusal (`invalidArgument`) on a
    /// row step begin (`isBetween == false` for `stepBeginRow`, `true` for
    /// `stepBeginBetween`) on empty command-built surfaces where `nux-capi`
    /// ignores legacy live-step requests.
    private var rowStepBeginRefuser: (@Sendable (NuxMachineShown, Bool) -> Bool)?
    /// Optional test seam overriding `session.rowHalf(for:)` in `watch`, so
    /// watchdog-deadline tests remain deterministic when empty command-built
    /// surfaces advance `SurfaceFade` on the session wall clock.
    private var rowHalfReader: (@Sendable (NuxMachineShown) throws -> NuxMachineRowHalf?)?

    package func setRowStepBeginRefuser(_ refuser: (@Sendable (NuxMachineShown, Bool) -> Bool)?) {
        rowStepBeginRefuser = refuser
    }

    package func setRowHalfReader(_ reader: (@Sendable (NuxMachineShown) throws -> NuxMachineRowHalf?)?) {
        rowHalfReader = reader
    }

    /// Distinguishes shader provenance fetches (`shaderBytes(for:)`) and video
    /// direct-file fetches (`fileURL(for:)` with fallback to `bytes(for:)`) from
    /// generic file fetches (`bytes(for:)`).
    private enum AssetFetchKind: Hashable, Sendable {
        case file
        case shader
        case video
    }

    private enum AssetPayload: Sendable {
        case data(Data)
        case fileURL(URL)
    }

    private struct AssetRequest: Hashable, Sendable {
        let path: String
        let kind: AssetFetchKind
    }

    private struct DeferredPicture: Hashable, Sendable {
        let path: String
        let width: UInt32
        let height: UInt32
    }

    /// Immutable plan-level scene asset catalog queried once from `session`.
    private struct SceneAssetCatalog: Sendable {
        let recordsEmpty: Bool
        let assets: [NuxMachineSceneAsset]
        let dimensions: [(width: UInt32, height: UInt32)]
    }

    /// Per-page asset dependencies resolved via `nux_machine_scene_screen_assets`
    /// while preserving original global asset ordinals (`0..<catalog.assets.count`).
    private struct ScreenAssetScope: Sendable {
        let ordinals: [Int]
        let ordinalSet: Set<Int>
        let required: [AssetRequest]
        let deferredPictures: [DeferredPicture]
        let deferredPictureRequests: Set<AssetRequest>
        let videoPaths: [String]
        let allRequests: Set<AssetRequest>
    }

    /// Cached immutable scene asset catalog for this edge's plan.
    private var sceneAssetCatalog: SceneAssetCatalog?
    /// Cached per-route resolved global asset ordinals (`nux_machine_scene_screen_assets`).
    private var routeAssetOrdinalsCache: [String: [Int]] = [:]
    /// Deferred picture requests that previously failed download, integrity
    /// verification, or `player.registerImage(...)`. While non-empty for an
    /// active screen, mounted players stay alive behind the recovery shell
    /// (preserving session-consumed writes, layout, controls, and paused row
    /// transitions) while stepping, external drawing access, and transition
    /// frame asks suspend cleanly until verified bytes arrive and register.
    private var blockingAfterFailure: Set<AssetRequest> = []
    private var hasDeferredPictureRecoveryBlock: Bool {
        !blockingAfterFailure.isEmpty && screens.contains { screen in
            screen.assetScope.deferredPictureRequests.contains { blockingAfterFailure.contains($0) }
        }
    }
    /// Asset scopes of arriving screens currently inside `sync()` (between
    /// `promoteInFlightAssets` and `screens.append`) so an actor-reentrant
    /// `assetArrived` completing or failing mid-`openPlayer(...)` is never
    /// dropped as an off-screen asset.
    private var openingScopes: [ScreenAssetScope] = []
    /// Cached flag tracking whether any non-video asset belonging to an active
    /// screen has a recorded failure, keeping steady-state `assetsNow()` O(1)
    /// even when a non-blocking video failure remains in `failed` while
    /// displaying its poster or an off-screen asset is uncached.
    private var hasBlockingAssetFailures = false
    /// Text edits and focus inputs arriving while deferred-picture recovery has
    /// paused player stepping, replayed in order on the first post-recovery step.
    private var deferredRecoveryTextEdits: [NuxMachineShown: [NuxieNativeTextEdit]] = [:]
    private var deferredRecoveryFocusInputs: [NuxMachineShown: [NuxieNativeFocusInput]] = [:]
    /// Terminal pointer exits (`.up`/`.exit`) for active gestures consumed by
    /// the frame that enters deferred-picture recovery, replayed as `.exit` on
    /// the first post-recovery step so preserved players never stay stuck down.
    private var deferredRecoveryPointerExits: [NuxMachineShown: [Int32: NuxieNativePointerEvent]] = [:]
    private var shouldPauseAudio: Bool {
        !isHere || hasDeferredPictureRecoveryBlock
    }
    private var reportedScreen1MediaComplete = false
    /// Whether the person is currently in the app (`presence(here:)`).
    private var isHere = true
    /// Thread-safe mirror of `isHere` consulted by deadline timer tasks so an
    /// engine step deadline never fires while the app is backgrounded/suspended.
    private let presenceFlag = PresenceFlag()
    /// Players whose `step(...)` timed out on `engineStepDeadline` and may
    /// still be blocked on their pinned thread; detached on close so teardown
    /// never deadlocks.
    private var wedgedPlayers: Set<ObjectIdentifier> = []

    private final class PresenceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true

        var isHere: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }
    /// Shared decoder pool governing live video decoders across all screens, or
    /// `nil` to use `ExperienceVideoDecoderPool.shared` on the main actor.
    private let videoDecoderPool: ExperienceVideoDecoderPool?
    /// Bounded `<scene3d>` and `"nux/audio"` audio player consuming both
    /// `"scene3d.audio"` host commands and declarative `"nux/audio"` sends.
    /// Lazily created on first audio clip or command unless injected so non-audio
    /// experiences incur zero audio-engine or temp-directory overhead.
    private var scene3dAudio: Scene3dAudioPlayer?
    /// Declarative `"nux/audio"` `play_audio` commands issued before their
    /// declared `.audio` clip bytes have finished loading (for example during
    /// `on opened` before `sync()` / `settleAssets()` completes). Cancelled by
    /// matching `stop_audio`, explicit `dismiss`, `fail`, or `close`.
    private var pendingSessionAudioPlays: [Scene3dAudioCommand] = []
    /// Remaining Tier-0 synchronous cache read byte budget for the current
    /// delivery turn, shared across `handleNuxAudioCall` and `sync()`.
    private var remainingSyncTurnBytes: Int = NuxMachineEdge.maxSyncTurnBytes
    /// Native haptic actuator consuming both `Row.haptic` (under `.sessionAction`)
    /// and `"nux.haptic"` host commands (under composite `.engine(playerId, ownerId)`).
    /// Lazily created on first haptic command unless injected.
    private var hapticActuator: (any NuxMachineHapticActuator)?
    /// Monotonic per-player identifier allocated whenever a screen player opens.
    private var nextHapticPlayerId: UInt64 = 1
    /// Monotonic per-screen identifier allocated for Luau audio processor mixers.
    private var nextAudioProcessorId: UInt64 = 1
    /// The bytes the source gave, by asset request.
    private var supplied: [AssetRequest: Data] = [:]
    /// Direct local file URLs supplied for disk-backed video assets (zero-copy).
    private var suppliedVideoURLs: [AssetRequest: URL] = [:]
    /// The requests the source could not give, and why.
    private var failed: [AssetRequest: ExperienceShellRecoveryReason] = [:]
    /// Thread-safe priority cell read by an in-flight fetch task right before
    /// invoking `bytes` so a `P2 -> P0/P1` promotion occurring before the task
    /// begins executing is observed immediately without restarting the task.
    private final class FetchPriorityBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: NuxMachineAssetPriority

        init(_ initial: NuxMachineAssetPriority) {
            self.current = initial
        }

        func promote(to priority: NuxMachineAssetPriority) {
            lock.withLock {
                if priority < current {
                    current = priority
                }
            }
        }

        var priority: NuxMachineAssetPriority {
            lock.withLock { current }
        }
    }

    /// The asks in flight, by asset request, until their answer arrives.
    private var fetching: [AssetRequest: Task<Void, Never>] = [:]
    /// Priority of each in-flight fetch so navigating to a prefetched screen
    /// promotes `.prefetch` (`P2`) transfers immediately to `.critical` (`P0`)
    /// or `.visible` (`P1`).
    private var fetchingPriority: [AssetRequest: NuxMachineAssetPriority] = [:]
    /// Live priority box shared with each in-flight fetch task.
    private var fetchingPriorityBox: [AssetRequest: FetchPriorityBox] = [:]
    /// Per-fetch unique generation ID propagated via `NuxMachineAssetFetchContext`
    /// so cooperative promotions are strictly scoped to one fetch lifecycle.
    private var fetchingID: [AssetRequest: UUID] = [:]
    /// Monotonic token per asset request fencing cancelled lower-priority fetch
    /// completions from overwriting promoted requests or recording stale errors.
    private var fetchingToken: [AssetRequest: UInt64] = [:]
    private var nextFetchToken: UInt64 = 0
    /// Whether an answer arrived that no frame's turn has looked at yet.
    private var assetNews = false
    /// Where the files stand, as the owner was last told.
    private var assetsTold: NuxMachineAssets = .ready
    /// Delivery-scoped cache of `session.presented()`, invalidated on every
    /// mutating session call within a delivery and cleared on delivery exit.
    /// Eliminates 5–11 redundant `session.presented()` C-FFI + array copies per
    /// 120 Hz frame across `stepPlayers`, `followRows`, `readIslands`,
    /// `readDrawnFields`, `sync`, and `waitsForFrame`.
    private var cachingPresented = false
    private var presentedCache: [NuxMachinePresented]?
    /// Total calls made to `session.presented()` by `showing()`, for unit tests
    /// verifying per-frame snapshot caching.
    package private(set) var sessionPresentedReadCountForTesting = 0

    /// Whether work only a frame consumes is waiting for one, the one rule
    /// a host's frames follow. A frame consumes three things:
    ///
    /// - a step owed ([`owesStep`]), which only a frame's step pays;
    /// - a store's answer in the mailbox, which only a frame's turn
    ///   delivers;
    /// - a byte source's answer ([`assetNews`]), which only a frame's turn
    ///   acts on.
    ///
    /// Everything else a frame does is asked for by its host: the pointers
    /// it carries, the engine's own `keepGoing`, a new size. A call still in
    /// flight is not on the list: it waits on the store, not on a frame, and
    /// its answer asks when it arrives. A stopped or closed edge delivers
    /// nothing, so nothing of it waits.
    ///
    /// The edge asks for a frame ([`askIfWaiting`]) wherever it can leave
    /// this true: at the end of each delivery, the only place a step comes
    /// to be owed (a frame's rounds included), and when an answer arrives,
    /// the only place the mailbox fills and the byte source's answers are
    /// kept. So a host that runs a frame for each ask never rests while it
    /// holds, and keeps no state of its own about it.
    ///
    /// A page inside which a step plays waits for frames until it ends, and
    /// so does a page whose rows the session changed since the edge last
    /// followed them: only a frame's step takes a row's arrival or leaving
    /// ([`followRows`]).
    /// Whether this edge shares `NuxieNativeSharedRenderer.shared`. Only edges
    /// with a positive `engineStepDeadline` opt in so unbounded steps can never
    /// permanently wedge the process-wide shared executor.
    private var usesSharedRenderer: Bool {
        (engineStepDeadline ?? 0) > 0
    }

    /// Whether this edge opts into `NuxieNativeSharedRenderer.shared`, for tests.
    package var usesSharedRendererForTesting: Bool { usesSharedRenderer }

    private var waitsForFrame: Bool {
        guard fault == nil, !closedScreen else { return false }
        if !mailbox.isEmpty || assetNews { return true }
        if hasDeferredPictureRecoveryBlock { return false }
        if screens.contains(where: owesStep) { return true }
        if screens.contains(where: { $0.step != nil }) { return true }
        let wanted = showing()
        return screens.contains { screen in
            screen.player != nil && Self.rows(of: screen.presented.shown, in: wanted).map(\.shown)
                != screen.rows.map(\.shown)
        }
    }

    /// The rows of `wanted` drawn inside the native page `page`, bottom
    /// first, as the session names each one's page.
    private static func rows(of page: NuxMachineShown,
                             in wanted: [NuxMachinePresented]) -> [NuxMachinePresented] {
        wanted.filter { $0.page == page && !$0.isPage }
    }

    /// Whether the presentation `screen` owes a step: something it has not
    /// drawn waits for one. That is what the edge knows of
    /// ([`Screen.undrawn`]), and whether the session
    /// holds writes for the presentation that only its player's next round
    /// applies (`nux_machine.h`, THE DRIVER PATH, step 8). Any delivery can
    /// leave such writes, a round of another presentation's player
    /// included, so the session is asked each time and the edge keeps no
    /// account of them.
    ///
    /// A read that fails for another reason than the two that mean nothing
    /// is held counts as owed: the frame it asks for meets the failure in
    /// its step, as a fault ([`stepPlayers`]). A presentation held for its
    /// files owes nothing: it has no player to step, and the writes held for
    /// it land in its player's first step.
    private func owesStep(_ screen: Screen) -> Bool {
        guard screen.player != nil else { return false }
        if screen.undrawn { return true }
        return (try? holdsWrites(screen.presented.shown)) ?? true
    }

    /// Whether the native page `page` has not stepped since the edge
    /// opened it or changed it on the engine ([`Screen.undrawn`]).
    private func undrawn(_ page: NuxMachineShown) -> Bool {
        screens.first(where: { $0.presented.shown == page })?.undrawn ?? false
    }

    /// Whether the session holds writes for the presentation `shown`
    /// that no round has applied. A session that has ended, or no longer
    /// shows the presentation, holds none for it.
    private func holdsWrites(_ shown: NuxMachineShown) throws -> Bool {
        do {
            return try session.holdsWrites(for: shown)
        } catch NuxMachineError.ended, NuxMachineError.unknownInstance {
            return false
        }
    }

    /// The store's or server's answer to one call: a direct reply (or why the
    /// store could not perform the call), or the server's `Asked` bytes to a
    /// `call_arrival` post.
    private struct Answer {
        enum Outcome {
            case reply(Result<NuxMachineReply, any Error>)
            case asked(Data)
        }

        let call: NuxMachineCall
        let outcome: Outcome
    }

    /// Proof that the holder is inside a turn. Only [`inTurn`] makes one,
    /// and [`deliver`] takes one.
    private struct Turn {
        fileprivate init() {}
    }

    /// What one delivery tells the owner, decided as its rows and faults
    /// apply and told once when it is over.
    private struct Delivery {
        /// What the edge showed when the delivery began.
        let before: [NuxMachinePresented]
        private var rows: [NuxMachineHostRow] = []
        private var fault: NuxMachineEdgeFault?
        /// A start that did not happen, with the machine's reason if it gave
        /// one: none for any other delivery.
        private var unstarted: NotStarted?

        struct NotStarted {
            let reason: String?
        }

        /// Only [`deliver`] makes one.
        fileprivate init(_ turn: Turn, before: [NuxMachinePresented]) {
            self.before = before
        }

        /// A row the owner performs. The machine's first `dismiss` stands:
        /// a later one in the same delivery is not told again.
        mutating func told(_ row: NuxMachineHostRow) {
            if case .dismiss = row, rows.contains(where: { if case .dismiss = $0 { true } else { false } }) {
                return
            }
            rows.append(row)
        }

        /// The fault that stopped the edge in this delivery, over every row
        /// before it.
        mutating func faulted(_ fault: NuxMachineEdgeFault) {
            if self.fault == nil { self.fault = fault }
        }

        /// The delivery was a start that did not happen, for `reason`.
        mutating func didNotStart(reason: String?) {
            unstarted = NotStarted(reason: reason)
        }

        /// Whether the delivery was a start that did not happen.
        var isUnstarted: Bool { unstarted != nil }

        /// What the owner hears once the sync has run and the edge shows
        /// `shown`: the fault; or that the start did not happen; or what is
        /// shown and the rows, when either changed anything (what a swipe
        /// down on a sheet, or back on a pushed page, would do among it); or
        /// nothing. A dismissal is told only when the delivery closed a
        /// presentation the owner was shown: one begun and dismissed in the
        /// same delivery never reached it.
        func report(showing shown: [NuxMachinePresented]) -> NuxMachineEdgeReport? {
            if let fault { return .fault(fault) }
            if let unstarted { return .notStarted(reason: unstarted.reason) }
            let after = shown.map(\.shown)
            let closed = before.contains { !after.contains($0.shown) }
            let told = rows.filter { row in
                if case .dismiss = row { return closed }
                return true
            }
            guard !told.isEmpty || shown != before else { return nil }
            return .delivered(shown: shown, rows: told)
        }
    }

    /// An edge over `session`, opened and told the world by its host and
    /// handed over whole: nothing else calls it from here. Each
    /// presentation is drawn from the session's records by a player the
    /// session drives, with the bytes of each file it shows from `bytes`,
    /// asked for at the start. `keepDisk` is handed what the device keeps
    /// (`nux_machine_disk`) after every delivery, and says whether it wrote
    /// it. Once it has, `tracked` is handed the tracks the session lists
    /// (`nux_machine_track`), so a track reaches the host only from a disk
    /// that holds it; a delivery whose disk is not written hands none, and
    /// the next one that is hands them all again. `onReport` hears one
    /// report per delivery that did something for it: the fault when the
    /// delivery ended in one, otherwise what is shown and the rows it
    /// performs, in order. It is called inside the edge's turn, so it must
    /// not wait on the edge.
    package init(
        session: NuxMachineSession,
        store: any NuxMachineStore,
        bytes: any NuxMachineByteSource,
        keepDisk: (@Sendable (Data) -> Bool)? = nil,
        tracked: (@Sendable ([NuxMachineTrack]) -> Void)? = nil,
        serverCall: (@Sendable (NuxMachineCallID, Data) async -> NuxMachineServerCallOutcome)? = nil,
        openLink: (@Sendable (URL) async -> Bool)? = nil,
        callHandler: (@Sendable (NuxMachineCall) -> Task<NuxMachineReply, any Error>?)? = nil,
        localServerCallHandler: (@Sendable (NuxMachineCall) -> Task<NuxMachineReply, any Error>?)? = nil,
        prepareClientReads: (@Sendable ([UInt32]) async -> Void)? = nil,
        canStart: (@Sendable () async -> Bool)? = nil,
        clientReadHoldTimeout: TimeInterval = NuxMachineEdge.defaultClientReadHoldTimeout,
        engineStepDeadline: TimeInterval? = nil,
        sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil,
        writers: NuxieNativeSceneWriterFunctions = .engine,
        videoDecoderPool: ExperienceVideoDecoderPool? = nil,
        scene3dAudio: Scene3dAudioPlayer? = nil,
        hapticActuator: (any NuxMachineHapticActuator)? = nil,
        trustsNativeShaders: Bool = false,
        allowsAudioPlayback: Bool = true,
        allowPlaceholderImages: Bool = false,
        onScreen1MediaComplete: (@Sendable () -> Void)? = nil,
        onReport: @escaping @Sendable (NuxMachineEdgeReport) -> Void
    ) {
        self.init(
            session: session,
            store: store,
            bytes: bytes,
            keepDisk: keepDisk,
            tracked: tracked,
            serverCall: serverCall,
            openLink: openLink,
            callHandler: callHandler,
            localServerCallHandler: localServerCallHandler,
            prepareClientReads: prepareClientReads,
            canStart: canStart,
            clientReadHoldTimeout: clientReadHoldTimeout,
            engineStepDeadline: engineStepDeadline,
            sleep: sleep,
            writers: writers,
            videoDecoderPool: videoDecoderPool,
            scene3dAudio: scene3dAudio,
            hapticActuator: hapticActuator,
            trustsNativeShaders: trustsNativeShaders,
            allowsAudioPlayback: allowsAudioPlayback,
            allowPlaceholderImages: allowPlaceholderImages,
            onScreen1MediaComplete: onScreen1MediaComplete,
            deliverPress: { try session.scenePress($0, on: $1, now: $2) },
            deliverSlide: { try session.sceneSlide($0, on: $1, now: $2) },
            stepDriver: nil,
            componentMaterializer: nil,
            onReport: onReport
        )
    }

    init(
        session: NuxMachineSession,
        store: any NuxMachineStore,
        bytes: any NuxMachineByteSource,
        keepDisk: (@Sendable (Data) -> Bool)? = nil,
        tracked: (@Sendable ([NuxMachineTrack]) -> Void)? = nil,
        serverCall: (@Sendable (NuxMachineCallID, Data) async -> NuxMachineServerCallOutcome)? = nil,
        openLink: (@Sendable (URL) async -> Bool)? = nil,
        callHandler: (@Sendable (NuxMachineCall) -> Task<NuxMachineReply, any Error>?)? = nil,
        localServerCallHandler: (@Sendable (NuxMachineCall) -> Task<NuxMachineReply, any Error>?)? = nil,
        prepareClientReads: (@Sendable ([UInt32]) async -> Void)? = nil,
        canStart: (@Sendable () async -> Bool)? = nil,
        clientReadHoldTimeout: TimeInterval = NuxMachineEdge.defaultClientReadHoldTimeout,
        engineStepDeadline: TimeInterval? = nil,
        sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil,
        writers: NuxieNativeSceneWriterFunctions = .engine,
        videoDecoderPool: ExperienceVideoDecoderPool? = nil,
        scene3dAudio: Scene3dAudioPlayer? = nil,
        hapticActuator: (any NuxMachineHapticActuator)? = nil,
        trustsNativeShaders: Bool = false,
        allowsAudioPlayback: Bool = true,
        allowPlaceholderImages: Bool = false,
        onScreen1MediaComplete: (@Sendable () -> Void)? = nil,
        deliverPress: @escaping @Sendable (NuxieNativePress, NuxMachineShown, Int64) throws -> [NuxMachineRow],
        deliverSlide: (@Sendable (NuxieNativePress, NuxMachineShown, Int64) throws -> [NuxMachineRow])? = nil,
        stepDriver: (@Sendable (NuxieNativeRuntime, [NuxieNativePointerEvent], [NuxieNativeFocusInput], [NuxieNativeTextEdit], Float) async throws -> NuxieNativePlayerStepResult)? = nil,
        componentMaterializer: (@Sendable (NuxieNativeRuntime, [NuxieNativeRuntime.EmptySurfaceComponentArtboard]) async throws -> Void)? = nil,
        onReport: @escaping @Sendable (NuxMachineEdgeReport) -> Void
    ) {
        self.session = session
        self.store = store
        self.bytes = bytes
        self.trustsNativeShaders = trustsNativeShaders
        self.allowsAudioPlayback = allowsAudioPlayback
        self.allowPlaceholderImages = allowPlaceholderImages
        self.onScreen1MediaComplete = onScreen1MediaComplete
        self.keepDisk = keepDisk
        self.tracked = tracked
        self.serverCall = serverCall
        self.openLink = openLink ?? Self.defaultOpenLink
        self.callHandler = callHandler
        self.localServerCallHandler = localServerCallHandler
        self.prepareClientReads = prepareClientReads
        self.canStart = canStart
        self.clientReadHoldTimeout = clientReadHoldTimeout
        self.engineStepDeadline = engineStepDeadline
        self.sleep = sleep ?? Self.defaultSleep
        self.writers = writers
        self.videoDecoderPool = videoDecoderPool
        self.scene3dAudio = scene3dAudio
        self.hapticActuator = hapticActuator
        self.deliverPress = deliverPress
        self.deliverSlide = deliverSlide ?? { try session.sceneSlide($0, on: $1, now: $2) }
        self.stepDriver = stepDriver
        self.componentMaterializer = componentMaterializer
        self.owner = onReport
    }

    private static let defaultSleep: @Sendable (TimeInterval) async throws -> Void = { duration in
        let clamped = max(0, duration)
        let nanos = UInt64(clamped * 1_000_000_000)
        try await Task.sleep(nanoseconds: nanos)
    }

    private static let defaultOpenLink: @Sendable (URL) async -> Bool = { url in
        await openURLOnMainActor(url)
    }

    @MainActor
    private static func openURLOnMainActor(_ url: URL) async -> Bool {
        await UIApplication.shared.open(url)
    }

    /// Validates a URL string for `nux/app`'s `open_link(url)` (`UNIV-7558`).
    /// Accepts `http`/`https` URLs with a non-empty host and safe custom
    /// deep-link schemes while rejecting empty, malformed, control-character,
    /// or dangerous URLs (`javascript:`, `data:`, `file:`, `vbscript:`,
    /// `blob:`, `about:`).
    package static func validatedLinkURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              !trimmed.contains(where: { $0.isNewline || $0.isWhitespace }),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              !scheme.isEmpty else {
            return nil
        }
        let blockedSchemes: Set<String> = ["javascript", "data", "file", "vbscript", "blob", "about"]
        guard !blockedSchemes.contains(scheme) else { return nil }
        let scalars = Array(scheme.unicodeScalars)
        guard let first = scalars.first,
              (first >= "a" && first <= "z"),
              scalars.allSatisfy({
                  ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "+" || $0 == "-" || $0 == "."
              }) else {
            return nil
        }
        if scheme == "http" || scheme == "https" {
            guard let host = url.host, !host.isEmpty else { return nil }
            return url
        }
        let suffix = trimmed.dropFirst(scheme.count + 1)
        guard !suffix.isEmpty, suffix != "//" else { return nil }
        return url
    }

    /// What the owner draws for the presentation on top, between
    /// deliveries: the player of its compiled view while one is shown. None
    /// when nothing is shown, while it is held for its files, or once the
    /// edge has closed.
    package func screen() async -> NuxieNativeRuntime? {
        await inTurn { _ in (closedScreen || hasDeferredPictureRecoveryBlock) ? nil : screens.last?.player }
    }

    /// What the owner draws for the presentation `shown`: its player while
    /// the edge holds it, and none while it is held for its files or once
    /// the sync has closed it. A Screen on its way off screen draws nothing
    /// more, so a presentation that replaced it never shows in it.
    package func screen(for shown: NuxMachineShown) async -> NuxieNativeRuntime? {
        await inTurn { _ in
            guard !closedScreen, !hasDeferredPictureRecoveryBlock else { return nil }
            return screens.first(where: { $0.presented.shown == shown })?.player
        }
    }

    /// What the owner draws for the presentation `shown`, the color it
    /// clears its surface to first and the faces its fields draw with, in
    /// one turn: its player, canvas and faces while the edge holds it, and
    /// none while it is held for its files or once the sync has closed it,
    /// as [`screen(for:)`] gives the player. The faces are keyed by their
    /// place in the records' assets, as a field's look names its font
    /// (`NuxieNativeTextFieldLook.fontAsset`).
    package func drawing(for shown: NuxMachineShown) async
        -> (player: NuxieNativeRuntime, canvas: UInt32, faces: [UInt32: NuxMachineFace])? {
        await inTurn { _ in
            guard !closedScreen,
                  !hasDeferredPictureRecoveryBlock,
                  let screen = screens.first(where: { $0.presented.shown == shown }),
                  let player = screen.player else { return nil }
            return (player, screen.canvas, screen.faces)
        }
    }

    /// Batched version of [`drawing(for:)`] returning live drawing resources for
    /// all requested presentations in a single `inTurn` actor hop.
    package func drawings(for showns: [NuxMachineShown]) async -> [NuxMachineShown: NuxMachineScreenDrawing] {
        guard !showns.isEmpty else { return [:] }
        return await inTurn { _ in
            guard !closedScreen, !hasDeferredPictureRecoveryBlock else { return [:] }
            var result: [NuxMachineShown: NuxMachineScreenDrawing] = [:]
            result.reserveCapacity(showns.count)
            for shown in showns {
                if let screen = screens.first(where: { $0.presented.shown == shown }),
                   let player = screen.player {
                    result[shown] = NuxMachineScreenDrawing(
                        player: player,
                        canvas: screen.canvas,
                        faces: screen.faces
                    )
                }
            }
            return result
        }
    }

    /// The host saw the event `event`, with its `values` by name, at `now`
    /// (milliseconds since the Unix epoch), and the machine's rows for it
    /// are applied. What the machine did not deliver of the values is
    /// logged, a line for each. Required files for each newly presented page
    /// are acquired per screen inside [`sync`] without blocking the start on
    /// network downloads.
    ///
    /// A start that did not happen is no fault: no entry starts on the
    /// event, or the machine declined it for a reason that says nothing is
    /// wrong (`once`, `if`, `unstarted` and the rest). Then nothing is
    /// applied, the session holds what it held, and the owner hears
    /// [`notStarted`](NuxMachineEdgeReport.notStarted); the edge is not
    /// stopped, so a later start is delivered. A start declined for a
    /// reason that says something is wrong is a fault, `machine.declined`,
    /// whose detail names the reason.
    package func start(event: String, values: [NuxMachineNamedValue] = [], now: Int64) async {
        if let prepareClientReads {
            // Query `wait_reads` without holding the `inTurn` delivery lock
            // across the async client-read wait so `close()`, `environment()`,
            // and `presence()` remain responsive while StoreKit settles.
            let waitReads: [UInt32]? = await inTurn { _ in
                guard fault == nil, !closedScreen else { return nil }
                return (try? session.startEntryClientReads(for: event)) ?? []
            }
            guard let waitReads else { return }
            if !waitReads.isEmpty {
                await Self.waitForClientReads(
                    waitReads,
                    timeout: clientReadHoldTimeout,
                    sleep: sleep,
                    prepare: prepareClientReads
                )
                guard !Task.isCancelled else { return }
            }
        }
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                guard !closedScreen, fault == nil, !Task.isCancelled else { return }
                if let canStart, !(await canStart()) {
                    didNotStart(event, reason: "admission_invalidated", said: "server admission invalidated before start", &delivery)
                    return
                }
                let rows: [NuxMachineRow]
                do {
                    rows = try session.start(event: event, values: values, now: now)
                    logDropped(event)
                } catch NuxMachineError.notStarted(let reason) {
                    logDropped(event)
                    didNotStart(event, reason: reason, said: reason ?? "no reason given", &delivery)
                    return
                } catch NuxMachineError.unknownEvent {
                    didNotStart(event, reason: nil, said: "no entry starts on it", &delivery)
                    return
                } catch {
                    logDropped(event)
                    await refused(error, doing: "start on \(event)", now: now, &delivery)
                    return
                }
                await apply(rows, now: now, &delivery)
            }
        }
    }

    /// Bounded pre-start wait for `wait_reads` (`UNIV-6488`) using an
    /// unstructured race so a slow or hung StoreKit read never blocks past
    /// `timeout`.
    private static func waitForClientReads(
        _ readIds: [UInt32],
        timeout: TimeInterval,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void,
        prepare: @escaping @Sendable ([UInt32]) async -> Void
    ) async {
        guard timeout > 0 else { return }
        let race = BoundedWaitRace()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard race.install(continuation) else {
                    continuation.resume()
                    return
                }
                let workTask = Task {
                    await prepare(readIds)
                    race.finish()
                }
                let timerTask = Task {
                    do {
                        try await sleep(timeout)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    race.finish()
                }
                race.attach(work: workTask, timer: timerTask)
            }
        } onCancel: {
            race.finish()
        }
    }

    private final class BoundedWaitRace: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var continuation: CheckedContinuation<Void, Never>?
        private var workTask: Task<Void, Never>?
        private var timerTask: Task<Void, Never>?

        func install(_ continuation: CheckedContinuation<Void, Never>) -> Bool {
            lock.withLock {
                if finished { return false }
                self.continuation = continuation
                return true
            }
        }

        func attach(work: Task<Void, Never>, timer: Task<Void, Never>) {
            let cancelNow = lock.withLock { () -> Bool in
                if finished { return true }
                workTask = work
                timerTask = timer
                return false
            }
            if cancelNow {
                work.cancel()
                timer.cancel()
            }
        }

        func finish() {
            let taken = lock.withLock { () -> (CheckedContinuation<Void, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
                guard !finished else { return (nil, nil, nil) }
                finished = true
                defer {
                    continuation = nil
                    workTask = nil
                    timerTask = nil
                }
                return (continuation, workTask, timerTask)
            }
            taken.1?.cancel()
            taken.2?.cancel()
            taken.0?.resume()
        }
    }

    /// A record begins on `copy`, the copy the server gave a device that
    /// held none (`nux_machine_copy`), at `now`: a delivery like a start
    /// ([`start(event:values:now:)`]), with required files acquired per screen
    /// inside [`sync`]. A copy the session does not take (none, or one
    /// it may not open now) starts nothing and is no fault: nothing is
    /// applied and the owner hears
    /// [`notStarted`](NuxMachineEdgeReport.notStarted). Bytes that are no
    /// copy of this plan's record are a fault, `machine.bytes_refused`.
    package func copy(_ copy: Data, now: Int64) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                let rows: [NuxMachineRow]
                do {
                    rows = try session.copy(copy, now: now)
                    if rows.isEmpty, try !session.recordOpen() {
                        didNotStart("a copy", reason: "not_taken", said: "the copy was not taken", &delivery)
                        return
                    }
                } catch {
                    await refused(error, doing: "the copy", now: now, &delivery)
                    return
                }
                await apply(rows, now: now, &delivery)
            }
        }
    }

    /// Resumes an open standalone checkpoint previously restored on `session`
    /// (`nux_machine_resume`). Returns `true` when an open checkpoint resumed,
    /// or `false` when no resumable checkpoint was present (leaving the edge
    /// ready for `start(event:values:now:)`).
    package func resume(now: Int64) async -> Bool {
        await inTurn { turn in
            await deliver(turn, stopped: false) { delivery in
                let resumed: Bool
                let rows: [NuxMachineRow]
                do {
                    (resumed, rows) = try session.resume(now: now)
                } catch {
                    await refused(error, doing: "resume", now: now, &delivery)
                    return false
                }
                guard resumed else { return false }
                await apply(rows, now: now, &delivery)
                return true
            }
        }
    }

    /// Sets a host-supplied `resource client` named `name` from UTF-8 JSON
    /// `json` at `now` (`nux_machine_set_resource_json`), pre-start or
    /// reactively while a record is open. Atomic refusals (such as
    /// `unknownResource` or `resourceDoesNotFit`) are thrown back to the
    /// caller without faulting the running edge.
    package func setResourceJSON(name: String, json: String, now: Int64) async throws {
        let result: Result<Void, any Error> = await inTurn { turn in
            await deliver(turn, stopped: .failure(NuxMachineError.noRecord)) { delivery in
                let rows: [NuxMachineRow]
                do {
                    rows = try session.setResourceJSON(name: name, json: json, now: now)
                } catch let error as NuxMachineError {
                    if case .faulted = error {
                        await refused(error, doing: "set_resource", now: now, &delivery)
                    }
                    return .failure(error)
                } catch {
                    return .failure(error)
                }
                await apply(rows, now: now, &delivery)
                return .success(())
            }
        }
        try result.get()
    }

    /// Reads the plan's declared resources inside the edge's turn.
    package func declaredResources() async throws -> [NuxMachineResourceInfo] {
        try await inTurn { _ in try session.resources() }
    }

    /// Reads the plan's declared start entries inside the edge's turn.
    package func declaredStarts() async throws -> [NuxMachineStart] {
        try await inTurn { _ in try session.starts() }
    }

    /// Reads and clears the last non-fatal refusal recorded during a driver round.
    package func takeRoundRefusal() async throws -> NuxMachineError? {
        try await inTurn { _ in try session.takeRoundRefusal() }
    }

    /// Whether the session's open native record is waiting on a hosted `surface="web"` handoff.
    package func isWaitingWebSurface() async -> Bool {
        await inTurn { _ in
            (try? session.isWaitingWebSurface()) ?? false
        }
    }

    /// Resumes an open native session waiting on a hosted `surface="web"` handoff.
    /// Non-fatal refusals return `false` without faulting the running edge so the host
    /// can recover or keep waiting cleanly.
    package func webSurfaceResume(
        route: String,
        params: [String] = [],
        stateJSON: String = "",
        mode: NuxMachineWebReturnMode = .replace,
        now: Int64
    ) async -> Bool {
        await inTurn { turn in
            await deliver(turn, stopped: false) { delivery in
                let rows: [NuxMachineRow]
                do {
                    rows = try session.webSurfaceResume(
                        route: route,
                        params: params,
                        stateJSON: stateJSON,
                        mode: mode,
                        now: now
                    )
                } catch let error as NuxMachineError {
                    if case .faulted = error {
                        await refused(error, doing: "web_surface_resume", now: now, &delivery)
                    } else {
                        Self.logger.warning("web_surface_resume rejected (\(error.code, privacy: .public)) for route \(route, privacy: .public)")
                    }
                    return false
                } catch {
                    Self.logger.warning("web_surface_resume failed for route \(route, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    return false
                }
                log.append(.webSurfaceResume(route: route, params: params, mode: mode))
                await apply(rows, now: now, &delivery)
                return true
            }
        }
    }

    /// Cancels a pending hosted `surface="web"` handoff, rolling back slots changed by
    /// the transition step while keeping the held native route mounted.
    package func webSurfaceCancel(now: Int64) async -> Bool {
        await inTurn { turn in
            await deliver(turn, stopped: false) { delivery in
                let rows: [NuxMachineRow]
                do {
                    rows = try session.webSurfaceCancel(now: now)
                } catch let error as NuxMachineError {
                    if case .faulted = error {
                        await refused(error, doing: "web_surface_cancel", now: now, &delivery)
                    } else {
                        Self.logger.warning("web_surface_cancel rejected (\(error.code, privacy: .public))")
                    }
                    return false
                } catch {
                    Self.logger.warning("web_surface_cancel failed: \(error.localizedDescription, privacy: .public)")
                    return false
                }
                log.append(.webSurfaceCancel)
                await apply(rows, now: now, &delivery)
                return true
            }
        }
    }

    /// Loads and caches the plan's immutable scene asset table and intrinsic
    /// dimensions once per edge. Rejects confirmed legacy binary scene records
    /// before any asset downloads or recovery flows are scheduled.
    private func loadSceneAssetCatalog() throws -> SceneAssetCatalog {
        if let cached = sceneAssetCatalog {
            return cached
        }
        let hasRecords = try? session.hasSceneRecords()
        if hasRecords == true {
            throw NuxMachineEdgeFault(
                code: "edge.unsupported-records",
                detail: "legacy binary scene records are not supported; expected an empty command-built surface"
            )
        }
        let assets = try session.sceneAssets()
        let dimensions = try (0..<assets.count).map { try session.sceneAssetDimensions(at: $0) }
        let catalog = SceneAssetCatalog(
            recordsEmpty: hasRecords == false,
            assets: assets,
            dimensions: dimensions
        )
        sceneAssetCatalog = catalog
        return catalog
    }

    /// Resolves the sorted, deduplicated original global asset ordinals
    /// (`0..<catalog.assets.count`) required by `route` (including
    /// `Presentation::in_scene()` transitions: `fade`, `none`, `custom`).
    /// Fails closed to the full asset list whenever `recordsEmpty` is `false`
    /// or `nux_machine_scene_screen_assets` reports an
    /// error or out-of-range ordinal.
    private func resolveAssetOrdinals(for route: String, catalog: SceneAssetCatalog) -> [Int] {
        guard !catalog.assets.isEmpty else { return [] }
        guard catalog.recordsEmpty else {
            return Array(0..<catalog.assets.count)
        }
        if let cached = routeAssetOrdinalsCache[route] {
            return cached
        }
        let resolved: [Int]
        do {
            let raw = try session.sceneScreenAssets(for: route)
            if raw.allSatisfy({ $0 >= 0 && $0 < catalog.assets.count }) {
                var seen = Set<Int>()
                var deduped: [Int] = []
                deduped.reserveCapacity(raw.count)
                for ordinal in raw where seen.insert(ordinal).inserted {
                    deduped.append(ordinal)
                }
                deduped.sort()
                resolved = deduped
            } else {
                Self.logger.warning(
                    "sceneScreenAssets returned out-of-range ordinal for route \(route, privacy: .public); failing closed to all assets"
                )
                resolved = Array(0..<catalog.assets.count)
            }
        } catch {
            Self.logger.info(
                "sceneScreenAssets unavailable for route \(route, privacy: .public) (\(String(describing: error), privacy: .public)); failing closed to all assets"
            )
            resolved = Array(0..<catalog.assets.count)
        }
        routeAssetOrdinalsCache[route] = resolved
        return resolved
    }

    /// Partitions ONLY the global ordinals required for `route` into blocking
    /// Tier-1 structural requests, non-blocking Tier-2 sized placeholder
    /// pictures, and non-blocking Tier-2 videos.
    private func screenAssetScope(for route: String, catalog: SceneAssetCatalog) -> ScreenAssetScope {
        let ordinals = resolveAssetOrdinals(for: route, catalog: catalog)
        var required: [AssetRequest] = []
        var requiredSet: Set<AssetRequest> = []
        var deferred: [DeferredPicture] = []
        var videos: [String] = []
        var allRequests: Set<AssetRequest> = []
        for position in ordinals {
            let asset = catalog.assets[position]
            switch asset {
            case .platformFont:
                break
            case .font(let path), .script(let path), .model3d(let path), .audio(let path):
                let req = AssetRequest(path: path, kind: .file)
                required.append(req)
                requiredSet.insert(req)
                allRequests.insert(req)
            case .picture(let path):
                let req = AssetRequest(path: path, kind: .file)
                allRequests.insert(req)
                let dims = position < catalog.dimensions.count
                    ? catalog.dimensions[position]
                    : (width: 0, height: 0)
                if allowPlaceholderImages && catalog.recordsEmpty && dims.width > 0 && dims.height > 0 {
                    deferred.append(DeferredPicture(path: path, width: dims.width, height: dims.height))
                } else {
                    required.append(req)
                    requiredSet.insert(req)
                }
            case .shader(let path):
                let req = AssetRequest(path: path, kind: .shader)
                required.append(req)
                requiredSet.insert(req)
                allRequests.insert(req)
            case .video(let path):
                videos.append(path)
                allRequests.insert(AssetRequest(path: path, kind: .video))
            }
        }
        // If a picture path appears both with known and unknown (0x0)
        // dimensions, keep it strictly blocking in `required`.
        let filteredDeferred = deferred.filter {
            !requiredSet.contains(AssetRequest(path: $0.path, kind: .file))
        }
        let deferredRequestSet = Set(filteredDeferred.map { AssetRequest(path: $0.path, kind: .file) })
        return ScreenAssetScope(
            ordinals: ordinals,
            ordinalSet: Set(ordinals),
            required: required,
            deferredPictures: filteredDeferred,
            deferredPictureRequests: deferredRequestSet,
            videoPaths: videos,
            allRequests: allRequests
        )
    }

    /// Performs bounded Tier-0 synchronous cache lookup strictly for `scope`'s
    /// required, deferred-picture, and video assets — never reading or
    /// blocking on off-screen Screen 2+ assets.
    private func populateCachedAssetsSync(for scope: ScreenAssetScope, remainingSyncBytes: inout Int) {
        // Tier-0 bounded synchronous cache lookup: populate verified on-disk
        // structural assets (and small cached visual images) strictly for THIS
        // page's scope BEFORE `open()` evaluates readiness so warm launches
        // never enter `.held` or show a shimmer, while keeping off-screen
        // assets, large cached media, and videos off synchronous reads.
        for request in scope.required where supplied[request] == nil && failed[request] == nil {
            if let existingPriority = fetchingPriority[request], existingPriority <= .critical {
                continue
            }
            guard remainingSyncBytes > 0 else { break }
            let limit = min(Self.maxSyncAssetBytes, remainingSyncBytes)
            let lookup: (data: Data?, bytesRead: Int)
            switch request.kind {
            case .file:
                lookup = bytes.cachedBytesSyncWithCost(for: request.path, maxBytes: limit)
            case .shader:
                lookup = bytes.cachedShaderBytesSyncWithCost(for: request.path, maxBytes: limit)
            case .video:
                lookup = (nil, 0)
            }
            remainingSyncBytes = max(0, remainingSyncBytes - lookup.bytesRead)
            if let cached = lookup.data, !cached.isEmpty {
                cancelFetch(for: request)
                supplied[request] = cached
            }
        }
        for picture in scope.deferredPictures {
            let request = AssetRequest(path: picture.path, kind: .file)
            guard supplied[request] == nil, failed[request] == nil else { continue }
            if let existingPriority = fetchingPriority[request], existingPriority <= .visible {
                continue
            }
            guard remainingSyncBytes > 0 else { break }
            let limit = min(Self.maxSyncAssetBytes, remainingSyncBytes)
            let lookup = bytes.cachedBytesSyncWithCost(for: request.path, maxBytes: limit)
            remainingSyncBytes = max(0, remainingSyncBytes - lookup.bytesRead)
            if let cached = lookup.data, !cached.isEmpty {
                cancelFetch(for: request)
                supplied[request] = cached
            }
        }
        for path in scope.videoPaths {
            let request = AssetRequest(path: path, kind: .video)
            guard supplied[request] == nil, suppliedVideoURLs[request] == nil, failed[request] == nil else { continue }
            if let cachedURL = bytes.cachedFileURLSync(for: path), Self.isNonEmptyLocalFile(cachedURL) {
                cancelFetch(for: request)
                suppliedVideoURLs[request] = cachedURL
            }
        }
    }

    /// Cooperatively promotes all already in-flight lower-priority fetches
    /// across `scopes` atomically as a single batch BEFORE any brand-new
    /// foreground fetches are scheduled, so every sibling in the arriving batch
    /// is foreground-protected before any scheduler preemption pass runs.
    private func promoteInFlightAssets(for scopes: [ScreenAssetScope]) {
        var targetPriorityByRequest: [AssetRequest: NuxMachineAssetPriority] = [:]
        var orderedRequests: [AssetRequest] = []

        func consider(_ request: AssetRequest, priority: NuxMachineAssetPriority) {
            guard let existingPriority = fetchingPriority[request],
                  existingPriority > priority else {
                return
            }
            if let currentTarget = targetPriorityByRequest[request] {
                if priority < currentTarget {
                    targetPriorityByRequest[request] = priority
                }
            } else {
                targetPriorityByRequest[request] = priority
                orderedRequests.append(request)
            }
        }

        for scope in scopes {
            for request in scope.required where supplied[request] == nil && failed[request] == nil && fetching[request] != nil {
                consider(request, priority: .critical)
            }
            for picture in scope.deferredPictures {
                let request = AssetRequest(path: picture.path, kind: .file)
                if supplied[request] == nil && failed[request] == nil && fetching[request] != nil {
                    consider(request, priority: .visible)
                }
            }
            for path in scope.videoPaths {
                let request = AssetRequest(path: path, kind: .video)
                if supplied[request] == nil && suppliedVideoURLs[request] == nil && failed[request] == nil && fetching[request] != nil {
                    consider(request, priority: .visible)
                }
            }
        }

        guard !orderedRequests.isEmpty else { return }

        // Register batch foreground protections FIRST before publishing promoted
        // priorities into shared `FetchPriorityBox`es, so a not-yet-started task
        // cannot read a promoted priority and preempt a sibling before the whole
        // batch is protected.
        var batch: [NuxMachineAssetPromotion] = []
        batch.reserveCapacity(orderedRequests.count)
        for request in orderedRequests {
            guard let targetPriority = targetPriorityByRequest[request],
                  let fetchID = fetchingID[request] else {
                continue
            }
            batch.append(NuxMachineAssetPromotion(path: request.path, fetchID: fetchID, priority: targetPriority))
        }

        let promotedIDs = batch.isEmpty ? Set<UUID>() : bytes.promoteBatch(batch)
        for request in orderedRequests {
            guard let targetPriority = targetPriorityByRequest[request] else { continue }
            if let fetchID = fetchingID[request], promotedIDs.contains(fetchID) {
                fetchingPriorityBox[request]?.promote(to: targetPriority)
                fetchingPriority[request] = targetPriority
            } else {
                ask(request, priority: targetPriority)
            }
        }
    }

    /// Schedules remaining uncached (or oversized) assets for `scope`
    /// asynchronously with explicit priority tiers: `P0` (`.critical`) for
    /// blocking structural assets, `P1` (`.visible`) for deferred sized
    /// pictures and videos.
    private func scheduleUncachedAssets(for scope: ScreenAssetScope) {
        for request in scope.required where supplied[request] == nil && failed[request] == nil {
            ask(request, priority: .critical)
        }
        for picture in scope.deferredPictures {
            let request = AssetRequest(path: picture.path, kind: .file)
            if supplied[request] == nil && failed[request] == nil {
                ask(request, priority: .visible)
            }
        }
        for path in scope.videoPaths {
            let request = AssetRequest(path: path, kind: .video)
            if supplied[request] == nil && suppliedVideoURLs[request] == nil && failed[request] == nil {
                ask(request, priority: .visible)
            }
        }
    }

    /// Schedules uncached off-screen assets (not referenced by any currently
    /// mounted page) at Tier-3 `.prefetch` (`P2`) priority without performing
    /// synchronous disk reads or affecting active-screen readiness.
    private func prefetchOffscreenAssets(catalog: SceneAssetCatalog) {
        guard allowPlaceholderImages, catalog.recordsEmpty, !screens.isEmpty else { return }
        var activeOrdinals = Set<Int>()
        for screen in screens {
            activeOrdinals.formUnion(screen.assetScope.ordinalSet)
        }
        var seen = Set<AssetRequest>()
        for (position, asset) in catalog.assets.enumerated() where !activeOrdinals.contains(position) {
            let request: AssetRequest
            switch asset {
            case .platformFont:
                continue
            case .font(let path), .picture(let path), .script(let path), .model3d(let path), .audio(let path):
                request = AssetRequest(path: path, kind: .file)
            case .shader(let path):
                request = AssetRequest(path: path, kind: .shader)
            case .video(let path):
                request = AssetRequest(path: path, kind: .video)
            }
            guard seen.insert(request).inserted else { continue }
            guard supplied[request] == nil,
                  suppliedVideoURLs[request] == nil,
                  failed[request] == nil,
                  fetching[request] == nil else {
                continue
            }
            ask(request, priority: .prefetch)
        }
    }

    /// A call of the device's on the session this edge holds
    /// (`nux_machine.h`, THE DEVICE AND THE SERVER), at `now`, in a turn:
    /// `body` makes it and gives back its answer and the rows it left. The
    /// rows are applied as a delivery's, so what they show is shown and the
    /// owner hears the report; the disk is written after. Once the edge has
    /// stopped or closed, the call is still made, since the device's talk
    /// with the server outlives the record, and the disk written and its
    /// tracks handed, but its rows go to no one. A refusal is thrown to the caller and stops
    /// nothing here, but for a call that ended the session: its rows, which
    /// end in its fault, are applied as any delivery's fault is, so the
    /// record ends in it, and the refusal is thrown too.
    package func server<Value: Sendable>(
        now: Int64, _ body: @Sendable (NuxMachineSession) throws -> (Value, [NuxMachineRow])
    ) async throws -> Value {
        guard let value = try await server(now: now, when: { true }, body) else {
            throw CancellationError()
        }
        return value
    }

    /// Like [`server(now:_:)`], but checks `admitted` inside the edge's turn
    /// right before invoking `body`: when `admitted()` returns `false`, nothing
    /// runs on the session and `nil` is returned without writing the disk or
    /// syncing.
    package func server<Value: Sendable>(
        now: Int64,
        when admitted: @Sendable () -> Bool,
        _ body: @Sendable (NuxMachineSession) throws -> (Value, [NuxMachineRow])
    ) async throws -> Value? {
        try await inTurn { turn in
            guard admitted() else { return nil }
            guard fault == nil, !closedScreen else {
                let (value, rows) = try body(session)
                if !rows.isEmpty {
                    Self.logger.info("server call on a stopped edge: \(rows.count) rows go to no one")
                }
                if keepDisk?(try session.disk()) == true { handTracks() }
                return value
            }
            var outcome: Result<Value, any Error> = .failure(CancellationError())
            await deliver(turn, stopped: ()) { delivery in
                do {
                    let (value, rows) = try body(session)
                    outcome = .success(value)
                    await apply(rows, now: now, &delivery)
                } catch {
                    outcome = .failure(error)
                    if case NuxMachineError.faulted = error {
                        await refused(error, doing: "the device's call", now: now, &delivery)
                    }
                }
            }
            return try outcome.get()
        }
    }

    /// What the last start on `event` did not deliver of its values, one
    /// line each, for the log.
    private func logDropped(_ event: String) {
        for line in session.dropped.split(separator: "\n") {
            Self.logger.info("start on \(event, privacy: .public): value \(line, privacy: .public)")
        }
    }

    /// The start on `event` did not happen, for `reason` (`said` in words
    /// for the log), and nothing is wrong: one info line, and the delivery's
    /// report says so. Nothing is applied and nothing stops.
    private func didNotStart(_ event: String, reason: String?, said: String, _ delivery: inout Delivery) {
        Self.logger.info("start on \(event, privacy: .public) did not happen: \(said, privacy: .public)")
        delivery.didNotStart(reason: reason)
    }

    private static let logger = Logger(subsystem: "io.nuxie.sdk", category: "NuxMachine")

    /// One frame. `now` is the clock the machine reads, and `elapsedSeconds`
    /// the time the engine advances by. The frame's turn delivers the frame;
    /// then, when the byte source answered before the turn began, one
    /// delivery that acts on its answers ([`settleAssets`]); then each store
    /// answer that arrived before the turn began, each as its own delivery.
    /// A player that the byte source's answers open is stepped by the next
    /// frame, so its host can size it first.
    ///
    /// `pointers` touched the Screen of the presentation `touched`: the one
    /// the person's view showed when they arrived. They reach the engine
    /// only while the edge holds that presentation when the frame steps it;
    /// a delivery since (a wake that ended it, or replaced it with another)
    /// leaves them going to no one, recorded as dropped, and the frame runs
    /// without them. Pointers that touched no presentation go to no one
    /// either.
    ///
    /// `semanticTaps` are a screen reader's taps on that same presentation,
    /// each on one node of the snapshot it was asked of, and go where its
    /// pointers go. Each is queued on the presentation's player before the
    /// step that carries the pointers, so the node's own listener hears it
    /// in that step. One the engine refuses (the snapshot is no longer the
    /// player's, or the node is gone or offers no tap) is recorded as
    /// [`refusedSemanticTap`](NuxMachineEdgeEntry.refusedSemanticTap) and
    /// dropped, never sent as a touch.
    ///
    /// `scrolls` are a screen reader's moves of that presentation's
    /// `scroll`s, a reveal or a page, each asked of a snapshot, and go where
    /// its pointers go. Each is sent to the player after the taps and before
    /// the step; what came of each is in the frame's
    /// [`scrolled`](NuxMachineFrame.scrolled), and one the engine refuses
    /// is also recorded as
    /// [`refusedScroll`](NuxMachineEdgeEntry.refusedScroll).
    @discardableResult
    package func frame(
        pointers: [NuxieNativePointerEvent] = [],
        semanticTaps: [NuxMachineSemanticTap] = [],
        scrolls: [NuxMachineScrollRequest] = [],
        focusInputs: [NuxieNativeFocusInput] = [],
        textEdits: [NuxieNativeTextEdit] = [],
        on touched: NuxMachineShown? = nil,
        elapsedSeconds: Float,
        now: Int64
    ) async -> NuxMachineFrame {
        await frameWithDrawings(
            pointers: pointers,
            semanticTaps: semanticTaps,
            scrolls: scrolls,
            focusInputs: focusInputs,
            textEdits: textEdits,
            on: touched,
            elapsedSeconds: elapsedSeconds,
            now: now
        ).frame
    }

    /// Runs one frame turn and returns both the [`NuxMachineFrame`] and the
    /// live player snapshots before and after the frame's deliveries in the
    /// same `inTurn`, eliminating separate per-screen actor hops on every tick.
    package func frameWithDrawings(
        pointers: [NuxieNativePointerEvent] = [],
        semanticTaps: [NuxMachineSemanticTap] = [],
        scrolls: [NuxMachineScrollRequest] = [],
        focusInputs: [NuxieNativeFocusInput] = [],
        textEdits: [NuxieNativeTextEdit] = [],
        on touched: NuxMachineShown? = nil,
        elapsedSeconds: Float,
        now: Int64
    ) async -> NuxMachineFrameStepResult {
        await inTurn { turn in
            var preStepPlayers: [NuxMachineShown: NuxieNativeRuntime] = [:]
            if !closedScreen && !hasDeferredPictureRecoveryBlock {
                preStepPlayers.reserveCapacity(screens.count)
                for screen in screens {
                    if let player = screen.player {
                        preStepPlayers[screen.presented.shown] = player
                    }
                }
            }
            // Answers that arrive during this turn wait for the next frame.
            let answers = mailbox
            mailbox = []
            let news = assetNews
            assetNews = false
            let stopped = Stepped(reported: [], keepGoing: false,
                                  scrolled: scrolls.map { NuxMachineScrolled($0, .refused) }, covered: [:])
            let stepped = await deliver(turn, stopped: stopped) { delivery in
                if news {
                    // Hot-swap newly arrived deferred Tier-2 pictures onto
                    // already-open live players BEFORE `step(...)` so the
                    // woken frame immediately syncs and draws the upgraded
                    // GPU texture on this very VSYNC, or demote to recovery
                    // immediately if a deferred picture failed verification.
                    await upgradeDeferredPicturesOnOpenScreens(&delivery)
                }
                var forwarded = Input(
                    pointers: pointers,
                    semanticTaps: semanticTaps,
                    scrolls: scrolls,
                    focusInputs: focusInputs,
                    textEdits: textEdits
                )
                var dropped: [NuxMachineScrolled] = []
                if !forwarded.isEmpty, touched == nil || !holds(touched) {
                    log.append(.droppedTouches(touched))
                    dropped = scrolls.map { NuxMachineScrolled($0, .refused) }
                    forwarded = Input()
                } else if !forwarded.isEmpty, let touched, !hasDeferredPictureRecoveryBlock, stepping(touched) {
                    log.append(.touchesDuringStep(touched))
                    dropped = scrolls.map { NuxMachineScrolled($0, .refused) }
                    forwarded = Input()
                }
                var result = await step(forwarded, on: touched, elapsedSeconds: elapsedSeconds, now: now, &delivery)
                result.scrolled = dropped + result.scrolled
                return result
            }
            if news {
                await deliver(turn, stopped: ()) { delivery in
                    await settleAssets(&delivery)
                }
            }
            for arrived in answers {
                await deliver(turn, stopped: ()) { delivery in
                    await answer(arrived, now: now, &delivery)
                }
            }
            let stepping = Set(screens.filter { $0.step != nil }.map(\.presented.shown))
            let frame = NuxMachineFrame(reported: stepped.reported, keepGoing: stepped.keepGoing,
                                        scrolled: stepped.scrolled, settled: stepped.settled,
                                        islands: stepped.islands, drawnFields: stepped.drawnFields,
                                        covered: stepped.covered,
                                        stepping: closedScreen ? [] : stepping,
                                        takenPointers: stepped.takenPointers,
                                        touchesForwarded: stepped.touchesForwarded,
                                        textEditsDeferred: stepped.textEditsDeferred)
            var postDrawings: [NuxMachineShown: NuxMachineScreenDrawing] = [:]
            if !closedScreen && !hasDeferredPictureRecoveryBlock {
                postDrawings.reserveCapacity(screens.count)
                for screen in screens {
                    if let player = screen.player {
                        postDrawings[screen.presented.shown] = NuxMachineScreenDrawing(
                            player: player,
                            canvas: screen.canvas,
                            faces: screen.faces
                        )
                    }
                }
            }
            return NuxMachineFrameStepResult(
                frame: frame,
                preStepPlayers: preStepPlayers,
                drawings: postDrawings
            )
        }
    }

    /// Report a host-measured intrinsic natural size (in points) for a platform
    /// control island on `page`, triggering a `dt = 0` settle step and asking
    /// for a redraw frame when the size changed.
    @discardableResult
    package func setIslandNaturalSize(
        _ object: NuxieNativeSceneObject,
        size: CGSize?,
        on page: NuxMachineShown,
        now: Int64
    ) async -> Bool {
        await inTurn { turn in
            await deliver(turn, stopped: false) { delivery in
                guard let index = screens.firstIndex(where: { $0.presented.shown == page }),
                      let player = screens[index].player else {
                    return false
                }
                if screens[index].naturalSizes[object] == size {
                    return false
                }
                do {
                    try await player.setIslandNaturalSize(object, size: size)
                } catch {
                    fail(NuxMachineEdgeFault(code: "engine.island",
                        detail: "set island natural size on \(page.instance): \(error)"), &delivery)
                    return false
                }
                screens[index].naturalSizes[object] = size
                screens[index].undrawn = true
                var scrolled: [NuxMachineScrolled] = []
                do {
                    try session.setNow(now)
                } catch {
                    await refused(error, doing: "the moment \(now)", now: now, &delivery)
                    return false
                }
                _ = await stepPlayer(player, of: page, Input(), elapsedSeconds: 0, now: now,
                                     scrolled: &scrolled, &delivery)
                frameAsks.ask()
                return fault == nil
            }
        }
    }

    /// The moment the record asked for with its last `wake at` has come:
    /// the machine's rows for it are applied. A host's timer delivers it;
    /// the edge keeps no clock of its own.
    ///
    /// `now` must be that moment. The machine takes a wake only at the
    /// moment it last asked for, and no event earlier than its last step; a
    /// wake at any other moment changes nothing. So a host delivers a wake
    /// before any frame or close whose `now` has passed its moment, and one
    /// that comes back late delivers each wake at its own moment, in order.
    package func wake(now: Int64) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                let rows: [NuxMachineRow]
                do {
                    rows = try session.wake(now: now)
                } catch {
                    await refused(error, doing: "wake", now: now, &delivery)
                    return
                }
                await apply(rows, now: now, &delivery)
            }
        }
    }

    /// The person is in the app (`here` true) or has left it, at `now`: a
    /// delivery like a wake. Leaving tells an open record she is away. Coming
    /// back delivers, inside this one call, each wake the record asked for at
    /// or before `now`, at its own moment and with her still away, and then
    /// tells the record she is here; their rows arrive together, in order,
    /// and are applied as a wake's are, so the last `wake at` among them is
    /// the one the record waits for. The same value again changes nothing.
    ///
    /// `now` follows the same rule as a wake's. A host tells it before
    /// delivering any wake of its own at that moment, so the missed wakes
    /// are judged with her away.
    package func presence(here: Bool, now: Int64) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                if !here, activeEngineDragShown != nil {
                    clearActiveEngineDrag()
                    do {
                        try session.setNow(now)
                        try session.presentationForceSettleInteractive()
                        invalidatePresentedCache()
                        let settleRows = try session.rows()
                        if !settleRows.isEmpty {
                            await apply(settleRows, now: now, &delivery)
                            guard fault == nil else { return }
                        }
                    } catch NuxMachineError.ended, NuxMachineError.noRecord {
                        // Nothing to settle if the session or record already ended.
                    } catch {
                        await refused(error, doing: "presentationForceSettleInteractive", now: now, &delivery)
                        return
                    }
                }
                let rows: [NuxMachineRow]
                do {
                    rows = try session.presence(here: here, now: now)
                } catch {
                    await refused(error, doing: "presence", now: now, &delivery)
                    return
                }
                isHere = here
                presenceFlag.isHere = here
                await scene3dAudio?.setPausedAsync(shouldPauseAudio)
                log.append(.presence(here: here))
                await apply(rows, now: now, &delivery)
            }
        }
    }

    /// What the host says of the world changed, at `now` (`nux_machine.h`,
    /// THE WORLD): whether the screen is clear of another Experience's page,
    /// whether the device has a connection, or the person's clock. A
    /// delivery like a wake: with a record open it is told, and its rows are
    /// applied; before the first start the session keeps it. The same value
    /// again does nothing.
    package func world(_ word: NuxMachineWorldWord, now: Int64) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                let rows: [NuxMachineRow]
                do {
                    switch word {
                    case .clear(let clear): rows = try session.clear(clear, now: now)
                    case .online(let online): rows = try session.online(online, now: now)
                    case .clock(let clock): rows = try session.clock(clock, now: now)
                    }
                } catch {
                    await refused(error, doing: "the world", now: now, &delivery)
                    return
                }
                log.append(.world(word))
                await apply(rows, now: now, &delivery)
            }
        }
    }

    /// The client's environment is now `environment`, at `now`: a delivery
    /// like a wake. Before the first start the session keeps it and the
    /// start's first frame is drawn in it; with a record open, what follows
    /// it is written in each presentation's next round, and the edge asks
    /// for the frame that draws it ([`waitsForFrame`]). The same environment
    /// again writes nothing. One environment holds for the whole session:
    /// every presentation of it, sheets and covers alike, is drawn in it.
    ///
    /// `now` follows the same rule as a wake's: no earlier than the last
    /// call that handed in a moment.
    package func environment(_ environment: NuxMachineEnvironment, now: Int64) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                let environmentChanged = lastEnvironment != environment
                lastReduceMotion = environment.reduceMotion
                lastReduceTransparency = environment.reduceTransparency
                for screen in screens {
                    if let player = screen.player {
                        try? await player.setReduceMotion(environment.reduceMotion)
                        try? await player.setReduceTransparency(environment.reduceTransparency)
                    }
                }
                let rows: [NuxMachineRow]
                do {
                    rows = try session.environment(environment, now: now)
                } catch {
                    await refused(error, doing: "the environment", now: now, &delivery)
                    return
                }
                lastEnvironment = environment
                log.append(.environment(environment))
                await apply(rows, now: now, &delivery)
                if environmentChanged, fault == nil, !screens.isEmpty {
                    await refreshComponentArtboardsOnOpenScreens(now: now, &delivery)
                }
            }
        }
    }

    /// The presentation `shown` is now shown in `place`, at `now`: a
    /// delivery like a close. Each presentation is told its own, before its
    /// first frame is drawn and again whenever its insets or its size
    /// change; what follows it is written in that presentation's next round,
    /// and the edge asks for the frame that draws it ([`waitsForFrame`]). The
    /// same place again writes nothing, and a place writes nothing on
    /// another presentation. The edge holds no rule about which insets a
    /// presentation gets: its owner says.
    ///
    /// A presentation the edge no longer holds takes no place: the place
    /// leaves with its presentation, and a late one is recorded as dropped.
    /// `now` follows the same rule as a wake's.
    package func place(_ place: NuxMachineScreenPlace, for shown: NuxMachineShown, now: Int64) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                guard holds(shown) else {
                    log.append(.droppedPlace(shown))
                    return
                }
                let validPlaceSize: (width: Float, height: Float)?
                if place.width.isFinite, place.width > 0, place.height.isFinite, place.height > 0 {
                    let size = (width: Float(place.width), height: Float(place.height))
                    validPlaceSize = size
                    lastKnownViewportSize = size
                    if let index = screens.firstIndex(where: { $0.presented.shown == shown }) {
                        screens[index].lastPlaceSize = size
                    }
                } else {
                    validPlaceSize = nil
                }
                let rows: [NuxMachineRow]
                do {
                    rows = try session.place(place, for: shown.instance, now: now)
                } catch {
                    await refused(error, doing: "the place of \(shown.instance)", now: now, &delivery)
                    return
                }
                log.append(.place(shown, place))
                await apply(rows, now: now, &delivery)
                if let size = validPlaceSize,
                   fault == nil,
                   isShowing(shown),
                   let index = screens.firstIndex(where: { $0.presented.shown == shown }),
                   screens[index].player != nil,
                   screens[index].componentArtboardsMaterialized
                {
                    let materialized = screens[index].materializedComponentArtboardsSize
                    if materialized?.width != size.width || materialized?.height != size.height {
                        await refreshComponentArtboards(forScreenAt: index, fallback: size, now: now, &delivery)
                    }
                }
            }
        }
    }

    /// The person closed the presentation `closing` with a system gesture.
    /// One the edge no longer holds (the machine closed it first, or its
    /// Journey is over) takes no close: it is recorded as dropped.
    package func closed(_ closing: NuxMachineShown, now: Int64) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                guard holds(closing) else {
                    log.append(.droppedClose(closing))
                    return
                }
                let rows: [NuxMachineRow]
                do {
                    rows = try session.closed(instance: closing.instance, now: now)
                } catch {
                    await refused(error, doing: "closed", now: now, &delivery)
                    return
                }
                await apply(rows, now: now, &delivery)
            }
        }
    }

    /// The person asked to try again: a delivery that asks the byte source
    /// again for each path that failed, and only those. The answers kept
    /// stay kept, and asks still in flight are not made twice. The owner is
    /// told the files are being waited for again.
    package func refreshAssets() async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { _ in
                var retried = Set<AssetRequest>()
                for screen in screens {
                    for request in screen.assetScope.required where failed[request] != nil && retried.insert(request).inserted {
                        failed[request] = nil
                        ask(request, priority: .critical)
                    }
                    for picture in screen.assetScope.deferredPictures {
                        let request = AssetRequest(path: picture.path, kind: .file)
                        if failed[request] != nil && retried.insert(request).inserted {
                            failed[request] = nil
                            ask(request, priority: blockingAfterFailure.contains(request) ? .critical : .visible)
                        }
                    }
                    for path in screen.assetScope.videoPaths {
                        let request = AssetRequest(path: path, kind: .video)
                        if failed[request] != nil && retried.insert(request).inserted {
                            failed[request] = nil
                            ask(request, priority: .visible)
                        }
                    }
                }
                recomputeBlockingAssetFailures()
            }
        }
    }

    /// The host cannot go on with the open record, for the reason `fault`,
    /// at `now`: the person closed the loading screen of a presentation held
    /// for its files. A delivery like a close: the session's rows (a dismiss,
    /// then an end in the fault) are applied, so the edge stops on the
    /// record's own fault and the sync closes everything. The session reads
    /// no clock for it; `now` is the moment the delivery is made at, as for
    /// a close.
    ///
    /// With no presentation held for its files, every page has opened and
    /// there is nothing to give up on: it is recorded as dropped and goes to
    /// no one.
    package func hostFault(_ fault: NuxMachineHostFault, now: Int64) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                if fault == .firstFrameDeadline,
                   !screens.contains(where: { $0.player == nil }),
                   !hasDeferredPictureRecoveryBlock {
                    log.append(.droppedExit)
                    return
                }
                let rows: [NuxMachineRow]
                do {
                    rows = try session.hostFault(fault)
                } catch {
                    await refused(error, doing: "the host's fault \(fault)", now: now, &delivery)
                    return
                }
                await apply(rows, now: now, &delivery)
            }
        }
    }

    /// Begin (or re-catch mid-settle) a Wake-Beneath Lazy-Commit interactive back
    /// or dismiss gesture on an in-scene `"custom"` or `"fade"` route
    /// (`nux_machine_presentation_begin_interactive`).
    @discardableResult
    package func presentationBeginInteractive(
        journey: UInt64,
        instance: UInt64,
        gesture: NuxMachineSwipeGesture,
        now: Int64
    ) async -> Bool {
        await inTurn { turn in
            await deliver(turn, stopped: false) { delivery in
                do {
                    try session.setNow(now)
                    let started = try session.presentationBeginInteractive(
                        journey: journey,
                        instance: instance,
                        gesture: gesture
                    )
                    invalidatePresentedCache()
                    if started {
                        let rows = try session.rows()
                        if !rows.isEmpty { await apply(rows, now: now, &delivery) }
                    }
                    return started
                } catch NuxMachineError.unknownInstance, NuxMachineError.ended {
                    return false
                } catch {
                    await refused(error, doing: "presentationBeginInteractive on \(instance)", now: now, &delivery)
                    return false
                }
            }
        }
    }

    /// Drive an active interactive presentation at finger `progress`
    /// (`nux_machine_presentation_scrub`).
    @discardableResult
    package func presentationScrub(journey: UInt64, instance: UInt64, progress: Float, now: Int64) async -> Bool {
        guard progress.isFinite else { return false }
        return await inTurn { turn in
            await deliver(turn, stopped: false) { delivery in
                do {
                    try session.setNow(now)
                    try session.presentationScrub(journey: journey, instance: instance, progress: progress)
                    invalidatePresentedCache()
                    let rows = try session.rows()
                    if !rows.isEmpty { await apply(rows, now: now, &delivery) }
                    return true
                } catch NuxMachineError.unknownInstance, NuxMachineError.ended {
                    return false
                } catch {
                    await refused(error, doing: "presentationScrub on \(instance)", now: now, &delivery)
                    return false
                }
            }
        }
    }

    /// Release an interactively scrubbed presentation to settle via analytical
    /// 3-regime damped spring (`nux_machine_presentation_release`).
    @discardableResult
    package func presentationRelease(
        journey: UInt64,
        instance: UInt64,
        commit: Bool,
        velocity: Float,
        now: Int64
    ) async -> Bool {
        guard velocity.isFinite else { return false }
        return await inTurn { turn in
            await deliver(turn, stopped: false) { delivery in
                let target = NuxMachineShown(journey: journey, instance: instance)
                if activeEngineDragShown == target {
                    clearActiveEngineDrag()
                }
                do {
                    try session.setNow(now)
                    try session.presentationRelease(
                        journey: journey,
                        instance: instance,
                        commit: commit,
                        velocity: velocity
                    )
                    invalidatePresentedCache()
                    let rows = try session.rows()
                    if !rows.isEmpty { await apply(rows, now: now, &delivery) }
                    return true
                } catch NuxMachineError.unknownInstance, NuxMachineError.ended {
                    return false
                } catch {
                    await refused(error, doing: "presentationRelease on \(instance)", now: now, &delivery)
                    return false
                }
            }
        }
    }

    /// Force-settle any active interactive presentation (`nux_machine_presentation_force_settle_interactive`).
    package func presentationForceSettleInteractive(now: Int64) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                clearActiveEngineDrag()
                do {
                    try session.setNow(now)
                    try session.presentationForceSettleInteractive()
                    invalidatePresentedCache()
                    let rows = try session.rows()
                    if !rows.isEmpty { await apply(rows, now: now, &delivery) }
                } catch NuxMachineError.ended {
                    return
                } catch {
                    await refused(error, doing: "presentationForceSettleInteractive", now: now, &delivery)
                }
            }
        }
    }

    /// Begin a native platform interactive transition fence (UIKit pop/sheet drag)
    /// (`nux_machine_presentation_begin_native_interactive`).
    package func presentationBeginNativeInteractive(for shown: NuxMachineShown, now: Int64) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                do {
                    try session.setNow(now)
                    try session.presentationBeginNativeInteractive(for: shown)
                    invalidatePresentedCache()
                } catch NuxMachineError.unknownInstance, NuxMachineError.ended {
                    return
                } catch {
                    await refused(error, doing: "presentationBeginNativeInteractive on \(shown.instance)", now: now, &delivery)
                }
            }
        }
    }

    /// End a native platform interactive transition fence and flush queued external
    /// events in FIFO order (`nux_machine_presentation_end_native_interactive`).
    package func presentationEndNativeInteractive(
        for shown: NuxMachineShown,
        now: Int64
    ) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                do {
                    try session.setNow(now)
                    try session.presentationEndNativeInteractive(for: shown)
                    invalidatePresentedCache()
                    let rows = try session.rows()
                    if !rows.isEmpty { await apply(rows, now: now, &delivery) }
                } catch NuxMachineError.unknownInstance, NuxMachineError.ended {
                    return
                } catch {
                    await refused(error, doing: "presentationEndNativeInteractive on \(shown.instance)", now: now, &delivery)
                }
            }
        }
    }

    /// Report that the native presentation for `shown` has settled on screen
    /// (`nux_machine_presentation_settled`), flipping `e.presented` to `true`
    /// and dispatching `presentationend=` at most once per mounted instance.
    package func presentationSettled(
        for shown: NuxMachineShown,
        now: Int64
    ) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                let rows: [NuxMachineRow]
                do {
                    rows = try session.presentationSettled(for: shown, now: now)
                    invalidatePresentedCache()
                } catch NuxMachineError.unknownInstance, NuxMachineError.ended {
                    return
                } catch {
                    await refused(error, doing: "presentationSettled on \(shown.instance)", now: now, &delivery)
                    return
                }
                if !rows.isEmpty {
                    await apply(rows, now: now, &delivery)
                }
            }
        }
    }

    /// The person swiped the presentation `swiped` with `gesture`: a
    /// delivery like a close. The swipe goes to the presentation at its
    /// place in what the session shows now, found by its identity, and the
    /// machine decides what it does: a press of the control its row's
    /// `swipe=` names, a close, or nothing. What it did is given back, as
    /// the machine says it; the next sync shows the rest. A host calls this
    /// once for a gesture: at the gesture when the native dismissal was
    /// held, or at its completion when it ran, and never `closed` beside
    /// it. One the edge no longer holds takes no swipe: it is recorded as
    /// dropped.
    @discardableResult
    package func swipe(_ gesture: NuxMachineSwipeGesture, on swiped: NuxMachineShown,
                       now: Int64) async -> NuxMachineSwipeDid {
        await inTurn { turn in
            await deliver(turn, stopped: .stopped) { delivery in
                guard holds(swiped), let index = showing().firstIndex(where: { $0.shown == swiped }) else {
                    log.append(.droppedSwipe(swiped))
                    return .dropped
                }
                let did: NuxMachineSwipeWould
                let rows: [NuxMachineRow]
                do {
                    (did, rows) = try session.swipe(at: index, gesture, now: now)
                    invalidatePresentedCache()
                } catch {
                    await refused(error, doing: "the swipe \(gesture) on \(swiped.instance)", now: now, &delivery)
                    return .stopped
                }
                log.append(.swipe(swiped, gesture, did: did))
                await apply(rows, now: now, &delivery)
                return .delivered(did)
            }
        }
    }

    /// The person opened a link whose address is `address` (the path, then
    /// an optional `?query`, as written): a delivery like a close. The
    /// machine takes it while a record is open and its root hears
    /// `navigate` for that address; then its `on navigate` runs as one
    /// step, whose rows are applied, and the next sync shows the rest.
    /// Whether it was taken is given back, as the machine says it. One not
    /// taken delivers nothing. A stopped or closed edge takes nothing, and
    /// a call the session refuses is a fault like any other.
    @discardableResult
    package func navigate(to address: String, now: Int64) async -> Bool {
        await inTurn { turn in
            await deliver(turn, stopped: false) { delivery in
                let taken: Bool
                let rows: [NuxMachineRow]
                do {
                    (taken, rows) = try session.navigate(to: address, now: now)
                } catch {
                    await refused(error, doing: "the address of an opened link", now: now, &delivery)
                    return false
                }
                log.append(.navigate(address, taken: taken))
                await apply(rows, now: now, &delivery)
                return taken
            }
        }
    }

    /// Sends the field's whole text, or its submit, to the Experience. Each
    /// edit is sent in order; none is merged with the next. A field that is
    /// no island of the presentation is dropped and recorded, not a fault,
    /// and so is a field of a presentation the session no longer shows: a
    /// row leaving its page takes no edit. The log never holds the text.
    ///
    /// `field` is an island's `field` as a frame's islands gave it
    /// ([`NuxMachineFrame.islands`]), and `shown` the presentation that
    /// read names, the page's bottom entry or a row drawn inside it. It is a
    /// delivery like a swipe: the rows it leaves are applied,
    /// and what it writes is held for the presentation, which then owes a
    /// step, so the delivery asks for the frame that applies it.
    @discardableResult
    package func control(_ edit: NuxMachineControl, field: NuxieNativeSceneObject, on shown: NuxMachineShown,
                         now: Int64) async -> NuxMachineControlDid {
        await inTurn { turn in
            await deliver(turn, stopped: .stopped) { delivery in
                guard takesEdits(shown) else {
                    log.append(.droppedControl(shown))
                    return .dropped
                }
                let event: NuxMachineControlEvent
                switch edit {
                case .change: event = .change
                case .submit: event = .submit
                case .press: event = .press
                case .toggle: event = .toggle
                case .slide: event = .slide
                case .select: event = .select
                case .blur: event = .blur
                }
                let rows: [NuxMachineRow]
                do {
                    rows = try session.control(edit, field: field, for: shown, now: now)
                    invalidatePresentedCache()
                } catch NuxMachineError.notAnIsland {
                    log.append(.droppedControl(shown))
                    return .dropped
                } catch {
                    await refused(error, doing: "the \(event) in a field of \(shown.instance)", now: now, &delivery)
                    return .stopped
                }
                log.append(.control(shown, event))
                await apply(rows, now: now, &delivery)
                return .delivered
            }
        }
    }

    /// Returns once the byte source has answered every ask the edge made
    /// and each answer has been kept. It takes no turn: the answers arrive
    /// without one. For a check that needs to know which frame acts on
    /// them.
    package func assetsAnswered() async {
        while let work = fetching.first(where: { fetchingPriority[$0.key] != .prefetch })?.value {
            await work.value
        }
    }

    /// Wait until any in-flight fetch for `path` (including `.prefetch`) has
    /// completed and delivered its answer through [`assetArrived`]. For tests.
    package func assetAnswered(path: String) async {
        while let work = fetching.first(where: { $0.key.path == path })?.value {
            await work.value
        }
    }

    /// Whether work only a frame consumes waits for one ([`waitsForFrame`]),
    /// between deliveries. For checks: a host runs frames by the edge's asks
    /// ([`frameAsks`]) and never needs to read this.
    package func waitingForFrame() async -> Bool {
        await inTurn { _ in waitsForFrame }
    }

    /// Whether the session's record is open, between deliveries. For checks:
    /// the edge decides nothing by it, since it does not say which record.
    package func recordOpen() async throws -> Bool {
        try await inTurn { _ in try session.recordOpen() }
    }

    /// Run `body` holding the edge's turn, as a delivery in flight holds
    /// it. For checks: a check can make a delivery wait for it.
    package func holdingTurn(_ body: @Sendable () async -> Void) async {
        await inTurn { _ in await body() }
    }

    /// The value of the root slot named `name` in the session's record,
    /// between deliveries.
    package func slot(_ name: String) async throws -> NuxMachineValue {
        try await inTurn { _ in try session.slot(name) }
    }

    /// The route the session presents on top, and its instance, between
    /// deliveries.
    package func topRoute() async throws -> (route: String, instance: UInt64)? {
        try await inTurn { _ in try session.topRoute() }
    }

    /// Returns once every call the edge started at the store has been
    /// answered and its answer waits for a frame (or has been delivered). It
    /// takes no turn: the answers arrive without one. For a check that needs
    /// to know which frame delivers an answer.
    package func storeAnswered() async {
        while let work = working.values.first {
            await work.value
        }
    }

    /// Snapshot of video playback state across all open screens, for tests and
    /// diagnostics.
    package func videoStats() async -> NuxMachineVideoStats {
        await inTurn { _ in
            guard !closedScreen else { return .empty }
            var activeDecoders = 0
            var tempURLs: [URL] = []
            var pending = 0
            var delivered: UInt64 = 0
            var failedIDs: Set<UInt32> = []
            var suspensions: Set<UInt32> = []
            var observers = 0
            var blocked = 0
            var lastPixelSize: CGSize?
            var lastFailure: String?
            for screen in screens {
                guard let video = screen.videoPlayback else { continue }
                let s = await video.stats
                activeDecoders += s.activeDecoderCount
                tempURLs += s.activeTempFileURLs
                pending += s.pendingPrepareCount
                delivered += s.deliveredFrames
                failedIDs.formUnion(s.failedAssetIDs)
                suspensions.formUnion(s.suspensionReasons)
                observers += s.observerCount
                blocked += s.resourceBlockedCount
                if let size = s.lastPresentedPixelSize {
                    lastPixelSize = size
                }
                if let reason = s.lastFailureReason {
                    lastFailure = reason
                }
            }
            return NuxMachineVideoStats(
                activeDecoderCount: activeDecoders,
                activeTempFileURLs: tempURLs.sorted { $0.path < $1.path },
                pendingPrepareCount: pending,
                deliveredFrames: delivered,
                failedAssetIDs: failedIDs,
                suspensionReasons: suspensions,
                observerCount: observers,
                resourceBlockedCount: blocked,
                lastPresentedPixelSize: lastPixelSize,
                lastFailureReason: lastFailure
            )
        }
    }

    /// Snapshot of video playback state for one presentation, for tests.
    package func videoStats(for shown: NuxMachineShown) async -> NuxMachineVideoStats? {
        await inTurn { _ in
            guard !closedScreen,
                  let video = screens.first(where: { $0.presented.shown == shown })?.videoPlayback
            else { return nil }
            return await video.stats
        }
    }

    /// Close the Screen on the engine, after the delivery in progress. The
    /// edge delivers nothing more, and answers that arrive later are not
    /// delivered. Each presentation's player is freed here, from the top,
    /// before the session, which is freed with the edge. Asks of the byte
    /// source still in flight are cancelled, and their answers not kept.
    ///
    /// When `reason == .finished`, all page-scoped engine haptic handles are
    /// stopped while `SessionActionOwner` is preserved and retained until any
    /// committed action pattern finishes naturally. For `.dismissed`, `.fault`,
    /// or `.cancelled`, every haptic handle (including `SessionActionOwner`) is
    /// cancelled immediately.
    package func close(reason: NuxMachineCloseReason = .cancelled) async throws {
        try await inTurn { _ in
            guard !closedScreen else { return }
            closedScreen = true
            clearActiveEngineDrag()
            mailbox = []
            deferredRecoveryTextEdits.removeAll()
            deferredRecoveryFocusInputs.removeAll()
            deferredRecoveryPointerExits.removeAll()
            for task in storeTasks.values { task.cancel() }
            storeTasks.removeAll()
            for task in serverTasks.values { task.cancel() }
            serverTasks.removeAll()
            let pendingFinishingOneShots = (reason == .finished && allowsAudioPlayback)
                ? pendingSessionAudioPlays.filter { !$0.looping }
                : []
            pendingSessionAudioPlays.removeAll()
            var coldFinishingLoads: [Scene3dAudioPlayer.PendingOneShotLoad] = []
            if !pendingFinishingOneShots.isEmpty {
                let audio = ensureScene3dAudio()
                var coldByPath: [String: [Scene3dAudioCommand]] = [:]
                var coldOrder: [String] = []
                for command in pendingFinishingOneShots {
                    let request = AssetRequest(path: command.path, kind: .file)
                    if failed[request] != nil {
                        continue
                    }
                    if audio.hasClip(path: command.path) {
                        audio.handleNonBlocking(command)
                    } else if let clipBytes = supplied[request], !clipBytes.isEmpty {
                        audio.registerClip(path: command.path, bytes: clipBytes)
                        audio.handleNonBlocking(command)
                    } else {
                        if coldByPath[command.path] == nil {
                            coldOrder.append(command.path)
                        }
                        coldByPath[command.path, default: []].append(command)
                    }
                }
                let source = bytes
                for path in coldOrder {
                    guard let commands = coldByPath[path], !commands.isEmpty else { continue }
                    coldFinishingLoads.append(Scene3dAudioPlayer.PendingOneShotLoad(
                        path: path,
                        commands: commands,
                        loadBytes: { try? await source.bytes(for: path, priority: .critical) }
                    ))
                }
            }
            stopFetching()
            if let audio = scene3dAudio {
                scene3dAudio = nil
                switch reason {
                case .finished:
                    audio.finishPreservingSessionOneShots(pendingOneShotLoads: coldFinishingLoads)
                case .dismissed, .fault, .cancelled:
                    audio.dispose()
                }
            }
            let closing = screens.reversed()
            screens = []
            if let actuator = hapticActuator {
                hapticActuator = nil
                switch reason {
                case .finished:
                    actuator.finishPreservingSessionAction()
                case .dismissed, .fault, .cancelled:
                    actuator.dispose()
                }
            }
            for screen in closing {
                await screen.videoPlayback?.close()
                guard let player = screen.player else { continue }
                if wedgedPlayers.remove(ObjectIdentifier(player)) != nil || player.isExecutorQuarantined {
                    Task.detached {
                        try? await player.close()
                    }
                    continue
                }
                try await player.close()
            }
        }
    }

    // MARK: Turns and deliveries

    /// The edge's one serial mechanism. Runs `body` holding the turn, after
    /// every turn asked for before it; a turn asked for meanwhile waits, and
    /// is handed the turn in arrival order when this one is over. Every
    /// entry point runs inside one, so nothing the edge does overlaps a
    /// delivery, however the actor interleaves its suspensions.
    private func inTurn<Value>(_ body: (Turn) async throws -> Value) async rethrows -> Value {
        if turnHeld {
            await withCheckedContinuation { waitingTurns.append($0) }
        } else {
            turnHeld = true
        }
        remainingSyncTurnBytes = Self.maxSyncTurnBytes
        defer {
            remainingSyncTurnBytes = Self.maxSyncTurnBytes
            // The next waiting turn takes it over still held, so no turn
            // asked for later can start in between.
            if waitingTurns.isEmpty {
                turnHeld = false
            } else {
                waitingTurns.removeFirst().resume()
            }
        }
        return try await body(Turn())
    }

    /// One delivery, inside a turn, unless the edge has stopped or closed:
    /// its rows are applied, then the sync shows what the session shows
    /// ([`sync`]), then the owner is told the report it decided, if any.
    /// The one place the owner is called, and the one place a [`Delivery`]
    /// is made.
    private func deliver<Value>(
        _ turn: Turn,
        stopped: Value,
        _ body: (inout Delivery) async -> Value
    ) async -> Value {
        guard fault == nil, !closedScreen else { return stopped }
        cachingPresented = true
        presentedCache = nil
        defer {
            cachingPresented = false
            presentedCache = nil
        }
        var delivery = Delivery(turn, before: stack)
        let result = await body(&delivery)
        if let keepDisk {
            do {
                if keepDisk(try session.disk()) { handTracks() }
            } catch {
                Self.logger.error("disk not read: \(String(describing: error), privacy: .public)")
            }
        }
        await sync(&delivery)
        if let report = delivery.report(showing: stack) {
            owner(report)
        }
        askIfWaiting()
        return result
    }

    /// Hand the host the tracks the session lists, the disk that holds them
    /// just written. One the session cannot list is logged; the next
    /// delivery lists them again.
    private func handTracks() {
        guard let tracked else { return }
        do {
            tracked(try session.tracks())
        } catch {
            Self.logger.error("tracks not read: \(String(describing: error), privacy: .public)")
        }
    }

    /// Ask the host for a frame when work only a frame consumes waits for
    /// one ([`waitsForFrame`]). Called where such work is left: at the end
    /// of each delivery ([`deliver`]) and when an answer arrives
    /// ([`arrived`]).
    private func askIfWaiting() {
        if waitsForFrame { frameAsks.ask() }
    }

    /// Whether the edge holds the native page whose bottom entry is
    /// `shown`.
    private func holds(_ shown: NuxMachineShown?) -> Bool {
        screens.contains { $0.presented.shown == shown }
    }

    /// Whether a field of the presentation `shown` takes an edit: the
    /// session shows it, as a native page's bottom entry or a row inside
    /// one, on top of its page or beneath a row, where a field that gave up
    /// the keyboard as the row arrived commits its marked text as it goes
    /// (`nux_machine.h`, `nux_machine_control`). A row popped from its page
    /// takes none from the pop on, while it leaves and before its leaving
    /// begins (`nux_machine.h`, ROWS INSIDE A PAGE).
    private func takesEdits(_ shown: NuxMachineShown) -> Bool {
        isShowing(shown)
    }

    /// Whether a step plays inside the native page `page`.
    private func stepping(_ page: NuxMachineShown) -> Bool {
        screens.contains { $0.presented.shown == page && $0.step != nil }
    }

    /// Whether the fields of the top presentation of the native page
    /// `page`, the only one with islands, may hold the keyboard's focus:
    /// the one owner of that answer, read with every frame's islands
    /// ([`NuxMachineIslandRead.focus`]).
    ///
    /// - While a step plays inside the page, a row arriving or leaving, its
    ///   fields keep a focus they have and take none
    ///   ([`NuxMachineFieldFocus.kept`]): a page mid-step focuses nothing.
    /// - Otherwise they may take it and keep it ([`NuxMachineFieldFocus.open`]).
    ///
    /// A field whose presentation a row covers, or that is a row leaving,
    /// has no island from the round that covers it or the delivery that
    /// pops it, so no frame reads it and its field goes, whatever popped or
    /// covered it.
    private func focus(in page: NuxMachineShown) -> NuxMachineFieldFocus {
        stepping(page) ? .kept : .open
    }

    private func invalidatePresentedCache() {
        presentedCache = nil
    }

    /// Lightweight check for whether `shown` is currently presented by the
    /// session. Uses the delivery-scoped `presentedCache` when already
    /// populated (zero FFI calls), or falls back to allocation-free
    /// `session.containsPresented(_:)` (zero route strings, detents, or swipe
    /// queries).
    private func isShowing(_ shown: NuxMachineShown) -> Bool {
        guard fault == nil else { return false }
        if let cached = presentedCache {
            return cached.contains { $0.shown == shown }
        }
        return (try? session.containsPresented(shown)) ?? false
    }

    /// What the session shows now, bottom first: empty once a fault has
    /// stopped the edge, since nothing outlives a fault.
    private func showing() -> [NuxMachinePresented] {
        guard fault == nil else { return [] }
        if cachingPresented, let cached = presentedCache {
            return cached
        }
        sessionPresentedReadCountForTesting += 1
        let presented = (try? session.presented()) ?? []
        if cachingPresented {
            presentedCache = presented
        }
        return presented
    }

    // MARK: The sync

    /// Show what the session shows, once a delivery's rows are applied:
    /// compare the record's presented stack with the presentations the edge
    /// holds, by identity, keep what both have from the bottom up, close the
    /// rest the edge holds from the top, and open the rest the session
    /// shows, bottom first. A fault leaves the session showing nothing, so
    /// it closes everything, once. Opening that fails is a fault, which then
    /// closes everything too.
    ///
    /// Only native pages are compared here. A page's rows are followed by
    /// the frame that steps it ([`followRows`]), since only a step can play
    /// a row's arrival or leaving.
    private func sync(_ delivery: inout Delivery) async {
        let allWanted = showing()
        let wanted = allWanted.filter(\.isPage)
        let keep = held(of: wanted)
        // What a swipe down or system-bar appearance would do is read again
        // with what is shown: each kept page and already-followed in-page row
        // takes the session's answer as it is now without changing which rows
        // are mounted (`followRows` owns row arrival and leaving).
        let currentByShown = Dictionary(uniqueKeysWithValues: allWanted.map { ($0.shown, $0) })
        for index in 0..<keep {
            screens[index].presented = wanted[index]
            if !screens[index].rows.isEmpty {
                screens[index].rows = screens[index].rows.map { currentByShown[$0.shown] ?? $0 }
            }
        }
        let closedAny = screens.count > keep
        await closeScreens(keeping: keep, &delivery)
        if let active = activeEngineDragShown,
           !allWanted.contains(where: { $0.shown == active }) {
            clearActiveEngineDrag()
        }
        guard fault == nil else {
            await closeScreens(keeping: 0, &delivery)
            return
        }
        if closedAny {
            pruneInactiveAssetFailures()
            await upgradeDeferredPicturesOnOpenScreens(&delivery)
        }
        let arriving = wanted.dropFirst(keep)
        if !arriving.isEmpty {
            let catalog: SceneAssetCatalog
            do {
                catalog = try loadSceneAssetCatalog()
            } catch {
                fail(Self.openFault(error, doing: "read the scene's assets"), &delivery)
                await closeScreens(keeping: 0, &delivery)
                return
            }
            let arrivingWithScopes = arriving.map { presented in
                (presented: presented, scope: screenAssetScope(for: presented.route, catalog: catalog))
            }
            openingScopes = arrivingWithScopes.map(\.scope)
            defer { openingScopes = [] }
            for entry in arrivingWithScopes {
                populateCachedAssetsSync(for: entry.scope, remainingSyncBytes: &remainingSyncTurnBytes)
            }
            promoteInFlightAssets(for: arrivingWithScopes.map(\.scope))
            for entry in arrivingWithScopes {
                scheduleUncachedAssets(for: entry.scope)
                await open(entry.presented, scope: entry.scope, catalog: catalog, &delivery)
                guard fault == nil else {
                    await closeScreens(keeping: 0, &delivery)
                    return
                }
            }
            openingScopes = []
            prefetchOffscreenAssets(catalog: catalog)
        }
        recomputeBlockingAssetFailures()
        flushPendingSessionAudioPlays()
        await syncMediaSuspension()
        tellAssets(&delivery)
    }

    /// Prunes recorded failures and deferred-picture recovery blocks for assets
    /// no longer referenced by any currently mounted screen so popping a failed
    /// page never leaves stale failures that poison later revisits.
    private func pruneInactiveAssetFailures() {
        if !failed.isEmpty {
            failed = failed.filter { isActiveScreenAsset($0.key) }
        }
        if !blockingAfterFailure.isEmpty {
            blockingAfterFailure = blockingAfterFailure.filter { isActiveDeferredPicture($0) }
        }
    }

    /// Keep every open screen's video and scene3d audio hosts aligned with
    /// cover, recovery-shell, and app-presence suspension: covered or recovery-
    /// occluded pages pause with video reason 1 (preserving reason 2 background
    /// and reason 4 audio-interruption flags), and scene3d audio pauses cleanly
    /// without discarding active voice keys so loops resume after retry.
    private func syncMediaSuspension() async {
        guard fault == nil, !closedScreen else { return }
        await scene3dAudio?.setPausedAsync(shouldPauseAudio)
        let topIndex = screens.count - 1
        let recoverySuspended = hasDeferredPictureRecoveryBlock
        for (index, screen) in screens.enumerated() {
            guard let video = screen.videoPlayback else { continue }
            let covered = index < topIndex || recoverySuspended
            await video.setSuspended(reason: 1, enabled: covered)
            await video.setSuspended(reason: 2, enabled: !isHere)
        }
    }

    private func recomputeBlockingAssetFailures() {
        hasBlockingAssetFailures = screens.contains { screen in
            screen.assetScope.required.contains { failed[$0] != nil }
                || screen.assetScope.deferredPictureRequests.contains { failed[$0] != nil }
        }
    }

    private func isActiveDeferredPicture(_ request: AssetRequest) -> Bool {
        screens.contains { $0.assetScope.deferredPictureRequests.contains(request) }
            || openingScopes.contains { $0.deferredPictureRequests.contains(request) }
    }

    private func isActiveScreenAsset(_ request: AssetRequest) -> Bool {
        screens.contains { $0.assetScope.allRequests.contains(request) }
            || openingScopes.contains { $0.allRequests.contains(request) }
    }

    /// Tell the owner where the files stand, when that changed since it was
    /// last told: what the edge holds after the sync, never what the
    /// answers said one by one ([`assetsNow`]).
    ///
    /// A start that did not happen tells nothing but that, so it does not
    /// take this as told: the next delivery tells it. A change to where the
    /// files stand comes from a byte source's answer, which asks for a
    /// frame, and that frame's delivery tells it.
    private func tellAssets(_ delivery: inout Delivery) {
        guard !delivery.isUnstarted, let now = assetsNow(), now != assetsTold else { return }
        if case .failed = assetsTold, case .ready = now {
            // Controllers that entered the recovery shell require a fresh draw
            // before revealing content; mark surviving open screens undrawn so
            // `waitsForFrame` schedules that frame even when idle.
            for index in screens.indices where screens[index].player != nil {
                screens[index].undrawn = true
            }
        }
        assetsTold = now
        log.append(.assets(now))
        delivery.told(.assets(now))
    }

    /// Where the files stand for what the edge holds: ready when no
    /// presentation is held for them; otherwise the paths that failed, in
    /// the scene's order, while any has; otherwise the paths still coming.
    /// Nothing while every file is in and the presentations held for them
    /// have not opened yet: the frame's next delivery opens them
    /// ([`settleAssets`]) and says ready, and until then nothing the owner
    /// shows would change.
    private func assetsNow() -> NuxMachineAssets? {
        guard !screens.isEmpty else { return .ready }
        // O(1) steady-state fast path: avoid per-frame allocations when all
        // screens are open, no blocking asset for any active screen has failed
        // (ignoring non-blocking video failures that show posters and unmounted
        // off-screen assets), and no deferred recovery is pending.
        if !hasBlockingAssetFailures && !hasDeferredPictureRecoveryBlock && !screens.contains(where: { $0.player == nil }) {
            return .ready
        }
        var seenFailures = Set<AssetRequest>()
        var failures: [NuxMachineAssetFailure] = []
        for screen in screens {
            for request in screen.assetScope.required where seenFailures.insert(request).inserted {
                if let reason = failed[request] {
                    failures.append(NuxMachineAssetFailure(path: request.path, reason: reason))
                }
            }
            for picture in screen.assetScope.deferredPictures {
                let request = AssetRequest(path: picture.path, kind: .file)
                if seenFailures.insert(request).inserted, let reason = failed[request] {
                    failures.append(NuxMachineAssetFailure(path: request.path, reason: reason))
                }
            }
        }
        guard failures.isEmpty else { return .failed(failures) }
        guard screens.contains(where: { $0.player == nil }) || hasDeferredPictureRecoveryBlock else {
            return .ready
        }
        var seenComing = Set<AssetRequest>()
        var coming: [String] = []
        for screen in screens {
            if screen.player == nil {
                for request in screen.assetScope.required where supplied[request] == nil && seenComing.insert(request).inserted {
                    coming.append(request.path)
                }
            }
            for picture in screen.assetScope.deferredPictures {
                let request = AssetRequest(path: picture.path, kind: .file)
                if blockingAfterFailure.contains(request),
                   supplied[request] == nil,
                   seenComing.insert(request).inserted {
                    coming.append(request.path)
                }
            }
        }
        return coming.isEmpty ? nil : .waiting(coming)
    }

    /// How many of `wanted`, from the bottom, the edge already holds, by
    /// identity.
    private func held(of wanted: [NuxMachinePresented]) -> Int {
        var keep = 0
        while keep < screens.count, keep < wanted.count, screens[keep].presented.shown == wanted[keep].shown {
            keep += 1
        }
        return keep
    }

    /// Open one presentation the session shows and the edge does not hold,
    /// over those below it, with a player of its own. While a file required by
    /// this page's `scope` has no bytes, it is held with no player instead: the
    /// session shows it all the same, and it opens once its files are in
    /// ([`settleAssets`]).
    private func hasAllBlockingAssets(for scope: ScreenAssetScope) -> Bool {
        scope.required.allSatisfy({ supplied[$0] != nil })
            && scope.deferredPictureRequests.allSatisfy({ !blockingAfterFailure.contains($0) && failed[$0] == nil })
    }

    private func open(
        _ presented: NuxMachinePresented,
        scope: ScreenAssetScope,
        catalog: SceneAssetCatalog,
        _ delivery: inout Delivery
    ) async {
        guard hasAllBlockingAssets(for: scope) else {
            screens.append(Screen(presented: presented, player: nil, canvas: 0, faces: [:], undrawn: true, assetScope: scope))
            log.append(.held(presented.shown))
            return
        }
        guard let opened = await openPlayer(for: presented, scope: scope, catalog: catalog, &delivery) else { return }
        let playerId = allocateHapticPlayerId()
        let audioProcessorId = opened.audioProcessorMixer != nil ? allocateAudioProcessorId() : 0
        screens.append(Screen(presented: presented, player: opened.player, canvas: opened.canvas,
                              faces: opened.faces, undrawn: true, videoPlayback: opened.videoPlayback,
                              audioProcessorMixer: opened.audioProcessorMixer,
                              audioProcessorId: audioProcessorId,
                              hapticPlayerId: playerId,
                              upgradedPictures: opened.upgradedPictures, assetScope: scope))
        log.append(.opened(presented.shown))
        maybeReportScreen1MediaComplete()
    }

    /// Suspends open screens behind the recovery shell when a deferred picture
    /// fails download, integrity verification, or live registration. Mounted
    /// players stay alive so session-consumed scene writes, layout, controls,
    /// active audio loops, and paused row transitions survive intact across Try
    /// Again; video & audio playback pause via normal suspension flags while
    /// stepping and external drawing pause until verified bytes register.
    private func suspendOpenScreensForDeferredFailure() async {
        for index in screens.indices {
            screens[index].undrawn = true
        }
        await syncMediaSuspension()
    }

    /// Hot-swaps newly arrived deferred `.picture` bytes onto every already-open
    /// live player via `player.registerImage(...)`, marking each modified page
    /// `undrawn = true` so the frame loop steps and draws the upgraded texture
    /// even if the screen had previously gone idle. Any deferred picture
    /// acquisition or registration failure suspends open screens behind recovery
    /// without discarding the mounted scene.
    private func upgradeDeferredPicturesOnOpenScreens(_ delivery: inout Delivery) async {
        guard screens.contains(where: { !$0.assetScope.deferredPictures.isEmpty }) else { return }
        var anyDeferredFailed = false
        for screen in screens {
            for picture in screen.assetScope.deferredPictures {
                let request = AssetRequest(path: picture.path, kind: .file)
                if failed[request] != nil {
                    blockingAfterFailure.insert(request)
                    anyDeferredFailed = true
                }
            }
        }
        for index in screens.indices {
            guard let player = screens[index].player else { continue }
            for picture in screens[index].assetScope.deferredPictures {
                guard !screens[index].upgradedPictures.contains(picture.path) else { continue }
                let request = AssetRequest(path: picture.path, kind: .file)
                guard let bytes = supplied[request], !bytes.isEmpty else { continue }
                do {
                    try await player.registerImage(
                        name: picture.path,
                        bytes: bytes,
                        width: Float(picture.width),
                        height: Float(picture.height)
                    )
                    screens[index].upgradedPictures.insert(picture.path)
                    screens[index].undrawn = true
                } catch {
                    Self.logger.error("live image upgrade failed for \(picture.path, privacy: .public): \(error)")
                    supplied[request] = nil
                    failed[request] = .unavailable
                    recomputeBlockingAssetFailures()
                    blockingAfterFailure.insert(request)
                    anyDeferredFailed = true
                }
            }
        }
        // Only clear recovery blocks for requests that are not failed and whose
        // verified bytes have been registered on every open screen referencing them.
        let wasBlocked = hasDeferredPictureRecoveryBlock
        blockingAfterFailure = blockingAfterFailure.filter { request in
            if failed[request] != nil || supplied[request] == nil {
                return true
            }
            return screens.contains { screen in
                screen.player != nil
                    && screen.assetScope.deferredPictureRequests.contains(request)
                    && !screen.upgradedPictures.contains(request.path)
            }
        }
        if anyDeferredFailed {
            await suspendOpenScreensForDeferredFailure()
            return
        }
        if wasBlocked && !hasDeferredPictureRecoveryBlock {
            await syncMediaSuspension()
        }
        maybeReportScreen1MediaComplete()
    }

    private func maybeReportScreen1MediaComplete() {
        guard !reportedScreen1MediaComplete,
              !hasDeferredPictureRecoveryBlock,
              let firstOpen = screens.first(where: { $0.player != nil }) else {
            return
        }
        let allUpgraded = firstOpen.assetScope.deferredPictures.allSatisfy { picture in
            firstOpen.upgradedPictures.contains(picture.path)
        }
        guard allUpgraded else { return }
        reportedScreen1MediaComplete = true
        onScreen1MediaComplete?()
    }

    /// A frame's delivery for the byte source's answers: supplies newly
    /// arrived video bytes (or failures) to already-open video hosts, hot-swaps
    /// newly arrived deferred images onto live players, and once a held page's
    /// required files are in, opens it, bottom first.
    private func settleAssets(_ delivery: inout Delivery) async {
        await upgradeDeferredPicturesOnOpenScreens(&delivery)
        for screen in screens {
            guard let video = screen.videoPlayback, !screen.assetScope.videoPaths.isEmpty else { continue }
            for path in screen.assetScope.videoPaths {
                let request = AssetRequest(path: path, kind: .video)
                if let url = suppliedVideoURLs[request] {
                    await video.updateSource(path: path, bytes: nil, fileURL: url, failed: false)
                } else if let data = supplied[request] {
                    await video.updateSource(path: path, bytes: data, fileURL: nil, failed: false)
                } else if failed[request] != nil {
                    await video.updateSource(path: path, bytes: nil, fileURL: nil, failed: true)
                }
            }
        }
        guard screens.contains(where: { $0.player == nil }) else {
            flushPendingSessionAudioPlays()
            return
        }
        let catalog: SceneAssetCatalog
        do {
            catalog = try loadSceneAssetCatalog()
        } catch {
            fail(Self.openFault(error, doing: "read the scene's assets"), &delivery)
            return
        }
        for index in screens.indices where screens[index].player == nil {
            let scope = screens[index].assetScope
            guard hasAllBlockingAssets(for: scope) else { continue }
            let presented = screens[index].presented
            guard let opened = await openPlayer(for: presented, scope: scope, catalog: catalog, &delivery) else { return }
            screens[index].player = opened.player
            screens[index].canvas = opened.canvas
            screens[index].faces = opened.faces
            screens[index].videoPlayback = opened.videoPlayback
            screens[index].audioProcessorMixer = opened.audioProcessorMixer
            screens[index].audioProcessorId = opened.audioProcessorMixer != nil ? allocateAudioProcessorId() : 0
            screens[index].audioProcessorAttached = false
            screens[index].hapticPlayerId = allocateHapticPlayerId()
            screens[index].upgradedPictures = opened.upgradedPictures
            screens[index].componentArtboardsMaterialized = false
            screens[index].materializedComponentArtboardsSize = nil
            log.append(.opened(presented.shown))
        }
        flushPendingSessionAudioPlays()
        maybeReportScreen1MediaComplete()
    }

    /// Close every presentation the edge holds above the first `keep`, from
    /// the top: each goes whole, its video decoders and player freed, which
    /// releases its driver; the session outlives them.
    private func closeScreens(keeping keep: Int, _ delivery: inout Delivery) async {
        while screens.count > keep {
            let gone = screens.removeLast()
            if let active = activeEngineDragShown,
               activeEngineDragPage == gone.presented.shown
                || active == gone.presented.shown
                || gone.rows.contains(where: { $0.shown == active })
            {
                clearActiveEngineDrag()
            }
            deferredRecoveryTextEdits.removeValue(forKey: gone.presented.shown)
            deferredRecoveryFocusInputs.removeValue(forKey: gone.presented.shown)
            deferredRecoveryPointerExits.removeValue(forKey: gone.presented.shown)
            log.append(.gone(gone.presented.shown))
            if !gone.activeAudioKeys.isEmpty || gone.usedScene3dAudio {
                scene3dAudio?.stopNonBlocking(
                    keys: gone.activeAudioKeys,
                    removingProcessorId: gone.audioProcessorId != 0 ? gone.audioProcessorId : nil,
                    deactivateIfIdle: true
                )
            } else if gone.audioProcessorId != 0 {
                scene3dAudio?.removeProcessorMixer(id: gone.audioProcessorId)
            }
            if gone.hapticPlayerId != 0 {
                hapticActuator?.stop(playerInstanceId: gone.hapticPlayerId)
            }
            await gone.videoPlayback?.close()
            guard let player = gone.player else { continue }
            if wedgedPlayers.remove(ObjectIdentifier(player)) != nil || player.isExecutorQuarantined {
                // Player step (or a sibling on its shared executor generation)
                // exceeded `engineStepDeadline` and may still be blocked on its
                // pinned thread; close asynchronously so teardown never deadlocks.
                Task.detached {
                    try? await player.close()
                }
                continue
            }
            do {
                try await player.close()
            } catch {
                fail(NuxMachineEdgeFault(code: "engine.close", detail: "\(error)"), &delivery)
            }
        }
    }

    // MARK: Frames

    /// What a frame carries to the presentation it touched: the pointers,
    /// the screen reader's taps and its moves of a `scroll` that arrived for
    /// it.
    private struct Input {
        var pointers: [NuxieNativePointerEvent] = []
        var semanticTaps: [NuxMachineSemanticTap] = []
        var scrolls: [NuxMachineScrollRequest] = []
        var focusInputs: [NuxieNativeFocusInput] = []
        var textEdits: [NuxieNativeTextEdit] = []

        var isEmpty: Bool {
            pointers.isEmpty && semanticTaps.isEmpty && scrolls.isEmpty
                && focusInputs.isEmpty && textEdits.isEmpty
        }
    }

    /// What a frame's steps did: the events reported, whether the engine
    /// keeps going, what came of the screen reader's moves, which
    /// presentations settled, which of the touched presentation's
    /// pointers a scroll took, and whether the touches reached its step.
    private struct Stepped {
        var reported: [String]
        var keepGoing: Bool
        var scrolled: [NuxMachineScrolled] = []
        var settled: Set<NuxMachineShown> = []
        var islands: [NuxMachineShown: [NuxMachineIslandRead]] = [:]
        var drawnFields: [NuxMachineShown: [NuxMachineDrawnFieldRead]] = [:]
        var covered: [NuxMachineShown: Set<NuxMachineShown>]
        var takenPointers: [Int32] = []
        var touchesForwarded = false
        var textEditsDeferred = false
    }

    /// A frame's delivery: step the players of the presentations the edge
    /// holds. With nothing presented, nothing is drawn and nothing reports.
    private func step(
        _ input: Input,
        on touched: NuxMachineShown?,
        elapsedSeconds: Float,
        now: Int64,
        _ delivery: inout Delivery
    ) async -> Stepped {
        guard !screens.isEmpty else {
            return Stepped(reported: [], keepGoing: false,
                           scrolled: input.scrolls.map { NuxMachineScrolled($0, .refused) }, covered: [:])
        }
        return await stepPlayers(input, on: touched, elapsedSeconds: elapsedSeconds, now: now, &delivery)
    }

    /// The most settling passes one frame runs ([`stepPlayers`]). The
    /// engine bounds a step's driver rounds the same way. A frame that
    /// still owes steps after the last pass ends there: the writes stay
    /// held, the edge asks for another frame, and that frame's steps apply
    /// them.
    private static let settlingPasses = 8

    /// A frame: tell the session the moment, and step
    /// each presentation's player, bottom first. Each step carries the
    /// machine: the session's driver hears the engine's reports and its
    /// writes land in the same step, before it returns. Then the rows the
    /// step left are applied. A player whose presentation the session no
    /// longer shows (an earlier step of this frame ended it) is not stepped:
    /// its rounds would do nothing, and the sync closes it. The pointers and
    /// the screen reader's taps go to the step of the presentation they
    /// touched.
    ///
    /// A round of one presentation can hold writes for another, one already
    /// stepped in this frame among them (a tap on a sheet that changes what
    /// the cover under it shows). So the frame settles before it is drawn:
    /// it asks the session which presentations hold writes and steps those
    /// players again, bottom first, with no time and no touches, until none
    /// does, at most [`settlingPasses`] times. The frame drawn shows what the
    /// machine wrote in it, on every Screen.
    ///
    /// After every step of a page's player, its rows are followed
    /// ([`followRows`]): a row's arrival or leaving begins, a step playing
    /// inside the page is watched, and one whose half is over ends. What
    /// those calls write is held for the page, or changes it on the engine,
    /// so the page owes another step, which the settling passes pay before
    /// the frame is drawn.
    ///
    /// A step that failed because a round failed has ended the session by
    /// its one fault path, and its rows end in that fault; they are applied,
    /// which stops the edge, and the sync then frees every player.
    private func stepPlayers(
        _ input: Input,
        on touched: NuxMachineShown?,
        elapsedSeconds: Float,
        now: Int64,
        _ delivery: inout Delivery
    ) async -> Stepped {
        let unsent = input.scrolls.map { NuxMachineScrolled($0, .refused) }
        do {
            try session.setNow(now)
        } catch {
            await refused(error, doing: "the moment \(now)", now: now, &delivery)
            return Stepped(reported: [], keepGoing: false, scrolled: unsent, covered: [:])
        }
        if hasDeferredPictureRecoveryBlock {
            var deferredEdits = false
            if let touched {
                if !input.textEdits.isEmpty {
                    deferredRecoveryTextEdits[touched, default: []].append(contentsOf: input.textEdits)
                    deferredEdits = true
                }
                if !input.focusInputs.isEmpty {
                    deferredRecoveryFocusInputs[touched, default: []].append(contentsOf: input.focusInputs)
                }
                if !input.pointers.isEmpty {
                    let downHere = Set(input.pointers.filter { $0.kind == .down }.map(\.pointerID))
                    for event in input.pointers where (event.kind == .up || event.kind == .exit) && !downHere.contains(event.pointerID) {
                        deferredRecoveryPointerExits[touched, default: [:]][event.pointerID] = NuxieNativePointerEvent(
                            kind: .exit,
                            x: event.x,
                            y: event.y,
                            pointerID: event.pointerID,
                            timestamp: event.timestamp
                        )
                    }
                }
            }
            if !input.pointers.isEmpty || !input.semanticTaps.isEmpty || !input.scrolls.isEmpty {
                log.append(.droppedTouches(touched))
            }
            return Stepped(
                reported: [],
                keepGoing: false,
                scrolled: unsent,
                covered: [:],
                textEditsDeferred: deferredEdits
            )
        }
        var reported: [String] = []
        var keepGoing = false
        var scrolled: [NuxMachineScrolled] = []
        var settled: [NuxMachineShown: Bool] = [:]
        // The pointers the touched presentation's steps listed, each once.
        var taken: [Int32] = []
        // Whether the touches reached the touched presentation's step.
        var reached = false
        var waiting = input
        // A presentation held for its files has no player and is not stepped.
        let players = screens.compactMap { screen in
            screen.player.map { (shown: screen.presented.shown, player: $0) }
        }
        for (shown, player) in players {
            guard fault == nil else { break }
            var forwarded = Input()
            if shown == touched {
                forwarded = waiting
                waiting = Input()
            }
            let bufferedEdits = deferredRecoveryTextEdits.removeValue(forKey: shown) ?? []
            let bufferedFocus = deferredRecoveryFocusInputs.removeValue(forKey: shown) ?? []
            let bufferedExitsMap = deferredRecoveryPointerExits.removeValue(forKey: shown) ?? [:]
            let bufferedExits = bufferedExitsMap.keys.sorted().compactMap { bufferedExitsMap[$0] }
            if !bufferedEdits.isEmpty || !bufferedFocus.isEmpty || !bufferedExits.isEmpty {
                forwarded = Input(
                    pointers: bufferedExits + forwarded.pointers,
                    semanticTaps: forwarded.semanticTaps,
                    scrolls: forwarded.scrolls,
                    focusInputs: bufferedFocus + forwarded.focusInputs,
                    textEdits: bufferedEdits + forwarded.textEdits
                )
            }
            guard let step = await stepPlayer(player, of: shown, forwarded, elapsedSeconds: elapsedSeconds,
                                              now: now, scrolled: &scrolled, &delivery) else { continue }
            reported += step.events.map(\.name)
            reported += step.presses.compactMap { Self.reportedPressName($0.kind) }
            keepGoing = keepGoing || step.keepGoing
            settled[shown] = step.settled
            if shown == touched {
                reached = !forwarded.isEmpty
                for pointer in step.takenPointers where !taken.contains(pointer) { taken.append(pointer) }
            }
            await followRows(of: shown, now: now, &delivery)
        }
        if !waiting.isEmpty, fault == nil {
            // The presentation they touched ended earlier in this frame.
            log.append(.droppedTouches(touched))
        }
        scrolled += waiting.scrolls.map { NuxMachineScrolled($0, .refused) }
        for _ in 0..<Self.settlingPasses {
            guard fault == nil else { break }
            let owing: [(shown: NuxMachineShown, player: NuxieNativeRuntime)]
            do {
                owing = try players.filter { try undrawn($0.shown) || holdsWrites($0.shown) }
            } catch {
                await refused(error, doing: "which presentations hold writes", now: now, &delivery)
                break
            }
            guard !owing.isEmpty else { break }
            for (shown, player) in owing {
                guard fault == nil else { break }
                guard let step = await stepPlayer(player, of: shown, Input(), elapsedSeconds: 0, now: now,
                                                  scrolled: &scrolled, &delivery) else { continue }
                reported += step.events.map(\.name)
                reported += step.presses.compactMap { Self.reportedPressName($0.kind) }
                keepGoing = keepGoing || step.keepGoing
                settled[shown] = step.settled
                if shown == touched {
                    for pointer in step.takenPointers where !taken.contains(pointer) { taken.append(pointer) }
                }
                await followRows(of: shown, now: now, &delivery)
            }
        }
        guard fault == nil else { return Stepped(reported: [], keepGoing: false, scrolled: scrolled, covered: [:]) }
        // Step video decoders after all scene steps and row transitions settle,
        // right before the host renders the frame.
        for screen in screens {
            guard fault == nil, let video = screen.videoPlayback else { continue }
            let videoActive = await video.tick()
            keepGoing = keepGoing || videoActive
        }
        if fault == nil, let audio = scene3dAudio, audio.needsPlaybackRetry {
            audio.triggerPlaybackRetryIfNeeded()
        }
        guard fault == nil else { return Stepped(reported: [], keepGoing: false, scrolled: scrolled, covered: [:]) }
        var islands: [NuxMachineShown: [NuxMachineIslandRead]] = [:]
        var drawnFields: [NuxMachineShown: [NuxMachineDrawnFieldRead]] = [:]
        var covered: [NuxMachineShown: Set<NuxMachineShown>] = [:]
        for (shown, player) in players where settled[shown] != nil {
            // The page's islands and drawn fields are its top presentation's:
            // the session answers none for every other presentation the page
            // shows, so each is asked, bottom first, and each read names its own.
            var read: [NuxMachineIslandRead] = []
            var drawnRead: [NuxMachineDrawnFieldRead] = []
            for member in drawn(in: shown) {
                guard let own = await readIslands(of: member, in: shown, on: player, now: now, &delivery) else {
                    return Stepped(reported: [], keepGoing: false, scrolled: scrolled, covered: [:])
                }
                read += own
                guard let ownDrawn = await readDrawnFields(of: member, in: shown, on: player, now: now, &delivery) else {
                    return Stepped(reported: [], keepGoing: false, scrolled: scrolled, covered: [:])
                }
                drawnRead += ownDrawn
            }
            if !read.isEmpty { islands[shown] = read }
            if !drawnRead.isEmpty { drawnFields[shown] = drawnRead }
            guard let over = await coveredPresentations(in: shown, now: now, &delivery) else {
                return Stepped(reported: [], keepGoing: false, scrolled: scrolled, covered: [:])
            }
            if !over.isEmpty { covered[shown] = over }
        }
        return Stepped(reported: reported, keepGoing: keepGoing, scrolled: scrolled,
                       settled: Set(settled.filter(\.value).keys), islands: islands,
                       drawnFields: drawnFields, covered: covered,
                       takenPointers: taken, touchesForwarded: reached)
    }

    /// The presentations the native page `page` shows: its bottom entry and
    /// its rows. A row leaving it has no islands (`nux_machine.h`,
    /// ISLANDS), so it is not here.
    private func drawn(in page: NuxMachineShown) -> [NuxMachineShown] {
        guard let screen = screens.first(where: { $0.presented.shown == page }) else { return [] }
        return [page] + screen.rows.map(\.shown)
    }

    /// The presentations of the native page `page` that a row is drawn
    /// over, as its islands are read after the frame's rounds: the one fact
    /// of whether a presentation has no islands because something is over
    /// it ([`NuxMachineFrame.covered`]). Every presentation beneath the
    /// top, the row mounted last or the bottom entry, is covered; so is the
    /// top while a row leaves over it, from the delivery that pops the row
    /// until the round that removes it, and while the page still owes a
    /// round, whose writes the session holds and whose islands it has not
    /// yet given (`nux_machine.h`, ISLANDS). A row is in the page's rows
    /// from its first phase write, which the frame's settling rounds mount
    /// before the islands are read. None, with the edge stopped, when the
    /// session cannot say whether the page holds writes.
    private func coveredPresentations(in page: NuxMachineShown, now: Int64,
                                      _ delivery: inout Delivery) async -> Set<NuxMachineShown>? {
        guard let screen = screens.first(where: { $0.presented.shown == page }) else { return [] }
        let members = drawn(in: page)
        var over = Set(members.dropLast())
        let owes: Bool
        do {
            owes = try screen.undrawn || holdsWrites(page)
        } catch {
            await refused(error, doing: "whether page \(page.instance) holds writes", now: now, &delivery)
            return nil
        }
        if let top = members.last, owes || !(screen.step?.leaving.isEmpty ?? true) { over.insert(top) }
        return over
    }

    /// The islands of the presentation `shown`, drawn in the native page
    /// `page`, read after the last step of the page's player in this frame,
    /// from that step, so they match what is drawn: each island's addresses
    /// copied out of the session, then its frame and clips, its field's
    /// look and the field's and placeholder's text from the player. A page
    /// the session no longer shows has none, and so has a row the session
    /// no longer knows. Only the top of the page has any, as the session
    /// holds them: a presentation a row is mounted over has none from the
    /// round that mounts it (`nux_machine.h`, ISLANDS). Each read carries
    /// whether the page's fields may hold the focus ([`focus(in:)`]). None,
    /// with the edge stopped, when a read fails.
    private func readIslands(of shown: NuxMachineShown, in page: NuxMachineShown, on player: NuxieNativeRuntime,
                             now: Int64, _ delivery: inout Delivery) async -> [NuxMachineIslandRead]? {
        if shown == page {
            guard isShowing(shown) else { return [] }
        }
        let held: [NuxMachineIsland]
        var statesByIndex: [Int: NuxMachineIslandState] = [:]
        do {
            let count = try session.islandCount(for: shown)
            held = try (0..<count).map { index in
                let island = try session.island(at: index, for: shown)
                statesByIndex[index] = try session.islandState(at: index, for: shown)
                return island
            }
        } catch NuxMachineError.unknownInstance where shown != page {
            return []
        } catch {
            await refused(error, doing: "the islands of \(shown.instance)", now: now, &delivery)
            return nil
        }
        guard !held.isEmpty else { return [] }
        do {
            let frames = try await player.islandFrames(held.map(\.box))
            let inputIndices = held.indices.filter { held[$0].controlKind == .input }
            let inputLooks = inputIndices.isEmpty
                ? []
                : try await player.textFields(inputIndices.map { idx in
                    NuxieNativeTextFieldObjects(field: held[idx].field, placeholder: held[idx].placeholder)
                })
            var lookByIndex: [Int: NuxieNativeTextFieldLook] = [:]
            for (offset, idx) in inputIndices.enumerated() {
                lookByIndex[idx] = inputLooks[offset]
            }
            let fieldFocus = focus(in: page)
            var read: [NuxMachineIslandRead] = []
            for (index, island) in held.enumerated() {
                if island.controlKind == .input, let look = lookByIndex[index] {
                    let text = try await player.sceneText(island.field)
                    let placeholder: String?
                    if let object = island.placeholder {
                        placeholder = try await player.sceneText(object)
                    } else {
                        placeholder = nil
                    }
                    read.append(NuxMachineIslandRead(shown: shown, focus: fieldFocus, island: island,
                                                       frame: frames[index], look: look, text: text,
                                                       placeholder: placeholder, state: statesByIndex[index]))
                } else if let state = statesByIndex[index] {
                    read.append(NuxMachineIslandRead(shown: shown, focus: fieldFocus, island: island,
                                                       frame: frames[index], state: state))
                }
            }
            return read
        } catch {
            fail(NuxMachineEdgeFault(code: "engine.island",
                detail: "read the islands of \(shown.instance): \(error)"), &delivery)
            return nil
        }
    }

    /// Custom engine-drawn `input` fields (`appearance="custom"`) of `shown`,
    /// read after the last step of `page`'s player in this frame.
    private func readDrawnFields(
        of shown: NuxMachineShown,
        in page: NuxMachineShown,
        on player: NuxieNativeRuntime,
        now: Int64,
        _ delivery: inout Delivery
    ) async -> [NuxMachineDrawnFieldRead]? {
        if shown == page {
            guard isShowing(shown) else { return [] }
        }
        let held: [NuxMachineDrawnFieldDescriptor]
        do {
            let count = try session.drawnFieldCount(for: shown)
            held = try (0..<count).map { try session.drawnField(at: $0, for: shown) }
        } catch NuxMachineError.unknownInstance where shown != page {
            return []
        } catch {
            await refused(error, doing: "the drawn fields of \(shown.instance)", now: now, &delivery)
            return nil
        }
        guard !held.isEmpty else { return [] }
        do {
            let frames = try await player.islandFrames(held.map(\.box))
            let looks = try await player.textFields(held.map {
                NuxieNativeTextFieldObjects(field: $0.field, placeholder: $0.placeholder)
            })
            let fieldFocus = focus(in: page)
            var read: [NuxMachineDrawnFieldRead] = []
            read.reserveCapacity(held.count)
            for (index, field) in held.enumerated() {
                let state = try await player.textInputState(for: field.field)
                let text = try await player.sceneText(field.field)
                let placeholder: String?
                if let object = field.placeholder {
                    placeholder = try await player.sceneText(object)
                } else {
                    placeholder = nil
                }
                read.append(NuxMachineDrawnFieldRead(
                    shown: shown,
                    focus: fieldFocus,
                    field: field,
                    frame: frames[index],
                    look: looks[index],
                    state: state,
                    text: text,
                    placeholder: placeholder
                ))
            }
            return read
        } catch {
            fail(NuxMachineEdgeFault(code: "engine.island",
                detail: "read the drawn fields of \(shown.instance): \(error)"), &delivery)
            return nil
        }
    }

    /// One step of the player of the presentation `shown`, then the rows it
    /// left applied. None when the session no longer shows the
    /// presentation (it is not stepped) or the step faulted.
    ///
    /// The screen reader's taps in `input` are queued on the player first,
    /// so the step hears them with its pointers. A tap the engine refuses is
    /// recorded and dropped; the step runs without it. Its moves of a
    /// `scroll` are sent next, each answered in `scrolled`; one asked of a
    /// snapshot an earlier call spent is answered stale, for the component
    /// to ask again of the next.
    private func stepPlayer(
        _ player: NuxieNativeRuntime,
        of shown: NuxMachineShown,
        _ input: Input,
        elapsedSeconds: Float,
        now: Int64,
        scrolled: inout [NuxMachineScrolled],
        _ delivery: inout Delivery
    ) async -> NuxieNativePlayerStepResult? {
        guard isShowing(shown) else {
            scrolled += input.scrolls.map { NuxMachineScrolled($0, .refused) }
            return nil
        }
        if let screenIndex = screens.firstIndex(where: { $0.presented.shown == shown }),
           !screens[screenIndex].componentArtboardsMaterialized
        {
            let fallback = fallbackComponentArtboardSize(for: shown)
            let materialized = await ensureComponentArtboardsMaterialized(
                forScreenAt: screenIndex,
                fallback: fallback,
                now: now,
                &delivery
            )
            guard materialized else {
                scrolled += input.scrolls.map { NuxMachineScrolled($0, .refused) }
                return nil
            }
        }
        for tap in input.semanticTaps {
            do {
                try await player.queueSemanticAction(captureID: tap.captureID, nodeID: tap.nodeID, action: .tap)
            } catch {
                log.append(.refusedSemanticTap(shown, node: tap.nodeID))
            }
        }
        for request in input.scrolls {
            let moved: Bool
            do {
                switch request {
                case .reveal(let captureID, let nodeID):
                    moved = try await player.revealSemanticNode(captureID: captureID, nodeID: nodeID)
                case .page(let captureID, let region, let dx, let dy):
                    moved = try await player.scrollRegion(captureID: captureID, region: region, dx: dx, dy: dy)
                }
            } catch NuxieNativeRuntimeError.callFailed(let diagnostic) where diagnostic.status == .handleMismatch {
                scrolled.append(NuxMachineScrolled(request, .stale))
                continue
            } catch {
                log.append(.refusedScroll(shown, request))
                scrolled.append(NuxMachineScrolled(request, .refused))
                continue
            }
            scrolled.append(NuxMachineScrolled(request, moved ? .moved : .stayed))
        }
        let step: NuxieNativePlayerStepResult
        do {
            step = try await runPlayerStep(
                player,
                pointers: input.pointers,
                focusInputs: input.focusInputs,
                textEdits: input.textEdits,
                elapsedSeconds: elapsedSeconds
            )
        } catch is CancellationError {
            return nil
        } catch is EngineStepDeadlineExceeded {
            wedgedPlayers.insert(ObjectIdentifier(player))
            player.quarantineSharedExecutor()
            do {
                let faultRows = try session.hostFault(.engineDeadline)
                await apply(faultRows, now: now, &delivery)
            } catch {
                fail(NuxMachineEdgeFault(code: "engine.deadline", detail: "engine step deadline expired"), &delivery)
            }
            return nil
        } catch {
            let failed = NuxMachineEdgeFault(code: "engine.step", detail: "\(error)")
            if let rows = try? session.rows(), case .end(.fault, _)? = rows.last {
                await apply(rows, now: now, &delivery, then: failed)
            } else {
                fail(failed, &delivery)
            }
            return nil
        }
        // The step's first round applied everything held for the
        // presentation, and its later rounds applied their own writes.
        if let index = screens.firstIndex(where: { $0.presented.shown == shown }) {
            screens[index].undrawn = false
        }
        handleScene3dAudioCommands(step.hostCommands, on: shown)
        handleHapticCommands(step.hostCommands, on: shown)
        syncAudioProcessorMixer(for: shown)
        let rows: [NuxMachineRow]
        do {
            rows = try session.rows()
        } catch {
            await refused(error, doing: "the step's rows", now: now, &delivery)
            return nil
        }
        await apply(rows, now: now, &delivery)
        if !step.presentationDrags.isEmpty {
            await forwardPresentationDrags(step.presentationDrags, on: shown, now: now, &delivery)
        }
        // Forward each committed CSS `DragSource` swipe from this step. Each
        // `nux_machine_scene_swipe` call delivers and replaces the session's
        // effect rows, so read and apply its rows after every call rather than
        // once after the loop. Any scene writes held by the swipe's action are
        // applied in this same frame by `stepPlayers`'s `holdsWrites` loop.
        for swipe in step.swipes {
            guard fault == nil, isShowing(shown) else { break }
            let swipeRows: [NuxMachineRow]
            do {
                swipeRows = try session.sceneSwipe(swipe.object, direction: swipe.direction, on: shown, now: now)
                invalidatePresentedCache()
            } catch {
                await refused(error, doing: "a scene swipe on \(shown.instance)", now: now, &delivery)
                return nil
            }
            await apply(swipeRows, now: now, &delivery)
        }
        guard await forwardPresses(step.presses, on: shown, now: now, &delivery) else { return nil }
        return step
    }

    private func interactiveDragTarget(
        for page: NuxMachineShown,
        in wanted: [NuxMachinePresented]
    ) -> NuxMachineShown? {
        if let screen = screens.first(where: { $0.presented.shown == page }),
           let step = screen.step, !step.leaving.isEmpty
        {
            return nil
        }
        return Self.rows(of: page, in: wanted).last?.shown ?? page
    }

    private func forwardPresentationDrags(
        _ drags: [NuxieNativePresentationDrag],
        on shown: NuxMachineShown,
        now: Int64,
        _ delivery: inout Delivery
    ) async {
        for drag in drags {
            guard fault == nil else { return }
            switch drag.phase {
            case .begin:
                clearActiveEngineDrag()
                let wanted = showing()
                guard wanted.contains(where: { $0.shown == shown }) else { return }
                guard let target = interactiveDragTarget(for: shown, in: wanted) else { continue }
                let startedBack = (try? session.presentationBeginInteractive(for: target, gesture: .back)) ?? false
                let started = startedBack || ((try? session.presentationBeginInteractive(for: target, gesture: .down)) ?? false)
                invalidatePresentedCache()
                if started {
                    activeEngineDragShown = target
                    activeEngineDragPage = shown
                    if let beginRows = try? session.rows(), !beginRows.isEmpty {
                        await apply(beginRows, now: now, &delivery)
                    }
                    guard fault == nil, activeEngineDragShown == target, isShowing(target) else {
                        if activeEngineDragShown == target { clearActiveEngineDrag() }
                        continue
                    }
                    if drag.progress.isFinite {
                        try? session.presentationScrub(for: target, progress: drag.progress)
                        invalidatePresentedCache()
                        if let dragRows = try? session.rows(), !dragRows.isEmpty {
                            await apply(dragRows, now: now, &delivery)
                        }
                    }
                }
            case .scrub:
                guard activeEngineDragPage == shown, let target = activeEngineDragShown else { continue }
                guard isShowing(target) else {
                    clearActiveEngineDrag()
                    continue
                }
                guard drag.progress.isFinite else { continue }
                try? session.presentationScrub(for: target, progress: drag.progress)
                invalidatePresentedCache()
                if let dragRows = try? session.rows(), !dragRows.isEmpty {
                    await apply(dragRows, now: now, &delivery)
                }
            case .release:
                guard activeEngineDragPage == shown, let target = activeEngineDragShown else { continue }
                clearActiveEngineDrag()
                guard isShowing(target) else { continue }
                let velocity: Float = drag.velocity.isFinite ? drag.velocity : 0
                try? session.presentationRelease(for: target, commit: drag.commit, velocity: velocity)
                invalidatePresentedCache()
                if let dragRows = try? session.rows(), !dragRows.isEmpty {
                    await apply(dragRows, now: now, &delivery)
                }
            case .cancel:
                guard activeEngineDragPage == shown, let target = activeEngineDragShown else { continue }
                clearActiveEngineDrag()
                guard isShowing(target) else { continue }
                try? session.presentationRelease(for: target, commit: false, velocity: 0)
                invalidatePresentedCache()
                if let dragRows = try? session.rows(), !dragRows.isEmpty {
                    await apply(dragRows, now: now, &delivery)
                }
            }
        }
    }

    /// Test seam: forward synthetic step presentation drags through
    /// `forwardPresentationDrags` in a delivery turn.
    func forwardStepPresentationDrags(
        _ drags: [NuxieNativePresentationDrag],
        on shown: NuxMachineShown,
        now: Int64
    ) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                try? session.setNow(now)
                await forwardPresentationDrags(drags, on: shown, now: now, &delivery)
            }
        }
    }

    private static func reportedPressName(_ kind: NuxieNativePressKind) -> String? {
        switch kind {
        case .tap: return "tap"
        case .slide: return "slide"
        case .change, .submit, .blur, .dismiss: return nil
        }
    }

    /// Forward each tap press (`nux_machine_scene_press`) and slider drag
    /// press (`nux_machine_scene_slide`) from a step result, handling each
    /// call's effect rows before the next. Field change, submit, blur, and
    /// overlay dismiss kinds are delivered through the driver round. A press
    /// on a page that has ended (`unknownInstance`) is passed over with no
    /// fault.
    private func forwardPresses(
        _ presses: [NuxieNativePress],
        on shown: NuxMachineShown,
        now: Int64,
        _ delivery: inout Delivery
    ) async -> Bool {
        for press in presses where press.kind == .tap || press.kind == .slide {
            guard fault == nil else { return false }
            let rows: [NuxMachineRow]
            do {
                switch press.kind {
                case .tap:
                    rows = try deliverPress(press, shown, now)
                case .slide:
                    rows = try deliverSlide(press, shown, now)
                case .change, .submit, .blur, .dismiss:
                    continue
                }
            } catch NuxMachineError.unknownInstance {
                return true
            } catch {
                let kindName = press.kind == .slide ? "slide" : "press"
                await refused(error, doing: "a \(kindName) on \(shown.instance)", now: now, &delivery)
                return false
            }
            await apply(rows, now: now, &delivery)
        }
        return fault == nil
    }

    /// Test seam: forward synthetic step presses through `forwardPresses` in a
    /// delivery turn.
    func forwardStepPresses(_ presses: [NuxieNativePress], on shown: NuxMachineShown, now: Int64) async {
        await inTurn { turn in
            await deliver(turn, stopped: ()) { delivery in
                _ = await forwardPresses(presses, on: shown, now: now, &delivery)
            }
        }
    }

    /// A store's answer, as its own delivery. An answer to a retired call
    /// is dropped: the record that issued it has ended, the machine dropped
    /// the call with it, and a store that failed for it has nothing left to
    /// fail. Otherwise the call is the open record's own and unanswered: a
    /// store that could not perform it is a fault, an unawaited call's
    /// reply is recorded, and an awaited call's goes to the session as it
    /// came, the answer's fields or the store's failure.
    ///
    /// The session may no longer have that send out: a newer send into the
    /// same mutation let it go, or `none` was assigned to it. The call was
    /// still performed, and its reply is a late one, not a refusal: the
    /// session answers `unknown_call`, and the reply is dropped as one to a
    /// retired call is, nothing applied and no fault. Only the session can
    /// tell, so the edge asks it first and logs the reply after: `.reply`
    /// for one it took or refused, `.dropped` for one it did not have out.
    /// Any other refusal (`reply_does_not_fit` included) is a fault.
    private func answer(_ answer: Answer, now: Int64, _ delivery: inout Delivery) async {
        let call = answer.call
        guard unanswered.remove(call.id) != nil else {
            let reply: NuxMachineReply?
            if case .reply(let result) = answer.outcome { reply = try? result.get() } else { reply = nil }
            log.append(.dropped(call.id, reply: reply))
            return
        }
        switch answer.outcome {
        case .reply(let result):
            let reply: NuxMachineReply
            switch result {
            case .success(let given):
                reply = given
            case .failure(NuxMachineStoreFault.unknownExtern(let name)):
                fail(NuxMachineEdgeFault(code: "store.unknown-extern",
                    detail: "the store cannot perform \(name)"), &delivery)
                return
            case .failure(let error):
                fail(NuxMachineEdgeFault(code: "store.failed", detail: "\(call.externName): \(error)"), &delivery)
                return
            }
            guard call.awaited else {
                log.append(.reply(call.id, reply))
                return
            }
            let rows: [NuxMachineRow]
            do {
                rows = try session.reply(call.id, reply, now: now)
            } catch NuxMachineError.unknownCall, NuxMachineError.noRecord {
                log.append(.dropped(call.id, reply: reply))
                return
            } catch {
                log.append(.reply(call.id, reply))
                await refused(error, doing: "the reply \(reply)", now: now, &delivery)
                return
            }
            log.append(.reply(call.id, reply))
            await apply(rows, now: now, &delivery)
        case .asked(let bytes):
            guard call.awaited else { return }
            let outcome: (answered: NuxMachineAsked?, rows: [NuxMachineRow])
            do {
                outcome = try session.asked(call.id, answer: bytes, now: now)
            } catch NuxMachineError.unknownCall, NuxMachineError.noRecord {
                log.append(.dropped(call.id, reply: nil))
                return
            } catch NuxMachineError.bytesRefused {
                await replyOffline(call, now: now, &delivery)
                return
            } catch {
                await refused(error, doing: "the server's answer to \(call.externName)", now: now, &delivery)
                return
            }
            switch outcome.answered {
            case .replied:
                await apply(outcome.rows, now: now, &delivery)
            case .waits:
                // The server took the arrival and is still running it. Leave
                // the call out for the ask-about-call walk to ask later.
                break
            case .offline:
                await replyOffline(call, now: now, &delivery)
            case nil:
                // Too much unsaid: apply any rows and let the next walk ask again.
                await apply(outcome.rows, now: now, &delivery)
            }
        }
    }

    private func replyOffline(_ call: NuxMachineCall, now: Int64, _ delivery: inout Delivery) async {
        let reply = NuxMachineReply.failure(Self.offline)
        let rows: [NuxMachineRow]
        do {
            rows = try session.reply(call.id, reply, now: now)
        } catch NuxMachineError.unknownCall, NuxMachineError.noRecord {
            log.append(.dropped(call.id, reply: reply))
            return
        } catch {
            log.append(.reply(call.id, reply))
            await refused(error, doing: "the offline reply to \(call.externName)", now: now, &delivery)
            return
        }
        log.append(.reply(call.id, reply))
        await apply(rows, now: now, &delivery)
    }

    /// The server call was either left out (`.later`) or handled by the host
    /// (`PrimerDevice`) through its own admission gate: clear the edge's pending
    /// task state without settling the call offline.
    private func serverCallFinished(_ id: NuxMachineCallID) {
        working[id] = nil
        storeTasks[id] = nil
        serverTasks[id] = nil
        unanswered.remove(id)
    }

    /// The store or server answered `call`: the answer waits for the next
    /// frame's turn, and the host is asked for that frame. It applies nothing
    /// and tells the owner nothing, so it needs no turn. An answer for a
    /// stopped or closed edge is not kept.
    private func arrived(_ call: NuxMachineCall, _ outcome: Answer.Outcome) {
        working[call.id] = nil
        storeTasks[call.id] = nil
        serverTasks[call.id] = nil
        guard fault == nil, !closedScreen else { return }
        mailbox.append(Answer(call: call, outcome: outcome))
        askIfWaiting()
    }

    // MARK: Rows inside a page

    /// A step playing inside a native page: a row arriving over the rows
    /// beneath it, or the top row leaving to the row beneath. Each row's
    /// own state machine plays its half on the phase written to it, and
    /// says when the half is over (`nux_machine_scene_row_half`). An
    /// arrival's step begins only once the round its first phase write
    /// released has mounted it. Which step plays is the session's choice
    /// ([`NuxMachineSession.rowStep(for:)`]), read once, right after the
    /// phase write that starts it.
    private struct RowStep {
        /// The engine's call a step begins and ends with.
        enum Engine {
            /// A row step (`nux_player_step_begin_row`) on the row named,
            /// mounted by `key`: the arriving row forward, the row beneath
            /// back. A cut and a fade play on one.
            case row(NuxMachineShown, key: Data)
            /// A step between two rows (`nux_player_step_begin_between`),
            /// named `name`, from the row `outgoing` to the row `incoming`,
            /// each mounted by its key. A `move` plays on one, and a fade
            /// that carries plays one at once before its row step.
            case between(outgoing: NuxMachineShown, outgoingKey: Data, incoming: NuxMachineShown,
                         incomingKey: Data, name: String)
        }

        /// The row whose half the step waits on: the arriving row forward,
        /// the leaving top row back.
        let waitsOn: NuxMachineShown
        /// The half that ends the step.
        let half: NuxMachineRowHalf
        /// The step the session chose.
        let played: NuxMachineRowStep
        /// The engine's call the step begins and ends with.
        let engine: Engine
        /// For a fade that carries (`fadeCarrying`), the step between the
        /// two rows that is begun, said to have begun and ended at once,
        /// right before the fade's own begin, so what it carries lands with
        /// no motion. Always a step between two rows; none for every other
        /// step.
        let carriesAtOnce: Engine?
        /// The rows that arrived beneath the arriving one in the same
        /// action: put to sleep once the round that mounts them has run, and
        /// before the step begins, so they are never shown. None back.
        let beneath: [NuxMachineShown]
        /// The rows put to sleep once the step ends: the row that was on
        /// top. None back.
        let sleepers: [NuxMachineShown]
        /// The rows that left the page, top last, told left once the step
        /// ends.
        let leaving: [NuxMachineShown]
        /// Whether the engine's step has begun. An arrival waits for the
        /// round that mounts its row first.
        var begun: Bool
        /// The frame moment at which the watchdog ends the step, once it has
        /// begun.
        var deadline: Int64

        /// Whether the step waits on its row's half: every step but a cut,
        /// which is one batch.
        var waits: Bool { played != .cut }

        /// How long the half the step waits on lasts, in milliseconds: a
        /// fade's half, or a move's whole length.
        var length: Int64 {
            switch played {
            case .cut: 0
            case .fade(let entering, let exiting), .fadeCarrying(_, _, let entering, let exiting):
                half == .entered ? entering : exiting
            case .move(_, _, let length): length
            }
        }
    }

    /// How long past a step's own length the watchdog waits, in
    /// milliseconds.
    private static let watchdogMargin: Int64 = 250

    /// Follow the rows the session shows inside the native page `page`,
    /// after a step of its player in a frame at `now`. The one place a
    /// row's arrival or leaving begins and ends.
    ///
    /// While a step plays inside the page, its row's half is watched, and
    /// the step ends once the row says the half is over or the watchdog
    /// runs out; any change to the page's rows meanwhile waits in the
    /// session until it has ended. So a row never goes from exiting
    /// straight to entering: a row that left is told left at the end of its
    /// own step and arrives in none, and a row shown again is a new row.
    ///
    /// A row presented meanwhile is not phased until the step has ended,
    /// so it is not mounted or drawn before its own arrival begins; one
    /// popped before then was never mounted, and the session forgets it
    /// with no leaving.
    ///
    /// Otherwise the session's rows are compared with the ones the edge
    /// followed, by identity, from the bottom up. Rows the session shows
    /// past those make a forward step for the top one; rows the edge
    /// followed past those, with none arriving, make a back step for the top
    /// one. The step is the session's answer once the arriving or leaving
    /// row's phase is written ([`NuxMachineSession.rowStep(for:)`]): a
    /// fade and a move wait on the row's half, and a cut is one batch.
    private func followRows(of page: NuxMachineShown, now: Int64, _ delivery: inout Delivery) async {
        guard fault == nil, let index = screens.firstIndex(where: { $0.presented.shown == page }),
              let player = screens[index].player else { return }
        let wanted = showing()
        // A page an earlier round closed goes with the sync, its rows with it.
        guard wanted.contains(where: { $0.shown == page }) else { return }
        if let step = screens[index].step {
            await watch(step, in: page, player: player, now: now, &delivery)
            return
        }
        let rows = Self.rows(of: page, in: wanted)
        let had = screens[index].rows
        var keep = 0
        while keep < had.count, keep < rows.count, had[keep].shown == rows[keep].shown { keep += 1 }
        let leaving = had.dropFirst(keep).map(\.shown)
        let arriving = rows.dropFirst(keep).map(\.shown)
        guard let top = arriving.last ?? leaving.last else {
            // The same rows: take what the session says of them now.
            screens[index].rows = rows
            return
        }
        if arriving.isEmpty {
            await back(from: top, to: rows.last?.shown ?? page, leaving: leaving, in: page, rows: rows,
                       player: player, now: now, &delivery)
            return
        }
        await forward(top, over: had.last?.shown ?? page, arrivingBeneath: Array(arriving.dropLast()),
                      leaving: leaving, in: page, rows: rows, now: now, &delivery)
    }

    /// A forward step inside the page `page`: the row `top` arrives over
    /// `beneath`, the row that was on top, which sleeps once it has, and
    /// `leaving` (a replaced row) leaves when it ends. Each row's first
    /// phase write releases its mount: a row arriving beneath the top one
    /// cuts, is written idle and is put to sleep before the step begins, and
    /// the arriving row is written entering, which chooses its step. A
    /// `move` names the session's `other` as the row it leaves, and so does
    /// the step a fade that carries plays at once before it. The page
    /// then holds writes and owes a step, whose round mounts the rows, the
    /// arriving one at the start of its step; the step begins once that
    /// round has run ([`watch`]).
    private func forward(_ top: NuxMachineShown, over beneath: NuxMachineShown,
                         arrivingBeneath: [NuxMachineShown], leaving: [NuxMachineShown],
                         in page: NuxMachineShown, rows: [NuxMachinePresented], now: Int64,
                         _ delivery: inout Delivery) async {
        for row in arrivingBeneath {
            guard await writePhase(.idle, of: row, now: now, &delivery) != nil else { return }
        }
        guard let key = await rowKey(of: top, now: now, &delivery),
              let held = await writePhase(.entering, of: top, now: now, &delivery),
              let played = await chosenStep(of: top, held: held, now: now, &delivery) else { return }
        let engine: RowStep.Engine
        var carriesAtOnce: RowStep.Engine?
        switch played {
        case .move(let other, let name, _):
            guard let otherKey = await rowKey(of: other, now: now, &delivery) else { return }
            engine = .between(outgoing: other, outgoingKey: otherKey, incoming: top, incomingKey: key, name: name)
        case .fadeCarrying(let other, let name, _, _):
            guard let otherKey = await rowKey(of: other, now: now, &delivery) else { return }
            engine = .row(top, key: key)
            carriesAtOnce = .between(outgoing: other, outgoingKey: otherKey, incoming: top, incomingKey: key, name: name)
        case .cut, .fade:
            engine = .row(top, key: key)
        }
        let step = RowStep(waitsOn: top, half: .entered, played: played, engine: engine, carriesAtOnce: carriesAtOnce,
                           beneath: arrivingBeneath, sleepers: [beneath], leaving: leaving, begun: false, deadline: now)
        changeScreen(page) { screen in
            screen.rows = rows
            screen.step = step
            screen.undrawn = true
        }
    }

    /// Begin the arrival `step` inside the page `page`, once the round its
    /// phase write released has run: nothing is held for the page. Before
    /// that the engine refuses the key, which is not mounted yet, so the
    /// page's next step runs the round and this is asked again after it.
    /// The rows that arrived beneath the arriving one are put to sleep
    /// first. A fade that carries first carries at once ([`carryAtOnce`]).
    /// A move the engine accepts is said to have begun for the arriving row
    /// ([`said(began:now:_:)`]) before anything else. A cut ends in the same
    /// batch; a fade or a move waits on its half from here. A begin the
    /// engine refuses is shown as a cut, and nothing is said to have begun.
    private func mounted(_ step: RowStep, in page: NuxMachineShown, player: NuxieNativeRuntime, now: Int64,
                         _ delivery: inout Delivery) async {
        let mounting: Bool
        do {
            mounting = try holdsWrites(page)
        } catch {
            await refused(error, doing: "whether row \(step.waitsOn.instance) is mounted", now: now, &delivery)
            return
        }
        guard !mounting else { return }
        if !step.beneath.isEmpty {
            guard let list = await pageList(now: now, &delivery) else { return }
            for row in step.beneath {
                guard let key = await rowKey(of: row, now: now, &delivery),
                      await sleep(row, true, key: key, list: list, player: player, &delivery) else { return }
            }
        }
        if let carry = step.carriesAtOnce {
            guard await carryAtOnce(carry, of: step.waitsOn, player: player, now: now, &delivery) else { return }
        }
        switch await begin(step.engine, of: step.waitsOn, player: player, &delivery) {
        case .failed:
            return
        case .refused:
            await shownAsCut(step, in: page, player: player, now: now, &delivery)
            return
        case .began:
            if case .between = step.engine {
                guard await said(began: step.waitsOn, now: now, &delivery) else { return }
            }
        }
        guard step.waits else {
            await finish(step, in: page, watchdog: false, player: player, now: now, &delivery)
            return
        }
        var begun = step
        begun.begun = true
        begun.deadline = now + step.length + Self.watchdogMargin
        changeScreen(page) { screen in
            screen.step = begun
            screen.undrawn = true
        }
    }

    /// A back step inside the page `page`: `leaving` leave it, `top` the
    /// one on top, and `destination` is shown again. The destination is
    /// woken and the top row's phase written to exiting, which chooses its
    /// step: a cut or a fade begins a row step on the destination, and a
    /// `move` a step between the top row and the session's `other`, said to
    /// have begun for the top row once the engine accepts it. A fade that
    /// carries first carries at once ([`carryAtOnce`]), then fades on the
    /// destination. A cut makes the same calls in one batch, its step ended
    /// as soon as it has begun. A begin the engine refuses is shown as a
    /// cut, and nothing is said to have begun.
    private func back(from top: NuxMachineShown, to destination: NuxMachineShown,
                      leaving: [NuxMachineShown], in page: NuxMachineShown, rows: [NuxMachinePresented],
                      player: NuxieNativeRuntime, now: Int64, _ delivery: inout Delivery) async {
        if let active = activeEngineDragShown, leaving.contains(active) {
            clearActiveEngineDrag()
        }
        guard let list = await pageList(now: now, &delivery),
              let key = await rowKey(of: destination, now: now, &delivery),
              await sleep(destination, false, key: key, list: list, player: player, &delivery) else { return }
        let held: Bool
        do {
            held = try session.rowPhase(.exiting, for: top)
            invalidatePresentedCache()
            log.append(.rowPhase(top, .exiting, held: held))
        } catch NuxMachineError.unknownInstance {
            // An interactive back/dismiss presentation already ran the row's
            // exit animation and finalized removal inside the session; sync
            // `screen.rows`, retire any remaining leaving rows, and redraw the
            // woken destination with no duplicate exit step.
            changeScreen(page) { screen in
                screen.rows = rows
                screen.undrawn = true
            }
            for row in leaving where row != top {
                guard await left(row, now: now, &delivery) else { return }
            }
            return
        } catch {
            await refused(error, doing: "the exiting phase of row \(top.instance)", now: now, &delivery)
            return
        }
        guard let played = await chosenStep(of: top, held: held, now: now, &delivery) else { return }
        let engine: RowStep.Engine
        var carriesAtOnce: RowStep.Engine?
        switch played {
        case .move(let other, let name, _):
            guard let topKey = await rowKey(of: top, now: now, &delivery),
                  let otherKey = await rowKey(of: other, now: now, &delivery) else { return }
            engine = .between(outgoing: top, outgoingKey: topKey, incoming: other, incomingKey: otherKey, name: name)
        case .fadeCarrying(let other, let name, _, _):
            guard let topKey = await rowKey(of: top, now: now, &delivery),
                  let otherKey = await rowKey(of: other, now: now, &delivery) else { return }
            engine = .row(destination, key: key)
            carriesAtOnce = .between(outgoing: top, outgoingKey: topKey, incoming: other, incomingKey: otherKey,
                                     name: name)
        case .cut, .fade:
            engine = .row(destination, key: key)
        }
        var step = RowStep(waitsOn: top, half: .exited, played: played, engine: engine, carriesAtOnce: carriesAtOnce,
                           beneath: [], sleepers: [], leaving: leaving, begun: true, deadline: now)
        changeScreen(page) { screen in
            screen.rows = rows
            screen.undrawn = true
        }
        if let carry = step.carriesAtOnce {
            guard await carryAtOnce(carry, of: top, player: player, now: now, &delivery) else { return }
        }
        switch await begin(step.engine, of: top, player: player, &delivery) {
        case .failed:
            return
        case .refused:
            await shownAsCut(step, in: page, player: player, now: now, &delivery)
            return
        case .began:
            if case .between = step.engine {
                guard await said(began: top, now: now, &delivery) else { return }
            }
        }
        guard step.waits else {
            await finish(step, in: page, watchdog: false, player: player, now: now, &delivery)
            return
        }
        step.deadline = now + step.length + Self.watchdogMargin
        changeScreen(page) { $0.step = step }
    }

    /// Watch the step playing inside the page `page` at the frame moment
    /// `now`: an arrival whose step has not begun begins it once its row is
    /// mounted; otherwise the step ends once its row says its half is over,
    /// or at its deadline, whichever comes first.
    private func watch(_ step: RowStep, in page: NuxMachineShown, player: NuxieNativeRuntime, now: Int64,
                       _ delivery: inout Delivery) async {
        guard step.begun else {
            await mounted(step, in: page, player: player, now: now, &delivery)
            return
        }
        let half: NuxMachineRowHalf?
        do {
            if let reader = rowHalfReader {
                half = try reader(step.waitsOn)
            } else {
                half = try session.rowHalf(for: step.waitsOn)
            }
        } catch {
            await refused(error, doing: "the half of row \(step.waitsOn.instance)", now: now, &delivery)
            return
        }
        let over = half == step.half
        guard over || now >= step.deadline else { return }
        await finish(step, in: page, watchdog: !over, player: player, now: now, &delivery)
    }

    /// End `step` inside the page `page`: an arriving row that waited on
    /// its half is written idle, the engine's step ends, the row beneath an
    /// arrival sleeps, and each row that left is told so. The page then
    /// owes a step, which applies all of it before the frame is drawn.
    private func finish(_ step: RowStep, in page: NuxMachineShown, watchdog: Bool,
                        player: NuxieNativeRuntime, now: Int64, _ delivery: inout Delivery) async {
        changeScreen(page) { $0.step = nil }
        if step.waits, step.half == .entered {
            guard await writePhase(.idle, of: step.waitsOn, now: now, &delivery) != nil else { return }
        }
        guard await end(step.engine, of: step.waitsOn, watchdog: watchdog, player: player, &delivery),
              await putAway(step, player: player, now: now, &delivery) else { return }
        changeScreen(page) { $0.undrawn = true }
    }

    /// Show `step`, whose begin the engine refused, as a cut (`nux_machine.h`,
    /// ROWS INSIDE A PAGE): after an entering write, the arriving row is
    /// written idle and the row beneath put to sleep; after an exiting one,
    /// every row that left is told so. Nothing began, so no end call
    /// follows. The page then owes a step, which draws the row at rest; a
    /// page the refusal leaves unable to step fails in that step, as any
    /// other does.
    private func shownAsCut(_ step: RowStep, in page: NuxMachineShown, player: NuxieNativeRuntime, now: Int64,
                            _ delivery: inout Delivery) async {
        log.append(.rowStepRefused(step.waitsOn))
        changeScreen(page) { $0.step = nil }
        if step.half == .entered {
            guard await writePhase(.idle, of: step.waitsOn, now: now, &delivery) != nil else { return }
        }
        guard await putAway(step, player: player, now: now, &delivery) else { return }
        changeScreen(page) { $0.undrawn = true }
    }

    /// Once `step` is over, put the row that was on top beneath an arrival
    /// to sleep, and tell each row that left the page it has. False, with
    /// the edge stopped, when a call is refused.
    private func putAway(_ step: RowStep, player: NuxieNativeRuntime, now: Int64,
                         _ delivery: inout Delivery) async -> Bool {
        if !step.sleepers.isEmpty {
            guard let list = await pageList(now: now, &delivery) else { return false }
            for sleeper in step.sleepers {
                guard let key = await rowKey(of: sleeper, now: now, &delivery),
                      await sleep(sleeper, true, key: key, list: list, player: player, &delivery) else { return false }
            }
        }
        for row in step.leaving {
            guard await left(row, now: now, &delivery) else { return false }
        }
        return true
    }

    /// Change the Screen of the native page `page`, while the edge holds it.
    private func changeScreen(_ page: NuxMachineShown, _ change: (inout Screen) -> Void) {
        guard let index = screens.firstIndex(where: { $0.presented.shown == page }) else { return }
        change(&screens[index])
    }

    /// The key the row of `row` is mounted by in its page's list, as the
    /// session gives it. None, with the edge stopped, when it refuses.
    private func rowKey(of row: NuxMachineShown, now: Int64, _ delivery: inout Delivery) async -> Data? {
        do {
            return try session.rowKey(for: row)
        } catch {
            await refused(error, doing: "the key of row \(row.instance)", now: now, &delivery)
            return nil
        }
    }

    /// The name of the page's keyed list, as the session gives it. On empty
    /// command-built surfaces (`session.sceneRecords().isEmpty`), the session
    /// has no authored `page` artboard and answers `noArtboard`; return `"page"` so
    /// row-sleep bookkeeping continues without faulting while `Session` drives row
    /// visibility directly via command batches.
    private func pageList(now: Int64, _ delivery: inout Delivery) async -> String? {
        do {
            return try session.pageList()
        } catch NuxMachineError.noArtboard {
            if let records = try? session.sceneRecords(), records.isEmpty {
                return "page"
            }
            await refused(NuxMachineError.noArtboard, doing: "the page's list", now: now, &delivery)
            return nil
        } catch {
            await refused(error, doing: "the page's list", now: now, &delivery)
            return nil
        }
    }

    /// The step the session chose for `row` by the phase write that
    /// answered `held`. None, with the edge stopped, when the session
    /// refuses, or when what it chose disagrees with what the write held:
    /// a fade and a move hold a phase, and a cut holds none (`nux_machine.h`,
    /// ROWS INSIDE A PAGE).
    private func chosenStep(of row: NuxMachineShown, held: Bool, now: Int64,
                            _ delivery: inout Delivery) async -> NuxMachineRowStep? {
        let played: NuxMachineRowStep
        do {
            played = try session.rowStep(for: row)
        } catch {
            await refused(error, doing: "the step of row \(row.instance)", now: now, &delivery)
            return nil
        }
        guard held == (played != .cut) else {
            fail(NuxMachineEdgeFault(code: "edge.row-step",
                detail: "row \(row.instance) plays \(played), and its phase write held "
                    + (held ? "a phase" : "none")), &delivery)
            return nil
        }
        return played
    }

    /// Write `phase` for `row`: whether the session held it, which is
    /// whether the row's step waits. None, with the edge stopped, when the
    /// session refuses it.
    private func writePhase(_ phase: NuxMachineRowPhase, of row: NuxMachineShown, now: Int64,
                            _ delivery: inout Delivery) async -> Bool? {
        do {
            let held = try session.rowPhase(phase, for: row)
            invalidatePresentedCache()
            log.append(.rowPhase(row, phase, held: held))
            return held
        } catch {
            await refused(error, doing: "the \(phase) phase of row \(row.instance)", now: now, &delivery)
            return nil
        }
    }

    /// Tell the session `row` has left its page. A row whose page is gone
    /// answers that the session does not know it, which is no fault: the
    /// page took it. False, with the edge stopped, for any other refusal.
    private func left(_ row: NuxMachineShown, now: Int64, _ delivery: inout Delivery) async -> Bool {
        if activeEngineDragShown == row {
            clearActiveEngineDrag()
        }
        do {
            try session.rowLeft(row)
            invalidatePresentedCache()
            log.append(.rowLeft(row))
        } catch NuxMachineError.unknownInstance {
            return true
        } catch {
            await refused(error, doing: "that row \(row.instance) left", now: now, &delivery)
            return false
        }
        return true
    }

    /// What a begin of a step came to.
    private enum Begin {
        case began
        /// The engine refused it as an invalid argument (a flight whose box
        /// is empty at take-off, a step already running, a key it does not
        /// know): the step is shown as a cut.
        case refused
        /// Anything else went wrong, and the edge stopped.
        case failed
    }

    /// Begin the engine's call `engine` of the step of `row`: a row step, or
    /// a step between two rows. Only the engine's invalid-argument status is
    /// a refusal; a closed player, a missing handle or any other failure
    /// stops the edge.
    private func begin(_ engine: RowStep.Engine, of row: NuxMachineShown, player: NuxieNativeRuntime,
                       _ delivery: inout Delivery) async -> Begin {
        let isBetween: Bool
        switch engine {
        case .row:
            isBetween = false
        case .between:
            isBetween = true
        }
        if let refuser = rowStepBeginRefuser, refuser(row, isBetween) {
            return .refused
        }
        do {
            switch engine {
            case .row(_, let key):
                try await player.stepBeginRow(incomingKey: key)
            case .between(_, let outgoingKey, _, let incomingKey, let name):
                try await player.stepBeginBetween(outgoingKey: outgoingKey, incomingKey: incomingKey, stepName: name)
            }
        } catch NuxieNativeRuntimeError.callFailed(let diagnostic) where diagnostic.status == .invalidArgument {
            return .refused
        } catch {
            fail(NuxMachineEdgeFault(code: "engine.row-step",
                detail: "begin the step of row \(row.instance): \(error)"), &delivery)
            return .failed
        }
        switch engine {
        case .row(let row, _):
            log.append(.rowStepBegan(row))
        case .between(let outgoing, _, let incoming, _, _):
            log.append(.rowStepBetweenBegan(from: outgoing, to: incoming))
        }
        return .began
    }

    /// End the engine's call `engine` of the step of `row`, with the keys
    /// and name it began with. False, with the edge stopped, when the engine
    /// refuses it.
    private func end(_ engine: RowStep.Engine, of row: NuxMachineShown, watchdog: Bool,
                     player: NuxieNativeRuntime, _ delivery: inout Delivery) async -> Bool {
        do {
            switch engine {
            case .row(_, let key):
                try await player.stepEndRow(incomingKey: key)
            case .between(_, let outgoingKey, _, let incomingKey, let name):
                try await player.stepEndBetween(outgoingKey: outgoingKey, incomingKey: incomingKey, stepName: name)
            }
        } catch {
            fail(NuxMachineEdgeFault(code: "engine.row-step",
                detail: "end the step of row \(row.instance): \(error)"), &delivery)
            return false
        }
        switch engine {
        case .row(let row, _):
            log.append(.rowStepEnded(row, watchdog: watchdog))
        case .between(let outgoing, _, let incoming, _, _):
            log.append(.rowStepBetweenEnded(from: outgoing, to: incoming, watchdog: watchdog))
        }
        return true
    }

    /// Tell the session the step between two rows of `row` began, right
    /// after the engine accepted its begin (`nux_machine.h`, ROWS INSIDE A
    /// PAGE): the arriving row forward, the leaving row back. The call
    /// delivers, so its rows are applied after it is logged; the rows of
    /// the player's step before it were applied when that step ran. False,
    /// with the edge stopped, when the session refuses it or its rows end in
    /// a fault.
    private func said(began row: NuxMachineShown, now: Int64, _ delivery: inout Delivery) async -> Bool {
        let rows: [NuxMachineRow]
        do {
            rows = try session.rowBegun(row, now: now)
        } catch {
            await refused(error, doing: "that the step of row \(row.instance) began", now: now, &delivery)
            return false
        }
        log.append(.rowBegun(row))
        await apply(rows, now: now, &delivery)
        return fault == nil
    }

    /// The step between two rows, `between`, of a fade that carries
    /// (`fadeCarrying`), played in one go before the fade's own begin, with
    /// no round of the page between: begun, said to have begun for `row`
    /// and ended, so what it carries lands with no motion (`nux_machine.h`,
    /// ROWS INSIDE A PAGE). A begin the engine refuses carries nothing and is
    /// not said to have begun: the fade plays as it would have. False, with
    /// the edge stopped, when a call fails.
    private func carryAtOnce(_ between: RowStep.Engine, of row: NuxMachineShown, player: NuxieNativeRuntime,
                             now: Int64, _ delivery: inout Delivery) async -> Bool {
        switch await begin(between, of: row, player: player, &delivery) {
        case .failed:
            return false
        case .refused:
            return true
        case .began:
            break
        }
        guard await said(began: row, now: now, &delivery) else { return false }
        return await end(between, of: row, watchdog: false, player: player, &delivery)
    }

    /// Put `row`, mounted by `key` in the page's list `list`, to sleep, or
    /// wake it. False, with the edge stopped, when the engine refuses it.
    private func sleep(_ row: NuxMachineShown, _ asleep: Bool, key: Data, list: String,
                       player: NuxieNativeRuntime, _ delivery: inout Delivery) async -> Bool {
        do {
            try await player.setKeyedRowCollapsed(list: list, key: key, collapsed: asleep)
        } catch {
            fail(NuxMachineEdgeFault(code: "engine.row-step",
                detail: "\(asleep ? "put row \(row.instance) to sleep" : "wake row \(row.instance)"): \(error)"),
                &delivery)
            return false
        }
        log.append(.rowAsleep(row, asleep))
        return true
    }

    // MARK: The byte source

    private func cancelFetch(for request: AssetRequest) {
        fetching[request]?.cancel()
        fetching[request] = nil
        fetchingPriority[request] = nil
        fetchingPriorityBox[request] = nil
        if let fetchID = fetchingID.removeValue(forKey: request) {
            bytes.retireFetch(fetchID: fetchID)
        }
        nextFetchToken &+= 1
        fetchingToken[request] = nextFetchToken
    }

    /// Ask the byte source for `request`: the work starts in a task
    /// of its own, as a store's call does ([`perform`]), and whatever asked
    /// goes on. Its answer arrives later ([`assetArrived`]). If an existing
    /// in-flight fetch is running at a strictly lower priority (e.g. `.prefetch`
    /// while a screen now demands `.critical` or `.visible`), cooperatively
    /// promotes it in place via [`NuxMachineByteSource.promoteBatch(_:)`] so
    /// active downloads continue seamlessly from their current byte offset;
    /// falls back to cancelling and restarting only for byte sources without
    /// in-place promotion support.
    private func ask(_ request: AssetRequest, priority: NuxMachineAssetPriority = .critical) {
        if let existingPriority = fetchingPriority[request] {
            if existingPriority <= priority {
                return
            }
            if let fetchID = fetchingID[request] {
                let promoted = bytes.promoteBatch([
                    NuxMachineAssetPromotion(path: request.path, fetchID: fetchID, priority: priority)
                ])
                if promoted.contains(fetchID) {
                    fetchingPriorityBox[request]?.promote(to: priority)
                    fetchingPriority[request] = priority
                    return
                }
            } else if bytes.promote(for: request.path, to: priority) {
                fetchingPriorityBox[request]?.promote(to: priority)
                fetchingPriority[request] = priority
                return
            }
            cancelFetch(for: request)
        }
        nextFetchToken &+= 1
        let token = nextFetchToken
        let fetchID = UUID()
        let priorityBox = FetchPriorityBox(priority)
        fetchingToken[request] = token
        fetchingPriority[request] = priority
        fetchingPriorityBox[request] = priorityBox
        fetchingID[request] = fetchID
        let source = bytes
        // The task holds the edge weakly: an edge let go of takes no answer.
        // It is recorded before this method returns, and its answer needs
        // the actor, so the answer cannot arrive before it is recorded.
        fetching[request] = Task { [weak self] in
            await NuxMachineAssetFetchContext.$fetchID.withValue(fetchID) {
                let answer: Result<AssetPayload, any Error>
                do {
                    switch request.kind {
                    case .file:
                        answer = .success(.data(try await source.bytes(for: request.path, priority: priorityBox.priority)))
                    case .shader:
                        answer = .success(.data(try await source.shaderBytes(for: request.path, priority: priorityBox.priority)))
                    case .video:
                        if let url = try await source.fileURL(for: request.path, priority: priorityBox.priority) {
                            answer = .success(.fileURL(url))
                        } else {
                            answer = .success(.data(try await source.bytes(for: request.path, priority: priorityBox.priority)))
                        }
                    }
                } catch {
                    answer = .failure(error)
                }
                await self?.assetArrived(request, token: token, answer)
            }
        }
    }

    /// The byte source answered for `request`: its bytes or local file URL are
    /// kept, or, when it had none, why ([`ExperienceShellRecoveryReason`]). It
    /// opens nothing, tells the owner nothing and takes no turn; it asks the
    /// host for the frame whose turn acts on it ([`settleAssets`]). An answer
    /// for a stopped, closed, or superseded edge request is ignored.
    private func assetArrived(
        _ request: AssetRequest,
        token: UInt64,
        _ answer: Result<AssetPayload, any Error>
    ) {
        guard fetchingToken[request] == token else { return }
        fetching[request] = nil
        fetchingPriority[request] = nil
        fetchingPriorityBox[request] = nil
        if let fetchID = fetchingID.removeValue(forKey: request) {
            bytes.retireFetch(fetchID: fetchID)
        }
        guard fault == nil, !closedScreen else { return }
        let activeScreenNeedsAsset = isActiveScreenAsset(request)
        let activeDeferred = isActiveDeferredPicture(request)
        let pendingAudioNeedsAsset = isPendingSessionAudioAsset(request)
        switch answer {
        case .success(.data(let given)) where !given.isEmpty:
            suppliedVideoURLs[request] = nil
            supplied[request] = given
            failed[request] = nil
            if !activeDeferred {
                blockingAfterFailure.remove(request)
            }
        case .success(.fileURL(let url)) where Self.isNonEmptyLocalFile(url):
            supplied[request] = nil
            suppliedVideoURLs[request] = url
            failed[request] = nil
            if !activeDeferred {
                blockingAfterFailure.remove(request)
            }
        case .success:
            if pendingAudioNeedsAsset {
                dropPendingSessionAudioPlays(forPath: request.path)
            }
            if !activeScreenNeedsAsset {
                return
            }
            failed[request] = .unavailable
            if activeDeferred {
                blockingAfterFailure.insert(request)
            }
        case .failure(let error):
            if pendingAudioNeedsAsset {
                dropPendingSessionAudioPlays(forPath: request.path)
            }
            if !activeScreenNeedsAsset {
                return
            }
            failed[request] = ExperienceShellRecoveryReason(error: error)
            if activeDeferred {
                blockingAfterFailure.insert(request)
            }
        }
        recomputeBlockingAssetFailures()
        guard activeScreenNeedsAsset || pendingAudioNeedsAsset else { return }
        assetNews = true
        askIfWaiting()
    }

    private static func isNonEmptyLocalFile(_ url: URL) -> Bool {
        guard url.isFileURL,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else {
            return false
        }
        return size.intValue > 0
    }

    /// Cancel every ask in flight: the edge has stopped or closed, and
    /// keeps no answer.
    private func stopFetching() {
        for work in fetching.values { work.cancel() }
        for fetchID in fetchingID.values { bytes.retireFetch(fetchID: fetchID) }
        fetching = [:]
        fetchingPriority = [:]
        fetchingPriorityBox = [:]
        fetchingID = [:]
        fetchingToken = [:]
        openingScopes = []
        assetNews = false
    }

    // MARK: Rows

    /// Apply one call's rows, in order, up to the first that faults, which
    /// stops the edge. `after` is a fault that follows the rows, if one does.
    ///
    /// - `present`, `pop` and `dismiss` are recorded and not acted on: what
    ///   is shown is the session's, and the sync shows it when the delivery
    ///   is over. A `dismiss` gives the owner its reason ([`Delivery`]).
    /// - `call`, `wake at`, `end` and `note` are performed in order.
    ///
    /// The log takes every row applied. A record that ended in a fault logs
    /// its `end` too: it is the record's own last row.
    private func apply(_ rows: [NuxMachineRow], now: Int64, _ delivery: inout Delivery,
                       then after: NuxMachineEdgeFault? = nil) async {
        invalidatePresentedCache()
        let deliveryEnding: NuxMachineEnding? = rows.compactMap { row in
            if case .end(let ending, _) = row { return ending }
            return nil
        }.first
        for row in rows {
            guard fault == nil else { return }
            switch row {
            case .present(let route, let instance, let presentation):
                log.append(.present(route: route, instance: instance, presentation: presentation))
            case .pop(let instance):
                log.append(.pop(instance: instance))
            case .dismiss(let reason):
                log.append(.dismiss(reason: reason))
                delivery.told(.dismiss(reason: reason))
                let isSynthesizedExitDismiss = (reason == nil && deliveryEnding == .exited)
                stopSessionAudio(loopsOnly: isSynthesizedExitDismiss)
            case .call(let call):
                perform(call, &delivery)
            case .wakeAt(let moment):
                log.append(.wakeAt(moment))
                delivery.told(.wakeAt(moment))
            case .end(let reason, let code):
                // The record's unanswered calls are retired with it: the
                // machine drops them, and their answers are dropped here.
                unanswered.removeAll()
                log.append(.end(reason: reason, fault: code))
                guard reason == .finished || reason == .exited else {
                    fail(NuxMachineEdgeFault(code: code ?? "machine.fault", detail: "the record ended in a fault"),
                         &delivery)
                    return
                }
                stopSessionAudio(loopsOnly: true)
                delivery.told(.end(reason))
            case .note(let note):
                log.append(.note(note))
            case .handOver:
                // The device posts the ending this leaves owed (see the
                // entry): nothing is faulted and nothing new is told to the
                // owner.
                log.append(.handOver)
            case .save(let fields):
                // The device says the saved slots to the server as well;
                // this host keeps nothing of its own from them.
                log.append(.save(fields))
            case .openWebSurface(let surface):
                log.append(.openWebSurface(surface))
                delivery.told(.openWebSurface(surface))
            case .haptic(let preset, let intensity):
                log.append(.haptic(preset: preset, intensity: intensity))
                ensureHapticActuator().playPreset(preset, intensity: intensity, ownerKey: .sessionAction)
            case .unknown:
                fail(NuxMachineEdgeFault(code: "edge.unhandled-row", detail: "\(row)"), &delivery)
                return
            }
        }
        if let after { fail(after, &delivery) }
        cancelSupersededServerCalls()
    }

    /// Sentinel error thrown when `engineStepDeadline` expires while stepping a player.
    private struct EngineStepDeadlineExceeded: Error {}

    private func runPlayerStep(
        _ player: NuxieNativeRuntime,
        pointers: [NuxieNativePointerEvent],
        focusInputs: [NuxieNativeFocusInput],
        textEdits: [NuxieNativeTextEdit],
        elapsedSeconds: Float
    ) async throws -> NuxieNativePlayerStepResult {
        defer { invalidatePresentedCache() }
        let performStep: @Sendable () async throws -> NuxieNativePlayerStepResult
        if let stepDriver {
            performStep = { try await stepDriver(player, pointers, focusInputs, textEdits, elapsedSeconds) }
        } else {
            performStep = {
                try await player.step(
                    pointers: pointers,
                    focusInputs: focusInputs,
                    textEdits: textEdits,
                    elapsedSeconds: elapsedSeconds
                )
            }
        }
        return try await runWithEngineDeadline(on: player, operation: performStep)
    }

    private func runWithEngineDeadline<Value: Sendable>(
        on player: NuxieNativeRuntime,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        guard let deadline = engineStepDeadline, deadline > 0 else {
            return try await operation()
        }
        guard isHere else {
            // Session `engine.deadline` faulting is suppressed while away, but a
            // detached shared-lane liveness watchdog still protects the
            // process-wide shared executor if this step genuinely wedges
            // (including during PrimerDevice's foreground return check).
            let watchdog = SharedLaneWatchdog()
            watchdog.arm(deadline: deadline, player: player)
            defer { watchdog.finish() }
            return try await operation()
        }
        let sleep = self.sleep
        let presenceFlag = self.presenceFlag
        let race = StepDeadlineRace<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let preSettled = race.install(continuation) {
                    continuation.resume(with: preSettled)
                    return
                }
                let stepTask = Task {
                    guard !Task.isCancelled else {
                        race.settle(.failure(CancellationError()))
                        return
                    }
                    // Keep a detached liveness watchdog tied to the native step
                    // itself so cancelling the outer Swift frame task never
                    // leaves a wedged shared-lane step unguarded.
                    let watchdog = SharedLaneWatchdog()
                    watchdog.arm(deadline: deadline, player: player)
                    defer { watchdog.finish() }
                    do {
                        let result = try await operation()
                        race.settle(.success(result))
                    } catch {
                        race.settle(.failure(error))
                    }
                }
                let timerTask = Task {
                    do {
                        try await sleep(deadline)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, presenceFlag.isHere else { return }
                    race.settle(.failure(EngineStepDeadlineExceeded()))
                }
                race.attach(step: stepTask, timer: timerTask)
            }
        } onCancel: {
            race.settle(.failure(CancellationError()))
        }
    }

    /// Detached shared-lane liveness watchdog that guarantees a wedged native
    /// step quarantines `NuxieNativeSharedRenderer.shared` even when session
    /// `engine.deadline` faulting is suppressed (`!isHere`) or the outer frame
    /// task is cancelled after native submission.
    private final class SharedLaneWatchdog: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var timer: Task<Void, Never>?

        func arm(deadline: TimeInterval, player: NuxieNativeRuntime) {
            let clamped = max(0.001, deadline)
            let nanos = UInt64((clamped * 1_000_000_000.0).rounded())
            let task = Task.detached(priority: .utility) { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: nanos)
                } catch {
                    return
                }
                guard let self, !self.isFinished else { return }
                player.quarantineSharedExecutor()
            }
            let cancelImmediately: Bool = lock.withLock {
                if finished { return true }
                timer = task
                return false
            }
            if cancelImmediately {
                task.cancel()
            }
        }

        private var isFinished: Bool {
            lock.withLock { finished }
        }

        func finish() {
            let pending: Task<Void, Never>? = lock.withLock {
                finished = true
                let existing = timer
                timer = nil
                return existing
            }
            pending?.cancel()
        }
    }

    private final class StepDeadlineRace<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var settled = false
        private var settledResult: Result<Value, any Error>?
        private var continuation: CheckedContinuation<Value, any Error>?
        private var stepTask: Task<Void, Never>?
        private var timerTask: Task<Void, Never>?

        /// Installs `continuation` if the race has not yet settled. If the
        /// race already settled (for example because the outer task was
        /// already cancelled before `install`), returns that result so the
        /// caller resumes with it directly (e.g. `CancellationError`).
        func install(
            _ continuation: CheckedContinuation<Value, any Error>
        ) -> Result<Value, any Error>? {
            lock.withLock {
                if settled {
                    return settledResult ?? .failure(CancellationError())
                }
                self.continuation = continuation
                return nil
            }
        }

        func attach(step: Task<Void, Never>, timer: Task<Void, Never>) {
            let cancelNow = lock.withLock { () -> Bool in
                if settled { return true }
                stepTask = step
                timerTask = timer
                return false
            }
            if cancelNow {
                step.cancel()
                timer.cancel()
            }
        }

        func settle(_ result: Result<Value, any Error>) {
            let taken = lock.withLock { () -> (CheckedContinuation<Value, any Error>?, Task<Void, Never>?, Task<Void, Never>?) in
                guard !settled else { return (nil, nil, nil) }
                settled = true
                settledResult = result
                defer {
                    continuation = nil
                    stepTask = nil
                    timerTask = nil
                }
                return (continuation, stepTask, timerTask)
            }
            taken.1?.cancel()
            taken.2?.cancel()
            taken.0?.resume(with: result)
        }
    }

    /// Cancels any in-flight `serverTasks` whose call id was pruned by the
    /// session (`UNIV-7193`: rapid on-demand `source server` reads whose
    /// arguments changed supersede the prior read immediately).
    private func cancelSupersededServerCalls() {
        guard !serverTasks.isEmpty else { return }
        let live: Set<NuxMachineCallID>
        do {
            live = Set(try session.callAsks().map(\.call))
        } catch {
            return
        }
        for (id, task) in serverTasks where !live.contains(id) {
            task.cancel()
            storeTasks[id]?.cancel()
            storeTasks[id] = nil
            serverTasks[id] = nil
            working[id] = nil
            unanswered.remove(id)
        }
    }

    /// A `call` row: client calls go to `open_link` (for `nux/app`) or to the
    /// store in row order; server-placed sends and live `source server` reads
    /// post their arrival bytes (`nux_machine_call_arrival`) through
    /// `serverCall` and read the server's `Asked` reply (`nux_machine_asked`).
    /// When the device is offline, without a server connection, for a server
    /// source read that has no arrival bytes, or on a proven refusal
    /// (`NuxMachineServerCallOutcome.offline`), the call fails fast with
    /// `Self.offline`. On `.keepOut` (`.later`) or `.handled`, the edge leaves
    /// the call out without settling it offline.
    private func perform(_ call: NuxMachineCall, _ delivery: inout Delivery) {
        log.append(.call(call))
        unanswered.insert(call.id)
        guard call.place == .client else {
            if let localServerCallHandler, let work = localServerCallHandler(call) {
                storeTasks[call.id] = work
                if !call.awaited {
                    unanswered.remove(call.id)
                    working[call.id] = Task { [weak self] in
                        _ = try? await work.value
                        await self?.serverCallFinished(call.id)
                    }
                    return
                }
                // Only calls with arrival records appear in `session.callAsks()`;
                // prepared server source reads (e.g. constant `access("pro")`) do
                // not, so tracking only arrival-backed calls in `serverTasks`
                // cancels superseded on-demand reads without cancelling prepared reads.
                let tracksSupersession = (try? session.callArrival(for: call.id)) != nil
                let task = Task { [weak self] in
                    let reply: Result<NuxMachineReply, any Error>
                    do {
                        reply = .success(try await work.value)
                    } catch {
                        reply = .failure(error)
                    }
                    guard !Task.isCancelled else {
                        await self?.serverCallFinished(call.id)
                        return
                    }
                    await self?.arrived(call, .reply(reply))
                }
                working[call.id] = task
                if tracksSupersession {
                    serverTasks[call.id] = task
                }
                return
            }
            // When `serverCall` is wired (e.g. `PrimerDevice`), delegate offline
            // decisions to it so `deliveryGate` and `.asking` admission govern
            // delivery. Only short-circuit `session.told.online == false` here
            // when no `serverCall` host is connected.
            guard call.awaited, let serverCall else {
                working[call.id] = Task { [weak self] in
                    await self?.arrived(call, .reply(.success(.failure(Self.offline))))
                }
                return
            }
            let arrival: Data
            do {
                arrival = try session.callArrival(for: call.id)
            } catch {
                // Prepared server source reads (such as `assigned`) and calls
                // with no arrival bytes settle offline at once.
                working[call.id] = Task { [weak self] in
                    await self?.arrived(call, .reply(.success(.failure(Self.offline))))
                }
                return
            }
            let task = Task { [weak self] in
                let outcome = await serverCall(call.id, arrival)
                guard !Task.isCancelled else { return }
                switch outcome {
                case .answer(let bytes):
                    await self?.arrived(call, .asked(bytes))
                case .keepOut, .handled:
                    await self?.serverCallFinished(call.id)
                case .offline:
                    await self?.arrived(call, .reply(.success(.failure(Self.offline))))
                }
            }
            serverTasks[call.id] = task
            working[call.id] = task
            return
        }
        // Built-in declarative `"nux/audio"` client sends (`play_audio` /
        // `stop_audio`) route directly into `Scene3dAudioPlayer` under
        // `Scene3dAudioPlayer.sessionAudioOwnerId` without leaking to app
        // extern routers or store handlers.
        if call.library == "nux/audio", !call.awaited,
           (call.externName == "play_audio" || call.externName == "stop_audio") {
            unanswered.remove(call.id)
            handleNuxAudioCall(call)
            return
        }
        if let callHandler, let work = callHandler(call) {
            if !call.awaited {
                unanswered.remove(call.id)
                working[call.id] = Task { [weak self] in
                    _ = try? await work.value
                    await self?.serverCallFinished(call.id)
                }
                return
            }
            storeTasks[call.id] = work
            working[call.id] = Task { [weak self] in
                let reply: Result<NuxMachineReply, any Error>
                do {
                    reply = .success(try await work.value)
                } catch {
                    reply = .failure(error)
                }
                await self?.arrived(call, .reply(reply))
            }
            return
        }
        // `nux/app`'s `send client open_link(url: string)` (`UNIV-7558`).
        if call.externName == "open_link" {
            let rawURL: String?
            if case .text(let value)? = call.arguments.first(where: { $0.name == "url" })?.value {
                rawURL = value
            } else if case .text(let value)? = call.arguments.first?.value {
                rawURL = value
            } else {
                rawURL = nil
            }
            if !call.awaited {
                // Fire-and-forget `send client open_link(url: string)` has no
                // return shape; do not call `session.reply`.
                unanswered.remove(call.id)
                guard let rawURL, let url = Self.validatedLinkURL(from: rawURL) else {
                    return
                }
                let opener = openLink
                working[call.id] = Task { [weak self] in
                    _ = await opener(url)
                    await self?.serverCallFinished(call.id)
                }
                return
            }
            guard let rawURL, let url = Self.validatedLinkURL(from: rawURL) else {
                let refusal = NuxMachineFailure(
                    code: .refused,
                    reason: "invalid-url",
                    message: "The link URL is invalid."
                )
                working[call.id] = Task { [weak self] in
                    await self?.arrived(call, .reply(.success(.failure(refusal))))
                }
                return
            }
            let opener = openLink
            working[call.id] = Task { [weak self] in
                let opened = await opener(url)
                let reply: NuxMachineReply
                if opened {
                    reply = .answer([.bool(true)])
                } else {
                    reply = .failure(NuxMachineFailure(
                        code: .refused,
                        reason: "open-link-failed",
                        message: "The link could not be opened."
                    ))
                }
                await self?.arrived(call, .reply(.success(reply)))
            }
            return
        }
        // The store takes the call here, on the actor, as the delivery's rows
        // come, so it sees a delivery's calls in their rows' order; its work
        // runs in the task it gives back, beside the others' (the store's
        // `perform`).
        let work = store.perform(call)
        storeTasks[call.id] = work
        // The task holds the edge weakly: an edge let go of takes no answer.
        // It is recorded before this method returns, and its answer needs
        // the actor, so the answer cannot arrive before it is recorded.
        working[call.id] = Task { [weak self] in
            let reply: Result<NuxMachineReply, any Error>
            do {
                reply = .success(try await work.value)
            } catch {
                reply = .failure(error)
            }
            await self?.arrived(call, .reply(reply))
        }
    }

    /// The answer to a call that runs on the server, from a client host with
    /// no connection to one. Its source is `offline_failure()` in the
    /// parent's machine harness, the value its client host gives. The Nux
    /// device replies with it too, to a send the server says never arrived.
    package static let offline = NuxMachineFailure(
        code: .offline, reason: "offline", message: "You're offline. Try again when you're connected.")

    /// A call the session refused, after the rows `earlier` that calls of
    /// the same delivery made. A call that ended the session still left
    /// rows, which end in its fault; they follow `earlier`, and all of them
    /// are applied as one delivery that ends in the fault ([`apply`]).
    private func refused(_ error: Error, doing what: String, now: Int64, after earlier: [NuxMachineRow] = [],
                         _ delivery: inout Delivery) async {
        var rows = earlier
        if case NuxMachineError.faulted(let left) = error { rows += left }
        let code = (error as? NuxMachineError)?.code ?? "unknown"
        await apply(rows, now: now, &delivery, then: NuxMachineEdgeFault(code: "machine.\(code)",
            detail: "the session refused \(what): \(error)"))
    }

    /// The one path for faults: the edge stops, records the code, and the
    /// delivery's report becomes the fault. The first fault is the one
    /// kept; a later one in the same delivery changes nothing, and a stopped
    /// edge delivers nothing more. Answers waiting for a frame go with it,
    /// and asks of the byte source in flight are cancelled. The delivery's
    /// sync then closes everything.
    private func fail(_ fault: NuxMachineEdgeFault, _ delivery: inout Delivery) {
        guard self.fault == nil else { return }
        self.fault = fault
        clearActiveEngineDrag()
        invalidatePresentedCache()
        mailbox = []
        deferredRecoveryTextEdits.removeAll()
        deferredRecoveryFocusInputs.removeAll()
        deferredRecoveryPointerExits.removeAll()
        stopFetching()
        pendingSessionAudioPlays.removeAll()
        scene3dAudio?.stopAll()
        hapticActuator?.stopAll()
        for task in serverTasks.values { task.cancel() }
        serverTasks.removeAll()
        delivery.faulted(fault)
    }

    // MARK: Compiled views

    /// A presentation the session shows, opened by the sync or, once its
    /// files are in, by [`settleAssets`]: a player on the compiled records,
    /// at the records' page, the same artboard for every presentation, whose
    /// row for this presentation is made from its component's artboard by
    /// the driver's first round, with every asset of the
    /// records filled ([`openRecords`]) and the session's driver for this
    /// presentation set on it once, with the canvas its surface is cleared
    /// to, and the records' faces ([`openRecords`]). The writes the
    /// presenting step made, and any made while it was held, are held for
    /// that driver and land in the player's first step. None, with the edge
    /// stopped, when any of it fails.
    private func fallbackComponentArtboardSize(for shown: NuxMachineShown) -> (width: Float, height: Float) {
        if let size = screens.first(where: { $0.presented.shown == shown })?.lastPlaceSize {
            return size
        }
        if let size = lastKnownViewportSize {
            return size
        }
        return (width: 390, height: 844)
    }

    private func materializeComponentArtboardsOnPlayer(
        _ player: NuxieNativeRuntime,
        descriptors: [NuxieNativeRuntime.EmptySurfaceComponentArtboard],
        now: Int64,
        doing: String,
        _ delivery: inout Delivery
    ) async -> Bool {
        guard !descriptors.isEmpty else { return true }
        let performMaterialize: @Sendable () async throws -> Void
        if let componentMaterializer {
            performMaterialize = { try await componentMaterializer(player, descriptors) }
        } else {
            performMaterialize = { try await player.materializeComponentArtboards(descriptors) }
        }
        do {
            try await runWithEngineDeadline(on: player, operation: performMaterialize)
            return true
        } catch is CancellationError {
            return false
        } catch is EngineStepDeadlineExceeded {
            wedgedPlayers.insert(ObjectIdentifier(player))
            player.quarantineSharedExecutor()
            do {
                let faultRows = try session.hostFault(.engineDeadline)
                await apply(faultRows, now: now, &delivery)
            } catch {
                fail(
                    NuxMachineEdgeFault(
                        code: "engine.deadline",
                        detail: "engine step deadline expired while \(doing)"
                    ),
                    &delivery
                )
            }
            return false
        } catch {
            fail(Self.openFault(error, doing: doing), &delivery)
            return false
        }
    }

    private func ensureComponentArtboardsMaterialized(
        forScreenAt index: Int,
        fallback: (width: Float, height: Float),
        now: Int64,
        _ delivery: inout Delivery
    ) async -> Bool {
        guard index < screens.count, let player = screens[index].player else { return false }
        guard !wedgedPlayers.contains(ObjectIdentifier(player)), !player.isExecutorQuarantined else { return false }
        let route = screens[index].presented.route
        let count: Int
        do {
            count = try session.sceneComponentArtboardCount()
        } catch {
            fail(Self.openFault(error, doing: "count component artboards for \(route)"), &delivery)
            return false
        }
        guard count > 0 else {
            screens[index].componentArtboardsMaterialized = true
            screens[index].materializedComponentArtboardsSize = nil
            return true
        }
        let descriptors: [NuxieNativeRuntime.EmptySurfaceComponentArtboard]
        do {
            let componentArtboards = try session.sceneComponentArtboards(
                fallbackWidth: fallback.width,
                fallbackHeight: fallback.height
            )
            descriptors = componentArtboards.map {
                NuxieNativeRuntime.EmptySurfaceComponentArtboard(
                    name: $0.name,
                    width: $0.width,
                    height: $0.height,
                    commands: $0.nxcb
                )
            }
        } catch {
            fail(Self.openFault(error, doing: "materialize component artboards for \(route)"), &delivery)
            return false
        }
        guard !descriptors.isEmpty else {
            screens[index].componentArtboardsMaterialized = true
            screens[index].materializedComponentArtboardsSize = nil
            return true
        }
        let materialized = await materializeComponentArtboardsOnPlayer(
            player,
            descriptors: descriptors,
            now: now,
            doing: "materialize component artboards for \(route)",
            &delivery
        )
        if materialized, index < screens.count, screens[index].player === player {
            screens[index].componentArtboardsMaterialized = true
            screens[index].materializedComponentArtboardsSize = fallback
        }
        return materialized
    }

    private func refreshComponentArtboards(
        forScreenAt index: Int,
        fallback: (width: Float, height: Float),
        now: Int64,
        _ delivery: inout Delivery
    ) async {
        guard index < screens.count, let player = screens[index].player else { return }
        guard screens[index].componentArtboardsMaterialized else { return }
        guard !wedgedPlayers.contains(ObjectIdentifier(player)), !player.isExecutorQuarantined else { return }
        let route = screens[index].presented.route
        let count: Int
        do {
            count = try session.sceneComponentArtboardCount()
        } catch {
            fail(Self.openFault(error, doing: "count component artboards for \(route)"), &delivery)
            return
        }
        guard count > 0 else { return }
        let descriptors: [NuxieNativeRuntime.EmptySurfaceComponentArtboard]
        do {
            let componentArtboards = try session.sceneComponentArtboards(
                fallbackWidth: fallback.width,
                fallbackHeight: fallback.height
            )
            guard !componentArtboards.isEmpty else { return }
            descriptors = componentArtboards.map {
                NuxieNativeRuntime.EmptySurfaceComponentArtboard(
                    name: $0.name,
                    width: $0.width,
                    height: $0.height,
                    commands: $0.nxcb
                )
            }
        } catch {
            fail(Self.openFault(error, doing: "materialize component artboards for \(route)"), &delivery)
            return
        }
        let refreshed = await materializeComponentArtboardsOnPlayer(
            player,
            descriptors: descriptors,
            now: now,
            doing: "refresh component artboards for \(route)",
            &delivery
        )
        if refreshed, index < screens.count, screens[index].player === player {
            screens[index].materializedComponentArtboardsSize = fallback
            screens[index].undrawn = true
        }
    }

    private func refreshComponentArtboardsOnOpenScreens(now: Int64, _ delivery: inout Delivery) async {
        let count: Int
        do {
            count = try session.sceneComponentArtboardCount()
        } catch {
            fail(Self.openFault(error, doing: "count component artboards"), &delivery)
            return
        }
        guard count > 0 else { return }
        for index in screens.indices {
            guard fault == nil else { return }
            guard screens[index].player != nil,
                  screens[index].componentArtboardsMaterialized,
                  isShowing(screens[index].presented.shown) else { continue }
            let fallback = fallbackComponentArtboardSize(for: screens[index].presented.shown)
            await refreshComponentArtboards(forScreenAt: index, fallback: fallback, now: now, &delivery)
        }
    }

    private func openPlayer(
        for presented: NuxMachinePresented,
        scope: ScreenAssetScope,
        catalog: SceneAssetCatalog,
        _ delivery: inout Delivery
    ) async
        -> (player: NuxieNativeRuntime, canvas: UInt32, faces: [UInt32: NuxMachineFace],
            videoPlayback: NuxMachineVideoPlayback?, audioProcessorMixer: NuxAudioProcessorMixer?,
            upgradedPictures: Set<String>)? {
        let route = presented.route
        let player: NuxieNativeRuntime
        let faces: [UInt32: NuxMachineFace]
        let videoSources: [NuxMachineVideoSource]
        let audioClips: [String: Data]
        let hasScripts: Bool
        let upgradedPictures: Set<String>
        let canvas: UInt32
        let records: Data
        let artboard: Int
        do {
            records = try session.sceneRecords()
            artboard = try session.sceneArtboard(for: presented.shown)
            canvas = session.sceneCanvas(for: presented)
        } catch NuxMachineError.noArtboard {
            fail(NuxMachineEdgeFault(code: "edge.no-view",
                detail: "present \(route) as \(presented.shown.instance); its component has no view"), &delivery)
            return nil
        } catch {
            fail(Self.openFault(error, doing: "open \(route)"), &delivery)
            return nil
        }
        do {
            let sharedRenderer: NuxieNativeSharedRenderer? = usesSharedRenderer ? .shared : nil
            let opened = try await Self.openRecords(
                records, artboard: artboard, assets: catalog.assets, assetDimensions: catalog.dimensions,
                includedOrdinals: scope.ordinalSet,
                supplied: supplied, suppliedVideoURLs: suppliedVideoURLs,
                deferredPictureRequests: scope.deferredPictureRequests,
                failed: failed, trustsNativeShaders: trustsNativeShaders,
                sharedRenderer: sharedRenderer
            )
            player = opened.player
            faces = opened.faces
            videoSources = opened.videos
            audioClips = opened.audioClips
            hasScripts = opened.hasScripts
            upgradedPictures = opened.upgradedPictures
        } catch {
            fail(Self.openFault(error, doing: "open \(route)"), &delivery)
            return nil
        }
        do {
            let driver = try session.sceneDriver(for: presented.shown, writers: writers)
            try await player.setDriver(driver)
        } catch {
            try? await player.close()
            fail(Self.openFault(error, doing: "drive \(route)"), &delivery)
            return nil
        }
        do {
            // Before the first step, as the engine asks: the tree follows
            // every step from the first.
            try await player.enableSemantics()
        } catch {
            try? await player.close()
            fail(Self.openFault(error, doing: "read \(route) aloud"), &delivery)
            return nil
        }
        if let reduced = lastReduceMotion {
            try? await player.setReduceMotion(reduced)
        }
        if let reduced = lastReduceTransparency {
            try? await player.setReduceTransparency(reduced)
        }
        let videoPlayback: NuxMachineVideoPlayback?
        if videoSources.isEmpty {
            videoPlayback = nil
        } else {
            let asks = frameAsks
            let customPool = videoDecoderPool
            videoPlayback = await MainActor.run {
                NuxMachineVideoPlayback(
                    runtime: player,
                    sources: videoSources,
                    viewport: CGRect(x: 0, y: 0, width: 390, height: 844),
                    decoderPool: customPool ?? .shared,
                    onNeedsFrame: { asks.ask() }
                )
            }
        }
        if !audioClips.isEmpty && allowsAudioPlayback {
            ensureScene3dAudio().registerClips(audioClips)
        }
        var audioProcessorMixer: NuxAudioProcessorMixer?
        if hasScripts && NuxAudioProcessorMixer.isSupported {
            let sampleRate = Scene3dAudioPlayer.preferredHostSampleRate()
            try? await player.configureAudioProcessor(sampleRate: sampleRate, channels: 2, maxFrames: 1024)
            audioProcessorMixer = try? await player.retainAudioProcessorMixer()
        }
        return (player, canvas, faces, videoPlayback, audioProcessorMixer, upgradedPictures)
    }

    private func allocateAudioProcessorId() -> UInt64 {
        let id = nextAudioProcessorId
        nextAudioProcessorId &+= 1
        if nextAudioProcessorId == 0 { nextAudioProcessorId = 1 }
        return id
    }

    private func syncAudioProcessorMixer(for shown: NuxMachineShown) {
        guard let index = screens.firstIndex(where: { $0.presented.shown == shown }),
              let mixer = screens[index].audioProcessorMixer,
              screens[index].audioProcessorId != 0 else {
            return
        }
        // O(1) lock-free atomic load: script screens that never call
        // `Audio.start(...)` never allocate `Scene3dAudioPlayer`, never start
        // `AVAudioEngine`, and never claim `AVAudioSession`.
        // Cold `AVAudioSession` + `AVAudioEngine` startup runs asynchronously
        // off-lane so frame stepping and screen transitions never stall.
        let processorId = screens[index].audioProcessorId
        let activeCount = mixer.activeCount
        if activeCount > 0 {
            screens[index].audioProcessorAttached = true
            ensureScene3dAudio().syncProcessorMixerNonBlocking(
                id: processorId,
                mixer: mixer
            )
        } else if screens[index].audioProcessorAttached {
            scene3dAudio?.syncProcessorMixerNonBlocking(
                id: processorId,
                mixer: mixer
            )
            if scene3dAudio?.hasProcessorMixer(id: processorId) != true {
                screens[index].audioProcessorAttached = false
            }
        }
    }

    private func ensureScene3dAudio() -> Scene3dAudioPlayer {
        if let existing = scene3dAudio {
            return existing
        }
        let created = Scene3dAudioPlayer()
        if shouldPauseAudio {
            created.setPaused(true)
        }
        scene3dAudio = created
        return created
    }

    package func handleScene3dAudioCommands(
        _ commands: [NuxieNativeHostCommand],
        on shown: NuxMachineShown
    ) {
        guard allowsAudioPlayback, !commands.isEmpty else { return }
        let screenIndex = screens.firstIndex(where: { $0.presented.shown == shown })
        for raw in commands {
            guard let command = Scene3dAudioCommand.parse(raw) else { continue }
            if let index = screenIndex {
                switch command.action {
                case .play:
                    screens[index].activeAudioKeys.insert(command.voiceKey)
                    screens[index].usedScene3dAudio = true
                case .stop:
                    screens[index].activeAudioKeys.remove(command.voiceKey)
                }
            }
            ensureScene3dAudio().handleNonBlocking(command)
        }
    }

    /// Routes declarative `"nux/audio"` `play_audio` / `stop_audio` client sends
    /// into `Scene3dAudioPlayer` under `Scene3dAudioPlayer.sessionAudioOwnerId`.
    /// Fails soft on missing, non-audio, empty, or failed clips without faulting
    /// the session, and dispatches playback off-turn via `handleNonBlocking`.
    private func handleNuxAudioCall(_ call: NuxMachineCall) {
        guard allowsAudioPlayback else { return }
        guard let command = Scene3dAudioCommand.parse(nuxAudioCall: call) else {
            Self.logger.debug("Ignoring malformed nux/audio send '\(call.externName, privacy: .public)'")
            return
        }
        switch command.action {
        case .stop:
            if command.path.isEmpty {
                pendingSessionAudioPlays.removeAll()
                scene3dAudio?.stopOwnerNonBlocking(Scene3dAudioPlayer.sessionAudioOwnerId, loopsOnly: false)
            } else {
                dropPendingSessionAudioPlays(forPath: command.path)
                scene3dAudio?.handleNonBlocking(command)
            }
        case .play:
            if let existing = scene3dAudio, existing.hasClip(path: command.path) {
                supersedePendingLoops(forPath: command.path, incomingLooping: command.looping)
                existing.handleNonBlocking(command)
                return
            }
            guard let declaredPath = declaredAudioPath(matching: command.path) else {
                Self.logger.debug("nux/audio play_audio clip not found in declared plan audio assets: \(command.path, privacy: .public)")
                return
            }
            let canonicalCommand = Scene3dAudioCommand(
                action: .play,
                ownerId: command.ownerId,
                path: declaredPath,
                volume: command.volume,
                pitch: command.pitch,
                looping: command.looping
            )
            let request = AssetRequest(path: declaredPath, kind: .file)
            if let bytes = supplied[request], !bytes.isEmpty {
                let audio = ensureScene3dAudio()
                audio.registerClip(path: declaredPath, bytes: bytes)
                supersedePendingLoops(forPath: declaredPath, incomingLooping: canonicalCommand.looping)
                audio.handleNonBlocking(canonicalCommand)
                return
            }
            guard failed[request] == nil else {
                Self.logger.debug("nux/audio play_audio clip previously failed to load: \(declaredPath, privacy: .public)")
                return
            }
            let alreadyFetchingAtCritical = fetchingPriority[request].map { $0 <= .critical } ?? false
            if !alreadyFetchingAtCritical, remainingSyncTurnBytes > 0 {
                let limit = min(Self.maxSyncAssetBytes, remainingSyncTurnBytes)
                let lookup = bytes.cachedBytesSyncWithCost(for: declaredPath, maxBytes: limit)
                remainingSyncTurnBytes = max(0, remainingSyncTurnBytes - lookup.bytesRead)
                if let cached = lookup.data, !cached.isEmpty {
                    cancelFetch(for: request)
                    supplied[request] = cached
                    failed[request] = nil
                    recomputeBlockingAssetFailures()
                    if isActiveScreenAsset(request) {
                        assetNews = true
                        askIfWaiting()
                    }
                    let audio = ensureScene3dAudio()
                    audio.registerClip(path: declaredPath, bytes: cached)
                    supersedePendingLoops(forPath: declaredPath, incomingLooping: canonicalCommand.looping)
                    audio.handleNonBlocking(canonicalCommand)
                    return
                }
            }
            enqueuePendingSessionAudioPlay(canonicalCommand)
            ask(request, priority: .critical)
        }
    }

    private func supersedePendingLoops(forPath rawPath: String, incomingLooping: Bool) {
        guard !pendingSessionAudioPlays.isEmpty else { return }
        let normalized = Scene3dAudioPlayer.normalizeClipPath(rawPath)
        func matches(_ path: String) -> Bool {
            path == rawPath
                || path == normalized
                || Scene3dAudioPlayer.normalizeClipPath(path) == normalized
        }
        if incomingLooping {
            pendingSessionAudioPlays.removeAll { existing in
                existing.looping && matches(existing.path)
            }
        }
        // Flush any remaining earlier non-superseded plays for this now-available
        // path before dispatching the new command so chronological order is preserved.
        var kept: [Scene3dAudioCommand] = []
        kept.reserveCapacity(pendingSessionAudioPlays.count)
        var toFlush: [Scene3dAudioCommand] = []
        for existing in pendingSessionAudioPlays {
            if matches(existing.path) {
                toFlush.append(existing)
            } else {
                kept.append(existing)
            }
        }
        pendingSessionAudioPlays = kept
        guard !toFlush.isEmpty else { return }
        let audio = ensureScene3dAudio()
        for earlier in toFlush {
            audio.handleNonBlocking(earlier)
        }
    }

    private func declaredAudioPath(matching rawPath: String) -> String? {
        guard let catalog = try? loadSceneAssetCatalog() else { return nil }
        for asset in catalog.assets {
            if case .audio(let path) = asset, path == rawPath {
                return path
            }
        }
        let normalizedRaw = Scene3dAudioPlayer.normalizeClipPath(rawPath)
        for asset in catalog.assets {
            if case .audio(let path) = asset,
               path == normalizedRaw || Scene3dAudioPlayer.normalizeClipPath(path) == normalizedRaw {
                return path
            }
        }
        return nil
    }

    private func enqueuePendingSessionAudioPlay(_ command: Scene3dAudioCommand) {
        if command.looping {
            pendingSessionAudioPlays.removeAll { existing in
                existing.looping && existing.path == command.path
            }
        }
        while pendingSessionAudioPlays.count >= Scene3dAudioPlayer.defaultMaxVoices {
            if let nonLoopIndex = pendingSessionAudioPlays.firstIndex(where: { !$0.looping }) {
                pendingSessionAudioPlays.remove(at: nonLoopIndex)
            } else {
                pendingSessionAudioPlays.removeFirst()
            }
        }
        pendingSessionAudioPlays.append(command)
    }

    private func isPendingSessionAudioAsset(_ request: AssetRequest) -> Bool {
        guard request.kind == .file, !pendingSessionAudioPlays.isEmpty else { return false }
        return pendingSessionAudioPlays.contains { $0.path == request.path }
    }

    private func dropPendingSessionAudioPlays(forPath rawPath: String) {
        guard !pendingSessionAudioPlays.isEmpty else { return }
        let normalized = Scene3dAudioPlayer.normalizeClipPath(rawPath)
        pendingSessionAudioPlays.removeAll { command in
            command.path == rawPath
                || command.path == normalized
                || Scene3dAudioPlayer.normalizeClipPath(command.path) == normalized
        }
    }

    private func stopSessionAudio(loopsOnly: Bool) {
        if loopsOnly {
            pendingSessionAudioPlays.removeAll { $0.looping }
        } else {
            pendingSessionAudioPlays.removeAll()
        }
        scene3dAudio?.stopOwnerNonBlocking(Scene3dAudioPlayer.sessionAudioOwnerId, loopsOnly: loopsOnly)
    }

    private func flushPendingSessionAudioPlays() {
        guard allowsAudioPlayback, fault == nil, !closedScreen, !pendingSessionAudioPlays.isEmpty else {
            return
        }
        var remaining: [Scene3dAudioCommand] = []
        remaining.reserveCapacity(pendingSessionAudioPlays.count)
        let pending = pendingSessionAudioPlays
        pendingSessionAudioPlays.removeAll(keepingCapacity: true)
        for command in pending {
            let request = AssetRequest(path: command.path, kind: .file)
            if failed[request] != nil {
                continue
            }
            if let existing = scene3dAudio, existing.hasClip(path: command.path) {
                existing.handleNonBlocking(command)
            } else if let bytes = supplied[request], !bytes.isEmpty {
                let audio = ensureScene3dAudio()
                audio.registerClip(path: command.path, bytes: bytes)
                audio.handleNonBlocking(command)
            } else {
                remaining.append(command)
            }
        }
        pendingSessionAudioPlays = remaining
    }

    private func allocateHapticPlayerId() -> UInt64 {
        let id = nextHapticPlayerId
        nextHapticPlayerId &+= 1
        if nextHapticPlayerId == 0 { nextHapticPlayerId = 1 }
        return id
    }

    private func ensureHapticActuator() -> any NuxMachineHapticActuator {
        if let existing = hapticActuator {
            return existing
        }
        let created = NuxDefaultHapticEngine()
        hapticActuator = created
        return created
    }

    private func handleHapticCommands(
        _ commands: [NuxieNativeHostCommand],
        on shown: NuxMachineShown
    ) {
        guard !commands.isEmpty else { return }
        guard let index = screens.firstIndex(where: { $0.presented.shown == shown }) else { return }
        if screens[index].hapticPlayerId == 0 {
            screens[index].hapticPlayerId = allocateHapticPlayerId()
        }
        let playerId = screens[index].hapticPlayerId
        for raw in commands {
            guard let command = NuxHapticCommand.parse(raw) else { continue }
            let actuator = ensureHapticActuator()
            switch command {
            case .prepare:
                actuator.prepare()
            case .preset(let ownerId, let preset, let intensity):
                let key = NuxHapticOwnerKey.engine(playerInstanceId: playerId, engineOwnerId: ownerId)
                actuator.playPreset(preset, intensity: intensity, ownerKey: key)
            case .pulses(let ownerId, let pulses):
                let key = NuxHapticOwnerKey.engine(playerInstanceId: playerId, engineOwnerId: ownerId)
                actuator.playPulses(pulses, ownerKey: key)
            case .stop(let ownerId):
                let key = NuxHapticOwnerKey.engine(playerInstanceId: playerId, engineOwnerId: ownerId)
                actuator.stop(ownerKey: key)
            }
        }
    }

    private static func openFault(_ error: any Error, doing what: String) -> NuxMachineEdgeFault {
        if let fault = error as? NuxMachineEdgeFault { return fault }
        if let refused = error as? NuxMachineError {
            return NuxMachineEdgeFault(code: "machine.\(refused.code)", detail: "the session refused to \(what)")
        }
        return NuxMachineEdgeFault(code: "engine.open", detail: "\(what): \(error)")
    }

    /// The compiled records opened on the engine at `artboard`, on its state
    /// machine, with no view model, and every asset the records hold filled
    /// before the import, as the session lists them by position
    /// (`assets`): nothing is drawn with a face or a picture missing, and
    /// nothing arrives later. A platform font, the face of a text with no
    /// `font-family`, is this device's system face in the style the row
    /// names, upright or italic, supplied as the SDK supplies a published
    /// Screen's System font; a scene with no such text has no platform font
    /// and takes no lease of it, and one with only italic such text takes
    /// only the italic face. Each face and
    /// each picture is the bytes the byte source gave for its path in the
    /// folder (`supplied`); nothing is asked here, and the edge calls this
    /// only once every path has its bytes. The positions stay here: they
    /// become the empty-surface asset ordinals and nothing else sees them.
    /// Legacy binary scene records are refused with `edge.unsupported-records`,
    /// and any missing path stops the edge with `edge.unsupplied-asset`,
    /// naming it.
    ///
    /// Each face the surface is given, a folder's or the platform's, is also
    /// made a `CGFont` here, once, by its position: the face a platform
    /// field draws with when its look names that font. A face whose bytes
    /// hold none is left out, and its field draws in the system font.
    private static func openRecords(_ records: Data, artboard: Int, assets: [NuxMachineSceneAsset],
                                    assetDimensions: [(width: UInt32, height: UInt32)],
                                    includedOrdinals: Set<Int>,
                                    supplied: [AssetRequest: Data],
                                    suppliedVideoURLs: [AssetRequest: URL],
                                    deferredPictureRequests: Set<AssetRequest>,
                                    failed: [AssetRequest: ExperienceShellRecoveryReason],
                                    trustsNativeShaders: Bool,
                                    sharedRenderer: NuxieNativeSharedRenderer?) async throws
        -> (player: NuxieNativeRuntime, faces: [UInt32: NuxMachineFace], videos: [NuxMachineVideoSource],
            audioClips: [String: Data], hasScripts: Bool, upgradedPictures: Set<String>) {
        guard records.isEmpty else {
            throw NuxMachineEdgeFault(
                code: "edge.unsupported-records",
                detail: "legacy binary scene records are not supported; expected an empty command-built surface"
            )
        }
        var external: [Int: Data] = [:]
        var platformFont: [(position: Int, style: NuxMachineFontStyle)] = []
        var videos: [NuxMachineVideoSource] = []
        var audioClips: [String: Data] = [:]
        var hasScripts = false
        var upgradedPictures: Set<String> = []
        for (position, asset) in assets.enumerated() {
            if !includedOrdinals.contains(position) {
                continue
            }
            switch asset {
            case .platformFont(let style):
                platformFont.append((position, style))
            case .font(let path), .model3d(let path):
                guard let given = supplied[AssetRequest(path: path, kind: .file)] else {
                    throw NuxMachineEdgeFault(code: "edge.unsupplied-asset",
                        detail: "no bytes for \(path), which a view shows")
                }
                external[position] = given
            case .script(let path):
                guard let given = supplied[AssetRequest(path: path, kind: .file)] else {
                    throw NuxMachineEdgeFault(code: "edge.unsupplied-asset",
                        detail: "no bytes for \(path), which a view shows")
                }
                hasScripts = true
                external[position] = given
            case .picture(let path):
                let request = AssetRequest(path: path, kind: .file)
                if let given = supplied[request], !given.isEmpty {
                    external[position] = given
                    if deferredPictureRequests.contains(request) {
                        upgradedPictures.insert(path)
                    }
                } else if deferredPictureRequests.contains(request),
                          position < assetDimensions.count,
                          assetDimensions[position].width > 0,
                          assetDimensions[position].height > 0 {
                    // Register a sized empty placeholder in exact ordinal order so
                    // global asset ordinals (including video sources) never shift.
                    external[position] = Data()
                } else {
                    throw NuxMachineEdgeFault(code: "edge.unsupplied-asset",
                        detail: "no bytes for \(path), which a view shows")
                }
            case .audio(let path):
                guard let given = supplied[AssetRequest(path: path, kind: .file)], !given.isEmpty else {
                    throw NuxMachineEdgeFault(code: "edge.unsupplied-asset",
                        detail: "no bytes for \(path), which a view plays")
                }
                audioClips[path] = given
            case .shader(let path):
                guard let given = supplied[AssetRequest(path: path, kind: .shader)] else {
                    throw NuxMachineEdgeFault(code: "edge.unsupplied-asset",
                        detail: "no bytes for \(path), which a view shows")
                }
                external[position] = given
            case .video(let path):
                let request = AssetRequest(path: path, kind: .video)
                videos.append(NuxMachineVideoSource(
                    assetID: UInt32(position),
                    path: path,
                    bytes: supplied[request],
                    fileURL: suppliedVideoURLs[request],
                    fetchFailed: failed[request] != nil
                ))
            }
        }
        var leases: [ExperienceRuntimeSystemFontCache.Lease] = []
        do {
            for (position, style) in platformFont {
                // The regular weight: a compiled view names no weight.
                let lease = try ExperienceRuntimeSystemFontCache.shared.prepare(weight: "400", style: style.rawValue)
                leases.append(lease)
                external[position] = lease.candidate.bytes
            }
        } catch {
            ExperienceRuntimeSystemFontCache.shared.didFailImport(leases)
            throw error
        }
        do {
            // A phone's size in points until the owner lays it out at its
            // view's size, before the first step.
            var registeredAssetIDByPosition: [Int: UInt32] = [:]
            let declaredNames = Set(assets.map { asset -> String in
                switch asset {
                case .platformFont(.normal): "System"
                case .platformFont(.italic): "System Italic"
                case .font(let p), .picture(let p), .video(let p), .script(let p),
                     .shader(let p), .model3d(let p), .audio(let p):
                    p
                }
            })
            var reservedPrefix = "__nux_reserved_slot_"
            while declaredNames.contains(where: { $0.hasPrefix(reservedPrefix) }) {
                reservedPrefix += "_"
            }
            var nextSurfaceAssetID: UInt32 = 0
            var seenFontIDs: [String: UInt32] = [:]
            var seenImageIDs: [String: UInt32] = [:]
            var seenVideoIDs: [String: UInt32] = [:]
            var seenScriptIDs: [String: UInt32] = [:]
            var seenShaderIDs: [String: UInt32] = [:]
            var seenModelIDs: [String: UInt32] = [:]
            func recordRegistration(_ name: String, in map: inout [String: UInt32]) -> UInt32 {
                if let existing = map[name] {
                    return existing
                }
                let assigned = nextSurfaceAssetID
                nextSurfaceAssetID &+= 1
                map[name] = assigned
                return assigned
            }
            let surfaceAssets: [NuxieNativeRuntime.EmptySurfaceAsset] = try assets.enumerated().compactMap { position, asset in
                if !includedOrdinals.contains(position) {
                    // Reserve an empty 1x1 placeholder slot with a collision-free
                    // name so EngineAssetStore assigns exact original global
                    // ordinals to all following visible fonts and videos without
                    // decoding or allocating GPU textures for off-screen assets.
                    let slotName = "\(reservedPrefix)\(position)"
                    registeredAssetIDByPosition[position] = recordRegistration(slotName, in: &seenImageIDs)
                    return .image(name: slotName, bytes: Data(), width: 1, height: 1)
                }
                let dims = position < assetDimensions.count ? assetDimensions[position] : (width: 0, height: 0)
                switch asset {
                case .platformFont(let style):
                    guard let bytes = external[position] else {
                        throw NuxMachineEdgeFault(code: "edge.unsupplied-asset",
                            detail: "no bytes for platform font \(style.rawValue)")
                    }
                    let name = style == .italic ? "System Italic" : "System"
                    registeredAssetIDByPosition[position] = recordRegistration(name, in: &seenFontIDs)
                    return .font(name: name, bytes: bytes)
                case .font(let path):
                    guard let bytes = external[position] else {
                        throw NuxMachineEdgeFault(code: "edge.unsupplied-asset",
                            detail: "no bytes for \(path), which a view shows")
                    }
                    registeredAssetIDByPosition[position] = recordRegistration(path, in: &seenFontIDs)
                    return .font(name: path, bytes: bytes)
                case .picture(let path):
                    guard let bytes = external[position] else {
                        throw NuxMachineEdgeFault(code: "edge.unsupplied-asset",
                            detail: "no bytes for \(path), which a view shows")
                    }
                    registeredAssetIDByPosition[position] = recordRegistration(path, in: &seenImageIDs)
                    return .image(
                        name: path,
                        bytes: bytes,
                        width: Float(dims.width),
                        height: Float(dims.height)
                    )
                case .video(let path):
                    registeredAssetIDByPosition[position] = recordRegistration(path, in: &seenVideoIDs)
                    return .video(
                        name: path,
                        bytes: Data(),
                        sourceKey: path,
                        contentType: "",
                        width: Float(dims.width),
                        height: Float(dims.height)
                    )
                case .script(let path):
                    guard let bytes = external[position] else {
                        throw NuxMachineEdgeFault(code: "edge.unsupplied-asset",
                            detail: "no bytes for \(path), which a view shows")
                    }
                    registeredAssetIDByPosition[position] = recordRegistration(path, in: &seenScriptIDs)
                    return .script(name: path, bytes: bytes)
                case .shader(let path):
                    guard let bytes = external[position] else {
                        throw NuxMachineEdgeFault(code: "edge.unsupplied-asset",
                            detail: "no bytes for \(path), which a view shows")
                    }
                    registeredAssetIDByPosition[position] = recordRegistration(path, in: &seenShaderIDs)
                    return .shader(name: path, bytes: bytes, trustedNativeShader: trustsNativeShaders)
                case .model3d(let path):
                    guard let bytes = external[position] else {
                        throw NuxMachineEdgeFault(code: "edge.unsupplied-asset",
                            detail: "no bytes for \(path), which a view shows")
                    }
                    registeredAssetIDByPosition[position] = recordRegistration(path, in: &seenModelIDs)
                    return .model3d(name: path, bytes: bytes)
                case .audio:
                    // Audio clips are played by `Scene3dAudioPlayer` on the
                    // host from `"scene3d.audio"` commands and are never
                    // registered on `nux::File`. Reserve the ordinal slot so
                    // subsequent fonts/videos retain their global ordinal.
                    let slotName = "\(reservedPrefix)\(position)"
                    registeredAssetIDByPosition[position] = recordRegistration(slotName, in: &seenImageIDs)
                    return .image(name: slotName, bytes: Data(), width: 1, height: 1)
                }
            }
            let player = try await NuxieNativeRuntime.openEmptySurface(
                width: 390,
                height: 844,
                assets: surfaceAssets,
                artboardIndex: artboard,
                player: .defaultScene,
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: sharedRenderer
            )
            ExperienceRuntimeSystemFontCache.shared.didImport(leases)
            if !videos.isEmpty {
                videos = videos.map { source in
                    let pos = Int(source.assetID)
                    guard let resolvedID = registeredAssetIDByPosition[pos], resolvedID != source.assetID else {
                        return source
                    }
                    return NuxMachineVideoSource(
                        assetID: resolvedID,
                        path: source.path,
                        bytes: source.bytes,
                        fileURL: source.fileURL,
                        fetchFailed: source.fetchFailed
                    )
                }
            }
            var faces: [UInt32: NuxMachineFace] = [:]
            for (position, asset) in assets.enumerated() {
                if !includedOrdinals.contains(position) {
                    continue
                }
                switch asset {
                case .font, .platformFont:
                    if let bytes = external[position], let face = NuxMachineFace(bytes) {
                        let assetID = registeredAssetIDByPosition[position] ?? UInt32(position)
                        faces[assetID] = face
                    }
                case .picture, .video, .script, .shader, .model3d, .audio:
                    break
                }
            }
            return (player, faces, videos, audioClips, hasScripts, upgradedPictures)
        } catch {
            ExperienceRuntimeSystemFontCache.shared.didFailImport(leases)
            throw error
        }
    }
}
#endif
