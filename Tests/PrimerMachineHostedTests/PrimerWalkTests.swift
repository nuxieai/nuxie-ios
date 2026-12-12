#if os(iOS) && !targetEnvironment(macCatalyst)
import CryptoKit
import Foundation
@testable import Nuxie
@testable import PrimerMachine
import PrimerMachineTestSupport
import UIKit
import XCTest

/// The host's walks with the server, against a fake server in this target
/// that hears each request and answers with the bytes the conversation's
/// byte form pins. The oracles:
///
/// - the order: `primer_machine.h` (THE DEVICE AND THE SERVER, steps 1 to 5)
///   in the order the parent's client host names (`order.rs`: `LAUNCH`,
///   `CLOSE`);
/// - the bytes: the parent's `nux-conversation` tests (`tests/bytes.rs`),
///   copied with their provenance into the machine suite's
///   `Fixtures/conversation`;
/// - the rulings of the map this work follows: one device session for each
///   person and listed Experience, alive for the process (Q1); an event that
///   comes while the launch's ask is out waits until it is answered, fails
///   or `PrimerHost.launchAskWait` passes, and no event waits after the launch
///   (Q2, as Levi ruled it); one item per request (Q5); no timer (Q11).
@MainActor
final class PrimerWalkTests: XCTestCase {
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

    private struct NoTracks: PrimerTrackService {
        func capture(_ track: PrimerTrack) async -> Bool { true }
    }

    private struct EmptyByteSource: PrimerMachineByteSource {
        func bytes(for path: String) async throws -> Data {
            throw PrimerMachineByteSourceFault.noFile(path)
        }
    }

    private var files: PrimerFiles { PrimerFiles(directory: directory.appendingPathComponent("files"), session: .shared) }

    /// A host over `folder`, by default `two-starts-first`, that reaches
    /// `server` and queues tracks with `tracks`, begun and listed for her;
    /// and the view controller it presents from.
    private func begun(_ server: FakeServer, presenting: UIViewController = UIViewController(),
                       askWait: TimeInterval = PrimerHost.launchAskWait, folder: String = "two-starts-first",
                       also: [String] = [], tracks: any PrimerTrackService = NoTracks()) async throws
        -> (PrimerHost, UIViewController) {
        window = try sceneWindow(presenting)
        let host = PrimerHost(presentingFrom: { presenting }, askWait: askWait)
        await host.begin(PrimerExperienceServices(directory: directory, files: files, store: NoStore(), install: UUID(),
                                               tracks: tracks, transport: server))
        host.personIs(her)
        let bytes = try bytesFolder(folder).deletingLastPathComponent()
        let publications = try PrimerFixture.publications([folder] + also, under: bytes)
        publication = try XCTUnwrap(publications.first)
        experience = try XCTUnwrap(publications.first).experienceId
        await host.profile(publications, assetBase: bytes, person: her, admission: 1)
        return (host, presenting)
    }

    /// The Experience the host lists, once begun, and its publication.
    private var experience = ""
    private var publication: PrimerPublication?

