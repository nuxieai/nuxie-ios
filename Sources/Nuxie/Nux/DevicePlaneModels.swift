import Foundation

/// Strictly `Sendable` JSON value for device-plane request and response payloads.
package enum DeviceJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([DeviceJSONValue])
    case object([String: DeviceJSONValue])

    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([DeviceJSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: DeviceJSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    /// Converts an arbitrary property value into a `DeviceJSONValue`, returning
    /// `nil` for non-finite numbers or unsupported types.
    package static func fromAny(_ value: Any) -> DeviceJSONValue? {
        switch value {
        case is NSNull:
            return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            if CFNumberIsFloatType(number) {
                let d = number.doubleValue
                guard d.isFinite else { return nil }
                return .double(d)
            }
            return .int(number.int64Value)
        case let string as String:
            return .string(string)
        case let array as [Any]:
            return .array(array.compactMap(Self.fromAny))
        case let dict as [String: Any]:
            var result: [String: DeviceJSONValue] = [:]
            result.reserveCapacity(dict.count)
            for (k, v) in dict {
                if let converted = Self.fromAny(v) {
                    result[k] = converted
                }
            }
            return .object(result)
        default:
            return nil
        }
    }
}

// MARK: - Edge POST /v1/events

/// One analytics event sent to the Cloudflare Edge gateway (`POST /v1/events`).
package struct DevicePlaneEventPayload: Codable, Equatable, Sendable {
    package let event: String
    package let distinctId: String
    package let properties: [String: DeviceJSONValue]?
    package let timestamp: String?
    package let uuid: String?

    package init(
        event: String,
        distinctId: String,
        properties: [String: DeviceJSONValue]? = nil,
        timestamp: String? = nil,
        uuid: String? = nil
    ) {
        self.event = event
        self.distinctId = distinctId
        self.properties = properties
        self.timestamp = timestamp
        self.uuid = uuid
    }

    private enum CodingKeys: String, CodingKey {
        case event
        case distinctId = "distinct_id"
        case properties
        case timestamp
        case uuid
    }
}

package struct DevicePlaneEventBatchBody: Encodable, Equatable, Sendable {
    package let apiKey: String
    package let batch: [DevicePlaneEventPayload]

    package init(apiKey: String, batch: [DevicePlaneEventPayload]) {
        self.apiKey = apiKey
        self.batch = batch
    }
}

package struct DevicePlaneEventsResponse: Decodable, Equatable, Sendable {
    package let status: String
    package let accepted: Int
}

// MARK: - Edge GET /v1/published and sync published payload

package struct DevicePublishedEntry: Codable, Equatable, Sendable {
    package let experience: String
    package let version: String
    package let manifest: NuxPublication

    package init(experience: String, version: String, manifest: NuxPublication) {
        self.experience = experience
        self.version = version
        self.manifest = manifest
    }
}

package struct DevicePublishedList: Codable, Equatable, Sendable {
    package let tag: String
    package let experiences: [DevicePublishedEntry]
    package let countedEvents: [String]

    package init(tag: String, experiences: [DevicePublishedEntry], countedEvents: [String]) {
        self.tag = tag
        self.experiences = experiences
        self.countedEvents = countedEvents
    }

    private enum CodingKeys: String, CodingKey {
        case tag
        case experiences
        case countedEvents = "counted_events"
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tag = try container.decode(String.self, forKey: .tag)
        experiences = try container.decode([DevicePublishedEntry].self, forKey: .experiences)
        countedEvents = try container.decodeIfPresent([String].self, forKey: .countedEvents) ?? []
    }
}

package enum DevicePublishedFetchResult: Equatable, Sendable {
    case notModified
    case updated(DevicePublishedList)
}

// MARK: - Device POST /v1/sync

package enum DeviceNuxItemKind: String, Codable, Equatable, Sendable {
    case word
    case start
    case opened
    case saved
    case note
    case send
    case ending
}

/// One monotonically numbered item in `POST /v1/sync`.
package enum DeviceSyncItem: Equatable, Sendable {
    case event(
        n: Int64,
        name: String,
        at: String,
        properties: [String: DeviceJSONValue],
        edgeSent: Bool
    )
    case set(
        n: Int64,
        set: [String: DeviceJSONValue],
        setOnce: [String: DeviceJSONValue]
    )
    case identify(n: Int64, id: String)
    case reset(n: Int64, id: String)
    case nux(
        n: Int64,
        kind: DeviceNuxItemKind,
        experience: String?,
        plan: String?,
        saidHex: String
    )

    package var number: Int64 {
        switch self {
        case .event(let n, _, _, _, _),
             .set(let n, _, _),
             .identify(let n, _),
             .reset(let n, _),
             .nux(let n, _, _, _, _):
            return n
        }
    }
}

extension DeviceSyncItem: Codable {
    private enum CodingKeys: String, CodingKey {
        case n, kind, name, at, properties, edgeSent = "edge_sent"
        case set, setOnce = "set_once"
        case id, experience, plan, said
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .event(let n, let name, let at, let properties, let edgeSent):
            try container.encode(n, forKey: .n)
            try container.encode("event", forKey: .kind)
            try container.encode(name, forKey: .name)
            try container.encode(at, forKey: .at)
            if !properties.isEmpty {
                try container.encode(properties, forKey: .properties)
            }
            if edgeSent {
                try container.encode(true, forKey: .edgeSent)
            }
        case .set(let n, let set, let setOnce):
            try container.encode(n, forKey: .n)
            try container.encode("set", forKey: .kind)
            if !set.isEmpty {
                try container.encode(set, forKey: .set)
            }
            if !setOnce.isEmpty {
                try container.encode(setOnce, forKey: .setOnce)
            }
        case .identify(let n, let id):
            try container.encode(n, forKey: .n)
            try container.encode("identify", forKey: .kind)
            try container.encode(id, forKey: .id)
        case .reset(let n, let id):
            try container.encode(n, forKey: .n)
            try container.encode("reset", forKey: .kind)
            try container.encode(id, forKey: .id)
        case .nux(let n, let kind, let experience, let plan, let saidHex):
            try container.encode(n, forKey: .n)
            try container.encode(kind.rawValue, forKey: .kind)
            if let experience {
                try container.encode(experience, forKey: .experience)
            }
            if let plan {
                try container.encode(plan, forKey: .plan)
            }
            try container.encode(saidHex, forKey: .said)
        }
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let n = try container.decode(Int64.self, forKey: .n)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "event":
            let name = try container.decode(String.self, forKey: .name)
            let at = try container.decode(String.self, forKey: .at)
            let properties = try container.decodeIfPresent([String: DeviceJSONValue].self, forKey: .properties) ?? [:]
            let edgeSent = try container.decodeIfPresent(Bool.self, forKey: .edgeSent) ?? false
            self = .event(n: n, name: name, at: at, properties: properties, edgeSent: edgeSent)
        case "set":
            let set = try container.decodeIfPresent([String: DeviceJSONValue].self, forKey: .set) ?? [:]
            let setOnce = try container.decodeIfPresent([String: DeviceJSONValue].self, forKey: .setOnce) ?? [:]
            self = .set(n: n, set: set, setOnce: setOnce)
        case "identify":
            let id = try container.decode(String.self, forKey: .id)
            self = .identify(n: n, id: id)
        case "reset":
            let id = try container.decode(String.self, forKey: .id)
            self = .reset(n: n, id: id)
        default:
            guard let nuxKind = DeviceNuxItemKind(rawValue: kind) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .kind,
                    in: container,
                    debugDescription: "Unknown DeviceSyncItem kind: \(kind)"
                )
            }
            let experience = try container.decodeIfPresent(String.self, forKey: .experience)
            let plan = try container.decodeIfPresent(String.self, forKey: .plan)
            let said = try container.decode(String.self, forKey: .said)
            self = .nux(n: n, kind: nuxKind, experience: experience, plan: plan, saidHex: said)
        }
    }
}

