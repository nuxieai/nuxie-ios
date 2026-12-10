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

    static func syncDatabaseURL(storagePath: URL?) -> URL {
        let base = storagePath
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("nuxie", isDirectory: true)
            .appendingPathComponent("sync.db", isDirectory: false)
    }
}
