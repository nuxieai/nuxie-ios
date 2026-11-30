#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import ImageIO
import UIKit
import XCTest
import NuxieMachine
import NuxieRuntime

/// `Fixtures/views-today` on a simulator, with no window: today's picture,
/// a page of a day line and a close symbol, `assets/hills.png` in a box
/// with `fit=cover`, a title in the folder's font, a credit, and a heart
/// symbol (`heroicons:heart-solid`, 28 points wide, in a 44 point button)
/// whose tap likes the picture. The host hands in the rows of the picture
/// (1290 by 1080 pixels) and the font, a byte source for the folder, and
/// the two drawings its symbols name.
///
/// The session is told dark before the start, so each color is the dark
/// half of its pair in `today.nux`'s theme: the page's ground `night` is
/// #0d1214, the heart's `quiet` is #8a9794 and its `rose` #ff6b7d.
final class TodayEdgeTests: XCTestCase {
    static let night: UInt32 = 0x0D_1214
    static let quiet: UInt32 = 0x8A_9794
    static let rose: UInt32 = 0xFF_6B7D

    /// The drawn frame shows the picture's own sky inside its box, and the
    /// heart in `quiet`; after a tap on the heart, in `rose`, with the line
    /// under it saying so.
    ///
    /// Oracle: for the picture, `hills.png`'s own pixel, read here with
    /// CoreGraphics, at the point of the picture the box shows there under
    /// `fit=cover`: the picture scaled by the larger of the box's two
    /// ratios to it, centered on the box. The point is in the sky, 40
    /// points below the box's top (clear of its 28 point corners) and a
    /// quarter of the way across, where the picture is a smooth gradient,
    /// so a point or so either way changes its color by little. The box is
    /// the one the semantic snapshot gives the image labeled "A low sun
    /// behind three hills". For the heart, the theme's colors, at the
    /// middle of the heart's button, which `Round` centers the heart in
    /// and which the heart's filled outline encloses.
    func testThePictureShowsItsSkyAndTheHeartTurnsRoseWhenTapped() async throws {
        let run = try TodayRun()
        do {
            await run.edge.environment(NuxieMachineEnvironment(dark: true, textSize: 17), now: run.now)
            await run.edge.start(event: "opened", now: run.now)
            let fault = await run.edge.fault
            XCTAssertNil(fault, "the page did not open: \(String(describing: fault))")
            let before = try await run.open()

            let box = try Self.image("A low sun behind three hills", in: before).bounds
            let sky = CGPoint(x: box.minX + (box.width / 4).rounded(.down), y: box.minY + 40)
            let pixel = try TodayFolder.pictureColor(at: sky, coveredBy: box)
            XCTAssertFalse(Self.near(pixel, Self.night), "the picture's sky is the page's color, so it proves nothing")
            let heart = try before.center(of: "Like")
            XCTAssertTrue(before.has("Tap the heart to keep it"), "\(before.reading)")
            before.expect([
                ("the picture's sky", sky, pixel),
                ("the middle of the heart, not liked", heart, Self.quiet),
            ], in: "today's picture")

            try await run.tap(heart)
            let after = try await run.look("liked")
            XCTAssertTrue(after.has("You like this"), "the line under the heart did not follow: \(after.reading)")
            after.expect([
                ("the picture's sky", sky, pixel),
                ("the middle of the heart, liked", heart, Self.rose),
            ], in: "after the tap on the heart")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// The page, presented as a Screen really is, is read by a screen
    /// reader in the order its source writes it: the day line, the close,
    /// the picture, the title, the credit, the heart and the line under it.
    ///
    /// Oracle: the page's own source order in `today.nux`, depth first: the
    /// bar's `text "Today"` and then its close button, then the image, the
    /// title, the credit, and the row of the heart's button and its line.
    /// The list read is the Screen surface's own `accessibilityElements`,
    /// which is the list a screen reader walks, element by element.
    ///
    /// Today the list is known to differ: the screen reads the close before
    /// the day line, the rest in the written order, tracked by UNIV-7562.
    /// The equality alone is marked as an expected failure, strictly, so
    /// the test fails the day the order is fixed and the mark must come
    /// out; opening the page and reading its list stay outside the mark,
    /// so a broken setup still fails plainly.
    @MainActor
    func testAScreenReaderWalksThePageInItsSourceOrder() async throws {
        let host = try await TodayHost.open()
        do {
            let labels = host.labels
            let options = XCTExpectedFailure.Options()
            options.isStrict = true
            XCTExpectFailure("UNIV-7562: the screen reads Close before Today today", options: options) {
                XCTAssertEqual(labels, [
                    "Today", "Close", "A low sun behind three hills", "Low sun, three hills",
                    "Drawn for the first week of spring.", "Like", "Tap the heart to keep it",
                ])
            }
            try await host.close()
        } catch {
            try? await host.close()
            throw error
        }
    }

    // MARK: Helpers

    /// The one image element a screen reader reads as `words`.
    static func image(_ words: String, in look: Look) throws -> NuxieNativeSemanticNode {
        let found = look.nodes.filter { $0.label == words && $0.role == NuxieNativeSemanticRole.image.rawValue }
        guard found.count == 1, let image = found.first else {
            throw Look.Missing(words: words, reading: look.reading)
        }
        return image
    }

    /// Whether two colors are within a few steps in each channel, as
    /// `Look.expect` compares them.
    static func near(_ got: UInt32, _ want: UInt32) -> Bool {
        [16, 8, 0].allSatisfy { shift in
            abs(Int((got >> UInt32(shift)) & 0xFF) - Int((want >> UInt32(shift)) & 0xFF)) <= 6
        }
    }
}

// MARK: - The folder

/// `Fixtures/views-today`, the SDK's own fixture: `main.nux` and
/// `today.nux`, the picture and the font under `assets/`, and the two
/// drawings its symbols name under `symbols/`.
enum TodayFolder {
    private final class Anchor {}

    static let picture = "assets/hills.png"
    static let font = "assets/brand.ttf"
    static let pictureSize = CGSize(width: 1290, height: 1080)

    static func url() throws -> URL {
        try XCTUnwrap(Bundle(for: Anchor.self).url(forResource: "views-today", withExtension: nil),
                      "the test bundle carries views-today/")
    }

    /// The picture's and the font's rows as the host finds them: each
    /// path, the picture's size in pixels, and each size in bytes.
    static func rows() throws -> [NuxieMachineAsset] {
        func size(_ path: String) throws -> UInt64 {
            let file = try url().appendingPathComponent(path)
            return try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)
                .uint64Value
        }
        return [
            NuxieMachineAsset(path: font, kind: .font, byteCount: try size(font)),
            NuxieMachineAsset(path: picture, kind: .picture(width: UInt32(pictureSize.width),
                                                            height: UInt32(pictureSize.height)),
                              byteCount: try size(picture)),
        ]
    }

    /// The folder's plan: its two program files, the two rows, and its
    /// drawings.
    static func plan() throws -> NuxieMachinePlanSource {
        let files = try ["main.nux", "today.nux"].map { path in
            NuxieMachineSourceFile(path: path,
                                   text: try String(contentsOf: url().appendingPathComponent(path), encoding: .utf8))
        }
        return NuxieMachinePlanSource(files: files, assets: try rows(),
                                      drawings: try NuxieMachineDrawing.drawings(inFolder: url()), root: "main",
                                      app: "app", experience: "today", version: 1)
    }

    struct Unreadable: Error, CustomStringConvertible {
        var description: String { "views-today/assets/hills.png could not be read" }
    }

    /// The picture's own color, as 0xRRGGBB, at the point of the frame
    /// `point` (in points) that a box at `box` shows under `fit=cover`: the
    /// picture scaled by the larger of the box's ratios to it and centered
    /// on the box. `Look.color(at:)` reads the frame's pixel whose top left
    /// is at `point` rounded down, two pixels a point, so the point read is
    /// the middle of that pixel.
    static func pictureColor(at point: CGPoint, coveredBy box: CGRect) throws -> UInt32 {
        let scale = max(box.width / pictureSize.width, box.height / pictureSize.height)
        let drawn = CGSize(width: pictureSize.width * scale, height: pictureSize.height * scale)
        let origin = CGPoint(x: box.midX - drawn.width / 2, y: box.midY - drawn.height / 2)
        let half = 0.5 / CGFloat(Look.scale)
        let read = CGPoint(x: point.x.rounded(.down) + half, y: point.y.rounded(.down) + half)
        let x = Int(((read.x - origin.x) / scale).rounded(.down))
        let y = Int(((read.y - origin.y) / scale).rounded(.down))
        guard let source = CGImageSourceCreateWithURL(try url().appendingPathComponent(picture) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == Int(pictureSize.width), image.height == Int(pictureSize.height),
              let one = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))
        else { throw Unreadable() }
        var rgba = [UInt8](repeating: 0, count: 4)
        let drew = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drew else { throw Unreadable() }
        return UInt32(rgba[0]) << 16 | UInt32(rgba[1]) << 8 | UInt32(rgba[2])
    }
}

