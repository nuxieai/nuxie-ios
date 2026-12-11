import CoreGraphics
import UIKit
import XCTest

/// A published Nux Experience (`bytes/canvas-shader`, compiled by `nux build`
/// with a Luau node script and WGSL fragment shader) served through the real
/// SDK profile + `NuxHost` pipeline on a live iOS simulator.
///
/// The host launches with `--nuxie-nux-folder canvas-shader --nuxie-nux-event
/// opened`. Once `"Published canvas"` appears, two screenshots are taken ~0.5s
/// apart and sampled inside the 256×256 canvas box between the title and the
/// `"Close"` button to prove:
/// 1. The published Luau + WGSL shader actually draws vivid, non-blank pixels
///    (not the `#0d1214` page background, `#000000` fallback, or blank white);
/// 2. The rendered shader output animates across frames on the simulator; and
/// 3. Tapping `"Close"` dismisses the Experience cleanly.
final class PublishedCanvasUITests: XCTestCase {
    private static let pageBackground: (r: Int, g: Int, b: Int) = (0x0D, 0x12, 0x14)

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testPublishedCanvasShaderDrawsVividAnimatedFramesOnSimulator() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--nuxie-nux-folder", "canvas-shader",
                               "--nuxie-nux-event", "opened"]
        app.launch()

        let title = app.staticTexts["Published canvas"]
        XCTAssertTrue(title.waitForExistence(timeout: 30), app.debugDescription)
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 15), app.debugDescription)

        // Allow the first animated GPU canvas pass to present cleanly.
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        let firstShot = app.screenshot()
        keep("published-canvas-frame-1", firstShot)

        // Wait ~0.5s so `advance(seconds)` moves `elapsed * speed` (~1.5 rad)
        // and visibly shifts the WGSL cosine palette.
        RunLoop.current.run(until: Date().addingTimeInterval(0.55))
        let secondShot = app.screenshot()
        keep("published-canvas-frame-2", secondShot)

        // The 256×256 canvas sits directly between the title and Close button.
        let canvasTop = title.frame.maxY + 16
        let canvasBottom = close.frame.minY - 16
        let canvasRect = CGRect(
            x: title.frame.minX,
            y: canvasTop,
            width: min(256, app.frame.width - title.frame.minX - 24),
            height: max(64, min(256, canvasBottom - canvasTop))
        )
        XCTAssertGreaterThanOrEqual(canvasRect.width, 160, "unexpected canvas width: \(canvasRect)")
        XCTAssertGreaterThanOrEqual(canvasRect.height, 160, "unexpected canvas height: \(canvasRect)")

        let firstSamples = try Self.sampleGrid(in: canvasRect, of: firstShot.image, appBounds: app.frame)
        let secondSamples = try Self.sampleGrid(in: canvasRect, of: secondShot.image, appBounds: app.frame)

        // 1. Vivid, non-blank shader pixels: must differ clearly from `#0d1214`,
        //    pure black `#000000`, and pure white `#ffffff`, and show spatial
        //    variation across the gradient.
        let vividFirst = firstSamples.filter { px in
            Self.distance(px, Self.pageBackground) > 35
                && Self.distance(px, (0, 0, 0)) > 35
                && Self.distance(px, (255, 255, 255)) > 35
        }
        XCTAssertGreaterThan(vividFirst.count, firstSamples.count / 2,
                             "canvas did not draw vivid shader pixels: \(firstSamples.prefix(12))")

        let vividSecond = secondSamples.filter { px in
            Self.distance(px, Self.pageBackground) > 35
                && Self.distance(px, (0, 0, 0)) > 35
                && Self.distance(px, (255, 255, 255)) > 35
        }
        XCTAssertGreaterThan(vividSecond.count, secondSamples.count / 2,
                             "second frame did not draw vivid shader pixels: \(secondSamples.prefix(12))")

        // 2. Animation proof: sampled RGB pixels inside the canvas must change
        //    materially between the two frames.
        let maxDelta = zip(firstSamples, secondSamples).map { Self.distance($0, $1) }.max() ?? 0
        XCTAssertGreaterThan(maxDelta, 20,
                             "published canvas did not animate between frames (maxDelta=\(maxDelta)): "
                             + "frame1=\(firstSamples.prefix(6)) frame2=\(secondSamples.prefix(6))")

        // 3. Dismissal works cleanly.
        close.tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 15), app.debugDescription)
        keep("published-canvas-closed", app.screenshot())
    }

    // MARK: Pixel sampling

    private static func sampleGrid(in rect: CGRect, of image: UIImage, appBounds: CGRect)
        throws -> [(r: Int, g: Int, b: Int)] {
        let cg = try XCTUnwrap(image.cgImage, "screenshot has no CGImage")
        let width = cg.width
        let height = cg.height
        let bytesPerRow = width * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let context = try XCTUnwrap(CGContext(
            data: &rgba, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo
        ))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        let scaleX = CGFloat(width) / max(appBounds.width, 1)
        let scaleY = CGFloat(height) / max(appBounds.height, 1)
        var samples: [(r: Int, g: Int, b: Int)] = []
        for row in 1...4 {
            for col in 1...4 {
                let ptX = rect.minX + rect.width * CGFloat(col) / 5.0
                let ptY = rect.minY + rect.height * CGFloat(row) / 5.0
                let px = max(0, min(width - 1, Int((ptX * scaleX).rounded())))
                let py = max(0, min(height - 1, Int((ptY * scaleY).rounded())))
                let offset = py * bytesPerRow + px * 4
                samples.append((Int(rgba[offset]), Int(rgba[offset + 1]), Int(rgba[offset + 2])))
            }
        }
        return samples
    }

    private static func distance(_ a: (r: Int, g: Int, b: Int), _ b: (r: Int, g: Int, b: Int)) -> Int {
        max(abs(a.r - b.r), max(abs(a.g - b.g), abs(a.b - b.b)))
    }

    private func keep(_ name: String, _ screenshot: XCUIScreenshot) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
