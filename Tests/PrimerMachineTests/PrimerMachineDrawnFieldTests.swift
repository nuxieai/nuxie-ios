#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit
import XCTest
@testable import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime

/// Unit tests for [`PrimerMachineDrawnField`] (`appearance="custom"` inputs):
/// `UITextInput` editing, IME composition & `maxCharacters` commit cutting,
/// UTF-16 emoji surrogate offsets, password Copy/Cut/VoiceOver redaction,
/// machine write-back reconciliation (`UITextInputDelegate`), world-to-local
/// geometry mapping, keyboard rise & sheet detent participation, and
/// `NuxieNativeTextEdit` queue ordering.
final class PrimerMachineDrawnFieldTests: XCTestCase {

    // MARK: - Insert, Delete, Replace & Selection

    @MainActor
    func test_insert_delete_replace_and_selection_emit_ordered_text_edits() throws {
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: Hand.box(50), field: Hand.box(51), placeholder: nil, kind: .text
        )
        var edits: [NuxieNativeTextEdit] = []
        var focusInputs: [NuxieNativeFocusInput] = []
        let drawn = PrimerMachineDrawnField(
            field: descriptor,
            onTextEdit: { edits.append($0); return true },
            onFocusInput: { focusInputs.append($0) }
        )
        drawn.apply(
            look: Hand.look(),
            placeholder: "Type here",
            kind: .text,
            frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 100))
        )

        drawn.insertText("hello")
        XCTAssertEqual(drawn.bufferText, "hello")
        XCTAssertTrue(drawn.hasText)
        XCTAssertEqual(drawn.selectionRange, NSRange(location: 5, length: 0))

        // Select "ell" (1..<4) and replace with "i".
        let start = try XCTUnwrap(drawn.position(from: drawn.beginningOfDocument, offset: 1))
        let end = try XCTUnwrap(drawn.position(from: drawn.beginningOfDocument, offset: 4))
        let range = try XCTUnwrap(drawn.textRange(from: start, to: end))
        XCTAssertEqual(drawn.text(in: range), "ell")
        drawn.selectedTextRange = range
        drawn.replace(range, withText: "i")
        XCTAssertEqual(drawn.bufferText, "hio")
        XCTAssertEqual(drawn.selectionRange, NSRange(location: 2, length: 0))

        // Delete backward removes "i".
        drawn.deleteBackward()
        XCTAssertEqual(drawn.bufferText, "ho")
        XCTAssertEqual(drawn.selectionRange, NSRange(location: 1, length: 0))

        XCTAssertEqual(edits, [
            .replace(descriptor.field, start: 0, end: 0, text: "hello"),
            .select(descriptor.field, start: 1, end: 4),
            .replace(descriptor.field, start: 1, end: 4, text: "i"),
            .replace(descriptor.field, start: 1, end: 2, text: ""),
        ])
        XCTAssertTrue(focusInputs.isEmpty)
    }

    // MARK: - Marked Text Composition, Commit, Cancel & maxCharacters

    @MainActor
    func test_marked_text_composition_commit_cancel_and_max_characters_cut() {
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: Hand.box(60), field: Hand.box(61), placeholder: nil, kind: .text
        )
        var edits: [NuxieNativeTextEdit] = []
        var focusInputs: [NuxieNativeFocusInput] = []
        let drawn = PrimerMachineDrawnField(
            field: descriptor,
            onTextEdit: { edits.append($0); return true },
            onFocusInput: { focusInputs.append($0) }
        )
        drawn.apply(
            look: Hand.look(maxCharacters: 5),
            placeholder: nil,
            kind: .text,
            frame: Hand.frame()
        )

        drawn.insertText("ab")
        XCTAssertEqual(drawn.bufferText, "ab")

        // Compose 4 UTF-16 code units ("cdef") — allowed while marked, cut to 3 on commit.
        drawn.setMarkedText("cdef", selectedRange: NSRange(location: 4, length: 0))
        XCTAssertEqual(drawn.bufferText, "abcdef")
        XCTAssertEqual(drawn.markedRangeValue, NSRange(location: 2, length: 4))
        XCTAssertNotNil(drawn.markedTextRange)

        // Return while marked commits composition rather than submitting.
        drawn.insertText("\n")
        XCTAssertNil(drawn.markedRangeValue)
        XCTAssertEqual(drawn.bufferText, "abcde", "committed tail past maxCharacters=5 must be trimmed")
        XCTAssertTrue(focusInputs.isEmpty)

        // Cancel composition removes marked text and emits .cancel.
        drawn.setMarkedText("xy", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertEqual(drawn.bufferText, "abcdexy")
        drawn.cancelComposition()
        XCTAssertEqual(drawn.bufferText, "abcde")
        XCTAssertNil(drawn.markedRangeValue)

        // Return with nothing marked emits Enter key down/up.
        drawn.insertText("\n")
        XCTAssertEqual(focusInputs, [
            .key(code: PrimerMachineDrawnField.enterKeyCode, modifiers: 0, pressed: true, repeated: false),
            .key(code: PrimerMachineDrawnField.enterKeyCode, modifiers: 0, pressed: false, repeated: false),
        ])

        XCTAssertEqual(edits, [
            .replace(descriptor.field, start: 0, end: 0, text: "ab"),
            .mark(descriptor.field, text: "cdef", selectionStart: 4, selectionEnd: 4),
            .commit(descriptor.field),
            .mark(descriptor.field, text: "xy", selectionStart: 2, selectionEnd: 2),
            .cancel(descriptor.field),
        ])
    }

    // MARK: - UTF-16 Surrogate Pair Offsets (Emoji)

    @MainActor
    func test_utf16_emoji_surrogate_offsets_and_max_characters_scalar_boundary() throws {
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: Hand.box(70), field: Hand.box(71), placeholder: nil, kind: .text
        )
        var edits: [NuxieNativeTextEdit] = []
        let drawn = PrimerMachineDrawnField(
            field: descriptor,
            onTextEdit: { edits.append($0); return true },
            onFocusInput: { _ in }
        )
        drawn.apply(look: Hand.look(maxCharacters: 4), placeholder: nil, kind: .text, frame: Hand.frame())

        // "a😀b" = 1 + 2 + 1 = 4 UTF-16 code units.
        drawn.insertText("a😀b")
        XCTAssertEqual(drawn.bufferText, "a😀b")
        XCTAssertEqual(drawn.offset(from: drawn.beginningOfDocument, to: drawn.endOfDocument), 4)
        XCTAssertEqual(drawn.selectionRange, NSRange(location: 4, length: 0))

        // Delete "b" (offset 3..<4), then delete "😀" (offset 1..<3, whole surrogate pair).
        drawn.deleteBackward()
        XCTAssertEqual(drawn.bufferText, "a😀")
        drawn.deleteBackward()
        XCTAssertEqual(drawn.bufferText, "a")

        // Inserting "😀😀" into 3 remaining UTF-16 units keeps only one whole emoji (2 units).
        drawn.insertText("😀😀")
        XCTAssertEqual(drawn.bufferText, "a😀")
        XCTAssertEqual(edits.last, .replace(descriptor.field, start: 1, end: 1, text: "😀"))
    }

    // MARK: - Password Redaction (Clipboard + VoiceOver)

    @MainActor
    func test_password_redacts_copy_cut_word_selection_and_voiceover() throws {
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: Hand.box(80), field: Hand.box(81), placeholder: nil, kind: .password
        )
        let drawn = PrimerMachineDrawnField(
            field: descriptor,
            onTextEdit: { _ in true },
            onFocusInput: { _ in }
        )
        drawn.apply(look: Hand.look(obscured: true), placeholder: "Password", kind: .password, frame: Hand.frame())
        drawn.insertText("s3cr3t!")
        drawn.selectAll(nil)

        XCTAssertTrue(drawn.isSecureTextEntry)
        XCTAssertTrue(drawn.isObscuredField)
        XCTAssertEqual(drawn.autocapitalizationType, .none)
        XCTAssertEqual(drawn.autocorrectionType, .no)
        XCTAssertEqual(drawn.textContentType, .password)
        XCTAssertFalse(drawn.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil))
        XCTAssertFalse(drawn.canPerformAction(#selector(UIResponderStandardEditActions.cut(_:)), withSender: nil))

        let sentinel = "unchanged-pasteboard-\(UUID().uuidString)"
        var clipboard: String? = sentinel
        drawn.readPasteboard = { clipboard }
        drawn.writePasteboard = { clipboard = $0 }
        drawn.hasPasteboardStrings = { clipboard != nil }
        drawn.copy(nil)
        drawn.cut(nil)
        XCTAssertEqual(clipboard, sentinel, "password copy/cut must never write to pasteboard")
        XCTAssertEqual(drawn.bufferText, "s3cr3t!", "password cut must not remove text")
        XCTAssertNil(drawn.accessibilityValue, "password text must never leak to VoiceOver")
        XCTAssertNil(drawn.wordRange(at: CGPoint(x: 10, y: 10)))
    }

    // MARK: - Machine Write-Back Reconciliation & UITextInputDelegate

    @MainActor
    func test_reconcile_notifies_input_delegate_and_respects_pending_edits() {
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: Hand.box(90), field: Hand.box(91), placeholder: nil, kind: .text
        )
        var edits: [NuxieNativeTextEdit] = []
        let drawn = PrimerMachineDrawnField(
            field: descriptor,
            onTextEdit: { edits.append($0); return true },
            onFocusInput: { _ in }
        )
        let delegate = SpyTextInputDelegate()
        drawn.inputDelegate = delegate
        var clipboard: String?
        drawn.readPasteboard = { clipboard }
        drawn.writePasteboard = { clipboard = $0 }
        drawn.hasPasteboardStrings = { clipboard != nil }
        drawn.apply(look: Hand.look(), placeholder: nil, kind: .text, frame: Hand.frame())

        drawn.insertText("abc")
        XCTAssertEqual(drawn.pendingEdits, 1)

        // While edit is pending, stale engine state ("") does not overwrite bufferText.
        drawn.reconcile(text: "", state: NuxieNativeTextInputState(focused: true, utf16Length: 0, selectionStart: 0, selectionEnd: 0))
        XCTAssertEqual(drawn.bufferText, "abc")
        XCTAssertTrue(delegate.events.isEmpty)

        // Once the frame settles the pending edit, an outside machine write-back ("ABC") updates and notifies inputDelegate.
        drawn.completePendingEdits(1)
        XCTAssertEqual(drawn.pendingEdits, 0)
        let editsBeforeReconcile = edits.count
        drawn.reconcile(
            text: "ABC",
            state: NuxieNativeTextInputState(focused: true, utf16Length: 3, selectionStart: 3, selectionEnd: 3)
        )
        XCTAssertEqual(drawn.bufferText, "ABC")
        XCTAssertEqual(drawn.selectionRange, NSRange(location: 3, length: 0))
        XCTAssertEqual(edits.count, editsBeforeReconcile, "reconcile must never emit feedback edits")
        XCTAssertEqual(delegate.events, ["textWillChange", "textDidChange"])

        // Selection-only outside change notifies selectionWillChange/selectionDidChange.
        delegate.events.removeAll()
        drawn.reconcile(
            text: "ABC",
            state: NuxieNativeTextInputState(focused: true, utf16Length: 3, selectionStart: 1, selectionEnd: 2)
        )
        XCTAssertEqual(drawn.selectionRange, NSRange(location: 1, length: 1))
        XCTAssertEqual(delegate.events, ["selectionWillChange", "selectionDidChange"])
    }

    // MARK: - World-to-Local Geometry Mapping

    @MainActor
    func test_geometry_maps_world_rects_and_local_hit_points_across_frame_transform() throws {
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: Hand.box(100), field: Hand.box(101), placeholder: nil, kind: .text
        )
        var hitWorldPoints: [CGPoint] = []
        let provider = PrimerMachineDrawnFieldGeometryProvider(
            caretRect: { offset in
                NuxieNativeTextInputRect(
                    rect: CGRect(x: 40 + CGFloat(offset) * 10, y: 130, width: 2, height: 20),
                    isRightToLeft: false, containsStart: true, containsEnd: true
                )
            },
            selectionRects: { start, end in
                [NuxieNativeTextInputRect(
                    rect: CGRect(x: 40 + CGFloat(start) * 10, y: 130, width: CGFloat(end - start) * 10, height: 20),
                    isRightToLeft: false, containsStart: true, containsEnd: true
                )]
            },
            offsetAt: { point in
                hitWorldPoints.append(point)
                return UInt32(max(0, Int(((point.x - 40) / 10).rounded())))
            }
        )
        let drawn = PrimerMachineDrawnField(
            field: descriptor,
            geometryProvider: provider,
            onTextEdit: { _ in true },
            onFocusInput: { _ in }
        )
        let frame = Hand.frame(world: CGAffineTransform(translationX: 20, y: 120))
        drawn.apply(look: Hand.look(), placeholder: nil, kind: .text, frame: frame)
        drawn.insertText("hello")

        let pos2 = try XCTUnwrap(drawn.position(from: drawn.beginningOfDocument, offset: 2))
        let caret = drawn.caretRect(for: pos2)
        // World x = 60, y = 130 minus world translation (20, 120) -> local (40, 10).
        XCTAssertEqual(caret.origin.x, 40, accuracy: 0.01)
        XCTAssertEqual(caret.origin.y, 10, accuracy: 0.01)
        XCTAssertEqual(caret.height, 20, accuracy: 0.01)

        let range = try XCTUnwrap(drawn.textRange(
            from: try XCTUnwrap(drawn.position(from: drawn.beginningOfDocument, offset: 1)),
            to: try XCTUnwrap(drawn.position(from: drawn.beginningOfDocument, offset: 4))
        ))
        let rects = drawn.selectionRects(for: range)
        XCTAssertEqual(rects.count, 1)
        XCTAssertEqual(rects[0].rect, CGRect(x: 30, y: 10, width: 30, height: 20))
        XCTAssertEqual(drawn.firstRect(for: range), rects[0].rect)

        let hitPos = try XCTUnwrap(drawn.closestPosition(to: CGPoint(x: 50, y: 20)) as? PrimerMachineTextPosition)
        // Local (50, 20) + world translation (20, 120) -> world (70, 140) -> offset 3.
        XCTAssertEqual(hitWorldPoints.last, CGPoint(x: 70, y: 140))
        XCTAssertEqual(hitPos.offset, 3)
    }

    // MARK: - Keyboard Traits, Keyboard Rise & Screen Integration

    @MainActor
    func test_keyboard_traits_drawn_field_placement_and_edit_queue_in_screen_controller() throws {
        let run = try FieldRun(folder: "one-input")
        let loop = PrimerMachineScreenLoop(edge: run.edge, clock: { 6000 })
        let shown = PrimerMachineShown(journey: 1, instance: 1)
        let presented = PrimerMachinePresented(shown: shown, route: "main", presentation: .cover)
        let controller = PrimerMachineScreenViewController(presenting: presented, loop: loop)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            loop.stop()
            window.isHidden = true
        }
        controller.view.setNeedsLayout()
        window.layoutIfNeeded()

        let box = Hand.box(200)
        let fieldObj = Hand.box(201)
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: box, field: fieldObj, placeholder: nil, kind: .number
        )
        let read = PrimerMachineDrawnFieldRead(
            shown: shown,
            focus: .open,
            field: descriptor,
            frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 600)),
            look: Hand.look(),
            state: NuxieNativeTextInputState(focused: false, utf16Length: 0, selectionStart: 0, selectionEnd: 0),
            text: "",
            placeholder: "Amount"
        )
        controller.placeIslands([], drawnFields: [read], covered: [])
        let drawn = try XCTUnwrap(controller.drawnField(for: box))
        XCTAssertEqual(drawn.keyboardType, .decimalPad)
        XCTAssertNotNil(drawn.inputAccessoryView, "number drawn field must attach Done accessory toolbar")

        XCTAssertTrue(drawn.becomeFirstResponder())
        drawn.insertText("42")
        XCTAssertTrue(controller.hasInput)

        let taken = controller.takeTextEdits()
        XCTAssertEqual(taken.edits, [
            .focus(fieldObj),
            .replace(fieldObj, start: 0, end: 0, text: "42"),
        ])
        XCTAssertEqual(taken.counts[box], 2)

        // Post keyboard notification covering y=550..844 -> page rises so box.maxY (644) + 12 sits above 550.
        NotificationCenter.default.post(
            name: UIResponder.keyboardWillChangeFrameNotification,
            object: nil,
            userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: CGRect(x: 0, y: 550, width: 390, height: 294)),
                UIResponder.keyboardAnimationDurationUserInfoKey: NSNumber(value: 0.0),
                UIResponder.keyboardAnimationCurveUserInfoKey: NSNumber(value: UIView.AnimationCurve.linear.rawValue),
            ]
        )
        let content = try XCTUnwrap(controller.view.subviews.first)
        XCTAssertLessThan(content.transform.ty, 0, "focused custom drawn field must trigger keyboard rise")

        drawn.resignFirstResponder()
    }

    @MainActor
    func test_drawn_field_voiceover_substitution_activate_and_owed_focus_recovery() throws {
        let run = try FieldRun(folder: "one-input")
        let loop = PrimerMachineScreenLoop(edge: run.edge, clock: { 7000 })
        let shown = PrimerMachineShown(journey: 1, instance: 1)
        let presented = PrimerMachinePresented(shown: shown, route: "main", presentation: .cover)
        let controller = PrimerMachineScreenViewController(presenting: presented, loop: loop)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            loop.stop()
            window.isHidden = true
        }
        controller.view.setNeedsLayout()
        window.layoutIfNeeded()

        let box = Hand.box(300)
        let fieldObj = Hand.box(301)
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: box, field: fieldObj, placeholder: nil, kind: .text
        )
        let read = PrimerMachineDrawnFieldRead(
            shown: shown,
            focus: .open,
            field: descriptor,
            frame: Hand.frame(world: CGAffineTransform(translationX: 20, y: 120)),
            look: Hand.look(),
            state: NuxieNativeTextInputState(focused: false, utf16Length: 4, selectionStart: 4, selectionEnd: 4),
            text: "Levi",
            placeholder: "Name"
        )
        controller.placeIslands([], drawnFields: [read], covered: [])
        let drawn = try XCTUnwrap(controller.drawnField(for: box))
        XCTAssertEqual(drawn.bufferText, "Levi")

        // VoiceOver semantic substitution replaces the textField node with the drawn field proxy.
        let node = NuxieNativeSemanticNode(
            id: 7, parentID: nil, siblingIndex: 0, role: NuxieNativeSemanticRole.textField.rawValue,
            stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 0,
            bounds: CGRect(x: 20, y: 120, width: 280, height: 44), label: "Full Name", value: "Levi", hint: "",
            scrollRegion: nil
        )
        let capture = NuxieNativeSemanticCapture(
            id: UUID(),
            tree: try NuxieNativeSemanticTree(renderRevision: 1, treeVersion: 1, nodes: [node]),
            fieldsByTextRun: [:],
            scrollRegions: [],
            islandNodes: [box: 7]
        )
        controller.show(capture)
        let content = try XCTUnwrap(controller.view.subviews.first)
        XCTAssertEqual((content.accessibilityElements ?? []).count, 1)
        XCTAssertTrue((content.accessibilityElements?.first as AnyObject) === drawn)
        XCTAssertEqual(drawn.accessibilityLabel, "Full Name")
        XCTAssertEqual(drawn.accessibilityValue, "Levi")

        // accessibilityActivate focuses the drawn field.
        XCTAssertTrue(drawn.accessibilityActivate())
        XCTAssertTrue(drawn.isFirstResponder)

        // Covering the screen resigns focus and records owed focus; uncovering restores it.
        controller.reachable = false
        XCTAssertFalse(drawn.isFirstResponder)
        controller.reachable = true
        XCTAssertTrue(drawn.isFirstResponder, "uncovering screen must pay owed focus back to drawn field")

        // Covering by an in-page row removes the drawn field while covered, then restores focus when uncovered.
        controller.placeIslands([], drawnFields: [], covered: [shown])
        XCTAssertNil(controller.drawnField(for: box))
        controller.placeIslands([], drawnFields: [read], covered: [])
        let restored = try XCTUnwrap(controller.drawnField(for: box))
        XCTAssertTrue(restored.isFirstResponder, "removing in-page cover row must pay owed focus back to drawn field")
        restored.resignFirstResponder()
    }

    // MARK: - Codex Review Regressions (P1-1 through P1-4, P2-3, P2-4, P2-5, P2-6)

    @MainActor
    func test_insertText_and_replace_during_middle_composition_emit_only_replace_without_cancel() throws {
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: Hand.box(400), field: Hand.box(401), placeholder: nil, kind: .text
        )
        var edits: [NuxieNativeTextEdit] = []
        let drawn = PrimerMachineDrawnField(
            field: descriptor,
            onTextEdit: { edits.append($0); return true },
            onFocusInput: { _ in }
        )
        drawn.apply(look: Hand.look(), placeholder: nil, kind: .text, frame: Hand.frame())
        drawn.insertText("Hello World")
        // Place caret between "Hello" and " World" (offset 5), compose "ni", commit via insertText("X").
        let pos5 = try XCTUnwrap(drawn.position(from: drawn.beginningOfDocument, offset: 5))
        drawn.selectedTextRange = drawn.textRange(from: pos5, to: pos5)
        drawn.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertEqual(drawn.bufferText, "Helloni World")
        edits.removeAll()

        drawn.insertText("X")
        XCTAssertEqual(drawn.bufferText, "HelloX World")
        XCTAssertNil(drawn.markedRangeValue)
        XCTAssertEqual(edits, [.replace(descriptor.field, start: 5, end: 7, text: "X")])

        // Compose again in the middle and replace via UITextInput.replace(_:withText:).
        drawn.setMarkedText("zz", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertEqual(drawn.bufferText, "HelloXzz World")
        edits.removeAll()
        let markRange = try XCTUnwrap(drawn.markedTextRange)
        drawn.replace(markRange, withText: "Y")
        XCTAssertEqual(drawn.bufferText, "HelloXY World")
        XCTAssertNil(drawn.markedRangeValue)
        XCTAssertEqual(edits, [.replace(descriptor.field, start: 6, end: 8, text: "Y")])
    }

    @MainActor
    func test_unmarkText_past_maxCharacters_in_middle_preserves_suffix_and_emits_only_commit() throws {
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: Hand.box(410), field: Hand.box(411), placeholder: nil, kind: .text
        )
        var edits: [NuxieNativeTextEdit] = []
        let drawn = PrimerMachineDrawnField(
            field: descriptor,
            onTextEdit: { edits.append($0); return true },
            onFocusInput: { _ in }
        )
        drawn.apply(look: Hand.look(maxCharacters: 5), placeholder: nil, kind: .text, frame: Hand.frame())
        drawn.insertText("ab")
        let pos1 = try XCTUnwrap(drawn.position(from: drawn.beginningOfDocument, offset: 1))
        drawn.selectedTextRange = drawn.textRange(from: pos1, to: pos1)
        drawn.setMarkedText("123456", selectedRange: NSRange(location: 6, length: 0))
        XCTAssertEqual(drawn.bufferText, "a123456b")
        edits.removeAll()

        drawn.unmarkText()
        XCTAssertEqual(drawn.bufferText, "a123b")
        XCTAssertEqual(drawn.selectionRange, NSRange(location: 4, length: 0))
        XCTAssertNil(drawn.markedRangeValue)
        XCTAssertEqual(edits, [.commit(descriptor.field)])
    }

    @MainActor
    func test_clearing_marked_text_emits_empty_mark_not_cancel_and_deletes_selected_subrange() throws {
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: Hand.box(420), field: Hand.box(421), placeholder: nil, kind: .text
        )
        var edits: [NuxieNativeTextEdit] = []
        let drawn = PrimerMachineDrawnField(
            field: descriptor,
            onTextEdit: { edits.append($0); return true },
            onFocusInput: { _ in }
        )
        drawn.apply(look: Hand.look(), placeholder: nil, kind: .text, frame: Hand.frame())
        drawn.insertText("Hello World")
        let pos6 = try XCTUnwrap(drawn.position(from: drawn.beginningOfDocument, offset: 6))
        let pos11 = try XCTUnwrap(drawn.position(from: drawn.beginningOfDocument, offset: 11))
        drawn.selectedTextRange = drawn.textRange(from: pos6, to: pos11)
        drawn.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertEqual(drawn.bufferText, "Hello ni")
        edits.removeAll()

        // Clearing via setMarkedText("", ...) emits empty .mark, NOT .cancel.
        drawn.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(drawn.bufferText, "Hello ")
        XCTAssertNil(drawn.markedRangeValue)
        XCTAssertEqual(edits, [.mark(descriptor.field, text: "", selectionStart: 0, selectionEnd: 0)])

        // Deleting a non-empty subrange inside marked text deletes that subrange.
        drawn.setMarkedText("abcd", selectedRange: NSRange(location: 1, length: 2))
        XCTAssertEqual(drawn.bufferText, "Hello abcd")
        edits.removeAll()
        drawn.deleteBackward()
        XCTAssertEqual(drawn.bufferText, "Hello ad")
        XCTAssertEqual(drawn.markedRangeValue, NSRange(location: 6, length: 2))
        XCTAssertEqual(edits, [.mark(descriptor.field, text: "ad", selectionStart: 1, selectionEnd: 1)])

        // Backspacing the remaining marked chars down to empty emits empty .mark, NOT .cancel.
        drawn.deleteBackward()
        XCTAssertEqual(drawn.bufferText, "Hello d")
        let pos7 = try XCTUnwrap(drawn.position(from: drawn.beginningOfDocument, offset: 7))
        drawn.selectedTextRange = drawn.textRange(from: pos7, to: pos7)
        edits.removeAll()
        drawn.deleteBackward()
        XCTAssertEqual(drawn.bufferText, "Hello ")
        XCTAssertNil(drawn.markedRangeValue)
        XCTAssertEqual(edits, [.mark(descriptor.field, text: "", selectionStart: 0, selectionEnd: 0)])
    }

    @MainActor
    func test_overflow_safe_clamping_for_nsNotFound_and_extreme_offsets() throws {
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: Hand.box(430), field: Hand.box(431), placeholder: nil, kind: .text
        )
        let drawn = PrimerMachineDrawnField(
            field: descriptor,
            onTextEdit: { _ in true },
            onFocusInput: { _ in }
        )
        drawn.apply(look: Hand.look(), placeholder: nil, kind: .text, frame: Hand.frame())
        drawn.insertText("abc")

        // NSNotFound selectedRange in setMarkedText must clamp safely without overflow.
        drawn.setMarkedText("de", selectedRange: NSRange(location: NSNotFound, length: 5))
        XCTAssertEqual(drawn.bufferText, "abcde")
        XCTAssertEqual(drawn.selectionRange, NSRange(location: 5, length: 0))

        // Extreme offsets in position(from:offset:) and position(from:in:offset:) return nil without overflow.
        XCTAssertNil(drawn.position(from: drawn.endOfDocument, offset: Int.max))
        XCTAssertNil(drawn.position(from: drawn.beginningOfDocument, offset: Int.min))
        XCTAssertNil(drawn.position(from: drawn.beginningOfDocument, in: .left, offset: Int.min))
    }

    @MainActor
    func test_pendingEdits_never_leaks_when_rejected_or_when_loop_stops() throws {
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: Hand.box(440), field: Hand.box(441), placeholder: nil, kind: .text
        )
        let rejected = PrimerMachineDrawnField(
            field: descriptor,
            onTextEdit: { _ in false },
            onFocusInput: { _ in }
        )
        rejected.apply(look: Hand.look(), placeholder: nil, kind: .text, frame: Hand.frame())
        rejected.insertText("abc")
        XCTAssertEqual(rejected.pendingEdits, 0, "rejected edits must not increment pendingEdits")

        // Loop stop settles pendingTextEditCounts back to 0 on mounted drawn fields.
        let run = try FieldRun(folder: "one-input")
        let loop = PrimerMachineScreenLoop(edge: run.edge, clock: { 8000 })
        let shown = PrimerMachineShown(journey: 1, instance: 1)
        let presented = PrimerMachinePresented(shown: shown, route: "main", presentation: .cover)
        let controller = PrimerMachineScreenViewController(presenting: presented, loop: loop)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.view.setNeedsLayout()
        window.layoutIfNeeded()
        loop.screens = [controller]

        let read = PrimerMachineDrawnFieldRead(
            shown: shown,
            focus: .open,
            field: descriptor,
            frame: Hand.frame(),
            look: Hand.look(),
            state: NuxieNativeTextInputState(),
            text: "",
            placeholder: nil
        )
        controller.placeIslands([], drawnFields: [read], covered: [])
        let drawn = try XCTUnwrap(controller.drawnField(for: descriptor.box))
        drawn.insertText("hi")
        XCTAssertEqual(drawn.pendingEdits, 1)
        loop.stop()
        XCTAssertEqual(drawn.pendingEdits, 0, "loop.stop() must settle pendingEdits on mounted drawn fields")

        // Edits after loop.stop() are rejected and do not increment pendingEdits.
        drawn.insertText("!")
        XCTAssertEqual(drawn.pendingEdits, 0)
    }

    @MainActor
    func test_non_uitextinput_mutations_notify_inputDelegate_and_obscured_toggle_preserves_state() throws {
        let descriptor = PrimerMachineDrawnFieldDescriptor(
            box: Hand.box(450), field: Hand.box(451), placeholder: nil, kind: .text
        )
        let drawn = PrimerMachineDrawnField(
            field: descriptor,
            onTextEdit: { _ in true },
            onFocusInput: { _ in }
        )
        let delegate = SpyTextInputDelegate()
        drawn.inputDelegate = delegate
        var clipboard: String?
        drawn.readPasteboard = { clipboard }
        drawn.writePasteboard = { clipboard = $0 }
        drawn.hasPasteboardStrings = { clipboard != nil }
        drawn.apply(look: Hand.look(), placeholder: nil, kind: .text, frame: Hand.frame())
        let window = IslandFieldTests.window(holding: drawn)
        defer { window.isHidden = true }

        drawn.insertText("hello world")
        delegate.events.removeAll()

        drawn.selectAll(nil)
        XCTAssertEqual(delegate.events, ["selectionWillChange", "selectionDidChange"])

        delegate.events.removeAll()
        drawn.cut(nil)
        XCTAssertEqual(delegate.events, ["textWillChange", "selectionWillChange", "selectionDidChange", "textDidChange"])
        XCTAssertEqual(drawn.bufferText, "")

        delegate.events.removeAll()
        drawn.paste(nil)
        XCTAssertEqual(delegate.events, ["textWillChange", "selectionWillChange", "selectionDidChange", "textDidChange"])
        XCTAssertEqual(drawn.bufferText, "hello world")

        drawn.setMarkedText("xy", selectedRange: NSRange(location: 2, length: 0))
        delegate.events.removeAll()
        drawn.cancelComposition()
        XCTAssertEqual(delegate.events, ["textWillChange", "selectionWillChange", "selectionDidChange", "textDidChange"])
        XCTAssertEqual(drawn.bufferText, "hello world")

        // Toggling obscured on a focused field with unchanged kind flips isSecureTextEntry cleanly.
        XCTAssertTrue(drawn.becomeFirstResponder())
        XCTAssertFalse(drawn.isSecureTextEntry)
        drawn.apply(look: Hand.look(obscured: true), placeholder: nil, kind: .text, frame: Hand.frame())
        XCTAssertTrue(drawn.isSecureTextEntry)
        XCTAssertNil(drawn.accessibilityValue)
        drawn.resignFirstResponder()
    }
}

@MainActor
private final class SpyTextInputDelegate: NSObject, UITextInputDelegate {
    var events: [String] = []

    func selectionWillChange(_ textInput: (any UITextInput)?) {
        events.append("selectionWillChange")
    }

    func selectionDidChange(_ textInput: (any UITextInput)?) {
        events.append("selectionDidChange")
    }

    func textWillChange(_ textInput: (any UITextInput)?) {
        events.append("textWillChange")
    }

    func textDidChange(_ textInput: (any UITextInput)?) {
        events.append("textDidChange")
    }

    @available(iOS 18.4, *)
    func conversationContext(_ context: UIConversationContext?, didChange textInput: (any UITextInput)?) {}
}
#endif
