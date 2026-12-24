#if os(iOS) && !targetEnvironment(macCatalyst)
import CryptoKit
import Foundation
import Nuxie
import NuxEngine
import NuxMachine
import NuxMachineTestSupport
import UIKit
import XCTest

/// The host runs the Experiences a profile lists from the plan and views
/// `nux build` wrote (`bytes/two-starts-first`, a sheet, and
/// `bytes/two-starts-second`, a cover; both start on `opened`), fetched from
/// the runtime host app's bundle through a `file:` base, as the app's SDK
/// would. The tests run in the host app, so the pages they present come
/// up in its scene and go as a person's would.
@MainActor
final class PrimerHostTests: XCTestCase {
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

    private struct NoStore: PrimerStoreService {
        func product(id: String) async throws -> PrimerStoreProduct? { nil }
        func purchase(id: String, for person: UInt64, from publication: PrimerPublication) async -> PrimerPurchaseStatus {
            .failed
        }
        func restore(for person: UInt64) async -> PrimerPurchaseStatus { .failed }
    }

    /// This install's id, the same for every host in a test.
    private let install = UUID()

    /// What the host works through here: this test's folder, no store, this
    /// test's install, and `tracks`, by default tracks that go nowhere.
    private func services(tracks: any PrimerTrackService = NoTracks()) -> PrimerExperienceServices {
        PrimerExperienceServices(directory: directory, files: files, store: NoStore(), install: install,
                              tracks: tracks)
    }

    private struct NoTracks: PrimerTrackService {
        func capture(_ track: PrimerTrack) async -> Bool { true }
    }

    /// A host over the folders in the profile's order `names`, begun, with
    /// each Experience open; and the app's view controller, which the host
    /// presents from.
    private func begun(_ names: [String], tracks: any PrimerTrackService = NoTracks()) async throws
        -> (PrimerHost, UIViewController, [PrimerPublication]) {
        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let host = PrimerHost(presentingFrom: { presenting })
        await host.begin(services(tracks: tracks))
        let publications = try await list(names, on: host)
        return (host, presenting, publications)
    }

    /// The event `opened`, at `at`, committed for `person` (her, unless
    /// named).
    private func opened(at: Date = Date(), by person: UInt64 = her) -> PrimerEvent {
        PrimerEvent(name: "opened", at: at, values: [:], person: person)
    }

    private var files: PrimerFiles { PrimerFiles(directory: directory.appendingPathComponent("files"), session: .shared) }

    /// List the folders `names` as the profile's publications, and wait
    /// until each Experience is open: its plan and views on the device, and
    /// read.
    private func list(_ names: [String], on host: PrimerHost, admission: UInt64 = 1,
                      person: UInt64 = her) async throws -> [PrimerPublication] {
        let bytes = try bytesFolder(names[0]).deletingLastPathComponent()
        let publications = try PrimerFixture.publications(names, under: bytes)
        await host.profile(publications, assetBase: bytes, person: person, admission: admission)
        let files = files
        for publication in publications {
            let file = publication.plan
            let place = await files.place(file.sha256)
            try await waitUntil("\(file.key) is on the device") {
                FileManager.default.fileExists(atPath: place.path)
            }
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        return publications
    }

    func testAnEventFromBeforeTheExperienceOpenedStartsNothing() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first"])
        await host.offer(opened(at: .distantPast))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(presenting.presentedViewController)
    }

