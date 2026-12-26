import Foundation
import XCTest
#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
@testable import NuxMachine

/// Verifies `NuxMachineEdge.localServerCallHandler` for local review/preview hosts
/// executing cloud (`nuxie/person`) experiences without a live backend:
/// - Default `nil` preserves existing offline settlement for `call.place == .server`.
/// - Providing `localServerCallHandler` resolves `nuxie/person:access("pro")` cleanly
///   (so `failed(member)` is `false` and purchase CTAs remain enabled).
/// - Returning `nil` from `localServerCallHandler` falls through to the standard
///   offline path.
final class LocalServerCallHandlerTests: XCTestCase {
    private static let tick: Float = 1.0 / 60.0

    func testDefaultNilLocalServerCallHandlerSettlesServerAccessOffline() async throws {
        let planData = try loadFixturePlan()
        let session = try NuxMachineSession(plan: planData)
        let edge = NuxMachineEdge(
            session: session,
            store: LocalServerEmptyStore(),
            bytes: LocalServerEmptyByteSource(),
            engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
            onReport: { _ in }
        )
        do {
            await edge.start(event: "opened", now: 1_000)
            await edge.assetsAnswered()
            await edge.storeAnswered()
            _ = await edge.frame(elapsedSeconds: Self.tick, now: 1_016)
            _ = await edge.frame(elapsedSeconds: Self.tick, now: 1_032)

            let memberFailed = try await edge.slot("member_failed")
            let ctaEnabled = try await edge.slot("cta_enabled")
            XCTAssertEqual(memberFailed, .bool(true))
            XCTAssertEqual(ctaEnabled, .bool(false))
            let fault = await edge.fault
            XCTAssertNil(fault)
            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func testLocalServerCallHandlerAnswersAccessFalseAndEnablesCTA() async throws {
        let recorded = RecordedServerCalls()
        let planData = try loadFixturePlan()
        let session = try NuxMachineSession(plan: planData)
        let edge = NuxMachineEdge(
            session: session,
            store: LocalServerEmptyStore(),
            bytes: LocalServerEmptyByteSource(),
            localServerCallHandler: { call in
                recorded.append(call)
                guard call.library == "nuxie/person" else { return nil }
                switch call.externName {
                case "access":
                    return Task { .answer([.bool(false)]) }
                case "count":
                    return Task { .answer([.number(0)]) }
                case "track":
                    return Task { .answer([]) }
                default:
                    return nil
                }
            },
            engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
            onReport: { _ in }
        )
        do {
            await edge.start(event: "opened", now: 1_000)
            await edge.assetsAnswered()
            await edge.storeAnswered()
            _ = await edge.frame(elapsedSeconds: Self.tick, now: 1_016)
            _ = await edge.frame(elapsedSeconds: Self.tick, now: 1_032)

            let memberFailed = try await edge.slot("member_failed")
            let memberActive = try await edge.slot("member_active")
            let ctaEnabled = try await edge.slot("cta_enabled")
            XCTAssertEqual(memberFailed, .bool(false))
            XCTAssertEqual(memberActive, .bool(false))
            XCTAssertEqual(ctaEnabled, .bool(true))
            XCTAssertTrue(
                recorded.calls.contains(where: { $0.library == "nuxie/person" && $0.externName == "access" && $0.place == .server })
            )
            let fault = await edge.fault
            XCTAssertNil(fault)
            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func testLocalServerCallHandlerAnswersAccessTrueForSubscriberMode() async throws {
        let planData = try loadFixturePlan()
        let session = try NuxMachineSession(plan: planData)
        let edge = NuxMachineEdge(
            session: session,
            store: LocalServerEmptyStore(),
            bytes: LocalServerEmptyByteSource(),
            localServerCallHandler: { call in
                guard call.library == "nuxie/person" else { return nil }
                switch call.externName {
                case "access":
                    return Task { .answer([.bool(true)]) }
                case "count":
                    return Task { .answer([.number(0)]) }
                default:
                    return nil
                }
            },
            engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
            onReport: { _ in }
        )
        do {
            await edge.start(event: "opened", now: 1_000)
            await edge.assetsAnswered()
            await edge.storeAnswered()
            _ = await edge.frame(elapsedSeconds: Self.tick, now: 1_016)
            _ = await edge.frame(elapsedSeconds: Self.tick, now: 1_032)

            let memberFailed = try await edge.slot("member_failed")
            let memberActive = try await edge.slot("member_active")
            let ctaEnabled = try await edge.slot("cta_enabled")
            XCTAssertEqual(memberFailed, .bool(false))
            XCTAssertEqual(memberActive, .bool(true))
            XCTAssertEqual(ctaEnabled, .bool(false))
            let fault = await edge.fault
            XCTAssertNil(fault)
            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func testLocalServerCallHandlerReturningNilFallsBackToOffline() async throws {
        let planData = try loadFixturePlan()
        let session = try NuxMachineSession(plan: planData)
        let edge = NuxMachineEdge(
            session: session,
            store: LocalServerEmptyStore(),
            bytes: LocalServerEmptyByteSource(),
            localServerCallHandler: { _ in nil },
            engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
            onReport: { _ in }
        )
        do {
            await edge.start(event: "opened", now: 1_000)
            await edge.assetsAnswered()
            await edge.storeAnswered()
            _ = await edge.frame(elapsedSeconds: Self.tick, now: 1_016)
            _ = await edge.frame(elapsedSeconds: Self.tick, now: 1_032)

            let memberFailed = try await edge.slot("member_failed")
            let ctaEnabled = try await edge.slot("cta_enabled")
            XCTAssertEqual(memberFailed, .bool(true))
            XCTAssertEqual(ctaEnabled, .bool(false))
            let fault = await edge.fault
            XCTAssertNil(fault)
            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func testSlowPreparedAccessReadSurvivesIntermediateFramesAndCloseCancelsInFlightWork() async throws {
        // 1. A prepared server source read (`access("pro")`) that settles after
        //    an intermediate frame must not be cancelled by `cancelSupersededServerCalls()`.
        do {
            let planData = try loadFixturePlan()
            let session = try NuxMachineSession(plan: planData)
            let gate = LocalServerGate()
            let edge = NuxMachineEdge(
                session: session,
                store: LocalServerEmptyStore(),
                bytes: LocalServerEmptyByteSource(),
                localServerCallHandler: { call in
                    guard call.library == "nuxie/person" else { return nil }
                    switch call.externName {
                    case "access":
                        return Task {
                            await gate.wait()
                            return .answer([.bool(false)])
                        }
                    case "count":
                        return Task { .answer([.number(0)]) }
                    default:
                        return nil
                    }
                },
                engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
                onReport: { _ in }
            )
            do {
                await edge.start(event: "opened", now: 1_000)
                await edge.assetsAnswered()
                // Run a frame while `access("pro")` is still in flight.
                _ = await edge.frame(elapsedSeconds: Self.tick, now: 1_016)
                await gate.open()
                await edge.storeAnswered()
                _ = await edge.frame(elapsedSeconds: Self.tick, now: 1_032)
                _ = await edge.frame(elapsedSeconds: Self.tick, now: 1_048)

                let memberFailed = try await edge.slot("member_failed")
                let ctaEnabled = try await edge.slot("cta_enabled")
                XCTAssertEqual(memberFailed, .bool(false))
                XCTAssertEqual(ctaEnabled, .bool(true))
                let fault = await edge.fault
                XCTAssertNil(fault)
                try await edge.close()
            } catch {
                try? await edge.close()
                throw error
            }
        }

        // 2. Closing the edge while a local server call is in flight cancels the
        //    underlying task cleanly without faulting.
        do {
            let planData = try loadFixturePlan()
            let session = try NuxMachineSession(plan: planData)
            let cancelled = LocalServerFlag()
            let edge = NuxMachineEdge(
                session: session,
                store: LocalServerEmptyStore(),
                bytes: LocalServerEmptyByteSource(),
                localServerCallHandler: { call in
                    guard call.library == "nuxie/person", call.externName == "access" else { return nil }
                    return Task {
                        try await withTaskCancellationHandler {
                            try await Task.sleep(nanoseconds: 30_000_000_000)
                            return .answer([.bool(false)])
                        } onCancel: {
                            cancelled.set()
                        }
                    }
                },
                engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
                onReport: { _ in }
            )
            await edge.start(event: "opened", now: 1_000)
            try await edge.close()
            for _ in 0..<50 where !cancelled.isSet {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            XCTAssertTrue(cancelled.isSet, "closing edge must cancel in-flight localServerCallHandler task")
            let fault = await edge.fault
            XCTAssertNil(fault)
        }
    }

    private func loadFixturePlan() throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Primer
            .deletingLastPathComponent() // NuxieUnitTests
            .appendingPathComponent("Fixtures/local-server-access/plan.bin")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Fixture not found at \(url.path)")
        }
        return try Data(contentsOf: url)
    }
}

private final class RecordedServerCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [NuxMachineCall] = []

    var calls: [NuxMachineCall] { lock.withLock { storage } }

    func append(_ call: NuxMachineCall) {
        lock.withLock { storage.append(call) }
    }
}

private actor LocalServerGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private final class LocalServerFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }

    func set() {
        lock.withLock { value = true }
    }
}

private struct LocalServerEmptyStore: NuxMachineStore {
    func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error> {
        Task { throw NuxMachineStoreFault.unknownExtern(call.externName) }
    }
}

private struct LocalServerEmptyByteSource: NuxMachineByteSource {
    func bytes(for path: String) async throws -> Data {
        throw NuxMachineByteSourceFault.noFile(path)
    }
}
#endif
