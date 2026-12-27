#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import NuxMachine
import NuxMachineTestSupport
import XCTest

/// Verifies the v0.12.0 C ABI additions wrapped by `NuxMachineSession`:
/// standalone session opening (`init(standalonePlan:)`), checkpoint `resume`,
/// `takeRoundRefusal`, `resources()` / `setResource` / `setResourceJSON`,
/// and `NuxMachineCall.library`.
final class NuxMachineStandaloneCAPITests: XCTestCase {
    private static func fixturePlan(_ name: String) throws -> Data {
        let folder = try NuxMachineSessionBytesTests.folder(name)
        return try Data(contentsOf: folder.appendingPathComponent("plan.bin"))
    }

    func testStandaloneSessionHasZeroOutboxRefusesSyncAndResumesCheckpoint() throws {
        let plan = try Self.fixturePlan("store-call")
        let session = try NuxMachineSession(standalonePlan: plan)

        XCTAssertNil(try session.takeRoundRefusal())
        XCTAssertNil(try session.askIfCurrent())

        let rows = try session.start(event: "onboarding_completed", now: 1_000)
        let productCalls = rows.compactMap { row -> NuxMachineCall? in
            guard case .call(let call) = row, call.externName == "product" else { return nil }
            return call
        }
        XCTAssertEqual(productCalls.count, 3)
        XCTAssertTrue(productCalls.allSatisfy { $0.library == "nux/store" })

        // Cloud outbox APIs are explicit no-ops on standalone sessions.
        try session.reached()
        try session.say()
        XCTAssertEqual(try session.reportSaids(), [])
        XCTAssertNil(try session.askIfCurrent())

        // Server-answer deliveries refuse atomically with serverUnavailable.
        XCTAssertThrowsError(try session.taken(through: 1)) { error in
            XCTAssertEqual(error as? NuxMachineError, .serverUnavailable)
        }

        // Persist checkpoint to disk and resume on a fresh standalone session.
        let disk = try session.disk()
        XCTAssertFalse(disk.isEmpty)

        let relaunched = try NuxMachineSession(standalonePlan: plan)
        try relaunched.restore(disk)
        let resumed = try relaunched.resume(now: 2_000)
        XCTAssertTrue(resumed.resumed)
        XCTAssertEqual(try relaunched.topRoute()?.route, "plans")
    }

    func testResourcesMetadataAndHostResourceUpdatesAndCallLibrary() throws {
        let source = """
        use device from "nux/app"
        use product from "nux/store"

        shape UserProfile
          name: string
          pro: boolean

        resource user_profile: UserProfile  needs client
        resource greeting: string  needs client

        send save_profile(name: string)  needs client

        routes nav
          home "/"

        event client opened()

        component App
          state last_name = ""
          resource yearly = product(ios="pro.yearly", android="pro:yearly")

          on opened
            begin

          action begin
            last_name = user_profile.name
            nav = push(nav, path("home"))
            save_profile(name=user_profile.name)

          view
            for e in stack(nav) key=e.id
              Home(title=greeting, subtitle=last_name, online=device.onLine)  presentation="cover"

        component Home
          props
            title: string
            subtitle: string
            online: boolean

          view
            column padding=24
              text title
              text subtitle
        """

        let session = try NuxMachineSession(
            files: [("main.pr", source)],
            assets: [],
            root: "main",
            app: "app",
            experience: "exp_resources_capi",
            version: 1
        )

        let declared = try session.resources()
        let byName = Dictionary(uniqueKeysWithValues: declared.map { ($0.name, $0) })

        let deviceInfo = try XCTUnwrap(byName["device"])
        XCTAssertEqual(deviceInfo.place, .client)
        XCTAssertFalse(deviceInfo.isHostSettable)

        let profileInfo = try XCTUnwrap(byName["user_profile"])
        XCTAssertEqual(profileInfo.place, .client)
        XCTAssertEqual(profileInfo.valueKind, .shape)
        XCTAssertFalse(profileInfo.isOptional)
        XCTAssertTrue(profileInfo.isHostSettable)

        let greetingInfo = try XCTUnwrap(byName["greeting"])
        XCTAssertEqual(greetingInfo.place, .client)
        XCTAssertEqual(greetingInfo.valueKind, .text)
        XCTAssertTrue(greetingInfo.isHostSettable)

        // Unknown resource name -> unknownResource.
        XCTAssertThrowsError(
            try session.setResource(name: "does_not_exist", value: .text("x"), now: 1_000)
        ) { error in
            XCTAssertEqual(error as? NuxMachineError, .unknownResource)
        }

        // Runtime-owned "device" -> resourceDoesNotFit.
        XCTAssertThrowsError(
            try session.setResourceJSON(name: "device", json: #"{"onLine":true}"#, now: 1_000)
        ) { error in
            XCTAssertEqual(error as? NuxMachineError, .resourceDoesNotFit)
        }

        // Type mismatch -> resourceDoesNotFit.
        XCTAssertThrowsError(
            try session.setResource(name: "greeting", value: .number(42), now: 1_000)
        ) { error in
            XCTAssertEqual(error as? NuxMachineError, .resourceDoesNotFit)
        }

        // Pre-start host resource injection succeeds.
        _ = try session.setResource(name: "greeting", value: .text("Welcome"), now: 1_000)
        _ = try session.setResourceJSON(
            name: "user_profile",
            json: #"{"name":"Alex","pro":true}"#,
            now: 1_000
        )

        let rows = try session.start(event: "opened", now: 1_100)
        XCTAssertEqual(try session.slot("last_name"), .text("Alex"))

        let calls = rows.compactMap { row -> NuxMachineCall? in
            if case .call(let call) = row { return call }
            return nil
        }
        let storeCall = try XCTUnwrap(calls.first { $0.externName == "product" })
        XCTAssertEqual(storeCall.library, "nux/store")

        let localCall = try XCTUnwrap(calls.first { $0.externName == "save_profile" })
        XCTAssertNil(localCall.library)

        // Live mid-session resource update succeeds without error.
        _ = try session.setResource(name: "greeting", value: .text("Updated"), now: 1_200)
        _ = try session.setResourceJSON(
            name: "user_profile",
            json: #"{"name":"Jordan","pro":false}"#,
            now: 1_300
        )
    }
}
#endif
