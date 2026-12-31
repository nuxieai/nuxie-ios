import Foundation

/// Sink for SDK-authored system events (lifecycle and purchase/restore outcomes).
protocol SystemEventSink: AnyObject, Sendable {
    func emit(_ name: String, properties: [String: Any]?, distinctId: String?)
}

extension SystemEventSink {
    func emit(_ name: String, properties: [String: Any]?) {
        emit(name, properties: properties, distinctId: nil)
    }
}

final class DiscardingSystemEventSink: SystemEventSink, Sendable {
    func emit(_ name: String, properties: [String: Any]?, distinctId: String?) {}
}

/// Routes SDK-authored system events directly into `SyncCoordinator.trackEvent(...)`.
final class SyncSystemEventSink: SystemEventSink, Sendable {
    private let coordinator: SyncCoordinator
    private let contextBuilder: NuxieContextBuilder

    init(coordinator: SyncCoordinator, contextBuilder: NuxieContextBuilder) {
        self.coordinator = coordinator
        self.contextBuilder = contextBuilder
    }

    func emit(_ name: String, properties: [String: Any]?, distinctId: String?) {
        let sanitized = EventSanitizer.sanitize(properties)
        let merged = contextBuilder.buildProperties(custom: sanitized)
        let codableProps = merged.mapValues(AnyCodable.init)
        let coordinator = self.coordinator
        Task {
            _ = try? await coordinator.trackEvent(
                id: UUID.v7().uuidString.lowercased(),
                name: name,
                at: Date(),
                properties: codableProps,
                expectedDistinctId: distinctId
            )
        }
    }
}

/// Live purchase settings read by `TransactionService` and `TransactionObserver`.
protocol PurchaseSettingsProviding: AnyObject, Sendable {
    func purchaseDelegate() -> NuxiePurchaseDelegate?
    func purchaseHandlingMode() -> NuxieConfiguration.PurchaseHandlingMode
    func passiveStoreSync() -> Bool
}

/// Thread-safe holder for mutable runtime settings updated after `setup(with:)`.
final class NuxSettings: PurchaseSettingsProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _purchaseDelegate: NuxiePurchaseDelegate?
    private var _purchaseHandlingMode: NuxieConfiguration.PurchaseHandlingMode
    private var _passiveStoreSync: Bool

    init(
        purchaseDelegate: NuxiePurchaseDelegate? = nil,
        purchaseHandlingMode: NuxieConfiguration.PurchaseHandlingMode = .full,
        passiveStoreSync: Bool = true
    ) {
        self._purchaseDelegate = purchaseDelegate
        self._purchaseHandlingMode = purchaseHandlingMode
        self._passiveStoreSync = passiveStoreSync
    }

    func purchaseDelegate() -> NuxiePurchaseDelegate? {
        lock.withLock { _purchaseDelegate }
    }

    func setPurchaseDelegate(_ delegate: NuxiePurchaseDelegate?) {
        lock.withLock { _purchaseDelegate = delegate }
    }

    func purchaseHandlingMode() -> NuxieConfiguration.PurchaseHandlingMode {
        lock.withLock { _purchaseHandlingMode }
    }

    func setPurchaseHandlingMode(_ mode: NuxieConfiguration.PurchaseHandlingMode) {
        lock.withLock { _purchaseHandlingMode = mode }
    }

    func passiveStoreSync() -> Bool {
        lock.withLock { _passiveStoreSync }
    }

    func setPassiveStoreSync(_ enabled: Bool) {
        lock.withLock { _passiveStoreSync = enabled }
    }
}
