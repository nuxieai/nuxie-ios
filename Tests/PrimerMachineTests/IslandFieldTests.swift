#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit
import XCTest
import PrimerMachine
import NuxieRuntime

/// The platform's field over an island: the look it takes, the limit it
/// keeps, the edits it sends and the writes it takes from the Experience.
///
/// Most checks build the look by hand and hear the edits the field hands
/// its Screen. The ones that say "the door" run `Fixtures/one-input` (one
/// `input` with `maxlength=20`, whose `change` sets `name` and counts
/// `edits`, and whose `submit` counts `sent`) through a Screen in a window,
/// so each edit goes through the loop's lane to the edge.
///
/// With no app, UIKit dispatches no control actions, so a check that types
/// does what UIKit does for a key or a paste: it asks the field's delegate,
/// applies the edit when the delegate allows it, then tells the field its
/// text changed ([`Typing`]).
///
/// Oracle: the field's rules as the build map writes them (S5, S6a, S6b),
/// worked out by hand for each case.
final class IslandFieldTests: XCTestCase {
    // MARK: The look

    /// The caret and the selection take the text's color, and the
    /// placeholder its own, each from ARGB.
    @MainActor
    func test_caret_takes_the_input_text_color() throws {
        let (field, _) = Self.field()
        field.apply(look: Hand.look(color: 0xff33_6699, hasPlaceholder: true, placeholderColor: 0x5533_6699),
                    placeholder: "Name", kind: .text, face: nil)
        Self.assertColor(field.textColor, red: 0x33, green: 0x66, blue: 0x99, alpha: 0xff)
        Self.assertColor(field.tintColor, red: 0x33, green: 0x66, blue: 0x99, alpha: 0xff)
        let placeholder = try XCTUnwrap(field.attributedPlaceholder, "the placeholder is not shown")
        XCTAssertEqual(placeholder.string, "Name")
        let color = placeholder.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
        Self.assertColor(color, red: 0x33, green: 0x66, blue: 0x99, alpha: 0x55)
    }

    @MainActor
    func test_the_look_sets_size_kerning_and_alignment() throws {
        let (field, _) = Self.field()
        field.apply(look: Hand.look(fontSize: 18, letterSpacing: 1.5, align: 2), placeholder: nil, kind: .text,
                    face: nil)
        XCTAssertEqual(try XCTUnwrap(field.font).pointSize, 18, accuracy: 0.001)
        let kern = try XCTUnwrap(field.defaultTextAttributes[.kern] as? NSNumber, "no letter spacing")
        XCTAssertEqual(kern.doubleValue, 1.5, accuracy: 0.001)
        XCTAssertEqual(field.textAlignment, .center)
    }

    /// The face made from `views-font`'s font file draws the field when the
    /// look names the file's first font.
    @MainActor
    func test_a_face_from_the_file_draws_the_field() throws {
        let bytes = try Data(contentsOf: FontFolder.url().appendingPathComponent("assets/brand.ttf"))
        let face = try XCTUnwrap(PrimerMachineFace(bytes), "brand.ttf holds no face")
        let (field, _) = Self.field()
        field.apply(look: Hand.look(fontAsset: 0, fontSize: 20), placeholder: nil, kind: .text, face: face.font)
        let font = try XCTUnwrap(field.font)
        XCTAssertEqual(font.fontName, try XCTUnwrap(face.font.postScriptName) as String)
        XCTAssertEqual(font.pointSize, 20, accuracy: 0.001)
    }

    @MainActor
    func test_password_input_is_secure() {
        let (field, _) = Self.field(kind: .password)
        field.apply(look: Hand.look(obscured: true), placeholder: nil, kind: .password, face: nil)
        XCTAssertTrue(field.isSecureTextEntry)
        XCTAssertEqual(field.textContentType, .password)
    }

    /// A disabled field, in a window, cannot take the keyboard.
    @MainActor
    func test_a_disabled_field_takes_no_focus() {
        let (field, _) = Self.field()
        let window = Self.window(holding: field)
        defer { window.isHidden = true }
        field.apply(look: Hand.look(disabled: true), placeholder: nil, kind: .text, face: nil)
        XCTAssertFalse(field.isEnabled)
        XCTAssertFalse(field.becomeFirstResponder())
    }

    // MARK: The box and the focusing tap

    /// The field is placed on the input's whole box, 280 by 44, and keeps
    /// its text and its editing to the content, inset 12 all round:
    /// (12, 12, 256, 20).
    @MainActor
    func test_the_text_keeps_to_the_content_box() {
        let (field, _) = Self.field()
        field.bounds = CGRect(x: 0, y: 0, width: 280, height: 44)
        field.contentInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        let content = CGRect(x: 12, y: 12, width: 256, height: 20)
        IslandEdgeTests.assertRect(field.textRect(forBounds: field.bounds), content)
        IslandEdgeTests.assertRect(field.editingRect(forBounds: field.bounds), content)
    }

    /// The placeholder starts at the content box and is not padded twice,
    /// and its height is UIKit's line. A 280 by 44 field with padding 12 on
    /// each side, laid out in a window, in the system font at 17, with a
    /// placeholder.
    ///
    /// Derivation: the field insets only `textRect(forBounds:)` and
    /// `editingRect(forBounds:)`: (0, 0, 280, 44) less 12 on each side is
    /// the content box (12, 12, 256, 20). UIKit places the placeholder from
    /// the text's rect, so it starts at the content box's origin, (12, 12),
    /// and is as wide, 256; a second inset would start it at x 24 and make
    /// it 232 wide. Its height is not the box's 20 but the font's line,
    /// `lineHeight`, rounded up to the screen's pixel grid: ceil(lineHeight
    /// x scale) / scale. For the system font at 17 on a 3x screen that is
    /// ceil(20.29 x 3) / 3 = 61 / 3 = 20.33.
    @MainActor
    func test_the_placeholder_starts_at_the_content_box_once_and_is_one_line_tall() {
        let (field, _) = Self.field()
        let window = Self.window(holding: field)
        defer { window.isHidden = true }
        field.frame = CGRect(x: 20, y: 120, width: 280, height: 44)
        field.contentInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        field.attributedPlaceholder = NSAttributedString(string: "Note")
        field.layoutIfNeeded()
        let scale = window.screen.scale
        let line = (UIFont.systemFont(ofSize: 17).lineHeight * scale).rounded(.up) / scale
        IslandEdgeTests.assertRect(field.placeholderRect(forBounds: field.bounds),
                                   CGRect(x: 12, y: 12, width: 256, height: line))
    }

