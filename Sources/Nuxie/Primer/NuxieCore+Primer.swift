import CryptoKit
import Foundation

extension NuxieCore {
    /// Builds the `PrimerExperienceServices` bundle handed to `PrimerExperienceRunner.begin(_:)`.
    func nuxExperienceServices() -> PrimerExperienceServices {
        let directory = primerDirectory
        let files = primerFiles
        let productCache = PrimerProductDiskCache(directory: directory)
        let store = NuxieStoreService(
            products: productService,
            transactions: transactionService,
            previewPurchaseStore: previewPurchaseStore,
            identity: identity,
            recoverySources: transactionRecoverySources
        )
        let webSurface = NuxieWebSurfaceService(webFunnel: webFunnel)
        let tracks = NuxieTrackService(
            syncCoordinator: syncCoordinator,
            identity: identity,
            contextBuilder: contextBuilder,
            runner: nuxExperiences
        )
        return PrimerExperienceServices(
            directory: directory,
            files: files,
            store: store,
            install: initialInstallId,
            tracks: tracks,
            transport: PrimerNoServer(),
            syncChannel: DefaultPrimerSyncChannel(
                coordinator: syncCoordinator,
                fallbackAssetBaseURL: configuration.apiEndpoint,
                publicationTrustRoots: PrimerTrustRoots.keys(for: configuration.environment)
            ),
            sleepProvider: sleepProvider,
            productCache: productCache,
            webSurface: webSurface,
            startupMetrics: startupMetrics,
            initialSnapshot: initialSnapshot,
            hapticsEnabled: configuration.hapticsEnabled,
            hapticAdapter: configuration.hapticAdapter
        )
    }
}

private struct NuxieWebSurfaceService: PrimerWebSurfaceService {
    let webFunnel: WebFunnelService

    func openWebSurfaceSession(
        _ request: WebSessionRequest,
        expectedPersonGeneration: UInt64,
        onSessionReady: (@Sendable (String) async -> Void)?
    ) async throws -> WebSession {
        try await webFunnel.openWebSession(
            request,
            expectedPersonGeneration: expectedPersonGeneration,
            fromExperience: true,
            onSessionReady: onSessionReady
        )
    }
}

enum PrimerInstall {
    private static func scopeHash(apiKey: String, endpoint: URL) -> String {
        let normalizedOrigin = endpoint.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let scopeInput = Data("\(normalizedOrigin)|\(apiKey)".utf8)
        return SHA256.hash(data: scopeInput).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Namespaces Nux session files by the same backend origin + publishable key scope as `sync.db`
    /// so different scopes never restore or prune each other's Experience sessions.
    static func directory(storagePath: URL?, apiKey: String, endpoint: URL) -> URL {
        let base = storagePath
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("nuxie", isDirectory: true)
            .appendingPathComponent("nux-\(scopeHash(apiKey: apiKey, endpoint: endpoint))", isDirectory: true)
    }

    /// Namespaces `sync.db` by backend origin + publishable key so switching between
    /// test/live keys or environments never hydrates or drains another scope's database.
    static func syncDatabaseURL(storagePath: URL?, apiKey: String, endpoint: URL) -> URL {
        let base = storagePath
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("nuxie", isDirectory: true)
            .appendingPathComponent("sync-\(scopeHash(apiKey: apiKey, endpoint: endpoint)).db", isDirectory: false)
    }
}