// MARK: - One run

/// A fresh session over the folder's plan, its clock and what its owner
/// heard, with the folder as its byte source.
final class TodayRun {
    let edge: NuxieMachineEdge
    let owner = CounterOwner()
    private(set) var now: Int64 = 9 * 3_600_000
    private var looked = 0

    init() throws {
        let owner = self.owner
        edge = try NuxieMachineEdge(plan: TodayFolder.plan(), store: NuxieMachineStandInStore(),
                                    bytes: NuxieMachineFolderByteSource(folder: TodayFolder.url()),
                                    onReport: { owner.heard($0) })
    }

    /// The page opened with its picture's and its font's bytes, laid out
    /// at a phone's size, two frames stepped, and drawn.
    func open() async throws -> Look {
        await edge.assetsAnswered()
        await edge.frame(elapsedSeconds: 0, now: now)
        let screen = try await top()
        try await screen.setLayoutSize(width: Float(Look.size.width), height: Float(Look.size.height))
        _ = try await screen.resize(pixelWidth: UInt32(Look.scale) * UInt32(Look.size.width),
                                    pixelHeight: UInt32(Look.scale) * UInt32(Look.size.height))
        for _ in 0..<2 {
            await edge.frame(elapsedSeconds: PictureEdgeTests.tick, now: now)
        }
        return try await look("open")
    }