    /// M6. A first tap on a platform field puts the caret at the nearer
    /// edge of the word under it. The field holds "hello world again" in
    /// the system font at 17, 280 by 44 with no inset, tapped at y 22.
    ///
    /// Oracle: the native field's caret, read twice on fresh launches on
    /// iOS 27 (BUILD-23, "Native check of sample 2"). A tap at x 56.1, 30%
    /// into the "o" of "world" (between character edges 7 and 8), gave 6,
    /// the word's start; one at x 69.8, 30% into the "l" (between edges 9
    /// and 10), gave 11, the word's end. Each tap's place between its two
    /// edges is checked here from the field's own caret rects, so a font
    /// that measured differently would say so rather than pass by chance.
    @MainActor
    func test_a_focusing_tap_puts_the_caret_at_the_nearer_word_edge() throws {
        let (field, _) = Self.field(text: "hello world again")
        let window = Self.window(holding: field)
        defer {
            field.resignFirstResponder()
            window.isHidden = true
        }
        field.frame = CGRect(x: 20, y: 200, width: 280, height: 44)
        window.layoutIfNeeded()
        func edge(_ offset: Int) throws -> CGFloat {
            let at = try XCTUnwrap(field.position(from: field.beginningOfDocument, offset: offset))
            return field.caretRect(for: at).midX
        }
        for (x, low, expected) in [(CGFloat(56.1), 7, 6), (CGFloat(69.8), 9, 11)] {
            let (left, right) = try (edge(low), edge(low + 1))
            XCTAssertTrue(left < x && x < right, "x \(x) is not between edges \(low) (\(left)) and \(low + 1) (\(right))")
            field.resignFirstResponder()
            field.focus(at: CGPoint(x: x, y: 22))
            XCTAssertTrue(field.isFirstResponder, "the tap at \(x) did not focus the field")
            let selection = try XCTUnwrap(Typing.selection(in: field))
            XCTAssertEqual(selection.0, expected, "the tap at x \(x) put the caret at \(selection)")
            XCTAssertEqual(selection.1, expected, "the tap at x \(x) put the caret at \(selection)")
        }
    }

    /// A focusing tap in the padding right of the text, on a field placed
    /// on its box (280 by 44, its content inset 12), puts the caret at the
    /// text's end: "hello" is 5 long.
    @MainActor
    func test_a_focusing_tap_right_of_the_text_puts_the_caret_at_the_end() throws {
        let (field, _) = Self.field(text: "hello")
        let window = Self.window(holding: field)
        defer {
            field.resignFirstResponder()
            window.isHidden = true
        }
        field.frame = CGRect(x: 20, y: 120, width: 280, height: 44)
        field.contentInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        window.layoutIfNeeded()
        field.focus(at: CGPoint(x: 274, y: 22))
        XCTAssertTrue(field.isFirstResponder)
        let selection = try XCTUnwrap(Typing.selection(in: field))
        XCTAssertEqual(selection.0, 5, "\(selection)")
        XCTAssertEqual(selection.1, 5, "\(selection)")
    }

    /// UNIV-7536: `focus(at:selectWord: true)` selects the word under the tap
    /// ("world", offsets 6..<11), while single-tap `focus(at:)` places a
    /// collapsed caret at the nearer word edge.
    @MainActor
    func test_focus_selecting_word_selects_word_under_tap_while_single_tap_places_caret() throws {
        let (field, _) = Self.field(text: "hello world again")
        let window = Self.window(holding: field)
        defer {
            field.resignFirstResponder()
            window.isHidden = true
        }
        field.frame = CGRect(x: 20, y: 200, width: 280, height: 44)
        window.layoutIfNeeded()

        let pointInWorld = CGPoint(x: 56.1, y: 22)
        field.focus(at: pointInWorld, selectWord: false)
        XCTAssertTrue(field.isFirstResponder)
        let caret = try XCTUnwrap(Typing.selection(in: field))
        XCTAssertEqual(caret.0, 6)
        XCTAssertEqual(caret.1, 6)

        field.resignFirstResponder()
        field.focus(at: pointInWorld, selectWord: true)
        XCTAssertTrue(field.isFirstResponder)
        let selected = try XCTUnwrap(Typing.selection(in: field))
        XCTAssertEqual(selected.0, 6)
        XCTAssertEqual(selected.1, 11)
    }

    /// UNIV-7536 edge cases: empty field, whitespace, and password field
    /// never select a word or expose password word boundaries.
    @MainActor
    func test_select_word_edge_cases_empty_whitespace_and_password_field() throws {
        // 1. Empty field.
        do {
            let (field, _) = Self.field(text: "")
            let window = Self.window(holding: field)
            defer {
                field.resignFirstResponder()
                window.isHidden = true
            }
            field.frame = CGRect(x: 20, y: 200, width: 280, height: 44)
            window.layoutIfNeeded()
            field.focus(at: CGPoint(x: 10, y: 22), selectWord: true)
            XCTAssertTrue(field.isFirstResponder)
            XCTAssertNil(field.wordRange(at: CGPoint(x: 10, y: 22)))
            let selection = try XCTUnwrap(Typing.selection(in: field))
            XCTAssertEqual(selection.0, 0)
            XCTAssertEqual(selection.1, 0)
        }

        // 2. Whitespace-only field and wide whitespace gap between words.
        do {
            let (spaces, _) = Self.field(text: "     ")
            let window = Self.window(holding: spaces)
            defer {
                spaces.resignFirstResponder()
                window.isHidden = true
            }
            spaces.frame = CGRect(x: 20, y: 200, width: 280, height: 44)
            window.layoutIfNeeded()
            spaces.focus(at: CGPoint(x: 10, y: 22), selectWord: true)
            XCTAssertTrue(spaces.isFirstResponder)
            XCTAssertNil(spaces.wordRange(at: CGPoint(x: 10, y: 22)))
            let selection = try XCTUnwrap(Typing.selection(in: spaces))
            XCTAssertEqual(selection.0, selection.1)
        }

        // 3. Password field: obscured, wordRange returns nil and double-tap
        // does not select a word or leak text.
        do {
            let (password, _) = Self.field(kind: .password, text: "hunter2 secret")
            let window = Self.window(holding: password)
            defer {
                password.resignFirstResponder()
                window.isHidden = true
            }
            password.apply(look: Hand.look(obscured: true), placeholder: nil, kind: .password, face: nil)
            password.frame = CGRect(x: 20, y: 200, width: 280, height: 44)
            window.layoutIfNeeded()
            password.focus(at: CGPoint(x: 20, y: 22), selectWord: true)
            XCTAssertTrue(password.isFirstResponder)
            XCTAssertTrue(password.isSecureTextEntry)
            XCTAssertNil(password.wordRange(at: CGPoint(x: 20, y: 22)))
            let selection = try XCTUnwrap(Typing.selection(in: password))
            XCTAssertEqual(selection.0, selection.1)
        }
    }

