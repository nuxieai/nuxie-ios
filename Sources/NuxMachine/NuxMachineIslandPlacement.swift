#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import NuxEngine
import os
import QuartzCore
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Where an island that cannot be placed is reported when nothing else
/// listens: the NuxMachine log, as the presenter writes it.
private let islandLogger = Logger(subsystem: "io.nuxie.sdk", category: "NuxMachine")

/// An island view placed by [`NuxMachineIslandsView`] over an engine scene
/// object. Focus-gated text fields set [`requiresFirstResponderForHitTest`] to
/// `true` so drags over an unfocused field scroll the page; direct-interaction
/// platform controls (`UIButton`, `UISwitch`, `UISlider`, menus) set it to
/// `false` so touches reach them directly.
@MainActor
package protocol NuxMachineIslandView: UIView {
    /// Whether touches reach this island view only while it (or a descendant)
    /// is first responder.
    var requiresFirstResponderForHitTest: Bool { get }
    /// Apply the box's content insets (padding and borders) inside the placed
    /// bounds.
    func applyContentInset(_ insets: UIEdgeInsets)
    /// Take the presentation's focus policy as read by the latest frame.
    func takeFocusPolicy(_ focus: NuxMachineFieldFocus)
}

/// Shared editable field interface implemented by both platform
/// [`NuxMachineIslandField`] and custom engine-drawn
/// [`NuxMachineDrawnField`] views so tap-to-focus, double-tap word
/// selection, keyboard avoidance, sheet detent raising, owed-focus recovery,
/// and VoiceOver substitution follow one code path.
@MainActor
package protocol NuxMachineEditableFieldView: NuxMachineIslandView {
    /// The island box this field sits over.
    var box: NuxieNativeSceneObject { get }
    /// Whether the field is enabled and may receive focus.
    var isEnabledForFocus: Bool { get }
    /// Whether the field obscures its text (password).
    var isObscuredField: Bool { get }
    /// Told when editing begins (`true`) or ends (`false`).
    var onEditing: (@MainActor (Bool) -> Void)? { get set }
    /// Focus the field at `point` in the field's local bounds.
    func focus(at point: CGPoint, selectWord: Bool)
    /// Resign first responder programmatically without emitting a user blur event.
    func resignFirstResponderWithoutBlur()
    /// Select the word at `point` in the field's local bounds while focused.
    @discardableResult
    func selectWord(at point: CGPoint) -> Bool
    /// Stand for `node` in VoiceOver reading order.
    func read(as node: NuxieNativeSemanticNode?,
              focused: ExperienceSemanticAccessibilityElement.Focused?,
              scroll: ExperienceSemanticAccessibilityElement.Scroll?)
}

/// Structured non-fatal diagnostic emitted once per `(shown, box)` when the
/// engine draws an island whose platform view cannot be placed. Carries only
/// presentation and scene-object identifiers — never field text.
package struct NuxMachineUnplacedIsland: Equatable, Hashable, Sendable {
    /// The presentation (`journey`, `instance`) owning the island.
    package let shown: NuxMachineShown
    /// The unplaceable island's scene-object identity.
    package let box: NuxieNativeSceneObject
    /// Stable path identifier (`<artboardGlobalID>:<localID>/.../<leaf>`).
    package let path: String

    package init(shown: NuxMachineShown, box: NuxieNativeSceneObject, path: String) {
        self.shown = shown
        self.box = box
        self.path = path
    }

    /// The warning log line (`machine.island.unplaced <journey>.<instance> <path>`).
    package var logLine: String {
        "machine.island.unplaced \(shown.journey).\(shown.instance) \(path)"
    }
}

