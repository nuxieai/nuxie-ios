#if os(iOS) && !targetEnvironment(macCatalyst)
import XCTest
import NuxMachineC
@testable import NuxieMachine

/// What the SDK sends the machine as the client's environment, read from
/// the struct the header lays out.
final class MachineEnvironmentTests: XCTestCase {
    /// An environment built with its defaults says the app places none of
    /// its own text fields, so the Experience draws its fields itself, and
    /// it is sized as the header's struct is.
    ///
    /// Oracle: the header's `NuxMachineEnvironment`, whose
    /// `platform_controls` a host that places no fields leaves false.
    func test_environment_sends_platform_controls_false() {
        let carried = NuxieMachineEnvironment(dark: false, textSize: 17).carried
        XCTAssertEqual(carried.platform_controls, false)
        XCTAssertEqual(carried.struct_size, UInt32(MemoryLayout<NuxMachineEnvironment>.size))
    }
}
#endif
