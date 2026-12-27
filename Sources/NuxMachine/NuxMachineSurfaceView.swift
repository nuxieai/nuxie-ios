#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import NuxEngine
import QuartzCore
import UIKit

// COPIED, in small, from the SDK's Screen view: `ExperienceRuntimeSurfaceView`
// (the Metal layer and the touches) and `ExperienceRuntimePointerInputRouter`
// with `ExperienceLayoutTransform` (touches to pointers). Those types are
// internal to the `Nuxie` product, which this tests-only module does not
// import and this slice does not edit. The mapping is the same as theirs:
//
// - A touch's point in the view is its point on the artboard. The artboard
//   is laid out at the view's size with its origin at zero, so the transform
//   is one to one, and a point outside the artboard stays outside.
// - Each touch takes the lowest free pointer id from 1 to 64 when it goes
//   down, keeps it while it moves, and gives it back on up or exit, free
//   again once the frame carrying the lift has been heard. A move from a
//   touch that never went down is dropped, and so is a touch past 64.
// - A cancelled touch is an exit.
//
// Left out: hover, which a phone does not have, and the fold environment.
//
// Added here, which the SDK's Screen view does not do:
//
// - On a sheet, the view answers the sheet's swipe from the last frame's
//   scroll regions (`gestureRecognizerShouldBegin`), so a `scroll` on a
//   sheet scrolls. The view is the hit view under every field that is not
//   focused, so a drag that starts on one reaches the engine and the sheet
//   asks the view, as on any other point; the islands view's tap on it
//   focuses the field ([`NuxMachineIslandsView.listen(on:)`]).
// - A pointer's timestamp is the gesture's time, not the touch's own
//   (`gestureZero`), and the Screen tells its player to time a drag by it
//   (`NuxieNativeRuntime.trustPointerTimes`).

