import Foundation

// MARK: - Endpoints

package enum DeviceEndpoints {
    package static let production = URL(string: "https://sdk.nuxie.ai")!
    package static let staging = URL(string: "https://sdk.nuxie.dev")!

    /// Validates a server-supplied `home` origin URL.
    package static func validatedOrigin(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              let url = components.url else {
            return nil
        }
        return url
    }
}

// MARK: - RFC 3339 Timestamp Formatting & Parsing

/// Thread-safe, microsecond-precision RFC 3339 formatter and parser matching
/// `apps/nuxie-device` (`clock::rfc3339`) and `apps/nuxie-device-edge`.
package enum DeviceTimestamp {
    /// Formats `date` as UTC RFC 3339 with microsecond precision (`YYYY-MM-DDTHH:MM:SS.ffffffZ`).
    package static func format(_ date: Date) -> String {
        let interval = date.timeIntervalSince1970
        var wholeSeconds = Int64(floor(interval))
        var micros = Int(llround((interval - Double(wholeSeconds)) * 1_000_000.0))
        if micros >= 1_000_000 {
            wholeSeconds += 1
            micros -= 1_000_000
        } else if micros < 0 {
            wholeSeconds -= 1
            micros += 1_000_000
        }
        var rawTime = time_t(wholeSeconds)
        var utc = tm()
        gmtime_r(&rawTime, &utc)
        let year = Int(utc.tm_year) + 1900
        let month = Int(utc.tm_mon) + 1
        let day = Int(utc.tm_mday)
        let hour = Int(utc.tm_hour)
        let minute = Int(utc.tm_min)
        let second = Int(utc.tm_sec)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%06dZ",
            year, month, day, hour, minute, second, micros
        )
    }

    /// Parses an RFC 3339 timestamp with 0-9 fractional digits and `Z` or `±HH:MM` offset.
    package static func parse(_ raw: String) -> Date? {
        let bytes = Array(raw.utf8)
        // Minimum: "YYYY-MM-DDTHH:MM:SSZ" (20 bytes)
        guard bytes.count >= 20 else { return nil }
        guard bytes[4] == UInt8(ascii: "-"),
              bytes[7] == UInt8(ascii: "-"),
              (bytes[10] == UInt8(ascii: "T") || bytes[10] == UInt8(ascii: "t") || bytes[10] == UInt8(ascii: " ")),
              bytes[13] == UInt8(ascii: ":"),
              bytes[16] == UInt8(ascii: ":") else {
            return nil
        }

        guard let year = parseDigits(bytes, start: 0, count: 4),
              let month = parseDigits(bytes, start: 5, count: 2),
              let day = parseDigits(bytes, start: 8, count: 2),
              let hour = parseDigits(bytes, start: 11, count: 2),
              let minute = parseDigits(bytes, start: 14, count: 2),
              let second = parseDigits(bytes, start: 17, count: 2) else {
            return nil
        }

        guard (1...12).contains(month),
              (1...31).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second),
              day <= daysInMonth(year: year, month: month) else {
            return nil
        }

        var index = 19
        var fractionalSeconds: Double = 0
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            let fracStart = index
            var fracValue: UInt64 = 0
            var fracDigits = 0
            while index < bytes.count, isDigit(bytes[index]) {
                if fracDigits < 9 {
                    fracValue = fracValue * 10 + UInt64(bytes[index] - UInt8(ascii: "0"))
                }
                fracDigits += 1
                index += 1
            }
            guard index > fracStart, fracDigits <= 9 else { return nil }
            let scale = pow(10.0, Double(fracDigits))
            fractionalSeconds = Double(fracValue) / scale
        }

        guard index < bytes.count else { return nil }
        let offsetSeconds: Int64
        let tzByte = bytes[index]
        if tzByte == UInt8(ascii: "Z") || tzByte == UInt8(ascii: "z") {
            guard index + 1 == bytes.count else { return nil }
            offsetSeconds = 0
        } else if tzByte == UInt8(ascii: "+") || tzByte == UInt8(ascii: "-") {
            guard index + 6 == bytes.count,
                  bytes[index + 3] == UInt8(ascii: ":"),
                  let tzHour = parseDigits(bytes, start: index + 1, count: 2),
                  let tzMinute = parseDigits(bytes, start: index + 4, count: 2),
                  (0...23).contains(tzHour),
                  (0...59).contains(tzMinute) else {
                return nil
            }
            let sign: Int64 = tzByte == UInt8(ascii: "+") ? 1 : -1
            offsetSeconds = sign * Int64(tzHour * 3600 + tzMinute * 60)
        } else {
            return nil
        }

        let days = daysSinceUnixEpoch(year: year, month: month, day: day)
        let wholeSeconds = days * 86_400 + Int64(hour * 3600 + minute * 60 + second) - offsetSeconds
        return Date(timeIntervalSince1970: Double(wholeSeconds) + fractionalSeconds)
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }

    private static func parseDigits(_ bytes: [UInt8], start: Int, count: Int) -> Int? {
        var value = 0
        for i in start..<(start + count) {
            let b = bytes[i]
            guard isDigit(b) else { return nil }
            value = value * 10 + Int(b - UInt8(ascii: "0"))
        }
        return value
    }

    private static func isLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return isLeapYear(year) ? 29 : 28
        default: return 0
        }
    }

    /// Howard Hinnant's civil-from-days inverse algorithm (exact Gregorian days since 1970-01-01).
    private static func daysSinceUnixEpoch(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(year - (month <= 2 ? 1 : 0))
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}

