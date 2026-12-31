import Foundation

// MARK: - Endpoints

package enum SyncEndpoints {
    package static let production = URL(string: "https://sdk.nuxie.ai")!
    package static let staging = URL(string: "https://sdk.nuxie.dev")!

    /// Validates that an untrusted origin URL (e.g. `home` from `421` or `asset_base_url`)
    /// is an HTTP(S) origin with no embedded credentials, query, or fragment.
    /// Allows `http` only for loopback hosts (`localhost`, `127.0.0.1`, `::1`).
    package static func validatedOrigin(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              let url = components.url else {
            return nil
        }
        if scheme == "https" {
            return url
        }
        if scheme == "http" {
            let lowerHost = host.lowercased()
            if lowerHost == "localhost" || lowerHost == "127.0.0.1" || lowerHost == "::1" || lowerHost == "[::1]" {
                return url
            }
        }
        return nil
    }
}

// MARK: - RFC 3339 Timestamp & Hex Helpers

package enum SyncTimestamp {
    /// Formats a `Date` as UTC RFC 3339 with microsecond precision (`YYYY-MM-DDTHH:MM:SS.ffffffZ`).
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

    /// Parses an RFC 3339 timestamp with optional fractional seconds and `Z` / `±HH:MM` offset.
    package static func parse(_ raw: String) -> Date? {
        let bytes = Array(raw.utf8)
        guard bytes.count >= 20,
              bytes[4] == UInt8(ascii: "-"),
              bytes[7] == UInt8(ascii: "-"),
              bytes[10] == UInt8(ascii: "T") || bytes[10] == UInt8(ascii: "t") || bytes[10] == UInt8(ascii: " "),
              bytes[13] == UInt8(ascii: ":"),
              bytes[16] == UInt8(ascii: ":") else {
            return nil
        }

        guard let year = parseDigits(bytes, start: 0, count: 4),
              let month = parseDigits(bytes, start: 5, count: 2),
              let day = parseDigits(bytes, start: 8, count: 2),
              let hour = parseDigits(bytes, start: 11, count: 2),
              let minute = parseDigits(bytes, start: 14, count: 2),
              let second = parseDigits(bytes, start: 17, count: 2),
              (1...12).contains(month),
              (1...daysInMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...60).contains(second) else {
            return nil
        }

        var index = 19
        var fractionalSeconds: Double = 0
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            let fracStart = index
            var fracValue: UInt64 = 0
            var fracDigits = 0
            while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
                if fracDigits < 9 {
                    fracValue = fracValue * 10 + UInt64(bytes[index] - UInt8(ascii: "0"))
                    fracDigits += 1
                }
                index += 1
            }
            guard index > fracStart else { return nil }
            fractionalSeconds = Double(fracValue) / pow(10.0, Double(fracDigits))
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

    private static func parseDigits(_ bytes: [UInt8], start: Int, count: Int) -> Int? {
        var value = 0
        for i in start..<(start + count) {
            let b = bytes[i]
            guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b) else { return nil }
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

package enum SyncHex {
    private static let table: [UInt8] = Array("0123456789abcdef".utf8)

    package static func encode(_ data: Data) -> String {
        var out = [UInt8]()
        out.reserveCapacity(data.count * 2)
        for byte in data {
            out.append(table[Int(byte >> 4)])
            out.append(table[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    package static func decode(_ text: String) -> Data? {
        let bytes = Array(text.utf8)
        guard bytes.count % 2 == 0 else { return nil }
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
            return 10 + (byte - UInt8(ascii: "a"))
        case UInt8(ascii: "A")...UInt8(ascii: "F"):
            return 10 + (byte - UInt8(ascii: "A"))
        default:
            return nil
        }
    }
}

package enum SyncJSONCodec {
    package static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(SyncTimestamp.format(date))
        }
        return encoder
    }

    package static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = SyncTimestamp.parse(raw) else {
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

package struct SyncPerson: Codable, Equatable, Sendable {
    package let id: String

    package init(id: String) {
        self.id = id
    }
}

package struct HeldCopy: Codable, Equatable, Sendable {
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

/// Held copies reported by a Nux host, optionally scoped to the install UUID and distinct ID(s)
/// whose local sessions produced them.
package struct HeldCopies: Equatable, Sendable {
    package let installId: UUID?
    package let distinctIds: [String]?
    package let copies: [HeldCopy]

    package init(
        installId: UUID? = nil,
        distinctIds: [String]? = nil,
        copies: [HeldCopy]
    ) {
        self.installId = installId
        self.distinctIds = distinctIds
        self.copies = copies
    }

    package static func unscoped(_ copies: [HeldCopy]) -> HeldCopies {
        HeldCopies(installId: nil, distinctIds: nil, copies: copies)
    }

    package func matches(installId activeInstallId: UUID, distinctId: String) -> Bool {
        if let installId, installId != activeInstallId {
            return false
        }
        if let distinctIds, !IdentityService.utf8Contains(distinctIds, distinctId) {
            return false
        }
        return true
    }
}

package enum SyncPrimerSaidKind: String, Codable, Equatable, Sendable {
    case word
    case told
    case start
    case opened
    case saved
    case note
    case send
    case ending

    package static let conversationMagic: [UInt8] = [0x50, 0x52, 0x4d, 0x43] // "PRMC"
    package static let conversationSaidKindByte: UInt8 = 1
    package static let conversationVersion: UInt16 = 5
    package static let conversationHeaderLength: Int = 7

    package var wireTag: UInt8 {
        switch self {
        case .word: return 1
        case .told: return 2
        case .start: return 3
        case .opened: return 4
        case .saved: return 5
        case .note: return 6
        case .send: return 7
        case .ending: return 8
        }
    }
}

package enum SyncItemPayload: Codable, Equatable, Sendable {
    case event(name: String, at: Date, properties: [String: AnyCodable], edgeSent: Bool)
    case set(set: [String: AnyCodable], setOnce: [String: AnyCodable])
    case identify(id: String, proof: String? = nil)
    case reset(id: String)
    case nux(kind: SyncPrimerSaidKind, experience: String?, plan: String?, said: Data)

    package var kindName: String {
        switch self {
        case .event: return "event"
        case .set: return "set"
        case .identify: return "identify"
        case .reset: return "reset"
        case .nux(let kind, _, _, _): return kind.rawValue
        }
    }

    package var isIdentityMutation: Bool {
        switch self {
        case .identify, .reset: return true
        default: return false
        }
    }

    package var isNuxReport: Bool {
        if case .nux = self { return true }
        return false
    }

    package var identityTarget: String? {
        switch self {
        case .identify(let id, _), .reset(let id): return id
        default: return nil
        }
    }

    /// Strips any transient in-memory signing proof before persisting to `sync.db`.
    package var withoutSensitiveProof: SyncItemPayload {
        switch self {
        case .identify(let id, _):
            return .identify(id: id, proof: nil)
        default:
            return self
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case name
        case at
        case properties
        case edgeSent = "edge_sent"
        case set
        case setOnce = "set_once"
        case id
        case proof
        case experience
        case plan
        case said
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kindName, forKey: .kind)
        switch self {
        case .event(let name, let at, let properties, let edgeSent):
            try container.encode(name, forKey: .name)
            try container.encode(SyncTimestamp.format(at), forKey: .at)
            if !properties.isEmpty {
                try container.encode(properties, forKey: .properties)
            }
            if edgeSent {
                try container.encode(true, forKey: .edgeSent)
            }
        case .set(let set, let setOnce):
            if !set.isEmpty {
                try container.encode(set, forKey: .set)
            }
            if !setOnce.isEmpty {
                try container.encode(setOnce, forKey: .setOnce)
            }
        case .identify(let id, let proof):
            try container.encode(id, forKey: .id)
            if let proof, !proof.isEmpty {
                try container.encode(proof, forKey: .proof)
            }
        case .reset(let id):
            try container.encode(id, forKey: .id)
        case .nux(_, let experience, let plan, let said):
            if let experience {
                try container.encode(experience, forKey: .experience)
            }
            if let plan {
                try container.encode(plan, forKey: .plan)
            }
            try container.encode(SyncHex.encode(said), forKey: .said)
        }
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "event":
            let name = try container.decode(String.self, forKey: .name)
            let rawAt = try container.decode(String.self, forKey: .at)
            guard let at = SyncTimestamp.parse(rawAt) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .at,
                    in: container,
                    debugDescription: "Invalid event timestamp: \(rawAt)"
                )
            }
            let properties = try container.decodeIfPresent([String: AnyCodable].self, forKey: .properties) ?? [:]
            let edgeSent = try container.decodeIfPresent(Bool.self, forKey: .edgeSent) ?? false
            self = .event(name: name, at: at, properties: properties, edgeSent: edgeSent)
        case "set":
            let set = try container.decodeIfPresent([String: AnyCodable].self, forKey: .set) ?? [:]
            let setOnce = try container.decodeIfPresent([String: AnyCodable].self, forKey: .setOnce) ?? [:]
            self = .set(set: set, setOnce: setOnce)
        case "identify":
            let id = try container.decode(String.self, forKey: .id)
            let proof = try container.decodeIfPresent(String.self, forKey: .proof)
            self = .identify(id: id, proof: proof)
        case "reset":
            self = .reset(id: try container.decode(String.self, forKey: .id))
        default:
            guard let nuxKind = SyncPrimerSaidKind(rawValue: kind) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .kind,
                    in: container,
                    debugDescription: "Unknown sync item kind: \(kind)"
                )
            }
            let experience = try container.decodeIfPresent(String.self, forKey: .experience)
            let plan = try container.decodeIfPresent(String.self, forKey: .plan)
            let saidHex = try container.decode(String.self, forKey: .said)
            guard let said = SyncHex.decode(saidHex) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .said,
                    in: container,
                    debugDescription: "Invalid hex in sync nux item"
                )
            }
            self = .nux(kind: nuxKind, experience: experience, plan: plan, said: said)
        }
    }
}

