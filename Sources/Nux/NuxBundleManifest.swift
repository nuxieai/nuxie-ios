import Foundation

/// A content-addressed file reference inside a standalone `nux.bundle.v2` manifest.
public struct NuxManifestFile: Equatable, Sendable {
    public let key: String
    public let sha256: String
    public let sizeBytes: UInt64
    public let contentType: String?

    public init(key: String, sha256: String, sizeBytes: UInt64, contentType: String? = nil) {
        self.key = key
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.contentType = contentType
    }
}

/// Shader provenance metadata required on every `kind == "shader"` manifest asset.
public struct NuxShaderSpec: Equatable, Sendable {
    public let geometry: String
    public let hookKind: String
    public let mode: String

    public init(geometry: String, hookKind: String, mode: String) {
        self.geometry = geometry
        self.hookKind = hookKind
        self.mode = mode
    }
}

/// An asset entry inside `manifest.json`'s `assets` array.
public struct NuxManifestAsset: Equatable, Sendable {
    public let path: String
    public let kind: String
    public let key: String
    public let sha256: String
    public let sizeBytes: UInt64
    public let contentType: String
    public let shaderSpec: NuxShaderSpec?

    public init(
        path: String,
        kind: String,
        key: String,
        sha256: String,
        sizeBytes: UInt64,
        contentType: String,
        shaderSpec: NuxShaderSpec? = nil
    ) {
        self.path = path
        self.kind = kind
        self.key = key
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.contentType = contentType
        self.shaderSpec = shaderSpec
    }
}

/// Minimum runtime compatibility requirements declared by `manifest.json`.
public struct NuxManifestMinRuntime: Equatable, Sendable {
    public let planFormat: Int?
    public let engineApi: Int?

    public init(planFormat: Int?, engineApi: Int?) {
        self.planFormat = planFormat
        self.engineApi = engineApi
    }
}

/// Client extern declaration recorded in `capabilities.clientExterns`.
public struct NuxManifestExtern: Equatable, Sendable {
    public let kind: String
    public let library: String?
    public let name: String

    public init(kind: String, library: String?, name: String) {
        self.kind = kind
        self.library = library
        self.name = name
    }
}

/// Declared entry event recorded in `capabilities.entryEvents`.
public struct NuxManifestEntryEvent: Equatable, Sendable {
    public let name: String
    public let params: [String]

    public init(name: String, params: [String]) {
        self.name = name
        self.params = params
    }
}

/// Declared client resource recorded in `capabilities.requiredClientResources`.
public struct NuxManifestClientResource: Equatable, Sendable {
    public let name: String
    public let type: String

    public init(name: String, type: String) {
        self.name = name
        self.type = type
    }
}

/// Static capability summary emitted by `nux build` inside `manifest.json`.
public struct NuxManifestCapabilities: Equatable, Sendable {
    public let clientExterns: [NuxManifestExtern]
    public let entryEvents: [NuxManifestEntryEvent]
    public let hasHaptics: Bool
    public let hasModel3d: Bool
    public let hasNativeShaders: Bool
    public let hasScripts: Bool
    public let libraries: [String]
    public let requiredCapabilities: [String]
    public let requiredClientResources: [NuxManifestClientResource]

    public init(
        clientExterns: [NuxManifestExtern] = [],
        entryEvents: [NuxManifestEntryEvent] = [],
        hasHaptics: Bool = false,
        hasModel3d: Bool = false,
        hasNativeShaders: Bool = false,
        hasScripts: Bool = false,
        libraries: [String] = [],
        requiredCapabilities: [String] = [],
        requiredClientResources: [NuxManifestClientResource] = []
    ) {
        self.clientExterns = clientExterns
        self.entryEvents = entryEvents
        self.hasHaptics = hasHaptics
        self.hasModel3d = hasModel3d
        self.hasNativeShaders = hasNativeShaders
        self.hasScripts = hasScripts
        self.libraries = libraries
        self.requiredCapabilities = requiredCapabilities
        self.requiredClientResources = requiredClientResources
    }
}

