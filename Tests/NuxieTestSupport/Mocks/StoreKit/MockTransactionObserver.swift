import Foundation
@_spi(Testing) @testable import Nuxie

/// A test-friendly classification of purchase outcomes committed by the mock observer.
public enum MockPurchaseOutcomeKind: String, Equatable, Sendable {
    /// A purchase backed by verified store transaction evidence.
    case verified
    /// A host-declared completed purchase.
    case externalPurchased
    /// A host-declared completed restore.
    case externalRestored
    /// A purchase cancelled before completion.
    case cancelled
    /// A purchase awaiting a terminal store result.
    case pending
    /// A purchase that ended in failure.
    case failed
}

/// A flattened snapshot of a purchase outcome received by ``MockTransactionObserver``.
public struct MockPurchaseOutcomeRecord: Sendable {
    /// The outcome's test-friendly classification.
    public let kind: MockPurchaseOutcomeKind
    /// The raw provenance value supplied with the outcome.
    public let source: String
    /// The stable operation identifier for an external declaration, when present.
    public let operationId: String?
    /// The stable terminal event identifier requested by the caller, when present.
    public let outcomeEventId: String?
    /// The store or host transaction identifier, when present.
    public let transactionId: String?
    /// The customer identifier attributed to the outcome, when present.
    public let distinctId: String?
    /// The Nuxie product identifier associated with the outcome, when present.
    public let productId: String?
    /// The placement identifier associated with the outcome, when present.
    public let placementId: String?
    /// The Experience version the purchase was offered by, when present.
    public let experienceVersionId: String?
    /// The platform store product identifier associated with the outcome, when present.
    public let storeProductId: String?
    /// Whether the outcome originated from a test store, when known.
    public let testStore: Bool?
    /// The failure reason supplied by a failed outcome, when present.
    public let failureReason: String?
}