package struct SyncItem: Codable, Equatable, Sendable {
    package let n: Int64
    package let payload: SyncItemPayload

    package init(n: Int64, payload: SyncItemPayload) {
        self.n = n
        self.payload = payload
    }

    private enum CodingKeys: String, CodingKey {
        case n
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(n, forKey: .n)
        try payload.encode(to: encoder)
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.n = try container.decode(Int64.self, forKey: .n)
        self.payload = try SyncItemPayload(from: decoder)
    }
}

package struct SyncBootstrapRequest: Codable, Equatable, Sendable {
    package static let maxHaveBlobs = 512
    package static let defaultInlineBudgetBytes = 262_144
    package static let maxInlineBudgetBytes = 524_288

    package let platform: String
    package let haveBlobs: [String]
    package let inlineBudgetBytes: Int
    package let acceptBlobEncodings: [String]

    package init(
        platform: String = "ios",
        haveBlobs: [String] = [],
        inlineBudgetBytes: Int = SyncBootstrapRequest.defaultInlineBudgetBytes,
        acceptBlobEncodings: [String] = ["gzip"]
    ) {
        self.platform = platform
        self.haveBlobs = Array(haveBlobs.prefix(Self.maxHaveBlobs))
        self.inlineBudgetBytes = min(max(0, inlineBudgetBytes), Self.maxInlineBudgetBytes)
        self.acceptBlobEncodings = acceptBlobEncodings
    }

    private enum CodingKeys: String, CodingKey {
        case platform
        case haveBlobs = "have_blobs"
        case inlineBudgetBytes = "inline_budget_bytes"
        case acceptBlobEncodings = "accept_blob_encodings"
    }
}

package struct SyncInlineBlob: Codable, Equatable, Sendable {
    package let encoding: String
    package let rawSizeBytes: Int
    package let dataBase64: String

    package init(encoding: String, rawSizeBytes: Int, dataBase64: String) {
        self.encoding = encoding
        self.rawSizeBytes = rawSizeBytes
        self.dataBase64 = dataBase64
    }

    private enum CodingKeys: String, CodingKey {
        case encoding
        case rawSizeBytes = "raw_size_bytes"
        case dataBase64 = "data_b64"
    }
}

package struct SyncRequest: Codable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let person: SyncPerson
    package let items: [SyncItem]
    package let open: Bool
    package let have: [HeldCopy]?
    package let published: String?
    package let facts: Int64?
    package let revision: Int64?
    package let bootstrap: SyncBootstrapRequest?

    package init(
        key: String,
        install: UUID,
        personId: String,
        items: [SyncItem] = [],
        open: Bool,
        have: [HeldCopy]? = nil,
        published: String? = nil,
        facts: Int64? = nil,
        revision: Int64? = nil,
        bootstrap: SyncBootstrapRequest? = nil
    ) {
        self.key = key
        self.install = install.uuidString.lowercased()
        self.person = SyncPerson(id: personId)
        self.items = items
        self.open = open
        self.have = have
        self.published = published
        self.facts = facts
        self.revision = revision
        self.bootstrap = bootstrap
    }
}

// MARK: - Sync Response Models (`POST /v1/sync`)

package struct SyncRecord: Codable, Equatable, Sendable {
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

    package var copyData: Data? {
        copy.flatMap(SyncHex.decode)
    }
}