/// Strictly parsed and validated `nux.bundle.v2` manifest.
public struct NuxBundleManifest: Equatable, Sendable {
    public static let supportedSchema = "nux.bundle.v2"
    public static let minSupportedPlanFormat = 33
    public static let supportedPlanFormat = 35
    public static let supportedEngineApi = 4
    public static let maxManifestBytes = 1024 * 1024
    public static let maxFileBytes: UInt64 = 32 * 1024 * 1024
    public static let maxTotalBundleBytes: UInt64 = 128 * 1024 * 1024
    public static let maxSafeJSONInteger: UInt64 = 9_007_199_254_740_991

    package static let planMagic: [UInt8] = [0x50, 0x52, 0x4D, 0x50] // "PRMP"
    package static let planPrefixLength = 6

    public let schema: String
    public let bundleId: String?
    public let version: UInt64?
    public let mode: String?
    public let createdAt: String?
    public let expiresAt: String?
    public let minRuntime: NuxManifestMinRuntime?
    public let program: NuxManifestFile
    public let assets: [NuxManifestAsset]
    public let webDomFiles: [NuxManifestFile]
    public let capabilities: NuxManifestCapabilities?

    private let assetsByPath: [String: NuxManifestAsset]

    public init(
        schema: String,
        bundleId: String? = nil,
        version: UInt64? = nil,
        mode: String? = nil,
        createdAt: String? = nil,
        expiresAt: String? = nil,
        minRuntime: NuxManifestMinRuntime? = nil,
        program: NuxManifestFile,
        assets: [NuxManifestAsset] = [],
        webDomFiles: [NuxManifestFile] = [],
        capabilities: NuxManifestCapabilities? = nil
    ) {
        self.schema = schema
        self.bundleId = bundleId
        self.version = version
        self.mode = mode
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.minRuntime = minRuntime
        self.program = program
        self.assets = assets
        self.webDomFiles = webDomFiles
        self.capabilities = capabilities
        var map: [String: NuxManifestAsset] = [:]
        map.reserveCapacity(assets.count)
        for asset in assets {
            map[asset.path] = asset
        }
        self.assetsByPath = map
    }

    public func asset(forPath path: String) -> NuxManifestAsset? {
        assetsByPath[path]
    }

