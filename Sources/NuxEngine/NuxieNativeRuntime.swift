#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
import Foundation
import Darwin
import CoreGraphics
import CoreVideo
import ImageIO
import Metal
import QuartzCore
@_implementationOnly import NuxC

package enum NuxieNativeStatus: UInt32, Equatable, Sendable {
    case ok = 0
    case nullArgument = 1
    case importError = 2
    case notFound = 3
    case runtimeError = 4
    case invalidArgument = 5
    case abiMismatch = 6
    case wrongThread = 7
    case invalidStructSize = 8
    case handleMismatch = 9
    case reentrantCall = 10
    case limitExceeded = 11
}

package struct NuxieNativeDiagnostic: Equatable, Sendable {
    package let status: NuxieNativeStatus?
    package let code: String
    package let message: String
}

package enum NuxieNativeRuntimeError: Error, Equatable, Sendable {
    case closed
    case missingHandle(String)
    case invalidNativeValue(String)
    case callFailed(NuxieNativeDiagnostic)
}

extension NuxieNativeScrollRegion {
    /// The struct size a runtime answers with when it fills a region's
    /// position and range: up to and including `range_y`.
    package static let positionSize = UInt32(
        MemoryLayout<NuxScrollRegionView>.offset(of: \NuxScrollRegionView.range_y)! + MemoryLayout<Float>.size)
}

extension NuxieNativeSemanticNode {
    /// The struct size a runtime answers with when it fills a node's
    /// `scroll_region`.
    static let regionViewSize = UInt32(
        MemoryLayout<NuxSemanticNodeView>.offset(of: \NuxSemanticNodeView.scroll_region)! + MemoryLayout<Int32>.size)
}

extension NuxieNativeRuntimeError: LocalizedError {
    package var errorDescription: String? {
        switch self {
        case .closed:
            "The native runtime is closed."
        case .missingHandle(let name):
            "The native runtime did not publish its \(name) handle."
        case .invalidNativeValue(let message):
            "The native runtime returned an invalid value: \(message)"
        case .callFailed(let diagnostic):
            "Native runtime call failed (\(diagnostic.status.map(String.init(describing:)) ?? "unknown")): "
                + "\(diagnostic.code): \(diagnostic.message)"
        }
    }
}

package enum NuxieNativePlayerSelection: Equatable, Sendable {
    case defaultScene
    /// Advance and render the authored/default scene, while also forwarding
    /// named inputs to one auxiliary state machine on the same artboard.
    /// The auxiliary is stepped once for initialization and thereafter only
    /// when an input transaction exists, avoiding a second transaction on
    /// ordinary animation-only frames.
    case defaultSceneWithInputStateMachine(String)
    case staticArtboard
    case stateMachine(String)
    case linearAnimation(String)
}

/// Chooses only the product-neutral native import capability. The caller
/// supplies the authored module name; the runtime never assigns SDK meaning
/// to command names or payloads.
package enum NuxieNativeImportMode: Equatable, Sendable {
    case portable
    case videoInspection
    case trustedHostCommands(moduleName: String)
    case configured(
        moduleName: String,
        expectedAssets: [NuxieNativeFileAssetDescriptor],
        externalAssets: [Int: Data],
        videoEnabled: Bool = false
    )
}

package enum NuxieNativeFileAssetKind: UInt32, Equatable, Sendable {
    case image = 0
    case font = 1
    case audio = 2
    case blob = 3
    case script = 4
    case shader = 5
    case video = 6
    case model3d = 7
}

/// Product-neutral identity copied from the inert import's authored asset
/// catalog. Supplying the same catalog to configured import closes the gap
/// between inspection and installation of platform callbacks.
package struct NuxieNativeFileAssetDescriptor: Equatable, Sendable {
    package let ordinal: Int
    package let kind: NuxieNativeFileAssetKind
    package let authoredID: UInt32?
    package let name: String
    package let fileExtension: String
    package let isEmbedded: Bool
    package let hasContentsRecord: Bool
    package let requiredProviderFlags: UInt32
}

package enum NuxieNativePlayerKind: UInt32, Equatable, Sendable {
    case staticArtboard = 0
    case stateMachine = 1
    case linearAnimation = 2
}

package struct NuxieNativePlayerInfo: Equatable, Sendable {
    package let kind: NuxieNativePlayerKind
    package let authoredIndex: Int?
    package let name: String
}

package struct NuxieNativeArtboardInfo: Equatable, Sendable {
    package let index: Int
    package let name: String
    package let stateMachines: [String]
    package let animations: [String]
}

package enum NuxieNativeViewModelPropertyKind: UInt32, Equatable, Sendable {
    case unsupported = 0
    case string = 1
    case number = 2
    case bool = 3
    case color = 4
    case enumeration = 5
    case trigger = 6
    case listIndex = 7
    case list = 8
    case viewModel = 9
    case image = 10
    case font = 11
    case blob = 12
    case artboard = 13
}

package struct NuxieNativeViewModelCatalog: Equatable, Sendable {
    package struct Schema: Equatable, Sendable {
        package let index: Int
        package let name: String
        package let propertyRange: Range<Int>
        package let authoredInstanceRange: Range<Int>
        package let defaultAuthoredInstance: Int?
        package let isGlobal: Bool
    }

    package struct Property: Equatable, Sendable {
        package let schemaIndex: Int
        package let index: Int
        package let name: String
        package let kind: NuxieNativeViewModelPropertyKind
        package let referencedSchemaIndex: Int?
        package let enumLabels: [String]
    }

    package struct AuthoredInstance: Equatable, Sendable {
        package let schemaIndex: Int
        package let index: Int
        package let name: String?
    }

    package let schemas: [Schema]
    package let properties: [Property]
    package let authoredInstances: [AuthoredInstance]
}

/// One file-authored global and the authored instance a host binds for it.
package struct NuxieNativeAuthoredGlobalSelection: Hashable, Sendable {
    package let schemaIndex: Int
    /// The schema-local authored instance, or nil for the schema default: its
    /// first authored instance, or generated property defaults when it has none.
    package let authoredInstanceIndex: Int?

    package init(schemaIndex: Int, authoredInstanceIndex: Int?) {
        self.schemaIndex = schemaIndex
        self.authoredInstanceIndex = authoredInstanceIndex
    }
}

extension NuxieNativeViewModelCatalog {
    /// The global schema named `name` and its first authored instance named
    /// `instanceName`. Falls back to the schema default when no instance has
    /// that name; nil when the file declares no such global.
    package func authoredGlobalSelection(named name: String,
        instanceNamed instanceName: String) -> NuxieNativeAuthoredGlobalSelection? {
        guard let schema = schemas.first(where: { $0.name == name && $0.isGlobal }) else { return nil }
        let instance = authoredInstances.first {
            $0.schemaIndex == schema.index && $0.name == instanceName
        }
        return NuxieNativeAuthoredGlobalSelection(schemaIndex: schema.index,
            authoredInstanceIndex: instance?.index)
    }
}

package enum NuxieNativePlayerInput: Equatable, Sendable {
    case bool(name: String, value: Bool)
    case number(name: String, value: Float)
    case trigger(name: String)
}

func nuxieNativeInputs(
    _ inputs: [NuxieNativePlayerInput],
    forPlayerAt index: Int,
    playerCount: Int
) -> [NuxieNativePlayerInput] {
    guard playerCount > 1 else { return inputs }
    return index == 0 ? [] : inputs
}

package enum NuxieNativePointerKind: UInt32, Equatable, Sendable {
    case down = 0
    case move = 1
    case up = 2
    case exit = 3
}

package struct NuxieNativePointerEvent: Equatable, Sendable {
    package let kind: NuxieNativePointerKind
    package let x: Float
    package let y: Float
    package let pointerID: Int32
    package let timestamp: Float

    package init(
        kind: NuxieNativePointerKind,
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

package enum NuxieNativePointerHit: UInt32, Equatable, Sendable {
    case none = 0
    case hit = 1
    case opaque = 2
}

package enum NuxieNativeEventPropertyValue: Equatable, Sendable {
    case number(Float)
    case bool(Bool)
    case bytes(Data)
    case color(UInt32)
    case enumeration(UInt64)
    case trigger
}

package struct NuxieNativeEventProperty: Equatable, Sendable {
    package let name: String
    package let value: NuxieNativeEventPropertyValue
}

package struct NuxieNativeEvent: Equatable, Sendable {
    package let localIndex: Int
    package let coreType: UInt32
    package let name: String
    package let url: String
    package let target: String
    package let delay: Float
    package let properties: [NuxieNativeEventProperty]
    package let sourceViewModelInstanceID: UInt64?
}

package indirect enum NuxieNativeHostValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case list([NuxieNativeHostValue])
    case object([NuxieNativeHostField])
}

package struct NuxieNativeHostField: Equatable, Sendable {
    package let key: String
    package let value: NuxieNativeHostValue
}

package struct NuxieNativeHostCommand: Equatable, Sendable {
    package let name: String
    package let value: NuxieNativeHostValue
}

package enum NuxieNativeViewModelValue: Equatable, Sendable {
    case unsupported
    case bytes(Data)
    case number(Float)
    case bool(Bool)
    case integer(UInt64)
    case referencedInstance(UInt64)
    case list([UInt64])
}

package struct NuxieNativeViewModelChange: Equatable, Sendable {
    package enum Origin: UInt32, Equatable, Sendable {
        case caller = 0
        case runtime = 1
    }

    package let origin: Origin
    package let correlationID: UInt64
    package let ownerInstanceID: UInt64
    package let propertyIndex: Int
    package let value: NuxieNativeViewModelValue
}

package struct NuxieNativeTextLayout: Equatable, Sendable {
    package let transform: CGAffineTransform
    package let bounds: CGRect
}

/// Value-owned geometry copied before the native step result is freed.
package struct NuxieNativeTextRunGeometry: Equatable, Sendable {
    package let renderRevision: UInt64
    package let worldTransform: CGAffineTransform
    package let contentTransform: CGAffineTransform
    package let textBounds: CGRect
    package let layout: NuxieNativeTextLayout?
    package let firstBaseline: CGFloat?
}

/// Geometry of one presented native TextInput. Contains no editable value or
/// selection state; the native control owns its active editing session.
package struct NuxieNativeTextInputGeometry: Equatable, Sendable {
    package let renderRevision: UInt64
    package let worldTransform: CGAffineTransform
    package let textBounds: CGRect
    package let layout: NuxieNativeTextLayout?
    package let firstBaseline: CGFloat?
    package let obscured: Bool
    package let multiline: Bool
}

/// Geometry is ancillary to already-committed step journals. A failed read
/// withdraws native field placement without discarding those journals.
package enum NuxieNativeTextGeometryCapture: Equatable, Sendable {
    case notRequested
    case captured([String: NuxieNativeTextRunGeometry])
    case failed(NuxieNativeRuntimeError)
}

package enum NuxieNativeFocusLimits {
    package static let inputsPerStep = Int(NUX_PLAYER_STEP_MAX_FOCUS_INPUTS)
    package static let textBytesPerInput = Int(NUX_PLAYER_STEP_MAX_TEXT_BYTES)
    package static let textBytesPerStep = 4 * 1_024 * 1_024
}

package enum NuxieNativeFocusInput: Equatable, Sendable {
    case next, previous, clear
    case key(code: UInt16, modifiers: UInt8, pressed: Bool, repeated: Bool)
    case text(String)
}

package struct NuxieNativeFocusState: Equatable, Sendable {
    package let hasFocus: Bool
    package let expectsKeyboardInput: Bool

    package init(hasFocus: Bool, expectsKeyboardInput: Bool) {
        self.hasFocus = hasFocus
        self.expectsKeyboardInput = expectsKeyboardInput
    }
}

/// The direction a CSS `DragSource` swipe committed in, matching
/// `NUX_PLAYER_SWIPE_DIRECTION_*`.
package enum NuxieNativeSwipeDirection: UInt32, Equatable, Sendable {
    case right = 0
    case left = 1
    case down = 2
    case up = 3
}

/// One swipe a CSS `DragSource` element committed during a player step, copied
/// out of `NuxPlayerSwipe` before the step result is freed.
package struct NuxieNativeSwipe: Equatable, Sendable {
    package let direction: NuxieNativeSwipeDirection
    package let object: NuxieNativeSceneObject

    package init(direction: NuxieNativeSwipeDirection, object: NuxieNativeSceneObject) {
        self.direction = direction
        self.object = object
    }
}

/// Phase of an engine-claimed interactive presentation drag (`NUX_PLAYER_PRESENTATION_DRAG_*`).
package enum NuxieNativePresentationDragPhase: UInt32, Equatable, Sendable {
    case begin = 0
    case scrub = 1
    case release = 2
    case cancel = 3
}

/// One interactive presentation drag report copied out of `NuxPlayerPresentationDrag`.
package struct NuxieNativePresentationDrag: Equatable, Sendable {
    package let phase: NuxieNativePresentationDragPhase
    package let progress: Float
    package let velocity: Float
    package let commit: Bool

    package init(phase: NuxieNativePresentationDragPhase, progress: Float, velocity: Float, commit: Bool) {
        self.phase = phase
        self.progress = progress
        self.velocity = velocity
        self.commit = commit
    }
}

/// Targeted UTF-16 text-input edit kinds (`NUX_PLAYER_TEXT_EDIT_*`).
package enum NuxieNativeTextEditKind: UInt32, Equatable, Sendable {
    case focus = 1
    case blur = 2
    case select = 3
    case replace = 4
    case mark = 5
    case commit = 6
    case cancel = 7
}

/// One targeted UTF-16 text-input edit submitted in `NuxPlayerStep.text_edits`.
package struct NuxieNativeTextEdit: Equatable, Sendable {
    package let target: NuxieNativeSceneObject
    package let kind: NuxieNativeTextEditKind
    package let rangeStart: UInt32
    package let rangeEnd: UInt32
    package let selectionStart: UInt32
    package let selectionEnd: UInt32
    package let text: String

    package init(
        target: NuxieNativeSceneObject,
        kind: NuxieNativeTextEditKind,
        rangeStart: UInt32 = 0,
        rangeEnd: UInt32 = 0,
        selectionStart: UInt32 = 0,
        selectionEnd: UInt32 = 0,
        text: String = ""
    ) {
        self.target = target
        self.kind = kind
        self.rangeStart = rangeStart
        self.rangeEnd = rangeEnd
        self.selectionStart = selectionStart
        self.selectionEnd = selectionEnd
        self.text = text
    }

    package static func focus(_ target: NuxieNativeSceneObject) -> Self {
        Self(target: target, kind: .focus)
    }

    package static func blur(_ target: NuxieNativeSceneObject) -> Self {
        Self(target: target, kind: .blur)
    }

    package static func select(_ target: NuxieNativeSceneObject, start: UInt32, end: UInt32) -> Self {
        Self(target: target, kind: .select, selectionStart: start, selectionEnd: end)
    }

    package static func replace(
        _ target: NuxieNativeSceneObject,
        start: UInt32,
        end: UInt32,
        text: String
    ) -> Self {
        Self(target: target, kind: .replace, rangeStart: start, rangeEnd: end, text: text)
    }

    package static func mark(
        _ target: NuxieNativeSceneObject,
        text: String,
        selectionStart: UInt32,
        selectionEnd: UInt32
    ) -> Self {
        Self(
            target: target,
            kind: .mark,
            selectionStart: selectionStart,
            selectionEnd: selectionEnd,
            text: text
        )
    }

    package static func commit(_ target: NuxieNativeSceneObject) -> Self {
        Self(target: target, kind: .commit)
    }

    package static func cancel(_ target: NuxieNativeSceneObject) -> Self {
        Self(target: target, kind: .cancel)
    }
}

/// Step-named UTF-16 editing and composition state for one `TextInput` (`NuxTextInputState`).
package struct NuxieNativeTextInputState: Equatable, Sendable {
    package let renderRevision: UInt64
    package let focused: Bool
    package let obscured: Bool
    package let utf16Length: UInt32
    package let selectionStart: UInt32
    package let selectionEnd: UInt32
    package let markedRange: Range<UInt32>?

    package init(
        renderRevision: UInt64 = 0,
        focused: Bool = false,
        obscured: Bool = false,
        utf16Length: UInt32 = 0,
        selectionStart: UInt32 = 0,
        selectionEnd: UInt32 = 0,
        markedRange: Range<UInt32>? = nil
    ) {
        self.renderRevision = renderRevision
        self.focused = focused
        self.obscured = obscured
        self.utf16Length = utf16Length
        self.selectionStart = selectionStart
        self.selectionEnd = selectionEnd
        self.markedRange = markedRange
    }
}

/// World-space rectangle for a `TextInput` caret or selection run (`NuxTextInputRect`).
package struct NuxieNativeTextInputRect: Equatable, Sendable {
    package let rect: CGRect
    package let isRightToLeft: Bool
    package let containsStart: Bool
    package let containsEnd: Bool

    package init(
        rect: CGRect,
        isRightToLeft: Bool = false,
        containsStart: Bool = false,
        containsEnd: Bool = false
    ) {
        self.rect = rect
        self.isRightToLeft = isRightToLeft
        self.containsStart = containsStart
        self.containsEnd = containsEnd
    }
}

/// Press kinds reported by `NuxPlayerPress.kind` (`NUX_PLAYER_PRESS_*`).
package enum NuxieNativePressKind: UInt32, Equatable, Sendable {
    case tap = 0
    case change = 1
    case submit = 2
    case slide = 4
}

/// An object reference from a command receipt or press report
/// (`NuxSceneCommandObject`): `kind` is `loaded` (1) with its table index in
/// `value`, or `createdID` (2) with the id its create gave it.
package struct NuxieNativeCommandObject: Hashable, Sendable {
    package static let none = UInt32(NUX_SCENE_COMMAND_OBJECT_NONE)
    package static let loaded = UInt32(NUX_SCENE_COMMAND_OBJECT_LOADED)
    package static let createdID = UInt32(NUX_SCENE_COMMAND_OBJECT_ID)

    package let kind: UInt32
    package let value: UInt64

    package init(kind: UInt32, value: UInt64) {
        self.kind = kind
        self.value = value
    }
}

/// One press a pressable element took in a step (`NuxPlayerPress`), copied out
/// before the native step result is freed.
package struct NuxieNativePress: Equatable, Sendable {
    package let kind: NuxieNativePressKind
    package let object: NuxieNativeCommandObject
    package let text: String?
    package let path: [NuxieNativeSceneObject.PathSegment]
    package let rowKeys: [NuxieNativeSceneObject.RowKey]
    /// Normalized slider position in `[0, 1]` for `.slide` presses (0 otherwise).
    package let value: Float

    package init(
        kind: NuxieNativePressKind,
        object: NuxieNativeCommandObject,
        text: String? = nil,
        path: [NuxieNativeSceneObject.PathSegment] = [],
        rowKeys: [NuxieNativeSceneObject.RowKey] = [],
        value: Float = 0
    ) {
        self.kind = kind
        self.object = object
        self.text = text
        self.path = path
        self.rowKeys = rowKeys
        self.value = value
    }
}

package struct NuxieNativePlayerStepResult: Equatable, Sendable {
    package var keepGoing: Bool
    /// Whether the step left nothing in the player that needs another step
    /// (a scroller settling, an animation running), the runtime's own
    /// scheduling fact beside `keepGoing`. False from a runtime that cannot
    /// say.
    package var settled: Bool
    package let pointerHits: [NuxieNativePointerHit]
    package let focusResults: [Bool]
    package let focusState: NuxieNativeFocusState?
    package let stateChanges: [(layerIndex: Int, coreType: UInt32, globalID: UInt32?)]
    package let events: [NuxieNativeEvent]
    /// Presses pressable elements took in this step, in the order they were
    /// taken (`NuxPlayerStepInfo.press_count`, `nux_player_step_result_press`).
    package let presses: [NuxieNativePress]
    package let hostCommands: [NuxieNativeHostCommand]
    package let viewModelChanges: [NuxieNativeViewModelChange]
    package let textGeometry: NuxieNativeTextGeometryCapture
    /// The pointer ids a CSS scroll took in this step, each once, in the
    /// order the engine listed them: each such press is no longer a tap. A
    /// pointer is listed in the step whose move started the scroll, and not
    /// again before it lifts. Content made in Rive lists none.
    package let takenPointers: [Int32]
    /// Committed CSS `DragSource` swipes reported by this step, in engine
    /// order, with borrowed path and row key bytes copied before the step
    /// result is freed.
    package let swipes: [NuxieNativeSwipe]
    /// Engine-claimed interactive presentation drag events (`PROP_TRANSITION_DRAG_MODE`).
    package let presentationDrags: [NuxieNativePresentationDrag]

    package init(
        keepGoing: Bool,
        settled: Bool = false,
        pointerHits: [NuxieNativePointerHit],
        stateChanges: [(layerIndex: Int, coreType: UInt32, globalID: UInt32?)],
        events: [NuxieNativeEvent],
        presses: [NuxieNativePress] = [],
        hostCommands: [NuxieNativeHostCommand],
        viewModelChanges: [NuxieNativeViewModelChange],
        textGeometry: NuxieNativeTextGeometryCapture = .notRequested,
        focusResults: [Bool] = [],
        focusState: NuxieNativeFocusState? = nil,
        takenPointers: [Int32] = [],
        swipes: [NuxieNativeSwipe] = [],
        presentationDrags: [NuxieNativePresentationDrag] = []
    ) {
        self.keepGoing = keepGoing
        self.settled = settled
        self.pointerHits = pointerHits
        self.stateChanges = stateChanges
        self.events = events
        self.presses = presses
        self.hostCommands = hostCommands
        self.viewModelChanges = viewModelChanges
        self.textGeometry = textGeometry
        self.focusResults = focusResults
        self.focusState = focusState
        self.takenPointers = takenPointers
        self.swipes = swipes
        self.presentationDrags = presentationDrags
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.keepGoing == rhs.keepGoing
            && lhs.settled == rhs.settled
            && lhs.pointerHits == rhs.pointerHits
            && lhs.focusResults == rhs.focusResults
            && lhs.focusState == rhs.focusState
            && lhs.stateChanges.elementsEqual(rhs.stateChanges) {
                $0.layerIndex == $1.layerIndex
                    && $0.coreType == $1.coreType
                    && $0.globalID == $1.globalID
            }
            && lhs.events == rhs.events
            && lhs.presses == rhs.presses
            && lhs.hostCommands == rhs.hostCommands
            && lhs.viewModelChanges == rhs.viewModelChanges
            && lhs.textGeometry == rhs.textGeometry
            && lhs.takenPointers == rhs.takenPointers
            && lhs.swipes == rhs.swipes
            && lhs.presentationDrags == rhs.presentationDrags
    }
}

package struct NuxieNativeViewModelSnapshot: Equatable, Sendable {
    package struct Instance: Equatable, Sendable {
        package let id: UInt64
        package let schemaIndex: Int
        package let valueRange: Range<Int>
    }

    package struct Value: Equatable, Sendable {
        package let ownerInstanceID: UInt64
        package let propertyIndex: Int
        package let name: String
        package let value: NuxieNativeViewModelValue
    }

    package let rootInstanceID: UInt64
    package let instances: [Instance]
    package let values: [Value]
}

extension NuxieNativeViewModelSnapshot {
    /// Screen-owned graph excludes the shared Experience global.
    package var rowOwnedInstanceIDs: Set<UInt64> {
        var shared = Set<UInt64>()
        for field in values where field.ownerInstanceID == rootInstanceID && field.name == "experience" {
            if case .referencedInstance(let id) = field.value, let graph = rooted(at: id) {
                shared.formUnion(graph.instances.map(\.id))
            }
        }
        return Set(instances.map(\.id)).subtracting(shared)
    }

    /// Copies a reachable subgraph with its own root and rebuilt value ranges.
    package func rooted(at root: UInt64) -> Self? {
        let byID = Dictionary(uniqueKeysWithValues: instances.map { ($0.id, $0) })
        guard byID[root] != nil else { return nil }
        var found = Set<UInt64>()
        var pending = [root]
        var rowInstances: [Instance] = []
        var rowValues: [Value] = []
        while let id = pending.popLast() {
            guard found.insert(id).inserted, let instance = byID[id] else { continue }
            let start = rowValues.count
            let fields = values[instance.valueRange]
            rowValues += fields
            rowInstances.append(.init(id: id, schemaIndex: instance.schemaIndex, valueRange: start..<rowValues.count))
            for field in fields {
                switch field.value {
                case .referencedInstance(let child): pending.append(child)
                case .list(let children): pending += children
                default: break
                }
            }
        }
        return .init(rootInstanceID: root, instances: rowInstances, values: rowValues)
    }
}

package struct NuxieNativeViewModelMutationResult: Equatable, Sendable {
    package let appliedCount: Int
    package let correlationID: UInt64
    package let changes: [NuxieNativeViewModelChange]
}

/// Runtime-owned identity for one retained ViewModel handle. The opaque C
/// pointer never crosses the actor seam.
package struct NuxieNativeViewModelReference: RawRepresentable, Hashable, Sendable {
    package let rawValue: UInt64

    package init?(rawValue: UInt64) {
        guard rawValue != 0 else { return nil }
        self.rawValue = rawValue
    }
}

/// Product-neutral atomic ViewModel operations supported by ABI v3.
package enum NuxieNativeViewModelMutation: Equatable, Sendable {
    case setString(instance: NuxieNativeViewModelReference, path: String, value: Data)
    case setNumber(instance: NuxieNativeViewModelReference, path: String, value: Float)
    case setBool(instance: NuxieNativeViewModelReference, path: String, value: Bool)
    case setColor(instance: NuxieNativeViewModelReference, path: String, value: UInt32)
    case setEnumeration(instance: NuxieNativeViewModelReference, path: String, value: UInt64)
    case fireTrigger(instance: NuxieNativeViewModelReference, path: String)
    case setListIndex(instance: NuxieNativeViewModelReference, path: String, value: UInt64)
    case setImage(instance: NuxieNativeViewModelReference, path: String, value: UInt64)
    case setViewModel(
        instance: NuxieNativeViewModelReference,
        path: String,
        value: NuxieNativeViewModelReference
    )
    case listInsert(
        instance: NuxieNativeViewModelReference,
        path: String,
        index: Int,
        value: NuxieNativeViewModelReference
    )
    case listRemove(instance: NuxieNativeViewModelReference, path: String, index: Int)
    case listSwap(
        instance: NuxieNativeViewModelReference,
        path: String,
        first: Int,
        second: Int
    )
    case listMove(instance: NuxieNativeViewModelReference, path: String, from: Int, to: Int)
    case listSet(
        instance: NuxieNativeViewModelReference,
        path: String,
        index: Int,
        value: NuxieNativeViewModelReference
    )
    case listClear(instance: NuxieNativeViewModelReference, path: String)
}

extension NuxieNativeViewModelMutation {
    fileprivate var rowWriteIdentities: [UInt64] {
        switch self {
        case .setString(let owner, _, _), .setNumber(let owner, _, _), .setBool(let owner, _, _),
             .setColor(let owner, _, _), .setEnumeration(let owner, _, _), .fireTrigger(let owner, _),
             .setListIndex(let owner, _, _), .setImage(let owner, _, _), .listRemove(let owner, _, _),
             .listSwap(let owner, _, _, _), .listMove(let owner, _, _, _), .listClear(let owner, _):
            return [owner.rawValue]
        case .setViewModel(let owner, _, let child), .listInsert(let owner, _, _, let child),
             .listSet(let owner, _, _, let child):
            return [owner.rawValue, child.rawValue]
        }
    }
}

package struct NuxieNativeMetalDevice: @unchecked Sendable {
    package let value: any MTLDevice
}

/// A host driver for a player's step, as the engine's `NuxPlayerDriver`
/// holds it: a context, and the C functions the engine calls with it.
/// `drive` is a function of the type of `NuxPlayerDriver.drive`, and
/// `release`, when present, of `NuxPlayerDriver.release`. The engine calls
/// `drive` once after each step's advance, and again after each round that
/// changed the scene, on the thread that steps; it calls `release` once,
/// when the driver is replaced or its player freed. Whoever makes one
/// vouches for both functions and for `context` living until `release`.
package struct NuxieNativePlayerDriver: @unchecked Sendable {
    package let context: UnsafeMutableRawPointer?
    package let drive: UnsafeRawPointer
    package let release: UnsafeRawPointer?

    package init(context: UnsafeMutableRawPointer?, drive: UnsafeRawPointer, release: UnsafeRawPointer?) {
        self.context = context
        self.drive = drive
        self.release = release
    }
}

/// One object of a player's artboard, or of an artboard nested in it, as
/// the engine's `NuxSceneObject` names one, copied into Swift memory: its
/// local id (or `createdID` when `objectKind` is `NUX_SCENE_COMMAND_OBJECT_ID`)
/// in the artboard `path` leads to, and the key of each row of a keyed list
/// the path goes through, in path order.
package struct NuxieNativeSceneObject: Hashable, Sendable {
    /// One nested artboard on the way: the host's local id in the artboard
    /// reached so far, and that artboard's id in the file.
    package struct PathSegment: Hashable, Sendable {
        package let artboardGlobalID: UInt32
        package let localID: Int

        package init(artboardGlobalID: UInt32, localID: Int) {
            self.artboardGlobalID = artboardGlobalID
            self.localID = localID
        }
    }

    /// The row a path goes through in the keyed list whose host is
    /// `hostLocalID` in the artboard `artboardGlobalID`, by its key's bytes.
    package struct RowKey: Hashable, Sendable {
        package let artboardGlobalID: UInt32
        package let hostLocalID: Int
        package let key: Data

        package init(artboardGlobalID: UInt32, hostLocalID: Int, key: Data) {
            self.artboardGlobalID = artboardGlobalID
            self.hostLocalID = hostLocalID
            self.key = key
        }
    }

    package let localID: Int
    package let path: [PathSegment]
    package let rowKeys: [RowKey]
    package let createdID: UInt64
    package let objectKind: UInt32

    package init(
        localID: Int,
        path: [PathSegment],
        rowKeys: [RowKey],
        createdID: UInt64 = 0,
        objectKind: UInt32 = 0
    ) {
        self.localID = localID
        self.path = path
        self.rowKeys = rowKeys
        self.createdID = createdID
        self.objectKind = objectKind
    }
}

/// One field to read the look of: an engine text input and, when it has
/// one, the text that shows its placeholder.
package struct NuxieNativeTextFieldObjects: Equatable, Sendable {
    package let field: NuxieNativeSceneObject
    package let placeholder: NuxieNativeSceneObject?

    package init(field: NuxieNativeSceneObject, placeholder: NuxieNativeSceneObject?) {
        self.field = field
        self.placeholder = placeholder
    }
}

/// Where a host places a platform view over one box, copied out of a step
/// (`NuxIslandFrame`). `worldTransform` maps the box's layout space into the
/// root artboard's, turns, skews and mirrors included; `frame` and
/// `content` are in the box's layout space. `clips` are the clips the box
/// draws under, outermost first: empty when nothing clips it or when it is
/// not `placeable`. When `visible` is false the host hides the view, and
/// the clips mean nothing.
package struct NuxieNativeIslandFrame: Equatable, Sendable {
    package let renderRevision: UInt64
    package let worldTransform: CGAffineTransform
    package let frame: CGRect
    package let content: CGRect
    package let visible: Bool
    package let opacity: Float
    package let clips: [NuxieNativeIslandClip]
    package let placeable: Bool

    package init(renderRevision: UInt64, worldTransform: CGAffineTransform, frame: CGRect, content: CGRect,
                 visible: Bool, opacity: Float, clips: [NuxieNativeIslandClip], placeable: Bool) {
        self.renderRevision = renderRevision
        self.worldTransform = worldTransform
        self.frame = frame
        self.content = content
        self.visible = visible
        self.opacity = opacity
        self.clips = clips
        self.placeable = placeable
    }
}

/// One clip a box draws under (`NuxIslandClip`): a rectangle in its own
/// space, which `transform` takes to the root artboard's. An axis that is
/// not bounded does not clip, and `rect`'s two edges on it are 0 and mean
/// nothing. `radii` are the top left, top right, bottom right and bottom
/// left corners, each x then y; all zero unless both axes are bounded.
package struct NuxieNativeIslandClip: Equatable, Sendable {
    package let transform: CGAffineTransform
    package let boundedX: Bool
    package let boundedY: Bool
    package let rect: CGRect
    package let radii: [CGSize]

    package init(transform: CGAffineTransform, boundedX: Bool, boundedY: Bool, rect: CGRect, radii: [CGSize]) {
        self.transform = transform
        self.boundedX = boundedX
        self.boundedY = boundedY
        self.rect = rect
        self.radii = radii
    }
}

/// A text field's look, copied out of a step (`NuxTextFieldLook`). Colors
/// are ARGB. `fontAsset` is the index of the font it draws with in the
/// file's assets, or `UInt32.max` when it draws with none or with one the
/// host gave (`fontFromHost`). `weight` means something only when
/// `hasWeight`, and `placeholderColor` only when `hasPlaceholder`. `align`
/// is 0 left, 1 right, 2 center. `maxCharacters` is 0 for no limit. The
/// lengths are UTF-8 bytes.
package struct NuxieNativeTextFieldLook: Equatable, Sendable {
    package let renderRevision: UInt64
    package let fontAsset: UInt32
    package let fontFromHost: Bool
    package let fontSize: Float
    package let hasWeight: Bool
    package let weight: Float
    package let letterSpacing: Float
    package let color: UInt32
    package let hasPlaceholder: Bool
    package let placeholderColor: UInt32
    package let align: UInt32
    package let obscured: Bool
    package let maxCharacters: UInt32
    package let disabled: Bool
    package let valueLength: Int
    package let placeholderLength: Int

    package init(renderRevision: UInt64, fontAsset: UInt32, fontFromHost: Bool, fontSize: Float, hasWeight: Bool,
                 weight: Float, letterSpacing: Float, color: UInt32, hasPlaceholder: Bool, placeholderColor: UInt32,
                 align: UInt32, obscured: Bool, maxCharacters: UInt32, disabled: Bool, valueLength: Int,
                 placeholderLength: Int) {
        self.renderRevision = renderRevision
        self.fontAsset = fontAsset
        self.fontFromHost = fontFromHost
        self.fontSize = fontSize
        self.hasWeight = hasWeight
        self.weight = weight
        self.letterSpacing = letterSpacing
        self.color = color
        self.hasPlaceholder = hasPlaceholder
        self.placeholderColor = placeholderColor
        self.align = align
        self.obscured = obscured
        self.maxCharacters = maxCharacters
        self.disabled = disabled
        self.valueLength = valueLength
        self.placeholderLength = placeholderLength
    }
}

/// The addresses of the engine's twelve scene writer functions
/// (`nux_scene_writer_set_number`, `_set_unsigned`, `_set_bool`,
/// `_set_color`, `_set_text`, `_reset`, the keyed list's `_mount_row`,
/// `_remove_row`, `_move_row`, `_mount_row_from` and
/// `_set_row_input_number`, and the command buffer's `_apply_commands`),
/// for a driver that writes through the writer its round is handed. Each is
/// the C function itself.
package struct NuxieNativeSceneWriterFunctions: @unchecked Sendable {
    package let setNumber: UnsafeRawPointer
    package let setUnsigned: UnsafeRawPointer
    package let setBool: UnsafeRawPointer
    package let setColor: UnsafeRawPointer
    package let setText: UnsafeRawPointer
    package let reset: UnsafeRawPointer
    package let mountRow: UnsafeRawPointer
    package let removeRow: UnsafeRawPointer
    package let moveRow: UnsafeRawPointer
    package let mountRowFrom: UnsafeRawPointer
    package let setRowInputNumber: UnsafeRawPointer
    package let applyCommands: UnsafeRawPointer

    package init(
        setNumber: UnsafeRawPointer,
        setUnsigned: UnsafeRawPointer,
        setBool: UnsafeRawPointer,
        setColor: UnsafeRawPointer,
        setText: UnsafeRawPointer,
        reset: UnsafeRawPointer,
        mountRow: UnsafeRawPointer,
        removeRow: UnsafeRawPointer,
        moveRow: UnsafeRawPointer,
        mountRowFrom: UnsafeRawPointer,
        setRowInputNumber: UnsafeRawPointer,
        applyCommands: UnsafeRawPointer
    ) {
        self.setNumber = setNumber
        self.setUnsigned = setUnsigned
        self.setBool = setBool
        self.setColor = setColor
        self.setText = setText
        self.reset = reset
        self.mountRow = mountRow
        self.removeRow = removeRow
        self.moveRow = moveRow
        self.mountRowFrom = mountRowFrom
        self.setRowInputNumber = setRowInputNumber
        self.applyCommands = applyCommands
    }

    /// The engine's own twelve.
    package static let engine: NuxieNativeSceneWriterFunctions = {
        typealias Object = UnsafePointer<NuxSceneObject>?
        typealias Changed = UnsafeMutablePointer<Bool>?
        let setNumber: @convention(c) (OpaquePointer?, Object, UInt16, Float, Changed) -> UInt32
            = nux_scene_writer_set_number
        let setUnsigned: @convention(c) (OpaquePointer?, Object, UInt16, UInt32, Changed) -> UInt32
            = nux_scene_writer_set_unsigned
        let setBool: @convention(c) (OpaquePointer?, Object, UInt16, Bool, Changed) -> UInt32
            = nux_scene_writer_set_bool
        let setColor: @convention(c) (OpaquePointer?, Object, UInt16, UInt32, Changed) -> UInt32
            = nux_scene_writer_set_color
        let setText: @convention(c) (OpaquePointer?, Object, UInt16, NuxStringView, Changed) -> UInt32
            = nux_scene_writer_set_text
        let reset: @convention(c) (OpaquePointer?, Object, Changed) -> UInt32 = nux_scene_writer_reset
        let mountRow: @convention(c) (OpaquePointer?, Object, NuxByteView, Changed) -> UInt32
            = nux_scene_writer_mount_row
        let removeRow: @convention(c) (OpaquePointer?, Object, NuxByteView, Changed) -> UInt32
            = nux_scene_writer_remove_row
        let moveRow: @convention(c) (OpaquePointer?, Object, NuxByteView, Int, Changed) -> UInt32
            = nux_scene_writer_move_row
        let mountRowFrom: @convention(c) (OpaquePointer?, Object, NuxByteView, UInt32, Changed) -> UInt32
            = nux_scene_writer_mount_row_from
        let setRowInputNumber: @convention(c) (OpaquePointer?, Object, NuxByteView, NuxStringView, Float, Changed)
            -> UInt32 = nux_scene_writer_set_row_input_number
        let applyCommands: @convention(c) (OpaquePointer?, Object, UnsafePointer<UInt8>?, Int,
                                           UnsafeMutablePointer<NuxSceneCommandOutcome>?) -> UInt32
            = nux_scene_writer_apply_commands
        return NuxieNativeSceneWriterFunctions(
            setNumber: unsafeBitCast(setNumber, to: UnsafeRawPointer.self),
            setUnsigned: unsafeBitCast(setUnsigned, to: UnsafeRawPointer.self),
            setBool: unsafeBitCast(setBool, to: UnsafeRawPointer.self),
            setColor: unsafeBitCast(setColor, to: UnsafeRawPointer.self),
            setText: unsafeBitCast(setText, to: UnsafeRawPointer.self),
            reset: unsafeBitCast(reset, to: UnsafeRawPointer.self),
            mountRow: unsafeBitCast(mountRow, to: UnsafeRawPointer.self),
            removeRow: unsafeBitCast(removeRow, to: UnsafeRawPointer.self),
            moveRow: unsafeBitCast(moveRow, to: UnsafeRawPointer.self),
            mountRowFrom: unsafeBitCast(mountRowFrom, to: UnsafeRawPointer.self),
            setRowInputNumber: unsafeBitCast(setRowInputNumber, to: UnsafeRawPointer.self),
            applyCommands: unsafeBitCast(applyCommands, to: UnsafeRawPointer.self))
    }()
}

/// A decoded video frame in an IOSurface-backed 32BGRA pixel buffer. The
/// renderer samples it in place and keeps its own reference while the frame
/// is shown, so the decoder's pool reuses the buffer only after that.
package struct NuxieNativeVideoPixelBuffer: @unchecked Sendable {
    fileprivate let value: CVPixelBuffer

    package init(_ value: CVPixelBuffer) {
        self.value = value
    }
}

package struct NuxieNativeDrawable: @unchecked Sendable {
    fileprivate let value: any CAMetalDrawable

    package init(_ value: any CAMetalDrawable) {
        self.value = value
    }
}

/// Caller-owned storage for pixels copied before drawable presentation.
/// Access or reuse the buffer only after render completion. The native runtime
/// validates the buffer's device, storage, row stride and capacity.
package struct NuxieNativeFrameReadback: @unchecked Sendable {
    fileprivate let buffer: any MTLBuffer
    fileprivate let bytesPerRow: Int

    package init(buffer: any MTLBuffer, bytesPerRow: Int) {
        self.buffer = buffer
        self.bytesPerRow = bytesPerRow
    }
}

package enum NuxieNativeDrawableState: Equatable, Sendable {
    case available(NuxieNativeDrawable)
    case timeout
    case occluded

    package static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.available, .available), (.timeout, .timeout), (.occluded, .occluded): true
        default: false
        }
    }
}

