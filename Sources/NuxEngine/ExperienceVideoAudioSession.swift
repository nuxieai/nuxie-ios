#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
import AVFoundation
import Foundation

/// Coordinates `AVAudioSession` category/options across all audible video
/// decoders in the process (published Experiences and Nux machine screens).
///
/// Audio policy mapping (`Video.audioPolicy`, key `60010`, UNIV-8051):
/// - `0` (`"ambient"`, default) and `1` (`"mix"`, legacy non-interrupting):
///   `AVAudioSession.Category.ambient` with `options: []` (mixes with other
///   client audio and obeys the iOS hardware silent switch).
/// - `2` (`"duck"`): `AVAudioSession.Category.playback` with
///   `[.mixWithOthers, .duckOthers]` (ducks other audio and ignores the iOS
///   silent switch).
/// - `3` (`"exclusive"`): `AVAudioSession.Category.playback` with `[]`
///   (interrupts other audio and ignores the iOS silent switch).
///
/// Muted videos (`audible == false`, or `volume <= 0`) never register an active
/// player and never touch or interrupt `AVAudioSession` (no `.soloAmbient`
/// fallback).
///
/// Thread safety: `AVAudioSession` is explicitly thread-safe and Apple advises
/// against calling `setCategory`/`setActive` on the main thread (IPC to
/// `mediaserverd` routinely blocks 30-80 ms). All coordinator state and
/// `AVAudioSession` mutations are serialized on a dedicated serial CoreAudio
/// session queue (`com.nuxie.audio.session`), off `@MainActor`.
package enum ExperienceVideoAudioSession {
    /// Platform-neutral resolved audio policy precedence across all audible
    /// players: `exclusive` > `duck` > `ambient`.
    package enum ResolvedPolicy: Equatable, Sendable {
        case ambient
        case duck
        case exclusive
    }

    /// Resolves the highest-precedence policy across all currently audible
    /// players, or `nil` when no audible players are active.
    package nonisolated static func resolvedPolicy(for policies: some Collection<UInt32>) -> ResolvedPolicy? {
        guard !policies.isEmpty else { return nil }
        var hasDuck = false
        for policy in policies {
            if policy == 3 { return .exclusive }
            if policy == 2 { hasDuck = true }
        }
        return hasDuck ? .duck : .ambient
    }

    #if canImport(UIKit)
    package struct Configuration: Equatable, Sendable {
        package let category: AVAudioSession.Category
        package let options: AVAudioSession.CategoryOptions

        package init(category: AVAudioSession.Category, options: AVAudioSession.CategoryOptions) {
            self.category = category
            self.options = options
        }
    }

    package protocol Backend: AnyObject, Sendable {
        var category: AVAudioSession.Category { get }
        var mode: AVAudioSession.Mode { get }
        var categoryOptions: AVAudioSession.CategoryOptions { get }
        func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws
        func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
    }

    private final class SystemBackend: Backend {
        var category: AVAudioSession.Category { AVAudioSession.sharedInstance().category }
        var mode: AVAudioSession.Mode { AVAudioSession.sharedInstance().mode }
        var categoryOptions: AVAudioSession.CategoryOptions { AVAudioSession.sharedInstance().categoryOptions }

        func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
            try AVAudioSession.sharedInstance().setCategory(category, mode: mode, options: options)
        }

        func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
            try AVAudioSession.sharedInstance().setActive(active, options: options)
        }
    }

    private final class Coordinator: @unchecked Sendable {
        private let queue = DispatchQueue(
            label: "com.nuxie.audio.session",
            qos: .userInitiated
        )
        private let queueKey = DispatchSpecificKey<UInt8>()
        private let queueKeyValue: UInt8 = 1
        private let systemBackend = SystemBackend()
        private var backend: any Backend
        private var players: [UUID: UInt32] = [:]
        private var saved: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
        private var installed: Configuration?
        private var activated = false

        init() {
            self.backend = systemBackend
            self.queue.setSpecific(key: queueKey, value: queueKeyValue)
        }

        private func syncOnQueue<T>(_ body: () throws -> T) rethrows -> T {
            if DispatchQueue.getSpecific(key: queueKey) == queueKeyValue {
                return try body()
            }
            return try queue.sync(execute: body)
        }

        var activePlayerCount: Int {
            syncOnQueue { players.count }
        }

        func isActive(id: UUID) -> Bool {
            syncOnQueue { players[id] != nil }
        }

        func setBackendForTesting(_ custom: (any Backend)?) {
            syncOnQueue {
                backend = custom ?? systemBackend
                players.removeAll()
                saved = nil
                installed = nil
                activated = false
            }
        }

        func update(
            id: UUID,
            policy: UInt32,
            resolveAudible: () -> Bool
        ) throws {
            try syncOnQueue {
                try self.updateLocked(id: id, policy: policy, audible: resolveAudible())
            }
        }

        func updateAsync(
            id: UUID,
            policy: UInt32,
            resolveAudible: @escaping @Sendable () -> Bool
        ) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async {
                    do {
                        try self.updateLocked(id: id, policy: policy, audible: resolveAudible())
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }

        func enqueueUpdate(
            id: UUID,
            policy: UInt32,
            resolveAudible: @escaping @Sendable () -> Bool,
            onSuccess: (@Sendable (Bool) -> Void)?,
            onError: (@Sendable (Bool, any Error) -> Void)?
        ) {
            queue.async {
                let desired = resolveAudible()
                do {
                    try self.updateLocked(id: id, policy: policy, audible: desired)
                    onSuccess?(desired)
                } catch {
                    onError?(desired, error)
                }
            }
        }

        private func updateLocked(id: UUID, policy: UInt32, audible: Bool) throws {
            let previousEntry = players[id]
            if audible {
                players[id] = policy
            } else {
                players.removeValue(forKey: id)
            }
            let session = backend
            guard let target = ExperienceVideoAudioSession.configuration(for: players.values) else {
                guard let previous = saved, let current = installed else { return }
                let wasActivated = activated
                saved = nil
                installed = nil
                activated = false
                guard session.category == current.category,
                      session.mode == .default,
                      session.categoryOptions == current.options else { return }
                if wasActivated {
                    try session.setActive(false, options: .notifyOthersOnDeactivation)
                }
                try session.setCategory(previous.0, mode: previous.1, options: previous.2)
                return
            }
            if installed == target && activated { return }
            let priorSaved = saved
            let priorInstalled = installed
            let priorActivated = activated
            if saved == nil {
                saved = (session.category, session.mode, session.categoryOptions)
            }
            var categoryMutated = false
            do {
                try session.setCategory(target.category, mode: .default, options: target.options)
                categoryMutated = true
                try session.setActive(true, options: [])
                installed = target
                activated = true
            } catch {
                // Only restore `players[id]` when an activation/upgrade failed;
                // on `audible == false` (release/downgrade), keep `id` removed so
                // a failed category downgrade never permanently retains an
                // exclusive/duck claim for an already-muted or disposed player.
                if audible {
                    if let previousEntry {
                        players[id] = previousEntry
                    } else {
                        players.removeValue(forKey: id)
                    }
                }
                if categoryMutated {
                    let rollbackTarget: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)? =
                        if let priorInstalled {
                            (priorInstalled.category, .default, priorInstalled.options)
                        } else if let saved {
                            saved
                        } else {
                            nil
                        }
                    var restored = false
                    if let rollbackTarget {
                        do {
                            try session.setCategory(rollbackTarget.0, mode: rollbackTarget.1, options: rollbackTarget.2)
                            restored = true
                        } catch {
                            // Restoration failed; keep `saved`/`installed` matching the
                            // backend's actual category/options and mark `activated`
                            // false so subsequent updates or deactivation can recover.
                        }
                    }
                    if restored {
                        saved = priorSaved
                        installed = priorInstalled
                        activated = priorActivated
                    } else {
                        installed = target
                        activated = false
                    }
                } else {
                    saved = priorSaved
                    installed = priorInstalled
                    activated = priorActivated
                }
                throw error
            }
        }
    }

    private static let coordinator = Coordinator()

    /// Resolves the `AVAudioSession` category and options for all active
    /// audible policies, or `nil` when no audible players are active.
    package nonisolated static func configuration(for policies: some Collection<UInt32>) -> Configuration? {
        guard let resolved = resolvedPolicy(for: policies) else { return nil }
        switch resolved {
        case .ambient:
            return Configuration(category: .ambient, options: [])
        case .duck:
            return Configuration(category: .playback, options: [.mixWithOthers, .duckOthers])
        case .exclusive:
            return Configuration(category: .playback, options: [])
        }
    }

    /// Test seam to inject a mock `Backend` and reset tracked state.
    package static func setBackendForTesting(_ custom: (any Backend)?) {
        coordinator.setBackendForTesting(custom)
    }
    #endif

    package static var activePlayerCount: Int {
        #if canImport(UIKit)
        coordinator.activePlayerCount
        #else
        0
        #endif
    }

    package static func isActive(id: UUID) -> Bool {
        #if canImport(UIKit)
        coordinator.isActive(id: id)
        #else
        false
        #endif
    }

    /// Synchronously updates the shared `AVAudioSession` claim on the
    /// dedicated serial `com.nuxie.audio.session` queue.
    package static func update(id: UUID, policy: UInt32, audible: Bool) throws {
        #if canImport(UIKit)
        try coordinator.update(id: id, policy: policy, resolveAudible: { audible })
        #endif
    }

    /// Synchronously updates the shared `AVAudioSession` claim on the
    /// dedicated serial `com.nuxie.audio.session` queue, evaluating
    /// `resolveAudible` inside the queue.
    package static func update(
        id: UUID,
        policy: UInt32,
        resolveAudible: () -> Bool
    ) throws {
        #if canImport(UIKit)
        try coordinator.update(id: id, policy: policy, resolveAudible: resolveAudible)
        #endif
    }

    /// Asynchronously updates the shared `AVAudioSession` claim on the
    /// dedicated serial `com.nuxie.audio.session` queue (never on `@MainActor`).
    package static func updateAsync(id: UUID, policy: UInt32, audible: Bool) async throws {
        #if canImport(UIKit)
        try await coordinator.updateAsync(id: id, policy: policy, resolveAudible: { audible })
        #endif
    }

    /// Asynchronously updates the shared `AVAudioSession` claim on the
    /// dedicated serial `com.nuxie.audio.session` queue, evaluating
    /// `resolveAudible` inside the queue so stale transitions never clobber
    /// newer desired state.
    package static func updateAsync(
        id: UUID,
        policy: UInt32,
        resolveAudible: @escaping @Sendable () -> Bool
    ) async throws {
        #if canImport(UIKit)
        try await coordinator.updateAsync(id: id, policy: policy, resolveAudible: resolveAudible)
        #endif
    }

    /// Fire-and-forget FIFO claim update executed on the dedicated serial
    /// `com.nuxie.audio.session` queue (never on `@MainActor`).
    package static func enqueueUpdate(
        id: UUID,
        policy: UInt32,
        resolveAudible: @escaping @Sendable () -> Bool,
        onSuccess: (@Sendable (Bool) -> Void)? = nil,
        onError: (@Sendable (Bool, any Error) -> Void)? = nil
    ) {
        #if canImport(UIKit)
        coordinator.enqueueUpdate(
            id: id,
            policy: policy,
            resolveAudible: resolveAudible,
            onSuccess: onSuccess,
            onError: onError
        )
        #endif
    }
}
#endif