/// Transparent wrapper sitting between the innermost [`NuxMachineIslandHolder`]
/// (or [`NuxMachineIslandsView`]) and the island view itself. It carries the
/// box's affine placement transform and position (`anchorPoint = .zero`), keeping
/// the island view's own `transform == .identity` so UIKit selection rects and
/// handles are never distorted under non-uniform scale or skew.
@MainActor
private final class NuxMachineIslandTransformWrapper: UIView {
    init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// The Screen's islands, over its surface and the surface's size. It cuts
/// every field at the surface's edge, since the engine lists no clip that
/// holds the whole surface. Each field sits on its input's whole box, its
/// text in the box's content.
///
/// It decides every touch over a field:
///
/// - Only the focused field is hit. Any other touch, one on a field that is
///   not focused included, goes to the surface, so the engine hears it: a
///   drag that starts on a field scrolls the page, and the sheet's swipe
///   asks the surface, as on any other point.
/// - A tap on a field that is not focused focuses it, and a tap on no
///   field, while one is focused, ends its editing, as a tap off a
///   focused input blurs it in Chrome. Both come through one tap it
///   listens with on the surface ([`listen(on:)`]), which leaves every
///   touch to the surface as well, so the engine still hears each one and
///   a control under the tap is pressed. The tap fails once the engine
///   says a scroll took its touch's pointer, and it is decided only once a
///   frame has carried the touch's lift to the page without a scroll ever
///   having taken it ([`heard(_:taken:placed:forwarded:)`]). The engine
///   decides when a press is no longer a tap; the view holds no threshold
///   of its own and never guesses from a field moving.
@MainActor
package final class NuxMachineIslandsView: UIView, UIGestureRecognizerDelegate {
    /// Told once for each island of the page the engine drew but cannot
    /// place, with the line to log, which names the presentation the island
    /// belongs to (`machine.island.unplaced <journey>.<instance> <path>`).
    /// The log line unless a check listens instead. It carries no text from
    /// the field.
    package var report: (String) -> Void = { line in
        islandLogger.warning("\(line, privacy: .public)")
    }

    /// Told once per `(shown, box)` when an island cannot be placed, in
    /// addition to [`report`]. Carries only presentation and scene-object
    /// identifiers — never field text.
    package var onUnplaced: ((NuxMachineUnplacedIsland) -> Void)?

    /// Standard double-tap window (seconds) and maximum touch separation
    /// (points in the islands view) for completing a double-tap on a field
    /// that was unfocused on the first tap.
    package static let doubleTapInterval: TimeInterval = 0.35
    package static let doubleTapMaxDistance: CGFloat = 45.0

    /// Monotonic clock in seconds used to time double-tap follow-ups.
    /// Overridable by tests for deterministic timing.
    package var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// One island's view, its transform wrapper, the clip holders it draws
    /// under (outermost first), and whether an active top-layer overlay covers it.
    private struct Placed {
        let field: UIView
        let transformWrapper: UIView
        var holders: [NuxMachineIslandHolder]
        var coveredByOverlay: Bool = false
    }

    /// Deduplication key for unplaced islands: once per `(shown, box)`.
    private struct UnplacedKey: Hashable {
        let shown: NuxMachineShown
        let box: NuxieNativeSceneObject
    }

    /// A tap recognized on the surface and waiting for the frame carrying its
    /// lift.
    private struct HeldTap {
        let pointer: Int32
        let point: CGPoint
        let timestamp: TimeInterval
        let startedCovered: Bool
        weak var focusedAtTap: UIView?
        let focusEpochAtTap: UInt64
    }

    /// The most recent tap that transitioned an unfocused field into focus,
    /// used to recognize a rapid second tap on the same field as a word-select
    /// double-tap. Carries only a weak reference, point, and timestamp — never
    /// field text.
    private struct FocusGrant {
        weak var field: (any NuxMachineEditableFieldView)?
        let point: CGPoint
        let timestamp: TimeInterval
    }

    /// Each island's placed views, by its box.
    private var placed: [NuxieNativeSceneObject: Placed] = [:]
    /// The `(shown, box)` pairs already reported as unplaceable.
    private var reported: Set<UnplacedKey> = []
    /// Whether the Screen these islands are on can be reached now, not
    /// covered: the Screen's own fact, read here
    /// ([`NuxMachineScreenViewController.reachable`]). Its owner sets it
    /// once; until then the islands are reachable.
    package var reach: () -> Bool = { true }
    /// The tap that focuses a field, on the surface, once it listens.
    private var tap: NuxMachineFieldTap?
    /// A single-tap recognizer on the islands view itself that completes a
    /// double-tap when the second tap lands directly on a field that just
    /// gained focus from the first tap.
    package private(set) var followUpTap: NuxMachineFollowUpTap?
    /// Taps recognized on the surface and not yet heard lifting, in order.
    /// Whether each focuses or selects a word is decided at the frame that
    /// carries its lift ([`heard(_:taken:placed:forwarded:)`]).
    private var held: [HeldTap] = []
    /// The most recent unfocused-to-focused tap grant.
    private var lastFocusGrant: FocusGrant?
    /// The pointers a scroll took whose lift no frame has carried yet.
    private var taken: Set<Int32> = []
    /// Monotonic counter incremented whenever declarative focus acquires a field
    /// so an in-flight off-field surface tap whose action triggered that focus
    /// does not immediately resign the newly focused responder.
    private var declarativeFocusEpoch: UInt64 = 0

    /// Record that declarative focus acquired or retained a responder during the
    /// current frame placement pass.
    package func noteDeclarativeFocusApplied() {
        declarativeFocusEpoch &+= 1
    }

    /// An empty view for a page's islands. Its owner sizes it to the
    /// surface.
    package init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true
        let followUp = NuxMachineFollowUpTap(target: self, action: #selector(recognizedFollowUp(_:)))
        followUp.cancelsTouchesInView = false
        followUp.delaysTouchesEnded = false
        followUp.delegate = self
        followUp.stillValid = { [weak self] point in
            guard let self else { return false }
            return self.canCompleteDoubleTap(at: point, timestamp: self.now())
        }
        addGestureRecognizer(followUp)
        followUpTap = followUp
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Direct-interaction island views (`requiresFirstResponderForHitTest == false`,
    /// excluding disabled `UIControl`s) are hit directly; focus-gated island views
    /// (text fields) are hit only while first responder, and only while the Screen
    /// can be reached ([`reach`]). Rejected subtrees fall through to lower islands
    /// and then to the surface.
    override package func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard reach(), !isHidden, isUserInteractionEnabled, alpha >= 0.01,
              self.point(inside: point, with: event)
        else { return nil }
        for subview in subviews.reversed() {
            let localPoint = subview.convert(point, from: self)
            guard let hit = subview.hitTest(localPoint, with: event) else { continue }
            if acceptsHit(hit) {
                return hit
            }
        }
        return nil
    }

    private func acceptsHit(_ hit: UIView) -> Bool {
        var view: UIView? = hit
        while let current = view, current !== self {
            if let island = current as? any NuxMachineIslandView {
                if island.isFirstResponder { return true }
                if !island.requiresFirstResponderForHitTest,
                   (island as? UIControl)?.isEnabled != false {
                    return true
                }
                return false
            }
            if current.isFirstResponder { return true }
            view = current.superview
        }
        return false
    }

    /// The field a touch at `point` meets, focused or not: the frontmost
    /// one, as UIKit stacks the islands' views, that is shown, enabled and
    /// not transparent, whose bounds hold the point, inside every clip it
    /// draws under, masks included, and inside the islands view, which cuts
    /// every field at the surface's edge. None when the point meets no
    /// field, or while their Screen cannot be reached, covered ([`reach`]).
    package func focusTarget(at point: CGPoint) -> (any NuxMachineEditableFieldView)? {
        guard reach(), bounds.contains(point) else { return nil }
        // Each field's outermost view, its first holder or its transform wrapper,
        // is one of the islands view's own; the last of those is in front.
        for top in subviews.reversed() {
            guard let entry = placed.values.first(where: { ($0.holders.first ?? $0.transformWrapper) === top }),
                  !entry.coveredByOverlay,
                  entry.transformWrapper.isUserInteractionEnabled,
                  let field = entry.field as? any NuxMachineEditableFieldView, field.superview != nil,
                  !field.isHidden, !entry.transformWrapper.isHidden,
                  field.alpha >= 0.01, field.isEnabledForFocus,
                  field.bounds.contains(convert(point, to: field)),
                  entry.holders.allSatisfy({ $0.point(inside: convert(point, to: $0), with: nil) })
            else { continue }
            return field
        }
        return nil
    }

    /// Whether `point` lies inside an otherwise visible/interactive island that
    /// is currently covered by an active top-layer overlay and NOT underneath
    /// an uncovered foreground editable field (such as an input inside the overlay).
    private func hasCoveredIsland(at point: CGPoint) -> Bool {
        guard reach(), bounds.contains(point), focusTarget(at: point) == nil else { return false }
        for top in subviews.reversed() {
            guard let entry = placed.values.first(where: { ($0.holders.first ?? $0.transformWrapper) === top }),
                  entry.coveredByOverlay,
                  entry.field.superview != nil,
                  !entry.field.isHidden, !entry.transformWrapper.isHidden,
                  entry.field.alpha >= 0.01,
                  entry.field.bounds.contains(convert(point, to: entry.field)),
                  entry.holders.allSatisfy({ $0.point(inside: convert(point, to: $0), with: nil) })
            else { continue }
            return true
        }
        return false
    }

    // MARK: The tap

    /// Listen for taps on `surface`, the view under the islands, which is
    /// the hit view for every touch but the focused field's: on a field
    /// that is not focused, and anywhere while one is
    /// ([`takesTap(at:)`]). The tap leaves the surface's touches as they
    /// are, neither cancelled nor delayed, so the engine hears every one
    /// ([`NuxMachineFieldTap`]).
    package func listen(on surface: NuxMachineSurfaceView) {
        if let tap { tap.view?.removeGestureRecognizer(tap) }
        let tap = NuxMachineFieldTap(target: self, action: #selector(recognized(_:)))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        tap.pointerOf = { [weak surface] touch in surface?.pointer(of: touch) }
        surface.addGestureRecognizer(tap)
        self.tap = tap
    }

    /// The surface tap takes a touch only where it can decide something: one
    /// that meets a field, or any while one of these fields is focused. The
    /// follow-up tap takes a touch only while a freshly focused field is within
    /// the double-tap window and proximity.
    package func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === tap {
            let location = touch.location(in: self)
            let accept = takesTap(at: location)
            if accept {
                tap?.startedCovered = hasCoveredIsland(at: location)
                tap?.focusedAtDown = focusedField
                tap?.focusEpochAtDown = declarativeFocusEpoch
            }
            return accept
        }
        if gestureRecognizer === followUpTap {
            return canCompleteDoubleTap(at: touch.location(in: self), timestamp: now())
        }
        return true
    }

    /// While [`followUpTap`] is active for the second tap of an unfocused
    /// double-tap, require the field's own tap recognizers (including UIKit's
    /// internal `UITextMultiTapRecognizer`, which subclasses `UIGestureRecognizer`
    /// directly) to wait for it so UIKit does not collapse the word selection
    /// back to a caret. Pan, long-press, pinch, and swipe recognizers are left
    /// untouched.
    package func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === followUpTap,
              let grant = lastFocusGrant,
              let field = grant.field,
              field.isFirstResponder,
              !field.isObscuredField
        else { return false }
        let elapsed = now() - grant.timestamp
        guard elapsed >= 0, elapsed <= Self.doubleTapInterval,
              otherGestureRecognizer !== gestureRecognizer,
              !(otherGestureRecognizer is UIPanGestureRecognizer),
              !(otherGestureRecognizer is UILongPressGestureRecognizer),
              !(otherGestureRecognizer is UIPinchGestureRecognizer),
              !(otherGestureRecognizer is UISwipeGestureRecognizer),
              let otherView = otherGestureRecognizer.view,
              otherView.isDescendant(of: field)
        else { return false }
        return true
    }

    /// Whether a tap at `point` may focus or blur: it meets a field
    /// ([`focusTarget(at:)`]), or one of these fields is focused. With
    /// nothing focused, a touch off every field is no tap of the islands'.
    package func takesTap(at point: CGPoint) -> Bool {
        focusTarget(at: point) != nil || focusedField != nil
    }

    /// The field of these islands that is first responder, if one is.
    private var focusedField: UIView? {
        placed.values.first { $0.field.isFirstResponder }?.field
    }

    @objc private func recognized(_ tap: NuxMachineFieldTap) {
        guard tap.state == .ended, let pointer = tap.pointer else { return }
        tapped(
            pointer: pointer,
            at: tap.location(in: self),
            startedCovered: tap.startedCovered,
            focusedAtTap: tap.focusedAtDown,
            focusEpochAtTap: tap.focusEpochAtDown
        )
    }

    @objc private func recognizedFollowUp(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended else { return }
        _ = focusedTap(at: tap.location(in: self))
    }

    /// A tap recognized directly on a focused field at `point` in the islands
    /// view. If it falls within the double-tap interval and distance of a
    /// recent unfocused-to-focused tap on the same field, selects the word at
    /// `point` and returns `true`; otherwise returns `false`.
    @discardableResult
    package func focusedTap(at point: CGPoint) -> Bool {
        let timestamp = now()
        guard let field = lastFocusGrant?.field,
              field.isFirstResponder,
              focusTarget(at: point) === field,
              consumeDoubleTapFollowUp(for: field, at: point, timestamp: timestamp)
        else { return false }
        field.selectWord(at: convert(point, to: field))
        return true
    }

    /// A tap was recognized at `point`, its touch the engine's `pointer`:
    /// held, with nothing decided yet. UIKit recognizes a tap as the finger
    /// lifts, before the engine has stepped the lift, and one quick flick
    /// can start a scroll and lift in the same step; so the frame that
    /// carries the lift decides ([`heard(_:taken:placed:forwarded:)`]).
    /// The action UIKit sends for the tap runs as it hears the lift, before
    /// the surface's next frame, so no frame has carried the lift yet.
    package func tapped(
        pointer: Int32,
        at point: CGPoint,
        startedCovered: Bool? = nil,
        focusedAtTap: UIView? = nil,
        focusEpochAtTap: UInt64? = nil
    ) {
        held.removeAll { $0.pointer == pointer }
        let covered = startedCovered ?? hasCoveredIsland(at: point)
        held.append(HeldTap(
            pointer: pointer,
            point: point,
            timestamp: now(),
            startedCovered: covered,
            focusedAtTap: focusedAtTap ?? focusedField,
            focusEpochAtTap: focusEpochAtTap ?? declarativeFocusEpoch
        ))
    }

    private func canCompleteDoubleTap(at point: CGPoint, timestamp: TimeInterval) -> Bool {
        guard let grant = lastFocusGrant,
              let field = grant.field,
              field.isFirstResponder,
              !field.isObscuredField,
              focusTarget(at: point) === field
        else { return false }
        let elapsed = timestamp - grant.timestamp
        guard elapsed >= 0, elapsed <= Self.doubleTapInterval else { return false }
        return hypot(point.x - grant.point.x, point.y - grant.point.y) <= Self.doubleTapMaxDistance
    }

    private func consumeDoubleTapFollowUp(
        for field: any NuxMachineEditableFieldView,
        at point: CGPoint,
        timestamp: TimeInterval
    ) -> Bool {
        guard !field.isObscuredField,
              let grant = lastFocusGrant,
              grant.field === field
        else { return false }
        let elapsed = timestamp - grant.timestamp
        guard elapsed >= 0,
              elapsed <= Self.doubleTapInterval,
              hypot(point.x - grant.point.x, point.y - grant.point.y) <= Self.doubleTapMaxDistance
        else { return false }
        lastFocusGrant = nil
        return true
    }

    /// A frame carried `pointers` to the engine, and a scroll took
    /// `taken`, the frame's list ([`NuxMachineFrame.takenPointers`]);
    /// `placed` says whether the frame placed these islands' fields, and
    /// `forwarded` whether the pointers reached the page's step
    /// ([`NuxMachineFrame.touchesForwarded`]). The one place a tap
    /// becomes focus, and the one place a tap ends editing.
    ///
    /// The invariant: a tap focuses or blurs only from a frame whose fields
    /// were placed and whose touches reached the page, read after that
    /// placement. A held tap whose lift this frame carried is decided here
    /// and only here, from one read: when `placed` and `forwarded`, and its
    /// pointer was never taken by a scroll,
    ///
    /// - where [`focusTarget(at:)`] finds a field at its point now, that
    ///   field is focused there ([`NuxMachineIslandField.focus(at:)`]),
    ///   if its presentation's fields may take the focus, as the frame read
    ///   them ([`NuxMachineIslandField.canBecomeFirstResponder`]): the
    ///   focus moves to it from another field in one step, so the keyboard
    ///   stays up;
    /// - where it finds none, the field of these islands that is focused,
    ///   if one is, resigns, and the keyboard goes: a tap on empty page, on
    ///   text, or on a control, which the engine has pressed in this frame.
    ///
    /// That read answers a field hidden, disabled, gone or covered since
    /// the tap, and a page whose step began in the frame. A frame that
    /// placed nothing (not drawn, or not presented), or whose touches the
    /// page did not take (a step played inside it), focuses and blurs
    /// nothing, and no tap is kept for a later frame: the person taps
    /// again. A press a scroll took is no tap, so a drag from
    /// off the field keeps its editing. The engine is told nothing of the
    /// blur: what was typed has reached it edit by edit, marked text
    /// included.
    ///
    /// Besides that decision:
    ///
    /// - a taken pointer is never a tap: the tap following it fails;
    /// - a pointer that lifted or was cancelled is forgotten, and the
    ///   surface frees its id only after this
    ///   ([`NuxMachineSurfaceView.released(_:)`]), so a lift heard here
    ///   is never a later touch's;
    /// - a pointer that went down is a new touch, so no scroll taken from
    ///   its id before holds it (below).
    package func heard(_ pointers: [NuxieNativePointerEvent], taken listed: [Int32], placed: Bool,
                       forwarded: Bool) {
        // Only for a touch the surface dropped with no lift or cancel sent,
        // so its id was never held back: the surface left its window
        // ([`NuxMachineSurfaceView.didMoveToWindow`]), or the touch's
        // last point was not finite. Every other id comes back through its
        // lift, which the loop below has already cleared. A tap held for
        // the id stays: it is recognized at its lift, and one frame can
        // carry its down and lift together.
        for event in pointers where event.kind == .down { taken.remove(event.pointerID) }
        for pointer in listed {
            taken.insert(pointer)
            if tap?.pointer == pointer { tap?.takenByScroll() }
        }
        for event in pointers where event.kind == .up || event.kind == .exit {
            if let index = held.firstIndex(where: { $0.pointer == event.pointerID }) {
                let hold = held.remove(at: index)
                if placed, forwarded, event.kind == .up, !taken.contains(event.pointerID) {
                    if !hold.startedCovered, let field = focusTarget(at: hold.point) {
                        let wasFocused = field.isFirstResponder
                        let localPoint = convert(hold.point, to: field)
                        if wasFocused, consumeDoubleTapFollowUp(for: field, at: hold.point, timestamp: hold.timestamp) {
                            field.focus(at: localPoint, selectWord: true)
                        } else {
                            field.focus(at: localPoint, selectWord: false)
                            if !wasFocused, field.isFirstResponder, !field.isObscuredField {
                                lastFocusGrant = FocusGrant(field: field, point: hold.point, timestamp: hold.timestamp)
                            } else {
                                lastFocusGrant = nil
                            }
                        }
                    } else {
                        lastFocusGrant = nil
                        if declarativeFocusEpoch == hold.focusEpochAtTap,
                           let focused = focusedField,
                           focused === hold.focusedAtTap {
                            focused.resignFirstResponder()
                        }
                    }
                }
            }
            taken.remove(event.pointerID)
        }
    }

    /// Place each island's field where the engine drew its box: on the
    /// whole box, its text in the box's content, under one holder per clip,
    /// outermost first, with the box's whole placement. A field the engine
    /// drew nowhere, or one it can't place, is hidden.
    ///
    /// `islands` is every island of one frame, bottom first, each its box,
    /// its field, its frame and the presentation it belongs to. A field
    /// whose island left the frame resigns, then goes, with its holders.
    package func place(_ islands: [(box: NuxieNativeSceneObject, field: UIView, frame: NuxieNativeIslandFrame,
                                    shown: NuxMachineShown)]) {
        let boxes = Set(islands.map { $0.box })
        for (box, gone) in placed where !boxes.contains(box) {
            if gone.field === lastFocusGrant?.field { lastFocusGrant = nil }
            if gone.field.isFirstResponder {
                if let editable = gone.field as? any NuxMachineEditableFieldView {
                    editable.resignFirstResponderWithoutBlur()
                } else {
                    gone.field.resignFirstResponder()
                }
            }
            gone.field.removeFromSuperview()
            gone.transformWrapper.removeFromSuperview()
            for holder in gone.holders.reversed() { holder.removeFromSuperview() }
            placed[box] = nil
        }
        for island in islands {
            place(island.field, for: island.box, of: island.shown, at: island.frame)
        }
    }

    /// The field placed over `box`, and the holders it draws under,
    /// outermost first. For checks.
    package func holders(for box: NuxieNativeSceneObject) -> [NuxMachineIslandHolder] {
        placed[box]?.holders ?? []
    }

    /// The transform wrapper carrying the affine placement transform for `box`.
    /// For checks.
    package func transformWrapper(for box: NuxieNativeSceneObject) -> UIView? {
        placed[box]?.transformWrapper
    }

    /// Place one island view over `box`, an island of `shown`, as `frame` says,
    /// or hide it. A view shown for the first time joins the islands inside its
    /// dedicated transform wrapper, hidden or not. The wrapper carries the box's
    /// size, position (`anchorPoint = .zero`), and affine transform relative to
    /// the innermost clip holder, while the island view keeps `transform == .identity`
    /// and `frame == CGRect(origin: .zero, size: box.size)`.
    private func place(_ field: UIView, for box: NuxieNativeSceneObject, of shown: NuxMachineShown,
                       at frame: NuxieNativeIslandFrame) {
        var entry = placed[box] ?? Placed(field: field, transformWrapper: NuxMachineIslandTransformWrapper(),
                                          holders: [])
        defer { placed[box] = entry }
        if entry.transformWrapper.superview == nil { addSubview(entry.transformWrapper) }
        if field.superview !== entry.transformWrapper { entry.transformWrapper.addSubview(field) }
        // Drawn nowhere: hidden, and nothing else of the frame is read.
        guard frame.visible else {
            entry.coveredByOverlay = false
            entry.transformWrapper.isUserInteractionEnabled = false
            field.isHidden = true
            entry.transformWrapper.isHidden = true
            return
        }
        guard frame.placeable else {
            entry.coveredByOverlay = false
            entry.transformWrapper.isUserInteractionEnabled = false
            field.isHidden = true
            entry.transformWrapper.isHidden = true
            if reported.insert(UnplacedKey(shown: shown, box: box)).inserted {
                let event = NuxMachineUnplacedIsland(shown: shown, box: box, path: Self.boxPath(box))
                report(event.logLine)
                onUnplaced?(event)
            }
            return
        }
        let world = frame.worldTransform
        guard world.a * world.d - world.b * world.c != 0 else {
            entry.coveredByOverlay = false
            entry.transformWrapper.isUserInteractionEnabled = false
            field.isHidden = true
            entry.transformWrapper.isHidden = true
            return
        }
        let clips = frame.clips
        while entry.holders.count > clips.count { entry.holders.removeLast().removeFromSuperview() }
        while entry.holders.count < clips.count { entry.holders.append(NuxMachineIslandHolder()) }
        var parent: UIView = self
        var outer = CGAffineTransform.identity
        for (index, clip) in clips.enumerated() {
            let holder = entry.holders[index]
            if holder.superview !== parent { parent.addSubview(holder) }
            holder.take(clip, inside: outer, extent: bounds)
            parent = holder
            outer = clip.transform
        }
        if entry.transformWrapper.superview !== parent { parent.addSubview(entry.transformWrapper) }
        if field.superview !== entry.transformWrapper { entry.transformWrapper.addSubview(field) }
        let boxRect = frame.frame
        let content = frame.content
        let insets = UIEdgeInsets(
            top: content.minY - boxRect.minY, left: content.minX - boxRect.minX,
            bottom: boxRect.maxY - content.maxY, right: boxRect.maxX - content.maxX)
        (field as? any NuxMachineIslandView)?.applyContentInset(insets)
        let placement = CGAffineTransform(translationX: boxRect.minX, y: boxRect.minY)
            .concatenating(world).concatenating(outer.inverted())
        let size = boxRect.size
        entry.transformWrapper.layer.anchorPoint = .zero
        entry.transformWrapper.bounds = CGRect(origin: .zero, size: size)
        entry.transformWrapper.layer.position = CGPoint(x: placement.tx, y: placement.ty)
        entry.transformWrapper.transform = CGAffineTransform(
            a: placement.a, b: placement.b, c: placement.c, d: placement.d, tx: 0, ty: 0)
        entry.coveredByOverlay = frame.coveredByOverlay
        entry.transformWrapper.isUserInteractionEnabled = !frame.coveredByOverlay
        entry.transformWrapper.isHidden = false
        if field.transform != .identity { field.transform = .identity }
        field.frame = CGRect(origin: .zero, size: size)
        field.alpha = CGFloat(frame.opacity)
        field.isHidden = false
    }

    /// The path identifier for `box`: each nested artboard as
    /// `<artboardGlobalID>:<localID>`, then the box's own local id (or
    /// `c<createdID>` for a command-created box), joined by `/`.
    package static func boxPath(_ box: NuxieNativeSceneObject) -> String {
        let leaf = box.objectKind == NuxieNativeCommandObject.createdID ? "c\(box.createdID)" : "\(box.localID)"
        return (box.path.map { "\($0.artboardGlobalID):\($0.localID)" } + [leaf])
            .joined(separator: "/")
    }
}

/// One clip a field draws under, in the clip's own space: its bounds are
/// the clip's rectangle, and its layer takes the clip's turn and place from
/// the holder outside it. An axis the clip does not cut spans the surface.
/// A touch outside its mask, or on it but not on the field, goes past it.
@MainActor
package final class NuxMachineIslandHolder: UIView {
    /// A holder with no clip yet.
    package init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Take `clip`, whose holder outside it is in the space `outer` takes
    /// to the root artboard's (identity for the islands view itself), on a
    /// surface that spans `extent` in the root artboard's space.
    ///
    /// Its matrix relative to its parent is the clip's, then the parent's
    /// undone. Its bounds are the clip's rectangle on each axis it bounds,
    /// and on an axis it does not, the least to greatest value on that axis
    /// of the surface's four corners in the clip's space. Square corners
    /// cut at the bounds; rounded ones cut by a path the way the engine
    /// draws them ([`roundedRect`]).
    func take(_ clip: NuxieNativeIslandClip, inside outer: CGAffineTransform, extent: CGRect) {
        let relative = clip.transform.concatenating(outer.inverted())
        var rect = clip.rect
        if !clip.boundedX || !clip.boundedY {
            let inverse = clip.transform.inverted()
            let corners = [
                CGPoint(x: extent.minX, y: extent.minY), CGPoint(x: extent.maxX, y: extent.minY),
                CGPoint(x: extent.maxX, y: extent.maxY), CGPoint(x: extent.minX, y: extent.maxY),
            ].map { $0.applying(inverse) }
            if !clip.boundedX {
                let xs = corners.map(\.x)
                let low = xs.min() ?? 0
                rect = CGRect(x: low, y: rect.minY, width: (xs.max() ?? 0) - low, height: rect.height)
            }
            if !clip.boundedY {
                let ys = corners.map(\.y)
                let low = ys.min() ?? 0
                rect = CGRect(x: rect.minX, y: low, width: rect.width, height: (ys.max() ?? 0) - low)
            }
        }
        layer.anchorPoint = .zero
        bounds = rect
        layer.position = rect.origin.applying(relative)
        transform = CGAffineTransform(a: relative.a, b: relative.b, c: relative.c, d: relative.d, tx: 0, ty: 0)
        if clip.radii.allSatisfy({ $0.width == 0 && $0.height == 0 }) {
            layer.mask = nil
            clipsToBounds = true
        } else {
            clipsToBounds = false
            let shape = (layer.mask as? CAShapeLayer) ?? CAShapeLayer()
            // The mask's own space is the holder's: its bounds are the rect,
            // and it sits on it.
            shape.anchorPoint = .zero
            shape.bounds = rect
            shape.position = rect.origin
            shape.path = Self.roundedRect(rect, radii: clip.radii)
            layer.mask = shape
        }
    }

    /// Inside its mask's path when it has one, and inside its bounds
    /// otherwise.
    override package func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if let shape = layer.mask as? CAShapeLayer, let path = shape.path {
            return path.contains(point)
        }
        return super.point(inside: point, with: event)
    }

