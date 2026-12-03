#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
import Foundation
import Metal
import NuxieRuntime
import QuartzCore

/// Product-owned player policy. The native wrapper receives only the resolved
/// generic selector and never learns what a Nuxie screen means.
enum ExperienceInteractivePlayerSelection: Equatable, Sendable {
    case defaultScene
    case defaultSceneWithInputStateMachine(String)
    case staticArtboard
    case stateMachine(String)
    case linearAnimation(String)
}

indirect enum ExperienceInteractiveValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case bytes(Data)
    case list([ExperienceInteractiveValue])
    case object([ExperienceInteractiveField])

    subscript(key: String) -> ExperienceInteractiveValue? {
        guard case .object(let fields) = self else { return nil }
        return fields.first(where: { $0.key == key })?.value
    }
}

struct ExperienceInteractiveField: Equatable, Sendable {
    let key: String
    let value: ExperienceInteractiveValue
}

struct ExperienceInteractiveReportedEvent: Equatable, Sendable {
    let localIndex: Int
    let coreType: UInt32
    let name: String
    let url: String
    let target: String
    let delay: Float
    let properties: [ExperienceInteractiveField]
    var sourceRejection: String? = nil
    var resolvedSource: ExperienceResolvedEventSource? = nil
    /// The signed alias of the view model instance the runtime reported the
    /// event from, as its source; never one of the event's properties.
    var sourceInstanceAlias: String? = nil
}

enum ExperienceInteractiveViewModelValue: Equatable, Sendable {
    case unsupported
    case bytes(Data)
    case number(Float)
    case bool(Bool)
    case integer(UInt64)
    case referencedInstance(UInt64)
    case list([UInt64])
}

struct ExperienceInteractiveViewModelChange: Equatable, Sendable {
    enum Origin: Equatable, Sendable {
        case caller
        case runtime
    }

    let origin: Origin
    let correlationID: UInt64
    let ownerInstanceID: UInt64
    let propertyIndex: Int
    let value: ExperienceInteractiveViewModelValue
}

struct ExperienceInteractiveResolvedViewModelChange: Equatable, Sendable {
    let origin: ExperienceInteractiveViewModelChange.Origin
    let correlationID: UInt64
    let viewModelName: String
    let instanceID: String?
    let instanceName: String?
    let path: String
    let value: ExperienceInteractiveValue
    let isTrigger: Bool
}

struct ExperienceInteractiveViewModelReference: RawRepresentable, Hashable, Sendable {
    let rawValue: UInt64

    init?(rawValue: UInt64) {
        guard rawValue != 0 else { return nil }
        self.rawValue = rawValue
    }
}

struct ExperienceInteractiveViewModelIdentity: Hashable, Sendable {
    let viewModelName: String
    let instanceID: String?
    let instanceName: String?

    init(
        viewModelName: String,
        instanceID: String?,
        instanceName: String? = nil
    ) {
        self.viewModelName = viewModelName
        self.instanceID = instanceID
        self.instanceName = instanceName
    }
}

enum ExperienceInteractiveStateMutation: Equatable, Sendable {
    case setString(ExperienceInteractiveViewModelReference, path: String, value: Data)
    case setNumber(ExperienceInteractiveViewModelReference, path: String, value: Float)
    case setBool(ExperienceInteractiveViewModelReference, path: String, value: Bool)
    case setColor(ExperienceInteractiveViewModelReference, path: String, value: UInt32)
    case setEnumeration(ExperienceInteractiveViewModelReference, path: String, value: UInt64)
    case fireTrigger(ExperienceInteractiveViewModelReference, path: String)
    case setListIndex(ExperienceInteractiveViewModelReference, path: String, value: UInt64)
    case setImage(ExperienceInteractiveViewModelReference, path: String, value: UInt64)
    case setViewModel(
        ExperienceInteractiveViewModelReference,
        path: String,
        value: ExperienceInteractiveViewModelReference
    )
    case listInsert(
        ExperienceInteractiveViewModelReference,
        path: String,
        index: Int,
        value: ExperienceInteractiveViewModelReference
    )
    case listRemove(ExperienceInteractiveViewModelReference, path: String, index: Int)
    case listSwap(
        ExperienceInteractiveViewModelReference,
        path: String,
        first: Int,
        second: Int
    )
    case listMove(
        ExperienceInteractiveViewModelReference,
        path: String,
        from: Int,
        to: Int
    )
    case listSet(
        ExperienceInteractiveViewModelReference,
        path: String,
        index: Int,
        value: ExperienceInteractiveViewModelReference
    )
    case listClear(ExperienceInteractiveViewModelReference, path: String)
}

struct ExperienceInteractiveMutationResult: Equatable, Sendable {
    let appliedCount: Int
    let correlationID: UInt64
    let effects: [ExperienceInteractiveEffect]
}

struct ExperienceInteractiveViewModelSnapshot: Equatable, Sendable {
    struct Instance: Equatable, Sendable {
        let id: UInt64
        let schemaIndex: Int
        let valueRange: Range<Int>
    }

    struct Value: Equatable, Sendable {
        let ownerInstanceID: UInt64
        let propertyIndex: Int
        let name: String
        let value: ExperienceInteractiveViewModelValue
    }

    let rootInstanceID: UInt64
    let instances: [Instance]
    let values: [Value]
}

struct ExperienceInteractiveHostCommand: Equatable, Sendable {
    let name: String
    let payload: ExperienceInteractiveValue
}

enum ExperienceInteractiveEffectKind: Equatable, Sendable {
    /// A signed control invocation is distinguished at the native projection
    /// boundary by its authored event name or the compiler's reserved generated
    /// interaction envelope, never by an ordinary event's arbitrary payload key.
    case controlAction(actionId: String, event: ExperienceInteractiveReportedEvent)
    case reportedEvent(ExperienceInteractiveReportedEvent)
    case viewModelChange(ExperienceInteractiveViewModelChange)
    case journeyEvent(name: String, payload: ExperienceInteractiveValue)
    case hostCommand(name: String, payload: ExperienceInteractiveValue)
    case rejectedHostCommand(name: String, reason: String)
}

/// One monotonically ordered product effect. Callers route the returned array
/// only after the native transaction and the complete Swift projection both
/// succeed, preventing valid prefixes from escaping a failed operation.
struct ExperienceInteractiveEffect: Equatable, Sendable {
    let sequence: UInt64
    let correlationID: UInt64
    let kind: ExperienceInteractiveEffectKind
    var responseSave: ExperienceResponseSaveRequest? = nil
}

/// Serializes an async operation through its complete projection phase. An
/// actor alone is reentrant at `await`; this gate keeps a later native call
/// from overtaking the earlier call's product-side commit.
actor ExperienceInteractiveOperationGate {
    private var isHeld = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<Value: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Value
    ) async rethrows -> Value {
        await acquire()
        do {
            let value = try await operation()
            release()
            return value
        } catch {
            release()
            throw error
        }
    }

    private func acquire() async {
        guard isHeld else {
            isHeld = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        guard !waiters.isEmpty else {
            isHeld = false
            return
        }
        waiters.removeFirst().resume()
    }
}

struct ExperienceInteractiveStepResult: Equatable, Sendable {
    let keepGoing: Bool
    let pointerHits: [ExperienceInteractivePointerHit]
    var focusState: NuxieNativeFocusState? = nil
    let effects: [ExperienceInteractiveEffect]
    // A row-initiated advance owns the effects of the whole page.
    var pageStep: ExperienceInteractivePage.Step? = nil
}

enum ExperienceInteractiveInput: Equatable, Sendable {
    case bool(name: String, value: Bool)
    case number(name: String, value: Float)
    case trigger(name: String)
}

enum ExperienceInteractivePointerKind: Equatable, Sendable {
    case down
    case move
    case up
    case exit
}

struct ExperienceInteractivePointerEvent: Equatable, Sendable {
    let kind: ExperienceInteractivePointerKind
    let x: Float
    let y: Float
    let pointerID: Int32
    let timestamp: Float

    init(
        kind: ExperienceInteractivePointerKind,
        x: Float,
        y: Float,
        pointerID: Int32 = 0,
        timestamp: Float = 0
    ) {
        self.kind = kind
        self.x = x
        self.y = y
        self.pointerID = pointerID
        self.timestamp = timestamp
    }
}

enum ExperienceInteractivePointerHit: Equatable, Sendable {
    case none
    case hit
    case opaque
}

struct ExperienceInteractiveMetalDevice: @unchecked Sendable {
    let value: any MTLDevice
}

struct ExperienceInteractiveDrawable: @unchecked Sendable {
    let value: any CAMetalDrawable

    init(_ value: any CAMetalDrawable) {
        self.value = value
    }
}

enum ExperienceInteractiveRenderDisposition: Equatable, Sendable {
    case none
    case presented
    case skippedZeroSize
    case skippedTimeout
    case skippedOccluded
    case reconfigured
    case recreated
    case deviceLost
    case outOfMemory
}

enum ExperienceInteractiveRendererHealth: Equatable, Sendable {
    case healthy
    case deviceLost
    case outOfMemory
    case failed
}

/// Immutable text state copied under the same occurrence lock as its native step.
struct ExperienceInteractiveTextFrame: Sendable {
    let snapshot: ExperienceInteractiveViewModelSnapshot?
    let geometry: NuxieNativeTextGeometryCapture
}

struct ExperienceInteractiveVideoCaption: Sendable, Equatable {
    let componentID: Int
    let language: String
    let text: String
}

struct ExperienceInteractiveRenderedFrame: Sendable {
    let outcome: ExperienceInteractiveRenderOutcome
    let semantics: NuxieNativeSemanticCapture?
    let text: ExperienceInteractiveTextFrame?
    let captions: [ExperienceInteractiveVideoCaption]?
}

struct ExperienceInteractiveRenderOutcome: Equatable, Sendable {
    let disposition: ExperienceInteractiveRenderDisposition
    let health: ExperienceInteractiveRendererHealth
    let pixelWidth: UInt32
    let pixelHeight: UInt32
    let drawCalls: UInt64
}

enum ExperienceInteractiveScreenError: LocalizedError, Equatable, Sendable {
    case screenNotFound(String)
    case journeyScreenNotFound(String)
    case invalidScreen(String)
    case assetContract(String)
    case systemFontPreparation(String, ExperienceRuntimeSystemFontProvider.Failure)
    case stateContract(String)
    case textInputNotFound(String)
    case textInputNotEditable(String)

    var systemFontFailureCode: String? {
        guard case .systemFontPreparation(_, let failure) = self else { return nil }
        switch failure {
        case .unsupportedRequest: return "system_font.unsupported_request"
        case .unavailableFace: return "system_font.face_unavailable"
        case .unavailableTables: return "system_font.tables_unavailable"
        case .unusableData: return "system_font.data_unusable"
        }
    }

    var errorDescription: String? {
        switch self {
        case .screenNotFound(let id): "Experience screen not found: \(id)"
        case .journeyScreenNotFound(let id): "Journey screen not found: \(id)"
        case .invalidScreen(let reason): "Invalid experience screen: \(reason)"
        case .assetContract(let reason): "Experience asset contract: \(reason)"
        case .systemFontPreparation(let name, let failure): "System font preparation failed: \(name) (\(failure.rawValue))"
        case .stateContract(let reason): "Experience state contract: \(reason)"
        case .textInputNotFound(let id): "Experience text input not found: \(id)"
        case .textInputNotEditable(let id): "Experience text input is not editable: \(id)"
        }
    }
}

/// The product policy half of the module. It consumes generic native trees and
/// signed declaration sets without introducing a second protocol graph.
struct ExperienceInteractiveEffectRouter: Sendable {
    private(set) var nextSequence: UInt64 = 0

    mutating func project(
        reportedEvents: [ExperienceInteractiveReportedEvent],
        viewModelChanges: [ExperienceInteractiveViewModelChange],
        hostCommands: [ExperienceInteractiveHostCommand],
        controlActionIds: Set<String> = [],
        declaredEventNames: Set<String>,
        correlationID: UInt64
    ) -> [ExperienceInteractiveEffect] {
        var staged: [ExperienceInteractiveEffectKind] = []
        staged.reserveCapacity(
            reportedEvents.count + viewModelChanges.count + hostCommands.count
        )
        staged.append(contentsOf: viewModelChanges.map {
            .viewModelChange($0)
        })
        staged.append(contentsOf: reportedEvents.map { event in
            interpret(event, controlActionIds: controlActionIds)
        })
        staged.append(contentsOf: hostCommands.map {
            interpret(
                $0,
                declaredEventNames: declaredEventNames
            )
        })

        let firstSequence = nextSequence
        let effects = staged.enumerated().map { offset, kind in
            let effectCorrelation: UInt64
            if case .viewModelChange(let change) = kind {
                effectCorrelation = change.correlationID
            } else {
                effectCorrelation = correlationID
            }
            return ExperienceInteractiveEffect(
                sequence: firstSequence + UInt64(offset),
                correlationID: effectCorrelation,
                kind: kind
            )
        }
        nextSequence += UInt64(effects.count)
        return effects
    }

    private func interpret(
        _ event: ExperienceInteractiveReportedEvent,
        controlActionIds: Set<String>
    ) -> ExperienceInteractiveEffectKind {
        if !event.url.isEmpty && event.name != "Nuxie Interaction" { return .reportedEvent(event) }
        if let reason = event.sourceRejection {
            return .rejectedHostCommand(name: event.name, reason: reason)
        }
        guard event.name == "Nuxie Interaction" else {
            return controlActionIds.contains(event.name)
                ? .controlAction(actionId: event.name, event: event)
                : .reportedEvent(event)
        }

        // The publisher's generated listener carries its signed control ID in
        // this reserved envelope. Do not infer controls from analytics payloads
        // or let ambiguous property keys reach the downstream dictionary adapter.
        let keys = event.properties.map(\.key)
        guard event.coreType == 128, event.url.isEmpty, event.target.isEmpty,
              Set(keys).count == keys.count else {
            return .rejectedHostCommand(name: event.name, reason: "invalid generated control envelope")
        }
        let fields = Dictionary(uniqueKeysWithValues: event.properties.map { ($0.key, $0.value) })
        for key in ["nuxieTrigger", "actionId", "componentId"] +
            (fields["instanceId"] == nil ? [] : ["instanceId"]) {
            guard let value = Self.generatedIdentityString(fields[key]),
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .rejectedHostCommand(name: event.name, reason: "invalid generated control identity")
            }
        }
        guard let actionId = Self.generatedIdentityString(fields["actionId"]),
              controlActionIds.contains(actionId) else {
            return .rejectedHostCommand(name: event.name, reason: "undeclared generated control action")
        }
        return .controlAction(actionId: actionId, event: event)
    }

    private static func generatedIdentityString(_ value: ExperienceInteractiveValue?) -> String? {
        // Native string fields are lossless ABI bytes; unlike String(decoding:),
        // this initializer rejects invalid UTF-8 instead of repairing identity.
        switch value {
        case .string(let value): value
        case .bytes(let value): String(data: value, encoding: .utf8)
        default: nil
        }
    }

    private func interpret(
        _ command: ExperienceInteractiveHostCommand,
        declaredEventNames: Set<String>
    ) -> ExperienceInteractiveEffectKind {
        switch command.name {
        case "$navigate":
            // Screens emit events; Journey Routes are the sole navigation authority.
            return .rejectedHostCommand(
                name: command.name,
                reason: "screens emit events; Journey Routes own navigation"
            )
        default:
            if declaredEventNames.contains(command.name) {
                return .journeyEvent(name: command.name, payload: command.payload)
            }
            return .hostCommand(name: command.name, payload: command.payload)
        }
    }
}

struct ExperienceInteractiveListIdentity: Hashable, Sendable {
    let owner: ExperienceInteractiveViewModelReference
    let path: String
}

struct ExperienceInteractiveTrackedListPlanner: Sendable {
    private(set) var itemsByList:
        [ExperienceInteractiveListIdentity: [ExperienceInteractiveViewModelReference]]

    init(
        itemsByList:
            [ExperienceInteractiveListIdentity: [ExperienceInteractiveViewModelReference]] = [:]
    ) {
        self.itemsByList = itemsByList
    }

    mutating func replaceItems(
        _ replacements: [ExperienceInteractiveViewModelReference:
            ExperienceInteractiveViewModelReference],
        in identity: ExperienceInteractiveListIdentity
    ) {
        guard let items = itemsByList[identity] else { return }
        itemsByList[identity] = items.map { replacements[$0] ?? $0 }
    }

    mutating func replaceItems(
        _ replacements: [ExperienceInteractiveViewModelReference:
            ExperienceInteractiveViewModelReference]
    ) {
        var replaced: [ExperienceInteractiveListIdentity:
            [ExperienceInteractiveViewModelReference]] = [:]
        for (identity, items) in itemsByList {
            let newIdentity = ExperienceInteractiveListIdentity(
                owner: replacements[identity.owner] ?? identity.owner,
                path: identity.path
            )
            replaced[newIdentity] = items.map { replacements[$0] ?? $0 }
        }
        itemsByList = replaced
    }

    mutating func expand(
        _ mutations: [ExperienceInteractiveStateMutation],
        schemaIndexByReference: [ExperienceInteractiveViewModelReference: Int],
        listIndexPathsBySchema: [Int: [String]],
        settableReferences: Set<ExperienceInteractiveViewModelReference>
    ) throws -> [ExperienceInteractiveStateMutation] {
        var result: [ExperienceInteractiveStateMutation] = []
        for mutation in mutations {
            guard let update = try update(for: mutation) else {
                result.append(mutation)
                continue
            }
            result.append(update.mutation)
            itemsByList[update.identity] = update.items
            for (index, item) in update.items.enumerated() {
                guard let schemaIndex = schemaIndexByReference[item] else {
                    throw ExperienceInteractiveScreenError.stateContract(
                        "list row has no known view-model schema"
                    )
                }
                for path in listIndexPathsBySchema[schemaIndex, default: []] {
                    guard settableReferences.contains(item) else {
                        throw ExperienceInteractiveScreenError.stateContract(
                            "authored list row cannot be reindexed through the native API"
                        )
                    }
                    result.append(.setListIndex(item, path: path, value: UInt64(index)))
                }
            }
        }
        return result
    }

    private func update(
        for mutation: ExperienceInteractiveStateMutation
    ) throws -> (
        identity: ExperienceInteractiveListIdentity,
        items: [ExperienceInteractiveViewModelReference],
        mutation: ExperienceInteractiveStateMutation
    )? {
        let identity: ExperienceInteractiveListIdentity
        var items: [ExperienceInteractiveViewModelReference]
        var normalizedMutation = mutation
        switch mutation {
        case .listClear(let owner, let path):
            identity = ExperienceInteractiveListIdentity(owner: owner, path: path)
            items = []
        case .listInsert(let owner, let path, let index, let value):
            identity = ExperienceInteractiveListIdentity(owner: owner, path: path)
            items = try knownItems(identity)
            guard index >= 0, index <= items.count else { throw invalidIndex(path) }
            items.insert(value, at: index)
        case .listRemove(let owner, let path, let index):
            identity = ExperienceInteractiveListIdentity(owner: owner, path: path)
            items = try knownItems(identity)
            guard items.indices.contains(index) else { throw invalidIndex(path) }
            items.remove(at: index)
        case .listSwap(let owner, let path, let first, let second):
            identity = ExperienceInteractiveListIdentity(owner: owner, path: path)
            items = try knownItems(identity)
            guard items.indices.contains(first), items.indices.contains(second) else {
                throw invalidIndex(path)
            }
            items.swapAt(first, second)
        case .listMove(let owner, let path, let from, let to):
            identity = ExperienceInteractiveListIdentity(owner: owner, path: path)
            items = try knownItems(identity)
            guard items.indices.contains(from), to >= 0, to <= items.count else {
                throw invalidIndex(path)
            }
            let value = items.remove(at: from)
            let destination = min(to, items.count)
            items.insert(value, at: destination)
            normalizedMutation = .listMove(
                owner,
                path: path,
                from: from,
                to: destination
            )
        case .listSet(let owner, let path, let index, let value):
            identity = ExperienceInteractiveListIdentity(owner: owner, path: path)
            items = try knownItems(identity)
            guard items.indices.contains(index) else { throw invalidIndex(path) }
            items[index] = value
        case .setString, .setNumber, .setBool, .setColor, .setEnumeration,
             .fireTrigger, .setListIndex, .setImage, .setViewModel:
            return nil
        }
        return (identity, items, normalizedMutation)
    }

    private func knownItems(
        _ identity: ExperienceInteractiveListIdentity
    ) throws -> [ExperienceInteractiveViewModelReference] {
        guard let items = itemsByList[identity] else {
            throw ExperienceInteractiveScreenError.stateContract(
                "list '\(identity.path)' must be initialized or cleared before mutation"
            )
        }
        return items
    }

    private func invalidIndex(_ path: String) -> ExperienceInteractiveScreenError {
        .stateContract("list mutation index is out of range for '\(path)'")
    }
}

struct ExperienceInteractiveViewModelPropertyIdentity: Hashable, Sendable {
    let owner: ExperienceInteractiveViewModelReference
    let path: String
}

/// Carries caller-owned identities across the authoritative snapshot refresh
/// that follows a successful native transaction. Snapshot instance IDs are
/// runtime-local, so newly attached handles must be matched by their committed
/// inbound property rather than replaced with synthetic product identities.
struct ExperienceInteractiveMutationTopologyPreferences: Sendable {
    let viewModelsByProperty:
        [ExperienceInteractiveViewModelPropertyIdentity:
            ExperienceInteractiveViewModelReference]

    static let empty = ExperienceInteractiveMutationTopologyPreferences(
        viewModelsByProperty: [:]
    )

    private init(
        viewModelsByProperty:
            [ExperienceInteractiveViewModelPropertyIdentity:
                ExperienceInteractiveViewModelReference]
    ) {
        self.viewModelsByProperty = viewModelsByProperty
    }

    init(
        mutations: [ExperienceInteractiveStateMutation],
        snapshot: NuxieNativeViewModelSnapshot,
        topology: ExperienceInteractiveSnapshotTopology
    ) throws {
        var attachedByProperty:
            [ExperienceInteractiveViewModelPropertyIdentity:
                ExperienceInteractiveViewModelReference] = [:]
        for snapshotValue in snapshot.values {
            guard case .referencedInstance(let childSnapshotID) = snapshotValue.value,
                  let owner = topology.reference(forSnapshotID: snapshotValue.ownerInstanceID),
                  let child = topology.reference(forSnapshotID: childSnapshotID) else {
                continue
            }
            let identity = ExperienceInteractiveViewModelPropertyIdentity(
                owner: owner,
                path: snapshotValue.name
            )
            guard attachedByProperty.updateValue(child, forKey: identity) == nil else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "native snapshot repeats a view-model property path"
                )
            }
        }

        var viewModelsByProperty:
            [ExperienceInteractiveViewModelPropertyIdentity:
                ExperienceInteractiveViewModelReference] = [:]
        for mutation in mutations {
            guard case .setViewModel(let owner, let path, let value) = mutation else {
                continue
            }
            let segments = path.split(
                separator: "/",
                omittingEmptySubsequences: false
            ).map(String.init)
            guard let leaf = segments.last,
                  !leaf.isEmpty,
                  !segments.contains(where: \.isEmpty) else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "view-model attachment has an invalid property path"
                )
            }
            var containingOwner = owner
            for segment in segments.dropLast() {
                let identity = ExperienceInteractiveViewModelPropertyIdentity(
                    owner: containingOwner,
                    path: segment
                )
                guard let nextOwner = attachedByProperty[identity] else {
                    throw ExperienceInteractiveScreenError.stateContract(
                        "view-model attachment path has no containing instance"
                    )
                }
                containingOwner = nextOwner
            }
            let identity = ExperienceInteractiveViewModelPropertyIdentity(
                owner: containingOwner,
                path: leaf
            )
            viewModelsByProperty[identity] = value
            attachedByProperty[identity] = value
        }
        self.viewModelsByProperty = viewModelsByProperty
    }
}

/// Rebuilds product list topology from the native graph after every committed
/// operation. Snapshot-local instance IDs are translated back to the stable
/// handles Swift owns; authored/runtime-created rows receive product-only
/// identities so index-based list operations can still target their owner.
struct ExperienceInteractiveSnapshotTopology: Sendable {
    private(set) var referenceBySnapshotID:
        [UInt64: ExperienceInteractiveViewModelReference] = [:]
    private var nextSyntheticReference = UInt64.max

    func snapshotID(
        for reference: ExperienceInteractiveViewModelReference
    ) -> UInt64? {
        referenceBySnapshotID.first(where: { $0.value == reference })?.key
    }

    func reference(
        forSnapshotID snapshotID: UInt64
    ) -> ExperienceInteractiveViewModelReference? {
        referenceBySnapshotID[snapshotID]
    }

    mutating func reconcile(
        snapshot: NuxieNativeViewModelSnapshot,
        rootReference: ExperienceInteractiveViewModelReference,
        preferredLists:
            [ExperienceInteractiveListIdentity: [ExperienceInteractiveViewModelReference]] = [:],
        preferredViewModels:
            [ExperienceInteractiveViewModelPropertyIdentity:
                ExperienceInteractiveViewModelReference] = [:],
        preservingReferences: Set<ExperienceInteractiveViewModelReference> = [],
        schemaIndexByReference:
            inout [ExperienceInteractiveViewModelReference: Int]
    ) throws -> ExperienceInteractiveTrackedListPlanner {
        var staged = self
        var stagedSchemas = schemaIndexByReference
        let result = try staged.reconcileInPlace(
            snapshot: snapshot,
            rootReference: rootReference,
            preferredLists: preferredLists,
            preferredViewModels: preferredViewModels,
            preservingReferences: preservingReferences,
            schemaIndexByReference: &stagedSchemas
        )
        self = staged
        schemaIndexByReference = stagedSchemas
        return result
    }

