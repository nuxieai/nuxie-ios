import Foundation

// MARK: - SDK Custom Data Access Policy & Kind

/// Access policy for custom type definitions exposed to end-user SDK clients.
///
/// Mirrors `SdkExposedCustomRecordAccessPolicySchema` in `packages/models/src/schemas/sdk-custom-data.ts`.
/// Internal policies (`private`, `app_read`) are intentionally absent and rejected fail-closed.
public enum SdkCustomRecordAccessPolicy: String, Codable, Equatable, Hashable, Sendable {
    /// Readable only by signed-in end users for records explicitly owned by that customer via `GET /v1/custom-data`.
    case sdkCustomerRead = "sdk_customer_read"
    /// Readable by any app client (including anonymous installs) via `GET /v1/published` and `POST /v1/sync`.
    case sdkPublicRead = "sdk_public_read"
}

/// Structural kind of an SDK-exposed custom type definition or record.
public enum SdkCustomTypeKind: String, Codable, Equatable, Hashable, Sendable {
    case metafield
    case metaobject
}

/// Spine entity kind targeted by a metafield definition or record.
public enum SdkCustomTargetEntityKind: String, Codable, Equatable, Hashable, Sendable {
    case app
    case feature
    case product
    case experience
    case experiment
    case segment
    case customer
}

/// Scalar field type allowed inside custom type `fieldsSchema` entries.
public enum SdkCustomScalarFieldType: String, Codable, Equatable, Hashable, Sendable {
    case string
    case int
    case number
    case boolean
    case timestamp
    case json
}

/// Target kind for reference fields inside custom type `fieldsSchema` entries.
public enum SdkCustomRecordRefTargetKind: String, Codable, Equatable, Hashable, Sendable {
    case feature
    case product
    case experience
    case experiment
    case segment
    case customer
    case customRecord = "custom_record"
}

// MARK: - Custom Field Schema Types

/// Field type descriptor matching `CustomFieldTypeSchema`.
public indirect enum SdkCustomFieldType: Codable, Equatable, Hashable, Sendable {
    case scalar(SdkCustomScalarFieldType)
    case enumeration([String])
    case ref(target: SdkCustomRecordRefTargetKind, metaobjectHandle: String? = nil)
    case list(element: SdkCustomFieldType)

    private enum CodingKeys: String, CodingKey {
        case kind
        case scalar
        case values
        case target
        case metaobjectHandle
        case element
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "scalar":
            let scalar = try container.decode(SdkCustomScalarFieldType.self, forKey: .scalar)
            self = .scalar(scalar)
        case "enum":
            let values = try container.decode([String].self, forKey: .values)
            guard !values.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .values,
                    in: container,
                    debugDescription: "Enum custom field type requires at least one value"
                )
            }
            self = .enumeration(values)
        case "ref":
            let target = try container.decode(SdkCustomRecordRefTargetKind.self, forKey: .target)
            let metaobjectHandle = try container.decodeIfPresent(String.self, forKey: .metaobjectHandle)
            self = .ref(target: target, metaobjectHandle: metaobjectHandle)
        case "list":
            let element = try container.decode(SdkCustomFieldType.self, forKey: .element)
            if case .list = element {
                throw DecodingError.dataCorruptedError(
                    forKey: .element,
                    in: container,
                    debugDescription: "Nested list custom field types are not supported"
                )
            }
            self = .list(element: element)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unsupported custom field type kind: \(kind)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .scalar(let scalar):
            try container.encode("scalar", forKey: .kind)
            try container.encode(scalar, forKey: .scalar)
        case .enumeration(let values):
            try container.encode("enum", forKey: .kind)
            try container.encode(values, forKey: .values)
        case .ref(let target, let metaobjectHandle):
            try container.encode("ref", forKey: .kind)
            try container.encode(target, forKey: .target)
            try container.encodeIfPresent(metaobjectHandle, forKey: .metaobjectHandle)
        case .list(let element):
            try container.encode("list", forKey: .kind)
            try container.encode(element, forKey: .element)
        }
    }
}

