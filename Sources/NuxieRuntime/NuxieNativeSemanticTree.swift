import Foundation

/// Portable semantic ABI values. Platform views consume copied values, never native handles.
package struct NuxieNativeSemanticNode: Equatable, Sendable {
    package static let expanded: UInt32 = 1 << 0
    package static let selected: UInt32 = 1 << 1
    package static let checked: UInt32 = 1 << 2
    package static let mixed: UInt32 = 1 << 3
    package static let toggled: UInt32 = 1 << 4
    package static let required: UInt32 = 1 << 5
    package static let disabled: UInt32 = 1 << 6
    package static let readOnly: UInt32 = 1 << 10
    package static let hidden: UInt32 = 1 << 8
    package static let obscured: UInt32 = 1 << 12

    package let id: UInt32
    package let parentID: UInt32?
    package let siblingIndex: UInt32
    package let role: UInt32
    package var stateFlags: UInt32
    package let traitFlags: UInt32
    package let headingLevel: UInt32
    package let actions: UInt32
    package let bounds: CGRect
    package let label: String
    package let value: String
    package let hint: String
    /// The innermost scroll region that clips this node, as an index into
    /// its capture's [`scrollRegions`](NuxieNativeSemanticCapture.scrollRegions),
    /// or none: a node under no `scroll`, or one read from a runtime that
    /// does not say. A node with a region and no tap may be one scrolled
    /// out of view.
    package let scrollRegion: Int?

    package init(
        id: UInt32,
        parentID: UInt32?,
        siblingIndex: UInt32,
        role: UInt32,
        stateFlags: UInt32,
        traitFlags: UInt32,
        headingLevel: UInt32,
        actions: UInt32,
        bounds: CGRect,
        label: String,
        value: String,
        hint: String,
        scrollRegion: Int? = nil
    ) {
        self.id = id
        self.parentID = parentID
        self.siblingIndex = siblingIndex
        self.role = role
        self.stateFlags = stateFlags
        self.traitFlags = traitFlags
        self.headingLevel = headingLevel
        self.actions = actions
        self.bounds = bounds
        self.label = label
        self.value = stateFlags & Self.obscured == 0 ? value : ""
        self.hint = hint
        self.scrollRegion = scrollRegion
    }
}

package enum NuxieNativeSemanticTreeError: Error, Equatable {
    case tooManyNodes
    case tooManyScrollRegions
    case duplicateIdentity(UInt32)
    case missingAncestor(UInt32)
    case cyclicHierarchy
}

/// One copied presented revision. Both native editors and drawn controls receive
/// effective disabled/hidden state; the runtime separately authorizes exact actions.
package struct NuxieNativeSemanticTree: Sendable {
    package let renderRevision: UInt64
    package let treeVersion: UInt64
    package let nodes: [NuxieNativeSemanticNode]

    /// Authored depth-first order, independent of snapshot storage order.
    package var visibleReadingOrder: [NuxieNativeSemanticNode] {
        var children: [UInt32?: [(offset: Int, node: NuxieNativeSemanticNode)]] = [:]
        for (offset, node) in nodes.enumerated() {
            children[node.parentID, default: []].append((offset, node))
        }
        for parent in Array(children.keys) {
            children[parent]?.sort { left, right in
                left.node.siblingIndex == right.node.siblingIndex
                    ? left.offset < right.offset : left.node.siblingIndex < right.node.siblingIndex
            }
        }
        var stack = Array((children[nil] ?? []).reversed())
        var ordered: [NuxieNativeSemanticNode] = []
        while let entry = stack.popLast() {
            guard entry.node.stateFlags & NuxieNativeSemanticNode.hidden == 0 else { continue }
            ordered.append(entry.node)
            stack.append(contentsOf: (children[entry.node.id] ?? []).reversed())
        }
        return ordered
    }

    package init(
        renderRevision: UInt64,
        treeVersion: UInt64,
        nodes: [NuxieNativeSemanticNode]
    ) throws {
        guard nodes.count <= 16_384 else { throw NuxieNativeSemanticTreeError.tooManyNodes }
        var byID: [UInt32: NuxieNativeSemanticNode] = [:]
        for node in nodes {
            guard byID.updateValue(node, forKey: node.id) == nil else {
                throw NuxieNativeSemanticTreeError.duplicateIdentity(node.id)
            }
        }
        let inheritedMask = NuxieNativeSemanticNode.disabled | NuxieNativeSemanticNode.hidden
        var inheritedStates: [UInt32: UInt32] = [:]
        // Resolve each ancestor once. Deep authored trees must not consume the
        // call stack or turn every captured frame into a quadratic traversal.
        for node in nodes {
            var path: [NuxieNativeSemanticNode] = []
            var visiting: Set<UInt32> = []
            var current: NuxieNativeSemanticNode? = node
            while let item = current, inheritedStates[item.id] == nil {
                guard visiting.insert(item.id).inserted else {
                    throw NuxieNativeSemanticTreeError.cyclicHierarchy
                }
                path.append(item)
                if let parentID = item.parentID {
                    guard let parent = byID[parentID] else {
                        throw NuxieNativeSemanticTreeError.missingAncestor(parentID)
                    }
                    current = parent
                } else {
                    current = nil
                }
            }
            var inherited = current.flatMap { inheritedStates[$0.id] } ?? 0
            for item in path.reversed() {
                inherited |= item.stateFlags & inheritedMask
                inheritedStates[item.id] = inherited
            }
        }
        self.renderRevision = renderRevision
        self.treeVersion = treeVersion
        self.nodes = nodes.map { node in
            var projected = node
            projected.stateFlags |= inheritedStates[node.id] ?? 0
            return projected
        }
    }
}

