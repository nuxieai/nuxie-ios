#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import CoreGraphics
import NuxEngine
import UIKit

/// UTF-16 code-unit position inside a [`NuxMachineDrawnField`].
@MainActor
package final class NuxMachineTextPosition: UITextPosition {
    package let offset: Int

    package init(offset: Int) {
        self.offset = offset
        super.init()
    }
}

/// UTF-16 code-unit range inside a [`NuxMachineDrawnField`].
@MainActor
package final class NuxMachineTextRange: UITextRange {
    package let range: NSRange

    package init(range: NSRange) {
        self.range = range
        super.init()
    }

    override package var start: UITextPosition {
        NuxMachineTextPosition(offset: range.location)
    }

    override package var end: UITextPosition {
        NuxMachineTextPosition(offset: range.location + range.length)
    }

    override package var isEmpty: Bool {
        range.length == 0
    }
}

/// One selection highlight rectangle inside a [`NuxMachineDrawnField`].
@MainActor
package final class NuxMachineTextSelectionRect: UITextSelectionRect {
    private let _rect: CGRect
    private let _writingDirection: NSWritingDirection
    private let _containsStart: Bool
    private let _containsEnd: Bool

    package init(
        rect: CGRect,
        writingDirection: NSWritingDirection,
        containsStart: Bool,
        containsEnd: Bool
    ) {
        self._rect = rect
        self._writingDirection = writingDirection
        self._containsStart = containsStart
        self._containsEnd = containsEnd
        super.init()
    }

    override package var rect: CGRect { _rect }
    override package var writingDirection: NSWritingDirection { _writingDirection }
    override package var containsStart: Bool { _containsStart }
    override package var containsEnd: Bool { _containsEnd }
    override package var isVertical: Bool { false }
}

/// Synchronous world-space geometry queries backing `UITextInput` on a
/// [`NuxMachineDrawnField`].
@MainActor
package struct NuxMachineDrawnFieldGeometryProvider {
    package let caretRect: @MainActor (UInt32) -> NuxieNativeTextInputRect?
    package let selectionRects: @MainActor (UInt32, UInt32) -> [NuxieNativeTextInputRect]
    package let offsetAt: @MainActor (CGPoint) -> UInt32?

    package init(
        caretRect: @escaping @MainActor (UInt32) -> NuxieNativeTextInputRect?,
        selectionRects: @escaping @MainActor (UInt32, UInt32) -> [NuxieNativeTextInputRect],
        offsetAt: @escaping @MainActor (CGPoint) -> UInt32?
    ) {
        self.caretRect = caretRect
        self.selectionRects = selectionRects
        self.offsetAt = offsetAt
    }
}