/// Field schema entry inside `SdkExposedCustomTypeDefinition.fieldsSchema`.
public struct SdkCustomFieldDefinition: Codable, Equatable, Hashable, Sendable {
    public let key: String
    public let label: String
    public let required: Bool
    public let indexed: Bool
    public let type: SdkCustomFieldType
    public let helpText: String?

    public init(
        key: String,
        label: String,
        required: Bool = false,
        indexed: Bool = false,
        type: SdkCustomFieldType,
        helpText: String? = nil
    ) {
        self.key = key
        self.label = label
        self.required = required
        self.indexed = indexed
        self.type = type
        self.helpText = helpText
    }

    private enum CodingKeys: String, CodingKey {
        case key
        case label
        case required
        case indexed
        case type
        case helpText
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let key = try container.decode(String.self, forKey: .key)
        guard !key.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .key,
                in: container,
                debugDescription: "Custom field definition key must not be empty"
            )
        }
        let label = try container.decode(String.self, forKey: .label)
        guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .label,
                in: container,
                debugDescription: "Custom field definition label must not be empty"
            )
        }
        self.key = key
        self.label = label
        self.required = try container.decodeIfPresent(Bool.self, forKey: .required) ?? false
        self.indexed = try container.decodeIfPresent(Bool.self, forKey: .indexed) ?? false
        self.type = try container.decode(SdkCustomFieldType.self, forKey: .type)
        self.helpText = try container.decodeIfPresent(String.self, forKey: .helpText)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        try container.encode(label, forKey: .label)
        try container.encode(required, forKey: .required)
        try container.encode(indexed, forKey: .indexed)
        try container.encode(type, forKey: .type)
        try container.encodeIfPresent(helpText, forKey: .helpText)
    }
}

// MARK: - Lossless JSON Value