    private mutating func reconcileInPlace(
        snapshot: NuxieNativeViewModelSnapshot,
        rootReference: ExperienceInteractiveViewModelReference,
        preferredLists:
            [ExperienceInteractiveListIdentity: [ExperienceInteractiveViewModelReference]],
        preferredViewModels:
            [ExperienceInteractiveViewModelPropertyIdentity:
                ExperienceInteractiveViewModelReference],
        preservingReferences: Set<ExperienceInteractiveViewModelReference>,
        schemaIndexByReference:
            inout [ExperienceInteractiveViewModelReference: Int]
    ) throws -> ExperienceInteractiveTrackedListPlanner {
        var instances: [UInt64: NuxieNativeViewModelSnapshot.Instance] = [:]
        for instance in snapshot.instances {
            guard instances.updateValue(instance, forKey: instance.id) == nil else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "native snapshot repeats a view-model instance identity"
                )
            }
        }
        guard let root = instances[snapshot.rootInstanceID] else {
            throw ExperienceInteractiveScreenError.stateContract(
                "native snapshot omits its root view-model instance"
            )
        }

        let previous = referenceBySnapshotID
        referenceBySnapshotID = [snapshot.rootInstanceID: rootReference]
        try recordSchema(
            root.schemaIndex,
            for: rootReference,
            schemaIndexByReference: &schemaIndexByReference
        )

        var itemsByList:
            [ExperienceInteractiveListIdentity: [ExperienceInteractiveViewModelReference]] = [:]
        var visitedOwners: Set<UInt64> = []
        var madeProgress = true
        while madeProgress {
            madeProgress = false
            for value in snapshot.values {
                guard !visitedOwners.contains(value.ownerInstanceID),
                      let owner = referenceBySnapshotID[value.ownerInstanceID] else {
                    continue
                }
                let ownerValues = snapshot.values.filter {
                    $0.ownerInstanceID == value.ownerInstanceID
                }
                for ownerValue in ownerValues {
                    switch ownerValue.value {
                    case .referencedInstance(let snapshotID):
                        let identity = ExperienceInteractiveViewModelPropertyIdentity(
                            owner: owner,
                            path: ownerValue.name
                        )
                        _ = try resolve(
                            snapshotID,
                            preferred: preferredViewModels[identity],
                            previous: previous,
                            instances: instances,
                            schemaIndexByReference: &schemaIndexByReference
                        )
                    case .list(let snapshotIDs):
                        let identity = ExperienceInteractiveListIdentity(
                            owner: owner,
                            path: ownerValue.name
                        )
                        let preferred = preferredLists[identity]
                        let usePreferred = preferred?.count == snapshotIDs.count
                        itemsByList[identity] = try snapshotIDs.enumerated().map { index, id in
                            try resolve(
                                id,
                                preferred: usePreferred ? preferred?[index] : nil,
                                previous: previous,
                                instances: instances,
                                schemaIndexByReference: &schemaIndexByReference
                            )
                        }
                    case .unsupported, .bytes, .number, .bool, .integer:
                        break
                    }
                }
                visitedOwners.insert(value.ownerInstanceID)
                madeProgress = true
            }
        }
        let reachableReferences = Set(referenceBySnapshotID.values)
        schemaIndexByReference = schemaIndexByReference.filter { reference, _ in
            reachableReferences.contains(reference) || preservingReferences.contains(reference)
        }
        return ExperienceInteractiveTrackedListPlanner(itemsByList: itemsByList)
    }

    private mutating func resolve(
        _ snapshotID: UInt64,
        preferred: ExperienceInteractiveViewModelReference?,
        previous: [UInt64: ExperienceInteractiveViewModelReference],
        instances: [UInt64: NuxieNativeViewModelSnapshot.Instance],
        schemaIndexByReference:
            inout [ExperienceInteractiveViewModelReference: Int]
    ) throws -> ExperienceInteractiveViewModelReference {
        guard let instance = instances[snapshotID] else {
            throw ExperienceInteractiveScreenError.stateContract(
                "native snapshot references an unknown view-model instance"
            )
        }
        let reference: ExperienceInteractiveViewModelReference
        if let preferred {
            reference = preferred
        } else if let existing = referenceBySnapshotID[snapshotID] ?? previous[snapshotID],
                  schemaIndexByReference[existing] == nil
                    || schemaIndexByReference[existing] == instance.schemaIndex {
            reference = existing
        } else {
            reference = try makeSyntheticReference(
                excluding: Set(schemaIndexByReference.keys)
                    .union(referenceBySnapshotID.values)
            )
        }
        if let existing = referenceBySnapshotID[snapshotID], existing != reference {
            throw ExperienceInteractiveScreenError.stateContract(
                "native snapshot identity maps to conflicting product view models"
            )
        }
        referenceBySnapshotID[snapshotID] = reference
        try recordSchema(
            instance.schemaIndex,
            for: reference,
            schemaIndexByReference: &schemaIndexByReference
        )
        return reference
    }

    private mutating func makeSyntheticReference(
        excluding used: Set<ExperienceInteractiveViewModelReference>
    ) throws -> ExperienceInteractiveViewModelReference {
        while nextSyntheticReference > 0 {
            let rawValue = nextSyntheticReference
            nextSyntheticReference -= 1
            if let candidate = ExperienceInteractiveViewModelReference(rawValue: rawValue),
               !used.contains(candidate) {
                return candidate
            }
        }
        throw ExperienceInteractiveScreenError.stateContract(
            "product view-model identity space is exhausted"
        )
    }

    private func recordSchema(
        _ schemaIndex: Int,
        for reference: ExperienceInteractiveViewModelReference,
        schemaIndexByReference:
            inout [ExperienceInteractiveViewModelReference: Int]
    ) throws {
        if let existing = schemaIndexByReference[reference], existing != schemaIndex {
            throw ExperienceInteractiveScreenError.stateContract(
                "one product view-model identity maps to conflicting schemas"
            )
        }
        schemaIndexByReference[reference] = schemaIndex
    }
}

/// Keeps renderer-owned layout and text-input state inside the presentation
/// adapter. These identities are not product state, including dynamically
/// advertised descendants that have no stable Journey identity.
struct ExperienceInteractiveReservedChangeFilter: Sendable {
    private static let reservedRootProperties: Set<String> = [
        "env",
        "safeArea",
        "screen",
        "nuxieTextInputs",
    ]

    private let reservedPropertyIndexesByOwner: [UInt64: Set<Int>]
    private var reservedInstanceIDs: Set<UInt64>

    init(
        snapshot: NuxieNativeViewModelSnapshot?,
        catalog: NuxieNativeViewModelCatalog,
        sharedExperience: Bool = false,
        preserving previous: ExperienceInteractiveReservedChangeFilter? = nil
    ) {
        guard let snapshot,
              let root = snapshot.instances.first(where: {
                  $0.id == snapshot.rootInstanceID
              }) else {
            reservedPropertyIndexesByOwner = [:]
            reservedInstanceIDs = previous?.reservedInstanceIDs ?? []
            return
        }
        let reservedRootPropertyIndexes: Set<Int> = Set(
            catalog.properties.compactMap { property -> Int? in
                guard property.schemaIndex == root.schemaIndex,
                      (Self.reservedRootProperties.contains(property.name)
                        || (sharedExperience && property.name == "experience")) else {
                    return nil
                }
                return property.index
            }
        )
        // Layout feedback belongs to each component occurrence, including
        // instances outside the root's authored child graph. Its generated
        // child is private wherever it appears; environment names remain
        // reserved only on the screen root.
        var generatedIndexesBySchema: [Int: Set<Int>] = [:]
        for property in catalog.properties
            where property.name == "nuxieLayoutPaint" && property.kind == .viewModel {
            generatedIndexesBySchema[property.schemaIndex, default: []].insert(property.index)
        }
        var indexesByOwner: [UInt64: Set<Int>] = [:]
        for instance in snapshot.instances {
            if let indexes = generatedIndexesBySchema[instance.schemaIndex] {
                indexesByOwner[instance.id] = indexes
            }
        }
        indexesByOwner[snapshot.rootInstanceID, default: []].formUnion(reservedRootPropertyIndexes)
        reservedPropertyIndexesByOwner = indexesByOwner

        var reserved: Set<UInt64> = []
        var pending: [UInt64] = snapshot.values
            .filter {
                indexesByOwner[$0.ownerInstanceID]?.contains($0.propertyIndex) == true
            }
            .flatMap { Self.childInstanceIDs(in: $0.value) }
        while let owner = pending.popLast() {
            guard reserved.insert(owner).inserted else { continue }
            pending.append(contentsOf: snapshot.values
                .filter { $0.ownerInstanceID == owner }
                .flatMap { Self.childInstanceIDs(in: $0.value) })
        }
        reservedInstanceIDs = reserved.union(previous?.reservedInstanceIDs ?? [])
    }

    mutating func shouldSuppress(
        _ change: ExperienceInteractiveViewModelChange
    ) -> Bool {
        let isReservedProperty = reservedPropertyIndexesByOwner[change.ownerInstanceID]?
            .contains(change.propertyIndex) == true
        guard isReservedProperty
                || reservedInstanceIDs.contains(change.ownerInstanceID) else {
            return false
        }
        reservedInstanceIDs.formUnion(Self.childInstanceIDs(in: change.value))
        return true
    }

    private static func childInstanceIDs(
        in value: ExperienceInteractiveViewModelValue
    ) -> [UInt64] {
        switch value {
        case .referencedInstance(let id): [id]
        case .list(let ids): ids
        case .unsupported, .bytes, .number, .bool, .integer: []
        }
    }

    private static func childInstanceIDs(
        in value: NuxieNativeViewModelValue
    ) -> [UInt64] {
        switch value {
        case .referencedInstance(let id): [id]
        case .list(let ids): ids
        case .unsupported, .bytes, .number, .bool, .integer: []
        }
    }
}

/// Selects only the non-settable snapshot component that must be cloned to
/// materialize touched list rows. Settable instances are native-handle
/// boundaries: their inbound edges can be replaced atomically without cloning
/// their otherwise unrelated descendants.
struct ExperienceInteractiveSnapshotCloneScope {
    static func snapshotIDs(
        containing roots: Set<UInt64>,
        snapshot: NuxieNativeViewModelSnapshot,
        stoppingAt boundary: Set<UInt64>
    ) throws -> Set<UInt64> {
        let instances = Dictionary(uniqueKeysWithValues: snapshot.instances.map { ($0.id, $0) })
        var neighbors: [UInt64: Set<UInt64>] = [:]
        for value in snapshot.values {
            let children: [UInt64]
            switch value.value {
            case .referencedInstance(let child): children = [child]
            case .list(let values): children = values
            case .unsupported, .bytes, .number, .bool, .integer: children = []
            }
            for child in children {
                neighbors[value.ownerInstanceID, default: []].insert(child)
                neighbors[child, default: []].insert(value.ownerInstanceID)
            }
        }

        var selected: Set<UInt64> = []
        var pending = Array(roots)
        while let id = pending.popLast() {
            if boundary.contains(id) || selected.contains(id) { continue }
            guard instances[id] != nil else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "native snapshot graph references an unknown instance"
                )
            }
            selected.insert(id)
            pending.append(contentsOf: neighbors[id, default: []])
        }
        return selected
    }
}

struct ExperienceInteractivePreparationMetrics: Equatable, Sendable {
    let inspectionCount: Int
    let configuredFileImportCount: Int
    let openedSessionCount: Int
}

struct ExperienceInteractivePreparationCacheMetrics: Equatable, Sendable {
    let inspectionCount: Int
    let configuredPreparationCount: Int
}

enum ExperienceInteractivePreparationCacheStatus: String, Sendable {
    case miss
    case preparing
    case prepared
}

final class ExperiencePresentationWarmReservation: @unchecked Sendable {
    private let lock = NSLock()
    private var releaseAction: (@Sendable () -> Void)?

    init(release: @escaping @Sendable () -> Void) {
        releaseAction = release
    }

    func release() {
        let action = lock.withLock {
            defer { releaseAction = nil }
            return releaseAction
        }
        action?()
    }

    deinit {
        release()
    }
}

/// Releases evicted native preparations away from the caller's thread.
///
/// Executor release requests a stop without joining a stalled worker;
/// accepted native cleanup remains owned by that worker until it runs.
/// Other preparation resources still retire on this serial utility queue,
/// keeping their final release off the cache actor and the main thread.
enum NativePreparationDisposer {
    /// Internal so a test can hold it to observe where the last release lands.
    static let queue = DispatchQueue(
        label: "com.nuxie.preparation.disposal",
        qos: .utility
    )

    static func dispose(_ values: [any Sendable]) {
        guard !values.isEmpty else { return }
        queue.async {
            withExtendedLifetime(values) {}
        }
    }
}

/// Coalesces immutable native preparation independently from mutable screen
/// sessions. Portable catalog inspection is keyed by the authenticated scene
/// digest, while configured preparation is keyed by the exact signed release
/// provenance supplied by the loader.
///
/// There is no count or byte cap. An entry leaves only through
/// `retainPreparations(for:)`, `removeAll()`, or its own failure; the owner
/// (JourneyPreparedReleaseStore) decides which releases stay prepared.
actor ExperienceInteractivePreparationCache {
    typealias Inspector = @Sendable (
        Data
    ) async throws -> [NuxieNativeFileAssetDescriptor]
    typealias Preparer = @Sendable (
        AuthenticatedRuntimePayload,
        [NuxieNativeFileAssetDescriptor]
    ) async throws -> ExperienceInteractivePreparation

    private struct InspectionEntry {
        let id: UUID
        let metricOwnerProvenance: String
        let task: Task<[NuxieNativeFileAssetDescriptor], Error>
    }

    private struct PreparationEntry {
        let id: UUID
        let rivDigest: String
        let byteCount: Int
        let resourceMetricOwner: JourneyReleaseResourceMetricOwner
        let task: Task<ExperienceInteractivePreparation, Error>
    }

    private struct UnreportedResourceMetrics {
        let owner: JourneyReleaseResourceMetricOwner
        let metrics: JourneyReleaseResourceMetrics
    }

    private var inspectionsByRIVDigest: [String: InspectionEntry] = [:]
    private var preparationsByProvenance: [String: PreparationEntry] = [:]
    private var preparedProvenances: Set<String> = []
    private var resourceMetricsByProvenance: [
        String: JourneyReleaseResourceMetrics
    ] = [:]
    private var unreportedResourceMetricsByProvenance: [
        String: UnreportedResourceMetrics
    ] = [:]
    private var inspectionCount = 0
    private var configuredPreparationCount = 0
    private let inspectAssets: Inspector
    private let preparePayload: Preparer

    init(
        inspectAssets: @escaping Inspector = { bytes in
            try await NuxieNativeRuntime.inspectAssets(bytes: bytes)
        },
        preparePayload: @escaping Preparer = { payload, catalog in
            try await ExperienceInteractivePreparation.prepare(
                payload: payload,
                inspectedCatalog: catalog
            )
        }
    ) {
        self.inspectAssets = inspectAssets
        self.preparePayload = preparePayload
    }

    func preparation(
        provenance: String,
        payload: AuthenticatedRuntimePayload,
        resourceMetricOwner: JourneyReleaseResourceMetricOwner = .presentation
    ) async throws -> ExperienceInteractivePreparation {
        if let existing = preparationsByProvenance[provenance] {
            return try await preparationValue(existing, provenance: provenance)
        }
        let entry = PreparationEntry(
            id: UUID(),
            rivDigest: payload.renderPlan.scene.sha256,
            byteCount: payload.sceneBytes.count,
            resourceMetricOwner: resourceMetricOwner,
            task: Task { [preparePayload] in
                let catalog = try await self.inspectedCatalog(
                    provenance: provenance,
                    rivDigest: payload.renderPlan.scene.sha256,
                    bytes: payload.sceneBytes
                )
                try Task.checkCancellation()
                return try await preparePayload(payload, catalog)
            }
        )
        preparationsByProvenance[provenance] = entry
        configuredPreparationCount += 1
        return try await preparationValue(entry, provenance: provenance)
    }

    private func preparationValue(
        _ entry: PreparationEntry,
        provenance: String
    ) async throws -> ExperienceInteractivePreparation {
        do {
            let value = try await entry.task.value
            guard preparationsByProvenance[provenance]?.id == entry.id else {
                // Evicted while it was still preparing. The eviction handed
                // its task to the disposer at once, so the task and this
                // value are now the last references; hand them over too.
                NativePreparationDisposer.dispose([value, entry.task])
                throw CancellationError()
            }
            preparedProvenances.insert(provenance)
            if resourceMetricsByProvenance[provenance] == nil {
                let ownsInspection = inspectionsByRIVDigest[entry.rivDigest]?
                    .metricOwnerProvenance == provenance
                let passCount = ownsInspection ? 2 : 1
                let parsedBytes = entry.byteCount * passCount
                let metrics = JourneyReleaseResourceMetrics(
                    readBytes: 0,
                    hashedBytes: 0,
                    parsedBytes: parsedBytes,
                    duplicateReadBytes: 0,
                    duplicateHashBytes: 0,
                    duplicateParseBytes: ownsInspection ? entry.byteCount : 0,
                    preloadBytes: 0,
                    unusedPreloadBytes: 0
                )
                resourceMetricsByProvenance[provenance] = metrics
                unreportedResourceMetricsByProvenance[provenance] =
                    UnreportedResourceMetrics(
                        owner: entry.resourceMetricOwner,
                        metrics: metrics
                    )
            }
            return value
        } catch {
            if preparationsByProvenance[provenance]?.id == entry.id {
                NativePreparationDisposer.dispose(evictPreparation(provenance))
            }
            throw error
        }
    }

    func removeAll() {
        var removed: [any Sendable] = []
        for entry in inspectionsByRIVDigest.values {
            entry.task.cancel()
            removed.append(entry.task)
        }
        for entry in preparationsByProvenance.values {
            entry.task.cancel()
            removed.append(entry.task)
        }
        inspectionsByRIVDigest.removeAll()
        preparationsByProvenance.removeAll()
        preparedProvenances.removeAll()
        resourceMetricsByProvenance.removeAll()
        unreportedResourceMetricsByProvenance.removeAll()
        NativePreparationDisposer.dispose(removed)
    }

    func retainPreparations(for provenances: Set<String>) {
        var removed: [any Sendable] = []
        for provenance in Array(preparationsByProvenance.keys) where
            !provenances.contains(provenance)
        {
            removed.append(contentsOf: evictPreparation(provenance))
        }
        preparedProvenances.formIntersection(provenances)
        resourceMetricsByProvenance = resourceMetricsByProvenance.filter {
            provenances.contains($0.key)
        }
        unreportedResourceMetricsByProvenance =
            unreportedResourceMetricsByProvenance.filter {
                provenances.contains($0.key)
            }
        let retainedRIVDigests = Set(
            preparationsByProvenance.values.map(\.rivDigest)
        )
        for rivDigest in Array(inspectionsByRIVDigest.keys) where
            !retainedRIVDigests.contains(rivDigest)
        {
            removed.append(contentsOf: evictInspection(rivDigest))
        }
        NativePreparationDisposer.dispose(removed)
    }

    /// Removes one provenance and returns its task so the caller hands the
    /// final reference to `NativePreparationDisposer`.
    private func evictPreparation(_ provenance: String) -> [any Sendable] {
        let removed = preparationsByProvenance.removeValue(forKey: provenance)
        removed?.task.cancel()
        preparedProvenances.remove(provenance)
        resourceMetricsByProvenance[provenance] = nil
        unreportedResourceMetricsByProvenance[provenance] = nil
        return removed.map { [$0.task] } ?? []
    }

    private func evictInspection(_ rivDigest: String) -> [any Sendable] {
        let removed = inspectionsByRIVDigest.removeValue(forKey: rivDigest)
        removed?.task.cancel()
        return removed.map { [$0.task] } ?? []
    }

    func status(for provenance: String) -> ExperienceInteractivePreparationCacheStatus {
        if preparedProvenances.contains(provenance) { return .prepared }
        if preparationsByProvenance[provenance] != nil { return .preparing }
        return .miss
    }

    func metrics() -> ExperienceInteractivePreparationCacheMetrics {
        ExperienceInteractivePreparationCacheMetrics(
            inspectionCount: inspectionCount,
            configuredPreparationCount: configuredPreparationCount
        )
    }

    func resourceMetrics(
        provenance: String,
        rivDigest: String,
        byteCount: Int
    ) -> JourneyReleaseResourceMetrics {
        if let recorded = resourceMetricsByProvenance[provenance] {
            return recorded
        }
        let passCount = preparedProvenances.contains(provenance) ? 1 : 0
        let parsedBytes = byteCount * passCount
        return JourneyReleaseResourceMetrics(
            readBytes: 0,
            hashedBytes: 0,
            parsedBytes: parsedBytes,
            duplicateReadBytes: 0,
            duplicateHashBytes: 0,
            duplicateParseBytes: byteCount * max(0, passCount - 1),
            preloadBytes: 0,
            unusedPreloadBytes: 0
        )
    }

    func consumeResourceMetrics(
        provenance: String,
        resourceMetricOwner: JourneyReleaseResourceMetricOwner = .presentation
    ) -> JourneyReleaseResourceMetrics {
        guard let unreported = unreportedResourceMetricsByProvenance[provenance],
              unreported.owner == resourceMetricOwner else { return .zero }
        unreportedResourceMetricsByProvenance[provenance] = nil
        return unreported.metrics
    }

    private func inspectedCatalog(
        provenance: String,
        rivDigest: String,
        bytes: Data
    ) async throws -> [NuxieNativeFileAssetDescriptor] {
        if let existing = inspectionsByRIVDigest[rivDigest] {
            return try await existing.task.value
        }
        let entry = InspectionEntry(
            id: UUID(),
            metricOwnerProvenance: provenance,
            task: Task { [inspectAssets] in
                try Task.checkCancellation()
                return try await inspectAssets(bytes)
            }
        )
        inspectionsByRIVDigest[rivDigest] = entry
        inspectionCount += 1
        do {
            let value = try await entry.task.value
            guard inspectionsByRIVDigest[rivDigest]?.id == entry.id else {
                throw CancellationError()
            }
            return value
        } catch {
            if inspectionsByRIVDigest[rivDigest]?.id == entry.id {
                NativePreparationDisposer.dispose(evictInspection(rivDigest))
            }
            throw error
        }
    }
}

struct ExperienceInteractivePreparationHandle: Sendable {
    let cache: ExperienceInteractivePreparationCache
    let provenance: String
    let payload: AuthenticatedRuntimePayload

    func preparation(
        resourceMetricOwner: JourneyReleaseResourceMetricOwner = .presentation
    ) async throws -> ExperienceInteractivePreparation {
        try await cache.preparation(
            provenance: provenance,
            payload: payload,
            resourceMetricOwner: resourceMetricOwner
        )
    }

    func status() async -> ExperienceInteractivePreparationCacheStatus {
        await cache.status(for: provenance)
    }

    func resourceMetrics() async -> JourneyReleaseResourceMetrics {
        await cache.resourceMetrics(
            provenance: provenance,
            rivDigest: payload.renderPlan.scene.sha256,
            byteCount: payload.sceneBytes.count
        )
    }

    func consumeResourceMetrics(
        resourceMetricOwner: JourneyReleaseResourceMetricOwner = .presentation
    ) async -> JourneyReleaseResourceMetrics {
        await cache.consumeResourceMetrics(
            provenance: provenance,
            resourceMetricOwner: resourceMetricOwner
        )
    }
}

