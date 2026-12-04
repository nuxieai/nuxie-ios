import Foundation

struct AppStoreIntroEligibilityRequest: Codable {
    let distinctId: String
    let journeyId: String
    let experienceVersionId: String
    let legId: String
    let descriptorSha256: String
    let placementId: String
    let transactionId: String
}

struct AppStoreIntroEligibilityResponse: Codable, Sendable {
    let token: String
}

private func encodeEventTimestamp(_ timestamp: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: timestamp)
}

// MARK: - Batch Request

struct BatchRequest: Codable {
    let batch: [BatchEventItem]
    
    init(events: [BatchEventItem]) {
        self.batch = events
    }
    
    func asDictionary() throws -> [String: Any]? {
        try JSONSerialization.jsonObject(with: encodedForTransport()) as? [String: Any]
    }

    /// Keep the existing envelope encoding, then insert each event's original
    /// JSON properties without a round trip through String-keyed Codable maps.
    func encodedForTransport() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(self)
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var items = root["batch"] as? [[String: Any]], items.count == batch.count else {
            throw EventStorageError.invalidProperties
        }
        for index in items.indices {
            if let properties = batch[index].properties {
                items[index]["properties"] = properties.mapValues(\.value)
            }
        }
        root["batch"] = items
        guard JSONSerialization.isValidJSONObject(root) else { throw EventStorageError.invalidProperties }
        return try JSONSerialization.data(withJSONObject: root)
    }
}

extension BatchEventItem {
    /// Canonical captured-event → wire-item conversion.
    ///
    /// This is the single place events become batch payloads; semantics are
    /// pinned by `fixtures/events/batch-item-encoding.json` (conformance
    /// vectors shared with the Android SDK). Notably `idempotencyKey` is the
    /// event's own UUIDv7 id so retried batches dedupe server-side.
    public init(event: NuxieEvent) {
        self.init(
            event: event.name,
            distinctId: event.distinctId,
            anonDistinctId: event.properties["$anon_distinct_id"] as? String,
            timestamp: event.timestamp,
            properties: event.properties,
            idempotencyKey: event.id,
            // NSNumber bridging so Int- and Double-typed amounts both lift
            // (a native Swift Int fails a direct `as? Double` cast).
            value: (event.properties["value"] as? NSNumber)?.doubleValue,
            entityId: event.properties["entityId"] as? String,
            journeyOrigin: event.journeyOrigin
        )
    }
}

struct BatchEventItem: Codable, Sendable {
    public let event: String
    public let distinctId: String
    public let anonDistinctId: String?
    public let timestamp: String?
    public let properties: [String: AnyCodable]?
    public let idempotencyKey: String?
    public let value: Double?
    public let entityId: String?
    let journeyOrigin: JourneyEventOrigin?
    
    public init(
        event: String,
        distinctId: String,
        anonDistinctId: String? = nil,
        timestamp: Date? = nil,
        properties: [String: Any]? = nil,
        idempotencyKey: String? = nil,
        value: Double? = nil,
        entityId: String? = nil,
        journeyOrigin: JourneyEventOrigin? = nil
    ) {
        self.event = event
        self.distinctId = distinctId
        self.anonDistinctId = anonDistinctId
        
        self.timestamp = timestamp.map(encodeEventTimestamp)
        
        self.properties = properties?.mapValues { AnyCodable($0) }
        self.idempotencyKey = idempotencyKey
        self.value = value
        self.entityId = entityId
        self.journeyOrigin = journeyOrigin
    }
    
    enum CodingKeys: String, CodingKey {
        case event
        case distinctId = "distinct_id"
        case anonDistinctId = "$anon_distinct_id"
        case timestamp
        case properties
        case idempotencyKey = "idempotency_key"
        case value
        case entityId
        case journeyOrigin
    }
}

// MARK: - Profile Request

struct ProfileRequest: Codable {
    /// What a request from an SDK with a Nux runner adds, so the server can
    /// answer her Nux asks beside the profile: this install's id, as
    /// `POST /nux` names it, whether the app is open, and the ask of each
    /// session that asks with a copy. Sent whole or not at all: `installId`
    /// never goes without `open`.
    struct Nux: Codable, Equatable {
        /// One session's ask: its Experience, plan, and ask bytes in base64.
        struct Copy: Codable, Equatable {
            let experienceId: String
            let planSha256: String
            let body: String