    /// A touch on the holder that meets no field goes past it.
    override package func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }

    /// How far a corner's control points sit along its tangents, as the
    /// engine draws a quarter ellipse.
    private static let kappa: CGFloat = 0.5522848

    /// A rounded rectangle with elliptical corners, as the engine builds one
    /// (`add_rounded_rect`, css_layout/paint.rs): clockwise from the top
    /// left corner's end, each corner one cubic. `radii` are the top left,
    /// top right, bottom right and bottom left corners, each x then y.
    package static func roundedRect(_ bounds: CGRect, radii: [CGSize]) -> CGPath {
        let (left, top, right, bottom) = (bounds.minX, bounds.minY, bounds.maxX, bounds.maxY)
        let corner = { (index: Int) -> CGSize in index < radii.count ? radii[index] : .zero }
        let (tl, tr, br, bl) = (corner(0), corner(1), corner(2), corner(3))
        let k = kappa
        let path = CGMutablePath()
        path.move(to: CGPoint(x: left + tl.width, y: top))
        path.addLine(to: CGPoint(x: right - tr.width, y: top))
        if tr.width > 0 {
            path.addCurve(to: CGPoint(x: right, y: top + tr.height),
                          control1: CGPoint(x: right - tr.width + k * tr.width, y: top),
                          control2: CGPoint(x: right, y: top + tr.height - k * tr.height))
        }
        path.addLine(to: CGPoint(x: right, y: bottom - br.height))
        if br.width > 0 {
            path.addCurve(to: CGPoint(x: right - br.width, y: bottom),
                          control1: CGPoint(x: right, y: bottom - br.height + k * br.height),
                          control2: CGPoint(x: right - br.width + k * br.width, y: bottom))
        }
        path.addLine(to: CGPoint(x: left + bl.width, y: bottom))
        if bl.width > 0 {
            path.addCurve(to: CGPoint(x: left, y: bottom - bl.height),
                          control1: CGPoint(x: left + bl.width - k * bl.width, y: bottom),
                          control2: CGPoint(x: left, y: bottom - bl.height + k * bl.height))
        }
        path.addLine(to: CGPoint(x: left, y: top + tl.height))
        if tl.width > 0 {
            path.addCurve(to: CGPoint(x: left + tl.width, y: top),
                          control1: CGPoint(x: left, y: top + tl.height - k * tl.height),
                          control2: CGPoint(x: left + tl.width - k * tl.width, y: top))
        }
        path.closeSubpath()
        return path
    }
}

