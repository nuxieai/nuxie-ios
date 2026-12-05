import Foundation

/// Internal control-flow error used when an identity or locale transition
/// makes an in-flight profile response obsolete.
struct ProfileRefreshCancellationError: LocalizedError, Sendable {
    var errorDescription: String? {
        "Stale profile fetch discarded because profile authority changed"
    }
}

protocol ProfileServiceProtocol: AnyObject, Sendable {
    func latestRequestRevision() async -> UInt64
    func getCachedProfile(distinctId: String) async -> ProfileResponse?
    func localeDidChange() async
    func clearCache(distinctId: String) async
    func clearAllCache() async
    @discardableResult func cleanupExpired() async -> Int
    @discardableResult
    func refetchProfile(distinctId: String?) async throws -> ProfileResponse
    /// The person changed from `oldDistinctId` to `newDistinctId`.
    /// `samePerson` when identify only named the person already there: an
    /// anonymous person signed in.
    func handleUserChange(from oldDistinctId: String, to newDistinctId: String, samePerson: Bool) async
    func onAppBecameActive() async
}

extension ProfileServiceProtocol {
    func latestRequestRevision() async -> UInt64 { 0 }
    @discardableResult
    func refetchProfile() async throws -> ProfileResponse {
        try await refetchProfile(distinctId: nil)
    }

    /// Fetches the customer's profile. A fetch superseded by another one (the
    /// startup prefetch, a foreground revalidation, a locale change) has not
    /// settled it, so this asks again, a bounded number of times, while
    /// `stillWanted` holds. Returns whether a fetch settled, admitted or
    /// failed, rather than being superseded every time.
    func refetchProfileUntilSettled(
        distinctId: String,
        attempts: Int = 3,
        while stillWanted: () -> Bool
    ) async -> Bool {
        for attempt in 1...max(1, attempts) {
            do {
                _ = try await refetchProfile(distinctId: distinctId)
                return true
            } catch is ProfileRefreshCancellationError {
                guard attempt < attempts, !Task.isCancelled, stillWanted() else { return false }
            } catch {
                LogDebug("Profile refresh failed: \(error)")
                return true
            }
        }
        return false
    }
}

struct CachedProfile: Codable, Sendable {
    let response: ProfileResponse
    let distinctId: String
    let cachedAt: Date
    let validator: ProfileCacheValidator?
    let locale: String?

    init(
        response: ProfileResponse,
        distinctId: String,
        cachedAt: Date,
        validator: ProfileCacheValidator? = nil,
        locale: String? = nil
    ) {
        self.response = response
        self.distinctId = distinctId
        self.cachedAt = cachedAt
        self.validator = validator
        self.locale = locale
    }
}

private actor FallbackCachedProfileStore: CachedProfileStore {
    private struct Entry {
        let value: CachedProfile
        let storedAt: Date
        let sizeBytes: Int64
    }

    private var storage: [String: Entry] = [:]

    func store(_ item: CachedProfile, forKey key: String) async throws {
        let encoded = try JSONEncoder().encode(item)
        storage[key] = .init(
            value: item,
            storedAt: Date(),
            sizeBytes: Int64(encoded.count)
        )
    }

    @discardableResult
    func store(
        _ item: CachedProfile,
        forKey key: String,
        admission: ProfileSideEffectAdmission
    ) async throws -> Bool {
        guard admission() else { return false }
        try await store(item, forKey: key)
        return true
    }

    func retrieve(forKey key: String, allowStale: Bool) async -> CachedProfile? {
        _ = allowStale
        return storage[key]?.value
    }

    func remove(forKey key: String) async {
        storage.removeValue(forKey: key)
    }

    @discardableResult
    func remove(
        forKey key: String,
        admission: ProfileSideEffectAdmission
    ) async -> Bool {
        guard admission() else { return false }
        storage.removeValue(forKey: key)
        return true
    }

    func clearAll() async {
        storage.removeAll()
    }

    func cleanupExpired() async -> Int { 0 }
    func getAllKeys() async -> [String] { Array(storage.keys) }

    func getMetadata(forKey key: String) async -> DiskCacheMetadata? {
        guard let entry = storage[key] else { return nil }
        return .init(
            key: key,
            lastModified: entry.storedAt,
            size: entry.sizeBytes,
            age: Date().timeIntervalSince(entry.storedAt)
        )
    }
}

