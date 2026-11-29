#if os(iOS) && !targetEnvironment(macCatalyst)
import XCTest
import NuxMachineC
@testable import NuxieMachine

/// The scene writer table the SDK hands the machine for a page's driver,
/// read from the struct the header lays out.
final class MachineWriterTableTests: XCTestCase {
    /// Every function in the table the SDK builds is filled. The machine
    /// answers `NUX_MACHINE_NULL_ARGUMENT` for a table with any function
    /// NULL, and then no presented page can be driven. A function the
    /// header gains and the SDK does not fill fails here, by its field's
    /// name.
    ///
    /// Oracle: the header's `NuxMachineSceneWriterCalls`, whose fields are
    /// read from the struct itself, and its rule that none may be NULL.
    func test_every_scene_writer_function_is_filled() {
        let calls = NuxieMachineSession.writerCalls(.engine)
        let fields = Mirror(reflecting: calls).children
        XCTAssertFalse(fields.isEmpty, "the writer table shows no fields to check")
        let unfilled = fields.compactMap { field -> String? in
            let value = Mirror(reflecting: field.value)
            guard value.displayStyle == .optional, value.children.isEmpty else { return nil }
            return field.label ?? "an unnamed field"
        }
        XCTAssertEqual(unfilled, [], "the SDK leaves these writer functions NULL")
    }
}
#endif
