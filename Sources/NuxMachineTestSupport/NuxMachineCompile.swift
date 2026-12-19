#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation
import NuxMachine
@_implementationOnly import NuxMachineCompileC

// FOR TESTS ONLY. The tests-only machine library adds the `.pr` compiler
// and a fixed stand-in world (`nux_machine_compile.h`); this module is the
// only Swift that calls it, and exists only while that library is staged.
// Requires a tests-only `NuxMachine.xcframework` built from `nuxie-dev` with
// the `nux/*` stdlib split (UNIV-8656); rebuild and restage via
// `make stage-machine-xcframework NUX_MACHINE_XCFRAMEWORK=<path>` if the
// compiler marker check below fails to compile.
private let _requireNuxStdlibCompilerNamespace = NUX_MACHINE_STDLIB_NAMESPACE_NUX

extension NuxMachineSession {
    /// Compile `files` with `root` (the root file's path without `.pr`) under
    /// the app, Experience and version given, with `assets`, the rows of
    /// the folder's other files, and `drawings`, the icons a `symbol` may
    /// name, beside them; admit the plan, and hold it with no record yet, in
    /// the stand-in world (`nux_machine_session_new`). A file a view shows
    /// that no row names is refused (`asset.missing`), and an icon a
    /// `symbol` names that is not among `drawings` (`symbol.unknown`).
    package convenience init(
        files: [(path: String, text: String)],
        assets: [NuxMachineAsset],
        drawings: [NuxMachineDrawing] = [],
        root: String,
        app: String,
        experience: String,
        version: UInt32
    ) throws {
        var session: OpaquePointer?
        var name: UInt64 = 0
        var refusalsLength = 0
        let borrowed = files.flatMap { [$0.path, $0.text] } + assets.map(\.path)
            + drawings.flatMap { [$0.set, $0.name, $0.body] } + [root, app, experience]
        let status: UInt32 = try CompileStrings.lend(borrowed) { views in
            var given: [NuxMachineCompileC.NuxMachineFile] = []
            for at in files.indices {
                given.append(NuxMachineCompileC.NuxMachineFile(path: views[2 * at], text: views[2 * at + 1]))
            }
            let rows = assets.enumerated().map { at, asset in asset.carried(path: views[2 * files.count + at]) }
            let drawn = 2 * files.count + assets.count
            let icons = drawings.enumerated().map { at, drawing in
                NuxMachineCompileC.NuxMachineDrawing(set: views[drawn + 3 * at], name: views[drawn + 3 * at + 1],
                                  width: drawing.width, height: drawing.height, body: views[drawn + 3 * at + 2])
            }
            let tail = views.count - 3
            var refusals = [UInt8](repeating: 0, count: 64 * 1024)
            let capacity = refusals.count
            let status = given.withUnsafeBufferPointer { files in
                rows.withUnsafeBufferPointer { assets in
                    icons.withUnsafeBufferPointer { drawings in
                        refusals.withUnsafeMutableBufferPointer { buffer in
                            nux_machine_session_new(
                                files.baseAddress, files.count, assets.baseAddress, assets.count,
                                drawings.baseAddress, drawings.count,
                                views[tail], views[tail + 1], views[tail + 2], version,
                                &session, &name, buffer.baseAddress, capacity, &refusalsLength)
                        }
                    }
                }
            }
            if status == UInt32(NUX_MACHINE_REFUSED) {
                let length = min(refusalsLength, capacity)
                throw NuxMachineError.refused(String(decoding: refusals[0..<length], as: UTF8.self))
            }
            return status
        }
        if status == UInt32(NUX_MACHINE_ASSET_DOES_NOT_FIT) { throw NuxMachineError.assetDoesNotFit }
        try NuxMachineError.check(status)
        guard let session else { throw NuxMachineError.nullArgument }
        self.init(adopting: session, planName: name)
    }

    /// Compile `plan` ([`init(files:assets:drawings:root:app:experience:version:)`]).
    package convenience init(compiling plan: NuxMachinePlanSource) throws {
        try self.init(files: plan.files.map { ($0.path, $0.text) }, assets: plan.assets, drawings: plan.drawings,
                      root: plan.root, app: plan.app, experience: plan.experience, version: plan.version)
    }
}