package enum NuxieNativeRendererDisposition: UInt32, Equatable, Sendable {
    case none = 0
    case presented = 1
    case skippedZeroSize = 2
    case skippedTimeout = 3
    case skippedOccluded = 4
    case reconfigured = 5
    case recreated = 6
    case deviceLost = 7
    case outOfMemory = 8
}

package enum NuxieNativeRendererHealth: UInt32, Equatable, Sendable {
    case healthy = 0
    case deviceLost = 1
    case outOfMemory = 2
    case failed = 3
}

package struct NuxieNativeRendererOutcome: Equatable, Sendable {
    package let disposition: NuxieNativeRendererDisposition
    package let health: NuxieNativeRendererHealth
    package let pixelWidth: UInt32
    package let pixelHeight: UInt32
    package let drawCalls: UInt64
}

package struct NuxieNativePreparedFileMetrics: Equatable, Sendable {
    package let fileImportCount: Int
    package let openedSessionCount: Int
}

/// Immutable source bytes and copied metadata that can vend fresh mutable
/// runtime sessions. Each session imports its own file after constructing its
/// Metal renderer so the entire native object graph belongs to one exact
/// renderer factory domain.
package actor NuxieNativePreparedFile {
    private let executor: NuxPinnedThreadExecutor
    private let bytes: Data
    private let importMode: NuxieNativeImportMode
    private let valuePolicy: NuxieNativeValuePolicy
    private let preparedArtboards: [NuxieNativeArtboardInfo]
    private let preparedCatalog: NuxieNativeViewModelCatalog
    private var fileImportCount = 1
    private var openedSessionCount = 0

    private init(
        executor: NuxPinnedThreadExecutor,
        bytes: Data,
        importMode: NuxieNativeImportMode,
        valuePolicy: NuxieNativeValuePolicy,
        preparedArtboards: [NuxieNativeArtboardInfo],
        preparedCatalog: NuxieNativeViewModelCatalog
    ) {
        self.executor = executor
        self.bytes = bytes
        self.importMode = importMode
        self.valuePolicy = valuePolicy
        self.preparedArtboards = preparedArtboards
        self.preparedCatalog = preparedCatalog
    }

    package static func prepare(
        bytes: Data,
        importMode: NuxieNativeImportMode = .portable,
        valuePolicy: NuxieNativeValuePolicy = .empty
    ) async throws -> NuxieNativePreparedFile {
        let executor = NuxPinnedThreadExecutor()
        do {
            let metadata = try await executor.call {
                let renderer = try NuxieNativeRendererHandle(
                    executor: executor,
                    pixelWidth: 1,
                    pixelHeight: 1
                )
                let file: NuxieNativeFileHandle
                do {
                    file = try NuxieNativeFileHandle(
                        executor: executor,
                        renderer: renderer,
                        bytes: bytes,
                        importMode: importMode,
                        valuePolicy: valuePolicy
                    )
                } catch {
                    try? renderer.close()
                    throw error
                }
                do {
                    let artboards = try file.artboards()
                    let catalog = try file.viewModelCatalog()
                    try file.close()
                    try renderer.close()
                    return (artboards, catalog)
                } catch {
                    try? file.close()
                    try? renderer.close()
                    throw error
                }
            }
            return NuxieNativePreparedFile(
                executor: executor,
                bytes: bytes,
                importMode: importMode,
                valuePolicy: valuePolicy,
                preparedArtboards: metadata.0,
                preparedCatalog: metadata.1
            )
        } catch {
            try? await executor.shutdown()
            throw error
        }
    }

    package func openSession(
        artboardName: String,
        player: NuxieNativePlayerSelection,
        pixelWidth: UInt32,
        pixelHeight: UInt32,
        bindDefaultViewModel: Bool = false,
        clearingDefaultList: String? = nil
    ) async throws -> NuxieNativeRuntime {
        let executor = self.executor
        let bytes = self.bytes
        let importMode = self.importMode
        let valuePolicy = self.valuePolicy
        fileImportCount += 1
        let state = try await executor.call {
            try NuxieNativeRuntimeState(
                executor: executor,
                bytes: bytes,
                artboard: .named(artboardName),
                selection: player,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                bindDefaultViewModel: bindDefaultViewModel,
                importMode: importMode,
                valuePolicy: valuePolicy,
                clearingDefaultList: clearingDefaultList
            )
        }
        openedSessionCount += 1
        return NuxieNativeRuntime(
            executor: executor,
            state: state,
            preparedFile: self
        )
    }

    package nonisolated func hasSameBytes(as other: NuxieNativePreparedFile) -> Bool {
        bytes == other.bytes && valuePolicy == other.valuePolicy
    }

    package func viewModelCatalog() -> NuxieNativeViewModelCatalog { preparedCatalog }

    package func makeSessionGroup() async throws -> NuxieNativeSessionGroup {
        let executor = executor
        let bytes = bytes
        let importMode = importMode
        let valuePolicy = valuePolicy
        let context = try await executor.call {
            try NuxieNativeFileContext(executor: executor, bytes: bytes,
                importMode: importMode, valuePolicy: valuePolicy, pixelWidth: 1, pixelHeight: 1)
        }
        fileImportCount += 1
        return NuxieNativeSessionGroup(preparedFile: self, executor: executor, context: context)
    }

    fileprivate func recordOpenedSession() { openedSessionCount += 1 }

    package func metrics() -> NuxieNativePreparedFileMetrics {
        NuxieNativePreparedFileMetrics(
            fileImportCount: fileImportCount,
            openedSessionCount: openedSessionCount
        )
    }

    package func artboards() async throws -> [NuxieNativeArtboardInfo] {
        preparedArtboards
    }
}

/// A group of sessions sharing one imported file and its renderer domain.
/// All mutable native handles remain confined to the prepared file's lane.
package actor NuxieNativeSessionGroup {
    private let preparedFile: NuxieNativePreparedFile
    private let executor: NuxPinnedThreadExecutor
    private let context: NuxieNativeFileContext

    fileprivate init(preparedFile: NuxieNativePreparedFile,
        executor: NuxPinnedThreadExecutor, context: NuxieNativeFileContext) {
        self.preparedFile = preparedFile
        self.executor = executor
        self.context = context
    }

    /// Deterministic FIFO interleavings for shared-session regression tests.
    package func enqueueForTesting(_ operation: @escaping @Sendable () -> Void) {
        executor.enqueue(operation)
    }

    package var queuedJobCountForTesting: Int { executor.queuedJobCountForTesting }

    package func retire() async throws {
        let context = context
        try await executor.call {
            let models = Array(context.sharedViewModels.values)
            context.sharedViewModels.removeAll()
            context.globalViewModels.removeAll()
            var firstError: Error?
            for model in models {
                do { try model.close() } catch { firstError = firstError ?? error }
            }
            if let firstError { throw firstError }
        }
    }

    package func viewModelCatalog() async throws -> NuxieNativeViewModelCatalog {
        let context = context
        return try await executor.call { try context.file.viewModelCatalog() }
    }

    package func makeViewModel(schemaIndex: Int, authoredInstanceIndex: Int?) async throws
        -> NuxieNativeViewModelReference {
        let context = context
        return try await executor.call {
            let model = try context.file.makeViewModel(schemaIndex: schemaIndex,
                authoredInstanceIndex: authoredInstanceIndex)
            let reference = try model.reference()
            context.sharedViewModels[reference.rawValue] = model
            return reference
        }
    }

    /// Retain the existing child only if it still occupies the snapshot's slot.
    package func acquireListItem(owner: NuxieNativeViewModelReference, path: String,
        index: Int, expectedIdentity: UInt64) async throws -> NuxieNativeViewModelReference {
        guard index >= 0 else {
            throw NuxieNativeRuntimeError.invalidNativeValue("list index must be nonnegative")
        }
        let context = context
        let executor = executor
        return try await executor.call {
            let owner = try context.resolve(owner)
            var pointer: OpaquePointer?
            try requireOK(withStringView(path) {
                nux_view_model_instance_list_item_acquire(try owner.owned.require(), $0, index, &pointer)
            }, operation: "acquire existing list child")
            guard let pointer else { throw NuxieNativeRuntimeError.missingHandle("list child") }
            let child = NuxieNativeViewModelHandle(executor: executor, handle: pointer)
            do {
                let reference = try child.reference()
                guard reference.rawValue == expectedIdentity else {
                    throw NuxieNativeRuntimeError.invalidNativeValue("list child changed since snapshot")
                }
                if context.sharedViewModels[reference.rawValue] != nil {
                    try child.close()
                } else {
                    context.sharedViewModels[reference.rawValue] = child
                }
                return reference
            } catch {
                try? child.close()
                throw error
            }
        }
    }

    package func snapshot(_ reference: NuxieNativeViewModelReference) async throws
        -> NuxieNativeViewModelSnapshot {
        let context = context
        return try await executor.call { try context.resolve(reference).snapshot() }
    }

    package func mutate(_ mutations: [NuxieNativeViewModelMutation], correlationID: UInt64 = 0) async throws
        -> NuxieNativeViewModelMutationResult {
        let context = context
        return try await executor.call {
            try NuxieNativeViewModelHandle.mutate(mutations, correlationID: correlationID,
                resolve: context.resolve)
        }
    }

    package func openSession(artboardName: String, player: NuxieNativePlayerSelection,
        pixelWidth: UInt32, pixelHeight: UInt32, bindDefaultViewModel: Bool,
        clearingDefaultList: String? = nil) async throws -> NuxieNativeRuntime {
        let context = context
        let state = try await executor.call {
            try NuxieNativeRuntimeState(context: context, artboardName: artboardName,
                selection: player, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                bindDefaultViewModel: bindDefaultViewModel, clearingDefaultList: clearingDefaultList)
        }
        await preparedFile.recordOpenedSession()
        return NuxieNativeRuntime(executor: executor, state: state, preparedFile: preparedFile)
    }
}

private final class NuxieNativeFileContext: @unchecked Sendable {
    let file: NuxieNativeFileHandle
    let renderer: NuxieNativeRendererHandle
    let executor: NuxPinnedThreadExecutor
    var sharedViewModels: [UInt64: NuxieNativeViewModelHandle] = [:]
    var globalViewModels: [String: NuxieNativeViewModelReference] = [:]
    private var pixelWidth: UInt32
    private var pixelHeight: UInt32