/// Strictly `Sendable`, lossless JSON value carried inside `SdkExposedCustomRecord.values`.
///
/// Object keys (including `snake_case` field keys) are preserved verbatim with zero key conversion.
public indirect enum SdkCustomDataValue: Codable, Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([SdkCustomDataValue])
    case object([String: SdkCustomDataValue])

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case .int(let value) = self { return value }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var arrayValue: [SdkCustomDataValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: SdkCustomDataValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            guard doubleValue.isFinite else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Non-finite number cannot be decoded as SdkCustomDataValue"
                )
            }
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([SdkCustomDataValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: SdkCustomDataValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value for SdkCustomDataValue"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            guard value.isFinite else {
                throw EncodingError.invalidValue(
                    value,
                    EncodingError.Context(
                        codingPath: encoder.codingPath,
                        debugDescription: "Non-finite Double cannot be encoded as JSON"
                    )
                )
            }
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

// MARK: - Exposed Custom Type Definitions & Records

/// SDK-safe metadata projection for a custom type definition exposed to end-user SDKs
/// (`sdk_customer_read` or `sdk_public_read` only).
public struct SdkExposedCustomTypeDefinition: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let kind: SdkCustomTypeKind
    public let targetEntityKind: SdkCustomTargetEntityKind?
    public let namespace: String
    public let handle: String
    public let schemaVersion: Int
    public let fieldsSchema: [SdkCustomFieldDefinition]
    public let accessPolicy: SdkCustomRecordAccessPolicy

    public init(
        id: String,
        kind: SdkCustomTypeKind,
        targetEntityKind: SdkCustomTargetEntityKind?,
        namespace: String,
        handle: String,
        schemaVersion: Int,
        fieldsSchema: [SdkCustomFieldDefinition],
        accessPolicy: SdkCustomRecordAccessPolicy
    ) {
        self.id = id
        self.kind = kind
        self.targetEntityKind = targetEntityKind
        self.namespace = namespace
        self.handle = handle
        self.schemaVersion = schemaVersion
        self.fieldsSchema = fieldsSchema
        self.accessPolicy = accessPolicy
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case targetEntityKind
        case namespace
        case handle
        case schemaVersion
        case fieldsSchema
        case accessPolicy
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let namespace = try container.decode(String.self, forKey: .namespace)
        let handle = try container.decode(String.self, forKey: .handle)
        let schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        let kind = try container.decode(SdkCustomTypeKind.self, forKey: .kind)
        let targetEntityKind = try container.decodeIfPresent(SdkCustomTargetEntityKind.self, forKey: .targetEntityKind)
        let fieldsSchema = try container.decode([SdkCustomFieldDefinition].self, forKey: .fieldsSchema)
        let accessPolicy = try container.decode(SdkCustomRecordAccessPolicy.self, forKey: .accessPolicy)

        guard !id.isEmpty, !namespace.isEmpty, !handle.isEmpty, schemaVersion >= 1, !fieldsSchema.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .id,
                in: container,
                debugDescription: "Invalid SDK custom type definition identifiers, schemaVersion, or fieldsSchema"
            )
        }
        guard Self.isScopeValid(
            kind: kind,
            targetEntityKind: targetEntityKind,
            fieldsSchema: fieldsSchema,
            accessPolicy: accessPolicy
        ) else {
            throw DecodingError.dataCorruptedError(
                forKey: .accessPolicy,
                in: container,
                debugDescription: "Invalid accessPolicy scope for custom type definition \(id)"
            )
        }

        self.id = id
        self.kind = kind
        self.targetEntityKind = targetEntityKind
        self.namespace = namespace
        self.handle = handle
        self.schemaVersion = schemaVersion
        self.fieldsSchema = fieldsSchema
        self.accessPolicy = accessPolicy
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(targetEntityKind, forKey: .targetEntityKind)
        try container.encode(namespace, forKey: .namespace)
        try container.encode(handle, forKey: .handle)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(fieldsSchema, forKey: .fieldsSchema)
        try container.encode(accessPolicy, forKey: .accessPolicy)
    }

    package var isScopeValid: Bool {
        !fieldsSchema.isEmpty && Self.isScopeValid(
            kind: kind,
            targetEntityKind: targetEntityKind,
            fieldsSchema: fieldsSchema,
            accessPolicy: accessPolicy
        )
    }

    package var uniqueRequiredCustomerOwnerFieldKey: String? {
        guard kind == .metaobject else { return nil }
        return Self.findUniqueRequiredCustomerOwnerFieldKey(in: fieldsSchema)
    }

    private static func findUniqueRequiredCustomerOwnerFieldKey(
        in fieldsSchema: [SdkCustomFieldDefinition]
    ) -> String? {
        var found: String?
        for field in fieldsSchema where field.required {
            if case .ref(let target, _) = field.type, target == .customer {
                if found != nil {
                    return nil
                }
                guard !field.key.isEmpty else { return nil }
                found = field.key
            }
        }
        return found
    }

    private static func isScopeValid(
        kind: SdkCustomTypeKind,
        targetEntityKind: SdkCustomTargetEntityKind?,
        fieldsSchema: [SdkCustomFieldDefinition],
        accessPolicy: SdkCustomRecordAccessPolicy
    ) -> Bool {
        switch kind {
        case .metafield:
            guard let target = targetEntityKind else { return false }
            switch accessPolicy {
            case .sdkPublicRead:
                // Customer metafields can never be exposed as public records.
                return target != .customer
            case .sdkCustomerRead:
                return target == .customer
            }
        case .metaobject:
            guard targetEntityKind == nil else { return false }
            switch accessPolicy {
            case .sdkPublicRead:
                return true
            case .sdkCustomerRead:
                return findUniqueRequiredCustomerOwnerFieldKey(in: fieldsSchema) != nil
            }
        }
    }
}

