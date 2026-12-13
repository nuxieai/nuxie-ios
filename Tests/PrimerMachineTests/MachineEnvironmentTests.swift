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
        let env = PrimerMachine.PrimerMachineEnvironment(dark: false, textSize: 17)
        env.withCarried { carried in
            XCTAssertEqual(carried.platform_controls, false)
            XCTAssertEqual(carried.struct_size, UInt32(MemoryLayout<PrimerMachineC.PrimerMachineEnvironment>.size))
        }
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
        environment.withCarried { carried in
            XCTAssertEqual(carried.platform_controls, true)
        }
    }

    /// Whether the person asked to reduce motion is carried in its own
    /// field: false unless set, true when set, and the struct is sized as
    /// the header's.
    ///
    /// Oracle: the header's `PrimerMachineEnvironment`, where `reduce_motion`
    /// follows the eleven weights and `locale`/`platform` follow `reduce_motion`.
    func test_environment_carries_reduce_motion() {
        var environment = PrimerMachine.PrimerMachineEnvironment(dark: false, textSize: 17)
        XCTAssertFalse(environment.reduceMotion)
        environment.withCarried { carried in
            XCTAssertEqual(carried.reduce_motion, false)
        }
        environment.reduceMotion = true
        environment.withCarried { carried in
            XCTAssertEqual(carried.reduce_motion, true)
            XCTAssertEqual(carried.struct_size, UInt32(MemoryLayout<PrimerMachineC.PrimerMachineEnvironment>.size))
        }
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
        reduced.withCarried { carried in
            XCTAssertEqual(carried.reduce_motion, true)
        }
        var same = reduced
        same.reduceMotion = false
        XCTAssertEqual(same, still)
    }

    /// The environment carries BCP-47 `locale` (normalized with `-`) and
    /// `platform` (`"ios"` by default) across the C ABI with live UTF-8 bytes
    /// for the duration of `withCarried`.
    @MainActor
    func test_environment_carries_locale_and_platform() {
        let env = PrimerMachineSheetPresenter.environment(
            dark: false,
            in: nil,
            reduceMotion: false,
            locale: "fr_CA"
        )
        XCTAssertEqual(env.locale, "fr-CA")
        XCTAssertEqual(env.platform, "ios")
        let calendarTag = PrimerMachineEnvironment.normalizeLocaleTag("en_US@calendar=japanese")
        XCTAssertFalse(calendarTag.contains("@"), "BCP-47 tag must not contain ICU '@' keyword syntax: \(calendarTag)")
        XCTAssertFalse(calendarTag.contains("_"), "BCP-47 tag must not contain underscores: \(calendarTag)")
        XCTAssertTrue(calendarTag.hasPrefix("en-US"), "expected en-US prefix, got: \(calendarTag)")
        env.withCarried { carried in
            let localeBytes = UnsafeBufferPointer(start: carried.locale.ptr, count: carried.locale.len)
            let platformBytes = UnsafeBufferPointer(start: carried.platform.ptr, count: carried.platform.len)
            XCTAssertEqual(String(decoding: localeBytes, as: UTF8.self), "fr-CA")
            XCTAssertEqual(String(decoding: platformBytes, as: UTF8.self), "ios")
        }
    }
}
#endif