    init(executor: NuxPinnedThreadExecutor, bytes: Data,
        importMode: NuxieNativeImportMode, valuePolicy: NuxieNativeValuePolicy, pixelWidth: UInt32, pixelHeight: UInt32) throws {
        self.executor = executor
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        renderer = try NuxieNativeRendererHandle(executor: executor,
            pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        do {
            file = try NuxieNativeFileHandle(executor: executor, renderer: renderer,
                bytes: bytes, importMode: importMode, valuePolicy: valuePolicy)
        } catch {
            try? renderer.close()
            throw error
        }
    }

    func resize(pixelWidth: UInt32, pixelHeight: UInt32) throws -> NuxieNativeRendererOutcome {
        let outcome = try renderer.resize(pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        return outcome
    }

    func prepareRenderer(pixelWidth: UInt32, pixelHeight: UInt32) throws {
        if self.pixelWidth != pixelWidth || self.pixelHeight != pixelHeight {
            _ = try resize(pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        }
    }

    func resolve(_ reference: NuxieNativeViewModelReference) throws -> NuxieNativeViewModelHandle {
        guard let model = sharedViewModels[reference.rawValue] else {
            throw NuxieNativeRuntimeError.missingHandle("shared view model")
        }
        return model
    }

    deinit {
        let models = Array(sharedViewModels.values)
        let file = file
        let renderer = renderer
        executor.enqueue {
            for model in models { try? model.close() }
            try? file.close()
            try? renderer.close()
        }
    }
}

/// Process-wide Metal renderer and pinned OS thread shared across empty-surface
/// screens and asset inspections.
///
/// Reusing one `NuxPinnedThreadExecutor` and one `NuxieNativeRendererHandle`
/// eliminates per-screen OS thread creation and Metal metallib/pipeline rebuilds
/// across screen pushes, dismissals, and experience launches. If a native step
/// wedges past `engineStepDeadline`, callers quarantine the active lane so
/// sibling closes and subsequent launches immediately move to a fresh OS thread
/// and Metal renderer generation without blocking on the wedged thread.
package final class NuxieNativeSharedRenderer: @unchecked Sendable {
    package static let shared = NuxieNativeSharedRenderer()

    fileprivate struct LaneQuarantinedError: Error {}

    private final class LaneCall<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        private var operation: (@Sendable () throws -> T)?
        private var settledResult: Result<T, any Error>?
        private var continuation: CheckedContinuation<T, any Error>?
        private let signalOnSettle: DispatchSemaphore?

        init(
            _ operation: @escaping @Sendable () throws -> T,
            signalOnSettle: DispatchSemaphore? = nil
        ) {
            self.operation = operation
            self.signalOnSettle = signalOnSettle
        }

        /// Returns `true` if the call is still pending and should be submitted,
        /// or `false` if it was already settled (and `continuation` was resumed).
        func install(_ continuation: CheckedContinuation<T, any Error>) -> Bool {
            let immediate: Result<T, any Error>? = lock.withLock {
                if let settledResult {
                    return settledResult
                }
                self.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(with: immediate)
                return false
            }
            return true
        }

        func takeOperationForExecution() -> (@Sendable () throws -> T)? {
            lock.withLock {
                guard settledResult == nil, let op = operation else { return nil }
                claimed = true
                operation = nil
                return op
            }
        }

        func currentSettledResult() -> Result<T, any Error>? {
            lock.withLock { settledResult }
        }

        func abortIfQueued(_ error: any Error) {
            let (pending, droppedOperation, didSettle): (CheckedContinuation<T, any Error>?, (@Sendable () throws -> T)?, Bool) = lock.withLock {
                guard !claimed, settledResult == nil else { return (nil, nil, false) }
                settledResult = .failure(error)
                let cont = continuation
                continuation = nil
                let dropped = operation
                operation = nil
                return (cont, dropped, true)
            }
            _ = droppedOperation
            if didSettle {
                signalOnSettle?.signal()
            }
            pending?.resume(throwing: error)
        }

        func settle(_ result: Result<T, any Error>) {
            let (pending, droppedOperation, didSettle): (CheckedContinuation<T, any Error>?, (@Sendable () throws -> T)?, Bool) = lock.withLock {
                let dropped = operation
                operation = nil
                guard settledResult == nil else { return (nil, dropped, false) }
                settledResult = result
                let cont = continuation
                continuation = nil
                return (cont, dropped, true)
            }
            _ = droppedOperation
            if didSettle {
                signalOnSettle?.signal()
            }
            pending?.resume(with: result)
        }
    }

    fileprivate final class Lane: @unchecked Sendable {
        let executor = NuxPinnedThreadExecutor()
        private let stateLock = NSLock()
        private var quarantined = false
        private var pendingAborts: [UUID: @Sendable () -> Void] = [:]

        // Accessed exclusively on `executor`'s pinned thread (or in `deinit` after
        // every runtime state referencing this lane has been dropped).
        var renderer: NuxieNativeRendererHandle?
        var pixelWidth: UInt32 = 0
        var pixelHeight: UInt32 = 0

        var isQuarantined: Bool {
            stateLock.withLock { quarantined }
        }

        func markQuarantined() {
            let aborts: [@Sendable () -> Void] = stateLock.withLock {
                quarantined = true
                let callbacks = Array(pendingAborts.values)
                pendingAborts.removeAll()
                return callbacks
            }
            for abort in aborts {
                abort()
            }
        }

        /// Atomically checks that this lane has not been quarantined and claims
        /// the call's abort registration under `stateLock` before execution.
        /// If `markQuarantined()` already drained `pendingAborts`, returns `false`
        /// so the operation fails closed instead of executing on a quarantined lane.
        private func tryBeginExecution(_ id: UUID) -> Bool {
            stateLock.withLock {
                guard !quarantined, pendingAborts.removeValue(forKey: id) != nil else {
                    return false
                }
                return true
            }
        }

        private func removeAbort(_ id: UUID) {
            stateLock.withLock {
                _ = pendingAborts.removeValue(forKey: id)
            }
        }

        /// Runs `operation` on this lane's pinned thread. If the lane is
        /// quarantined while this call is still queued behind a wedged job,
        /// the caller immediately resumes with `LaneQuarantinedError` without
        /// waiting for the blocked thread.
        func call<T: Sendable>(
            _ operation: @escaping @Sendable () throws -> T
        ) async throws -> T {
            let callBox = LaneCall<T>(operation)
            let id = UUID()
            let alreadyQuarantined: Bool = stateLock.withLock {
                if quarantined { return true }
                pendingAborts[id] = {
                    callBox.abortIfQueued(LaneQuarantinedError())
                }
                return false
            }
            if alreadyQuarantined {
                callBox.abortIfQueued(LaneQuarantinedError())
                throw LaneQuarantinedError()
            }
            return try await withCheckedThrowingContinuation { continuation in
                guard callBox.install(continuation) else { return }
                let submitted = executor.submit({ [self] in
                    guard self.tryBeginExecution(id),
                          let op = callBox.takeOperationForExecution() else { return }
                    callBox.settle(Result(catching: op))
                }, abandoned: { [self] in
                    self.removeAbort(id)
                    callBox.settle(.failure(NuxExecutorError.closed))
                })
                if !submitted {
                    removeAbort(id)
                    callBox.settle(.failure(NuxExecutorError.closed))
                }
            }
        }

        /// Submits `operation` once with quarantine-aware admission and waits up
        /// to `timeout` synchronously before returning `.pending` backed by that
        /// same submitted operation.
        func callSyncOrAsync<T: Sendable>(
            timeout: TimeInterval = 0.05,
            _ operation: @escaping @Sendable () throws -> T
        ) throws -> NuxPinnedThreadExecutor.SyncOrAsyncResult<T> {
            let semaphore = DispatchSemaphore(value: 0)
            let callBox = LaneCall<T>(operation, signalOnSettle: semaphore)
            let id = UUID()
            let alreadyQuarantined: Bool = stateLock.withLock {
                if quarantined { return true }
                pendingAborts[id] = {
                    callBox.abortIfQueued(LaneQuarantinedError())
                }
                return false
            }
            if alreadyQuarantined {
                callBox.abortIfQueued(LaneQuarantinedError())
                throw LaneQuarantinedError()
            }
            let submitted = executor.submit({ [self] in
                guard self.tryBeginExecution(id),
                      let op = callBox.takeOperationForExecution() else { return }
                callBox.settle(Result(catching: op))
            }, abandoned: { [self] in
                self.removeAbort(id)
                callBox.settle(.failure(NuxExecutorError.closed))
            })
            if !submitted {
                removeAbort(id)
                callBox.settle(.failure(NuxExecutorError.closed))
                throw NuxExecutorError.closed
            }
            if semaphore.wait(timeout: .now() + timeout) == .success,
               let settled = callBox.currentSettledResult() {
                return .immediate(try settled.get())
            }
            return .pending(Task {
                try await withCheckedThrowingContinuation { continuation in
                    _ = callBox.install(continuation)
                }
            })
        }

        deinit {
            guard let renderer else { return }
            executor.enqueue { try? renderer.close() }
        }
    }

    private struct InFlightPrewarm {
        let id: UUID
        let lane: Lane
        let task: Task<Bool, Never>
        let includesSystemFont: Bool
    }

    private enum PrewarmAction {
        case finished(Bool)
        case join(InFlightPrewarm)
    }

    private let lock = NSLock()
    private var activeLane = Lane()
    private var inFlightPrewarm: InFlightPrewarm?
    private var hasLiveRenderer = false
    private var fontPrewarmed = false
    private var rendererGeneration: UInt64 = 0
    private var totalRendererCreations = 0
    private var isClosed = false

    package init() {}

    /// Whether a live Metal renderer handle is currently initialized on the active lane.
    package var isReady: Bool {
        lock.withLock {
            hasLiveRenderer && !isClosed && !activeLane.isQuarantined && !activeLane.executor.isClosed
        }
    }

    /// Initializes the shared Metal renderer (device, command queue, metallib,
    /// pipelines) and optionally prewarms the default upright system font on
    /// background threads. Idempotent and safe for concurrent callers.
    ///
    /// Returns `true` when the shared Metal renderer is ready; returns `false`
    /// if Metal initialization fails so subsequent calls can recover cleanly.
    @discardableResult
    package func prewarm(prewarmSystemFont: Bool = true) async -> Bool {
        var remainingLaneRetries = 2
        while true {
            let action: PrewarmAction = lock.withLock {
                if isClosed {
                    return .finished(false)
                }
                if hasLiveRenderer && !activeLane.isQuarantined && !activeLane.executor.isClosed
                    && (!prewarmSystemFont || fontPrewarmed) {
                    return .finished(true)
                }
                if let existing = inFlightPrewarm, existing.lane === activeLane {
                    return .join(existing)
                }
                let lane = activeLane
                let shouldWarmFont = prewarmSystemFont && !fontPrewarmed
                let entryID = UUID()
                let task = Task<Bool, Never>(priority: .userInitiated) { [self] in
                    await self.runPrewarm(on: lane, prewarmSystemFont: shouldWarmFont, entryID: entryID)
                }
                let entry = InFlightPrewarm(
                    id: entryID,
                    lane: lane,
                    task: task,
                    includesSystemFont: shouldWarmFont
                )
                inFlightPrewarm = entry
                return .join(entry)
            }
            switch action {
            case .finished(let ready):
                return ready
            case .join(let entry):
                let ready = await entry.task.value
                if !ready, remainingLaneRetries > 0,
                   lock.withLock({ !isClosed && activeLane !== entry.lane }) {
                    // The lane we joined was quarantined or replaced mid-prewarm; retry on the fresh lane.
                    remainingLaneRetries -= 1
                    continue
                }
                if ready, prewarmSystemFont, !entry.includesSystemFont {
                    continue
                }
                return ready
            }
        }
    }

    /// Mach thread identity of the currently active shared pinned OS executor thread.
    package func executorThreadIdentity() async throws -> UInt64 {
        try await runOnActiveLane { _ in
            UInt64(pthread_mach_thread_np(pthread_self()))
        }
    }

    /// Total number of times `nux_renderer_new_metal` succeeded on this shared renderer.
    package func rendererCreationCount() async throws -> Int {
        try lock.withLock {
            guard !isClosed else { throw NuxieNativeRuntimeError.closed }
            return totalRendererCreations
        }
    }

    /// Simulates an unhealthy renderer invalidation so tests can verify clean
    /// lazy re-creation on the next `prewarm()` or `openEmptySurface(...)`.
    package func invalidateRendererForTesting() async throws {
        let lane = try currentLane()
        try await lane.executor.call {
            if let current = lane.renderer {
                self.invalidateOnExecutor(in: lane, matching: current)
            }
        }
    }

    /// Enqueues a raw operation on the active lane's pinned thread so tests can
    /// deterministically simulate a blocked step and verify executor quarantine.
    package func enqueueOnActiveLaneForTesting(_ operation: @escaping @Sendable () -> Void) throws {
        let lane = try currentLane()
        lane.executor.enqueue(operation)
    }

    /// Shuts down the active lane's native executor without closing this shared
    /// renderer, simulating a failed/closed executor to verify automatic lane
    /// replacement while cleanly freeing any live test renderer handle first.
    package func shutDownActiveExecutorForTesting() async throws {
        precondition(self !== Self.shared, "NuxieNativeSharedRenderer.shared must not have its executor shut down")
        let lane = try currentLane()
        do {
            try await lane.executor.callThenShutdown {
                if let renderer = lane.renderer {
                    lane.renderer = nil
                    lane.pixelWidth = 0
                    lane.pixelHeight = 0
                    try renderer.close()
                }
            }
        } catch NuxExecutorError.closed {
            return
        }
    }

    /// Pending job count on the active lane's pinned executor, for deterministic tests.
    package func queuedJobCountForTesting() throws -> Int {
        try currentLane().executor.queuedJobCountForTesting
    }

    /// Shuts down an isolated test instance. Never valid on `NuxieNativeSharedRenderer.shared`.
    package func closeForTesting() async throws {
        precondition(self !== Self.shared, "NuxieNativeSharedRenderer.shared must not be closed")
        let (lane, activePrewarm): (Lane, Task<Bool, Never>?) = lock.withLock {
            isClosed = true
            hasLiveRenderer = false
            fontPrewarmed = false
            rendererGeneration &+= 1
            let current = activeLane
            let prewarm = inFlightPrewarm?.task
            inFlightPrewarm = nil
            return (current, prewarm)
        }
        _ = await activePrewarm?.value
        guard !lane.isQuarantined else { return }
        do {
            try await lane.executor.callThenShutdown {
                if let renderer = lane.renderer {
                    lane.renderer = nil
                    lane.pixelWidth = 0
                    lane.pixelHeight = 0
                    try renderer.close()
                }
            }
        } catch NuxExecutorError.closed {
            return
        }
    }

    fileprivate func currentLane() throws -> Lane {
        try lock.withLock {
            guard !isClosed else { throw NuxieNativeRuntimeError.closed }
            return activeLane
        }
    }

    fileprivate func runOnActiveLane<T: Sendable>(
        _ operation: @escaping @Sendable (Lane) throws -> T
    ) async throws -> T {
        var lastError: (any Error)?
        for _ in 0..<3 {
            let lane = try currentLane()
            do {
                return try await lane.call {
                    try operation(lane)
                }
            } catch is LaneQuarantinedError {
                lastError = LaneQuarantinedError()
                continue
            } catch NuxExecutorError.closed {
                quarantine(lane: lane)
                lastError = NuxExecutorError.closed
                continue
            }
        }
        throw lastError ?? NuxieNativeRuntimeError.closed
    }

    fileprivate func quarantine(lane: Lane) {
        // Swap `activeLane` BEFORE resuming queued aborts on `lane` so callers
        // woken by `markQuarantined()` immediately see the replacement lane.
        lock.withLock {
            guard !isClosed, activeLane === lane else { return }
            activeLane = Lane()
            inFlightPrewarm = nil
            hasLiveRenderer = false
            rendererGeneration &+= 1
        }
        lane.markQuarantined()
    }

    private func runPrewarm(on lane: Lane, prewarmSystemFont: Bool, entryID: UUID) async -> Bool {
        defer {
            lock.withLock {
                if inFlightPrewarm?.id == entryID {
                    inFlightPrewarm = nil
                }
            }
        }
        async let fontLeaseTask: ExperienceRuntimeSystemFontCache.Lease? = {
            guard prewarmSystemFont else { return nil }
            #if canImport(UIKit)
            return try? ExperienceRuntimeSystemFontCache.shared.prepare(weight: "400", style: "normal")
            #else
            return nil
            #endif
        }()

        let rendererGenerationAfterInit: UInt64?
        do {
            rendererGenerationAfterInit = try await lane.call {
                _ = try self.ensureRendererOnExecutor(
                    in: lane,
                    initialPixelWidth: 1,
                    initialPixelHeight: 1
                )
                return self.lock.withLock { self.rendererGeneration }
            }
        } catch NuxExecutorError.closed {
            // Native executor failed to start or closed permanently: replace the lane
            // so callers and future prewarms recover on a fresh executor.
            quarantine(lane: lane)
            rendererGenerationAfterInit = nil
        } catch {
            rendererGenerationAfterInit = nil
        }

        let fontLease = await fontLeaseTask
        let rendererReady = rendererGenerationAfterInit != nil
        var fontImported = false
        #if !canImport(UIKit)
        fontImported = true
        #else
        if prewarmSystemFont, rendererReady, !lane.isQuarantined, let fontLease {
            do {
                try await lane.call {
                    let renderer = try self.ensureRendererOnExecutor(
                        in: lane,
                        initialPixelWidth: 1,
                        initialPixelHeight: 1
                    )
                    let file = try NuxieNativeFileHandle(
                        executor: lane.executor,
                        renderer: renderer,
                        emptyWidth: 1,
                        emptyHeight: 1,
                        assets: [.font(name: "System", bytes: fontLease.candidate.bytes)]
                    )
                    try file.close()
                }
                ExperienceRuntimeSystemFontCache.shared.didImport([fontLease])
                fontImported = true
            } catch is LaneQuarantinedError {
                // Lane was quarantined mid-prewarm; font bytes were not rejected.
            } catch NuxExecutorError.closed {
                quarantine(lane: lane)
            } catch {
                ExperienceRuntimeSystemFontCache.shared.didFailImport([fontLease])
            }
        }
        #endif

        return lock.withLock {
            guard !isClosed else { return false }
            if fontImported {
                fontPrewarmed = true
            }
            guard activeLane === lane, !lane.isQuarantined else { return false }
            if let observed = rendererGenerationAfterInit,
               rendererGeneration == observed,
               hasLiveRenderer {
                return true
            }
            return hasLiveRenderer
        }
    }

    fileprivate func ensureRendererOnExecutor(
        in lane: Lane,
        initialPixelWidth: UInt32,
        initialPixelHeight: UInt32
    ) throws -> NuxieNativeRendererHandle {
        if lock.withLock({ isClosed }) {
            throw NuxieNativeRuntimeError.closed
        }
        if lane.isQuarantined {
            throw LaneQuarantinedError()
        }
        if let existing = lane.renderer {
            return existing
        }
        let width = max(1, initialPixelWidth)
        let height = max(1, initialPixelHeight)
        let created = try NuxieNativeRendererHandle(
            executor: lane.executor,
            pixelWidth: width,
            pixelHeight: height
        )
        lane.renderer = created
        lane.pixelWidth = width
        lane.pixelHeight = height
        lock.withLock {
            totalRendererCreations += 1
            if activeLane === lane && !isClosed && !lane.isQuarantined {
                rendererGeneration &+= 1
                hasLiveRenderer = true
            }
        }
        return created
    }

    fileprivate func resizeOnExecutor(
        in lane: Lane,
        for target: NuxieNativeRendererHandle,
        pixelWidth: UInt32,
        pixelHeight: UInt32
    ) throws -> NuxieNativeRendererOutcome {
        let outcome = try target.resize(pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        if outcome.health != .healthy {
            invalidateOnExecutor(in: lane, matching: target)
        } else if lane.renderer === target {
            lane.pixelWidth = pixelWidth
            lane.pixelHeight = pixelHeight
        }
        return outcome
    }

    fileprivate func prepareRendererOnExecutor(
        in lane: Lane,
        for target: NuxieNativeRendererHandle,
        pixelWidth: UInt32,
        pixelHeight: UInt32
    ) throws {
        if lane.renderer === target {
            guard lane.pixelWidth != pixelWidth || lane.pixelHeight != pixelHeight else {
                return
            }
        }
        _ = try resizeOnExecutor(in: lane, for: target, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }

    fileprivate func invalidateOnExecutor(in lane: Lane, matching target: NuxieNativeRendererHandle) {
        guard lane.renderer === target else { return }
        lane.renderer = nil
        lane.pixelWidth = 0
        lane.pixelHeight = 0
        lock.withLock {
            if activeLane === lane {
                rendererGeneration &+= 1
                hasLiveRenderer = false
            }
        }
    }
}

package actor NuxieNativeRuntime {
    private var refusedRowOwners: Set<UInt64> = []
    private var removedRowSnapshots: [UInt64: NuxieNativeViewModelSnapshot] = [:]
    private var recordsRowWrites = false
    package private(set) var rowWriteLog: [UInt64] = []

    package func recordRowWrites() { recordsRowWrites = true; rowWriteLog.removeAll() }

    /// Rebuilds owned topology with new identities; never attaches a removed child.
    /// Triggers and opaque authored assets retain schema defaults. Returns each
    /// rebuilt instance, `root` included, by its identity in `snapshot`.
    package func seedRow(_ root: NuxieNativeViewModelReference, from snapshot: NuxieNativeViewModelSnapshot) async throws -> [UInt64: NuxieNativeViewModelReference] {
        let catalog = try await viewModelCatalog()
        let owned = snapshot.rowOwnedInstanceIDs
        var replacements = [snapshot.rootInstanceID: root]
        var allocated: [NuxieNativeViewModelReference] = []
        do {
            for instance in snapshot.instances where owned.contains(instance.id) && instance.id != snapshot.rootInstanceID {
                let fresh = try await makeViewModel(schemaIndex: instance.schemaIndex)
                allocated.append(fresh)
                replacements[instance.id] = fresh
            }
            var writes: [NuxieNativeViewModelMutation] = []
            for field in snapshot.values {
                guard let owner = replacements[field.ownerInstanceID],
                      let schema = snapshot.instances.first(where: { $0.id == field.ownerInstanceID })?.schemaIndex,
                      let property = catalog.properties.first(where: { $0.schemaIndex == schema && $0.name == field.name }) else { continue }
                let path = field.name
                switch field.value {
                case .bytes(let value) where property.kind == .string: writes.append(.setString(instance: owner, path: path, value: value))
                case .number(let value): writes.append(.setNumber(instance: owner, path: path, value: value))
                case .bool(let value): writes.append(.setBool(instance: owner, path: path, value: value))
                case .integer(let value):
                    switch property.kind {
                    case .color: writes.append(.setColor(instance: owner, path: path, value: UInt32(truncatingIfNeeded: value)))
                    case .enumeration: writes.append(.setEnumeration(instance: owner, path: path, value: value))
                    case .listIndex: writes.append(.setListIndex(instance: owner, path: path, value: value))
                    case .image: writes.append(.setImage(instance: owner, path: path, value: value))
                    default: break
                    }
                case .referencedInstance(let id):
                    if let child = replacements[id] { writes.append(.setViewModel(instance: owner, path: path, value: child)) }
                case .list(let ids):
                    writes.append(.listClear(instance: owner, path: path))
                    for (index, id) in ids.enumerated() {
                        guard let child = replacements[id] else { throw NuxieNativeRuntimeError.invalidNativeValue("Missing retained row child") }
                        writes.append(.listInsert(instance: owner, path: path, index: index, value: child))
                    }
                default: break
                }
            }
            _ = try await mutateViewModel(writes)
            return replacements
        } catch {
            try? await releaseViewModels(allocated)
            throw error
        }
    }

    package func freezeRemovedRow(_ snapshot: NuxieNativeViewModelSnapshot) {
        for id in snapshot.rowOwnedInstanceIDs {
            refusedRowOwners.insert(id)
            removedRowSnapshots[id] = snapshot.rooted(at: id)
        }
    }

    package func endRemovedRowGeneration(_ snapshot: NuxieNativeViewModelSnapshot) {
        for id in snapshot.rowOwnedInstanceIDs { removedRowSnapshots.removeValue(forKey: id) }
    }

    package var removedRowSnapshotIDs: Set<UInt64> { Set(removedRowSnapshots.keys) }

    package var retainedViewModelCount: Int {
        get async throws {
            let state = try requireState()
            return try await runOnExecutor { state.retainedViewModelCount }
        }
    }

    package func retainsViewModel(_ reference: NuxieNativeViewModelReference) async throws -> Bool {
        let state = try requireState()
        return try await runOnExecutor { state.retainsViewModel(reference) }
    }

    private func checkRowWrite(_ identities: [UInt64]) throws {
        let allowed = identities.allSatisfy { !refusedRowOwners.contains($0) }
        guard allowed else { throw NuxieNativeRuntimeError.invalidNativeValue("R6b: removed page row") }
        if recordsRowWrites { rowWriteLog += identities }
    }

    private final class SyncStateRef: @unchecked Sendable {
        private let lock = NSLock()
        private var state: NuxieNativeRuntimeState?

        init(_ state: NuxieNativeRuntimeState) {
            self.state = state
        }

        func get() -> NuxieNativeRuntimeState? {
            lock.withLock { state }
        }

        func clear() {
            lock.withLock { state = nil }
        }
    }

    private let executor: NuxPinnedThreadExecutor
    private let preparedFile: NuxieNativePreparedFile?
    private let sharedRenderer: NuxieNativeSharedRenderer?
    private let sharedLane: NuxieNativeSharedRenderer.Lane?
    private var state: NuxieNativeRuntimeState?
    private let syncStateRef: SyncStateRef

    private var ownsExecutor: Bool {
        preparedFile == nil && sharedRenderer == nil
    }

    /// Whether this runtime shares an executor lane that has been quarantined
    /// after an engine step deadline timeout.
    package nonisolated var isExecutorQuarantined: Bool {
        sharedLane?.isQuarantined ?? false
    }

    /// Quarantines this runtime's shared executor generation without waiting on
    /// the blocked thread, so sibling players detach on teardown and subsequent
    /// opens immediately run on a fresh OS thread and Metal renderer.
    package nonisolated func quarantineSharedExecutor() {
        guard let sharedRenderer, let sharedLane else { return }
        sharedRenderer.quarantine(lane: sharedLane)
    }

    fileprivate init(
        executor: NuxPinnedThreadExecutor,
        state: NuxieNativeRuntimeState,
        preparedFile: NuxieNativePreparedFile? = nil,
        sharedRenderer: NuxieNativeSharedRenderer? = nil,
        sharedLane: NuxieNativeSharedRenderer.Lane? = nil
    ) {
        self.executor = executor
        self.state = state
        self.syncStateRef = SyncStateRef(state)
        self.preparedFile = preparedFile
        self.sharedRenderer = sharedRenderer
        self.sharedLane = sharedLane
    }

    /// Copies the authored asset catalog through the script-inert import path.
    /// Product code can authenticate and bind its assets before opening the
    /// configured runtime that installs script and Apple platform hooks.
    ///
    /// Routes through `sharedRenderer` (defaulting to `NuxieNativeSharedRenderer.shared`)
    /// so inspection never spawns a throwaway OS thread or Metal renderer.
    package static func inspectAssets(
        bytes: Data,
        videoEnabled: Bool = true,
        sharedRenderer: NuxieNativeSharedRenderer = .shared
    ) async throws -> [NuxieNativeFileAssetDescriptor] {
        try await sharedRenderer.runOnActiveLane { lane in
            let renderer = try sharedRenderer.ensureRendererOnExecutor(
                in: lane,
                initialPixelWidth: 1,
                initialPixelHeight: 1
            )
            let file = try NuxieNativeFileHandle(
                executor: lane.executor,
                renderer: renderer,
                bytes: bytes,
                importMode: videoEnabled ? .videoInspection : .portable
            )
            do {
                let assets = try file.assets()
                try file.close()
                return assets
            } catch {
                try? file.close()
                throw error
            }
        }
    }

    package static func open(
        bytes: Data,
        artboardName: String,
        player: NuxieNativePlayerSelection,
        pixelWidth: UInt32,
        pixelHeight: UInt32,
        bindDefaultViewModel: Bool = false,
        importMode: NuxieNativeImportMode = .portable
    ) async throws -> NuxieNativeRuntime {
        try await open(bytes: bytes, artboard: .named(artboardName), player: player, pixelWidth: pixelWidth,
                       pixelHeight: pixelHeight, bindDefaultViewModel: bindDefaultViewModel, importMode: importMode)
    }

    /// Asset registered on an empty command-built surface before opening its artboard.
    package enum EmptySurfaceAsset: Sendable, Equatable {
        case font(name: String, bytes: Data)
        case image(name: String, bytes: Data, width: Float = 0, height: Float = 0)
        case video(
            name: String,
            bytes: Data = Data(),
            sourceKey: String,
            contentType: String = "",
            width: Float = 0,
            height: Float = 0
        )
        case script(name: String, bytes: Data)
        case shader(name: String, bytes: Data, trustedNativeShader: Bool = false)
        case model3d(name: String, bytes: Data)
    }

    /// Open an empty command-built CSS-mode surface in `sharedRenderer`'s Metal
    /// domain (defaulting to `NuxieNativeSharedRenderer.shared`), registering
    /// `assets` in order before opening `artboardIndex`.
    ///
    /// Pass `sharedRenderer: nil` only when an isolated test explicitly needs a
    /// dedicated pinned OS thread and Metal renderer.
    package static func openEmptySurface(
        width: Float = 390,
        height: Float = 844,
        assets: [EmptySurfaceAsset],
        artboardIndex: Int = 0,
        player: NuxieNativePlayerSelection = .defaultScene,
        pixelWidth: UInt32,
        pixelHeight: UInt32,
        sharedRenderer: NuxieNativeSharedRenderer? = .shared
    ) async throws -> NuxieNativeRuntime {
        if let sharedRenderer {
            let (lane, state) = try await sharedRenderer.runOnActiveLane { lane in
                let state = try NuxieNativeRuntimeState(
                    sharedRenderer: sharedRenderer,
                    sharedLane: lane,
                    emptyWidth: width,
                    emptyHeight: height,
                    assets: assets,
                    artboard: .index(artboardIndex),
                    selection: player,
                    pixelWidth: pixelWidth,
                    pixelHeight: pixelHeight
                )
                return (lane, state)
            }
            return NuxieNativeRuntime(
                executor: lane.executor,
                state: state,
                sharedRenderer: sharedRenderer,
                sharedLane: lane
            )
        }
        let executor = NuxPinnedThreadExecutor()
        do {
            let state = try await executor.call {
                try NuxieNativeRuntimeState(
                    executor: executor,
                    emptyWidth: width,
                    emptyHeight: height,
                    assets: assets,
                    artboard: .index(artboardIndex),
                    selection: player,
                    pixelWidth: pixelWidth,
                    pixelHeight: pixelHeight
                )
            }
            return NuxieNativeRuntime(executor: executor, state: state)
        } catch {
            try? await executor.shutdown()
            throw error
        }
    }

    /// The file's artboard at `artboardIndex` (its position among the file's
    /// artboards), opened as [`open(bytes:artboardName:)`] opens one by name.
    package static func open(
        bytes: Data,
        artboardIndex: Int,
        player: NuxieNativePlayerSelection,
        pixelWidth: UInt32,
        pixelHeight: UInt32,
        importMode: NuxieNativeImportMode = .portable
    ) async throws -> NuxieNativeRuntime {
        try await open(bytes: bytes, artboard: .index(artboardIndex), player: player, pixelWidth: pixelWidth,
                       pixelHeight: pixelHeight, bindDefaultViewModel: false, importMode: importMode)
    }

    private static func open(
        bytes: Data,
        artboard: NuxieNativeArtboardChoice,
        player: NuxieNativePlayerSelection,
        pixelWidth: UInt32,
        pixelHeight: UInt32,
        bindDefaultViewModel: Bool,
        importMode: NuxieNativeImportMode
    ) async throws -> NuxieNativeRuntime {
        let executor = NuxPinnedThreadExecutor()
        do {
            let state = try await executor.call {
                try NuxieNativeRuntimeState(
                    executor: executor,
                    bytes: bytes,
                    artboard: artboard,
                    selection: player,
                    pixelWidth: pixelWidth,
                    pixelHeight: pixelHeight,
                    bindDefaultViewModel: bindDefaultViewModel,
                    importMode: importMode
                )
            }
            return NuxieNativeRuntime(executor: executor, state: state)
        } catch {
            try? await executor.shutdown()
            throw error
        }
    }

    deinit {
        guard let state else { return }
        executor.enqueue { try? state.close() }
    }

    package func artboards() async throws -> [NuxieNativeArtboardInfo] {
        let state = try requireState()
        return try await runOnExecutor { try state.file.artboards() }
    }

    /// Copies the live file's registered asset descriptors.
    package func fileAssets() async throws -> [NuxieNativeFileAssetDescriptor] {
        let state = try requireState()
        return try await runOnExecutor { try state.file.assets() }
    }

    /// Registers or replaces a named image asset on this runtime's live file.
    /// Passing empty `bytes` with positive `width` and `height` registers a sized
    /// placeholder; supplying image bytes later hot-swaps the texture in place on
    /// the next step without recreating the player.
    package func registerImage(
        name: String,
        bytes: Data,
        width: Float = 0,
        height: Float = 0
    ) async throws {
        let state = try requireState()
        try await runOnExecutor {
            try state.file.registerImage(name: name, bytes: bytes, width: width, height: height)
        }
    }

    package func viewModelCatalog() async throws -> NuxieNativeViewModelCatalog {
        let state = try requireState()
        return try await runOnExecutor { try state.file.viewModelCatalog() }
    }

    package func playerInfo() async throws -> NuxieNativePlayerInfo {
        let state = try requireState()
        return try await runOnExecutor { try state.player.info() }
    }

    package func metalDevice() async throws -> NuxieNativeMetalDevice {
        let state = try requireState()
        return try await runOnExecutor { try state.renderer.copyDevice() }
    }

    package func stepBegin(incomingScreen: String, stepName: String?) async throws {
        let state = try requireState()
        try await runOnExecutor { try state.player.stepBegin(incomingScreen: incomingScreen, stepName: stepName) }
    }

    package func stepEnd(incomingScreen: String, stepName: String?) async throws {
        let state = try requireState()
        try await runOnExecutor { try state.player.stepEnd(incomingScreen: incomingScreen, stepName: stepName) }
    }

    /// Begin the nameless step whose arriving end is the row of the page's
    /// keyed list mounted by `incomingKey`. The step holds that row until
    /// `stepEndRow(incomingKey:)` ends it.
    package func stepBeginRow(incomingKey: Data) async throws {
        let state = try requireState()
        try await runOnExecutor { try state.player.stepBeginRow(incomingKey: incomingKey) }
    }

    /// End the step `stepBeginRow(incomingKey:)` began on the same key.
    package func stepEndRow(incomingKey: Data) async throws {
        let state = try requireState()
        try await runOnExecutor { try state.player.stepEndRow(incomingKey: incomingKey) }
    }

    /// Begin the step named `stepName` between two rows of the page's keyed
    /// list: the row mounted by `outgoingKey`, which the step leaves, and
    /// the row mounted by `incomingKey`, which it arrives at. What the two
    /// components name with the same `id` flies from one to the other. The
    /// engine refuses a key not yet mounted, one key for both ends, an
    /// unknown step, a sleeping row, a missing flight record, a box that is
    /// empty at take-off, and a step while another is running, each as an
    /// invalid argument. The step holds both rows until
    /// `stepEndBetween(outgoingKey:incomingKey:stepName:)` ends it.
    package func stepBeginBetween(outgoingKey: Data, incomingKey: Data, stepName: String) async throws {
        let state = try requireState()
        try await runOnExecutor {
            try state.player.stepBeginBetween(outgoingKey: outgoingKey, incomingKey: incomingKey, stepName: stepName)
        }
    }

    /// End the step `stepBeginBetween(outgoingKey:incomingKey:stepName:)`
    /// began, named by the same two keys and the same name.
    package func stepEndBetween(outgoingKey: Data, incomingKey: Data, stepName: String) async throws {
        let state = try requireState()
        try await runOnExecutor {
            try state.player.stepEndBetween(outgoingKey: outgoingKey, incomingKey: incomingKey, stepName: stepName)
        }
    }

    /// Put the row of the page's keyed list `list` mounted by `key` to
    /// sleep, or wake it. A sleeping row keeps its playback, state and
    /// place.
    package func setKeyedRowCollapsed(list: String, key: Data, collapsed: Bool) async throws {
        let state = try requireState()
        try await runOnExecutor { try state.player.setKeyedRowCollapsed(list: list, key: key, collapsed: collapsed) }
    }

    package func setRowCollapsed(list: String, index: Int, collapsed: Bool,
                                 rowReference: NuxieNativeViewModelReference? = nil) async throws {
        if let rowReference { try checkRowWrite([rowReference.rawValue]) }
        guard let row = UInt32(exactly: index) else {
            throw NuxieNativeRuntimeError.invalidNativeValue("row index is outside uint32")
        }
        let state = try requireState()
        try await runOnExecutor { try state.player.setRowCollapsed(list: list, index: row, collapsed: collapsed) }
    }

    package func setReduceMotion(_ reduceMotion: Bool) async throws {
        let state = try requireState()
        try await runOnExecutor { try state.player.setReduceMotion(reduceMotion) }
    }

    package func setReduceTransparency(_ reduceTransparency: Bool) async throws {
        let state = try requireState()
        try await runOnExecutor { try state.player.setReduceTransparency(reduceTransparency) }
    }

    /// Discover the schema from the Screen's mapped artboard, never a guessed type name.
    package func defaultSchema(artboardName: String) async throws -> Int {
        let state = try requireState()
        return try await runOnExecutor {
            let artboard = try state.file.makeArtboard(named: artboardName)
            defer { try? artboard.close() }
            let model = try artboard.makeDefaultViewModel()
            defer { try? model.close() }
            let snapshot = try model.snapshot()
            guard let schema = snapshot.instances.first(where: { $0.id == snapshot.rootInstanceID })?.schemaIndex else {
                throw NuxieNativeRuntimeError.missingHandle("artboard default schema")
            }
            return schema
        }
    }

    package func step(
        inputs: [NuxieNativePlayerInput] = [],
        pointers: [NuxieNativePointerEvent] = [],
        focusInputs: [NuxieNativeFocusInput] = [],
        textEdits: [NuxieNativeTextEdit] = [],
        elapsedSeconds: Float,
        correlationID: UInt64 = 0,
        textRunNames: [String] = []
    ) async throws -> NuxieNativePlayerStepResult {
        let state = try requireState()
        return try await runOnExecutor {
            try state.step(
                inputs: inputs,
                pointers: pointers,
                focusInputs: focusInputs,
                textEdits: textEdits,
                elapsedSeconds: elapsedSeconds,
                correlationID: correlationID,
                textRunNames: textRunNames
            )
        }
    }

    /// Freeze event-source values before another session can run on this file's lane.
    package func stepWithSnapshot(
        inputs: [NuxieNativePlayerInput] = [],
        pointers: [NuxieNativePointerEvent] = [],
        focusInputs: [NuxieNativeFocusInput] = [],
        textEdits: [NuxieNativeTextEdit] = [],
        elapsedSeconds: Float,
        correlationID: UInt64 = 0,
        textRunNames: [String] = []
    ) async throws -> (result: NuxieNativePlayerStepResult, snapshot: NuxieNativeViewModelSnapshot?) {
        let state = try requireState()
        return try await runOnExecutor {
            let result = try state.step(inputs: inputs, pointers: pointers, focusInputs: focusInputs,
                textEdits: textEdits, elapsedSeconds: elapsedSeconds, correlationID: correlationID,
                textRunNames: textRunNames)
            // Snapshot failure must not discard effects already committed by the step.
            let snapshot = try? state.viewModel?.snapshot()
            return (result, snapshot)
        }
    }

    /// Set or clear a host-measured intrinsic natural size in points for a `LayoutBox`
    /// island. Takes effect on the next `step`.
    package func setIslandNaturalSize(_ object: NuxieNativeSceneObject, size: CGSize?) async throws {
        let state = try requireState()
        try await runOnExecutor { try state.steppedPlayer.setIslandNaturalSize(object, size: size) }
    }

    /// Read step-named UTF-16 editing and composition state for `object` from the last step.
    package func textInputState(for object: NuxieNativeSceneObject) async throws -> NuxieNativeTextInputState {
        let state = try requireState()
        return try await runOnExecutor { try state.steppedPlayer.textInputState(for: object) }
    }

    /// Read the world-space caret rectangle at `utf16Offset` inside `object` from the last step.
    package func textInputCaretRect(
        for object: NuxieNativeSceneObject,
        utf16Offset: UInt32
    ) async throws -> NuxieNativeTextInputRect {
        let state = try requireState()
        return try await runOnExecutor {
            try state.steppedPlayer.textInputCaretRect(for: object, utf16Offset: utf16Offset)
        }
    }

    /// Read world-space selection rectangles for UTF-16 range `[start, end)` inside `object`
    /// from the last step.
    package func textInputSelectionRects(
        for object: NuxieNativeSceneObject,
        start: UInt32,
        end: UInt32
    ) async throws -> [NuxieNativeTextInputRect] {
        let state = try requireState()
        return try await runOnExecutor {
            try state.steppedPlayer.textInputSelectionRects(for: object, start: start, end: end)
        }
    }

    /// Hit-test a world-space point inside `object` from the last step to the closest UTF-16 offset.
    package func textInputOffset(
        for object: NuxieNativeSceneObject,
        at point: CGPoint
    ) async throws -> UInt32 {
        let state = try requireState()
        return try await runOnExecutor {
            try state.steppedPlayer.textInputOffset(for: object, at: point)
        }
    }

    /// Synchronous variant of `textInputCaretRect` for UIKit `UITextInput` callbacks.
    package nonisolated func textInputCaretRectSync(
        for object: NuxieNativeSceneObject,
        utf16Offset: UInt32
    ) -> NuxieNativeTextInputRect? {
        guard !isExecutorQuarantined, let state = syncStateRef.get() else { return nil }
        return try? executor.callSync {
            try state.steppedPlayer.textInputCaretRect(for: object, utf16Offset: utf16Offset)
        }
    }

    /// Synchronous variant of `textInputSelectionRects` for UIKit `UITextInput` callbacks.
    package nonisolated func textInputSelectionRectsSync(
        for object: NuxieNativeSceneObject,
        start: UInt32,
        end: UInt32
    ) -> [NuxieNativeTextInputRect]? {
        guard !isExecutorQuarantined, let state = syncStateRef.get() else { return nil }
        return try? executor.callSync {
            try state.steppedPlayer.textInputSelectionRects(for: object, start: start, end: end)
        }
    }

    /// Synchronous variant of `textInputOffset` for UIKit `UITextInput` callbacks.
    package nonisolated func textInputOffsetSync(
        for object: NuxieNativeSceneObject,
        at point: CGPoint
    ) -> UInt32? {
        guard !isExecutorQuarantined, let state = syncStateRef.get() else { return nil }
        return try? executor.callSync {
            try state.steppedPlayer.textInputOffset(for: object, at: point)
        }
    }

    /// Each box's island frame from the last step, in order, with the clips
    /// it draws under, outermost first. The clips pass through one buffer
    /// this player reuses: it grows to the largest total a read has needed,
    /// and nothing in it is read after the call that wrote it.
    package func islandFrames(_ boxes: [NuxieNativeSceneObject]) async throws -> [NuxieNativeIslandFrame] {
        let state = try requireState()
        return try await runOnExecutor { try state.steppedPlayer.islandFrames(boxes) }
    }

    /// Each field's look from the last step, in order.
    package func textFields(_ fields: [NuxieNativeTextFieldObjects]) async throws -> [NuxieNativeTextFieldLook] {
        let state = try requireState()
        return try await runOnExecutor { try state.steppedPlayer.textFields(fields) }
    }

    /// The words `object` holds in the last step: a field's text or a
    /// text's. A password's text is copied too, so never log it.
    package func sceneText(_ object: NuxieNativeSceneObject) async throws -> String {
        let state = try requireState()
        return try await runOnExecutor { try state.steppedPlayer.sceneText(object) }
    }

    package func snapshot() async throws -> NuxieNativeViewModelSnapshot {
        let state = try requireState()
        guard let viewModel = state.viewModel else {
            throw NuxieNativeRuntimeError.missingHandle("view model")
        }
        return try await runOnExecutor { try viewModel.snapshot() }
    }

    package func snapshot(_ reference: NuxieNativeViewModelReference) async throws -> NuxieNativeViewModelSnapshot {
        if let retained = removedRowSnapshots[reference.rawValue] { return retained }
        let state = try requireState()
        return try await runOnExecutor { try state.snapshot(reference) }
    }

    package func rootViewModelReference() async throws -> NuxieNativeViewModelReference {
        let state = try requireState()
        return try await runOnExecutor { try state.rootViewModelReference() }
    }

    /// Bind a file-authored global. Platform presentation values belong to one session;
    /// authored shared values retain the default file scope.
    package func bindGlobalViewModel(named name: String, sharingAcrossSessions: Bool = true) async throws -> NuxieNativeViewModelReference? {
        let state = try requireState()
        return try await runOnExecutor { try state.bindGlobalViewModel(named: name, sharingAcrossSessions: sharingAcrossSessions) }
    }

    /// Bind a file-authored global to its authored instance named `instanceName`, or to the
    /// schema default when no instance has that name. Each choice keeps one instance for this
    /// session, so switching back restores the same values without creating another.
    /// Returns nil when the file declares no such global.
    package func bindGlobalViewModel(named name: String,
        authoredInstanceNamed instanceName: String) async throws -> NuxieNativeViewModelReference? {
        let state = try requireState()
        return try await runOnExecutor {
            try state.bindGlobalViewModel(named: name, authoredInstanceNamed: instanceName)
        }
    }

    package func makeViewModel(
        schemaIndex: Int,
        authoredInstanceIndex: Int? = nil
    ) async throws -> NuxieNativeViewModelReference {
        let state = try requireState()
        return try await runOnExecutor {
            try state.makeViewModel(
                schemaIndex: schemaIndex,
                authoredInstanceIndex: authoredInstanceIndex
            )
        }
    }

    /// Retain a native list child without recreating its authored state.
    package func acquireListItem(owner: NuxieNativeViewModelReference, path: String,
        index: Int, expectedIdentity: UInt64) async throws -> NuxieNativeViewModelReference {
        let state = try requireState()
        let executor = self.executor
        return try await runOnExecutor {
            try state.acquireListItem(owner: owner, path: path, index: index,
                expectedIdentity: expectedIdentity, executor: executor)
        }
    }

    /// Releases retained detached instances that a higher-level atomic plan
    /// abandoned before attaching them to the runtime graph.
    package func releaseViewModels(
        _ references: [NuxieNativeViewModelReference]
    ) async throws {
        let state = try requireState()
        try await runOnExecutor { try state.releaseViewModels(references) }
    }

    package func mutateViewModel(
        _ mutations: [NuxieNativeViewModelMutation],
        correlationID: UInt64 = 0
    ) async throws -> NuxieNativeViewModelMutationResult {
        try checkRowWrite(mutations.flatMap(\.rowWriteIdentities))
        let state = try requireState()
        return try await runOnExecutor {
            try state.mutateViewModel(mutations, correlationID: correlationID)
        }
    }

    /// Execution-only access to a non-rendering value in the captured field occurrence.
    package func readFieldString(captureID: UUID, nodeID: UInt32, name: String) async throws -> Data {
        let state = try requireState()
        return try await runOnExecutor { try state.readFieldString(captureID: captureID, nodeID: nodeID, name: name) }
    }

    package func fieldViewModelInstance(captureID: UUID, nodeID: UInt32, name: String) async throws -> UInt64? {
        let state = try requireState()
        let executor = self.executor
        return try await runOnExecutor {
            try state.fieldViewModelInstance(captureID: captureID, nodeID: nodeID, name: name, executor: executor)
        }
    }

    package func fieldOwnerSnapshot(_ identity: UInt64) async throws -> NuxieNativeViewModelSnapshot {
        if let retained = removedRowSnapshots[identity] { return retained }
        let state = try requireState()
        return try await runOnExecutor { try state.fieldOwner(identity).snapshot() }
    }

    package func mutateFieldOwner(_ identity: UInt64, mutations: [NuxieNativeViewModelMutation]) async throws -> NuxieNativeViewModelMutationResult {
        try checkRowWrite([identity] + mutations.flatMap(\.rowWriteIdentities))
        let state = try requireState()
        return try await runOnExecutor {
            let handle = try state.fieldOwner(identity)
            return try NuxieNativeViewModelHandle.mutate(mutations, correlationID: 0) { reference in
                guard reference.rawValue == identity else {
                    throw NuxieNativeRuntimeError.invalidNativeValue("Input mutation targets a different owner")
                }
                return handle
            }
        }
    }

    package func readFieldGeometry(captureID: UUID, nodeID: UInt32, name: String) async throws
        -> NuxieNativeTextInputGeometry
    {
        let state = try requireState()
        return try await runOnExecutor {
            try state.readFieldGeometry(captureID: captureID, nodeID: nodeID, name: name)
        }
    }

    package func setFieldContentOffset(captureID: UUID, nodeID: UInt32, name: String, x: Float, y: Float) async throws {
        if let owner = try await fieldViewModelInstance(captureID: captureID, nodeID: nodeID, name: name) {
            try checkRowWrite([owner])
        }
        let state = try requireState()
        try await runOnExecutor {
            try state.setFieldContentOffset(captureID: captureID, nodeID: nodeID, name: name, x: x, y: y)
        }
    }

    package func setNumber(
        _ value: Float,
        path: String,
        correlationID: UInt64 = 0
    ) async throws -> NuxieNativeViewModelMutationResult {
        let state = try requireState()
        guard let viewModel = state.viewModel else {
            throw NuxieNativeRuntimeError.missingHandle("view model")
        }
        return try await runOnExecutor {
            try viewModel.setNumber(value, path: path, correlationID: correlationID)
        }
    }

    package func setLayoutSize(width: Float, height: Float) async throws {
        let state = try requireState()
        try await runOnExecutor {
            try requireOK(nux_player_layout_size_set(try state.player.require(), width, height),
                operation: "set player layout size")
        }
    }

    package func layoutSize() async throws -> CGSize {
        let state = try requireState()
        return try await runOnExecutor {
            var size = NuxPlayerLayoutSize()
            size.struct_size = UInt32(MemoryLayout<NuxPlayerLayoutSize>.size)
            try requireOK(nux_player_layout_size(try state.player.require(), &size),
                operation: "read player layout size")
            return CGSize(width: CGFloat(size.width), height: CGFloat(size.height))
        }
    }

    /// The height, in points, the top expanded Screen's content takes at
    /// the player's layout width, after a step. Reads only: it advances
    /// nothing and changes nothing drawn. The engine answers it for a page;
    /// for any other artboard the call fails.
    package func contentHeight() async throws -> CGFloat {
        let state = try requireState()
        return try await runOnExecutor {
            var height: Float = 0
            try requireOK(nux_player_content_height(try state.player.require(), &height),
                operation: "read player content height")
            return CGFloat(height)
        }
    }

    package func resize(pixelWidth: UInt32, pixelHeight: UInt32) async throws
        -> NuxieNativeRendererOutcome
    {
        let state = try requireState()
        return try await runOnExecutor {
            try state.resize(pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        }
    }

    package func render(
        layoutScaleFactor: Float,
        drawable: NuxieNativeDrawableState,
        clearColor: UInt32 = 0,
        readback: NuxieNativeFrameReadback? = nil,
        completion: (@Sendable () -> Void)? = nil
    ) async throws -> NuxieNativeRendererOutcome {
        try await renderFrame(layoutScaleFactor: layoutScaleFactor, drawable: drawable,
            clearColor: clearColor, readback: readback, completion: completion).outcome
    }

    /// The shared file's writes cannot invalidate the frame between presentation and capture.
    ///
    /// `islands` are the boxes a host places platform views over; a capture
    /// names the node each one owns ([`NuxieNativeSemanticCapture.islandNodes`]).
    package func renderFrame(
        layoutScaleFactor: Float,
        drawable: NuxieNativeDrawableState,
        clearColor: UInt32 = 0,
        readback: NuxieNativeFrameReadback? = nil,
        capturesSemantics: Bool = false,
        nativeInputs: [String] = [],
        islands: [NuxieNativeSceneObject] = [],
        completion: (@Sendable () -> Void)? = nil
    ) async throws -> (outcome: NuxieNativeRendererOutcome, semantics: NuxieNativeSemanticCapture?) {
        let state: NuxieNativeRuntimeState
        do {
            state = try requireState()
        } catch {
            // Once presentation creates a frame token, the renderer boundary
            // owns consuming it on every path. Calls that reach C transfer the
            // callback pair to the ABI; this preflight failure is the only path
            // that remains Swift-owned.
            completion?()
            throw error
        }
        final class LockedBool: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func get() -> Bool { lock.withLock { value } }
            func set(_ newValue: Bool) { lock.withLock { value = newValue } }
        }
        let executor = self.executor
        let transferredCompletion = LockedBool()
        do {
            return try await runOnExecutor {
                do { try state.prepareRenderer() } catch {
                    transferredCompletion.set(true)
                    completion?()
                    throw error
                }
                transferredCompletion.set(true)
                let outcome = try state.renderer.render(
                    player: state.player,
                    layoutScaleFactor: layoutScaleFactor,
                    drawable: drawable,
                    clearColor: clearColor,
                    readback: readback,
                    completion: completion
                )
                if outcome.health != .healthy {
                    state.didObserveUnhealthyRenderer()
                }
                let semantics = capturesSemantics && outcome.disposition == .presented
                    ? try state.captureSemantics(executor: executor, textRuns: [], nativeInputs: nativeInputs,
                        islands: islands) : nil
                return (outcome, semantics)
            }
        } catch {
            if !transferredCompletion.get() {
                completion?()
            }
            throw error
        }
    }

    /// Set the player's driver, replacing and releasing any earlier one. The
    /// engine copies the table; from the next step on, each step asks the
    /// driver for its writes and settles them before it returns, so the frame
    /// drawn after it already shows them.
    package func setDriver(_ driver: NuxieNativePlayerDriver) async throws {
        let state = try requireState()
        try await runOnExecutor { try state.player.setDriver(driver) }
    }

    package func enableSemantics() async throws {
        let state = try requireState()
        try await runOnExecutor {
            try requireOK(nux_player_enable_semantics(try state.player.require()), operation: "enable semantics")
        }
    }

    /// Whether the player has been told its pointers' times are real
    /// ([`trustPointerTimes`]).
    package private(set) var trustsPointerTimes = false

    /// From now on, for the player's life, a `scroll` times a drag by the
    /// `timestamp` its down, move and up pointers carry, not by the step
    /// that delivers them. Ask it only when every pointer this player will
    /// be stepped with carries a real time, in seconds, on one clock: two
    /// moves stepped together then keep the spacing their times give. Until
    /// it is asked, a `scroll` times a drag by its steps. There is no way
    /// back, and asking again does nothing. A static player, or one that
    /// plays a linear animation, refuses it.
    package func trustPointerTimes() async throws {
        guard !trustsPointerTimes else { return }
        let state = try requireState()
        try await runOnExecutor {
            try requireOK(nux_player_trust_pointer_times(try state.player.require()), operation: "trust pointer times")
        }
        trustsPointerTimes = true
    }

    package func captureSemantics(textRuns: [String] = [], nativeInputs: [String] = [],
                                  islands: [NuxieNativeSceneObject] = []) async throws -> NuxieNativeSemanticCapture {
        let state = try requireState()
        let executor = self.executor
        return try await runOnExecutor {
            try state.captureSemantics(executor: executor, textRuns: textRuns, nativeInputs: nativeInputs,
                islands: islands)
        }
    }

    /// Synchronous variant of `captureSemantics` for main-thread UIKit
    /// accessibility queries when per-frame semantic capture is gated off.
    /// Returns `.immediate` if the pinned thread responds within `timeout`,
    /// `.pending` reusing that same submitted capture if the thread is busy, or
    /// `nil` if the runtime is closed or quarantined.
    package nonisolated func captureSemanticsSyncOrAsync(
        textRuns: [String] = [],
        nativeInputs: [String] = [],
        islands: [NuxieNativeSceneObject] = [],
        timeout: TimeInterval = 0.05
    ) -> NuxPinnedThreadExecutor.SyncOrAsyncResult<NuxieNativeSemanticCapture>? {
        guard !isExecutorQuarantined, let state = syncStateRef.get() else { return nil }
        let executor = self.executor
        let operation: @Sendable () throws -> NuxieNativeSemanticCapture = {
            try state.captureSemantics(
                executor: executor,
                textRuns: textRuns,
                nativeInputs: nativeInputs,
                islands: islands
            )
        }
        if let sharedLane {
            return try? sharedLane.callSyncOrAsync(timeout: timeout, operation)
        }
        return try? executor.callSyncOrAsync(timeout: timeout, operation)
    }

    /// Convenience synchronous-only variant returning `nil` on timeout.
    package nonisolated func captureSemanticsSync(
        textRuns: [String] = [],
        nativeInputs: [String] = [],
        islands: [NuxieNativeSceneObject] = [],
        timeout: TimeInterval = 0.05
    ) -> NuxieNativeSemanticCapture? {
        guard case .immediate(let capture)? = captureSemanticsSyncOrAsync(
            textRuns: textRuns,
            nativeInputs: nativeInputs,
            islands: islands,
            timeout: timeout
        ) else {
            return nil
        }
        return capture
    }

    package func queueSemanticAction(
        captureID: UUID,
        nodeID: UInt32,
        action: NuxieNativeSemanticAction
    ) async throws {
        let state = try requireState()
        try await runOnExecutor { try state.queueSemanticAction(captureID: captureID, nodeID: nodeID, action: action) }
    }

    package func retireSemanticCapture() async throws {
        let state = try requireState()
        try await runOnExecutor { try state.retireSemanticCapture() }
    }

    /// Bring node `nodeID` of capture `captureID` into view: every scroller
    /// above it moves by the least that shows it, animated where it
    /// animates. Whether any moved; a move retires the capture, as the
    /// runtime makes it stale, and no move leaves it standing. Reveal again
    /// only once a step reports itself settled
    /// ([`NuxieNativePlayerStepResult.settled`]): a reveal while one
    /// settles overshoots.
    package func revealSemanticNode(captureID: UUID, nodeID: UInt32) async throws -> Bool {
        let state = try requireState()
        return try await runOnExecutor { try state.revealSemanticNode(captureID: captureID, nodeID: nodeID) }
    }

    /// Move scroll region `region` of capture `captureID` by `dx`, `dy`
    /// points, a scroll wheel's sense: a negative `dy` shows what is below.
    /// It starts from where the content is going and stops at the region's
    /// ends. Whether it moved, false at an end; a move retires the capture,
    /// and no move leaves it standing.
    package func scrollRegion(captureID: UUID, region: Int, dx: Float, dy: Float) async throws -> Bool {
        let state = try requireState()
        return try await runOnExecutor {
            try state.scrollRegion(captureID: captureID, region: region, dx: dx, dy: dy)
        }
    }

    package func executorThreadIdentity() async throws -> UInt64 {
        _ = try requireState()
        return try await runOnExecutor {
            UInt64(pthread_mach_thread_np(pthread_self()))
        }
    }

    package func close() async throws {
        removedRowSnapshots.removeAll()
        syncStateRef.clear()
        guard let state else { return }
        self.state = nil
        if isExecutorQuarantined {
            // The shared executor lane was quarantined after a step timeout and
            // may still be blocked. Enqueue teardown on the original pinned
            // thread and return immediately so sibling edges never deadlock.
            executor.enqueue { try? state.close() }
            return
        }
        if ownsExecutor {
            try await executor.callThenShutdown { try state.close() }
        } else if let sharedLane {
            do {
                try await sharedLane.call { try state.close() }
            } catch is NuxieNativeSharedRenderer.LaneQuarantinedError {
                // Quarantined while close was queued: leave teardown queued on
                // the original pinned thread without blocking the caller.
                executor.enqueue { try? state.close() }
            }
        } else {
            try await executor.call { try state.close() }
        }
    }

    private func requireState() throws -> NuxieNativeRuntimeState {
        guard let state else { throw NuxieNativeRuntimeError.closed }
        return state
    }

    /// Runs a state-bound operation on this runtime's pinned thread. When this
    /// runtime shares a `NuxieNativeSharedRenderer` lane, uses quarantine-aware
    /// submission so a wedged sibling cannot strand queued callers indefinitely.
    fileprivate func runOnExecutor<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        if let sharedLane {
            do {
                return try await sharedLane.call(operation)
            } catch is NuxieNativeSharedRenderer.LaneQuarantinedError {
                throw NuxieNativeRuntimeError.closed
            }
        }
        return try await executor.call(operation)
    }
}

private final class NuxieNativeOwnedHandle: @unchecked Sendable {
    typealias Free = (OpaquePointer?) -> UInt32

    private final class FreeOperation: @unchecked Sendable {
        let call: Free

        init(_ call: @escaping Free) {
            self.call = call
        }
    }

    private let executor: NuxPinnedThreadExecutor
    private let name: String
    private let free: FreeOperation
    private var handle: OpaquePointer?

    init(
        _ handle: OpaquePointer,
        name: String,
        executor: NuxPinnedThreadExecutor,
        free: @escaping Free
    ) {
        self.handle = handle
        self.name = name
        self.executor = executor
        self.free = FreeOperation(free)
    }

    deinit {
        guard let handle else { return }
        let address = UInt(bitPattern: handle)
        let free = self.free
        executor.enqueue { _ = free.call(OpaquePointer(bitPattern: address)) }
    }

    func require() throws -> OpaquePointer {
        guard let handle else { throw NuxieNativeRuntimeError.missingHandle(name) }
        return handle
    }

    func close() throws {
        guard let handle else { return }
        let status = free.call(handle)
        if status == NUX_STATUS_OK.rawValue {
            self.handle = nil
            return
        }
        // The portable ABI consumes a registered handle once destruction
        // begins, even when a destructor panic is contained as RUNTIME_ERROR.
        // Other failures happen before destruction and leave ownership with Swift.
        if status == NUX_STATUS_RUNTIME_ERROR.rawValue {
            self.handle = nil
        }
        throw nativeFailure(status: status, operation: "free \(name)")
    }
}

/// The artboard a runtime opens: by its name, or by its position among the
/// file's artboards.
private enum NuxieNativeArtboardChoice: Sendable {
    case named(String)
    case index(Int)
}

private final class NuxieNativeRuntimeState: @unchecked Sendable {
    private struct FieldOwnerKey: Hashable {
        let nodeID: UInt32
        let name: String
    }
    private var fieldOwners: [FieldOwnerKey: NuxieNativeViewModelHandle] = [:]
    let file: NuxieNativeFileHandle
    let artboard: NuxieNativeArtboardHandle
    let players: [NuxieNativePlayerHandle]
    var player: NuxieNativePlayerHandle { players[0] }
    /// The player that stepped last, whose step result matches what is
    /// drawn: a composite's auxiliary when it stepped, since its step moves
    /// the shared artboard past the primary's result. The island, look and
    /// text reads go to it.
    var steppedPlayer: NuxieNativePlayerHandle { players[steppedPlayerIndex] }
    private var steppedPlayerIndex = 0
    let viewModel: NuxieNativeViewModelHandle?
    let renderer: NuxieNativeRendererHandle
    private let sharedContext: NuxieNativeFileContext?
    private let sharedRenderer: NuxieNativeSharedRenderer?
    private let sharedLane: NuxieNativeSharedRenderer.Lane?
    private var pixelWidth: UInt32
    private var pixelHeight: UInt32
    private var retainedViewModels: [UInt64: NuxieNativeViewModelHandle] = [:]
    private var globalViewModels: [String: NuxieNativeViewModelReference] = [:]
    /// One retained instance per authored global choice, kept until the session closes.
    private var authoredGlobalViewModels: [NuxieNativeAuthoredGlobalSelection: NuxieNativeViewModelReference] = [:]
    private let focusPlayerIndex: Int?
    private var auxiliaryPlayersNeedInitialStep = true
    private var semanticCapture: (id: UUID, handle: NuxieNativeOwnedHandle,
        fields: [String: NuxieNativeSemanticNode], tree: NuxieNativeSemanticTree,
        nativeInputIDs: [String: [UInt32]])?
    private var isClosed = false

    init(
        executor: NuxPinnedThreadExecutor,
        bytes: Data,
        artboard artboardChoice: NuxieNativeArtboardChoice,
        selection: NuxieNativePlayerSelection,
        pixelWidth: UInt32,
        pixelHeight: UInt32,
        bindDefaultViewModel: Bool,
        importMode: NuxieNativeImportMode,
        valuePolicy: NuxieNativeValuePolicy = .empty,
        clearingDefaultList: String? = nil
    ) throws {
        sharedContext = nil
        sharedRenderer = nil
        sharedLane = nil
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        let renderer = try NuxieNativeRendererHandle(
            executor: executor,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        )
        let file: NuxieNativeFileHandle
        do {
            file = try NuxieNativeFileHandle(
                executor: executor,
                renderer: renderer,
                bytes: bytes,
                importMode: importMode,
                valuePolicy: valuePolicy
            )
        } catch {
            try? renderer.close()
            throw error
        }
        let artboard: NuxieNativeArtboardHandle
        do {
            switch artboardChoice {
            case .named(let name): artboard = try file.makeArtboard(named: name)
            case .index(let index): artboard = try file.makeArtboard(at: index)
            }
        } catch {
            try? file.close()
            try? renderer.close()
            throw error
        }
        var viewModel: NuxieNativeViewModelHandle?
        do {
            if bindDefaultViewModel {
                let defaultViewModel = try artboard.makeDefaultViewModel()
                viewModel = defaultViewModel
                // Apply the caller's initial-list policy before binding or creating players.
                if let path = clearingDefaultList {
                    let reference = try defaultViewModel.reference()
                    _ = try NuxieNativeViewModelHandle.mutate([.listClear(instance: reference, path: path)],
                        correlationID: 0, resolve: { _ in defaultViewModel })
                }
                try artboard.bind(viewModel: defaultViewModel)
            }
            let players = try Self.makePlayers(artboard: artboard, selection: selection)
            self.file = file
            self.artboard = artboard
            self.players = players
            self.focusPlayerIndex = try players.firstIndex { try $0.info().kind == .stateMachine }
            self.viewModel = viewModel
            self.renderer = renderer
        } catch {
            try? viewModel?.close()
            try? artboard.close()
            try? file.close()
            try? renderer.close()
            throw error
        }
    }

    init(
        executor: NuxPinnedThreadExecutor,
        emptyWidth: Float,
        emptyHeight: Float,
        assets: [NuxieNativeRuntime.EmptySurfaceAsset],
        artboard artboardChoice: NuxieNativeArtboardChoice,
        selection: NuxieNativePlayerSelection,
        pixelWidth: UInt32,
        pixelHeight: UInt32
    ) throws {
        sharedContext = nil
        sharedRenderer = nil
        sharedLane = nil
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        let renderer = try NuxieNativeRendererHandle(
            executor: executor,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        )
        let file: NuxieNativeFileHandle
        do {
            file = try NuxieNativeFileHandle(
                executor: executor,
                renderer: renderer,
                emptyWidth: emptyWidth,
                emptyHeight: emptyHeight,
                assets: assets
            )
        } catch {
            try? renderer.close()
            throw error
        }
        let artboard: NuxieNativeArtboardHandle
        do {
            switch artboardChoice {
            case .named(let name): artboard = try file.makeArtboard(named: name)
            case .index(let index): artboard = try file.makeArtboard(at: index)
            }
        } catch {
            try? file.close()
            try? renderer.close()
            throw error
        }
        do {
            let players = try Self.makePlayers(artboard: artboard, selection: selection)
            self.file = file
            self.artboard = artboard
            self.players = players
            self.focusPlayerIndex = try players.firstIndex { try $0.info().kind == .stateMachine }
            self.viewModel = nil
            self.renderer = renderer
        } catch {
            try? artboard.close()
            try? file.close()
            try? renderer.close()
            throw error
        }
    }

    init(
        sharedRenderer: NuxieNativeSharedRenderer,
        sharedLane: NuxieNativeSharedRenderer.Lane,
        emptyWidth: Float,
        emptyHeight: Float,
        assets: [NuxieNativeRuntime.EmptySurfaceAsset],
        artboard artboardChoice: NuxieNativeArtboardChoice,
        selection: NuxieNativePlayerSelection,
        pixelWidth: UInt32,
        pixelHeight: UInt32
    ) throws {
        self.sharedContext = nil
        self.sharedRenderer = sharedRenderer
        self.sharedLane = sharedLane
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        let executor = sharedLane.executor
        let renderer = try sharedRenderer.ensureRendererOnExecutor(
            in: sharedLane,
            initialPixelWidth: pixelWidth,
            initialPixelHeight: pixelHeight
        )
        let file = try NuxieNativeFileHandle(
            executor: executor,
            renderer: renderer,
            emptyWidth: emptyWidth,
            emptyHeight: emptyHeight,
            assets: assets
        )
        let artboard: NuxieNativeArtboardHandle
        do {
            switch artboardChoice {
            case .named(let name): artboard = try file.makeArtboard(named: name)
            case .index(let index): artboard = try file.makeArtboard(at: index)
            }
        } catch {
            try? file.close()
            throw error
        }
        do {
            let players = try Self.makePlayers(artboard: artboard, selection: selection)
            self.file = file
            self.artboard = artboard
            self.players = players
            self.focusPlayerIndex = try players.firstIndex { try $0.info().kind == .stateMachine }
            self.viewModel = nil
            self.renderer = renderer
        } catch {
            try? artboard.close()
            try? file.close()
            throw error
        }
    }

    init(context: NuxieNativeFileContext, artboardName: String,
        selection: NuxieNativePlayerSelection, pixelWidth: UInt32, pixelHeight: UInt32,
        bindDefaultViewModel: Bool, clearingDefaultList: String? = nil) throws {
        self.sharedContext = context
        self.sharedRenderer = nil
        self.sharedLane = nil
        self.file = context.file
        self.renderer = context.renderer
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        let artboard = try context.file.makeArtboard(named: artboardName)
        var root: NuxieNativeViewModelHandle?
        do {
            if bindDefaultViewModel {
                let model = try artboard.makeDefaultViewModel()
                root = model
                if let path = clearingDefaultList {
                    let reference = try model.reference()
                    _ = try NuxieNativeViewModelHandle.mutate([.listClear(instance: reference, path: path)],
                        correlationID: 0, resolve: { _ in model })
                }
                try artboard.bind(viewModel: model)
            }
            let players = try Self.makePlayers(artboard: artboard, selection: selection)
            self.players = players
            self.focusPlayerIndex = try players.firstIndex { try $0.info().kind == .stateMachine }
            self.artboard = artboard
            self.viewModel = root
        } catch {
            try? root?.close()
            try? artboard.close()
            throw error
        }
    }

    func resize(pixelWidth: UInt32, pixelHeight: UInt32) throws -> NuxieNativeRendererOutcome {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        if let sharedContext { return try sharedContext.resize(pixelWidth: pixelWidth, pixelHeight: pixelHeight) }
        if let sharedRenderer, let sharedLane {
            return try sharedRenderer.resizeOnExecutor(
                in: sharedLane,
                for: renderer,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight
            )
        }
        return try renderer.resize(pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }

    func prepareRenderer() throws {
        if let sharedContext {
            try sharedContext.prepareRenderer(pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        } else if let sharedRenderer, let sharedLane {
            try sharedRenderer.prepareRendererOnExecutor(
                in: sharedLane,
                for: renderer,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight
            )
        }
    }

    func didObserveUnhealthyRenderer() {
        if let sharedRenderer, let sharedLane {
            sharedRenderer.invalidateOnExecutor(in: sharedLane, matching: renderer)
        }
    }

    func close() throws {
        guard !isClosed else { return }
        var firstError: Error?
        for viewModel in retainedViewModels.values {
            do { try viewModel.close() } catch { firstError = firstError ?? error }
        }
        retainedViewModels.removeAll()
        authoredGlobalViewModels.removeAll()
        for owner in fieldOwners.values {
            do { try owner.close() } catch { firstError = firstError ?? error }
        }
        fieldOwners.removeAll()
        // The renderer owns the factory domain used at import. Every bound
        // descendant, including the file itself, must be gone before it.
        var operations: [() throws -> Void] = [{ try self.retireSemanticCapture() }]
        operations.append(contentsOf: players.reversed().map { player in
            { try player.close() }
        })
        operations.append(contentsOf: [
            { try self.viewModel?.close() },
            { try self.artboard.close() },
        ])
        if sharedContext == nil {
            operations.append({ try self.file.close() })
            if sharedRenderer == nil {
                operations.append({ try self.renderer.close() })
            }
        }
        for operation in operations {
            do { try operation() } catch { firstError = firstError ?? error }
        }
        isClosed = true
        if let firstError { throw firstError }
    }

    func step(
        inputs: [NuxieNativePlayerInput],
        pointers: [NuxieNativePointerEvent],
        focusInputs: [NuxieNativeFocusInput] = [],
        textEdits: [NuxieNativeTextEdit] = [],
        elapsedSeconds: Float,
        correlationID: UInt64,
        textRunNames: [String] = []
    ) throws -> NuxieNativePlayerStepResult {
        var keepGoing = false
        var settled = true
        var focusResults: [Bool] = []
        var focusState: NuxieNativeFocusState?
        var pointerHits = Array(repeating: NuxieNativePointerHit.none, count: pointers.count)
        var takenPointers: [Int32] = []
        var swipes: [NuxieNativeSwipe] = []
        var presentationDrags: [NuxieNativePresentationDrag] = []
        var stateChanges: [(layerIndex: Int, coreType: UInt32, globalID: UInt32?)] = []
        var events: [NuxieNativeEvent] = []
        var presses: [NuxieNativePress] = []
        var hostCommands: [NuxieNativeHostCommand] = []
        var viewModelChanges: [NuxieNativeViewModelChange] = []
        var textGeometry = NuxieNativeTextGeometryCapture.notRequested
        let stepsAuxiliary = auxiliaryPlayersNeedInitialStep || !inputs.isEmpty || !pointers.isEmpty
            || !focusInputs.isEmpty || !textEdits.isEmpty
        let finalPlayerIndex = stepsAuxiliary ? players.count - 1 : 0

        for (index, player) in players.enumerated() {
            let isAuxiliary = index > 0
            if isAuxiliary,
               !auxiliaryPlayersNeedInitialStep,
               inputs.isEmpty,
               pointers.isEmpty,
               focusInputs.isEmpty,
               textEdits.isEmpty {
                continue
            }
            let result = try player.step(
                // Composite selection adds a generated interaction machine
                // beside the authored/default scene. Named interaction inputs
                // belong to that auxiliary machine; broadcasting them makes
                // the primary reject names it does not declare before the
                // intended owner can receive them.
                inputs: nuxieNativeInputs(
                    inputs,
                    forPlayerAt: index,
                    playerCount: players.count
                ),
                pointers: pointers,
                focusInputs: index == focusPlayerIndex ? focusInputs : [],
                textEdits: index == 0 ? textEdits : [],
                elapsedSeconds: isAuxiliary ? 0 : elapsedSeconds,
                correlationID: correlationID,
                textRunNames: index == finalPlayerIndex ? textRunNames : []
            )
            if index == focusPlayerIndex { focusResults = result.focusResults }
            if index == finalPlayerIndex { textGeometry = result.textGeometry }
            keepGoing = keepGoing || result.keepGoing
            settled = settled && result.settled
            for (index, hit) in result.pointerHits.enumerated() where index < pointerHits.count {
                if hit.precedence > pointerHits[index].precedence {
                    pointerHits[index] = hit
                }
            }
            // Every player hears the same pointers, so a pointer a scroll
            // took in any of them is taken, and listed once.
            for pointer in result.takenPointers where !takenPointers.contains(pointer) {
                takenPointers.append(pointer)
            }
            swipes.append(contentsOf: result.swipes)
            presentationDrags.append(contentsOf: result.presentationDrags)
            stateChanges.append(contentsOf: result.stateChanges)
            events.append(contentsOf: result.events)
            presses.append(contentsOf: result.presses)
            hostCommands.append(contentsOf: result.hostCommands)
            viewModelChanges.append(contentsOf: result.viewModelChanges)
        }
        auxiliaryPlayersNeedInitialStep = false
        steppedPlayerIndex = finalPlayerIndex
        if let focusPlayerIndex {
            focusState = try players[focusPlayerIndex].focusState()
        }

        return NuxieNativePlayerStepResult(
            keepGoing: keepGoing,
            settled: settled,
            pointerHits: pointerHits,
            stateChanges: stateChanges,
            events: events,
            presses: presses,
            hostCommands: hostCommands,
            viewModelChanges: viewModelChanges,
            textGeometry: textGeometry,
            focusResults: focusResults,
            focusState: focusState,
            takenPointers: takenPointers,
            swipes: swipes,
            presentationDrags: presentationDrags
        )
    }

    func captureSemantics(
        executor: NuxPinnedThreadExecutor,
        textRuns: [String],
        nativeInputs: [String],
        islands: [NuxieNativeSceneObject] = []
    ) throws -> NuxieNativeSemanticCapture {
        let player = try self.player.require()
        var pointer: OpaquePointer?
        try requireOK(nux_player_semantic_snapshot(player, &pointer), operation: "capture semantics")
        guard let pointer else { throw NuxieNativeRuntimeError.missingHandle("semantic snapshot") }
        let owned = NuxieNativeOwnedHandle(pointer, name: "semantic snapshot", executor: executor,
            free: nux_semantic_snapshot_free)
        do {
            var info = NuxSemanticSnapshotInfo()
            info.struct_size = UInt32(MemoryLayout<NuxSemanticSnapshotInfo>.size)
            try requireOK(nux_semantic_snapshot_info(pointer, &info), operation: "read semantic snapshot info")
            guard info.node_count <= 16_384 else { throw NuxieNativeSemanticTreeError.tooManyNodes }
            var nodes: [NuxieNativeSemanticNode] = []
            var containsNativeObscuredValue = false
            nodes.reserveCapacity(info.node_count)
            for index in 0..<info.node_count {
                var node = NuxSemanticNodeView()
                node.struct_size = UInt32(MemoryLayout<NuxSemanticNodeView>.size)
                try requireOK(nux_semantic_snapshot_node(pointer, index, &node), operation: "read semantic node")
                if node.state_flags & NuxieNativeSemanticNode.obscured != 0, node.value.len != 0 {
                    containsNativeObscuredValue = true
                }
                let value = node.state_flags & NuxieNativeSemanticNode.obscured == 0
                    ? try copyString(node.value, label: "semantic value") : ""
                let scrollRegion: Int?
                if node.struct_size < NuxieNativeSemanticNode.regionViewSize || node.scroll_region == -1 {
                    // A runtime older than the field leaves it alone.
                    scrollRegion = nil
                } else if node.scroll_region >= 0, Int(node.scroll_region) < info.scroll_region_count {
                    scrollRegion = Int(node.scroll_region)
                } else {
                    throw NuxieNativeRuntimeError.invalidNativeValue("semantic node's scroll region is not in the capture")
                }
                nodes.append(NuxieNativeSemanticNode(
                    id: node.id,
                    parentID: node.parent_id == -1 ? nil : UInt32(bitPattern: node.parent_id),
                    siblingIndex: node.sibling_index,
                    role: node.role,
                    stateFlags: node.state_flags,
                    traitFlags: node.trait_flags,
                    headingLevel: node.heading_level,
                    actions: node.actions,
                    bounds: CGRect(x: CGFloat(node.min_x), y: CGFloat(node.min_y),
                        width: CGFloat(node.max_x - node.min_x), height: CGFloat(node.max_y - node.min_y)),
                    label: try copyString(node.label, label: "semantic label"),
                    value: value,
                    hint: try copyString(node.hint, label: "semantic hint"),
                    scrollRegion: scrollRegion
                ))
            }
            if !nodes.contains(where: { $0.id == 0 }) {
                nodes = nodes.map { node in
                    guard node.parentID == 0 else { return node }
                    return NuxieNativeSemanticNode(
                        id: node.id,
                        parentID: nil,
                        siblingIndex: node.siblingIndex,
                        role: node.role,
                        stateFlags: node.stateFlags,
                        traitFlags: node.traitFlags,
                        headingLevel: node.headingLevel,
                        actions: node.actions,
                        bounds: node.bounds,
                        label: node.label,
                        value: node.value,
                        hint: node.hint,
                        scrollRegion: node.scrollRegion
                    )
                }
            }
            // A runtime that lists no scroll regions leaves the count zero.
            guard info.scroll_region_count <= 256 else { throw NuxieNativeSemanticTreeError.tooManyScrollRegions }
            var scrollRegions: [NuxieNativeScrollRegion] = []
            scrollRegions.reserveCapacity(info.scroll_region_count)
            for index in 0..<info.scroll_region_count {
                var region = NuxScrollRegionView()
                region.struct_size = UInt32(MemoryLayout<NuxScrollRegionView>.size)
                try requireOK(nux_semantic_snapshot_scroll_region(pointer, index, &region),
                    operation: "read scroll region")
                let parent: Int?
                if region.parent == -1 {
                    parent = nil
                } else if region.parent >= 0, Int(region.parent) < index {
                    parent = Int(region.parent)
                } else {
                    throw NuxieNativeRuntimeError.invalidNativeValue("scroll region's parent is not an earlier region")
                }
                // The call returns the runtime's own size; an older runtime
                // fills nothing past `parent`.
                let position = NuxieNativeScrollRegion.position(answeredSize: region.struct_size,
                    scrollX: region.scroll_x, scrollY: region.scroll_y,
                    rangeX: region.range_x, rangeY: region.range_y)
                scrollRegions.append(NuxieNativeScrollRegion(
                    bounds: CGRect(x: CGFloat(region.min_x), y: CGFloat(region.min_y),
                        width: CGFloat(region.max_x - region.min_x), height: CGFloat(region.max_y - region.min_y)),
                    canScroll: region.can_scroll,
                    parent: parent, scroll: position?.scroll, range: position?.range))
            }
            let tree = try NuxieNativeSemanticTree(renderRevision: info.render_revision,
                treeVersion: info.tree_version, nodes: nodes)
            let byID = Dictionary(uniqueKeysWithValues: tree.nodes.map { ($0.id, $0) })
            guard Set(nativeInputs).count == nativeInputs.count else {
                throw NuxieNativeRuntimeError.invalidNativeValue("duplicate requested native input")
            }
            var inputs: [String: [NuxieNativeInputOccurrence]] = [:]
            for name in nativeInputs {
                var occurrences: [NuxieNativeInputOccurrence] = []
                for node in tree.visibleReadingOrder where node.role == NuxieNativeSemanticRole.textField.rawValue {
                    do {
                        let geometry = try readFieldGeometry(player: player, snapshot: pointer, nodeID: node.id, name: name)
                        occurrences.append(.init(nodeID: node.id, geometry: geometry))
                    } catch NuxieNativeRuntimeError.callFailed(let diagnostic) where diagnostic.status == .notFound {
                        // This field does not own the requested endpoint, or is
                        // currently ineligible. Never borrow another field's value.
                        continue
                    }
                }
                inputs[name] = occurrences
            }
            let inputIDs = inputs.mapValues { $0.map(\.nodeID) }
            for key in Array(fieldOwners.keys) where !(inputIDs[key.name]?.contains(key.nodeID) ?? false) {
                try fieldOwners.removeValue(forKey: key)?.close()
            }
            var fields: [String: NuxieNativeSemanticNode] = [:]
            for run in textRuns {
                var id: UInt32 = 0
                let status = withStringView(run) { name in
                    nux_player_semantic_node_for_text_run(player, pointer, name, &id)
                }
                if status == NUX_STATUS_NOT_FOUND.rawValue { continue }
                try requireOK(status, operation: "associate semantic text run")
                guard let node = byID[id], node.role == UInt32(NUX_SEMANTIC_ROLE_TEXT_FIELD) else {
                    throw NuxieNativeRuntimeError.invalidNativeValue("semantic text run has no captured field")
                }
                fields[run] = node
            }
            // Each island's node, found from its box alone: the platform
            // view placed over the box takes that node's place.
            var islandNodes: [NuxieNativeSceneObject: UInt32] = [:]
            let storage = NuxieNativeBorrowedStorage()
            defer { withExtendedLifetime(storage) {} }
            for box in islands {
                var object = storage.sceneObject(box)
                var id: UInt32 = 0
                let status = nux_player_semantic_node_for_object(player, pointer, &object, &id)
                if status == NUX_STATUS_NOT_FOUND.rawValue { continue }
                try requireOK(status, operation: "associate an island with its semantic node")
                guard byID[id] != nil else {
                    throw NuxieNativeRuntimeError.invalidNativeValue("island's semantic node is not in the capture")
                }
                islandNodes[box] = id
            }
            // A fresh presented frame can replace its native render revision
            // without changing accessibility. Preserve UIKit intent while the
            // tree and editor associations match, using the fresh native handle
            // for execution and its normal revision/eligibility validation.
            let id: UUID
            if let previous = semanticCapture,
               previous.tree.treeVersion == tree.treeVersion,
               previous.tree.nodes == tree.nodes,
               previous.fields == fields,
               previous.nativeInputIDs == inputIDs {
                id = previous.id
            } else {
                id = UUID()
            }
            try retireSemanticCapture()
            semanticCapture = (id, owned, fields, tree, inputIDs)
            return NuxieNativeSemanticCapture(id: id, tree: tree, fieldsByTextRun: fields, nativeInputs: inputs,
                containsNativeObscuredValue: containsNativeObscuredValue, scrollRegions: scrollRegions,
                islandNodes: islandNodes)
        } catch {
            try? owned.close()
            throw error
        }
    }

    func retireSemanticCapture() throws {
        let previous = semanticCapture
        semanticCapture = nil
        try previous?.handle.close()
    }

    func fieldOwner(_ identity: UInt64) throws -> NuxieNativeViewModelHandle {
        for handle in fieldOwners.values where try handle.reference().rawValue == identity {
            return handle
        }
        throw NuxieNativeRuntimeError.missingHandle("presented input owner")
    }

    func fieldViewModelInstance(captureID: UUID, nodeID: UInt32, name: String,
        executor: NuxPinnedThreadExecutor) throws -> UInt64? {
        guard let capture = semanticCapture, capture.id == captureID else {
            throw nativeFailure(status: NUX_STATUS_HANDLE_MISMATCH.rawValue, operation: "resolve field owner")
        }
        let player = try self.player.require()
        let snapshot = try capture.handle.require()
        return try withStringView(name) { key in
            let ownerKey = FieldOwnerKey(nodeID: nodeID, name: name)
            var pointer: OpaquePointer?
            let status = nux_player_field_view_model_instance(player, snapshot, nodeID, key, &pointer)
            if status == NUX_STATUS_NOT_FOUND.rawValue {
                try fieldOwners.removeValue(forKey: ownerKey)?.close()
                return nil
            }
            try requireOK(status, operation: "resolve field owner")
            guard let pointer else { throw NuxieNativeRuntimeError.missingHandle("input owner") }
            let handle = NuxieNativeViewModelHandle(executor: executor, handle: pointer)
            let identity = try handle.reference().rawValue
            let previous = fieldOwners.updateValue(handle, forKey: ownerKey)
            try previous?.close()
            return identity
        }
    }

    func readFieldString(captureID: UUID, nodeID: UInt32, name: String) throws -> Data {
        guard let capture = semanticCapture, capture.id == captureID else {
            throw nativeFailure(status: NUX_STATUS_HANDLE_MISMATCH.rawValue, operation: "read field value")
        }
        let player = try self.player.require()
        let snapshot = try capture.handle.require()
        return try withStringView(name) { key in
            var length = 0
            try requireOK(nux_player_field_string_copy(player, snapshot, nodeID, key, nil, 0, &length),
                operation: "measure field value")
            guard length <= 1_048_576 else {
                throw nativeFailure(status: NUX_STATUS_LIMIT_EXCEEDED.rawValue, operation: "read field value")
            }
            var value = Data(count: length)
            let capacity = length
            let status = value.withUnsafeMutableBytes { buffer in
                nux_player_field_string_copy(player, snapshot, nodeID, key,
                    buffer.bindMemory(to: UInt8.self).baseAddress, capacity, &length)
            }
            try requireOK(status, operation: "read field value")
            return value
        }
    }

    func readFieldGeometry(captureID: UUID, nodeID: UInt32, name: String) throws
        -> NuxieNativeTextInputGeometry
    {
        guard let capture = semanticCapture, capture.id == captureID else {
            throw nativeFailure(status: NUX_STATUS_HANDLE_MISMATCH.rawValue, operation: "read field geometry")
        }
        let player = try self.player.require()
        let snapshot = try capture.handle.require()
        return try readFieldGeometry(player: player, snapshot: snapshot, nodeID: nodeID, name: name)
    }

    private func readFieldGeometry(player: OpaquePointer, snapshot: OpaquePointer,
        nodeID: UInt32, name: String) throws -> NuxieNativeTextInputGeometry
    {
        var raw = NuxTextInputGeometry()
        raw.struct_size = UInt32(MemoryLayout<NuxTextInputGeometry>.size)
        try requireOK(withStringView(name) {
            nux_player_text_input_geometry(player, snapshot, nodeID, $0, &raw)
        }, operation: "read field geometry")
        func transform(_ value: (Float, Float, Float, Float, Float, Float)) -> CGAffineTransform {
            CGAffineTransform(a: CGFloat(value.0), b: CGFloat(value.1),
                c: CGFloat(value.2), d: CGFloat(value.3),
                tx: CGFloat(value.4), ty: CGFloat(value.5))
        }
        let layout: NuxieNativeTextLayout? = raw.has_layout_ancestor == 1
            ? .init(transform: transform(raw.layout_ancestor_transform),
                bounds: CGRect(x: CGFloat(raw.layout_ancestor_min_x), y: CGFloat(raw.layout_ancestor_min_y),
                    width: CGFloat(raw.layout_ancestor_max_x - raw.layout_ancestor_min_x),
                    height: CGFloat(raw.layout_ancestor_max_y - raw.layout_ancestor_min_y)))
            : nil
        return .init(renderRevision: raw.render_revision,
            worldTransform: transform(raw.world_transform),
            textBounds: CGRect(x: CGFloat(raw.min_x), y: CGFloat(raw.min_y),
                width: CGFloat(raw.max_x - raw.min_x), height: CGFloat(raw.max_y - raw.min_y)),
            layout: layout,
            firstBaseline: raw.has_first_baseline == 1 ? CGFloat(raw.first_baseline) : nil,
            obscured: raw.obscured == 1, multiline: raw.multiline == 1)
    }

    func setFieldContentOffset(captureID: UUID, nodeID: UInt32, name: String, x: Float, y: Float) throws {
        guard let capture = semanticCapture, capture.id == captureID else {
            throw nativeFailure(status: NUX_STATUS_HANDLE_MISMATCH.rawValue, operation: "scroll input content")
        }
        let player = try self.player.require()
        let snapshot = try capture.handle.require()
        try requireOK(withStringView(name) {
            nux_player_text_input_content_offset_set(player, snapshot, nodeID, $0, x, y)
        }, operation: "scroll input content")
        try retireSemanticCapture()
    }

    func queueSemanticAction(captureID: UUID, nodeID: UInt32, action: NuxieNativeSemanticAction) throws {
        guard let capture = semanticCapture, capture.id == captureID else {
            throw nativeFailure(status: NUX_STATUS_HANDLE_MISMATCH.rawValue, operation: "queue semantic action")
        }
        try requireOK(nux_player_queue_semantic_action(try player.require(), try capture.handle.require(),
            nodeID, action.rawValue), operation: "queue semantic action")
        // A consumed intent must not regain ownership on the next frame even
        // when its authored effect leaves the visible accessibility tree unchanged.
        try retireSemanticCapture()
        // Exact semantic listeners may belong to a generated auxiliary player.
        // Consume their normal journals in the next ordinary occurrence step.
        auxiliaryPlayersNeedInitialStep = true
    }

    func revealSemanticNode(captureID: UUID, nodeID: UInt32) throws -> Bool {
        guard let capture = semanticCapture, capture.id == captureID else {
            throw nativeFailure(status: NUX_STATUS_HANDLE_MISMATCH.rawValue, operation: "reveal semantic node")
        }
        var moved = false
        try requireOK(nux_player_reveal_semantic_node(try player.require(), try capture.handle.require(),
            nodeID, &moved), operation: "reveal semantic node")
        // A move makes the capture stale; no move leaves it the player's.
        if moved { try retireSemanticCapture() }
        return moved
    }

    func scrollRegion(captureID: UUID, region: Int, dx: Float, dy: Float) throws -> Bool {
        guard let capture = semanticCapture, capture.id == captureID else {
            throw nativeFailure(status: NUX_STATUS_HANDLE_MISMATCH.rawValue, operation: "scroll region")
        }
        guard region >= 0, region <= Int(UInt32.max) else {
            throw nativeFailure(status: NUX_STATUS_NOT_FOUND.rawValue, operation: "scroll region")
        }
        var moved = false
        try requireOK(nux_player_scroll_region_by(try player.require(), try capture.handle.require(),
            UInt32(region), dx, dy, &moved), operation: "scroll region")
        if moved { try retireSemanticCapture() }
        return moved
    }

    private static func makePlayers(
        artboard: NuxieNativeArtboardHandle,
        selection: NuxieNativePlayerSelection
    ) throws -> [NuxieNativePlayerHandle] {
        guard case .defaultSceneWithInputStateMachine(let name) = selection else {
            return [try artboard.makePlayer(selection: selection)]
        }
        let primary = try artboard.makePlayer(selection: .defaultScene)
        if try primary.info().name == name {
            return [primary]
        }
        do {
            return [primary, try artboard.makePlayer(selection: .stateMachine(name))]
        } catch {
            try? primary.close()
            throw error
        }
    }

    func rootViewModelReference() throws -> NuxieNativeViewModelReference {
        guard let viewModel else {
            throw NuxieNativeRuntimeError.missingHandle("view model")
        }
        return try viewModel.reference()
    }

    func bindGlobalViewModel(named name: String, sharingAcrossSessions: Bool = true) throws -> NuxieNativeViewModelReference? {
        let catalog = try file.viewModelCatalog()
        guard let schema = catalog.schemas.first(where: { $0.name == name && $0.isGlobal }) else { return nil }
        let reference: NuxieNativeViewModelReference
        let model: NuxieNativeViewModelHandle
        if sharingAcrossSessions, let sharedContext, let existing = sharedContext.globalViewModels[name] {
            reference = existing
            model = try sharedContext.resolve(existing)
        } else if let existing = globalViewModels[name], let retained = retainedViewModels[existing.rawValue] {
            reference = existing
            model = retained
        } else {
            model = try file.makeViewModel(schemaIndex: schema.index,
                authoredInstanceIndex: nil)
            reference = try model.reference()
            if sharingAcrossSessions, let sharedContext {
                sharedContext.sharedViewModels[reference.rawValue] = model
                sharedContext.globalViewModels[name] = reference
            } else {
                retainedViewModels[reference.rawValue] = model
                globalViewModels[name] = reference
            }
        }
        try setGlobalOnStateMachinePlayers(named: name, model: model)
        return reference
    }

    func bindGlobalViewModel(named name: String,
        authoredInstanceNamed instanceName: String) throws -> NuxieNativeViewModelReference? {
        guard let selection = try file.viewModelCatalog().authoredGlobalSelection(named: name,
            instanceNamed: instanceName) else { return nil }
        let reference: NuxieNativeViewModelReference
        let model: NuxieNativeViewModelHandle
        if let existing = authoredGlobalViewModels[selection],
           let retained = retainedViewModels[existing.rawValue] {
            reference = existing
            model = retained
        } else {
            model = try file.makeViewModel(schemaIndex: selection.schemaIndex,
                authoredInstanceIndex: selection.authoredInstanceIndex)
            do {
                reference = try model.reference()
            } catch {
                try? model.close()
                throw error
            }
            retainedViewModels[reference.rawValue] = model
            authoredGlobalViewModels[selection] = reference
        }
        try setGlobalOnStateMachinePlayers(named: name, model: model)
        return reference
    }

    private func setGlobalOnStateMachinePlayers(named name: String,
        model: NuxieNativeViewModelHandle) throws {
        for player in players where try player.info().kind == .stateMachine {
            try requireOK(withStringView(name) {
                nux_player_set_global_view_model(try player.require(), $0, try model.owned.require())
            }, operation: "bind named global")
        }
    }

    func makeViewModel(
        schemaIndex: Int,
        authoredInstanceIndex: Int?
    ) throws -> NuxieNativeViewModelReference {
        let handle = try file.makeViewModel(
            schemaIndex: schemaIndex,
            authoredInstanceIndex: authoredInstanceIndex
        )
        let reference = try handle.reference()
        guard retainedViewModels[reference.rawValue] == nil else {
            try? handle.close()
            throw NuxieNativeRuntimeError.invalidNativeValue(
                "duplicate view model identity \(reference.rawValue)"
            )
        }
        retainedViewModels[reference.rawValue] = handle
        return reference
    }

    func snapshot(_ reference: NuxieNativeViewModelReference) throws -> NuxieNativeViewModelSnapshot {
        if let viewModel, reference == (try viewModel.reference()) { return try viewModel.snapshot() }
        guard let handle = retainedViewModels[reference.rawValue] ?? sharedContext?.sharedViewModels[reference.rawValue] else {
            throw NuxieNativeRuntimeError.missingHandle("view model")
        }
        return try handle.snapshot()
    }

    func acquireListItem(owner: NuxieNativeViewModelReference, path: String,
        index: Int, expectedIdentity: UInt64, executor: NuxPinnedThreadExecutor) throws
        -> NuxieNativeViewModelReference {
        let root = try self.rootViewModelReference()
        guard index >= 0, let handle = owner == root ? self.viewModel
            : (self.retainedViewModels[owner.rawValue] ?? self.sharedContext?.sharedViewModels[owner.rawValue]) else {
            throw NuxieNativeRuntimeError.missingHandle("list owner")
        }
        var pointer: OpaquePointer?
        try requireOK(withStringView(path) {
            nux_view_model_instance_list_item_acquire(try handle.owned.require(), $0, index, &pointer)
        }, operation: "acquire product list child")
        guard let pointer else { throw NuxieNativeRuntimeError.missingHandle("list child") }
        let child = NuxieNativeViewModelHandle(executor: executor, handle: pointer)
        do {
            let reference = try child.reference()
            guard reference.rawValue == expectedIdentity else {
                throw NuxieNativeRuntimeError.invalidNativeValue("list child changed since snapshot")
            }
            if self.retainedViewModels[reference.rawValue] != nil {
                try child.close()
            } else {
                self.retainedViewModels[reference.rawValue] = child
            }
            return reference
        } catch {
            try? child.close()
            throw error
        }
    }

    var retainedViewModelCount: Int { retainedViewModels.count }

    func retainsViewModel(_ reference: NuxieNativeViewModelReference) -> Bool {
        retainedViewModels[reference.rawValue] != nil
    }

    func releaseViewModels(
        _ references: [NuxieNativeViewModelReference]
    ) throws {
        var firstError: Error?
        for reference in references {
            guard let handle = retainedViewModels[reference.rawValue] else { continue }
            do {
                try handle.close()
                retainedViewModels.removeValue(forKey: reference.rawValue)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }

    func mutateViewModel(
        _ mutations: [NuxieNativeViewModelMutation],
        correlationID: UInt64
    ) throws -> NuxieNativeViewModelMutationResult {
        let rootReference = try viewModel?.reference()
        func resolve(_ reference: NuxieNativeViewModelReference) throws
            -> NuxieNativeViewModelHandle
        {
            if let rootReference, reference == rootReference, let viewModel {
                return viewModel
            }
            guard let handle = retainedViewModels[reference.rawValue]
                    ?? sharedContext?.sharedViewModels[reference.rawValue] else {
                throw NuxieNativeRuntimeError.missingHandle(
                    "view model \(reference.rawValue)"
                )
            }
            return handle
        }
        return try NuxieNativeViewModelHandle.mutate(
            mutations,
            correlationID: correlationID,
            resolve: resolve
        )
    }
}

private extension NuxieNativePointerHit {
    var precedence: Int {
        switch self {
        case .none: 0
        case .hit: 1
        case .opaque: 2
        }
    }
}

private final class NuxieNativeCapiResultHandle {
    private var result: OpaquePointer?

    init(_ result: OpaquePointer) {
        self.result = result
    }

    deinit {
        if let result { _ = nux_capi_result_free(result) }
    }

    func diagnostic() throws -> NuxieNativeDiagnostic {
        guard let result else {
            throw NuxieNativeRuntimeError.missingHandle("diagnostic result")
        }
        var view = NuxCapiDiagnosticView()
        view.struct_size = UInt32(MemoryLayout<NuxCapiDiagnosticView>.size)
        let status = nux_capi_result_diagnostic(result, &view)
        guard status == NUX_STATUS_OK.rawValue else {
            throw nativeFailure(status: status, operation: "read diagnostic")
        }
        return try copyDiagnostic(view)
    }

    func close() throws {
        guard let result else { return }
        let status = nux_capi_result_free(result)
        if status == NUX_STATUS_OK.rawValue || status == NUX_STATUS_RUNTIME_ERROR.rawValue {
            self.result = nil
        }
        try requireOK(status, operation: "free diagnostic result")
    }

    static func consume(callStatus: UInt32, result: inout OpaquePointer?) throws {
        guard let pointer = result else {
            throw NuxieNativeRuntimeError.invalidNativeValue(
                "native call omitted its owned diagnostic result for status \(callStatus)"
            )
        }
        result = nil
        let owned = NuxieNativeCapiResultHandle(pointer)
        let diagnostic = try owned.diagnostic()
        try owned.close()
        guard callStatus == NUX_STATUS_OK.rawValue else {
            throw NuxieNativeRuntimeError.callFailed(diagnostic)
        }
    }
}

private func makeHostCommandImportConfig() -> NuxHostCommandImportConfig {
    var config = NuxHostCommandImportConfig()
    config.struct_size = UInt32(MemoryLayout<NuxHostCommandImportConfig>.size)
    config.max_script_memory_bytes = 64 * 1_024 * 1_024
    config.max_script_interrupts_per_callback = 50_000
    config.max_commands_per_step = 256
    config.max_value_depth = 32
    config.max_value_nodes = 4_096
    config.max_identifier_bytes = 4_096
    config.max_string_bytes = 1_024 * 1_024
    config.max_value_bytes = 4 * 1_024 * 1_024
    config.max_command_bytes_per_step = 4 * 1_024 * 1_024
    return config
}

/// All callbacks are synchronous during configured import. This context keeps
/// authenticated external bytes and decoded pixel owners alive across each
/// native retain/copy/release cycle without installing a foreign callback in
/// the live player.
private final class NuxieNativeAppleAssetImportContext {
    let externalAssets: [Int: NSData]
    var decodedImages: [NSMutableData] = []

    init(externalAssets: [Int: Data]) {
        self.externalAssets = externalAssets.mapValues { $0 as NSData }
    }
}

private func retainNativeAssetBytes(_ owner: UnsafeMutableRawPointer?) {
    guard let owner else { return }
    _ = Unmanaged<NSData>.fromOpaque(owner).retain()
}

private func releaseNativeAssetBytes(_ owner: UnsafeMutableRawPointer?) {
    guard let owner else { return }
    Unmanaged<NSData>.fromOpaque(owner).release()
}

private func retainedNativeAssetBytes(_ data: NSData) -> NuxRetainedBytes {
    var retained = NuxRetainedBytes()
    retained.struct_size = UInt32(MemoryLayout<NuxRetainedBytes>.size)
    retained.data = data.length == 0
        ? nil
        : data.bytes.assumingMemoryBound(to: UInt8.self)
    retained.len = data.length
    retained.owner = Unmanaged.passUnretained(data).toOpaque()
    retained.retain = retainNativeAssetBytes
    retained.release = releaseNativeAssetBytes
    return retained
}

private func lookupNativeExternalAsset(
    _ rawContext: UnsafeMutableRawPointer?,
    _ request: UnsafePointer<NuxExternalAssetRequest>?,
    _ outBytes: UnsafeMutablePointer<NuxRetainedBytes>?
) -> UInt32 {
    guard let rawContext, let request, let outBytes else {
        return UInt32(NUX_ASSET_CALLBACK_STATUS_FAILED)
    }
    let context = Unmanaged<NuxieNativeAppleAssetImportContext>
        .fromOpaque(rawContext).takeUnretainedValue()
    guard let data = context.externalAssets[request.pointee.asset_index] else {
        return UInt32(NUX_ASSET_CALLBACK_STATUS_NOT_FOUND)
    }
    outBytes.pointee = retainedNativeAssetBytes(data)
    return UInt32(NUX_ASSET_CALLBACK_STATUS_OK)
}

private func decodeNativeImage(
    _ rawContext: UnsafeMutableRawPointer?,
    _ request: UnsafePointer<NuxImageDecodeRequest>?,
    _ outImage: UnsafeMutablePointer<NuxDecodedImage>?
) -> UInt32 {
    guard let rawContext, let request, let outImage,
          let encodedBytes = request.pointee.encoded.data else {
        return UInt32(NUX_ASSET_CALLBACK_STATUS_FAILED)
    }
    let encoded = Data(bytes: encodedBytes, count: request.pointee.encoded.len)
    guard let bitmap = NuxieNativeDecodedImage.decode(
        encoded,
        maximumDimension: request.pointee.maximum_dimension,
        maximumDecodedBytes: request.pointee.maximum_decoded_bytes
    ) else {
        return UInt32(NUX_ASSET_CALLBACK_STATUS_FAILED)
    }
    let context = Unmanaged<NuxieNativeAppleAssetImportContext>
        .fromOpaque(rawContext).takeUnretainedValue()
    context.decodedImages.append(bitmap.pixels)
    var decoded = NuxDecodedImage()
    decoded.struct_size = UInt32(MemoryLayout<NuxDecodedImage>.size)
    decoded.width = bitmap.width
    decoded.height = bitmap.height
    decoded.row_bytes = bitmap.rowBytes
    decoded.pixel_format = UInt32(NUX_PIXEL_FORMAT_RGBA8_PREMULTIPLIED_SRGB)
    decoded.pixels = retainedNativeAssetBytes(bitmap.pixels)
    outImage.pointee = decoded
    return UInt32(NUX_ASSET_CALLBACK_STATUS_OK)
}

private enum NuxieNativeAppleAssetImporter {
    static func importFile(
        renderer: OpaquePointer,
        bytes: Data,
        moduleName: String,
        expectedAssets: [NuxieNativeFileAssetDescriptor],
        externalAssets: [Int: Data],
        videoEnabled: Bool,
        outFile: inout OpaquePointer?,
        outResult: inout OpaquePointer?
    ) throws -> UInt32 {
        guard expectedAssets.enumerated().allSatisfy({ index, asset in
            asset.ordinal == index
        }), externalAssets.keys.allSatisfy({ expectedAssets.indices.contains($0) }) else {
            throw NuxieNativeRuntimeError.invalidNativeValue(
                "configured assets must use a complete ordered catalog"
            )
        }
        let borrowed = NuxieNativeBorrowedStorage()
        let nativeAssets = expectedAssets.map { asset -> NuxExpectedFileAssetDescriptor in
            var native = NuxExpectedFileAssetDescriptor()
            native.struct_size = UInt32(MemoryLayout<NuxExpectedFileAssetDescriptor>.size)
            native.ordinal = asset.ordinal
            native.kind = asset.kind.rawValue
            native.has_authored_id = asset.authoredID == nil ? 0 : 1
            native.authored_id = asset.authoredID ?? 0
            native.name = borrowed.stringView(asset.name)
            native.file_extension = borrowed.stringView(asset.fileExtension)
            native.is_embedded = asset.isEmbedded ? 1 : 0
            native.has_contents_record = asset.hasContentsRecord ? 1 : 0
            native.required_provider_flags = asset.requiredProviderFlags
            return native
        }
        let callbackContext = NuxieNativeAppleAssetImportContext(
            externalAssets: externalAssets
        )
        var hooks = NuxAssetHooks()
        hooks.struct_size = UInt32(MemoryLayout<NuxAssetHooks>.size)
        hooks.context = Unmanaged.passUnretained(callbackContext).toOpaque()
        hooks.lookup_external_asset = lookupNativeExternalAsset
        hooks.decode_image = decodeNativeImage
        hooks.maximum_external_asset_bytes = 32 * 1_024 * 1_024
        hooks.maximum_total_external_asset_bytes = 128 * 1_024 * 1_024
        hooks.maximum_image_dimension = 8_192
        hooks.maximum_decoded_image_bytes = 256 * 1_024 * 1_024
        hooks.maximum_total_decoded_image_bytes = 512 * 1_024 * 1_024
        var host = makeHostCommandImportConfig()
        var config = NuxFileImportConfig()
        config.struct_size = UInt32(MemoryLayout<NuxFileImportConfig>.size)
        return withStringView(moduleName) { moduleView in
            host.module_name = moduleView
            return nativeAssets.withUnsafeBufferPointer { assetsPointer in
                withUnsafePointer(to: &host) { hostPointer in
                    withUnsafePointer(to: &hooks) { hooksPointer in
                        config.host_commands = hostPointer
                        config.asset_hooks = hooksPointer
                        config.expected_assets = assetsPointer.baseAddress
                        config.expected_asset_count = assetsPointer.count
                        var video = NuxVideoPlaybackCapabilities()
                        video.struct_size = UInt32(MemoryLayout<NuxVideoPlaybackCapabilities>.size)
                        video.playback_available = 1
                        return withUnsafePointer(to: &video) { videoPointer in
                            if videoEnabled { config.video_playback = videoPointer }
                            return bytes.withUnsafeBytes { rawBytes in
                            nux_product_file_import_configured(
                                renderer,
                                rawBytes.bindMemory(to: UInt8.self).baseAddress,
                                rawBytes.count,
                                &config,
                                &outFile,
                                &outResult
                            )
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Owns all strings and nested arrays for one synchronous install call.
private final class NuxieNativeInstallStorage {
    private var releases: [() -> Void] = []
    deinit { for release in releases.reversed() { release() } }

    func array<T>(_ values: [T]) -> UnsafePointer<T>? {
        guard !values.isEmpty else { return nil }
        let pointer = UnsafeMutablePointer<T>.allocate(capacity: values.count)
        pointer.initialize(from: values, count: values.count)
        releases.append { pointer.deinitialize(count: values.count); pointer.deallocate() }
        return UnsafePointer(pointer)
    }

    func string(_ value: String) -> NuxStringView {
        let bytes = value.utf8.map { CChar(bitPattern: $0) }
        return NuxStringView(data: array(bytes), len: bytes.count)
    }
}

func withNuxieNativeValueMarkers<T>(_ entries: [NuxieNativeValueMarker],
    _ body: (UnsafePointer<NuxValueMarker>?, Int) throws -> T) rethrows -> T {
    let storage = NuxieNativeInstallStorage()
    defer { withExtendedLifetime(storage) {} }
    let values = entries.map { NuxValueMarker(model: storage.string($0.model),
        value: storage.string($0.value), marker: storage.string($0.marker)) }
    return try body(storage.array(values), values.count)
}

func withNuxieNativeValueRules<T>(_ entries: [NuxieNativeValueRule],
    _ body: (UnsafePointer<NuxValueRule>?, Int) throws -> T) rethrows -> T {
    let storage = NuxieNativeInstallStorage()
    defer { withExtendedLifetime(storage) {} }
    let values = entries.map { entry in
        NuxValueRule(model: storage.string(entry.model), property: storage.string(entry.property),
            kind: entry.kind, mode: entry.mode, number_bound: entry.numberBound,
            text: storage.string(entry.text), values: storage.array(entry.values.map(storage.string)),
            value_count: entry.values.count, picked_property: storage.string(entry.pickedProperty),
            bound_flags: entry.boundFlags, minimum: entry.minimum, maximum: entry.maximum,
            code: storage.string(entry.code), message: storage.string(entry.message))
    }
    return try body(storage.array(values), values.count)
}

func withNuxieNativeRuleGroups<T>(_ entries: [NuxieNativeRuleGroup],
    _ body: (UnsafePointer<NuxRuleGroup>?, Int) throws -> T) rethrows -> T {
    let storage = NuxieNativeInstallStorage()
    defer { withExtendedLifetime(storage) {} }
    let values = entries.map { entry in
        let members = entry.members.map { member in
            NuxRuleGroupMember(property: storage.string(member.property),
                errors_path: storage.string(member.errorsPath), item_model: storage.string(member.itemModel),
                code_property: storage.string(member.codeProperty), message_property: storage.string(member.messageProperty))
        }
        return NuxRuleGroup(model: storage.string(entry.model), valid: storage.string(entry.valid),
            members: storage.array(members), member_count: members.count)
    }
    return try body(storage.array(values), values.count)
}

private final class NuxieNativeFileHandle: @unchecked Sendable {
    private let executor: NuxPinnedThreadExecutor
    private let owned: NuxieNativeOwnedHandle

    func installValueMarkers(_ entries: [NuxieNativeValueMarker]) throws {
        try withNuxieNativeValueMarkers(entries) { entries, count in
            try requireOK(nux_file_set_value_markers(try owned.require(), entries, count), operation: "install value markers")
        }
    }

    func installValueRules(_ entries: [NuxieNativeValueRule]) throws {
        try withNuxieNativeValueRules(entries) { entries, count in
            var result: OpaquePointer?
            let status = nux_file_set_value_rules_with_result(try owned.require(), entries, count, &result)
            if result != nil {
                try NuxieNativeCapiResultHandle.consume(callStatus: status, result: &result)
            } else {
                try requireOK(status, operation: "install value rules")
            }
        }
    }

    func installRuleGroups(_ entries: [NuxieNativeRuleGroup]) throws {
        try withNuxieNativeRuleGroups(entries) { entries, count in
            try requireOK(nux_file_set_rule_groups(try owned.require(), entries, count), operation: "install rule groups")
        }
    }

    init(
        executor: NuxPinnedThreadExecutor,
        renderer: NuxieNativeRendererHandle,
        bytes: Data,
        importMode: NuxieNativeImportMode,
        valuePolicy: NuxieNativeValuePolicy = .empty
    ) throws {
        let renderer = try renderer.require()
        var file: OpaquePointer?
        var result: OpaquePointer?
        let status: UInt32
        switch importMode {
        case .portable, .videoInspection:
            var config = NuxFileImportConfig()
            config.struct_size = UInt32(MemoryLayout<NuxFileImportConfig>.size)
            var video = NuxVideoPlaybackCapabilities()
            video.struct_size = UInt32(MemoryLayout<NuxVideoPlaybackCapabilities>.size)
            video.playback_available = 1
            status = withUnsafePointer(to: &video) { videoPointer in
                if importMode == .videoInspection { config.video_playback = videoPointer }
                return bytes.withUnsafeBytes { storage in
                nux_file_import_metal(
                    renderer,
                    storage.bindMemory(to: UInt8.self).baseAddress,
                    storage.count,
                    &config,
                    &file,
                    &result
                )
            }
            }
        case .trustedHostCommands(let moduleName):
            var host = makeHostCommandImportConfig()
            var config = NuxFileImportConfig()
            config.struct_size = UInt32(MemoryLayout<NuxFileImportConfig>.size)
            status = withStringView(moduleName) { moduleNameView in
                host.module_name = moduleNameView
                return withUnsafePointer(to: &host) { hostPointer in
                    config.host_commands = hostPointer
                    return bytes.withUnsafeBytes { storage in
                        nux_file_import_metal(
                            renderer,
                            storage.bindMemory(to: UInt8.self).baseAddress,
                            storage.count,
                            &config,
                            &file,
                            &result
                        )
                    }
                }
            }
        case .configured(let moduleName, let expectedAssets, let externalAssets, let videoEnabled):
            status = try NuxieNativeAppleAssetImporter.importFile(
                renderer: renderer,
                bytes: bytes,
                moduleName: moduleName,
                expectedAssets: expectedAssets,
                externalAssets: externalAssets,
                videoEnabled: videoEnabled,
                outFile: &file,
                outResult: &result
            )
        }
        try NuxieNativeCapiResultHandle.consume(callStatus: status, result: &result)
        guard let file else { throw NuxieNativeRuntimeError.missingHandle("file") }
        self.executor = executor
        self.owned = NuxieNativeOwnedHandle(
            file,
            name: "file",
            executor: executor,
            free: nux_file_free
        )
        do {
            let markers = try valuePolicy.markers(in: viewModelCatalog())
            if !markers.isEmpty {
                try installValueMarkers(markers)
            }
            if !valuePolicy.rules.isEmpty {
                try installValueRules(valuePolicy.rules)
            }
            let groups = valuePolicy.groupsForInstallation(markers: markers)
            if !groups.isEmpty {
                try installRuleGroups(groups)
            }
        } catch {
            try? owned.close()
            throw error
        }
    }

    init(
        executor: NuxPinnedThreadExecutor,
        renderer: NuxieNativeRendererHandle,
        emptyWidth: Float,
        emptyHeight: Float,
        assets: [NuxieNativeRuntime.EmptySurfaceAsset]
    ) throws {
        let rendererPointer = try renderer.require()
        var file: OpaquePointer?
        var result: OpaquePointer?
        let status = nux_file_new_empty_metal(rendererPointer, emptyWidth, emptyHeight, &file, &result)
        try NuxieNativeCapiResultHandle.consume(callStatus: status, result: &result)
        guard let file else { throw NuxieNativeRuntimeError.missingHandle("file") }
        self.executor = executor
        self.owned = NuxieNativeOwnedHandle(
            file,
            name: "file",
            executor: executor,
            free: nux_file_free
        )
        do {
            for asset in assets {
                try registerEmptySurfaceAsset(asset)
            }
        } catch {
            try? owned.close()
            throw error
        }
    }

    func registerImage(name: String, bytes: Data, width: Float = 0, height: Float = 0) throws {
        let file = try owned.require()
        try withStringView(name) { nameView in
            try bytes.withUnsafeBytes { storage in
                try requireOK(
                    nux_file_register_image(
                        file,
                        nameView,
                        storage.bindMemory(to: UInt8.self).baseAddress,
                        storage.count,
                        width,
                        height
                    ),
                    operation: "register empty-surface image \(name)"
                )
            }
        }
    }

    private func registerEmptySurfaceAsset(_ asset: NuxieNativeRuntime.EmptySurfaceAsset) throws {
        let file = try owned.require()
        switch asset {
        case .font(let name, let bytes):
            try withStringView(name) { nameView in
                try bytes.withUnsafeBytes { storage in
                    try requireOK(
                        nux_file_register_font(
                            file,
                            nameView,
                            storage.bindMemory(to: UInt8.self).baseAddress,
                            storage.count
                        ),
                        operation: "register empty-surface font \(name)"
                    )
                }
            }
        case .image(let name, let bytes, let width, let height):
            try registerImage(name: name, bytes: bytes, width: width, height: height)
        case .video(let name, let bytes, let sourceKey, let contentType, let width, let height):
            try withStringView(name) { nameView in
                try withStringView(sourceKey) { sourceKeyView in
                    try withStringView(contentType) { contentTypeView in
                        try bytes.withUnsafeBytes { storage in
                            try requireOK(
                                nux_file_register_video(
                                    file,
                                    nameView,
                                    storage.bindMemory(to: UInt8.self).baseAddress,
                                    storage.count,
                                    sourceKeyView,
                                    contentTypeView,
                                    width,
                                    height
                                ),
                                operation: "register empty-surface video \(name)"
                            )
                        }
                    }
                }
            }
        case .script(let name, let bytes):
            try withStringView(name) { nameView in
                try bytes.withUnsafeBytes { storage in
                    try requireOK(
                        nux_file_register_script(
                            file,
                            nameView,
                            storage.bindMemory(to: UInt8.self).baseAddress,
                            storage.count
                        ),
                        operation: "register empty-surface script \(name)"
                    )
                }
            }
        case .shader(let name, let bytes, let trustedNativeShader):
            try withStringView(name) { nameView in
                try bytes.withUnsafeBytes { storage in
                    let baseAddress = storage.bindMemory(to: UInt8.self).baseAddress
                    let status = trustedNativeShader
                        ? nux_product_file_register_shader(file, nameView, baseAddress, storage.count)
                        : nux_file_register_shader(file, nameView, baseAddress, storage.count)
                    try requireOK(
                        status,
                        operation: "register empty-surface shader \(name)"
                    )
                }
            }
        case .model3d(let name, let bytes):
            try withStringView(name) { nameView in
                try bytes.withUnsafeBytes { storage in
                    try requireOK(
                        nux_file_register_model3d(
                            file,
                            nameView,
                            storage.bindMemory(to: UInt8.self).baseAddress,
                            storage.count
                        ),
                        operation: "register empty-surface model3d \(name)"
                    )
                }
            }
        }
    }

    func assets() throws -> [NuxieNativeFileAssetDescriptor] {
        let file = try owned.require()
        var count = 0
        try requireOK(nux_file_asset_count(file, &count), operation: "count file assets")
        return try (0..<count).map { index in
            var view = NuxFileAssetDescriptorView()
            view.struct_size = UInt32(MemoryLayout<NuxFileAssetDescriptorView>.size)
            try requireOK(
                nux_file_asset_descriptor(file, index, &view),
                operation: "read file asset descriptor"
            )
            guard let kind = NuxieNativeFileAssetKind(rawValue: view.kind) else {
                throw NuxieNativeRuntimeError.invalidNativeValue(
                    "unknown file asset kind \(view.kind)"
                )
            }
            return NuxieNativeFileAssetDescriptor(
                ordinal: view.ordinal,
                kind: kind,
                authoredID: view.has_authored_id == 0 ? nil : view.authored_id,
                name: try copyString(view.name, label: "file asset name"),
                fileExtension: try copyString(
                    view.file_extension,
                    label: "file asset extension"
                ),
                isEmbedded: view.is_embedded != 0,
                hasContentsRecord: view.has_contents_record != 0,
                requiredProviderFlags: view.required_provider_flags
            )
        }
    }

    func artboards() throws -> [NuxieNativeArtboardInfo] {
        let file = try owned.require()
        var count = 0
        try requireOK(nux_file_artboard_count(file, &count), operation: "count artboards")
        return try (0..<count).map { index in
            var name = NuxStringView()
            try requireOK(nux_file_artboard_name(file, index, &name), operation: "read artboard name")
            let copiedName = try copyString(name, label: "artboard name")
            var stateMachineCount = 0
            try requireOK(
                nux_file_artboard_state_machine_count(file, index, &stateMachineCount),
                operation: "count state machines"
            )
            let stateMachines = try (0..<stateMachineCount).map { stateMachineIndex in
                var value = NuxStringView()
                try requireOK(
                    nux_file_artboard_state_machine_name(file, index, stateMachineIndex, &value),
                    operation: "read state machine name"
                )
                return try copyString(value, label: "state machine name")
            }
            var animationCount = 0
            try requireOK(
                nux_file_artboard_animation_count(file, index, &animationCount),
                operation: "count animations"
            )
            let animations = try (0..<animationCount).map { animationIndex in
                var value = NuxStringView()
                try requireOK(
                    nux_file_artboard_animation_name(file, index, animationIndex, &value),
                    operation: "read animation name"
                )
                return try copyString(value, label: "animation name")
            }
            return NuxieNativeArtboardInfo(
                index: index,
                name: copiedName,
                stateMachines: stateMachines,
                animations: animations
            )
        }
    }

    func viewModelCatalog() throws -> NuxieNativeViewModelCatalog {
        var catalog: OpaquePointer?
        try requireOK(
            nux_file_view_model_catalog(try owned.require(), &catalog),
            operation: "create view model catalog"
        )
        guard let catalog else {
            throw NuxieNativeRuntimeError.missingHandle("view model catalog")
        }
        let ownedCatalog = NuxieNativeViewModelCatalogHandle(catalog)
        defer { try? ownedCatalog.close() }
        return try ownedCatalog.copy()
    }

    func makeArtboard(at index: Int) throws -> NuxieNativeArtboardHandle {
        guard index >= 0 else { throw NuxieNativeRuntimeError.invalidNativeValue("artboard index must be nonnegative") }
        var artboard: OpaquePointer?
        try requireOK(nux_artboard_instance_new(try owned.require(), index, &artboard), operation: "create artboard")
        guard let artboard else { throw NuxieNativeRuntimeError.missingHandle("artboard") }
        return NuxieNativeArtboardHandle(executor: executor, handle: artboard)
    }

    func makeArtboard(named name: String) throws -> NuxieNativeArtboardHandle {
        var artboard: OpaquePointer?
        var result: OpaquePointer?
        let status = try withStringView(name) { view in
            nux_artboard_instance_new_named_with_result(
                try owned.require(),
                view,
                &artboard,
                &result
            )
        }
        try NuxieNativeCapiResultHandle.consume(callStatus: status, result: &result)
        guard let artboard else { throw NuxieNativeRuntimeError.missingHandle("artboard") }
        return NuxieNativeArtboardHandle(executor: executor, handle: artboard)
    }

    func makeViewModel(
        schemaIndex: Int,
        authoredInstanceIndex: Int?
    ) throws -> NuxieNativeViewModelHandle {
        guard schemaIndex >= 0,
              authoredInstanceIndex.map({ $0 >= 0 }) ?? true else {
            throw NuxieNativeRuntimeError.invalidNativeValue(
                "view model indices must be nonnegative"
            )
        }
        var viewModel: OpaquePointer?
        let status: UInt32
        if let authoredInstanceIndex {
            status = nux_view_model_instance_new_authored(
                try owned.require(),
                schemaIndex,
                authoredInstanceIndex,
                &viewModel
            )
        } else {
            status = nux_view_model_instance_new_schema_default(
                try owned.require(),
                schemaIndex,
                &viewModel
            )
        }
        try requireOK(status, operation: "create view model")
        guard let viewModel else {
            throw NuxieNativeRuntimeError.missingHandle("view model")
        }
        return NuxieNativeViewModelHandle(executor: executor, handle: viewModel)
    }

    func close() throws { try owned.close() }
}

private final class NuxieNativeViewModelCatalogHandle {
    private var catalog: OpaquePointer?

    init(_ catalog: OpaquePointer) {
        self.catalog = catalog
    }

    deinit {
        if let catalog { _ = nux_view_model_catalog_free(catalog) }
    }

    func copy() throws -> NuxieNativeViewModelCatalog {
        guard let catalog else {
            throw NuxieNativeRuntimeError.missingHandle("view model catalog")
        }
        var info = NuxViewModelCatalogInfo()
        info.struct_size = UInt32(MemoryLayout<NuxViewModelCatalogInfo>.size)
        try requireOK(
            nux_view_model_catalog_info(catalog, &info),
            operation: "read view model catalog info"
        )
        let schemas = try (0..<info.schema_count).map { index in
            var view = NuxViewModelSchemaView()
            view.struct_size = UInt32(MemoryLayout<NuxViewModelSchemaView>.size)
            try requireOK(
                nux_view_model_catalog_schema(catalog, index, &view),
                operation: "read view model schema"
            )
            return NuxieNativeViewModelCatalog.Schema(
                index: view.schema_index,
                name: try copyString(view.name, label: "view model schema name"),
                propertyRange: view.first_property..<(try checkedEnd(
                    start: view.first_property,
                    count: view.property_count
                )),
                authoredInstanceRange: view.first_authored_instance..<(try checkedEnd(
                    start: view.first_authored_instance,
                    count: view.authored_instance_count
                )),
                defaultAuthoredInstance: view.default_authored_instance < 0
                    ? nil
                    : view.default_authored_instance,
                isGlobal: view.is_global != 0
            )
        }
        let properties = try (0..<info.property_count).map { index in
            var view = NuxViewModelPropertyView()
            view.struct_size = UInt32(MemoryLayout<NuxViewModelPropertyView>.size)
            try requireOK(
                nux_view_model_catalog_property(catalog, index, &view),
                operation: "read view model property"
            )
            guard let kind = NuxieNativeViewModelPropertyKind(rawValue: view.kind) else {
                throw NuxieNativeRuntimeError.invalidNativeValue(
                    "unknown view model property kind \(view.kind)"
                )
            }
            let labelEnd = try checkedEnd(
                start: view.first_enum_label,
                count: view.enum_label_count
            )
            let labels = try (view.first_enum_label..<labelEnd).map { labelIndex in
                var label = NuxStringView()
                try requireOK(
                    nux_view_model_catalog_enum_label(catalog, labelIndex, &label),
                    operation: "read view model enum label"
                )
                return try copyString(label, label: "view model enum label")
            }
            return NuxieNativeViewModelCatalog.Property(
                schemaIndex: view.schema_index,
                index: view.property_index,
                name: try copyString(view.name, label: "view model property name"),
                kind: kind,
                referencedSchemaIndex: view.referenced_schema_index < 0
                    ? nil
                    : view.referenced_schema_index,
                enumLabels: labels
            )
        }
        let authoredInstances = try (0..<info.authored_instance_count).map { index in
            var view = NuxViewModelAuthoredInstanceView()
            view.struct_size = UInt32(MemoryLayout<NuxViewModelAuthoredInstanceView>.size)
            try requireOK(
                nux_view_model_catalog_authored_instance(catalog, index, &view),
                operation: "read authored view model instance"
            )
            return NuxieNativeViewModelCatalog.AuthoredInstance(
                schemaIndex: view.schema_index,
                index: view.instance_index,
                name: view.name.data == nil && view.name.len == 0
                    ? nil
                    : try copyString(view.name, label: "authored view model instance name")
            )
        }
        return NuxieNativeViewModelCatalog(
            schemas: schemas,
            properties: properties,
            authoredInstances: authoredInstances
        )
    }

    func close() throws {
        guard let catalog else { return }
        let status = nux_view_model_catalog_free(catalog)
        if status == NUX_STATUS_OK.rawValue || status == NUX_STATUS_RUNTIME_ERROR.rawValue {
            self.catalog = nil
        }
        try requireOK(status, operation: "free view model catalog")
    }
}

private final class NuxieNativeArtboardHandle: @unchecked Sendable {
    private let executor: NuxPinnedThreadExecutor
    fileprivate let owned: NuxieNativeOwnedHandle

    init(executor: NuxPinnedThreadExecutor, handle: OpaquePointer) {
        self.executor = executor
        self.owned = NuxieNativeOwnedHandle(
            handle,
            name: "artboard",
            executor: executor,
            free: nux_artboard_instance_free
        )
    }

    func makePlayer(selection: NuxieNativePlayerSelection) throws -> NuxieNativePlayerHandle {
        var player: OpaquePointer?
        var result: OpaquePointer?
        let artboard = try owned.require()
        let status: UInt32
        switch selection {
        case .defaultScene:
            status = nux_player_new_default_with_result(artboard, &player, &result)
        case .defaultSceneWithInputStateMachine:
            throw NuxieNativeRuntimeError.invalidNativeValue(
                "composite player selection must be expanded by the runtime state"
            )
        case .staticArtboard:
            status = nux_player_new_static_with_result(artboard, &player, &result)
        case .stateMachine(let name):
            status = withStringView(name) { view in
                nux_player_new_state_machine_named_with_result(artboard, view, &player, &result)
            }
        case .linearAnimation(let name):
            status = withStringView(name) { view in
                nux_player_new_linear_animation_named_with_result(artboard, view, &player, &result)
            }
        }
        try NuxieNativeCapiResultHandle.consume(callStatus: status, result: &result)
        guard let player else { throw NuxieNativeRuntimeError.missingHandle("player") }
        return NuxieNativePlayerHandle(executor: executor, handle: player)
    }

    func makeDefaultViewModel() throws -> NuxieNativeViewModelHandle {
        var viewModel: OpaquePointer?
        let status = nux_view_model_instance_new_default(try owned.require(), &viewModel)
        try requireOK(status, operation: "create default view model")
        guard let viewModel else { throw NuxieNativeRuntimeError.missingHandle("view model") }
        return NuxieNativeViewModelHandle(executor: executor, handle: viewModel)
    }

    func bind(viewModel: NuxieNativeViewModelHandle) throws {
        try requireOK(
            nux_artboard_instance_bind_view_model(
                try owned.require(),
                try viewModel.owned.require()
            ),
            operation: "bind view model"
        )
    }

    func close() throws { try owned.close() }
}

private final class NuxieNativePlayerHandle: @unchecked Sendable {
    private let owned: NuxieNativeOwnedHandle
    /// The last step's result stays alive until the next step or close, so
    /// the island and look reads match what was drawn.
    private var lastStep: NuxieNativePlayerStepResultHandle?
    /// The buffer the island reads hand the engine for clips. It grows to
    /// the largest total a read has needed and never shrinks; a read copies
    /// out only the clips it wrote, before it returns.
    private var islandClips: [NuxIslandClip] = []

    init(executor: NuxPinnedThreadExecutor, handle: OpaquePointer) {
        self.owned = NuxieNativeOwnedHandle(
            handle,
            name: "player",
            executor: executor,
            free: nux_player_free
        )
    }

    func setDriver(_ driver: NuxieNativePlayerDriver) throws {
        var table = NuxPlayerDriver()
        table.struct_size = UInt32(MemoryLayout<NuxPlayerDriver>.size)
        table.context = driver.context
        table.drive = unsafeBitCast(driver.drive, to: type(of: table.drive))
        table.release = unsafeBitCast(driver.release, to: type(of: table.release))
        try requireOK(nux_player_driver_set(try owned.require(), &table), operation: "set player driver")
    }

    private func withStepName<T>(_ name: String?, _ body: (UnsafePointer<NuxStringView>?) throws -> T) rethrows -> T {
        guard let name else { return try body(nil) }
        return try withStringView(name) { view in
            var value = view
            return try withUnsafePointer(to: &value, body)
        }
    }

    func stepBegin(incomingScreen: String, stepName: String?) throws {
        let player = try owned.require()
        try requireOK(withStringView(incomingScreen) { incoming in
            withStepName(stepName) { nux_player_step_begin(player, incoming, $0) }
        }, operation: "begin page step")
    }

    func stepEnd(incomingScreen: String, stepName: String?) throws {
        let player = try owned.require()
        try requireOK(withStringView(incomingScreen) { incoming in
            withStepName(stepName) { nux_player_step_end(player, incoming, $0) }
        }, operation: "end page step")
    }

    func stepBeginRow(incomingKey: Data) throws {
        let player = try owned.require()
        try requireOK(withByteView(incomingKey) { nux_player_step_begin_row(player, $0) },
                      operation: "begin row step")
    }

    func stepEndRow(incomingKey: Data) throws {
        let player = try owned.require()
        try requireOK(withByteView(incomingKey) { nux_player_step_end_row(player, $0) },
                      operation: "end row step")
    }

    func stepBeginBetween(outgoingKey: Data, incomingKey: Data, stepName: String) throws {
        let player = try owned.require()
        try requireOK(withByteView(outgoingKey) { outgoing in
            withByteView(incomingKey) { incoming in
                withStringView(stepName) { nux_player_step_begin_between(player, outgoing, incoming, $0) }
            }
        }, operation: "begin step between rows")
    }

    func stepEndBetween(outgoingKey: Data, incomingKey: Data, stepName: String) throws {
        let player = try owned.require()
        try requireOK(withByteView(outgoingKey) { outgoing in
            withByteView(incomingKey) { incoming in
                withStringView(stepName) { nux_player_step_end_between(player, outgoing, incoming, $0) }
            }
        }, operation: "end step between rows")
    }

    func setKeyedRowCollapsed(list: String, key: Data, collapsed: Bool) throws {
        let player = try owned.require()
        try requireOK(withStringView(list) { name in
            withByteView(key) { nux_player_set_keyed_row_collapsed(player, name, $0, collapsed ? 1 : 0) }
        }, operation: "collapse keyed page row")
    }

    private typealias SetPlayerFlagFn = @convention(c) (OpaquePointer?, UInt8) -> UInt32

    private static let setReduceTransparencyFn: SetPlayerFlagFn? = resolvePlayerFlagSymbol("nux_player_set_reduce_transparency")

    private static func resolvePlayerFlagSymbol(_ name: String) -> SetPlayerFlagFn? {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = name.withCString({ dlsym(rtldDefault, $0) }) else {
            return nil
        }
        return unsafeBitCast(sym, to: SetPlayerFlagFn.self)
    }

    func setRowCollapsed(list: String, index: UInt32, collapsed: Bool) throws {
        let player = try owned.require()
        try requireOK(withStringView(list) {
            nux_player_set_row_collapsed(player, $0, index, collapsed ? 1 : 0)
        }, operation: "collapse page row")
    }

    func setReduceMotion(_ reduceMotion: Bool) throws {
        let player = try owned.require()
        try requireOK(nux_player_set_reduce_motion(player, reduceMotion ? 1 : 0), operation: "set player reduce motion")
    }

    func setReduceTransparency(_ reduceTransparency: Bool) throws {
        let player = try owned.require()
        guard let fn = Self.setReduceTransparencyFn else { return }
        try requireOK(fn(player, reduceTransparency ? 1 : 0), operation: "set player reduce transparency")
    }

    func info() throws -> NuxieNativePlayerInfo {
        var value = NuxPlayerInfo()
        value.struct_size = UInt32(MemoryLayout<NuxPlayerInfo>.size)
        try requireOK(nux_player_info(try owned.require(), &value), operation: "read player info")
        guard let kind = NuxieNativePlayerKind(rawValue: value.kind) else {
            throw NuxieNativeRuntimeError.invalidNativeValue("unknown player kind \(value.kind)")
        }
        return NuxieNativePlayerInfo(
            kind: kind,
            authoredIndex: value.index < 0 ? nil : value.index,
            name: try copyString(value.name, label: "player name")
        )
    }

    func step(
        inputs: [NuxieNativePlayerInput],
        pointers: [NuxieNativePointerEvent],
        focusInputs: [NuxieNativeFocusInput] = [],
        textEdits: [NuxieNativeTextEdit] = [],
        elapsedSeconds: Float,
        correlationID: UInt64,
        textRunNames: [String] = []
    ) throws -> NuxieNativePlayerStepResult {
        let stateMachine = try !focusInputs.isEmpty && info().kind == .stateMachine
        return try withNativeFocusInputs(stateMachine ? focusInputs : []) { focusBuffer in
            try withNativeTextEdits(textEdits) { textEditBuffer in
                try withNativeInputChanges(inputs) { nativeInputs in
                    let nativePointers = pointers.map {
                        NuxPlayerPointerEvent(
                            kind: $0.kind.rawValue,
                            x: $0.x,
                            y: $0.y,
                            pointer_id: $0.pointerID,
                            timestamp_seconds: $0.timestamp
                        )
                    }
                    return try nativeInputs.withUnsafeBufferPointer { inputBuffer in
                        try nativePointers.withUnsafeBufferPointer { pointerBuffer in
                            var step = NuxPlayerStep()
                            step.struct_size = UInt32(MemoryLayout<NuxPlayerStep>.size)
                            step.inputs = inputBuffer.baseAddress
                            step.input_count = inputBuffer.count
                            step.pointers = pointerBuffer.baseAddress
                            step.pointer_count = pointerBuffer.count
                            step.focus_inputs = focusBuffer.baseAddress
                            step.focus_input_count = focusBuffer.count
                            step.text_edits = textEditBuffer.baseAddress
                            step.text_edit_count = textEditBuffer.count
                            step.elapsed_seconds = elapsedSeconds
                            step.correlation_id = correlationID
                            var result: OpaquePointer?
                            let status = nux_player_step(try owned.require(), &step, &result)
                            guard let result else {
                                throw nativeFailure(status: status, operation: "step player")
                            }
                            let ownedResult = NuxieNativePlayerStepResultHandle(result)
                            let earlier = lastStep
                            lastStep = ownedResult
                            try? earlier?.close()
                            return try ownedResult.copy(callStatus: status,
                                player: try owned.require(), textRunNames: textRunNames)
                        }
                    }
                }
            }
        }
    }

    func setIslandNaturalSize(_ object: NuxieNativeSceneObject, size: CGSize?) throws {
        let player = try owned.require()
        let storage = NuxieNativeBorrowedStorage()
        defer { withExtendedLifetime(storage) {} }
        var native = storage.sceneObject(object)
        if let size {
            let width = Float(size.width)
            let height = Float(size.height)
            guard width.isFinite, height.isFinite, width >= 0, height >= 0 else {
                throw NuxieNativeRuntimeError.invalidNativeValue("island natural size must be finite and non-negative")
            }
            try requireOK(
                nux_player_island_natural_size_set(player, &native, 1, width, height),
                operation: "set island natural size"
            )
        } else {
            try requireOK(
                nux_player_island_natural_size_set(player, &native, 0, 0, 0),
                operation: "clear island natural size"
            )
        }
    }

    func textInputState(for object: NuxieNativeSceneObject) throws -> NuxieNativeTextInputState {
        let player = try owned.require()
        let step = try requireLastStep()
        let storage = NuxieNativeBorrowedStorage()
        defer { withExtendedLifetime(storage) {} }
        var native = storage.sceneObject(object)
        var state = NuxTextInputState()
        state.struct_size = UInt32(MemoryLayout<NuxTextInputState>.size)
        try requireOK(
            nux_player_text_input_state(player, step, &native, &state),
            operation: "read text input state"
        )
        let markedRange: Range<UInt32>? = state.has_marked == 1
            ? state.marked_start..<max(state.marked_start, state.marked_end)
            : nil
        return NuxieNativeTextInputState(
            renderRevision: state.render_revision,
            focused: state.focused == 1,
            obscured: state.obscured == 1,
            utf16Length: state.utf16_length,
            selectionStart: state.selection_start,
            selectionEnd: state.selection_end,
            markedRange: markedRange
        )
    }

    func textInputCaretRect(
        for object: NuxieNativeSceneObject,
        utf16Offset: UInt32
    ) throws -> NuxieNativeTextInputRect {
        let player = try owned.require()
        let step = try requireLastStep()
        let storage = NuxieNativeBorrowedStorage()
        defer { withExtendedLifetime(storage) {} }
        var native = storage.sceneObject(object)
        var rect = NuxTextInputRect()
        rect.struct_size = UInt32(MemoryLayout<NuxTextInputRect>.size)
        try requireOK(
            nux_player_text_input_caret_rect(player, step, &native, utf16Offset, &rect),
            operation: "read text input caret rect"
        )
        return NuxieNativeTextInputRect(
            rect: nuxieRect(minX: rect.min_x, minY: rect.min_y, maxX: rect.max_x, maxY: rect.max_y),
            isRightToLeft: rect.writing_direction == 1,
            containsStart: rect.contains_start == 1,
            containsEnd: rect.contains_end == 1
        )
    }

    func textInputSelectionRects(
        for object: NuxieNativeSceneObject,
        start: UInt32,
        end: UInt32
    ) throws -> [NuxieNativeTextInputRect] {
        let player = try owned.require()
        let step = try requireLastStep()
        let storage = NuxieNativeBorrowedStorage()
        defer { withExtendedLifetime(storage) {} }
        var native = storage.sceneObject(object)
        var total = 0
        try requireOK(
            nux_player_text_input_selection_rects(player, step, &native, start, end, nil, 0, &total),
            operation: "count text input selection rects"
        )
        guard total > 0 else { return [] }
        var blank = NuxTextInputRect()
        blank.struct_size = UInt32(MemoryLayout<NuxTextInputRect>.size)
        var rects = [NuxTextInputRect](repeating: blank, count: total)
        var written = 0
        let status = rects.withUnsafeMutableBufferPointer { buffer in
            nux_player_text_input_selection_rects(
                player, step, &native, start, end, buffer.baseAddress, buffer.count, &written
            )
        }
        try requireOK(status, operation: "read text input selection rects")
        let count = min(written, rects.count)
        return rects[..<count].map { rect in
            NuxieNativeTextInputRect(
                rect: nuxieRect(minX: rect.min_x, minY: rect.min_y, maxX: rect.max_x, maxY: rect.max_y),
                isRightToLeft: rect.writing_direction == 1,
                containsStart: rect.contains_start == 1,
                containsEnd: rect.contains_end == 1
            )
        }
    }

    func textInputOffset(for object: NuxieNativeSceneObject, at point: CGPoint) throws -> UInt32 {
        let player = try owned.require()
        let step = try requireLastStep()
        let storage = NuxieNativeBorrowedStorage()
        defer { withExtendedLifetime(storage) {} }
        var native = storage.sceneObject(object)
        var offset: UInt32 = 0
        try requireOK(
            nux_player_text_input_offset_at(player, step, &native, Float(point.x), Float(point.y), &offset),
            operation: "hit test text input offset"
        )
        return offset
    }

    func focusState() throws -> NuxieNativeFocusState? {
        var state = NuxPlayerFocusState()
        state.struct_size = UInt32(MemoryLayout<NuxPlayerFocusState>.size)
        let status = nux_player_focus_state(try owned.require(), &state)
        if status == NuxieNativeStatus.notFound.rawValue {
            return nil
        }
        try requireOK(status, operation: "read focus state")
        return .init(hasFocus: state.has_focus == 1, expectsKeyboardInput: state.expects_keyboard_input == 1)
    }

    func islandFrames(_ boxes: [NuxieNativeSceneObject]) throws -> [NuxieNativeIslandFrame] {
        let player = try owned.require()
        let step = try requireLastStep()
        let storage = NuxieNativeBorrowedStorage()
        defer { withExtendedLifetime(storage) {} }
        let objects = boxes.map { storage.sceneObject($0) }
        var blank = NuxIslandFrame()
        blank.struct_size = UInt32(MemoryLayout<NuxIslandFrame>.size)
        var frames = [NuxIslandFrame](repeating: blank, count: boxes.count)
        var total = 0
        func read() throws {
            let capacity = islandClips.count
            let status = objects.withUnsafeBufferPointer { objects in
                frames.withUnsafeMutableBufferPointer { frames in
                    islandClips.withUnsafeMutableBufferPointer { clips in
                        nux_player_island_frames(player, step, objects.baseAddress, objects.count,
                            frames.baseAddress, capacity == 0 ? nil : clips.baseAddress, capacity, &total)
                    }
                }
            }
            try requireOK(status, operation: "read island frames")
        }
        try read()
        if total > islandClips.count {
            var clip = NuxIslandClip()
            clip.struct_size = UInt32(MemoryLayout<NuxIslandClip>.size)
            islandClips.append(contentsOf: repeatElement(clip, count: total - islandClips.count))
            try read()
            guard total <= islandClips.count else {
                throw NuxieNativeRuntimeError.invalidNativeValue("island clip total grew within one step")
            }
        }
        var next = 0
        return try frames.map { frame in
            guard frame.struct_size == blank.struct_size else {
                throw NuxieNativeRuntimeError.invalidNativeValue("island frame size")
            }
            let first = Int(frame.clip_first)
            let count = Int(frame.clip_count)
            guard first == next, first + count <= total else {
                throw NuxieNativeRuntimeError.invalidNativeValue("island clips out of place")
            }
            next = first + count
            let clips = try islandClips[first..<(first + count)].map { clip -> NuxieNativeIslandClip in
                guard clip.struct_size == UInt32(MemoryLayout<NuxIslandClip>.size) else {
                    throw NuxieNativeRuntimeError.invalidNativeValue("island clip size")
                }
                let radii = clip.radii
                return NuxieNativeIslandClip(
                    transform: nuxieAffine(clip.transform),
                    boundedX: clip.bounded_x == 1,
                    boundedY: clip.bounded_y == 1,
                    rect: nuxieRect(minX: clip.min_x, minY: clip.min_y, maxX: clip.max_x, maxY: clip.max_y),
                    radii: [
                        CGSize(width: CGFloat(radii.0), height: CGFloat(radii.1)),
                        CGSize(width: CGFloat(radii.2), height: CGFloat(radii.3)),
                        CGSize(width: CGFloat(radii.4), height: CGFloat(radii.5)),
                        CGSize(width: CGFloat(radii.6), height: CGFloat(radii.7)),
                    ])
            }
            return NuxieNativeIslandFrame(
                renderRevision: frame.render_revision,
                worldTransform: nuxieAffine(frame.world_transform),
                frame: nuxieRect(minX: frame.frame_min_x, minY: frame.frame_min_y,
                                 maxX: frame.frame_max_x, maxY: frame.frame_max_y),
                content: nuxieRect(minX: frame.content_min_x, minY: frame.content_min_y,
                                   maxX: frame.content_max_x, maxY: frame.content_max_y),
                visible: frame.visible == 1,
                opacity: frame.opacity,
                clips: clips,
                placeable: frame.placeable == 1)
        }
    }

    func textFields(_ fields: [NuxieNativeTextFieldObjects]) throws -> [NuxieNativeTextFieldLook] {
        let player = try owned.require()
        let step = try requireLastStep()
        let storage = NuxieNativeBorrowedStorage()
        defer { withExtendedLifetime(storage) {} }
        let objects = fields.map { field -> NuxTextFieldObjects in
            var value = NuxTextFieldObjects()
            value.struct_size = UInt32(MemoryLayout<NuxTextFieldObjects>.size)
            value.field = storage.sceneObject(field.field)
            if let placeholder = field.placeholder {
                value.has_placeholder = 1
                value.placeholder = storage.sceneObject(placeholder)
            }
            return value
        }
        var blank = NuxTextFieldLook()
        blank.struct_size = UInt32(MemoryLayout<NuxTextFieldLook>.size)
        var looks = [NuxTextFieldLook](repeating: blank, count: fields.count)
        let status = objects.withUnsafeBufferPointer { objects in
            looks.withUnsafeMutableBufferPointer { looks in
                nux_player_text_fields(player, step, objects.baseAddress, objects.count, looks.baseAddress)
            }
        }
        try requireOK(status, operation: "read text fields")
        return looks.map { look in
            NuxieNativeTextFieldLook(
                renderRevision: look.render_revision,
                fontAsset: look.font_asset,
                fontFromHost: look.font_from_host == 1,
                fontSize: look.font_size,
                hasWeight: look.has_weight == 1,
                weight: look.weight,
                letterSpacing: look.letter_spacing,
                color: look.color,
                hasPlaceholder: look.has_placeholder == 1,
                placeholderColor: look.placeholder_color,
                align: look.align,
                obscured: look.obscured == 1,
                maxCharacters: look.max_characters,
                disabled: look.disabled == 1,
                valueLength: look.value_length,
                placeholderLength: look.placeholder_length)
        }
    }

    func sceneText(_ object: NuxieNativeSceneObject) throws -> String {
        let player = try owned.require()
        let step = try requireLastStep()
        let storage = NuxieNativeBorrowedStorage()
        defer { withExtendedLifetime(storage) {} }
        var native = storage.sceneObject(object)
        var length = 0
        try requireOK(nux_player_scene_text_copy(player, step, &native, nil, 0, &length),
                      operation: "size scene text")
        guard length > 0 else { return "" }
        var bytes = [UInt8](repeating: 0, count: length)
        let capacity = bytes.count
        try requireOK(bytes.withUnsafeMutableBufferPointer {
            nux_player_scene_text_copy(player, step, &native, $0.baseAddress, capacity, &length)
        }, operation: "copy scene text")
        guard length == capacity, let text = String(bytes: bytes, encoding: .utf8) else {
            throw NuxieNativeRuntimeError.invalidNativeValue("scene text")
        }
        return text
    }

    private func requireLastStep() throws -> OpaquePointer {
        guard let result = lastStep?.pointer else {
            throw NuxieNativeRuntimeError.missingHandle("player step result")
        }
        return result
    }

    func close() throws {
        let step = lastStep
        lastStep = nil
        var stepError: Error?
        do { try step?.close() } catch { stepError = error }
        try owned.close()
        if let stepError { throw stepError }
    }
    fileprivate func require() throws -> OpaquePointer { try owned.require() }
}

private final class NuxieNativePlayerStepResultHandle {
    private var result: OpaquePointer?

    init(_ result: OpaquePointer) { self.result = result }

    /// The result while it is alive: none once it has been freed.
    var pointer: OpaquePointer? { result }

    deinit {
        if let result { _ = nux_player_step_result_free(result) }
    }

    func copy(callStatus: UInt32, player: OpaquePointer, textRunNames: [String]) throws
        -> NuxieNativePlayerStepResult
    {
        guard let result else { throw NuxieNativeRuntimeError.missingHandle("player step result") }
        var resultStatus = NUX_STATUS_RUNTIME_ERROR.rawValue
        try requireOK(
            nux_player_step_result_status(result, &resultStatus),
            operation: "read player step status"
        )
        guard callStatus == resultStatus else {
            throw NuxieNativeRuntimeError.invalidNativeValue("player step status disagreement")
        }
        if resultStatus != NUX_STATUS_OK.rawValue {
            var diagnostic = NuxCapiDiagnosticView()
            diagnostic.struct_size = UInt32(MemoryLayout<NuxCapiDiagnosticView>.size)
            try requireOK(
                nux_player_step_result_diagnostic(result, &diagnostic),
                operation: "read player step diagnostic"
            )
            throw NuxieNativeRuntimeError.callFailed(try copyDiagnostic(diagnostic))
        }

        var info = NuxPlayerStepInfo()
        info.struct_size = UInt32(MemoryLayout<NuxPlayerStepInfo>.size)
        try requireOK(nux_player_step_result_info(result, &info), operation: "read player step info")

        let pointerHits = try (0..<info.pointer_result_count).map { index in
            var raw: UInt32 = 0
            try requireOK(
                nux_player_step_result_pointer(result, index, &raw),
                operation: "read pointer result"
            )
            guard let hit = NuxieNativePointerHit(rawValue: raw) else {
                throw NuxieNativeRuntimeError.invalidNativeValue("unknown pointer result \(raw)")
            }
            return hit
        }
        let stateChanges = try (0..<info.state_change_count).map { index in
            var view = NuxPlayerStateChangeView()
            view.struct_size = UInt32(MemoryLayout<NuxPlayerStateChangeView>.size)
            try requireOK(
                nux_player_step_result_state_change(result, index, &view),
                operation: "read state change"
            )
            return (
                layerIndex: view.layer_index,
                coreType: view.state_core_type,
                globalID: view.state_global_id == .max ? nil : view.state_global_id
            )
        }
        let events = try (0..<info.event_count).map { index in
            var view = NuxPlayerEventView()
            view.struct_size = UInt32(MemoryLayout<NuxPlayerEventView>.size)
            try requireOK(
                nux_player_step_result_event(result, index, &view),
                operation: "read player event"
            )
            let properties = try (0..<view.property_count).map { propertyIndex in
                var property = NuxPlayerEventPropertyView()
                property.struct_size = UInt32(MemoryLayout<NuxPlayerEventPropertyView>.size)
                try requireOK(
                    nux_player_step_result_event_property(result, index, propertyIndex, &property),
                    operation: "read player event property"
                )
                let value: NuxieNativeEventPropertyValue
                switch property.kind {
                case NUX_PLAYER_EVENT_PROPERTY_KIND_NUMBER.rawValue:
                    value = .number(property.number_value)
                case NUX_PLAYER_EVENT_PROPERTY_KIND_BOOL.rawValue:
                    value = .bool(property.bool_value)
                case NUX_PLAYER_EVENT_PROPERTY_KIND_STRING.rawValue:
                    value = .bytes(try copyData(property.string_value, label: "event string"))
                case NUX_PLAYER_EVENT_PROPERTY_KIND_COLOR.rawValue:
                    value = .color(property.color_value)
                case NUX_PLAYER_EVENT_PROPERTY_KIND_ENUM.rawValue:
                    value = .enumeration(property.integer_value)
                case NUX_PLAYER_EVENT_PROPERTY_KIND_TRIGGER.rawValue:
                    value = .trigger
                default:
                    throw NuxieNativeRuntimeError.invalidNativeValue(
                        "unknown event property kind \(property.kind)"
                    )
                }
                return NuxieNativeEventProperty(
                    name: try copyString(property.name, label: "event property name"),
                    value: value
                )
            }
            var sourceInstanceID: UInt64 = 0
            let sourceStatus = nux_player_step_result_event_view_model_instance(
                result, index, &sourceInstanceID
            )
            if sourceStatus != NUX_STATUS_NOT_FOUND.rawValue {
                try requireOK(sourceStatus, operation: "read player event source")
            }
            return NuxieNativeEvent(
                localIndex: view.event_local_index,
                coreType: view.event_core_type,
                name: try copyString(view.name, label: "event name"),
                url: try copyString(view.url, label: "event URL"),
                target: try copyString(view.target, label: "event target"),
                delay: view.seconds_delay,
                properties: properties,
                sourceViewModelInstanceID: sourceStatus == NUX_STATUS_NOT_FOUND.rawValue
                    ? nil : sourceInstanceID
            )
        }
        let hostCommands = try (0..<info.host_command_count).map { index in
            var view = NuxHostCommandView()
            view.struct_size = UInt32(MemoryLayout<NuxHostCommandView>.size)
            try requireOK(
                nux_player_step_result_host_command(result, index, &view),
                operation: "read host command"
            )
            return NuxieNativeHostCommand(
                name: try copyString(view.name, label: "host command name"),
                value: try copyHostValue(result: result, index: view.root_value_index, depth: 0)
            )
        }
        let viewModelChanges = try (0..<info.view_model_change_count).map { index in
            try copyViewModelChange(
                result: result,
                index: index,
                read: nux_player_step_result_view_model_change,
                readListItem: nux_player_step_result_view_model_change_list_item
            )
        }
        let focusResults = try (0..<info.focus_input_result_count).map { index in
            var value: UInt32 = 0
            try requireOK(nux_player_step_result_focus_input(result, index, &value), operation: "read focus input result")
            return value == 1
        }
        let takenPointers = try (0..<info.taken_pointer_count).map { index in
            var pointer: Int32 = 0
            try requireOK(nux_player_step_result_taken_pointer(result, index, &pointer),
                          operation: "read taken pointer")
            return pointer
        }
        let swipes = try (0..<info.swipe_count).map { index -> NuxieNativeSwipe in
            var swipe = NuxPlayerSwipe()
            swipe.struct_size = UInt32(MemoryLayout<NuxPlayerSwipe>.size)
            try requireOK(nux_player_step_result_swipe(result, index, &swipe),
                          operation: "read player swipe")
            let direction: NuxieNativeSwipeDirection
            switch swipe.direction {
            case UInt32(NUX_PLAYER_SWIPE_DIRECTION_RIGHT): direction = .right
            case UInt32(NUX_PLAYER_SWIPE_DIRECTION_LEFT): direction = .left
            case UInt32(NUX_PLAYER_SWIPE_DIRECTION_DOWN): direction = .down
            case UInt32(NUX_PLAYER_SWIPE_DIRECTION_UP): direction = .up
            default:
                throw NuxieNativeRuntimeError.invalidNativeValue("unknown swipe direction \(swipe.direction)")
            }
            guard swipe.path_len == 0 || swipe.path != nil else {
                throw NuxieNativeRuntimeError.invalidNativeValue("null swipe path with nonzero length")
            }
            let path: [NuxieNativeSceneObject.PathSegment] = (0..<swipe.path_len).map { at in
                let segment = swipe.path![at]
                return .init(artboardGlobalID: segment.artboard_global_id, localID: segment.local_id)
            }
            guard swipe.row_key_count == 0 || swipe.row_keys != nil else {
                throw NuxieNativeRuntimeError.invalidNativeValue("null swipe row keys with nonzero length")
            }
            let rowKeys: [NuxieNativeSceneObject.RowKey] = try (0..<swipe.row_key_count).map { at in
                let row = swipe.row_keys![at]
                let key = try copyData(row.key, label: "swipe row key")
                return .init(artboardGlobalID: row.artboard_global_id, hostLocalID: row.host_local_id, key: key)
            }
            let objectKind = swipe.object.kind
            let createdID = objectKind == UInt32(NUX_SCENE_COMMAND_OBJECT_ID) ? swipe.object.value : 0
            let object = NuxieNativeSceneObject(
                localID: Int(truncatingIfNeeded: swipe.object.value),
                path: path,
                rowKeys: rowKeys,
                createdID: createdID,
                objectKind: objectKind
            )
            return NuxieNativeSwipe(direction: direction, object: object)
        }
        let presses = try (0..<info.press_count).map { index -> NuxieNativePress in
            var view = NuxPlayerPress()
            view.struct_size = UInt32(MemoryLayout<NuxPlayerPress>.size)
            try requireOK(nux_player_step_result_press(result, index, &view),
                          operation: "read player press")
            let kind: NuxieNativePressKind
            switch view.kind {
            case UInt32(NUX_PLAYER_PRESS_TAP):
                kind = .tap
            case UInt32(NUX_PLAYER_PRESS_CHANGE):
                kind = .change
            case UInt32(NUX_PLAYER_PRESS_SUBMIT):
                kind = .submit
            case UInt32(NUX_PLAYER_PRESS_SLIDE):
                kind = .slide
            default:
                throw NuxieNativeRuntimeError.invalidNativeValue(
                    "unknown player press kind \(view.kind)"
                )
            }
            let text = view.has_text ? try copyString(view.text, label: "press text") : nil
            guard view.path_len == 0 || view.path != nil else {
                throw NuxieNativeRuntimeError.invalidNativeValue("null press path with nonzero length")
            }
            let path = (0..<view.path_len).map { segmentIndex -> NuxieNativeSceneObject.PathSegment in
                let segment = view.path![segmentIndex]
                return NuxieNativeSceneObject.PathSegment(
                    artboardGlobalID: segment.artboard_global_id,
                    localID: segment.local_id
                )
            }
            guard view.row_key_count == 0 || view.row_keys != nil else {
                throw NuxieNativeRuntimeError.invalidNativeValue("null press row keys with nonzero count")
            }
            let rowKeys = try (0..<view.row_key_count).map { rowIndex -> NuxieNativeSceneObject.RowKey in
                let row = view.row_keys![rowIndex]
                let key = try copyData(row.key, label: "press row key")
                return NuxieNativeSceneObject.RowKey(
                    artboardGlobalID: row.artboard_global_id,
                    hostLocalID: row.host_local_id,
                    key: key
                )
            }
            return NuxieNativePress(
                kind: kind,
                object: NuxieNativeCommandObject(kind: view.object.kind, value: view.object.value),
                text: text,
                path: path,
                rowKeys: rowKeys,
                value: view.value
            )
        }
        let presentationDrags = try (0..<info.presentation_drag_count).map { index -> NuxieNativePresentationDrag in
            var view = NuxPlayerPresentationDrag()
            view.struct_size = UInt32(MemoryLayout<NuxPlayerPresentationDrag>.size)
            try requireOK(nux_player_step_result_presentation_drag(result, index, &view),
                          operation: "read presentation drag")
            let phase: NuxieNativePresentationDragPhase
            switch view.phase {
            case UInt32(NUX_PLAYER_PRESENTATION_DRAG_BEGIN): phase = .begin
            case UInt32(NUX_PLAYER_PRESENTATION_DRAG_SCRUB): phase = .scrub
            case UInt32(NUX_PLAYER_PRESENTATION_DRAG_RELEASE): phase = .release
            case UInt32(NUX_PLAYER_PRESENTATION_DRAG_CANCEL): phase = .cancel
            default:
                throw NuxieNativeRuntimeError.invalidNativeValue("unknown presentation drag phase \(view.phase)")
            }
            return NuxieNativePresentationDrag(
                phase: phase,
                progress: view.progress,
                velocity: view.velocity,
                commit: view.commit
            )
        }
        // Whether nothing in the player needs another step, apart from
        // `keep_going`. A runtime that cannot say is read as not settled.
        var scheduling = NuxPlayerSchedulingInfo()
        scheduling.struct_size = UInt32(MemoryLayout<NuxPlayerSchedulingInfo>.size)
        let settled = nux_player_step_result_scheduling(result, &scheduling) == NUX_STATUS_OK.rawValue
            && scheduling.settled
        return NuxieNativePlayerStepResult(
            keepGoing: info.keep_going,
            settled: settled,
            pointerHits: pointerHits,
            stateChanges: stateChanges,
            events: events,
            presses: presses,
            hostCommands: hostCommands,
            viewModelChanges: viewModelChanges,
            textGeometry: copyTextGeometry(player: player, names: textRunNames),
            focusResults: focusResults,
            takenPointers: takenPointers,
            swipes: swipes,
            presentationDrags: presentationDrags
        )
    }

    private func copyTextGeometry(player: OpaquePointer, names: [String])
        -> NuxieNativeTextGeometryCapture
    {
        guard !names.isEmpty else { return .notRequested }
        guard let result else { return .failed(.missingHandle("player step result")) }
        do {
            var copied: [String: NuxieNativeTextRunGeometry] = [:]
            for name in names {
                guard copied[name] == nil else {
                    throw NuxieNativeRuntimeError.invalidNativeValue("duplicate requested text run")
                }
                var raw = NuxTextRunGeometry()
                raw.struct_size = UInt32(MemoryLayout<NuxTextRunGeometry>.size)
                try requireOK(withStringView(name) {
                    nux_player_text_run_geometry(player, result, $0, &raw)
                }, operation: "copy text run geometry")
                func transform(_ value: (Float, Float, Float, Float, Float, Float)) -> CGAffineTransform {
                    CGAffineTransform(a: CGFloat(value.0), b: CGFloat(value.1),
                        c: CGFloat(value.2), d: CGFloat(value.3),
                        tx: CGFloat(value.4), ty: CGFloat(value.5))
                }
                let layout: NuxieNativeTextLayout? = raw.has_layout_ancestor == 1
                    ? .init(transform: transform(raw.layout_ancestor_transform),
                        bounds: CGRect(x: CGFloat(raw.layout_ancestor_min_x),
                            y: CGFloat(raw.layout_ancestor_min_y),
                            width: CGFloat(raw.layout_ancestor_max_x - raw.layout_ancestor_min_x),
                            height: CGFloat(raw.layout_ancestor_max_y - raw.layout_ancestor_min_y)))
                    : nil
                copied[name] = NuxieNativeTextRunGeometry(renderRevision: raw.render_revision,
                    worldTransform: transform(raw.world_transform),
                    contentTransform: transform(raw.content_transform),
                    textBounds: CGRect(x: CGFloat(raw.min_x), y: CGFloat(raw.min_y),
                        width: CGFloat(raw.max_x - raw.min_x),
                        height: CGFloat(raw.max_y - raw.min_y)),
                    layout: layout,
                    firstBaseline: raw.has_first_baseline == 1 ? CGFloat(raw.first_baseline) : nil)
            }
            return .captured(copied)
        } catch let error as NuxieNativeRuntimeError {
            return .failed(error)
        } catch {
            return .failed(.invalidNativeValue("text geometry capture failed"))
        }
    }

    func close() throws {
        guard let result else { return }
        let status = nux_player_step_result_free(result)
        if status == NUX_STATUS_OK.rawValue || status == NUX_STATUS_RUNTIME_ERROR.rawValue {
            self.result = nil
        }
        try requireOK(status, operation: "free player step result")
    }
}

private final class NuxieNativeViewModelHandle: @unchecked Sendable {
    fileprivate let owned: NuxieNativeOwnedHandle

    init(executor: NuxPinnedThreadExecutor, handle: OpaquePointer) {
        self.owned = NuxieNativeOwnedHandle(
            handle,
            name: "view model",
            executor: executor,
            free: nux_view_model_instance_free
        )
    }

    func reference() throws -> NuxieNativeViewModelReference {
        var identity: UInt64 = 0
        try requireOK(
            nux_view_model_instance_identity(try owned.require(), &identity),
            operation: "read view model identity"
        )
        guard let reference = NuxieNativeViewModelReference(rawValue: identity) else {
            throw NuxieNativeRuntimeError.invalidNativeValue(
                "view model identity must be positive"
            )
        }
        return reference
    }

    func snapshot() throws -> NuxieNativeViewModelSnapshot {
        var snapshot: OpaquePointer?
        try requireOK(
            nux_view_model_instance_snapshot(try owned.require(), &snapshot),
            operation: "snapshot view model"
        )
        guard let snapshot else { throw NuxieNativeRuntimeError.missingHandle("view model snapshot") }
        defer { _ = nux_view_model_snapshot_free(snapshot) }
        var info = NuxViewModelSnapshotInfo()
        info.struct_size = UInt32(MemoryLayout<NuxViewModelSnapshotInfo>.size)
        try requireOK(
            nux_view_model_snapshot_info(snapshot, &info),
            operation: "read view model snapshot info"
        )
        let instances = try (0..<info.instance_count).map { index in
            var view = NuxViewModelSnapshotInstanceView()
            view.struct_size = UInt32(MemoryLayout<NuxViewModelSnapshotInstanceView>.size)
            try requireOK(
                nux_view_model_snapshot_instance(snapshot, index, &view),
                operation: "read view model snapshot instance"
            )
            let end = try checkedEnd(start: view.first_value, count: view.value_count)
            return NuxieNativeViewModelSnapshot.Instance(
                id: view.instance_id,
                schemaIndex: view.schema_index,
                valueRange: view.first_value..<end
            )
        }
        let values = try (0..<info.value_count).map { index in
            var view = NuxViewModelSnapshotValueView()
            view.struct_size = UInt32(MemoryLayout<NuxViewModelSnapshotValueView>.size)
            try requireOK(
                nux_view_model_snapshot_value(snapshot, index, &view),
                operation: "read view model snapshot value"
            )
            let listItems = try (0..<view.list_item_count).map { itemOffset in
                let itemIndex = try checkedEnd(start: view.first_list_item, count: itemOffset)
                var identity: UInt64 = 0
                try requireOK(
                    nux_view_model_snapshot_list_item(snapshot, itemIndex, &identity),
                    operation: "read view model list item"
                )
                return identity
            }
            return NuxieNativeViewModelSnapshot.Value(
                ownerInstanceID: view.owner_instance_id,
                propertyIndex: view.property_index,
                name: try copyString(view.name, label: "view model property name"),
                value: try copyViewModelValue(
                    kind: view.kind,
                    bytes: view.bytes_value,
                    number: view.number_value,
                    integer: view.integer_value,
                    bool: view.bool_value,
                    referencedInstance: view.referenced_instance_id,
                    listItems: listItems
                )
            )
        }
        return NuxieNativeViewModelSnapshot(
            rootInstanceID: info.root_instance_id,
            instances: instances,
            values: values
        )
    }

    func setNumber(
        _ value: Float,
        path: String,
        correlationID: UInt64
    ) throws -> NuxieNativeViewModelMutationResult {
        try withStringView(path) { pathView in
            var mutation = NuxViewModelMutation()
            mutation.kind = NUX_VIEW_MODEL_MUTATION_KIND_SET_NUMBER.rawValue
            mutation.instance = try owned.require()
            mutation.path = pathView
            mutation.number_value = value
            return try withUnsafePointer(to: &mutation) { mutationPointer in
                var batch = NuxViewModelMutationBatch()
                batch.struct_size = UInt32(MemoryLayout<NuxViewModelMutationBatch>.size)
                batch.mutations = mutationPointer
                batch.mutation_count = 1
                batch.correlation_id = correlationID
                var result: OpaquePointer?
                let callStatus = nux_view_model_mutate(&batch, &result)
                guard let result else {
                    throw nativeFailure(status: callStatus, operation: "mutate view model")
                }
                defer { _ = nux_view_model_mutation_result_free(result) }
                var info = NuxViewModelMutationResultInfo()
                info.struct_size = UInt32(MemoryLayout<NuxViewModelMutationResultInfo>.size)
                try requireOK(
                    nux_view_model_mutation_result_info(result, &info),
                    operation: "read mutation result"
                )
                guard callStatus == info.status else {
                    throw NuxieNativeRuntimeError.invalidNativeValue("mutation status disagreement")
                }
                if callStatus != NUX_STATUS_OK.rawValue {
                    throw NuxieNativeRuntimeError.callFailed(
                        NuxieNativeDiagnostic(
                            status: NuxieNativeStatus(rawValue: info.status),
                            code: try copyString(info.code, label: "mutation code"),
                            message: try copyString(info.message, label: "mutation message")
                        )
                    )
                }
                let changes = try (0..<info.change_count).map { index in
                    try copyViewModelChange(
                        result: result,
                        index: index,
                        read: nux_view_model_mutation_result_change,
                        readListItem: nux_view_model_mutation_result_change_list_item
                    )
                }
                return NuxieNativeViewModelMutationResult(
                    appliedCount: info.applied_count,
                    correlationID: info.correlation_id,
                    changes: changes
                )
            }
        }
    }

    static func mutate(
        _ mutations: [NuxieNativeViewModelMutation],
        correlationID: UInt64,
        resolve: (NuxieNativeViewModelReference) throws -> NuxieNativeViewModelHandle
    ) throws -> NuxieNativeViewModelMutationResult {
        let storage = NuxieNativeBorrowedStorage()
        var native: [NuxViewModelMutation] = []
        native.reserveCapacity(mutations.count)

        for mutation in mutations {
            var item = NuxViewModelMutation()
            let instance: NuxieNativeViewModelReference
            let path: String
            switch mutation {
            case .setString(let owner, let propertyPath, let value):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_SET_STRING.rawValue
                item.bytes_value = storage.byteView(value)
            case .setNumber(let owner, let propertyPath, let value):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_SET_NUMBER.rawValue
                item.number_value = value
            case .setBool(let owner, let propertyPath, let value):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_SET_BOOL.rawValue
                item.bool_value = value ? 1 : 0
            case .setColor(let owner, let propertyPath, let value):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_SET_COLOR.rawValue
                item.integer_value = UInt64(value)
            case .setEnumeration(let owner, let propertyPath, let value):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_SET_ENUM.rawValue
                item.integer_value = value
            case .fireTrigger(let owner, let propertyPath):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_FIRE_TRIGGER.rawValue
            case .setListIndex(let owner, let propertyPath, let value):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_SET_LIST_INDEX.rawValue
                item.integer_value = value
            case .setImage(let owner, let propertyPath, let value):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_SET_IMAGE.rawValue
                item.integer_value = value
            case .setViewModel(let owner, let propertyPath, let value):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_SET_VIEW_MODEL.rawValue
                item.related_instance = try resolve(value).owned.require()
            case .listInsert(let owner, let propertyPath, let index, let value):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_LIST_INSERT.rawValue
                item.index = index
                item.related_instance = try resolve(value).owned.require()
            case .listRemove(let owner, let propertyPath, let index):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_LIST_REMOVE.rawValue
                item.index = index
            case .listSwap(let owner, let propertyPath, let first, let second):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_LIST_SWAP.rawValue
                item.index = first
                item.second_index = second
            case .listMove(let owner, let propertyPath, let from, let to):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_LIST_MOVE.rawValue
                item.index = from
                item.second_index = to
            case .listSet(let owner, let propertyPath, let index, let value):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_LIST_SET.rawValue
                item.index = index
                item.related_instance = try resolve(value).owned.require()
            case .listClear(let owner, let propertyPath):
                instance = owner
                path = propertyPath
                item.kind = NUX_VIEW_MODEL_MUTATION_KIND_LIST_CLEAR.rawValue
            }
            guard item.index >= 0, item.second_index >= 0 else {
                throw NuxieNativeRuntimeError.invalidNativeValue(
                    "view model list indices must be nonnegative"
                )
            }
            item.instance = try resolve(instance).owned.require()
            item.path = storage.stringView(path)
            native.append(item)
        }

        return try native.withUnsafeBufferPointer { buffer in
            var batch = NuxViewModelMutationBatch()
            batch.struct_size = UInt32(MemoryLayout<NuxViewModelMutationBatch>.size)
            batch.mutations = buffer.baseAddress
            batch.mutation_count = buffer.count
            batch.correlation_id = correlationID
            var result: OpaquePointer?
            let callStatus = nux_view_model_mutate(&batch, &result)
            guard let result else {
                throw nativeFailure(status: callStatus, operation: "mutate view model")
            }
            defer { _ = nux_view_model_mutation_result_free(result) }
            var info = NuxViewModelMutationResultInfo()
            info.struct_size = UInt32(MemoryLayout<NuxViewModelMutationResultInfo>.size)
            try requireOK(
                nux_view_model_mutation_result_info(result, &info),
                operation: "read mutation result"
            )
            guard callStatus == info.status else {
                throw NuxieNativeRuntimeError.invalidNativeValue(
                    "mutation status disagreement"
                )
            }
            if callStatus != NUX_STATUS_OK.rawValue {
                throw NuxieNativeRuntimeError.callFailed(
                    NuxieNativeDiagnostic(
                        status: NuxieNativeStatus(rawValue: info.status),
                        code: try copyString(info.code, label: "mutation code"),
                        message: try copyString(info.message, label: "mutation message")
                    )
                )
            }
            let changes = try (0..<info.change_count).map { index in
                try copyViewModelChange(
                    result: result,
                    index: index,
                    read: nux_view_model_mutation_result_change,
                    readListItem: nux_view_model_mutation_result_change_list_item
                )
            }
            return NuxieNativeViewModelMutationResult(
                appliedCount: info.applied_count,
                correlationID: info.correlation_id,
                changes: changes
            )
        }
    }

    func close() throws { try owned.close() }
}

private final class NuxieNativeRendererHandle: @unchecked Sendable {
    private let owned: NuxieNativeOwnedHandle

    init(
        executor: NuxPinnedThreadExecutor,
        pixelWidth: UInt32,
        pixelHeight: UInt32
    ) throws {
        ExperienceRuntimeFontFallbackProvider.install()
        var renderer: OpaquePointer?
        var result: OpaquePointer?
        let status = nux_renderer_new_metal(pixelWidth, pixelHeight, &renderer, &result)
        try NuxieNativeCapiResultHandle.consume(callStatus: status, result: &result)
        guard let renderer else { throw NuxieNativeRuntimeError.missingHandle("Metal renderer") }
        self.owned = NuxieNativeOwnedHandle(
            renderer,
            name: "Metal renderer",
            executor: executor,
            free: nux_renderer_free
        )
    }

    func require() throws -> OpaquePointer { try owned.require() }

    func copyDevice() throws -> NuxieNativeMetalDevice {
        var rawDevice: UnsafeMutableRawPointer?
        var result: OpaquePointer?
        let status = nux_renderer_copy_metal_device(try owned.require(), &rawDevice, &result)
        try NuxieNativeCapiResultHandle.consume(callStatus: status, result: &result)
        guard let rawDevice else { throw NuxieNativeRuntimeError.missingHandle("Metal device") }
        let object = Unmanaged<AnyObject>.fromOpaque(rawDevice).takeRetainedValue()
        guard let device = object as? any MTLDevice else {
            throw NuxieNativeRuntimeError.invalidNativeValue("copied device is not an MTLDevice")
        }
        return NuxieNativeMetalDevice(value: device)
    }

    func resize(pixelWidth: UInt32, pixelHeight: UInt32) throws -> NuxieNativeRendererOutcome {
        var outcome = NuxRendererOutcome()
        outcome.struct_size = UInt32(MemoryLayout<NuxRendererOutcome>.size)
        var result: OpaquePointer?
        let status = nux_renderer_resize(
            try owned.require(),
            pixelWidth,
            pixelHeight,
            &outcome,
            &result
        )
        try NuxieNativeCapiResultHandle.consume(callStatus: status, result: &result)
        return try copyRendererOutcome(outcome)
    }

    func render(
        player: NuxieNativePlayerHandle,
        layoutScaleFactor: Float,
        drawable: NuxieNativeDrawableState,
        clearColor: UInt32,
        readback: NuxieNativeFrameReadback?,
        completion: (@Sendable () -> Void)?
    ) throws -> NuxieNativeRendererOutcome {
        let renderer = try owned.require()
        let player = try player.require()
        var operation = NuxMetalRenderOperation()
        operation.struct_size = UInt32(MemoryLayout<NuxMetalRenderOperation>.size)
        switch drawable {
        case .available(let drawable):
            operation.drawable_state = UInt32(NUX_METAL_DRAWABLE_STATE_AVAILABLE)
            operation.drawable = Unmanaged.passUnretained(drawable.value as AnyObject).toOpaque()
        case .timeout:
            operation.drawable_state = UInt32(NUX_METAL_DRAWABLE_STATE_TIMEOUT)
        case .occluded:
            operation.drawable_state = UInt32(NUX_METAL_DRAWABLE_STATE_OCCLUDED)
        }
        operation.clear_color = clearColor
        operation.fit = UInt32(NUX_RENDERER_FIT_LAYOUT)
        operation.layout_scale_factor = layoutScaleFactor
        if let readback {
            operation.readback_buffer = Unmanaged.passUnretained(readback.buffer as AnyObject).toOpaque()
            operation.readback_bytes_per_row = readback.bytesPerRow
        }
        if let completion {
            let box = Unmanaged.passRetained(NuxieNativeRendererCompletion(completion))
            operation.completion_context = box.toOpaque()
            operation.completion_callback = { context in
                guard let context else { return }
                Unmanaged<NuxieNativeRendererCompletion>
                    .fromOpaque(context)
                    .takeRetainedValue()
                    .call()
            }
        }
        var outcome = NuxRendererOutcome()
        outcome.struct_size = UInt32(MemoryLayout<NuxRendererOutcome>.size)
        var result: OpaquePointer?
        let status = withExtendedLifetime((drawable, readback)) {
            nux_renderer_render_player(
                renderer,
                player,
                &operation,
                &outcome,
                &result
            )
        }
        if status == NUX_STATUS_OK.rawValue {
            guard result == nil else {
                defer { _ = nux_capi_result_free(result) }
                throw NuxieNativeRuntimeError.invalidNativeValue(
                    "successful renderer call unexpectedly allocated a result"
                )
            }
        } else {
            try NuxieNativeCapiResultHandle.consume(callStatus: status, result: &result)
        }
        return try copyRendererOutcome(outcome)
    }

    func close() throws { try owned.close() }
}

private final class NuxieNativeRendererCompletion: @unchecked Sendable {
    private let callback: @Sendable () -> Void

    init(_ callback: @escaping @Sendable () -> Void) {
        self.callback = callback
    }

    func call() {
        callback()
    }
}

private func nativeFailure(status: UInt32, operation: String) -> NuxieNativeRuntimeError {
    NuxieNativeRuntimeError.callFailed(
        NuxieNativeDiagnostic(
            status: NuxieNativeStatus(rawValue: status),
            code: "nux_capi.\(operation.replacingOccurrences(of: " ", with: "_"))",
            message: "\(operation) returned status \(status)"
        )
    )
}

/// A matrix the engine gives as [a, b, c, d, tx, ty].
private func nuxieAffine(_ value: (Float, Float, Float, Float, Float, Float)) -> CGAffineTransform {
    CGAffineTransform(a: CGFloat(value.0), b: CGFloat(value.1), c: CGFloat(value.2), d: CGFloat(value.3),
                      tx: CGFloat(value.4), ty: CGFloat(value.5))
}

/// A rectangle the engine gives as its least and greatest corners.
private func nuxieRect(minX: Float, minY: Float, maxX: Float, maxY: Float) -> CGRect {
    CGRect(x: CGFloat(minX), y: CGFloat(minY), width: CGFloat(maxX - minX), height: CGFloat(maxY - minY))
}

private func requireOK(_ status: UInt32, operation: String) throws {
    guard status == NUX_STATUS_OK.rawValue else {
        throw nativeFailure(status: status, operation: operation)
    }
}

private func copyDiagnostic(_ view: NuxCapiDiagnosticView) throws -> NuxieNativeDiagnostic {
    NuxieNativeDiagnostic(
        status: NuxieNativeStatus(rawValue: view.status),
        code: try copyString(view.code, label: "diagnostic code"),
        message: try copyString(view.message, label: "diagnostic message")
    )
}

private func copyString(_ view: NuxStringView, label: String) throws -> String {
    guard view.len == 0 || view.data != nil else {
        throw NuxieNativeRuntimeError.invalidNativeValue("null \(label) with nonzero length")
    }
    guard let data = view.data, view.len > 0 else { return "" }
    let bytes = UnsafeRawPointer(data).assumingMemoryBound(to: UInt8.self)
    guard let value = String(
        bytes: UnsafeBufferPointer(start: bytes, count: view.len),
        encoding: .utf8
    ) else {
        throw NuxieNativeRuntimeError.invalidNativeValue("non-UTF-8 \(label)")
    }
    return value
}

private func copyData(_ view: NuxByteView, label: String) throws -> Data {
    guard view.len == 0 || view.data != nil else {
        throw NuxieNativeRuntimeError.invalidNativeValue("null \(label) with nonzero length")
    }
    guard let bytes = view.data, view.len > 0 else { return Data() }
    return Data(bytes: bytes, count: view.len)
}

private func withStringView<T>(
    _ value: String,
    _ operation: (NuxStringView) throws -> T
) rethrows -> T {
    try value.utf8CString.withUnsafeBufferPointer { buffer in
        let count = max(0, buffer.count - 1)
        return try operation(NuxStringView(data: buffer.baseAddress, len: count))
    }
}

/// `value`'s bytes as a byte view for the length of `operation`. Empty
/// bytes are a null pointer with no length.
private func withByteView<T>(
    _ value: Data,
    _ operation: (NuxByteView) throws -> T
) rethrows -> T {
    guard !value.isEmpty else { return try operation(NuxByteView(data: nil, len: 0)) }
    return try value.withUnsafeBytes { raw in
        try operation(NuxByteView(data: raw.bindMemory(to: UInt8.self).baseAddress, len: raw.count))
    }
}

/// Owns the buffers borrowed by one synchronous fixed-stride C batch.
private final class NuxieNativeBorrowedStorage {
    private var strings: [UnsafeMutablePointer<CChar>] = []
    private var bytes: [UnsafeMutablePointer<UInt8>] = []
    private var releases: [() -> Void] = []

    deinit {
        strings.forEach { $0.deallocate() }
        bytes.forEach { $0.deallocate() }
        releases.forEach { $0() }
    }

    func stringView(_ value: String) -> NuxStringView {
        let source = Array(value.utf8)
        guard !source.isEmpty else { return NuxStringView(data: nil, len: 0) }
        let pointer = UnsafeMutablePointer<CChar>.allocate(capacity: source.count)
        for (index, byte) in source.enumerated() {
            pointer[index] = CChar(bitPattern: byte)
        }
        strings.append(pointer)
        return NuxStringView(data: UnsafePointer(pointer), len: source.count)
    }

    /// `values` copied into memory that lives as long as this storage.
    func array<Element>(_ values: [Element]) -> UnsafePointer<Element>? {
        guard !values.isEmpty else { return nil }
        let pointer = UnsafeMutablePointer<Element>.allocate(capacity: values.count)
        pointer.initialize(from: values, count: values.count)
        releases.append {
            pointer.deinitialize(count: values.count)
            pointer.deallocate()
        }
        return UnsafePointer(pointer)
    }

    /// `object` as the engine's `NuxSceneObject`, its path, row keys and key
    /// bytes living as long as this storage.
    func sceneObject(_ object: NuxieNativeSceneObject) -> NuxSceneObject {
        var native = NuxSceneObject()
        native.struct_size = UInt32(MemoryLayout<NuxSceneObject>.size)
        native.local_id = object.localID
        native.path = array(object.path.map {
            NuxScenePathSegment(artboard_global_id: $0.artboardGlobalID, local_id: $0.localID)
        })
        native.path_len = object.path.count
        native.row_keys = array(object.rowKeys.map {
            NuxSceneRowKey(artboard_global_id: $0.artboardGlobalID, host_local_id: $0.hostLocalID,
                           key: byteView($0.key))
        })
        native.row_key_count = object.rowKeys.count
        native.created_id = object.createdID
        native.object_kind = object.objectKind
        return native
    }

    func byteView(_ value: Data) -> NuxByteView {
        guard !value.isEmpty else { return NuxByteView(data: nil, len: 0) }
        let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: value.count)
        value.copyBytes(to: pointer, count: value.count)
        bytes.append(pointer)
        return NuxByteView(data: UnsafePointer(pointer), len: value.count)
    }
}

private func withNativeFocusInputs<T>(
    _ inputs: [NuxieNativeFocusInput],
    _ operation: (UnsafeBufferPointer<NuxPlayerFocusInput>) throws -> T
) throws -> T {
    guard inputs.count <= NuxieNativeFocusLimits.inputsPerStep else {
        throw NuxieNativeRuntimeError.invalidNativeValue("too many focus inputs")
    }
    let storage = NuxieNativeBorrowedStorage()
    defer { withExtendedLifetime(storage) {} }
    var textBytes = 0
    let native = try inputs.map { input in
        var value = NuxPlayerFocusInput()
        switch input {
        case .next: value.kind = NUX_PLAYER_FOCUS_KIND_NEXT.rawValue
        case .previous: value.kind = NUX_PLAYER_FOCUS_KIND_PREVIOUS.rawValue
        case .clear: value.kind = NUX_PLAYER_FOCUS_KIND_CLEAR.rawValue
        case .key(let code, let modifiers, let pressed, let repeated):
            guard modifiers <= 15 else {
                throw NuxieNativeRuntimeError.invalidNativeValue("invalid focus modifiers")
            }
            value.kind = NUX_PLAYER_FOCUS_KIND_KEY.rawValue
            value.key_code = UInt32(code)
            value.modifiers = UInt32(modifiers)
            value.pressed = pressed ? 1 : 0
            value.repeat = repeated ? 1 : 0
        case .text(let text):
            let count = text.utf8.count
            guard count <= NuxieNativeFocusLimits.textBytesPerInput,
                  textBytes <= NuxieNativeFocusLimits.textBytesPerStep - count else {
                throw NuxieNativeRuntimeError.invalidNativeValue("focus text exceeds step limits")
            }
            textBytes += count
            value.kind = NUX_PLAYER_FOCUS_KIND_TEXT.rawValue
            value.text = storage.stringView(text)
        }
        return value
    }
    return try native.withUnsafeBufferPointer(operation)
}

private func withNativeTextEdits<T>(
    _ edits: [NuxieNativeTextEdit],
    _ operation: (UnsafeBufferPointer<NuxPlayerTextEdit>) throws -> T
) throws -> T {
    guard edits.count <= Int(NUX_PLAYER_STEP_MAX_TEXT_EDITS) else {
        throw NuxieNativeRuntimeError.invalidNativeValue("too many text edits")
    }
    let storage = NuxieNativeBorrowedStorage()
    defer { withExtendedLifetime(storage) {} }
    var textBytes = 0
    let native = try edits.map { edit -> NuxPlayerTextEdit in
        var value = NuxPlayerTextEdit()
        value.struct_size = UInt32(MemoryLayout<NuxPlayerTextEdit>.size)
        value.target = storage.sceneObject(edit.target)
        value.kind = edit.kind.rawValue
        value.range_start = edit.rangeStart
        value.range_end = edit.rangeEnd
        value.sel_start = edit.selectionStart
        value.sel_end = edit.selectionEnd
        if edit.kind == .replace || edit.kind == .mark {
            let count = edit.text.utf8.count
            guard count <= NuxieNativeFocusLimits.textBytesPerInput,
                  textBytes <= NuxieNativeFocusLimits.textBytesPerStep - count else {
                throw NuxieNativeRuntimeError.invalidNativeValue("text edit exceeds step limits")
            }
            textBytes += count
            value.text = storage.stringView(edit.text)
        }
        return value
    }
    return try native.withUnsafeBufferPointer(operation)
}

private func withNativeInputChanges<T>(
    _ inputs: [NuxieNativePlayerInput],
    _ operation: ([NuxPlayerInputChange]) throws -> T
) rethrows -> T {
    var native = Array(repeating: NuxPlayerInputChange(), count: inputs.count)

    func bind(_ index: Int) throws -> T {
        guard index < inputs.count else { return try operation(native) }
        let name: String
        switch inputs[index] {
        case .bool(let value, _), .number(let value, _), .trigger(let value): name = value
        }
        return try withStringView(name) { view in
            native[index].name = view
            switch inputs[index] {
            case .bool(_, let value):
                native[index].kind = NUX_PLAYER_INPUT_KIND_BOOL.rawValue
                native[index].bool_value = value ? 1 : 0
            case .number(_, let value):
                native[index].kind = NUX_PLAYER_INPUT_KIND_NUMBER.rawValue
                native[index].number_value = value
            case .trigger:
                native[index].kind = NUX_PLAYER_INPUT_KIND_TRIGGER.rawValue
            }
            return try bind(index + 1)
        }
    }

    return try bind(0)
}

private func checkedEnd(start: Int, count: Int) throws -> Int {
    let (end, overflow) = start.addingReportingOverflow(count)
    guard !overflow else {
        throw NuxieNativeRuntimeError.invalidNativeValue("native range overflow")
    }
    return end
}

private func copyHostValue(
    result: OpaquePointer,
    index: Int,
    depth: Int
) throws -> NuxieNativeHostValue {
    guard depth <= 64 else {
        throw NuxieNativeRuntimeError.invalidNativeValue("host value exceeds maximum depth")
    }
    var view = NuxHostValueView()
    view.struct_size = UInt32(MemoryLayout<NuxHostValueView>.size)
    try requireOK(
        nux_player_step_result_host_value(result, index, &view),
        operation: "read host value"
    )
    switch view.kind {
    case NUX_HOST_VALUE_KIND_NULL.rawValue:
        return .null
    case NUX_HOST_VALUE_KIND_BOOL.rawValue:
        return .bool(view.bool_value)
    case NUX_HOST_VALUE_KIND_NUMBER.rawValue:
        return .number(view.number_value)
    case NUX_HOST_VALUE_KIND_STRING.rawValue:
        return .string(try copyString(view.string_value, label: "host string"))
    case NUX_HOST_VALUE_KIND_LIST.rawValue:
        let children = try (0..<view.child_count).map { childIndex -> NuxieNativeHostValue in
            var child = NuxHostValueChildView()
            child.struct_size = UInt32(MemoryLayout<NuxHostValueChildView>.size)
            try requireOK(
                nux_player_step_result_host_value_child(result, index, childIndex, &child),
                operation: "read host list child"
            )
            return try copyHostValue(result: result, index: child.value_index, depth: depth + 1)
        }
        return .list(children)
    case NUX_HOST_VALUE_KIND_OBJECT.rawValue:
        let fields = try (0..<view.child_count).map { childIndex -> NuxieNativeHostField in
            var child = NuxHostValueChildView()
            child.struct_size = UInt32(MemoryLayout<NuxHostValueChildView>.size)
            try requireOK(
                nux_player_step_result_host_value_child(result, index, childIndex, &child),
                operation: "read host object child"
            )
            return NuxieNativeHostField(
                key: try copyString(child.key, label: "host object key"),
                value: try copyHostValue(result: result, index: child.value_index, depth: depth + 1)
            )
        }
        return .object(fields)
    default:
        throw NuxieNativeRuntimeError.invalidNativeValue("unknown host value kind \(view.kind)")
    }
}

private typealias ReadViewModelChange = (
    OpaquePointer?,
    Int,
    UnsafeMutablePointer<NuxViewModelChangeView>?
) -> UInt32

private typealias ReadViewModelChangeListItem = (
    OpaquePointer?,
    Int,
    Int,
    UnsafeMutablePointer<UInt64>?
) -> UInt32

private func copyViewModelChange(
    result: OpaquePointer,
    index: Int,
    read: ReadViewModelChange,
    readListItem: ReadViewModelChangeListItem
) throws -> NuxieNativeViewModelChange {
    var view = NuxViewModelChangeView()
    view.struct_size = UInt32(MemoryLayout<NuxViewModelChangeView>.size)
    try requireOK(read(result, index, &view), operation: "read view model change")
    guard let origin = NuxieNativeViewModelChange.Origin(rawValue: view.origin) else {
        throw NuxieNativeRuntimeError.invalidNativeValue("unknown view model change origin")
    }
    let listItems = try (0..<view.list_item_count).map { itemIndex in
        var identity: UInt64 = 0
        try requireOK(
            readListItem(result, index, itemIndex, &identity),
            operation: "read changed list item"
        )
        return identity
    }
    return NuxieNativeViewModelChange(
        origin: origin,
        correlationID: view.correlation_id,
        ownerInstanceID: view.owner_instance_id,
        propertyIndex: view.property_index,
        value: try copyViewModelValue(
            kind: view.kind,
            bytes: view.bytes_value,
            number: view.number_value,
            integer: view.integer_value,
            bool: view.bool_value,
            referencedInstance: view.referenced_instance_id,
            listItems: listItems
        )
    )
}

private func copyViewModelValue(
    kind: UInt32,
    bytes: NuxByteView,
    number: Float,
    integer: UInt64,
    bool: UInt32,
    referencedInstance: UInt64,
    listItems: [UInt64]
) throws -> NuxieNativeViewModelValue {
    switch kind {
    case NUX_VIEW_MODEL_VALUE_KIND_UNSUPPORTED.rawValue:
        return .unsupported
    case NUX_VIEW_MODEL_VALUE_KIND_STRING.rawValue,
         NUX_VIEW_MODEL_VALUE_KIND_BLOB.rawValue:
        return .bytes(try copyData(bytes, label: "view model bytes"))
    case NUX_VIEW_MODEL_VALUE_KIND_NUMBER.rawValue:
        return .number(number)
    case NUX_VIEW_MODEL_VALUE_KIND_BOOL.rawValue:
        guard bool == 0 || bool == 1 else {
            throw NuxieNativeRuntimeError.invalidNativeValue("non-canonical view model boolean")
        }
        return .bool(bool == 1)
    case NUX_VIEW_MODEL_VALUE_KIND_VIEW_MODEL.rawValue:
        return .referencedInstance(referencedInstance)
    case NUX_VIEW_MODEL_VALUE_KIND_LIST.rawValue:
        return .list(listItems)
    case NUX_VIEW_MODEL_VALUE_KIND_COLOR.rawValue,
         NUX_VIEW_MODEL_VALUE_KIND_ENUM.rawValue,
         NUX_VIEW_MODEL_VALUE_KIND_TRIGGER.rawValue,
         NUX_VIEW_MODEL_VALUE_KIND_LIST_INDEX.rawValue,
         NUX_VIEW_MODEL_VALUE_KIND_IMAGE.rawValue,
         NUX_VIEW_MODEL_VALUE_KIND_FONT.rawValue,
         NUX_VIEW_MODEL_VALUE_KIND_ARTBOARD.rawValue:
        return .integer(integer)
    default:
        throw NuxieNativeRuntimeError.invalidNativeValue(
            "unknown view model value kind \(kind)"
        )
    }
}

private func copyRendererOutcome(_ view: NuxRendererOutcome) throws
    -> NuxieNativeRendererOutcome
{
    guard let disposition = NuxieNativeRendererDisposition(rawValue: view.disposition) else {
        throw NuxieNativeRuntimeError.invalidNativeValue(
            "unknown renderer disposition \(view.disposition)"
        )
    }
    guard let health = NuxieNativeRendererHealth(rawValue: view.health) else {
        throw NuxieNativeRuntimeError.invalidNativeValue("unknown renderer health \(view.health)")
    }
    return NuxieNativeRendererOutcome(
        disposition: disposition,
        health: health,
        pixelWidth: view.pixel_width,
        pixelHeight: view.pixel_height,
        drawCalls: view.draw_calls
    )
}

package struct NuxieNativeVideoOccurrence: Sendable {
    package let sourceArtboardIndex: Int
    package let sourceComponentID: Int
    package let componentID: Int
    package let assetID: UInt32
    package let generation: UInt64
    package let sourceKey: String
    package let contentType: String
    package let embedded: Bool
    package let state: UInt32
    package let wantsPlay: Bool
    package let audioPolicy: UInt32
    package let componentName: String
    package let priority: UInt32
    package let readiness: UInt32
}

package struct NuxieNativeVideoAction: Sendable {
    package let kind: UInt32
    package let value: Double
    package let generation: UInt64

    package init(kind: UInt32, value: Double, generation: UInt64) {
        self.kind = kind
        self.value = value
        self.generation = generation
    }
}

package struct NuxieNativeVideoCaptionCue: Sendable {
    package let startSeconds: Double
    package let endSeconds: Double
    package let text: String

    package init(startSeconds: Double, endSeconds: Double, text: String) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.text = text
    }
}

package struct NuxieNativeVideoCaption: Sendable, Equatable {
    package let language: String
    package let text: String
}

private final class NuxieVideoCaptionCollector {
    var value: NuxieNativeVideoCaption?
    var error: Error?
}

private final class NuxieVideoOccurrenceCollector {
    var values: [NuxieNativeVideoOccurrence] = []
    var error: Error?
}
private final class NuxieVideoActionCollector {
    var values: [NuxieNativeVideoAction] = []
}

extension NuxieNativeRuntime {
    /// Query all requested occurrences on the runtime lane after scene advance.
    /// The viewport is the visible view bounds in root-artboard points.
    package func visibleVideoIDs(_ componentIDs: [Int], viewport: CGRect) async throws -> Set<Int> {
        let state = try requireState()
        return try await runOnExecutor {
            let player = try state.player.require()
            var visible = Set<Int>()
            for componentID in componentIDs {
                var value: UInt32 = 0
                try requireOK(nux_player_video_is_visible(player, componentID,
                    Float(viewport.minX), Float(viewport.minY), Float(viewport.maxX), Float(viewport.maxY),
                    &value), operation: "query video visibility")
                guard value <= 1 else {
                    throw NuxieNativeRuntimeError.invalidNativeValue("invalid video visibility")
                }
                if value == 1 { visible.insert(componentID) }
            }
            return visible
        }
    }

    package func videos() async throws -> [NuxieNativeVideoOccurrence] {
        let state = try requireState()
        return try await runOnExecutor {
            let collector = NuxieVideoOccurrenceCollector()
            try requireOK(nux_player_visit_videos(try state.player.require(), { context, pointer in
                guard let context, let pointer else { return }
                let collector = Unmanaged<NuxieVideoOccurrenceCollector>.fromOpaque(context).takeUnretainedValue()
                guard pointer.pointee.struct_size >= MemoryLayout<NuxVideoInfo>.size,
                      collector.values.count < 65_536 else {
                    collector.error = NuxieNativeRuntimeError.invalidNativeValue("invalid video occurrence record")
                    return
                }
                let value = pointer.pointee
                do {
                    collector.values.append(.init(sourceArtboardIndex: value.source_artboard_index,
                        sourceComponentID: value.source_component_id,
                        componentID: value.component_id, assetID: value.asset_id,
                        generation: value.generation, sourceKey: try copyString(value.source_key, label: "video source"),
                        contentType: try copyString(value.content_type, label: "video content type"),
                        embedded: value.embedded_bytes.len > 0, state: value.state, wantsPlay: value.wants_play != 0,
                        audioPolicy: value.audio_policy,
                        componentName: try copyString(value.component_name, label: "video component name"),
                        priority: value.priority, readiness: value.readiness))
                } catch { collector.error = error }
            }, Unmanaged.passUnretained(collector).toOpaque()), operation: "visit video occurrences")
            if let error = collector.error { throw error }
            return collector.values
        }
    }

    package static func allocateVideoDecoders(_ requests: [NuxieNativeVideoDecoderRequest],
        budget: NuxieNativeVideoDecoderBudget) throws -> [NuxieNativeVideoAllocation] {
        guard requests.count <= 65_536 else {
            throw NuxieNativeRuntimeError.invalidNativeValue("too many decoder requests")
        }
        let input = requests.map { request in
            NuxVideoDecoderRequest(struct_size: UInt32(MemoryLayout<NuxVideoDecoderRequest>.size),
                id: request.id, pixels_per_second: request.pixelsPerSecond,
                priority: request.priority, flags: request.flags)
        }
        var nativeBudget = NuxVideoDecoderBudget(struct_size: UInt32(MemoryLayout<NuxVideoDecoderBudget>.size),
            max_players: budget.maxPlayers, managed_players: budget.managedPlayers,
            hardware_players: budget.hardwarePlayers, managed_pixels_per_second: budget.managedPixelsPerSecond,
            software_pixels_per_second: budget.softwarePixelsPerSecond)
        var output = [UInt32](repeating: 0, count: input.count)
        try input.withUnsafeBufferPointer { source in
            try output.withUnsafeMutableBufferPointer { destination in
                try requireOK(nux_video_allocate_decoders(source.baseAddress, source.count, &nativeBudget,
                    destination.baseAddress), operation: "video allocation")
            }
        }
        return try output.map { value in
            guard let allocation = NuxieNativeVideoAllocation(rawValue: value) else {
                throw NuxieNativeRuntimeError.invalidNativeValue("invalid video allocation")
            }
            return allocation
        }
    }

    /// Close the actual decoder and drain commands before reclaiming its generation.
    package func reclaimVideoDecoder(componentID: Int, blocked: Bool) async throws -> UInt64 {
        let state = try requireState()
        return try await runOnExecutor {
            var generation: UInt64 = 0
            try requireOK(nux_player_video_reclaim_decoder(try state.player.require(), componentID,
                blocked ? 1 : 0, &generation), operation: "video reclamation")
            return generation
        }
    }

    package func videoReadiness(componentID: Int, elapsedSeconds: Double,
        timeoutSeconds: Double, optional: Bool) async throws -> UInt32 {
        let state = try requireState()
        return try await runOnExecutor {
            var value: UInt32 = 0
            try requireOK(nux_player_video_readiness(try state.player.require(), componentID,
                elapsedSeconds, timeoutSeconds, optional ? 1 : 0, &value), operation: "video readiness")
            guard value <= 3 else { throw NuxieNativeRuntimeError.invalidNativeValue("invalid video readiness") }
            return value
        }
    }

    package func videoCommand(componentID: Int, kind: UInt32, value: Double, reason: UInt32 = 0) async throws {
        let state = try requireState()
        try await runOnExecutor {
            try requireOK(nux_player_video_command(try state.player.require(), componentID, kind, value, reason), operation: "video command")
        }
    }

    package func videoStep(componentID: Int, observation: UInt32, generation: UInt64, value: Double = 0) async throws -> [NuxieNativeVideoAction] {
        let state = try requireState()
        return try await runOnExecutor {
            let collector = NuxieVideoActionCollector()
            try requireOK(nux_player_video_step(try state.player.require(), componentID, observation, generation, value,
                { context, pointer in
                    guard let context, let pointer else { return }
                    let collector = Unmanaged<NuxieVideoActionCollector>.fromOpaque(context).takeUnretainedValue()
                    let value = pointer.pointee
                    collector.values.append(.init(kind: value.kind, value: value.value, generation: value.generation))
                }, Unmanaged.passUnretained(collector).toOpaque()), operation: "step video")
            return collector.values
        }
    }

    package func videoPresent(componentID: Int, generation: UInt64, seconds: Double, pixelBuffer: NuxieNativeVideoPixelBuffer) async throws {
        let state = try requireState()
        try await runOnExecutor {
            try withExtendedLifetime(pixelBuffer.value) {
                var frame = NuxVideoPixelBufferFrame()
                frame.struct_size = UInt32(MemoryLayout<NuxVideoPixelBufferFrame>.size)
                frame.generation = generation
                frame.presentation_seconds = seconds
                frame.pixel_buffer = Unmanaged.passUnretained(pixelBuffer.value).toOpaque()
                try requireOK(nux_player_video_present_metal_pixel_buffer(try state.renderer.require(), try state.player.require(), componentID, &frame), operation: "present video frame")
            }
        }
    }

    package func videoSetCaptions(componentID: Int, language: String, cues: [NuxieNativeVideoCaptionCue]) async throws {
        // Bound before allocating the borrowed C copies as well as in the runtime.
        guard language.utf8.count <= 256, cues.count <= 100_000 else {
            throw NuxieNativeRuntimeError.invalidNativeValue("caption track exceeds limits")
        }
        var bytes = 0
        for cue in cues {
            let count = cue.text.utf8.count
            guard count <= 8 * 1024 * 1024 - bytes else {
                throw NuxieNativeRuntimeError.invalidNativeValue("caption text exceeds limits")
            }
            bytes += count
        }
        let state = try requireState()
        try await runOnExecutor {
            let storage = NuxieNativeBorrowedStorage()
            let native = cues.map { cue in
                NuxVideoCaptionCue(start_seconds: cue.startSeconds, end_seconds: cue.endSeconds,
                    text: storage.stringView(cue.text))
            }
            try withExtendedLifetime(storage) {
                try native.withUnsafeBufferPointer { buffer in
                    try requireOK(nux_player_video_set_captions(try state.player.require(), componentID,
                        storage.stringView(language), buffer.baseAddress, buffer.count), operation: "set video captions")
                }
            }
        }
    }

    package func videoCaption(componentID: Int) async throws -> NuxieNativeVideoCaption {
        let state = try requireState()
        return try await runOnExecutor {
            let collector = NuxieVideoCaptionCollector()
            try requireOK(nux_player_video_caption(try state.player.require(), componentID, { context, language, text in
                guard let context else { return }
                let collector = Unmanaged<NuxieVideoCaptionCollector>.fromOpaque(context).takeUnretainedValue()
                do {
                    collector.value = .init(language: try copyString(language, label: "caption language"),
                        text: try copyString(text, label: "caption text"))
                } catch { collector.error = error }
            }, Unmanaged.passUnretained(collector).toOpaque()), operation: "read video caption")
            if let error = collector.error { throw error }
            guard let value = collector.value else {
                throw NuxieNativeRuntimeError.invalidNativeValue("missing caption callback")
            }
            return value
        }
    }

    package func videoClock(componentID: Int, generation: UInt64, seconds: Double, rate: Double, playing: Bool, available: Bool) async throws {
        let state = try requireState()
        try await runOnExecutor {
            var sample = NuxVideoClockSample(generation: generation, seconds: seconds, rate: rate,
                playing: playing ? 1 : 0, available: available ? 1 : 0)
            try requireOK(nux_player_video_report_clock(try state.player.require(), componentID, CACurrentMediaTime(), &sample), operation: "report video clock")
        }
    }
}

/// The only C-facing executor adapter. Native code owns admission, FIFO work,
/// the pinned thread, and draining; Swift owns continuation and closure lifetime.
final class NuxieNativeExecutor: @unchecked Sendable {
    private final class Job {
        private var operation: (@Sendable () -> Void)?
        private var abandoned: (@Sendable () -> Void)?

        init(_ operation: @escaping @Sendable () -> Void,
             abandoned: @escaping @Sendable () -> Void) {
            self.operation = operation
            self.abandoned = abandoned
        }

        func run() {
            autoreleasepool {
                let body = operation
                operation = nil
                abandoned = nil
                body?()
            }
        }

        func release() {
            operation = nil
            let callback = abandoned
            abandoned = nil
            callback?()
        }
    }

    private let handle: OpaquePointer?
    private let stateLock = NSLock()
    private var closed: Bool

    init() {
        var handle: OpaquePointer?
        let status = nux_executor_new(&handle)
        let resolved = status == NUX_STATUS_OK.rawValue ? handle : nil
        self.handle = resolved
        self.closed = (resolved == nil)
    }

    var isClosed: Bool {
        stateLock.withLock { closed }
    }

    deinit {
        // Last release closes admission and drains without blocking, including
        // when this owner is released by a job on the native worker itself.
        if let handle { nux_executor_release(handle) }
    }

    func submit(_ operation: @escaping @Sendable () -> Void,
                abandoned: @escaping @Sendable () -> Void) -> Bool {
        guard let handle else { return false }
        let context = Unmanaged.passRetained(Job(operation, abandoned: abandoned)).toOpaque()
        let status = nux_executor_submit(handle, context, { context in
            guard let context else { return }
            Unmanaged<Job>.fromOpaque(context).takeUnretainedValue().run()
        }, { context in
            guard let context else { return }
            autoreleasepool {
                Unmanaged<Job>.fromOpaque(context).takeRetainedValue().release()
            }
        })
        if status != NUX_STATUS_OK.rawValue {
            // Rejected work never transferred ownership; the caller resolves it.
            Unmanaged<Job>.fromOpaque(context).release()
            stateLock.withLock { closed = true }
            return false
        }
        return true
    }

    var pendingCount: Int {
        guard let handle else { return 0 }
        var count = 0
        _ = nux_executor_pending_count(handle, &count)
        return count
    }

    func shutdown(_ terminated: @escaping @Sendable () -> Void) throws {
        stateLock.withLock { closed = true }
        guard let handle else {
            terminated()
            return
        }
        try requireOK(nux_executor_close(handle), operation: "close executor")
        let context = Unmanaged.passRetained(Job(terminated, abandoned: {})).toOpaque()
        // Registration after termination invokes inline; ownership transfers on
        // success in both the inline and worker-delivered cases.
        let status = nux_executor_on_terminated(handle, context, { context in
            guard let context else { return }
            Unmanaged<Job>.fromOpaque(context).takeUnretainedValue().run()
        }, { context in
            guard let context else { return }
            autoreleasepool {
                Unmanaged<Job>.fromOpaque(context).takeRetainedValue().release()
            }
        })
        if status != NUX_STATUS_OK.rawValue {
            Unmanaged<Job>.fromOpaque(context).release()
            try requireOK(status, operation: "observe executor termination")
        }
    }
}

#endif