    /// The event that starts a record of the Experience.
    private func opened() -> PrimerEvent {
        PrimerEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: her)
    }

    /// Wait until the sheet on top of `presenting` is up and its page drawn.
    private func sheetUp(_ presenting: UIViewController) async throws {
        try await waitUntil("the sheet is up") {
            guard let sheet = presenting.presentedViewController as? PrimerMachineSegmentController else { return false }
            return !sheet.isBeingPresented && sheet.transitionCoordinator == nil && !sheet.modalReasons.contains(.loading)
        }
    }

    /// The person swipes down the sheet on top of `presenting`, once it is
    /// up; its swipe presses Close, which ends that record.
    private func swipeClosed(_ presenting: UIViewController) async throws {
        try await sheetUp(presenting)
        let sheet = try XCTUnwrap(presenting.presentedViewController?.presentationController)
        sheet.delegate?.presentationControllerDidAttemptToDismiss?(sheet)
    }

    /// The launch: the ask before anything runs (step 2, `AsksIfCurrent`),
    /// with no copy, since a fresh device holds none; then what it says once
    /// it has reached the server, each item its own request and numbered
    /// from 1 (step 3, `SaysWhatIsUnsaid`); then, holding no copy, it takes
    /// one (step 4, `HearsFromTheServer`). It has no call out to ask about.
    /// Only the launch walk's requests are compared, up to its copy: what
    /// comes after is the next step's (the record begun from the copy
    /// posts what it says).
    func testALaunchAsksThenSaysThenTakesACopy() async throws {
        let server = FakeServer()
        let (host, _) = try await begun(server)
        try await waitFor("the launch takes a copy") { await server.kinds.contains(.takeCopy) }
        let all = await server.heard
        let copyAt = try XCTUnwrap(all.firstIndex { $0.kind == .takeCopy })
        let heard = Array(all[...copyAt])
        XCTAssertEqual(heard.first?.kind, .askIfCurrent, "\(heard.map(\.kind))")
        XCTAssertEqual(heard.first?.body, Vectors.askHoldingNone, "a fresh device asks with no copy")
        XCTAssertEqual(heard.last?.kind, .takeCopy, "\(heard.map(\.kind))")
        let reports = heard.dropFirst().dropLast()
        XCTAssertFalse(reports.isEmpty, "nothing was said")
        XCTAssertTrue(reports.allSatisfy { $0.kind == .report }, "\(heard.map(\.kind))")
        XCTAssertEqual(reports.compactMap(\.number), Array(1...UInt64(reports.count)),
                       "one item per request, in order")
        XCTAssertTrue(heard.allSatisfy(\.open), "the app is open")
        await host.end()
    }

    /// A wait no check reaches, so only the ask's answer or failure settles
    /// it.
    private static let untilAnswered: TimeInterval = 600

    /// Q2: an event that comes while the launch's ask is out waits until
    /// the ask is answered, and then starts its record.
    func testAnEventWaitsForTheLaunchsAskToBeAnswered() async throws {
        let server = FakeServer()
        await server.holdAsks()
        let (host, presenting) = try await begun(server, askWait: Self.untilAnswered)
        try await waitFor("the launch asks") { await server.waiting == 1 }
        await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: her))
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertNil(presenting.presentedViewController, "a record started before the ask was answered")
        let kinds = await server.kinds
        XCTAssertEqual(kinds, [.askIfCurrent], "something was said before the ask was answered")

        await server.release()
        try await waitUntil("the record presents once the ask is answered") {
            presenting.presentedViewController != nil
        }
        await host.end()
    }

    /// Q2: an ask that fails settles as an answer does: the waiting event
    /// starts its record on what the phone knows.
    func testAnEventWaitsForTheLaunchsAskToFail() async throws {
        let server = FakeServer()
        await server.holdAsks()
        let (host, presenting) = try await begun(server, askWait: Self.untilAnswered)
        try await waitFor("the launch asks") { await server.waiting == 1 }
        await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: her))
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertNil(presenting.presentedViewController, "a record started before the ask failed")

        await server.release(failing: true)
        try await waitUntil("the record presents once the ask fails") {
            presenting.presentedViewController != nil
        }
        await host.end()
    }

    /// Q2: an ask that is neither answered nor failed holds the event for
    /// `PrimerHost.launchAskWait` and no longer: the record then starts on what
    /// the phone knows, with the ask still out.
    func testAnEventWaitsForTheLaunchsAskNoLongerThanTheWait() async throws {
        let server = FakeServer()
        await server.holdAsks()
        let launched = Date()
        let (host, presenting) = try await begun(server)
        try await waitFor("the launch asks") { await server.waiting == 1 }
        await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: her))
        try await waitUntil("the record presents once the wait is over") {
            presenting.presentedViewController != nil
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(launched), PrimerHost.launchAskWait,
                                    "the record started before the wait was over")
        let waiting = await server.waiting
        XCTAssertEqual(waiting, 1, "the ask was answered: the wait did not settle it")
        await server.release()
        await host.end()
    }

    /// A not-current answer to any request owes the ask, not only a
    /// report's: the launch's take is answered that the plan is not
    /// current, and the next reconnect asks again, though the launch's own
    /// ask was answered. (A record runs by then, so the path is watched.)
    func testANotCurrentAnswerToATakeOwesTheAsk() async throws {
        let server = FakeServer()
        await server.answerTakesNotCurrent()
        let (host, _) = try await recordUp(server)
        let asks: () async -> Int = { await server.heard.filter { $0.kind == .askIfCurrent }.count }
        let before = await asks()
        host.connectionChanged(false)
        host.connectionChanged(true)
        try await waitFor("the reconnect asks again") { await asks() > before }
        await host.end()
    }

    /// An answer is to the copy the device asked about. The launch asks
    /// holding none; the wait passes, and an event starts a record here, on
    /// what the phone knows; then the launch's answer comes, that what it
    /// asked about is not current. That record was never asked about, and
    /// its start is the server's to decide once said: the late answer does
    /// not let it go, and its sheet stays up.
    func testALaunchAnswerDoesNotLetGoARecordStartedAfterTheWait() async throws {
        let server = FakeServer()
        await server.holdAsks()
        await server.answerAsksNotCurrent()
        let (host, presenting) = try await begun(server)
        try await waitFor("the launch asks") { await server.waiting == 1 }
        await host.offer(opened())
        try await sheetUp(presenting)
        await server.release()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertNotNil(presenting.presentedViewController,
                        "the launch's answer, to no copy, let go of a record it never asked about")
        await host.end()
    }

    /// A take answered with a copy of none begins no record, so a start
    /// event that comes while that copy is handled is not lost: its own
    /// record starts. The event comes just as the host begins the copy.
    func testAStartEventWhileAnEmptyCopyIsHandledStartsItsRecord() async throws {
        let server = FakeServer()
        await server.holdTakes()
        let (host, presenting) = try await begun(server)
        try await waitFor("the launch takes a copy") { await server.kinds.contains(.takeCopy) }
        let started = host.recordsStarted
        await server.release(.takeCopy)
        let deadline = Date().addingTimeInterval(10)
        while host.recordsStarted == started, Date() < deadline { await Task.yield() }
        XCTAssertGreaterThan(host.recordsStarted, started, "the host began nothing from the copy")
        await host.offer(opened())
        try await waitUntil("the event's record presents") { presenting.presentedViewController != nil }
        await host.end()
    }

    /// The server's refusal is for her, not for one Experience: once it
    /// refuses the device of one of her Experiences, the devices of her
    /// others post nothing more this launch either. Her leaving and coming
    /// back after the refusal would walk every one of her devices.
    func testARefusalOfOneOfHerExperiencesStopsHerOthers() async throws {
        let server = FakeServer()
        let second = "exp_two-starts-second"
        await server.refuseAsks(of: second)
        let (host, _) = try await begun(server, also: ["two-starts-second"])
        try await waitFor("the second Experience's ask is refused") {
            await server.heard.contains { $0.kind == .askIfCurrent && $0.experience == second }
        }
        // What was already out as the refusal came is heard first.
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let before = await server.heard.count
        host.presence(here: false)
        try await Task.sleep(nanoseconds: 300_000_000)
        host.presence(here: true)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let after = await server.heard.dropFirst(before).map { "\($0.experience) \($0.kind)" }
        XCTAssertEqual(after, [], "a device of hers posted after the server refused her")
        await host.end()
    }

    // MARK: The copy's gate

    /// Her return, and what follows it, waits for its walk's ask: the
    /// copy she comes back to is not caught up before the server says it
    /// is current. Her leave is told at once. Once the ask is answered, the
    /// return is told at the moment it was received.
    func testAReturnWaitsForItsAskThenIsToldAtItsMoment() async throws {
        let server = FakeServer()
        let (host, presenter) = try await recordUp(server, askWait: Self.untilAnswered)
        await server.holdAsks()
        let before = presenter.presencesTold.count
        host.presence(here: false)
        try await waitUntil("the leave is told at once") { presenter.presencesTold.count > before }
        let back = nuxieMachineNow()
        host.presence(here: true)
        try await waitFor("coming back asks") { await server.waiting == 1 }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(presenter.presencesTold.dropFirst(before).map(\.here), [false],
                       "her return was told before its ask was answered")
        let released = nuxieMachineNow()
        await server.release()
        try await waitUntil("the return is told") { presenter.presencesTold.count >= before + 2 }
        let told = Array(presenter.presencesTold.dropFirst(before))
        XCTAssertEqual(told.map(\.here), [false, true], "\(told)")
        if let returned = told.last {
            XCTAssertTrue((back..<released).contains(returned.at), "the return was told at \(returned.at), not when received")
        }
        await host.end()
    }

    /// The hold ends as Q2's does: an ask neither answered nor failed holds
    /// her return for `PrimerHost.launchAskWait` and no longer, then it is
    /// told at the moment it was received.
    func testAReturnWaitsForItsAskNoLongerThanTheWait() async throws {
        let server = FakeServer()
        let (host, presenter) = try await recordUp(server)
        await server.holdAsks()
        let before = presenter.presencesTold.count
        host.presence(here: false)
        try await waitUntil("the leave is told at once") { presenter.presencesTold.count > before }
        let back = nuxieMachineNow()
        host.presence(here: true)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(presenter.presencesTold.dropFirst(before).map(\.here), [false],
                       "her return was told before its ask settled")
        try await waitUntil("the return is told once the wait passes") {
            presenter.presencesTold.count >= before + 2
        }
        let waited = nuxieMachineNow() - back
        XCTAssertGreaterThanOrEqual(waited, Int64(PrimerHost.launchAskWait * 1000) - 50, "told before the wait passed")
        let told = Array(presenter.presencesTold.dropFirst(before))
        XCTAssertEqual(told.map(\.here), [false, true], "\(told)")
        if let returned = told.last {
            XCTAssertTrue((back..<back + 300).contains(returned.at), "the return was told at \(returned.at), not when received")
        }
        await server.release()
        await host.end()
    }

    /// A return held for an ask whose answer lets the copy go is never told
    /// to that copy: nothing is caught up on a copy the server says is not
    /// current.
    func testAReturnHeldForAnAskThatLetsTheCopyGoIsNeverToldToIt() async throws {
        let server = FakeServer()
        let (host, presenter) = try await recordUp(server, askWait: Self.untilAnswered)
        await server.holdAsks()
        await server.answerAsksNotCurrent()
        let before = presenter.presencesTold.count
        host.presence(here: false)
        try await waitUntil("the leave is told at once") { presenter.presencesTold.count > before }
        host.presence(here: true)
        try await waitFor("coming back asks") { await server.waiting == 1 }
        await server.release()
        try await waitUntil("the copy is let go") { host.presenter(self.experience) == nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(presenter.presencesTold.dropFirst(before).map(\.here), [false],
                       "her return was told to a copy the server said is not current")
        await host.end()
    }

    /// Q2: only the launch's ask holds an event. Coming back asks again,
    /// and an event that comes while that ask is out starts its record at
    /// once.
    func testAnEventAfterTheLaunchIsNotHeld() async throws {
        let server = FakeServer()
        let (host, presenting) = try await begun(server, askWait: Self.untilAnswered)
        try await waitFor("the launch takes a copy") { await server.kinds.contains(.takeCopy) }
        host.presence(here: false)
        try await Task.sleep(nanoseconds: 300_000_000)

        await server.holdAsks()
        host.presence(here: true)
        try await waitFor("coming back asks") { await server.waiting == 1 }
        await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: her))
        try await waitUntil("the record presents with the ask still out") {
            presenting.presentedViewController != nil
        }
        let waiting = await server.waiting
        XCTAssertEqual(waiting, 1, "the ask was answered before the record started")
        await server.release()
        await host.end()
    }

    /// Start a device directly over `two-starts-first` and wait until its
    /// launch ask has settled and taken a copy, with no sleeps.
    private func launchedDevice(_ server: FakeServer) async throws
        -> (device: PrimerDevice, plan: Data, views: Data, publication: PrimerPublication, base: URL,
            presenting: UIViewController, setHere: @MainActor (Bool) -> Void) {
        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let folder = try bytesFolder("two-starts-first")
        let base = folder.deletingLastPathComponent()
        let publication = try XCTUnwrap(PrimerFixture.publications(["two-starts-first"], under: base).first)
        let plan = try Data(contentsOf: folder.appendingPathComponent("plan.bin"))
        let views = try Data(contentsOf: folder.appendingPathComponent("views.bin"))
        let kept = PrimerDisk.Kept(person: her, experience: publication.experienceId, plan: publication.plan.sha256)
        let disk = PrimerDisk(directory: directory.appendingPathComponent("disk", isDirectory: true))
        var appHere = true
        let device = try PrimerDevice(
            kept: kept, plan: plan, views: views, viewsSHA256: publication.views.sha256,
            transport: server, disk: disk, tracks: nil, refusal: PrimerRefusal(),
            askWait: Self.untilAnswered, appHere: { appHere }, worldNow: { (true, true) }
        )
        device.launch()
        try await waitFor("the launch settles and takes a copy") {
            let took = await server.kinds.contains(.takeCopy)
            return took && device.asked && device.told.here == true
        }
        return (device, plan, views, publication, base, presenting, { appHere = $0 })
    }

    /// A presenter is never started with presence the device already knows to
    /// be stale: after a return with asks held, lending the session hands over
    /// `here == true` synchronously before `presenter.start` can enter its
    /// lane, without relying on an asynchronous release task.
    func testReturnWithAsksHeldHandsOverHereBeforePresenterStarts() async throws {
        let server = FakeServer()
        let launched = try await launchedDevice(server)
        launched.setHere(false)
        launched.device.presence(here: false)
        try await waitUntil("the leave reaches the session") { launched.device.told.here == false }

        await server.holdAsks()
        launched.setHere(true)
        launched.device.presence(here: true)
        try await waitFor("coming back asks") { await server.waiting == 1 }

        let presenter = PrimerMachineSheetPresenter(host: launched.presenting) { _ in }
        let store = PrimerStore(service: NoStore(), person: her, publication: launched.publication)
        let bytes = PrimerByteSource(publication: launched.publication, base: launched.base, files: files) { _ in }

        await launched.device.free(for: presenter)
        var toldAtLend: Bool?
        var waitingAtLend: [Bool] = []
        await presenter.start(.event("opened", values: [])) { onReport in
            let edge = launched.device.lend(to: presenter) { session in
                PrimerMachineEdge(session: session, store: store, bytes: bytes,
                                 keepDisk: launched.device.keepDisk(), tracked: launched.device.tracked(),
                                 onReport: onReport)
            }
            toldAtLend = launched.device.told.here
            waitingAtLend = presenter.presencesWaiting.map(\.here)
            return (edge, try PrimerMachineSession(plan: launched.plan, views: launched.views))
        }

        let effectiveHereAtLend = waitingAtLend.last ?? toldAtLend ?? true
        XCTAssertTrue(
            effectiveHereAtLend,
            "presenter started with stale presence (told=\(String(describing: toldAtLend)), waiting=\(waitingAtLend))"
        )
        if case .open = presenter.status.record {} else {
            XCTFail("record did not open with return held behind ask: \(presenter.status.record)")
        }
        XCTAssertNotNil(launched.presenting.presentedViewController, "record did not present")
        let waiting = await server.waiting
        XCTAssertEqual(waiting, 1, "the return ask should still be out")

        presenter.end()
        launched.device.recordOver(of: presenter)
        await server.release()
        launched.device.end()
    }

    /// Deterministic ordering proof: when the device's lane is held across
    /// `lend` and `presenter.start` (so any asynchronous lane release cannot
    /// run before `edge.start`), a return with asks held still opens and
    /// presents the record instead of declining with `PRIMER_MACHINE_DECLINED_NOT_HERE`.
    func testReturnWithDeviceLaneHeldStillOpensRecordInsteadOfDecliningNotHere() async throws {
        let server = FakeServer()
        let launched = try await launchedDevice(server)
        launched.setHere(false)
        launched.device.presence(here: false)
        try await waitUntil("the leave reaches the session") { launched.device.told.here == false }

        await server.holdAsks()
        launched.setHere(true)
        launched.device.presence(here: true)
        try await waitFor("coming back asks") { await server.waiting == 1 }

        let presenter = PrimerMachineSheetPresenter(host: launched.presenting) { _ in }
        let store = PrimerStore(service: NoStore(), person: her, publication: launched.publication)
        let bytes = PrimerByteSource(publication: launched.publication, base: launched.base, files: files) { _ in }

        await launched.device.free(for: presenter)

        let laneGate = Gate()
        let holdTask = Task { await launched.device.holdingLane { await laneGate.wait() } }
        try await waitUntil("the device lane is held") { laneGate.holding }

        await presenter.start(.event("opened", values: [])) { onReport in
            let edge = launched.device.lend(to: presenter) { session in
                PrimerMachineEdge(session: session, store: store, bytes: bytes,
                                 keepDisk: launched.device.keepDisk(), tracked: launched.device.tracked(),
                                 onReport: onReport)
            }
            return (edge, try PrimerMachineSession(plan: launched.plan, views: launched.views))
        }

        if case .open = presenter.status.record {} else {
            XCTFail("record declined while device lane was held: \(presenter.status.record)")
        }
        XCTAssertNotNil(launched.presenting.presentedViewController,
                        "record did not present while device lane was held")
        let waiting = await server.waiting
        XCTAssertEqual(waiting, 1, "the return ask should still be out")

        laneGate.open()
        await holdTask.value
        presenter.end()
        launched.device.recordOver(of: presenter)
        await server.release()
        launched.device.end()
    }

    /// Even if a return with asks held arrives after `free(for:)` returns and
    /// before `lend(to:making:)` runs while the device lane is held, `lend`
    /// hands over the held return synchronously so `presenter.start` opens and
    /// presents the record instead of declining with `not_here`.
    func testReturnBetweenFreeAndLendWithDeviceLaneHeldStillOpensRecord() async throws {
        let server = FakeServer()
        let launched = try await launchedDevice(server)
        launched.setHere(false)
        launched.device.presence(here: false)
        try await waitUntil("the leave reaches the session") { launched.device.told.here == false }

        let presenter = PrimerMachineSheetPresenter(host: launched.presenting) { _ in }
        let store = PrimerStore(service: NoStore(), person: her, publication: launched.publication)
        let bytes = PrimerByteSource(publication: launched.publication, base: launched.base, files: files) { _ in }

        await launched.device.free(for: presenter)

        // Return arrives after `free(for:)` returned, with asks held.
        await server.holdAsks()
        launched.setHere(true)
        launched.device.presence(here: true)
        try await waitFor("coming back asks") { await server.waiting == 1 }

        let laneGate = Gate()
        let holdTask = Task { await launched.device.holdingLane { await laneGate.wait() } }
        try await waitUntil("the device lane is held") { laneGate.holding }

        var waitingAtLend: [Bool] = []
        await presenter.start(.event("opened", values: [])) { onReport in
            let edge = launched.device.lend(to: presenter) { session in
                PrimerMachineEdge(session: session, store: store, bytes: bytes,
                                 keepDisk: launched.device.keepDisk(), tracked: launched.device.tracked(),
                                 onReport: onReport)
            }
            waitingAtLend = presenter.presencesWaiting.map(\.here)
            return (edge, try PrimerMachineSession(plan: launched.plan, views: launched.views))
        }

        XCTAssertEqual(waitingAtLend.last, true,
                       "lend did not hand over the return synchronously: waiting=\(waitingAtLend)")
        if case .open = presenter.status.record {} else {
            XCTFail("record declined after return between free and lend: \(presenter.status.record)")
        }
        XCTAssertNotNil(launched.presenting.presentedViewController,
                        "record did not present after return between free and lend")
        let waiting = await server.waiting
        XCTAssertEqual(waiting, 1, "the return ask should still be out")

        laneGate.open()
        await holdTask.value
        presenter.end()
        launched.device.recordOver(of: presenter)
        await server.release()
        launched.device.end()
    }

    /// Leaving cuts nothing short: the launch's ask is out when she leaves.
    /// Her leaving reaches the server at once, as an app closed, while the
    /// ask is still out; the ask is answered later and its answer handed
    /// in, so the next reconnect owes no ask. (No record starts meanwhile:
    /// a record begun after the ask holds a copy the answer is not about,
    /// and it would be dropped.)
    func testLeavingPostsWhileAnAskIsStillOut() async throws {
        let server = FakeServer()
        await server.holdAsks()
        let (host, _) = try await begun(server)
        try await waitFor("the launch asks") { await server.waiting == 1 }
        let before = await server.heard.count

        host.presence(here: false)
        try await waitFor("her leaving is posted with the ask still out") {
            await server.heard.dropFirst(before).contains { $0.kind == .report && !$0.open }
        }
        let waiting = await server.waiting
        XCTAssertEqual(waiting, 1, "leaving cut the ask short")

        await server.release()
        try await Task.sleep(nanoseconds: 500_000_000)
        let answered = await server.heard.count
        host.connectionChanged(false)
        host.connectionChanged(true)
        try await Task.sleep(nanoseconds: 500_000_000)
        let asks = await server.heard.dropFirst(answered).filter { $0.kind == .askIfCurrent }
        XCTAssertTrue(asks.isEmpty, "the ask's answer was not handed in: the reconnect asked again")
        await host.end()
    }

    /// A post asked for while another is out is never lost: the record's
    /// start comes while the launch's ask is out (the wait is over), she
    /// leaves and comes back, and the ending she makes later, closing the
    /// sheet, is still posted.
    func testLeavingWithAPostWaitingStillPostsAfterComingBack() async throws {
        let server = FakeServer()
        await server.holdAsks()
        let (host, presenting) = try await begun(server)
        try await waitFor("the launch asks") { await server.waiting == 1 }
        await host.offer(opened())
        try await sheetUp(presenting)
        try await Task.sleep(nanoseconds: 300_000_000)

        host.presence(here: false)
        try await waitFor("her leaving is posted") {
            await server.heard.contains { $0.kind == .report && !$0.open }
        }
        await server.release()
        // Until the server has taken the record's start, the session asks
        // nothing (`primer_machine_ask_if_current`).
        try await Task.sleep(nanoseconds: 500_000_000)
        host.presence(here: true)
        try await waitFor("coming back asks") {
            await server.heard.filter { $0.kind == .askIfCurrent }.count >= 2
        }
        try await Task.sleep(nanoseconds: 500_000_000)

        let before = await server.heard.count
        try await swipeClosed(presenting)
        try await waitFor("the record's ending is posted") {
            await server.heard.dropFirst(before).contains { $0.kind == .report }
        }
        await host.end()
    }

    /// The host's end reaches every request in flight, not only the last
    /// walk asked for: the launch's ask, still out after a record started,
    /// is cancelled.
    func testEndCancelsTheRequestInFlight() async throws {
        let server = FakeServer()
        await server.holdAsks()
        let (host, presenting) = try await begun(server)
        try await waitFor("the launch asks") { await server.waiting == 1 }
        await host.offer(opened())
        try await waitUntil("the record presents once the wait is over") {
            presenting.presentedViewController != nil
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        await host.end()
        try await waitFor("the ask still out is cancelled") { await server.waiting == 0 }
    }

    /// While a record's edge is going back to the device, what changes of
    /// the world still reaches the session. The server answers coming
    /// back's ask that the copy is not current, so the host ends the record;
    /// while its page is still going, the connection drops and she leaves.
    /// Once the edge is back, the session knows both.
    func testAConnectionChangeDuringAHandBackReachesTheSession() async throws {
        let server = FakeServer()
        let presenting = HoldsDismissal()
        let (host, _) = try await begun(server, presenting: presenting)
        try await waitFor("the launch takes a copy") { await server.kinds.contains(.takeCopy) }
        // The record begun from the empty copy is over first.
        try await Task.sleep(nanoseconds: 500_000_000)
        await host.offer(opened())
        try await sheetUp(presenting)
        try await Task.sleep(nanoseconds: 500_000_000)

        await server.answerAsksNotCurrent()
        await server.holdAsks()
        host.presence(here: false)
        try await Task.sleep(nanoseconds: 300_000_000)
        host.presence(here: true)
        try await waitFor("coming back asks") { await server.waiting == 1 }
        presenting.holding = true
        await server.release()
        try await waitUntil("the record's page is going") { presenting.holdsOne }

        host.connectionChanged(false)
        host.presence(here: false)
        try await Task.sleep(nanoseconds: 300_000_000)
        presenting.letGo()
        try await waitUntil("its page is gone") { presenting.presentedViewController == nil }
        try await waitFor("the session is told the connection went and she left") {
            let told = host.told(experience)
            return told?.online == false && told?.here == false
        }
        await host.end()
    }

    /// A host whose record runs on the device's session, its sheet up, and
    /// that record's presenter.
    private func recordUp(_ server: FakeServer, askWait: TimeInterval = PrimerHost.launchAskWait) async throws
        -> (PrimerHost, PrimerMachineSheetPresenter) {
        let (host, presenting) = try await begun(server, askWait: askWait)
        try await waitFor("the launch takes a copy") { await server.kinds.contains(.takeCopy) }
        // The record begun from the empty copy is over first.
        try await Task.sleep(nanoseconds: 500_000_000)
        await host.offer(opened())
        try await sheetUp(presenting)
        try await Task.sleep(nanoseconds: 300_000_000)
        return (host, try XCTUnwrap(host.presenter(experience), "no record runs"))
    }

    /// She leaves and comes back while the record's lane is held, as a
    /// frame holds it: the leave's telling waits there, and the device's
    /// own calls wait behind it. Each is told, in order, at the moment it
    /// was received: a leave and a return inside one wait are not lost, and
    /// the moment she came back is when she came back (an author's `away`
    /// and `since` count from these moments).
    func testALeaveAndAReturnWhileTheLaneIsHeldAreEachToldAtTheirOwnMoment() async throws {
        let (host, presenter) = try await recordUp(FakeServer())
        let before = presenter.presencesTold.count
        let gate = try await holdTheLane(of: presenter)

        let left = nuxieMachineNow()
        host.presence(here: false)
        try await Task.sleep(nanoseconds: 300_000_000)
        let back = nuxieMachineNow()
        host.presence(here: true)
        try await Task.sleep(nanoseconds: 300_000_000)
        let freed = nuxieMachineNow()
        gate.open()
        try await waitUntil("both are told") { presenter.presencesTold.count >= before + 2 }
        let told = Array(presenter.presencesTold.dropFirst(before))
        XCTAssertEqual(told.map(\.here), [false, true], "\(told)")
        guard told.count == 2 else { return await host.end() }
        XCTAssertTrue((left..<back).contains(told[0].at), "the leave was told at \(told[0].at), not when received")
        XCTAssertTrue((back..<freed).contains(told[1].at), "the return was told at \(told[1].at), not when received")
        await host.end()
    }

    /// A call of the device's that waits for the record's edge, as a
    /// hand-back waits for the edge to close, does not move the moment she
    /// left. The edge's turn is held, as a delivery in flight holds it; the
    /// connection comes back, so the device's post waits for the turn, and
    /// she leaves. Her leave is told at the moment it was received.
    func testADeviceCallThatWaitsForTheEdgeDoesNotDelayALeavesMoment() async throws {
        let (host, presenter) = try await recordUp(FakeServer())
        let before = presenter.presencesTold.count
        let edge = try XCTUnwrap(presenter.screenLoop?.edge)
        let gate = Gate()
        Task { await edge.holdingTurn { await gate.wait() } }
        try await waitUntil("the edge's turn is held") { gate.holding }
        host.connectionChanged(false)
        host.connectionChanged(true)
        try await Task.sleep(nanoseconds: 300_000_000)

        let left = nuxieMachineNow()
        host.presence(here: false)
        try await Task.sleep(nanoseconds: 500_000_000)
        let freed = nuxieMachineNow()
        gate.open()
        try await waitUntil("the leave is told") { presenter.presencesTold.count > before }
        let told = Array(presenter.presencesTold.dropFirst(before))
        XCTAssertEqual(told.first?.here, false, "\(told)")
        XCTAssertTrue((left..<freed).contains(told.first?.at ?? .max),
                      "the leave was told at \(String(describing: told.first?.at)), once the edge was free, not when received")
        await host.end()
    }

    /// Hold `presenter`'s lane, as a frame in flight holds it, until the
    /// gate is opened.
    private func holdTheLane(of presenter: PrimerMachineSheetPresenter) async throws -> Gate {
        let loop = try XCTUnwrap(presenter.screenLoop, "the presenter holds no loop")
        let gate = Gate()
        Task { @MainActor in await loop.lane.inLane { await gate.wait() } }
        try await waitUntil("the lane is held") { gate.holding }
        return gate
    }

    /// A refusal stops every request for her this launch, a post already
    /// under way included. With the record's start taken, the server takes
    /// no report for a while, so she leaves and comes back with reports
    /// left to say; then it holds the next post's first report, refuses
    /// coming back's ask, and once the held report is answered, nothing
    /// more is posted: not the post's next report either.
    func testARefusalStopsAPostAlreadyUnderWay() async throws {
        let server = FakeServer()
        let (host, _) = try await recordUp(server)
        let asks: () async -> Int = { await server.heard.filter { $0.kind == .askIfCurrent }.count }
        await server.leaveReportsUntaken()
        host.presence(here: false)
        try await Task.sleep(nanoseconds: 300_000_000)
        let askedBefore = await asks()
        host.presence(here: true)
        try await waitFor("coming back asks") { await asks() > askedBefore }
        try await Task.sleep(nanoseconds: 500_000_000)

        await server.takeReports()
        await server.holdReports()
        host.presence(here: false)
        try await waitFor("her leaving's post holds its first report") { await server.reportsWaiting == 1 }
        await server.refuseAsks()
        let askedThen = await asks()
        host.presence(here: true)
        try await waitFor("coming back's ask is refused") { await asks() > askedThen }
        try await Task.sleep(nanoseconds: 300_000_000)
        let refused = await server.heard.count
        await server.release(.report)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let after = await server.heard.dropFirst(refused).map(\.kind)
        XCTAssertEqual(after, [], "a request was posted after the server refused this device")
        await host.end()
    }

    /// A newer ask supersedes one still out: coming back asks again while
    /// the launch's ask is out. The launch's late answer is dropped, so it
    /// settles nothing; the event waiting on the launch's ask starts its
    /// record once the newer ask is answered.
    func testASupersededAsksLateAnswerIsDroppedAndTheLaunchStillSettles() async throws {
        let server = FakeServer()
        await server.holdAsks()
        await server.answerCancelledRequests()
        let (host, presenting) = try await begun(server, askWait: Self.untilAnswered)
        try await waitFor("the launch asks") { await server.waiting == 1 }
        await host.offer(opened())
        host.presence(here: false)
        try await Task.sleep(nanoseconds: 300_000_000)
        host.presence(here: true)
        try await waitFor("coming back asks again") { await server.waiting == 2 }

        await server.releaseFirstAsk()
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertNil(presenting.presentedViewController, "the superseded ask's late answer settled the launch's ask")

        await server.release()
        try await waitUntil("the record presents once the newer ask is answered") {
            presenting.presentedViewController != nil
        }
        await host.end()
    }

    /// A server's reply that lands after the session ended is dropped, and
    /// the next post repeats what it answered. Her leaving is posted and
    /// held; a fault ends the session; the reply lands while the record's
    /// page is still going. Once the device has made its session again, the
    /// same report is posted again, under the same number: at the step the
    /// new session makes, or as she comes back.
    func testAReplyAfterTheSessionEndedIsDroppedAndPostedAgain() async throws {
        let server = FakeServer()
        let presenting = HoldsDismissal()
        let (host, _) = try await begun(server, presenting: presenting)
        try await waitFor("the launch takes a copy") { await server.kinds.contains(.takeCopy) }
        // The record begun from the empty copy is over first.
        try await Task.sleep(nanoseconds: 500_000_000)
        await host.offer(opened())
        try await sheetUp(presenting)
        try await Task.sleep(nanoseconds: 500_000_000)

        await server.holdReports()
        let before = await server.heard.count
        host.presence(here: false)
        try await waitFor("her leaving is posted and held") { await server.reportsWaiting == 1 }
        let posted = await server.heard.dropFirst(before)
        let held = try XCTUnwrap(posted.last { $0.kind == .report }?.number)

        presenting.holding = true
        await host.fault(experience)
        await server.release(.report)
        try await waitFor("the reply lands") { await server.reportsWaiting == 0 }
        try await Task.sleep(nanoseconds: 300_000_000)
        let after = await server.heard.count
        presenting.letGo()
        try await waitUntil("its page is gone") { presenting.presentedViewController == nil }
        try await Task.sleep(nanoseconds: 300_000_000)

        host.presence(here: true)
        try await waitFor("the dropped report is posted again") {
            await server.heard.dropFirst(after).contains { $0.number == held }
        }
        await host.end()
    }

    /// A reply that lands after the record's edge has gone back to the
    /// device is handed in on the device's session, once: the record's
    /// start is posted and held, the sheet is closed, and once the reply
    /// lands every report is posted once, in order.
    func testAReplyThatLandsAcrossAHandBackIsTakenOnce() async throws {
        let server = FakeServer()
        let (host, presenting) = try await begun(server)
        try await waitFor("the launch takes a copy") { await server.kinds.contains(.takeCopy) }
        try await Task.sleep(nanoseconds: 300_000_000)
        await server.holdReports()
        let launched = await server.heard.count
        await host.offer(opened())
        try await waitFor("the record's start is posted and held") { await server.reportsWaiting == 1 }
        try await swipeClosed(presenting)
        try await waitUntil("its page is gone") { presenting.presentedViewController == nil }
        try await Task.sleep(nanoseconds: 300_000_000)

        await server.release(.report)
        try await Task.sleep(nanoseconds: 500_000_000)
        host.presence(here: false)
        try await Task.sleep(nanoseconds: 500_000_000)
        let numbers = await server.heard.dropFirst(launched).compactMap(\.number)
        XCTAssertFalse(numbers.isEmpty)
        XCTAssertEqual(numbers, Array(Set(numbers)).sorted(), "a report the server took was posted again")
        await host.end()
    }

    /// After a kill the device throws its copy away, says what it had not
    /// said, and asks (step 1). Here the record's start was heard, and her
    /// leaving was said and not taken: that is kept on disk, so the next
    /// launch asks with no copy and posts the same report again under the
    /// same number: the server takes each number once (step 3).
    func testAfterAKillTheDeviceAsksAndPostsWhatWasNotTakenUnderTheSameNumbers() async throws {
        let first = FakeServer()
        let (before, presenting) = try await begun(first)
        try await waitFor("the launch takes a copy") { await first.kinds.contains(.takeCopy) }
        let launched = await first.heard.count
        await before.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: her))
        try await waitUntil("the record presents") { presenting.presentedViewController != nil }
        try await waitFor("the start is posted") { await first.heard.count > launched }
        try await Task.sleep(nanoseconds: 500_000_000)

        await first.leaveReportsUntaken()
        let started = await first.heard.count
        before.presence(here: false)
        try await waitFor("her leaving is posted") { await first.heard.count > started }
        try await Task.sleep(nanoseconds: 300_000_000)
        let untaken = Set(await first.heard.dropFirst(started).compactMap(\.number))
        XCTAssertFalse(untaken.isEmpty)
        // The process goes: nothing of it runs on.
        await before.end()
        try await waitUntil("its page is gone") { presenting.presentedViewController == nil }

        let second = FakeServer()
        let (after, _) = try await begun(second)
        try await waitFor("the next launch takes a copy") { await second.kinds.contains(.takeCopy) }
        let heard = await second.heard
        XCTAssertEqual(heard.first?.kind, .askIfCurrent)
        XCTAssertEqual(heard.first?.body, Vectors.askHoldingNone, "the copy was not thrown away in the kill")
        let numbers = heard.filter { $0.kind == .report }.compactMap(\.number)
        XCTAssertEqual(numbers.first, untaken.min(), "the reports were not posted again from the first untaken")
        XCTAssertTrue(untaken.isSubset(of: Set(numbers)), "a report the server did not take was lost in the kill")
        await after.end()
    }

    /// Where the person is, as the lifecycle tells the host: leaving, the
    /// device says she is away and posts it as a closed app's (`CLOSE`);
    /// coming back, it asks again before anything runs, then says what it
    /// has to say and takes a copy, as at a launch.
    func testLeavingPostsAtOnceAndComingBackAsksFirst() async throws {
        let server = FakeServer()
        let (host, _) = try await begun(server)
        try await waitFor("the launch takes a copy") { await server.kinds.contains(.takeCopy) }
        let launched = await server.heard.count

        host.presence(here: false)
        try await waitFor("leaving is posted") { await server.heard.count > launched }
        try await Task.sleep(nanoseconds: 300_000_000)
        let away = await server.heard.dropFirst(launched)
        XCTAssertTrue(away.allSatisfy { $0.kind == .report && !$0.open }, "\(away.map(\.kind))")

        let left = await server.heard.count
        host.presence(here: true)
        try await waitFor("coming back takes a copy") { await server.heard.dropFirst(left).contains { $0.kind == .takeCopy } }
        let back = await server.heard.dropFirst(left)
        XCTAssertEqual(back.first?.kind, .askIfCurrent, "\(back.map(\.kind))")
        XCTAssertTrue(back.allSatisfy(\.open))
        await host.end()
    }

    /// The server's answer to a report takes the tracks the report carried
    /// out of what the device keeps (`primer_machine.h`: a track is listed
    /// until the server takes the report that carries it), and a track no
    /// disk holds is never handed again. So the device hands the answer in
    /// only once each track is captured. `bytes/tracks-on-close` tracks
    /// `note_closed` as its note closes. While the track's capture fails,
    /// a report posted after the close is answered and the disk still holds
    /// the track. Once a capture holds, her leaving posts the report again,
    /// its answer is handed in, and the track leaves the disk, captured
    /// once.
    func testAnAnswerThatTakesATrackIsHandedInOnlyOnceTheTrackIsCaptured() async throws {
        let server = FakeServer()
        let tracks = SwitchingTracks()
        let (host, presenting) = try await begun(server, folder: "tracks-on-close", tracks: tracks)
        try await waitFor("the launch takes a copy") { await server.kinds.contains(.takeCopy) }
        // The record begun from the empty copy is over first.
        try await Task.sleep(nanoseconds: 500_000_000)
        await host.offer(opened())
        try await sheetUp(presenting)
        let before = await server.heard.count
        try await swipeClosed(presenting)
        try await waitFor("the track's capture was tried") { tracks.tried > 0 }
        // The server answers each report at once: by now the close's step
        // has been said, posted and answered.
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let posted = await server.heard.dropFirst(before).filter { $0.kind == .report }
        XCTAssertFalse(posted.isEmpty, "nothing was posted after the close")
        XCTAssertEqual(try tracksKept().map(\.name), ["note_closed"],
                       "the answer took a track whose capture had failed out of the disk")
        XCTAssertEqual(tracks.captured, [])

        tracks.capturesFromNow()
        let left = await server.heard.count
        host.presence(here: false)
        try await waitFor("leaving posts the report again") {
            await server.heard.dropFirst(left).contains { $0.kind == .report }
        }
        try await waitFor("the answer is handed in once the track is captured") {
            (try? self.tracksKept().isEmpty) == true
        }
        XCTAssertEqual(tracks.captured.map(\.name), ["note_closed"])
        await host.end()
    }

    /// Conversation 5 carries `persist` values beside a `take_copy` reply
    /// (`given` list after the record). The SDK hands the reply bytes to the
    /// session untouched (`PrimerDevice` -> `PrimerHost` -> `PrimerMachineSession.copy`),
    /// where the machine decodes and applies them:
    ///
    /// 1. With the verbatim `stillwater-walk/25.take-copy-ipad.reply.bin`
    ///    at nuxie-dev `f59e5874d23` (plan format 25, wire format 5), the
    ///    joining device presents the evening offer sheet and keeps
    ///    `plan == "annual"`.
    /// 2. With the trailing `given` entry in that reply carrying `"monthly"`
    ///    instead of the record's own `"annual"`, the joining device presents
    ///    the sheet and its `persist` slot `plan` holds `"monthly"`.
    func testAJoiningDeviceTakesAConversation5CopyWithItsGivenPersistValue() async throws {
        let folder = try bytesFolder("stillwater-walk")
        let verbatim = try Data(contentsOf: folder.appendingPathComponent("25.take-copy-ipad.reply.bin"))
        // Trailing conversation-5 `given` list: count 1, slot 1 (`plan`),
        // text `"annual"` (tag 3, len 6), moment 0.
        let annualTail = Vectors.hex("01000000010000000306000000616e6e75616c0000000000000000")
        XCTAssertEqual(verbatim.suffix(annualTail.count), annualTail,
                       "the kept iPad copy carries plan=\"annual\" as its given value")
        let monthlyTail = Vectors.hex("010000000100000003070000006d6f6e74686c790000000000000000")
        let withMonthly = verbatim.dropLast(annualTail.count) + monthlyTail

        // 1. Verbatim copy from the parent's person authority fixtures.
        do {
            let server = FakeServer()
            await server.answerTakes(with: verbatim)
            let (host, presenting) = try await begun(server, folder: "stillwater-walk")
            try await sheetUp(presenting)
            let edge = try XCTUnwrap(host.presenter(experience)?.edge, "no record runs")
            let top = try await edge.topRoute()
            XCTAssertEqual(top?.route, "offer")
            let plan = try await edge.slot("plan")
            XCTAssertEqual(plan, .enumeration("annual"))
            await host.end()
        }

        // 2. Fresh joining device whose server gives a non-default `persist` value.
        window?.isHidden = true
        window = nil
        try? FileManager.default.removeItem(at: directory)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            let server = FakeServer()
            await server.answerTakes(with: Data(withMonthly))
            let (host, presenting) = try await begun(server, folder: "stillwater-walk")
            try await sheetUp(presenting)
            let edge = try XCTUnwrap(host.presenter(experience)?.edge, "no record runs")
            let top = try await edge.topRoute()
            XCTAssertEqual(top?.route, "offer")
            let plan = try await edge.slot("plan")
            XCTAssertEqual(plan, .enumeration("monthly"),
                           "the joining device did not apply the given persist value from the take_copy reply")
            await host.end()
        }
    }

    /// A server-placed send with an answer posts `call_arrival` through
    /// `PrimerDevice` and `PrimerTransport`; when the server answers `Asked::Reply`,
    /// the call settles with that value and no `ask_about_call` is sent.
    func testAServerSendPostsCallArrivalAndSettlesWithReply() async throws {
        let server = FakeServer()
        await server.answerCallArrivals(with: .answer(Vectors.askedBookingReply(id: "bk_host_1")))
        let (device, presenter, edge) = try await startedBookingDevice(server)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the server send settles with the reply value") {
            (try? await edge.slot("booked_id")) == .text("bk_host_1")
        }
        let heard = await server.heard
        let arrivals = heard.filter { $0.kind == .callArrival }
        XCTAssertEqual(arrivals.count, 1, "expected one call_arrival post: \(heard.map(\.kind))")
        XCTAssertEqual(arrivals.first?.body.prefix(7), Data([0x50, 0x52, 0x4d, 0x43, 0x09, 0x05, 0x00]))
        XCTAssertFalse(heard.contains { $0.kind == .askAboutCall },
                       "a call settled by call_arrival must not post ask_about_call")
        let cutOff = try await edge.slot("cut_off")
        XCTAssertEqual(cutOff, .bool(false))
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// Order rule (`Outcomes::asked`): while `call_arrival` has not been taken
    /// by the server yet, `PrimerDevice.reconnected()` (`askAboutCallsNow`) must
    /// never post `ask_about_call` and instead posts `call_arrival` again
    /// (`Arrived::Again`). Once `call_arrival` answers `Asked::Wait`, the call
    /// stays out and the next reconnect walk posts `ask_about_call` and settles
    /// the call with `Asked::Reply`.
    func testAServerSendAnsweredWaitIsSettledByAskAboutCallAndNeverAskedBeforeArrivalTaken() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        await server.answerCallArrivals(with: .answer(Vectors.askedWaits))
        await server.answerAskAboutCalls(with: .answer(Vectors.askedBookingReply(id: "bk_host_wait")))
        let (device, presenter, edge) = try await startedBookingDevice(server)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        // Wait until the edge's initial `call_arrival` post is held in flight.
        try await waitFor("the initial call_arrival is held in flight") {
            await server.callArrivalsWaiting == 1
        }

        // Reconnect while `call_arrival` has not been taken yet: the walk must
        // NOT post `ask_about_call` and instead posts `call_arrival` again.
        device.reconnected()
        try await waitFor("the reconnect walk retries call_arrival instead of ask_about_call") {
            await server.callArrivalsWaiting == 2
        }
        let kindsBeforeTaken = await server.kinds
        XCTAssertFalse(kindsBeforeTaken.contains(.askAboutCall),
                       "ask_about_call was sent before call_arrival was taken: \(kindsBeforeTaken)")

        // Release the held `call_arrival` requests with `Asked::Wait`.
        await server.release(.callArrival)
        try await waitFor("all held call_arrival requests finish") {
            await server.callArrivalsWaiting == 0
        }
        try await Task.sleep(nanoseconds: 250_000_000)
        let bookedAfterWait = try await edge.slot("booked_id")
        XCTAssertEqual(bookedAfterWait, .text(""), "Asked::Wait must leave the call out")
        let cutOffAfterWait = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffAfterWait, .bool(false), "Asked::Wait must not fail offline")
        let kindsAfterWait = await server.kinds
        XCTAssertFalse(kindsAfterWait.contains(.askAboutCall),
                       "no ask_about_call before the next walk: \(kindsAfterWait)")

        // Now that the arrival has been taken, the next reconnect walk posts
        // `ask_about_call`, reads `Asked::Reply`, and settles the call.
        device.reconnected()
        try await waitFor("ask_about_call settles the call with Reply") {
            (try? await edge.slot("booked_id")) == .text("bk_host_wait")
        }
        let kindsFinal = await server.kinds
        let firstArrival = try XCTUnwrap(kindsFinal.firstIndex(of: .callArrival))
        let firstAsk = try XCTUnwrap(kindsFinal.firstIndex(of: .askAboutCall),
                                     "expected ask_about_call after Wait: \(kindsFinal)")
        XCTAssertLessThan(firstArrival, firstAsk, "call_arrival must precede ask_about_call")
        let cutOff = try await edge.slot("cut_off")
        XCTAssertEqual(cutOff, .bool(false))
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// UNIV-8223 (P1): a `call_arrival` post that comes back `.later` (timeout,
    /// disconnect mid-request, 503) does not prove a refusal (`PrimerReply.later`,
    /// `Arrived::Again`): the call stays out (not settled offline, failure
    /// branch not run) without marking its arrival taken; the next walk posts
    /// `call_arrival` again, and when that post answers `Asked::Reply`, the
    /// call settles with that value.
    func testAServerSendAnsweredLaterKeepsTheCallOutAndNextWalkRetriesCallArrivalAndSettlesWithReply() async throws {
        let server = FakeServer()
        await server.answerCallArrivals(with: .later("timeout"))
        await server.answerAskAboutCalls(with: .later("unexpected_ask"))
        let (device, presenter, edge) = try await startedBookingDevice(server)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the initial call_arrival is posted and answered .later") {
            await server.heard.filter { $0.kind == .callArrival }.count == 1
        }
        try await Task.sleep(nanoseconds: 250_000_000)

        let bookedAfterLater = try await edge.slot("booked_id")
        XCTAssertEqual(bookedAfterLater, .text(""), ".later must leave the call out")
        let cutOffAfterLater = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffAfterLater, .bool(false), ".later must not settle offline or run the failure branch")
        let asksAfterLater = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksAfterLater.count, 1, "call must remain in session.callAsks after .later")
        let kindsAfterLater = await server.kinds
        XCTAssertFalse(kindsAfterLater.contains(.askAboutCall),
                       "must not post ask_about_call after .later: \(kindsAfterLater)")

        await server.answerCallArrivals(with: .answer(Vectors.askedBookingReply(id: "bk_after_later")))
        device.reconnected()
        try await waitFor("the next walk retries call_arrival and settles with Reply") {
            (try? await edge.slot("booked_id")) == .text("bk_after_later")
        }

        let arrivalsFinal = await server.heard.filter { $0.kind == .callArrival }
        XCTAssertEqual(arrivalsFinal.count, 2, "expected call_arrival to be posted again on the next walk")
        let kindsFinal = await server.kinds
        XCTAssertFalse(kindsFinal.contains(.askAboutCall),
                       "arrival was not marked taken after .later, so the retry must be call_arrival: \(kindsFinal)")
        let cutOffFinal = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffFinal, .bool(false))
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// No connection before any post (never posted) still settles offline at
    /// once without sending a `call_arrival` request.
    func testAServerSendWithNoConnectionBeforePostSettlesOfflineWithoutPosting() async throws {
        let server = FakeServer()
        await server.answerCallArrivals(with: .answer(Vectors.askedBookingReply(id: "bk_never_posted")))
        var isOnline = true
        let (device, presenter, edge) = try await startedBookingDevice(
            server,
            worldNow: { (online: isOnline, clear: true) },
            beforeStart: { isOnline = false }
        )
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the offline failure branch runs at once") {
            (try? await edge.slot("cut_off")) == .bool(true)
        }
        let booked = try await edge.slot("booked_id")
        XCTAssertEqual(booked, .text(""))
        let arrivals = await server.heard.filter { $0.kind == .callArrival }
        XCTAssertEqual(arrivals.count, 0, "must not post call_arrival when offline before posting")
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// P2: a `call_arrival` post held in flight across backgrounding and
    /// foregrounding that returns `Asked::Reply` while the foreground ask is
    /// still in flight (`standing == .asking`) must go through `admit(.askedReply)`:
    /// the reply is dropped while asking (call stays out), and once the
    /// foreground ask settles current, the walk's `ask_about_call` settles it.
    func testACallArrivalReplyArrivingWhileForegroundAskIsInFlightIsDroppedByAdmissionAndSettledAfterAsk() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        await server.answerCallArrivals(with: .answer(Vectors.askedBookingReply(id: "bk_bg_reply")))
        await server.answerAskAboutCalls(with: .answer(Vectors.askedBookingReply(id: "bk_bg_reply")))
        let (device, presenter, edge) = try await startedBookingDevice(server, askWait: Self.untilAnswered)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the initial call_arrival is held in flight") {
            await server.callArrivalsWaiting == 1
        }

        // Background the app so the start report is posted and taken while
        // `call_arrival` remains in flight.
        device.presence(here: false)
        try await waitUntil("the leave is told to the presenter") {
            presenter.presencesTold.last?.here == false
        }
        try await waitFor("the start report is taken by the server") {
            await server.heard.contains { $0.kind == .report }
        }

        // Foreground the app with `ask_if_current` held so the device stays in
        // `.asking` (`admit(.askedReply) == .dropped`).
        await server.holdAsks()
        device.presence(here: true)
        try await waitFor("the foreground ask_if_current is held in flight") {
            await server.waiting == 1
        }
        XCTAssertEqual(device.admit(.askedReply), .dropped, "expected .asking gate while foreground ask is out")

        // Release `call_arrival` with `Asked::Reply` while `.asking`: admission
        // must drop the delivery and keep the call out.
        await server.release(.callArrival)
        try await waitFor("the held call_arrival finishes") {
            await server.callArrivalsWaiting == 0
        }
        try await Task.sleep(nanoseconds: 250_000_000)

        let bookedWhileAsking = try await edge.slot("booked_id")
        XCTAssertEqual(bookedWhileAsking, .text(""),
                       "call_arrival Reply arriving while asking must be dropped by admit(.askedReply)")
        let cutOffWhileAsking = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffWhileAsking, .bool(false))

        // Release the foreground ask as current: the walk now posts
        // `ask_about_call` (arrival was already taken) and settles the call.
        await server.release()
        try await waitFor("the foreground walk settles the call after ask_if_current settles") {
            (try? await edge.slot("booked_id")) == .text("bk_bg_reply")
        }

        let arrivalsFinal = await server.heard.filter { $0.kind == .callArrival }
        XCTAssertEqual(arrivalsFinal.count, 1, "arrival was already taken; walk must ask instead of reposting arrival")
        let kindsFinal = await server.kinds
        XCTAssertTrue(kindsFinal.contains(.askAboutCall),
                      "expected ask_about_call after foreground ask settled: \(kindsFinal)")
        let cutOffFinal = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffFinal, .bool(false))
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// UNIV-8223 round 2, P2 (1): a walk's repost of `call_arrival` times out
    /// (`.later`) after the server may have taken and run the call, then the
    /// edge's first post answers `.refused` (401). Because an attempt already
    /// came back `.later`, the later refusal must not settle the call offline:
    /// the call stays out in `session.callAsks()`, and delivering `Asked::Reply`
    /// on a later ask settles the call with that value.
    ///
    /// Oracles: `PrimerMachineServerCallOutcome` (`.later` -> `.keepOut`,
    /// `.refused` -> `.offline`), `Arrived::Again`, and `primer_machine_asked`.
    func testAWalkRepostTimingOutThenInitialPostRefusedDoesNotSettleCallOffline() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        let (device, presenter, edge) = try await startedBookingDevice(server)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the edge's initial call_arrival is held in flight") {
            await server.callArrivalsWaiting == 1
        }
        device.reconnected()
        try await waitFor("the reconnect walk's repost call_arrival is held in flight") {
            await server.callArrivalsWaiting == 2
        }

        // The walk's repost (newest held) times out after the server took it.
        await server.releaseCallArrival(at: 1, with: .later("timeout"))
        await device.waitForCallsWalk()

        // The edge's first post (oldest held) then answers `.refused` (401).
        await server.releaseCallArrival(at: 0, with: .refused("authentication_failed"))
        try await waitFor("the edge's initial call_arrival finishes") {
            await edge.serverCallsInFlight == 0
        }

        let bookedAfterRefused = try await edge.slot("booked_id")
        XCTAssertEqual(bookedAfterRefused, .text(""))
        let cutOffAfterRefused = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffAfterRefused, .bool(false),
                       "a refusal after a walk repost returned .later must not settle the call offline")
        let asksAfterRefused = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksAfterRefused.count, 1,
                       "call must stay out in session.callAsks() after .later followed by .refused")

        // A later ask answering `Asked::Reply` settles the call with that value.
        let call = try XCTUnwrap(asksAfterRefused.first?.call)
        let delivered = await presenter.server { session, now -> (PrimerMachineAsked?, [PrimerMachineRow]) in
            let outcome = try session.asked(call, answer: Vectors.askedBookingReply(id: "bk_later_then_refused"),
                                            now: now)
            return (outcome.answered, outcome.rows)
        }
        let answered = try XCTUnwrap(delivered).get()
        XCTAssertEqual(answered, .replied)
        let bookedFinal = try await edge.slot("booked_id")
        XCTAssertEqual(bookedFinal, .text("bk_later_then_refused"))
        let cutOffFinal = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffFinal, .bool(false))
        let asksFinal = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksFinal, [], "settled call must leave session.callAsks()")
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// UNIV-8223 round 2, P2 (1): same race as above with `.faulted` (which
    /// maps to `.offline` without tripping `PrimerRefusal` for the launch), proving
    /// the call stays out and a real subsequent walk on `PrimerDevice` reposts
    /// `call_arrival` and settles the call with `Asked::Reply`.
    ///
    /// Oracles: `PrimerMachineServerCallOutcome` (`.later` -> `.keepOut`,
    /// `.faulted` -> `.offline`), `Arrived::Again`, and `Outcomes::asked`.
    func testAWalkRepostTimingOutThenInitialPostFaultedKeepsCallOutAndNextWalkSettlesWithReply() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        let (device, presenter, edge) = try await startedBookingDevice(server)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the edge's initial call_arrival is held in flight") {
            await server.callArrivalsWaiting == 1
        }
        device.reconnected()
        try await waitFor("the reconnect walk's repost call_arrival is held in flight") {
            await server.callArrivalsWaiting == 2
        }

        await server.releaseCallArrival(at: 1, with: .later("timeout"))
        await device.waitForCallsWalk()

        await server.stopHolding(.callArrival)
        await server.releaseCallArrival(at: 0, with: .faulted("nux.bad_request"))
        try await waitFor("the edge's initial call_arrival finishes") {
            await edge.serverCallsInFlight == 0
        }

        let bookedAfterFaulted = try await edge.slot("booked_id")
        XCTAssertEqual(bookedAfterFaulted, .text(""))
        let cutOffAfterFaulted = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffAfterFaulted, .bool(false),
                       "a .faulted refusal after .later must not settle the call offline")
        let asksAfterFaulted = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksAfterFaulted.count, 1,
                       "call must remain in session.callAsks() after .later followed by .faulted")

        await server.answerCallArrivals(with: .answer(Vectors.askedBookingReply(id: "bk_walk_after_later")))
        device.reconnected()
        try await waitFor("the next walk settles the call with Reply") {
            (try? await edge.slot("booked_id")) == .text("bk_walk_after_later")
        }

        let arrivalsFinal = await server.heard.filter { $0.kind == .callArrival }
        XCTAssertEqual(arrivalsFinal.count, 3,
                       "arrival was never answered, so the next walk must repost call_arrival")
        let kindsFinal = await server.kinds
        XCTAssertFalse(kindsFinal.contains(.askAboutCall),
                       "must not post ask_about_call before a call_arrival answer: \(kindsFinal)")
        let cutOffFinal = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffFinal, .bool(false))
        let asksFinal = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksFinal, [])
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// UNIV-8223 round 2, P2 (1): two `call_arrival` attempts are in flight at
    /// once. When the first attempt answers `.faulted` while the walk's repost
    /// is still in flight, the call must not settle offline because the in-flight
    /// attempt may have reached the server; when the in-flight repost answers
    /// `Asked::Reply`, the call settles with that value.
    ///
    /// Oracles: `PrimerMachineServerCallOutcome`, `Arrived::Again`.
    func testInitialPostFaultedWhileWalkRepostIsInFlightDoesNotSettleCallOffline() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        let (device, presenter, edge) = try await startedBookingDevice(server)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the edge's initial call_arrival is held in flight") {
            await server.callArrivalsWaiting == 1
        }
        device.reconnected()
        try await waitFor("the reconnect walk's repost call_arrival is held in flight") {
            await server.callArrivalsWaiting == 2
        }

        // First post answers `.faulted` while the walk's repost is still out.
        await server.releaseCallArrival(at: 0, with: .faulted("nux.bad_request"))
        try await waitFor("the edge's initial call_arrival finishes") {
            await edge.serverCallsInFlight == 0
        }

        let bookedWhileInFlight = try await edge.slot("booked_id")
        XCTAssertEqual(bookedWhileInFlight, .text(""))
        let cutOffWhileInFlight = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffWhileInFlight, .bool(false),
                       "a refusal while another attempt is still in flight must not settle the call offline")
        let asksWhileInFlight = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksWhileInFlight.count, 1,
                       "call must stay out while the second call_arrival attempt is in flight")

        // Now the in-flight repost answers Reply and settles the call.
        await server.releaseCallArrival(at: 0, with: .answer(Vectors.askedBookingReply(id: "bk_inflight_reply")))
        await device.waitForCallsWalk()

        let bookedFinal = try await edge.slot("booked_id")
        XCTAssertEqual(bookedFinal, .text("bk_inflight_reply"))
        let cutOffFinal = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffFinal, .bool(false))
        let asksFinal = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksFinal, [])
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// UNIV-8223 round 2, P2 (2): a foreground sets `.asking` while a
    /// `call_arrival` `Asked::Reply` delivery (`handInAsked`) is waiting on the
    /// presenter lane after passing any pre-wait check. Admission at the point
    /// of delivery must drop the answer so `session.asked` does not run while
    /// `.asking` (the call stays out), and the call settles once the foreground
    /// ask finishes.
    ///
    /// Oracle: `PrimerDevice.admit(.askedReply)` (`standing == .asking -> .dropped`).
    func testForegroundSettingAskingWhileCallArrivalReplyWaitsOnPresenterLaneDropsDeliveryAndSettlesAfterAsk() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        await server.answerCallArrivals(with: .answer(Vectors.askedBookingReply(id: "bk_lane_reply")))
        await server.answerAskAboutCalls(with: .answer(Vectors.askedBookingReply(id: "bk_lane_reply")))
        let (device, presenter, edge) = try await startedBookingDevice(server, askWait: Self.untilAnswered)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the initial call_arrival is held in flight") {
            await server.callArrivalsWaiting == 1
        }

        // Background so the start report is posted and taken (`askIfCurrent()`
        // returns bytes once the start is taken, so the upcoming foreground asks).
        device.presence(here: false)
        try await waitUntil("the leave is told to the presenter") {
            presenter.presencesTold.last?.here == false
        }
        try await waitFor("the start report is taken so the session will ask on foreground") {
            guard device.postsInFlight == 0 else { return false }
            return (try? await edge.server(now: nuxieMachineNow()) { session in (try session.askIfCurrent() != nil, []) })
                == true
        }
        XCTAssertEqual(device.admit(.askedReply), .now, "device must be settled before releasing call_arrival")

        // Hold the presenter lane, then release `call_arrival` so `handInAsked`
        // passes the pre-wait check and parks on the presenter lane.
        let laneGate = try await holdTheLane(of: presenter)
        defer { laneGate.open() }
        let loop = try XCTUnwrap(presenter.screenLoop)
        let beforeWaiting = loop.lane.waitingCount
        await server.release(.callArrival)
        try await waitUntil("handInAsked is waiting on the presenter lane") {
            loop.lane.waitingCount > beforeWaiting
        }

        // Foreground sets `.asking` while `handInAsked` is waiting on the lane.
        await server.holdAsks()
        device.presence(here: true)
        XCTAssertEqual(device.admit(.askedReply), .dropped,
                       "foreground must set .asking while delivery waits on presenter lane")

        // Unblock the presenter lane. `device.ask` waits behind `handInAsked`
        // on `device.lane`, so `server.waiting == 1` proves `handInAsked` finished.
        laneGate.open()
        try await waitFor("the foreground ask_if_current is held in flight") {
            await server.waiting == 1
        }

        let bookedWhileAsking = try await edge.slot("booked_id")
        XCTAssertEqual(bookedWhileAsking, .text(""),
                       "session.asked must not run when foreground set .asking during presenter lane wait")
        let cutOffWhileAsking = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffWhileAsking, .bool(false))
        let asksWhileAsking = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksWhileAsking.count, 1,
                       "call must stay out when delivery is dropped after presenter lane wait")

        // Release the foreground ask: the walk asks about the call and settles it.
        await server.release()
        try await waitFor("the call settles after the foreground ask finishes") {
            (try? await edge.slot("booked_id")) == .text("bk_lane_reply")
        }

        let kindsFinal = await server.kinds
        XCTAssertTrue(kindsFinal.contains(.askAboutCall),
                      "expected ask_about_call after foreground ask settled: \(kindsFinal)")
        let cutOffFinal = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffFinal, .bool(false))
        let asksFinal = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksFinal, [])
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// UNIV-8223 round 2, P2 (2): same presenter-lane wait race for an offline
    /// delivery (`handInOffline`). While `handInOffline` waits on the presenter
    /// lane, a foreground sets `.asking`; `session.reply(..., .failure(.offline))`
    /// must not run (the call stays out), and after the foreground ask settles,
    /// the walk reposts `call_arrival` and settles the call with `Asked::Reply`.
    ///
    /// Oracle: `PrimerDevice.admit(.askedReply)` (`standing == .asking -> .dropped`).
    func testForegroundSettingAskingWhileOfflineDeliveryWaitsOnPresenterLaneDropsDeliveryAndSettlesAfterAsk() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        await server.answerCallArrivals(with: .faulted("nux.bad_request"))
        let (device, presenter, edge) = try await startedBookingDevice(server, askWait: Self.untilAnswered)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the initial call_arrival is held in flight") {
            await server.callArrivalsWaiting == 1
        }

        // Background so the start report is taken and the upcoming foreground asks.
        device.presence(here: false)
        try await waitUntil("the leave is told to the presenter") {
            presenter.presencesTold.last?.here == false
        }
        try await waitFor("the start report is taken so the session will ask on foreground") {
            guard device.postsInFlight == 0 else { return false }
            return (try? await edge.server(now: nuxieMachineNow()) { session in (try session.askIfCurrent() != nil, []) })
                == true
        }
        XCTAssertEqual(device.admit(.askedReply), .now, "device must be settled before releasing call_arrival")

        // Hold the presenter lane, then release `call_arrival` with `.faulted`
        // so `handInOffline` passes the pre-wait check and parks on the lane.
        let laneGate = try await holdTheLane(of: presenter)
        defer { laneGate.open() }
        let loop = try XCTUnwrap(presenter.screenLoop)
        let beforeWaiting = loop.lane.waitingCount
        await server.release(.callArrival)
        try await waitUntil("handInOffline is waiting on the presenter lane") {
            loop.lane.waitingCount > beforeWaiting
        }

        // Foreground sets `.asking` while `handInOffline` waits on the lane.
        await server.holdAsks()
        await server.answerCallArrivals(with: .answer(Vectors.askedBookingReply(id: "bk_after_offline_drop")))
        device.presence(here: true)
        XCTAssertEqual(device.admit(.askedReply), .dropped,
                       "foreground must set .asking while offline delivery waits on presenter lane")

        // Unblock the presenter lane. `server.waiting == 1` proves `handInOffline`
        // finished and released `device.lane`.
        laneGate.open()
        try await waitFor("the foreground ask_if_current is held in flight") {
            await server.waiting == 1
        }

        let cutOffWhileAsking = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffWhileAsking, .bool(false),
                       "offline delivery must not run when foreground set .asking during presenter lane wait")
        let bookedWhileAsking = try await edge.slot("booked_id")
        XCTAssertEqual(bookedWhileAsking, .text(""))
        let asksWhileAsking = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksWhileAsking.count, 1,
                       "call must stay out when offline delivery is dropped after presenter lane wait")

        // Release the foreground ask: the walk reposts `call_arrival` and settles
        // the call with Reply.
        await server.release()
        try await waitFor("the call settles with Reply after the foreground ask finishes") {
            (try? await edge.slot("booked_id")) == .text("bk_after_offline_drop")
        }

        let cutOffFinal = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffFinal, .bool(false))
        let asksFinal = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksFinal, [])
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// Codex PR #639 P2: an in-flight `call_arrival` returns `.refused` while a
    /// foreground ask keeps the device in `.asking`. `send` latches the launch
    /// refusal so no later server walk can run; the local offline settlement
    /// must be retained while `.asking` and delivered once the ask settles.
    func testRefusedCallArrivalWhileForegroundAskIsInFlightSettlesOfflineOnceAskFinishes() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        let (device, presenter, edge) = try await startedBookingDevice(server)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the edge's initial call_arrival is held in flight") {
            await server.callArrivalsWaiting == 1
        }

        // Background so the start report is taken and a foreground will ask.
        device.presence(here: false)
        try await waitFor("the start report is taken so the session will ask on foreground") {
            guard device.postsInFlight == 0 else { return false }
            return (try? await edge.server(now: nuxieMachineNow()) { session in (try session.askIfCurrent() != nil, []) })
                == true
        }

        // Foreground sets `.asking` and holds the ask in flight.
        await server.holdAsks()
        device.presence(here: true)
        try await waitFor("the foreground ask_if_current is held in flight") {
            await server.waiting == 1
        }
        XCTAssertEqual(device.admit(.askedReply), .dropped,
                       "foreground ask must keep the device in .asking")

        // The in-flight `call_arrival` answers `.refused` while `.asking`: no
        // other attempt may have committed, so offline settlement is proven,
        // but it must wait until the ask finishes.
        await server.releaseCallArrival(at: 0, with: .refused("authentication_failed"))
        try await waitFor("the refused call_arrival task finishes") {
            await edge.serverCallsInFlight == 0
        }

        let cutOffWhileAsking = try await edge.slot("cut_off")
        XCTAssertEqual(cutOffWhileAsking, .bool(false),
                       "refused offline reply must not settle the call while .asking")
        let bookedWhileAsking = try await edge.slot("booked_id")
        XCTAssertEqual(bookedWhileAsking, .text(""))
        let asksWhileAsking = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksWhileAsking.count, 1,
                       "call must stay out while the foreground ask is in flight")

        // Release the foreground ask: admission opens (`.settled`), and the
        // retained local offline settlement must run even though `refused`
        // stops further server walks for this launch.
        await server.release()
        try await waitFor("the retained offline settlement runs once the ask finishes") {
            (try? await edge.slot("cut_off")) == .bool(true)
        }

        let bookedFinal = try await edge.slot("booked_id")
        XCTAssertEqual(bookedFinal, .text(""))
        let asksFinal = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksFinal, [], "settled call must leave session.callAsks()")
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// UNIV-8223 round 3, P2 (1): when a walk snapshots `[A, B]` and `A`
    /// settles via an earlier edge `postCallArrival` while the walk's repost
    /// for `A` is in flight, the late reply for `A` returns `.handled` rather
    /// than `.keepOut`, so `askAboutCallsNow` does not redeliver `A` and
    /// continues polling and settling `B`.
    func testWalkContinuesToSecondCallWhenLateReplyTargetsAlreadySettledFirstCall() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        let (device, presenter, edge) = try await startedBookingDevice(server, plan: Self.twoBookingsPlan)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("both initial call_arrival posts are held in flight") {
            await server.callArrivalsWaiting == 2
        }

        let pair: (bodyA: Data, bodyB: Data) = try await edge.server(now: nuxieMachineNow()) { session in
            let asks = try session.callAsks()
            guard asks.count == 2 else { return ((Data(), Data()), []) }
            return ((try session.callArrival(for: asks[0].call), try session.callArrival(for: asks[1].call)), [])
        }
        XCTAssertFalse(pair.bodyA.isEmpty)
        XCTAssertFalse(pair.bodyB.isEmpty)
        XCTAssertNotEqual(pair.bodyA, pair.bodyB)

        // Fail B's initial edge post with `.later` so B stays out for the walk
        // while A's initial edge post stays held in flight.
        await server.releaseCallArrival(matchingBody: pair.bodyB, with: .later("timeout"))
        try await waitFor("only A's initial call_arrival remains in flight at the edge") {
            await edge.serverCallsInFlight == 1
        }

        // Start a reconnect walk: it snapshots [A, B] and reposts A first.
        device.reconnected()
        try await waitFor("the walk's repost for A is held beside the edge's initial post") {
            await server.callArrivalsWaiting == 2
        }

        // Settle A through the edge's initial post while the walk's repost for
        // A is still in flight.
        await server.releaseCallArrival(matchingBody: pair.bodyA,
                                        with: .answer(Vectors.askedBookingReply(id: "bk_first")))
        try await waitFor("A settles from the edge's initial post") {
            let settledFirst = (try? await edge.slot("first_id")) == .text("bk_first")
            let inFlight = await edge.serverCallsInFlight
            return settledFirst && inFlight == 0
        }

        // Unblock future call_arrivals to answer B, then release the walk's
        // late reply for the already-settled A.
        await server.stopHolding(.callArrival)
        await server.answerCallArrivals(with: .answer(Vectors.askedBookingReply(id: "bk_second")))
        await server.releaseCallArrival(matchingBody: pair.bodyA,
                                        with: .answer(Vectors.askedBookingReply(id: "bk_first_late")))
        await device.waitForCallsWalk()

        let firstFinal = try await edge.slot("first_id")
        XCTAssertEqual(firstFinal, .text("bk_first"),
                       "late reply for already-settled A must not redeliver A")
        let secondFinal = try await edge.slot("second_id")
        XCTAssertEqual(secondFinal, .text("bk_second"),
                       "walk must continue past already-settled A and settle B")
        let asksFinal = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksFinal, [], "both settled calls must leave session.callAsks()")
        XCTAssertEqual(device.trackedCallAttemptsCount, 0, "settled calls must leave zero tracked attempt entries")
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// UNIV-8223 round 4, P2: when a walk snapshots `[A, B]` and `B` settles
    /// via its edge post while the walk is still polling `A`, advancing to `B`
    /// must not post a stale `call_arrival` for `B` or leak an attempt entry
    /// for `A` or `B`.
    func testWalkSkipsSecondCallSettledWhileFirstCallIsPolledAndLeavesNoTrackedEntries() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        let (device, presenter, edge) = try await startedBookingDevice(server, plan: Self.twoBookingsPlan)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("both initial call_arrival posts are held in flight") {
            await server.callArrivalsWaiting == 2
        }

        let pair: (bodyA: Data, bodyB: Data) = try await edge.server(now: nuxieMachineNow()) { session in
            let asks = try session.callAsks()
            guard asks.count == 2 else { return ((Data(), Data()), []) }
            return ((try session.callArrival(for: asks[0].call), try session.callArrival(for: asks[1].call)), [])
        }
        XCTAssertFalse(pair.bodyA.isEmpty)
        XCTAssertFalse(pair.bodyB.isEmpty)
        XCTAssertNotEqual(pair.bodyA, pair.bodyB)

        // Start a reconnect walk: it snapshots [A, B] and holds its repost for A.
        device.reconnected()
        try await waitFor("the walk's repost for A is held alongside both edge posts") {
            await server.callArrivalsWaiting == 3
        }

        // While the walk is parked on A, settle B through its edge post so B
        // settles and prunes before the walk loop advances to B.
        await server.releaseCallArrival(matchingBody: pair.bodyB,
                                        with: .answer(Vectors.askedBookingReply(id: "bk_second_early")))
        try await waitFor("B settles while the walk is still polling A") {
            let settledSecond = (try? await edge.slot("second_id")) == .text("bk_second_early")
            let inFlight = await edge.serverCallsInFlight
            return settledSecond && inFlight == 1
        }

        // Fail A's edge post with `.later` and settle A via the walk's repost.
        await server.stopHolding(.callArrival)
        await server.releaseCallArrival(matchingBody: pair.bodyA, with: .later("timeout"))
        try await waitFor("A's edge post finishes") {
            await edge.serverCallsInFlight == 0
        }
        await server.releaseCallArrival(matchingBody: pair.bodyA,
                                        with: .answer(Vectors.askedBookingReply(id: "bk_first_walk")))
        await device.waitForCallsWalk()

        let firstFinal = try await edge.slot("first_id")
        XCTAssertEqual(firstFinal, .text("bk_first_walk"))
        let secondFinal = try await edge.slot("second_id")
        XCTAssertEqual(secondFinal, .text("bk_second_early"))
        let postsForB = await server.heard.filter { $0.kind == .callArrival && $0.body == pair.bodyB }
        XCTAssertEqual(postsForB.count, 1,
                       "walk must not post a stale call_arrival for B after B settled while A was polled")
        let asksFinal = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksFinal, [])
        XCTAssertEqual(device.trackedCallAttemptsCount, 0,
                       "neither A nor B may leave a leaked attempt entry after settling")
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// UNIV-8223 round 5, P2 #4: a queued edge `postServerCall()` task that
    /// runs after a walk already settled the call in the same record epoch
    /// confirms the call is no longer open on the session, posts nothing, and
    /// leaves zero tracked attempt entries.
    func testStaleEdgeServerCallAfterWalkSettledPostsNothingAndLeaksNoEntry() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        let (device, presenter, edge) = try await startedBookingDevice(server)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the edge's initial call_arrival is held in flight") {
            await server.callArrivalsWaiting == 1
        }
        let info: (call: PrimerMachineCallID, body: Data) = try await edge.server(now: nuxieMachineNow()) { session in
            let ask = try XCTUnwrap(try session.callAsks().first)
            return ((ask.call, try session.callArrival(for: ask.call)), [])
        }
        let stalePost = device.postServerCall()

        // Settle the call via its in-flight arrival and wait for pruning.
        await server.stopHolding(.callArrival)
        await server.releaseCallArrival(at: 0, with: .answer(Vectors.askedBookingReply(id: "bk_done")))
        try await waitFor("the call settles with Reply") {
            let booked = (try? await edge.slot("booked_id")) == .text("bk_done")
            let inFlight = await edge.serverCallsInFlight
            return booked && inFlight == 0
        }
        XCTAssertEqual(device.trackedCallAttemptsCount, 0)
        let arrivalsBefore = await server.heard.filter { $0.kind == .callArrival }.count

        // Simulate a late queued edge task waking up on @MainActor after the
        // call has already settled and pruned.
        await server.answerCallArrivals(with: .later("timeout"))
        let outcome = await stalePost(info.call, info.body)
        XCTAssertEqual(outcome, .handled)

        let arrivalsAfter = await server.heard.filter { $0.kind == .callArrival }.count
        XCTAssertEqual(arrivalsAfter, arrivalsBefore,
                       "stale edge task after settlement must not repost call_arrival")
        XCTAssertEqual(device.trackedCallAttemptsCount, 0,
                       "stale edge task after settlement must not leak an attempt entry")
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// UNIV-8223 round 5, P2 #3: once a record closes and hands back (advancing
    /// `recordEpoch`), any stale `postServerCall()` captured from the previous
    /// epoch bails immediately with zero network posts and zero leaked entries.
    func testStaleEdgeServerCallFromPreviousEpochPostsNothingAndLeaksNoEntry() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        let (device, presenter, edge) = try await startedBookingDevice(server)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the edge's initial call_arrival is held in flight") {
            await server.callArrivalsWaiting == 1
        }
        let info: (call: PrimerMachineCallID, body: Data) = try await edge.server(now: nuxieMachineNow()) { session in
            let ask = try XCTUnwrap(try session.callAsks().first)
            return ((ask.call, try session.callArrival(for: ask.call)), [])
        }
        let stalePost = device.postServerCall()
        let epochBefore = device.currentRecordEpoch

        // End the open session record and hand the edge back so `recordEpoch`
        // advances and tracked attempts reset.
        await server.releaseCallArrival(at: 0, with: .later("timeout"))
        await device.fault()
        presenter.end()
        device.recordOver(of: presenter)
        try await waitUntil("recordEpoch advances after recordOver and renewal") {
            device.currentRecordEpoch > epochBefore
        }

        let arrivalsBefore = await server.heard.filter { $0.kind == .callArrival }.count
        let outcome = await stalePost(info.call, info.body)
        XCTAssertEqual(outcome, .handled)
        let arrivalsAfter = await server.heard.filter { $0.kind == .callArrival }.count
        XCTAssertEqual(arrivalsAfter, arrivalsBefore,
                       "stale edge task from an old recordEpoch must not post call_arrival")
        XCTAssertEqual(device.trackedCallAttemptsCount, 0,
                       "stale edge task from an old recordEpoch must not leak an attempt entry")
    }

    /// UNIV-8223 round 5, P2 #2: an `Asked::Offline` answer reopens the call
    /// before delivering `handInOffline`, settles offline cleanly, and leaves
    /// zero tracked attempt entries behind.
    func testAskedOfflineResponseSettlesCallOfflineAndLeavesZeroTrackedEntries() async throws {
        let server = FakeServer()
        await server.answerCallArrivals(with: .answer(Vectors.askedOffline))
        let (device, presenter, edge) = try await startedBookingDevice(server)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("Asked::Offline runs the offline failure branch") {
            let cutOff = (try? await edge.slot("cut_off")) == .bool(true)
            let inFlight = await edge.serverCallsInFlight
            return cutOff && inFlight == 0
        }
        let asksFinal = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksFinal, [])
        XCTAssertEqual(device.trackedCallAttemptsCount, 0)
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// UNIV-8223 round 6, P2 #2: when a record closes/renews (advancing
    /// `recordEpoch`) while a `postCallArrival` call is paused on the lane or
    /// before its spawned send runs, the spawned task rechecks `recordEpoch`
    /// and `!Task.isCancelled` right before `send(.callArrival, body)` and
    /// sends zero network requests.
    func testEpochBumpBeforeSpawnedCallArrivalRunsSendsNoNetworkRequest() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        let (device, presenter, edge) = try await startedBookingDevice(server)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the edge's initial call_arrival is held in flight") {
            await server.callArrivalsWaiting == 1
        }
        let info: (call: PrimerMachineCallID, body: Data) = try await edge.server(now: nuxieMachineNow()) { session in
            let ask = try XCTUnwrap(try session.callAsks().first)
            return ((ask.call, try session.callArrival(for: ask.call)), [])
        }
        let capturedPost = device.postServerCall()
        let epochBefore = device.currentRecordEpoch

        // Finish the initial arrival with `.later` so the call stays open, then
        // hold the device lane while queuing `capturedPost` and closing/handing
        // back the record so `recordEpoch` bumps before `capturedPost` can send.
        await server.releaseCallArrival(at: 0, with: .later("timeout"))
        try await waitFor("initial call_arrival finishes") {
            await edge.serverCallsInFlight == 0
        }
        let arrivalsBefore = await server.heard.filter { $0.kind == .callArrival }.count

        let laneGate = Gate()
        let holder = Task { await device.holdingLane { await laneGate.wait() } }
        defer { laneGate.open() }
        try await waitUntil("device lane is held") { laneGate.holding }

        // Queue fault + recordOver behind `laneGate`, and start `staleTask`
        // (which enters `postCallArrival` and reserves `epochBefore` before
        // queueing on `device.lane`), then release `laneGate`.
        let faultTask = Task { await device.fault() }
        let staleTask = Task { await capturedPost(info.call, info.body) }
        presenter.end()
        device.recordOver(of: presenter)
        laneGate.open()
        await holder.value
        await faultTask.value
        _ = await staleTask.value

        try await waitUntil("recordEpoch advances after recordOver and renewal") {
            device.currentRecordEpoch > epochBefore
        }
        let arrivalsAfter = await server.heard.filter { $0.kind == .callArrival }.count
        XCTAssertEqual(arrivalsAfter, arrivalsBefore,
                       "epoch bump before spawned call_arrival runs must send zero network requests")
        XCTAssertEqual(device.trackedCallAttemptsCount, 0)
    }

    /// UNIV-8223 round 7, P2: when a concurrent attempt returns `.refused`
    /// while a second `postCallArrival` is cancelled before sending, the call
    /// settles offline instead of being stranded by the latched launch refusal,
    /// leaving zero tracked entries.
    func testRefusedAttemptWithCancelledConcurrentPostSettlesOfflineAndLeavesZeroTrackedEntries() async throws {
        let server = FakeServer()
        await server.holdCallArrivals()
        let (device, presenter, edge) = try await startedBookingDevice(server)
        defer {
            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        try await waitFor("the edge's initial call_arrival is held in flight") {
            await server.callArrivalsWaiting == 1
        }
        let info: (call: PrimerMachineCallID, body: Data) = try await edge.server(now: nuxieMachineNow()) { session in
            let ask = try XCTUnwrap(try session.callAsks().first)
            return ((ask.call, try session.callArrival(for: ask.call)), [])
        }
        let extraPost = device.postServerCall()

        // Start a second post and cancel it right as the first attempt returns
        // `.refused`, proving the call still settles offline cleanly.
        let cancelledTask = Task { await extraPost(info.call, info.body) }
        cancelledTask.cancel()
        await server.releaseCallArrival(at: 0, with: .refused("authentication_failed"))
        _ = await cancelledTask.value

        try await waitFor("the call settles offline after refusal and cancelled concurrent post") {
            let cutOff = (try? await edge.slot("cut_off")) == .bool(true)
            let inFlight = await edge.serverCallsInFlight
            return cutOff && inFlight == 0
        }
        let asksFinal = try await edge.server(now: nuxieMachineNow()) { session in
            (try session.callAsks(), [])
        }
        XCTAssertEqual(asksFinal, [])
        XCTAssertEqual(device.trackedCallAttemptsCount, 0)
        let fault = await edge.fault
        XCTAssertNil(fault)
    }

    /// Regression test for UNIV-8158 (disk format 2): a server-placed mutation
    /// call made before an app kill (while its initial `call_arrival` is still
    /// in flight and unanswered) survives `primer_machine_disk` ->
    /// `primer_machine_restore`. On relaunch with no open record, `PrimerDevice`'s
    /// launch walk posts the exact same `call_arrival` bytes, keeps the call
    /// persisted across a second kill after `Asked::Wait`, and clears it from
    /// disk once settled by `Asked::Reply`.
    func testPendingServerCallArrivalSurvivesAppKillAndSettlesOnRelaunch() async throws {
        let firstServer = FakeServer()
        await firstServer.holdCallArrivals()
        let (firstDevice, presenter, edge) = try await startedBookingDevice(firstServer)

        try await waitFor("the initial call_arrival is held in flight before app kill") {
            await firstServer.callArrivalsWaiting == 1
        }
        let initialArrivals = await firstServer.heard.filter { $0.kind == .callArrival }
        let expectedBody = try XCTUnwrap(initialArrivals.first?.body)
        XCTAssertEqual(expectedBody.prefix(7), Data([0x50, 0x52, 0x4d, 0x43, 0x09, 0x05, 0x00]))
        // Ensure the edge's disk write containing the pending call arrival has landed.
        let kept = PrimerDisk.Kept(person: her, experience: "exp_booking", plan: String(repeating: "ab", count: 32))
        let disk = PrimerDisk(directory: directory.appendingPathComponent("disk", isDirectory: true))
        try await waitFor("disk holds the pending call arrival before kill") {
            guard let saved = disk.read(kept) else { return false }
            let probe = try? PrimerMachineSession(compiling: Self.bookingPlan)
            guard let probe else { return false }
            try? probe.restore(saved)
            return ((try? probe.callAsks().count) ?? 0) == 1
        }

        // Simulate app kill while the initial call_arrival is still unanswered.
        presenter.end()
        firstDevice.recordOver(of: presenter)
        firstDevice.end()
        await firstServer.releaseCallArrival(at: 0, with: .later("killed"))
        _ = edge

        // First relaunch (no open record): launch walk posts the persisted
        // call_arrival; server answers Wait, so it stays persisted across a
        // second kill.
        let secondServer = FakeServer()
        await secondServer.answerCallArrivals(with: .answer(Vectors.askedWaits))
        let secondDevice = try PrimerDevice(
            kept: kept,
            viewsSHA256: String(repeating: "cd", count: 32),
            openSession: { try PrimerMachineSession(compiling: Self.bookingPlan) },
            transport: secondServer,
            disk: disk,
            tracks: nil,
            refusal: PrimerRefusal(),
            askWait: PrimerHost.launchAskWait,
            appHere: { true },
            worldNow: { (online: true, clear: true) }
        )
        secondDevice.launch()
        try await waitFor("relaunch after kill reposts the persisted call_arrival") {
            await secondServer.heard.contains { $0.kind == .callArrival }
        }
        await secondDevice.waitForCallsWalk()
        let secondArrivals = await secondServer.heard.filter { $0.kind == .callArrival }
        XCTAssertEqual(secondArrivals.count, 1)
        XCTAssertEqual(secondArrivals.first?.body, expectedBody,
                       "restored call_arrival bytes must match the pre-kill arrival")
        let secondKinds = await secondServer.kinds
        XCTAssertFalse(secondKinds.contains(.askAboutCall),
                       "must post call_arrival before ask_about_call after relaunch")
        secondDevice.end()

        // Second relaunch: still persisted on disk after Wait; server answers
        // Reply, settling and clearing the persisted call from disk.
        let thirdServer = FakeServer()
        await thirdServer.answerCallArrivals(with: .answer(Vectors.askedBookingReply(id: "bk_after_kill")))
        let thirdDevice = try PrimerDevice(
            kept: kept,
            viewsSHA256: String(repeating: "cd", count: 32),
            openSession: { try PrimerMachineSession(compiling: Self.bookingPlan) },
            transport: thirdServer,
            disk: disk,
            tracks: nil,
            refusal: PrimerRefusal(),
            askWait: PrimerHost.launchAskWait,
            appHere: { true },
            worldNow: { (online: true, clear: true) }
        )
        defer { thirdDevice.end() }
        thirdDevice.launch()
        try await waitFor("second relaunch posts the persisted call_arrival and settles it") {
            await thirdServer.heard.contains { $0.kind == .callArrival }
        }
        await thirdDevice.waitForCallsWalk()
        let thirdArrivals = await thirdServer.heard.filter { $0.kind == .callArrival }
        XCTAssertEqual(thirdArrivals.count, 1)
        XCTAssertEqual(thirdArrivals.first?.body, expectedBody)

        // Verify disk no longer holds the settled call.
        try await waitFor("settled call clears from disk") {
            guard let saved = disk.read(kept) else { return false }
            let probe = try? PrimerMachineSession(compiling: Self.bookingPlan)
            guard let probe else { return false }
            try? probe.restore(saved)
            return ((try? probe.callAsks()) ?? nil) == []
        }
        XCTAssertEqual(thirdDevice.trackedCallAttemptsCount, 0)
    }

    /// Start a `PrimerDevice`, presenter, and edge over the compiled server-call
    /// booking plan, wired with `device.postServerCall()`.
    private func startedBookingDevice(
        _ server: FakeServer,
        plan: PrimerMachinePlanSource = PrimerWalkTests.bookingPlan,
        askWait: TimeInterval = PrimerHost.launchAskWait,
        worldNow: @escaping @Sendable @MainActor () -> (online: Bool, clear: Bool) = { (online: true, clear: true) },
        beforeStart: () -> Void = {}
    ) async throws
        -> (device: PrimerDevice, presenter: PrimerMachineSheetPresenter, edge: PrimerMachineEdge) {
        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let kept = PrimerDisk.Kept(person: her, experience: "exp_booking", plan: String(repeating: "ab", count: 32))
        let disk = PrimerDisk(directory: directory.appendingPathComponent("disk", isDirectory: true))
        let device = try PrimerDevice(
            kept: kept,
            viewsSHA256: String(repeating: "cd", count: 32),
            openSession: { try PrimerMachineSession(compiling: plan) },
            transport: server,
            disk: disk,
            tracks: nil,
            refusal: PrimerRefusal(),
            askWait: askWait,
            appHere: { true },
            worldNow: worldNow
        )
        device.launch()
        try await waitFor("the booking device finishes its launch walk") {
            await server.kinds.contains(.takeCopy)
        }
        beforeStart()
        let presenter = PrimerMachineSheetPresenter(host: presenting) { _ in }
        await device.free(for: presenter)
        var createdEdge: PrimerMachineEdge?
        await presenter.start(.event("opened", values: [])) { onReport in
            let edge = device.lend(to: presenter) { session in
                PrimerMachineEdge(
                    session: session,
                    store: PrimerMachineStandInStore(),
                    bytes: EmptyByteSource(),
                    keepDisk: device.keepDisk(),
                    tracked: device.tracked(),
                    serverCall: device.postServerCall(),
                    onReport: onReport
                )
            }
            createdEdge = edge
            return (edge, try PrimerMachineSession(compiling: plan))
        }
        let edge = try XCTUnwrap(createdEdge, "booking edge was not created")
        return (device, presenter, edge)
    }

    private static let bookingPlan = PrimerMachinePlanSource(
        files: [PrimerMachineSourceFile(path: "main.pr", text: """
            routes nav
              page "/"

            shape Booking
              id: string

            send server book(email: string): Booking

            event client opened()

            component Booker
              state booked_id = ""
              state cut_off = false

              mutation booked: Booking  then confirmed

              on opened
                open

              action open
                nav = push(nav, path("page"))
                send booked = book(email="ana@example.com")

              action confirmed
                match booked
                  case some(done)
                    booked_id = done.id
                  case none
                    booked_id = ""

              task missed  when failed(booked) and here
                change(mark_missed)

              action mark_missed
                cut_off = true

              view
                for e in stack(nav) key=e.id
                  Page(booked_id=booked_id, missed=failed(booked))  presentation="cover"

            component Page
              props
                booked_id: string
                missed: boolean

              view
                column padding=24 gap=12 background-color=#0d1214
                  text "Booking" color=#eef3f1 font-size=24 id="title"
                  if booked_id != ""
                    text `Booked ${booked_id}` color=#9fcdb9 font-size=20 id="booked"
                  if missed
                    text "Offline" color=#e8a598 font-size=16 id="missed"
            """)],
        assets: [], root: "main", app: "app", experience: "booking", version: 1)

    private static let twoBookingsPlan = PrimerMachinePlanSource(
        files: [PrimerMachineSourceFile(path: "main.pr", text: """
            routes nav
              page "/"

            shape Booking
              id: string

            send server book(email: string): Booking

            event client opened()

            component Booker
              state first_id = ""
              state second_id = ""

              mutation first_booking: Booking  then confirmed_first
              mutation second_booking: Booking  then confirmed_second

              on opened
                open

              action open
                nav = push(nav, path("page"))
                send first_booking = book(email="first@example.com")
                send second_booking = book(email="second@example.com")

              action confirmed_first
                match first_booking
                  case some(done)
                    first_id = done.id
                  case none
                    first_id = ""

              action confirmed_second
                match second_booking
                  case some(done)
                    second_id = done.id
                  case none
                    second_id = ""

              view
                for e in stack(nav) key=e.id
                  Page(first_id=first_id, second_id=second_id)  presentation="cover"

            component Page
              props
                first_id: string
                second_id: string

              view
                column padding=24 gap=12 background-color=#0d1214
                  text "Two Bookings" color=#eef3f1 font-size=24 id="title"
                  if first_id != ""
                    text `First ${first_id}` color=#9fcdb9 font-size=20 id="first"
                  if second_id != ""
                    text `Second ${second_id}` color=#9fcdb9 font-size=20 id="second"
            """)],
        assets: [], root: "main", app: "app", experience: "two_bookings", version: 1)

    /// The session restored from the disk of the listed publication for her.
    private func keptSession() throws -> PrimerMachineSession {
        let publication = try XCTUnwrap(publication)
        let folder = try bytesFolder(String(publication.plan.key.prefix { $0 != "/" }))
        let session = try PrimerMachineSession(plan: Data(contentsOf: folder.appendingPathComponent("plan.bin")),
                                              views: Data(contentsOf: folder.appendingPathComponent("views.bin")))
        let id = SHA256.hash(data: Data(publication.experienceId.utf8)).map { String(format: "%02x", $0) }.joined()
        let disk = directory.appendingPathComponent("disk").appendingPathComponent("\(her)-\(id)-\(publication.plan.sha256)")
        try session.restore(Data(contentsOf: disk))
        return session
    }

    /// The tracks the disk of the listed publication holds for her, read
    /// back by a session of its own plan and views.
    private func tracksKept() throws -> [PrimerMachineTrack] {
        try keptSession().tracks()
    }
}