/// A transparent view whose layer is the Metal layer the engine draws into,
/// and whose touches become the engine's pointers.
///
/// Each pointer carries the time its touch was seen, in seconds since the
/// gesture began: since the first touch that went down while no touch was
/// down. That moment, the gesture's zero ([`gestureZero`]), is this view's
/// alone, and it holds until no touch is down, not merely until that first
/// touch lifts. So a second finger is on the first finger's clock, and so
/// is a finger that stays after the first lifts; the next touch after all
/// have lifted starts a new zero. The zero belongs to the gesture, not to a
/// frame: a touch that outlives any number of frames keeps it, however its
/// pointers are taken. A cancelled touch counts as lifted, and leaving the
/// window clears the zero with every touch.
///
/// The time is worked out in seconds since boot, as UIKit gives it, and
/// only the difference is made a `Float`. Two moves a few milliseconds
/// apart keep that spacing at any uptime, where seconds since boot in a
/// `Float` would round them together after a day.
@MainActor
package final class NuxMachineSurfaceView: UIView {
    static let maximumActivePointers = 64

    override package class var layerClass: AnyClass { CAMetalLayer.self }

    /// Pointers, in artboard points, in the order the touches arrived.
    package var onPointers: (([NuxieNativePointerEvent]) -> Void)?
    /// The view's size, scale or window changed.
    var onGeometryChange: (() -> Void)?

    /// The pointer id of each touch the engine has been sent down and not
    /// yet up or exit: the touches down, as the engine knows them.
    private var pointerIDs: [ObjectIdentifier: Int32] = [:]
    /// The ids of touches that lifted or were cancelled, until the frame
    /// that carried the lift has been heard ([`released(_:)`]). No new
    /// touch takes one before then, so what the islands hold for a pointer
    /// ([`NuxMachineIslandsView.heard(_:taken:placed:forwarded:)`]) is
    /// never one touch's for another's.
    private var lifted: Set<Int32> = []
    /// When the gesture under way began, in seconds since boot: the time of
    /// the first touch that went down while none was down. Set exactly
    /// while a touch is down ([`pointerIDs`] not empty); an id kept in
    /// [`lifted`] is no touch down.
    private var gestureZero: TimeInterval?

    /// The scroll regions of the last frame shown ([`NuxMachineScreenViewController.show`]),
    /// in artboard points; none before the first.
    package var scrollRegions: [NuxieNativeScrollRegion]?
    /// The touch that went down first while none was down, where, in
    /// artboard points, and the scroll regions shown then. Cleared when that
    /// touch ends or is cancelled. The sheet's swipe is answered from these
    /// regions, not from frames drawn since: a page a few points below its
    /// top that a slow drag down scrolls to its top before UIKit asks is
    /// still a page that was scrolled when the finger went down.
    private var touchDown: (touch: ObjectIdentifier, point: CGPoint, regions: [NuxieNativeScrollRegion]?)?

    var metalLayer: CAMetalLayer {
        // The layer class above makes this cast always succeed.
        layer as! CAMetalLayer
    }

    private var cachedDisplayScale: CGFloat = 0

    /// The display scale the Screen is drawn at, cached across frames.
    var displayScale: CGFloat {
        (cachedDisplayScale.isFinite && cachedDisplayScale > 0)
            ? cachedDisplayScale
            : (window?.traitCollection.displayScale ?? traitCollection.displayScale)
    }

    private func refreshDisplayScale(notifyOnChange: Bool = false) {
        let previous = cachedDisplayScale
        let scale = window?.traitCollection.displayScale ?? traitCollection.displayScale
        cachedDisplayScale = (scale.isFinite && scale > 0) ? scale : 0
        if cachedDisplayScale > 0 {
            contentScaleFactor = cachedDisplayScale
            metalLayer.contentsScale = cachedDisplayScale
        }
        if notifyOnChange && cachedDisplayScale != previous { onGeometryChange?() }
    }

    override package init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        metalLayer.isOpaque = false
        metalLayer.backgroundColor = UIColor.clear.cgColor
        refreshDisplayScale()
        if #available(iOS 17.0, *) {
            registerForTraitChanges([UITraitDisplayScale.self]) { (self: NuxMachineSurfaceView, _) in
                self.refreshDisplayScale(notifyOnChange: true)
            }
        }
    }

    package required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override package func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #available(iOS 17.0, *) { return }
        if traitCollection.displayScale != previousTraitCollection?.displayScale { refreshDisplayScale(notifyOnChange: true) }
    }

    override package func layoutSubviews() {
        super.layoutSubviews()
        refreshDisplayScale()
        onGeometryChange?()
    }

    override package func didMoveToWindow() {
        super.didMoveToWindow()
        refreshDisplayScale()
        if window == nil {
            pointerIDs.removeAll()
            gestureZero = nil
            touchDown = nil
        }
        onGeometryChange?()
    }

    override package func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first {
            touchWentDown(ObjectIdentifier(touch), at: touch.location(in: self))
        }
        deliver(read(touches), as: .down)
        super.touchesBegan(touches, with: event)
    }

    override package func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        deliver(read(touches), as: .move)
        super.touchesMoved(touches, with: event)
    }

    override package func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        forget(touches)
        deliver(read(touches), as: .up)
        super.touchesEnded(touches, with: event)
    }

    override package func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        forget(touches)
        deliver(read(touches), as: .exit)
        super.touchesCancelled(touches, with: event)
    }

    /// A sheet's swipe is a pan above this view, and UIKit asks this view,
    /// the one under the finger, once the finger has moved about 10 points
    /// whether it may begin. The answer is [`sheetPanMayBegin`]'s. The swipe
    /// back from the edge is a pan too, but not the sheet's: the machine's
    /// answer for the page decides it, over a `scroll` as anywhere. Any
    /// other recognizer, or a pan it has no answer for, is answered as
    /// UIKit would.
    override package func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, pan.view !== self,
              !(pan is UIScreenEdgePanGestureRecognizer),
              let answer = sheetPanMayBegin(moving: pan.translation(in: self))
        else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
        return answer
    }

    /// Whether the sheet's swipe may take a drag that has moved by
    /// `translation`, answered from where the touch went down and the scroll
    /// regions shown then ([`NuxMachineSheetPan.mayBegin`]): over a
    /// `scroll`, a drag stays with the page unless it is downward and the
    /// page was at its top. None with no touch down, or one that went down
    /// before the first frame was shown.
    package func sheetPanMayBegin(moving translation: CGPoint) -> Bool? {
        guard let down = touchDown, let regions = down.regions else { return nil }
        return NuxMachineSheetPan.mayBegin(from: down.point, moving: translation, over: regions)
    }

    /// A touch went down at `point`: kept, with the regions shown now, when
    /// no touch is down already.
    package func touchWentDown(_ touch: ObjectIdentifier, at point: CGPoint) {
        guard touchDown == nil else { return }
        touchDown = (touch, point, scrollRegions)
    }

    /// A touch ended or was cancelled: the one kept goes with it.
    package func touchLifted(_ touch: ObjectIdentifier) {
        guard touchDown?.touch == touch else { return }
        touchDown = nil
    }

    /// The engine's pointer id `touch` has while it is down here: given
    /// when the view hears it go down, and gone once the view hears it end
    /// or be cancelled. A recognizer on the view hears each of its touches
    /// first, so from a recognizer it has none yet when the touch begins,
    /// and still has it when the touch ends.
    package func pointer(of touch: UITouch) -> Int32? {
        pointerIDs[ObjectIdentifier(touch)]
    }

    private func forget(_ touches: Set<UITouch>) {
        for touch in touches { touchLifted(ObjectIdentifier(touch)) }
    }

    private func read(_ touches: Set<UITouch>) -> [NuxMachineTouch] {
        touches.map { NuxMachineTouch(ObjectIdentifier($0), at: $0.location(in: self), time: $0.timestamp) }
    }

    /// `touches` went down, moved, lifted (`up`) or were cancelled (`exit`):
    /// each becomes a pointer, stamped with the gesture's time, and the
    /// pointers go out together ([`onPointers`]). A touch whose point or
    /// time is not a finite number, or whose time is before boot, sends
    /// nothing; lifted, it is let go all the same.
    package func deliver(_ touches: [NuxMachineTouch], as kind: NuxieNativePointerKind) {
        let terminal = kind == .up || kind == .exit
        if kind == .down, pointerIDs.isEmpty {
            // The earliest of the touches that go down together, so none
            // of them is stamped before the gesture began.
            gestureZero = touches.lazy.filter(\.readable).map(\.time).min()
        }
        var events: [NuxieNativePointerEvent] = []
        for touch in touches {
            let source = touch.source
            let x = Float(touch.point.x)
            let y = Float(touch.point.y)
            // The difference in seconds since boot, then a `Float`.
            let timestamp = gestureZero.map { Float(touch.time - $0) }
            guard touch.readable, let timestamp, timestamp.isFinite else {
                if terminal { pointerIDs.removeValue(forKey: source) }
                continue
            }
            guard let pointerID = pointerID(of: source, as: kind) else { continue }
            events.append(NuxieNativePointerEvent(kind: kind, x: x, y: y, pointerID: pointerID,
                                                  timestamp: timestamp))
        }
        // The gesture ends when no touch is down, and so does its zero.
        if pointerIDs.isEmpty { gestureZero = nil }
        if !events.isEmpty { onPointers?(events) }
    }

    /// The pointer id the touch `source` has for an event of `kind`: a
    /// down takes the lowest free one, a move keeps its own, and an up or
    /// exit gives it back, kept from new touches until the frame carrying
    /// it has been heard. None for a touch with no id, or a down past 64.
    package func pointerID(of source: ObjectIdentifier, as kind: NuxieNativePointerKind) -> Int32? {
        switch kind {
        case .up, .exit:
            guard let pointerID = pointerIDs.removeValue(forKey: source) else { return nil }
            lifted.insert(pointerID)
            return pointerID
        case .down:
            return pointerIDs[source] ?? allocate(source)
        case .move:
            return pointerIDs[source]
        }
    }

    /// A frame carrying `pointers` has been heard: the id of each that
    /// lifted or was cancelled is free for the next touch.
    package func released(_ pointers: [NuxieNativePointerEvent]) {
        for event in pointers where event.kind == .up || event.kind == .exit {
            lifted.remove(event.pointerID)
        }
    }

    /// Cancels every currently active touch on this surface (for example when
    /// a recovery shell interrupts an in-progress gesture), returning synthetic
    /// `.exit` events and moving their IDs through `lifted` so normal release
    /// cleanup frees every slot without leaking pointer IDs.
    package func cancelActivePointers() -> [NuxieNativePointerEvent] {
        guard !pointerIDs.isEmpty else { return [] }
        let activeIDs = pointerIDs.values.sorted()
        pointerIDs.removeAll()
        gestureZero = nil
        touchDown = nil
        var exits: [NuxieNativePointerEvent] = []
        exits.reserveCapacity(activeIDs.count)
        for id in activeIDs {
            lifted.insert(id)
            exits.append(NuxieNativePointerEvent(kind: .exit, x: 0, y: 0, pointerID: id, timestamp: 0))
        }
        return exits
    }

    private func allocate(_ source: ObjectIdentifier) -> Int32? {
        guard pointerIDs.count < Self.maximumActivePointers else { return nil }
        let used = Set(pointerIDs.values).union(lifted)
        for candidate in Int32(1)...Int32(Self.maximumActivePointers) where !used.contains(candidate) {
            pointerIDs[source] = candidate
            return candidate
        }
        return nil
    }
}

