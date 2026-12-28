#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import CoreGraphics
import CoreText
import NuxEngine
import UIKit

/// One face of the compiled records, made from its bytes once, when the
/// presentation's player opens, and held with that presentation: a field
/// that draws with the face takes it from there. A `CGFont` never changes
/// once made, so it may be read from any thread.
package struct NuxMachineFace: @unchecked Sendable {
    package let font: CGFont

    /// The face the font file `bytes` holds, or none when they hold none.
    package init?(_ bytes: Data) {
        guard let provider = CGDataProvider(data: bytes as CFData), let font = CGFont(provider) else { return nil }
        self.font = font
    }

    package init(_ font: CGFont) {
        self.font = font
    }
}

/// The platform's text field over one `input` island. It draws its own
/// text in the input's look: the engine's copy is hidden while the app
/// places fields.
///
/// What the person types goes to the Experience as the field's whole text,
/// one edit at a time and in order with every other field's and with the
/// loop's frames: each edit is a delivery that takes its place in the
/// loop's lane as the person makes it ([`NuxMachineDelivery.post(atLeast:_:then:)`])
/// and reaches the Experience there ([`call`]). What the Experience holds
/// comes back with each frame ([`write(_:)`]).
@MainActor
package final class NuxMachineIslandField: UITextField, UITextFieldDelegate, NuxMachineEditableFieldView {
    /// The island the field stands over, as the last frame read it.
    package private(set) var island: NuxMachineIsland
    package var box: NuxieNativeSceneObject { island.box }
    package var isEnabledForFocus: Bool { isEnabled }
    package var isObscuredField: Bool { isSecureTextEntry }

    /// Told when the person begins editing in the field (true) and when
    /// the editing ends (false).
    package var onEditing: (@MainActor (Bool) -> Void)?

    /// How an edit reaches the Experience: the edit, the engine's text
    /// input it is for, and the delivery's moment. It runs in the lane, in
    /// the edit's place, between the owner's two halves.
    private let call: @MainActor (NuxMachineControl, NuxieNativeSceneObject, Int64) async -> Void
    /// The loop's deliveries: its lane, where every field's edits and the
    /// loop's frames take their places in the order they are made, its
    /// clock and its owner's halves.
    private let delivery: NuxMachineDelivery
    /// How many of the person's edits in this field have not reached the
    /// Experience yet: counted when the edit takes its place in the lane,
    /// and no longer once its delivery there has run.
    package private(set) var editsWaiting = 0
    /// The last text sent to the Experience.
    private var lastSent: String?
    /// How long the text last left with nothing marked is, in UTF-16 code
    /// units: what a composition starts from.
    private var settledLength = 0
    /// The composition running now, if one is.
    private var composition: Composition?
    /// A write from the Experience that arrived while text was marked,
    /// applied when the composition ends.
    package private(set) var held: String?
    /// The semantic node the field stands for in the screen reader's
    /// reading order, and where the reader's focus and scroll gestures on
    /// it go: the Screen's, as for any element of its ([`read(as:focused:scroll:)`]).
    private var readerNode: NuxieNativeSemanticNode?
    private var readerFocused: ExperienceSemanticAccessibilityElement.Focused?
    private var readerScrolled: ExperienceSemanticAccessibilityElement.Scroll?
    /// The limit, in UTF-16 code units, or 0 for none.
    private var maxCharacters: UInt32 = 0
    /// What the field last took from the look, so an unchanged frame
    /// changes nothing.
    private var applied: Style?
    /// How far the input's content sits inside its box, its padding and
    /// borders: the field is placed on the whole box, and its text and
    /// its editing keep to the content
    /// ([`NuxMachineIslandsView.place(_:)`]). The placeholder is not
    /// inset again: UIKit places it from the text's rect.
    package var contentInset: UIEdgeInsets = .zero {
        didSet { if contentInset != oldValue { setNeedsLayout() } }
    }

    /// A composition while it runs, in UTF-16 code units: how long the text
    /// was when it began, and how much of the text lies before and after
    /// the marked text, as the last change with text marked measured it
    /// from `markedTextRange`. The input method changes only the marked
    /// text, so at the commit the committed run is what lies between.
    private struct Composition {
        let from: Int
        let before: Int
        let after: Int
    }

    /// The parts of a look, a placeholder and a kind the field shows.
    private struct Style: Equatable {
        let fontAsset: UInt32
        let fontSize: Float
        let hasWeight: Bool
        let weight: Float
        let letterSpacing: Float
        let color: UInt32
        let hasPlaceholder: Bool
        let placeholderColor: UInt32
        let align: UInt32
        let obscured: Bool
        let disabled: Bool
        let placeholder: String?
        let kind: NuxMachineFieldKind
        let hasFace: Bool
    }

    /// A field over `island`, whose edits go to `call`, each a delivery of
    /// `delivery`'s.
    package init(island: NuxMachineIsland, delivery: NuxMachineDelivery,
                 call: @escaping @MainActor (NuxMachineControl, NuxieNativeSceneObject, Int64) async -> Void) {
        self.island = island
        self.delivery = delivery
        self.call = call
        super.init(frame: .zero)
        delegate = self
        borderStyle = .none
        backgroundColor = .clear
        addTarget(self, action: #selector(editingChanged), for: .editingChanged)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Take the island as the frame read it now.
    package func follow(_ island: NuxMachineIsland) {
        if self.island != island { self.island = island }
    }

    // MARK: The box

    override package func textRect(forBounds bounds: CGRect) -> CGRect {
        super.textRect(forBounds: bounds.inset(by: contentInset))
    }

    override package func editingRect(forBounds bounds: CGRect) -> CGRect {
        super.editingRect(forBounds: bounds.inset(by: contentInset))
    }

    /// A drag on the field never pans the page around it: a pan that is
    /// not on the field or a view inside it, the sheet's swipe among them,
    /// may not begin from it. UIKit's own answer is yes for every pan. The
    /// swipe back from the edge, and every other recognizer, are answered
    /// as UIKit would. Only a focused field is ever the hit view
    /// ([`NuxMachineIslandsView.hitTest(_:with:)`]), so this holds while
    /// it is focused.
    override package func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UIPanGestureRecognizer, !(gestureRecognizer is UIScreenEdgePanGestureRecognizer),
           let view = gestureRecognizer.view, !view.isDescendant(of: self) {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    // MARK: Focus

    /// Whether the fields of the presentation this field's island belongs
    /// to may hold the focus, as the last frame read it
    /// ([`NuxMachineIslandRead.focus`]). Until a frame says, it may.
    package private(set) var presentationFocus: NuxMachineFieldFocus = .open
    /// Last declarative `focus=<boolean>` value seen from the plan.
    private var lastDesiredFocus: Bool?
    /// Whether a rising `focus=true` edge is still waiting for presentation
    /// transitions/attachment/layout to allow focus acquisition.
    package private(set) var hasPendingDeclarativeFocus = false
    /// Suppresses dispatching `.blur` during programmatic `focus=false` or
    /// host cover/unmount resignation.
    private var suppressBlurEvent = false

    /// The field takes the focus only while its presentation's fields may
    /// ([`presentationFocus`]): never while a step plays inside its page.
    /// Every way it takes the focus reads this: a focusing tap
    /// ([`focus(at:)`]), the keyboard coming back once a cover goes or a
    /// row over its page has left, the screen reader's activation. Once a
    /// row covers its presentation or its row leaves, the field is gone.
    override package var canBecomeFirstResponder: Bool {
        presentationFocus == .open && super.canBecomeFirstResponder
    }

    /// Text fields are focus-gated so drags over an unfocused field scroll the page.
    package var requiresFirstResponderForHitTest: Bool { true }

    /// Apply the box's content insets inside the placed bounds.
    package func applyContentInset(_ insets: UIEdgeInsets) {
        contentInset = insets
    }

    /// Take what a frame read of whether the field's presentation's fields
    /// may hold the focus.
    package func takeFocusPolicy(_ focus: NuxMachineFieldFocus) {
        take(focus)
    }

    /// Take what a frame read of whether the field's presentation's fields
    /// may hold the focus.
    package func take(_ focus: NuxMachineFieldFocus) {
        presentationFocus = focus
    }

    /// Resign first responder programmatically without emitting a user `.blur`
    /// control event (used for declarative `focus=false`, host covers, and unmount).
    package func resignFirstResponderWithoutBlur() {
        guard isFirstResponder else { return }
        suppressBlurEvent = true
        defer { suppressBlurEvent = false }
        _ = resignFirstResponder()
    }

    /// Phase 1 of declarative focus reconciliation: handle falling (`true -> false`)
    /// and unbound (`nil`) transitions before any rising focus acquisitions run.
    /// Returns `true` if a `true -> false` declarative blur occurred.
    @discardableResult
    package func applyDeclarativeBlur(_ desired: Bool?) -> Bool {
        switch desired {
        case .some(false):
            let wasTrue = lastDesiredFocus == true
            lastDesiredFocus = false
            hasPendingDeclarativeFocus = false
            if wasTrue && isFirstResponder {
                resignFirstResponderWithoutBlur()
            }
            return wasTrue
        case .none:
            lastDesiredFocus = nil
            hasPendingDeclarativeFocus = false
            return false
        case .some(true):
            return false
        }
    }

    /// Phase 2 of declarative focus reconciliation: handle rising (`nil/false -> true`)
    /// transitions after outgoing resignations have settled. Requests blocked by
    /// presentation transitions (`.kept`), detachment, or unreachable/unplaced screens
    /// remain pending until ready. Returns `true` when declarative focus was applied.
    @discardableResult
    package func applyDeclarativeFocusAcquisition(
        _ desired: Bool?,
        coveredByOverlay: Bool = false,
        canAcquireFocus: Bool = true,
        beforeBecomingFirstResponder: (() -> Void)? = nil
    ) -> Bool {
        guard desired == true else { return false }
        if lastDesiredFocus != true {
            lastDesiredFocus = true
            hasPendingDeclarativeFocus = true
        }
        guard hasPendingDeclarativeFocus else { return false }
        guard window != nil && presentationFocus == .open && canAcquireFocus else {
            return false
        }
        hasPendingDeclarativeFocus = false
        guard isEnabled && !coveredByOverlay else { return false }
        if !isFirstResponder {
            beforeBecomingFirstResponder?()
            _ = becomeFirstResponder()
        }
        return isFirstResponder
    }

    /// Synchronize UIKit first responder with declarative `focus=<boolean>` in one call:
    /// - `nil/false -> true`: focuses the field when attached, enabled,
    ///   uncovered by overlays, reachable/placed, and allowed by `presentationFocus`.
    /// - `true -> false`: resigns first responder without emitting `.blur`.
    package func applyDeclarativeFocus(
        _ desired: Bool?,
        coveredByOverlay: Bool = false,
        canAcquireFocus: Bool = true
    ) {
        _ = applyDeclarativeBlur(desired)
        _ = applyDeclarativeFocusAcquisition(
            desired,
            coveredByOverlay: coveredByOverlay,
            canAcquireFocus: canAcquireFocus
        )
    }

    /// A focusing tap at `point`, in the field's space: the field takes the
    /// keyboard, and either selects the word under `point` (`selectWord: true`,
    /// for a double-tap on an unfocused field) or places the caret at the nearer
    /// edge of the word under the tap ([`caretOffset(at:)`]).
    package func focus(at point: CGPoint, selectWord: Bool = false) {
        guard becomeFirstResponder() else { return }
        if selectWord, let word = wordRange(at: point) {
            selectedTextRange = word
        } else {
            moveCaret(to: caretOffset(at: point))
        }
    }

    /// Select the word under `point` in the field's space while focused, or
    /// place the caret at [`caretOffset(at:)`] when no word encloses `point`.
    @discardableResult
    package func selectWord(at point: CGPoint) -> Bool {
        guard isFirstResponder else { return false }
        if let word = wordRange(at: point) {
            selectedTextRange = word
            return true
        }
        moveCaret(to: caretOffset(at: point))
        return false
    }

    /// The range of the word enclosing `point` in the field's space, or `nil`
    /// when the field is obscured, empty, or `point` does not land on a word
    /// (for example on whitespace or past the text's end).
    package func wordRange(at point: CGPoint) -> UITextRange? {
        guard !isSecureTextEntry else { return nil }
        guard let closest = closestPosition(to: point) else { return nil }
        let word = tokenizer.rangeEnclosingPosition(closest, with: .word, inDirection: .storage(.forward))
            ?? tokenizer.rangeEnclosingPosition(closest, with: .word, inDirection: .storage(.backward))
        guard let word, !word.isEmpty else { return nil }
        let startRect = caretRect(for: word.start)
        let endRect = caretRect(for: word.end)
        if !startRect.isNull, !endRect.isNull {
            let lowX = min(startRect.midX, endRect.midX)
            let highX = max(startRect.midX, endRect.midX)
            if highX > lowX, point.x < lowX - 4 || point.x > highX + 4 {
                return nil
            }
        }
        return word
    }

    /// Where a focusing tap at `point` puts the caret, in UTF-16 code
    /// units: the nearer end of the word the field's own tokenizer finds at
    /// the closest position to the tap, measured between the caret's places
    /// at the word's two ends. With no word there, the closest position
    /// itself: past the text's end, its end.
    package func caretOffset(at point: CGPoint) -> Int {
        guard let closest = closestPosition(to: point) else { return offset(from: beginningOfDocument, to: endOfDocument) }
        let word = tokenizer.rangeEnclosingPosition(closest, with: .word, inDirection: .storage(.forward))
            ?? tokenizer.rangeEnclosingPosition(closest, with: .word, inDirection: .storage(.backward))
        guard let word else { return offset(from: beginningOfDocument, to: closest) }
        let start = abs(caretRect(for: word.start).midX - point.x)
        let end = abs(caretRect(for: word.end).midX - point.x)
        return offset(from: beginningOfDocument, to: start <= end ? word.start : word.end)
    }

    /// The screen reader's activation focuses a field that is not focused
    /// and takes focus, on a Screen that may take the reader's actions;
    /// UIKit's own answer does nothing ([`ExperienceSemanticAccessibilityElement.allowsAccessibilityAction(in:)`]).
    override package func accessibilityActivate() -> Bool {
        guard !isFirstResponder, isEnabled, ExperienceSemanticAccessibilityElement.allowsAccessibilityAction(in: self)
        else { return false }
        return becomeFirstResponder()
    }

    // MARK: The look

    /// Show `look`, `placeholder` and `kind`: the face the file draws with
    /// (`face`, when the look names one), the size, the letter spacing, the
    /// alignment, the colors, whether it is secure and whether it takes
    /// focus, and the keyboard for its kind ([`keyboard(for:)`]).
    package func apply(look: NuxieNativeTextFieldLook, placeholder: String?, kind: NuxMachineFieldKind,
                       face: CGFont?) {
        maxCharacters = look.maxCharacters
        let style = Style(
            fontAsset: look.fontAsset, fontSize: look.fontSize, hasWeight: look.hasWeight, weight: look.weight,
            letterSpacing: look.letterSpacing, color: look.color, hasPlaceholder: look.hasPlaceholder,
            placeholderColor: look.placeholderColor, align: look.align, obscured: look.obscured,
            disabled: look.disabled, placeholder: placeholder, kind: kind, hasFace: face != nil)
        guard style != applied else { return }
        let kindChanged = applied?.kind != kind
        applied = style
        let font = Self.font(look, face: look.fontAsset != UInt32.max ? face : nil)
        self.font = font
        // The caret and selection take the input's text color.
        let color = Self.color(look.color)
        textColor = color
        tintColor = color
        defaultTextAttributes[.kern] = NSNumber(value: Double(look.letterSpacing))
        switch look.align {
        case 1: textAlignment = .right
        case 2: textAlignment = .center
        default: textAlignment = .left
        }
        if look.hasPlaceholder, let placeholder {
            attributedPlaceholder = NSAttributedString(string: placeholder, attributes: [
                .foregroundColor: Self.color(look.placeholderColor), .font: font,
                .kern: NSNumber(value: Double(look.letterSpacing)),
            ])
        } else {
            attributedPlaceholder = nil
        }
        isSecureTextEntry = look.obscured
        isEnabled = !look.disabled
        if kindChanged { keyboard(for: kind) }
    }

    /// The font a look draws with: the file's face at the look's size, with
    /// its weight on the `wght` axis when the look names one; otherwise the
    /// system font at that size.
    private static func font(_ look: NuxieNativeTextFieldLook, face: CGFont?) -> UIFont {
        let size = CGFloat(look.fontSize)
        guard let face else { return UIFont.systemFont(ofSize: size) }
        var attributes: CTFontDescriptor?
        if look.hasWeight {
            let wght: UInt32 = 0x7767_6874
            let variation: [NSNumber: NSNumber] = [NSNumber(value: wght): NSNumber(value: look.weight)]
            attributes = CTFontDescriptorCreateWithAttributes(
                [kCTFontVariationAttribute as String: variation] as CFDictionary)
        }
        return CTFontCreateWithGraphicsFont(face, size, nil, attributes) as UIFont
    }

    /// An ARGB color as UIKit takes it.
    package static func color(_ argb: UInt32) -> UIColor {
        UIColor(red: CGFloat((argb >> 16) & 0xff) / 255, green: CGFloat((argb >> 8) & 0xff) / 255,
                blue: CGFloat(argb & 0xff) / 255, alpha: CGFloat(argb >> 24) / 255)
    }

    /// Keyboard traits for an input `kind`, shared with [`NuxMachineDrawnField`].
    package struct KeyboardConfig {
        package let keyboardType: UIKeyboardType
        package let autocapitalizationType: UITextAutocapitalizationType
        package let autocorrectionType: UITextAutocorrectionType
        package let textContentType: UITextContentType?
        package let returnKeyType: UIReturnKeyType
        package let needsDoneBar: Bool
    }

    /// Keyboard traits for `kind`: Search for search, Done for the rest,
    /// Done accessory bar for phone/number pads, no autocap/autocorrect for passwords.
    package static func keyboardConfig(for kind: NuxMachineFieldKind) -> KeyboardConfig {
        switch kind {
        case .text:
            return KeyboardConfig(
                keyboardType: .default,
                autocapitalizationType: .sentences,
                autocorrectionType: .default,
                textContentType: nil,
                returnKeyType: .done,
                needsDoneBar: false
            )
        case .email:
            return KeyboardConfig(
                keyboardType: .emailAddress,
                autocapitalizationType: .none,
                autocorrectionType: .no,
                textContentType: nil,
                returnKeyType: .done,
                needsDoneBar: false
            )
        case .password:
            return KeyboardConfig(
                keyboardType: .default,
                autocapitalizationType: .none,
                autocorrectionType: .no,
                textContentType: .password,
                returnKeyType: .done,
                needsDoneBar: false
            )
        case .search:
            return KeyboardConfig(
                keyboardType: .webSearch,
                autocapitalizationType: .sentences,
                autocorrectionType: .default,
                textContentType: nil,
                returnKeyType: .search,
                needsDoneBar: false
            )
        case .tel:
            return KeyboardConfig(
                keyboardType: .phonePad,
                autocapitalizationType: .sentences,
                autocorrectionType: .default,
                textContentType: nil,
                returnKeyType: .done,
                needsDoneBar: true
            )
        case .url:
            return KeyboardConfig(
                keyboardType: .URL,
                autocapitalizationType: .none,
                autocorrectionType: .default,
                textContentType: nil,
                returnKeyType: .done,
                needsDoneBar: false
            )
        case .number:
            return KeyboardConfig(
                keyboardType: .decimalPad,
                autocapitalizationType: .sentences,
                autocorrectionType: .default,
                textContentType: nil,
                returnKeyType: .done,
                needsDoneBar: true
            )
        }
    }

    /// The keyboard for `kind`, and its Return key: Search for a search,
    /// Done for the rest. A phone number and a number have no Return key,
    /// so they get a bar with Done above the keyboard. A password never
    /// capitalizes or corrects, on every iOS version, because this says so.
    private func keyboard(for kind: NuxMachineFieldKind) {
        let config = Self.keyboardConfig(for: kind)
        keyboardType = config.keyboardType
        autocapitalizationType = config.autocapitalizationType
        autocorrectionType = config.autocorrectionType
        textContentType = config.textContentType
        returnKeyType = config.returnKeyType
        inputAccessoryView = config.needsDoneBar ? doneBar() : nil
        if isFirstResponder { reloadInputViews() }
    }

    /// A bar with one Done button, which does what Return does.
    private func doneBar() -> UIToolbar {
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        let done = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.returned()
        })
        done.style = .done
        bar.items = [UIBarButtonItem(systemItem: .flexibleSpace), done]
        bar.sizeToFit()
        return bar
    }

    // MARK: Editing

    /// The limit counts UTF-16 code units, as the Experience counts
    /// `maxlength`. A paste or a commit that would pass it is cut where a
    /// Unicode scalar ends. Nothing is refused while text is being
    /// composed, and nothing the Experience writes is cut.
    ///
    /// A typed or pasted edit is cut here, before UIKit applies it. A
    /// composition's commit never comes here (UIKit commits marked text
    /// through `unmarkText`), so it is cut when its change arrives, the
    /// first change with nothing marked ([`editingChanged`]): only the run
    /// it committed is cut, found from the text outside the marked text
    /// ([`Composition`]), never by comparing the texts.
    package func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange,
                           replacementString string: String) -> Bool {
        guard markedTextRange == nil else { return true }
        let max = Int(maxCharacters)
        guard max > 0 else { return true }
        let current = (text ?? "") as NSString
        let old = current.length
        let next = old - range.length + (string as NSString).length
        if next <= max || next <= old { return true }
        let kept = Self.prefix(of: string, fitting: max - (old - range.length))
        guard !kept.isEmpty else { return false }
        // UIKit sends no change for an edit made here.
        let edited = current.replacingCharacters(in: range, with: kept)
        text = edited
        moveCaret(to: range.location + (kept as NSString).length)
        settledLength = (edited as NSString).length
        send(.change(edited))
        return false
    }

    /// Each change of the field's text, marked text included, goes to the
    /// Experience as the whole text. A write held while text was marked is
    /// applied at the first change with nothing marked, and none is sent
    /// for it; a change while text is still marked drops it, since the
    /// person went on typing. UIKit calls it for each change; checks with
    /// no app to dispatch UIKit's actions call it themselves.
    @objc package func editingChanged() {
        let marked = markedTextRange
        if let value = held {
            held = nil
            if marked == nil {
                composition = nil
                replace(with: value)
                return
            }
        }
        if let marked {
            composition = Composition(from: composition?.from ?? settledLength,
                                      before: offset(from: beginningOfDocument, to: marked.start),
                                      after: offset(from: marked.end, to: endOfDocument))
        } else if let committed = composition {
            composition = nil
            cutCommit(committed)
        }
        let now = text ?? ""
        if marked == nil { settledLength = (now as NSString).length }
        send(.change(now))
    }

    /// `committed` has been committed: the run it committed, between the
    /// text before and after its marked text, is cut past the limit where a
    /// Unicode scalar ends, and the text outside it is kept as it was. A
    /// commit that leaves the text no longer than it was when the
    /// composition began is kept whole, as a typed edit is.
    private func cutCommit(_ committed: Composition) {
        let max = Int(maxCharacters)
        let now = (text ?? "") as NSString
        let outside = committed.before + committed.after
        guard max > 0, now.length > max, now.length > committed.from, now.length >= outside else { return }
        let run = NSRange(location: committed.before, length: now.length - outside)
        let kept = Self.prefix(of: now.substring(with: run), fitting: max - outside)
        text = now.replacingCharacters(in: run, with: kept)
        moveCaret(to: committed.before + (kept as NSString).length)
    }

    /// Return: while text is marked, the input method commits it. Otherwise
    /// the text goes if the Experience was not sent it last, then the
    /// submit, and the keyboard goes down.
    package func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        guard markedTextRange == nil else { return true }
        returned()
        return false
    }

    /// Return or Done, with nothing marked.
    private func returned() {
        guard markedTextRange == nil else { return }
        let now = text ?? ""
        if !Self.same(now, as: lastSent) { send(.change(now)) }
        send(.submit)
        resignFirstResponder()
    }

    package func textFieldDidBeginEditing(_ textField: UITextField) {
        onEditing?(true)
    }

    package func textFieldDidEndEditing(_ textField: UITextField) {
        onEditing?(false)
        if !suppressBlurEvent {
            send(.blur)
        }
    }

    // MARK: The screen reader

    /// Stand for `node` in the screen reader's reading order: the reader's
    /// focus on the field and its scroll gestures go to `focused` and
    /// `scroll`, as they do from any element of the Screen. None, when the
    /// field stands for no node.
    package func read(as node: NuxieNativeSemanticNode?,
                      focused: ExperienceSemanticAccessibilityElement.Focused?,
                      scroll: ExperienceSemanticAccessibilityElement.Scroll?) {
        readerNode = node
        readerFocused = node == nil ? nil : focused
        readerScrolled = node == nil ? nil : scroll
        accessibilityLabel = node?.label
    }

    override package func accessibilityElementDidBecomeFocused() {
        super.accessibilityElementDidBecomeFocused()
        ExperienceSemanticAccessibilityElement.readerFocus(true, on: readerNode,
                                                           read: ExperienceSemanticAccessibilityElement.isRead(readerNode),
                                                           in: self, focused: readerFocused)
    }

    override package func accessibilityElementDidLoseFocus() {
        super.accessibilityElementDidLoseFocus()
        ExperienceSemanticAccessibilityElement.readerFocus(false, on: readerNode,
                                                           read: ExperienceSemanticAccessibilityElement.isRead(readerNode),
                                                           in: self, focused: readerFocused)
    }

    override package func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        ExperienceSemanticAccessibilityElement.readerScroll(direction, on: readerNode,
                                                            read: ExperienceSemanticAccessibilityElement.isRead(readerNode),
                                                            in: self, scroll: readerScrolled)
    }

    // MARK: Writes from the Experience

    /// Take the text the Experience holds for the field, read with a frame.
    /// Nothing changes while an edit of the person's waits for the lane:
    /// frames run in the lane, so this frame never saw that edit. While
    /// text is marked the newest write is the one held, and applied when
    /// the composition ends ([`editingChanged`]); a write of the field's
    /// own text holds nothing, and drops a write held before it. Otherwise
    /// nothing changes when it is the field's text already, and the field
    /// takes any other by the smallest edit, its selection carried, its
    /// undo cleared, and nothing is sent.
    package func write(_ value: String) {
        guard editsWaiting == 0 else { return }
        let current = text ?? ""
        guard markedTextRange == nil else {
            held = Self.same(current, as: value) ? nil : value
            return
        }
        guard !Self.same(current, as: value) else { return }
        replace(with: value)
    }

    /// The field's text replaced with `value`: only what differs between
    /// them changes, the selection is carried across it, and the undo
    /// history goes. The two texts are compared here only to carry the
    /// selection: a write is never cut, so nothing depends on which run
    /// the comparison finds when the text repeats. A commit is cut by the
    /// run the input method marked ([`cutCommit(_:)`]), not by this.
    private func replace(with value: String) {
        let current = text ?? ""
        let (prefix, suffix) = Self.common(current, value)
        let oldLength = (current as NSString).length
        let newLength = (value as NSString).length
        let selection = selectedTextRange.map {
            (offset(from: beginningOfDocument, to: $0.start), offset(from: beginningOfDocument, to: $0.end))
        }
        func carried(_ offset: Int) -> Int {
            if offset <= prefix { return offset }
            if offset >= oldLength - suffix { return offset + newLength - oldLength }
            return newLength - suffix
        }
        text = value
        settledLength = newLength
        if let selection,
           let from = position(from: beginningOfDocument, offset: carried(selection.0)),
           let to = position(from: beginningOfDocument, offset: carried(selection.1)) {
            selectedTextRange = textRange(from: from, to: to)
        }
        undoManager?.removeAllActions()
    }

    // MARK: Sending

    /// Send `edit` in the place it takes in the lane now, as the person
    /// makes it: after everything that took its place before, this field's
    /// edits, every other field's and the loop's frames
    /// ([`NuxMachineDelivery.post(atLeast:_:then:)`]). Each is its own
    /// delivery there; none is merged with another.
    private func send(_ edit: NuxMachineControl) {
        if case .change(let value) = edit { lastSent = value }
        editsWaiting += 1
        let field = island.field
        delivery.post({ [call] now in await call(edit, field, now) }, then: { _ in self.editsWaiting -= 1 })
    }

    /// Returns once everything that took its place in the lane so far, every
    /// field's edits among it, has run. For checks.
    package func editsDelivered() async {
        await delivery.lane.inLane {}
    }

    // MARK: Text

    /// Whether the field's `text` is `value`: the same UTF-16 code units,
    /// as the engine compares strings and the limit counts them. Swift's
    /// `==` takes canonically equivalent text as equal, so "\u{e9}" and
    /// "e\u{301}" would be the same text there; here they are not. No
    /// value is never the field's text.
    private static func same(_ text: String, as value: String?) -> Bool {
        guard let value else { return false }
        return text.utf16.elementsEqual(value.utf16)
    }

    private func moveCaret(to offset: Int) {
        guard let at = position(from: beginningOfDocument, offset: offset) else { return }
        selectedTextRange = textRange(from: at, to: at)
    }

    /// The longest prefix of whole Unicode scalars of `string` that is at
    /// most `room` UTF-16 code units long: empty when none fits.
    package static func prefix(of string: String, fitting room: Int) -> String {
        var units = 0
        var kept = String.UnicodeScalarView()
        for scalar in string.unicodeScalars {
            let size = scalar.utf16.count
            guard units + size <= room else { break }
            units += size
            kept.append(scalar)
        }
        return String(kept)
    }

    /// How many UTF-16 code units `old` and `new` share at their start and
    /// at their end, each counted in whole Unicode scalars, and never
    /// overlapping.
    package static func common(_ old: String, _ new: String) -> (prefix: Int, suffix: Int) {
        let a = Array(old.unicodeScalars)
        let b = Array(new.unicodeScalars)
        var start = 0
        while start < a.count, start < b.count, a[start] == b[start] { start += 1 }
        var end = 0
        while end < a.count - start, end < b.count - start, a[a.count - 1 - end] == b[b.count - 1 - end] { end += 1 }
        let prefix = a[..<start].reduce(0) { $0 + $1.utf16.count }
        let suffix = a[(a.count - end)...].reduce(0) { $0 + $1.utf16.count }
        return (prefix, suffix)
    }
}
#endif