/// Published non-deleted custom record or metafield value projected for end-user SDK consumption.
public struct SdkExposedCustomRecord: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let definitionId: String
    public let definitionSchemaVersion: Int
    public let namespace: String
    public let handle: String
    public let recordKind: SdkCustomTypeKind
    public let targetEntityKind: SdkCustomTargetEntityKind?
    public let targetEntityId: String?
    public let recordHandle: String?
    public let values: [String: SdkCustomDataValue]
    public let revision: Int

    public init(
        id: String,
        definitionId: String,
        definitionSchemaVersion: Int,
        namespace: String,
        handle: String,
        recordKind: SdkCustomTypeKind,
        targetEntityKind: SdkCustomTargetEntityKind?,
        targetEntityId: String?,
        recordHandle: String?,
        values: [String: SdkCustomDataValue],
        revision: Int
    ) {
        self.id = id
        self.definitionId = definitionId
        self.definitionSchemaVersion = definitionSchemaVersion
        self.namespace = namespace
        self.handle = handle
        self.recordKind = recordKind
        self.targetEntityKind = targetEntityKind
        self.targetEntityId = targetEntityId
        self.recordHandle = recordHandle
        self.values = values
        self.revision = revision
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case definitionId
        case definitionSchemaVersion
        case namespace
        case handle
        case recordKind
        case targetEntityKind
        case targetEntityId
        case recordHandle
        case values
        case revision
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let definitionId = try container.decode(String.self, forKey: .definitionId)
        let definitionSchemaVersion = try container.decode(Int.self, forKey: .definitionSchemaVersion)
        let namespace = try container.decode(String.self, forKey: .namespace)
        let handle = try container.decode(String.self, forKey: .handle)
        let recordKind = try container.decode(SdkCustomTypeKind.self, forKey: .recordKind)
        let targetEntityKind = try container.decodeIfPresent(SdkCustomTargetEntityKind.self, forKey: .targetEntityKind)
        let targetEntityId = try container.decodeIfPresent(String.self, forKey: .targetEntityId)
        let recordHandle = try container.decodeIfPresent(String.self, forKey: .recordHandle)
        let values = try container.decode([String: SdkCustomDataValue].self, forKey: .values)
        let revision = try container.decode(Int.self, forKey: .revision)

        guard !id.isEmpty,
              !definitionId.isEmpty,
              !namespace.isEmpty,
              !handle.isEmpty,
              definitionSchemaVersion >= 1,
              revision >= 1 else {
            throw DecodingError.dataCorruptedError(
                forKey: .id,
                in: container,
                debugDescription: "Invalid SDK custom record identifiers or revision"
            )
        }

        self.id = id
        self.definitionId = definitionId
        self.definitionSchemaVersion = definitionSchemaVersion
        self.namespace = namespace
        self.handle = handle
        self.recordKind = recordKind
        self.targetEntityKind = targetEntityKind
        self.targetEntityId = targetEntityId
        self.recordHandle = recordHandle
        self.values = values
        self.revision = revision
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(definitionId, forKey: .definitionId)
        try container.encode(definitionSchemaVersion, forKey: .definitionSchemaVersion)
        try container.encode(namespace, forKey: .namespace)
        try container.encode(handle, forKey: .handle)
        try container.encode(recordKind, forKey: .recordKind)
        try container.encode(targetEntityKind, forKey: .targetEntityKind)
        try container.encode(targetEntityId, forKey: .targetEntityId)
        try container.encode(recordHandle, forKey: .recordHandle)
        try container.encode(values, forKey: .values)
        try container.encode(revision, forKey: .revision)
    }
}

// MARK: - Filter

/// Optional filter for querying published or customer-scoped SDK custom data.
public struct SdkCustomDataFilter: Codable, Equatable, Hashable, Sendable {
    public let definitionId: String?
    public let namespace: String?
    public let handle: String?