// MARK: - Hex Encoding / Decoding

package enum DeviceHex {
    private static let table: [UInt8] = Array("0123456789abcdef".utf8)

    package static func encode(_ data: Data) -> String {
        var out = [UInt8]()
        out.reserveCapacity(data.count * 2)
        for byte in data {
            out.append(table[Int(byte >> 4)])
            out.append(table[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    package static func decode(_ text: String) -> Data? {
        let bytes = Array(text.utf8)
        guard bytes.count.isMultiple(of: 2) else { return nil }
        var out = Data(capacity: bytes.count / 2)
        var i = 0
        while i < bytes.count {
            guard let hi = nibble(bytes[i]), let lo = nibble(bytes[i + 1]) else {
                return nil
            }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"):
            return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"):
            return byte - UInt8(ascii: "A") + 10
        default:
            return nil
        }
    }
}

// MARK: - Shared JSON Coding

package enum DeviceJSONCodec {
    package static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(DeviceTimestamp.format(date))
        }
        return encoder
    }

    package static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = DeviceTimestamp.parse(raw) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid RFC 3339 timestamp: \(raw)"
                )
            }
            return date
        }
        return decoder
    }
}

// MARK: - Sync Request Models (`POST /v1/sync`)

package struct DeviceSyncPerson: Codable, Equatable, Sendable {
    package let id: String

    package init(id: String) {
        self.id = id
    }
}

package struct DeviceHeldCopy: Codable, Equatable, Sendable {
    package let experience: String
    package let id: UInt64
    package let generation: UInt32
    package let entry: UInt32?

    package init(experience: String, id: UInt64, generation: UInt32, entry: UInt32? = nil) {
        self.experience = experience
        self.id = id
        self.generation = generation
        self.entry = entry
    }
}

package enum DeviceNuxSaidKind: String, Codable, Equatable, Sendable {
    case word
    case start
    case opened
    case saved
    case note
    case send
    case ending
}

package enum DeviceSyncItemPayload: Equatable, Sendable {
    case event(name: String, at: Date, properties: [String: AnyCodable], edgeSent: Bool)
    case set(set: [String: AnyCodable], setOnce: [String: AnyCodable])
    case identify(id: String)
    case reset(id: String)
    case nux(kind: DeviceNuxSaidKind, experience: String?, plan: String?, said: Data)

    package var kindName: String {
        switch self {
        case .event: return "event"
        case .set: return "set"
        case .identify: return "identify"
        case .reset: return "reset"
        case .nux(let kind, _, _, _): return kind.rawValue
        }
    }
}