    /// Parses raw `manifest.json` bytes strictly against `nux.bundle.v2`.
    public static func parse(from data: Data) throws -> NuxBundleManifest {
        guard !data.isEmpty else {
            throw NuxError.invalidManifest("manifest.json is empty")
        }
        if data.count > maxManifestBytes {
            throw NuxError.limitExceeded(
                what: "manifest.json",
                limit: UInt64(maxManifestBytes),
                actual: UInt64(data.count)
            )
        }
        guard let validated = StrictJSONDuplicateKeyChecker.validatedStrictManifestJSON(in: data) else {
            throw NuxError.invalidManifest("manifest.json failed strict UTF-8 / duplicate-key / integer validation")
        }
        let decoder = JSONDecoder()
        let raw: RawManifestV2
        do {
            raw = try decoder.decode(RawManifestV2.self, from: validated)
        } catch let error as NuxError {
            throw error
        } catch {
            throw NuxError.invalidManifest("manifest.json schema decode failed: \(error.localizedDescription)")
        }

        guard NuxSignatureVerifier.utf8Equal(raw.schema, supportedSchema) else {
            throw NuxError.invalidManifest("unsupported manifest schema '\(raw.schema)'")
        }
        if let bundleId = raw.bundleId, bundleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw NuxError.invalidManifest("bundleId must be a non-empty string or null")
        }
        if let version = raw.version {
            guard version >= 1, version <= maxSafeJSONInteger else {
                throw NuxError.invalidManifest("version must be in 1...\(maxSafeJSONInteger)")
            }
        }
        if let mode = raw.mode {
            guard NuxSignatureVerifier.utf8Equal(mode, "standalone")
                || NuxSignatureVerifier.utf8Equal(mode, "nuxie") else {
                throw NuxError.invalidManifest("mode must be 'standalone' or 'nuxie'")
            }
        }
        if let createdAt = raw.createdAt, createdAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw NuxError.invalidManifest("createdAt must be a non-empty string or null")
        }
        if let expiresAt = raw.expiresAt {
            guard parseRFC3339UTCSeconds(expiresAt) != nil else {
                throw NuxError.invalidManifest("expiresAt must be canonical 20-byte UTC YYYY-MM-DDTHH:MM:SSZ")
            }
        }

        let program = try validateFileEntry(raw.program, label: "program")
        var assets: [NuxManifestAsset] = []
        assets.reserveCapacity(raw.assets.count)
        var seenAssetPaths: Set<String> = []
        for item in raw.assets {
            let asset = try validateAssetEntry(item)
            guard seenAssetPaths.insert(asset.path).inserted else {
                throw NuxError.invalidManifest("duplicate asset path '\(asset.path)'")
            }
            assets.append(asset)
        }

        var webDomFiles: [NuxManifestFile] = []
        if let webDom = raw.webDom {
            webDomFiles.reserveCapacity(webDom.files.count)
            for item in webDom.files {
                webDomFiles.append(try validateFileEntry(item, label: "webDom.files[]"))
            }
        }

        var seenKeys: [String: (sha256: String, sizeBytes: UInt64)] = [:]
        var totalBytes: UInt64 = 0
        func recordKey(_ key: String, sha256: String, sizeBytes: UInt64) throws {
            if let existing = seenKeys[key] {
                guard NuxSignatureVerifier.utf8Equal(existing.sha256, sha256),
                      existing.sizeBytes == sizeBytes else {
                    throw NuxError.invalidManifest("conflicting declarations for storage key '\(key)'")
                }
                return
            }
            seenKeys[key] = (sha256, sizeBytes)
            let (next, overflow) = totalBytes.addingReportingOverflow(sizeBytes)
            totalBytes = overflow ? UInt64.max : next
        }

        try recordKey(program.key, sha256: program.sha256, sizeBytes: program.sizeBytes)
        for asset in assets {
            try recordKey(asset.key, sha256: asset.sha256, sizeBytes: asset.sizeBytes)
        }
        for file in webDomFiles {
            try recordKey(file.key, sha256: file.sha256, sizeBytes: file.sizeBytes)
        }
        if totalBytes > maxTotalBundleBytes {
            throw NuxError.limitExceeded(
                what: "manifest total declared sizeBytes",
                limit: maxTotalBundleBytes,
                actual: totalBytes
            )
        }

        let minRuntime: NuxManifestMinRuntime? = raw.minRuntime.map {
            NuxManifestMinRuntime(planFormat: $0.planFormat, engineApi: $0.engineApi)
        }

        let capabilities: NuxManifestCapabilities? = raw.capabilities.map { caps in
            NuxManifestCapabilities(
                clientExterns: (caps.clientExterns ?? []).map {
                    NuxManifestExtern(kind: $0.kind, library: $0.library, name: $0.name)
                },
                entryEvents: (caps.entryEvents ?? []).map {
                    NuxManifestEntryEvent(name: $0.name, params: $0.params)
                },
                hasHaptics: caps.hasHaptics ?? false,
                hasModel3d: caps.hasModel3d ?? false,
                hasNativeShaders: caps.hasNativeShaders ?? false,
                hasScripts: caps.hasScripts ?? false,
                libraries: caps.libraries ?? [],
                requiredCapabilities: caps.requiredCapabilities ?? [],
                requiredClientResources: (caps.requiredClientResources ?? []).map {
                    NuxManifestClientResource(name: $0.name, type: $0.type)
                }
            )
        }

        return NuxBundleManifest(
            schema: raw.schema,
            bundleId: raw.bundleId,
            version: raw.version,
            mode: raw.mode,
            createdAt: raw.createdAt,
            expiresAt: raw.expiresAt,
            minRuntime: minRuntime,
            program: program,
            assets: assets,
            webDomFiles: webDomFiles,
            capabilities: capabilities
        )
    }

    /// Enforces runtime floor (`planFormat` in `33...35`, `engineApi <= 4`) and signed policy
    /// checks (`bundleId`, `minimumVersion`, `expiresAt`).
    public func validatePolicy(
        expectedBundleId: String? = nil,
        minimumVersion: UInt64? = nil,
        enforceExpiration: Bool = true,
        clockSkewTolerance: TimeInterval = 300,
        now: Date = Date()
    ) throws {
        guard clockSkewTolerance.isFinite, clockSkewTolerance >= 0 else {
            throw NuxError.invalidTrustPolicy("clockSkewTolerance must be finite and non-negative")
        }
        if let requiredPlanFormat = minRuntime?.planFormat,
           !(Self.minSupportedPlanFormat...Self.supportedPlanFormat).contains(requiredPlanFormat) {
            throw NuxError.unsupportedPlanFormat(
                required: requiredPlanFormat,
                supported: Self.supportedPlanFormat
            )
        }
        if let requiredEngineApi = minRuntime?.engineApi, requiredEngineApi > Self.supportedEngineApi {
            throw NuxError.unsupportedEngineApi(
                required: requiredEngineApi,
                supported: Self.supportedEngineApi
            )
        }
        if let expectedBundleId {
            guard let actual = bundleId, NuxSignatureVerifier.utf8Equal(actual, expectedBundleId) else {
                throw NuxError.bundleIdMismatch(expected: expectedBundleId, actual: bundleId)
            }
        }
        if let minimumVersion {
            guard let actual = version, actual >= minimumVersion else {
                throw NuxError.versionTooLow(minimum: minimumVersion, actual: version)
            }
        }
        if enforceExpiration, let expiresAt {
            guard let expiresSecs = Self.parseRFC3339UTCSeconds(expiresAt) else {
                throw NuxError.invalidManifest("invalid expiresAt timestamp '\(expiresAt)'")
            }
            let nowSecs = Int64(floor(now.timeIntervalSince1970))
            let skewSecs = Int64(min(clockSkewTolerance, Double(Int64.max / 2)))
            let (deadline, overflow) = expiresSecs.addingReportingOverflow(skewSecs)
            let effectiveDeadline = overflow ? Int64.max : deadline
            if nowSecs > effectiveDeadline {
                throw NuxError.expired(expiresAt: expiresAt)
            }
        }
    }

    /// Validates that `planBytes` begins with the `PRMP` magic and a supported plan format (`33...35`).
    package static func validatePlanBinaryHeader(_ planBytes: Data) throws {
        guard planBytes.count >= planPrefixLength else {
            throw NuxError.invalidManifest("plan.bin is truncated (must be at least \(planPrefixLength) bytes)")
        }
        let header = [UInt8](planBytes.prefix(planPrefixLength))
        guard header[0] == planMagic[0],
              header[1] == planMagic[1],
              header[2] == planMagic[2],
              header[3] == planMagic[3] else {
            throw NuxError.invalidManifest("plan.bin missing PRMP binary header magic")
        }
        let formatVersion = Int(UInt16(header[4]) | (UInt16(header[5]) << 8))
        guard (minSupportedPlanFormat...supportedPlanFormat).contains(formatVersion) else {
            throw NuxError.unsupportedPlanFormat(required: formatVersion, supported: supportedPlanFormat)
        }
    }

    /// Returns `true` when a loaded bundle declares the expanded 2-field
    /// `PermissionStatus(state, can_prompt)` shape rather than the legacy
    /// 1-field `PermissionStatus(state)` shape.
    ///
    /// Requires both PRMP format `>= 35` and the `"can_prompt"` field name in
    /// `plan.bin`'s string table so legacy PRMP 33 manifests (which still carry
    /// a `capabilities` object) and pre-Phase-2A PRMP 35 plans stay on the
    /// 1-field shape.
    package static func planIncludesPermissionCanPrompt(
        planBytes: Data,
        manifest: NuxBundleManifest? = nil
    ) -> Bool {
        _ = manifest
        guard planBytes.count >= planPrefixLength else { return true }
        let b4 = UInt16(planBytes[planBytes.startIndex + 4])
        let b5 = UInt16(planBytes[planBytes.startIndex + 5])
        let formatVersion = Int(b4 | (b5 << 8))
        guard formatVersion >= 35 else { return false }
        return planBytes.range(of: Data("can_prompt".utf8)) != nil
    }

    /// Validates a normalized relative path (rejects empty, leading/trailing `/`, `..`, `.`, `\`, NUL, `//`).
    package static func validateRelativePath(_ path: String, label: String) throws {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.hasSuffix("/"),
              !path.contains("\\"),
              !path.contains("\0"),
              !path.contains("//") else {
            throw NuxError.invalidManifest("'\(label)' contains unsafe or non-normalized path '\(path)'")
        }
        for segment in path.split(separator: "/", omittingEmptySubsequences: false) {
            if segment.isEmpty || segment == "." || segment == ".." {
                throw NuxError.invalidManifest("'\(label)' contains unsafe path segment '\(segment)' in '\(path)'")
            }
        }
    }

    package static func isLowercaseSHA256Hex(_ value: String) -> Bool {
        guard value.utf8.count == 64 else { return false }
        return value.utf8.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte)
        }
    }

    /// Parses canonical 20-byte UTC whole-second RFC 3339 (`YYYY-MM-DDTHH:MM:SSZ`)
    /// into Unix epoch seconds. Rejects offsets, fractional seconds, and lowercase `t`/`z`.
    package static func parseRFC3339UTCSeconds(_ input: String) -> Int64? {
        let bytes = Array(input.utf8)
        guard bytes.count == 20,
              bytes[4] == 0x2D, // '-'
              bytes[7] == 0x2D, // '-'
              bytes[10] == 0x54, // 'T'
              bytes[13] == 0x3A, // ':'
              bytes[16] == 0x3A, // ':'
              bytes[19] == 0x5A else { // 'Z'
            return nil
        }
        func digit(_ pos: Int) -> Int64? {
            let b = bytes[pos]
            guard (0x30...0x39).contains(b) else { return nil }
            return Int64(b - 0x30)
        }
        func parse2(_ a: Int, _ b: Int) -> Int64? {
            guard let d0 = digit(a), let d1 = digit(b) else { return nil }
            return d0 * 10 + d1
        }
        guard let y0 = digit(0), let y1 = digit(1), let y2 = digit(2), let y3 = digit(3),
              let month = parse2(5, 6),
              let day = parse2(8, 9),
              let hour = parse2(11, 12),
              let minute = parse2(14, 15),
              let second = parse2(17, 18) else {
            return nil
        }
        let year = y0 * 1000 + y1 * 100 + y2 * 10 + y3
        guard (1...12).contains(month),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second) else {
            return nil
        }
        let maxDay = daysInMonth(year: year, month: month)
        guard (1...maxDay).contains(day) else { return nil }
        let days = daysFromCivil(year: year, month: month, day: day)
        return days * 86_400 + hour * 3_600 + minute * 60 + second
    }

    private static func isLeapYear(_ year: Int64) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
    }

    private static func daysInMonth(year: Int64, month: Int64) -> Int64 {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return isLeapYear(year) ? 29 : 28
        default: return 0
        }
    }

    // Howard Hinnant's civil-from-days inverse (UTC days since 1970-01-01).
    private static func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func validateFileEntry(_ raw: RawManifestFile, label: String) throws -> NuxManifestFile {
        try validateRelativePath(raw.key, label: "\(label).key")
        guard isLowercaseSHA256Hex(raw.sha256) else {
            throw NuxError.invalidManifest("\(label).sha256 must be 64 lowercase hex characters")
        }
        if raw.sizeBytes > maxFileBytes {
            throw NuxError.limitExceeded(what: "\(label).sizeBytes", limit: maxFileBytes, actual: raw.sizeBytes)
        }
        if let contentType = raw.contentType, contentType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw NuxError.invalidManifest("\(label).contentType must be non-empty when present")
        }
        return NuxManifestFile(
            key: raw.key,
            sha256: raw.sha256,
            sizeBytes: raw.sizeBytes,
            contentType: raw.contentType
        )
    }

    private static func validateAssetEntry(_ raw: RawManifestAsset) throws -> NuxManifestAsset {
        try validateRelativePath(raw.path, label: "asset.path")
        guard !raw.kind.isEmpty else {
            throw NuxError.invalidManifest("asset '\(raw.path)' missing kind")
        }
        try validateRelativePath(raw.key, label: "asset.key")
        guard isLowercaseSHA256Hex(raw.sha256) else {
            throw NuxError.invalidManifest("asset '\(raw.path)' has invalid sha256")
        }
        if raw.sizeBytes > maxFileBytes {
            throw NuxError.limitExceeded(what: "asset.sizeBytes", limit: maxFileBytes, actual: raw.sizeBytes)
        }
        guard !raw.contentType.isEmpty else {
            throw NuxError.invalidManifest("asset '\(raw.path)' missing contentType")
        }
        let shaderSpec: NuxShaderSpec?
        if let rawSpec = raw.shaderSpec {
            guard !rawSpec.geometry.isEmpty, !rawSpec.hookKind.isEmpty, !rawSpec.mode.isEmpty else {
                throw NuxError.invalidShaderAsset(
                    path: raw.path,
                    reason: "shaderSpec fields must be non-empty"
                )
            }
            shaderSpec = NuxShaderSpec(
                geometry: rawSpec.geometry,
                hookKind: rawSpec.hookKind,
                mode: rawSpec.mode
            )
        } else {
            shaderSpec = nil
        }
        if NuxSignatureVerifier.utf8Equal(raw.kind, "shader") {
            guard raw.contentType.lowercased() == "application/octet-stream" else {
                throw NuxError.invalidShaderAsset(
                    path: raw.path,
                    reason: "shader asset must use 'application/octet-stream', found '\(raw.contentType)'"
                )
            }
            guard shaderSpec != nil else {
                throw NuxError.invalidShaderAsset(
                    path: raw.path,
                    reason: "shader asset is missing required shaderSpec"
                )
            }
        }
        return NuxManifestAsset(
            path: raw.path,
            kind: raw.kind,
            key: raw.key,
            sha256: raw.sha256,
            sizeBytes: raw.sizeBytes,
            contentType: raw.contentType,
            shaderSpec: shaderSpec
        )
    }
}

