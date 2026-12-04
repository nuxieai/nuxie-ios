import Foundation

struct ArmedJourney {
    struct Conversion: Codable, Equatable, Sendable {
        struct Occurrence: Codable, Equatable, Sendable {
            let eventId: String
            let occurredAt: Int
        }
        let startedAt: Int
        let revision: Int
        let basis: Occurrence?
        let conversion: Occurrence?
    }
    struct Reference {
        let experienceId: String
        let versionId: String
        let legId: String
        let descriptorSha256: String
    }
    struct Binding {
        enum Kind: String { case new; case continuation = "continue" }
        let type: Kind
        let journeyId: String?
        let generation: Int?
    }
    struct Context {
        let event: ExactJSONObject<JourneyReleaseJSONValue>
        let responses: ExactJSONObject<JourneyReleaseJSONValue>
        // Derived from native answers for evaluation, never restored from the journal.
        var formAnswers: ExactJSONObject<ExactJSONObject<JourneyReleaseJSONValue>> = [:]

        private enum CodingKeys: String, CodingKey { case event, responses }
    }
    let reference: Reference
    let binding: Binding
    let entryCondition: JourneyEntryCondition
    let context: Context
    var conversion: Conversion? = nil
}

struct JourneyReleaseProfileEntry {
    struct Locator {
        let appId: String
        let environment: String
        let experienceId: String
        let experienceVersionId: String
        let versionNumber: Int
        let buildId: String
        let publishedAt: String
        let publishedAtSeq: Int
        let legId: String

        var identity: JourneyReleaseIdentity {
            .init(appId: appId, environment: environment, experienceId: experienceId,
                  experienceVersionId: experienceVersionId, buildId: buildId,
                  versionNumber: versionNumber, publishedAt: publishedAt, publishedAtSeq: publishedAtSeq)
        }
    }
    let locator: Locator
    let envelope: JourneyReleaseEnvelope
}

/// Delivery state is separate from the immutable, authenticated local program.
/// Membership values are opaque facts; no segment definitions can be decoded.
struct JourneyPlaneProfile {
    fileprivate struct ArmKey { let reference: ArmedJourney.Reference; let binding: ArmedJourney.Binding }

