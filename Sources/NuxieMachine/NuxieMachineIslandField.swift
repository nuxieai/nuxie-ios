#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import CoreText
import NuxieRuntime
import UIKit

/// One face of the compiled records, made from its bytes once, when the
/// presentation's player opens, and held with that presentation: a field
/// that draws with the face takes it from there. A `CGFont` never changes
/// once made, so it may be read from any thread.
package struct NuxieMachineFace: @unchecked Sendable {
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

/// The person's edits from every field a Screen loop drives, on their way
/// to the Experience: one queue, handed on one edit at a time, in the order
/// the person made them, whichever field each came from ([`post(_:)`]).
@MainActor
package final class NuxieMachineEditOutbox {
    /// The edits not yet handed on, oldest first: each the work that hands
    /// it on.
    private var waiting: [@MainActor () async -> Void] = []
    /// The work that hands them on while there are any.
    private var draining: Task<Void, Never>?

    package init() {}

    /// Hand `delivery` on after every edit posted before it, from any
    /// field. The one place the order of edits is kept: a field that
    /// drained its own edits would let another field's edit in between two
    /// of its own while the lane was busy.
    package func post(_ delivery: @escaping @MainActor () async -> Void) {
        waiting.append(delivery)
        guard draining == nil else { return }
        draining = Task { @MainActor in await self.drain() }
    }

    private func drain() async {
        while !waiting.isEmpty {
            await waiting.removeFirst()()
        }
        draining = nil
    }

    /// Returns once every edit posted so far has been handed on. For checks.
    package func delivered() async {
        while let work = draining { await work.value }
    }
}

/// The platform's text field over one `input` island. It draws its own
/// text in the input's look: the engine's copy is hidden while the app
/// places fields.
///
/// What the person types goes to the Experience as the field's whole text,
/// one edit at a time and in order with every other field's, through the
/// loop's outbox ([`NuxieMachineEditOutbox`]) and its lane ([`deliver`]). What the Experience holds comes back with each frame
/// ([`write(_:)`]).
@MainActor
package final class NuxieMachineIslandField: UITextField, UITextFieldDelegate {
    /// The island the field stands over, as the last frame read it.
    package private(set) var island: NuxieMachineIsland

    /// Told when the person begins editing in the field (true) and when
    /// the editing ends (false).
    package var onEditing: (@MainActor (Bool) -> Void)?

    /// How an edit reaches the Experience: the edit and the engine's text
    /// input it is for. The Screen sends it in its loop's lane.
    private let deliver: @MainActor (NuxieMachineControl, NuxieNativeSceneObject) async -> Void
    /// The queue every field of the loop posts its edits to, in the order
    /// they were made.
    private let outbox: NuxieMachineEditOutbox
    /// How many of the person's edits in this field have not reached the
    /// Experience yet: those in the outbox and the one in the lane.
    package private(set) var editsWaiting = 0
    /// The last text sent to the Experience.
    private var lastSent: String?
    /// The text last left with nothing marked: what a composition starts
    /// from.
    private var settled = ""
    /// The text a composition began from, while one runs.
    private var composingFrom: String?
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
        let kind: NuxieMachineFieldKind
        let hasFace: Bool
    }

    /// A field over `island`, whose edits go through `outbox` to
    /// `deliver`.
    package init(island: NuxieMachineIsland, outbox: NuxieMachineEditOutbox,
                 deliver: @escaping @MainActor (NuxieMachineControl, NuxieNativeSceneObject) async -> Void) {
        self.island = island
        self.outbox = outbox
        self.deliver = deliver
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
    package func follow(_ island: NuxieMachineIsland) {
        if self.island != island { self.island = island }
    }

    // MARK: The look

    /// Show `look`, `placeholder` and `kind`: the face the file draws with
    /// (`face`, when the look names one), the size, the letter spacing, the
    /// alignment, the colors, whether it is secure and whether it takes
    /// focus, and the keyboard for its kind ([`keyboard(for:)`]).
    package func apply(look: NuxieNativeTextFieldLook, placeholder: String?, kind: NuxieMachineFieldKind,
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

    /// The keyboard for `kind`, and its Return key: Search for a search,
    /// Done for the rest. A phone number and a number have no Return key,
    /// so they get a bar with Done above the keyboard. A password never
    /// capitalizes or corrects, on every iOS version, because this says so.
    private func keyboard(for kind: NuxieMachineFieldKind) {
        keyboardType = .default
        autocapitalizationType = .sentences
        autocorrectionType = .default
        textContentType = nil
        returnKeyType = .done
        inputAccessoryView = nil
        switch kind {
        case .text:
            break
        case .email:
            keyboardType = .emailAddress
            autocapitalizationType = .none
            autocorrectionType = .no
        case .password:
            autocapitalizationType = .none
            autocorrectionType = .no
            textContentType = .password
        case .search:
            keyboardType = .webSearch
            returnKeyType = .search
        case .tel:
            keyboardType = .phonePad
            inputAccessoryView = doneBar()
        case .url:
            keyboardType = .URL
            autocapitalizationType = .none
        case .number:
            keyboardType = .decimalPad
            inputAccessoryView = doneBar()
        }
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
    /// first change with nothing marked ([`editingChanged`]): only what the
    /// commit added is cut.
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
        settled = edited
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
        let marked = markedTextRange != nil
        if let value = held {
            held = nil
            if !marked {
                composingFrom = nil
                replace(with: value)
                return
            }
        }
        if marked {
            if composingFrom == nil { composingFrom = settled }
        } else if let before = composingFrom {
            composingFrom = nil
            cutCommit(from: before)
        }
        let now = text ?? ""
        if !marked { settled = now }
        send(.change(now))
    }

    /// A composition that began from `before` has been committed: what it
    /// added past the limit is cut where a Unicode scalar ends, and the
    /// rest of the text is kept as it was.
    private func cutCommit(from before: String) {
        let max = Int(maxCharacters)
        let now = text ?? ""
        let nowLength = (now as NSString).length
        guard max > 0, nowLength > max, nowLength > (before as NSString).length else { return }
        let (prefix, suffix) = Self.common(before, now)
        let addedRange = NSRange(location: prefix, length: nowLength - prefix - suffix)
        let added = (now as NSString).substring(with: addedRange)
        let kept = Self.prefix(of: added, fitting: max - (prefix + suffix))
        text = (now as NSString).replacingCharacters(in: addedRange, with: kept)
        moveCaret(to: prefix + (kept as NSString).length)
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
    /// history goes.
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
        settled = value
        if let selection,
           let from = position(from: beginningOfDocument, offset: carried(selection.0)),
           let to = position(from: beginningOfDocument, offset: carried(selection.1)) {
            selectedTextRange = textRange(from: from, to: to)
        }
        undoManager?.removeAllActions()
    }

    // MARK: Sending

    /// Send `edit` after every edit before it, this field's and every other
    /// field's of the loop ([`NuxieMachineEditOutbox.post(_:)`]). Each goes
    /// to the lane on its own; none is merged with another.
    private func send(_ edit: NuxieMachineControl) {
        if case .change(let value) = edit { lastSent = value }
        editsWaiting += 1
        let field = island.field
        outbox.post { [deliver] in
            await deliver(edit, field)
            self.editsWaiting -= 1
        }
    }

    /// Returns once every edit posted so far, by any field of the loop, has
    /// reached the Experience. For checks.
    package func editsDelivered() async {
        await outbox.delivered()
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