extension NuxMachineEdge {
    /// Compile the plan, with the rows of its folder's other files, into a
    /// session in the stand-in world, and make an edge over it
    /// ([`init(session:store:bytes:keepDisk:tracked:onReport:)`]). A
    /// refusal throws the compiler's text.
    package init(
        plan: NuxMachinePlanSource,
        store: any NuxMachineStore,
        bytes: any NuxMachineByteSource,
        keepDisk: (@Sendable (Data) -> Bool)? = nil,
        tracked: (@Sendable ([NuxMachineTrack]) -> Void)? = nil,
        trustsNativeShaders: Bool = false,
        onReport: @escaping @Sendable (NuxMachineEdgeReport) -> Void
    ) throws {
        self.init(session: try NuxMachineSession(compiling: plan), store: store, bytes: bytes,
                  keepDisk: keepDisk, tracked: tracked, trustsNativeShaders: trustsNativeShaders, onReport: onReport)
    }
}

extension NuxMachineSheetPresenter {
    /// Compile the plan and start a record on `event` in the stand-in
    /// world ([`start(event:values:open:)`]), the session that answers
    /// addresses compiled beside the edge's own.
    package func start(plan: NuxMachinePlanSource, store: any NuxMachineStore,
                       bytes: any NuxMachineByteSource, event: String) async {
        await start(event: event) { onReport in
            let edge = try NuxMachineEdge(plan: plan, store: store, bytes: bytes, onReport: onReport)
            return (edge, try NuxMachineSession(compiling: plan))
        }
    }
}

extension NuxMachineAsset {
    /// The row as the header lays it out, its path lent for the call: the
    /// one place the struct is made.
    fileprivate func carried(path lent: NuxMachineCompileC.NuxMachineStr) -> NuxMachineCompileC.NuxMachineAsset {
        switch kind {
        case .picture(let width, let height):
            NuxMachineCompileC.NuxMachineAsset(path: lent, kind: UInt32(NUX_MACHINE_ASSET_PICTURE), bytes: byteCount,
                            width: width, height: height)
        case .font:
            NuxMachineCompileC.NuxMachineAsset(path: lent, kind: UInt32(NUX_MACHINE_ASSET_FONT), bytes: byteCount, width: 0, height: 0)
        case .video(let width, let height):
            NuxMachineCompileC.NuxMachineAsset(path: lent, kind: UInt32(NUX_MACHINE_ASSET_VIDEO), bytes: byteCount,
                            width: width, height: height)
        case .shader:
            NuxMachineCompileC.NuxMachineAsset(path: lent, kind: UInt32(NUX_MACHINE_ASSET_SHADER), bytes: byteCount, width: 0, height: 0)
        case .model3d:
            // Matches `NUX_MACHINE_ASSET_MODEL3D = 9` in `nux_machine.h`.
            NuxMachineCompileC.NuxMachineAsset(path: lent, kind: 9, bytes: byteCount, width: 0, height: 0)
        case .audio:
            // Matches `NUX_MACHINE_ASSET_AUDIO = 10` in `nux_machine.h`.
            NuxMachineCompileC.NuxMachineAsset(path: lent, kind: 10, bytes: byteCount, width: 0, height: 0)
        case .other:
            NuxMachineCompileC.NuxMachineAsset(path: lent, kind: UInt32(NUX_MACHINE_ASSET_OTHER), bytes: byteCount, width: 0, height: 0)
        }
    }
}

/// Strings lent to the compiler for the length of one call.
private enum CompileStrings {
    static func lend<Result>(_ strings: [String], _ body: ([NuxMachineCompileC.NuxMachineStr]) throws -> Result) rethrows -> Result {
        let buffers = strings.map { string -> UnsafeMutableBufferPointer<UInt8> in
            let bytes = Array(string.utf8)
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(bytes.count, 1))
            _ = buffer.initialize(from: bytes)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let views = zip(strings, buffers).map { string, buffer in
            NuxMachineCompileC.NuxMachineStr(ptr: UnsafePointer(buffer.baseAddress), len: string.utf8.count)
        }
        return try body(views)
    }
}
#endif