/// Immutable authenticated source preparation shared by every screen and
/// presentation of one release. A run supplies its native session group;
/// standalone screen sessions receive their own renderer-bound imports.
actor ExperienceInteractivePreparation {
    private static let generatedInteractionStateMachineNames = [
        "Generated Nuxie Pressable Interaction",
        "Generated Nuxie Interaction",
    ]

    func prepareRunValues(_ values: ExperienceRunValues) async throws {
        _ = try await values.native(in: preparedFile)
    }

    private let payload: AuthenticatedRuntimePayload
    private let preparedFile: NuxieNativePreparedFile
    private let systemFontCache: ExperienceRuntimeSystemFontCache
    private let systemFontLeases: [ExperienceRuntimeSystemFontCache.Lease]
    private let generatedInteractionStateMachineByArtboard: [String: String]
    private let imageIDsByName: [String: UInt64]
    private let inspectionCount: Int
    nonisolated let hasPageHost: Bool
    private var openedSessionCount = 0

    // Internal construction also lets fixture tests supply an explicitly imported file.
    init(
        payload: AuthenticatedRuntimePayload,
        preparedFile: NuxieNativePreparedFile,
        hasPageHost: Bool,
        generatedInteractionStateMachineByArtboard: [String: String],
        imageIDsByName: [String: UInt64],
        inspectionCount: Int,
        systemFontCache: ExperienceRuntimeSystemFontCache,
        systemFontLeases: [ExperienceRuntimeSystemFontCache.Lease]
    ) {
        self.hasPageHost = hasPageHost
        self.systemFontCache = systemFontCache
        self.systemFontLeases = systemFontLeases
        self.payload = payload
        self.preparedFile = preparedFile
        self.generatedInteractionStateMachineByArtboard =
            generatedInteractionStateMachineByArtboard
        self.imageIDsByName = imageIDsByName
        self.inspectionCount = inspectionCount
    }

    static func prepare(
        payload: AuthenticatedRuntimePayload,
        inspectedCatalog: [NuxieNativeFileAssetDescriptor]? = nil,
        systemFontCache: ExperienceRuntimeSystemFontCache = .shared
    ) async throws -> ExperienceInteractivePreparation {
        let catalog: [NuxieNativeFileAssetDescriptor]
        let inspectionCount: Int
        if let inspectedCatalog {
            catalog = inspectedCatalog
            inspectionCount = 0
        } else {
            catalog = try await NuxieNativeRuntime.inspectAssets(bytes: payload.sceneBytes)
            inspectionCount = 1
        }
        let binding = try ExperienceInteractiveAssetBinding.bind(
            renderPlan: payload.renderPlan,
            authenticatedAssets: payload.assets,
            catalog: catalog,
            systemFontCache: systemFontCache
        )
        let imageIDsByName = try ExperienceInteractiveImageIdentityMap.make(
            images: payload.renderPlan.images
        )
        let importMode = NuxieNativeImportMode.configured(
            moduleName: "nuxie",
            expectedAssets: catalog,
            externalAssets: binding.bytes,
            videoEnabled: !payload.renderPlan.videos.isEmpty
        )
        let preparedFile: NuxieNativePreparedFile
        do {
            preparedFile = try await NuxieNativePreparedFile.prepare(bytes: payload.sceneBytes, importMode: importMode, valuePolicy: payload.valuePolicy.native)
            systemFontCache.didImport(binding.systemFonts)
        } catch {
            systemFontCache.didFailImport(binding.systemFonts)
            throw error
        }
        let preparedArtboards = try await preparedFile.artboards()
        if payload.renderPlan.pageHost == .published {
            // Preparation already closed its temporary file/renderer handles.
            // Rejection releases the metadata holder and its executor through ARC.
            try ExperiencePageHostContract.requirePage(in: preparedArtboards)
        }
        let generatedInteractionStateMachineByArtboard = Dictionary(
            uniqueKeysWithValues: preparedArtboards.compactMap { artboard in
                Self.generatedInteractionStateMachineNames.first(where: {
                    artboard.stateMachines.contains($0)
                }).map { (artboard.name, $0) }
            }
        )
        return ExperienceInteractivePreparation(
            payload: payload,
            preparedFile: preparedFile,
            hasPageHost: preparedArtboards.contains { $0.name == ExperiencePageHostContract.artboardName },
            generatedInteractionStateMachineByArtboard:
                generatedInteractionStateMachineByArtboard,
            imageIDsByName: imageIDsByName,
            inspectionCount: inspectionCount,
            systemFontCache: systemFontCache,
            systemFontLeases: binding.systemFonts
        )
    }

    func openScreen(
        screenID: String? = nil,
        runValues: ExperienceRunValues? = nil,
        products: [StoreProduct] = [],
        player: ExperienceInteractivePlayerSelection = .defaultScene,
        pixelWidth: UInt32,
        pixelHeight: UInt32,
        initialReduceMotion: Bool? = nil,
        initialFontScale: Double? = nil,
        initialSafeArea: ExperienceSafeAreaInsets? = nil,
        initialColorScheme: ExperienceColorScheme? = nil,
        videoDecoderPool: ExperienceVideoDecoderPool? = nil
    ) async throws -> ExperienceInteractiveScreen {
        guard !hasPageHost, payload.renderPlan.pageHost == nil else {
            throw ExperienceInteractiveScreenError.stateContract("A page release cannot open a per-Screen player")
        }
        let resolvedScreenID = screenID ?? payload.renderPlan.entry.screenId
        let resolvedArtboardName = payload.renderPlan.screens.first {
            $0.screenId == resolvedScreenID
        }?.artboardName
        let generatedInteractionStateMachineName = resolvedArtboardName.flatMap {
            generatedInteractionStateMachineByArtboard[$0]
        }
        let resolvedPlayer: ExperienceInteractivePlayerSelection
        if player == .defaultScene,
           let generatedInteractionStateMachineName {
            resolvedPlayer = .defaultSceneWithInputStateMachine(
                generatedInteractionStateMachineName
            )
        } else {
            resolvedPlayer = player
        }
        let screen: ExperienceInteractiveScreen
        do {
            screen = try await ExperienceInteractiveScreen.openPrepared(
                payload: payload,
                preparedFile: preparedFile,
                runValues: runValues,
                imageIDsByName: imageIDsByName,
                screenID: screenID,
                products: products,
                player: resolvedPlayer,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                initialReduceMotion: initialReduceMotion,
                initialFontScale: initialFontScale,
                initialSafeArea: initialSafeArea,
                initialColorScheme: initialColorScheme,
                videoDecoderPool: videoDecoderPool
            )
            systemFontCache.didImport(systemFontLeases)
        } catch {
            systemFontCache.didFailImport(systemFontLeases)
            throw error
        }
        openedSessionCount += 1
        return screen
    }

    func openPage(runValues: ExperienceRunValues? = nil, pixelWidth: UInt32, pixelHeight: UInt32,
                   reduceMotion: Bool = false, fontScale: Double? = nil, safeArea: ExperienceSafeAreaInsets? = nil,
                   colorScheme: ExperienceColorScheme? = nil, videoDecoderPool: ExperienceVideoDecoderPool? = nil) async throws -> ExperienceInteractivePage {
        do {
            let layer = try await ExperienceInteractivePage.open(payload: payload, preparedFile: preparedFile,
                runValues: runValues, imageIDsByName: imageIDsByName, pixelWidth: pixelWidth,
                pixelHeight: pixelHeight, reduceMotion: reduceMotion, fontScale: fontScale, safeArea: safeArea, colorScheme: colorScheme,
                videoDecoderPool: videoDecoderPool)
            systemFontCache.didImport(systemFontLeases)
            openedSessionCount += 1
            return layer
        } catch {
            systemFontCache.didFailImport(systemFontLeases)
            throw error
        }
    }

    func metrics() async -> ExperienceInteractivePreparationMetrics {
        let nativeMetrics = await preparedFile.metrics()
        return ExperienceInteractivePreparationMetrics(
            inspectionCount: inspectionCount,
            configuredFileImportCount: nativeMetrics.fileImportCount,
            openedSessionCount: openedSessionCount
        )
    }
}

/// Allocations made by one binding, including its preparation before the binding exists.
/// The operation gate belongs to the caller; this owner never acquires it.
private actor ExperienceInteractiveRowHandles {
    private let runtime: NuxieNativeRuntime
    private let tracksRow: Bool
    private var references: Set<NuxieNativeViewModelReference> = []

    init(runtime: NuxieNativeRuntime, tracksRow: Bool) {
        self.runtime = runtime
        self.tracksRow = tracksRow
    }

    func makeViewModel(schemaIndex: Int, authoredInstanceIndex: Int? = nil) async throws -> NuxieNativeViewModelReference {
        let reference = try await runtime.makeViewModel(schemaIndex: schemaIndex, authoredInstanceIndex: authoredInstanceIndex)
        if tracksRow { references.insert(reference) }
        return reference
    }

    func acquireListItem(owner: NuxieNativeViewModelReference, path: String,
                         index: Int, expectedIdentity: UInt64) async throws -> NuxieNativeViewModelReference {
        guard tracksRow else {
            return try await runtime.acquireListItem(owner: owner, path: path, index: index, expectedIdentity: expectedIdentity)
        }
        let existing = NuxieNativeViewModelReference(rawValue: expectedIdentity)!
        let alreadyRetained = try await runtime.retainsViewModel(existing)
        let reference = try await runtime.acquireListItem(owner: owner, path: path,
            index: index, expectedIdentity: expectedIdentity)
        if tracksRow, !alreadyRetained { references.insert(reference) }
        return reference
    }

    func record(_ allocated: [NuxieNativeViewModelReference]) {
        if tracksRow { references.formUnion(allocated) }
    }

    func release(_ released: [NuxieNativeViewModelReference]) async throws {
        try await runtime.releaseViewModels(released)
        references.subtract(released)
    }

    func take() -> [NuxieNativeViewModelReference] {
        let owned = Array(references)
        references.removeAll()
        return owned
    }

    func releaseAfterFailedPreparation() async {
        try? await release(Array(references))
    }
}

