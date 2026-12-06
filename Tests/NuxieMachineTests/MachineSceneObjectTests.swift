#if os(iOS) && !targetEnvironment(macCatalyst)
import XCTest
import NuxMachineC
import NuxieRuntime
@testable import NuxieMachine

/// Scene objects copied from and lent back to the machine's C interface.
final class MachineSceneObjectTests: XCTestCase {
    /// A command-created scene object (`object_kind` 2, nonzero `created_id`)
    /// keeps both fields unchanged when copied into `NuxieNativeSceneObject`
    /// and lent back as `NuxMachineSceneObject`.
    ///
    /// Oracle: the header's `NuxMachineSceneObject`, whose `created_id` and
    /// `object_kind` name a command-created object for the engine.
    func test_copy_then_lend_preserves_created_id_and_object_kind() throws {
        let source = NuxMachineSceneObject(
            struct_size: UInt32(MemoryLayout<NuxMachineSceneObject>.size),
            local_id: 0,
            path: nil,
            path_len: 0,
            row_keys: nil,
            row_key_count: 0,
            created_id: 42,
            object_kind: 2
        )

        let copied = try NuxieMachineSceneObjects.copy(source)
        XCTAssertEqual(copied.localID, 0)
        XCTAssertEqual(copied.createdID, 42)
        XCTAssertEqual(copied.objectKind, 2)

        NuxieMachineSceneObjects.lend(copied) { lent in
            XCTAssertEqual(lent.pointee.struct_size, UInt32(MemoryLayout<NuxMachineSceneObject>.size))
            XCTAssertEqual(lent.pointee.local_id, 0)
            XCTAssertEqual(lent.pointee.created_id, 42)
            XCTAssertEqual(lent.pointee.object_kind, 2)
        }
    }
}
#endif
