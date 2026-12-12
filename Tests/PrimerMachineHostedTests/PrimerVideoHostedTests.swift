#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import ImageIO
import Metal
import Nuxie
import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime
import QuartzCore
import UIKit
import XCTest

/// Hosted iOS simulator proof that a Nux component with `video` + `poster` +
/// `autoplay=true` + `muted=true` + `loop=true` opens in a real `UIWindow` via
/// `PrimerMachineSheetPresenter` and `PrimerMachineScreenLoop`, decodes and
/// presents live video frames onto Metal, suspends cleanly on background, and
/// releases all decoders and temporary disk files immediately on dismissal.
@MainActor
final class PrimerVideoHostedTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    func testHostedNuxVideoPlaysLiveFramesAndReleasesDecodersOnDismissal() async throws {
        let folder = try XCTUnwrap(
            Bundle.main.url(forResource: "views-video", withExtension: nil),
            "runtime host app bundle carries views-video/"
        )
        let clipBytes = try Data(contentsOf: folder.appendingPathComponent("assets/clip.mp4"))
        let posterBytes = try Data(contentsOf: folder.appendingPathComponent("assets/poster.png"))
        let mainSource = try String(contentsOf: folder.appendingPathComponent("main.pr"), encoding: .utf8)

        let plan = PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: mainSource)],
            assets: [
                PrimerMachineAsset(path: "assets/poster.png", kind: .picture(width: 64, height: 32),
                                  byteCount: UInt64(posterBytes.count)),
                PrimerMachineAsset(path: "assets/clip.mp4", kind: .video(width: 64, height: 32),
                                  byteCount: UInt64(clipBytes.count)),
            ],
            root: "main",
            app: "app",
            experience: "hosted-video",
            version: 1
        )

        let presenting = UIViewController()
        window = try sceneWindow(presenting)

        let presenter = PrimerMachineSheetPresenter(host: presenting, onStatus: { _ in })
        await presenter.start(
            plan: plan,
            store: PrimerMachineStandInStore(),
            bytes: PrimerMachineFolderByteSource(folder: folder),
            event: "opened"
        )

        // Wait for the presented page to draw in the real window via CADisplayLink.
        func presentedPage() -> PrimerMachineScreenViewController? {
            (presenting.presentedViewController as? PrimerMachineSegmentController)?.topViewController
                as? PrimerMachineScreenViewController
        }
        try await waitUntil("hosted video page is presented and drawn", seconds: 5) {
            guard let page = presentedPage() else { return false }
            return page.assets == .ready && page.framesDrawn > 0
        }
        let page = try XCTUnwrap(presentedPage())
        let loop = try XCTUnwrap(presenter.screenLoop, "presenter has no screen loop")

        // Wait for live video decoding and frame presentation driven by the display loop.
        var activeTempFiles: [URL] = []
        try await waitUntilAsync("hosted Nux video decodes and presents live frames", seconds: 8) {
            let stats = await loop.edge.videoStats()
            if stats.deliveredFrames >= 2 && stats.activeDecoderCount == 1 {
                activeTempFiles = stats.activeTempFileURLs
                return true
            }
            return false
        }
        XCTAssertEqual(activeTempFiles.count, 1, "expected 1 active temp file for live video")
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeTempFiles[0].path))

        // Read back the rendered Metal frame from the live screen loop and verify
        // the video box shows a decoded red or blue video pixel (not the green poster).
        let liveColor = try await readPixel(at: CGPoint(x: 120, y: 70), page: page, loop: loop,
                                            attachmentName: "hosted-video-live")
        XCTAssertTrue(Self.isRedOrBlue(liveColor),
                      "expected red or blue decoded video pixel, got #\(String(format: "%06x", liveColor))")

        // Backgrounding suspends active decoders; foregrounding resumes playback.
        let beforeBackground = await loop.edge.videoStats().deliveredFrames
        await presenter.presence(here: false)
        try await waitUntilAsync("background suspends active video decoders", seconds: 5) {
            let stats = await loop.edge.videoStats()
            return stats.suspensionReasons.contains(2) && stats.activeDecoderCount == 0
        }
        await presenter.presence(here: true)
        try await waitUntilAsync("foreground resumes active video playback", seconds: 8) {
            let stats = await loop.edge.videoStats()
            return stats.suspensionReasons.isEmpty
                && stats.activeDecoderCount == 1
                && stats.deliveredFrames > beforeBackground
        }

        // Dismiss by closing the Experience and verify zero leaked decoders or temp files.
        presenter.end()
        try await waitUntil("hosted video Experience finishes dismissal", seconds: 5) {
            presenting.presentedViewController == nil && presenter.screenLoop == nil
        }

        let afterDismiss = await loop.edge.videoStats()
        XCTAssertEqual(afterDismiss.activeDecoderCount, 0, "decoder leaked after dismissal")
        XCTAssertEqual(afterDismiss.activeTempFileURLs, [], "temp file still tracked after dismissal")
        XCTAssertEqual(afterDismiss.pendingPrepareCount, 0)
        for file in activeTempFiles {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
                           "temp file leaked on disk after dismissal: \(file.path)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path),
                           "temp directory leaked on disk after dismissal")
        }
    }

    // MARK: - Helpers

    private func waitUntilAsync(_ description: String, seconds: TimeInterval = 5,
                                condition: @MainActor () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while try await !condition() {
            guard Date() < deadline else {
                XCTFail("timed out waiting until \(description)")
                return
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func readPixel(at point: CGPoint, page: PrimerMachineScreenViewController,
                           loop: PrimerMachineScreenLoop, attachmentName: String) async throws -> UInt32 {
        try await loop.lane.inLane {
            let fetched = await loop.edge.drawing(for: page.shown)
            let drawing = try XCTUnwrap(fetched)
            let facts = page.surfaceFacts
            let drawn = try XCTUnwrap(facts.drawn)
            let width = Int(drawn.width)
            let height = Int(drawn.height)
            let scale = Float(facts.contentsScale)
            let device = try await drawing.player.metalDevice().value
            let layer = CAMetalLayer()
            layer.device = device
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = false
            layer.drawableSize = CGSize(width: width, height: height)
            layer.maximumDrawableCount = 2
            layer.allowsNextDrawableTimeout = true
            guard let drawable = layer.nextDrawable() else {
                throw XCTSkip("This host cannot vend a CAMetalDrawable")
            }
            let bytesPerRow = (width * 4 + 255) & ~255
            let buffer = try XCTUnwrap(device.makeBuffer(length: bytesPerRow * height, options: .storageModeShared))
            let signal = HostedDrawSignal()
            let frame = try await drawing.player.renderFrame(
                layoutScaleFactor: scale,
                drawable: .available(NuxieNativeDrawable(drawable)),
                clearColor: drawing.canvas,
                readback: NuxieNativeFrameReadback(buffer: buffer, bytesPerRow: bytesPerRow),
                capturesSemantics: false,
                completion: { signal.fire() }
            )
            try await signal.wait(seconds: 2)
            XCTAssertEqual(frame.outcome.disposition, .presented)

            let source = buffer.contents().assumingMemoryBound(to: UInt8.self)
            var pixels = Data(capacity: width * height * 4)
            for row in 0..<height {
                pixels.append(source + row * bytesPerRow, count: width * 4)
            }
            try Self.attachPNG(pixels: pixels, width: width, height: height, name: attachmentName)

            let x = Int((point.x * CGFloat(scale)).rounded(.down))
            let y = Int((point.y * CGFloat(scale)).rounded(.down))
            let offset = pixels.startIndex + (y * width + x) * 4
            let blue = UInt32(pixels[offset])
            let green = UInt32(pixels[offset + 1])
            let red = UInt32(pixels[offset + 2])
            return red << 16 | green << 8 | blue
        }
    }

    private static func isRedOrBlue(_ rgb: UInt32) -> Bool {
        let r = Int((rgb >> 16) & 0xFF)
        let g = Int((rgb >> 8) & 0xFF)
        let b = Int(rgb & 0xFF)
        return (r > 150 && g < 80 && b < 80) || (b > 150 && r < 80 && g < 80)
    }

    private static func attachPNG(pixels: Data, width: Int, height: Int, name: String) throws {
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let png = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let attachment = XCTAttachment(data: png as Data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        XCTContext.runActivity(named: name) { $0.add(attachment) }
    }
}

private final class HostedDrawSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() { lock.withLock { fired = true } }

    func wait(seconds: Double) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !lock.withLock({ fired }) {
            guard Date() < deadline else {
                throw NSError(domain: "PrimerVideoHostedTests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "hosted video render did not complete"])
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}
#endif