    /// The screen reader's activation focuses an enabled field that is not
    /// focused, and says it did. A disabled field, and one on a Screen
    /// whose elements are hidden, answer false and stay unfocused. Oracle:
    /// UIKit's own answer is false (UIAccessibility.h), and a Screen under
    /// another takes no reader's action.
    @MainActor
    func test_the_reader_s_activation_focuses_the_field() {
        let (field, _) = Self.field()
        let window = Self.window(holding: field)
        defer {
            field.resignFirstResponder()
            window.isHidden = true
        }
        XCTAssertTrue(field.accessibilityActivate())
        XCTAssertTrue(field.isFirstResponder)
        field.resignFirstResponder()

        field.superview?.accessibilityElementsHidden = true
        XCTAssertFalse(field.accessibilityActivate())
        XCTAssertFalse(field.isFirstResponder)
        field.superview?.accessibilityElementsHidden = false

        field.apply(look: Hand.look(disabled: true), placeholder: nil, kind: .text, face: nil)
        XCTAssertFalse(field.accessibilityActivate())
        XCTAssertFalse(field.isFirstResponder)
    }

    // MARK: The limit

    /// The limit counts UTF-16 code units, so most emoji count two.
    ///
    /// The rows are nuxie-dev's shared vectors, the nux-plan crate's
    /// tests/vectors/lengths.tsv at
    /// be66f27b5b32ed9eb56c55431f5b062b3b6971f8 (blob
    /// 929a68676576e5fac177e7db21d56bef011e1e44), copied as written: a text,
    /// a field's limit, what the field keeps of the text typed into it, and
    /// the text's length in UTF-16 code units.
    @MainActor
    func test_the_limit_counts_utf16_code_units() async {
        let rows: [(text: String, limit: UInt32, kept: String, length: Int)] = [
            ("a", 1, "a", 1),
            ("\u{e9}", 1, "\u{e9}", 1),
            ("e\u{301}", 1, "e", 2),
            ("e\u{301}", 2, "e\u{301}", 2),
            ("\u{65e5}\u{672c}", 1, "\u{65e5}", 2),
            ("\u{1f600}", 1, "", 2),
            ("\u{1f600}", 2, "\u{1f600}", 2),
            ("\u{1f44d}\u{1f3fd}", 2, "\u{1f44d}", 4),
            ("\u{1f44d}\u{1f3fd}", 3, "\u{1f44d}", 4),
            ("\u{1f44d}\u{1f3fd}", 4, "\u{1f44d}\u{1f3fd}", 4),
            ("a\u{1f44d}\u{1f3fd}", 2, "a", 5),
            ("a\u{1f44d}\u{1f3fd}", 4, "a\u{1f44d}", 5),
            ("\u{e9}\u{20ac}\u{1f642}\u{e9}", 3, "\u{e9}\u{20ac}", 5),
            ("\u{e9}\u{20ac}\u{1f642}\u{e9}", 4, "\u{e9}\u{20ac}\u{1f642}", 5),
            ("\u{e9}\u{20ac}\u{1f642}\u{e9}", 5, "\u{e9}\u{20ac}\u{1f642}\u{e9}", 5),
            ("\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}", 4, "\u{1f468}\u{200d}", 8),
            ("\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}", 5, "\u{1f468}\u{200d}\u{1f469}", 8),
            ("\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}", 8, "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}", 8),
            ("\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}", 40, "\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}\u{1f600}", 80),
            ("", 1, "", 0),
        ]
        for row in rows {
            XCTAssertEqual((row.text as NSString).length, row.length, "the length of \(row.text)")
            let (field, _) = Self.field(max: row.limit, text: "")
            Typing.type(row.text, in: field)
            XCTAssertEqual(field.text, row.kept, "limit \(row.limit), \(row.text)")
            await field.editsDelivered()
        }
    }

    /// An insert that would pass the limit keeps its longest part of whole
    /// scalars that fits, and that part goes as one change.
    @MainActor
    func test_a_long_insert_is_cut_on_a_scalar_boundary() async {
        let (accent, _) = Self.field(max: 3, text: "ab")
        Typing.type("e\u{301}", in: accent)
        XCTAssertEqual(accent.text, "abe")
        await accent.editsDelivered()

        let (paste, heard) = Self.field(max: 5, text: "abc")
        Typing.type("defg", in: paste)
        XCTAssertEqual(paste.text, "abcde")
        await paste.editsDelivered()
        XCTAssertEqual(heard.edits, [.change("abcde")])
    }

    @MainActor
    func test_nothing_is_refused_while_composing() async throws {
        let (field, _) = Self.field(max: 3, text: "ab")
        let window = Self.window(holding: field)
        defer { window.isHidden = true }
        try Typing.focus(field)
        try Typing.mark("かな", in: field)
        XCTAssertEqual(field.text, "abかな")
        XCTAssertNotNil(field.markedTextRange)
        await field.editsDelivered()
    }

