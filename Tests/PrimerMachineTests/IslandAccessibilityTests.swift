#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit
import XCTest
import PrimerMachine
import NuxieRuntime

/// The platform's field in the screen reader's one reading order: it takes
/// the place of the node its island's box owns, and that node's label.
///
/// Oracle: `Fixtures/one-input`, whose one `input` is labeled "Name"; the
/// engine gives an input the text field role (6). `Fixtures/inputs-in-and-out-of-scroll`
/// holds "Name" inside a `scroll` and "Email" below it.
final class IslandAccessibilityTests: XCTestCase {
    /// `inputs-in-and-out-of-scroll` drawn, its fields placed and its
    /// semantic snapshot shown. The reader's focus on the "Name" field,
    /// inside the `scroll`, reaches the Screen as focus on Name's node
    /// does: the Screen will bring that node into view, and stops when
    /// focus leaves. A scroll gesture on it goes where the node's scroll
    /// gestures go, with Name's node; one on "Email", under no `scroll`,
    /// goes nowhere and answers false.
    @MainActor
    func test_the_reader_s_focus_and_scroll_on_a_field_reach_the_screen() async throws {
        let run = try FieldRun(folder: "inputs-in-and-out-of-scroll")
        let loop = PrimerMachineScreenLoop(edge: run.edge, clock: { run.advance() })
        var window: UIWindow?
        do {
            let frame = try await run.begin(platformControls: true)
            let shown = try await run.shown()
            let reads = try XCTUnwrap(frame.islands[shown], "the frame read no islands: \(frame.islands)")
            let name = try IslandEdgeTests.island(at: 120, in: reads)
            let mail = try IslandEdgeTests.island(at: 420, in: reads)
            let controller = PrimerMachineScreenViewController(presenting: try await run.presented(), loop: loop)
            let shownWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window = shownWindow
            shownWindow.rootViewController = controller
            shownWindow.isHidden = false
            controller.view.setNeedsLayout()
            shownWindow.layoutIfNeeded()
            controller.placeFields(reads, covered: frame.covered[shown] ?? [])
            let nameField = try XCTUnwrap(controller.field(for: name.island.box), "no field over Name")
            let mailField = try XCTUnwrap(controller.field(for: mail.island.box), "no field over Email")

            let runtime = try await run.player()
            _ = try await Pixels.render(runtime, width: 780, height: 1688, scale: 2, capturesSemantics: false)
            let capture = try await runtime.captureSemantics(islands: [name.island.box, mail.island.box])
            let nameID = try XCTUnwrap(capture.islandNodes[name.island.box], "Name's box owns no node")
            let nameNode = try XCTUnwrap(capture.tree.nodes.first { $0.id == nameID }, "no node \(nameID)")
            XCTAssertNotNil(nameNode.scrollRegion, "Name's node is not inside the scroll")
            let mailID = try XCTUnwrap(capture.islandNodes[mail.island.box], "Email's box owns no node")
            let mailNode = try XCTUnwrap(capture.tree.nodes.first { $0.id == mailID }, "no node \(mailID)")
            XCTAssertNil(mailNode.scrollRegion, "Email's node is inside a scroll")
            controller.show(capture)

            nameField.accessibilityElementDidBecomeFocused()
            XCTAssertEqual(controller.screenReaderScrolling.target, nameID)
            nameField.accessibilityElementDidLoseFocus()
            XCTAssertNil(controller.screenReaderScrolling.target)
            XCTAssertFalse(mailField.accessibilityScroll(.down))

            // Where Name's scroll gestures go, heard here.
            var asked: [(UInt32, UIAccessibilityScrollDirection)] = []
            nameField.read(as: nameNode, focused: nil, scroll: { node, direction in
                asked.append((node, direction))
                return true
            })
            XCTAssertTrue(nameField.accessibilityScroll(.down))
            XCTAssertEqual(asked.map(\.0), [nameID])
            XCTAssertEqual(asked.map(\.1), [.down])

            loop.stop()
            shownWindow.isHidden = true
            try await run.close()
        } catch {
            loop.stop()
            window?.isHidden = true
            try? await run.close()
            throw error
        }
    }