package enum NuxieNativeSemanticAction: UInt32, Sendable {
    case tap = 0
    case increase = 1
    case decrease = 2
}

/// Identity authorizes a request only against the retained capture in its runtime.
package struct NuxieNativeInputOccurrence: Equatable, Sendable {
    package let nodeID: UInt32
    package let geometry: NuxieNativeTextInputGeometry
}

package struct NuxieNativeSemanticCapture: Sendable {
    package let id: UUID
    package let tree: NuxieNativeSemanticTree
    package let fieldsByTextRun: [String: NuxieNativeSemanticNode]
    package let nativeInputs: [String: [NuxieNativeInputOccurrence]]
    /// Privacy diagnostic captured before SDK redaction, without copying native text.
    package let containsNativeObscuredValue: Bool
    /// The scroll viewports the frame drew that a drag on this player would
    /// reach, in tree order, so a region's parent always comes before it.
    package let scrollRegions: [NuxieNativeScrollRegion]
    /// The node each island's box owns in this capture, so the platform
    /// field takes that node's place in the one reading order.
    package let islandNodes: [NuxieNativeSceneObject: UInt32]

    package init(id: UUID, tree: NuxieNativeSemanticTree,
        fieldsByTextRun: [String: NuxieNativeSemanticNode],
        nativeInputs: [String: [NuxieNativeInputOccurrence]] = [:],
        containsNativeObscuredValue: Bool = false,
        scrollRegions: [NuxieNativeScrollRegion] = [],
        islandNodes: [NuxieNativeSceneObject: UInt32] = [:]) {
        self.id = id
        self.tree = tree
        self.fieldsByTextRun = fieldsByTextRun
        self.nativeInputs = nativeInputs
        self.containsNativeObscuredValue = containsNativeObscuredValue
        self.scrollRegions = scrollRegions
        self.islandNodes = islandNodes
    }
}

/// One scroll viewport in a capture: its box, the ways it can still move,
/// and the region it is inside.
package struct NuxieNativeScrollRegion: Equatable, Sendable {
    /// It can move toward its top, showing content above: a finger dragged
    /// down moves it.
    package static let towardTop: UInt32 = 1 << 0
    /// It can move toward its bottom, showing content below.
    package static let towardBottom: UInt32 = 1 << 1
    /// It can move toward its left.
    package static let towardLeft: UInt32 = 1 << 2
    /// It can move toward its right.
    package static let towardRight: UInt32 = 1 << 3

    /// The viewport's box, in the space node bounds are in. It is not
    /// clipped by the regions around it.
    package let bounds: CGRect
    /// Which ways it can move now ([`towardTop`] and the rest), each the
    /// scroller's own test for a one point move. Directions are on screen.
    package let canScroll: UInt32
    /// The index of the region this one is inside, always an earlier one,
    /// or none.
    package let parent: Int?
    /// How far its content has moved from its start on each axis, at or
    /// above 0, in the scroller's own points; while a move settles, where it
    /// is going. None from a runtime that does not say
    /// ([`position(answeredSize:scrollX:scrollY:rangeX:rangeY:)`]).
    package let scroll: CGPoint?
    /// The most its content can move on each axis, with `scroll`. Zero on
    /// an axis it does not scroll.
    package let range: CGSize?

    package init(bounds: CGRect, canScroll: UInt32, parent: Int?, scroll: CGPoint? = nil, range: CGSize? = nil) {
        self.bounds = bounds
        self.canScroll = canScroll
        self.parent = parent
        self.scroll = scroll
        self.range = range
    }

    /// A region's position and range as a runtime answered them: `answeredSize`
    /// is the struct size it returned. A runtime older than these fields
    /// answers a smaller size and leaves them alone, so they are none unless
    /// the answer covers all four ([`positionSize`]).
    package static func position(answeredSize: UInt32, scrollX: Float, scrollY: Float, rangeX: Float,
                                 rangeY: Float) -> (scroll: CGPoint, range: CGSize)? {
        guard answeredSize >= positionSize else { return nil }
        return (CGPoint(x: CGFloat(scrollX), y: CGFloat(scrollY)),
                CGSize(width: CGFloat(rangeX), height: CGFloat(rangeY)))
    }
}

package enum NuxieNativeSemanticRole: UInt32, Sendable {
    case none = 0, button, link, checkbox, switchControl, slider, textField, text, image
    case group, list, listItem, tab, tabList, dialog, alertDialog, radioGroup, radioButton
}

/// Capability bits are separate from the current state of the same control.
package enum NuxieNativeSemanticTrait {
    package static let expandable: UInt32 = 1 << 0
    package static let checkable: UInt32 = 1 << 2
    package static let toggleable: UInt32 = 1 << 3
}