    /// Nothing the Experience writes is cut, and none of it is sent back.
    @MainActor
    func test_a_write_from_the_experience_is_not_cut() async {
        let (field, heard) = Self.field(max: 3)
        field.write("abcdef")
        XCTAssertEqual(field.text, "abcdef")
        await field.editsDelivered()
        XCTAssertEqual(heard.edits, [])
    }

    /// A deletion from a text already past the limit makes it shorter, so
    /// it is allowed.
    @MainActor
    func test_a_deletion_from_an_over_long_text_is_allowed() async {
        let (field, _) = Self.field(max: 3, text: "abcdef")
        Typing.type("", in: field, replacing: NSRange(location: 5, length: 1))
        XCTAssertEqual(field.text, "abcde")
        await field.editsDelivered()
    }

    /// A composition committed past the limit keeps what fits of what it
    /// added, cut where a scalar ends: "かな" after "ab" with room for one
    /// more unit keeps "か". The commit sends that text, once.
    @MainActor
    func test_an_over_long_commit_is_cut() async throws {
        let (field, heard) = Self.field(max: 3, text: "ab")
        let window = Self.window(holding: field)
        defer { window.isHidden = true }
        try Typing.focus(field)
        try Typing.mark("かな", in: field)
        await field.editsDelivered()
        let before = heard.edits.count
        Typing.commit(field)
        XCTAssertEqual(field.text, "abか")
        await field.editsDelivered()
        XCTAssertEqual(Array(heard.edits.dropFirst(before)), [.change("abか")])
    }

    /// A composition committed past the limit at the start of text it
    /// repeats: "あい" before "あいあ", with room for one more unit, keeps
    /// "あ" of what was composed, and "あいあ" after it as it was:
    /// "ああいあ", the caret after the kept "あ". Found by comparing the
    /// texts, the run would be the end's "いあ", and "あいあい" kept.
    @MainActor
    func test_a_commit_at_the_start_of_text_it_repeats_cuts_only_what_was_composed() async throws {
        let (field, heard) = Self.field(max: 4, text: "あいあ")
        let window = Self.window(holding: field)
        defer { window.isHidden = true }
        try Typing.focus(field)
        try Typing.select(0, 0, in: field)
        try Typing.mark("あい", in: field)
        XCTAssertEqual(field.text, "あいあいあ")
        await field.editsDelivered()
        let before = heard.edits.count
        Typing.commit(field)
        XCTAssertEqual(field.text, "ああいあ")
        XCTAssertEqual(Typing.selection(in: field)?.0, 1)
        XCTAssertEqual(Typing.selection(in: field)?.1, 1)
        await field.editsDelivered()
        XCTAssertEqual(Array(heard.edits.dropFirst(before)), [.change("ああいあ")])
    }

    /// A composition committed past the limit in the middle of text it
    /// repeats: "かなと" between "かな" and "かな", with room for one more
    /// unit, keeps "か" of what was composed, and the text either side as
    /// it was: "かなかかな", the caret after the kept "か". Found by
    /// comparing the texts, the run would be "とかな", and "かなかなと" kept.
    @MainActor
    func test_a_commit_in_the_middle_of_text_it_repeats_cuts_only_what_was_composed() async throws {
        let (field, heard) = Self.field(max: 5, text: "かなかな")
        let window = Self.window(holding: field)
        defer { window.isHidden = true }
        try Typing.focus(field)
        try Typing.select(2, 2, in: field)
        try Typing.mark("かなと", in: field)
        XCTAssertEqual(field.text, "かなかなとかな")
        await field.editsDelivered()
        let before = heard.edits.count
        Typing.commit(field)
        XCTAssertEqual(field.text, "かなかかな")
        XCTAssertEqual(Typing.selection(in: field)?.0, 3)
        XCTAssertEqual(Typing.selection(in: field)?.1, 3)
        await field.editsDelivered()
        XCTAssertEqual(Array(heard.edits.dropFirst(before)), [.change("かなかかな")])
    }

    // MARK: Edits and writes, through the door

    /// "hi" typed, then Return: the text, then the submit, reach the
    /// Experience in that order, and the keyboard goes.
    @MainActor
    func test_return_sends_change_then_submit_and_lowers_the_keyboard() async throws {
        let door = try await FieldDoor.open()
        do {
            let field = door.field
            _ = field.becomeFirstResponder()
            Typing.type("hi", in: field)
            XCTAssertFalse(field.textFieldShouldReturn(field))
            await field.editsDelivered()
            let controls = await door.run.controls(on: door.shown)
            XCTAssertEqual(controls, [.change, .submit])
            let name = try await door.run.edge.slot("name")
            XCTAssertEqual(name, .text("hi"))
            let sent = try await door.run.edge.slot("sent")
            XCTAssertEqual(sent, .number(1))
            XCTAssertFalse(field.isFirstResponder)
            try await door.close()
        } catch {
            try? await door.close()
            throw error
        }
    }

    /// While an edit waits for the lane, a frame's text, read before that
    /// edit arrived, does not write over it.
    @MainActor
    func test_a_frame_does_not_write_over_an_edit_still_waiting() async throws {
        let door = try await FieldDoor.open()
        do {
            let field = door.field
            let gate = EditGate()
            let loop = door.loop
            let holding = Task { @MainActor in await loop.lane.inLane { await gate.wait() } }
            while !gate.entered { await Task.yield() }
            Typing.type("ab", in: field)
            XCTAssertEqual(field.editsWaiting, 1)
            door.controller.placeFields([Hand.read(door.read.island, of: door.read.shown, frame: door.read.frame,
                                                   look: door.read.look, text: "a")], covered: [])
            XCTAssertEqual(field.text, "ab")
            gate.release()
            await holding.value
            await field.editsDelivered()
            try await door.close()
        } catch {
            try? await door.close()
            throw error
        }
    }