package struct DeviceHeldCopy: Codable, Equatable, Sendable {
    package let experience: String
    package let id: UInt64
    package let generation: UInt32

    package init(experience: String, id: UInt64, generation: UInt32) {
        self.experience = experience
        self.id = id
        self.generation = generation
    }
}

package struct DeviceSyncPerson: Codable, Equatable, Sendable {
    package let id: String

    package init(id: String) {
        self.id = id
    }
}

package struct DeviceSyncRequest: Encodable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let person: DeviceSyncPerson
    package let items: [DeviceSyncItem]
    package let open: Bool
    package let have: [DeviceHeldCopy]
    package let published: String?
    package let facts: Int64?
    package let revision: Int64?

    package init(
        key: String,
        install: String,
        person: DeviceSyncPerson,
        items: [DeviceSyncItem],
        open: Bool,
        have: [DeviceHeldCopy] = [],
        published: String? = nil,
        facts: Int64? = nil,
        revision: Int64? = nil
    ) {
        self.key = key
        self.install = install
        self.person = person
        self.items = items
        self.open = open
        self.have = have
        self.published = published
        self.facts = facts
        self.revision = revision
    }
}

package struct DeviceSyncRecord: Codable, Equatable, Sendable {
    package let experience: String
    package let id: UInt64
    package let generation: UInt32
    package let alive: Bool
    package let copy: String?

    package init(experience: String, id: UInt64, generation: UInt32, alive: Bool, copy: String? = nil) {
        self.experience = experience
        self.id = id
        self.generation = generation
        self.alive = alive
        self.copy = copy
    }
}

