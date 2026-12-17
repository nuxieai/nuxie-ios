import Foundation
import Network
import os
#if os(iOS) && !targetEnvironment(macCatalyst)
import UIKit
#endif

private let nuxWorldLogger = Logger(subsystem: "io.nuxie.nux", category: "NuxWorld")

/// Deduplicating, retirable atomic checkpoint writer for standalone `persist` state.
///
/// Serializes `write(_:)` against `retireAndRemove()` under a single lock so
/// pending deliveries queued before an explicit dismissal can never recreate a
/// deleted checkpoint file. Unchanged payloads perform zero filesystem I/O.
package final class NuxCheckpointWriter: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var lastWritten: Data?
    private var retired = false

    package init(url: URL, initialBytes: Data? = nil) {
        self.url = url
        self.lastWritten = initialBytes
    }

    package func write(_ bytes: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !retired else { return false }
        if let lastWritten, lastWritten == bytes {
            return true
        }
        let parent = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try bytes.write(to: url, options: .atomic)
            lastWritten = bytes
            return true
        } catch {
            nuxWorldLogger.error("Failed writing standalone checkpoint: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Atomically retires this writer (rejecting all future writes) while leaving
    /// the persisted checkpoint file intact on disk for subsequent relaunches.
    package func retireWithoutRemoving() {
        lock.lock()
        defer { lock.unlock() }
        retired = true
    }

    /// Atomically retires this writer (rejecting all future writes) and removes
    /// the checkpoint file from disk.
    package func retireAndRemove() {
        lock.lock()
        defer { lock.unlock() }
        retired = true
        lastWritten = nil
        try? FileManager.default.removeItem(at: url)
    }

    /// Removes a checkpoint file directly when dismissal occurs before a writer was created.
    package static func removeFile(at url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
/// Lightweight standalone system observer providing initial network reachability
/// and forwarding time-zone changes, `NWPathMonitor` connectivity transitions,
/// and foreground/background presence transitions to a running `NuxSession` or
/// `NuxMachineSheetPresenter`.
@MainActor
package final class NuxStandaloneWorldMonitor {
    private let onClockChange: @MainActor (TimeZone) -> Void
    private let onOnlineChange: @MainActor (Bool) -> Void
    private let onPresenceChange: @MainActor (Bool) -> Void

    private nonisolated(unsafe) var pathMonitor: NWPathMonitor?
    private nonisolated(unsafe) var notificationTokens: [NSObjectProtocol] = []
    private var lastOnline: Bool?
    private var lastTimeZoneID: String
    private var stopped = false

    package init(
        onClockChange: @escaping @MainActor (TimeZone) -> Void,
        onOnlineChange: @escaping @MainActor (Bool) -> Void,
        onPresenceChange: @escaping @MainActor (Bool) -> Void
    ) {
        self.onClockChange = onClockChange
        self.onOnlineChange = onOnlineChange
        self.onPresenceChange = onPresenceChange
        self.lastTimeZoneID = TimeZone.current.identifier
    }

    /// Starts monitoring and returns the initial observed network reachability
    /// (falling back to `true` if the system does not deliver a path snapshot within 50 ms).
    package func startAndReadInitialOnline() async -> Bool {
        guard !stopped else { return true }
        if let lastOnline { return lastOnline }

        let monitor = NWPathMonitor()
        let initialBox = InitialOnlineBox()
        let initialOnline: Bool = await withCheckedContinuation { continuation in
            initialBox.setContinuation(continuation)
            monitor.pathUpdateHandler = { [weak self] path in
                let online = path.status == .satisfied
                if initialBox.resolve(online) {
                    Task { @MainActor [weak self] in
                        self?.lastOnline = online
                    }
                    return
                }
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    guard self.lastOnline != online else { return }
                    self.lastOnline = online
                    self.onOnlineChange(online)
                }
            }
            monitor.start(queue: DispatchQueue(label: "io.nuxie.nux.world-monitor", qos: .utility))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(50)) {
                _ = initialBox.resolve(true)
            }
        }
        guard !stopped else {
            monitor.cancel()
            return initialOnline
        }
        pathMonitor = monitor
        lastOnline = initialOnline

        let center = NotificationCenter.default
        let tzToken = center.addObserver(
            forName: .NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                let tz = TimeZone.current
                guard tz.identifier != self.lastTimeZoneID else { return }
                self.lastTimeZoneID = tz.identifier
                self.onClockChange(tz)
            }
        }
        let bgToken = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                self.onPresenceChange(false)
            }
        }
        let fgToken = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                self.onPresenceChange(true)
            }
        }
        notificationTokens = [tzToken, bgToken, fgToken]
        return initialOnline
    }

    package func stop() {
        guard !stopped else { return }
        stopped = true
        pathMonitor?.cancel()
        pathMonitor = nil
        let center = NotificationCenter.default
        for token in notificationTokens {
            center.removeObserver(token)
        }
        notificationTokens.removeAll()
    }

    deinit {
        pathMonitor?.cancel()
        let center = NotificationCenter.default
        for token in notificationTokens {
            center.removeObserver(token)
        }
    }
}

private final class InitialOnlineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved = false
    private var continuation: CheckedContinuation<Bool, Never>?

    func setContinuation(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.withLock {
            self.continuation = continuation
        }
    }

    func resolve(_ value: Bool) -> Bool {
        let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard !resolved else { return nil }
            resolved = true
            let c = continuation
            continuation = nil
            return c
        }
        guard let cont else { return false }
        cont.resume(returning: value)
        return true
    }
}
#endif