/// Owns one authenticated Screen's bindings, product interpretation and routing.
/// Its root is either the standalone player's model or a retained layer row.
actor ExperienceInteractiveScreen {
    private let runtime: NuxieNativeRuntime
    private let videoPlayback: ExperienceVideoPlayback?
    private let fontScope: ExperienceRuntimeFontScope
    private nonisolated let layoutBounds: ExperienceLayoutBounds
    nonisolated var artboardBounds: CGRect { layoutBounds.read() }
    private var needsLayoutReadback = false
    private let presentationHeight = ExperiencePresentationHeight()
    private var fitsContentHeight = false
    private var availablePresentationHeight: Double?
    private var presentationViewportSize: CGSize?
    private nonisolated let intrinsicPresentationBounds = ExperienceLayoutBounds(.zero)
    nonisolated var intrinsicPresentationHeight: CGFloat { intrinsicPresentationBounds.read().height }
    private nonisolated let contentMeasurement = ExperienceContentMeasurement()
    /// Native runtime steps this screen has run, counting the zero-time measurement passes.
    private(set) var runtimeStepCount = 0
    /// A measurement pass failed after the input step committed; the next step reports it.
    private var deferredMeasurementFailure: Error?

    /// A screen covered by another Journey layer stays active but does not re-measure.
    nonisolated func setCoveredByLayer(_ covered: Bool) { contentMeasurement.setCovered(covered) }

    /// A fit-content screen is measured in Hug for its detent, then drawn Fixed in the whole
    /// viewport the platform gives it, so it always fills its sheet.
    func setPresentationHeight(fitContent: Bool, availableSize: CGSize) async throws -> Bool {
        try await operationGate.withLock { [self] in
            try await requireWritableRow()
            await discardTextFrame()
            let available = try await presentationHeight.apply(to: runtime, fitContent: false,
                width: Float(availableSize.width), height: Float(availableSize.height))
            await setPresentationViewport(fitContent && available ? availableSize : nil)
            await setHeightReadback(fitContent && available, availableHeight: Double(availableSize.height))
            try await updatePresentationViewport(availableSize)
            return available
        }
    }

    private func updatePresentationViewport(_ size: CGSize) async throws {
        guard let environmentReference else { return }
        let writes = environmentBindings.mutations(reference: environmentReference,
            viewport: ExperienceViewportEnvironment(width: Double(size.width), height: Double(size.height)))
        if !writes.isEmpty { _ = try await runtime.mutateViewModel(writes) }
    }

    private func setHeightReadback(_ enabled: Bool, availableHeight: Double) {
        availablePresentationHeight = availableHeight
        fitsContentHeight = enabled
        needsLayoutReadback = true
        contentMeasurement.invalidate()
    }
    private let operationGate: ExperienceInteractiveOperationGate
    private let ownsRuntime: Bool
    private let stateCommandGate = ExperienceInteractiveOperationGate()
    private let valuePolicy: JourneyReleaseValuePolicy
    private let controlActionIds: Set<String>
    private let declaredEventNames: Set<String>
    private let textInputs: [String: NativeExperienceTextInput]
    private let imageIDsByName: [String: UInt64]
    private var viewModelsByIdentity:
        [ExperienceInteractiveViewModelIdentity: ExperienceInteractiveViewModelReference]
    private var schemaIndexByViewModel: [ExperienceInteractiveViewModelReference: Int]
    private var settableViewModels: Set<ExperienceInteractiveViewModelReference>
    let viewModelCatalog: NuxieNativeViewModelCatalog
    private let listIndexPathsBySchema: [Int: [String]]
    private let rootViewModelReference: ExperienceInteractiveViewModelReference?
    private let sharedExperienceRootName: String?
    private let environmentReference: NuxieNativeViewModelReference?
    private let environmentBindings: ExperienceEnvironmentBindings
    private var snapshotTopology: ExperienceInteractiveSnapshotTopology
    private var latestSnapshot: NuxieNativeViewModelSnapshot?
    private var trackedLists: ExperienceInteractiveTrackedListPlanner
    private var reservedChangeFilter: ExperienceInteractiveReservedChangeFilter
    private var router = ExperienceInteractiveEffectRouter()
    private var pendingTextFrame: ExperienceInteractiveTextFrame?

    private var stateCompiler: ExperienceInteractiveStateCompiler {
        ExperienceInteractiveStateCompiler(
            catalog: viewModelCatalog,
            imageIDsByName: imageIDsByName,
            policy: .liveCommand
        )
    }

    private let rowHandles: ExperienceInteractiveRowHandles

    private init(
        runtime: NuxieNativeRuntime,
        rowHandles: ExperienceInteractiveRowHandles,
        operationGate: ExperienceInteractiveOperationGate = ExperienceInteractiveOperationGate(),
        ownsRuntime: Bool = true,
        videoPlayback: ExperienceVideoPlayback?,
        fontScope: ExperienceRuntimeFontScope,
        artboardBounds: CGRect,
        valuePolicy: JourneyReleaseValuePolicy,
        controlActionIds: Set<String>,
        declaredEventNames: Set<String>,
        textInputs: [String: NativeExperienceTextInput],
        imageIDsByName: [String: UInt64],
        viewModelsByIdentity:
            [ExperienceInteractiveViewModelIdentity: ExperienceInteractiveViewModelReference],
        schemaIndexByViewModel: [ExperienceInteractiveViewModelReference: Int],
        settableViewModels: Set<ExperienceInteractiveViewModelReference>,
        viewModelCatalog: NuxieNativeViewModelCatalog,
        listIndexPathsBySchema: [Int: [String]],
        rootViewModelReference: ExperienceInteractiveViewModelReference?,
        sharedExperienceRootName: String?,
        environmentReference: NuxieNativeViewModelReference?,
        snapshotTopology: ExperienceInteractiveSnapshotTopology,
        latestSnapshot: NuxieNativeViewModelSnapshot?,
        trackedLists: ExperienceInteractiveTrackedListPlanner
    ) {
        self.runtime = runtime
        self.rowHandles = rowHandles
        self.operationGate = operationGate
        self.ownsRuntime = ownsRuntime
        self.videoPlayback = videoPlayback
        self.fontScope = fontScope
        self.layoutBounds = ExperienceLayoutBounds(artboardBounds)
        self.valuePolicy = valuePolicy
        self.controlActionIds = controlActionIds
        self.declaredEventNames = declaredEventNames
        self.textInputs = textInputs
        self.imageIDsByName = imageIDsByName
        self.viewModelsByIdentity = viewModelsByIdentity
        self.schemaIndexByViewModel = schemaIndexByViewModel
        self.settableViewModels = settableViewModels
        self.viewModelCatalog = viewModelCatalog
        self.listIndexPathsBySchema = listIndexPathsBySchema
        self.rootViewModelReference = rootViewModelReference
        self.sharedExperienceRootName = sharedExperienceRootName
        self.environmentReference = environmentReference
        self.environmentBindings = ExperienceEnvironmentBindings(catalog: viewModelCatalog)
        self.snapshotTopology = snapshotTopology
        self.latestSnapshot = latestSnapshot
        self.trackedLists = trackedLists
        self.reservedChangeFilter = ExperienceInteractiveReservedChangeFilter(
            snapshot: latestSnapshot,
            catalog: viewModelCatalog,
            sharedExperience: sharedExperienceRootName != nil
        )
    }

    deinit {
        let videoPlayback = ownsRuntime ? videoPlayback : nil
        Task { @MainActor in videoPlayback?.close() }
    }

    /// Opens exactly one screen from Swift-owned authenticated bytes. Asset
    /// inspection is script-inert; configured import happens only after the
    /// signed manifest and the authored C catalog agree one-to-one.
    static func open(
        payload: AuthenticatedRuntimePayload,
        screenID requestedScreenID: String? = nil,
        player: ExperienceInteractivePlayerSelection = .defaultScene,
        pixelWidth: UInt32,
        pixelHeight: UInt32,
        videoDecoderPool: ExperienceVideoDecoderPool? = nil
    ) async throws -> ExperienceInteractiveScreen {
        let preparation = try await ExperienceInteractivePreparation.prepare(
            payload: payload
        )
        return try await preparation.openScreen(
            screenID: requestedScreenID,
            player: player,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            videoDecoderPool: videoDecoderPool
        )
    }

    static func openPrepared(
        payload: AuthenticatedRuntimePayload,
        preparedFile: NuxieNativePreparedFile,
        runValues: ExperienceRunValues?,
        imageIDsByName: [String: UInt64],
        screenID requestedScreenID: String?,
        products: [StoreProduct],
        player: ExperienceInteractivePlayerSelection,
        pixelWidth: UInt32,
        pixelHeight: UInt32,
        initialReduceMotion: Bool?,
        initialFontScale: Double?,
        initialSafeArea: ExperienceSafeAreaInsets?,
        initialColorScheme: ExperienceColorScheme?,
        videoDecoderPool: ExperienceVideoDecoderPool? = nil,
        rowRuntime: NuxieNativeRuntime? = nil,
        rowReference: NuxieNativeViewModelReference? = nil,
        operationGate: ExperienceInteractiveOperationGate = ExperienceInteractiveOperationGate(),
        rowVideoPlayback: ExperienceVideoPlayback? = nil,
        rowScreen: JourneyScreen? = nil,
        retainedRowSnapshot: NuxieNativeViewModelSnapshot? = nil,
        retainedIdentities: [ExperienceInteractiveViewModelIdentity: UInt64] = [:]
    ) async throws -> ExperienceInteractiveScreen {
        let screenID = requestedScreenID ?? payload.renderPlan.entry.screenId
        guard let manifestScreen = payload.renderPlan.screens.first(where: {
            $0.screenId == screenID
        }) else {
            throw ExperienceInteractiveScreenError.screenNotFound(screenID)
        }
        guard !manifestScreen.artboardName.isEmpty,
              manifestScreen.width.isFinite,
              manifestScreen.width > 0,
              manifestScreen.height.isFinite,
              manifestScreen.height > 0 else {
            throw ExperienceInteractiveScreenError.invalidScreen(screenID)
        }
        guard let journeyScreen = rowScreen ?? payload.journey.screens.first(where: {
            $0.id == screenID
        }) else {
            throw ExperienceInteractiveScreenError.journeyScreenNotFound(screenID)
        }

        let shared = try await runValues?.native(in: preparedFile)
        let runtime: NuxieNativeRuntime
        if let rowRuntime {
            runtime = rowRuntime
        } else if let shared {
            runtime = try await shared.sessions.openSession(
                artboardName: manifestScreen.artboardName, player: player.native,
                pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                bindDefaultViewModel: journeyScreen.defaultViewModelName != nil)
        } else {
            runtime = try await preparedFile.openSession(
                artboardName: manifestScreen.artboardName, player: player.native,
                pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                bindDefaultViewModel: journeyScreen.defaultViewModelName != nil)
        }
        let fontScope = ExperienceRuntimeFontScope()
        do {
            try ExperienceInteractiveExternalFontRegistration.register(
                renderPlan: payload.renderPlan,
                authenticatedAssets: payload.assets,
                in: fontScope
            )
        } catch {
            if rowRuntime == nil { try? await runtime.close() }
            fontScope.close()
            throw error
        }

        let rowHandles = ExperienceInteractiveRowHandles(runtime: runtime, tracksRow: rowRuntime != nil)
        let initialState: ExperienceInteractiveInitialState.Result
        var sharedExperienceRootName: String?
        let environmentReference: NuxieNativeViewModelReference?
        do {
            initialState = try await ExperienceInteractiveInitialState.apply(
                journey: retainedRowSnapshot == nil ? payload.journey : JourneyDocument(screens: payload.journey.screens, viewModelValues: []),
                screen: journeyScreen,
                renderPlan: payload.renderPlan,
                products: products,
                runtime: runtime,
                allocations: rowHandles,
                rootReference: rowReference
            )
            environmentReference = rowRuntime == nil
                ? try await runtime.bindGlobalViewModel(named: "env", sharingAcrossSessions: false) : nil
            let environmentBindings = ExperienceEnvironmentBindings(catalog: initialState.catalog)
            if let environmentReference {
                // Entry transitions must see host values during the initialization advance.
                let mutations = environmentBindings.mutations(reference: environmentReference,
                    reduceMotion: initialReduceMotion, fontScale: initialFontScale,
                    safeArea: initialSafeArea, colorScheme: initialColorScheme)
                if !mutations.isEmpty { _ = try await runtime.mutateViewModel(mutations) }
            }
            // The first frame draws themed colors from the instance for the device's appearance.
            if rowRuntime == nil, let initialColorScheme, environmentBindings.themeSelection(for: initialColorScheme) != nil {
                _ = try await runtime.bindGlobalViewModel(named: ExperienceEnvironmentBindings.themeGlobalName,
                    authoredInstanceNamed: initialColorScheme.label)
            }
            if let shared, let root = initialState.rootReference,
               let schemaIndex = initialState.schemaIndexByViewModel[root],
               initialState.catalog.properties.contains(where: {
                   $0.schemaIndex == schemaIndex && $0.name == "experience"
                       && $0.kind == .viewModel && $0.referencedSchemaIndex == shared.schemaIndex
               }), let nativeRoot = NuxieNativeViewModelReference(rawValue: root.rawValue) {
                sharedExperienceRootName = journeyScreen.defaultViewModelName
                _ = try await runtime.mutateViewModel([
                    .setViewModel(instance: nativeRoot, path: "experience", value: shared.reference),
                ])
                if rowRuntime == nil { _ = try await runtime.step(elapsedSeconds: 0) }
            }
        } catch {
            if rowRuntime == nil { try? await runtime.close() }
            else { await rowHandles.releaseAfterFailedPreparation() }
            fontScope.close()
            throw error
        }

        var seededHandles: [UInt64: NuxieNativeViewModelReference] = [:]
        if let retainedRowSnapshot, let rowReference {
            do {
                seededHandles = try await runtime.seedRow(rowReference, from: retainedRowSnapshot)
                await rowHandles.record(seededHandles.filter { $0.key != retainedRowSnapshot.rootInstanceID }.map(\.value))
                // Snapshot identities are writable only while their native
                // handles remain owned by this generation. Removal takes and
                // releases this same set along with the root.
            }
            catch { await rowHandles.releaseAfterFailedPreparation(); fontScope.close(); throw error }
        }

        var textInputs: [String: NativeExperienceTextInput] = [:]
        for input in payload.renderPlan.textInputs where input.screenId == screenID {
            guard textInputs.updateValue(input, forKey: input.inputId) == nil else {
                if rowRuntime == nil { try? await runtime.close() }
                else { await rowHandles.releaseAfterFailedPreparation() }
                fontScope.close()
                throw ExperienceInteractiveScreenError.invalidScreen(screenID)
            }
        }
        var schemaIndexByViewModel = initialState.schemaIndexByViewModel
        var snapshotTopology = ExperienceInteractiveSnapshotTopology()
        var trackedLists = ExperienceInteractiveTrackedListPlanner()
        var latestSnapshot: NuxieNativeViewModelSnapshot?
        // A seeded row's children are its own native handles, as allocated
        // children are on a first visit, and answer to the removed row's names.
        let seededReferences = Set(seededHandles.values.compactMap {
            ExperienceInteractiveViewModelReference(rawValue: $0.rawValue)
        })
        var viewModelsByIdentity = initialState.viewModelsByIdentity
        for (identity, snapshotID) in retainedIdentities where viewModelsByIdentity[identity] == nil {
            if let reference = seededHandles[snapshotID].flatMap({
                ExperienceInteractiveViewModelReference(rawValue: $0.rawValue)
            }) { viewModelsByIdentity[identity] = reference }
        }
        do {
            if let rootReference = initialState.rootReference {
                let snapshot = try await runtime.snapshot(NuxieNativeViewModelReference(rawValue: rootReference.rawValue)!)
                latestSnapshot = snapshot
                var preferredViewModels = initialState.viewModelsByProperty
                var preferredLists = initialState.itemsByList
                for value in snapshot.values {
                    guard let owner = ExperienceInteractiveViewModelReference(rawValue: value.ownerInstanceID),
                          seededReferences.contains(owner) else { continue }
                    switch value.value {
                    case .referencedInstance(let id):
                        if let child = ExperienceInteractiveViewModelReference(rawValue: id), seededReferences.contains(child) {
                            preferredViewModels[.init(owner: owner, path: value.name)] = child
                        }
                    case .list(let ids):
                        let items = ids.compactMap(ExperienceInteractiveViewModelReference.init(rawValue:))
                        if items.count == ids.count, items.allSatisfy(seededReferences.contains) {
                            preferredLists[.init(owner: owner, path: value.name)] = items
                        }
                    default: break
                    }
                }
                trackedLists = try snapshotTopology.reconcile(
                    snapshot: snapshot,
                    rootReference: rootReference,
                    preferredLists: preferredLists,
                    preferredViewModels: preferredViewModels,
                    preservingReferences: Set(initialState.schemaIndexByViewModel.keys).union(seededReferences),
                    schemaIndexByReference: &schemaIndexByViewModel
                )
            }
        } catch {
            if rowRuntime == nil { try? await runtime.close() }
            else { await rowHandles.releaseAfterFailedPreparation() }
            fontScope.close()
            throw error
        }
        let videoPlayback: ExperienceVideoPlayback?
        do {
            videoPlayback = rowRuntime != nil ? rowVideoPlayback : payload.renderPlan.videos.isEmpty ? nil : try await ExperienceVideoPlayback.open(
                runtime: runtime, payload: payload,
                artboardBounds: .zero,
                decoderPool: videoDecoderPool)
        } catch {
            if rowRuntime == nil { try? await runtime.close() }
            else { await rowHandles.releaseAfterFailedPreparation() }
            fontScope.close()
            throw error
        }
        return ExperienceInteractiveScreen(
            runtime: runtime,
            rowHandles: rowHandles,
            operationGate: operationGate,
            ownsRuntime: rowRuntime == nil,
            videoPlayback: videoPlayback,
            fontScope: fontScope,
            artboardBounds: CGRect(
                x: 0,
                y: 0,
                width: manifestScreen.width,
                height: manifestScreen.height
            ),
            valuePolicy: payload.valuePolicy,
            controlActionIds: payload.definition
                .flatMap { $0.controlsByScreen[screenID] }
                .map { Set($0.keys) } ?? [],
            declaredEventNames:
                payload.definition?.declaredEventNamesByScreen[screenID] ?? [],
            textInputs: textInputs,
            imageIDsByName: imageIDsByName,
            viewModelsByIdentity: viewModelsByIdentity,
            schemaIndexByViewModel: schemaIndexByViewModel,
            settableViewModels: Set(initialState.schemaIndexByViewModel.keys).union(seededReferences),
            viewModelCatalog: initialState.catalog,
            listIndexPathsBySchema: initialState.listIndexPathsBySchema,
            rootViewModelReference: initialState.rootReference,
            sharedExperienceRootName: sharedExperienceRootName,
            environmentReference: environmentReference,
            snapshotTopology: snapshotTopology,
            latestSnapshot: latestSnapshot,
            trackedLists: trackedLists
        )
    }

    /// Fires a confirmed save's continuation in a step of its own, with the
    /// values the save kept for it written back first.
    func confirmResponseSave(trigger: String, kept: [ExperienceRunSnapshot.Field])
        async throws -> ExperienceInteractiveStepResult {
        guard !trigger.isEmpty else {
            throw ExperienceInteractiveScreenError.stateContract("Missing response save continuation")
        }
        return try await step(elapsedSeconds: 0, confirmedResponseSave: (trigger, kept))
    }

    /// Both player owners restore the confirmed values before firing the continuation.
    func confirmedResponseSaveMutations(trigger: String, kept: [ExperienceRunSnapshot.Field])
        async throws -> [NuxieNativeViewModelMutation] {
        try requireWritableRow()
        let root = try await nativeRootReference()
        let restored = try ExperienceRunSnapshot(fields: kept).mutations(for: root)
        return restored + [.fireTrigger(instance: root, path: trigger)]
    }

    func environmentSnapshot() async throws -> NuxieNativeViewModelSnapshot? {
        guard let environmentReference else { return nil }
        let runtime = runtime
        return try await operationGate.withLock { try await runtime.snapshot(environmentReference) }
    }

    /// Writes the declared env slots. A color scheme also binds the matching `Theme` instance,
    /// in the same serialized operation, so the next step draws both together.
    func updateEnvironment(reduceMotion: Bool? = nil, fontScale: Double? = nil,
                           safeArea: ExperienceSafeAreaInsets? = nil,
                           viewport: ExperienceViewportEnvironment? = nil, fold: ExperienceFoldEnvironment? = nil,
                           colorScheme: ExperienceColorScheme? = nil) async throws {
        let runtime = runtime
        let batch = environmentReference.map {
            environmentBindings.mutations(reference: $0, reduceMotion: reduceMotion, fontScale: fontScale, safeArea: safeArea,
                viewport: viewport, fold: fold, colorScheme: colorScheme)
        } ?? []
        let theme = colorScheme.flatMap { environmentBindings.themeSelection(for: $0) == nil ? nil : $0 }
        guard !batch.isEmpty || theme != nil else { return }
        contentMeasurement.invalidate()
        try await operationGate.withLock { [self] in
            try await requireWritableRow()
            if !batch.isEmpty { _ = try await runtime.mutateViewModel(batch) }
            if let theme {
                _ = try await runtime.bindGlobalViewModel(named: ExperienceEnvironmentBindings.themeGlobalName,
                    authoredInstanceNamed: theme.label)
            }
        }
    }

    private var removedRowSnapshot: NuxieNativeViewModelSnapshot?
    var isRemovedPageRow: Bool { removedRowSnapshot != nil }

    // Called while the page operation gate is held, immediately after list-remove.
    func markRowRemoved(_ snapshot: NuxieNativeViewModelSnapshot) {
        removedRowSnapshot = snapshot
        latestSnapshot = snapshot
    }

    /// The snapshot instance each name resolved to while mounted, so the row
    /// a revisit seeds answers to the same `vmInstanceId` and `instanceName`.
    func identitySnapshotIDs() -> [ExperienceInteractiveViewModelIdentity: UInt64] {
        viewModelsByIdentity.compactMapValues { snapshotTopology.snapshotID(for: $0) }
    }

    // The page already holds operationGate. Never reacquire it or close shared resources.
    func takeOwnedRowHandles() async -> [NuxieNativeViewModelReference] {
        await rowHandles.take()
    }

    func closePageRow() {
        discardTextFrame()
        fontScope.close()
    }

    private func requireWritableRow() throws {
        assert(removedRowSnapshot == nil, "R6b: stale row binding used for a write")
        guard removedRowSnapshot == nil else { throw CancellationError() }
    }

    typealias RowStepper = @Sendable ([NuxieNativePointerEvent], [NuxieNativeFocusInput], Float, UInt64, Bool) async throws -> ExperienceInteractiveStepResult
    private var rowStepper: RowStepper?
    func setRowStepper(_ stepper: @escaping RowStepper) { rowStepper = stepper }

    func step(
        inputs: [ExperienceInteractiveInput] = [],
        pointers: [ExperienceInteractivePointerEvent] = [],
        focusInputs: [NuxieNativeFocusInput] = [],
        elapsedSeconds: Float,
        correlationID: UInt64 = 0,
        capturesTextLayout: Bool = false,
        confirmedResponseSave: (trigger: String, kept: [ExperienceRunSnapshot.Field])? = nil
    ) async throws -> ExperienceInteractiveStepResult {
        if let rowStepper {
            try await operationGate.withLock { [self] in
                if !(await isRemovedPageRow), let confirmed = confirmedResponseSave {
                    let mutations = try await confirmedResponseSaveMutations(trigger: confirmed.trigger, kept: confirmed.kept)
                    _ = try await runtime.mutateViewModel(mutations)
                    contentMeasurement.invalidate()
                }
            }
            // A removed requester may drain page effects, but may not send stale input.
            return try await rowStepper(isRemovedPageRow ? [] : pointers.map(Self.nativePointer),
                isRemovedPageRow ? [] : focusInputs, elapsedSeconds, correlationID, capturesTextLayout)
        }
        let nativeInputs = inputs.map(Self.nativeInput)
        let nativePointers = pointers.map(Self.nativePointer)
        let runtime = runtime
        return try await operationGate.withLock { [self] in
            if let failure = await takeDeferredMeasurementFailure() { throw failure }
            if let confirmed = confirmedResponseSave {
                let mutations = try await confirmedResponseSaveMutations(trigger: confirmed.trigger, kept: confirmed.kept)
                _ = try await runtime.mutateViewModel(mutations)
                contentMeasurement.invalidate()
            }
            let frame = try await runtime.stepWithSnapshot(
                inputs: nativeInputs,
                pointers: nativePointers,
                focusInputs: focusInputs,
                elapsedSeconds: elapsedSeconds,
                correlationID: correlationID,
                textRunNames: []
            )
            await countRuntimeSteps(1)
            var result = frame.result
            let eventSnapshot = frame.snapshot
            // The input step itself lays out in the Fixed viewport. Content height can only
            // have moved if the runtime is still animating or changed state or bound values.
            let layoutMayHaveChanged = result.keepGoing || !result.stateChanges.isEmpty
                || !result.viewModelChanges.isEmpty
            try await refreshLayoutBounds()
            if let videoPlayback {
                let videoActive = try await videoPlayback.tick()
                result.keepGoing = result.keepGoing || videoActive
            }
            // Project each committed step with its own snapshot, before the next layout
            // pass can change bindings. Layout passes must not discard saves or events.
            if let eventSnapshot { try? await refreshTrackedTopology(snapshot: eventSnapshot) }
            let inputResult = await projectStep(result, eventSnapshot: eventSnapshot, correlationID: correlationID)
            var effects = inputResult.effects
            var keepGoing = inputResult.keepGoing
            var finalResult = result
            var finalSnapshot = eventSnapshot
            if let measurement = await fitContentMeasurement(),
               contentMeasurement.begin(layoutMayHaveChanged: layoutMayHaveChanged) {
                let viewport = measurement.viewport
                do {
                    // User input is processed in the fixed viewport drawn on the previous frame.
                    // Then measure intrinsic content without publishing an intermediate drawable,
                    // and restore Fixed so the screen paints all of UIKit's assigned space.
                    for measure in [true, false] {
                        _ = try await presentationHeight.apply(to: runtime, fitContent: measure,
                            width: Float(viewport.width),
                            height: Float(measure ? measurement.measureHeight : Double(viewport.height)))
                        let settled = try await runtime.stepWithSnapshot(elapsedSeconds: 0,
                            correlationID: correlationID, textRunNames: [])
                        await countRuntimeSteps(1)
                        if measure {
                            intrinsicPresentationBounds.update(size: try await runtime.layoutSize())
                        }
                        if let snapshot = settled.snapshot { try? await refreshTrackedTopology(snapshot: snapshot) }
                        let projected = await projectStep(settled.result, eventSnapshot: settled.snapshot,
                            correlationID: correlationID)
                        effects += projected.effects
                        keepGoing = keepGoing || projected.keepGoing
                        finalResult = settled.result
                        finalSnapshot = settled.snapshot
                    }
                    // Geometry, accessibility and text input all use the restored full viewport.
                    await markLayoutReadbackPending(true)
                    try await refreshLayoutBounds()
                } catch {
                    // The runtime already committed this step's saves and events. Return them,
                    // and fail the screen on its next step instead of discarding the person's input.
                    contentMeasurement.invalidate()
                    await deferMeasurementFailure(error)
                    finalResult = result
                    finalSnapshot = eventSnapshot
                }
            }
            await captureTextFrame(finalResult, requested: capturesTextLayout, snapshot: finalSnapshot)
            return ExperienceInteractiveStepResult(keepGoing: keepGoing, pointerHits: inputResult.pointerHits,
                focusState: finalResult.focusState, effects: effects)
        }
    }

    private func countRuntimeSteps(_ count: Int) { runtimeStepCount += count }

    private func deferMeasurementFailure(_ error: Error) { deferredMeasurementFailure = error }

    private func takeDeferredMeasurementFailure() -> Error? {
        defer { deferredMeasurementFailure = nil }
        return deferredMeasurementFailure
    }

    private func captureTextFrame(_ result: NuxieNativePlayerStepResult, requested: Bool, snapshot: NuxieNativeViewModelSnapshot?) {
        guard requested else {
            pendingTextFrame = nil
            return
        }
        // Copy failure cannot discard committed step effects. A missing snapshot
        // travels with this frame so the consumer can withdraw stale editors.
        pendingTextFrame = ExperienceInteractiveTextFrame(
            snapshot: snapshot.map(Self.projectSnapshot), geometry: result.textGeometry)
    }

    func projectStep(
        _ result: NuxieNativePlayerStepResult,
        eventSnapshot: NuxieNativeViewModelSnapshot?,
        correlationID: UInt64
    ) -> ExperienceInteractiveStepResult {
        let frameSnapshot = eventSnapshot.map(Self.projectSnapshot)
        let schemaNames = result.events.isEmpty ? [:] : Dictionary(uniqueKeysWithValues: viewModelCatalog.schemas.map { ($0.index, $0.name) })
        let liveIDs = result.events.isEmpty ? [] : Set(eventSnapshot?.instances.map(\.id) ?? [])
        let effects = router.project(
            reportedEvents: result.events.map { event in
                var projected = ExperienceInteractiveEventSource.project(
                    Self.reportedEvent(event, snapshot: eventSnapshot), nativeID: event.sourceViewModelInstanceID,
                    rootID: eventSnapshot?.rootInstanceID,
                    liveIDs: liveIDs,
                    identities: viewModelsByIdentity,
                    controlActionIds: controlActionIds
                )
                projected.resolvedSource = frameSnapshot.map {
                    ExperienceResolvedEventSource(
                        nativeID: event.sourceViewModelInstanceID ?? $0.rootInstanceID,
                        snapshot: $0,
                        schemaNames: schemaNames
                    )
                }
                return projected
            },
            viewModelChanges: publishableViewModelChanges(result.viewModelChanges),
            hostCommands: result.hostCommands.map(Self.hostCommand),
            controlActionIds: controlActionIds,
            declaredEventNames: declaredEventNames,
            correlationID: correlationID
        )
        return ExperienceInteractiveStepResult(
            keepGoing: result.keepGoing,
            pointerHits: result.pointerHits.map(Self.pointerHit),
            focusState: result.focusState,
            effects: effects.map { effect in
                var captured = effect
                do {
                    captured.responseSave = try ExperienceResponseSaveRequest.capture(effect.kind,
                        snapshot: eventSnapshot, catalog: viewModelCatalog, policy: valuePolicy)
                } catch {
                    // Never include a sheet or arbitrary event properties in diagnostic output.
                    LogWarning("ExperienceInteractiveScreen: rejected native response save")
                }
                return captured
            }
        )
    }

    private func nativeRootReference() async throws -> NuxieNativeViewModelReference {
        if !ownsRuntime, let rootViewModelReference {
            return NuxieNativeViewModelReference(rawValue: rootViewModelReference.rawValue)!
        }
        return try await runtime.rootViewModelReference()
    }

    private func nativeSnapshot() async throws -> NuxieNativeViewModelSnapshot {
        if let removedRowSnapshot { return removedRowSnapshot }
        let root = try await nativeRootReference()
        return try await runtime.snapshot(root)
    }

    func projectRowStep(_ result: NuxieNativePlayerStepResult,
                        snapshot: NuxieNativeViewModelSnapshot, correlationID: UInt64, capturesTextLayout: Bool = false)
        async throws -> ExperienceInteractiveStepResult {
        // Topology readback cannot discard events from an already committed step.
        try? await refreshTrackedTopology(snapshot: snapshot)
        layoutBounds.update(size: try await runtime.layoutSize())
        captureTextFrame(result, requested: capturesTextLayout, snapshot: snapshot)
        return projectStep(result, eventSnapshot: snapshot, correlationID: correlationID)
    }

    func lifecycleMutations(_ snapshot: ExperienceScreenLifecycleSnapshot,
                            screen: JourneyScreen) throws -> [NuxieNativeViewModelMutation] {
        try requireWritableRow()
        guard let name = screen.defaultViewModelName, let rootViewModelReference else { return [] }
        let schema = try stateCompiler.schema(named: name)
        // Image-only and authored data-model rows can have no lifecycle branch.
        // Resolve lifecycle only through this row's declared screen property.
        guard stateCompiler.catalog.properties.contains(where: {
            $0.schemaIndex == schema.index && ($0.name == "screen" || $0.name == "screen/phase")
        }) else { return [] }
        let command = snapshot.stateCommand(viewModelName: name, instanceID: screen.defaultInstanceId,
            includesExitReason: supportsScreenExitReason(viewModelName: name))
        guard case .snapshot(let values) = command else { return [] }
        return try values.map { value in
            let property = try stateCompiler.property(at: value.path, startingWith: schema.index)
            return Self.nativeMutation(stateMutation(try stateCompiler.scalar(for: property,
                value: value.value, path: value.path), reference: rootViewModelReference, path: value.path))
        }
    }

    func rootViewModel() async throws -> ExperienceInteractiveViewModelReference {
        let reference = try await operationGate.withLock { [self] in try await nativeRootReference() }
        return ExperienceInteractiveViewModelReference(rawValue: reference.rawValue)!
    }

    func viewModel(
        named viewModelName: String,
        instanceID: String? = nil,
        instanceName: String? = nil,
        staged: [ExperienceInteractiveViewModelIdentity:
            ExperienceInteractiveViewModelReference] = [:]
    ) throws -> ExperienceInteractiveViewModelReference {
        let identity = ExperienceInteractiveViewModelIdentity(
            viewModelName: viewModelName,
            instanceID: instanceID,
            instanceName: instanceName
        )
        guard let reference = staged[identity] ?? viewModelsByIdentity[identity] else {
            throw ExperienceInteractiveScreenError.stateContract(
                "view model '\(viewModelName)' does not resolve instance '\(instanceID ?? "default")'"
            )
        }
        return reference
    }

    func makeViewModel(
        schemaIndex: Int,
        authoredInstanceIndex: Int? = nil
    ) async throws -> ExperienceInteractiveViewModelReference {
        return try await operationGate.withLock { [self] in
            try await requireWritableRow()
            let reference = try await rowHandles.makeViewModel(
                schemaIndex: schemaIndex,
                authoredInstanceIndex: authoredInstanceIndex
            )
            let productReference = ExperienceInteractiveViewModelReference(
                rawValue: reference.rawValue
            )!
            await recordSchema(schemaIndex, for: productReference)
            await recordSettable(productReference)
            return productReference
        }
    }

    private func recordSchema(
        _ schemaIndex: Int,
        for reference: ExperienceInteractiveViewModelReference
    ) {
        schemaIndexByViewModel[reference] = schemaIndex
    }

    private func recordSettable(_ reference: ExperienceInteractiveViewModelReference) {
        settableViewModels.insert(reference)
    }

    func mutateState(
        _ mutations: [ExperienceInteractiveStateMutation],
        correlationID: UInt64 = 0
    ) async throws -> ExperienceInteractiveMutationResult {
        let runtime = runtime
        contentMeasurement.invalidate()
        return try await operationGate.withLock { [self] in
            try await requireWritableRow()
            try await refreshTrackedTopology()
            let materialization = try await materializeListRowsIfNeeded(for: mutations)
            do {
                let translated = mutations.map {
                    Self.replacingReferences($0, with: materialization.references)
                }
                let plan = try await planStateMutations(
                    translated,
                    startingWith: materialization.trackedLists
                )
                let committedMutations = materialization.prefixMutations + plan.mutations
                let topologyPreferences = try await mutationTopologyPreferences(
                    for: committedMutations
                )
                let result = try await runtime.mutateViewModel(
                    committedMutations.map(Self.nativeMutation),
                    correlationID: correlationID
                )
                await commitTrackedLists(plan.trackedLists)
                await commitIdentityReplacements(materialization.references)
                let projected = await projectMutation(
                    result,
                    ignoringPrefixCount: materialization.prefixMutations.count,
                    correlationID: correlationID
                )
                try? await refreshTrackedTopology(
                    preferredLists: plan.trackedLists.itemsByList,
                    preferredViewModels: topologyPreferences.viewModelsByProperty
                )
                return projected
            } catch {
                try? await releaseTemporaryViewModels(materialization.temporaryReferences)
                throw error
            }
        }
    }

    private func releaseTemporaryViewModels(
        _ references: [ExperienceInteractiveViewModelReference]
    ) async throws {
        defer {
            for reference in references {
                settableViewModels.remove(reference)
                schemaIndexByViewModel.removeValue(forKey: reference)
            }
        }
        try await rowHandles.release(references.compactMap {
            NuxieNativeViewModelReference(rawValue: $0.rawValue)
        })
    }

    private struct StateMutationPlan: Sendable {
        let mutations: [ExperienceInteractiveStateMutation]
        let trackedLists: ExperienceInteractiveTrackedListPlanner
    }

    private struct MaterializationPlan: Sendable {
        let prefixMutations: [ExperienceInteractiveStateMutation]
        let references: [ExperienceInteractiveViewModelReference:
            ExperienceInteractiveViewModelReference]
        let temporaryReferences: [ExperienceInteractiveViewModelReference]
        let trackedLists: ExperienceInteractiveTrackedListPlanner

        static func unchanged(
            _ trackedLists: ExperienceInteractiveTrackedListPlanner
        ) -> MaterializationPlan {
            MaterializationPlan(
                prefixMutations: [],
                references: [:],
                temporaryReferences: [],
                trackedLists: trackedLists
            )
        }
    }

    /// The pinned C ABI can mutate a list by owner/index but cannot recover a
    /// child handle from a snapshot identity. Before an SDK list edit needs to
    /// rewrite authored `listIndex` fields, clone only the touched non-settable
    /// components into equivalent retained handles. Every inbound edge from an
    /// existing settable instance is staged in the same native batch as the
    /// requested edit and index writes, preserving aliases and rollback.
    private func materializeListRowsIfNeeded(
        for mutations: [ExperienceInteractiveStateMutation]
    ) async throws -> MaterializationPlan {
        var finalTopology = trackedLists
        _ = try finalTopology.expand(
            mutations,
            schemaIndexByReference: schemaIndexByViewModel,
            listIndexPathsBySchema: [:],
            settableReferences: []
        )
        let touchedLists = Set(mutations.compactMap(Self.listIdentity))
        var listsToMaterialize: Set<ExperienceInteractiveListIdentity> = []
        for identity in touchedLists {
            let finalItems = finalTopology.itemsByList[identity, default: []]
            if finalItems.contains(where: { item in
                guard !settableViewModels.contains(item),
                      let schema = schemaIndexByViewModel[item] else { return false }
                return !listIndexPathsBySchema[schema, default: []].isEmpty
            }) {
                listsToMaterialize.insert(identity)
            }
        }
        guard !listsToMaterialize.isEmpty else { return .unchanged(trackedLists) }
        guard let latestSnapshot else {
            throw ExperienceInteractiveScreenError.stateContract(
                "authored list rows require an authoritative native snapshot"
            )
        }

        var touchedSnapshotIDs: Set<UInt64> = []
        for identity in listsToMaterialize {
            for item in finalTopology.itemsByList[identity, default: []]
            where !settableViewModels.contains(item) {
                guard let snapshotID = snapshotTopology.snapshotID(for: item) else {
                    throw ExperienceInteractiveScreenError.stateContract(
                        "authored list row is absent from the authoritative snapshot"
                    )
                }
                touchedSnapshotIDs.insert(snapshotID)
            }
        }
        let settableSnapshotIDs: Set<UInt64> = Set(
            latestSnapshot.instances.compactMap { instance -> UInt64? in
                guard let reference = snapshotTopology.reference(forSnapshotID: instance.id),
                      settableViewModels.contains(reference) else {
                    return nil
                }
                return instance.id
            }
        )
        let snapshotIDsToClone = try ExperienceInteractiveSnapshotCloneScope.snapshotIDs(
            containing: touchedSnapshotIDs,
            snapshot: latestSnapshot,
            stoppingAt: settableSnapshotIDs
        )
        let cloned = try await cloneSnapshotGraph(
            snapshotIDs: snapshotIDsToClone,
            snapshot: latestSnapshot
        )
        let materialized = cloned.references
        var replacements: [ExperienceInteractiveViewModelReference:
            ExperienceInteractiveViewModelReference] = [:]
        for (snapshotID, replacement) in materialized {
            guard let oldReference = snapshotTopology.reference(forSnapshotID: snapshotID),
                  !settableViewModels.contains(oldReference) else { continue }
            replacements[oldReference] = replacement
        }

        var preparedTopology = trackedLists
        preparedTopology.replaceItems(replacements)
        var prefix: [ExperienceInteractiveStateMutation] = []
        for value in latestSnapshot.values {
            guard let owner = snapshotTopology.reference(
                forSnapshotID: value.ownerInstanceID
            ), settableViewModels.contains(owner) else { continue }
            switch value.value {
            case .referencedInstance(let childID):
                guard let child = snapshotTopology.reference(forSnapshotID: childID),
                      let replacement = replacements[child] else { continue }
                prefix.append(.setViewModel(owner, path: value.name, value: replacement))
            case .list(let childIDs):
                for (index, childID) in childIDs.enumerated() {
                    guard let child = snapshotTopology.reference(forSnapshotID: childID),
                          let replacement = replacements[child] else { continue }
                    prefix.append(.listSet(
                        owner,
                        path: value.name,
                        index: index,
                        value: replacement
                    ))
                }
            case .unsupported, .bytes, .number, .bool, .integer:
                break
            }
        }
        guard !prefix.isEmpty else {
            try? await releaseTemporaryViewModels(cloned.allocated)
            throw ExperienceInteractiveScreenError.stateContract(
                "authored list graph has no replaceable inbound native edge"
            )
        }
        return MaterializationPlan(
            prefixMutations: prefix,
            references: replacements,
            temporaryReferences: cloned.allocated,
            trackedLists: preparedTopology
        )
    }

    private struct ClonedSnapshotGraph: Sendable {
        let references: [UInt64: ExperienceInteractiveViewModelReference]
        let allocated: [ExperienceInteractiveViewModelReference]
    }

    private func cloneSnapshotGraph(
        snapshotIDs: Set<UInt64>,
        snapshot: NuxieNativeViewModelSnapshot
    ) async throws -> ClonedSnapshotGraph {
        let instances = Dictionary(uniqueKeysWithValues: snapshot.instances.map { ($0.id, $0) })
        let valuesByOwner = Dictionary(grouping: snapshot.values, by: \.ownerInstanceID)
        var references: [UInt64: ExperienceInteractiveViewModelReference] = [:]
        for instance in snapshot.instances {
            guard let reference = snapshotTopology.reference(forSnapshotID: instance.id),
                  settableViewModels.contains(reference) else { continue }
            references[instance.id] = reference
        }
        var visiting: Set<UInt64> = []
        var visited: Set<UInt64> = []
        var postorder: [UInt64] = []
        func visit(_ id: UInt64) throws {
            guard snapshotIDs.contains(id) else { return }
            guard instances[id] != nil else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "native snapshot graph references an unknown instance"
                )
            }
            if visited.contains(id) { return }
            guard visiting.insert(id).inserted else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "native snapshot graph contains a view-model cycle"
                )
            }
            for value in valuesByOwner[id, default: []] {
                switch value.value {
                case .referencedInstance(let child):
                    try visit(child)
                case .list(let children):
                    for child in children { try visit(child) }
                case .unsupported, .bytes, .number, .bool, .integer:
                    break
                }
            }
            visiting.remove(id)
            visited.insert(id)
            postorder.append(id)
        }
        for root in snapshotIDs.sorted() { try visit(root) }

        var allocated: Set<UInt64> = []
        var allocatedReferences: [ExperienceInteractiveViewModelReference] = []
        do {
            for id in postorder {
                guard let instance = instances[id] else { continue }
                let native = try await rowHandles.makeViewModel(schemaIndex: instance.schemaIndex)
                guard let reference = ExperienceInteractiveViewModelReference(
                    rawValue: native.rawValue
                ) else {
                    throw ExperienceInteractiveScreenError.stateContract(
                        "materialized view model has an invalid identity"
                    )
                }
                references[id] = reference
                allocated.insert(id)
                allocatedReferences.append(reference)
                schemaIndexByViewModel[reference] = instance.schemaIndex
                settableViewModels.insert(reference)
            }
            for id in postorder where allocated.contains(id) {
                guard let reference = references[id],
                      let schemaIndex = schemaIndexByViewModel[reference] else { continue }
                let scalars = try valuesByOwner[id, default: []].compactMap {
                    try cloneScalarMutation(
                        $0,
                        owner: reference,
                        schemaIndex: schemaIndex
                    )
                }
                if !scalars.isEmpty {
                    _ = try await runtime.mutateViewModel(
                        scalars.map(Self.nativeMutation),
                        correlationID: 0
                    )
                }
            }
            for id in postorder where allocated.contains(id) {
                guard let owner = references[id] else { continue }
                var structural: [ExperienceInteractiveStateMutation] = []
                for value in valuesByOwner[id, default: []] {
                    switch value.value {
                    case .referencedInstance(let child):
                        guard let childReference = references[child] else {
                            throw ExperienceInteractiveScreenError.stateContract(
                                "materialized graph omits a referenced view model"
                            )
                        }
                        structural.append(.setViewModel(
                            owner,
                            path: value.name,
                            value: childReference
                        ))
                    case .list(let children):
                        structural.append(.listClear(owner, path: value.name))
                        for (index, child) in children.enumerated() {
                            guard let childReference = references[child] else {
                                throw ExperienceInteractiveScreenError.stateContract(
                                    "materialized graph omits a list row"
                                )
                            }
                            structural.append(.listInsert(
                                owner,
                                path: value.name,
                                index: index,
                                value: childReference
                            ))
                        }
                    case .unsupported, .bytes, .number, .bool, .integer:
                        break
                    }
                }
                if !structural.isEmpty {
                    _ = try await runtime.mutateViewModel(
                        structural.map(Self.nativeMutation),
                        correlationID: 0
                    )
                }
            }
        } catch {
            try? await releaseTemporaryViewModels(allocatedReferences)
            throw error
        }
        return ClonedSnapshotGraph(
            references: references,
            allocated: allocatedReferences
        )
    }

    private func cloneScalarMutation(
        _ value: NuxieNativeViewModelSnapshot.Value,
        owner: ExperienceInteractiveViewModelReference,
        schemaIndex: Int
    ) throws -> ExperienceInteractiveStateMutation? {
        guard let property = viewModelCatalog.properties.first(where: {
            $0.schemaIndex == schemaIndex && $0.index == value.propertyIndex
        }) else {
            throw ExperienceInteractiveScreenError.stateContract(
                "native snapshot property is absent from the authenticated catalog"
            )
        }
        switch (property.kind, value.value) {
        case (.string, .bytes(let bytes)):
            return .setString(owner, path: value.name, value: bytes)
        case (.number, .number(let number)):
            return .setNumber(owner, path: value.name, value: number)
        case (.bool, .bool(let bool)):
            return .setBool(owner, path: value.name, value: bool)
        case (.color, .integer(let integer)):
            guard let color = UInt32(exactly: integer) else {
                throw ExperienceInteractiveScreenError.stateContract(value.name)
            }
            return .setColor(owner, path: value.name, value: color)
        case (.enumeration, .integer(let integer)):
            return .setEnumeration(owner, path: value.name, value: integer)
        case (.listIndex, .integer(let integer)):
            return .setListIndex(owner, path: value.name, value: integer)
        case (.image, .integer(let integer)):
            return .setImage(owner, path: value.name, value: integer)
        case (.trigger, _), (.viewModel, .referencedInstance), (.list, .list),
             (.unsupported, _):
            return nil
        case (.font, _), (.blob, _), (.artboard, _):
            throw ExperienceInteractiveScreenError.stateContract(
                "authored list row contains a value the pinned native API cannot clone"
            )
        default:
            throw ExperienceInteractiveScreenError.stateContract(
                "native snapshot value disagrees with its authenticated catalog kind"
            )
        }
    }

    private static func listIdentity(
        _ mutation: ExperienceInteractiveStateMutation
    ) -> ExperienceInteractiveListIdentity? {
        switch mutation {
        case .listInsert(let owner, let path, _, _),
             .listRemove(let owner, let path, _),
             .listSwap(let owner, let path, _, _),
             .listMove(let owner, let path, _, _),
             .listSet(let owner, let path, _, _),
             .listClear(let owner, let path):
            return ExperienceInteractiveListIdentity(owner: owner, path: path)
        case .setString, .setNumber, .setBool, .setColor, .setEnumeration,
             .fireTrigger, .setListIndex, .setImage, .setViewModel:
            return nil
        }
    }

    private static func replacingReferences(
        _ mutation: ExperienceInteractiveStateMutation,
        with replacements: [ExperienceInteractiveViewModelReference:
            ExperienceInteractiveViewModelReference]
    ) -> ExperienceInteractiveStateMutation {
        func replacement(
            _ reference: ExperienceInteractiveViewModelReference
        ) -> ExperienceInteractiveViewModelReference {
            replacements[reference] ?? reference
        }
        switch mutation {
        case .setString(let owner, let path, let value):
            return .setString(replacement(owner), path: path, value: value)
        case .setNumber(let owner, let path, let value):
            return .setNumber(replacement(owner), path: path, value: value)
        case .setBool(let owner, let path, let value):
            return .setBool(replacement(owner), path: path, value: value)
        case .setColor(let owner, let path, let value):
            return .setColor(replacement(owner), path: path, value: value)
        case .setEnumeration(let owner, let path, let value):
            return .setEnumeration(replacement(owner), path: path, value: value)
        case .fireTrigger(let owner, let path):
            return .fireTrigger(replacement(owner), path: path)
        case .setListIndex(let owner, let path, let value):
            return .setListIndex(replacement(owner), path: path, value: value)
        case .setImage(let owner, let path, let value):
            return .setImage(replacement(owner), path: path, value: value)
        case .setViewModel(let owner, let path, let value):
            return .setViewModel(
                replacement(owner),
                path: path,
                value: replacement(value)
            )
        case .listInsert(let owner, let path, let index, let value):
            return .listInsert(
                replacement(owner),
                path: path,
                index: index,
                value: replacement(value)
            )
        case .listRemove(let owner, let path, let index):
            return .listRemove(replacement(owner), path: path, index: index)
        case .listSwap(let owner, let path, let first, let second):
            return .listSwap(
                replacement(owner),
                path: path,
                first: first,
                second: second
            )
        case .listMove(let owner, let path, let from, let to):
            return .listMove(
                replacement(owner),
                path: path,
                from: from,
                to: to
            )
        case .listSet(let owner, let path, let index, let value):
            return .listSet(
                replacement(owner),
                path: path,
                index: index,
                value: replacement(value)
            )
        case .listClear(let owner, let path):
            return .listClear(replacement(owner), path: path)
        }
    }

    private func planStateMutations(
        _ mutations: [ExperienceInteractiveStateMutation],
        startingWith initial: ExperienceInteractiveTrackedListPlanner
    ) throws -> StateMutationPlan {
        var staged = initial
        let expanded = try staged.expand(
            mutations,
            schemaIndexByReference: schemaIndexByViewModel,
            listIndexPathsBySchema: listIndexPathsBySchema,
            settableReferences: settableViewModels
        )
        return StateMutationPlan(mutations: expanded, trackedLists: staged)
    }

    private func mutationTopologyPreferences(
        for mutations: [ExperienceInteractiveStateMutation]
    ) throws -> ExperienceInteractiveMutationTopologyPreferences {
        guard rootViewModelReference != nil else { return .empty }
        let hasViewModelAttachment = mutations.contains { mutation in
            if case .setViewModel = mutation { return true }
            return false
        }
        guard hasViewModelAttachment else { return .empty }
        guard let latestSnapshot else {
            throw ExperienceInteractiveScreenError.stateContract(
                "view-model mutation requires an authoritative native snapshot"
            )
        }
        return try ExperienceInteractiveMutationTopologyPreferences(
            mutations: mutations,
            snapshot: latestSnapshot,
            topology: snapshotTopology
        )
    }

    private func commitTrackedLists(_ value: ExperienceInteractiveTrackedListPlanner) {
        trackedLists = value
    }

    private func commitIdentityReplacements(
        _ replacements: [ExperienceInteractiveViewModelReference:
            ExperienceInteractiveViewModelReference]
    ) {
        guard !replacements.isEmpty else { return }
        viewModelsByIdentity = viewModelsByIdentity.mapValues {
            replacements[$0] ?? $0
        }
    }

    private func refreshTrackedTopology(
        snapshot suppliedSnapshot: NuxieNativeViewModelSnapshot? = nil,
        preferredLists:
            [ExperienceInteractiveListIdentity: [ExperienceInteractiveViewModelReference]] = [:],
        preferredViewModels:
            [ExperienceInteractiveViewModelPropertyIdentity:
                ExperienceInteractiveViewModelReference] = [:]
    ) async throws {
        guard let rootViewModelReference else { return }
        let snapshot: NuxieNativeViewModelSnapshot
        if let suppliedSnapshot { snapshot = suppliedSnapshot }
        else { snapshot = try await nativeSnapshot() }
        trackedLists = try snapshotTopology.reconcile(
            snapshot: snapshot,
            rootReference: rootViewModelReference,
            preferredLists: preferredLists,
            preferredViewModels: preferredViewModels,
            preservingReferences: settableViewModels,
            schemaIndexByReference: &schemaIndexByViewModel
        )
        latestSnapshot = snapshot
        reservedChangeFilter = ExperienceInteractiveReservedChangeFilter(
            snapshot: snapshot,
            catalog: viewModelCatalog,
            sharedExperience: sharedExperienceRootName != nil,
            preserving: reservedChangeFilter
        )
    }

    private func projectMutation(
        _ result: NuxieNativeViewModelMutationResult,
        ignoringPrefixCount prefixCount: Int,
        correlationID: UInt64
    ) -> ExperienceInteractiveMutationResult {
        let changes = result.changes.dropFirst(prefixCount)
        let effects = router.project(
            reportedEvents: [],
            viewModelChanges: publishableViewModelChanges(Array(changes)),
            hostCommands: [],
            declaredEventNames: declaredEventNames,
            correlationID: correlationID
        )
        return ExperienceInteractiveMutationResult(
            appliedCount: max(0, result.appliedCount - prefixCount),
            correlationID: result.correlationID,
            effects: effects
        )
    }

    private func publishableViewModelChanges(
        _ changes: [NuxieNativeViewModelChange]
    ) -> [ExperienceInteractiveViewModelChange] {
        changes.compactMap { change in
            let projected = Self.viewModelChange(change)
            return reservedChangeFilter.shouldSuppress(projected) ? nil : projected
        }
    }

    func supportsScreenExitReason(viewModelName: String) -> Bool {
        guard let schema = try? stateCompiler.schema(named: viewModelName) else { return false }
        return (try? stateCompiler.property(
            at: ExperienceScreenExitReason.path, startingWith: schema.index
        ))?.kind == .enumeration
    }

    /// Resolves SDK-authored identities and values entirely in Swift, then
    /// commits one generic typed mutation batch through the native actor.
    func applyStateCommand(
        _ command: ExperienceInteractiveStateCommand,
        correlationID: UInt64 = 0
    ) async throws -> ExperienceInteractiveMutationResult {
        let gate = stateCommandGate
        return try await gate.withLock { [self] in
            try await applyStateCommandLocked(command, correlationID: correlationID)
        }
    }

    private func screenOwnedValues(_ values: [ExperienceInteractiveStateCommand.Value])
        -> [ExperienceInteractiveStateCommand.Value] {
        guard let rootName = sharedExperienceRootName else { return values }
        return values.compactMap { value in
            guard value.viewModelName != "Experience" else { return nil }
            guard value.viewModelName == rootName else { return value }
            if value.path == "experience" || value.path.hasPrefix("experience/") { return nil }
            if value.path.isEmpty, case .object(let fields) = value.value {
                return .init(viewModelName: value.viewModelName, instanceID: value.instanceID,
                    instanceName: value.instanceName, path: value.path,
                    value: .object(fields.filter { $0.key != "experience" }))
            }
            return value
        }
    }

    private func applyStateCommandLocked(
        _ command: ExperienceInteractiveStateCommand,
        correlationID: UInt64
    ) async throws -> ExperienceInteractiveMutationResult {
        try requireWritableRow()
        let command: ExperienceInteractiveStateCommand = switch command {
        case .snapshot(let values):
            .snapshot(try stateCompiler.normalizeFlattenedEnvelopes(screenOwnedValues(values)))
        default:
            command
        }
        let allocation = try await allocateUnknownViewModels(in: command)
        do {
            let mutations = try stateMutations(for: command, staged: allocation.identities)
            guard !mutations.isEmpty else {
                viewModelsByIdentity.merge(allocation.identities) { _, staged in staged }
                return ExperienceInteractiveMutationResult(
                    appliedCount: 0,
                    correlationID: correlationID,
                    effects: []
                )
            }
            let result = try await mutateState(mutations, correlationID: correlationID)
            viewModelsByIdentity.merge(allocation.identities) { _, staged in staged }
            return result
        } catch {
            try? await releaseTemporaryViewModels(allocation.references)
            throw error
        }
    }

    private struct StateIdentityAllocation: Sendable {
        let identities: [ExperienceInteractiveViewModelIdentity:
            ExperienceInteractiveViewModelReference]
        let references: [ExperienceInteractiveViewModelReference]
    }

    private func allocateUnknownViewModels(
        in command: ExperienceInteractiveStateCommand
    ) async throws -> StateIdentityAllocation {
        var requested = Set<ExperienceInteractiveViewModelIdentity>()
        func recordOwner(_ value: ExperienceInteractiveStateCommand.Value) throws {
            requested.insert(.init(
                viewModelName: value.viewModelName,
                instanceID: value.instanceID,
                instanceName: value.instanceName
            ))
            let schema = try stateCompiler.schema(named: value.viewModelName)
            try collectReferencedIdentitiesForStateValue(
                value.value,
                path: value.path,
                schemaIndex: schema.index,
                into: &requested
            )
        }
        switch command {
        case .snapshot(let values):
            for value in values { try recordOwner(value) }
        case .value(let value):
            try recordOwner(value)
        case let .trigger(viewModelName, instanceID, instanceName, _),
             let .list(viewModelName, instanceID, instanceName, _, .remove(_)),
             let .list(viewModelName, instanceID, instanceName, _, .swap(_, _)),
             let .list(viewModelName, instanceID, instanceName, _, .move(_, _)),
             let .list(viewModelName, instanceID, instanceName, _, .clear):
            requested.insert(.init(
                viewModelName: viewModelName,
                instanceID: instanceID,
                instanceName: instanceName
            ))
        case let .list(viewModelName, instanceID, instanceName, path, .insert(_, value)),
             let .list(viewModelName, instanceID, instanceName, path, .set(_, value)):
            requested.insert(.init(
                viewModelName: viewModelName,
                instanceID: instanceID,
                instanceName: instanceName
            ))
            let schema = try stateCompiler.schema(named: viewModelName)
            let property = try stateCompiler.property(at: path, startingWith: schema.index)
            try collectReferencedIdentities(
                in: value,
                expectedSchemaIndex: property.referencedSchemaIndex,
                path: path,
                into: &requested
            )
        }

        var staged: [ExperienceInteractiveViewModelIdentity:
            ExperienceInteractiveViewModelReference] = [:]
        var allocated: [ExperienceInteractiveViewModelReference] = []
        do {
            for identity in requested.sorted(by: Self.identityComesFirst) {
                guard viewModelsByIdentity[identity] == nil else { continue }
                let schemas = viewModelCatalog.schemas.filter {
                    $0.name == identity.viewModelName
                }
                guard schemas.count == 1, let schema = schemas.first else {
                    throw ExperienceInteractiveScreenError.stateContract(
                        "view model '\(identity.viewModelName)' does not resolve exactly once"
                    )
                }
                let authoredIndex: Int?
                if let instanceName = identity.instanceName {
                    let authored = viewModelCatalog.authoredInstances.filter {
                        $0.schemaIndex == schema.index && $0.name == instanceName
                    }
                    guard authored.count == 1 else {
                        throw ExperienceInteractiveScreenError.stateContract(
                            "authored instance '\(instanceName)' does not resolve exactly once"
                        )
                    }
                    authoredIndex = authored[0].index
                } else {
                    authoredIndex = nil
                }
                let reference = try await makeViewModel(
                    schemaIndex: schema.index,
                    authoredInstanceIndex: authoredIndex
                )
                staged[identity] = reference
                allocated.append(reference)
            }
            return StateIdentityAllocation(identities: staged, references: allocated)
        } catch {
            try? await releaseTemporaryViewModels(allocated)
            throw error
        }
    }

    /// Mirrors the object-prefix expansion performed by `mutations`: an
    /// object at the schema root (or another non-property prefix) is a batch
    /// envelope, so resolve its leaf properties before collecting references.
    private func collectReferencedIdentitiesForStateValue(
        _ value: ExperienceInteractiveValue,
        path: String,
        schemaIndex: Int,
        into requested: inout Set<ExperienceInteractiveViewModelIdentity>
    ) throws {
        if case .object(let fields) = value,
           (try? stateCompiler.property(at: path, startingWith: schemaIndex)) == nil {
            for field in fields.sorted(by: { $0.key < $1.key }) {
                try collectReferencedIdentitiesForStateValue(
                    field.value,
                    path: path.isEmpty ? field.key : "\(path)/\(field.key)",
                    schemaIndex: schemaIndex,
                    into: &requested
                )
            }
            return
        }
        let property = try stateCompiler.property(at: path, startingWith: schemaIndex)
        try collectReferencedIdentities(
            in: value,
            expectedSchemaIndex: property.kind == .viewModel || property.kind == .list
                ? property.referencedSchemaIndex
                : nil,
            path: path,
            into: &requested
        )
    }

    private nonisolated static func identityComesFirst(
        _ lhs: ExperienceInteractiveViewModelIdentity,
        _ rhs: ExperienceInteractiveViewModelIdentity
    ) -> Bool {
        (lhs.viewModelName, lhs.instanceID ?? "", lhs.instanceName ?? "")
            < (rhs.viewModelName, rhs.instanceID ?? "", rhs.instanceName ?? "")
    }

    private func collectReferencedIdentities(
        in value: ExperienceInteractiveValue,
        expectedSchemaIndex: Int?,
        path: String,
        into result: inout Set<ExperienceInteractiveViewModelIdentity>
    ) throws {
        switch value {
        case .object(let fields):
            let object = try uniqueStateObject(fields)
            if object["viewModelId"] != nil
                || object["vmInstanceId"] != nil
                || object["instanceId"] != nil
                || object["instanceName"] != nil {
                let envelope = try stateCompiler.envelope(
                    from: value,
                    expectedSchemaIndex: expectedSchemaIndex,
                    path: path
                )
                result.insert(envelope.identity)
                for field in envelope.values {
                    let property = try stateCompiler.property(
                        at: field.key,
                        startingWith: envelope.schema.index
                    )
                    try collectReferencedIdentities(
                        in: field.value,
                        expectedSchemaIndex: property.kind == .viewModel || property.kind == .list
                            ? property.referencedSchemaIndex
                            : nil,
                        path: "\(path)/\(field.key)",
                        into: &result
                    )
                }
                return
            }
            for field in fields {
                try collectReferencedIdentities(
                    in: field.value,
                    expectedSchemaIndex: nil,
                    path: "\(path)/\(field.key)",
                    into: &result
                )
            }
        case .list(let values):
            for (index, value) in values.enumerated() {
                try collectReferencedIdentities(
                    in: value,
                    expectedSchemaIndex: expectedSchemaIndex,
                    path: "\(path)[\(index)]",
                    into: &result
                )
            }
        case .null, .bool, .number, .string, .bytes:
            break
        }
    }

    private func stateMutations(
        for command: ExperienceInteractiveStateCommand,
        staged: [ExperienceInteractiveViewModelIdentity:
            ExperienceInteractiveViewModelReference]
    ) throws -> [ExperienceInteractiveStateMutation] {
        switch command {
        case .snapshot(let values):
            return try normalizeSnapshotValues(values, staged: staged).flatMap {
                try mutations(for: $0, staged: staged)
            }
        case .value(let value):
            return try mutations(for: value, staged: staged)
        case let .trigger(viewModelName, instanceID, instanceName, path):
            return [.fireTrigger(
                try viewModel(
                    named: viewModelName,
                    instanceID: instanceID,
                    instanceName: instanceName,
                    staged: staged
                ),
                path: path
            )]
        case let .list(viewModelName, instanceID, instanceName, path, edit):
            let owner = try viewModel(
                named: viewModelName,
                instanceID: instanceID,
                instanceName: instanceName,
                staged: staged
            )
            let identity = ExperienceInteractiveListIdentity(owner: owner, path: path)
            let current = trackedLists.itemsByList[identity, default: []]
            switch edit {
            case .insert(let requestedIndex, let value):
                let index = max(0, min(requestedIndex ?? current.count, current.count))
                let row = try listRowMutations(
                    value,
                    owner: owner,
                    path: path,
                    staged: staged
                )
                return row.mutations + [.listInsert(
                    owner,
                    path: path,
                    index: index,
                    value: row.reference
                )]
            case .remove(let index):
                guard current.indices.contains(index) else {
                    throw ExperienceInteractiveScreenError.stateContract(
                        "list remove index \(index) is out of range"
                    )
                }
                return [.listRemove(owner, path: path, index: index)]
            case .swap(let first, let second):
                guard current.indices.contains(first), current.indices.contains(second) else {
                    throw ExperienceInteractiveScreenError.stateContract(
                        "list swap indexes \(first) and \(second) are out of range"
                    )
                }
                return [.listSwap(owner, path: path, first: first, second: second)]
            case .move(let from, let to):
                guard current.indices.contains(from), to >= 0, to <= current.count else {
                    throw ExperienceInteractiveScreenError.stateContract(
                        "list move indexes \(from) and \(to) are out of range"
                    )
                }
                return [.listMove(owner, path: path, from: from, to: to)]
            case .set(let index, let value):
                guard current.indices.contains(index) else {
                    throw ExperienceInteractiveScreenError.stateContract(
                        "list set index \(index) is out of range"
                    )
                }
                let row = try listRowMutations(
                    value,
                    owner: owner,
                    path: path,
                    staged: staged
                )
                if current[index] == row.reference {
                    return row.mutations
                }
                return row.mutations + [.listSet(
                    owner,
                    path: path,
                    index: index,
                    value: row.reference
                )]
            case .clear:
                return [.listClear(owner, path: path)]
            }
        }
    }

    private func listRowMutations(
        _ value: ExperienceInteractiveValue,
        owner: ExperienceInteractiveViewModelReference,
        path: String,
        staged: [ExperienceInteractiveViewModelIdentity:
            ExperienceInteractiveViewModelReference]
    ) throws -> (
        reference: ExperienceInteractiveViewModelReference,
        mutations: [ExperienceInteractiveStateMutation]
    ) {
        guard let ownerSchemaIndex = schemaIndexByViewModel[owner],
              let property = try? property(at: path, startingWith: ownerSchemaIndex),
              property.kind == .list else {
            throw ExperienceInteractiveScreenError.stateContract(
                "list item for '\(path)' has no authenticated list schema"
            )
        }
        let reference = try referencedViewModel(
            from: value,
            expectedSchemaIndex: property.referencedSchemaIndex,
            path: path,
            staged: staged
        )
        guard let rowSchemaIndex = schemaIndexByViewModel[reference],
              property.referencedSchemaIndex == nil
                || property.referencedSchemaIndex == rowSchemaIndex else {
            throw ExperienceInteractiveScreenError.stateContract(
                "list item for '\(path)' has the wrong authenticated schema"
            )
        }
        guard case .object(let fields) = value else {
            throw ExperienceInteractiveScreenError.stateContract(
                "list items require a canonical view-model envelope"
            )
        }
        let rowMutations = try ExperienceInteractiveStateCompiler.canonicalEnvelopeFields(
            fields
        ).flatMap { field in
            try mutations(
                reference: reference,
                schemaIndex: rowSchemaIndex,
                path: field.key,
                value: field.value,
                staged: staged
            )
        }
        return (reference, rowMutations)
    }

    func resolveViewModelChange(
        _ change: ExperienceInteractiveViewModelChange
    ) throws -> ExperienceInteractiveResolvedViewModelChange {
        guard let reference = snapshotTopology.reference(forSnapshotID: change.ownerInstanceID)
            ?? ExperienceInteractiveViewModelReference(rawValue: change.ownerInstanceID),
        let schemaIndex = schemaIndexByViewModel[reference],
        let property = viewModelCatalog.properties.first(where: {
            $0.schemaIndex == schemaIndex && $0.index == change.propertyIndex
        }) else {
            throw ExperienceInteractiveScreenError.stateContract(
                "runtime view-model change is absent from the authenticated catalog"
            )
        }
        guard let (identity, path) = publisherPath(
            reference: reference,
            path: property.name
        ) else {
            throw ExperienceInteractiveScreenError.stateContract(
                "runtime view-model publisher has no stable product identity"
            )
        }
        var visiting = Set<ExperienceInteractiveViewModelReference>()
        let projected = try canonicalValue(
            change.value,
            property: property,
            includeCompositeValues: true,
            visiting: &visiting
        )
        return ExperienceInteractiveResolvedViewModelChange(
            origin: change.origin,
            correlationID: change.correlationID,
            viewModelName: identity.viewModelName,
            instanceID: identity.instanceID,
            instanceName: identity.instanceName,
            path: path,
            value: projected,
            isTrigger: property.kind == .trigger
        )
    }

    /// Native changes identify their immediate owner, whereas Journey paths
    /// start at a registered product instance. Reuse the authoritative topology
    /// to find the nearest registered ancestor; never invent a product identity.
    private func publisherPath(
        reference: ExperienceInteractiveViewModelReference,
        path: String
    ) -> (ExperienceInteractiveViewModelIdentity, String)? {
        var pending = [(reference, path)]
        var visited = Set<ExperienceInteractiveViewModelReference>()
        var cursor = 0
        while cursor < pending.count {
            let (owner, ownerPath) = pending[cursor]
            cursor += 1
            guard visited.insert(owner).inserted else { continue }
            let identities = viewModelsByIdentity.filter { $0.value == owner }.map(\.key)
                .sorted {
                    ($0.viewModelName, $0.instanceID ?? "", $0.instanceName ?? "")
                        < ($1.viewModelName, $1.instanceID ?? "", $1.instanceName ?? "")
                }
            if let identity = identities.first { return (identity, ownerPath) }
            guard let snapshotID = snapshotTopology.snapshotID(for: owner),
                  let snapshot = latestSnapshot else { continue }
            // Aliased properties address the same native value. Select a stable
            // path; list rows instead require their own registered identity.
            let parents = snapshot.values.filter {
                if case .referencedInstance(let child) = $0.value { return child == snapshotID }
                return false
            }.sorted { ($0.name, $0.ownerInstanceID) < ($1.name, $1.ownerInstanceID) }
            for parent in parents {
                guard let parentReference = snapshotTopology.reference(forSnapshotID: parent.ownerInstanceID),
                      let parentSchema = schemaIndexByViewModel[parentReference],
                      viewModelCatalog.properties.contains(where: {
                          $0.schemaIndex == parentSchema && $0.index == parent.propertyIndex
                              && $0.name == parent.name && $0.kind == .viewModel
                      }) else { continue }
                pending.append((parentReference, "\(parent.name)/\(ownerPath)"))
            }
        }
        return nil
    }

    private func canonicalValue(
        _ value: ExperienceInteractiveViewModelValue,
        property: NuxieNativeViewModelCatalog.Property,
        includeCompositeValues: Bool,
        visiting: inout Set<ExperienceInteractiveViewModelReference>
    ) throws -> ExperienceInteractiveValue {
        switch (property.kind, value) {
        case (.string, .bytes(let bytes)):
            return String(data: bytes, encoding: .utf8).map(ExperienceInteractiveValue.string)
                ?? .bytes(bytes)
        case (.number, .number(let number)):
            return .number(Double(number))
        case (.bool, .bool(let bool)):
            return .bool(bool)
        case (.color, .integer(let integer)),
             (.listIndex, .integer(let integer)):
            return .number(Double(integer))
        case (.enumeration, .integer(let integer)):
            guard integer < UInt64(property.enumLabels.count) else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "runtime enumeration index is absent from the authenticated catalog"
                )
            }
            return .string(property.enumLabels[Int(integer)])
        case (.trigger, _):
            return .bool(true)
        case (.image, .integer(let imageID)):
            let names = imageIDsByName
                .filter { $0.value == imageID }
                .map(\.key)
                .sorted()
            return names.first.map(ExperienceInteractiveValue.string) ?? .number(Double(imageID))
        case (.viewModel, .referencedInstance(let instanceID)):
            return try canonicalIdentityValue(
                instanceID,
                includeValues: includeCompositeValues,
                visiting: &visiting
            )
        case (.list, .list(let instanceIDs)):
            return .list(try instanceIDs.map {
                try canonicalIdentityValue(
                    $0,
                    includeValues: includeCompositeValues,
                    visiting: &visiting
                )
            })
        default:
            throw ExperienceInteractiveScreenError.stateContract(
                "runtime value for '\(property.name)' does not match the authenticated property kind"
            )
        }
    }

    private func canonicalIdentityValue(
        _ rawValue: UInt64,
        includeValues: Bool,
        visiting: inout Set<ExperienceInteractiveViewModelReference>
    ) throws
        -> ExperienceInteractiveValue
    {
        guard let reference = ExperienceInteractiveViewModelReference(rawValue: rawValue),
              let schemaIndex = schemaIndexByViewModel[reference],
              let schema = viewModelCatalog.schemas.first(where: { $0.index == schemaIndex }) else {
            throw ExperienceInteractiveScreenError.stateContract(
                "runtime view-model reference is absent from the authenticated topology"
            )
        }
        guard let identity = (viewModelsByIdentity
            .filter { $0.value == reference }
            .map(\.key)
            .sorted {
                let lhs = ($0.instanceID ?? "", $0.instanceName ?? "")
                let rhs = ($1.instanceID ?? "", $1.instanceName ?? "")
                return lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 < rhs.0
            }
            .first) else {
            throw ExperienceInteractiveScreenError.stateContract(
                "runtime view-model reference has no stable product identity"
            )
        }
        var fields = [ExperienceInteractiveField(
            key: "viewModelId",
            value: .string(identity.viewModelName)
        )]
        if let instanceID = identity.instanceID {
            fields.append(.init(key: "vmInstanceId", value: .string(instanceID)))
        }
        if let instanceName = identity.instanceName {
            fields.append(.init(key: "instanceName", value: .string(instanceName)))
        }
        let expandsValues = includeValues && visiting.insert(reference).inserted
        defer {
            if expandsValues { visiting.remove(reference) }
        }
        if expandsValues {
            guard let snapshot = latestSnapshot,
                  let snapshotID = snapshotTopology.snapshotID(for: reference),
                  snapshot.instances.contains(where: {
                      $0.id == snapshotID && $0.schemaIndex == schema.index
                  }) else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "runtime view-model reference is absent from the authoritative snapshot"
                )
            }
            var values: [ExperienceInteractiveField] = []
            for value in snapshot.values where value.ownerInstanceID == snapshotID {
                guard let property = viewModelCatalog.properties.first(where: {
                    $0.schemaIndex == schema.index && $0.index == value.propertyIndex
                }) else {
                    throw ExperienceInteractiveScreenError.stateContract(
                        "snapshot value is absent from the authenticated catalog"
                    )
                }
                guard let projected = try canonicalSnapshotValue(
                    value.value,
                    property: property,
                    includeCompositeValues: true,
                    visiting: &visiting
                ) else { continue }
                values.append(.init(key: property.name, value: projected))
            }
            values.sort { $0.key < $1.key }
            fields.append(.init(key: "values", value: .object(values)))
        }
        return .object(fields.sorted { $0.key < $1.key })
    }

    private func canonicalSnapshotValue(
        _ value: NuxieNativeViewModelValue,
        property: NuxieNativeViewModelCatalog.Property,
        includeCompositeValues: Bool,
        visiting: inout Set<ExperienceInteractiveViewModelReference>
    ) throws -> ExperienceInteractiveValue? {
        switch (property.kind, value) {
        case (.viewModel, .referencedInstance(let snapshotID)):
            guard let reference = snapshotTopology.reference(forSnapshotID: snapshotID),
                  viewModelsByIdentity.values.contains(reference) else {
                return nil
            }
            guard schemaIndexByViewModel[reference] != nil else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "snapshot view-model reference is absent from the authenticated topology"
                )
            }
            return try canonicalIdentityValue(
                reference.rawValue,
                includeValues: includeCompositeValues,
                visiting: &visiting
            )
        case (.list, .list(let snapshotIDs)):
            let references = snapshotIDs.compactMap {
                snapshotTopology.reference(forSnapshotID: $0)
            }
            guard references.count == snapshotIDs.count,
                  references.allSatisfy({ viewModelsByIdentity.values.contains($0) }) else {
                return nil
            }
            return .list(try references.map { reference in
                try canonicalIdentityValue(
                    reference.rawValue,
                    includeValues: includeCompositeValues,
                    visiting: &visiting
                )
            })
        default:
            return try canonicalValue(
                Self.viewModelValue(value),
                property: property,
                includeCompositeValues: false,
                visiting: &visiting
            )
        }
    }

    private func normalizeSnapshotValues(
        _ values: [ExperienceInteractiveStateCommand.Value],
        staged: [ExperienceInteractiveViewModelIdentity:
            ExperienceInteractiveViewModelReference]
    ) throws -> [ExperienceInteractiveStateCommand.Value] {
        _ = staged
        return try stateCompiler.normalizeFlattenedEnvelopes(values)
    }

    private func mutations(
        for value: ExperienceInteractiveStateCommand.Value,
        staged: [ExperienceInteractiveViewModelIdentity:
            ExperienceInteractiveViewModelReference]
    ) throws -> [ExperienceInteractiveStateMutation] {
        let reference = try viewModel(
            named: value.viewModelName,
            instanceID: value.instanceID,
            instanceName: value.instanceName,
            staged: staged
        )
        guard let schemaIndex = schemaIndexByViewModel[reference] else {
            throw ExperienceInteractiveScreenError.stateContract(
                "view-model has no authenticated schema"
            )
        }
        return try mutations(
            reference: reference,
            schemaIndex: schemaIndex,
            path: value.path,
            value: value.value,
            staged: staged
        )
    }

    private func mutations(
        reference: ExperienceInteractiveViewModelReference,
        schemaIndex: Int,
        path: String,
        value: ExperienceInteractiveValue,
        staged: [ExperienceInteractiveViewModelIdentity:
            ExperienceInteractiveViewModelReference]
    ) throws -> [ExperienceInteractiveStateMutation] {
        if case .object(let fields) = value,
           (try? property(at: path, startingWith: schemaIndex)) == nil {
            return try fields.sorted { $0.key < $1.key }.flatMap { field in
                try mutations(
                    reference: reference,
                    schemaIndex: schemaIndex,
                    path: path.isEmpty ? field.key : "\(path)/\(field.key)",
                    value: field.value,
                    staged: staged
                )
            }
        }
        let property = try property(at: path, startingWith: schemaIndex)
        switch (property.kind, value) {
        case (.viewModel, .object(let fields)):
            let child = try referencedViewModel(
                from: value,
                expectedSchemaIndex: property.referencedSchemaIndex,
                path: path,
                staged: staged
            )
            guard let childSchemaIndex = schemaIndexByViewModel[child],
                  property.referencedSchemaIndex == nil
                    || property.referencedSchemaIndex == childSchemaIndex else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "view-model value for '\(path)' has the wrong authenticated schema"
                )
            }
            var result: [ExperienceInteractiveStateMutation] = [
                .setViewModel(reference, path: path, value: child),
            ]
            for field in try ExperienceInteractiveStateCompiler.canonicalEnvelopeFields(fields) {
                result.append(contentsOf: try mutations(
                    reference: child,
                    schemaIndex: childSchemaIndex,
                    path: field.key,
                    value: field.value,
                    staged: staged
                ))
            }
            return result
        case (.list, .list(let values)):
            var result: [ExperienceInteractiveStateMutation] = [
                .listClear(reference, path: path),
            ]
            for (index, item) in values.enumerated() {
                let child = try referencedViewModel(
                    from: item,
                    expectedSchemaIndex: property.referencedSchemaIndex,
                    path: path,
                    staged: staged
                )
                guard let childSchemaIndex = schemaIndexByViewModel[child],
                      property.referencedSchemaIndex == nil
                        || property.referencedSchemaIndex == childSchemaIndex else {
                    throw ExperienceInteractiveScreenError.stateContract(
                        "list item for '\(path)' has the wrong authenticated schema"
                    )
                }
                if case .object(let fields) = item {
                    for field in try ExperienceInteractiveStateCompiler.canonicalEnvelopeFields(
                        fields
                    ) {
                        result.append(contentsOf: try mutations(
                            reference: child,
                            schemaIndex: childSchemaIndex,
                            path: field.key,
                            value: field.value,
                            staged: staged
                        ))
                    }
                }
                result.append(.listInsert(
                    reference,
                    path: path,
                    index: index,
                    value: child
                ))
            }
            return result
        default:
            return [stateMutation(
                try stateCompiler.scalar(for: property, value: value, path: path),
                reference: reference,
                path: path
            )]
        }
    }

    private func uniqueStateObject(
        _ fields: [ExperienceInteractiveField]
    ) throws -> [String: ExperienceInteractiveValue] {
        try ExperienceInteractiveStateCompiler.uniqueObject(
            fields,
            label: "view-model envelope"
        )
    }

    nonisolated static func exactUnsignedStateValue(_ number: Double) -> UInt64? {
        ExperienceInteractiveStateCompiler.exactUnsigned(number)
    }

    private func stateMutation(
        _ scalar: ExperienceInteractiveStateCompiler.Scalar,
        reference: ExperienceInteractiveViewModelReference,
        path: String
    ) -> ExperienceInteractiveStateMutation {
        switch scalar {
        case .string(let value): .setString(reference, path: path, value: value)
        case .number(let value): .setNumber(reference, path: path, value: value)
        case .bool(let value): .setBool(reference, path: path, value: value)
        case .color(let value): .setColor(reference, path: path, value: value)
        case .enumeration(let value): .setEnumeration(reference, path: path, value: value)
        case .trigger: .fireTrigger(reference, path: path)
        case .listIndex(let value): .setListIndex(reference, path: path, value: value)
        case .image(let value): .setImage(reference, path: path, value: value)
        }
    }

    private func property(
        at path: String,
        startingWith initialSchemaIndex: Int
    ) throws -> NuxieNativeViewModelCatalog.Property {
        try stateCompiler.property(at: path, startingWith: initialSchemaIndex)
    }

    private func referencedViewModel(
        from value: ExperienceInteractiveValue,
        expectedSchemaIndex: Int?,
        path: String,
        staged: [ExperienceInteractiveViewModelIdentity:
            ExperienceInteractiveViewModelReference]
    ) throws -> ExperienceInteractiveViewModelReference {
        let envelope = try stateCompiler.envelope(
            from: value,
            expectedSchemaIndex: expectedSchemaIndex,
            path: path
        )
        return try viewModel(
            named: envelope.identity.viewModelName,
            instanceID: envelope.identity.instanceID,
            instanceName: envelope.identity.instanceName,
            staged: staged
        )
    }

    func snapshot() async throws -> ExperienceInteractiveViewModelSnapshot {
        let value = try await operationGate.withLock { [self] in try await nativeSnapshot() }
        return Self.projectSnapshot(value)
    }

    private static func projectSnapshot(_ value: NuxieNativeViewModelSnapshot) -> ExperienceInteractiveViewModelSnapshot {
        ExperienceInteractiveViewModelSnapshot(
            rootInstanceID: value.rootInstanceID,
            instances: value.instances.map {
                ExperienceInteractiveViewModelSnapshot.Instance(
                    id: $0.id,
                    schemaIndex: $0.schemaIndex,
                    valueRange: $0.valueRange
                )
            },
            values: value.values.map {
                ExperienceInteractiveViewModelSnapshot.Value(
                    ownerInstanceID: $0.ownerInstanceID,
                    propertyIndex: $0.propertyIndex,
                    name: $0.name,
                    value: Self.viewModelValue($0.value)
                )
            }
        )
    }

    /// Commits scripted input through generated state and an existing VM trigger.
    /// Returns nil for an ordinary, non-scripted input.
    func commitTextInput(inputID: String, value: String, ownerInstanceID: UInt64? = nil) async throws -> ExperienceInteractiveMutationResult? {
        guard let input = textInputs[inputID] else {
            throw ExperienceInteractiveScreenError.textInputNotFound(inputID)
        }
        guard input.editable else {
            throw ExperienceInteractiveScreenError.textInputNotEditable(inputID)
        }
        guard let ownerInstanceID else { return nil }
        let stateCompiler = self.stateCompiler
        contentMeasurement.invalidate()
        return try await operationGate.withLock { [self] in
            try await requireWritableRow()
            let current = try await runtime.fieldOwnerSnapshot(ownerInstanceID)
            guard current.rootInstanceID == ownerInstanceID,
                  let owner = current.instances.first(where: { $0.id == ownerInstanceID }),
                  let reference = NuxieNativeViewModelReference(rawValue: ownerInstanceID) else {
                throw ExperienceInteractiveScreenError.stateContract("Native input owner is no longer present")
            }
            guard let paths = try stateCompiler.scriptedInputCommitPaths(
                nodeID: input.viewNodeId, rootSchemaIndex: owner.schemaIndex
            ) else { return nil }
            let limited = ExperienceTextInputLimit.apply(value, maximum: input.maxLength)
            let result = try await runtime.mutateFieldOwner(ownerInstanceID, mutations: [
                .setString(instance: reference, path: paths.value, value: Data(limited.utf8)),
                .fireTrigger(instance: reference, path: paths.commit),
            ])
            return await projectMutation(result, ignoringPrefixCount: 0, correlationID: 0)
        }
    }

    func setSemanticInputContentOffset(captureID: UUID, inputID: String, nodeID: UInt32, offset: CGPoint) async throws {
        guard let input = textInputs[inputID], input.editable else {
            throw ExperienceInteractiveScreenError.textInputNotEditable(inputID)
        }
        let runtime = runtime
        contentMeasurement.invalidate()
        try await operationGate.withLock { [self] in
            try await requireWritableRow()
            try await runtime.setFieldContentOffset(captureID: captureID, nodeID: nodeID,
                name: input.textInputName, x: Float(offset.x), y: Float(offset.y))
        }
    }

    func readSemanticText(captureID: UUID, inputID: String, nodeID: UInt32) async throws -> ExperienceTextInputSource {
        guard let input = textInputs[inputID], input.editable else {
            throw ExperienceInteractiveScreenError.textInputNotEditable(inputID)
        }
        let runtime = runtime
        return try await operationGate.withLock { [self] in
            guard !(await isRemovedPageRow) else { throw CancellationError() }
            let bytes = try await runtime.readFieldString(captureID: captureID, nodeID: nodeID, name: input.textInputName)
            guard let text = String(data: bytes, encoding: .utf8) else {
                throw ExperienceInteractiveScreenError.stateContract("Native input contains invalid UTF-8")
            }
            let owner = try await runtime.fieldViewModelInstance(captureID: captureID, nodeID: nodeID, name: input.textInputName)
            return ExperienceTextInputSource(text: text, ownerInstanceID: owner)
        }
    }

    func readPresentedFieldString(captureID: UUID, nodeID: UInt32, name: String) async throws -> String {
        let runtime = runtime
        return try await operationGate.withLock { [self] in
            guard !(await isRemovedPageRow) else { throw CancellationError() }
            let bytes = try await runtime.readFieldString(captureID: captureID, nodeID: nodeID, name: name)
            guard let text = String(data: bytes, encoding: .utf8) else {
                throw ExperienceInteractiveScreenError.stateContract("Native input contains invalid UTF-8")
            }
            return text
        }
    }

    func metalDevice() async throws -> ExperienceInteractiveMetalDevice {
        ExperienceInteractiveMetalDevice(value: try await runtime.metalDevice().value)
    }

    func resize(pixelWidth: UInt32, pixelHeight: UInt32, layoutScaleFactor: Float) async throws
        -> ExperienceInteractiveRenderOutcome
    {
        let runtime = runtime
        return try await operationGate.withLock { [self] in
            try await requireWritableRow()
            await discardTextFrame()
            if pixelWidth > 0, pixelHeight > 0 {
                await resizePresentationViewport(CGSize(width: Double(Float(pixelWidth) / layoutScaleFactor),
                    height: Double(Float(pixelHeight) / layoutScaleFactor)))
                contentMeasurement.invalidate()
                try await runtime.setLayoutSize(width: Float(pixelWidth) / layoutScaleFactor,
                    height: Float(pixelHeight) / layoutScaleFactor)
                await markLayoutReadbackPending(true)
            } else {
                await markLayoutReadbackPending(false)
                try await videoPlayback?.resizeViewport(bounds: .zero)
            }
            // All platform hosts resize here, including macOS. Keep the env
            // dimensions in the same serial operation as the layout size.
            if let environmentReference {
                let viewport = ExperienceViewportEnvironment(
                    width: Double(Float(pixelWidth) / layoutScaleFactor),
                    height: await self.environmentHeight(surfaceHeight: Double(Float(pixelHeight) / layoutScaleFactor)))
                let writes = environmentBindings.mutations(reference: environmentReference, viewport: viewport)
                if !writes.isEmpty { _ = try await runtime.mutateViewModel(writes) }
            }
            let outcome = try await runtime.resize(pixelWidth: pixelWidth, pixelHeight: pixelHeight)
            return Self.renderOutcome(outcome)
        }
    }

    private func environmentHeight(surfaceHeight: Double) -> Double {
        fitsContentHeight ? (availablePresentationHeight ?? surfaceHeight) : surfaceHeight
    }

    private func markLayoutReadbackPending(_ pending: Bool) { needsLayoutReadback = pending }

    private func setPresentationViewport(_ size: CGSize?) { presentationViewportSize = size }

    /// A fit-content sheet that fills its native viewport follows that viewport's resizes.
    private func resizePresentationViewport(_ size: CGSize) {
        if presentationViewportSize != nil { presentationViewportSize = size }
    }

    /// The viewport a fit-content sheet draws in, and the height its content is measured against.
    private func fitContentMeasurement() -> (viewport: CGSize, measureHeight: Double)? {
        guard fitsContentHeight, let viewport = presentationViewportSize else { return nil }
        return (viewport, availablePresentationHeight ?? Double(viewport.height))
    }

    private func refreshLayoutBounds() async throws {
        guard needsLayoutReadback || fitsContentHeight else { return }
        let size = try await runtime.layoutSize()
        layoutBounds.update(size: size)
        try await videoPlayback?.resizeViewport(bounds: artboardBounds)
        needsLayoutReadback = false
    }

    func enableSemantics() async throws {
        let runtime = runtime
        try await operationGate.withLock { try await runtime.enableSemantics() }
    }

    func queueSemanticAction(captureID: UUID, nodeID: UInt32, action: NuxieNativeSemanticAction) async throws {
        let runtime = runtime
        contentMeasurement.invalidate()
        try await operationGate.withLock { [self] in
            try await requireWritableRow()
            try await runtime.queueSemanticAction(captureID: captureID, nodeID: nodeID, action: action)
        }
    }

    func retireSemanticCapture() async throws {
        let runtime = runtime
        try await operationGate.withLock { try await runtime.retireSemanticCapture() }
    }

    func setMediaVisible(_ visible: Bool) async throws {
        try await operationGate.withLock { [self] in
            try await videoPlayback?.setSuspended(reason: 1, enabled: !visible)
        }
    }

    func render(
        layoutScaleFactor: Float,
        drawable: ExperienceInteractiveDrawable?,
        isOccluded: Bool = false,
        clearColor: UInt32 = 0,
        completion: (@Sendable () -> Void)? = nil
    ) async throws -> ExperienceInteractiveRenderOutcome {
        try await renderFrame(layoutScaleFactor: layoutScaleFactor, drawable: drawable, isOccluded: isOccluded,
            clearColor: clearColor, capturesSemantics: false, completion: completion).outcome
    }

    /// Capture and render share the occurrence lock, preventing intervening state/geometry writes.
    func renderFrame(
        layoutScaleFactor: Float,
        drawable: ExperienceInteractiveDrawable?,
        isOccluded: Bool = false,
        clearColor: UInt32 = 0,
        capturesSemantics: Bool,
        readback: NuxieNativeFrameReadback? = nil,
        capturesCaptions: Bool = false,
        completion: (@Sendable () -> Void)? = nil
    ) async throws -> ExperienceInteractiveRenderedFrame {
        let state: NuxieNativeDrawableState
        if let drawable {
            state = .available(NuxieNativeDrawable(drawable.value))
        } else {
            state = isOccluded ? .occluded : .timeout
        }
        let runtime = runtime
        let nativeInputs = Array(Set(textInputs.values.filter(\.editable).map(\.textInputName))).sorted()
        return try await operationGate.withLock { [self] in
            try await videoPlayback?.setSuspended(reason: 1, enabled: isOccluded)
            let text = await pendingTextFrame
            let ready = try await videoPlayback?.isReadyForPresentation() ?? true
            let frame = try await runtime.renderFrame(layoutScaleFactor: layoutScaleFactor,
                drawable: ready ? state : .timeout, clearColor: clearColor, readback: readback,
                capturesSemantics: capturesSemantics, nativeInputs: nativeInputs, completion: completion)
            let outcome = frame.outcome
            let semantics = frame.semantics
            let captions: [ExperienceInteractiveVideoCaption]?
            if capturesCaptions, outcome.disposition == .presented {
                captions = try await videoPlayback?.captions() ?? []
            } else { captions = nil }
            return ExperienceInteractiveRenderedFrame(outcome: Self.renderOutcome(outcome), semantics: semantics,
                text: outcome.disposition == .presented ? text : nil, captions: captions)
        }
    }

    func discardTextFrame() { pendingTextFrame = nil }

    func pagePresentationContent() -> (text: ExperienceInteractiveTextFrame?, nativeInputs: [String]) {
        guard !isRemovedPageRow else { return (nil, []) }
        return (pendingTextFrame, Array(Set(textInputs.values.filter(\.editable).map(\.textInputName))).sorted())
    }

    func close() async throws {
        let runtime = runtime
        defer { fontScope.close() }
        try await operationGate.withLock { [self] in
            await discardTextFrame()
            if ownsRuntime {
                await videoPlayback?.close()
                try await runtime.close()
            }
        }
    }

    private static func nativeInput(_ input: ExperienceInteractiveInput)
        -> NuxieNativePlayerInput
    {
        switch input {
        case .bool(let name, let value): .bool(name: name, value: value)
        case .number(let name, let value): .number(name: name, value: value)
        case .trigger(let name): .trigger(name: name)
        }
    }

    static func nativePointer(_ pointer: ExperienceInteractivePointerEvent)
        -> NuxieNativePointerEvent
    {
        let kind: NuxieNativePointerKind = switch pointer.kind {
        case .down: .down
        case .move: .move
        case .up: .up
        case .exit: .exit
        }
        return NuxieNativePointerEvent(
            kind: kind,
            x: pointer.x,
            y: pointer.y,
            pointerID: pointer.pointerID,
            timestamp: pointer.timestamp
        )
    }

    private static func nativeMutation(_ mutation: ExperienceInteractiveStateMutation)
        -> NuxieNativeViewModelMutation
    {
        switch mutation {
        case .setString(let owner, let path, let value):
            .setString(instance: nativeReference(owner), path: path, value: value)
        case .setNumber(let owner, let path, let value):
            .setNumber(instance: nativeReference(owner), path: path, value: value)
        case .setBool(let owner, let path, let value):
            .setBool(instance: nativeReference(owner), path: path, value: value)
        case .setColor(let owner, let path, let value):
            .setColor(instance: nativeReference(owner), path: path, value: value)
        case .setEnumeration(let owner, let path, let value):
            .setEnumeration(instance: nativeReference(owner), path: path, value: value)
        case .fireTrigger(let owner, let path):
            .fireTrigger(instance: nativeReference(owner), path: path)
        case .setListIndex(let owner, let path, let value):
            .setListIndex(instance: nativeReference(owner), path: path, value: value)
        case .setImage(let owner, let path, let value):
            .setImage(instance: nativeReference(owner), path: path, value: value)
        case .setViewModel(let owner, let path, let value):
            .setViewModel(
                instance: nativeReference(owner),
                path: path,
                value: nativeReference(value)
            )
        case .listInsert(let owner, let path, let index, let value):
            .listInsert(
                instance: nativeReference(owner),
                path: path,
                index: index,
                value: nativeReference(value)
            )
        case .listRemove(let owner, let path, let index):
            .listRemove(instance: nativeReference(owner), path: path, index: index)
        case .listSwap(let owner, let path, let first, let second):
            .listSwap(
                instance: nativeReference(owner),
                path: path,
                first: first,
                second: second
            )
        case .listMove(let owner, let path, let from, let to):
            .listMove(
                instance: nativeReference(owner),
                path: path,
                from: from,
                to: to
            )
        case .listSet(let owner, let path, let index, let value):
            .listSet(
                instance: nativeReference(owner),
                path: path,
                index: index,
                value: nativeReference(value)
            )
        case .listClear(let owner, let path):
            .listClear(instance: nativeReference(owner), path: path)
        }
    }

    private static func nativeReference(_ reference: ExperienceInteractiveViewModelReference)
        -> NuxieNativeViewModelReference
    {
        NuxieNativeViewModelReference(rawValue: reference.rawValue)!
    }

    private static func pointerHit(_ hit: NuxieNativePointerHit)
        -> ExperienceInteractivePointerHit
    {
        switch hit {
        case .none: .none
        case .hit: .hit
        case .opaque: .opaque
        }
    }

    static func renderOutcome(_ outcome: NuxieNativeRendererOutcome)
        -> ExperienceInteractiveRenderOutcome
    {
        let disposition: ExperienceInteractiveRenderDisposition = switch outcome.disposition {
        case .none: .none
        case .presented: .presented
        case .skippedZeroSize: .skippedZeroSize
        case .skippedTimeout: .skippedTimeout
        case .skippedOccluded: .skippedOccluded
        case .reconfigured: .reconfigured
        case .recreated: .recreated
        case .deviceLost: .deviceLost
        case .outOfMemory: .outOfMemory
        }
        let health: ExperienceInteractiveRendererHealth = switch outcome.health {
        case .healthy: .healthy
        case .deviceLost: .deviceLost
        case .outOfMemory: .outOfMemory
        case .failed: .failed
        }
        return ExperienceInteractiveRenderOutcome(
            disposition: disposition,
            health: health,
            pixelWidth: outcome.pixelWidth,
            pixelHeight: outcome.pixelHeight,
            drawCalls: outcome.drawCalls
        )
    }

    /// An event's values as the editor and Preview send them (the data
    /// plan's phone events step, D2.54): a literal property under its name,
    /// and for a text property named `$<field>`, the value at the path it
    /// names in the screen's root view model, as the step left it, under
    /// `<field>`. The emit's listener wrote that hidden value just before
    /// the event fired. No `$` property is sent itself.
    static func reportedEvent(_ event: NuxieNativeEvent, snapshot: NuxieNativeViewModelSnapshot?)
        -> ExperienceInteractiveReportedEvent
    {
        ExperienceInteractiveReportedEvent(
            localIndex: event.localIndex,
            coreType: event.coreType,
            name: event.name,
            url: event.url,
            target: event.target,
            delay: event.delay,
            properties: event.properties.compactMap { property in
                guard property.name.hasPrefix("$") else {
                    return ExperienceInteractiveField(key: property.name, value: eventValue(property.value))
                }
                guard case .bytes(let path) = property.value,
                      let path = String(data: path, encoding: .utf8),
                      let snapshot,
                      let value = emitValue(at: path, in: snapshot) else { return nil }
                return ExperienceInteractiveField(key: String(property.name.dropFirst()), value: value)
            }
        )
    }

    /// The text, number or yes or no at `path` (property names joined by
    /// `/`) from the snapshot's root, or nil.
    private static func emitValue(at path: String, in snapshot: NuxieNativeViewModelSnapshot)
        -> ExperienceInteractiveValue?
    {
        var owner = snapshot.rootInstanceID
        let names = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for (index, name) in names.enumerated() {
            guard let entry = snapshot.values.first(where: { $0.ownerInstanceID == owner && $0.name == name })
            else { return nil }
            if index < names.count - 1 {
                guard case .referencedInstance(let child) = entry.value else { return nil }
                owner = child
                continue
            }
            switch entry.value {
            case .bytes(let text): return .bytes(text)
            case .number(let number): return .number(eventNumber(number))
            case .bool(let flag): return .bool(flag)
            default: return nil
            }
        }
        return nil
    }

    /// A runtime number as the shortest decimal that reads back as the same
    /// 32-bit value, so 0.1 stays 0.1, as the editor sends it.
    private static func eventNumber(_ value: Float) -> Double {
        Double(String(value)) ?? Double(value)
    }

    private static func eventValue(_ value: NuxieNativeEventPropertyValue)
        -> ExperienceInteractiveValue
    {
        switch value {
        case .number(let value): .number(eventNumber(value))
        case .bool(let value): .bool(value)
        case .bytes(let value): .bytes(value)
        case .color(let value): .number(Double(value))
        case .enumeration(let value): .number(Double(value))
        case .trigger: .null
        }
    }

    private static func viewModelChange(_ change: NuxieNativeViewModelChange)
        -> ExperienceInteractiveViewModelChange
    {
        ExperienceInteractiveViewModelChange(
            origin: change.origin == .caller ? .caller : .runtime,
            correlationID: change.correlationID,
            ownerInstanceID: change.ownerInstanceID,
            propertyIndex: change.propertyIndex,
            value: viewModelValue(change.value)
        )
    }

    private static func viewModelValue(_ value: NuxieNativeViewModelValue)
        -> ExperienceInteractiveViewModelValue
    {
        switch value {
        case .unsupported: .unsupported
        case .bytes(let value): .bytes(value)
        case .number(let value): .number(value)
        case .bool(let value): .bool(value)
        case .integer(let value): .integer(value)
        case .referencedInstance(let value): .referencedInstance(value)
        case .list(let value): .list(value)
        }
    }

    private static func hostCommand(_ command: NuxieNativeHostCommand)
        -> ExperienceInteractiveHostCommand
    {
        ExperienceInteractiveHostCommand(
            name: command.name,
            payload: hostValue(command.value)
        )
    }

    private static func hostValue(_ value: NuxieNativeHostValue)
        -> ExperienceInteractiveValue
    {
        switch value {
        case .null: .null
        case .bool(let value): .bool(value)
        case .number(let value): .number(value)
        case .string(let value): .string(value)
        case .list(let values): .list(values.map(hostValue))
        case .object(let fields): .object(fields.map {
            ExperienceInteractiveField(key: $0.key, value: hostValue($0.value))
        })
        }
    }
}