            init(_ copy: NuxProfileCopy) {
                experienceId = copy.experienceId
                planSha256 = copy.planSha256
                body = copy.body.base64EncodedString()
            }
        }

        let installId: String
        let open: Bool
        /// Left out of the request when empty.
        let copies: [Copy]
    }

    let distinctId: String
    let locale: String?
    let groups: [String: AnyCodable]?
    let version: Int?
    let nux: Nux?

    init(distinctId: String, locale: String? = nil, groups: [String: Any]? = nil, version: Int = 1,
         nux: Nux? = nil) {
        self.distinctId = distinctId
        self.locale = locale
        self.groups = groups?.mapValues { AnyCodable($0) }
        self.version = version
        self.nux = nux
    }

    enum CodingKeys: String, CodingKey {
        case distinctId = "distinct_id"
        case locale
        case groups
        case version
        case installId
        case open
        case nuxCopies
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        distinctId = try container.decode(String.self, forKey: .distinctId)
        locale = try container.decodeIfPresent(String.self, forKey: .locale)
        groups = try container.decodeIfPresent([String: AnyCodable].self, forKey: .groups)
        version = try container.decodeIfPresent(Int.self, forKey: .version)
        if let installId = try container.decodeIfPresent(String.self, forKey: .installId) {
            nux = Nux(installId: installId, open: try container.decode(Bool.self, forKey: .open),
                      copies: try container.decodeIfPresent([Nux.Copy].self, forKey: .nuxCopies) ?? [])
        } else {
            nux = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(distinctId, forKey: .distinctId)
        try container.encodeIfPresent(locale, forKey: .locale)
        try container.encodeIfPresent(groups, forKey: .groups)
        try container.encodeIfPresent(version, forKey: .version)
        if let nux {
            try container.encode(nux.installId, forKey: .installId)
            try container.encode(nux.open, forKey: .open)
            if !nux.copies.isEmpty {
                try container.encode(nux.copies, forKey: .nuxCopies)
            }
        }
    }
}

// MARK: - Event Tracking Request

extension EventRequest {
    /// Canonical captured-event → direct response-bearing request conversion.
    ///
    /// The direct `/i/event` lane and batch retry lane share the captured
    /// event's UUIDv7 as their idempotency key. Keeping this conversion beside
    /// `BatchEventItem.init(event:)` prevents a response-bearing retry from
    /// minting a shadow identity.
    init(event: NuxieEvent) {
        self.init(
            event: event.name,
            distinctId: event.distinctId,
            timestamp: event.timestamp,
            properties: event.properties,
            idempotencyKey: event.id,
            value: (event.properties["value"] as? NSNumber)?.doubleValue,
            entityId: event.properties["entityId"] as? String,
            journeyOrigin: event.journeyOrigin
        )
    }
}

struct EventRequest: Codable {
    let event: String
    let distinctId: String
    let anonDistinctId: String?
    let timestamp: String?
    let properties: [String: AnyCodable]?
    let idempotencyKey: String?
    let value: Double?
    let entityId: String?
    let journeyOrigin: JourneyEventOrigin?
    
    init(
        event: String,
        distinctId: String,
        anonDistinctId: String? = nil,
        timestamp: Date? = nil,
        properties: [String: Any]? = nil,
        idempotencyKey: String? = nil,
        value: Double? = nil,
        entityId: String? = nil,
        journeyOrigin: JourneyEventOrigin? = nil
    ) {
        self.event = event
        self.distinctId = distinctId
        self.anonDistinctId = anonDistinctId
        self.timestamp = timestamp.map(encodeEventTimestamp)
        self.properties = properties?.mapValues { AnyCodable($0) }
        self.idempotencyKey = idempotencyKey
        self.value = value
        self.entityId = entityId
        self.journeyOrigin = journeyOrigin
    }
    
    enum CodingKeys: String, CodingKey {
        case event
        case distinctId = "distinct_id"
        case anonDistinctId = "$anon_distinct_id"
        case timestamp
        case properties
        case idempotencyKey = "idempotency_key"
        case value
        case entityId
        case journeyOrigin
    }
}