// MARK: - Strict Codable Wire Representations

private struct ManifestDynamicKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

private func rejectUnknownKeys<Key: CodingKey & CaseIterable>(
    in decoder: Decoder,
    allowed: Key.Type,
    label: String
) throws -> KeyedDecodingContainer<Key> {
    let present = try decoder.container(keyedBy: ManifestDynamicKey.self).allKeys.map(\.stringValue)
    let allowedSet = Set(Key.allCases.map(\.stringValue))
    for key in present where !allowedSet.contains(key) {
        throw NuxError.invalidManifest("unexpected field '\(key)' in \(label)")
    }
    return try decoder.container(keyedBy: allowed)
}

private struct RawManifestFile: Decodable {
    let key: String
    let sha256: String
    let sizeBytes: UInt64
    let contentType: String?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case key, sha256, sizeBytes, contentType
    }

    init(from decoder: Decoder) throws {
        let c = try rejectUnknownKeys(in: decoder, allowed: CodingKeys.self, label: "file entry")
        key = try c.decode(String.self, forKey: .key)
        sha256 = try c.decode(String.self, forKey: .sha256)
        sizeBytes = try c.decode(UInt64.self, forKey: .sizeBytes)
        contentType = try c.decodeIfPresent(String.self, forKey: .contentType)
    }
}