package struct DeviceSyncItem: Codable, Equatable, Sendable {
    package let n: Int64
    package let payload: DeviceSyncItemPayload

    package init(n: Int64, payload: DeviceSyncItemPayload) {
        self.n = n
        self.payload = payload
    }

    private enum CodingKeys: String, CodingKey {
        case n
        case kind
        case name
        case at
        case properties
        case edgeSent = "edge_sent"
        case set
        case setOnce = "set_once"
        case id
        case experience
        case plan
        case said
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(n, forKey: .n)
        switch payload {
        case .event(let name, let at, let properties, let edgeSent):
            try container.encode("event", forKey: .kind)
            try container.encode(name, forKey: .name)
            try container.encode(DeviceTimestamp.format(at), forKey: .at)
            try container.encode(properties, forKey: .properties)
            if edgeSent {
                try container.encode(true, forKey: .edgeSent)
            }
        case .set(let set, let setOnce):
            try container.encode("set", forKey: .kind)
            if !set.isEmpty {
                try container.encode(set, forKey: .set)
            }
            if !setOnce.isEmpty {
                try container.encode(setOnce, forKey: .setOnce)
            }
        case .identify(let id):
            try container.encode("identify", forKey: .kind)
            try container.encode(id, forKey: .id)
        case .reset(let id):
            try container.encode("reset", forKey: .kind)
            try container.encode(id, forKey: .id)
        case .nux(let kind, let experience, let plan, let said):
            try container.encode(kind.rawValue, forKey: .kind)
            if let experience {
                try container.encode(experience, forKey: .experience)
            }
            if let plan {
                try container.encode(plan, forKey: .plan)
            }
            try container.encode(DeviceHex.encode(said), forKey: .said)
        }
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let n = try container.decode(Int64.self, forKey: .n)
        let kind = try container.decode(String.self, forKey: .kind)
        let payload: DeviceSyncItemPayload
        switch kind {
        case "event":
            let name = try container.decode(String.self, forKey: .name)
            let rawAt = try container.decode(String.self, forKey: .at)
            guard let at = DeviceTimestamp.parse(rawAt) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .at,
                    in: container,
                    debugDescription: "Invalid RFC 3339 timestamp for event item"
                )
            }
            let properties = try container.decodeIfPresent([String: AnyCodable].self, forKey: .properties) ?? [:]
            let edgeSent = try container.decodeIfPresent(Bool.self, forKey: .edgeSent) ?? false
            payload = .event(name: name, at: at, properties: properties, edgeSent: edgeSent)
        case "set":
            let set = try container.decodeIfPresent([String: AnyCodable].self, forKey: .set) ?? [:]
            let setOnce = try container.decodeIfPresent([String: AnyCodable].self, forKey: .setOnce) ?? [:]
            payload = .set(set: set, setOnce: setOnce)
        case "identify":
            let id = try container.decode(String.self, forKey: .id)
            payload = .identify(id: id)
        case "reset":
            let id = try container.decode(String.self, forKey: .id)
            payload = .reset(id: id)
        default:
            guard let nuxKind = DeviceNuxSaidKind(rawValue: kind) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .kind,
                    in: container,
                    debugDescription: "Unknown sync item kind: \(kind)"
                )
            }
            let experience = try container.decodeIfPresent(String.self, forKey: .experience)
            let plan = try container.decodeIfPresent(String.self, forKey: .plan)
            let saidHex = try container.decode(String.self, forKey: .said)
            guard let said = DeviceHex.decode(saidHex) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .said,
                    in: container,
                    debugDescription: "Invalid hex in Nux said payload"
                )
            }
            payload = .nux(kind: nuxKind, experience: experience, plan: plan, said: said)
        }
        self.n = n
        self.payload = payload
    }
}

package struct DeviceSyncRequest: Codable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let person: DeviceSyncPerson
    package let items: [DeviceSyncItem]
    package let open: Bool
    package let have: [DeviceHeldCopy]?
    package let published: String?
    package let facts: Int64?
    package let revision: Int64?

    package init(
        key: String,
        install: UUID,
        personId: String,
        items: [DeviceSyncItem],
        open: Bool,
        have: [DeviceHeldCopy] = [],
        published: String? = nil,
        facts: Int64? = nil,
        revision: Int64? = nil
    ) {
        self.key = key
        self.install = install.uuidString.lowercased()
        self.person = DeviceSyncPerson(id: personId)
        self.items = items
        self.open = open
        self.have = have.isEmpty ? nil : have
        self.published = published
        self.facts = facts
        self.revision = revision
    }
}

// MARK: - Sync Response Models

package struct DeviceSyncRecord: Codable, Equatable, Sendable {
    package let experience: String
    package let id: UInt64
    package let generation: UInt32
    package let alive: Bool
    /// Hex-encoded `nux_conversation::Copy`, present when the server offered a copy.
    package let copy: String?

    package init(experience: String, id: UInt64, generation: UInt32, alive: Bool, copy: String? = nil) {
        self.experience = experience
        self.id = id
        self.generation = generation
        self.alive = alive
        self.copy = copy
    }

    package var copyData: Data? {
        copy.flatMap(DeviceHex.decode)
    }
}