    public init(
        definitionId: String? = nil,
        namespace: String? = nil,
        handle: String? = nil
    ) {
        self.definitionId = definitionId
        self.namespace = namespace
        self.handle = handle
    }

    private static let maxParamBytes = 256

    package func matches(definitionId candidateId: String, namespace candidateNamespace: String, handle candidateHandle: String) -> Bool {
        if let definitionId, candidateId != definitionId {
            return false
        }
        if let namespace, candidateNamespace != namespace {
            return false
        }
        if let handle, candidateHandle != handle {
            return false
        }
        return true
    }

    /// Validates filter constraints matching `apps/nuxie-device/src/custom_data.rs`
    /// before issuing a network request.
    package func validateForServerRequest() throws {
        if let definitionId {
            try Self.validateParam(definitionId, name: "definition_id")
        }
        if let namespace {
            try Self.validateParam(namespace, name: "namespace")
        }
        if let handle {
            try Self.validateParam(handle, name: "handle")
            if namespace == nil {
                throw SdkCustomDataError.badRequest(message: "handle requires namespace")
            }
        }
    }

    private static func validateParam(_ value: String, name: String) throws {
        if value.utf8.contains(0) {
            throw SdkCustomDataError.badRequest(message: "\(name) holds a NUL character")
        }
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw SdkCustomDataError.badRequest(message: "\(name) must not be empty")
        }
        if value.utf8.count > maxParamBytes {
            throw SdkCustomDataError.badRequest(message: "\(name) is too long")
        }
    }
}

// MARK: - Public & Customer Custom Data Projections

private struct LossyDecodable<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) {
        self.value = try? T(from: decoder)
    }
}

/// App-wide public/anonymous SDK custom-data projection delivered on `GET /v1/published`
/// and `POST /v1/sync`'s `published.sdk_custom_data`.
///
/// Enforces fail-closed defense-in-depth invariants:
/// - `definitions` contains only valid `sdk_public_read` and `sdk_customer_read` definitions.
/// - `publicRecords` contains only records whose definition has `accessPolicy == .sdkPublicRead`.
public struct SdkPublicCustomData: Codable, Equatable, Hashable, Sendable {
    public let definitions: [SdkExposedCustomTypeDefinition]
    public let publicRecords: [SdkExposedCustomRecord]