    /// Two fields of one loop, its lane busy: "a" and then "ab" in the first,
    /// then "x" in the second, reach the Experience in that order, each
    /// edit after the one before it, whichever field it came from.
    @MainActor
    func test_edits_from_two_fields_reach_the_experience_in_the_order_made() async {
        let lane = PrimerMachineLane()
        let gate = EditGate()
        let record = OrderRecord()
        func field(_ localID: Int, _ name: String) -> PrimerMachineIslandField {
            PrimerMachineIslandField(island: Hand.island(localID), delivery: PrimerMachineDelivery(lane: lane)) {
                edit, _, _ in
                guard case .change(let text) = edit else { return }
                record.heard.append(name + " " + text)
                // The lane is busy with the first edit until the gate opens.
                if record.first {
                    record.first = false
                    await gate.wait()
                }
            }
        }
        let code = field(7, "code")
        let low = field(17, "low")
        Typing.type("a", in: code)
        while !gate.entered { await Task.yield() }
        Typing.type("b", in: code)
        Typing.type("x", in: low)
        XCTAssertEqual(code.editsWaiting, 2)
        XCTAssertEqual(low.editsWaiting, 1)
        gate.release()
        await code.editsDelivered()
        XCTAssertEqual(record.heard, ["code a", "code ab", "low x"])
        XCTAssertEqual(code.editsWaiting, 0)
        XCTAssertEqual(low.editsWaiting, 0)
    }

    /// Three edits made while the lane is busy, then a display tick, as the
    /// frame a tap waits for: the frame takes its place after the three, so
    /// all three have reached the Experience when it runs. Each delivery
    /// says how many edits wait as its first half runs: each edit counts
    /// itself and those after it, and the frame, last, finds none.
    @MainActor
    func test_edits_made_while_the_lane_is_busy_reach_the_experience_before_a_later_frame() async throws {
        let deliveries = WaitingRecord()
        let door = try await FieldDoor.open(before: { _ in deliveries.count() })
        do {
            let field = door.field
            deliveries.field = field
            let loop = door.loop
            let gate = EditGate()
            let holding = Task { @MainActor in await loop.lane.inLane { await gate.wait() } }
            while !gate.entered { await Task.yield() }
            Typing.type("a", in: field)
            Typing.type("b", in: field)
            Typing.type("c", in: field)
            XCTAssertEqual(field.editsWaiting, 3)
            loop.tick(at: 1)
            gate.release()
            await holding.value
            await field.editsDelivered()
            XCTAssertEqual(deliveries.waiting, [3, 2, 1, 0], "the frame ran before an edit made ahead of it")
            try await door.close()
        } catch {
            try? await door.close()
            throw error
        }
    }

    /// An edit and a display tick asked for in one main-actor turn run in
    /// the order asked, whichever comes first: each takes its place in the
    /// lane in the call, not when a task started for it first runs. The
    /// edit first, it has reached the Experience when the frame runs; the
    /// tick first, the edit still waits then. Each delivery says how many
    /// edits wait as its first half runs: "a" (1), its frame (0), then the
    /// second frame with "b" waiting (1), then "b" (1).
    @MainActor
    func test_an_edit_and_a_tick_in_one_turn_run_in_the_order_asked() async throws {
        let deliveries = WaitingRecord()
        let door = try await FieldDoor.open(before: { _ in deliveries.count() })
        do {
            let field = door.field
            deliveries.field = field
            let loop = door.loop
            Typing.type("a", in: field)
            loop.tick(at: 1)
            await field.editsDelivered()
            loop.tick(at: 2)
            Typing.type("b", in: field)
            await field.editsDelivered()
            XCTAssertEqual(deliveries.waiting, [1, 0, 1, 1])
            XCTAssertEqual(field.editsWaiting, 0)
            try await door.close()
        } catch {
            try? await door.close()
            throw error
        }
    }

    /// A tap on the field whose lift reaches the engine in a frame that
    /// also covers the Screen, as a delivery in the frame presenting a
    /// sheet does through the owner's second half, focuses nothing, and
    /// when the cover goes nothing takes the keyboard back. First, as a
    /// control, the same tap in a frame that covers nothing focuses it.
    @MainActor
    func test_a_tap_whose_lift_frame_covers_the_screen_focuses_nothing() async throws {
        let covering = CoverSwitch()
        let door = try await FieldDoor.open(after: { covering.apply() })
        do {
            let field = door.field
            covering.controller = door.controller
            door.loop.screens = [door.controller]
            let islands = try XCTUnwrap(IslandKeyboardTests.islands(in: door.controller.view), "no islands view")
            let surface = try XCTUnwrap(Self.surface(in: door.controller.view), "no surface")
            let middle = field.convert(CGPoint(x: field.bounds.midX, y: field.bounds.midY), to: islands)

            func tapAndRunItsFrame(_ pointer: Int32, at moment: CFTimeInterval) async {
                let x = Float(middle.x), y = Float(middle.y)
                surface.onPointers?([
                    NuxieNativePointerEvent(kind: .down, x: x, y: y, pointerID: pointer, timestamp: 1),
                    NuxieNativePointerEvent(kind: .up, x: x, y: y, pointerID: pointer, timestamp: 1),
                ])
                islands.tapped(pointer: pointer, at: middle)
                door.loop.tick(at: moment)
                await door.loop.lane.inLane {}
            }

            await tapAndRunItsFrame(1, at: 1)
            XCTAssertTrue(field.isFirstResponder, "the control tap did not focus the field")
            field.resignFirstResponder()

            covering.armed = true
            await tapAndRunItsFrame(2, at: 2)
            XCTAssertFalse(field.isFirstResponder, "a tap whose lift frame covered the Screen focused the field")
            covering.armed = false
            door.controller.reachable = true
            XCTAssertFalse(field.isFirstResponder, "the field took the keyboard when the cover went")
            try await door.close()
        } catch {
            try? await door.close()
            throw error
        }
    }

    /// The surface under `view`, if any.
    @MainActor
    static func surface(in view: UIView) -> PrimerMachineSurfaceView? {
        if let surface = view as? PrimerMachineSurfaceView { return surface }
        for child in view.subviews {
            if let found = surface(in: child) { return found }
        }
        return nil
    }