    func testAnEventNoListedExperienceStartsOnStartsNothing() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first"])
        await host.offer(PrimerEvent(name: "onboarding_completed", at: Date(), values: [:], person: her))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(presenting.presentedViewController)
    }

    /// An event captured for another person than the one whose profile is
    /// listed starts nothing, as one that arrives after she has gone and
    /// before her profile is withdrawn; hers does.
    func testAnEventOfAnotherPersonStartsNothing() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first"])
        await host.offer(opened(by: him))
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(presenting.presentedViewController, "his event started her Experience")
        await host.offer(opened())
        try await waitUntil("her page is presented") { presenting.presentedViewController != nil }
    }

    /// What the device kept stays when the host begins, until a profile
    /// says which publications to keep: a relaunch restores it. Once the
    /// profile goes, it goes.
    func testWhatTheDeviceKeptStaysUntilAProfileSays() async throws {
        let bytes = try bytesFolder("two-starts-first").deletingLastPathComponent()
        let publication = try XCTUnwrap(PrimerFixture.publications(["two-starts-first"], under: bytes).first)
        let kept = disk(of: publication)
        try FileManager.default.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: kept)
        let host = PrimerHost(presentingFrom: { nil })
        await host.begin(services())
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), "the host's beginning let the disk go")

        await host.withdraw(admission: 1, reason: .cleared)
        try await waitUntil("the disk is gone") { !FileManager.default.fileExists(atPath: kept.path) }
    }

    /// Both start on `opened`. The first in the profile's order takes the
    /// screen; the second opens no page over it.
    func testTwoStartsOnOneEventShowOnePageTheFirstListed() async throws {
        for (order, style) in [(["two-starts-first", "two-starts-second"], UIModalPresentationStyle.pageSheet),
                               (["two-starts-second", "two-starts-first"], .fullScreen)] {
            let (host, presenting, _) = try await begun(order)
            await host.offer(opened())
            try await waitUntil("a page is presented") { presenting.presentedViewController != nil }
            try await Task.sleep(nanoseconds: 500_000_000)
            XCTAssertEqual(presenting.presentedViewController?.modalPresentationStyle, style, "\(order)")
            XCTAssertNil(presenting.presentedViewController?.presentedViewController,
                         "the second Experience presented over the first: \(order)")
            window?.isHidden = true
            window = nil
        }
    }

    /// Once the profile is withdrawn, no listed Experience starts, and the
    /// files it named go.
    func testAWithdrawnProfileStartsNothingAndItsFilesGo() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        let plan = await files.place(try XCTUnwrap(publications.first).plan.sha256)
        await host.withdraw(admission: 2, reason: .cleared)
        await host.offer(opened())
        try await waitUntil("the plan is gone") { !FileManager.default.fileExists(atPath: plan.path) }
        XCTAssertNil(presenting.presentedViewController)
    }

    /// The files a withdrawn profile no longer names are gone by the time
    /// the host's end returns: the end waits for the last prune, so none
    /// runs after it.
    func testTheFilesNoProfileNamesAreGoneWhenTheEndReturns() async throws {
        let (host, _, publications) = try await begun(["two-starts-first"])
        let publication = try XCTUnwrap(publications.first)
        let plan = await files.place(publication.plan.sha256)
        await host.withdraw(admission: 2, reason: .cleared)
        await host.end()
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.path), "the plan was still there after the end")
    }

    /// The end prunes nothing, as a kill. A stored file nothing names, as
    /// one a closing listing's fetch wrote after the end would be, stays
    /// through the next begin, and goes with the first profile after it,
    /// which keeps only what it lists.
    func testAFileNothingNamesGoesWithTheFirstProfileAfterTheNextBegin() async throws {
        let (host, _, _) = try await begun(["two-starts-first"])
        await host.end()
        let stray = await files.place(String(repeating: "c", count: 64))
        try Data("a file no publication names".utf8).write(to: stray)

        await host.begin(services())
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stray.path), "the begin pruned before any profile")

        _ = try await list(["two-starts-first"], on: host)
        try await waitUntil("the file nothing names is gone") { !FileManager.default.fileExists(atPath: stray.path) }
    }

    /// A plan and views that could not be fetched are fetched again when a
    /// profile lists the same publication again.
    func testAPublicationWhosePlanCouldNotBeFetchedIsFetchedAgainWhenListedAgain() async throws {
        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let host = PrimerHost(presentingFrom: { presenting })
        await host.begin(services())
        // The base holds nothing yet, so the first fetch fails.
        let base = directory.appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let built = try bytesFolder("two-starts-first")
        let publications = try PrimerFixture.publications(["two-starts-first"], under: built.deletingLastPathComponent())
        await host.profile(publications, assetBase: base, person: her,admission: 1)
        try await Task.sleep(nanoseconds: 500_000_000)

        try FileManager.default.copyItem(at: built, to: base.appendingPathComponent("two-starts-first"))
        await host.profile(publications, assetBase: base, person: her,admission: 1)
        let plan = await files.place(try XCTUnwrap(publications.first).plan.sha256)
        try await waitUntil("the plan is on the device") { FileManager.default.fileExists(atPath: plan.path) }
        try await Task.sleep(nanoseconds: 200_000_000)
        await host.offer(opened())
        try await waitUntil("a page is presented") { presenting.presentedViewController != nil }
    }

    /// A call from an admission older than one the host heard changes
    /// nothing: a profile listed after a newer withdrawal starts nothing and
    /// fetches nothing. One from the same admission is heard.
    func testACallFromASupersededAdmissionChangesNothing() async throws {
        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let host = PrimerHost(presentingFrom: { presenting })
        await host.begin(services())
        let bytes = try bytesFolder("two-starts-first").deletingLastPathComponent()
        let publications = try PrimerFixture.publications(["two-starts-first"], under: bytes)
        let plan = await files.place(try XCTUnwrap(publications.first).plan.sha256)

        await host.withdraw(admission: 2, reason: .personChanged)
        await host.profile(publications, assetBase: bytes, person: her,admission: 1)
        try await Task.sleep(nanoseconds: 500_000_000)
        await host.offer(opened())
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(presenting.presentedViewController)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.path), "a superseded profile's plan was fetched")

        _ = try await list(["two-starts-first"], on: host, admission: 2)
        await host.offer(opened())
        try await waitUntil("a page is presented") { presenting.presentedViewController != nil }
    }

    /// Once the SDK shuts down, a running record's page goes, here one still
    /// coming up, and no event starts anything, while what its device kept
    /// stays, as a kill leaves it; a later setup begins the host afresh and
    /// an Experience its profile lists starts. (The one that ran takes back
    /// what its device kept, and what it does then is the server's record's
    /// to decide; with no server here, that is not this test's.)
    func testEndTakesARecordsPageAwayAndALaterBeginRunsAfresh() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        let kept = disk(of: try XCTUnwrap(publications.first))
        await host.offer(opened())
        try await waitUntil("a page is presented") { presenting.presentedViewController != nil }

        await host.end()
        try await waitUntil("the page is gone") { presenting.presentedViewController == nil }
        await host.offer(opened())
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(presenting.presentedViewController, "an event started a record after the end")
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), "the end let go of what the device kept")

        await host.begin(services())
        _ = try await list(["two-starts-second"], on: host)
        await host.offer(opened())
        try await waitUntil("a page is presented again") { presenting.presentedViewController != nil }
    }

    /// closing: a record ended at once while its page is still coming up is
    /// kept until UIKit has taken that page down, so the end, which waits
    /// for every closing record, returns only then. Oracle: UIKit's own
    /// `presentedViewController`.
    func testTheEndReturnsOnlyOnceAPageStillComingUpIsDown() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first"])
        await host.offer(opened())
        try await waitUntil("her page is coming up") { presenting.presentedViewController?.isBeingPresented == true }
        await host.end()
        XCTAssertNil(presenting.presentedViewController, "the end returned while her page was still up")
    }

    // MARK: A record's states

    /// When the profile goes for a locale change, the record starting runs
    /// on to its end, and the one queued behind it, whose publication went
    /// before its turn, shows nothing. (Here the queued one would be
    /// declined `not_clear` even if it started; telling the two apart needs
    /// an entry with `within`, UNIV-7705.)
    func testWhenTheLocaleChangesTheStartingRecordRunsOnAndTheQueuedOneShowsNothing() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first", "two-starts-second"])
        await host.offer(opened())
        await host.withdraw(admission: 2, reason: .locale)
        try await waitUntil("the first's sheet is presented") {
            presenting.presentedViewController?.modalPresentationStyle == .pageSheet
        }
        try await close(presenting)
        try await waitUntil("the sheet is gone") { presenting.presentedViewController == nil }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertNil(presenting.presentedViewController, "the queued record showed a page")
    }

    /// queued, then started as the world is at its turn: of two records on
    /// one event, the second's turn comes once the first's sheet shows, so
    /// its session is told the screen is not clear and its entry, which
    /// needs a client and has no `within`, does not start. It opens no page,
    /// even once the sheet goes.
    func testARecordIsToldWhetherTheScreenIsClearAsItIsAtItsTurn() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first", "two-starts-second"])
        await host.offer(opened())
        try await waitUntil("the first's sheet is presented") {
            presenting.presentedViewController?.modalPresentationStyle == .pageSheet
        }
        // Each Experience's device writes its disk from its launch, before
        // any record, so the host's own count says the second's turn came.
        try await waitUntil("the second's turn came") { host.recordsStarted == 2 }
        try await close(presenting)
        try await waitUntil("the sheet is gone") { presenting.presentedViewController == nil }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertNil(presenting.presentedViewController, "the second started as if the screen were clear")
    }

    /// started, then over: once a record has ended and shows nothing, its
    /// Experience starts again.
    func testARecordThatEndedLetsItsExperienceStartAgain() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first"])
        await host.offer(opened())
        try await waitUntil("a page is presented") { presenting.presentedViewController != nil }
        try await close(presenting)
        try await waitUntil("the page is gone") { presenting.presentedViewController == nil }
        await host.offer(opened())
        try await waitUntil("a page is presented again") { presenting.presentedViewController != nil }
    }

    /// leaving: a record whose publication the profile replaced runs on, and
    /// its Experience starts nothing new until it is over.
    func testARecordOfAReplacedPublicationRunsOnAndHoldsItsExperience() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        await host.offer(opened())
        try await waitUntil("a page is presented") { presenting.presentedViewController != nil }
        let sheet = try XCTUnwrap(presenting.presentedViewController)

        // The same publication under another base is listed anew.
        let base = directory.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let built = try bytesFolder("two-starts-first")
        try FileManager.default.copyItem(at: built, to: base.appendingPathComponent("two-starts-first"))
        await host.profile(publications, assetBase: base, person: her,admission: 1)
        try await Task.sleep(nanoseconds: 500_000_000)
        await host.offer(opened())
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(presenting.presentedViewController === sheet, "the leaving record's sheet went")
        XCTAssertNil(sheet.presentedViewController, "a second record of the Experience started")

        try await close(presenting)
        try await waitUntil("the sheet is gone") { presenting.presentedViewController == nil }
        await host.offer(opened())
        try await waitUntil("the new publication's record presents") { presenting.presentedViewController != nil }
    }

    /// ended at once: when identity says someone else is here, her record
    /// ends and its page goes, and the arriving person's same Experience
    /// starts once his profile is listed after the change's withdrawal.
    func testWhenThePersonChangesHerRecordEndsAtOnceAndTheArrivingPersonsStarts() async throws {
        let (host, presenting, _) = try await begun(["two-starts-first"])
        await host.offer(opened())
        try await waitUntil("her page is presented") { presenting.presentedViewController != nil }

        host.personIs(him)
        try await waitUntil("her page is gone") { presenting.presentedViewController == nil }

        await host.withdraw(admission: 2, reason: .personChanged)
        _ = try await list(["two-starts-first"], on: host, admission: 3, person: him)
        await host.offer(opened(by: him))
        try await waitUntil("the arriving person's page is presented") { presenting.presentedViewController != nil }
    }

    /// `personIs` is the one owner of a change of person: the change's
    /// withdrawal, heard after the arriving person's profile was admitted,
    /// only moves the admission on. His listing stays, his record runs on,
    /// and a profile from before the withdrawal changes nothing.
    func testALatePersonChangeWithdrawalLeavesTheArrivingPersonsListingAndRecord() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        host.personIs(him)
        _ = try await list(["two-starts-first"], on: host, admission: 2, person: him)
        await host.offer(opened(by: him))
        try await waitUntil("his page is presented") { presenting.presentedViewController != nil }
        let sheet = try XCTUnwrap(presenting.presentedViewController)
        let kept = disk(of: try XCTUnwrap(publications.first), for: him)
        try await waitUntil("his disk is written") { FileManager.default.fileExists(atPath: kept.path) }

        await host.withdraw(admission: 3, reason: .personChanged)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(presenting.presentedViewController === sheet, "the withdrawal ended his record")
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), "the withdrawal let his disk go")
        let plan = await files.place(try XCTUnwrap(publications.first).plan.sha256)
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.path), "the withdrawal let his listing go")

        await host.profile(publications, assetBase: try bytesFolder("two-starts-first").deletingLastPathComponent(),
                           person: him, admission: 2)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(presenting.presentedViewController === sheet, "a superseded profile changed his record")
    }

    /// Not ended: when the same person signs in, her record runs on, and
    /// once her signed-in profile is listed, under her new distinct ID and
    /// the same person key, it still runs and what she kept stays hers.
    func testWhenTheSamePersonSignsInHerRecordRunsOn() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        let kept = disk(of: try XCTUnwrap(publications.first))
        await host.offer(opened())
        try await waitUntil("her page is presented") { presenting.presentedViewController != nil }
        let sheet = try XCTUnwrap(presenting.presentedViewController)
        try await waitUntil("her disk is written") { FileManager.default.fileExists(atPath: kept.path) }

        await host.withdraw(admission: 2, reason: .signedIn)
        _ = try await list(["two-starts-first"], on: host, admission: 3, person: her)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(presenting.presentedViewController === sheet && !sheet.isBeingDismissed,
                      "her page went when she signed in")
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), "what she kept went when she signed in")
    }

    /// Ended at once, as after a kill, when identity says someone else is
    /// here, with no withdrawal heard: her page goes, what she kept goes,
    /// and her listing goes with them. Nothing of hers that arrives after
    /// starts anything or writes any disk: an event committed for her, a
    /// profile of hers handed in before identity moved on, or an event of
    /// hers once his profile is listed. His own event starts his.
    func testWhenSomeoneElseIsHereNothingOfHersActsForHim() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        let publication = try XCTUnwrap(publications.first)
        let hers = disk(of: publication)
        let his = disk(of: publication, for: him)
        await host.offer(opened())
        try await waitUntil("her page is presented") { presenting.presentedViewController != nil }
        try await waitUntil("her disk is written") { FileManager.default.fileExists(atPath: hers.path) }

        host.personIs(him)
        try await waitUntil("her page is gone") { presenting.presentedViewController == nil }
        XCTAssertFalse(FileManager.default.fileExists(atPath: hers.path), "what she kept stayed for him")

        // Her event, delivered late: her listing went with her.
        await host.offer(opened())
        // Her profile, handed in before identity moved on.
        await host.profile(publications, assetBase: try bytesFolder("two-starts-first").deletingLastPathComponent(),
                           person: her, admission: 2)
        await host.offer(opened())
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(presenting.presentedViewController, "something of hers started an Experience after she went")
        XCTAssertFalse(FileManager.default.fileExists(atPath: hers.path), "her disk came back")
        XCTAssertFalse(FileManager.default.fileExists(atPath: his.path), "her event wrote his disk")

        _ = try await list(["two-starts-first"], on: host, admission: 3, person: him)
        // His device writes his disk from its launch, so the host's own
        // count says whether her event started a record of his.
        let started = host.recordsStarted
        await host.offer(opened())
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(presenting.presentedViewController, "her event started his listed Experience")
        XCTAssertEqual(host.recordsStarted, started, "her event started a record of his")

        await host.offer(opened(by: him))
        try await waitUntil("his page is presented") { presenting.presentedViewController != nil }
        try await waitUntil("his disk is written") { FileManager.default.fileExists(atPath: his.path) }
    }

    /// Withdrawn at once: a sign-in held her profile, then someone else is
    /// here before any withdrawal of hers is heard. What she kept goes, and
    /// her page with it.
    func testSomeoneElseAfterASignInLetsGoOfWhatWasHeldForHer() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        let hers = disk(of: try XCTUnwrap(publications.first))
        await host.offer(opened())
        try await waitUntil("her page is presented") { presenting.presentedViewController != nil }
        try await waitUntil("her disk is written") { FileManager.default.fileExists(atPath: hers.path) }

        await host.withdraw(admission: 2, reason: .signedIn)
        host.personIs(him)
        try await waitUntil("her page is gone") { presenting.presentedViewController == nil }
        XCTAssertFalse(FileManager.default.fileExists(atPath: hers.path), "what was held for her stayed")
    }

    /// After a kill between the identity moving on and the withdrawal, the
    /// device still holds what she kept. On the next launch identity says he
    /// is here: her disk goes before any profile is heard, and is never his.
    func testADiskKeptForAnotherPersonGoesWhenTheNextLaunchSaysHeIsHere() async throws {
        let bytes = try bytesFolder("two-starts-first").deletingLastPathComponent()
        let publication = try XCTUnwrap(PrimerFixture.publications(["two-starts-first"], under: bytes).first)
        let hers = disk(of: publication)
        try FileManager.default.createDirectory(at: hers.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: hers)

        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let host = PrimerHost(presentingFrom: { presenting })
        await host.begin(services())
        host.personIs(him)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hers.path), "her disk stayed once he was here")

        _ = try await list(["two-starts-first"], on: host, person: him)
        await host.offer(opened(by: him))
        try await waitUntil("his page is presented") { presenting.presentedViewController != nil }
        let his = disk(of: publication, for: him)
        try await waitUntil("his disk is written") { FileManager.default.fileExists(atPath: his.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: hers.path), "her disk came back")
    }

    /// starting, then ended: an end that comes while a record is starting
    /// returns only once that start has stopped, and the record never runs
    /// after it: nothing is presented and its disk is not written again.
    /// (Telling a session the environment as its start runs writes the disk
    /// too, so the disk can be there before the end returns.)
    func testAnEndDuringAStartLeavesNothingRunning() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        await host.offer(opened())
        for _ in 0..<3 { await Task.yield() }
        await host.end()
        let kept = disk(of: try XCTUnwrap(publications.first))
        let atTheEnd = try? Data(contentsOf: kept)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertNil(presenting.presentedViewController, "the record presented a page after the end")
        XCTAssertEqual(try? Data(contentsOf: kept), atTheEnd, "the record ran after the end returned")
    }

    /// What an Experience's device keeps is written for that Experience
    /// and plan (the SHA-256 of the Experience's id, then the plan's) from
    /// its launch, before any record: the launch says she is here and
    /// reaches the server, and the disk is written after each
    /// (`nux_machine.h`, THE DEVICE AND THE SERVER, step 1). A record then
    /// writes it again.
    func testTheDeviceWritesWhatItKeepsFromItsLaunch() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first"])
        let kept = disk(of: try XCTUnwrap(publications.first))
        try await waitUntil("the disk is written") { FileManager.default.fileExists(atPath: kept.path) }
        let launched = try Data(contentsOf: kept)
        await host.offer(opened())
        try await waitUntil("a page is presented") { presenting.presentedViewController != nil }
        try await waitUntil("the record writes the disk again") { (try? Data(contentsOf: kept)) != launched }
    }

    // MARK: Tracks

    /// `bytes/tracks-on-close` shows a note on `opened`; its close tracks
    /// `note_closed` with `{"plan":"monthly"}` and ends. The track reaches
    /// the track service once, for her, with the Experience's id, and under
    /// the id its parts give ([`PrimerTrackID`]) as a new session reads them
    /// back from the disk the host wrote. The deliveries after it list the
    /// same track again; none is captured again.
    func testClosingTheNoteCapturesItsTrackOnceUnderTheIdItsPartsGive() async throws {
        let sink = TrackSink()
        let (host, presenting, publications) = try await begun(["tracks-on-close"], tracks: sink)
        let publication = try XCTUnwrap(publications.first)
        await host.offer(opened())
        try await waitUntil("the note is presented") { presenting.presentedViewController != nil }
        XCTAssertEqual(sink.captured, [], "a track was captured before any was made")

        try await close(presenting)
        try await waitUntil("its close is captured") { !sink.captured.isEmpty }
        try await waitUntil("the page is gone") { presenting.presentedViewController == nil }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(sink.captured.count, 1, "\(sink.captured)")
        let closed = try XCTUnwrap(sink.captured.first)
        XCTAssertEqual(closed.name, "note_closed")
        XCTAssertEqual(closed.properties, #"{"plan":"monthly"}"#)
        XCTAssertEqual(closed.experienceId, publication.experienceId)
        XCTAssertEqual(closed.person, her)

        let listed = try tracksKept(on: publication)
        XCTAssertEqual(listed.map(\.name), ["note_closed"], "the disk the host wrote does not hold the track")
        let parts = try XCTUnwrap(listed.first)
        XCTAssertEqual(closed.eventId, PrimerTrackID.make(
            install: install, experience: publication.experienceId, event: parts.name, properties: parts.properties,
            record: parts.record, generation: parts.generation, counter: parts.counter, at: parts.at))
        XCTAssertEqual(closed.at, Date(timeIntervalSince1970: Double(parts.at) / 1000), "the moment is not the step's")
        await host.end()
    }

    /// A kill after the disk is written and before the track is captured
    /// loses nothing: the next launch's host, over the same disk and
    /// install, captures the same track under the same id as the
    /// Experience opens, with no event to start it. Here the first launch's
    /// capture failed, as one the kill stopped would never have been made.
    func testATrackNotCapturedBeforeTheEndIsCapturedUnderTheSameIdOnTheNextLaunch() async throws {
        let failing = TrackSink(captures: false)
        let (first, presenting, publications) = try await begun(["tracks-on-close"], tracks: failing)
        await first.offer(opened())
        try await waitUntil("the note is presented") { presenting.presentedViewController != nil }
        try await close(presenting)
        try await waitUntil("its capture was tried") { !failing.captured.isEmpty }
        try await waitUntil("the page is gone") { presenting.presentedViewController == nil }
        await first.end()
        let tried = try XCTUnwrap(failing.captured.first)

        let sink = TrackSink()
        let next = PrimerHost(presentingFrom: { presenting })
        await next.begin(services(tracks: sink))
        _ = try await list(["tracks-on-close"], on: next)
        try await waitUntil("the kept track is captured") { !sink.captured.isEmpty }
        XCTAssertEqual(sink.captured, [tried], "the next launch captured another track, or under another id")
        XCTAssertNil(presenting.presentedViewController, "reading the kept track started the Experience")
        XCTAssertEqual(try tracksKept(on: try XCTUnwrap(publications.first)).count, 1)
        await next.end()
    }

    /// The same kill, and the next launch's profile no longer lists that
    /// publication (here `bytes/tracks-its-start` alone), as when it was
    /// replaced: the prune reads the disk's tracks by the plan and views
    /// said beside it, and the disk stays until the track is captured under
    /// the same id. A launch whose capture fails too leaves the disk for
    /// the launch after.
    func testATrackNotCapturedBeforeTheEndIsCapturedWhenTheNextLaunchNoLongerListsItsPublication() async throws {
        let failing = TrackSink(captures: false)
        let (first, presenting, publications) = try await begun(["tracks-on-close"], tracks: failing)
        await first.offer(opened())
        try await waitUntil("the note is presented") { presenting.presentedViewController != nil }
        try await close(presenting)
        try await waitUntil("its capture was tried") { !failing.captured.isEmpty }
        try await waitUntil("the page is gone") { presenting.presentedViewController == nil }
        await first.end()
        let tried = try XCTUnwrap(failing.captured.first)
        let kept = disk(of: try XCTUnwrap(publications.first))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), "the first launch's disk is not there")

        let failingAgain = TrackSink(captures: false)
        let second = PrimerHost(presentingFrom: { presenting })
        await second.begin(services(tracks: failingAgain))
        _ = try await list(["tracks-its-start"], on: second)
        try await waitUntil("the second launch tried the disk's track") { !failingAgain.captured.isEmpty }
        await second.end()
        XCTAssertEqual(Set(failingAgain.captured.map(\.eventId)), [tried.eventId],
                       "each prune of the second launch tried the disk's one track again")
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), "a disk whose track was not captured went")

        let sink = TrackSink()
        let next = PrimerHost(presentingFrom: { presenting })
        await next.begin(services(tracks: sink))
        _ = try await list(["tracks-its-start"], on: next)
        try await waitUntil("the track of the disk that goes is captured") { !sink.captured.isEmpty }
        try await waitUntil("the disk goes once its track is captured") {
            !FileManager.default.fileExists(atPath: kept.path)
        }
        XCTAssertEqual(sink.captured, [tried], "the next launch captured another track, or under another id")
        await next.end()
    }

    /// The tracks of `publication`'s disk for her, read back by a session of
    /// its own plan and views.
    private func tracksKept(on publication: PrimerPublication) throws -> [NuxMachineTrack] {
        let folder = try bytesFolder(String(publication.plan.key.prefix { $0 != "/" }))
        let session = try NuxMachineSession(plan: Data(contentsOf: folder.appendingPathComponent("plan.bin")))
        try session.restore(Data(contentsOf: disk(of: publication)))
        return try session.tracks()
    }

    /// A profile that no longer lists an Experience, with no record of it
    /// running, lets its device go and its disk with it; the disk of an
    /// Experience still listed stays. Oracle: the host keeps the disk of
    /// each listed publication and each open record's, and no other.
    func testADeviceLetGoByAProfileTakesItsDiskWithIt() async throws {
        let (host, _, publications) = try await begun(["two-starts-first", "two-starts-second"])
        let first = disk(of: publications[0])
        let second = disk(of: publications[1])
        try await waitUntil("both devices write their disks") {
            FileManager.default.fileExists(atPath: first.path) && FileManager.default.fileExists(atPath: second.path)
        }
        _ = try await list(["two-starts-second"], on: host, admission: 2)
        try await waitUntil("the first's disk goes") { !FileManager.default.fileExists(atPath: first.path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path), "the disk of a listed Experience went")
        await host.end()
    }

    /// Where the host writes what the device keeps for `person` on
    /// `publication`'s Experience and plan: the SHA-256 of the person's key
    /// and of the Experience's id, then the plan's.
    private func disk(of publication: PrimerPublication, for person: UInt64 = her) -> URL {
        let id = SHA256.hash(data: Data(publication.experienceId.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("disk")
            .appendingPathComponent("\(person)-\(id)-\(publication.plan.sha256)")
    }

    /// The person swipes down the sheet on top of `presenting`, once it is up
    /// and its page drawn (one still coming up or loading takes no swipe);
    /// its swipe presses Close, which ends that record.
    private func close(_ presenting: UIViewController) async throws {
        let segment = { presenting.presentedViewController as? NuxMachineSegmentController }
        try await waitUntil("the sheet is up") {
            guard let sheet = segment() else { return false }
            return !sheet.isBeingPresented && sheet.transitionCoordinator == nil && !sheet.modalReasons.contains(.loading)
        }
        if let sheet = segment(), sheet.isBeingPresented || sheet.transitionCoordinator != nil
            || sheet.modalReasons.contains(.loading) {
            XCTFail("""
                the sheet is not up: being presented \(sheet.isBeingPresented), in a transition \
                \(sheet.transitionCoordinator != nil), held \(sheet.modalReasons), its pages wait for files \
                \(sheet.pages.map(\.waitsForFiles)), in a window \(sheet.viewIfLoaded?.window != nil)
                """)
        }
        let sheet = try XCTUnwrap(presenting.presentedViewController?.presentationController)
        sheet.delegate?.presentationControllerDidAttemptToDismiss?(sheet)
    }

    /// UNIV-7301: `PrimerHost` wires `presenter.onIslandUnplaced` into
    /// `PrimerTrackService` as a non-fatal `island.unplaced` Experience event,
    /// deduped once per `(showing, island)`, resetting on a new showing, never
    /// carrying field text, and ending/dismissing nothing.
    func testUnplacedIslandCapturesNonFatalExperienceEventOncePerShowingAndDismissesNothing() async throws {
        let sink = TrackSink()
        let (host, presenting, publications) = try await begun(["two-starts-first"], tracks: sink)
        defer { Task { await host.end() } }
        let experienceID = try XCTUnwrap(publications.first?.experienceId)
        await host.offer(opened())
        try await waitUntil("the sheet is presented") {
            presenting.presentedViewController is NuxMachineSegmentController
        }
        let presenter = try XCTUnwrap(host.presenter(experienceID))
        let box = NuxieNativeSceneObject(localID: 7, path: [], rowKeys: [])
        let showing1 = NuxMachineShown(journey: 1, instance: 1)
        let showing2 = NuxMachineShown(journey: 1, instance: 2)
        let event1 = NuxMachineUnplacedIsland(shown: showing1, box: box, path: "7")
        let event2 = NuxMachineUnplacedIsland(shown: showing2, box: box, path: "7")

        // Duplicate callbacks for the same (showing, island) dedupe to one capture.
        presenter.onIslandUnplaced?(event1)
        presenter.onIslandUnplaced?(event1)
        try await waitUntil("first island.unplaced captured") {
            sink.captured.filter { $0.name == "island.unplaced" }.count == 1
        }

        // A new showing resets deduplication.
        presenter.onIslandUnplaced?(event2)
        try await waitUntil("second island.unplaced captured") {
            sink.captured.filter { $0.name == "island.unplaced" }.count == 2
        }

        let unplaced = sink.captured.filter { $0.name == "island.unplaced" }
        XCTAssertEqual(unplaced.count, 2)
        XCTAssertEqual(unplaced.map(\.experienceId), [experienceID, experienceID])
        XCTAssertEqual(unplaced.map(\.person), [her, her])
        XCTAssertNotEqual(unplaced[0].eventId, unplaced[1].eventId)
        XCTAssertEqual(unplaced[0].properties, #"{"instance":1,"island":"7","journey":1}"#)
        XCTAssertEqual(unplaced[1].properties, #"{"instance":2,"island":"7","journey":1}"#)

        // Non-fatal: presenter stays open and sheet remains presented.
        if case .open = presenter.status.record {
            // expected
        } else {
            XCTFail("island.unplaced ended the record: \(presenter.status.record)")
        }
        XCTAssertNotNil(presenting.presentedViewController, "island.unplaced dismissed the sheet")
    }

    /// A remote preview `Show` push must keep the currently showing sheet visible while the
    /// target publication's `.nux` plan is still downloading, then cleanly tear down the old
    /// sheet and present the new one once the plan opens.
    func testPresentPreviewExperienceWaitsForNewPlanBeforeDismissingOpenSheet() async throws {
        let (host, presenting, firstPubs) = try await begun(["two-starts-first"])
        defer { Task { await host.end() } }
        let firstId = try XCTUnwrap(firstPubs.first?.experienceId)
        await host.offer(opened())
        try await waitUntil("initial pageSheet is presented") {
            presenting.presentedViewController?.modalPresentationStyle == .pageSheet
        }

        // Stage a replacement catalog pointing at an empty base directory so `two-starts-second`
        // cannot open yet.
        let base = directory.appendingPathComponent("preview-delayed-base", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let secondBuilt = try bytesFolder("two-starts-second")
        let secondPubs = try PrimerFixture.publications(
            ["two-starts-second"],
            under: secondBuilt.deletingLastPathComponent()
        )
        let secondId = try XCTUnwrap(secondPubs.first?.experienceId)
        XCTAssertNotEqual(firstId, secondId)

        await host.profile(secondPubs, assetBase: base, person: her, admission: 2)
        await host.presentPreviewExperience(secondId)
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertEqual(
            presenting.presentedViewController?.modalPresentationStyle,
            .pageSheet,
            "current sheet must stay visible until replacement preview plan finishes opening"
        )

        // Deliver the replacement files and re-list so `two-starts-second` opens.
        try FileManager.default.copyItem(at: secondBuilt, to: base.appendingPathComponent("two-starts-second"))
        await host.profile(secondPubs, assetBase: base, person: her, admission: 2)
        try await waitUntil("replacement fullScreen preview experience is presented") {
            presenting.presentedViewController?.modalPresentationStyle == .fullScreen
        }
    }

    /// Replacing an already-open sheet (or re-showing the same Experience on a fresh preview push)
    /// must await full teardown before presenting so UIKit never drops the replacement presentation.
    func testPresentPreviewExperienceAwaitsFullTeardownWhenReplacingAndReopeningSheet() async throws {
        let (host, presenting, publications) = try await begun(["two-starts-first", "two-starts-second"])
        defer { Task { await host.end() } }
        let secondId = try XCTUnwrap(publications.last?.experienceId)

        await host.offer(opened())
        try await waitUntil("initial pageSheet is presented") {
            guard let vc = presenting.presentedViewController else { return false }
            return vc.modalPresentationStyle == .pageSheet && !vc.isBeingPresented && vc.transitionCoordinator == nil
        }

        await host.presentPreviewExperience(secondId)
        try await waitUntil("replacement fullScreen sheet is presented") {
            guard let vc = presenting.presentedViewController else { return false }
            return vc.modalPresentationStyle == .fullScreen && !vc.isBeingPresented && vc.transitionCoordinator == nil
        }
        let firstSecondVC = try XCTUnwrap(presenting.presentedViewController)

        // Pushing `Show` again for the same Experience cleanly dismisses and re-presents a fresh sheet.
        await host.presentPreviewExperience(secondId)
        try await waitUntil("same Experience re-presented as a fresh sheet") {
            guard let vc = presenting.presentedViewController else { return false }
            return vc !== firstSecondVC
                && vc.modalPresentationStyle == .fullScreen
                && !vc.isBeingPresented
                && vc.transitionCoordinator == nil
        }
    }
}

/// A track service that keeps each track it is handed, in order, and says
/// it captured it, or, made with `captures: false`, that it did not.
private final class TrackSink: PrimerTrackService, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [PrimerTrack] = []
    private let captures: Bool

    init(captures: Bool = true) {
        self.captures = captures
    }

    var captured: [PrimerTrack] { lock.withLock { kept } }

    func capture(_ track: PrimerTrack) async -> Bool {
        lock.withLock { kept.append(track) }
        return captures
    }
}

/// The person whose profile the host tests list, and another, as the
/// device's keys for them; his begins with hers.
private let her: UInt64 = 1
private let him: UInt64 = 11

/// The folder `bytes/<name>` the runtime host app bundles, as the machine
/// suite's bundle does.
func bytesFolder(_ name: String) throws -> URL {
    let manifest = try XCTUnwrap(Bundle.main.url(forResource: "manifest", withExtension: "json",
                                                 subdirectory: "bytes/\(name)"),
                                 "the runtime host app carries bytes/\(name)")
    return manifest.deletingLastPathComponent()
}

/// A window at a phone's size in the host app's scene, with `root` as its
/// root, shown. A page presented from a window outside any scene, as in
/// the machine's hostless suite, is never in a window itself and stays
/// mid-presentation.
@MainActor
func sceneWindow(_ root: UIViewController) throws -> UIWindow {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
                              "the host app has no window scene")
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    window.rootViewController = root
    window.isHidden = false
    return window
}

/// Wait, a little at a time, until `done`, or fail the test after `seconds`.
@MainActor
func waitUntil(_ what: String, seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line,
                       _ done: () throws -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while try !done() {
        guard Date() < deadline else { return XCTFail("timed out waiting until \(what)", file: file, line: line) }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
}
#endif