package struct DevicePublishedFile: Codable, Equatable, Sendable {
    package let key: String
    package let sha256: String
    package let sizeBytes: Int

    package init(key: String, sha256: String, sizeBytes: Int) {
        self.key = key
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
    }
}

package struct DevicePublishedAsset: Codable, Equatable, Sendable {
    package let path: String
    package let kind: String
    package let key: String
    package let sha256: String
    package let sizeBytes: Int
    package let contentType: String

    package init(
        path: String,
        kind: String,
        key: String,
        sha256: String,
        sizeBytes: Int,
        contentType: String
    ) {
        self.path = path
        self.kind = kind
        self.key = key
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.contentType = contentType
    }
}

/// Manifest inside `published.experiences[].manifest` (`nuxie.nux-publication.v1`).
/// Supports both the minimal `nux build` manifest (`schema`, `plan`, `views`, `assets`)
/// and manifests carrying optional publication identity fields.
package struct DevicePublishedManifest: Codable, Equatable, Sendable {
    package static let supportedSchema = "nuxie.nux-publication.v1"

    package let schema: String
    package let plan: DevicePublishedFile
    package let views: DevicePublishedFile
    package let assets: [DevicePublishedAsset]
    package let experienceId: String?
    package let experienceVersionId: String?
    package let versionNumber: Int?
    package let environment: String?
    package let appPlatformId: String?
    package let buildId: String?

    package init(
        schema: String = DevicePublishedManifest.supportedSchema,
        plan: DevicePublishedFile,
        views: DevicePublishedFile,
        assets: [DevicePublishedAsset] = [],
        experienceId: String? = nil,
        experienceVersionId: String? = nil,
        versionNumber: Int? = nil,
        environment: String? = nil,
        appPlatformId: String? = nil,
        buildId: String? = nil
    ) {
        self.schema = schema
        self.plan = plan
        self.views = views
        self.assets = assets
        self.experienceId = experienceId
        self.experienceVersionId = experienceVersionId
        self.versionNumber = versionNumber
        self.environment = environment
        self.appPlatformId = appPlatformId
        self.buildId = buildId
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case plan
        case views
        case assets
        case experienceId
        case experienceVersionId
        case versionNumber
        case environment
        case appPlatformId
        case buildId
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try container.decode(String.self, forKey: .schema)
        guard schema == Self.supportedSchema else {
            throw DecodingError.dataCorruptedError(
                forKey: .schema,
                in: container,
                debugDescription: "Unsupported publication manifest schema: \(schema)"
            )
        }
        self.schema = schema
        self.plan = try container.decode(DevicePublishedFile.self, forKey: .plan)
        self.views = try container.decode(DevicePublishedFile.self, forKey: .views)
        self.assets = try container.decodeIfPresent([DevicePublishedAsset].self, forKey: .assets) ?? []
        self.experienceId = try container.decodeIfPresent(String.self, forKey: .experienceId)
        self.experienceVersionId = try container.decodeIfPresent(String.self, forKey: .experienceVersionId)
        self.versionNumber = try container.decodeIfPresent(Int.self, forKey: .versionNumber)
        self.environment = try container.decodeIfPresent(String.self, forKey: .environment)
        self.appPlatformId = try container.decodeIfPresent(String.self, forKey: .appPlatformId)
        self.buildId = try container.decodeIfPresent(String.self, forKey: .buildId)
    }
}

/// One entry in `published.experiences`: `{ "experience": ..., "version": ..., "manifest": { ... } }`.
package struct DevicePublishedExperience: Codable, Equatable, Sendable {
    package let experience: String
    package let version: String
    package let manifest: DevicePublishedManifest

    package init(experience: String, version: String, manifest: DevicePublishedManifest) {
        self.experience = experience
        self.version = version
        self.manifest = manifest
    }

    private enum CodingKeys: String, CodingKey {
        case experience
        case version
        case manifest
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let experience = try container.decode(String.self, forKey: .experience)
        guard !experience.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .experience,
                in: container,
                debugDescription: "Published experience id must not be empty"
            )
        }
        let version = try container.decode(String.self, forKey: .version)
        guard !version.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .version,
                in: container,
                debugDescription: "Published version id must not be empty"
            )
        }
        let manifest = try container.decode(DevicePublishedManifest.self, forKey: .manifest)
        self.experience = experience
        self.version = version
        self.manifest = manifest
    }
}