private struct RawShaderSpec: Decodable {
    let geometry: String
    let hookKind: String
    let mode: String

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case geometry, hookKind, mode
    }

    init(from decoder: Decoder) throws {
        let c = try rejectUnknownKeys(in: decoder, allowed: CodingKeys.self, label: "shaderSpec")
        geometry = try c.decode(String.self, forKey: .geometry)
        hookKind = try c.decode(String.self, forKey: .hookKind)
        mode = try c.decode(String.self, forKey: .mode)
    }
}

private struct RawManifestAsset: Decodable {
    let path: String
    let kind: String
    let key: String
    let sha256: String
    let sizeBytes: UInt64
    let contentType: String
    let shaderSpec: RawShaderSpec?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case path, kind, key, sha256, sizeBytes, contentType, shaderSpec
    }

    init(from decoder: Decoder) throws {
        let c = try rejectUnknownKeys(in: decoder, allowed: CodingKeys.self, label: "asset")
        path = try c.decode(String.self, forKey: .path)
        kind = try c.decode(String.self, forKey: .kind)
        key = try c.decode(String.self, forKey: .key)
        sha256 = try c.decode(String.self, forKey: .sha256)
        sizeBytes = try c.decode(UInt64.self, forKey: .sizeBytes)
        contentType = try c.decode(String.self, forKey: .contentType)
        shaderSpec = try c.decodeIfPresent(RawShaderSpec.self, forKey: .shaderSpec)
    }
}