    public init(
        definitions: [SdkExposedCustomTypeDefinition],
        publicRecords: [SdkExposedCustomRecord]
    ) {
        let filteredDefs = definitions.filter(\.isScopeValid)
        let publicDefsById = Dictionary(
            filteredDefs
                .filter { $0.accessPolicy == .sdkPublicRead }
                .map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let filteredRecords = publicRecords.filter { record in
            guard let def = publicDefsById[record.definitionId] else {
                return false
            }
            guard record.recordKind == def.kind,
                  record.namespace == def.namespace,
                  record.handle == def.handle,
                  record.targetEntityKind == def.targetEntityKind else {
                return false
            }
            if record.recordKind == .metafield {
                guard record.targetEntityKind != .customer,
                      let targetId = record.targetEntityId,
                      !targetId.isEmpty else {
                    return false
                }
            }
            return true
        }
        self.definitions = filteredDefs
        self.publicRecords = filteredRecords
    }

    private enum CodingKeys: String, CodingKey {
        case definitions
        case publicRecords
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawDefinitions = try container.decode([LossyDecodable<SdkExposedCustomTypeDefinition>].self, forKey: .definitions)
        let rawRecords = try container.decode([LossyDecodable<SdkExposedCustomRecord>].self, forKey: .publicRecords)
        self.init(
            definitions: rawDefinitions.compactMap(\.value),
            publicRecords: rawRecords.compactMap(\.value)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(definitions, forKey: .definitions)
        try container.encode(publicRecords, forKey: .publicRecords)
    }

    package func filteredDefinitions(_ filter: SdkCustomDataFilter?) -> [SdkExposedCustomTypeDefinition] {
        guard let filter else { return definitions }
        return definitions.filter {
            filter.matches(definitionId: $0.id, namespace: $0.namespace, handle: $0.handle)
        }
    }

    package func filteredPublicRecords(_ filter: SdkCustomDataFilter?) -> [SdkExposedCustomRecord] {
        guard let filter else { return publicRecords }
        return publicRecords.filter {
            filter.matches(definitionId: $0.definitionId, namespace: $0.namespace, handle: $0.handle)
        }
    }
}

/// Authenticated end-user customer-scoped SDK custom-data projection returned by `GET /v1/custom-data`.
///
/// Enforces fail-closed defense-in-depth invariants:
/// - `definitions` contains only `sdk_customer_read` definitions.
/// - `records` contains only records matching a `sdk_customer_read` definition owned by `customerId`.
public struct SdkCustomerCustomData: Codable, Equatable, Hashable, Sendable {
    public let customerId: String
    public let definitions: [SdkExposedCustomTypeDefinition]
    public let records: [SdkExposedCustomRecord]

    public init(
        customerId: String,
        definitions: [SdkExposedCustomTypeDefinition],
        records: [SdkExposedCustomRecord]
    ) {
        let filteredDefs = definitions.filter { $0.accessPolicy == .sdkCustomerRead && $0.isScopeValid }
        let customerDefsById = Dictionary(
            filteredDefs.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let filteredRecords = records.filter { record in
            guard let def = customerDefsById[record.definitionId] else {
                return false
            }
            guard record.recordKind == def.kind,
                  record.namespace == def.namespace,
                  record.handle == def.handle else {
                return false
            }
            switch record.recordKind {
            case .metafield:
                return record.targetEntityKind == .customer
                    && IdentityService.utf8Equal(record.targetEntityId, customerId)
            case .metaobject:
                guard let ownerKey = def.uniqueRequiredCustomerOwnerFieldKey else {
                    return false
                }
                return IdentityService.utf8Equal(record.values[ownerKey]?.stringValue, customerId)
            }
        }
        self.customerId = customerId
        self.definitions = filteredDefs
        self.records = filteredRecords
    }

    private enum CodingKeys: String, CodingKey {
        case customerId
        case definitions
        case records
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let customerId = try container.decode(String.self, forKey: .customerId)
        guard !customerId.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .customerId,
                in: container,
                debugDescription: "SdkCustomerCustomData customerId must not be empty"
            )
        }
        let rawDefinitions = try container.decode([LossyDecodable<SdkExposedCustomTypeDefinition>].self, forKey: .definitions)
        let rawRecords = try container.decode([LossyDecodable<SdkExposedCustomRecord>].self, forKey: .records)
        self.init(
            customerId: customerId,
            definitions: rawDefinitions.compactMap(\.value),
            records: rawRecords.compactMap(\.value)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(customerId, forKey: .customerId)
        try container.encode(definitions, forKey: .definitions)
        try container.encode(records, forKey: .records)
    }
}

// MARK: - Typed Error Surface

/// Typed errors surfaced by `NuxieSDK.fetchCustomData(filter:proof:)`.
public enum SdkCustomDataError: LocalizedError, Equatable, Sendable {
    /// The install is unknown or anonymous (`401 signed_in_customer_required`).
    case signedInCustomerRequired
    /// App identity verification is required and no valid proof or verified install was presented (`401 identity_proof_required`).
    case identityProofRequired
    /// The supplied `X-Nuxie-Identity-Proof` header was malformed, expired, or invalid (`401 invalid_identity_proof`).
    case invalidIdentityProof
    /// Explicit filter targeted a `sdk_public_read` definition via `GET /v1/custom-data` (`403 sdk_custom_record_access_denied`).
    case accessDenied
    /// The install was deleted / tombstoned (`410 Gone`).
    case installDeleted
    /// The customer/install moved to another region (`421 Misdirected Request`).
    case regionMoved(region: Int, home: URL)
    /// Draft snapshot predates SDK custom-data snapshots and must be rebuilt (`503 draft_snapshot_sdk_custom_data_unavailable`).
    case draftSnapshotUnavailable(retryAfter: TimeInterval?)
    /// Invalid client filter or malformed request (`400 Bad Request`).
    case badRequest(message: String)
    /// Active customer identity changed or `reset()` occurred while the fetch was in flight.
    case identityChangedInFlight
    /// Other non-2xx HTTP response returned by the server.
    case httpError(statusCode: Int, message: String)
    /// Local transport, timeout, URL, or response decoding failure.
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .signedInCustomerRequired:
            return "A signed-in customer is required to fetch customer custom data"
        case .identityProofRequired:
            return "A signed customer identity proof is required"
        case .invalidIdentityProof:
            return "The supplied customer identity proof is invalid or expired"
        case .accessDenied:
            return "Custom record access denied for the requested definition"
        case .installDeleted:
            return "This install has been deleted (410 Gone)"
        case .regionMoved(let region, let home):
            return "Install moved to region \(region) at \(home.absoluteString)"
        case .draftSnapshotUnavailable(let retryAfter):
            if let retryAfter {
                return "Draft custom-data snapshot unavailable; retry after \(Int(retryAfter.rounded()))s"
            }
            return "Draft custom-data snapshot unavailable"
        case .badRequest(let message):
            return "Invalid custom data request: \(message)"
        case .identityChangedInFlight:
            return "Custom data request aborted because the active customer identity changed while in flight"
        case .httpError(let statusCode, let message):
            return "Custom data HTTP \(statusCode): \(message)"
        case .networkError(let message):
            return "Custom data network error: \(message)"
        }
    }