/// The islands view's tap on the surface. It knows its touch's engine
/// pointer, from the surface, once the surface has given the touch one,
/// and it fails when the engine says a scroll took that pointer
/// ([`takenByScroll()`]). UIKit's own tap allows far more movement than
/// the engine's scroll does before it starts, so it is the engine, not
/// the tap, that says when a press stops being a tap.
@MainActor
package final class NuxMachineFieldTap: UITapGestureRecognizer {
    /// The touch's engine pointer, from the surface, as the tap hears it
    /// move or lift.
    package private(set) var pointer: Int32?
    /// Whether this touch began over an island covered by an active top-layer overlay.
    package var startedCovered = false
    /// Focused field and declarative focus epoch snapshotted when the touch began.
    package weak var focusedAtDown: UIView?
    package var focusEpochAtDown: UInt64?
    /// The surface's pointer for a touch ([`NuxMachineSurfaceView.pointer(of:)`]).
    var pointerOf: ((UITouch) -> Int32?)?

    /// A scroll took the touch: the tap fails, unless it has already ended.
    package func takenByScroll() {
        if state == .possible { state = .failed }
    }

    override package func reset() {
        super.reset()
        pointer = nil
        startedCovered = false
        focusedAtDown = nil
        focusEpochAtDown = nil
    }

    override package func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        learnPointer(touches)
        super.touchesMoved(touches, with: event)
    }

    override package func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        learnPointer(touches)
        super.touchesEnded(touches, with: event)
    }

    /// The surface gives a touch its pointer as it hears it go down, after
    /// the tap has heard it begin, and takes it back as it hears it end,
    /// after the tap has. So the tap reads it as the touch moves or ends,
    /// before the engine hears either.
    private func learnPointer(_ touches: Set<UITouch>) {
        guard pointer == nil, let touch = touches.first else { return }
        pointer = pointerOf?(touch)
    }
}

/// Follow-up tap recognizer on [`NuxMachineIslandsView`] that completes a
/// double-tap on a freshly focused field. Fails explicitly in `touchesEnded`
/// if the double-tap window or proximity expired before touch-up so UIKit's
/// own tap recognizers are never blocked when a tap crosses the boundary.
@MainActor
package final class NuxMachineFollowUpTap: UITapGestureRecognizer {
    /// Asked right before transitioning to `.ended` at the touch-up point in
    /// the attached view.
    package var stillValid: ((CGPoint) -> Bool)?
    /// Observes state transitions requested on the recognizer before UIKit
    /// applies them (and on iOS 27+, immediately resets `.failed` to `.possible`
    /// outside active touch tracking).
    package var onStateChange: ((UIGestureRecognizer.State) -> Void)?

    override package var state: UIGestureRecognizer.State {
        get { super.state }
        set {
            onStateChange?(newValue)
            super.state = newValue
        }
    }

    override package func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        let point = touches.first?.location(in: view) ?? location(in: view)
        guard stillValid?(point) == true else {
            state = .failed
            return
        }
        super.touchesEnded(touches, with: event)
    }
}
#endif