private struct RawMinRuntime: Decodable {
    let planFormat: Int?
    let engineApi: Int?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case planFormat, engineApi
    }

    init(from decoder: Decoder) throws {
        let c = try rejectUnknownKeys(in: decoder, allowed: CodingKeys.self, label: "minRuntime")
        planFormat = try c.decodeIfPresent(Int.self, forKey: .planFormat)
        engineApi = try c.decodeIfPresent(Int.self, forKey: .engineApi)
    }
}

private struct RawWebDom: Decodable {
    let files: [RawManifestFile]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case files
    }

    init(from decoder: Decoder) throws {
        let c = try rejectUnknownKeys(in: decoder, allowed: CodingKeys.self, label: "webDom")
        files = try c.decode([RawManifestFile].self, forKey: .files)
    }
}

private struct RawCapabilities: Decodable {
    struct RawExtern: Decodable {
        let kind: String
        let library: String?
        let name: String
    }
    struct RawEntryEvent: Decodable {
        let name: String
        let params: [String]
    }
    struct RawClientResource: Decodable {
        let name: String
        let type: String
    }

    let clientExterns: [RawExtern]?
    let entryEvents: [RawEntryEvent]?
    let hasHaptics: Bool?
    let hasModel3d: Bool?
    let hasNativeShaders: Bool?
    let hasScripts: Bool?
    let libraries: [String]?
    let requiredCapabilities: [String]?
    let requiredClientResources: [RawClientResource]?
}