/// Replaces publisher-time catalog display values with the StoreKit values
/// resolved for this exact presentation. Only already-declared product fields
/// are changed; the signed view-model shape remains authoritative.
enum StoreProductViewModelProjection {
    private struct Identity: Hashable {
        let viewModelName: String
        let instanceID: String?
        let instanceName: String?
        let parentPath: String
    }

    /// The signed table is only a product catalog. Authored state stays in the native file.
    static func productRows(in values: [JourneyViewModelValue]) -> [JourneyViewModelValue] {
        let productIdentities = Set(values.filter {
            $0.path.split(separator: "/").last == "placementId" && $0.value.value is String
        }.map(identity))
        let productIDs = Set(values.filter { productIdentities.contains(identity($0)) }.compactMap(\.instanceId))
        var linkedIDs = productIDs
        func containsProduct(_ value: Any) -> Bool {
            if let fields = value as? [String: Any] {
                if fields["placementId"] is String { return true }
                if let id = (fields["vmInstanceId"] ?? fields["instanceId"]) as? String, linkedIDs.contains(id) { return true }
                return fields.values.contains(where: containsProduct)
            }
            return (value as? [Any])?.contains(where: containsProduct) ?? false
        }
        var selected = Set<Int>()
        var linkedGroups = Set<Identity>()
        var previousCount = -1
        while selected.count != previousCount {
            previousCount = selected.count
            for value in values where value.path.contains("/") {
                if ["vmInstanceId", "instanceId"].contains(value.path.split(separator: "/").last.map(String.init) ?? ""),
                   let id = value.value.value as? String, linkedIDs.contains(id) {
                    linkedGroups.insert(identity(value))
                }
            }
            for (index, value) in values.enumerated() {
                if productIdentities.contains(identity(value)) || linkedGroups.contains(identity(value))
                    || containsProduct(value.value.value) {
                    selected.insert(index)
                    if let id = value.instanceId { linkedIDs.insert(id) }
                }
            }
        }
        // Null slots are internal placeholders, not signed starting values. Keep
        // their positions so product hydration cannot shift a native plain row.
        func productValue(_ value: Any) -> Any? {
            if let rows = value as? [Any] {
                guard rows.contains(where: containsProduct) else { return nil }
                return rows.map { productValue($0) ?? NSNull() }
            }
            guard let fields = value as? [String: Any], containsProduct(fields) else { return nil }
            if fields["placementId"] is String { return fields }
            if let id = (fields["vmInstanceId"] ?? fields["instanceId"]) as? String,
               productIDs.contains(id) { return fields }
            var result: [String: Any] = [:]
            for (key, child) in fields {
                if ["vmInstanceId", "instanceId", "viewModelId", "viewModelName", "instanceName"].contains(key) {
                    result[key] = child
                } else if let child = productValue(child) {
                    result[key] = child
                }
            }
            return result
        }
        return values.enumerated().compactMap { index, row in
            guard selected.contains(index) else { return nil }
            if productIdentities.contains(identity(row)) { return row }
            let leaf = row.path.split(separator: "/").last.map(String.init) ?? ""
            if linkedGroups.contains(identity(row)),
               ["vmInstanceId", "instanceId", "viewModelId", "viewModelName", "instanceName"].contains(leaf) {
                return row
            }
            guard let value = productValue(row.value.value) else { return nil }
            return JourneyViewModelValue(viewModelName: row.viewModelName, instanceId: row.instanceId,
                instanceName: row.instanceName, path: row.path, value: AnyCodable(value))
        }
    }

