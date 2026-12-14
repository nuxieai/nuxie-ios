import Foundation

/// One published Nux Experience as the profile lists it under
/// `nuxExperiences`: which Experience version it is, and the stored files
/// it runs from (the plan, the views and each asset), each named by its key
/// under the profile's asset base URL and checked by the SHA-256 and length
/// of its exact bytes.
///
/// A Nux Experience runner reads them ([`PrimerExperienceRunner`]); with none
/// set, the profile only carries them.
package struct PrimerPublication: Codable, Equatable, Sendable {
    /// A stored file: its key under the asset base URL, and the SHA-256
    /// (lowercase hex) and length of its exact bytes.
    package struct File: Codable, Equatable, Sendable {
        package let key: String
        package let sha256: String
        package let sizeBytes: Int

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case key, sha256, sizeBytes
        }

        package init(from decoder: Decoder) throws {
            let container = try decoder.exactContainer(keyedBy: CodingKeys.self)
            key = try container.decodeNonEmpty(forKey: .key)
            sha256 = try container.decodeSHA256(forKey: .sha256)
            sizeBytes = try container.decodeSize(forKey: .sizeBytes)
        }

        package init?(syncFile: SyncPublishedFile) {
            guard !syncFile.key.isEmpty,
                  PrimerPublicationValidation.isValidSHA256(syncFile.sha256),
                  PrimerPublicationValidation.isValidSize(syncFile.sizeBytes) else {
                return nil
            }
            self.key = syncFile.key
            self.sha256 = syncFile.sha256
            self.sizeBytes = syncFile.sizeBytes
        }
    }

    /// An asset the views name by `path`. `path` is the one join between
    /// this list and the views blob's own asset list.
    package struct Asset: Codable, Equatable, Sendable {
        package let path: String
        package let kind: String
        package let key: String
        package let sha256: String
        package let sizeBytes: Int
        package let contentType: String

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case path, kind, key, sha256, sizeBytes, contentType
        }

        package init(from decoder: Decoder) throws {
            let container = try decoder.exactContainer(keyedBy: CodingKeys.self)
            path = try container.decodeNonEmpty(forKey: .path)
            kind = try container.decodeNonEmpty(forKey: .kind)
            key = try container.decodeNonEmpty(forKey: .key)
            sha256 = try container.decodeSHA256(forKey: .sha256)
            sizeBytes = try container.decodeSize(forKey: .sizeBytes)
            contentType = try container.decodeNonEmpty(forKey: .contentType)
        }

        package init?(syncAsset: SyncPublishedAsset) {
            guard !syncAsset.path.isEmpty,
                  !syncAsset.kind.isEmpty,
                  !syncAsset.key.isEmpty,
                  PrimerPublicationValidation.isValidSHA256(syncAsset.sha256),
                  PrimerPublicationValidation.isValidSize(syncAsset.sizeBytes),
                  !syncAsset.contentType.isEmpty else {
                return nil
            }
            self.path = syncAsset.path
            self.kind = syncAsset.kind
            self.key = syncAsset.key
            self.sha256 = syncAsset.sha256
            self.sizeBytes = syncAsset.sizeBytes
            self.contentType = syncAsset.contentType
        }
    }

    /// The only manifest shape this SDK reads.
    static let supportedSchema = "nuxie.nux-publication.v1"

    package let schema: String
    package let experienceId: String
    package let experienceVersionId: String
    package let versionNumber: Int
    package let environment: String
    package let appPlatformId: String
    package let buildId: String
    package let plan: File
    package let views: File
    package let assets: [Asset]
    /// `true` only when the manifest bytes passed strict Ed25519 signature
    /// verification against pinned trust roots before JSON parsing.
    package let hasVerifiedEd25519Signature: Bool

    /// Reads the profile's `nuxExperiences` value under `key`.
    ///
    /// The Experience path must never depend on Nux being well formed, so
    /// this never throws. An absent key gives no entries. A value that is not
    /// a list gives no entries and is logged. Each entry this SDK cannot read
    /// (an unknown schema, a missing, mistyped or unknown field, an
    /// environment other than `test` or `live`, a malformed hash or size, or
    /// a repeated key) is dropped alone and logged; the entries around it are
    /// kept in order.
    ///
    /// `repeatingKeys` holds the positions of entries in which some object
    /// repeats a key, as `StrictJSONDuplicateKeyValidator` found them in the
    /// received bytes. A parsed object keeps only one of the repeated values,
    /// so these entries are dropped whatever they parse to.
    static func decodeEach<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        forKey key: Key,
        repeatingKeys: Set<Int> = []
    ) -> [PrimerPublication] {
        guard container.contains(key) else { return [] }
        let entries: [Entry]
        do {
            entries = try container.decode([Entry].self, forKey: key)
        } catch {
            LogWarning("Profile nuxExperiences is not a list; no Nux Experience is read from this profile: \(error)")
            return []
        }
        return entries.enumerated().compactMap { index, entry in
            if repeatingKeys.contains(index) {
                LogWarning("Profile nuxExperiences[\(index)] dropped: an object in it repeats a key")
                return nil
            }
            switch entry.result {
            case .success(let publication):
                return publication
            case .failure(let error):
                LogWarning("Profile nuxExperiences[\(index)] dropped: \(error)")
                return nil
            }
        }
    }

    /// Holds one list element's outcome so a bad element never fails the list.
    private struct Entry: Decodable {
        let result: Result<PrimerPublication, Error>
        init(from decoder: Decoder) {
            result = Result { try PrimerPublication(from: decoder) }
        }
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schema, experienceId, experienceVersionId, versionNumber, environment
        case appPlatformId, buildId, plan, views, assets
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.exactContainer(keyedBy: CodingKeys.self)
        schema = try container.decode(String.self, forKey: .schema)
        guard schema == Self.supportedSchema else {
            throw decoder.malformed("Unknown Nux publication schema")
        }
        experienceId = try container.decodeNonEmpty(forKey: .experienceId)
        experienceVersionId = try container.decodeNonEmpty(forKey: .experienceVersionId)
        versionNumber = try container.decode(Int.self, forKey: .versionNumber)
        guard versionNumber > 0 else { throw decoder.malformed("versionNumber must be positive") }
        environment = try container.decode(String.self, forKey: .environment)
        guard PrimerPublicationValidation.environments.contains(environment) else {
            throw decoder.malformed("environment must be one of \(PrimerPublicationValidation.environments.sorted())")
        }
        appPlatformId = try container.decodeNonEmpty(forKey: .appPlatformId)
        buildId = try container.decodeNonEmpty(forKey: .buildId)
        plan = try container.decode(File.self, forKey: .plan)
        views = try container.decode(File.self, forKey: .views)
        assets = try container.decode([Asset].self, forKey: .assets)
        hasVerifiedEd25519Signature = false
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schema, forKey: .schema)
        try container.encode(experienceId, forKey: .experienceId)
        try container.encode(experienceVersionId, forKey: .experienceVersionId)
        try container.encode(versionNumber, forKey: .versionNumber)
        try container.encode(environment, forKey: .environment)
        try container.encode(appPlatformId, forKey: .appPlatformId)
        try container.encode(buildId, forKey: .buildId)
        try container.encode(plan, forKey: .plan)
        try container.encode(views, forKey: .views)
        try container.encode(assets, forKey: .assets)
    }

    /// Builds a validated `PrimerPublication` from a `published.experiences[]` entry
    /// returned by `apps/nuxie-device` or `apps/nuxie-device-edge`.
    ///
    /// When `manifestBytesBase64` and `signature` are present, strict Ed25519
    /// verification runs over `"nux-bundle-sig-v1\0" || manifestBytes` BEFORE
    /// decoding the manifest directly from those verified bytes. Partial or
    /// invalid signatures fail closed (returning `nil`). Legacy unsigned rows
    /// are rejected when `requireSignedManifests` is `true`, and otherwise
    /// retain `hasVerifiedEd25519Signature == false` (gating native shaders off).
    package init?(
        syncEntry: SyncPublishedExperience,
        defaultEnvironment: String,
        trustedKeys: [PrimerPinnedPublicKey] = [],
        requireSignedManifests: Bool = false
    ) {
        let manifest: SyncPublishedManifest
        let verifiedEd25519: Bool

        switch (syncEntry.manifestBytesBase64, syncEntry.signature) {
        case (.some(let encodedBytes), .some(let envelope)):
            guard let rawManifestBytes = PrimerBundleSignatureVerifier.decodeBase64Strict(encodedBytes),
                  PrimerBundleSignatureVerifier.verifyManifestSignature(
                    manifestBytes: rawManifestBytes,
                    envelope: envelope,
                    pinnedKeys: trustedKeys
                  ) != nil,
                  let verifiedManifest = try? JSONDecoder().decode(
                    SyncPublishedManifest.self,
                    from: rawManifestBytes
                  ) else {
                LogWarning("SyncPublished dropped experience \(syncEntry.experience) due to failed Ed25519 manifest verification")
                return nil
            }
            manifest = verifiedManifest
            verifiedEd25519 = true

        case (.some, .none), (.none, .some):
            LogWarning("SyncPublished dropped experience \(syncEntry.experience) due to partial signature envelope")
            return nil

        case (.none, .none):
            if requireSignedManifests {
                LogWarning("SyncPublished dropped unsigned experience \(syncEntry.experience)")
                return nil
            }
            manifest = syncEntry.manifest
            verifiedEd25519 = false
        }

        guard manifest.schema == Self.supportedSchema,
              !syncEntry.experience.isEmpty,
              !syncEntry.version.isEmpty else {
            return nil
        }
        if let manifestExperienceId = manifest.experienceId, manifestExperienceId != syncEntry.experience {
            return nil
        }
        if let manifestVersionId = manifest.experienceVersionId, manifestVersionId != syncEntry.version {
            return nil
        }
        let resolvedVersionNumber = manifest.versionNumber ?? 1
        guard resolvedVersionNumber > 0 else { return nil }
        let resolvedEnvironment = manifest.environment ?? defaultEnvironment
        guard PrimerPublicationValidation.environments.contains(resolvedEnvironment) else { return nil }
        let resolvedAppPlatformId: String
        if let manifestPlatformId = manifest.appPlatformId {
            guard !manifestPlatformId.isEmpty else { return nil }
            resolvedAppPlatformId = manifestPlatformId
        } else {
            resolvedAppPlatformId = "ios"
        }
        let resolvedBuildId: String
        if let manifestBuildId = manifest.buildId {
            guard !manifestBuildId.isEmpty else { return nil }
            resolvedBuildId = manifestBuildId
        } else {
            resolvedBuildId = syncEntry.version
        }
        guard let plan = File(syncFile: manifest.plan),
              let views = File(syncFile: manifest.views) else {
            return nil
        }
        var parsedAssets: [Asset] = []
        parsedAssets.reserveCapacity(manifest.assets.count)
        for asset in manifest.assets {
            guard let parsed = Asset(syncAsset: asset) else { return nil }
            parsedAssets.append(parsed)
        }
        self.schema = manifest.schema
        self.experienceId = syncEntry.experience
        self.experienceVersionId = syncEntry.version
        self.versionNumber = resolvedVersionNumber
        self.environment = resolvedEnvironment
        self.appPlatformId = resolvedAppPlatformId
        self.buildId = resolvedBuildId
        self.plan = plan
        self.views = views
        self.assets = parsedAssets
        self.hasVerifiedEd25519Signature = verifiedEd25519
    }
}