package struct SyncPublishedFile: Codable, Equatable, Sendable {
    package let key: String
    package let sha256: String
    package let sizeBytes: Int

    package init(key: String, sha256: String, sizeBytes: Int) {
        self.key = key
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
    }
}

package struct SyncPublishedAsset: Codable, Equatable, Sendable {
    package let path: String
    package let kind: String
    package let key: String
    package let sha256: String
    package let sizeBytes: Int
    package let contentType: String

    package init(path: String, kind: String, key: String, sha256: String, sizeBytes: Int, contentType: String) {
        self.path = path
        self.kind = kind
        self.key = key
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.contentType = contentType
    }
}

package struct SyncPublishedManifest: Codable, Equatable, Sendable {
    package static let supportedSchema = "nuxie.nux-publication.v1"

    package let schema: String
    package let plan: SyncPublishedFile
    package let assets: [SyncPublishedAsset]
    package let experienceId: String?
    package let experienceVersionId: String?
    package let versionNumber: Int?
    package let environment: String?
    package let appPlatformId: String?
    package let buildId: String?

    package init(
        schema: String = SyncPublishedManifest.supportedSchema,
        plan: SyncPublishedFile,
        assets: [SyncPublishedAsset] = [],
        experienceId: String? = nil,
        experienceVersionId: String? = nil,
        versionNumber: Int? = nil,
        environment: String? = nil,
        appPlatformId: String? = nil,
        buildId: String? = nil
    ) {
        self.schema = schema
        self.plan = plan
        self.assets = assets
        self.experienceId = experienceId
        self.experienceVersionId = experienceVersionId
        self.versionNumber = versionNumber
        self.environment = environment
        self.appPlatformId = appPlatformId
        self.buildId = buildId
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
        self.plan = try container.decode(SyncPublishedFile.self, forKey: .plan)
        self.assets = try container.decodeIfPresent([SyncPublishedAsset].self, forKey: .assets) ?? []
        self.experienceId = try container.decodeIfPresent(String.self, forKey: .experienceId)
        self.experienceVersionId = try container.decodeIfPresent(String.self, forKey: .experienceVersionId)
        self.versionNumber = try container.decodeIfPresent(Int.self, forKey: .versionNumber)
        self.environment = try container.decodeIfPresent(String.self, forKey: .environment)
        self.appPlatformId = try container.decodeIfPresent(String.self, forKey: .appPlatformId)
        self.buildId = try container.decodeIfPresent(String.self, forKey: .buildId)
    }
}

package struct SyncPublishedExperience: Codable, Equatable, Sendable {
    package let experience: String
    package let version: String
    package let manifestBytesBase64: String
    package let signature: PrimerSignatureEnvelope

    package init(
        experience: String,
        version: String,
        manifestBytesBase64: String,
        signature: PrimerSignatureEnvelope
    ) {
        self.experience = experience
        self.version = version
        self.manifestBytesBase64 = manifestBytesBase64
        self.signature = signature
    }

    private enum CodingKeys: String, CodingKey {
        case experience
        case version
        case manifestBytesBase64
        case signature
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let experience = try container.decode(String.self, forKey: .experience)
        guard !experience.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .experience, in: container, debugDescription: "Empty experience id")
        }
        let version = try container.decode(String.self, forKey: .version)
        guard !version.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "Empty version id")
        }
        self.experience = experience
        self.version = version
        self.manifestBytesBase64 = try container.decode(String.self, forKey: .manifestBytesBase64)
        self.signature = try container.decode(PrimerSignatureEnvelope.self, forKey: .signature)
    }
}

package struct VerifiedPublishedCatalog: Sendable {
    package let publications: [PrimerPublication]
    package let defaultEnvironment: String
    package let trustRoots: [PrimerPinnedPublicKey]

    package init(
        publications: [PrimerPublication],
        defaultEnvironment: String,
        trustRoots: [PrimerPinnedPublicKey]
    ) {
        self.publications = publications
        self.defaultEnvironment = defaultEnvironment
        self.trustRoots = trustRoots
    }

    package func matches(
        defaultEnvironment: String,
        trustRoots: [PrimerPinnedPublicKey]
    ) -> Bool {
        guard PrimerBundleSignatureVerifier.utf8Equal(self.defaultEnvironment, defaultEnvironment),
              self.trustRoots.count == trustRoots.count else {
            return false
        }
        for (a, b) in zip(self.trustRoots, trustRoots) {
            guard PrimerBundleSignatureVerifier.utf8Equal(a.keyId, b.keyId),
                  a.publicKeyBytes == b.publicKeyBytes else {
                return false
            }
        }
        return true
    }
}

