#if os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation

/// One `.pr` source file of a plan.
package struct NuxMachineSourceFile: Equatable, Sendable {
    /// The path a `use` names, with `.pr`.
    package let path: String
    package let text: String

    package init(path: String, text: String) {
        self.path = path
        self.text = text
    }
}

/// One file of the Experience's folder that is not a source file, as the
/// host found it: facts about it, never its bytes. A view lays a picture
/// out from its size in pixels before any bytes exist; the bytes of a
/// picture or a face come from a byte source when a presentation that
/// shows the file opens ([`NuxMachineByteSource`]).
package struct NuxMachineAsset: Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        /// A PNG, JPEG or WebP file whose header gives its size in pixels.
        case picture(width: UInt32, height: UInt32)
        /// A TTF or OTF file: a face a `font` line names.
        case font
        /// An MP4, MOV or WebM file whose header gives its size in pixels.
        case video(width: UInt32, height: UInt32)
        /// A WGSL shader file loaded by a canvas script or declarative shader.
        case shader
        /// A glTF 2.0 `.glb` 3D model file loaded by a `model3d` element.
        case model3d
        /// An audio clip file played by a `scene3d` controller via `scene:audio(...)`.
        case audio
        /// Any other file, a file named as a picture or video whose header
        /// gives no size among them.
        case other
    }

    /// Its path from the folder, `/` between its parts, as an `image`
    /// names it (`assets/hero.png`).
    package let path: String
    package let kind: Kind
    /// How many bytes it holds.
    package let byteCount: UInt64

    package init(path: String, kind: Kind, byteCount: UInt64) {
        self.path = path
        self.kind = kind
        self.byteCount = byteCount
    }
}

/// One icon's drawing, which a page's `symbol` may name, handed to the
/// compiler as the folder's files are: a value beside the sources, never
/// bytes a byte source fills. The compiler draws it as vectors in the
/// scene, so nothing is fetched for a symbol and the scene lists no asset
/// for one. A `symbol` that names an icon whose drawing is not handed in is
/// refused (`symbol.unknown`).
package struct NuxMachineDrawing: Equatable, Sendable {
    /// The icon set it is of: `heroicons`, `lucide`, `material-symbols`,
    /// `ph`, `solar` or `tabler`. A bare name (`close`) draws an icon of
    /// `lucide`.
    package let set: String
    /// Its name in that set (`x`).
    package let name: String
    /// The size of its view box, which starts at 0, 0.
    package let width: Double
    package let height: Double
    /// Its SVG body: the shapes inside the `<svg>` element, with no element
    /// around them.
    package let body: String

    package init(set: String, name: String, width: Double, height: Double, body: String) {
        self.set = set
        self.name = name
        self.width = width
        self.height = height
        self.body = body
    }

    struct Unreadable: Error, CustomStringConvertible {
        let set: String
        let line: Int
        var description: String {
            "line \(line) of \(set).tsv is not a name, a width, a height and a body between tabs"
        }
    }

    /// The drawings of one set's plain file, as the `nux` tool's own
    /// `symbols/<set>.tsv` files write them: one icon a line, its name, its
    /// view box's width and height, and its body, between tabs. An empty
    /// line is passed over; any other line that is not those four is an
    /// error naming it.
    package static func read(set: String, tsv: String) throws -> [NuxMachineDrawing] {
        var drawings: [NuxMachineDrawing] = []
        for (at, line) in tsv.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
        where !line.isEmpty {
            let fields = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard fields.count == 4, !fields[0].isEmpty, let width = Double(fields[1]), let height = Double(fields[2])
            else { throw Unreadable(set: set, line: at + 1) }
            drawings.append(NuxMachineDrawing(set: set, name: String(fields[0]), width: width, height: height,
                                                body: String(fields[3])))
        }
        return drawings
    }

    /// The drawings a folder carries: every `symbols/<set>.tsv` file in it,
    /// each read as its set's ([`read(set:tsv:)`]), in the order of the
    /// sets' names. None when the folder has no `symbols` folder.
    package static func drawings(inFolder folder: URL) throws -> [NuxMachineDrawing] {
        let symbols = folder.appendingPathComponent(symbolsFolder, isDirectory: true)
        guard FileManager.default.fileExists(atPath: symbols.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(at: symbols, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "tsv" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return try files.flatMap { file in
            try read(set: file.deletingPathExtension().lastPathComponent,
                     tsv: String(contentsOf: file, encoding: .utf8))
        }
    }

    /// The folder a fixture keeps its drawings in.
    package static let symbolsFolder = "symbols"
}

/// What a session compiles: the files, the folder's other files and the
/// drawings a `symbol` may name beside them, the root file's path without
/// `.pr`, and the header's app, Experience and version.
package struct NuxMachinePlanSource: Equatable, Sendable {
    package let files: [NuxMachineSourceFile]
    package let assets: [NuxMachineAsset]
    /// The icons a `symbol` may name. None for a plan with no `symbol`.
    package let drawings: [NuxMachineDrawing]
    package let root: String
    package let app: String
    package let experience: String
    package let version: UInt32

    package init(files: [NuxMachineSourceFile], assets: [NuxMachineAsset], drawings: [NuxMachineDrawing] = [],
                 root: String, app: String, experience: String, version: UInt32) {
        self.files = files
        self.assets = assets
        self.drawings = drawings
        self.root = root
        self.app = app
        self.experience = experience
        self.version = version
    }
}
#endif