/// Transparent `UITextInput` proxy over an engine-drawn `input`
/// (`appearance="custom"`).
///
/// The engine draws all text, caret, selection, placeholder, and marked-text
/// underline. This view supplies the native iOS keyboard, IME composition,
/// `UITextInteraction` loupe/selection handles/edit menu, VoiceOver semantics,
/// and keyboard/sheet avoidance, forwarding every edit as targeted UTF-16
/// [`NuxieNativeTextEdit`] operations into the page's step.
@MainActor
package final class NuxMachineDrawnField: UIView, UITextInput, UITextInteractionDelegate,
                                             NuxMachineEditableFieldView {
    /// GLFW key code for Return/Enter (`GLFW_KEY_ENTER`).
    package static let enterKeyCode: UInt16 = 257

    /// The drawn field addresses read from the latest frame.
    package private(set) var field: NuxMachineDrawnFieldDescriptor
    package var box: NuxieNativeSceneObject { field.box }
    package var requiresFirstResponderForHitTest: Bool { true }
    package var isEnabledForFocus: Bool { !isDisabled }
    package var isObscuredField: Bool { isObscured }

    /// Told when the person begins (`true`) or ends (`false`) editing.
    package var onEditing: (@MainActor (Bool) -> Void)?

    /// Queues a targeted UTF-16 text edit for the page's next step.
    /// Returns `true` when the edit was accepted and queued for stepping.
    private let onTextEdit: @MainActor (NuxieNativeTextEdit) -> Bool
    /// Queues a focus/key input (such as Return) for the page's next step.
    private let onFocusInput: @MainActor (NuxieNativeFocusInput) -> Void
    /// Live runtime geometry queries in world-space coordinates.
    package var geometryProvider: NuxMachineDrawnFieldGeometryProvider?

    /// Mirror buffer of the field's UTF-16 text.
    package private(set) var bufferText: String = ""
    /// Current selection range in UTF-16 code units.
    package private(set) var selectionRange: NSRange = NSRange(location: 0, length: 0)
    /// Current marked/composing text range in UTF-16 code units, if any.
    package private(set) var markedRangeValue: NSRange?
    /// Number of queued text edits not yet carried through a settled frame.
    package private(set) var pendingEdits: Int = 0
    /// Focus policy read from the latest frame.
    package private(set) var presentationFocus: NuxMachineFieldFocus = .open

    /// Padding and border insets inside the placed box.
    package var contentInset: UIEdgeInsets = .zero

    // MARK: UITextInputTraits

    package var keyboardType: UIKeyboardType = .default
    package var autocapitalizationType: UITextAutocapitalizationType = .sentences
    package var autocorrectionType: UITextAutocorrectionType = .default
    package var spellCheckingType: UITextSpellCheckingType = .default
    package var textContentType: UITextContentType?
    package var returnKeyType: UIReturnKeyType = .done
    package var isSecureTextEntry: Bool = false

    private var customInputAccessoryView: UIView?
    override package var inputAccessoryView: UIView? {
        get { customInputAccessoryView }
        set { customInputAccessoryView = newValue }
    }

    // MARK: UITextInput state

    package weak var inputDelegate: (any UITextInputDelegate)?
    package var markedTextStyle: [NSAttributedString.Key: Any]?
    private lazy var stringTokenizer = UITextInputStringTokenizer(textInput: self)
    package var tokenizer: any UITextInputTokenizer { stringTokenizer }

    private var compositionBaseLength: Int = 0
    private var maxCharacters: UInt32 = 0
    private var isObscured: Bool = false
    private var isDisabled: Bool = false
    private var appliedKind: NuxMachineFieldKind?
    private var appliedPlaceholder: String?
    private var latestFrame: NuxieNativeIslandFrame?
    private var latestLook: NuxieNativeTextFieldLook?
    private var textInteraction: UITextInteraction?

    private var readerNode: NuxieNativeSemanticNode?
    private var readerFocused: ExperienceSemanticAccessibilityElement.Focused?
    private var readerScrolled: ExperienceSemanticAccessibilityElement.Scroll?
    private var lastEngineFocused: Bool?
    package private(set) var hasPendingEngineFocus = false
    package var hadEngineFocus: Bool { lastEngineFocused == true }
    private var suppressFocusEditEmission = false

    package init(
        field: NuxMachineDrawnFieldDescriptor,
        geometryProvider: NuxMachineDrawnFieldGeometryProvider? = nil,
        onTextEdit: @escaping @MainActor (NuxieNativeTextEdit) -> Bool,
        onFocusInput: @escaping @MainActor (NuxieNativeFocusInput) -> Void
    ) {
        self.field = field
        self.geometryProvider = geometryProvider
        self.onTextEdit = onTextEdit
        self.onFocusInput = onFocusInput
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        isAccessibilityElement = true
        let interaction = UITextInteraction(for: .editable)
        interaction.textInput = self
        interaction.delegate = self
        addInteraction(interaction)
        textInteraction = interaction
        applyKeyboard(for: field.kind)
        updateAccessibilityProperties()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    package func follow(_ field: NuxMachineDrawnFieldDescriptor) {
        if self.field != field { self.field = field }
    }

    package func applyContentInset(_ insets: UIEdgeInsets) {
        contentInset = insets
    }

    package func takeFocusPolicy(_ focus: NuxMachineFieldFocus) {
        presentationFocus = focus
    }

    /// Apply look, placeholder, placement frame, and kind from the latest frame.
    package func apply(
        look: NuxieNativeTextFieldLook,
        placeholder: String?,
        kind: NuxMachineFieldKind,
        frame: NuxieNativeIslandFrame
    ) {
        let obscuredChanged = isSecureTextEntry != look.obscured
        latestLook = look
        latestFrame = frame
        maxCharacters = look.maxCharacters
        isObscured = look.obscured
        isSecureTextEntry = look.obscured
        isDisabled = look.disabled
        appliedPlaceholder = placeholder
        tintColor = NuxMachineIslandField.color(look.color)
        if appliedKind != kind {
            applyKeyboard(for: kind)
        } else if obscuredChanged, isFirstResponder {
            reloadInputViews()
        }
        if isDisabled, isFirstResponder {
            resignFirstResponder()
        }
        updateAccessibilityProperties()
    }

    /// Record that `count` previously enqueued text edits have been stepped by a frame.
    package func completePendingEdits(_ count: Int) {
        guard count > 0 else { return }
        pendingEdits = max(0, pendingEdits - count)
    }

    /// Reconcile local mirror buffer with the engine's authoritative state after a step.
    /// Notifies `inputDelegate` on outside machine writes without queuing feedback edits.
    package func reconcile(text: String, state: NuxieNativeTextInputState) {
        guard pendingEdits == 0 else { return }
        // Do not clobber active local IME composition while the engine also holds marked text.
        if markedRangeValue != nil, state.markedRange != nil {
            return
        }
        let targetNS = text as NSString
        let targetLength = targetNS.length
        let clampedStart = min(Int(state.selectionStart), targetLength)
        let clampedEnd = min(max(clampedStart, Int(state.selectionEnd)), targetLength)
        let nextSelection = NSRange(location: clampedStart, length: clampedEnd - clampedStart)
        let nextMarked: NSRange? = state.markedRange.map { range in
            let start = min(Int(range.lowerBound), targetLength)
            let end = min(max(start, Int(range.upperBound)), targetLength)
            return NSRange(location: start, length: end - start)
        }

        let textChanged = !Self.sameUTF16(bufferText, text) || markedRangeValue != nextMarked
        let selectionChanged = selectionRange != nextSelection
        guard textChanged || selectionChanged else { return }

        if textChanged { inputDelegate?.textWillChange(self) }
        if selectionChanged { inputDelegate?.selectionWillChange(self) }

        bufferText = text
        selectionRange = nextSelection
        markedRangeValue = nextMarked
        if nextMarked == nil {
            compositionBaseLength = targetLength
        }

        if selectionChanged { inputDelegate?.selectionDidChange(self) }
        if textChanged { inputDelegate?.textDidChange(self) }
        updateAccessibilityProperties()
    }

    // MARK: Focus & Gestures

    override package var canBecomeFirstResponder: Bool {
        presentationFocus == .open && !isDisabled
    }

    @discardableResult
    override package func becomeFirstResponder() -> Bool {
        let wasFirst = isFirstResponder
        guard super.becomeFirstResponder() else { return false }
        if !wasFirst {
            if !suppressFocusEditEmission {
                emitTextEdit(.focus(field.field))
            }
            onEditing?(true)
        }
        return true
    }

    @discardableResult
    override package func resignFirstResponder() -> Bool {
        let wasFirst = isFirstResponder
        if wasFirst, markedRangeValue != nil {
            unmarkText()
        }
        let resigned = super.resignFirstResponder()
        if wasFirst && resigned {
            if !suppressFocusEditEmission {
                emitTextEdit(.blur(field.field))
            }
            onEditing?(false)
        }
        return resigned
    }

    package func resignFirstResponderWithoutBlur() {
        guard isFirstResponder else { return }
        suppressFocusEditEmission = true
        defer { suppressFocusEditEmission = false }
        _ = resignFirstResponder()
    }

    /// Phase 1 of engine-focus reconciliation: resign on `true -> false` before
    /// any rising focus acquisition runs. Returns `true` on a falling edge.
    @discardableResult
    package func applyEngineBlur(focused: Bool) -> Bool {
        guard pendingEdits == 0 else { return false }
        guard !focused else { return false }
        let wasFocused = lastEngineFocused == true
        lastEngineFocused = false
        hasPendingEngineFocus = false
        if wasFocused && isFirstResponder {
            resignFirstResponderWithoutBlur()
        }
        return wasFocused
    }

    /// Phase 2 of engine-focus reconciliation: acquire UIKit first responder on
    /// `nil/false -> true` without echoing `.focus`, deferring while blocked by
    /// presentation transitions or unreachable/unplaced frames.
    @discardableResult
    package func applyEngineFocusAcquisition(
        focused: Bool,
        coveredByOverlay: Bool = false,
        canAcquireFocus: Bool = true,
        beforeBecomingFirstResponder: (() -> Void)? = nil
    ) -> Bool {
        guard pendingEdits == 0, focused else { return false }
        if lastEngineFocused != true {
            lastEngineFocused = true
            hasPendingEngineFocus = true
        }
        guard hasPendingEngineFocus else { return false }
        guard window != nil && presentationFocus == .open && canAcquireFocus else {
            return false
        }
        hasPendingEngineFocus = false
        guard !isDisabled && !coveredByOverlay else { return false }
        if !isFirstResponder {
            beforeBecomingFirstResponder?()
            suppressFocusEditEmission = true
            defer { suppressFocusEditEmission = false }
            _ = becomeFirstResponder()
        }
        return isFirstResponder
    }

    /// Synchronize UIKit first responder with engine-side declarative focus on
    /// edge transitions without echoing duplicate `.focus`/`.blur` edits.
    package func applyEngineFocus(
        focused: Bool,
        coveredByOverlay: Bool = false,
        canAcquireFocus: Bool = true
    ) {
        _ = applyEngineBlur(focused: focused)
        _ = applyEngineFocusAcquisition(
            focused: focused,
            coveredByOverlay: coveredByOverlay,
            canAcquireFocus: canAcquireFocus
        )
    }

    /// Suppress ancestor scroll/sheet pan gestures while focused so selection
    /// handles and loupe drags do not pan the page or dismiss a sheet.
    override package func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UIPanGestureRecognizer, !(gestureRecognizer is UIScreenEdgePanGestureRecognizer),
           let view = gestureRecognizer.view, !view.isDescendant(of: self) {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    package func interactionShouldBegin(_ interaction: UITextInteraction, at point: CGPoint) -> Bool {
        isFirstResponder && !isDisabled
    }

    package func focus(at point: CGPoint, selectWord: Bool = false) {
        guard becomeFirstResponder() else { return }
        if selectWord, let word = wordRange(at: point) {
            setSelectedTextRangeNotifyingDelegate(word)
        } else if let position = closestPosition(to: point),
                  let caret = textRange(from: position, to: position) {
            setSelectedTextRangeNotifyingDelegate(caret)
        }
    }

    @discardableResult
    package func selectWord(at point: CGPoint) -> Bool {
        guard isFirstResponder else { return false }
        if let word = wordRange(at: point) {
            setSelectedTextRangeNotifyingDelegate(word)
            return true
        }
        if let position = closestPosition(to: point),
           let caret = textRange(from: position, to: position) {
            setSelectedTextRangeNotifyingDelegate(caret)
        }
        return false
    }

    package func wordRange(at point: CGPoint) -> UITextRange? {
        guard !isObscured else { return nil }
        guard let closest = closestPosition(to: point) else { return nil }
        let word = tokenizer.rangeEnclosingPosition(closest, with: .word, inDirection: .storage(.forward))
            ?? tokenizer.rangeEnclosingPosition(closest, with: .word, inDirection: .storage(.backward))
        guard let word, !word.isEmpty else { return nil }
        return word
    }

    // MARK: Keyboard

    private func applyKeyboard(for kind: NuxMachineFieldKind) {
        appliedKind = kind
        let config = NuxMachineIslandField.keyboardConfig(for: kind)
        keyboardType = config.keyboardType
        autocapitalizationType = config.autocapitalizationType
        autocorrectionType = config.autocorrectionType
        spellCheckingType = config.autocorrectionType == .no ? .no : .default
        textContentType = config.textContentType
        returnKeyType = config.returnKeyType
        customInputAccessoryView = config.needsDoneBar ? makeDoneBar() : nil
        if isFirstResponder { reloadInputViews() }
    }

    private func makeDoneBar() -> UIToolbar {
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        let done = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.returned()
        })
        done.style = .done
        bar.items = [UIBarButtonItem(systemItem: .flexibleSpace), done]
        bar.sizeToFit()
        return bar
    }

    package func returned() {
        if markedRangeValue != nil {
            unmarkText()
            return
        }
        onFocusInput(.key(code: Self.enterKeyCode, modifiers: 0, pressed: true, repeated: false))
        onFocusInput(.key(code: Self.enterKeyCode, modifiers: 0, pressed: false, repeated: false))
        resignFirstResponder()
    }

    // MARK: UIKeyInput

    package var hasText: Bool {
        !bufferText.isEmpty
    }

    package func insertText(_ text: String) {
        guard !isDisabled else { return }
        if text == "\n" || text == "\r" || text == "\r\n" {
            returned()
            return
        }
        let singleLine = Self.stripLineBreaks(text)
        let targetRange: NSRange
        if let marked = markedRangeValue {
            markedRangeValue = nil
            targetRange = clampedRange(marked)
        } else {
            targetRange = clampedRange(selectionRange)
        }
        applyReplacement(in: targetRange, with: singleLine)
    }

    package func deleteBackward() {
        guard !isDisabled else { return }
        if let rawMarked = markedRangeValue {
            let marked = clampedRange(rawMarked)
            if marked.length > 0 {
                let ns = bufferText as NSString
                let sel = clampedRange(selectionRange)
                let markedEnd = marked.location + marked.length
                let deleteRange: NSRange?
                if sel.length > 0, sel.location >= marked.location, sel.location + sel.length <= markedEnd {
                    deleteRange = sel
                } else {
                    let deleteAt = max(marked.location, min(sel.location, markedEnd))
                    if deleteAt > marked.location {
                        let seqRange = ns.rangeOfComposedCharacterSequence(at: deleteAt - 1)
                        let clippedStart = max(marked.location, seqRange.location)
                        let clippedLength = max(0, deleteAt - clippedStart)
                        deleteRange = clippedLength > 0 ? NSRange(location: clippedStart, length: clippedLength) : nil
                    } else {
                        deleteRange = nil
                    }
                }
                if let deleteRange, deleteRange.length > 0 {
                    let updated = ns.replacingCharacters(in: deleteRange, with: "")
                    let newMarkedLen = marked.length - deleteRange.length
                    if newMarkedLen == 0 {
                        bufferText = updated
                        markedRangeValue = nil
                        selectionRange = NSRange(location: marked.location, length: 0)
                        emitTextEdit(.mark(field.field, text: "", selectionStart: 0, selectionEnd: 0))
                    } else {
                        let markedSlice = (updated as NSString).substring(
                            with: NSRange(location: marked.location, length: newMarkedLen)
                        )
                        let relCaret = deleteRange.location - marked.location
                        bufferText = updated
                        markedRangeValue = NSRange(location: marked.location, length: newMarkedLen)
                        selectionRange = NSRange(location: deleteRange.location, length: 0)
                        emitTextEdit(.mark(
                            field.field,
                            text: markedSlice,
                            selectionStart: UInt32(relCaret),
                            selectionEnd: UInt32(relCaret)
                        ))
                    }
                    updateAccessibilityProperties()
                    return
                }
            }
        }

        let current = clampedRange(selectionRange)
        let deleteRange: NSRange
        if current.length > 0 {
            deleteRange = current
        } else if current.location > 0 {
            let ns = bufferText as NSString
            deleteRange = ns.rangeOfComposedCharacterSequence(at: current.location - 1)
        } else {
            return
        }
        applyReplacement(in: deleteRange, with: "")
    }

    // MARK: UITextInput Editing

    package func text(in range: UITextRange) -> String? {
        guard let nsRange = nsRange(from: range) else { return nil }
        return (bufferText as NSString).substring(with: nsRange)
    }

    package func replace(_ range: UITextRange, withText text: String) {
        guard !isDisabled, let nsRange = nsRange(from: range) else { return }
        let singleLine = Self.stripLineBreaks(text)
        markedRangeValue = nil
        applyReplacement(in: nsRange, with: singleLine)
    }

    package var selectedTextRange: UITextRange? {
        get {
            NuxMachineTextRange(range: clampedRange(selectionRange))
        }
        set {
            guard let newValue, let next = nsRange(from: newValue) else { return }
            guard next != selectionRange else { return }
            selectionRange = next
            emitTextEdit(.select(
                field.field,
                start: UInt32(next.location),
                end: UInt32(next.location + next.length)
            ))
        }
    }

    package var markedTextRange: UITextRange? {
        markedRangeValue.map { NuxMachineTextRange(range: clampedRange($0)) }
    }

    package func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        guard !isDisabled else { return }
        let text = Self.stripLineBreaks(markedText ?? "")
        let textLen = (text as NSString).length
        let ns = bufferText as NSString

        let markedLocation: Int
        if let existing = markedRangeValue {
            let clamped = clampedRange(existing)
            bufferText = ns.replacingCharacters(in: clamped, with: text)
            markedLocation = clamped.location
        } else {
            compositionBaseLength = ns.length
            let clamped = clampedRange(selectionRange)
            bufferText = ns.replacingCharacters(in: clamped, with: text)
            markedLocation = clamped.location
        }

        let selStart = min(max(0, selectedRange.location), textLen)
        let selLength = min(max(0, selectedRange.length), textLen - selStart)
        let selEnd = selStart + selLength
        markedRangeValue = textLen > 0 ? NSRange(location: markedLocation, length: textLen) : nil
        selectionRange = NSRange(location: markedLocation + selStart, length: selLength)

        emitTextEdit(.mark(
            field.field,
            text: text,
            selectionStart: UInt32(selStart),
            selectionEnd: UInt32(selEnd)
        ))
        updateAccessibilityProperties()
    }

    package func unmarkText() {
        guard let marked = markedRangeValue else { return }
        let clamped = clampedRange(marked)
        markedRangeValue = nil
        emitTextEdit(.commit(field.field))
        cutCommittedCompositionLocally(clamped)
        compositionBaseLength = (bufferText as NSString).length
        updateAccessibilityProperties()
    }

    /// Cancel an active IME composition and remove its marked text.
    package func cancelComposition() {
        guard let marked = markedRangeValue else { return }
        let clamped = clampedRange(marked)
        withTextAndSelectionChangeNotification {
            markedRangeValue = nil
            let ns = bufferText as NSString
            bufferText = ns.replacingCharacters(in: clamped, with: "")
            selectionRange = NSRange(location: clamped.location, length: 0)
            emitTextEdit(.cancel(field.field))
            updateAccessibilityProperties()
        }
    }

    private func applyReplacement(in range: NSRange, with rawText: String) {
        let clamped = clampedRange(range)
        let ns = bufferText as NSString
        let oldLen = ns.length
        let kept: String
        let limit = Int(maxCharacters)
        if limit > 0, markedRangeValue == nil {
            let nextLen = oldLen - clamped.length + (rawText as NSString).length
            if nextLen > limit && nextLen > oldLen {
                let room = max(0, limit - (oldLen - clamped.length))
                kept = NuxMachineIslandField.prefix(of: rawText, fitting: room)
                if kept.isEmpty && clamped.length == 0 {
                    return
                }
            } else {
                kept = rawText
            }
        } else {
            kept = rawText
        }

        bufferText = ns.replacingCharacters(in: clamped, with: kept)
        let newCaret = clamped.location + (kept as NSString).length
        selectionRange = NSRange(location: newCaret, length: 0)
        compositionBaseLength = (bufferText as NSString).length

        emitTextEdit(.replace(
            field.field,
            start: UInt32(clamped.location),
            end: UInt32(clamped.location + clamped.length),
            text: kept
        ))
        updateAccessibilityProperties()
    }

    /// Mirrors the engine's `Commit` max-character trim locally without
    /// emitting a redundant `.replace`.
    private func cutCommittedCompositionLocally(_ committed: NSRange) {
        let limit = Int(maxCharacters)
        let ns = bufferText as NSString
        let outside = ns.length - committed.length
        guard limit > 0, ns.length > limit, ns.length > compositionBaseLength, outside >= 0 else { return }
        let slice = ns.substring(with: committed)
        let kept = NuxMachineIslandField.prefix(of: slice, fitting: max(0, limit - outside))
        let keptLen = (kept as NSString).length
        guard keptLen < committed.length else { return }
        let cutStart = committed.location + keptLen
        let cutEnd = committed.location + committed.length
        bufferText = ns.replacingCharacters(in: NSRange(location: cutStart, length: cutEnd - cutStart), with: "")
        selectionRange = NSRange(location: cutStart, length: 0)
    }

    // MARK: UITextInput Positions & Ranges

    package var beginningOfDocument: UITextPosition {
        NuxMachineTextPosition(offset: 0)
    }

    package var endOfDocument: UITextPosition {
        NuxMachineTextPosition(offset: utf16Length)
    }

    package func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let from = (fromPosition as? NuxMachineTextPosition)?.offset,
              let to = (toPosition as? NuxMachineTextPosition)?.offset else { return nil }
        let low = min(max(0, min(from, to)), utf16Length)
        let high = min(max(low, max(from, to)), utf16Length)
        return NuxMachineTextRange(range: NSRange(location: low, length: high - low))
    }

    package func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let base = (position as? NuxMachineTextPosition)?.offset else { return nil }
        let (target, overflow) = base.addingReportingOverflow(offset)
        guard !overflow, target >= 0, target <= utf16Length else { return nil }
        return NuxMachineTextPosition(offset: target)
    }

    package func position(
        from position: UITextPosition,
        in direction: UITextLayoutDirection,
        offset: Int
    ) -> UITextPosition? {
        switch direction {
        case .right, .down:
            return self.position(from: position, offset: offset)
        case .left, .up:
            let (negated, overflow) = 0.subtractingReportingOverflow(offset)
            guard !overflow else { return nil }
            return self.position(from: position, offset: negated)
        @unknown default:
            return nil
        }
    }

    package func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        let a = (position as? NuxMachineTextPosition)?.offset ?? 0
        let b = (other as? NuxMachineTextPosition)?.offset ?? 0
        if a < b { return .orderedAscending }
        if a > b { return .orderedDescending }
        return .orderedSame
    }

    package func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        let a = (from as? NuxMachineTextPosition)?.offset ?? 0
        let b = (toPosition as? NuxMachineTextPosition)?.offset ?? 0
        return b - a
    }

    package func position(
        within range: UITextRange,
        farthestIn direction: UITextLayoutDirection
    ) -> UITextPosition? {
        guard let nsRange = nsRange(from: range) else { return nil }
        switch direction {
        case .left, .up:
            return NuxMachineTextPosition(offset: nsRange.location)
        case .right, .down:
            return NuxMachineTextPosition(offset: nsRange.location + nsRange.length)
        @unknown default:
            return NuxMachineTextPosition(offset: nsRange.location)
        }
    }

    package func characterRange(
        byExtending position: UITextPosition,
        in direction: UITextLayoutDirection
    ) -> UITextRange? {
        guard let offset = (position as? NuxMachineTextPosition)?.offset else { return nil }
        let clamped = min(max(0, offset), utf16Length)
        switch direction {
        case .left, .up:
            return NuxMachineTextRange(range: NSRange(location: 0, length: clamped))
        case .right, .down:
            return NuxMachineTextRange(range: NSRange(location: clamped, length: utf16Length - clamped))
        @unknown default:
            return NuxMachineTextRange(range: NSRange(location: clamped, length: 0))
        }
    }

    package func baseWritingDirection(
        for position: UITextPosition,
        in direction: UITextStorageDirection
    ) -> NSWritingDirection {
        .natural
    }

    package func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    // MARK: UITextInput Geometry

    package func caretRect(for position: UITextPosition) -> CGRect {
        let offset = min(max(0, (position as? NuxMachineTextPosition)?.offset ?? 0), utf16Length)
        if let world = geometryProvider?.caretRect(UInt32(offset)) {
            let local = world.rect.applying(worldToLocalTransform)
            if local.width.isFinite, local.height.isFinite, local.origin.x.isFinite, local.origin.y.isFinite {
                return CGRect(
                    x: local.origin.x,
                    y: local.origin.y,
                    width: max(2, local.width),
                    height: max(1, local.height)
                )
            }
        }
        let content = bounds.inset(by: contentInset)
        let lineHeight = max(1, min(content.height, CGFloat(latestLook?.fontSize ?? 17) * 1.2))
        let y = content.minY + max(0, (content.height - lineHeight) / 2)
        return CGRect(x: content.minX, y: y, width: 2, height: lineHeight)
    }

    package func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        guard let nsRange = nsRange(from: range), nsRange.length > 0 else { return [] }
        let start = UInt32(nsRange.location)
        let end = UInt32(nsRange.location + nsRange.length)
        guard let rects = geometryProvider?.selectionRects(start, end), !rects.isEmpty else {
            return []
        }
        let toLocal = worldToLocalTransform
        return rects.map { item in
            let local = item.rect.applying(toLocal)
            return NuxMachineTextSelectionRect(
                rect: local,
                writingDirection: item.isRightToLeft ? .rightToLeft : .leftToRight,
                containsStart: item.containsStart,
                containsEnd: item.containsEnd
            )
        }
    }

    package func firstRect(for range: UITextRange) -> CGRect {
        if let first = selectionRects(for: range).first {
            return first.rect
        }
        return caretRect(for: range.start)
    }

    package func closestPosition(to point: CGPoint) -> UITextPosition? {
        let worldPoint = point.applying(localToWorldTransform)
        if let offset = geometryProvider?.offsetAt(worldPoint) {
            return NuxMachineTextPosition(offset: min(Int(offset), utf16Length))
        }
        let content = bounds.inset(by: contentInset)
        return NuxMachineTextPosition(offset: point.x <= content.minX ? 0 : utf16Length)
    }

    package func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        guard let nsRange = nsRange(from: range) else { return closestPosition(to: point) }
        let base = (closestPosition(to: point) as? NuxMachineTextPosition)?.offset ?? nsRange.location
        let clamped = min(max(nsRange.location, base), nsRange.location + nsRange.length)
        return NuxMachineTextPosition(offset: clamped)
    }

    package func characterRange(at point: CGPoint) -> UITextRange? {
        guard let pos = closestPosition(to: point) as? NuxMachineTextPosition else { return nil }
        if pos.offset < utf16Length {
            let seq = (bufferText as NSString).rangeOfComposedCharacterSequence(at: pos.offset)
            return NuxMachineTextRange(range: seq)
        }
        return NuxMachineTextRange(range: NSRange(location: pos.offset, length: 0))
    }

    // MARK: Edit Menu & Password Redaction

    /// Clipboard read/write hooks (defaulting to `UIPasteboard.general`) so
    /// unhosted logic-test bundles can verify clipboard behavior deterministically.
    package var readPasteboard: @MainActor () -> String? = { UIPasteboard.general.string }
    package var writePasteboard: @MainActor (String) -> Void = { UIPasteboard.general.string = $0 }
    package var hasPasteboardStrings: @MainActor () -> Bool = { UIPasteboard.general.hasStrings }

    override package func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(copy(_:)) || action == #selector(cut(_:)) {
            guard !isObscured, selectionRange.length > 0 else { return false }
            return action == #selector(copy(_:)) || !isDisabled
        }
        if action == #selector(paste(_:)) {
            return !isDisabled && hasPasteboardStrings()
        }
        if action == #selector(select(_:)) {
            return !isObscured && hasText && selectionRange.length == 0
        }
        if action == #selector(selectAll(_:)) {
            return hasText && selectionRange.length < utf16Length
        }
        return false
    }

    override package func copy(_ sender: Any?) {
        guard !isObscured else { return }
        let range = clampedRange(selectionRange)
        guard range.length > 0 else { return }
        writePasteboard((bufferText as NSString).substring(with: range))
    }

    override package func cut(_ sender: Any?) {
        guard !isObscured, !isDisabled else { return }
        let range = clampedRange(selectionRange)
        guard range.length > 0 else { return }
        writePasteboard((bufferText as NSString).substring(with: range))
        withTextAndSelectionChangeNotification {
            applyReplacement(in: range, with: "")
        }
    }

    override package func paste(_ sender: Any?) {
        guard !isDisabled, let pasted = readPasteboard(), !pasted.isEmpty else { return }
        withTextAndSelectionChangeNotification {
            insertText(pasted)
        }
    }

    override package func select(_ sender: Any?) {
        guard !isObscured, hasText else { return }
        let pos = NuxMachineTextPosition(offset: clampedRange(selectionRange).location)
        if let word = tokenizer.rangeEnclosingPosition(pos, with: .word, inDirection: .storage(.forward))
            ?? tokenizer.rangeEnclosingPosition(pos, with: .word, inDirection: .storage(.backward)),
           !word.isEmpty {
            setSelectedTextRangeNotifyingDelegate(word)
        } else {
            selectAll(sender)
        }
    }

    override package func selectAll(_ sender: Any?) {
        guard hasText else { return }
        setSelectedTextRangeNotifyingDelegate(
            NuxMachineTextRange(range: NSRange(location: 0, length: utf16Length))
        )
    }

    // MARK: Accessibility (VoiceOver)

    package func read(
        as node: NuxieNativeSemanticNode?,
        focused: ExperienceSemanticAccessibilityElement.Focused?,
        scroll: ExperienceSemanticAccessibilityElement.Scroll?
    ) {
        readerNode = node
        readerFocused = node == nil ? nil : focused
        readerScrolled = node == nil ? nil : scroll
        updateAccessibilityProperties()
    }

    override package func accessibilityActivate() -> Bool {
        guard !isFirstResponder, !isDisabled,
              ExperienceSemanticAccessibilityElement.allowsAccessibilityAction(in: self)
        else { return false }
        return becomeFirstResponder()
    }

    override package func accessibilityElementDidBecomeFocused() {
        super.accessibilityElementDidBecomeFocused()
        ExperienceSemanticAccessibilityElement.readerFocus(
            true, on: readerNode,
            read: ExperienceSemanticAccessibilityElement.isRead(readerNode),
            in: self, focused: readerFocused
        )
    }

    override package func accessibilityElementDidLoseFocus() {
        super.accessibilityElementDidLoseFocus()
        ExperienceSemanticAccessibilityElement.readerFocus(
            false, on: readerNode,
            read: ExperienceSemanticAccessibilityElement.isRead(readerNode),
            in: self, focused: readerFocused
        )
    }

    override package func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        ExperienceSemanticAccessibilityElement.readerScroll(
            direction, on: readerNode,
            read: ExperienceSemanticAccessibilityElement.isRead(readerNode),
            in: self, scroll: readerScrolled
        )
    }

    private func updateAccessibilityProperties() {
        var traits: UIAccessibilityTraits = []
        if isDisabled {
            traits.insert(.notEnabled)
        }
        if field.kind == .search {
            traits.insert(.searchField)
        }
        accessibilityTraits = traits
        if let label = readerNode?.label, !label.isEmpty {
            accessibilityLabel = label
        } else if let placeholder = appliedPlaceholder, !placeholder.isEmpty {
            accessibilityLabel = placeholder
        } else {
            accessibilityLabel = nil
        }
        // Password text is never exposed to VoiceOver.
        accessibilityValue = isObscured ? nil : (bufferText.isEmpty ? nil : bufferText)
    }

    // MARK: Helpers

    private var utf16Length: Int {
        (bufferText as NSString).length
    }

    private func clampedRange(_ range: NSRange) -> NSRange {
        let total = utf16Length
        let start = min(max(0, range.location), total)
        let length = min(max(0, range.length), total - start)
        return NSRange(location: start, length: length)
    }

    private func nsRange(from range: UITextRange) -> NSRange? {
        guard let start = (range.start as? NuxMachineTextPosition)?.offset,
              let end = (range.end as? NuxMachineTextPosition)?.offset else { return nil }
        let low = min(max(0, min(start, end)), utf16Length)
        let high = min(max(low, max(start, end)), utf16Length)
        return NSRange(location: low, length: high - low)
    }

    private var localToWorldTransform: CGAffineTransform {
        guard let frame = latestFrame else { return .identity }
        return CGAffineTransform(translationX: frame.frame.minX, y: frame.frame.minY)
            .concatenating(frame.worldTransform)
    }

    private var worldToLocalTransform: CGAffineTransform {
        let t = localToWorldTransform
        let det = t.a * t.d - t.b * t.c
        guard det.isFinite, det != 0 else { return .identity }
        return t.inverted()
    }

    private func setSelectedTextRangeNotifyingDelegate(_ range: UITextRange) {
        guard let next = nsRange(from: range), next != selectionRange else { return }
        inputDelegate?.selectionWillChange(self)
        selectedTextRange = range
        inputDelegate?.selectionDidChange(self)
    }

    private func withTextAndSelectionChangeNotification(_ body: () -> Void) {
        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        body()
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)
    }

    private func emitTextEdit(_ edit: NuxieNativeTextEdit) {
        if onTextEdit(edit) {
            pendingEdits += 1
        }
    }

    private static func stripLineBreaks(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
    }

    private static func sameUTF16(_ a: String, _ b: String) -> Bool {
        a.utf16.elementsEqual(b.utf16)
    }
}
#endif
