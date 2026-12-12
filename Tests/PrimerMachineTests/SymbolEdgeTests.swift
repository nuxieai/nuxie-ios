#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import XCTest
import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime

/// `Fixtures/views-symbol` on a simulator, with no window: a page of three
/// icons, then a line of text and a "Close" button, in a column with 20
/// points of padding and 20 between its children, from its top left. The
/// icons:
///
/// - `symbol "close"`, red (#e8483c), labeled "Dismiss": Lucide's `x`, two
///   strokes from corner to corner of its 24 point view box
///   (`M18 6L6 18M6 6l12 12`, 2 wide), with no side written.
/// - The same at `width=48`, labeled "Dismiss, large".
/// - `symbol "heroicons:heart-solid"`, green (#30a848), labeled "Liked":
///   a heart filled, not stroked, in a 24 point view box.
///
/// The host hands in the two drawings the folder carries, copied from the
/// `nux` tool's own drawings files into `symbols/lucide.tsv` and
/// `symbols/heroicons.tsv`, and no asset rows: nothing is fetched for a
/// symbol, so the byte source is never asked.
final class SymbolEdgeTests: XCTestCase {
    static let red: UInt32 = 0xE8_483C
    static let green: UInt32 = 0x30_A848
    static let page: UInt32 = 0x0D_1214