    let schemaVersion: String
    let status: String
    let delivery: JourneyReleaseDelivery
    let features: [Feature]
    let facts: JourneyFactTable
    let armedLegs: [ArmedJourney]
    let releases: [JourneyReleaseProfileEntry]
    /// Published Nux Experiences the profile lists, handed to the app's Nux
    /// runner when the profile is admitted. Absent and empty both give an
    /// empty list, and an entry this SDK cannot read is dropped alone (see
    /// `NuxPublication.decodeEach`).
    var nuxExperiences: [NuxPublication] = []
    /// Her answers to this install's Nux asks, which a reply to a request
    /// that named the install may carry. Read leniently, as `nuxExperiences`
    /// is (see `NuxProfileAnswer.decodeEach`), and never encoded: a profile
    /// from the disk cache, or re-checked by the catalog, carries none, and
    /// the profile channel takes them out of a network reply before it keeps
    /// the profile.
    var nuxAnswers: [NuxProfileAnswer] = []

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= JourneyReleaseLimits.profileBytes else { throw invalid }
        // A repeated key inside the `nuxExperiences` or `nuxAnswers` value
        // drops only the entry that holds it; repeated keys anywhere else
        // refuse the profile.
        try StrictJSONDuplicateKeyValidator.validate(data, ordinalKeys: true, isolatingEach: nuxKeys)
        // `nuxExperiences` and `nuxAnswers` are the optional root keys. Their
        // values are read leniently by `NuxPublication.decodeEach` and
        // `NuxProfileAnswer.decodeEach`, so the Experience path never depends
        // on Nux being well formed. Any other key is refused.
        let rootValue = try record(JSONSerialization.jsonObject(with: data))
        let root = try exact(rootValue, Set(["schemaVersion", "status", "delivery", "features", "facts", "armedLegs", "releases"])
            .union(nuxKeys.filter { rootValue[$0] != nil }))
        guard root["schemaVersion"] as? String == "nuxie.journey-plane-profile.v2", root["status"] as? String == "ok" else { throw invalid }
        let facts = try exact(root["facts"], ["properties", "memberships", "assignments"])
        for (key, value) in try entries(facts["properties"]) {
            try id(key)
            let property = try record(value)
            guard let present = property["present"] as? Bool else { throw invalid }
            _ = try exact(property, present ? ["present", "value"] : ["present"])
        }
        for (key, _) in try entries(facts["memberships"]) { try id(key) }
        // Assignment delivery is advisory. The decoder normalizes malformed
        // entries to unfetched so an authored fallback variant still runs.
        _ = try entries(facts["assignments"])
        for value in try list(root["armedLegs"]) {
            let armValue = try record(value)
            let arm = try exact(armValue, Set(["reference", "binding", "entryCondition", "context"])
                .union(armValue["conversion"] == nil ? [] : ["conversion"]))
            let reference = try exact(arm["reference"], ["experienceId", "versionId", "legId", "descriptorSha256"])
            try id(reference["experienceId"]); try id(reference["versionId"])
            try digest(reference["legId"]); try digest(reference["descriptorSha256"])
            let binding = try record(arm["binding"])
            switch binding["type"] as? String {
            case "new": _ = try exact(binding, ["type"])
            case "continue":
                _ = try exact(binding, ["type", "journeyId", "generation"])
                guard let journey = binding["journeyId"] as? String,
                      journey.range(of: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-7[0-9a-fA-F]{3}-[89aAbB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$"#, options: .regularExpression) != nil,
                      let generation = binding["generation"] as? NSNumber,
                      CFGetTypeID(generation) != CFBooleanGetTypeID(), generation.doubleValue.rounded() == generation.doubleValue,
                      (0...9_007_199_254_740_991).contains(generation.doubleValue) else { throw invalid }
            default: throw invalid
            }
            if let measurement = arm["conversion"] {
                guard binding["type"] as? String == "continue" else { throw invalid }
                try validateConversion(measurement)
            }
            try JourneyReleaseSchemaValidator.validateEntry(arm["entryCondition"])
            let context = try exact(arm["context"], ["event", "responses"])
            for key in ["event", "responses"] { for (name, _) in try entries(context[key]) { try id(name) } }
        }
        for value in try list(root["releases"]) {
            let release = try exact(value, ["locator", "envelope"])
            let locator = try exact(release["locator"], ["appId", "environment", "experienceId", "experienceVersionId", "versionNumber", "buildId", "publishedAt", "publishedAtSeq", "legId"])
            try digest(locator["legId"])
            let envelope = try exact(release["envelope"], ["mediaType", "encoding", "descriptorSha256", "descriptorSizeBytes", "descriptorBytesBase64", "signature"])
            try digest(envelope["descriptorSha256"])
            _ = try exact(envelope["signature"], ["version", "algorithm", "keyId", "signatureBase64"])
            guard envelope["mediaType"] as? String == JourneyReleaseDescriptor.mediaType else { throw invalid }
        }
        let profile = try ExactJSONCodec.decode(Self.self, from: data, isolating: nuxKeys)
        guard profile.armedLegs.count <= 1024, profile.releases.count <= 1024 else { throw invalid }
        for base in [profile.delivery.renderBaseUrl, profile.delivery.assetBaseUrl] {
            guard let url = URLComponents(string: base), url.url != nil,
                  url.scheme?.lowercased() == "https", !(url.host ?? "").isEmpty,
                  (url.user ?? "").isEmpty, (url.password ?? "").isEmpty,
                  (url.query ?? "").isEmpty, (url.fragment ?? "").isEmpty,
                  url.path.isEmpty || url.path.hasSuffix("/") else { throw invalid }
        }
        let verifier = JourneyReleaseVerifier()
        var releases: [String: JourneyReleaseProfileEntry] = [:]
        for release in profile.releases {
            try verifier.validateIdentity(release.locator.identity)
            try verifier.validateJourneyEnvelope(JSONEncoder().encode(release.envelope))
            guard releases.updateValue(release, forKey: release.envelope.descriptorSha256) == nil else { throw invalid }
        }
        var armKeys = Set<ArmKey>(), referenced = Set<String>()
        for arm in profile.armedLegs {
            guard let release = releases[arm.reference.descriptorSha256],
                  release.locator.legId == arm.reference.legId,
                  release.locator.experienceId == arm.reference.experienceId,
                  release.locator.experienceVersionId == arm.reference.versionId,
                  armKeys.insert(.init(reference: arm.reference, binding: arm.binding)).inserted else { throw invalid }
            referenced.insert(arm.reference.descriptorSha256)
        }
        guard referenced == Set(releases.keys) else { throw invalid }
        return profile
    }

    private static var invalid: JourneyReleaseAuthenticationError { .invalidDescriptor }
    /// The optional root keys, each read leniently.
    private static var nuxKeys: Set<String> {
        [CodingKeys.nuxExperiences.stringValue, CodingKeys.nuxAnswers.stringValue]
    }
    private static func validateConversion(_ value: Any) throws {
        let object = try record(value)
        _ = try exact(object, Set(["startedAt", "revision"])
            .union(["basis", "conversion"].filter { object[$0] != nil }))
        func integer(_ value: Any?) throws -> Double {
            guard let number = value as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.rounded() == number.doubleValue,
                  (0...9_007_199_254_740_991).contains(number.doubleValue) else { throw invalid }
            return number.doubleValue
        }
        func occurrence(_ value: Any) throws -> Double {
            let item = try exact(value, ["eventId", "occurredAt"])
            guard let id = item["eventId"] as? String, !id.isEmpty, id.utf16.count <= 1024 else { throw invalid }
            return try integer(item["occurredAt"])
        }
        let start = try integer(object["startedAt"])
        _ = try integer(object["revision"])
        let basis = try object["basis"].map(occurrence)
        if let basis, basis < start { throw invalid }
        if let converted = object["conversion"] {
            guard let basis, try occurrence(converted) >= basis else { throw invalid }
        }
    }
    private static func entries(_ value: Any?) throws -> [(String, Any)] {
        guard let value = value as? NSDictionary else { throw invalid }
        return try value.map { key, value in
            guard let key = key as? String else { throw invalid }; return (key, value)
        }
    }
    private static func record(_ value: Any?) throws -> [String: Any] {
        guard let value = value as? [String: Any] else { throw invalid }; return value
    }
    private static func list(_ value: Any?) throws -> [Any] {
        guard let value = value as? [Any] else { throw invalid }; return value
    }
    private static func exact(_ value: Any?, _ keys: Set<String>) throws -> [String: Any] {
        let value = try record(value)
        guard Set(value.keys) == keys else { throw invalid }; return value
    }
    private static func id(_ value: Any?) throws {
        guard let value = value as? String, !value.isEmpty, value.utf16.count <= 256 else { throw invalid }
    }
    private static func digest(_ value: Any?) throws {
        guard let value = value as? String, value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw invalid }
    }
}