/// One touch as the surface reads it from UIKit: which touch, its point in
/// the view (the artboard's points), and when it was seen, in seconds since
/// boot (`UITouch.timestamp`).
package struct NuxMachineTouch {
    package let source: ObjectIdentifier
    package let point: CGPoint
    package let time: TimeInterval

    package init(_ source: ObjectIdentifier, at point: CGPoint, time: TimeInterval) {
        self.source = source
        self.point = point
        self.time = time
    }

    /// Whether its point is finite as the engine's `Float`s and its time
    /// is finite and not before boot.
    var readable: Bool {
        Float(point.x).isFinite && Float(point.y).isFinite && time.isFinite && time >= 0
    }
}

/// Whether a sheet's swipe may take a drag on a machine component, from
/// where the drag went down and the scroll regions of the frame shown then.
///
/// - Down outside every region: yes, as on any sheet.
/// - Down inside one or more regions: yes only when the drag is mostly
///   downward and none of the regions under the touch can move toward its
///   top. A page scrolled down moves back first, and an inner list at its
///   top inside a page scrolled down moves the page. Otherwise no: the sheet
///   stays and the drag goes on to the page, which scrolls up, springs at an
///   end, or does nothing on a sideways drag.
///
/// A region's box is clipped by the boxes of the regions it is inside
/// before the touch is tested against it, since the capture leaves its boxes
/// unclipped. The answer is about where the page stood when the finger went
/// down: one frame old, on purpose.
package enum NuxMachineSheetPan {
    /// `start` and `regions` in the same points (the artboard's), and
    /// `translation` the drag so far, positive y downward.
    package static func mayBegin(from start: CGPoint, moving translation: CGPoint,
                                 over regions: [NuxieNativeScrollRegion]) -> Bool {
        var visible: [CGRect] = []
        visible.reserveCapacity(regions.count)
        for (index, region) in regions.enumerated() {
            if let parent = region.parent, parent >= 0, parent < index {
                visible.append(region.bounds.intersection(visible[parent]))
            } else {
                visible.append(region.bounds)
            }
        }
        let under = regions.indices.filter { !visible[$0].isNull && visible[$0].contains(start) }
        guard !under.isEmpty else { return true }
        let downward = translation.y > 0 && abs(translation.y) > abs(translation.x)
        guard downward else { return false }
        return !under.contains { regions[$0].canScroll & NuxieNativeScrollRegion.towardTop != 0 }
    }
}
#endif
