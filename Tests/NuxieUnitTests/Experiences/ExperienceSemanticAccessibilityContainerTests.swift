#if canImport(UIKit)
import CoreGraphics
import Foundation
import NuxieRuntime
import UIKit
import XCTest

final class ExperienceSemanticAccessibilityContainerTests: XCTestCase {
    @MainActor
    func testSubstitutesNativeControlsForAnyRoleWhilePreservingTextFieldSemantics() throws {
        let hostView = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let container = ExperienceSemanticAccessibilityContainer(
            view: hostView,
            focusedElement: { nil },
            moveFocus: { _ in },
            layoutChanged: {},
            pageScrolled: { _ in }
        )
        container.setActive(true)

        let nodes = [
            NuxieNativeSemanticNode(
                id: 1, parentID: nil, siblingIndex: 0, role: NuxieNativeSemanticRole.button.rawValue,
                stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 1 << NuxieNativeSemanticAction.tap.rawValue,
                bounds: CGRect(x: 20, y: 20, width: 120, height: 44), label: "Continue", value: "", hint: "",
                scrollRegion: nil
            ),
            NuxieNativeSemanticNode(
                id: 2, parentID: nil, siblingIndex: 1, role: NuxieNativeSemanticRole.slider.rawValue,
                stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 0,
                bounds: CGRect(x: 20, y: 80, width: 200, height: 32), label: "Volume", value: "50%", hint: "",
                scrollRegion: nil
            ),
            NuxieNativeSemanticNode(
                id: 3, parentID: nil, siblingIndex: 2, role: NuxieNativeSemanticRole.textField.rawValue,
                stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 0,
                bounds: CGRect(x: 20, y: 130, width: 200, height: 44), label: "Email", value: "", hint: "",
                scrollRegion: nil
            ),
            NuxieNativeSemanticNode(
                id: 4, parentID: nil, siblingIndex: 3, role: NuxieNativeSemanticRole.textField.rawValue,
                stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 0,
                bounds: CGRect(x: 20, y: 190, width: 200, height: 44), label: "Missing Input", value: "", hint: "",
                scrollRegion: nil
            ),
            NuxieNativeSemanticNode(
                id: 5, parentID: nil, siblingIndex: 4, role: NuxieNativeSemanticRole.button.rawValue,
                stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 1 << NuxieNativeSemanticAction.tap.rawValue,
                bounds: CGRect(x: 20, y: 250, width: 120, height: 44), label: "Skip", value: "", hint: "",
                scrollRegion: nil
            ),
        ]
        let capture = NuxieNativeSemanticCapture(
            id: UUID(),
            tree: try NuxieNativeSemanticTree(renderRevision: 1, treeVersion: 1, nodes: nodes),
            fieldsByTextRun: [:],
            scrollRegions: [],
            islandNodes: [:]
        )

        let nativeButton = UIButton(frame: CGRect(x: 20, y: 20, width: 120, height: 44))
        let nativeSlider = UISlider(frame: CGRect(x: 20, y: 80, width: 200, height: 32))
        let nativeTextField = UITextField(frame: CGRect(x: 20, y: 130, width: 200, height: 44))

        container.update(
            capture: capture,
            nativeControls: [1: nativeButton, 2: nativeSlider, 3: nativeTextField],
            project: { node in
                guard let traits = ExperienceSemanticAccessibilityContainer.traits(for: node) else { return nil }
                return .init(frame: node.bounds, traits: traits, value: node.value.isEmpty ? nil : node.value,
                             actions: node.actions)
            },
            submit: { _, _, _ in false }
        )

        let elements = try XCTUnwrap(hostView.accessibilityElements)
        XCTAssertEqual(elements.count, 4)
        XCTAssertTrue((elements[0] as AnyObject) === nativeButton)
        XCTAssertTrue((elements[1] as AnyObject) === nativeSlider)
        XCTAssertTrue((elements[2] as AnyObject) === nativeTextField)
        let syntheticButton = try XCTUnwrap(elements[3] as? UIAccessibilityElement)
        XCTAssertEqual(syntheticButton.accessibilityLabel, "Skip")
    }
}
#endif
