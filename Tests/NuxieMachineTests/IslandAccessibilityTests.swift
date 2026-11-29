#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit
import XCTest
import NuxieMachine
import NuxieRuntime

/// The platform's field in the screen reader's one reading order: it takes
/// the place of the node its island's box owns, and that node's label.
///
/// Oracle: `Fixtures/one-input`, whose one `input` is labeled "Name"; the
/// engine gives an input the text field role (6).
final class IslandAccessibilityTests: XCTestCase {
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
}
#endif