    static func apply(
        _ products: [StoreProduct],
        to values: [JourneyViewModelValue]
    ) -> [JourneyViewModelValue] {
        guard !products.isEmpty else { return values }
        // A Journey's products each name their Placement.
        let productsByPlacementID = Dictionary(
            uniqueKeysWithValues: products.compactMap { product in
                product.placementId.map { ($0, product) }
            }
        )
        var productByIdentity: [Identity: StoreProduct] = [:]
        for value in values where value.path.split(separator: "/").last == "placementId" {
            guard let placementID = value.value.value as? String,
                  let product = productsByPlacementID[placementID] else { continue }
            productByIdentity[identity(value)] = product
        }
        return values.map { value in
            let product = productByIdentity[identity(value)]
            let leaf = value.path.split(separator: "/").last.map(String.init)
            let replacement: Any
            switch (leaf, product) {
            case ("productId", .some):
                // File plan cards write the signed catalog identity. The
                // release product may belong to a different environment.
                replacement = value.value.value
            case ("storeProductId", .some(let product)):
                replacement = product.storeProductId
            case ("placementId", .some(let product)):
                replacement = product.placementId ?? value.value.value
            case ("name", .some(let product)):
                replacement = product.name
            case ("description", .some(let product)):
                replacement = product.description
            case ("price", .some(let product)):
                replacement = product.price
            case ("period", .some(let product)):
                replacement = product.period?.rawValue ?? "lifetime"
            case ("periodCount", .some(let product)):
                replacement = product.periodCount ?? 1
            case ("periodLabel", .some(let product)):
                replacement = product.periodLabel
            case ("hasTrial", .some(let product)):
                replacement = product.hasTrial
            case ("trialLabel", .some(let product)):
                replacement = product.trialLabel
            case ("introOfferLabel", .some(let product)):
                replacement = product.introOfferLabel
            case ("renewalLabel", .some(let product)):
                replacement = product.renewalLabel
            case ("renewalPrice", .some(let product)):
                replacement = product.renewalPrice
            case ("renewalPeriod", .some(let product)):
                replacement = product.renewalPeriod
            case ("hasIntroductoryOffer", .some(let product)):
                replacement = product.hasIntroductoryOffer
            case ("hasFreeTrial", .some(let product)):
                replacement = product.hasFreeTrial
            case ("introductoryPrice", .some(let product)):
                replacement = product.introductoryTerms?.price ?? ""
            case ("introductoryPeriod", .some(let product)):
                replacement = product.introductoryTerms?.period.rawValue ?? ""
            case ("introductoryPeriodCount", .some(let product)):
                replacement = product.introductoryTerms?.periodCount ?? 0
            case ("introductoryCycles", .some(let product)):
                replacement = product.introductoryTerms?.cycles ?? 0
            case ("introductoryPaymentMode", .some(let product)):
                replacement = product.introductoryPaymentMode?.rawValue ?? ""
            case ("trialPeriodText", .some(let product)):
                replacement = product.trialPeriodText
            case ("billingPlan", .some(let product)):
                replacement = product.billingPlan.rawValue
            case ("commitmentPrice", .some(let product)):
                replacement = product.commitmentPrice
            case ("commitmentPeriod", .some(let product)):
                replacement = product.commitmentPeriod
            default:
                replacement = replaceNestedProducts(
                    value.value.value,
                    productsByPlacementID: productsByPlacementID
                )
            }
            return JourneyViewModelValue(
                viewModelName: value.viewModelName,
                instanceId: value.instanceId,
                instanceName: value.instanceName,
                path: value.path,
                value: AnyCodable(replacement)
            )
        }
    }