package struct SyncPublished: Codable, Equatable, Sendable {
    package let tag: String
    package let experiences: [SyncPublishedExperience]
    package let countedEvents: [String]
    package let sdkCustomData: SdkPublicCustomData?
    package let assetBaseUrl: String?
    /// `true` when one or more raw entries were dropped during decoding or
    /// Ed25519 verification; suppresses caching/sending `tag` or `ETag` so
    /// subsequent syncs retry full catalog verification.
    package let hasDroppedEntries: Bool
    /// In-memory flag set when `init(from:)` dropped one or more malformed or
    /// unsigned entries from raw JSON, so hydration knows to rewrite `state_json`.
    package let droppedDuringDecode: Bool
    /// `true` when this catalog was installed by an unconfirmed startup Edge
    /// fallback over an incomplete catalog; keeps session disk pruning paused
    /// until `/v1/sync` confirms the authoritative catalog.
    package let isProvisional: Bool
    /// `true` when this catalog was delivered by origin `/v1/sync` (as opposed
    /// to Edge `/v1/published`), independent of person-scoped `revision`.
    package let isFromOrigin: Bool
    /// In-memory verified publications produced by `SyncStore.filterVerifiedPublished`
    /// so `PrimerHost` can reuse them without repeating Ed25519 verification on `@MainActor`.
    package let verifiedCatalog: VerifiedPublishedCatalog?

    /// `true` when this catalog can satisfy startup without falling back to Edge:
    /// either at least one entry verified cleanly, or the catalog is genuinely
    /// empty (no rows were dropped during decoding or signature verification).
    package var hasUsableCatalog: Bool {
        !experiences.isEmpty || !hasDroppedEntries
    }

    package init(
        tag: String,
        experiences: [SyncPublishedExperience] = [],
        countedEvents: [String] = [],
        sdkCustomData: SdkPublicCustomData? = nil,
        assetBaseUrl: String? = nil,
        hasDroppedEntries: Bool = false,
        droppedDuringDecode: Bool = false,
        isProvisional: Bool = false,
        isFromOrigin: Bool = false,
        verifiedCatalog: VerifiedPublishedCatalog? = nil
    ) {
        self.tag = tag
        self.experiences = experiences
        self.countedEvents = countedEvents
        self.sdkCustomData = sdkCustomData
        self.assetBaseUrl = assetBaseUrl
        self.hasDroppedEntries = hasDroppedEntries
        self.droppedDuringDecode = droppedDuringDecode
        self.isProvisional = isProvisional
        self.isFromOrigin = isFromOrigin
        self.verifiedCatalog = verifiedCatalog
    }

    package static func == (lhs: SyncPublished, rhs: SyncPublished) -> Bool {
        lhs.tag == rhs.tag
            && lhs.experiences == rhs.experiences
            && lhs.countedEvents == rhs.countedEvents
            && lhs.sdkCustomData == rhs.sdkCustomData
            && lhs.assetBaseUrl == rhs.assetBaseUrl
            && lhs.hasDroppedEntries == rhs.hasDroppedEntries
            && lhs.isProvisional == rhs.isProvisional
            && lhs.isFromOrigin == rhs.isFromOrigin
    }

    private enum CodingKeys: String, CodingKey {
        case tag
        case experiences
        case countedEvents = "counted_events"
        case sdkCustomData = "sdk_custom_data"
        case assetBaseUrl = "asset_base_url"
        case hasDroppedEntries = "has_dropped_entries"
        case isProvisional = "is_provisional"
        case isFromOrigin = "is_from_origin"
    }

    private struct LossyExperienceEntry: Decodable {
        let result: Result<SyncPublishedExperience, Error>
        init(from decoder: Decoder) {
            result = Result { try SyncPublishedExperience(from: decoder) }
        }
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.tag = try container.decode(String.self, forKey: .tag)
        let rawEntries = try container.decode([LossyExperienceEntry].self, forKey: .experiences)
        var dropped = false
        var decodedExperiences: [SyncPublishedExperience] = []
        decodedExperiences.reserveCapacity(rawEntries.count)
        for (index, entry) in rawEntries.enumerated() {
            switch entry.result {
            case .success(let value):
                decodedExperiences.append(value)
            case .failure(let error):
                dropped = true
                LogWarning("SyncPublished dropped unreadable experience at index \(index, privacy: .publicValue): \(error)")
            }
        }
        self.experiences = decodedExperiences
        self.countedEvents = try container.decodeIfPresent([String].self, forKey: .countedEvents) ?? []
        if container.contains(.sdkCustomData) {
            if let isNil = try? container.decodeNil(forKey: .sdkCustomData), isNil {
                self.sdkCustomData = nil
            } else if let decoded = try? container.decode(SdkPublicCustomData.self, forKey: .sdkCustomData) {
                self.sdkCustomData = decoded
            } else {
                LogWarning("SyncPublished ignored unreadable sdk_custom_data payload")
                self.sdkCustomData = nil
            }
        } else {
            self.sdkCustomData = nil
        }
        let rawAssetBase = try container.decodeIfPresent(String.self, forKey: .assetBaseUrl)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.assetBaseUrl = (rawAssetBase?.isEmpty == false) ? rawAssetBase : nil
        let persistedDropped = try container.decodeIfPresent(Bool.self, forKey: .hasDroppedEntries) ?? false
        let persistedProvisional = try container.decodeIfPresent(Bool.self, forKey: .isProvisional) ?? false
        let persistedFromOrigin = try container.decodeIfPresent(Bool.self, forKey: .isFromOrigin) ?? false
        self.hasDroppedEntries = dropped || persistedDropped || persistedProvisional
        self.droppedDuringDecode = dropped
        self.isProvisional = persistedProvisional
        self.isFromOrigin = persistedFromOrigin
        self.verifiedCatalog = nil
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tag, forKey: .tag)
        try container.encode(experiences, forKey: .experiences)
        try container.encode(countedEvents, forKey: .countedEvents)
        try container.encodeIfPresent(sdkCustomData, forKey: .sdkCustomData)
        try container.encodeIfPresent(assetBaseUrl, forKey: .assetBaseUrl)
        if hasDroppedEntries {
            try container.encode(true, forKey: .hasDroppedEntries)
        }
        if isProvisional {
            try container.encode(true, forKey: .isProvisional)
        }
        if isFromOrigin {
            try container.encode(true, forKey: .isFromOrigin)
        }
    }

    /// UTF-8 byte comparison avoiding Unicode canonical-equivalence aliasing in caches.
    package func isByteEqual(to other: SyncPublished) -> Bool {
        guard PrimerBundleSignatureVerifier.utf8Equal(tag, other.tag),
              PrimerBundleSignatureVerifier.utf8Equal(assetBaseUrl, other.assetBaseUrl),
              sdkCustomData == other.sdkCustomData,
              hasDroppedEntries == other.hasDroppedEntries,
              isProvisional == other.isProvisional,
              isFromOrigin == other.isFromOrigin,
              countedEvents.count == other.countedEvents.count,
              experiences.count == other.experiences.count else {
            return false
        }
        for (a, b) in zip(countedEvents, other.countedEvents) {
            guard PrimerBundleSignatureVerifier.utf8Equal(a, b) else { return false }
        }
        for (a, b) in zip(experiences, other.experiences) {
            guard PrimerBundleSignatureVerifier.utf8Equal(a.experience, b.experience),
                  PrimerBundleSignatureVerifier.utf8Equal(a.version, b.version),
                  PrimerBundleSignatureVerifier.utf8Equal(a.manifestBytesBase64, b.manifestBytesBase64),
                  PrimerBundleSignatureVerifier.utf8Equal(a.signature.schema, b.signature.schema),
                  PrimerBundleSignatureVerifier.utf8Equal(a.signature.manifestSha256, b.signature.manifestSha256),
                  a.signature.signatures.count == b.signature.signatures.count else {
                return false
            }
            for (sa, sb) in zip(a.signature.signatures, b.signature.signatures) {
                guard PrimerBundleSignatureVerifier.utf8Equal(sa.algorithm, sb.algorithm),
                      PrimerBundleSignatureVerifier.utf8Equal(sa.keyId, sb.keyId),
                      PrimerBundleSignatureVerifier.utf8Equal(sa.signedAt, sb.signedAt),
                      PrimerBundleSignatureVerifier.utf8Equal(sa.signature, sb.signature) else {
                    return false
                }
            }
        }
        return true
    }
}

package struct SyncFactProperty: Codable, Equatable, Sendable {
    package let value: AnyCodable
    package let changed: Date

    package init(value: AnyCodable, changed: Date) {
        self.value = value
        self.changed = changed
    }
}