    /// Edits waiting in the lane when the loop stops, as it does when the
    /// Experience ends, then the edge's close posted after them, as the
    /// presenter posts it: the edits reach the Experience first, and the
    /// close runs once none waits. An edit made after the close calls the
    /// closed edge, which takes nothing from it.
    @MainActor
    func test_edits_waiting_when_the_loop_stops_reach_the_experience_before_the_close() async throws {
        let door = try await FieldDoor.open()
        do {
            let field = door.field
            let loop = door.loop
            let edge = door.run.edge
            let gate = EditGate()
            let closing = WaitingRecord()
            let holding = Task { @MainActor in await loop.lane.inLane { await gate.wait() } }
            while !gate.entered { await Task.yield() }
            Typing.type("a", in: field)
            Typing.type("b", in: field)
            loop.stop()
            loop.lane.post {
                closing.waiting.append(field.editsWaiting)
                try? await edge.close()
            }
            gate.release()
            await holding.value
            await field.editsDelivered()
            XCTAssertEqual(closing.waiting, [0], "the close ran before an edit made ahead of it")
            XCTAssertEqual(field.editsWaiting, 0)
            let before = await door.run.controls(on: door.shown)
            XCTAssertEqual(before, [.change, .change])
            Typing.type("c", in: field)
            await field.editsDelivered()
            let after = await door.run.controls(on: door.shown)
            XCTAssertEqual(after, before, "the closed edge took an edit made after the close")
            XCTAssertEqual(field.editsWaiting, 0)
            try await door.close()
        } catch {
            try? await door.close()
            throw error
        }
    }

    /// A write of the text the field holds already changes nothing: not the
    /// selection, not the undo history.
    @MainActor
    func test_an_equal_write_changes_nothing() throws {
        let (field, _) = Self.field(text: "hello")
        let window = Self.window(holding: field)
        defer { window.isHidden = true }
        try Typing.focus(field)
        try Typing.select(1, 3, in: field)
        let undo = try XCTUnwrap(field.undoManager, "the field has no undo manager")
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        undo.registerUndo(withTarget: field) { _ in }
        undo.endUndoGrouping()
        XCTAssertTrue(undo.canUndo)
        field.write("hello")
        XCTAssertEqual(field.text, "hello")
        XCTAssertEqual(Typing.selection(in: field)?.0, 1)
        XCTAssertEqual(Typing.selection(in: field)?.1, 3)
        XCTAssertTrue(undo.canUndo)
    }

    /// "\u{e9}" written over "e\u{301}": canonically the same text, but one
    /// UTF-16 code unit against two, so the field takes the write and holds
    /// "\u{e9}" as the Experience does.
    @MainActor
    func test_a_write_of_equivalent_text_in_other_code_units_is_taken() throws {
        let (field, _) = Self.field(text: "e\u{301}")
        XCTAssertEqual(Array((field.text ?? "").utf16), Array("e\u{301}".utf16))
        field.write("\u{e9}")
        XCTAssertEqual(Array((field.text ?? "").utf16), Array("\u{e9}".utf16))
    }

    /// "hello world" becomes "hello there" by changing only "world": the
    /// caret at 2, before the change, stays at 2.
    @MainActor
    func test_a_write_carries_the_selection() throws {
        let (field, _) = Self.field(text: "hello world")
        let window = Self.window(holding: field)
        defer { window.isHidden = true }
        try Typing.focus(field)
        try Typing.select(2, 2, in: field)
        field.write("hello there")
        XCTAssertEqual(field.text, "hello there")
        XCTAssertEqual(Typing.selection(in: field)?.0, 2)
        XCTAssertEqual(Typing.selection(in: field)?.1, 2)
    }

    /// Text still being composed reaches the Experience as it stands.
    @MainActor
    func test_a_change_is_sent_while_text_is_marked() async throws {
        let door = try await FieldDoor.open()
        do {
            let field = door.field
            try Typing.focus(field)
            try Typing.mark("か", in: field)
            await field.editsDelivered()
            let controls = await door.run.controls(on: door.shown)
            XCTAssertEqual(controls, [.change])
            let name = try await door.run.edge.slot("name")
            XCTAssertEqual(name, .text("か"))
            try await door.close()
        } catch {
            try? await door.close()
            throw error
        }
    }

    /// A press on the page while "にほ" is marked reaches an Experience
    /// that already holds "にほ", as the field last reported it: the
    /// change sent while text is marked, not the commit, is what it reads.
    /// The press ends the field's editing after the engine has stepped it,
    /// and the commit that comes with that sends the same text, so nothing
    /// typed is lost.
    ///
    /// Oracle: one-input's field is 280 by 44 points at (20, 120), y 120
    /// to 164, in a 390 by 844 window; (160, 400) is page below it.
    @MainActor
    func test_a_press_while_text_is_marked_reads_the_composed_text_as_last_reported() async throws {
        let probe = SlotProbe()
        let door = try await FieldDoor.open(after: { await probe.read() })
        do {
            let field = door.field
            probe.edge = door.run.edge
            door.loop.screens = [door.controller]
            let islands = try XCTUnwrap(IslandKeyboardTests.islands(in: door.controller.view), "no islands view")
            let surface = try XCTUnwrap(Self.surface(in: door.controller.view), "no surface")
            let off = CGPoint(x: 160, y: 400)
            XCTAssertNil(islands.focusTarget(at: off), "(160, 400) meets a field")

            try Typing.focus(field)
            try Typing.mark("にほ", in: field)
            await field.editsDelivered()

            probe.armed = true
            surface.onPointers?([
                NuxieNativePointerEvent(kind: .down, x: 160, y: 400, pointerID: 1, timestamp: 1),
                NuxieNativePointerEvent(kind: .up, x: 160, y: 400, pointerID: 1, timestamp: 1),
            ])
            islands.tapped(pointer: 1, at: off)
            door.loop.tick(at: 1)
            await door.loop.lane.inLane {}
            probe.armed = false

            XCTAssertEqual(probe.atPress, .text("にほ"),
                           "the Experience held less than the field showed at the press")
            XCTAssertFalse(field.isFirstResponder, "the press did not end the field's editing")
            await field.editsDelivered()
            XCTAssertEqual(field.text, "にほ")
            let name = try await door.run.edge.slot("name")
            XCTAssertEqual(name, .text("にほ"), "the commit lost what was typed")
            try await door.close()
        } catch {
            try? await door.close()
            throw error
        }
    }