    /// A pointer down and up at `point`, in points, each in its own frame
    /// a second after the last, then three frames with no pointer.
    func tap(_ point: CGPoint) async throws {
        now += 1000
        let touched = await edge.shown
        for kind in [NuxieNativePointerKind.down, .up] {
            await edge.frame(pointers: [NuxieNativePointerEvent(kind: kind, x: Float(point.x), y: Float(point.y))],
                             on: touched, elapsedSeconds: PictureEdgeTests.tick, now: now)
        }
        for _ in 0..<3 {
            await edge.frame(elapsedSeconds: PictureEdgeTests.tick, now: now)
        }
    }

    /// The top presentation drawn now with its semantic snapshot, kept as
    /// a PNG attachment named `today-<n>-<name>`.
    func look(_ name: String) async throws -> Look {
        let fault = await edge.fault
        XCTAssertNil(fault, "a frame faulted")
        looked += 1
        let screen = try await top()
        let width = Look.scale * Int(Look.size.width)
        let height = Look.scale * Int(Look.size.height)
        let (pixels, semantics) = try await Pixels.render(screen, width: width, height: height,
                                                          scale: Float(Look.scale), capturesSemantics: true)
        try await Pixels.attach(pixels, width: width, height: height, name: "today-\(looked)-\(name)")
        let capture = try XCTUnwrap(semantics, "the frame has no semantic snapshot")
        return Look(pixels: pixels, nodes: capture.tree.visibleReadingOrder)
    }

    func close() async throws {
        try await edge.close()
    }

    private func top() async throws -> NuxieNativeRuntime {
        let screen = await edge.screen()
        return try XCTUnwrap(screen, "nothing is presented")
    }
}

// MARK: - Presented as a Screen

/// The page's top presentation shown by a Screen controller in a window,
/// as `Reader.open` in `CounterAccessibilityTests.swift` shows a page, with
/// the folder as its byte source: the picture's and the font's bytes are
/// waited for, and one frame opens the page with them, before the
/// controller is made.
@MainActor
private final class TodayHost {
    let run: TodayRun
    let loop: NuxieMachineScreenLoop
    let controller: NuxieMachineScreenViewController
    let window: UIWindow
    let surface: UIView

    private init(run: TodayRun, loop: NuxieMachineScreenLoop, controller: NuxieMachineScreenViewController,
                 window: UIWindow, surface: UIView) {
        self.run = run
        self.loop = loop
        self.controller = controller
        self.window = window
        self.surface = surface
    }

    /// The page started with `opened`, presented by its controller in a
    /// window at a phone's size, laid out at its surface's size, two frames
    /// stepped, and drawn with its semantic snapshot, which the controller
    /// shows.
    static func open() async throws -> TodayHost {
        let run = try TodayRun()
        await run.edge.start(event: "opened", now: run.now)
        await run.edge.assetsAnswered()
        await run.edge.frame(elapsedSeconds: 0, now: run.now)
        let stack = await run.edge.stack
        let presented = try XCTUnwrap(stack.last, "the start presents a Screen")
        let loop = NuxieMachineScreenLoop(edge: run.edge)
        let controller = NuxieMachineScreenViewController(presenting: presented, loop: loop)
        controller.additionalSafeAreaInsets = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: CounterDriverEdgeTests.width,
                                            height: CounterDriverEdgeTests.height))
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        let surface = try XCTUnwrap(controller.view.subviews.first, "the Screen's surface")
        let host = TodayHost(run: run, loop: loop, controller: controller, window: window, surface: surface)
        do {
            try await host.show()
        } catch {
            try? await host.close()
            throw error
        }
        return host
    }

    private func show() async throws {
        let screen = await run.edge.screen()
        let runtime = try XCTUnwrap(screen, "nothing is presented")
        let size = surface.bounds.size
        try await runtime.setLayoutSize(width: Float(size.width), height: Float(size.height))
        _ = try await runtime.resize(pixelWidth: UInt32(2 * size.width), pixelHeight: UInt32(2 * size.height))
        for _ in 0..<2 {
            await run.edge.frame(elapsedSeconds: PictureEdgeTests.tick, now: run.now)
        }
        let fault = await run.edge.fault
        XCTAssertNil(fault, "a frame faulted")
        let frame = try await DrawnFrame.read(runtime, reported: [], name: "today-hosted", size: size,
                                              capturesSemantics: true)
        controller.show(try XCTUnwrap(frame.semantics, "the frame has no semantic snapshot"))
    }

    /// The elements of the surface's own `accessibilityElements`, in their
    /// order: the list a screen reader walks.
    var elements: [UIAccessibilityElement] {
        (surface.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
            .filter(\.isAccessibilityElement)
    }

    var labels: [String] { elements.compactMap(\.accessibilityLabel) }

    func close() async throws {
        loop.stop()
        try await run.close()
        withExtendedLifetime(window) {}
    }
}
#endif
