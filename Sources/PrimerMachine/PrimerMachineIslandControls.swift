#if os(iOS) && !targetEnvironment(macCatalyst)
import NuxieRuntime
import UIKit

/// A native UIKit platform control (`UIButton`, `UISwitch`, `UISlider`, or
/// `UIMenu`-backed select button) placed over a non-input platform island.
@MainActor
package protocol PrimerMachinePlatformControlView: PrimerMachineIslandView {
    /// The island the control stands over, as the last frame read it.
    var island: PrimerMachineIsland { get }
    /// Which platform control kind this view implements.
    var controlKind: PrimerMachineIslandControlKind { get }
    /// Told when the user begins interacting with this platform control so any
    /// focused text field on the screen can resign first responder.
    var onInteract: (@MainActor () -> Void)? { get set }
    /// Follow an updated island address from the latest frame.
    func follow(_ island: PrimerMachineIsland)
    /// Apply live evaluated state from the latest frame.
    func apply(state: PrimerMachineIslandState)
    /// Measure the control's intrinsic size in points for layout feedback.
    func measureIntrinsicSize() -> CGSize
    /// Stand for `node` in VoiceOver reading order.
    func read(as node: NuxieNativeSemanticNode?,
              focused: ExperienceSemanticAccessibilityElement.Focused?,
              scroll: ExperienceSemanticAccessibilityElement.Scroll?)
}

/// Shared VoiceOver wiring for native platform island controls.
@MainActor
private struct PlatformControlReaderBridge {
    var node: NuxieNativeSemanticNode?
    var focused: ExperienceSemanticAccessibilityElement.Focused?
    var scrolled: ExperienceSemanticAccessibilityElement.Scroll?

    mutating func read(
        as node: NuxieNativeSemanticNode?,
        focused: ExperienceSemanticAccessibilityElement.Focused?,
        scroll: ExperienceSemanticAccessibilityElement.Scroll?,
        view: UIView,
        fallbackLabel: String?
    ) {
        self.node = node
        self.focused = node == nil ? nil : focused
        self.scrolled = node == nil ? nil : scroll
        if let label = node?.label, !label.isEmpty {
            view.accessibilityLabel = label
        } else if let fallbackLabel, !fallbackLabel.isEmpty {
            view.accessibilityLabel = fallbackLabel
        } else {
            view.accessibilityLabel = nil
        }
    }

    func didBecomeFocused(in view: UIView) {
        ExperienceSemanticAccessibilityElement.readerFocus(
            true, on: node, read: ExperienceSemanticAccessibilityElement.isRead(node),
            in: view, focused: focused
        )
    }

    func didLoseFocus(in view: UIView) {
        ExperienceSemanticAccessibilityElement.readerFocus(
            false, on: node, read: ExperienceSemanticAccessibilityElement.isRead(node),
            in: view, focused: focused
        )
    }

    func scroll(_ direction: UIAccessibilityScrollDirection, in view: UIView) -> Bool {
        ExperienceSemanticAccessibilityElement.readerScroll(
            direction, on: node, read: ExperienceSemanticAccessibilityElement.isRead(node),
            in: view, scroll: scrolled
        )
    }
}

private func sanitizedIntrinsicSize(_ size: CGSize) -> CGSize {
    let width = size.width.isFinite && size.width >= 0 ? ceil(size.width) : 0
    let height = size.height.isFinite && size.height >= 0 ? ceil(size.height) : 0
    return CGSize(width: width, height: height)
}

// MARK: - Platform Button

