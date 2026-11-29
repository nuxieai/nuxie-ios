#if os(iOS) && !targetEnvironment(macCatalyst)
import NuxieRuntime
import os
import QuartzCore
import UIKit

/// Where an island that cannot be placed is reported when nothing else
/// listens: the NuxieMachine log, as the presenter writes it.
private let islandLogger = Logger(subsystem: "io.nuxie.sdk", category: "NuxieMachine")

/// The Screen's islands, over its surface and the surface's size. It cuts
/// every field at the surface's edge, since the engine lists no clip that
/// holds the whole surface. A touch on it that meets no field goes to the
/// surface.
@MainActor
package final class NuxieMachineIslandsView: UIView {
    /// The presentation whose islands these are, which the report names.
    package let shown: NuxieMachineShown

    /// Told once for each island of this presentation the engine drew but
    /// cannot place, with the line to log
    /// (`machine.island.unplaced <journey>.<instance> <path>`). The log line
    /// unless a check listens instead. It carries no text from the field.
    package var report: (String) -> Void = { line in
        islandLogger.warning("\(line, privacy: .public)")
    }

    /// One island's field and the holders it draws under, outermost first.
    private struct Placed {
        let field: UIView
        var holders: [NuxieMachineIslandHolder]
    }

    /// Each island's field, by its box.
    private var placed: [NuxieNativeSceneObject: Placed] = [:]
    /// The boxes already reported as unplaceable on this presentation.
    private var reported: Set<NuxieNativeSceneObject> = []

    /// An empty view for the islands of `shown`. Its owner sizes it to the
    /// surface.
    package init(shown: NuxieMachineShown) {
        self.shown = shown
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// A touch that meets no field goes past the islands, to the surface.
    override package func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }

    /// Place each island's field where the engine drew its box: under one
    /// holder per clip, outermost first, with the box's whole placement. A
    /// field the engine drew nowhere, or one it can't place, is hidden.
    ///
    /// `islands` is every island of one frame, each its box, its field and
    /// its frame. A field whose island left the frame resigns, then goes,
    /// with its holders.
    package func place(_ islands: [(box: NuxieNativeSceneObject, field: UIView, frame: NuxieNativeIslandFrame)]) {
        let boxes = Set(islands.map { $0.box })
        for (box, gone) in placed where !boxes.contains(box) {
            if gone.field.isFirstResponder { gone.field.resignFirstResponder() }
            gone.field.removeFromSuperview()
            for holder in gone.holders.reversed() { holder.removeFromSuperview() }
            placed[box] = nil
        }
        for island in islands {
            place(island.field, for: island.box, at: island.frame)
        }
    }

    /// The field placed over `box`, and the holders it draws under,
    /// outermost first. For checks.
    package func holders(for box: NuxieNativeSceneObject) -> [NuxieMachineIslandHolder] {
        placed[box]?.holders ?? []
    }

    /// Place one field over `box` as `frame` says, or hide it. A field shown
    /// for the first time joins the islands, hidden or not.
    private func place(_ field: UIView, for box: NuxieNativeSceneObject, at frame: NuxieNativeIslandFrame) {
        var entry = placed[box] ?? Placed(field: field, holders: [])
        defer { placed[box] = entry }
        if field.superview == nil { addSubview(field) }
        // Drawn nowhere: hidden, and nothing else of the frame is read.
        guard frame.visible else {
            field.isHidden = true
            return
        }
        guard frame.placeable else {
            field.isHidden = true
            if reported.insert(box).inserted { report(Self.unplaced(box, on: shown)) }
            return
        }
        let world = frame.worldTransform
        guard world.a * world.d - world.b * world.c != 0 else {
            field.isHidden = true
            return
        }
        let clips = frame.clips
        while entry.holders.count > clips.count { entry.holders.removeLast().removeFromSuperview() }
        while entry.holders.count < clips.count { entry.holders.append(NuxieMachineIslandHolder()) }
        var parent: UIView = self
        var outer = CGAffineTransform.identity
        for (index, clip) in clips.enumerated() {
            let holder = entry.holders[index]
            if holder.superview !== parent { parent.addSubview(holder) }
            holder.take(clip, inside: outer, extent: bounds)
            parent = holder
            outer = clip.transform
        }
        if field.superview !== parent { parent.addSubview(field) }
        let content = frame.content
        let placement = CGAffineTransform(translationX: content.minX, y: content.minY)
            .concatenating(world).concatenating(outer.inverted())
        field.layer.anchorPoint = .zero
        field.bounds = CGRect(x: 0, y: 0, width: content.width, height: content.height)
        field.layer.position = CGPoint(x: placement.tx, y: placement.ty)
        field.transform = CGAffineTransform(a: placement.a, b: placement.b, c: placement.c, d: placement.d,
                                            tx: 0, ty: 0)
        field.alpha = CGFloat(frame.opacity)
        field.isHidden = false
    }

    /// The report for `box` of `shown`: its path, each nested artboard as
    /// `<artboardGlobalID>:<localID>`, then the box's own local id, joined
    /// by `/`.
    private static func unplaced(_ box: NuxieNativeSceneObject, on shown: NuxieMachineShown) -> String {
        let path = (box.path.map { "\($0.artboardGlobalID):\($0.localID)" } + ["\(box.localID)"])
            .joined(separator: "/")
        return "machine.island.unplaced \(shown.journey).\(shown.instance) \(path)"
    }
}

/// One clip a field draws under, in the clip's own space: its bounds are
/// the clip's rectangle, and its layer takes the clip's turn and place from
/// the holder outside it. An axis the clip does not cut spans the surface.
/// A touch outside its mask, or on it but not on the field, goes past it.
@MainActor
package final class NuxieMachineIslandHolder: UIView {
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
#endif
