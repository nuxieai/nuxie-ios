#if os(iOS) && !targetEnvironment(macCatalyst)
import UIKit
import XCTest
import PrimerMachineC
@testable import PrimerMachine

/// What the SDK sends the machine as the client's environment, read from
/// the struct the header lays out.
final class MachineEnvironmentTests: XCTestCase {
    /// An environment built with its defaults says the app places none of
    /// its own text fields, so the Experience draws its fields itself, and
    /// it is sized as the header's struct is.
    ///
    /// Oracle: the header's `PrimerMachineEnvironment`, whose
    /// `platform_controls` a host that places no fields leaves false.
    func test_environment_sends_platform_controls_false() {
        let carried = PrimerMachine.PrimerMachineEnvironment(dark: false, textSize: 17).carried
        XCTAssertEqual(carried.platform_controls, false)
        XCTAssertEqual(carried.struct_size, UInt32(MemoryLayout<PrimerMachineC.PrimerMachineEnvironment>.size))
    }

    /// The presenter places the platform's own field over each `input`
    /// island, so the environment it builds says so, and the Experience
    /// hides its own copy of each field.
    ///
    /// Oracle: the header's `PrimerMachineEnvironment`, whose
    /// `platform_controls` a host that places fields sets true.
    @MainActor
    func test_the_presenter_tells_the_session_it_places_fields() {
        let environment = PrimerMachineSheetPresenter.environment(dark: false, in: nil, reduceMotion: false)
        XCTAssertTrue(environment.platformControls)
        XCTAssertEqual(environment.carried.platform_controls, true)
    }

    /// Whether the person asked to reduce motion is carried in its own
    /// field: false unless set, true when set, and the struct is sized as
    /// the header's, which ends with that field.
    ///
    /// Oracle: the header's `PrimerMachineEnvironment`, whose last field is
    /// `reduce_motion`, true when the person has asked the device to reduce
    /// motion.
    func test_environment_carries_reduce_motion() {
        var environment = PrimerMachine.PrimerMachineEnvironment(dark: false, textSize: 17)
        XCTAssertFalse(environment.reduceMotion)
        XCTAssertEqual(environment.carried.reduce_motion, false)
        environment.reduceMotion = true
        let carried = environment.carried
        XCTAssertEqual(carried.reduce_motion, true)
        XCTAssertEqual(carried.struct_size, UInt32(MemoryLayout<PrimerMachineC.PrimerMachineEnvironment>.size))
        XCTAssertEqual(MemoryLayout<PrimerMachineC.PrimerMachineEnvironment>.offset(of: \PrimerMachineC.PrimerMachineEnvironment.reduce_motion),
                       MemoryLayout<PrimerMachineC.PrimerMachineEnvironment>.offset(of: \PrimerMachineC.PrimerMachineEnvironment.style_weights)!
                           + 11 * MemoryLayout<Double>.size,
                       "reduce_motion is not the field after the eleven weights")
    }

    /// The environment the presenter builds carries the value it is given
    /// for Reduce Motion, and nothing else in it changes with it.
    ///
    /// Oracle: the header's `reduce_motion`, which the host tells and the
    /// session reads.
    @MainActor
    func test_the_presenter_tells_reduce_motion_as_given() {
        let still = PrimerMachineSheetPresenter.environment(dark: false, in: nil, reduceMotion: false)
        let reduced = PrimerMachineSheetPresenter.environment(dark: false, in: nil, reduceMotion: true)
        XCTAssertFalse(still.reduceMotion)
        XCTAssertTrue(reduced.reduceMotion)
        XCTAssertEqual(reduced.carried.reduce_motion, true)
        var same = reduced
        same.reduceMotion = false
        XCTAssertEqual(same, still)
    }
}
#endif