/// Native `UIButton` over a `button` platform island (`appearance="platform"`).
@MainActor
package final class PrimerMachineIslandButton: UIButton, PrimerMachinePlatformControlView {
    package private(set) var island: PrimerMachineIsland
    package var controlKind: PrimerMachineIslandControlKind { .button }
    package var requiresFirstResponderForHitTest: Bool { false }
    package private(set) var editsWaiting = 0
    package var onInteract: (@MainActor () -> Void)?

    private let delivery: PrimerMachineDelivery
    private let call: @MainActor (PrimerMachineControl, NuxieNativeSceneObject, Int64) async -> Void
    private let defaultContentInsets: NSDirectionalEdgeInsets
    private var appliedState: PrimerMachineIslandState?
    private var contentInsetValue: UIEdgeInsets = .zero
    private var cachedIntrinsicSize: CGSize?
    private var reader = PlatformControlReaderBridge()

    package init(
        island: PrimerMachineIsland,
        delivery: PrimerMachineDelivery,
        call: @escaping @MainActor (PrimerMachineControl, NuxieNativeSceneObject, Int64) async -> Void
    ) {
        self.island = island
        self.delivery = delivery
        self.call = call
        var config = UIButton.Configuration.filled()
        config.cornerStyle = .medium
        self.defaultContentInsets = config.contentInsets
        super.init(frame: .zero)
        configuration = config
        addAction(UIAction { [weak self] _ in
            self?.onInteract?()
        }, for: .touchDown)
        addAction(UIAction { [weak self] _ in
            self?.sendPress()
        }, for: .touchUpInside)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    package func follow(_ island: PrimerMachineIsland) {
        if self.island != island { self.island = island }
    }

    package func applyContentInset(_ insets: UIEdgeInsets) {
        guard contentInsetValue != insets else { return }
        contentInsetValue = insets
        applyCurrentContentInsets()
    }

    private func applyCurrentContentInsets() {
        guard var config = configuration else { return }
        if contentInsetValue == .zero {
            config.contentInsets = defaultContentInsets
        } else {
            config.contentInsets = NSDirectionalEdgeInsets(
                top: max(0, contentInsetValue.top),
                leading: max(0, contentInsetValue.left),
                bottom: max(0, contentInsetValue.bottom),
                trailing: max(0, contentInsetValue.right)
            )
        }
        configuration = config
    }

    package func takeFocusPolicy(_ focus: PrimerMachineFieldFocus) {}

    package func apply(state: PrimerMachineIslandState) {
        guard appliedState != state else { return }
        appliedState = state
        var config = configuration ?? UIButton.Configuration.filled()
        config.title = state.label
        config.contentInsets = defaultContentInsets
        configuration = config
        cachedIntrinsicSize = sanitizedIntrinsicSize(
            sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude,
                                height: CGFloat.greatestFiniteMagnitude))
        )
        if contentInsetValue != .zero {
            applyCurrentContentInsets()
        }
        isEnabled = !state.disabled
        if reader.node == nil {
            accessibilityLabel = state.label.isEmpty ? nil : state.label
        }
    }

    override package func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            recomputeIntrinsicSizeWithoutCSSInsets()
        }
    }

    private func recomputeIntrinsicSizeWithoutCSSInsets() {
        guard var config = configuration else { return }
        let saved = config.contentInsets
        config.contentInsets = defaultContentInsets
        configuration = config
        cachedIntrinsicSize = sanitizedIntrinsicSize(
            sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude,
                                height: CGFloat.greatestFiniteMagnitude))
        )
        if saved != defaultContentInsets {
            config.contentInsets = saved
            configuration = config
        }
    }

    package func measureIntrinsicSize() -> CGSize {
        if let cachedIntrinsicSize { return cachedIntrinsicSize }
        recomputeIntrinsicSizeWithoutCSSInsets()
        return cachedIntrinsicSize ?? .zero
    }

    package func read(as node: NuxieNativeSemanticNode?,
                      focused: ExperienceSemanticAccessibilityElement.Focused?,
                      scroll: ExperienceSemanticAccessibilityElement.Scroll?) {
        reader.read(as: node, focused: focused, scroll: scroll, view: self, fallbackLabel: appliedState?.label)
    }

    override package func accessibilityElementDidBecomeFocused() {
        super.accessibilityElementDidBecomeFocused()
        reader.didBecomeFocused(in: self)
    }

    override package func accessibilityElementDidLoseFocus() {
        super.accessibilityElementDidLoseFocus()
        reader.didLoseFocus(in: self)
    }

    override package func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        reader.scroll(direction, in: self)
    }

    package func triggerPress() {
        guard isEnabled else { return }
        sendPress()
    }

    private func sendPress() {
        onInteract?()
        editsWaiting += 1
        let target = island.field
        delivery.post({ [call] now in
            await call(.press, target, now)
        }, then: { _ in
            self.editsWaiting -= 1
        })
    }

    package func editsDelivered() async {
        await delivery.lane.inLane {}
    }
}