    private static func identity(_ value: JourneyViewModelValue) -> Identity {
        let pathComponents = value.path.split(
            separator: "/",
            omittingEmptySubsequences: false
        )
        return Identity(
            viewModelName: value.viewModelName,
            instanceID: value.instanceId,
            instanceName: value.instanceName,
            parentPath: pathComponents.dropLast().joined(separator: "/")
        )
    }

    private static func replaceNestedProducts(
        _ value: Any,
        productsByPlacementID: [String: StoreProduct]
    ) -> Any {
        if var fields = value as? [String: Any] {
            if let placementID = fields["placementId"] as? String,
               let product = productsByPlacementID[placementID] {
                if fields["productId"] != nil { fields["productId"] = product.productId }
                if fields["storeProductId"] != nil {
                    fields["storeProductId"] = product.storeProductId
                }
                if fields["name"] != nil { fields["name"] = product.name }
                if fields["description"] != nil {
                    fields["description"] = product.description
                }
                if fields["price"] != nil { fields["price"] = product.price }
                if fields["period"] != nil {
                    fields["period"] = product.period?.rawValue ?? "lifetime"
                }
                if fields["periodCount"] != nil {
                    fields["periodCount"] = product.periodCount ?? 1
                }
                if fields["periodLabel"] != nil {
                    fields["periodLabel"] = product.periodLabel
                }
                if fields["hasTrial"] != nil {
                    fields["hasTrial"] = product.hasTrial
                }
                if fields["trialLabel"] != nil {
                    fields["trialLabel"] = product.trialLabel
                }
                if fields["introOfferLabel"] != nil {
                    fields["introOfferLabel"] = product.introOfferLabel
                }
                if fields["renewalLabel"] != nil {
                    fields["renewalLabel"] = product.renewalLabel
                }
                if fields["renewalPrice"] != nil {
                    fields["renewalPrice"] = product.renewalPrice
                }
                if fields["renewalPeriod"] != nil {
                    fields["renewalPeriod"] = product.renewalPeriod
                }
                if fields["hasIntroductoryOffer"] != nil {
                    fields["hasIntroductoryOffer"] = product.hasIntroductoryOffer
                }
                if fields["hasFreeTrial"] != nil {
                    fields["hasFreeTrial"] = product.hasFreeTrial
                }
                if fields["introductoryPrice"] != nil {
                    fields["introductoryPrice"] = product.introductoryTerms?.price ?? ""
                }
                if fields["introductoryPeriod"] != nil {
                    fields["introductoryPeriod"] =
                        product.introductoryTerms?.period.rawValue ?? ""
                }
                if fields["introductoryPeriodCount"] != nil {
                    fields["introductoryPeriodCount"] =
                        product.introductoryTerms?.periodCount ?? 0
                }
                if fields["introductoryCycles"] != nil {
                    fields["introductoryCycles"] =
                        product.introductoryTerms?.cycles ?? 0
                }
                if fields["introductoryPaymentMode"] != nil {
                    fields["introductoryPaymentMode"] =
                        product.introductoryPaymentMode?.rawValue ?? ""
                }
                if fields["trialPeriodText"] != nil {
                    fields["trialPeriodText"] = product.trialPeriodText
                }
                if fields["billingPlan"] != nil {
                    fields["billingPlan"] = product.billingPlan.rawValue
                }
                if fields["commitmentPrice"] != nil {
                    fields["commitmentPrice"] = product.commitmentPrice
                }
                if fields["commitmentPeriod"] != nil {
                    fields["commitmentPeriod"] = product.commitmentPeriod
                }
            }
            for (key, nested) in fields {
                fields[key] = replaceNestedProducts(
                    nested,
                    productsByPlacementID: productsByPlacementID
                )
            }
            return fields
        }
        if let items = value as? [Any] {
            return items.map {
                replaceNestedProducts(
                    $0,
                    productsByPlacementID: productsByPlacementID
                )
            }
        }
        return value
    }
}

private enum ExperienceInteractiveInitialState {
    struct Result {
        let rootReference: ExperienceInteractiveViewModelReference?
        let catalog: NuxieNativeViewModelCatalog
        let viewModelsByIdentity:
            [ExperienceInteractiveViewModelIdentity: ExperienceInteractiveViewModelReference]
        let viewModelsByProperty:
            [ExperienceInteractiveViewModelPropertyIdentity:
                ExperienceInteractiveViewModelReference]
        let schemaIndexByViewModel: [ExperienceInteractiveViewModelReference: Int]
        let listIndexPathsBySchema: [Int: [String]]
        let itemsByList:
            [ExperienceInteractiveListIdentity: [ExperienceInteractiveViewModelReference]]
    }

    private struct RemoteIdentity: Hashable {
        let viewModelName: String
        let instanceID: String
    }

    private struct AuthoredIdentity: Hashable {
        let viewModelName: String
        let instanceName: String?
    }

    private enum Selection: Hashable {
        case root
        case remote(RemoteIdentity)
        case authored(AuthoredIdentity)
    }

    private struct AllocationRequest {
        let selection: Selection
        let schema: NuxieNativeViewModelCatalog.Schema
        let instanceName: String?
    }

    private struct ReferencedInstance {
        let selection: Selection
        let schema: NuxieNativeViewModelCatalog.Schema
        let values: [ExperienceInteractiveField]
        let instanceName: String?
    }

