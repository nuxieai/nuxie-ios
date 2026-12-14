import Foundation

/// Bridge between `SyncCoordinator` (`Nuxie`) and `PrimerHost` / `PrimerDevice` (`PrimerMachine`).
package protocol PrimerSyncChannel: Sendable {
    var defaultPublicationEnvironment: String { get }
    var fallbackAssetBaseURL: URL? { get }
    var publicationTrustRoots: [PrimerPinnedPublicKey] { get }
    func currentState() async -> SyncStateSnapshot
    func installState() async -> SyncInstallState
    func stateUpdates(replayCurrent: Bool) async -> AsyncStream<SyncStateSnapshot>
    func setHaveProvider(_ provider: SyncCoordinator.ScopedHaveProvider?, owner: UUID?) async
    @discardableResult
    func enqueueNuxReport(
        sessionId: String,
        experience: String,
        plan: String,
        reportNumber: UInt64,
        kind: SyncPrimerSaidKind,
        saidExperience: String?,
        saidPlan: String?,
        said: Data,
        ifInstallId: UUID,
        ifDistinctIds: [String]
    ) async throws -> EnqueuedNuxReport
    func areNuxReportsTaken(
        sessionId: String,
        experience: String,
        plan: String,
        through maxReportNumber: UInt64,
        expectAnySyncItem: Bool,
        ifInstallId: UUID
    ) async throws -> Bool
    func pruneNuxReportDedup(
        sessionId: String,
        experience: String,
        plan: String,
        through maxReportNumber: UInt64,
        ifInstallId: UUID
    ) async throws
    @discardableResult
    func sync(open: Bool?, forceFullSync: Bool) async throws -> SyncStateSnapshot
    func callServer(
        experience: String,
        callId: SyncCallId,
        send: String,
        argumentsJSON: String,
        ifInstallId: UUID,
        ifDistinctIds: [String]
    ) async throws -> SyncCallResponse
}

extension PrimerSyncChannel {
    package var fallbackAssetBaseURL: URL? { nil }
    package var publicationTrustRoots: [PrimerPinnedPublicKey] { [] }

    @discardableResult
    package func sync(open: Bool?) async throws -> SyncStateSnapshot {
        try await sync(open: open, forceFullSync: false)
    }
}

/// Default `PrimerSyncChannel` backed directly by `SyncCoordinator`.
package final class DefaultPrimerSyncChannel: PrimerSyncChannel, Sendable {
    private let coordinator: SyncCoordinator
    package let fallbackAssetBaseURL: URL?
    package let publicationTrustRoots: [PrimerPinnedPublicKey]

    package init(
        coordinator: SyncCoordinator,
        fallbackAssetBaseURL: URL? = nil,
        publicationTrustRoots: [PrimerPinnedPublicKey] = []
    ) {
        self.coordinator = coordinator
        self.fallbackAssetBaseURL = fallbackAssetBaseURL
        self.publicationTrustRoots = publicationTrustRoots
    }

    package var defaultPublicationEnvironment: String {
        coordinator.defaultPublicationEnvironment
    }

    package func currentState() async -> SyncStateSnapshot {
        await coordinator.currentState()
    }

    package func installState() async -> SyncInstallState {
        await coordinator.installState()
    }

    package func stateUpdates(replayCurrent: Bool) async -> AsyncStream<SyncStateSnapshot> {
        await coordinator.stateUpdates(replayCurrent: replayCurrent)
    }

    package func setHaveProvider(_ provider: SyncCoordinator.ScopedHaveProvider?, owner: UUID?) async {
        await coordinator.setScopedHaveProvider(provider, owner: owner)
    }

    @discardableResult
    package func enqueueNuxReport(
        sessionId: String,
        experience: String,
        plan: String,
        reportNumber: UInt64,
        kind: SyncPrimerSaidKind,
        saidExperience: String?,
        saidPlan: String?,
        said: Data,
        ifInstallId: UUID,
        ifDistinctIds: [String]
    ) async throws -> EnqueuedNuxReport {
        try await coordinator.enqueueNuxReport(
            sessionId: sessionId,
            experience: experience,
            plan: plan,
            reportNumber: reportNumber,
            kind: kind,
            saidExperience: saidExperience,
            saidPlan: saidPlan,
            said: said,
            ifInstallId: ifInstallId,
            ifDistinctIds: ifDistinctIds
        )
    }

    package func areNuxReportsTaken(
        sessionId: String,
        experience: String,
        plan: String,
        through maxReportNumber: UInt64,
        expectAnySyncItem: Bool,
        ifInstallId: UUID
    ) async throws -> Bool {
        try await coordinator.areNuxReportsTaken(
            sessionId: sessionId,
            experience: experience,
            plan: plan,
            through: maxReportNumber,
            expectAnySyncItem: expectAnySyncItem,
            ifInstallId: ifInstallId
        )
    }

    package func pruneNuxReportDedup(
        sessionId: String,
        experience: String,
        plan: String,
        through maxReportNumber: UInt64,
        ifInstallId: UUID
    ) async throws {
        try await coordinator.pruneNuxReportDedup(
            sessionId: sessionId,
            experience: experience,
            plan: plan,
            through: maxReportNumber,
            ifInstallId: ifInstallId
        )
    }

    @discardableResult
    package func sync(open: Bool?, forceFullSync: Bool) async throws -> SyncStateSnapshot {
        try await coordinator.sync(open: open, haveProvider: nil, forceFullSync: forceFullSync)
    }

    package func callServer(
        experience: String,
        callId: SyncCallId,
        send: String,
        argumentsJSON: String,
        ifInstallId: UUID,
        ifDistinctIds: [String]
    ) async throws -> SyncCallResponse {
        let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        let arguments: [String: AnyCodable]
        if trimmed.isEmpty {
            arguments = [:]
        } else {
            guard let data = trimmed.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([String: AnyCodable].self, from: data) else {
                throw NuxieSyncApiError.badRequest(message: "Server call arguments must be a valid JSON object")
            }
            arguments = decoded
        }
        return try await coordinator.call(
            experience: experience,
            callId: callId,
            send: send,
            arguments: arguments,
            ifInstallId: ifInstallId,
            ifDistinctIds: ifDistinctIds
        )
    }
}
