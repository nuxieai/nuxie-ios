#if os(iOS) && !targetEnvironment(macCatalyst)
import CryptoKit
import Foundation
import Nuxie
import NuxieMachine
import NuxieMachineTestSupport
import UIKit
import XCTest

/// The host runs the Experiences a profile lists from the plan and views
/// `nux build` wrote (`bytes/two-starts-first`, a sheet, and
/// `bytes/two-starts-second`, a cover; both start on `opened`), fetched from
/// the test bundle through a `file:` base, as the app's SDK would.
@MainActor
final class NuxHostTests: XCTestCase {
    private var directory: URL!
    private var window: UIWindow?

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private struct NoStore: NuxStoreService {
        func product(id: String) async throws -> NuxStoreProduct? { nil }
        func purchase(id: String) async -> NuxPurchaseStatus { .failed }
        func restore() async -> NuxPurchaseStatus { .failed }
    }

    /// A host over the folders in the profile's order `names`, begun, with
    /// each Experience open; and the app's view controller. The host
    /// presents from that controller, or with `fromTop` from what is on top
    /// of it, as the SDK's default does from the key window's.
    private func begun(_ names: [String], fromTop: Bool = false) async throws
        -> (NuxHost, UIViewController, [NuxPublication]) {
        let presenting = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = presenting
        window.isHidden = false
        self.window = window
        let host = NuxHost(presentingFrom: {
            var top = presenting
            while fromTop, let above = top.presentedViewController, !above.isBeingDismissed { top = above }
            return top
        })
        await host.begin(NuxExperienceServices(directory: directory, files: files, store: NoStore()))
        let publications = try await list(names, on: host)
        return (host, presenting, publications)
    }

    private var files: NuxFiles { NuxFiles(directory: directory.appendingPathComponent("files"), session: .shared) }

    /// List the folders `names` as the profile's publications, and wait
    /// until each Experience is open: its plan and views on the device, and
    /// read.
    private func list(_ names: [String], on host: NuxHost, admission: UInt64 = 1) async throws -> [NuxPublication] {
        let bytes = try NuxieMachineSessionBytesTests.folder(names[0]).deletingLastPathComponent()
        let publications = try NuxFixture.publications(names, under: bytes)
        await host.profile(publications, assetBase: bytes, admission: admission)
        let files = files
        for publication in publications {
            for file in [publication.plan, publication.views] {
                let place = await files.place(file.sha256)
                try await waitUntil("\(file.key) is on the device") {
                    FileManager.default.fileExists(atPath: place.path)
                }
            }
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        return publications
    }

    func testAnEventFromBeforeTheExperienceOpenedStartsNothing() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first"])
        await host.offer(NuxEvent(name: "opened", at: .distantPast, values: [:]))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(presenting.presentedViewController)
    }

