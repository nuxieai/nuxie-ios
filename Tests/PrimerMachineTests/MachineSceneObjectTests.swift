#if os(iOS) && !targetEnvironment(macCatalyst)
import XCTest
import PrimerMachineC
import NuxieRuntime
@testable import PrimerMachine

/// Scene objects copied from and lent back to the machine's C interface.
final class MachineSceneObjectTests: XCTestCase {
    /// A command-created scene object (`object_kind` 2, nonzero `created_id`)
    /// keeps both fields unchanged when copied into `NuxieNativeSceneObject`
    /// and lent back as `PrimerMachineSceneObject`.
    ///
    /// Oracle: the header's `PrimerMachineSceneObject`, whose `created_id` and
    /// `object_kind` name a command-created object for the engine.
    func test_copy_then_lend_preserves_created_id_and_object_kind() throws {
        let source = PrimerMachineSceneObject(
            struct_size: UInt32(MemoryLayout<PrimerMachineSceneObject>.size),
            local_id: 0,
            path: nil,
            path_len: 0,
            row_keys: nil,
            row_key_count: 0,
            created_id: 42,
            object_kind: 2
        )

        let copied = try PrimerMachineSceneObjects.copy(source)
        XCTAssertEqual(copied.localID, 0)
        XCTAssertEqual(copied.createdID, 42)
        XCTAssertEqual(copied.objectKind, 2)

        PrimerMachineSceneObjects.lend(copied) { lent in
            XCTAssertEqual(lent.pointee.struct_size, UInt32(MemoryLayout<PrimerMachineSceneObject>.size))
            XCTAssertEqual(lent.pointee.local_id, 0)
            XCTAssertEqual(lent.pointee.created_id, 42)
            XCTAssertEqual(lent.pointee.object_kind, 2)
        }
    }

    /// A loaded press (`NUX_SCENE_COMMAND_OBJECT_LOADED`) populates `local_id`,
    /// `object_kind`, `path`, and `row_keys` on the lent `PrimerMachineSceneObject`.
    func test_scene_object_for_loaded_press_preserves_object_path_and_row_keys() throws {
        let key = Data([0x01, 0x02, 0x03])
        let press = NuxieNativePress(
            kind: .tap,
            object: NuxieNativeCommandObject(kind: NuxieNativeCommandObject.loaded, value: 19),
            path: [
                .init(artboardGlobalID: 7, localID: 2),
                .init(artboardGlobalID: 11, localID: 5),
            ],
            rowKeys: [
                .init(artboardGlobalID: 7, hostLocalID: 2, key: key),
            ]
        )

        let built = try PrimerMachineSceneObjects.sceneObject(for: press)
        XCTAssertEqual(built.localID, 19)
        XCTAssertEqual(built.createdID, 0)
        XCTAssertEqual(built.objectKind, NuxieNativeCommandObject.loaded)
        XCTAssertEqual(built.path, press.path)
        XCTAssertEqual(built.rowKeys, press.rowKeys)

        PrimerMachineSceneObjects.lend(built) { lent in
            XCTAssertEqual(lent.pointee.struct_size, UInt32(MemoryLayout<PrimerMachineSceneObject>.size))
            XCTAssertEqual(lent.pointee.local_id, 19)
            XCTAssertEqual(lent.pointee.created_id, 0)
            XCTAssertEqual(lent.pointee.object_kind, NuxieNativeCommandObject.loaded)
            XCTAssertEqual(lent.pointee.path_len, 2)
            XCTAssertEqual(lent.pointee.path?[0].artboard_global_id, 7)
            XCTAssertEqual(lent.pointee.path?[0].local_id, 2)
            XCTAssertEqual(lent.pointee.path?[1].artboard_global_id, 11)
            XCTAssertEqual(lent.pointee.path?[1].local_id, 5)
            XCTAssertEqual(lent.pointee.row_key_count, 1)
            XCTAssertEqual(lent.pointee.row_keys?[0].artboard_global_id, 7)
            XCTAssertEqual(lent.pointee.row_keys?[0].host_local_id, 2)
            let lentKey = lent.pointee.row_keys?[0].key
            XCTAssertEqual(lentKey?.len, key.count)
            if let data = lentKey?.data, let len = lentKey?.len {
                XCTAssertEqual(Data(bytes: data, count: len), key)
            } else {
                XCTFail("expected row key bytes")
            }
        }
    }

    /// A command-created press (`NUX_SCENE_COMMAND_OBJECT_ID`) populates
    /// `created_id`, `object_kind`, `path`, and `row_keys` on the lent
    /// `PrimerMachineSceneObject`.
    func test_scene_object_for_created_press_preserves_created_id_path_and_row_keys() throws {
        let key = Data("row-a".utf8)
        let press = NuxieNativePress(
            kind: .tap,
            object: NuxieNativeCommandObject(kind: NuxieNativeCommandObject.createdID, value: 99),
            path: [.init(artboardGlobalID: 3, localID: 4)],
            rowKeys: [.init(artboardGlobalID: 3, hostLocalID: 4, key: key)]
        )

        let built = try PrimerMachineSceneObjects.sceneObject(for: press)
        XCTAssertEqual(built.localID, 0)
        XCTAssertEqual(built.createdID, 99)
        XCTAssertEqual(built.objectKind, NuxieNativeCommandObject.createdID)
        XCTAssertEqual(built.path, press.path)
        XCTAssertEqual(built.rowKeys, press.rowKeys)

        PrimerMachineSceneObjects.lend(built) { lent in
            XCTAssertEqual(lent.pointee.struct_size, UInt32(MemoryLayout<PrimerMachineSceneObject>.size))
            XCTAssertEqual(lent.pointee.local_id, 0)
            XCTAssertEqual(lent.pointee.created_id, 99)
            XCTAssertEqual(lent.pointee.object_kind, NuxieNativeCommandObject.createdID)
            XCTAssertEqual(lent.pointee.path_len, 1)
            XCTAssertEqual(lent.pointee.row_key_count, 1)
        }
    }
}
#endif