private enum PrimerPublicationValidation {
    static let environments: Set<String> = ["live", "test"]

    static func isValidSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func isValidSize(_ value: Int) -> Bool {
        (0...9_007_199_254_740_991).contains(value)
    }
}

// Shared with `PrimerProfileAnswer`, which reads its fields the same way.
extension Decoder {
    /// A keyed container over an object whose keys are exactly `Key`'s cases.
    func exactContainer<Key: CodingKey & CaseIterable>(
        keyedBy type: Key.Type
    ) throws -> KeyedDecodingContainer<Key> {
        let present = try container(keyedBy: ExactJSONCodingKey.self).allKeys.map(\.stringValue)
        let expected = Key.allCases.map(\.stringValue)
        guard present.count == expected.count, Set(present) == Set(expected) else {
            throw malformed("Expected exactly the keys \(expected.sorted())")
        }
        return try container(keyedBy: type)
    }

    func malformed(_ description: String) -> DecodingError {
        .dataCorrupted(.init(codingPath: codingPath, debugDescription: description))
    }
}

extension KeyedDecodingContainer {
    func decodeNonEmpty(forKey key: Key) throws -> String {
        let value = try decode(String.self, forKey: key)
        guard !value.isEmpty else { throw malformed(key, "must not be empty") }
        return value
    }

    func decodeSHA256(forKey key: Key) throws -> String {
        let value = try decode(String.self, forKey: key)
        guard value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw malformed(key, "must be 64 lowercase hex digits")
        }
        return value
    }

    func decodeSize(forKey key: Key) throws -> Int {
        let value = try decode(Int.self, forKey: key)
        guard (0...9_007_199_254_740_991).contains(value) else {
            throw malformed(key, "must be a whole number of bytes")
        }
        return value
    }

    private func malformed(_ key: Key, _ description: String) -> DecodingError {
        .dataCorruptedError(forKey: key, in: self, debugDescription: description)
    }
}