    /// While "にほ" is marked, a write of "x" is held; a newer write of
    /// "にほ", the field's own text, drops it. The commit then keeps the
    /// composition's text and sends it, as any commit does, and the
    /// obsolete "x" is never applied.
    @MainActor
    func test_a_newer_write_of_the_marked_text_drops_the_held_one() async throws {
        let (field, heard) = Self.field()
        let window = Self.window(holding: field)
        defer { window.isHidden = true }
        try Typing.focus(field)
        try Typing.mark("にほ", in: field)
        await field.editsDelivered()
        field.write("x")
        XCTAssertEqual(field.held, "x")
        XCTAssertEqual(field.text, "にほ")
        field.write("にほ")
        XCTAssertNil(field.held)
        let before = heard.edits.count
        Typing.commit(field)
        XCTAssertEqual(field.text, "にほ")
        await field.editsDelivered()
        XCTAssertEqual(Array(heard.edits.dropFirst(before)), [.change("にほ")])
    }

    /// While "e\u{301}" is marked, a write of "\u{e9}" is not the field's
    /// own text, one UTF-16 code unit against two: it is held, and applied
    /// when the composition ends, and none is sent for it.
    @MainActor
    func test_a_write_of_equivalent_text_while_marked_is_held() async throws {
        let (field, heard) = Self.field()
        let window = Self.window(holding: field)
        defer { window.isHidden = true }
        try Typing.focus(field)
        try Typing.mark("e\u{301}", in: field)
        await field.editsDelivered()
        field.write("\u{e9}")
        XCTAssertEqual(field.held.map { Array($0.utf16) }, Array("\u{e9}".utf16))
        let before = heard.edits.count
        Typing.commit(field)
        XCTAssertNil(field.held)
        XCTAssertEqual(Array((field.text ?? "").utf16), Array("\u{e9}".utf16))
        await field.editsDelivered()
        XCTAssertEqual(heard.edits.count, before)
    }

    // MARK: The keyboard per kind

    @MainActor
    func test_number_keyboard_has_a_done_bar() throws {
        let (field, _) = Self.field(kind: .number)
        field.apply(look: Hand.look(), placeholder: nil, kind: .number, face: nil)
        XCTAssertEqual(field.keyboardType, .decimalPad)
        let bar = try XCTUnwrap(field.inputAccessoryView as? UIToolbar, "no bar above the keyboard")
        XCTAssertEqual((bar.items ?? []).filter { $0.style == .done }.count, 1)
    }

    /// Each `type` of `input` gets the keyboard the build map's table gives
    /// it, and Return reads Done for all but a search.
    @MainActor
    func test_each_kind_gets_its_keyboard() {
        let rows: [(kind: PrimerMachineFieldKind, keyboard: UIKeyboardType, capitals: UITextAutocapitalizationType,
                    correction: UITextAutocorrectionType, content: UITextContentType?, returnKey: UIReturnKeyType,
                    doneBar: Bool)] = [
            (.text, .default, .sentences, .default, nil, .done, false),
            (.email, .emailAddress, .none, .no, nil, .done, false),
            (.password, .default, .none, .no, .password, .done, false),
            (.search, .webSearch, .sentences, .default, nil, .search, false),
            (.tel, .phonePad, .sentences, .default, nil, .done, true),
            (.url, .URL, .none, .default, nil, .done, false),
            (.number, .decimalPad, .sentences, .default, nil, .done, true),
        ]
        for row in rows {
            let (field, _) = Self.field(kind: row.kind)
            field.apply(look: Hand.look(obscured: row.kind == .password), placeholder: nil, kind: row.kind,
                        face: nil)
            let named = "\(row.kind)"
            XCTAssertEqual(field.keyboardType, row.keyboard, named)
            XCTAssertEqual(field.autocapitalizationType, row.capitals, named)
            XCTAssertEqual(field.autocorrectionType, row.correction, named)
            XCTAssertEqual(field.textContentType, row.content, named)
            XCTAssertEqual(field.returnKeyType, row.returnKey, named)
            XCTAssertEqual(field.isSecureTextEntry, row.kind == .password, named)
            XCTAssertEqual(field.inputAccessoryView is UIToolbar, row.doneBar, named)
        }
    }

    // MARK: Helpers

    /// A field over a hand-built island of `kind`, its look's limit `max`,
    /// holding `text` as the Experience wrote it, and what it sends.
    @MainActor
    static func field(kind: PrimerMachineFieldKind = .text, max: UInt32 = 0,
                      text: String = "") -> (PrimerMachineIslandField, EditRecord) {
        let heard = EditRecord()
        let field = PrimerMachineIslandField(island: Hand.island(kind: kind),
                                            delivery: PrimerMachineDelivery(lane: PrimerMachineLane())) {
            edit, _, _ in heard.edits.append(edit)
        }
        field.frame = CGRect(x: 20, y: 120, width: 256, height: 20)
        field.apply(look: Hand.look(maxCharacters: max), placeholder: nil, kind: kind, face: nil)
        if !text.isEmpty { field.write(text) }
        return (field, heard)
    }

    /// A window at a phone's size with `view` in it.
    @MainActor
    static func window(holding view: UIView) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        root.view.addSubview(view)
        window.layoutIfNeeded()
        return window
    }

    static func assertColor(_ color: UIColor?, red: Int, green: Int, blue: Int, alpha: Int,
                            file: StaticString = #filePath, line: UInt = #line) {
        guard let color else { return XCTFail("no color", file: file, line: line) }
        var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        XCTAssertTrue(color.getRed(&r, green: &g, blue: &b, alpha: &a), "\(color)", file: file, line: line)
        for (got, want) in [(r, red), (g, green), (b, blue), (a, alpha)] {
            XCTAssertEqual(got, CGFloat(want) / 255, accuracy: 0.001, "\(color)", file: file, line: line)
        }
    }
}

// MARK: - Shared helpers for the field suites

/// The edits a hand-built field handed its Screen, in order.
@MainActor
final class EditRecord {
    var edits: [PrimerMachineControl] = []
}