/// A track service whose captures fail until [`capturesFromNow()`], then
/// hold; it keeps each track it captured, in order.
private final class SwitchingTracks: PrimerTrackService, @unchecked Sendable {
    private let lock = NSLock()
    private var captures = false
    private var tries = 0
    private var kept: [PrimerTrack] = []

    var tried: Int { lock.withLock { tries } }
    var captured: [PrimerTrack] { lock.withLock { kept } }

    func capturesFromNow() { lock.withLock { captures = true } }

    func capture(_ track: PrimerTrack) async -> Bool {
        lock.withLock {
            tries += 1
            if captures { kept.append(track) }
            return captures
        }
    }
}

/// The bytes the server and the device share, as the parent's
/// `nux-conversation` tests pin them (the machine suite's
/// `Fixtures/conversation/vectors.json`, with its provenance).
private enum Vectors {
    /// `ask-holding-none`: an ask with no copy.
    static let askHoldingNone = hex("50524d4306050000")
    /// `answer-current-has-7`: the copy, none, is current.
    static let answerCurrent = hex("50524d4304050001000001070000000000000000000000")
    /// `answer-not-current`: the copy is not current; she is elsewhere.
    static let answerNotCurrent = hex("50524d4304050000010200000000000000010000000000")
    /// `copy-none`: no copy for this device.
    static let copyNone = hex("50524d4308050000")
    /// `asked-waits`: `Asked::Wait`.
    static let askedWaits = hex("50524d4305050002")
    /// `asked-offline`: `Asked::Offline`.
    static let askedOffline = hex("50524d4305050003")

