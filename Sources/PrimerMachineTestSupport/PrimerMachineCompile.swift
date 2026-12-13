#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import PrimerMachine
@_implementationOnly import PrimerMachineC

// FOR TESTS ONLY. The tests-only machine library adds the `.pr` compiler
// and a fixed stand-in world (`primer_machine_compile.h`); this module is the
// only Swift that calls it, and exists only while that library is staged.

extension PrimerMachineSession {
    /// Compile `files` with `root` (the root file's path without `.pr`) under
    /// the app, Experience and version given, with `assets`, the rows of
    /// the folder's other files, and `drawings`, the icons a `symbol` may
    /// name, beside them; admit the plan, and hold it with no record yet, in
    /// the stand-in world (`primer_machine_session_new`). A file a view shows
    /// that no row names is refused (`asset.missing`), and an icon a
    /// `symbol` names that is not among `drawings` (`symbol.unknown`).
    package convenience init(
        files: [(path: String, text: String)],
        assets: [PrimerMachineAsset],
        drawings: [PrimerMachineDrawing] = [],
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
            var given: [PrimerMachineC.PrimerMachineFile] = []
            for at in files.indices {
                given.append(PrimerMachineC.PrimerMachineFile(path: views[2 * at], text: views[2 * at + 1]))
            }
            let rows = assets.enumerated().map { at, asset in asset.carried(path: views[2 * files.count + at]) }
            let drawn = 2 * files.count + assets.count
            let icons = drawings.enumerated().map { at, drawing in
                PrimerMachineC.PrimerMachineDrawing(set: views[drawn + 3 * at], name: views[drawn + 3 * at + 1],
                                  width: drawing.width, height: drawing.height, body: views[drawn + 3 * at + 2])
            }
            let tail = views.count - 3
            var refusals = [UInt8](repeating: 0, count: 64 * 1024)
            let capacity = refusals.count
            let status = given.withUnsafeBufferPointer { files in
                rows.withUnsafeBufferPointer { assets in
                    icons.withUnsafeBufferPointer { drawings in
                        refusals.withUnsafeMutableBufferPointer { buffer in
                            primer_machine_session_new(
                                files.baseAddress, files.count, assets.baseAddress, assets.count,
                                drawings.baseAddress, drawings.count,
                                views[tail], views[tail + 1], views[tail + 2], version,
                                &session, &name, buffer.baseAddress, capacity, &refusalsLength)
                        }
                    }
                }
            }
            if status == UInt32(PRIMER_MACHINE_REFUSED) {
                let length = min(refusalsLength, capacity)
                throw PrimerMachineError.refused(String(decoding: refusals[0..<length], as: UTF8.self))
            }
            return status
        }
        if status == UInt32(PRIMER_MACHINE_ASSET_DOES_NOT_FIT) { throw PrimerMachineError.assetDoesNotFit }
        try PrimerMachineError.check(status)
        guard let session else { throw PrimerMachineError.nullArgument }
        self.init(adopting: session, planName: name)
    }

    /// Compile `plan` ([`init(files:assets:drawings:root:app:experience:version:)`]).
    package convenience init(compiling plan: PrimerMachinePlanSource) throws {
        try self.init(files: plan.files.map { ($0.path, $0.text) }, assets: plan.assets, drawings: plan.drawings,
                      root: plan.root, app: plan.app, experience: plan.experience, version: plan.version)
    }
}

extension PrimerMachineEdge {
    /// Compile the plan, with the rows of its folder's other files, into a
    /// session in the stand-in world, and make an edge over it
    /// ([`init(session:store:bytes:keepDisk:tracked:onReport:)`]). A
    /// refusal throws the compiler's text.
    package init(
        plan: PrimerMachinePlanSource,
        store: any PrimerMachineStore,
        bytes: any PrimerMachineByteSource,
        keepDisk: (@Sendable (Data) -> Bool)? = nil,
        tracked: (@Sendable ([PrimerMachineTrack]) -> Void)? = nil,
        trustsNativeShaders: Bool = false,
        onReport: @escaping @Sendable (PrimerMachineEdgeReport) -> Void
    ) throws {
        self.init(session: try PrimerMachineSession(compiling: plan), store: store, bytes: bytes,
                  keepDisk: keepDisk, tracked: tracked, trustsNativeShaders: trustsNativeShaders, onReport: onReport)
    }
}

extension PrimerMachineSheetPresenter {
    /// Compile the plan and start a record on `event` in the stand-in
    /// world ([`start(event:values:open:)`]), the session that answers
    /// addresses compiled beside the edge's own.
    package func start(plan: PrimerMachinePlanSource, store: any PrimerMachineStore,
                       bytes: any PrimerMachineByteSource, event: String) async {
        await start(event: event) { onReport in
            let edge = try PrimerMachineEdge(plan: plan, store: store, bytes: bytes, onReport: onReport)
            return (edge, try PrimerMachineSession(compiling: plan))
        }
    }
}

extension PrimerMachineAsset {
    /// The row as the header lays it out, its path lent for the call: the
    /// one place the struct is made.
    fileprivate func carried(path lent: PrimerMachineC.PrimerMachineStr) -> PrimerMachineC.PrimerMachineAsset {
        switch kind {
        case .picture(let width, let height):
            PrimerMachineC.PrimerMachineAsset(path: lent, kind: UInt32(PRIMER_MACHINE_ASSET_PICTURE), bytes: byteCount,
                            width: width, height: height)
        case .font:
            PrimerMachineC.PrimerMachineAsset(path: lent, kind: UInt32(PRIMER_MACHINE_ASSET_FONT), bytes: byteCount, width: 0, height: 0)
        case .video(let width, let height):
            PrimerMachineC.PrimerMachineAsset(path: lent, kind: UInt32(PRIMER_MACHINE_ASSET_VIDEO), bytes: byteCount,
                            width: width, height: height)
        case .shader:
            PrimerMachineC.PrimerMachineAsset(path: lent, kind: UInt32(PRIMER_MACHINE_ASSET_SHADER), bytes: byteCount, width: 0, height: 0)
        case .model3d:
            // Matches `PRIMER_MACHINE_ASSET_MODEL3D = 9` in `primer_machine.h`.
            PrimerMachineC.PrimerMachineAsset(path: lent, kind: 9, bytes: byteCount, width: 0, height: 0)
        case .other:
            PrimerMachineC.PrimerMachineAsset(path: lent, kind: UInt32(PRIMER_MACHINE_ASSET_OTHER), bytes: byteCount, width: 0, height: 0)
        }
    }
}

/// Strings lent to the compiler for the length of one call.
private enum CompileStrings {
    static func lend<Result>(_ strings: [String], _ body: ([PrimerMachineC.PrimerMachineStr]) throws -> Result) rethrows -> Result {
        let buffers = strings.map { string -> UnsafeMutableBufferPointer<UInt8> in
            let bytes = Array(string.utf8)
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(bytes.count, 1))
            _ = buffer.initialize(from: bytes)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let views = zip(strings, buffers).map { string, buffer in
            PrimerMachineC.PrimerMachineStr(ptr: UnsafePointer(buffer.baseAddress), len: string.utf8.count)
        }
        return try body(views)
    }
}
#endif