// MARK: - Platform Toggle

/// Native `UISwitch` over a `toggle` platform island (`appearance="platform"`).
@MainActor
package final class PrimerMachineIslandToggle: UISwitch, PrimerMachinePlatformControlView {
    package private(set) var island: PrimerMachineIsland
    package var controlKind: PrimerMachineIslandControlKind { .toggle }
    package var requiresFirstResponderForHitTest: Bool { false }
    package private(set) var editsWaiting = 0
    package var onInteract: (@MainActor () -> Void)?

    private let delivery: PrimerMachineDelivery
    private let call: @MainActor (PrimerMachineControl, NuxieNativeSceneObject, Int64) async -> Void
    private var appliedLabel: String = ""
    private var reader = PlatformControlReaderBridge()

    package init(
        island: PrimerMachineIsland,
        delivery: PrimerMachineDelivery,
        call: @escaping @MainActor (PrimerMachineControl, NuxieNativeSceneObject, Int64) async -> Void
    ) {
        self.island = island
        self.delivery = delivery
        self.call = call
        super.init(frame: .zero)
        addTarget(self, action: #selector(interactionBegan), for: .touchDown)
        addTarget(self, action: #selector(valueDidChange), for: .valueChanged)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    package func follow(_ island: PrimerMachineIsland) {
        if self.island != island { self.island = island }
    }

    package func applyContentInset(_ insets: UIEdgeInsets) {}

    package func takeFocusPolicy(_ focus: PrimerMachineFieldFocus) {}

    package func apply(state: PrimerMachineIslandState) {
        isEnabled = !state.disabled
        appliedLabel = state.label
        if reader.node == nil {
            accessibilityLabel = state.label.isEmpty ? nil : state.label
        }
        guard editsWaiting == 0 else { return }
        if isOn != state.checked {
            setOn(state.checked, animated: window != nil)
        }
    }

    package func measureIntrinsicSize() -> CGSize {
        let intrinsic = intrinsicContentSize
        if intrinsic.width > 0, intrinsic.height > 0 {
            return sanitizedIntrinsicSize(intrinsic)
        }
        return sanitizedIntrinsicSize(sizeThatFits(.zero))
    }

    /// Suppress ancestor scroll and sheet pan gestures while interacting with the switch.
    override package func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UIPanGestureRecognizer, !(gestureRecognizer is UIScreenEdgePanGestureRecognizer),
           let view = gestureRecognizer.view, !view.isDescendant(of: self) {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    package func read(as node: NuxieNativeSemanticNode?,
                      focused: ExperienceSemanticAccessibilityElement.Focused?,
                      scroll: ExperienceSemanticAccessibilityElement.Scroll?) {
        reader.read(as: node, focused: focused, scroll: scroll, view: self, fallbackLabel: appliedLabel)
    }

    override package func accessibilityElementDidBecomeFocused() {
        super.accessibilityElementDidBecomeFocused()
        reader.didBecomeFocused(in: self)
    }

    override package func accessibilityElementDidLoseFocus() {
        super.accessibilityElementDidLoseFocus()
        reader.didLoseFocus(in: self)
    }

    override package func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        reader.scroll(direction, in: self)
    }

    @objc private func interactionBegan() {
        onInteract?()
    }

    @objc package func valueDidChange() {
        onInteract?()
        let next = isOn
        editsWaiting += 1
        let target = island.field
        delivery.post({ [call] now in
            await call(.toggle(next), target, now)
        }, then: { _ in
            self.editsWaiting -= 1
        })
    }

    package func editsDelivered() async {
        await delivery.lane.inLane {}
    }
}

// MARK: - Platform Slider

/// Native `UISlider` over a `slider` platform island (`appearance="platform"`).
@MainActor
package final class PrimerMachineIslandSlider: UISlider, PrimerMachinePlatformControlView {
    package private(set) var island: PrimerMachineIsland
    package var controlKind: PrimerMachineIslandControlKind { .slider }
    package var requiresFirstResponderForHitTest: Bool { false }
    package private(set) var editsWaiting = 0
    package private(set) var isActivelyDragging = false
    package var onInteract: (@MainActor () -> Void)?

    private let delivery: PrimerMachineDelivery
    private let call: @MainActor (PrimerMachineControl, NuxieNativeSceneObject, Int64) async -> Void
    private var minDouble: Double = 0
    private var maxDouble: Double = 1
    private var stepDouble: Double?
    private var lastSent: Double?
    private var appliedLabel: String = ""
    private var reader = PlatformControlReaderBridge()

    package init(
        island: PrimerMachineIsland,
        delivery: PrimerMachineDelivery,
        call: @escaping @MainActor (PrimerMachineControl, NuxieNativeSceneObject, Int64) async -> Void
    ) {
        self.island = island
        self.delivery = delivery
        self.call = call
        super.init(frame: .zero)
        isContinuous = true
        addTarget(self, action: #selector(dragBegan), for: .touchDown)
        addTarget(self, action: #selector(dragEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        addTarget(self, action: #selector(valueDidChange), for: .valueChanged)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    package func follow(_ island: PrimerMachineIsland) {
        if self.island != island { self.island = island }
    }

    package func applyContentInset(_ insets: UIEdgeInsets) {}

    package func takeFocusPolicy(_ focus: PrimerMachineFieldFocus) {}

    package func apply(state: PrimerMachineIslandState) {
        isEnabled = !state.disabled
        if state.disabled {
            isActivelyDragging = false
        }
        appliedLabel = state.label
        if reader.node == nil {
            accessibilityLabel = state.label.isEmpty ? nil : state.label
        }
        let lower = state.sliderMin.isFinite ? state.sliderMin : 0
        let upper = (state.sliderMax.isFinite && state.sliderMax >= lower) ? state.sliderMax : lower
        minDouble = lower
        maxDouble = upper
        if let step = state.sliderStep, step.isFinite, step > 0 {
            stepDouble = step
        } else {
            stepDouble = nil
        }
        let nextMin = Float(lower)
        let nextMax = Float(upper)
        if minimumValue != nextMin { minimumValue = nextMin }
        if maximumValue != nextMax { maximumValue = nextMax }
        guard editsWaiting == 0, !isActivelyDragging, !isTracking else { return }
        let targetValue = Self.snapped(state.sliderValue, min: lower, max: upper, step: nil)
        let floatValue = Float(targetValue)
        if value != floatValue {
            value = floatValue
        }
        lastSent = targetValue
    }

    package func measureIntrinsicSize() -> CGSize {
        sanitizedIntrinsicSize(sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude,
                                                   height: CGFloat.greatestFiniteMagnitude)))
    }

    /// Suppress ancestor scroll and sheet pan gestures while sliding.
    override package func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UIPanGestureRecognizer, !(gestureRecognizer is UIScreenEdgePanGestureRecognizer),
           let view = gestureRecognizer.view, !view.isDescendant(of: self) {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    package func read(as node: NuxieNativeSemanticNode?,
                      focused: ExperienceSemanticAccessibilityElement.Focused?,
                      scroll: ExperienceSemanticAccessibilityElement.Scroll?) {
        reader.read(as: node, focused: focused, scroll: scroll, view: self, fallbackLabel: appliedLabel)
    }

    override package func accessibilityElementDidBecomeFocused() {
        super.accessibilityElementDidBecomeFocused()
        reader.didBecomeFocused(in: self)
    }

    override package func accessibilityElementDidLoseFocus() {
        super.accessibilityElementDidLoseFocus()
        reader.didLoseFocus(in: self)
    }

    override package func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        reader.scroll(direction, in: self)
    }

    override package func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        super.endTracking(touch, with: event)
        isActivelyDragging = false
    }

    override package func cancelTracking(with event: UIEvent?) {
        super.cancelTracking(with: event)
        isActivelyDragging = false
    }

    @objc package func dragBegan() {
        isActivelyDragging = true
        onInteract?()
    }

    @objc package func dragEnded() {
        isActivelyDragging = false
    }

    @objc package func valueDidChange() {
        onInteract?()
        let snapped = Self.snapped(Double(value), min: minDouble, max: maxDouble, step: stepDouble)
        let snappedFloat = Float(snapped)
        if value != snappedFloat {
            value = snappedFloat
        }
        if let lastSent, lastSent == snapped { return }
        lastSent = snapped
        editsWaiting += 1
        let target = island.field
        delivery.post({ [call] now in
            await call(.slide(snapped), target, now)
        }, then: { _ in
            self.editsWaiting -= 1
        })
    }

    /// Clamps `raw` to `[min, max]` and optionally snaps to `min + k * step`.
    package static func snapped(_ raw: Double, min lower: Double, max upper: Double, step: Double?) -> Double {
        let clamped: Double
        if !raw.isFinite {
            clamped = lower
        } else if raw < lower {
            clamped = lower
        } else if raw > upper {
            clamped = upper
        } else {
            clamped = raw
        }
        guard let step, step.isFinite, step > 0, upper > lower else { return clamped }
        let count = ((clamped - lower) / step).rounded()
        let snapped = lower + count * step
        return Swift.min(upper, Swift.max(lower, snapped))
    }

    package func editsDelivered() async {
        await delivery.lane.inLane {}
    }
}

// MARK: - Platform Select

/// Native `UIButton` with `UIMenu` over a `select` platform island (`appearance="platform"`).
@MainActor
package final class PrimerMachineIslandSelect: UIButton, PrimerMachinePlatformControlView {
    package private(set) var island: PrimerMachineIsland
    package var controlKind: PrimerMachineIslandControlKind { .select }
    package var requiresFirstResponderForHitTest: Bool { false }
    package private(set) var editsWaiting = 0
    package var onInteract: (@MainActor () -> Void)?

    private let delivery: PrimerMachineDelivery
    private let call: @MainActor (PrimerMachineControl, NuxieNativeSceneObject, Int64) async -> Void
    private let defaultContentInsets: NSDirectionalEdgeInsets
    private var appliedState: PrimerMachineIslandState?
    private var currentOptions: [PrimerMachineIslandOption] = []
    private var currentSelection: String?
    private var contentInsetValue: UIEdgeInsets = .zero
    private var cachedIntrinsicSize: CGSize?
    private var reader = PlatformControlReaderBridge()

    package init(
        island: PrimerMachineIsland,
        delivery: PrimerMachineDelivery,
        call: @escaping @MainActor (PrimerMachineControl, NuxieNativeSceneObject, Int64) async -> Void
    ) {
        self.island = island
        self.delivery = delivery
        self.call = call
        var config = UIButton.Configuration.gray()
        config.cornerStyle = .medium
        if #available(iOS 16.0, *) {
            config.indicator = .popup
        }
        self.defaultContentInsets = config.contentInsets
        super.init(frame: .zero)
        configuration = config
        showsMenuAsPrimaryAction = true
        changesSelectionAsPrimaryAction = true
        addAction(UIAction { [weak self] _ in
            self?.onInteract?()
        }, for: .touchDown)
        addAction(UIAction { [weak self] _ in
            self?.onInteract?()
        }, for: .menuActionTriggered)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    package func follow(_ island: PrimerMachineIsland) {
        if self.island != island { self.island = island }
    }

    package func applyContentInset(_ insets: UIEdgeInsets) {
        guard contentInsetValue != insets else { return }
        contentInsetValue = insets
        applyCurrentContentInsets()
    }

    private func applyCurrentContentInsets() {
        guard var config = configuration else { return }
        if contentInsetValue == .zero {
            config.contentInsets = defaultContentInsets
        } else {
            config.contentInsets = NSDirectionalEdgeInsets(
                top: max(0, contentInsetValue.top),
                leading: max(0, contentInsetValue.left),
                bottom: max(0, contentInsetValue.bottom),
                trailing: max(0, contentInsetValue.right)
            )
        }
        configuration = config
    }

    package func takeFocusPolicy(_ focus: PrimerMachineFieldFocus) {}

    package func apply(state: PrimerMachineIslandState) {
        isEnabled = !state.disabled
        let shouldSyncSelection = editsWaiting == 0
        if appliedState == state && (!shouldSyncSelection || currentSelection == state.selectValue) {
            return
        }
        appliedState = state
        currentOptions = state.options
        if shouldSyncSelection {
            currentSelection = state.selectValue
        }
        rebuildMenuAndTitle(state: state)
    }

    private func rebuildMenuAndTitle(state: PrimerMachineIslandState) {
        let selectedValue = currentSelection
        let actions: [UIAction] = state.options.map { option in
            let isSelected = selectedValue != nil && option.value == selectedValue
            let attributes: UIMenuElement.Attributes = option.disabled ? .disabled : []
            return UIAction(
                title: option.label,
                attributes: attributes,
                state: isSelected ? .on : .off
            ) { [weak self] _ in
                self?.choose(optionValue: option.value)
            }
        }
        let hasSelectedOption = selectedOption(for: selectedValue, in: state.options) != nil
        changesSelectionAsPrimaryAction = hasSelectedOption
        menu = UIMenu(options: .singleSelection, children: actions)
        let title = resolvedTitle(for: selectedValue, state: state)
        var config = configuration ?? UIButton.Configuration.gray()
        config.title = title
        config.contentInsets = defaultContentInsets
        configuration = config
        cachedIntrinsicSize = sanitizedIntrinsicSize(
            sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude,
                                height: CGFloat.greatestFiniteMagnitude))
        )
        if contentInsetValue != .zero {
            applyCurrentContentInsets()
        }
        if reader.node == nil {
            accessibilityLabel = state.label.isEmpty ? title : state.label
        }
        accessibilityValue = selectedOption(for: selectedValue, in: state.options)?.label
    }

    override package func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.preferredContentSizeCategory != previousTraitCollection?.preferredContentSizeCategory {
            recomputeIntrinsicSizeWithoutCSSInsets()
        }
    }

    private func recomputeIntrinsicSizeWithoutCSSInsets() {
        guard var config = configuration else { return }
        let saved = config.contentInsets
        config.contentInsets = defaultContentInsets
        configuration = config
        cachedIntrinsicSize = sanitizedIntrinsicSize(
            sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude,
                                height: CGFloat.greatestFiniteMagnitude))
        )
        if saved != defaultContentInsets {
            config.contentInsets = saved
            configuration = config
        }
    }

    private func selectedOption(
        for value: String?,
        in options: [PrimerMachineIslandOption]
    ) -> PrimerMachineIslandOption? {
        guard let value else { return nil }
        return options.first(where: { $0.value == value })
    }

    private func resolvedTitle(for value: String?, state: PrimerMachineIslandState) -> String {
        if let selected = selectedOption(for: value, in: state.options) {
            return selected.label
        }
        if let placeholder = state.placeholder, !placeholder.isEmpty {
            return placeholder
        }
        if !state.label.isEmpty {
            return state.label
        }
        return ""
    }

    package func measureIntrinsicSize() -> CGSize {
        if let cachedIntrinsicSize { return cachedIntrinsicSize }
        recomputeIntrinsicSizeWithoutCSSInsets()
        return cachedIntrinsicSize ?? .zero
    }

    package func read(as node: NuxieNativeSemanticNode?,
                      focused: ExperienceSemanticAccessibilityElement.Focused?,
                      scroll: ExperienceSemanticAccessibilityElement.Scroll?) {
        reader.read(as: node, focused: focused, scroll: scroll, view: self,
                    fallbackLabel: appliedState?.label)
    }

    override package func accessibilityElementDidBecomeFocused() {
        super.accessibilityElementDidBecomeFocused()
        reader.didBecomeFocused(in: self)
    }

    override package func accessibilityElementDidLoseFocus() {
        super.accessibilityElementDidLoseFocus()
        reader.didLoseFocus(in: self)
    }

    override package func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        reader.scroll(direction, in: self)
    }

    /// Trigger selection of `optionValue` (ignored if disabled or absent).
    package func selectOption(value optionValue: String) {
        guard isEnabled,
              let option = currentOptions.first(where: { $0.value == optionValue }),
              !option.disabled else { return }
        choose(optionValue: option.value)
    }

    private func choose(optionValue: String) {
        onInteract?()
        currentSelection = optionValue
        if let state = appliedState {
            rebuildMenuAndTitle(state: state)
        }
        editsWaiting += 1
        let target = island.field
        delivery.post({ [call] now in
            await call(.select(optionValue), target, now)
        }, then: { _ in
            self.editsWaiting -= 1
        })
    }

    package func editsDelivered() async {
        await delivery.lane.inLane {}
    }
}
#endif