package struct DeviceFactProperty: Codable, Equatable, Sendable {
    package let value: DeviceJSONValue
    package let changed: String
}

package struct DeviceFactAccess: Codable, Equatable, Sendable {
    package let ends: String?
    package let changed: String
    package let balance: Int64?
    package let unlimited: Bool?
    package let stale: String?
}

package struct DeviceFactAssignment: Codable, Equatable, Sendable {
    package let variant: String
    package let changed: String
}

package struct DeviceFacts: Codable, Equatable, Sendable {
    package let revision: Int64
    package let properties: [String: DeviceFactProperty]
    package let access: [String: DeviceFactAccess]
    package let assignments: [String: DeviceFactAssignment]
}

package struct DeviceSyncResponse: Decodable, Equatable, Sendable {
    package let taken: Int64
    package let now: String
    package let id: String
    package let heard: String?
    package let revision: Int64
    package let records: [DeviceSyncRecord]?
    package let published: DevicePublishedList?
    package let facts: DeviceFacts?
    package let home: String?
}

// MARK: - Device GET /v1/wait

package struct DeviceWaitResponse: Decodable, Equatable, Sendable {
    package let changed: Bool
}

// MARK: - Device POST /v1/purchase

package enum DevicePurchaseReason: String, Codable, Equatable, Sendable {
    case purchase
    case restore
    case sync
}

package struct DeviceApplePurchaseRequest: Encodable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let type: String = "appstore"
    package let transactionJwt: String
    package let reason: DevicePurchaseReason
    package let facts: Int64?

    package init(
        key: String,
        install: String,
        transactionJwt: String,
        reason: DevicePurchaseReason,
        facts: Int64? = nil
    ) {
        self.key = key
        self.install = install
        self.transactionJwt = transactionJwt
        self.reason = reason
        self.facts = facts
    }

    private enum CodingKeys: String, CodingKey {
        case key, install, type
        case transactionJwt = "transaction_jwt"
        case reason, facts
    }
}

package struct DevicePurchaseResponse: Decodable, Equatable, Sendable {
    package let now: String
    package let facts: DeviceFacts?
}

// MARK: - Device POST /v1/spend

package struct DeviceSpendRequest: Encodable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let feature: String
    package let amount: Int64
    package let operation: String
    package let facts: Int64?

    package init(
        key: String,
        install: String,
        feature: String,
        amount: Int64,
        operation: String,
        facts: Int64? = nil
    ) {
        self.key = key
        self.install = install
        self.feature = feature
        self.amount = amount
        self.operation = operation
        self.facts = facts
    }
}

package struct DeviceSpendResponse: Decodable, Equatable, Sendable {
    package let now: String
    package let operation: String
    package let feature: String
    package let amount: Int64
    package let spent: Bool
    package let reason: String?
    package let balance: Int64
    package let unlimited: Bool
    package let facts: DeviceFacts?
}

// MARK: - Device POST /v1/call

package struct DeviceCallId: Codable, Equatable, Sendable {
    package let record: UInt64
    package let generation: UInt64
    package let counter: UInt64

    package init(record: UInt64, generation: UInt64, counter: UInt64) {
        self.record = record
        self.generation = generation
        self.counter = counter
    }
}

package struct DeviceCallRequest: Encodable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let experience: String
    package let call: DeviceCallId
    package let send: String
    package let arguments: [String: DeviceJSONValue]

    package init(
        key: String,
        install: String,
        experience: String,
        call: DeviceCallId,
        send: String,
        arguments: [String: DeviceJSONValue]
    ) {
        self.key = key
        self.install = install
        self.experience = experience
        self.call = call
        self.send = send
        self.arguments = arguments
    }
}

package struct DeviceCallResponse: Equatable, Sendable {
    package let now: String
    package let askedHex: String
    package let pending: Bool

    package init(now: String, askedHex: String, pending: Bool) {
        self.now = now
        self.askedHex = askedHex
        self.pending = pending
    }
}

// MARK: - Errors

package enum DevicePlaneError: Error, Equatable, Sendable {
    case unauthorized(String)
    case badRequest(String)
    case conflict(String, taken: Int64?)
    case gone(String)
    case moved(region: String, home: URL)
    case rateLimited(retryAfter: TimeInterval?)
    case unavailable(status: Int, message: String)
    case invalidResponse(String)
    case transport(String)
}