package struct DevicePublished: Codable, Equatable, Sendable {
    package let tag: String
    package let experiences: [DevicePublishedExperience]
    package let countedEvents: [String]
    package let assetBaseUrl: String?

    package init(
        tag: String,
        experiences: [DevicePublishedExperience],
        countedEvents: [String] = [],
        assetBaseUrl: String? = nil
    ) {
        self.tag = tag
        self.experiences = experiences
        self.countedEvents = countedEvents
        self.assetBaseUrl = assetBaseUrl
    }

    private enum CodingKeys: String, CodingKey {
        case tag
        case experiences
        case countedEvents = "counted_events"
        case assetBaseUrl = "asset_base_url"
    }

    private struct LossyExperienceEntry: Decodable {
        let result: Result<DevicePublishedExperience, Error>

        init(from decoder: Decoder) {
            result = Result { try DevicePublishedExperience(from: decoder) }
        }
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.tag = try container.decode(String.self, forKey: .tag)
        let rawEntries = try container.decode([LossyExperienceEntry].self, forKey: .experiences)
        self.experiences = rawEntries.enumerated().compactMap { index, entry in
            switch entry.result {
            case .success(let value):
                return value
            case .failure(let error):
                LogWarning("DevicePublished dropped unreadable experience at index \(index, privacy: .publicValue): \(error)")
                return nil
            }
        }
        self.countedEvents = try container.decodeIfPresent([String].self, forKey: .countedEvents) ?? []
        let rawAssetBase = try container.decodeIfPresent(String.self, forKey: .assetBaseUrl)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.assetBaseUrl = (rawAssetBase?.isEmpty == false) ? rawAssetBase : nil
    }
}

package struct DeviceFactProperty: Codable, Equatable, Sendable {
    package let value: AnyCodable
    package let changed: Date

    package init(value: AnyCodable, changed: Date) {
        self.value = value
        self.changed = changed
    }
}

package struct DeviceFactAccess: Codable, Equatable, Sendable {
    /// When access ends; `nil` means permanent/forever access.
    package let ends: Date?
    package let changed: Date
    /// Metered feature balance (present for metered/creditSystem features, `nil` for boolean features).
    package let balance: Int64?
    /// Whether an unlimited metered source grants this feature (`nil` for boolean features).
    package let unlimited: Bool?
    /// Next moment time alone changes a metered balance (`nil` when none or boolean feature).
    package let stale: Date?

    package var isMetered: Bool {
        balance != nil || unlimited != nil
    }

    package init(
        ends: Date?,
        changed: Date,
        balance: Int64? = nil,
        unlimited: Bool? = nil,
        stale: Date? = nil
    ) {
        self.ends = ends
        self.changed = changed
        self.balance = balance
        self.unlimited = unlimited
        self.stale = stale
    }
}

package struct DeviceFactAssignment: Codable, Equatable, Sendable {
    package let variant: String
    package let isHoldout: Bool
    package let changed: Date

    package init(variant: String, isHoldout: Bool = false, changed: Date) {
        self.variant = variant
        self.isHoldout = isHoldout
        self.changed = changed
    }

    private enum CodingKeys: String, CodingKey {
        case variant
        case isHoldout = "is_holdout"
        case changed
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.variant = try container.decode(String.self, forKey: .variant)
        self.isHoldout = try container.decodeIfPresent(Bool.self, forKey: .isHoldout) ?? false
        self.changed = try container.decode(Date.self, forKey: .changed)
    }
}

package struct DeviceFacts: Codable, Equatable, Sendable {
    package let revision: Int64
    package let properties: [String: DeviceFactProperty]
    package let access: [String: DeviceFactAccess]
    package let assignments: [String: DeviceFactAssignment]

    package init(
        revision: Int64,
        properties: [String: DeviceFactProperty] = [:],
        access: [String: DeviceFactAccess] = [:],
        assignments: [String: DeviceFactAssignment] = [:]
    ) {
        self.revision = revision
        self.properties = properties
        self.access = access
        self.assignments = assignments
    }

    private enum CodingKeys: String, CodingKey {
        case revision
        case properties
        case access
        case assignments
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.revision = try container.decode(Int64.self, forKey: .revision)
        self.properties = try container.decodeIfPresent([String: DeviceFactProperty].self, forKey: .properties) ?? [:]
        self.access = try container.decodeIfPresent([String: DeviceFactAccess].self, forKey: .access) ?? [:]
        self.assignments = try container.decodeIfPresent([String: DeviceFactAssignment].self, forKey: .assignments) ?? [:]
    }
}

