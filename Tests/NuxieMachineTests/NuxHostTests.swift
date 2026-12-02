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

    /// A host over the two folders in the profile's order `names`, begun,
    /// with both Experiences open; and the view controller it presents from.
    private func begun(_ names: [String]) async throws -> (NuxHost, UIViewController, [NuxPublication]) {
        let bytes = try NuxieMachineSessionBytesTests.folder(names[0]).deletingLastPathComponent()
        let publications = try NuxFixture.publications(names, under: bytes)
        let presenting = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = presenting
        window.isHidden = false
        self.window = window
        let host = NuxHost(presentingFrom: { presenting })
        let files = NuxFiles(directory: directory.appendingPathComponent("files"), session: .shared)
        await host.begin(NuxExperienceServices(directory: directory, files: files, store: NoStore()))
        await host.profile(publications, assetBase: bytes)
        // Open once each plan and views is on the device and read.
        for publication in publications {
            for file in [publication.plan, publication.views] {
                let place = await files.place(file.sha256)
                try await waitUntil("\(file.key) is on the device") {
                    FileManager.default.fileExists(atPath: place.path)
                }
            }
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        return (host, presenting, publications)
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

    /// After a record starts, what its device keeps is written for that
    /// Experience and plan: the SHA-256 of the Experience's id, then the
    /// plan's.
    func testARecordWritesWhatItsDeviceKeeps() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:]))
        try await waitUntil("a page is presented") { presenting.presentedViewController != nil }
        let publication = try XCTUnwrap(publications.first)
        let id = SHA256.hash(data: Data(publication.experienceId.utf8)).map { String(format: "%02x", $0) }.joined()
        let kept = directory.appendingPathComponent("disk").appendingPathComponent("\(id)-\(publication.plan.sha256)")
        try await waitUntil("the disk is written") { FileManager.default.fileExists(atPath: kept.path) }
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