    static func apply(
        journey: JourneyDocument,
        screen: JourneyScreen,
        renderPlan: NativeExperienceRenderPlan,
        products: [StoreProduct],
        runtime: NuxieNativeRuntime,
        allocations: ExperienceInteractiveRowHandles,
        rootReference: NuxieNativeViewModelReference? = nil
    ) async throws -> Result {
        let catalog = try await runtime.viewModelCatalog()
        let imageIDs = try ExperienceInteractiveImageIdentityMap.make(
            images: renderPlan.images
        )
        let compiler = ExperienceInteractiveStateCompiler(
            catalog: catalog,
            imageIDsByName: imageIDs,
            policy: .signedPackage
        )
        let sourceValues = try ExperienceInteractiveStateCompiler.signedValues(
            StoreProductViewModelProjection.apply(
                products,
                to: StoreProductViewModelProjection.productRows(in: journey.viewModelValues ?? [])
            )
        )
        let listIndexPathsBySchema = Dictionary(grouping: catalog.properties.filter {
            $0.kind == .listIndex
        }, by: \.schemaIndex).mapValues { $0.map(\.name) }
        guard let requestedSchemaName = screen.defaultViewModelName else {
            guard sourceValues.isEmpty else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "screen '\(screen.id)' supplies state without a default view model"
                )
            }
            return Result(
                rootReference: nil,
                catalog: catalog,
                viewModelsByIdentity: [:],
                viewModelsByProperty: [:],
                schemaIndexByViewModel: [:],
                listIndexPathsBySchema: listIndexPathsBySchema,
                itemsByList: [:]
            )
        }

        let snapshot: NuxieNativeViewModelSnapshot
        if let rootReference { snapshot = try await runtime.snapshot(rootReference) }
        else { snapshot = try await runtime.snapshot() }
        guard let root = snapshot.instances.first(where: {
            $0.id == snapshot.rootInstanceID
        }),
        let rootSchema = catalog.schemas.first(where: {
            $0.index == root.schemaIndex
        }),
        rootSchema.name == requestedSchemaName else {
            throw ExperienceInteractiveScreenError.stateContract(
                "screen '\(screen.id)' requests view model '\(requestedSchemaName)' "
                    + "but the authored root does not match"
            )
        }
        guard let nativeRoot = NuxieNativeViewModelReference(
            rawValue: snapshot.rootInstanceID
        ),
        let productRoot = ExperienceInteractiveViewModelReference(
            rawValue: snapshot.rootInstanceID
        ) else {
            throw ExperienceInteractiveScreenError.stateContract(
                "the authored root view model has an invalid identity"
            )
        }
        let values = try compiler.normalizeFlattenedEnvelopes(sourceValues)

        let rootIdentity = ExperienceInteractiveViewModelIdentity(
            viewModelName: requestedSchemaName,
            instanceID: nil,
            instanceName: nil
        )
        var productReferences = [rootIdentity: productRoot]
        var schemaIndexByReference = [productRoot: rootSchema.index]
        if let instanceID = screen.defaultInstanceId {
            productReferences[ExperienceInteractiveViewModelIdentity(
                viewModelName: requestedSchemaName,
                instanceID: instanceID,
                instanceName: nil
            )] = productRoot
        }
        let schemaHints = try schemaHintsByRemoteID(values, compiler: compiler)
        var requests: [Selection: AllocationRequest] = [:]
        var requestOrder: [Selection] = []
        for value in values {
            let schema = try compiler.schema(named: value.viewModelName)
            let selection = try ownerSelection(
                value,
                schema: schema,
                rootSchema: rootSchema,
                defaultInstanceID: screen.defaultInstanceId
            )
            try register(
                AllocationRequest(
                    selection: selection,
                    schema: schema,
                    instanceName: value.instanceName
                ),
                requests: &requests,
                order: &requestOrder
            )
            let property = try compiler.property(at: value.path, startingWith: schema.index)
            if property.kind == .viewModel {
                let referenced = try referencedInstance(
                    value.value,
                    expectedSchemaIndex: property.referencedSchemaIndex,
                    schemaHints: schemaHints,
                    compiler: compiler,
                    path: value.path
                )
                try register(
                    AllocationRequest(
                        selection: referenced.selection,
                        schema: referenced.schema,
                        instanceName: referenced.instanceName
                    ),
                    requests: &requests,
                    order: &requestOrder
                )
            } else if property.kind == .list {
                guard case .list(let rows) = value.value else {
                    throw stateValue(value.path)
                }
                for row in rows {
                    if case .null = row { continue }
                    let referenced = try referencedInstance(
                        row,
                        expectedSchemaIndex: property.referencedSchemaIndex,
                        schemaHints: schemaHints,
                        compiler: compiler,
                        path: value.path
                    )
                    try register(
                        AllocationRequest(
                            selection: referenced.selection,
                            schema: referenced.schema,
                            instanceName: referenced.instanceName
                        ),
                        requests: &requests,
                        order: &requestOrder
                    )
                }
            }
        }

        var nativeReferences: [Selection: NuxieNativeViewModelReference] = [.root: nativeRoot]
        for selection in requestOrder where selection != .root {
            guard let request = requests[selection] else { continue }
            let reference = try await allocations.makeViewModel(
                schemaIndex: request.schema.index,
                authoredInstanceIndex: nil
            )
            nativeReferences[selection] = reference
            let identity: ExperienceInteractiveViewModelIdentity
            switch selection {
            case .root:
                continue
            case .remote(let remote):
                identity = ExperienceInteractiveViewModelIdentity(
                    viewModelName: remote.viewModelName,
                    instanceID: remote.instanceID
                )
            case .authored(let authored):
                identity = ExperienceInteractiveViewModelIdentity(
                    viewModelName: authored.viewModelName,
                    instanceID: nil,
                    instanceName: authored.instanceName
                )
            }
            productReferences[identity] = ExperienceInteractiveViewModelReference(
                rawValue: reference.rawValue
            )
            if let productReference = ExperienceInteractiveViewModelReference(
                rawValue: reference.rawValue
            ) {
                schemaIndexByReference[productReference] = request.schema.index
            }
        }

        var detachedMutations: [Selection: [NuxieNativeViewModelMutation]] = [:]
        var finalMutations: [Selection: [NuxieNativeViewModelMutation]] = [:]
        var viewModelsByProperty: [
            ExperienceInteractiveViewModelPropertyIdentity:
                ExperienceInteractiveViewModelReference
        ] = [:]
        var itemsByList: [
            ExperienceInteractiveListIdentity: [ExperienceInteractiveViewModelReference]
        ] = [:]
        for value in values {
            let schema = try compiler.schema(named: value.viewModelName)
            let owner = try ownerSelection(
                value,
                schema: schema,
                rootSchema: rootSchema,
                defaultInstanceID: screen.defaultInstanceId
            )
            guard let reference = nativeReferences[owner] else {
                throw ExperienceInteractiveScreenError.stateContract(value.path)
            }
            let property = try compiler.property(at: value.path, startingWith: schema.index)
            switch property.kind {
            case .viewModel:
                let referenced = try referencedInstance(
                    value.value,
                    expectedSchemaIndex: property.referencedSchemaIndex,
                    schemaHints: schemaHints,
                    compiler: compiler,
                    path: value.path
                )
                guard let child = nativeReferences[referenced.selection] else {
                    throw ExperienceInteractiveScreenError.stateContract(value.path)
                }
                finalMutations[owner, default: []].append(.setViewModel(
                    instance: reference,
                    path: value.path,
                    value: child
                ))
                guard let productOwner = ExperienceInteractiveViewModelReference(
                    rawValue: reference.rawValue
                ), let productChild = ExperienceInteractiveViewModelReference(
                    rawValue: child.rawValue
                ) else {
                    throw ExperienceInteractiveScreenError.stateContract(value.path)
                }
                viewModelsByProperty[ExperienceInteractiveViewModelPropertyIdentity(
                    owner: productOwner,
                    path: value.path
                )] = productChild
                detachedMutations[referenced.selection, default: []] += try scalarMutations(
                    referenced.values,
                    reference: child,
                    schema: referenced.schema,
                    compiler: compiler
                )
            case .list:
                guard case .list(let rows) = value.value else {
                    throw stateValue(value.path)
                }
                let current = try await runtime.snapshot(reference)
                let nativeIDs: [UInt64]
                if case .list(let ids) = try nativeValue(in: current, owner: reference.rawValue,
                    path: value.path) {
                    nativeIDs = ids
                } else {
                    nativeIDs = []
                }
                var productRows: [ExperienceInteractiveViewModelReference] = []
                for (index, id) in nativeIDs.enumerated() {
                    let retained = try await allocations.acquireListItem(owner: reference, path: value.path,
                        index: index, expectedIdentity: id)
                    guard let item = ExperienceInteractiveViewModelReference(rawValue: retained.rawValue) else {
                        throw stateValue(value.path)
                    }
                    productRows.append(item)
                }
                for (index, row) in rows.enumerated() {
                    if case .null = row { continue }
                    let referenced = try referencedInstance(
                        row,
                        expectedSchemaIndex: property.referencedSchemaIndex,
                        schemaHints: schemaHints,
                        compiler: compiler,
                        path: value.path
                    )
                    guard let child = nativeReferences[referenced.selection] else {
                        throw ExperienceInteractiveScreenError.stateContract(value.path)
                    }
                    guard let productChild = ExperienceInteractiveViewModelReference(
                        rawValue: child.rawValue
                    ) else {
                        throw ExperienceInteractiveScreenError.stateContract(value.path)
                    }
                    if index < productRows.count {
                        productRows[index] = productChild
                        finalMutations[owner, default: []].append(.listSet(
                            instance: reference, path: value.path, index: index, value: child))
                    } else {
                        // Never synthesize or replay a missing non-product slot.
                        guard index == productRows.count else { throw stateValue(value.path) }
                        productRows.append(productChild)
                        finalMutations[owner, default: []].append(.listInsert(
                            instance: reference, path: value.path, index: index, value: child))
                    }
                    detachedMutations[referenced.selection, default: []]
                        += try scalarMutations(
                        referenced.values,
                        reference: child,
                        schema: referenced.schema,
                        compiler: compiler,
                        includeListIndexes: false
                    )
                    detachedMutations[referenced.selection, default: []]
                        += ExperienceInteractiveListIndexPlanner.mutations(
                            reference: child,
                            schemaIndex: referenced.schema.index,
                            properties: catalog.properties,
                            index: index
                        )
                }
                guard let productOwner = ExperienceInteractiveViewModelReference(
                    rawValue: reference.rawValue
                ) else {
                    throw ExperienceInteractiveScreenError.stateContract(value.path)
                }
                itemsByList[ExperienceInteractiveListIdentity(
                    owner: productOwner,
                    path: value.path
                )] = productRows
            default:
                let prepared = nativeMutation(
                    try compiler.scalar(for: property, value: value.value, path: value.path),
                    reference: reference,
                    path: value.path
                )
                if owner == .root {
                    finalMutations[owner, default: []].append(prepared)
                } else {
                    detachedMutations[owner, default: []].append(prepared)
                }
            }
        }
        for selection in requestOrder where selection != .root {
            guard let mutations = detachedMutations[selection], !mutations.isEmpty else {
                continue
            }
            _ = try await runtime.mutateViewModel(mutations, correlationID: 0)
        }
        for selection in requestOrder where selection != .root {
            guard let mutations = finalMutations[selection], !mutations.isEmpty else {
                continue
            }
            _ = try await runtime.mutateViewModel(mutations, correlationID: 0)
        }
        if let mutations = finalMutations[.root], !mutations.isEmpty {
            _ = try await runtime.mutateViewModel(mutations, correlationID: 0)
        }
        return Result(
            rootReference: productRoot,
            catalog: catalog,
            viewModelsByIdentity: productReferences,
            viewModelsByProperty: viewModelsByProperty,
            schemaIndexByViewModel: schemaIndexByReference,
            listIndexPathsBySchema: listIndexPathsBySchema,
            itemsByList: itemsByList
        )
    }

    private static func ownerSelection(
        _ value: ExperienceInteractiveStateCommand.Value,
        schema: NuxieNativeViewModelCatalog.Schema,
        rootSchema: NuxieNativeViewModelCatalog.Schema,
        defaultInstanceID: String?
    ) throws -> Selection {
        if schema.index == rootSchema.index {
            if let instanceID = value.instanceID {
                if instanceID == defaultInstanceID { return .root }
            } else if value.instanceName == nil {
                return .root
            }
        }
        if let instanceID = value.instanceID {
            guard !instanceID.isEmpty else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "view-model instance identity cannot be empty"
                )
            }
            return .remote(RemoteIdentity(
                viewModelName: schema.name,
                instanceID: instanceID
            ))
        }
        return .authored(AuthoredIdentity(
            viewModelName: schema.name,
            instanceName: value.instanceName
        ))
    }

    private static func register(
        _ request: AllocationRequest,
        requests: inout [Selection: AllocationRequest],
        order: inout [Selection]
    ) throws {
        if case .remote(let remote) = request.selection,
           requests.keys.contains(where: {
               guard case .remote(let existing) = $0 else { return false }
               return existing.instanceID == remote.instanceID
                   && existing.viewModelName != remote.viewModelName
           }) {
            throw ExperienceInteractiveScreenError.stateContract(
                "instance '\(remote.instanceID)' names multiple view models"
            )
        }
        if let existing = requests[request.selection] {
            guard existing.schema.index == request.schema.index,
                  existing.instanceName == nil
                    || request.instanceName == nil
                    || existing.instanceName == request.instanceName else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "one view-model identity has conflicting authored instance selectors"
                )
            }
            if existing.instanceName == nil, request.instanceName != nil {
                requests[request.selection] = request
            }
            return
        }
        requests[request.selection] = request
        order.append(request.selection)
    }

    private static func schemaHintsByRemoteID(
        _ values: [ExperienceInteractiveStateCommand.Value],
        compiler: ExperienceInteractiveStateCompiler
    ) throws -> [String: String] {
        var result: [String: String] = [:]
        for value in values {
            guard let instanceID = value.instanceID else { continue }
            guard !instanceID.isEmpty else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "view-model instance identity cannot be empty"
                )
            }
            let schema = try compiler.schema(named: value.viewModelName)
            if let existing = result[instanceID], existing != schema.name {
                throw ExperienceInteractiveScreenError.stateContract(
                    "instance '\(instanceID)' names multiple view models"
                )
            }
            result[instanceID] = schema.name
        }
        return result
    }

    private static func referencedInstance(
        _ value: ExperienceInteractiveValue,
        expectedSchemaIndex: Int?,
        schemaHints: [String: String],
        compiler: ExperienceInteractiveStateCompiler,
        path: String
    ) throws -> ReferencedInstance {
        let envelope = try compiler.envelope(
            from: value,
            expectedSchemaIndex: expectedSchemaIndex,
            schemaHints: schemaHints,
            path: path
        )
        guard let remoteID = envelope.identity.instanceID else {
            throw ExperienceInteractiveScreenError.stateContract(
                "view-model reference at '\(path)' requires a stable identity"
            )
        }
        return ReferencedInstance(
            selection: .remote(RemoteIdentity(
                viewModelName: envelope.schema.name,
                instanceID: remoteID
            )),
            schema: envelope.schema,
            values: envelope.values,
            instanceName: envelope.instanceName
        )
    }

    private static func scalarMutations(
        _ values: [ExperienceInteractiveField],
        reference: NuxieNativeViewModelReference,
        schema: NuxieNativeViewModelCatalog.Schema,
        compiler: ExperienceInteractiveStateCompiler,
        includeListIndexes: Bool = true
    ) throws -> [NuxieNativeViewModelMutation] {
        try values.sorted { $0.key < $1.key }.compactMap { field in
            let property = try compiler.property(
                at: field.key,
                startingWith: schema.index
            )
            if property.kind == .listIndex, !includeListIndexes { return nil }
            guard property.kind != .viewModel, property.kind != .list else {
                throw ExperienceInteractiveScreenError.stateContract(
                    "nested structural state at '\(field.key)' is outside the initial-state contract"
                )
            }
            return nativeMutation(
                try compiler.scalar(for: property, value: field.value, path: field.key),
                reference: reference,
                path: field.key
            )
        }
    }

    private static func nativeMutation(
        _ scalar: ExperienceInteractiveStateCompiler.Scalar,
        reference: NuxieNativeViewModelReference,
        path: String
    ) -> NuxieNativeViewModelMutation {
        switch scalar {
        case .string(let value): .setString(instance: reference, path: path, value: value)
        case .number(let value): .setNumber(instance: reference, path: path, value: value)
        case .bool(let value): .setBool(instance: reference, path: path, value: value)
        case .color(let value): .setColor(instance: reference, path: path, value: value)
        case .enumeration(let value):
            .setEnumeration(instance: reference, path: path, value: value)
        case .trigger: .fireTrigger(instance: reference, path: path)
        case .listIndex(let value): .setListIndex(instance: reference, path: path, value: value)
        case .image(let value): .setImage(instance: reference, path: path, value: value)
        }
    }

    private static func nativeValue(in snapshot: NuxieNativeViewModelSnapshot,
        owner: UInt64, path: String) throws -> NuxieNativeViewModelValue? {
        // Match catalog resolution: prefer an exact authored property name before
        // following slash-separated references to the native list owner.
        if let exact = snapshot.values.first(where: { $0.ownerInstanceID == owner && $0.name == path }) {
            return exact.value
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var currentOwner = owner
        for (index, segment) in segments.enumerated() {
            guard let entry = snapshot.values.first(where: {
                $0.ownerInstanceID == currentOwner && $0.name == segment
            }) else { throw stateValue(path) }
            if index == segments.count - 1 { return entry.value }
            guard case .referencedInstance(let child) = entry.value else { throw stateValue(path) }
            currentOwner = child
        }
        return nil
    }

    private static func stateValue(_ path: String) -> ExperienceInteractiveScreenError {
        .stateContract("signed initial state value for '\(path)' has the wrong type")
    }
}

enum ExperienceInteractiveListIndexPlanner {
    static func mutations(
        reference: NuxieNativeViewModelReference,
        schemaIndex: Int,
        properties: [NuxieNativeViewModelCatalog.Property],
        index: Int
    ) -> [NuxieNativeViewModelMutation] {
        properties.compactMap { property in
            guard property.schemaIndex == schemaIndex,
                  property.kind == .listIndex else { return nil }
            return .setListIndex(
                instance: reference,
                path: property.name,
                value: UInt64(index)
            )
        }
    }
}

enum ExperienceInteractiveImageIdentityMap {
    static func make(images: [NativeExperienceImageAsset]) throws -> [String: UInt64] {
        var result: [String: UInt64] = [:]
        for image in images {
            for key in [image.assetUniqueName, image.location.contentAddressedPath] {
                if let existing = result[key], existing != image.authoredAssetId {
                    throw ExperienceInteractiveScreenError.stateContract(
                        "image identity '\(key)' maps to multiple authored assets"
                    )
                }
                result[key] = image.authoredAssetId
            }
        }
        return result
    }
}

private enum ExperienceInteractiveExternalFontRegistration {
    static func register(
        renderPlan: NativeExperienceRenderPlan,
        authenticatedAssets: [AuthenticatedRuntimeAsset],
        in scope: ExperienceRuntimeFontScope
    ) throws {
        for font in renderPlan.fonts {
            guard case .external = font.location else { continue }
            guard let authoredID = UInt32(exactly: font.authoredAssetId),
                  let asset = authenticatedAssets.first(where: {
                      $0.kind == .font
                          && $0.authoredAssetID == authoredID
                          && $0.assetUniqueName == font.assetUniqueName
                  }) else {
                throw ExperienceInteractiveScreenError.assetContract(font.assetUniqueName)
            }
            guard let bytes = asset.bytes else {
                if font.required {
                    throw ExperienceInteractiveScreenError.assetContract(
                        "required CoreText font registration failed: \(font.assetUniqueName)"
                    )
                }
                continue
            }
            guard ExperienceRuntimeFontRegistry.registerFont(
                assetUniqueName: font.assetUniqueName,
                data: bytes,
                in: scope
            ) != nil else {
                if font.required {
                    throw ExperienceInteractiveScreenError.assetContract(
                        "required CoreText font registration failed: \(font.assetUniqueName)"
                    )
                }
                continue
            }
        }
    }
}

enum ExperienceInteractiveAssetBinding {
    private struct Key: Hashable {
        let kind: AuthenticatedRuntimeAsset.Kind
        let authoredID: UInt32
        let uniqueName: String
    }

    private struct Declaration {
        let sourceKey: String
        let contentType: String
        let sha256: String
        let required: Bool
        let isEmbedded: Bool
    }

    struct Binding {
        let bytes: [Int: Data]
        let systemFonts: [ExperienceRuntimeSystemFontCache.Lease]
    }

    static func bind(
        renderPlan: NativeExperienceRenderPlan,
        authenticatedAssets: [AuthenticatedRuntimeAsset],
        catalog: [NuxieNativeFileAssetDescriptor],
        systemFontCache: ExperienceRuntimeSystemFontCache
    ) throws -> Binding {
        let declarations = try declarationMap(renderPlan)
        var systemDeclarations: [Key: NativeExperienceSystemFontRequirement] = [:]
        for font in renderPlan.systemFonts {
            guard let authoredID = UInt32(exactly: font.authoredAssetId) else {
                throw ExperienceInteractiveScreenError.assetContract(font.assetUniqueName)
            }
            let key = Key(kind: .font, authoredID: authoredID, uniqueName: font.assetUniqueName)
            guard declarations[key] == nil, systemDeclarations.updateValue(font, forKey: key) == nil else {
                throw ExperienceInteractiveScreenError.assetContract(font.assetUniqueName)
            }
        }
        for input in renderPlan.textInputs {
            let system = renderPlan.systemFonts.first { $0.assetUniqueName == input.style.fontAssetUniqueName }
            if let system {
                guard input.style.fontFamily == "System", input.style.fontWeight == system.weight,
                      input.style.fontStyle == system.style else {
                    throw ExperienceInteractiveScreenError.assetContract(input.style.fontAssetUniqueName)
                }
            } else if input.style.fontFamily == "System" {
                throw ExperienceInteractiveScreenError.assetContract(input.style.fontAssetUniqueName)
            }
        }
        var authenticated: [Key: AuthenticatedRuntimeAsset] = [:]
        for asset in authenticatedAssets {
            let key = Key(
                kind: asset.kind,
                authoredID: asset.authoredAssetID,
                uniqueName: asset.assetUniqueName
            )
            guard let declaration = declarations[key] else {
                throw ExperienceInteractiveScreenError.assetContract(asset.assetUniqueName)
            }
            let hasRequiredBytes = (asset.kind == .video ? asset.fileURL?.isFileURL == true : asset.bytes != nil)
                || (!declaration.isEmbedded && !asset.required)
            guard declaration.sourceKey == asset.sourceKey,
                  declaration.contentType == asset.contentType,
                  declaration.sha256 == asset.sha256,
                  declaration.required == asset.required,
                  authenticated.updateValue(asset, forKey: key) == nil,
                  hasRequiredBytes
            else {
                throw ExperienceInteractiveScreenError.assetContract(asset.assetUniqueName)
            }
        }
        guard authenticated.count == declarations.count else {
            throw ExperienceInteractiveScreenError.assetContract(
                "authenticated assets do not exactly match the signed manifest"
            )
        }

        var consumed = Set<Key>()
        var externalAssets: [Int: Data] = [:]
        var systemOrdinals: [Int: NativeExperienceSystemFontRequirement] = [:]
        for descriptor in catalog {
            let kind: AuthenticatedRuntimeAsset.Kind
            switch descriptor.kind {
            case .image:
                kind = .image
            case .font:
                kind = .font
            case .video:
                guard !descriptor.isEmbedded, !descriptor.hasContentsRecord,
                      descriptor.requiredProviderFlags == 4 else {
                    throw ExperienceInteractiveScreenError.assetContract("video requires an external playback provider")
                }
                kind = .video
            case .script, .shader:
                guard descriptor.isEmbedded,
                      descriptor.hasContentsRecord,
                      descriptor.requiredProviderFlags == 0 else {
                    throw ExperienceInteractiveScreenError.assetContract(
                        "unsupported authored asset kind at ordinal \(descriptor.ordinal)"
                    )
                }
                // In-band bytes are authenticated by the signed scene digest.
                // Native import keeps them file-owned, so they need no
                // manifest declaration or external provider entry.
                continue
            case .audio where descriptor.isEmbedded:
                // Embedded audio is already authenticated by the signed scene
                // digest. It needs no external provider entry and remains
                // owned by the renderer-bound native file for its lifetime.
                continue
            case .audio, .blob:
                throw ExperienceInteractiveScreenError.assetContract(
                    "unsupported authored asset kind at ordinal \(descriptor.ordinal)"
                )
            }
            guard let authoredID = descriptor.authoredID else {
                throw ExperienceInteractiveScreenError.assetContract(
                    "missing authored asset id at ordinal \(descriptor.ordinal)"
                )
            }
            let uniqueName = "\(descriptor.name)-\(authoredID)"
            let key = Key(kind: kind, authoredID: authoredID, uniqueName: uniqueName)
            if let system = systemDeclarations[key] {
                guard !descriptor.isEmbedded, consumed.insert(key).inserted,
                      systemOrdinals.updateValue(system, forKey: descriptor.ordinal) == nil else {
                    throw ExperienceInteractiveScreenError.assetContract(uniqueName)
                }
                continue
            }
            guard let asset = authenticated[key],
                  let declaration = declarations[key],
                  declaration.isEmbedded == descriptor.isEmbedded,
                  consumed.insert(key).inserted else {
                throw ExperienceInteractiveScreenError.assetContract(uniqueName)
            }
            if !descriptor.isEmbedded, let bytes = asset.bytes {
                externalAssets[descriptor.ordinal] = bytes
            }
        }
        guard consumed.count == authenticated.count + systemDeclarations.count else {
            throw ExperienceInteractiveScreenError.assetContract(
                "the authored scene catalog does not exactly match authenticated assets"
            )
        }
        // Resolve only after the entire signed declaration set matches the
        // inspected scene. System fonts never acquire a fabricated CDN object.
        var leases: [ExperienceRuntimeSystemFontCache.Lease] = []
        for (ordinal, font) in systemOrdinals {
            do {
                let lease = try systemFontCache.prepare(weight: font.weight, style: font.style)
                leases.append(lease)
                externalAssets[ordinal] = lease.candidate.bytes
            } catch let failure as ExperienceRuntimeSystemFontProvider.Failure {
                throw ExperienceInteractiveScreenError.systemFontPreparation(font.assetUniqueName, failure)
            }
        }
        return Binding(bytes: externalAssets, systemFonts: leases)
    }

    private static func declarationMap(
        _ renderPlan: NativeExperienceRenderPlan
    ) throws -> [Key: Declaration] {
        var result: [Key: Declaration] = [:]
        for asset in renderPlan.images {
            try append(
                kind: .image,
                authoredAssetID: asset.authoredAssetId,
                uniqueName: asset.assetUniqueName,
                location: asset.location,
                contentType: asset.contentType,
                sha256: asset.sha256,
                required: asset.required,
                to: &result
            )
        }
        for asset in renderPlan.fonts {
            try append(
                kind: .font,
                authoredAssetID: asset.authoredAssetId,
                uniqueName: asset.assetUniqueName,
                location: asset.location,
                contentType: asset.contentType,
                sha256: asset.sha256,
                required: asset.required,
                to: &result
            )
        }
        for asset in renderPlan.videos {
            try append(kind: .video, authoredAssetID: asset.authoredAssetId, uniqueName: asset.assetUniqueName,
                       location: asset.location, contentType: "video/mp4", sha256: asset.sha256,
                       required: asset.required, to: &result)
        }
        return result
    }

    private static func append(
        kind: AuthenticatedRuntimeAsset.Kind,
        authoredAssetID: UInt64,
        uniqueName: String,
        location: NativeExperienceAssetLocation,
        contentType: String,
        sha256: String,
        required: Bool,
        to result: inout [Key: Declaration]
    ) throws {
        guard let authoredID = UInt32(exactly: authoredAssetID) else {
            throw ExperienceInteractiveScreenError.assetContract(uniqueName)
        }
        let key = Key(kind: kind, authoredID: authoredID, uniqueName: uniqueName)
        let declaration = Declaration(
            sourceKey: location.contentAddressedPath,
            contentType: contentType,
            sha256: sha256,
            required: required,
            isEmbedded: {
                if case .embedded = location { return true }
                return false
            }()
        )
        guard result.updateValue(declaration, forKey: key) == nil else {
            throw ExperienceInteractiveScreenError.assetContract(uniqueName)
        }
    }
}

private extension ExperienceInteractivePlayerSelection {
    var native: NuxieNativePlayerSelection {
        switch self {
        case .defaultScene: .defaultScene
        case .defaultSceneWithInputStateMachine(let name):
            .defaultSceneWithInputStateMachine(name)
        case .staticArtboard: .staticArtboard
        case .stateMachine(let name): .stateMachine(name)
        case .linearAnimation(let name): .linearAnimation(name)
        }
    }
}
#endif