package struct DevicePlanAnswer: Codable, Equatable, Sendable {
    /// SHA-256 of the plan this answer was computed against.
    package let plan: String
    /// Hex-encoded `nux_conversation::Answer` bytes for `nux_machine_answer`.
    package let answer: String

    package init(plan: String, answer: String) {
        self.plan = plan
        self.answer = answer
    }

    package var answerData: Data? {
        DeviceHex.decode(answer)
    }
}

package struct DeviceSyncResponse: Codable, Equatable, Sendable {
    package let taken: Int64
    package let now: Date
    package let id: String
    package let heard: Date?
    package let revision: Int64
    /// `nil` when omitted by the `still_open` shortcut (caller must preserve cached records).
    package let records: [DeviceSyncRecord]?
    /// Map of Experience ID to plan-qualified hex-encoded `nux_conversation::Answer`.
    /// `nil` when omitted by the `still_open` shortcut (caller must preserve cached answers).
    package let answers: [String: DevicePlanAnswer]?
    /// Present only when the client's `published` tag differed.
    package let published: DevicePublished?
    /// Present only when the client's `facts` revision differed.
    package let facts: DeviceFacts?
    /// Sticky home origin returned when `NUXIE_DEVICE_HOME` is configured.
    package let home: String?
    /// Public CDN base URL for published Nux blobs, present on every sync (including `still_open`) when configured.
    package let assetBaseUrl: String?

    private enum CodingKeys: String, CodingKey {
        case taken
        case now
        case id
        case heard
        case revision
        case records
        case answers
        case published
        case facts
        case home
        case assetBaseUrl = "asset_base_url"
    }

    package init(
        taken: Int64,
        now: Date,
        id: String,
        heard: Date?,
        revision: Int64,
        records: [DeviceSyncRecord]? = nil,
        answers: [String: DevicePlanAnswer]? = nil,
        published: DevicePublished? = nil,
        facts: DeviceFacts? = nil,
        home: String? = nil,
        assetBaseUrl: String? = nil
    ) {
        self.taken = taken
        self.now = now
        self.id = id
        self.heard = heard
        self.revision = revision
        self.records = records
        self.answers = answers
        self.published = published
        self.facts = facts
        self.home = home
        self.assetBaseUrl = assetBaseUrl
    }

    package var homeURL: URL? {
        home.flatMap(DeviceEndpoints.validatedOrigin)
    }

    package var assetBaseURL: URL? {
        assetBaseUrl.flatMap(DeviceEndpoints.validatedOrigin)
    }

    /// Returns decoded `Answer` bytes only when the server answer matches `planSha256`.
    package func answerData(for experience: String, planSha256: String) -> Data? {
        guard let entry = answers?[experience], entry.plan == planSha256 else {
            return nil
        }
        return entry.answerData
    }
}

// MARK: - Purchase Models (`POST /v1/purchase`)

package enum DevicePurchaseReason: String, Codable, Equatable, Sendable {
    case purchase
    case restore
    case sync
}

package struct DevicePurchaseRequest: Codable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let type: String
    package let transactionJwt: String
    package let reason: DevicePurchaseReason
    package let facts: Int64?

    package init(
        key: String,
        install: UUID,
        transactionJwt: String,
        reason: DevicePurchaseReason,
        facts: Int64? = nil
    ) {
        self.key = key
        self.install = install.uuidString.lowercased()
        self.type = "appstore"
        self.transactionJwt = transactionJwt
        self.reason = reason
        self.facts = facts
    }

    private enum CodingKeys: String, CodingKey {
        case key
        case install
        case type
        case transactionJwt = "transaction_jwt"
        case reason
        case facts
    }
}

package struct DevicePurchaseResponse: Codable, Equatable, Sendable {
    package let now: Date
    package let facts: DeviceFacts?

    package init(now: Date, facts: DeviceFacts? = nil) {
        self.now = now
        self.facts = facts
    }
}

// MARK: - Spend Models (`POST /v1/spend`)