    /// Each icon's box is the size the size rule gives: 24 by 24 with no
    /// side written, and with only `width=48` the other side follows the
    /// drawing's square view box, 48 by 48. Each sits where the column puts
    /// it, and the line after them starts 20 below the last.
    ///
    /// Oracle: the size rule (no side written is 24 by 24; one side written,
    /// the other follows the drawing's shape) and the column's padding and
    /// gap, read from the boxes the semantic snapshot gives the labeled
    /// icons, as `PictureEdgeTests` reads a picture's box.
    func testEachSymbolsBoxIsTheSizeTheSizeRuleGives() async throws {
        let run = try SymbolRun()
        do {
            await run.edge.start(event: "opened", now: run.now)
            let fault = await run.edge.fault
            XCTAssertNil(fault, "the page did not open: \(String(describing: fault))")
            let look = try await run.look("boxes")
            let small = try Self.icon("Dismiss", in: look)
            let large = try Self.icon("Dismiss, large", in: look)
            let heart = try Self.icon("Liked", in: look)
            Self.expect(small.bounds, CGRect(x: 20, y: 20, width: 24, height: 24), "close")
            Self.expect(large.bounds, CGRect(x: 20, y: 64, width: 48, height: 48), "close at width=48")
            Self.expect(heart.bounds, CGRect(x: 20, y: 132, width: 24, height: 24), "the heart")
            let line = try look.region(of: "Quiet hours begin at nine")
            XCTAssertEqual(line.minY, heart.bounds.maxY + 20, accuracy: 0.5,
                           "the line after the icons does not start 20 below the last")
            let held = run.owner.assetsTold.filter { told in
                if case .ready = told { return false }
                if case .waiting(let paths) = told { return !paths.isEmpty }
                return true
            }
            XCTAssertEqual(held, [], "the page was held for a file, where a symbol needs none")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// The drawn frame shows each icon in its `color` where its drawing
    /// puts ink, and the page where it puts none: Lucide's `x` is red where
    /// its two strokes cross, the middle of its box, at both sizes, and the
    /// page at its box's top left corner, which neither stroke reaches; the
    /// heart, which is filled, is green at the middle of its view box.
    ///
    /// Oracle: each drawing's own path, scaled from its 24 point view box to
    /// the box: `x`'s strokes cross at (12, 12) and start 6 in from each
    /// corner, with round caps 1 point out; the heart's outline encloses
    /// (12, 12).
    func testEachSymbolIsDrawnInItsColorWhereItsPathPutsInk() async throws {
        let run = try SymbolRun()
        do {
            await run.edge.start(event: "opened", now: run.now)
            let look = try await run.look("ink")
            look.expect([
                ("where close's strokes cross", CGPoint(x: 32, y: 32), Self.red),
                ("close's top left corner", CGPoint(x: 20.5, y: 20.5), Self.page),
                ("where the large close's strokes cross", CGPoint(x: 44, y: 88), Self.red),
                ("the large close's top left corner", CGPoint(x: 21, y: 65), Self.page),
                ("inside the heart", CGPoint(x: 32, y: 144), Self.green),
            ], in: "the icons")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// The page handed in without the heart's drawing is refused as the
    /// compiler refuses it: the edge is never made, and the compiler's
    /// `symbol.unknown` text, naming the icon, is what it throws. With no
    /// drawing at all, `close` is unknown too.
    ///
    /// Oracle: the compiler's rule that a `symbol` names an icon among the
    /// drawings handed in.
    func testASymbolWhoseDrawingIsNotHandedInIsRefusedAsUnknown() throws {
        let all = try SymbolFolder.drawings()
        let cases: [(drawings: [PrimerMachineDrawing], named: String)] = [
            (all.filter { $0.set != "heroicons" }, "heart-solid"), ([], "close"),
        ]
        for (drawings, named) in cases {
            let plan = try SymbolFolder.plan(drawings: drawings)
            XCTAssertThrowsError(try PrimerMachineEdge(plan: plan, store: PrimerMachineStandInStore(),
                                                      bytes: NoFolderFiles(), onReport: { _ in })) { error in
                guard case PrimerMachineError.refused(let text) = error else {
                    return XCTFail("not a refusal: \(error)")
                }
                XCTAssertTrue(text.contains("symbol.unknown"), text)
                XCTAssertTrue(text.contains(named), text)
            }
        }
    }

    /// The folder's drawings are read as the `nux` tool's files write them:
    /// one icon a line, its name, its view box and its body.
    ///
    /// Oracle: the fixture's two lines, copied from the tool's
    /// `lucide.tsv` and `heroicons.tsv`.
    func testTheFolderCarriesTheTwoDrawingsItsSymbolsName() throws {
        let drawings = try SymbolFolder.drawings()
        XCTAssertEqual(drawings.map { "\($0.set):\($0.name)" }, ["heroicons:heart-solid", "lucide:x"])
        XCTAssertTrue(drawings.allSatisfy { $0.width == 24 && $0.height == 24 }, "\(drawings)")
        let x = try XCTUnwrap(drawings.last)
        XCTAssertTrue(x.body.contains("d=\"M18 6L6 18M6 6l12 12\""), x.body)
        XCTAssertTrue(x.body.hasPrefix("<path"), x.body)
    }

    // MARK: Helpers

    /// The one image element a screen reader reads as `words`.
    static func icon(_ words: String, in look: Look) throws -> NuxieNativeSemanticNode {
        let found = look.nodes.filter { $0.label == words && $0.role == NuxieNativeSemanticRole.image.rawValue }
        guard found.count == 1, let icon = found.first else { throw Look.Missing(words: words, reading: look.reading) }
        return icon
    }

    static func expect(_ box: CGRect, _ want: CGRect, _ what: String) {
        XCTAssertEqual(box.minX, want.minX, accuracy: 0.5, "\(what): \(box)")
        XCTAssertEqual(box.minY, want.minY, accuracy: 0.5, "\(what): \(box)")
        XCTAssertEqual(box.width, want.width, accuracy: 0.5, "\(what): \(box)")
        XCTAssertEqual(box.height, want.height, accuracy: 0.5, "\(what): \(box)")
    }
}

// MARK: - The folder

/// `Fixtures/views-symbol`, the SDK's own fixture: `main.pr` and the two
/// drawings it names under `symbols/`.
enum SymbolFolder {
    private final class Anchor {}

    static func url() throws -> URL {
        try XCTUnwrap(Bundle(for: Anchor.self).url(forResource: "views-symbol", withExtension: nil),
                      "the test bundle carries views-symbol/")
    }

    /// The drawings the folder carries.
    static func drawings() throws -> [PrimerMachineDrawing] {
        try PrimerMachineDrawing.drawings(inFolder: url())
    }

    /// The folder's plan, with its `main.pr` as its one source file, no
    /// asset rows, and `drawings` (the folder's own by default).
    static func plan(drawings: [PrimerMachineDrawing]? = nil) throws -> PrimerMachinePlanSource {
        let text = try String(contentsOf: url().appendingPathComponent("main.pr"), encoding: .utf8)
        return PrimerMachinePlanSource(files: [PrimerMachineSourceFile(path: "main.pr", text: text)], assets: [],
                                      drawings: try drawings ?? Self.drawings(), root: "main", app: "app",
                                      experience: "icons", version: 1)
    }
}

/// A fresh session over the folder's plan, its clock and what its owner
/// heard. Nothing is in the byte source: a symbol needs nothing from it.
final class SymbolRun {
    let edge: PrimerMachineEdge
    let owner = CounterOwner()
    let now: Int64 = 9 * 3_600_000

    init() throws {
        let owner = self.owner
        edge = try PrimerMachineEdge(plan: SymbolFolder.plan(), store: PrimerMachineStandInStore(),
                                    bytes: NoFolderFiles(), onReport: { owner.heard($0) })
    }

    /// The page laid out at a phone's size, two frames stepped, and drawn
    /// with its semantic snapshot, kept as an attachment.
    func look(_ name: String) async throws -> Look {
        await edge.frame(elapsedSeconds: 0, now: now)
        let presented = await edge.screen()
        let screen = try XCTUnwrap(presented, "nothing is presented")
        try await screen.setLayoutSize(width: Float(Look.size.width), height: Float(Look.size.height))
        _ = try await screen.resize(pixelWidth: UInt32(Look.scale) * UInt32(Look.size.width),
                                    pixelHeight: UInt32(Look.scale) * UInt32(Look.size.height))
        for _ in 0..<2 {
            await edge.frame(elapsedSeconds: PictureEdgeTests.tick, now: now)
        }
        let fault = await edge.fault
        XCTAssertNil(fault, "a frame faulted")
        let width = Look.scale * Int(Look.size.width)
        let height = Look.scale * Int(Look.size.height)
        let (pixels, semantics) = try await Pixels.render(screen, width: width, height: height,
                                                          scale: Float(Look.scale), capturesSemantics: true)
        try await Pixels.attach(pixels, width: width, height: height, name: "symbol-\(name)")
        let capture = try XCTUnwrap(semantics, "the frame has no semantic snapshot")
        return Look(pixels: pixels, nodes: capture.tree.visibleReadingOrder)
    }

    func close() async throws {
        try await edge.close()
    }
}
#endif