private final class ProfileAdmissionGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64 = 0

    func claim() -> UInt64 {
        lock.withLock {
            current &+= 1
            return current
        }
    }

    @discardableResult
    func invalidate() -> UInt64 { claim() }

    func matches(_ generation: UInt64) -> Bool {
        lock.withLock { current == generation }
    }
}

/// Owns the one profile channel described by the Journey plane contract.
/// Cached profiles are durable offline authority; launch and foreground always
/// revalidate them with ETag rather than using an age-based skip.
internal actor ProfileService: ProfileServiceProtocol {
    private enum AuthoritySource {
        case network
        case cache
    }

    private struct Admission {
        let distinctId: String
        let generation: UInt64
        let locale: String
        /// The person on this device the admission is for, read as it
        /// begins, or nil when `distinctId` was not current then.
        let person: UInt64?
    }

    private var requestRevision: UInt64 = 0
    func latestRequestRevision() async -> UInt64 { requestRevision }

    private var cachedProfile: CachedProfile?
    private let diskCache: any CachedProfileStore
    private let authorityStore: any ProfileAuthorityBindingStore
    private let admissionGeneration = ProfileAdmissionGeneration()
    private struct AdmissionPreparation {
        let generation: UInt64
        let task: Task<PreparedJourneyProfileArtifacts, Error>
    }

    private var admissionPreparation: AdmissionPreparation?
    private var initialDiskLoadTask: Task<Void, Never>?
    private var initialDiskLoadDone = false
    private let initialDiskLoadNeeded: Bool

    private let identity: IdentityServiceProtocol
    private let api: ProfileFetching
    private let experiences: ExperienceServiceProtocol
    private let journeyProfiles: JourneyProfileCatalog
    private let journeys: (any JourneyProfileConsuming)?
    private let dateProvider: DateProviderProtocol
    private let localeProvider: LocaleIdentifierProviding
    /// The app's Nux Experience runner, when it set one.
    private let nuxExperiences: (any NuxExperienceRunner)?
    /// This install's own id for Nux, named in each profile request that
    /// carries the runner's asks.
    private let nuxInstall: UUID?
    /// The last call handed the Nux runner ([`tellNux(_:)`]).
    private var nuxTold: Task<Void, Never>?

    init(
        identity: IdentityServiceProtocol,
        api: ProfileFetching,
        experiences: ExperienceServiceProtocol,
        journeyProfiles: JourneyProfileCatalog,
        journeyRuntime: (any JourneyProfileConsuming)? = nil,
        nuxExperiences: (any NuxExperienceRunner)? = nil,
        nuxInstall: UUID? = nil,
        dateProvider: DateProviderProtocol,
        localeProvider: LocaleIdentifierProviding,
        storageScope: ProfileStorageScope,
        customStoragePath: URL? = nil
    ) {
        self.identity = identity
        self.api = api
        self.experiences = experiences
        self.journeyProfiles = journeyProfiles
        self.journeys = journeyRuntime
        self.nuxExperiences = nuxExperiences
        self.nuxInstall = nuxInstall
        self.dateProvider = dateProvider
        self.localeProvider = localeProvider

        let cacheBase: URL
        if let customStoragePath {
            cacheBase = customStoragePath.appendingPathComponent(
                "nuxie",
                isDirectory: true
            )
        } else {
            let caches = FileManager.default.urls(
                for: .cachesDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            cacheBase = caches.appendingPathComponent("nuxie", isDirectory: true)
        }

        let authorityBase: URL
        if let customStoragePath {
            authorityBase = customStoragePath.appendingPathComponent(
                "nuxie",
                isDirectory: true
            )
        } else {
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            authorityBase = support.appendingPathComponent("nuxie", isDirectory: true)
        }

        do {
            authorityStore = try FileProfileAuthorityBindingStore(
                baseDirectory: authorityBase,
                storageScope: storageScope
            )
        } catch {
            LogWarning("Failed to initialize profile authority store: \(error)")
            authorityStore = InMemoryProfileAuthorityBindingStore()
        }

        do {
            diskCache = try DiskCache<CachedProfile>(options: .init(
                baseDirectory: cacheBase,
                subdirectory: storageScope.cacheSubdirectory,
                // Retrieval always permits stale entries. This value only
                // bounds metadata maintained by the generic cache.
                defaultTTL: 10 * 365 * 24 * 60 * 60,
                maxTotalBytes: 40 * 1024 * 1024,
                excludeFromBackup: true,
                fileProtection: .completeUntilFirstUserAuthentication
            ))
            initialDiskLoadNeeded = true
        } catch {
            LogWarning("Failed to initialize profile cache: \(error)")
            diskCache = FallbackCachedProfileStore()
            initialDiskLoadNeeded = false
        }

        Task { [weak self] in
            await self?.awaitInitialDiskLoad()
        }
    }

    internal init(
        cache: any CachedProfileStore,
        authorityStore: any ProfileAuthorityBindingStore =
            InMemoryProfileAuthorityBindingStore(),
        identity: IdentityServiceProtocol,
        api: ProfileFetching,
        experiences: ExperienceServiceProtocol,
        journeyProfiles: JourneyProfileCatalog,
        journeyRuntime: (any JourneyProfileConsuming)? = nil,
        nuxExperiences: (any NuxExperienceRunner)? = nil,
        nuxInstall: UUID? = nil,
        dateProvider: DateProviderProtocol,
        localeProvider: LocaleIdentifierProviding
    ) {
        self.diskCache = cache
        self.authorityStore = authorityStore
        self.identity = identity
        self.api = api
        self.experiences = experiences
        self.journeyProfiles = journeyProfiles
        self.journeys = journeyRuntime
        self.nuxExperiences = nuxExperiences
        self.nuxInstall = nuxInstall
        self.dateProvider = dateProvider
        self.localeProvider = localeProvider
        initialDiskLoadNeeded = true
        Task { [weak self] in
            await self?.awaitInitialDiskLoad()
        }
    }

    private var effectiveLocale: String {
        localeProvider.localeIdentifier()
    }

    private func awaitInitialDiskLoad() async {
        guard initialDiskLoadNeeded, !initialDiskLoadDone else { return }
        if initialDiskLoadTask == nil {
            initialDiskLoadTask = Task { [weak self] in
                await self?.loadCurrentProfileFromDisk()
            }
        }
        await initialDiskLoadTask?.value
        initialDiskLoadDone = true
        initialDiskLoadTask = nil
    }

    private func loadCurrentProfileFromDisk() async {
        let distinctId = identity.getDistinctId()
        let admission = beginAdmission(distinctId: distinctId)
        guard let cached = await diskCache.retrieve(
            forKey: distinctId,
            allowStale: true
        ) else { return }
        guard cached.locale == admission.locale else {
            _ = await diskCache.remove(
                forKey: distinctId,
                admission: sideEffectAdmission(for: admission)
            )
            return
        }
        do {
            guard try await admit(
                cached,
                admission: admission,
                persistToDisk: false,
                authoritySource: .cache
            ) else { return }
        } catch {
            LogError("Cached Journey profile rejected: \(error)")
            await discard(cached, admission: admission)
        }
    }

    func getCachedProfile(distinctId: String) async -> ProfileResponse? {
        await awaitInitialDiskLoad()
        guard cachedProfile?.distinctId == distinctId else { return nil }
        return cachedProfile?.response
    }

    func refetchProfile(distinctId requestedId: String?) async throws -> ProfileResponse {
        await awaitInitialDiskLoad()
        let distinctId = requestedId ?? identity.getDistinctId()
        // A customer without a usable copy has their events held for this
        // fetch, until it or a newer one for them settles.
        await journeys?.profileRefetchWillBegin(distinctId: distinctId)
        do {
            let response = try await fetchProfile(distinctId: distinctId)
            await journeys?.profileRefetchDidSettle(distinctId: distinctId)
            return response
        } catch {
            await journeys?.profileRefetchDidSettle(distinctId: distinctId)
            throw error
        }
    }

    private func fetchProfile(distinctId: String) async throws -> ProfileResponse {
        let admission = beginAdmission(distinctId: distinctId)
        requestRevision &+= 1
        let admittedRequestRevision = requestRevision
        let previous = cachedProfile?.distinctId == distinctId
            && cachedProfile?.locale == admission.locale
            ? cachedProfile
            : nil
        let asks = await nuxProfileAsks(admission: admission)
        guard isCurrent(admission) else {
            await nuxProfileAnswered([], to: asks, admission: admission)
            throw ProfileRefreshCancellationError()
        }
        var result: ProfileFetchResult
        do {
            result = try await api.fetchProfile(
                for: distinctId,
                locale: admission.locale,
                revalidating: previous?.validator,
                nux: asks.flatMap(nuxRequest)
            )
        } catch {
            await nuxProfileAnswered([], to: asks, admission: admission)
            throw error
        }
        // A person's Nux answers go to the runner, read off the reply so the
        // profile kept in memory and on disk never holds one. A 304 carries
        // none, and neither does a reply to an admission since superseded.
        var answers: [NuxProfileAnswer] = []
        if case .modified(var response, let validator) = result {
            answers = response.takeNuxAnswers()
            result = .modified(response, validator: validator)
        }
        await nuxProfileAnswered(answers, to: asks, admission: admission)
        guard isCurrent(admission) else {
            throw ProfileRefreshCancellationError()
        }

        switch result {
        case .modified(var response, let validator):
            response.requestRevision = admittedRequestRevision
            guard let validator, validator.authority != nil else {
                throw NuxieNetworkError.invalidResponse
            }
            let next = CachedProfile(
                response: response,
                distinctId: distinctId,
                cachedAt: dateProvider.now(),
                validator: validator,
                locale: admission.locale
            )
            guard try await admit(
                next,
                admission: admission,
                persistToDisk: true,
                authoritySource: .network
            ) else {
                throw ProfileRefreshCancellationError()
            }
            return response

        case .notModified:
            guard let previous, previous.validator != nil else {
                throw NuxieNetworkError.invalidResponse
            }
            var response = previous.response
            response.requestRevision = admittedRequestRevision
            let refreshed = CachedProfile(
                response: response,
                distinctId: previous.distinctId,
                cachedAt: dateProvider.now(),
                validator: previous.validator,
                locale: previous.locale
            )
            do {
                guard try await diskCache.store(
                    refreshed,
                    forKey: distinctId,
                    admission: sideEffectAdmission(for: admission)
                ) else {
                    throw ProfileRefreshCancellationError()
                }
            } catch is ProfileRefreshCancellationError {
                throw ProfileRefreshCancellationError()
            } catch {
                LogWarning("Failed to persist profile revalidation: \(error)")
            }
            guard isCurrent(admission) else {
                throw ProfileRefreshCancellationError()
            }
            cachedProfile = refreshed
            await handNuxExperiences(refreshed, admission: admission)
            return refreshed.response
        }
    }

    private func admit(
        _ item: CachedProfile,
        admission: Admission,
        persistToDisk: Bool,
        authoritySource: AuthoritySource
    ) async throws -> Bool {
        guard item.distinctId == admission.distinctId,
              item.locale == admission.locale,
              isCurrent(admission),
              let authority = item.validator?.authority else {
            return false
        }

        let authorityAccepted: Bool
        switch authoritySource {
        case .network:
            authorityAccepted = try await authorityStore.bind(authority)
        case .cache:
            authorityAccepted = try await authorityStore.authority() == authority
        }
        guard authorityAccepted, isCurrent(admission) else {
            throw JourneyReleaseAuthenticationError.invalidDescriptor
        }

        let preparedProfile = try await journeyProfiles.prepare(
            item.response.planeProfile,
            authority: authority
        )
        guard isCurrent(admission) else { return false }
        let preparedArtifacts = try await prepareArtifacts(
            preparedProfile.snapshot,
            admission: admission
        )
        guard isCurrent(admission) else { return false }

        if persistToDisk {
            do {
                guard try await diskCache.store(
                    item,
                    forKey: item.distinctId,
                    admission: sideEffectAdmission(for: admission)
                ) else { return false }
            } catch {
                LogWarning("Failed to persist Journey profile: \(error)")
            }
            guard isCurrent(admission) else { return false }
        }

        guard try await journeyProfiles.commit(
            preparedProfile,
            distinctId: item.distinctId,
            admission: sideEffectAdmission(for: admission)
        ), isCurrent(admission) else { return false }

        guard await experiences.commitJourneyProfile(
            preparedArtifacts,
            owner: preparedReleaseOwner(distinctId: item.distinctId),
            generation: admission.generation,
            admission: sideEffectAdmission(for: admission)
        ), isCurrent(admission) else { return false }

        guard let snapshot = await journeyProfiles.snapshot(
            distinctId: item.distinctId
        ) else { return false }
        cachedProfile = item
        await journeys?.profileDidCommit(
            snapshot,
            artifacts: preparedArtifacts.artifacts,
            authority: authority,
            admissionGeneration: admission.generation,
            distinctId: item.distinctId
        )
        await handNuxExperiences(item, admission: admission)
        return true
    }

    /// What the Nux runner sends with a fetch for `admission`'s person, when
    /// the app set a runner and `admission` is still current. Serialized
    /// through `tellNux` and re-checked once its turn arrives so a superseded
    /// fetch never begins a round or retires a newer admission's live round.
    private func nuxProfileAsks(admission: Admission) async -> NuxProfileAsks? {
        guard nuxExperiences != nil, nuxInstall != nil,
              let person = admission.person, isCurrent(admission) else { return nil }
        let stillCurrent = sideEffectAdmission(for: admission)
        return await tellNux { runner in
            guard stillCurrent() else { return nil }
            return await runner.profileAsks(for: person)
        } ?? nil
    }

    /// The request's Nux fields for `asks`: this install's id, as `POST /nux`
    /// names it, whether the app is open, and each copy.
    private func nuxRequest(_ asks: NuxProfileAsks) -> ProfileRequest.Nux? {
        guard let nuxInstall else { return nil }
        return ProfileRequest.Nux(installId: NuxInstall.wire(nuxInstall), open: asks.open,
                                  copies: asks.copies.map(ProfileRequest.Nux.Copy.init))
    }

    /// Settle `asks` with the answers its reply carried, in turn with
    /// everything else the runner is handed. A superseded admission still
    /// settles any round it already began, with empty answers, so every begun
    /// ask settles once and a retired round holds nothing.
    private func nuxProfileAnswered(
        _ answers: [NuxProfileAnswer],
        to asks: NuxProfileAsks?,
        admission: Admission
    ) async {
        guard let asks else { return }
        let stillCurrent = sideEffectAdmission(for: admission)
        await tellNux { runner in
            await runner.profileAnswered(stillCurrent() ? answers : [], to: asks)
        }
    }

    /// Hand the Nux runner the Experiences `item` lists, as each fetch that
    /// admits or revalidates it settles: a publication whose files could
    /// not be fetched is fetched again when it is listed again.
    private func handNuxExperiences(_ item: CachedProfile, admission: Admission) async {
        guard nuxExperiences != nil, isCurrent(admission) else { return }
        // Whom the admission is for on this device, read as it began. A
        // reset or identify since then makes someone else the person here,
        // and the runner ignores a profile of anyone else.
        guard let person = admission.person else { return }
        let profile = item.response.planeProfile
        guard let base = URL(string: profile.delivery.assetBaseUrl) else {
            LogWarning("Nux: the profile's asset base is not an address; its Nux Experiences are not run")
            return
        }
        let publications = profile.nuxExperiences
        let generation = admission.generation
        let stillCurrent = sideEffectAdmission(for: admission)
        await tellNux { runner in
            guard stillCurrent() else { return }
            await runner.profile(publications, assetBase: base, person: person, admission: generation)
        }
    }

    /// Hand the Nux runner `call` once the call handed it before has
    /// returned, enforcing the service's runner ordering rule:
    ///
    /// 1. Every runner message (`profileAsks`, `profileAnswered`, `profile`,
    ///    and `withdraw`) travels through this one FIFO chain (`nuxTold`),
    ///    chained synchronously as the admission claims or invalidates its
    ///    generation, so begin, settled, listed, cleared, and person-changed
    ///    calls reach the runner in admission order.
    /// 2. A fetch that is no longer the current admission never calls
    ///    `profileAsks` (so it cannot begin a round or retire the current
    ///    admission's live round) and never calls `profile` (so it cannot
    ///    list a superseded profile).
    /// 3. A superseded fetch may still settle a round it already began, and
    ///    only with empty answers (`profileAnswered([], to: asks)`): the
    ///    runner contract requires every begun ask to settle once, and
    ///    `NuxProfileRounds` ignores a retired round's settlement.
    @discardableResult
    private func tellNux<Value: Sendable>(
        _ call: @escaping @Sendable (any NuxExperienceRunner) async -> Value
    ) async -> Value? {
        guard let nuxExperiences else { return nil }
        let before = nuxTold
        let told = Task {
            await before?.value
            return await call(nuxExperiences)
        }
        nuxTold = Task { _ = await told.value }
        return await told.value
    }

    private func discard(_ item: CachedProfile, admission: Admission) async {
        guard isCurrent(admission) else { return }
        _ = await diskCache.remove(
            forKey: item.distinctId,
            admission: sideEffectAdmission(for: admission)
        )
        guard isCurrent(admission) else { return }
        cachedProfile = nil
        _ = await journeyProfiles.clear(
            distinctId: item.distinctId,
            admission: sideEffectAdmission(for: admission)
        )
        await journeys?.profileDidWithdraw(
            authority: try? await authorityStore.authority(),
            admissionGeneration: admission.generation,
            distinctId: item.distinctId
        )
        let generation = admission.generation
        await tellNux { await $0.withdraw(admission: generation, reason: .refused) }
        await clearPreparedArtifacts(admission: admission)
    }

    private func clearPreparedArtifacts(admission: Admission) async {
        guard isCurrent(admission),
              let prepared = try? await experiences.prepareJourneyProfile(nil),
              isCurrent(admission) else { return }
        _ = await experiences.commitJourneyProfile(
            prepared,
            owner: preparedReleaseOwner(distinctId: admission.distinctId),
            generation: admission.generation,
            admission: sideEffectAdmission(for: admission)
        )
    }

    func localeDidChange() async {
        let distinctId = identity.getDistinctId()
        cancelAdmissionPreparation()
        let generation = admissionGeneration.invalidate()
        cachedProfile = nil
        await tellNux { await $0.withdraw(admission: generation, reason: .locale) }
        _ = await journeyProfiles.clear(distinctId: distinctId)
        await journeys?.profileDidWithdraw(
            authority: try? await authorityStore.authority(),
            admissionGeneration: generation,
            distinctId: distinctId
        )
        await experiences.withdrawPreparedReleases(
            ownerDistinctId: distinctId,
            generation: generation
        )
    }

    func clearCache(distinctId: String) async {
        cancelAdmissionPreparation()
        let generation = admissionGeneration.invalidate()
        cachedProfile = nil
        await tellNux { await $0.withdraw(admission: generation, reason: .personChanged) }
        _ = await journeyProfiles.clear(distinctId: distinctId)
        await journeys?.profileDidWithdraw(
            authority: try? await authorityStore.authority(),
            admissionGeneration: generation,
            distinctId: distinctId
        )
        await experiences.withdrawPreparedReleases(
            ownerDistinctId: distinctId,
            generation: generation
        )
        await diskCache.remove(forKey: distinctId)
    }

    func clearAllCache() async {
        cancelAdmissionPreparation()
        let generation = admissionGeneration.invalidate()
        cachedProfile = nil
        await tellNux { await $0.withdraw(admission: generation, reason: .cleared) }
        await journeyProfiles.clearAll()
        await journeys?.profileDidClearAll(admissionGeneration: generation)
        await experiences.discardPreparedReleases(departingDistinctId: nil)
        await diskCache.clearAll()
    }

    func cleanupExpired() async -> Int {
        // Canonical profiles are durable offline authority, so age alone never
        // removes one. Cache-budget eviction remains owned by DiskCache.
        0
    }

    func onAppBecameActive() async {
        await awaitInitialDiskLoad()
        do {
            _ = try await refetchProfile(distinctId: identity.getDistinctId())
        } catch is ProfileRefreshCancellationError {
            return
        } catch {
            LogDebug("Foreground profile revalidation failed: \(error)")
        }
    }

    func handleUserChange(
        from oldDistinctId: String,
        to newDistinctId: String,
        samePerson: Bool
    ) async {
        let admission = beginAdmission(distinctId: newDistinctId)
        cachedProfile = nil
        let generation = admission.generation
        let reason: NuxWithdrawal = samePerson ? .signedIn : .personChanged
        await tellNux { await $0.withdraw(admission: generation, reason: reason) }
        _ = await journeyProfiles.clear(distinctId: oldDistinctId)
        await diskCache.remove(forKey: oldDistinctId)
        guard isCurrent(admission) else { return }

        if let cached = await diskCache.retrieve(
            forKey: newDistinctId,
            allowStale: true
        ), cached.locale == admission.locale {
            do {
                _ = try await admit(
                    cached,
                    admission: admission,
                    persistToDisk: false,
                    authoritySource: .cache
                )
            } catch {
                await discard(cached, admission: admission)
            }
        }
        guard isCurrent(admission) else { return }
    }

    private func beginAdmission(distinctId: String) -> Admission {
        cancelAdmissionPreparation()
        return .init(
            distinctId: distinctId,
            generation: admissionGeneration.claim(),
            locale: effectiveLocale,
            person: identity.person(ifCurrent: distinctId)
        )
    }

    private func prepareArtifacts(
        _ snapshot: JourneyProfileCatalog.Snapshot?,
        admission: Admission
    ) async throws -> PreparedJourneyProfileArtifacts {
        try Task.checkCancellation()
        let experiences = experiences
        let task = Task {
            try Task.checkCancellation()
            return try await experiences.prepareJourneyProfile(snapshot)
        }
        admissionPreparation = AdmissionPreparation(
            generation: admission.generation,
            task: task
        )
        defer {
            // An obsolete completion must not release a newer admission's task.
            if admissionPreparation?.generation == admission.generation {
                admissionPreparation = nil
            }
        }
        return try await withTaskCancellationHandler {
            let prepared = try await task.value
            try Task.checkCancellation()
            return prepared
        } onCancel: {
            task.cancel()
        }
    }

    private func cancelAdmissionPreparation() {
        admissionPreparation?.task.cancel()
        admissionPreparation = nil
    }

    /// Who an admitted profile's prepared releases belong to, read together
    /// with the current identity so a first sign-in is recognized even when
    /// its profile commits before the queued user transition runs. The
    /// commit re-checks admission, so a read after the identity moved on
    /// changes nothing.
    private func preparedReleaseOwner(distinctId: String) -> PreparedReleaseOwner {
        identity.performIfCurrentDistinctIdMatches(
            distinctId,
            PreparedReleaseOwner.init(identity:)
        ) ?? PreparedReleaseOwner(distinctId: distinctId)
    }

    private func isCurrent(_ admission: Admission) -> Bool {
        admissionGeneration.matches(admission.generation)
            && identity.getDistinctId() == admission.distinctId
            && effectiveLocale == admission.locale
    }

    private func sideEffectAdmission(
        for admission: Admission
    ) -> ProfileSideEffectAdmission {
        let generations = admissionGeneration
        let identity = identity
        let localeProvider = localeProvider
        return ProfileSideEffectAdmission {
            generations.matches(admission.generation)
                && identity.getDistinctId() == admission.distinctId
                && localeProvider.localeIdentifier() == admission.locale
        }
    }
}
