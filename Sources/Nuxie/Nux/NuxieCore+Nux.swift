import CryptoKit
import Foundation

extension NuxieCore {
    /// Builds the `NuxExperienceServices` bundle handed to `NuxExperienceRunner.begin(_:)`.
    func nuxExperienceServices() -> NuxExperienceServices {
        let directory = NuxInstall.directory(storagePath: configuration.internalConfiguration.customStoragePath)
        let files = NuxFiles(directory: directory, session: configuration.internalConfiguration.urlSession ?? .shared)
        let store = NuxieStoreService(products: productService, transactions: transactionService)
        let tracks = NuxieTrackService(
            syncCoordinator: syncCoordinator,
            identity: identity,
            contextBuilder: contextBuilder,
            runner: configuration.nuxExperiences
        )
        return NuxExperienceServices(
            directory: directory,
            files: files,
            store: store,
            install: initialInstallId,
            tracks: tracks,
            transport: NuxNoServer(),
            syncChannel: DefaultNuxSyncChannel(coordinator: syncCoordinator),
            sleepProvider: sleepProvider
        )
    }
}

enum NuxInstall {
    static func directory(storagePath: URL?) -> URL {
        let base = storagePath
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("nuxie", isDirectory: true)
            .appendingPathComponent("nux", isDirectory: true)
    }

    /// Namespaces `sync.db` by backend origin + publishable key so switching between
    /// test/live keys or environments never hydrates or drains another scope's database.
    static func syncDatabaseURL(storagePath: URL?, apiKey: String, endpoint: URL) -> URL {
        let base = storagePath
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let normalizedOrigin = endpoint.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let scopeInput = Data("\(normalizedOrigin)|\(apiKey)".utf8)
        let digestHex = SHA256.hash(data: scopeInput).prefix(8).map { String(format: "%02x", $0) }.joined()
        return base.appendingPathComponent("nuxie", isDirectory: true)
            .appendingPathComponent("sync-\(digestHex).db", isDirectory: false)
    }
}