    /// Conversation v5 `Asked::Reply(Reply::Value([Value::Text(id)]))` for
    /// `shape Booking { id: string }`.
    static func askedBookingReply(id: String) -> Data {
        var bytes = hex("50524d4305050001010100000003")
        let utf8 = Data(id.utf8)
        var length = UInt32(utf8.count).littleEndian
        bytes.append(Data(bytes: &length, count: 4))
        bytes.append(utf8)
        return bytes
    }

    /// The answer that the server took every item up to `number`: taken-5's
    /// header, then the number, as the form writes a `u64`.
    static func taken(_ number: UInt64) -> Data {
        hex("50524d43030500") + withUnsafeBytes(of: number.littleEndian) { Data($0) }
    }

    static func hex(_ text: String) -> Data {
        Data(stride(from: 0, to: text.count, by: 2).map { at in
            let start = text.index(text.startIndex, offsetBy: at)
            return UInt8(text[start..<text.index(start, offsetBy: 2)], radix: 16)!
        })
    }
}

/// A server that hears each request in the order it came and answers with
/// the pinned bytes: the ask with the copy (none) current, each report with
/// its own number taken, a take with no copy.
private actor FakeServer: PrimerTransport {
    struct Heard: Equatable {
        let kind: PrimerRequest.Kind
        let body: Data
        let open: Bool
        var experience = ""

        /// A report's number: the eight bytes after its header.
        var number: UInt64? {
            guard kind == .report, body.count >= 15 else { return nil }
            return body.dropFirst(7).prefix(8).reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
    }

    /// A request held unanswered: its kind, its place among those heard, and
    /// how it goes on (nil uses the configured reply; a `PrimerReply` overrides it).
    private struct Held {
        let kind: PrimerRequest.Kind
        let id: Int
        let go: CheckedContinuation<PrimerReply?, Never>
    }

    private(set) var heard: [Heard] = []
    private var holding: Set<PrimerRequest.Kind> = []
    private var held: [Held] = []
    /// Requests cancelled before they were held.
    private var cancelled: Set<Int> = []
    private var takesReports = true
    private var answersCancelled = false
    private var askAnswer = Vectors.answerCurrent

    var kinds: [PrimerRequest.Kind] { heard.map(\.kind) }
    /// The asks held unanswered.
    var waiting: Int { held.filter { $0.kind == .askIfCurrent }.count }
    /// The reports held unanswered.
    var reportsWaiting: Int { held.filter { $0.kind == .report }.count }
    /// The call arrivals held unanswered.
    var callArrivalsWaiting: Int { held.filter { $0.kind == .callArrival }.count }

    /// Answer no ask until [`release()`].
    func holdAsks() { holding.insert(.askIfCurrent) }

    /// Answer no report until [`release(_:failing:)`].
    func holdReports() { holding.insert(.report) }

    /// Answer no take until [`release(_:failing:)`].
    func holdTakes() { holding.insert(.takeCopy) }

    /// Answer no call arrival until [`release(_:failing:)`].
    func holdCallArrivals() { holding.insert(.callArrival) }

    /// Answer each held ask, or, `failing`, fail it as a server that could
    /// not answer; hold none from now.
    func release(failing: Bool = false) { release(.askIfCurrent, failing: failing) }

    /// Answer, or fail, each held request of `kind`; hold none from now.
    func release(_ kind: PrimerRequest.Kind, failing: Bool = false) {
        holding.remove(kind)
        let going = held.filter { $0.kind == kind }
        held.removeAll { $0.kind == kind }
        let overrideReply: PrimerReply? = failing ? .later("cancelled_or_status_503") : nil
        going.forEach { $0.go.resume(returning: overrideReply) }
    }

    /// Stop holding future requests of `kind` without releasing requests already held.
    func stopHolding(_ kind: PrimerRequest.Kind) {
        holding.remove(kind)
    }

    /// Resume the `index`-th currently held `call_arrival` request (0 = oldest)
    /// with `reply`, leaving all other held requests untouched.
    func releaseCallArrival(at index: Int, with reply: PrimerReply) {
        let matching = held.indices.filter { held[$0].kind == .callArrival }
        guard index < matching.count else { return }
        held.remove(at: matching[index]).go.resume(returning: reply)
    }

    /// Resume the oldest currently held `call_arrival` request whose body
    /// matches `body` with `reply`, leaving all other held requests untouched.
    func releaseCallArrival(matchingBody body: Data, with reply: PrimerReply) {
        guard let at = held.firstIndex(where: { $0.kind == .callArrival && heard[$0.id - 1].body == body }) else {
            return
        }
        held.remove(at: at).go.resume(returning: reply)
    }

    /// Answer the oldest held ask alone; the rest stay held.
    func releaseFirstAsk() {
        guard let at = held.firstIndex(where: { $0.kind == .askIfCurrent }) else { return }
        held.remove(at: at).go.resume(returning: nil)
    }

    /// Answer no report: each stays for the next post.
    func leaveReportsUntaken() { takesReports = false }

    /// Answer each report again from now.
    func takeReports() { takesReports = true }

    /// A cancelled request still gets its answer, late, as one whose reply
    /// was already on its way.
    func answerCancelledRequests() { answersCancelled = true }

    /// Answer each ask from now that the copy the device holds is not
    /// current (`answer-not-current`).
    func answerAsksNotCurrent() { askAnswer = Vectors.answerNotCurrent }

    /// Refuse each ask from now, as a server that will not hear this device.
    func refuseAsks() { refusesAsks = true }
    private var refusesAsks = false

    /// Refuse each ask from now about `experience` alone.
    func refuseAsks(of experience: String) { refusesAsksOf.insert(experience) }
    private var refusesAsksOf: Set<String> = []

    /// Answer each take from now that the device's plan is not the current
    /// one (`nux.other_version`).
    func answerTakesNotCurrent() { takesNotCurrent = true }
    private var takesNotCurrent = false

    /// Answer each take from now with `body` (by default `copy-none`).
    func answerTakes(with body: Data) { takeAnswer = body }
    private var takeAnswer = Vectors.copyNone

    /// Answer each `call_arrival` from now with `reply` (by default `.later("status_503")`).
    func answerCallArrivals(with reply: PrimerReply) { callArrivalReply = reply }
    private var callArrivalReply: PrimerReply = .later("status_503")

    /// Answer each `ask_about_call` from now with `reply` (by default `.later("status_503")`).
    func answerAskAboutCalls(with reply: PrimerReply) { askAboutCallReply = reply }
    private var askAboutCallReply: PrimerReply = .later("status_503")

    func post(_ request: PrimerRequest, for person: UInt64) async -> PrimerReply {
        let heard = Heard(kind: request.kind, body: request.body, open: request.open,
                          experience: request.experienceId)
        self.heard.append(heard)
        let id = self.heard.count
        if holding.contains(request.kind) {
            // A request whose task is cancelled ends at once, as a
            // URLSession request does: no answer.
            let overrideReply = await withTaskCancellationHandler {
                await withCheckedContinuation { (go: CheckedContinuation<PrimerReply?, Never>) in
                    if cancelled.contains(id) {
                        go.resume(returning: .later("cancelled_or_status_503"))
                    } else {
                        held.append(Held(kind: request.kind, id: id, go: go))
                    }
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
            if let overrideReply { return overrideReply }
        }
        switch request.kind {
        case .askIfCurrent:
            if refusesAsks || refusesAsksOf.contains(request.experienceId) { return .refused("nux.device_refused") }
            return .answer(askAnswer)
        case .report:
            guard takesReports, let number = heard.number else { return .later("status_503") }
            return .answer(Vectors.taken(number))
        case .takeCopy:
            if takesNotCurrent { return .notCurrent }
            return .answer(takeAnswer)
        case .askAboutCall:
            return askAboutCallReply
        case .callArrival:
            return callArrivalReply
        }
    }

    private func cancel(_ id: Int) {
        guard !answersCancelled else { return }
        if let at = held.firstIndex(where: { $0.id == id }) {
            held.remove(at: at).go.resume(returning: .later("cancelled_or_status_503"))
        } else {
            cancelled.insert(id)
        }
    }
}

/// A view controller that holds back each dismissal of what it presents
/// while it is `holding`, until [`letGo()`].
private final class HoldsDismissal: UIViewController {
    var holding = false
    private var held: [() -> Void] = []

    /// A dismissal is held back.
    var holdsOne: Bool { !held.isEmpty }

    override func dismiss(animated: Bool, completion: (() -> Void)? = nil) {
        guard holding else { return super.dismiss(animated: animated, completion: completion) }
        held.append { [weak self] in self?.dismissNow(animated: animated, completion: completion) }
    }

    private func dismissNow(animated: Bool, completion: (() -> Void)?) {
        super.dismiss(animated: animated, completion: completion)
    }

    func letGo() {
        holding = false
        let going = held
        held = []
        going.forEach { $0() }
    }
}

/// Holds a loop's lane or an edge's turn from inside it until it is
/// opened.
@MainActor
private final class Gate {
    private(set) var holding = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var opened = false

    func wait() async {
        holding = true
        guard !opened else { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func open() {
        opened = true
        waiting?.resume()
        waiting = nil
    }
}

/// Wait, a little at a time, until `done`, or fail the test after `seconds`.
@MainActor
private func waitFor(_ what: String, seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line,
                     _ done: () async throws -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while try await !done() {
        guard Date() < deadline else { return XCTFail("timed out waiting until \(what)", file: file, line: line) }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
}

private let her: UInt64 = 1

/// Milliseconds since the Unix epoch, the clock the machine and the device
/// read (`nuxieMachineNow`).
private func nuxieMachineNow() -> Int64 {
    Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
}
#endif