    package static func from(_ error: Error) -> SdkCustomDataError {
        if let customError = error as? SdkCustomDataError {
            return customError
        }
        if let coordError = error as? SyncCoordinatorError {
            switch coordError {
            case .tombstoned:
                return .installDeleted
            case .installResetInFlight, .identityChangedInFlight:
                return .identityChangedInFlight
            }
        }
        if let apiError = error as? NuxieSyncApiError {
            switch apiError {
            case .signedInCustomerRequired:
                return .signedInCustomerRequired
            case .identityProofRequired:
                return .identityProofRequired
            case .invalidIdentityProof:
                return .invalidIdentityProof
            case .customDataAccessDenied:
                return .accessDenied
            case .gone:
                return .installDeleted
            case .moved(let region, let home, _):
                return .regionMoved(region: region, home: home)
            case .draftSnapshotUnavailable(let retryAfter, _):
                return .draftSnapshotUnavailable(retryAfter: retryAfter)
            case .badRequest(let message):
                return .badRequest(message: message)
            case .unauthorized(let message):
                return .httpError(statusCode: 401, message: message)
            case .previewOverrideDisabled(let message), .previewSessionRequired(let message):
                return .httpError(statusCode: 403, message: message)
            case .notFound(let message):
                return .httpError(statusCode: 404, message: message)
            case .syncGap(_, let message),
                 .syncFirstRequired(let message),
                 .conflict(let message, _, _),
                 .draftBuildRequired(let message):
                return .httpError(statusCode: 409, message: message)
            case .previewSessionEnded(_, let message):
                return .httpError(statusCode: 410, message: message)
            case .payloadTooLarge(let message):
                return .httpError(statusCode: 413, message: message)
            case .rateLimited(_, let message):
                return .httpError(statusCode: 429, message: message)
            case .serviceUnavailable(_, let message):
                return .httpError(statusCode: 503, message: message)
            case .httpError(let statusCode, let message, _):
                return .httpError(statusCode: statusCode, message: message)
            case .invalidURL, .invalidResponse, .timeout, .decodingError, .transportError:
                return .networkError(apiError.localizedDescription)
            }
        }
        return .networkError(error.localizedDescription)
    }
}
