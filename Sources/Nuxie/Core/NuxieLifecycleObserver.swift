import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Observes application foreground/background transitions to drive `SyncCoordinator` presence
/// (`startForeground()` / `stopForeground()`), automatic lifecycle events, and purchase recovery.
final class NuxieLifecycleObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []
    private let appLifecycleTracker: AppLifecycleTracker
    private let onForeground: @Sendable () -> Void
    private let onBackground: @Sendable () -> Void

    init(
        appLifecycleTracker: AppLifecycleTracker,
        onForeground: @escaping @Sendable () -> Void,
        onBackground: @escaping @Sendable () -> Void
    ) {
        self.appLifecycleTracker = appLifecycleTracker
        self.onForeground = onForeground
        self.onBackground = onBackground
    }

    deinit {
        stop()
    }

    func start(emitLaunchEvents: Bool) {
        stop()
        if emitLaunchEvents {
            appLifecycleTracker.trackAppLaunchEvents()
        }

        let center = NotificationCenter.default
        var installed: [NSObjectProtocol] = []

        #if canImport(UIKit)
        installed.append(
            center.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.handleForeground()
            }
        )
        installed.append(
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.handleBackground()
            }
        )
        #elseif canImport(AppKit)
        installed.append(
            center.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.handleForeground()
            }
        )
        installed.append(
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.handleBackground()
            }
        )
        #endif

        lock.withLock {
            tokens = installed
        }
    }

    func stop() {
        let existing: [NSObjectProtocol] = lock.withLock {
            let copy = tokens
            tokens = []
            return copy
        }
        let center = NotificationCenter.default
        for token in existing {
            center.removeObserver(token)
        }
    }

    private func handleForeground() {
        appLifecycleTracker.trackAppForegrounded()
        onForeground()
    }

    private func handleBackground() {
        appLifecycleTracker.trackAppBackgrounded()
        onBackground()
    }
}