private struct RawCompilerInfo: Decodable {
    let commit: String?
    let name: String?
    let shaderTargets: [String]?
    let version: String?
}

private struct RawManifestV2: Decodable {
    let schema: String
    let bundleId: String?
    let version: UInt64?
    let mode: String?
    let createdAt: String?
    let expiresAt: String?
    let minRuntime: RawMinRuntime?
    let compiler: RawCompilerInfo?
    let program: RawManifestFile
    let assets: [RawManifestAsset]
    let webDom: RawWebDom?
    let capabilities: RawCapabilities?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schema
        case bundleId
        case version
        case mode
        case createdAt
        case expiresAt
        case minRuntime
        case compiler
        case program
        case assets
        case webDom
        case capabilities
    }

    init(from decoder: Decoder) throws {
        let c = try rejectUnknownKeys(in: decoder, allowed: CodingKeys.self, label: "manifest")
        schema = try c.decode(String.self, forKey: .schema)
        bundleId = try c.decodeIfPresent(String.self, forKey: .bundleId)
        if c.contains(.version) {
            // Reject explicit `"version": null` (matches `nux-bundle-verify`).
            if try c.decodeNil(forKey: .version) {
                throw NuxError.invalidManifest("version must be a positive integer when present")
            }
            version = try c.decode(UInt64.self, forKey: .version)
        } else {
            version = nil
        }
        mode = try c.decodeIfPresent(String.self, forKey: .mode)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt)
        minRuntime = try c.decodeIfPresent(RawMinRuntime.self, forKey: .minRuntime)
        compiler = try c.decodeIfPresent(RawCompilerInfo.self, forKey: .compiler)
        program = try c.decode(RawManifestFile.self, forKey: .program)
        assets = try c.decode([RawManifestAsset].self, forKey: .assets)
        webDom = try c.decodeIfPresent(RawWebDom.self, forKey: .webDom)
        capabilities = try c.decodeIfPresent(RawCapabilities.self, forKey: .capabilities)
    }
}