    /// `one-input` drawn, its field placed, and the frame's semantic
    /// snapshot shown: the field stands for the input's node, once, named
    /// "Name", and no element of the engine's is named "Name" beside it.
    @MainActor
    func test_the_field_takes_its_node_s_place_and_label() async throws {
        let door = try await FieldDoor.open()
        do {
            let box = door.read.island.box
            let runtime = try await door.run.player()
            _ = try await Pixels.render(runtime, width: 780, height: 1688, scale: 2, capturesSemantics: false)
            let capture = try await runtime.captureSemantics(islands: [box])
            let id = try XCTUnwrap(capture.islandNodes[box], "the island's box owns no node: \(capture.islandNodes)")
            let node = try XCTUnwrap(capture.tree.nodes.first { $0.id == id }, "no node \(id)")
            XCTAssertEqual(node.role, NuxieNativeSemanticRole.textField.rawValue)
            XCTAssertEqual(node.role, 6)
            XCTAssertEqual(node.label, "Name")

            door.controller.show(capture)
            let content = try XCTUnwrap(door.controller.view.subviews.first, "the Screen's page")
            let elements = content.accessibilityElements ?? []
            let field = door.field
            XCTAssertEqual(elements.filter { ($0 as AnyObject) === field }.count, 1, "\(elements)")
            let othersNamed = elements.filter { element in
                (element as AnyObject) !== field && (element as? NSObject)?.accessibilityLabel == "Name"
            }
            XCTAssertEqual(othersNamed.count, 0, "\(othersNamed)")
            XCTAssertEqual(field.accessibilityLabel, "Name")
            try await door.close()
        } catch {
            try? await door.close()
            throw error
        }
    }

    /// Wave 3 prep (UNIV-7520 / UNIV-7170): `ExperienceSemanticAccessibilityContainer`
    /// substitutes `nativeControls[node.id]` for any semantic role present in
    /// `nativeControls` (button, switch, slider, textField), while omitting
    /// textField nodes that lack a native control and projecting other roles
    /// without native controls as synthetic semantic elements.
    @MainActor
    func test_accessibility_container_substitutes_native_controls_for_any_role() throws {
        let hostView = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let container = ExperienceSemanticAccessibilityContainer(
            view: hostView, focusedElement: { nil }, moveFocus: { _ in }, layoutChanged: {}, pageScrolled: { _ in }
        )
        container.setActive(true)

        let nodes = [
            NuxieNativeSemanticNode(
                id: 1, parentID: nil, siblingIndex: 0, role: NuxieNativeSemanticRole.button.rawValue,
                stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 1 << NuxieNativeSemanticAction.tap.rawValue,
                bounds: CGRect(x: 20, y: 20, width: 120, height: 44), label: "Native Button", value: "", hint: "",
                scrollRegion: nil
            ),
            NuxieNativeSemanticNode(
                id: 2, parentID: nil, siblingIndex: 1, role: NuxieNativeSemanticRole.switchControl.rawValue,
                stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 1 << NuxieNativeSemanticAction.tap.rawValue,
                bounds: CGRect(x: 20, y: 80, width: 60, height: 32), label: "Notifications", value: "", hint: "",
                scrollRegion: nil
            ),
            NuxieNativeSemanticNode(
                id: 3, parentID: nil, siblingIndex: 2, role: NuxieNativeSemanticRole.textField.rawValue,
                stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 0,
                bounds: CGRect(x: 20, y: 130, width: 200, height: 44), label: "Unbacked Input", value: "", hint: "",
                scrollRegion: nil
            ),
            NuxieNativeSemanticNode(
                id: 4, parentID: nil, siblingIndex: 3, role: NuxieNativeSemanticRole.button.rawValue,
                stateFlags: 0, traitFlags: 0, headingLevel: 0, actions: 1 << NuxieNativeSemanticAction.tap.rawValue,
                bounds: CGRect(x: 20, y: 190, width: 120, height: 44), label: "Drawn Button", value: "", hint: "",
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
        let nativeSwitch = UISwitch(frame: CGRect(x: 20, y: 80, width: 60, height: 32))
        container.update(
            capture: capture,
            nativeControls: [1: nativeButton, 2: nativeSwitch],
            project: { PrimerMachineScreenViewController.projection(for: $0, on: hostView.bounds) },
            submit: { _, _, _ in false }
        )

        let elements = try XCTUnwrap(hostView.accessibilityElements)
        XCTAssertEqual(elements.count, 3)
        XCTAssertTrue((elements[0] as AnyObject) === nativeButton)
        XCTAssertTrue((elements[1] as AnyObject) === nativeSwitch)
        let drawn = try XCTUnwrap(elements[2] as? UIAccessibilityElement)
        XCTAssertEqual(drawn.accessibilityLabel, "Drawn Button")
    }
}
#endif