extension ArmedJourney: Codable, Sendable {}
extension ArmedJourney.Reference: Codable, Equatable, Hashable, Sendable {}
extension ArmedJourney.Binding: Codable, Equatable, Hashable, Sendable {}
extension ArmedJourney.Binding.Kind: Codable, Sendable {}
extension ArmedJourney.Context: Codable, Equatable, Sendable {}
extension JourneyReleaseProfileEntry: Codable, Sendable {}
extension JourneyReleaseProfileEntry.Locator: Codable, Sendable {}
extension JourneyPlaneProfile: Codable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, status, delivery, features, facts, armedLegs, releases, nuxExperiences, nuxAnswers
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(String.self, forKey: .schemaVersion)
        status = try container.decode(String.self, forKey: .status)
        delivery = try container.decode(JourneyReleaseDelivery.self, forKey: .delivery)
        features = try container.decode([Feature].self, forKey: .features)
        facts = try container.decode(JourneyFactTable.self, forKey: .facts)
        armedLegs = try container.decode([ArmedJourney].self, forKey: .armedLegs)
        releases = try container.decode([JourneyReleaseProfileEntry].self, forKey: .releases)
        let repeating = decoder.userInfo[ExactJSONCodec.isolatedDuplicateElements] as? [String: Set<Int>] ?? [:]
        nuxExperiences = NuxPublication.decodeEach(
            container, forKey: .nuxExperiences,
            repeatingKeys: repeating[CodingKeys.nuxExperiences.stringValue] ?? []
        )
        nuxAnswers = NuxProfileAnswer.decodeEach(
            container, forKey: .nuxAnswers,
            repeatingKeys: repeating[CodingKeys.nuxAnswers.stringValue] ?? []
        )
    }

    /// The disk cache and the catalog's re-check both re-encode the profile,
    /// so the Nux list round-trips. An empty list is left out, which keeps a
    /// profile without Nux Experiences encoding exactly as before. Her Nux
    /// answers are never written.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(status, forKey: .status)
        try container.encode(delivery, forKey: .delivery)
        try container.encode(features, forKey: .features)
        try container.encode(facts, forKey: .facts)
        try container.encode(armedLegs, forKey: .armedLegs)
        try container.encode(releases, forKey: .releases)
        if !nuxExperiences.isEmpty {
            try container.encode(nuxExperiences, forKey: .nuxExperiences)
        }
    }
}
extension JourneyPlaneProfile.ArmKey: Hashable {}
