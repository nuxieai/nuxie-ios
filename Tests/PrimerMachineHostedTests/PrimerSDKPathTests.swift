#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
@_spi(Testing) @testable import Nuxie
import PrimerMachine
import PrimerMachineTestSupport
import OSLog
import UIKit
import XCTest

/// The SDK set up with the Nux host reads a profile that lists a `nux build`
/// folder, hands it to the host through its profile channel, and an event
/// the app triggers through the SDK starts that Experience: the path the
/// runtime host app's `--nuxie-nux-folder` screen takes, in this process.
@MainActor
final class PrimerSDKPathTests: XCTestCase {
    func testAnEventTheAppTriggersStartsTheExperienceItsProfileLists() async throws {
        let presenting = UIViewController()
        let window = try sceneWindow(presenting)
        let host = Hearing(PrimerHost(presentingFrom: { presenting }))
        let logs = try OSLogStore(scope: .currentProcessIdentifier)
        let since = logs.position(date: Date())

        try PrimerFolderNetwork.serve(["two-starts-first"], under: bytesFolder("two-starts-first").deletingLastPathComponent())
        let sessions = URLSessionConfiguration.ephemeral
        sessions.protocolClasses = [PrimerFolderNetwork.self]
        let configuration = NuxieConfiguration(apiKey: "nux-sdk-path")
        configuration.environment = .development
        configuration.logLevel = .debug
        configuration.testingOverrides.apiEndpoint = PrimerFolderNetwork.apiEndpoint
        configuration.testingOverrides.urlSession = URLSession(configuration: sessions)
        configuration.testingOverrides.customStoragePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("nux-sdk-path/\(UUID().uuidString)", isDirectory: true)
        configuration.nuxExperiences = host
        try NuxieSDK.shared.setup(with: configuration)
        addTeardownBlock { await NuxieSDK.shared.shutdown() }

        // An event from before the Experience opened starts nothing, so the
        // app triggers it until a page is up, as the host app does.
        let deadline = Date().addingTimeInterval(20)
        while presenting.presentedViewController == nil, Date() < deadline {
            NuxieSDK.shared.trigger("opened")
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        if presenting.presentedViewController == nil {
            let lines = try logs.getEntries(at: since).compactMap { entry -> String? in
                guard let entry = entry as? OSLogEntryLog, entry.subsystem == "io.nuxie.sdk" else { return nil }
                return "\(entry.category): \(entry.composedMessage)"
            }
            let heard = host.offers.map { "\($0.name) at \($0.at.timeIntervalSince1970)" }
            XCTFail("""
                no page after triggering opened; the host was begun \(host.begun) times, handed \
                \(host.profiles) profiles and heard \(heard); the SDK's log:
                \(lines.suffix(120).joined(separator: "\n"))
                """)
        }
        XCTAssertEqual(host.profiles.first, ["two-starts-first"], "the profile the SDK handed the host")
        window.isHidden = true
    }

    /// Reset lets go of her at once: the host hears who is here now as
    /// identity changes, before the queued transition withdraws her
    /// profile, and her page comes down.
    func testResetTellsTheHostWhoIsHereBeforeItsProfileIsWithdrawnAndHerPageGoes() async throws {
        let presenting = UIViewController()
        let window = try sceneWindow(presenting)
        let host = Hearing(PrimerHost(presentingFrom: { presenting }))

        try PrimerFolderNetwork.serve(["two-starts-first"], under: bytesFolder("two-starts-first").deletingLastPathComponent())
        let sessions = URLSessionConfiguration.ephemeral
        sessions.protocolClasses = [PrimerFolderNetwork.self]
        let configuration = NuxieConfiguration(apiKey: "nux-sdk-path")
        configuration.environment = .development
        configuration.testingOverrides.apiEndpoint = PrimerFolderNetwork.apiEndpoint
        configuration.testingOverrides.urlSession = URLSession(configuration: sessions)
        configuration.testingOverrides.customStoragePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("nux-sdk-path/\(UUID().uuidString)", isDirectory: true)
        configuration.nuxExperiences = host
        try NuxieSDK.shared.setup(with: configuration)
        addTeardownBlock { await NuxieSDK.shared.shutdown() }

        let deadline = Date().addingTimeInterval(20)
        while presenting.presentedViewController == nil, Date() < deadline {
            NuxieSDK.shared.trigger("opened")
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        XCTAssertNotNil(presenting.presentedViewController, "no page after triggering opened")
        guard case .person(let her)? = host.heard.first(where: { if case .person = $0 { true } else { false } })
        else { return XCTFail("the host was not told who is here at setup: \(host.heard)") }
        XCTAssertFalse(host.offers.isEmpty)
        XCTAssertTrue(host.offers.allSatisfy { $0.person == her }, "an event carried another person than hers")

        let before = host.heard.count
        await NuxieSDK.shared.reset()
        let after = Array(host.heard.dropFirst(before))
        guard case .person(let arriving)? = after.first else {
            return XCTFail("the host heard \(after) as reset returned, not who is here")
        }
        XCTAssertNotEqual(arriving, her)
        try await waitUntil("her page is gone") { presenting.presentedViewController == nil }

        // An event the app triggers now is committed for the arriving person.
        let since = Date()
        NuxieSDK.shared.trigger("opened")
        let arrivingOpened = { host.offers.last { $0.name == "opened" && $0.at >= since } }
        try await waitUntil("the host hears the arriving person's event") { arrivingOpened() != nil }
        XCTAssertEqual(arrivingOpened()?.person, arriving)
        window.isHidden = true
    }

    /// A track is routed as `Nuxie.track` is, the Nux runner's starts
    /// included, and nothing on the device stops an Experience from
    /// hearing its own track (UNIV-7779). `bytes/tracks-its-start` starts
    /// on `opened` and its close tracks `opened`: the host is offered that
    /// event, for her, at the close's moment, with no event from the app.
    /// Whether it starts the Experience again is the host's rule for any
    /// event, the app's own included: an offer that comes while the
    /// record's page is still going down starts nothing; one that comes
    /// once it is over starts it.
    func testAnExperiencesOwnTrackOfItsStartEventIsOfferedToTheHost() async throws {
        let presenting = UIViewController()
        let window = try sceneWindow(presenting)
        let host = Hearing(PrimerHost(presentingFrom: { presenting }))

        try PrimerFolderNetwork.serve(["tracks-its-start"],
                                   under: bytesFolder("tracks-its-start").deletingLastPathComponent())
        let sessions = URLSessionConfiguration.ephemeral
        sessions.protocolClasses = [PrimerFolderNetwork.self]
        let configuration = NuxieConfiguration(apiKey: "nux-sdk-path")
        configuration.environment = .development
        configuration.testingOverrides.apiEndpoint = PrimerFolderNetwork.apiEndpoint
        configuration.testingOverrides.urlSession = URLSession(configuration: sessions)
        configuration.testingOverrides.customStoragePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("nux-sdk-path/\(UUID().uuidString)", isDirectory: true)
        configuration.nuxExperiences = host
        try NuxieSDK.shared.setup(with: configuration)
        addTeardownBlock { await NuxieSDK.shared.shutdown() }

        let deadline = Date().addingTimeInterval(20)
        while presenting.presentedViewController == nil, Date() < deadline {
            NuxieSDK.shared.trigger("opened")
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        try await waitUntil("the note is up") {
            guard let sheet = presenting.presentedViewController as? PrimerMachineSegmentController else { return false }
            return !sheet.isBeingPresented && sheet.transitionCoordinator == nil && !sheet.modalReasons.contains(.loading)
        }
        // A track's moment is whole milliseconds.
        let closing = Date().addingTimeInterval(-0.001)
        let sheet = try XCTUnwrap(presenting.presentedViewController?.presentationController)
        sheet.delegate?.presentationControllerDidAttemptToDismiss?(sheet)

        let tracked = { host.offers.first { $0.name == "opened" && $0.at >= closing } }
        let triggered = host.offers.first { $0.name == "opened" }?.person
        try await waitUntil("its own track reaches the host") { tracked() != nil }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNotNil(triggered)
        XCTAssertEqual(tracked()?.person, triggered, "the track was offered for someone else")
        XCTAssertEqual(host.offers.filter { $0.name == "opened" && $0.at >= closing }.count, 1,
                       "the track was offered other than once")
        window.isHidden = true
    }

    /// `NuxieSDK.shared.dismiss()` closes any actively presented Nux Experience
    /// cleanly and waits until its sheet has finished dismissing.
    func testDismissClosesPresentedExperience() async throws {
        let presenting = UIViewController()
        let window = try sceneWindow(presenting)
        let host = Hearing(PrimerHost(presentingFrom: { presenting }))

        try PrimerFolderNetwork.serve(["two-starts-first"], under: bytesFolder("two-starts-first").deletingLastPathComponent())
        let sessions = URLSessionConfiguration.ephemeral
        sessions.protocolClasses = [PrimerFolderNetwork.self]
        let configuration = NuxieConfiguration(apiKey: "nux-sdk-path")
        configuration.environment = .development
        configuration.testingOverrides.apiEndpoint = PrimerFolderNetwork.apiEndpoint
        configuration.testingOverrides.urlSession = URLSession(configuration: sessions)
        configuration.testingOverrides.customStoragePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("nux-sdk-path/\(UUID().uuidString)", isDirectory: true)
        configuration.nuxExperiences = host
        try NuxieSDK.shared.setup(with: configuration)
        addTeardownBlock { await NuxieSDK.shared.shutdown() }

        let deadline = Date().addingTimeInterval(20)
        while presenting.presentedViewController == nil, Date() < deadline {
            NuxieSDK.shared.trigger("opened")
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        try await waitUntil("the experience sheet finishes presenting") {
            guard let sheet = presenting.presentedViewController else { return false }
            return !sheet.isBeingPresented && sheet.transitionCoordinator == nil
        }

        await NuxieSDK.shared.dismiss()
        try await waitUntil("the experience sheet is dismissed") {
            presenting.presentedViewController == nil
        }
        let held = await host.host.collectHeldCopiesForTesting()
        XCTAssertTrue(held.copies.isEmpty, "dismiss() must release the dismissed machine copy from have")
        window.isHidden = true
    }

    /// Setting up `NuxieSDK` without injecting `configuration.nuxExperiences`
    /// automatically wires `PrimerHost` as the default runner on iOS and presents
    /// a published Experience from the key window's top view controller.
    func testSetupWithoutExplicitRunnerWiresDefaultNuxHostAndPresentsExperience() async throws {
        let presenting = UIViewController()
        let window = try sceneWindow(presenting)
        let previousKeyWindow = window.windowScene?.windows.first(where: \.isKeyWindow)
        window.makeKeyAndVisible()
        addTeardownBlock {
            await MainActor.run {
                window.isHidden = true
                previousKeyWindow?.makeKeyAndVisible()
            }
        }

        try PrimerFolderNetwork.serve(["two-starts-first"], under: bytesFolder("two-starts-first").deletingLastPathComponent())
        let sessions = URLSessionConfiguration.ephemeral
        sessions.protocolClasses = [PrimerFolderNetwork.self]
        let configuration = NuxieConfiguration(apiKey: "nux-sdk-default-host")
        configuration.environment = .development
        configuration.logLevel = .debug
        configuration.testingOverrides.apiEndpoint = PrimerFolderNetwork.apiEndpoint
        configuration.testingOverrides.urlSession = URLSession(configuration: sessions)
        configuration.testingOverrides.customStoragePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("nux-sdk-default-host/\(UUID().uuidString)", isDirectory: true)
        XCTAssertNil(configuration.nuxExperiences)

        try NuxieSDK.shared.setup(with: configuration)
        addTeardownBlock { await NuxieSDK.shared.shutdown() }

        XCTAssertTrue(NuxieSDK.shared.activeNuxExperiences is PrimerHost, "setup(with:) must wire PrimerHost by default")

        let deadline = Date().addingTimeInterval(20)
        while presenting.presentedViewController == nil, Date() < deadline {
            NuxieSDK.shared.trigger("opened")
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        XCTAssertNotNil(presenting.presentedViewController, "default PrimerHost did not present published experience")

        await NuxieSDK.shared.dismiss()
        try await waitUntil("the experience sheet is dismissed") {
            presenting.presentedViewController == nil
        }
        window.isHidden = true
    }
}

/// The SDK's Nux runner, here the host, and what the SDK handed it.
@MainActor
private final class Hearing: PrimerExperienceRunner {
    let host: PrimerHost
    private(set) var begun = 0
    private(set) var profiles: [[String]] = []
    private(set) var offers: [PrimerEvent] = []
    /// Who it was told is here, and each withdrawal, in the order heard.
    enum Heard: Equatable {
        case person(UInt64)
        case withdraw(PrimerWithdrawal)
    }
    private(set) var heard: [Heard] = []

    init(_ host: PrimerHost) { self.host = host }

    func begin(_ services: PrimerExperienceServices) async {
        begun += 1
        await host.begin(services)
    }

    func personIs(_ person: UInt64) {
        heard.append(.person(person))
        host.personIs(person)
    }

    func personIs(_ person: UInt64, distinctId: String) {
        heard.append(.person(person))
        host.personIs(person, distinctId: distinctId)
    }

    func dismiss() async {
        await host.dismiss()
    }

    func presence(here: Bool) { host.presence(here: here) }

    func profile(_ publications: [PrimerPublication], assetBase: URL, person: UInt64, admission: UInt64) async {
        profiles.append(publications.map { String($0.plan.key.prefix { $0 != "/" }) })
        await host.profile(publications, assetBase: assetBase, person: person, admission: admission)
    }

    func withdraw(admission: UInt64, reason: PrimerWithdrawal) async {
        heard.append(.withdraw(reason))
        await host.withdraw(admission: admission, reason: reason)
    }

    func offer(_ event: PrimerEvent) async {
        offers.append(event)
        await host.offer(event)
    }

    func end() async { await host.end() }
}
#endif
