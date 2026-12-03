#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie
import NuxieMachine
import NuxieMachineTestSupport
import UIKit
import XCTest

/// The host's walks with the server, against a fake server in this target
/// that hears each request and answers with the bytes the conversation's
/// byte form pins. The oracles:
///
/// - the order: `nux_machine.h` (THE DEVICE AND THE SERVER, steps 1 to 5)
///   in the order the parent's client host names (`order.rs`: `LAUNCH`,
///   `CLOSE`);
/// - the bytes: the parent's `nux-conversation` tests (`tests/bytes.rs`),
///   copied with their provenance into the machine suite's
///   `Fixtures/conversation`;
/// - the rulings of the map this work follows: one device session for each
///   person and listed Experience, alive for the process (Q1); an event that
///   comes while the launch's ask is out waits until it is answered, fails
///   or `NuxHost.launchAskWait` passes, and no event waits after the launch
///   (Q2, as Levi ruled it); one item per request (Q5); no timer (Q11).
@MainActor
final class NuxWalkTests: XCTestCase {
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
        func purchase(id: String, for person: UInt64, from publication: NuxPublication) async -> NuxPurchaseStatus {
            .failed
        }
        func restore(for person: UInt64) async -> NuxPurchaseStatus { .failed }
    }

    private struct NoTracks: NuxTrackService {
        func capture(_ track: NuxTrack) async -> Bool { true }
    }

    private var files: NuxFiles { NuxFiles(directory: directory.appendingPathComponent("files"), session: .shared) }

    /// A host over `two-starts-first` that reaches `server`, begun and
    /// listed for her; and the view controller it presents from.
    private func begun(_ server: FakeServer, presenting: UIViewController = UIViewController(),
                       askWait: TimeInterval = NuxHost.launchAskWait) async throws
        -> (NuxHost, UIViewController) {
        window = try sceneWindow(presenting)
        let host = NuxHost(presentingFrom: { presenting }, askWait: askWait)
        await host.begin(NuxExperienceServices(directory: directory, files: files, store: NoStore(), install: UUID(),
                                               tracks: NoTracks(), transport: server))
        host.personIs(her)
        let bytes = try bytesFolder("two-starts-first").deletingLastPathComponent()
        let publications = try NuxFixture.publications(["two-starts-first"], under: bytes)
        await host.profile(publications, assetBase: bytes, person: her, admission: 1)
        return (host, presenting)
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
        await host.offer(NuxEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: her))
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
        await host.offer(NuxEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: her))
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertNil(presenting.presentedViewController, "a record started before the ask failed")

        await server.release(failing: true)
        try await waitUntil("the record presents once the ask fails") {
            presenting.presentedViewController != nil
        }
        await host.end()
    }

    /// Q2: an ask that is neither answered nor failed holds the event for
    /// `NuxHost.launchAskWait` and no longer: the record then starts on what
    /// the phone knows, with the ask still out.
    func testAnEventWaitsForTheLaunchsAskNoLongerThanTheWait() async throws {
        let server = FakeServer()
        await server.holdAsks()
        let launched = Date()
        let (host, presenting) = try await begun(server)
        try await waitFor("the launch asks") { await server.waiting == 1 }
        await host.offer(NuxEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: her))
        try await waitUntil("the record presents once the wait is over") {
            presenting.presentedViewController != nil
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(launched), NuxHost.launchAskWait,
                                    "the record started before the wait was over")
        let waiting = await server.waiting
        XCTAssertEqual(waiting, 1, "the ask was answered: the wait did not settle it")
        await server.release()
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
        await host.offer(NuxEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: her))
        try await waitUntil("the record presents with the ask still out") {
            presenting.presentedViewController != nil
        }
        let waiting = await server.waiting
        XCTAssertEqual(waiting, 1, "the ask was answered before the record started")
        await server.release()
        await host.end()
    }

    /// Leaving cuts short a walk still waiting on the server: the launch's
    /// ask is out when a record starts (the wait is over) and she leaves,
    /// and her leaving reaches the server at once, as an app closed, with
    /// the ask no longer out, not once the ask is answered.
    func testLeavingCutsShortAnAskStillOut() async throws {
        let server = FakeServer()
        await server.holdAsks()
        let (host, presenting) = try await begun(server)
        try await waitFor("the launch asks") { await server.waiting == 1 }
        await host.offer(NuxEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: her))
        try await waitUntil("the record presents once the wait is over") {
            presenting.presentedViewController != nil
        }
        let before = await server.heard.count

        host.presence(here: false)
        try await waitFor("her leaving is posted with the ask still unanswered") {
            await server.heard.dropFirst(before).contains { $0.kind == .report && !$0.open }
        }
        let waiting = await server.waiting
        XCTAssertEqual(waiting, 0, "the ask was still out")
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
        await before.offer(NuxEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: her))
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
}

/// The bytes the server and the device share, as the parent's
/// `nux-conversation` tests pin them (the machine suite's
/// `Fixtures/conversation/vectors.json`, with its provenance).
private enum Vectors {
    /// `ask-holding-none`: an ask with no copy.
    static let askHoldingNone = hex("4e55584306030000")
    /// `answer-current-has-7`: the copy, none, is current.
    static let answerCurrent = hex("4e55584304030001000001070000000000000000000000")
    /// `copy-none`: no copy for this device.
    static let copyNone = hex("4e55584308030000")

    /// The answer that the server took every item up to `number`: taken-5's
    /// header, then the number, as the form writes a `u64`.
    static func taken(_ number: UInt64) -> Data {
        hex("4e555843030300") + withUnsafeBytes(of: number.littleEndian) { Data($0) }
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
private actor FakeServer: NuxTransport {
    struct Heard: Equatable {
        let kind: NuxRequest.Kind
        let body: Data
        let open: Bool

        /// A report's number: the eight bytes after its header.
        var number: UInt64? {
            guard kind == .report, body.count >= 15 else { return nil }
            return body.dropFirst(7).prefix(8).reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
    }

    private(set) var heard: [Heard] = []
    private var holding = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var takesReports = true
    private var failingHeld = false

    var kinds: [NuxRequest.Kind] { heard.map(\.kind) }
    var waiting: Int { held.count }

    /// Answer no ask until [`release()`].
    func holdAsks() { holding = true }

    /// Answer each held ask, or, `failing`, fail it as a server that could
    /// not answer.
    func release(failing: Bool = false) {
        holding = false
        failingHeld = failing
        held.forEach { $0.resume() }
        held = []
    }

    /// Answer no report: each stays for the next post.
    func leaveReportsUntaken() { takesReports = false }

    func post(_ request: NuxRequest, for person: UInt64) async -> NuxReply {
        let heard = Heard(kind: request.kind, body: request.body, open: request.open)
        self.heard.append(heard)
        switch request.kind {
        case .askIfCurrent:
            if holding {
                // A request whose task is cancelled ends at once, as a
                // URLSession request does: no answer.
                await withTaskCancellationHandler {
                    await withCheckedContinuation { held.append($0) }
                } onCancel: {
                    Task { await self.release(failing: true) }
                }
                if failingHeld { return .later("cancelled_or_status_503") }
            }
            return .answer(Vectors.answerCurrent)
        case .report:
            guard takesReports, let number = heard.number else { return .later("status_503") }
            return .answer(Vectors.taken(number))
        case .takeCopy:
            return .answer(Vectors.copyNone)
        case .askAboutCall:
            return .later("status_503")
        }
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
#endif