public actor MockTransactionObserver: TransactionObserverProtocol {
    public private(set) var startListeningCalled = false
    public private(set) var stopListeningCalled = false
    public private(set) var syncCurrentEntitlementsCalled = false
    public private(set) var syncCurrentEntitlementsDistinctIds: [String] = []
    public private(set) var profileReadyRecoveryCalls = 0
    /// How many times a checkout reported that the outbox cannot save.
    public private(set) var outboxCannotSaveCalls = 0
    /// Purchase outcomes received by ``commit(_:)``, in call order.
    public private(set) var committedOutcomes: [MockPurchaseOutcomeRecord] = []
    public private(set) var recordedPurchaseIds: [String] = []
    public private(set) var recordedPurchaseDistinctIds: [String] = []
    public private(set) var recordedPurchaseFinishRequirements: [Bool] = []
    public private(set) var syncCalls: [(
        transactionJws: String,
        transactionId: String,
        productId: String?,
        originalTransactionId: String?
    )] = []
    public var nextSyncResult: Bool = true
    public var nextPurchaseBackedUsageResult: FeatureUsageResult?
    public private(set) var purchaseBackedUsageCalls: [(
        distinctId: String,
        featureId: String,
        amount: Double,
        entityId: String?
    )] = []
    private var nextCommitOverride: (committed: Bool, syncResult: Bool?)?

    public init() {}

    public func startListening() {
        startListeningCalled = true
    }

    public func stopListening() async {
        stopListeningCalled = true
    }

    public func retryAfterProfileReady() async {
        guard !stopListeningCalled else { return }
        profileReadyRecoveryCalls += 1
    }

    /// Records an outcome and returns the mock's configured commit and sync result.
    /// - Parameter outcome: The purchase outcome to record.
    /// - Returns: The configured commit result, including a sync task when requested.
    public func commit(_ outcome: PurchaseOutcome) async -> PurchaseCommitResult {
        let override = nextCommitOverride
        nextCommitOverride = nil
        let committed = override?.committed ?? outcome.isSuccessfulPurchase

        switch outcome {
        case .verified(let evidence, let source):
            committedOutcomes.append(MockPurchaseOutcomeRecord(
                kind: .verified,
                source: source.rawValue,
                operationId: nil,
                outcomeEventId: evidence.checkoutCompletionEventId,
                transactionId: evidence.transactionId,
                distinctId: evidence.requester?.distinctId,
                productId: evidence.productId,
                placementId: evidence.commercialContext?.placementId,
                experienceVersionId: evidence.commercialContext?.experienceVersionId,
                storeProductId: evidence.commercialContext?.storeProductId,
                testStore: false,
                failureReason: nil
            ))
            recordedPurchaseIds.append(evidence.transactionId)
            if let distinctId = evidence.requester?.distinctId {
                recordedPurchaseDistinctIds.append(distinctId)
            }
            recordedPurchaseFinishRequirements.append(
                evidence.finishRequired == true
            )
            guard committed else {
                return PurchaseCommitResult(committed: false, syncTask: nil)
            }
            if evidence.finishRequired == true {
                await evidence.finish?()
            }
            syncCalls.append((
                transactionJws: evidence.transactionJws,
                transactionId: evidence.transactionId,
                productId: evidence.productId,
                originalTransactionId: evidence.originalTransactionId
            ))
            if let override {
                let syncTask: Task<Bool, Never>?
                if let syncResult = override.syncResult {
                    syncTask = Task { syncResult }
                } else {
                    syncTask = nil
                }
                return PurchaseCommitResult(
                    committed: true,
                    syncTask: syncTask
                )
            }
            let syncResult = nextSyncResult
            return PurchaseCommitResult(
                committed: true,
                syncTask: Task { syncResult }
            )

        case .external(let declaration, let source):
            let record: MockPurchaseOutcomeRecord
            switch declaration.kind {
            case .purchased(let context, let transactionId, let testStore):
                record = MockPurchaseOutcomeRecord(
                    kind: .externalPurchased,
                    source: source.rawValue,
                    operationId: declaration.operationId,
                    outcomeEventId: declaration.outcomeEventId,
                    transactionId: transactionId,
                    distinctId: declaration.distinctId,
                    productId: context.productId,
                    placementId: context.placementId,
                    experienceVersionId: context.experienceVersionId,
                    storeProductId: context.storeProductId,
                    testStore: testStore,
                    failureReason: nil
                )
            case .restored(let testStore):
                record = MockPurchaseOutcomeRecord(
                    kind: .externalRestored,
                    source: source.rawValue,
                    operationId: declaration.operationId,
                    outcomeEventId: declaration.outcomeEventId,
                    transactionId: nil,
                    distinctId: declaration.distinctId,
                    productId: nil,
                    placementId: nil,
                    experienceVersionId: nil,
                    storeProductId: nil,
                    testStore: testStore,
                    failureReason: nil
                )
            }
            committedOutcomes.append(record)
            let syncTask: Task<Bool, Never>?
            if let syncResult = override?.syncResult {
                syncTask = Task { syncResult }
            } else {
                syncTask = nil
            }
            return PurchaseCommitResult(
                committed: committed,
                syncTask: syncTask
            )

        case .cancelled(let source):
            committedOutcomes.append(MockPurchaseOutcomeRecord(
                kind: .cancelled,
                source: source.rawValue,
                operationId: nil,
                outcomeEventId: nil,
                transactionId: nil,
                distinctId: nil,
                productId: nil,
                placementId: nil,
                experienceVersionId: nil,
                storeProductId: nil,
                testStore: nil,
                failureReason: nil
            ))
            return .handled

        case .pending(let source):
            committedOutcomes.append(MockPurchaseOutcomeRecord(
                kind: .pending,
                source: source.rawValue,
                operationId: nil,
                outcomeEventId: nil,
                transactionId: nil,
                distinctId: nil,
                productId: nil,
                placementId: nil,
                experienceVersionId: nil,
                storeProductId: nil,
                testStore: nil,
                failureReason: nil
            ))
            return .handled

        case .failed(let reason, let source):
            committedOutcomes.append(MockPurchaseOutcomeRecord(
                kind: .failed,
                source: source.rawValue,
                operationId: nil,
                outcomeEventId: nil,
                transactionId: nil,
                distinctId: nil,
                productId: nil,
                placementId: nil,
                experienceVersionId: nil,
                storeProductId: nil,
                testStore: nil,
                failureReason: reason
            ))
            return .handled
        }
    }

    /// Purposes received by ``syncCurrentEntitlements(distinctId:purpose:)``.
    public private(set) var syncCurrentEntitlementsPurposes: [CurrentEntitlementSyncPurpose] = []
    /// What the next current-entitlement sync reports; by default the server
    /// granted one restored purchase.
    public private(set) var nextCurrentEntitlementSyncResult = CurrentEntitlementSyncResult(granted: 1)

    public func syncCurrentEntitlements(
        distinctId: String,
        purpose: CurrentEntitlementSyncPurpose
    ) async -> CurrentEntitlementSyncResult {
        syncCurrentEntitlementsCalled = true
        syncCurrentEntitlementsDistinctIds.append(distinctId)
        syncCurrentEntitlementsPurposes.append(purpose)
        return nextCurrentEntitlementSyncResult
    }

    /// Configures what the next current-entitlement sync reports.
    public func setNextCurrentEntitlementSyncResult(_ result: CurrentEntitlementSyncResult) {
        nextCurrentEntitlementSyncResult = result
    }

    public func outboxCannotSave() {
        outboxCannotSaveCalls += 1
    }

    @_spi(Testing) public func useFeatureWithPendingPurchase(
        distinctId: String,
        featureId: String,
        amount: Double,
        entityId: String?,
        metadata: [String: AnyCodable]?
    ) async throws -> FeatureUsageResult? {
        _ = metadata
        purchaseBackedUsageCalls.append((distinctId, featureId, amount, entityId))
        return nextPurchaseBackedUsageResult
    }

    public func setNextPurchaseBackedUsageResult(_ result: FeatureUsageResult?) {
        nextPurchaseBackedUsageResult = result
    }

    public func setNextSyncResult(_ value: Bool) {
        nextSyncResult = value
    }

    /// Configures the result returned by the next call to ``commit(_:)``.
    /// - Parameters:
    ///   - committed: Whether the next outcome should report a successful commit.
    ///   - syncResult: The optional value returned by the next commit's sync task.
    public func configureNextCommitResult(
        committed: Bool,
        syncResult: Bool? = nil
    ) {
        nextCommitOverride = (committed, syncResult)
    }
}

private extension PurchaseOutcome {
    var isSuccessfulPurchase: Bool {
        switch self {
        case .verified, .external:
            return true
        case .cancelled, .pending, .failed:
            return false
        }
    }
}
