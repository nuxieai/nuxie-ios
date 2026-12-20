#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation
import XCTest
@testable import Nux
@testable import NuxEngine
@testable import NuxMachine
@testable import Nuxie

final class NuxHapticEngineTests: XCTestCase {
    private final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: TimeInterval

        init(_ initial: TimeInterval = 10.0) {
            self.current = initial
        }

        var now: TimeInterval {
            lock.withLock { current }
        }

        func advance(by seconds: TimeInterval) {
            lock.withLock { current += seconds }
        }
    }

    private final class MockHapticBackend: NuxHapticPlaybackBackend, @unchecked Sendable {
        struct StartedPattern: Equatable {
            let id: UInt64
            let events: [NormalizedHapticEvent]
            let totalDurationSeconds: TimeInterval
        }

        struct ImpactCall: Equatable {
            let style: NuxUIKitImpactStyle
            let intensity: Float
        }

        private let lock = NSLock()
        let supportsHaptics: Bool
        private(set) var prepareCount = 0
        private(set) var selectionCount = 0
        private(set) var impacts: [ImpactCall] = []
        private(set) var notifications: [NuxUIKitNotificationType] = []
        private(set) var cancelUIKitCount = 0
        private(set) var startedPatterns: [StartedPattern] = []
        private(set) var stoppedPatternIds: [UInt64] = []
        private(set) var disposed = false
        private var completionCallbacks: [UInt64: @Sendable (UInt64) -> Void] = [:]

        init(supportsHaptics: Bool = true) {
            self.supportsHaptics = supportsHaptics
        }

        func prepareUIKitGenerators() {
            lock.withLock { prepareCount += 1 }
        }

        func triggerUIKitSelection() {
            lock.withLock { selectionCount += 1 }
        }

        func triggerUIKitImpact(style: NuxUIKitImpactStyle, intensity: Float) {
            lock.withLock { impacts.append(ImpactCall(style: style, intensity: intensity)) }
        }

        func triggerUIKitNotification(type: NuxUIKitNotificationType) {
            lock.withLock { notifications.append(type) }
        }

        func cancelPendingUIKitTriggers() {
            lock.withLock { cancelUIKitCount += 1 }
        }

        func startPattern(
            id: UInt64,
            events: [NormalizedHapticEvent],
            totalDurationSeconds: TimeInterval,
            onCompleted: @escaping @Sendable (UInt64) -> Void
        ) -> Bool {
            lock.withLock {
                startedPatterns.append(StartedPattern(
                    id: id,
                    events: events,
                    totalDurationSeconds: totalDurationSeconds
                ))
                completionCallbacks[id] = onCompleted
                return true
            }
        }

        func stopPattern(id: UInt64) {
            lock.withLock {
                stoppedPatternIds.append(id)
                completionCallbacks.removeValue(forKey: id)
            }
        }

        func dispose() {
            lock.withLock {
                disposed = true
                completionCallbacks.removeAll()
            }
        }

        func simulateCompleted(id: UInt64) {
            let callback: (@Sendable (UInt64) -> Void)? = lock.withLock {
                completionCallbacks.removeValue(forKey: id)
            }
            callback?(id)
        }
    }

    private final class RecordingAdapter: NuxHapticAdapter, @unchecked Sendable {
        struct PresetEvent: Equatable {
            let preset: NuxHapticPreset
            let intensity: Float
            let ownerKey: UInt64
        }

        struct PulsesEvent: Equatable {
            let pulses: [NuxHapticPulse]
            let ownerKey: UInt64
        }

        private let lock = NSLock()
        private(set) var prepareCount = 0
        private(set) var presets: [PresetEvent] = []
        private(set) var pulses: [PulsesEvent] = []
        private(set) var stoppedOwners: [UInt64] = []
        private(set) var stopAllCount = 0

        func prepare() {
            lock.withLock { prepareCount += 1 }
        }

        func playPreset(_ preset: NuxHapticPreset, intensity: Float, ownerKey: UInt64) {
            lock.withLock { presets.append(PresetEvent(preset: preset, intensity: intensity, ownerKey: ownerKey)) }
        }

        func playPulses(_ pulses: [NuxHapticPulse], ownerKey: UInt64) {
            lock.withLock { self.pulses.append(PulsesEvent(pulses: pulses, ownerKey: ownerKey)) }
        }

        func stop(ownerKey: UInt64) {
            lock.withLock { stoppedOwners.append(ownerKey) }
        }

        func stopAll() {
            lock.withLock { stopAllCount += 1 }
        }
    }

    // MARK: - Command Parsing

    func testParsesNuxHapticHostCommandsAndIgnoresOffsetAsFutureDelay() {
        let prepareCmd = NuxieNativeHostCommand(
            name: "nux.haptic",
            value: .object([
                NuxieNativeHostField(key: "action", value: .string("prepare")),
                NuxieNativeHostField(key: "offsetMs", value: .number(12.5)),
            ])
        )
        XCTAssertEqual(NuxHapticCommand.parse(prepareCmd), .prepare)

        let presetCmd = NuxieNativeHostCommand(
            name: "nux.haptic",
            value: .object([
                NuxieNativeHostField(key: "action", value: .string("preset")),
                NuxieNativeHostField(key: "ownerId", value: .number(7)),
                NuxieNativeHostField(key: "preset", value: .string("medium")),
                NuxieNativeHostField(key: "intensity", value: .number(1.5)),
                NuxieNativeHostField(key: "offsetMs", value: .number(9.0)),
            ])
        )
        XCTAssertEqual(
            NuxHapticCommand.parse(presetCmd),
            .preset(ownerId: 7, preset: "medium", intensity: 1.0)
        )

        let pulsesCmd = NuxieNativeHostCommand(
            name: "nux.haptic",
            value: .object([
                NuxieNativeHostField(key: "action", value: .string("pulses")),
                NuxieNativeHostField(key: "ownerId", value: .number(3)),
                NuxieNativeHostField(key: "offsetMs", value: .number(5.0)),
                NuxieNativeHostField(key: "pulses", value: .list([
                    .object([
                        NuxieNativeHostField(key: "delayMs", value: .number(0)),
                        NuxieNativeHostField(key: "durationMs", value: .number(3)),
                        NuxieNativeHostField(key: "intensity", value: .number(0.8)),
                        NuxieNativeHostField(key: "evalOffsetMs", value: .number(5.0)),
                    ]),
                    .object([
                        NuxieNativeHostField(key: "delayMs", value: .number(4)),
                        NuxieNativeHostField(key: "durationMs", value: .number(3)),
                        NuxieNativeHostField(key: "intensity", value: .number(0.6)),
                        NuxieNativeHostField(key: "evalOffsetMs", value: .number(12.0)),
                    ]),
                ])),
            ])
        )
        XCTAssertEqual(
            NuxHapticCommand.parse(pulsesCmd),
            .pulses(ownerId: 3, pulses: [
                NuxMachineHapticPulse(delayMs: 0, durationMs: 3, intensity: 0.8),
                NuxMachineHapticPulse(delayMs: 4, durationMs: 3, intensity: 0.6),
            ])
        )

        let stopCmd = NuxieNativeHostCommand(
            name: "nux.haptic",
            value: .object([
                NuxieNativeHostField(key: "action", value: .string("stop")),
                NuxieNativeHostField(key: "ownerId", value: .number(3)),
            ])
        )
        XCTAssertEqual(NuxHapticCommand.parse(stopCmd), .stop(ownerId: 3))

        // Unrelated or malformed commands return nil.
        XCTAssertNil(NuxHapticCommand.parse(NuxieNativeHostCommand(name: "scene3d.audio", value: .object([]))))
        XCTAssertNil(NuxHapticCommand.parse(NuxieNativeHostCommand(
            name: "nux.haptic",
            value: .object([NuxieNativeHostField(key: "action", value: .string("preset"))])
        )))
    }

    // MARK: - Coalesced Pulses, Duration/Sharpness Mapping & Silence Folding

    func testCoalescedSameStepPulsesStartAtZeroAndPreserveExactInterPulseGap() {
        let backend = MockHapticBackend()
        let clock = ManualClock(10.0)
        let engine = NuxDefaultHapticEngine(backend: backend, clock: { clock.now })
        let owner = NuxHapticOwnerKey.engine(playerInstanceId: 1, engineOwnerId: 1)

        // Two 3ms pulses authored at 5ms and 12ms coalesced by nux-engine:
        // pulse 0: delay=0, dur=3; pulse 1: delay=4 (12 - (5+3)), dur=3.
        engine.playPulses([
            NuxMachineHapticPulse(delayMs: 0, durationMs: 3, intensity: 0.8),
            NuxMachineHapticPulse(delayMs: 4, durationMs: 3, intensity: 0.9),
        ], ownerKey: owner)

        XCTAssertEqual(backend.startedPatterns.count, 1)
        let started = backend.startedPatterns[0]
        XCTAssertEqual(started.events.count, 2)
        XCTAssertEqual(started.events[0].relativeTimeSeconds, 0.000, accuracy: 0.0001)
        XCTAssertEqual(started.events[1].relativeTimeSeconds, 0.007, accuracy: 0.0001)
        XCTAssertTrue(started.events[0].isTransient)
        XCTAssertEqual(started.events[0].sharpness, 0.95, accuracy: 0.0001)
        XCTAssertEqual(started.totalDurationSeconds, 0.010, accuracy: 0.0001)
    }

    func testTransientVsContinuousBoundaryAndSharpnessFormula() {
        let normalized = NuxDefaultHapticEngine.normalizePulses([
            NuxMachineHapticPulse(delayMs: 0, durationMs: 8, intensity: 0.5),
            NuxMachineHapticPulse(delayMs: 10, durationMs: 35, intensity: 0.7),
            NuxMachineHapticPulse(delayMs: 10, durationMs: 36, intensity: 0.9),
        ])
        XCTAssertEqual(normalized.events.count, 3)

        // 8ms -> transient, sharpness = clamp(1.0 - 0/36, 0.25, 0.95) = 0.95
        XCTAssertTrue(normalized.events[0].isTransient)
        XCTAssertEqual(normalized.events[0].sharpness, 0.95, accuracy: 0.001)
        XCTAssertEqual(normalized.events[0].relativeTimeMs, 0)

        // 35ms -> transient, sharpness = clamp(1.0 - 27/36, 0.25, 0.95) = 0.25
        XCTAssertTrue(normalized.events[1].isTransient)
        XCTAssertEqual(normalized.events[1].sharpness, 0.25, accuracy: 0.001)
        XCTAssertEqual(normalized.events[1].relativeTimeMs, 18)

        // 36ms -> continuous, sharpness = 0.5
        XCTAssertFalse(normalized.events[2].isTransient)
        XCTAssertEqual(normalized.events[2].sharpness, 0.5, accuracy: 0.001)
        XCTAssertEqual(normalized.events[2].relativeTimeMs, 63)
        XCTAssertEqual(normalized.totalDurationMs, 99)
    }

    func testSilentPulsesFoldIntoOffTimeAndCompletelySilentPatternsAreSkipped() {
        let backend = MockHapticBackend()
        let engine = NuxDefaultHapticEngine(backend: backend)
        let owner = NuxHapticOwnerKey.engine(playerInstanceId: 1, engineOwnerId: 1)

        // Completely silent batch -> zero patterns started.
        engine.playPulses([
            NuxMachineHapticPulse(delayMs: 0, durationMs: 25, intensity: 0.0),
            NuxMachineHapticPulse(delayMs: 10, durationMs: 25, intensity: 0.0),
        ], ownerKey: owner)
        XCTAssertTrue(backend.startedPatterns.isEmpty)

        // Leading silent (3ms) + 4ms gap + audible (10ms) + 5ms gap + silent (20ms) + 5ms gap + audible (10ms):
        // Audible 0 at 7ms (ends 17ms), Audible 1 at 17 + 5 + 20 + 5 = 47ms.
        engine.playPulses([
            NuxMachineHapticPulse(delayMs: 0, durationMs: 3, intensity: 0.0),
            NuxMachineHapticPulse(delayMs: 4, durationMs: 10, intensity: 0.6),
            NuxMachineHapticPulse(delayMs: 5, durationMs: 20, intensity: 0.0),
            NuxMachineHapticPulse(delayMs: 5, durationMs: 10, intensity: 0.9),
        ], ownerKey: owner)
        XCTAssertEqual(backend.startedPatterns.count, 1)
        let events = backend.startedPatterns[0].events
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].relativeTimeMs, 7)
        XCTAssertEqual(events[0].intensity, 0.6, accuracy: 0.0001)
        XCTAssertEqual(events[1].relativeTimeMs, 47)
        XCTAssertEqual(events[1].intensity, 0.9, accuracy: 0.0001)
    }

    // MARK: - 3-Pulse Unequal-Frame Pending-Onset Preservation & Overlap Preemption

    func testThreePulseUnequalFramePreservesPendingNonOverlappingOnset() {
        let backend = MockHapticBackend()
        let clock = ManualClock(10.000)
        let engine = NuxDefaultHapticEngine(backend: backend, clock: { clock.now })
        let owner = NuxHapticOwnerKey.engine(playerInstanceId: 1, engineOwnerId: 1)

        // Frame 1 (16ms step at t=10.000s): 2ms pulses at 1ms and 14ms -> coalesced [0ms, 13ms].
        // Pulse 1: [10.000, 10.002], Pulse 2: [10.013, 10.015].
        engine.playPulses([
            NuxMachineHapticPulse(delayMs: 0, durationMs: 2, intensity: 0.8),
            NuxMachineHapticPulse(delayMs: 11, durationMs: 2, intensity: 0.8),
        ], ownerKey: owner)
        XCTAssertEqual(backend.startedPatterns.count, 1)
        XCTAssertEqual(backend.stoppedPatternIds, [])

        // Frame 2 (8ms later at t=10.008s): 2ms pulse at 20ms arrives while Pulse 2 still has 5ms before onset!
        clock.advance(by: 0.008)
        engine.playPulses([
            NuxMachineHapticPulse(delayMs: 0, durationMs: 2, intensity: 0.8),
        ], ownerKey: owner)

        // Player 1 MUST NOT be cancelled; Player 2 schedules cleanly right after Pulse 2 (at +7ms = 10.015s).
        XCTAssertEqual(backend.stoppedPatternIds, [])
        XCTAssertEqual(backend.startedPatterns.count, 2)
        XCTAssertEqual(backend.startedPatterns[1].events.count, 1)
        XCTAssertEqual(backend.startedPatterns[1].events[0].relativeTimeMs, 7)
        XCTAssertEqual(engine.activePlayerCount, 2)

        // Explicit stop cancels both active sub-handles immediately.
        engine.stop(ownerKey: owner)
        XCTAssertEqual(backend.stoppedPatternIds, [1, 2])
        XCTAssertEqual(engine.activePlayerCount, 0)
        XCTAssertEqual(engine.activeOwnerCount, 0)
    }

    func testOverlappingPulsePreemptsCurrentlyVibratingPlayer() {
        let backend = MockHapticBackend()
        let clock = ManualClock(10.000)
        let engine = NuxDefaultHapticEngine(backend: backend, clock: { clock.now })
        let owner = NuxHapticOwnerKey.engine(playerInstanceId: 1, engineOwnerId: 1)

        // Start a 1000ms continuous vibration [10.000, 11.000].
        engine.playPulses([
            NuxMachineHapticPulse(delayMs: 0, durationMs: 1000, intensity: 1.0),
        ], ownerKey: owner)
        XCTAssertEqual(backend.startedPatterns.count, 1)

        // 50ms later (inside [10.000, 11.000]), a new pulse arrives -> preempts Player 1 immediately!
        clock.advance(by: 0.050)
        engine.playPulses([
            NuxMachineHapticPulse(delayMs: 0, durationMs: 20, intensity: 0.7),
        ], ownerKey: owner)
        XCTAssertEqual(backend.stoppedPatternIds, [1])
        XCTAssertEqual(backend.startedPatterns.count, 2)
        XCTAssertEqual(backend.startedPatterns[1].events[0].relativeTimeMs, 0)
    }

    func testOverlapCheckUsesIncomingFirstStartNotNow() {
        let backend = MockHapticBackend()
        let clock = ManualClock(10.000)
        let engine = NuxDefaultHapticEngine(backend: backend, clock: { clock.now })
        let owner = NuxHapticOwnerKey.engine(playerInstanceId: 1, engineOwnerId: 1)

        // Active pulse occupies [10.000, 10.010).
        engine.playPulses([
            NuxMachineHapticPulse(delayMs: 0, durationMs: 10, intensity: 0.8),
        ], ownerKey: owner)

        // At t = 10.005 (while Player 1 is vibrating at `now`), an incoming batch with
        // 15ms leading silence starts at 10.020 — non-overlapping with [10.000, 10.010)!
        clock.advance(by: 0.005)
        engine.playPulses([
            NuxMachineHapticPulse(delayMs: 15, durationMs: 10, intensity: 0.9),
        ], ownerKey: owner)
        XCTAssertEqual(backend.stoppedPatternIds, [], "Non-overlapping delayed batch must not cancel Player 1")
        XCTAssertEqual(backend.startedPatterns.count, 2)
        XCTAssertEqual(backend.startedPatterns[1].events[0].relativeTimeMs, 15)

        // Another incoming batch starting at +18ms (10.023) overlaps Player 2 [10.020, 10.030) -> preempts Player 2!
        engine.playPulses([
            NuxMachineHapticPulse(delayMs: 18, durationMs: 10, intensity: 0.7),
        ], ownerKey: owner)
        XCTAssertEqual(backend.stoppedPatternIds, [2], "Incoming onset inside Player 2 span must preempt Player 2")
    }

    // MARK: - Composite Multi-Player Isolation & Auto-Retirement

    func testTwoConcurrentScreenPlayersWithEngineOwnerIdOneAreIsolated() {
        let backend = MockHapticBackend()
        let clock = ManualClock(10.0)
        let engine = NuxDefaultHapticEngine(backend: backend, clock: { clock.now })

        let player1Owner1 = NuxHapticOwnerKey.engine(playerInstanceId: 1, engineOwnerId: 1)
        let player2Owner1 = NuxHapticOwnerKey.engine(playerInstanceId: 2, engineOwnerId: 1)

        engine.playPulses([NuxMachineHapticPulse(delayMs: 0, durationMs: 500, intensity: 0.8)], ownerKey: player1Owner1)
        engine.playPulses([NuxMachineHapticPulse(delayMs: 0, durationMs: 500, intensity: 0.6)], ownerKey: player2Owner1)
        engine.playPreset("buzz", intensity: 1.0, ownerKey: .sessionAction)

        XCTAssertEqual(backend.startedPatterns.count, 3)
        XCTAssertEqual(backend.stoppedPatternIds, [])
        XCTAssertEqual(engine.activeOwnerCount, 3)

        // Stopping player 1 by playerInstanceId stops all owners for player 1 while leaving player 2 and SessionActionOwner untouched!
        let player1Owner2 = NuxHapticOwnerKey.engine(playerInstanceId: 1, engineOwnerId: 2)
        engine.playPulses([NuxMachineHapticPulse(delayMs: 0, durationMs: 500, intensity: 0.5)], ownerKey: player1Owner2)
        XCTAssertEqual(engine.activeOwnerCount, 4)

        engine.stop(playerInstanceId: 1)
        XCTAssertEqual(Set(backend.stoppedPatternIds), [1, 4])
        XCTAssertEqual(engine.activeOwnerCount, 2)

        // Completion callback auto-retires player 2.
        backend.simulateCompleted(id: 2)
        XCTAssertEqual(engine.activeOwnerCount, 1)

        // Clock expiry auto-retires SessionActionOwner cleanly.
        clock.advance(by: 1.5)
        XCTAssertEqual(engine.activePlayerCount, 0)
        XCTAssertEqual(engine.activeOwnerCount, 0)
    }

    // MARK: - Presets, hapticsEnabled & Hardware Capability Guards

    func testPresetRoutingAndSuppressionWhenDisabledOrUnsupported() {
        let backend = MockHapticBackend(supportsHaptics: true)
        let engine = NuxDefaultHapticEngine(hapticsEnabled: true, backend: backend)

        engine.prepare()
        XCTAssertEqual(backend.prepareCount, 1)

        engine.playPreset("selection", intensity: 1.0, ownerKey: .sessionAction)
        XCTAssertEqual(backend.selectionCount, 1)

        // Non-default intensity on selection routes through Core Haptics with scaled canonical pulse.
        engine.playPreset("selection", intensity: 0.5, ownerKey: .sessionAction)
        XCTAssertEqual(backend.startedPatterns.count, 1)
        XCTAssertEqual(backend.startedPatterns[0].events[0].intensity, 0.15, accuracy: 0.001)

        engine.playPreset("medium", intensity: 0.85, ownerKey: .sessionAction)
        XCTAssertEqual(backend.impacts, [.init(style: .medium, intensity: 0.85)])
        // Subsequent Row.haptic preempted the prior SessionActionOwner Core Haptics pattern.
        XCTAssertEqual(backend.stoppedPatternIds, [1])

        engine.playPreset("success", intensity: 1.0, ownerKey: .sessionAction)
        XCTAssertEqual(backend.notifications, [.success])

        // Silent intensity=0 and unknown preset are strict no-ops.
        engine.playPreset("heavy", intensity: 0.0, ownerKey: .sessionAction)
        engine.playPreset("not_a_preset", intensity: 1.0, ownerKey: .sessionAction)
        XCTAssertEqual(backend.impacts.count, 1)

        // Disabled engine suppresses everything.
        let disabledBackend = MockHapticBackend(supportsHaptics: true)
        let disabled = NuxDefaultHapticEngine(hapticsEnabled: false, backend: disabledBackend)
        disabled.prepare()
        disabled.playPreset("medium", intensity: 1.0, ownerKey: .sessionAction)
        disabled.playPulses([NuxMachineHapticPulse(delayMs: 0, durationMs: 30, intensity: 0.8)], ownerKey: .engine(playerInstanceId: 1, engineOwnerId: 1))
        XCTAssertEqual(disabledBackend.prepareCount, 0)
        XCTAssertTrue(disabledBackend.impacts.isEmpty)
        XCTAssertTrue(disabledBackend.startedPatterns.isEmpty)

        // Unsupported hardware suppresses everything gracefully.
        let unsupportedBackend = MockHapticBackend(supportsHaptics: false)
        let unsupported = NuxDefaultHapticEngine(hapticsEnabled: true, backend: unsupportedBackend)
        unsupported.prepare()
        unsupported.playPreset("buzz", intensity: 1.0, ownerKey: .sessionAction)
        XCTAssertEqual(unsupportedBackend.prepareCount, 0)
        XCTAssertTrue(unsupportedBackend.startedPatterns.isEmpty)
    }

    // MARK: - Finished vs Dismissed Teardown & SessionActionOwner Retention

    func testFinishPreservingSessionActionRetainsBuzzUntilCompletionThenDisposesWithoutLeak() {
        let backend = MockHapticBackend()
        let clock = ManualClock(10.0)
        weak var weakEngine: NuxDefaultHapticEngine?

        do {
            let engine = NuxDefaultHapticEngine(backend: backend, clock: { clock.now })
            weakEngine = engine

            let pageOwner = NuxHapticOwnerKey.engine(playerInstanceId: 1, engineOwnerId: 1)
            engine.playPulses([NuxMachineHapticPulse(delayMs: 0, durationMs: 500, intensity: 0.8)], ownerKey: pageOwner)
            engine.playPreset("buzz", intensity: 1.0, ownerKey: .sessionAction)

            XCTAssertEqual(backend.startedPatterns.count, 2) // id 1 = page, id 2 = buzz
            engine.finishPreservingSessionAction()

            // Page owner cancelled immediately; SessionActionOwner buzz kept alive & engine self-retained!
            XCTAssertEqual(backend.stoppedPatternIds, [1])
            XCTAssertFalse(backend.disposed)
            XCTAssertTrue(engine.isRetainingForSessionActionDrain)
        }

        // Even after caller drops strong reference, actuator remains alive for committed buzz.
        XCTAssertNotNil(weakEngine)
        XCTAssertFalse(backend.disposed)

        // Once buzz completes naturally, backend disposes and engine deallocates with zero leak.
        backend.simulateCompleted(id: 2)
        XCTAssertTrue(backend.disposed)
        XCTAssertNil(weakEngine)
        XCTAssertEqual(backend.cancelUIKitCount, 0, "Normal .finished drain must never cancel committed UIKit presets")
    }

    func testFinishPreservingSessionActionDoesNotCancelCommittedUIKitPresets() {
        let backend = MockHapticBackend()
        do {
            let engine = NuxDefaultHapticEngine(backend: backend)
            engine.playPreset("selection", intensity: 1.0, ownerKey: .sessionAction)
            engine.finishPreservingSessionAction()
            // Engine deinit after finishPreservingSessionAction also must not trip UIKit cancellation.
        }
        XCTAssertEqual(backend.selectionCount, 1)
        XCTAssertTrue(backend.disposed)
        XCTAssertEqual(backend.cancelUIKitCount, 0)
    }

    func testExplicitDismissalCancelsSessionActionOwnerImmediately() {
        let backend = MockHapticBackend()
        let engine = NuxDefaultHapticEngine(backend: backend)

        let pageOwner = NuxHapticOwnerKey.engine(playerInstanceId: 1, engineOwnerId: 1)
        engine.playPulses([NuxMachineHapticPulse(delayMs: 0, durationMs: 500, intensity: 0.8)], ownerKey: pageOwner)
        engine.playPreset("buzz", intensity: 1.0, ownerKey: .sessionAction)

        engine.dispose()

        XCTAssertEqual(Set(backend.stoppedPatternIds), [1, 2])
        XCTAssertTrue(backend.disposed)
        XCTAssertEqual(backend.cancelUIKitCount, 1)
        XCTAssertFalse(engine.isRetainingForSessionActionDrain)
    }

    // MARK: - Presented Sheet State Close Reason Propagation (Including Across Wakes)

    func testSheetStatePropagatesFinishedVsDismissedCloseReasonsAcrossWakes() {
        let paywall = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 1),
            route: "paywall",
            presentation: .sheet
        )
        let offer = NuxMachinePresented(
            shown: NuxMachineShown(journey: 1, instance: 2),
            route: "offer",
            presentation: .cover
        )

        // 1. Normal completion without dismiss -> .finished.
        var finished = NuxMachineSheetState()
        _ = finished.handle(.started)
        _ = finished.handle(.report(.delivered(shown: [paywall], rows: [])))
        _ = finished.handle(.presented(paywall.shown))
        XCTAssertEqual(
            finished.handle(.report(.delivered(shown: [], rows: [.end(.finished)]))),
            [.schedule(nil), .stop(nil, reason: .finished), .dismiss(paywall.shown)]
        )

        // 2. Dismiss + wake (record stays alive), then ends without presenting again -> .dismissed.
        var dismissedAcrossWake = NuxMachineSheetState()
        _ = dismissedAcrossWake.handle(.started)
        _ = dismissedAcrossWake.handle(.report(.delivered(shown: [paywall], rows: [])))
        _ = dismissedAcrossWake.handle(.presented(paywall.shown))
        _ = dismissedAcrossWake.handle(.report(.delivered(
            shown: [],
            rows: [.dismiss(reason: "not_now"), .wakeAt(1_000_000)]
        )))
        _ = dismissedAcrossWake.handle(.dismissed(paywall.shown))
        XCTAssertEqual(
            dismissedAcrossWake.handle(.report(.delivered(shown: [], rows: [.end(.finished)]))),
            [.schedule(nil), .stop(nil, reason: .dismissed), .release]
        )

        // 3. Dismiss + wake, then later presents a new screen and finishes normally -> .finished!
        var resurfacedThenFinished = NuxMachineSheetState()
        _ = resurfacedThenFinished.handle(.started)
        _ = resurfacedThenFinished.handle(.report(.delivered(shown: [paywall], rows: [])))
        _ = resurfacedThenFinished.handle(.presented(paywall.shown))
        _ = resurfacedThenFinished.handle(.report(.delivered(
            shown: [],
            rows: [.dismiss(reason: "not_now"), .wakeAt(1_000_000)]
        )))
        _ = resurfacedThenFinished.handle(.dismissed(paywall.shown))
        _ = resurfacedThenFinished.handle(.report(.delivered(shown: [offer], rows: [])))
        _ = resurfacedThenFinished.handle(.presented(offer.shown))
        XCTAssertEqual(
            resurfacedThenFinished.handle(.report(.delivered(shown: [], rows: [.end(.finished)]))),
            [.schedule(nil), .stop(nil, reason: .finished), .dismiss(offer.shown)]
        )

        // 4. Machine-synthesized `dismiss(reason: nil)` paired in the same delivery with `end(.exited)`
        //    (when `exit` runs while a screen is open) closes with `.finished` to preserve action `"buzz"`.
        var synthesizedExit = NuxMachineSheetState()
        _ = synthesizedExit.handle(.started)
        _ = synthesizedExit.handle(.report(.delivered(shown: [paywall], rows: [])))
        _ = synthesizedExit.handle(.presented(paywall.shown))
        XCTAssertEqual(
            synthesizedExit.handle(.report(.delivered(shown: [], rows: [.dismiss(reason: nil), .end(.exited)]))),
            [.schedule(nil), .stop(nil, reason: .finished), .dismiss(paywall.shown)]
        )

        // 5. Authored `dismiss` (`dismiss(reason: nil)` paired with `end(.finished)`) closes with `.dismissed`.
        var authoredBareDismiss = NuxMachineSheetState()
        _ = authoredBareDismiss.handle(.started)
        _ = authoredBareDismiss.handle(.report(.delivered(shown: [paywall], rows: [])))
        _ = authoredBareDismiss.handle(.presented(paywall.shown))
        XCTAssertEqual(
            authoredBareDismiss.handle(.report(.delivered(shown: [], rows: [.dismiss(reason: nil), .end(.finished)]))),
            [.schedule(nil), .stop(nil, reason: .dismissed), .dismiss(paywall.shown)]
        )

        // 6. Explicit programmatic dismissal (`dismissPresented()` -> `.explicitDismissRequested`) closes with `.dismissed`
        //    even when the machine ends with `.end(.finished)` and no `dismiss` row.
        var explicitDismiss = NuxMachineSheetState()
        _ = explicitDismiss.handle(.started)
        _ = explicitDismiss.handle(.report(.delivered(shown: [paywall], rows: [])))
        _ = explicitDismiss.handle(.presented(paywall.shown))
        XCTAssertEqual(explicitDismiss.handle(.explicitDismissRequested), [])
        XCTAssertEqual(
            explicitDismiss.handle(.report(.delivered(shown: [], rows: [.end(.finished)]))),
            [.schedule(nil), .stop(nil, reason: .dismissed), .dismiss(paywall.shown)]
        )

        // 7. Swiping down a child sheet over a cover does NOT mark the root experience dismissed.
        var childSwipe = NuxMachineSheetState()
        _ = childSwipe.handle(.started)
        _ = childSwipe.handle(.report(.delivered(shown: [offer, paywall], rows: [])))
        _ = childSwipe.handle(.presented(offer.shown))
        _ = childSwipe.handle(.presented(paywall.shown))
        _ = childSwipe.handle(.swipeBegan(paywall.shown))
        _ = childSwipe.handle(.swipeEnded(paywall.shown, completed: true))
        _ = childSwipe.handle(.report(.delivered(shown: [offer], rows: [])))
        _ = childSwipe.handle(.swipeDelivered(paywall.shown))
        XCTAssertEqual(
            childSwipe.handle(.report(.delivered(shown: [], rows: [.end(.finished)]))),
            [.schedule(nil), .stop(nil, reason: .finished), .dismiss(offer.shown)]
        )

        // 8. Intervening non-empty delivery (e.g. due wake / assets ready) between
        //    `.explicitDismissRequested` or root `.swipeEnded` and `.end(.finished)` MUST NOT
        //    clear `explicitDismiss` prematurely.
        var interveningWakeDismiss = NuxMachineSheetState()
        _ = interveningWakeDismiss.handle(.started)
        _ = interveningWakeDismiss.handle(.report(.delivered(shown: [paywall], rows: [])))
        _ = interveningWakeDismiss.handle(.presented(paywall.shown))
        XCTAssertEqual(interveningWakeDismiss.handle(.explicitDismissRequested), [])
        _ = interveningWakeDismiss.handle(.report(.delivered(shown: [paywall], rows: [.wakeAt(2_000_000)])))
        _ = interveningWakeDismiss.handle(.report(.delivered(shown: [paywall], rows: [.assets(.ready)])))
        XCTAssertEqual(
            interveningWakeDismiss.handle(.report(.delivered(shown: [], rows: [.end(.finished)]))),
            [.schedule(nil), .stop(nil, reason: .dismissed), .dismiss(paywall.shown)]
        )

        var interveningSwipeDismiss = NuxMachineSheetState()
        _ = interveningSwipeDismiss.handle(.started)
        _ = interveningSwipeDismiss.handle(.report(.delivered(shown: [paywall], rows: [])))
        _ = interveningSwipeDismiss.handle(.presented(paywall.shown))
        _ = interveningSwipeDismiss.handle(.swipeBegan(paywall.shown))
        _ = interveningSwipeDismiss.handle(.swipeEnded(paywall.shown, completed: true))
        _ = interveningSwipeDismiss.handle(.report(.delivered(shown: [paywall], rows: [.assets(.ready)])))
        XCTAssertEqual(
            interveningSwipeDismiss.handle(.report(.delivered(shown: [], rows: [.end(.finished)]))),
            [.schedule(nil), .stop(nil, reason: .dismissed), .release]
        )

        // 9. Rejected root swipe (machine keeps `paywall` up when `.swipeDelivered` arrives)
        //    clears `explicitDismiss` so a later normal `.end(.finished)` closes with `.finished`.
        var rejectedRootSwipe = NuxMachineSheetState()
        _ = rejectedRootSwipe.handle(.started)
        _ = rejectedRootSwipe.handle(.report(.delivered(shown: [paywall], rows: [])))
        _ = rejectedRootSwipe.handle(.presented(paywall.shown))
        _ = rejectedRootSwipe.handle(.swipeBegan(paywall.shown))
        _ = rejectedRootSwipe.handle(.swipeEnded(paywall.shown, completed: true))
        _ = rejectedRootSwipe.handle(.report(.delivered(shown: [paywall], rows: [])))
        _ = rejectedRootSwipe.handle(.swipeDelivered(paywall.shown))
        _ = rejectedRootSwipe.handle(.presented(paywall.shown))
        XCTAssertEqual(
            rejectedRootSwipe.handle(.report(.delivered(shown: [], rows: [.end(.finished)]))),
            [.schedule(nil), .stop(nil, reason: .finished), .dismiss(paywall.shown)]
        )
    }

    // MARK: - Bridged Custom NuxHapticAdapter Isolation, Auto-Expiry & Toggle

    func testBridgedCustomHapticAdapterIsolatesOwnersExpiresAndRespectsEnabledFlag() {
        let clock = ManualClock(10.0)
        let adapter = RecordingAdapter()
        let bridged = NuxBridgedHapticActuator(
            hapticsEnabled: true,
            clock: { clock.now },
            prepare: { adapter.prepare() },
            playPreset: { raw, intensity, key in
                guard let preset = NuxHapticPreset(rawValue: raw) else { return }
                adapter.playPreset(preset, intensity: intensity, ownerKey: key)
            },
            playPulses: { pulses, key in
                adapter.playPulses(pulses.map { NuxHapticPulse(delayMs: $0.delayMs, durationMs: $0.durationMs, intensity: $0.intensity) }, ownerKey: key)
            },
            stopOwner: { adapter.stop(ownerKey: $0) },
            stopAll: { adapter.stopAll() }
        )

        bridged.prepare()
        bridged.playPreset("success", intensity: 0.8, ownerKey: .sessionAction)
        let p1 = NuxHapticOwnerKey.engine(playerInstanceId: 1, engineOwnerId: 1)
        let p2 = NuxHapticOwnerKey.engine(playerInstanceId: 2, engineOwnerId: 1)
        bridged.playPulses([NuxMachineHapticPulse(delayMs: 0, durationMs: 20, intensity: 0.7)], ownerKey: p1)
        bridged.playPulses([NuxMachineHapticPulse(delayMs: 0, durationMs: 500, intensity: 0.9)], ownerKey: p2)

        XCTAssertEqual(adapter.prepareCount, 1)
        XCTAssertEqual(adapter.presets, [.init(preset: .success, intensity: 0.8, ownerKey: 0)])
        XCTAssertEqual(adapter.pulses.count, 2)
        XCTAssertNotEqual(adapter.pulses[0].ownerKey, 0)
        XCTAssertNotEqual(adapter.pulses[1].ownerKey, 0)
        XCTAssertNotEqual(adapter.pulses[0].ownerKey, adapter.pulses[1].ownerKey)
        XCTAssertEqual(bridged.trackedEngineOwnerCount, 2)

        // Advance past p1's 20ms duration (+50ms slack) so p1 auto-expires while p2 remains active.
        clock.advance(by: 0.2)
        XCTAssertEqual(bridged.trackedEngineOwnerCount, 1)

        // finishPreservingSessionAction stops active page keys without calling stopAll or stopping owner 0.
        bridged.finishPreservingSessionAction()
        XCTAssertEqual(adapter.stoppedOwners, [adapter.pulses[1].ownerKey])
        XCTAssertEqual(adapter.stopAllCount, 0)

        // stopAll() followed by dispose() invokes adapter.stopAll() at most once.
        let singleStopAdapter = RecordingAdapter()
        let singleStopActuator = NuxHapticActuatorFactory.make(hapticsEnabled: true, adapter: singleStopAdapter)
        singleStopActuator.playPreset("buzz", intensity: 1.0, ownerKey: .sessionAction)
        singleStopActuator.stopAll()
        singleStopActuator.dispose()
        XCTAssertEqual(singleStopAdapter.stopAllCount, 1)

        // Disabled custom adapter suppresses ALL callbacks including stop/stopAll/dispose.
        let mutedAdapter = RecordingAdapter()
        let mutedActuator = NuxHapticActuatorFactory.make(hapticsEnabled: false, adapter: mutedAdapter)
        mutedActuator.prepare()
        mutedActuator.playPreset("medium", intensity: 1.0, ownerKey: .sessionAction)
        mutedActuator.playPulses([NuxMachineHapticPulse(delayMs: 0, durationMs: 20, intensity: 0.5)], ownerKey: p1)
        mutedActuator.stop(ownerKey: .sessionAction)
        mutedActuator.stop(playerInstanceId: 1)
        mutedActuator.stopAll()
        mutedActuator.dispose()
        XCTAssertEqual(mutedAdapter.prepareCount, 0)
        XCTAssertTrue(mutedAdapter.presets.isEmpty)
        XCTAssertTrue(mutedAdapter.pulses.isEmpty)
        XCTAssertTrue(mutedAdapter.stoppedOwners.isEmpty)
        XCTAssertEqual(mutedAdapter.stopAllCount, 0)
    }
}
#endif