    func testAnEventNoListedExperienceStartsOnStartsNothing() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first"])
        await host.offer(NuxEvent(name: "onboarding_completed", at: Date(), values: [:]))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(presenting.presentedViewController)
    }

    /// Both start on `opened`. The first in the profile's order takes the
    /// screen; the second opens no page while the first's shows.
    func testTwoStartsOnOneEventShowOnePageTheFirstListed() async throws {
        for (order, style) in [(["two-starts-first", "two-starts-second"], UIModalPresentationStyle.pageSheet),
                               (["two-starts-second", "two-starts-first"], .fullScreen)] {
            let (host, presenting, _) = try await begun(order)
            await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
            try await waitUntil("a page is presented") { presenting.presentedViewController != nil }
            try await Task.sleep(nanoseconds: 500_000_000)
            XCTAssertEqual(presenting.presentedViewController?.modalPresentationStyle, style, "\(order)")
            XCTAssertNil(presenting.presentedViewController?.presentedViewController,
                         "the second Experience presented over the first: \(order)")
            window?.isHidden = true
            window = nil
        }
    }

    /// A record that starts while another Experience's page shows opens its
    /// own once that page goes, from what is on top then: the app's own
    /// controller, not the page that was on top when it started.
    func testARecordThatStartedUnderAnotherPageShowsOnceThatPageGoes() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first"], fromTop: true)
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("the first page is presented") { presenting.presentedViewController != nil }
        let first = try XCTUnwrap(presenting.presentedViewController)
        XCTAssertEqual(first.modalPresentationStyle, .pageSheet)

        // The profile lists the second too, which starts on the next
        // `opened` while the first's sheet is on top, and opens no page.
        _ = try await list(["two-starts-first", "two-starts-second"], on: host)
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(first.presentedViewController, "the second presented over the first")

        // The person swipes the sheet down; its swipe presses Close, which
        // ends the first Experience and takes its sheet away.
        let sheet = try XCTUnwrap(first.presentationController)
        sheet.delegate?.presentationControllerDidAttemptToDismiss?(sheet)
        try await waitUntil("the second's cover is presented from the app's controller") {
            presenting.presentedViewController?.modalPresentationStyle == .fullScreen
        }
    }

    /// Once the profile is withdrawn, no listed Experience starts, and the
    /// files it named go.
    func testAWithdrawnProfileStartsNothingAndItsFilesGo() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        let plan = await files.place(try XCTUnwrap(publications.first).plan.sha256)
        await host.withdraw(admission: 2, reason: .personChanged)
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("the plan is gone") { !FileManager.default.fileExists(atPath: plan.path) }
        XCTAssertNil(presenting.presentedViewController)
    }

    /// A plan and views that could not be fetched are fetched again when a
    /// profile lists the same publication again.
    func testAPublicationWhosePlanCouldNotBeFetchedIsFetchedAgainWhenListedAgain() async throws {
        let presenting = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = presenting
        window.isHidden = false
        self.window = window
        let host = NuxHost(presentingFrom: { presenting })
        await host.begin(NuxExperienceServices(directory: directory, files: files, store: NoStore()))
        // The base holds nothing yet, so the first fetch fails.
        let base = directory.appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let built = try NuxieMachineSessionBytesTests.folder("two-starts-first")
        let publications = try NuxFixture.publications(["two-starts-first"], under: built.deletingLastPathComponent())
        await host.profile(publications, assetBase: base, admission: 1)
        try await Task.sleep(nanoseconds: 500_000_000)

        try FileManager.default.copyItem(at: built, to: base.appendingPathComponent("two-starts-first"))
        await host.profile(publications, assetBase: base, admission: 1)
        let plan = await files.place(try XCTUnwrap(publications.first).plan.sha256)
        try await waitUntil("the plan is on the device") { FileManager.default.fileExists(atPath: plan.path) }
        try await Task.sleep(nanoseconds: 200_000_000)
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("a page is presented") { presenting.presentedViewController != nil }
    }

    /// A call from an admission older than one the host heard changes
    /// nothing: a profile listed after a newer withdrawal starts nothing and
    /// fetches nothing. One from the same admission is heard.
    func testACallFromASupersededAdmissionChangesNothing() async throws {
        let presenting = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = presenting
        window.isHidden = false
        self.window = window
        let host = NuxHost(presentingFrom: { presenting })
        await host.begin(NuxExperienceServices(directory: directory, files: files, store: NoStore()))
        let bytes = try NuxieMachineSessionBytesTests.folder("two-starts-first").deletingLastPathComponent()
        let publications = try NuxFixture.publications(["two-starts-first"], under: bytes)
        let plan = await files.place(try XCTUnwrap(publications.first).plan.sha256)

        await host.withdraw(admission: 2, reason: .personChanged)
        await host.profile(publications, assetBase: bytes, admission: 1)
        try await Task.sleep(nanoseconds: 500_000_000)
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(presenting.presentedViewController)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.path), "a superseded profile's plan was fetched")

        _ = try await list(["two-starts-first"], on: host, admission: 2)
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("a page is presented") { presenting.presentedViewController != nil }
    }

    /// Once the SDK shuts down, a running record's page goes and no event
    /// starts anything; a later setup begins the host afresh and its
    /// Experiences start again.
    func testEndTakesARecordsPageAwayAndALaterBeginRunsAfresh() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first"])
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("a page is presented") { presenting.presentedViewController != nil }

        await host.end()
        try await waitUntil("the page is gone") { presenting.presentedViewController == nil }
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(presenting.presentedViewController, "an event started a record after the end")

        await host.begin(NuxExperienceServices(directory: directory, files: files, store: NoStore()))
        _ = try await list(["two-starts-first"], on: host)
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("a page is presented again") { presenting.presentedViewController != nil }
    }

    // MARK: A record's states

    /// queued, then over: a record waiting its turn whose publication is no
    /// longer listed never starts, while the one starting ahead of it runs on.
    func testAQueuedRecordWhosePublicationGoesBeforeItsTurnNeverStarts() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first", "two-starts-second"])
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        await host.withdraw(admission: 2, reason: .locale)
        try await waitUntil("the first's sheet is presented") {
            presenting.presentedViewController?.modalPresentationStyle == .pageSheet
        }
        try close(presenting)
        try await waitUntil("the sheet is gone") { presenting.presentedViewController == nil }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(presenting.presentedViewController, "the queued record started after its publication went")
    }

    /// started, then over: once a record has ended and shows nothing, its
    /// Experience starts again.
    func testARecordThatEndedLetsItsExperienceStartAgain() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first"])
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("a page is presented") { presenting.presentedViewController != nil }
        try close(presenting)
        try await waitUntil("the page is gone") { presenting.presentedViewController == nil }
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("a page is presented again") { presenting.presentedViewController != nil }
    }

    /// leaving: a record whose publication the profile replaced runs on, and
    /// its Experience starts nothing new until it is over.
    func testARecordOfAReplacedPublicationRunsOnAndHoldsItsExperience() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("a page is presented") { presenting.presentedViewController != nil }
        let sheet = try XCTUnwrap(presenting.presentedViewController)

        // The same publication under another base is listed anew.
        let base = directory.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let built = try NuxieMachineSessionBytesTests.folder("two-starts-first")
        try FileManager.default.copyItem(at: built, to: base.appendingPathComponent("two-starts-first"))
        await host.profile(publications, assetBase: base, admission: 1)
        try await Task.sleep(nanoseconds: 500_000_000)
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(presenting.presentedViewController === sheet, "the leaving record's sheet went")
        XCTAssertNil(sheet.presentedViewController, "a second record of the Experience started")

        try close(presenting)
        try await waitUntil("the sheet is gone") { presenting.presentedViewController == nil }
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("the new publication's record presents") { presenting.presentedViewController != nil }
    }

    /// ended at once: when the person changes, her record ends and its page
    /// goes, and the arriving person's same Experience starts.
    func testWhenThePersonChangesHerRecordEndsAtOnceAndTheArrivingPersonsStarts() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first"])
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("her page is presented") { presenting.presentedViewController != nil }

        await host.withdraw(admission: 2, reason: .personChanged)
        try await waitUntil("her page is gone") { presenting.presentedViewController == nil }

        _ = try await list(["two-starts-first"], on: host, admission: 3)
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("the arriving person's page is presented") { presenting.presentedViewController != nil }
    }

    /// Not ended: when the same person signs in, her record runs on.
    func testWhenTheSamePersonSignsInHerRecordRunsOn() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first"])
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("her page is presented") { presenting.presentedViewController != nil }
        let sheet = try XCTUnwrap(presenting.presentedViewController)

        await host.withdraw(admission: 2, reason: .signedIn)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(presenting.presentedViewController === sheet && !sheet.isBeingDismissed,
                      "her page went when she signed in")
    }

    /// starting, then ended: an end that comes while a record is starting
    /// returns only once that start has stopped, and the record never runs:
    /// nothing is presented and nothing is written to its disk.
    func testAnEndDuringAStartLeavesNothingRunning() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        for _ in 0..<3 { await Task.yield() }
        await host.end()
        let kept = disk(of: try XCTUnwrap(publications.first))
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.path), "the record ran after the end returned")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertNil(presenting.presentedViewController)
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.path), "the record ran after the end")
    }

    /// After a record starts, what its device keeps is written for that
    /// Experience and plan: the SHA-256 of the Experience's id, then the
    /// plan's.
    func testARecordWritesWhatItsDeviceKeeps() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("a page is presented") { presenting.presentedViewController != nil }
        let kept = disk(of: try XCTUnwrap(publications.first))
        try await waitUntil("the disk is written") { FileManager.default.fileExists(atPath: kept.path) }
    }

    /// Where the host writes what the device keeps for `publication`'s
    /// Experience and plan: the SHA-256 of the Experience's id, then the
    /// plan's.
    private func disk(of publication: NuxPublication) -> URL {
        let id = SHA256.hash(data: Data(publication.experienceId.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("disk").appendingPathComponent("\(id)-\(publication.plan.sha256)")
    }

    /// The person swipes down the sheet on top of `presenting`; its swipe
    /// presses Close, which ends that record.
    private func close(_ presenting: UIViewController) throws {
        let sheet = try XCTUnwrap(presenting.presentedViewController?.presentationController)
        sheet.delegate?.presentationControllerDidAttemptToDismiss?(sheet)
    }
}

/// Wait, a little at a time, until `done`, or fail the test after `seconds`.
@MainActor
private func waitUntil(_ what: String, seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line,
                       _ done: () throws -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while try !done() {
        guard Date() < deadline else { return XCTFail("timed out waiting until \(what)", file: file, line: line) }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
}
#endif