package struct SyncFactAccess: Codable, Equatable, Sendable {
    package let ends: Date?
    package let changed: Date
    package let balance: Int64?
    package let unlimited: Bool?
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

package struct SyncFactAssignment: Codable, Equatable, Sendable {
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

package struct SyncFacts: Codable, Equatable, Sendable {
    package let revision: Int64
    package let properties: [String: SyncFactProperty]
    package let access: [String: SyncFactAccess]
    package let assignments: [String: SyncFactAssignment]

    package init(
        revision: Int64,
        properties: [String: SyncFactProperty] = [:],
        access: [String: SyncFactAccess] = [:],
        assignments: [String: SyncFactAssignment] = [:]
    ) {
        self.revision = revision
        self.properties = properties
        self.access = access
        self.assignments = assignments
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.revision = try container.decode(Int64.self, forKey: .revision)
        self.properties = try container.decodeIfPresent([String: SyncFactProperty].self, forKey: .properties) ?? [:]
        self.access = try container.decodeIfPresent([String: SyncFactAccess].self, forKey: .access) ?? [:]
        self.assignments = try container.decodeIfPresent([String: SyncFactAssignment].self, forKey: .assignments) ?? [:]
    }
}

package struct SyncPlanAnswer: Codable, Equatable, Sendable {
    package let plan: String
    package let answer: String

    package init(plan: String, answer: String) {
        self.plan = plan
        self.answer = answer
    }

    package var answerData: Data? {
        SyncHex.decode(answer)
    }
}

package struct SyncResponse: Codable, Equatable, Sendable {
    package let taken: Int64
    package let now: Date
    package let id: String
    package let heard: Date?
    package let revision: Int64
    package let records: [SyncRecord]?
    package let answers: [String: SyncPlanAnswer]?
    package let published: SyncPublished?
    package let facts: SyncFacts?
    package let home: String?
    package let assetBaseUrl: String?
    package let platformRuntimeIdentifier: String?
    package let migration: NuxieMigrationState?
    package let blobs: [String: SyncInlineBlob]?
    package let pushSeq: Int?
    package let lastPushedExperienceId: String?
    package let initialExperienceId: String?
    package let previewCommand: PreviewCommand?

    private enum CodingKeys: String, CodingKey {
        case taken, now, id, heard, revision, records, answers, published, facts, home
        case assetBaseUrl = "asset_base_url"
        case platformRuntimeIdentifier = "platform_runtime_identifier"
        case migration
        case blobs
        case pushSeq = "push_seq"
        case lastPushedExperienceId = "last_pushed_experience_id"
        case initialExperienceId = "initial_experience_id"
        case previewCommand = "preview_command"
    }

    private struct LossyInlineBlob: Decodable {
        let result: Result<SyncInlineBlob, Error>
        init(from decoder: Decoder) {
            result = Result { try SyncInlineBlob(from: decoder) }
        }
    }

    package init(
        taken: Int64,
        now: Date,
        id: String,
        heard: Date?,
        revision: Int64,
        records: [SyncRecord]? = nil,
        answers: [String: SyncPlanAnswer]? = nil,
        published: SyncPublished? = nil,
        facts: SyncFacts? = nil,
        home: String? = nil,
        assetBaseUrl: String? = nil,
        platformRuntimeIdentifier: String? = nil,
        migration: NuxieMigrationState? = nil,
        blobs: [String: SyncInlineBlob]? = nil,
        pushSeq: Int? = nil,
        lastPushedExperienceId: String? = nil,
        initialExperienceId: String? = nil,
        previewCommand: PreviewCommand? = nil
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
        self.platformRuntimeIdentifier = platformRuntimeIdentifier
        self.migration = migration
        self.blobs = blobs
        self.pushSeq = pushSeq
        self.lastPushedExperienceId = lastPushedExperienceId
        self.initialExperienceId = initialExperienceId
        self.previewCommand = previewCommand
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.taken = try container.decode(Int64.self, forKey: .taken)
        self.now = try container.decode(Date.self, forKey: .now)
        self.id = try container.decode(String.self, forKey: .id)
        self.heard = try container.decodeIfPresent(Date.self, forKey: .heard)
        self.revision = try container.decode(Int64.self, forKey: .revision)
        self.records = try container.decodeIfPresent([SyncRecord].self, forKey: .records)
        self.answers = try container.decodeIfPresent([String: SyncPlanAnswer].self, forKey: .answers)
        self.published = try container.decodeIfPresent(SyncPublished.self, forKey: .published)
        self.facts = try container.decodeIfPresent(SyncFacts.self, forKey: .facts)
        self.home = try container.decodeIfPresent(String.self, forKey: .home)
        self.assetBaseUrl = try container.decodeIfPresent(String.self, forKey: .assetBaseUrl)
        self.platformRuntimeIdentifier = try container.decodeIfPresent(String.self, forKey: .platformRuntimeIdentifier)
        if container.contains(.migration) {
            if let isNil = try? container.decodeNil(forKey: .migration), isNil {
                self.migration = nil
            } else if let parsedMigration = try? container.decode(NuxieMigrationState.self, forKey: .migration) {
                self.migration = parsedMigration
            } else {
                LogWarning("SyncResponse ignored malformed migration directive payload")
                self.migration = nil
            }
        } else {
            self.migration = nil
        }
        self.pushSeq = try container.decodeIfPresent(Int.self, forKey: .pushSeq)
        self.lastPushedExperienceId = try container.decodeIfPresent(String.self, forKey: .lastPushedExperienceId)
        self.initialExperienceId = try container.decodeIfPresent(String.self, forKey: .initialExperienceId)
        self.previewCommand = try container.decodeIfPresent(PreviewCommand.self, forKey: .previewCommand)
        if container.contains(.blobs) {
            if let isNil = try? container.decodeNil(forKey: .blobs), isNil {
                self.blobs = nil
            } else if let rawMap = try? container.decode([String: LossyInlineBlob].self, forKey: .blobs) {
                var parsed: [String: SyncInlineBlob] = [:]
                parsed.reserveCapacity(rawMap.count)
                for (key, entry) in rawMap {
                    switch entry.result {
                    case .success(let blob):
                        parsed[key] = blob
                    case .failure(let error):
                        LogWarning("SyncResponse dropped unreadable inline blob \(key, privacy: .publicValue): \(error)")
                    }
                }
                self.blobs = parsed
            } else {
                LogWarning("SyncResponse ignored non-object inline blobs payload")
                self.blobs = nil
            }
        } else {
            self.blobs = nil
        }
    }

    package var previewCommandMetadata: PreviewCommandMetadata? {
        guard pushSeq != nil || lastPushedExperienceId != nil || initialExperienceId != nil || previewCommand != nil else {
            return nil
        }
        return PreviewCommandMetadata(
            pushSeq: pushSeq ?? previewCommand?.pushSeq ?? 0,
            lastPushedExperienceId: lastPushedExperienceId,
            initialExperienceId: initialExperienceId,
            previewCommand: previewCommand
        )
    }

    package func mergingPreviewHeaders(_ headerMeta: PreviewCommandMetadata?) -> SyncResponse {
        guard let headerMeta else { return self }
        guard previewCommandMetadata == nil else { return self }
        return SyncResponse(
            taken: taken,
            now: now,
            id: id,
            heard: heard,
            revision: revision,
            records: records,
            answers: answers,
            published: published,
            facts: facts,
            home: home,
            assetBaseUrl: assetBaseUrl,
            platformRuntimeIdentifier: platformRuntimeIdentifier,
            migration: migration,
            blobs: blobs,
            pushSeq: headerMeta.pushSeq,
            lastPushedExperienceId: headerMeta.lastPushedExperienceId,
            initialExperienceId: headerMeta.initialExperienceId,
            previewCommand: headerMeta.previewCommand
        )
    }

    package var homeURL: URL? {
        home.flatMap(SyncEndpoints.validatedOrigin)
    }

    package var assetBaseURL: URL? {
        assetBaseUrl.flatMap(SyncEndpoints.validatedOrigin)
    }

    package func answerData(for experience: String, planSha256: String) -> Data? {
        guard let entry = answers?[experience], entry.plan == planSha256 else {
            return nil
        }
        return entry.answerData
    }
}

// MARK: - Purchase, Spend, Call, Wait, Events, Published Models

package enum SyncPurchaseReason: String, Codable, Equatable, Sendable {
    case purchase
    case restore
    case sync
}

package struct SyncPurchaseRequest: Codable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let type: String
    package let transactionJwt: String
    package let reason: SyncPurchaseReason
    package let facts: Int64?

    package init(
        key: String,
        install: UUID,
        transactionJwt: String,
        reason: SyncPurchaseReason,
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
        case key, install, type
        case transactionJwt = "transaction_jwt"
        case reason, facts
    }
}

package struct SyncTestStorePurchaseRequest: Codable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let type: String
    package let productId: String
    package let transactionId: String
    package let facts: Int64?

    package init(
        key: String,
        install: UUID,
        productId: String,
        transactionId: String,
        facts: Int64? = nil
    ) {
        self.key = key
        self.install = install.uuidString.lowercased()
        self.type = "test_store"
        self.productId = productId
        self.transactionId = transactionId
        self.facts = facts
    }

    private enum CodingKeys: String, CodingKey {
        case key, install, type
        case productId = "product_id"
        case transactionId = "transaction_id"
        case facts
    }
}

