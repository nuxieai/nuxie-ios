import CoreGraphics
import Foundation
import XCTest
@testable import NuxieRuntime

/// Unit tests covering the Wave 3 runtime bridge types (`NuxieNativePressKind.slide`,
/// `NuxieNativeTextEdit`, `NuxieNativeTextInputState`, `NuxieNativeTextInputRect`).
final class NuxieNativeRuntimeTextEditTests: XCTestCase {
    func test_slide_press_kind_and_value_preserve_normalized_position() {
        XCTAssertEqual(NuxieNativePressKind.slide.rawValue, 4)
        let press = NuxieNativePress(
            kind: .slide,
            object: NuxieNativeCommandObject(kind: NuxieNativeCommandObject.createdID, value: 99),
            value: 0.625
        )
        XCTAssertEqual(press.kind, .slide)
        XCTAssertEqual(press.value, 0.625, accuracy: 1e-6)
        XCTAssertNil(press.text)
    }

    func test_text_edit_factories_populate_utf16_ranges_and_kinds() {
        let target = NuxieNativeSceneObject(
            localID: 0, path: [], rowKeys: [], createdID: 42, objectKind: NuxieNativeCommandObject.createdID
        )
        XCTAssertEqual(NuxieNativeTextEdit.focus(target).kind, .focus)
        XCTAssertEqual(NuxieNativeTextEdit.blur(target).kind, .blur)

        let select = NuxieNativeTextEdit.select(target, start: 2, end: 5)
        XCTAssertEqual(select.kind, .select)
        XCTAssertEqual(select.selectionStart, 2)
        XCTAssertEqual(select.selectionEnd, 5)

        let replace = NuxieNativeTextEdit.replace(target, start: 1, end: 3, text: "hi")
        XCTAssertEqual(replace.kind, .replace)
        XCTAssertEqual(replace.rangeStart, 1)
        XCTAssertEqual(replace.rangeEnd, 3)
        XCTAssertEqual(replace.text, "hi")

        let mark = NuxieNativeTextEdit.mark(target, text: "nihon", selectionStart: 0, selectionEnd: 5)
        XCTAssertEqual(mark.kind, .mark)
        XCTAssertEqual(mark.text, "nihon")
        XCTAssertEqual(mark.selectionStart, 0)
        XCTAssertEqual(mark.selectionEnd, 5)

        XCTAssertEqual(NuxieNativeTextEdit.commit(target).kind, .commit)
        XCTAssertEqual(NuxieNativeTextEdit.cancel(target).kind, .cancel)
    }

    func test_text_input_state_and_rect_value_semantics() {
        let state = NuxieNativeTextInputState(
            renderRevision: 7,
            focused: true,
            obscured: false,
            utf16Length: 10,
            selectionStart: 2,
            selectionEnd: 6,
            markedRange: 2..<6
        )
        XCTAssertEqual(state.renderRevision, 7)
        XCTAssertTrue(state.focused)
        XCTAssertFalse(state.obscured)
        XCTAssertEqual(state.markedRange, 2..<6)

        let rect = NuxieNativeTextInputRect(
            rect: CGRect(x: 10, y: 20, width: 30, height: 18),
            isRightToLeft: true,
            containsStart: true,
            containsEnd: false
        )
        XCTAssertEqual(rect.rect, CGRect(x: 10, y: 20, width: 30, height: 18))
        XCTAssertTrue(rect.isRightToLeft)
        XCTAssertTrue(rect.containsStart)
        XCTAssertFalse(rect.containsEnd)
    }
}
