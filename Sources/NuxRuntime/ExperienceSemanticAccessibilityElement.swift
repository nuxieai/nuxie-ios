#if canImport(UIKit)
import UIKit

/// A drawn control forwards exact semantic actions to its owning presentation.
/// The callback reports queue admission; native execution can still reject a stale frame.
///
/// What the element says beyond the node's own words, and which actions an
/// activation may ask for, are the screen's: they arrive in its projection
/// ([`ExperienceSemanticAccessibilityContainer.Projection`]).
///
/// An element also tells its screen when the reader's focus reaches it or
/// leaves it ([`Focused`]), so the screen can bring a node inside a `scroll`
/// into view and stop bringing one focus has left, and an element whose node
/// is inside a `scroll` passes the reader's scroll gestures on it to its
/// screen ([`Scroll`]). A screen that does neither leaves them out.
@MainActor
package final class ExperienceSemanticAccessibilityElement: UIAccessibilityElement {
    package typealias Submit = (UUID, UInt32, NuxieNativeSemanticAction) -> Bool
    /// The reader's focus reached (`true`) or left (`false`) the element of
    /// node `nodeID`.
    package typealias Focused = (UInt32, Bool) -> Void
    /// The reader asked to scroll from the element of node `nodeID`; whether
    /// anything will move.
    package typealias Scroll = (UInt32, UIAccessibilityScrollDirection) -> Bool

    package private(set) var captureID: UUID?
    private var node: NuxieNativeSemanticNode?
    private var actions: UInt32 = 0
    private var submit: Submit?
    private var focused: Focused?
    private var scroll: Scroll?

    package func update(
        captureID: UUID,
        node: NuxieNativeSemanticNode,
        projection: ExperienceSemanticAccessibilityContainer.Projection,
        submit: @escaping Submit,
        focused: Focused? = nil,
        scroll: Scroll? = nil
    ) {
        self.captureID = captureID
        self.node = node
        self.actions = projection.actions
        self.submit = submit
        self.focused = focused
        self.scroll = scroll
        accessibilityLabel = node.label
        accessibilityValue = projection.value
        accessibilityHint = node.hint.isEmpty ? nil : node.hint
        accessibilityFrameInContainerSpace = projection.frame
        accessibilityTraits = projection.traits
        if node.stateFlags & NuxieNativeSemanticNode.selected != 0 {
            accessibilityTraits.insert(.selected)
        }
        if #available(iOS 18.0, *) {
            accessibilityExpandedStatus = node.traitFlags & NuxieNativeSemanticTrait.expandable == 0
                ? .unsupported : (node.stateFlags & NuxieNativeSemanticNode.expanded != 0 ? .expanded : .collapsed)
        }
        if node.stateFlags & NuxieNativeSemanticNode.disabled != 0 {
            accessibilityTraits.insert(.notEnabled)
        }
        isAccessibilityElement = Self.isRead(node)
    }

    package func retire() {
        captureID = nil
        node = nil
        actions = 0
        submit = nil
        focused = nil
        scroll = nil
        isAccessibilityElement = false
        accessibilityLabel = nil
        accessibilityValue = nil
        accessibilityHint = nil
        accessibilityTraits = []
        if #available(iOS 18.0, *) { accessibilityExpandedStatus = .unsupported }
    }

    override package func accessibilityActivate() -> Bool { perform(.tap) }
    override package func accessibilityIncrement() { _ = perform(.increase) }
    override package func accessibilityDecrement() { _ = perform(.decrease) }

    /// The reader's focus reached this element: its screen hears, and
    /// brings a node inside a `scroll` into view.
    override package func accessibilityElementDidBecomeFocused() {
        super.accessibilityElementDidBecomeFocused()
        Self.readerFocus(true, on: node, read: isAccessibilityElement, in: accessibilityContainer as? UIView,
                         focused: focused)
    }

    /// The reader's focus left this element: its screen hears, and stops
    /// bringing it into view.
    override package func accessibilityElementDidLoseFocus() {
        super.accessibilityElementDidLoseFocus()
        Self.readerFocus(false, on: node, read: isAccessibilityElement, in: accessibilityContainer as? UIView,
                         focused: focused)
    }

    /// A scroll gesture with the reader on this element: its screen moves
    /// the `scroll` around the node one page. False when nothing can move
    /// that way, so the reader sounds the end.
    override package func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        Self.readerScroll(direction, on: node, read: isAccessibilityElement, in: accessibilityContainer as? UIView,
                          scroll: scroll)
    }

    /// What the reader's focus reaching (`gained`) or leaving whatever
    /// stands for `node` tells its screen, through `focused`: this element,
    /// or a platform control in the node's place. Focus reaching it is told
    /// while it is read (`read`) and the screen it is shown in
    /// (`container`) may take a reader's action
    /// ([`allowsAccessibilityAction(in:)`]); focus leaving it is always
    /// told, so the screen stops bringing it into view.
    package static func readerFocus(_ gained: Bool, on node: NuxieNativeSemanticNode?, read: Bool,
                                    in container: UIView?, focused: Focused?) {
        guard let node, let focused else { return }
        if gained {
            guard read, let container, allowsAccessibilityAction(in: container) else { return }
        }
        focused(node.id, gained)
    }

    /// What a scroll gesture with the reader on whatever stands for `node`
    /// asks of its screen, through `scroll`: this element, or a platform
    /// control in the node's place. It is passed on only for a node inside
    /// a `scroll`, while it is read (`read`) and the screen it is shown in
    /// (`container`) may take a reader's action. False otherwise, or when
    /// nothing can move that way, so the reader sounds the end.
    package static func readerScroll(_ direction: UIAccessibilityScrollDirection, on node: NuxieNativeSemanticNode?,
                                     read: Bool, in container: UIView?, scroll: Scroll?) -> Bool {
        guard read, let node, node.scrollRegion != nil, let scroll, let container,
              allowsAccessibilityAction(in: container) else { return false }
        return scroll(node.id, direction)
    }

    /// Whether the screen reader reads whatever stands for `node`: this
    /// element, or a platform control in the node's place. It reads a node
    /// the Experience does not hide, and nothing when there is no node.
    package static func isRead(_ node: NuxieNativeSemanticNode?) -> Bool {
        guard let node else { return false }
        return node.stateFlags & NuxieNativeSemanticNode.hidden == 0
    }

    package static func allowsInteraction(in view: UIView) -> Bool {
        var current: UIView? = view
        while let ancestor = current {
            guard ancestor.isUserInteractionEnabled, !ancestor.isHidden, ancestor.alpha > 0.01 else { return false }
            current = ancestor.superview
        }
        return true
    }

    /// Whether a screen reader's action on an element of `view` may reach
    /// its Screen: the view takes interaction, and no view from it up hides
    /// its accessibility elements. A Screen under another presentation is
    /// hidden that way, so an element kept from before it was covered takes
    /// no action, whichever action it is asked for.
    package static func allowsAccessibilityAction(in view: UIView) -> Bool {
        guard allowsInteraction(in: view) else { return false }
        var current: UIView? = view
        while let ancestor = current {
            if ancestor.accessibilityElementsHidden { return false }
            current = ancestor.superview
        }
        return true
    }

    private func perform(_ action: NuxieNativeSemanticAction) -> Bool {
        guard isAccessibilityElement,
              let container = accessibilityContainer as? UIView,
              Self.allowsAccessibilityAction(in: container),
              let captureID, let node, let submit,
              node.stateFlags & NuxieNativeSemanticNode.disabled == 0,
              actions & (1 << action.rawValue) != 0 else { return false }
        return submit(captureID, node.id, action)
    }
}
#endif