/// What each of two fields sent, in the order it reached the Experience,
/// and whether the first edit has come yet.
final class OrderRecord {
    var heard: [String] = []
    var first = true
}

/// How many of a field's edits still waited each time something ran in
/// the lane: a delivery, a frame, or a close.
@MainActor
final class WaitingRecord {
    var waiting: [Int] = []
    /// The field whose edits [`count()`] counts.
    weak var field: PrimerMachineIslandField?

    /// Note how many of the field's edits wait now.
    func count() {
        waiting.append(field?.editsWaiting ?? -1)
    }
}

/// Holds the loop's lane until released, so an edit waits behind it.
@MainActor
final class EditGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var released = false
    /// Whether the lane's holder has reached the gate.
    private(set) var entered = false

    func wait() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func release() {
        released = true
        waiting?.resume()
        waiting = nil
    }
}

/// What UIKit does for the person's keys, with no app to dispatch its
/// control actions.
@MainActor
enum Typing {
    /// A key or a paste of `string` over `range` (the end of the text when
    /// none): the delegate is asked, the edit applied when it allows it,
    /// and the field told its text changed.
    static func type(_ string: String, in field: PrimerMachineIslandField, replacing range: NSRange? = nil) {
        let current = (field.text ?? "") as NSString
        let range = range ?? NSRange(location: current.length, length: 0)
        guard field.textField(field, shouldChangeCharactersIn: range, replacementString: string) else { return }
        field.text = current.replacingCharacters(in: range, with: string)
        field.editingChanged()
    }

    /// The field takes the keyboard. It must, for marked text and the
    /// selection to hold.
    static func focus(_ field: PrimerMachineIslandField) throws {
        _ = field.becomeFirstResponder()
        guard field.isFirstResponder else { throw TypingFault("the field did not take the keyboard") }
    }

    /// An input method's marked text `string` at the caret, then the
    /// change it makes.
    static func mark(_ string: String, in field: PrimerMachineIslandField) throws {
        field.setMarkedText(string, selectedRange: NSRange(location: (string as NSString).length, length: 0))
        guard field.markedTextRange != nil else { throw TypingFault("the field holds no marked text") }
        field.editingChanged()
    }

    /// The input method commits its marked text, then the change it makes.
    static func commit(_ field: PrimerMachineIslandField) {
        field.unmarkText()
        field.editingChanged()
    }

    /// The selection from `start` to `end`, in UTF-16 code units.
    static func select(_ start: Int, _ end: Int, in field: PrimerMachineIslandField) throws {
        guard let from = field.position(from: field.beginningOfDocument, offset: start),
              let to = field.position(from: field.beginningOfDocument, offset: end) else {
            throw TypingFault("no position \(start) or \(end)")
        }
        field.selectedTextRange = field.textRange(from: from, to: to)
        guard selection(in: field)?.0 == start, selection(in: field)?.1 == end else {
            throw TypingFault("the field did not take the selection")
        }
    }

    static func selection(in field: PrimerMachineIslandField) -> (Int, Int)? {
        field.selectedTextRange.map {
            (field.offset(from: field.beginningOfDocument, to: $0.start),
             field.offset(from: field.beginningOfDocument, to: $0.end))
        }
    }
}

struct TypingFault: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// The owner's second half for a check: while armed, it covers the
/// Screen, as the presenter does when a delivery in the frame presents a
/// sheet over it.
@MainActor
final class CoverSwitch {
    var armed = false
    weak var controller: PrimerMachineScreenViewController?

    func apply() {
        if armed { controller?.reachable = false }
    }
}

/// The Experience's `name` as a frame's step left it, read in the loop's
/// second half while armed: before the islands hear the frame.
@MainActor
final class SlotProbe {
    var armed = false
    var edge: PrimerMachineEdge?
    private(set) var atPress: PrimerMachineValue?

    func read() async {
        guard armed, let edge else { return }
        atPress = try? await edge.slot("name")
    }
}

/// `one-input`'s Screen in a window, with the environment saying the app
/// places its own fields, its first frame run and its field placed. Each
/// edit goes through the Screen's loop's lane to the edge.
@MainActor
final class FieldDoor {
    let run: FieldRun
    let loop: PrimerMachineScreenLoop
    let controller: PrimerMachineScreenViewController
    let window: UIWindow
    let shown: PrimerMachineShown
    /// The one input's island, as the first frame read it.
    let read: PrimerMachineIslandRead
    let field: PrimerMachineIslandField

    private init(run: FieldRun, loop: PrimerMachineScreenLoop, controller: PrimerMachineScreenViewController,
                 window: UIWindow, shown: PrimerMachineShown, read: PrimerMachineIslandRead,
                 field: PrimerMachineIslandField) {
        self.run = run
        self.loop = loop
        self.controller = controller
        self.window = window
        self.shown = shown
        self.read = read
        self.field = field
    }

    /// The door, its loop's first half of every delivery `before`.
    static func open(before: @escaping @MainActor (Int64) async -> Void = { _ in },
                     after: @escaping @MainActor () async -> Void = {}) async throws -> FieldDoor {
        let run = try FieldRun(folder: "one-input")
        do {
            let frame = try await run.begin(platformControls: true)
            let shown = try await run.shown()
            let presented = try await run.presented()
            let read = try XCTUnwrap(frame.islands[shown]?.first, "the frame read no islands: \(frame.islands)")
            let loop = PrimerMachineScreenLoop(edge: run.edge, clock: { run.advance() }, before: before, after: after)
            let controller = PrimerMachineScreenViewController(presenting: presented, loop: loop)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = controller
            window.isHidden = false
            controller.view.setNeedsLayout()
            window.layoutIfNeeded()
            controller.placeFields([read], covered: frame.covered[shown] ?? [])
            let field = try XCTUnwrap(controller.field(for: read.island.box), "no field over the island")
            return FieldDoor(run: run, loop: loop, controller: controller, window: window, shown: shown,
                             read: read, field: field)
        } catch {
            try? await run.close()
            throw error
        }
    }

    func close() async throws {
        field.resignFirstResponder()
        loop.stop()
        window.isHidden = true
        try await run.close()
    }
}
#endif