package struct DeviceSpendRequest: Codable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let feature: String
    package let amount: Int64
    package let operation: String
    package let facts: Int64?

    package init(
        key: String,
        install: UUID,
        feature: String,
        amount: Int64,
        operation: String,
        facts: Int64? = nil
    ) {
        self.key = key
        self.install = install.uuidString.lowercased()
        self.feature = feature
        self.amount = amount
        self.operation = operation
        self.facts = facts
    }
}

package struct DeviceSpendResponse: Codable, Equatable, Sendable {
    package let now: Date
    package let operation: String
    package let feature: String
    package let amount: Int64
    package let spent: Bool
    package let reason: String?
    package let balance: Int64
    package let unlimited: Bool
    package let facts: DeviceFacts?

    package init(
        now: Date,
        operation: String,
        feature: String,
        amount: Int64,
        spent: Bool,
        reason: String? = nil,
        balance: Int64,
        unlimited: Bool,
        facts: DeviceFacts? = nil
    ) {
        self.now = now
        self.operation = operation
        self.feature = feature
        self.amount = amount
        self.spent = spent
        self.reason = reason
        self.balance = balance
        self.unlimited = unlimited
        self.facts = facts
    }
}

// MARK: - Call Models (`POST /v1/call`)

package struct DeviceCallId: Codable, Equatable, Sendable {
    package let record: UInt64
    package let generation: UInt32
    package let counter: UInt64

    package init(record: UInt64, generation: UInt32, counter: UInt64) {
        self.record = record
        self.generation = generation
        self.counter = counter
    }
}

package struct DeviceCallRequest: Codable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let experience: String
    package let call: DeviceCallId
    package let send: String
    package let arguments: [String: AnyCodable]

    package init(
        key: String,
        install: UUID,
        experience: String,
        call: DeviceCallId,
        send: String,
        arguments: [String: AnyCodable] = [:]
    ) {
        self.key = key
        self.install = install.uuidString.lowercased()
        self.experience = experience
        self.call = call
        self.send = send
        self.arguments = arguments
    }
}

package struct DeviceCallResponse: Equatable, Sendable {
    package let now: Date
    /// Hex-encoded `nux_conversation::Asked`.
    package let asked: String
    /// HTTP status code (`200` settled/offline or `202` still running).
    package let statusCode: Int
    package let retryAfter: TimeInterval?

    package var isRunning: Bool {
        statusCode == 202
    }

    package var askedData: Data? {
        DeviceHex.decode(asked)
    }

    package init(now: Date, asked: String, statusCode: Int, retryAfter: TimeInterval? = nil) {
        self.now = now
        self.asked = asked
        self.statusCode = statusCode
        self.retryAfter = retryAfter
    }
}

// MARK: - Wait Models (`GET /v1/wait`)

package struct DeviceWaitResponse: Codable, Equatable, Sendable {
    package let changed: Bool

    package init(changed: Bool) {
        self.changed = changed
    }
}

// MARK: - Edge Events Models (`POST /v1/events`)

package struct DeviceEdgeEvent: Codable, Equatable, Sendable {
    package let id: String
    package let event: String
    package let distinctId: String
    package let at: Date
    package let properties: [String: AnyCodable]
    package let value: Double?
    package let entityId: String?

    package init(
        id: String,
        event: String,
        distinctId: String,
        at: Date,
        properties: [String: AnyCodable] = [:],
        value: Double? = nil,
        entityId: String? = nil
    ) {
        self.id = id
        self.event = event
        self.distinctId = distinctId
        self.at = at
        self.properties = properties
        self.value = value
        self.entityId = entityId
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case event
        case distinctId = "distinct_id"
        case at
        case properties
        case value
        case entityId = "entity_id"
    }
}

package struct DeviceEventsBatchRequest: Codable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let events: [DeviceEdgeEvent]

    package init(key: String, install: UUID, events: [DeviceEdgeEvent]) {
        self.key = key
        self.install = install.uuidString.lowercased()
        self.events = events
    }
}

package struct DeviceEventsBatchResponse: Codable, Equatable, Sendable {
    package let accepted: Int
    package let now: Date

    package init(accepted: Int, now: Date) {
        self.accepted = accepted
        self.now = now
    }
}

// MARK: - Edge Published Result (`GET /v1/published`)

package enum DevicePublishedFetchResult: Equatable, Sendable {
    case modified(DevicePublished, etag: String?)
    case notModified(etag: String?)
}