package struct SyncPurchaseResponse: Codable, Equatable, Sendable {
    package let now: Date
    package let facts: SyncFacts?

    package init(now: Date, facts: SyncFacts? = nil) {
        self.now = now
        self.facts = facts
    }
}

package struct SyncSpendRequest: Codable, Equatable, Sendable {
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

package struct SyncSpendResponse: Codable, Equatable, Sendable {
    package let now: Date
    package let operation: String
    package let feature: String
    package let amount: Int64
    package let spent: Bool
    package let reason: String?
    package let balance: Int64
    package let unlimited: Bool
    package let facts: SyncFacts?

    package init(
        now: Date,
        operation: String,
        feature: String,
        amount: Int64,
        spent: Bool,
        reason: String? = nil,
        balance: Int64,
        unlimited: Bool,
        facts: SyncFacts? = nil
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

package struct SyncCallId: Codable, Equatable, Sendable {
    package let record: UInt64
    package let generation: UInt32
    package let counter: UInt64

    package init(record: UInt64, generation: UInt32, counter: UInt64) {
        self.record = record
        self.generation = generation
        self.counter = counter
    }
}

package struct SyncCallRequest: Codable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let experience: String
    package let call: SyncCallId
    package let send: String
    package let arguments: [String: AnyCodable]

    package init(
        key: String,
        install: UUID,
        experience: String,
        call: SyncCallId,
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

package struct SyncCallResponse: Equatable, Sendable {
    package let now: Date
    package let asked: String
    package let statusCode: Int
    package let retryAfter: TimeInterval?

    package var isRunning: Bool {
        statusCode == 202
    }

    package var askedData: Data? {
        SyncHex.decode(asked)
    }

    package init(now: Date, asked: String, statusCode: Int, retryAfter: TimeInterval? = nil) {
        self.now = now
        self.asked = asked
        self.statusCode = statusCode
        self.retryAfter = retryAfter
    }
}

package struct SyncWaitResponse: Codable, Equatable, Sendable {
    package let changed: Bool
    package let pushSeq: Int?
    package let lastPushedExperienceId: String?
    package let initialExperienceId: String?
    package let previewCommand: PreviewCommand?

    package init(
        changed: Bool,
        pushSeq: Int? = nil,
        lastPushedExperienceId: String? = nil,
        initialExperienceId: String? = nil,
        previewCommand: PreviewCommand? = nil
    ) {
        self.changed = changed
        self.pushSeq = pushSeq
        self.lastPushedExperienceId = lastPushedExperienceId
        self.initialExperienceId = initialExperienceId
        self.previewCommand = previewCommand
    }

    private enum CodingKeys: String, CodingKey {
        case changed
        case pushSeq = "push_seq"
        case lastPushedExperienceId = "last_pushed_experience_id"
        case initialExperienceId = "initial_experience_id"
        case previewCommand = "preview_command"
    }

    package var previewCommandMetadata: PreviewCommandMetadata? {
        guard pushSeq != nil || lastPushedExperienceId != nil || initialExperienceId != nil || previewCommand != nil else {
            return nil
        }
        return PreviewCommandMetadata(
            pushSeq: pushSeq ?? previewCommand?.pushSeq ?? 0,
            lastPushedExperienceId: lastPushedExperienceId,
            initialExperienceId: initialExperienceId,
            previewCommand: previewCommand
        )
    }

    package func mergingPreviewHeaders(_ headerMeta: PreviewCommandMetadata?) -> SyncWaitResponse {
        guard let headerMeta else { return self }
        guard previewCommandMetadata == nil else { return self }
        return SyncWaitResponse(
            changed: changed,
            pushSeq: headerMeta.pushSeq,
            lastPushedExperienceId: headerMeta.lastPushedExperienceId,
            initialExperienceId: headerMeta.initialExperienceId,
            previewCommand: headerMeta.previewCommand
        )
    }
}

package struct SyncEdgeEvent: Codable, Equatable, Sendable {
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
        case id, event
        case distinctId = "distinct_id"
        case at, properties, value
        case entityId = "entity_id"
    }
}

package struct SyncEventsBatchRequest: Codable, Equatable, Sendable {
    package let key: String
    package let install: String
    package let events: [SyncEdgeEvent]

    package init(key: String, install: UUID, events: [SyncEdgeEvent]) {
        self.key = key
        self.install = install.uuidString.lowercased()
        self.events = events
    }
}

package struct SyncEventsBatchResponse: Codable, Equatable, Sendable {
    package let accepted: Int
    package let now: Date
    package let simulated: Bool?

    package init(accepted: Int, now: Date, simulated: Bool? = nil) {
        self.accepted = accepted
        self.now = now
        self.simulated = simulated
    }

    private enum CodingKeys: String, CodingKey {
        case accepted, now, simulated
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.accepted = try container.decode(Int.self, forKey: .accepted)
        self.now = try container.decodeIfPresent(Date.self, forKey: .now) ?? Date()
        self.simulated = try container.decodeIfPresent(Bool.self, forKey: .simulated)
    }
}

package enum SyncPublishedFetchResult: Equatable, Sendable {
    case modified(SyncPublished, etag: String?)
    case notModified(etag: String?)
}

// MARK: - Durable Store Snapshots

package struct SyncInstallState: Equatable, Sendable {
    package let installId: UUID
    package let nextSequenceNumber: Int64
    package let lastTaken: Int64
    package let initialDistinctId: String
    package let currentDistinctId: String
    package let isTombstoned: Bool
    package let personGeneration: UInt64

    package init(
        installId: UUID,
        nextSequenceNumber: Int64,
        lastTaken: Int64,
        initialDistinctId: String,
        currentDistinctId: String,
        isTombstoned: Bool,
        personGeneration: UInt64 = 1
    ) {
        self.installId = installId
        self.nextSequenceNumber = nextSequenceNumber
        self.lastTaken = lastTaken
        self.initialDistinctId = initialDistinctId
        self.currentDistinctId = currentDistinctId
        self.isTombstoned = isTombstoned
        self.personGeneration = personGeneration
    }
}

package struct EnqueuedNuxReport: Equatable, Sendable {
    package let outboxSequence: Int64
    package let didInsert: Bool
    package let isPending: Bool

    package init(outboxSequence: Int64, didInsert: Bool, isPending: Bool = true) {
        self.outboxSequence = outboxSequence
        self.didInsert = didInsert
        self.isPending = isPending
    }
}

/// In-memory commit version ignored by `Equatable` and `Codable`.
package struct IgnoredEquatable<Value: Sendable>: Equatable, Sendable {
    package var value: Value
    package init(_ value: Value) { self.value = value }
    package static func == (lhs: Self, rhs: Self) -> Bool { true }
}

package struct SyncStateSnapshot: Codable, Equatable, Sendable {
    package var installId: UUID?
    package var distinctId: String?
    package var revision: Int64?
    package var heard: Date?
    package var lastServerNow: Date?
    package var lastServerNowLocalAt: Date?
    package var facts: SyncFacts?
    package var published: SyncPublished?
    package var records: [SyncRecord]
    package var answers: [String: SyncPlanAnswer]
    package var answersHave: [String: HeldCopy]
    package var answersOmittedHave: Bool
    package var answersPublishedTag: String?
    package var answersWereOpen: Bool
    /// In-memory monotonic sequence bumped whenever a live `POST /v1/sync` response populates
    /// `answers` without omitting `have`. Always `0` on fresh disk hydration.
    package var answersSyncSequence: UInt64
    /// In-memory monotonic sequence bumped whenever a live `POST /v1/sync` response delivers
    /// authoritative `records`. Always `0` on fresh disk hydration and untouched by `applyFacts`
    /// or Edge `/v1/published`, preventing stale persisted server copies from being replayed.
    package var recordsSyncSequence: IgnoredEquatable<UInt64> = .init(0)
    /// In-memory flag set on an intermediate snapshot emitted while newly promoted counted
    /// events or pending outbox items still require a follow-up sync round.
    package var hasPendingReconciledSync: IgnoredEquatable<Bool> = .init(false)
    /// In-memory flag set by `SyncCoordinator` when the snapshot's live answers were
    /// obtained in the active foreground session without pending reconciliation.
    package var answersReusableInCurrentForeground: IgnoredEquatable<Bool> = .init(false)
    /// In-memory inline-ingestion protection epoch stamped at `SyncCoordinator.publish(_:)`
    /// so `PrimerHost` always prunes against the exact epoch of the snapshot it is admitting.
    package var inlineProtectionEpoch: IgnoredEquatable<UInt64> = .init(0)
    /// In-memory monotonic sequence stamped by `SyncCoordinator` on every state publication so
    /// asynchronous consumers never roll back newer streamed state with a stale read.
    package var stateSequence: UInt64
    /// In-memory monotonic commit version stamped by `SyncStore` on every state write so
    /// concurrent publishers (such as off-lane startup Edge recovery) never overwrite a
    /// newer `/v1/sync` snapshot in `SyncCoordinator.publish`.
    package var storeCommitVersion: IgnoredEquatable<UInt64> = .init(0)
    package var home: URL?
    package var assetBaseUrl: URL?
    package var platformRuntimeIdentifier: String?
    package var migration: NuxieMigrationState?
    package var migrationDistinctId: String?
    package var isTombstoned: Bool
    package var pendingRegionFactsReset: Bool
    package var publishedETag: String?
    /// `true` when warm-cache hydration failed envelope scanning or decoding;
    /// keeps `published == nil` so event classification remains unknown while
    /// preventing a stale empty Edge response from authorizing cache pruning
    /// before `/v1/sync` confirms.
    package var preserveCachedDisksUntilSync: Bool
    /// Fingerprint of the pinned Ed25519 trust roots that verified `published`
    /// when persisted to disk, allowing synchronous warm hydration to detect
    /// trust-root rotations immediately.
    package var verifiedTrustRootFingerprint: String?
    /// Persisted schema version of `published` in `state_json`.
    /// - `0`: legacy pre-`sdk_custom_data` cache that may have discarded `sdk_custom_data`
    ///   while persisting `published.tag` / `publishedETag`; validators are withheld once
    ///   until a live `/v1/sync` or `/v1/published` response refreshes the complete catalog.
    /// - `1`: cache written by an SDK that preserves `sdk_custom_data` (including genuine `nil`).
    package var publishedSchemaVersion: Int

    package static let currentPublishedSchemaVersion: Int = 1

    package init(
        installId: UUID? = nil,
        distinctId: String? = nil,
        revision: Int64? = nil,
        heard: Date? = nil,
        lastServerNow: Date? = nil,
        lastServerNowLocalAt: Date? = nil,
        facts: SyncFacts? = nil,
        published: SyncPublished? = nil,
        records: [SyncRecord] = [],
        answers: [String: SyncPlanAnswer] = [:],
        answersHave: [String: HeldCopy] = [:],
        answersOmittedHave: Bool = false,
        answersPublishedTag: String? = nil,
        answersWereOpen: Bool = false,
        answersSyncSequence: UInt64 = 0,
        stateSequence: UInt64 = 0,
        home: URL? = nil,
        assetBaseUrl: URL? = nil,
        platformRuntimeIdentifier: String? = nil,
        migration: NuxieMigrationState? = nil,
        migrationDistinctId: String? = nil,
        isTombstoned: Bool = false,
        pendingRegionFactsReset: Bool = false,
        publishedETag: String? = nil,
        preserveCachedDisksUntilSync: Bool = false,
        verifiedTrustRootFingerprint: String? = nil,
        publishedSchemaVersion: Int = SyncStateSnapshot.currentPublishedSchemaVersion
    ) {
        self.installId = installId
        self.distinctId = distinctId
        self.revision = revision
        self.heard = heard
        self.lastServerNow = lastServerNow
        self.lastServerNowLocalAt = lastServerNowLocalAt
        self.facts = facts
        self.published = published
        self.records = records
        self.answers = answers
        self.answersHave = answersHave
        self.answersOmittedHave = answersOmittedHave
        self.answersPublishedTag = answersPublishedTag
        self.answersWereOpen = answersWereOpen
        self.answersSyncSequence = answersSyncSequence
        self.stateSequence = stateSequence
        self.home = home
        self.assetBaseUrl = assetBaseUrl
        self.platformRuntimeIdentifier = platformRuntimeIdentifier
        self.migration = migration
        self.migrationDistinctId = migration == nil ? nil : migrationDistinctId
        self.isTombstoned = isTombstoned
        self.pendingRegionFactsReset = pendingRegionFactsReset
        self.publishedETag = publishedETag
        self.preserveCachedDisksUntilSync = preserveCachedDisksUntilSync
        self.verifiedTrustRootFingerprint = verifiedTrustRootFingerprint
        self.publishedSchemaVersion = publishedSchemaVersion
    }

    private enum CodingKeys: String, CodingKey {
        case installId, distinctId, revision, heard, lastServerNow, lastServerNowLocalAt, facts
        case published
        case records, answers, answersHave, answersOmittedHave, answersPublishedTag, answersWereOpen
        case home, assetBaseUrl, platformRuntimeIdentifier, migration, migrationDistinctId, isTombstoned, pendingRegionFactsReset
        case publishedETag
        case preserveCachedDisksUntilSync
        case verifiedTrustRootFingerprint
        case publishedSchemaVersion
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.installId = try container.decodeIfPresent(UUID.self, forKey: .installId)
        self.distinctId = try container.decodeIfPresent(String.self, forKey: .distinctId)
        self.revision = try container.decodeIfPresent(Int64.self, forKey: .revision)
        self.heard = try container.decodeIfPresent(Date.self, forKey: .heard)
        self.lastServerNow = try container.decodeIfPresent(Date.self, forKey: .lastServerNow)
        self.lastServerNowLocalAt = try container.decodeIfPresent(Date.self, forKey: .lastServerNowLocalAt)
        self.facts = try container.decodeIfPresent(SyncFacts.self, forKey: .facts)
        self.published = try container.decodeIfPresent(SyncPublished.self, forKey: .published)
        self.records = try container.decodeIfPresent([SyncRecord].self, forKey: .records) ?? []
        self.answers = try container.decodeIfPresent([String: SyncPlanAnswer].self, forKey: .answers) ?? [:]
        self.answersHave = try container.decodeIfPresent([String: HeldCopy].self, forKey: .answersHave) ?? [:]
        self.answersOmittedHave = try container.decodeIfPresent(Bool.self, forKey: .answersOmittedHave) ?? false
        self.answersPublishedTag = try container.decodeIfPresent(String.self, forKey: .answersPublishedTag)
        self.answersWereOpen = try container.decodeIfPresent(Bool.self, forKey: .answersWereOpen) ?? false
        self.answersSyncSequence = 0
        self.recordsSyncSequence = .init(0)
        self.hasPendingReconciledSync = .init(false)
        self.answersReusableInCurrentForeground = .init(false)
        self.inlineProtectionEpoch = .init(0)
        self.stateSequence = 0
        self.storeCommitVersion = .init(0)
        self.home = try container.decodeIfPresent(URL.self, forKey: .home)
        self.assetBaseUrl = try container.decodeIfPresent(URL.self, forKey: .assetBaseUrl)
        self.platformRuntimeIdentifier = try container.decodeIfPresent(String.self, forKey: .platformRuntimeIdentifier)
        self.migration = try? container.decodeIfPresent(NuxieMigrationState.self, forKey: .migration)
        self.migrationDistinctId = self.migration == nil
            ? nil
            : (try? container.decodeIfPresent(String.self, forKey: .migrationDistinctId))
        self.isTombstoned = try container.decodeIfPresent(Bool.self, forKey: .isTombstoned) ?? false
        self.pendingRegionFactsReset = try container.decodeIfPresent(Bool.self, forKey: .pendingRegionFactsReset) ?? false
        self.publishedETag = try container.decodeIfPresent(String.self, forKey: .publishedETag)
        self.preserveCachedDisksUntilSync = try container.decodeIfPresent(Bool.self, forKey: .preserveCachedDisksUntilSync) ?? false
        self.verifiedTrustRootFingerprint = try container.decodeIfPresent(String.self, forKey: .verifiedTrustRootFingerprint)
        self.publishedSchemaVersion = try container.decodeIfPresent(Int.self, forKey: .publishedSchemaVersion) ?? 0
    }

    package var requestFactsRevision: Int64? {
        pendingRegionFactsReset ? nil : facts?.revision
    }

    package var publishedTag: String? {
        guard let published,
              !published.hasDroppedEntries,
              publishedSchemaVersion >= Self.currentPublishedSchemaVersion else {
            return nil
        }
        return published.tag
    }

    package var countedEvents: Set<String> {
        Set(published?.countedEvents ?? [])
    }

    /// Estimated offset (`serverNow - localNow`) from the latest server response.
    /// Zero when no server response has been received yet.
    package var serverClockOffset: TimeInterval {
        guard let serverNow = lastServerNow, let localAt = lastServerNowLocalAt else {
            return 0
        }
        return serverNow.timeIntervalSince(localAt)
    }

    package func adjustedNow(localNow: Date = Date()) -> Date {
        localNow.addingTimeInterval(serverClockOffset)
    }

    package func answerData(for experience: String, planSha256: String) -> Data? {
        guard let entry = answers[experience], entry.plan == planSha256 else {
            return nil
        }
        return entry.answerData
    }
}
