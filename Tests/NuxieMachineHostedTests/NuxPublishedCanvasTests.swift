#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Metal
import Nuxie
import NuxieMachine
import NuxieMachineTestSupport
import NuxieRuntime
import QuartzCore
import UIKit
import XCTest

/// A published Nux Experience containing a `nuxie/graphics` `canvas` backed by
/// compiled Luau bytecode (`scripts/gradient.luau`) and a compiled multi-target
/// WGSL shader (`shaders/gradient.wgsl`), served over an ingest-style HTTP stub
/// and opened through `NuxHost` on the iOS simulator.
@MainActor
final class NuxPublishedCanvasTests: XCTestCase {
    private static let scriptPath = "scripts/gradient.luau"
    private static let shaderPath = "shaders/gradient.wgsl"
    private static let pageBackground: UInt32 = 0x0D_1214

    private var directory: URL!
    private var window: UIWindow?

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        PublishedCanvasNetwork.clear()
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        PublishedCanvasNetwork.clear()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Serves the published `bytes/canvas-shader` Experience through `NuxHost`
    /// and proves:
    /// (a) both the compiled Luau script (`kind: "script"`) and compiled WGSL
    ///     shader (`kind: "shader"`) are fetched by their `nux/assets/sha256/`
    ///     keys, verified by SHA-256, and stored under `NuxFiles`; and
    /// (b) direct Metal readback of two rendered frames separated in time draws
    ///     vivid non-background shader pixels inside the 256×256 canvas box,
    ///     keeps `#0d1214` outside it, and animates across frames.
    func testPublishedCanvasScriptAndShaderAreFetchedVerifiedAndDrawAnimatedMetalFrames() async throws {
        let fixture = try loadFixture()
        let scriptAsset = try XCTUnwrap(fixture.publication.assets.first { $0.path == Self.scriptPath })
        let shaderAsset = try XCTUnwrap(fixture.publication.assets.first { $0.path == Self.shaderPath })
        XCTAssertEqual(scriptAsset.kind, "script")
        XCTAssertEqual(shaderAsset.kind, "shader")

        var served: [String: Data] = [
            "/\(fixture.publication.plan.key)": fixture.planBytes,
            "/\(fixture.publication.views.key)": fixture.viewsBytes,
        ]
        for (key, bytes) in fixture.assetBytes {
            served["/\(key)"] = bytes
        }
        PublishedCanvasNetwork.serve(served)

        let (host, presenting, files) = try await beginHost()
        await host.profile([fixture.publication], assetBase: PublishedCanvasNetwork.assetBase, person: person, admission: 1)

        let planPlace = await files.place(fixture.publication.plan.sha256)
        let viewsPlace = await files.place(fixture.publication.views.sha256)
        let scriptPlace = await files.place(scriptAsset.sha256)
        let shaderPlace = await files.place(shaderAsset.sha256)
        try await waitUntil("plan, views, script, and shader are stored on disk") {
            FileManager.default.fileExists(atPath: planPlace.path)
                && FileManager.default.fileExists(atPath: viewsPlace.path)
                && FileManager.default.fileExists(atPath: scriptPlace.path)
                && FileManager.default.fileExists(atPath: shaderPlace.path)
        }
        try await waitUntil("the Experience device opens") {
            host.told(fixture.publication.experienceId) != nil
        }

        // (a) Both script and shader were fetched by key and stored verified.
        let requested = PublishedCanvasNetwork.requestedPaths
        XCTAssertTrue(requested.contains("/\(scriptAsset.key)"), "missing script fetch: \(requested)")
        XCTAssertTrue(requested.contains("/\(shaderAsset.key)"), "missing shader fetch: \(requested)")
        XCTAssertEqual(Self.sha256Hex(try Data(contentsOf: scriptPlace)), scriptAsset.sha256)
        XCTAssertEqual(Self.sha256Hex(try Data(contentsOf: shaderPlace)), shaderAsset.sha256)

        // Start on `opened` and wait for the page to draw.
        await host.offer(NuxEvent(name: "opened", at: Date(), values: [:], person: person))
        let page = try await presentedPage(on: presenting)
        try await waitUntil("the published canvas page finishes loading assets and draws") {
            page.assets == .ready && page.framesDrawn > 0
        }
        XCTAssertTrue(try Self.view("nuxie-experience-loading-shell", in: page).isHidden)
        XCTAssertTrue(try Self.recoveryView(in: page).isHidden)

        // (b) Read back two Metal frames separated in time so `advance(seconds)`
        //     updates the WGSL uniform buffer and shifts pixel colors.
        let presenter = try XCTUnwrap(host.presenter(fixture.publication.experienceId), "no active presenter")
        let loop = try XCTUnwrap(presenter.screenLoop, "presenter has no screen loop")
        let first = try await readRenderedPage(page: page, loop: loop, attachmentName: "published-canvas-metal-1")
        try await Task.sleep(nanoseconds: 500_000_000)
        let second = try await readRenderedPage(page: page, loop: loop, attachmentName: "published-canvas-metal-2")

        let titleNode = try XCTUnwrap(first.nodes.first { $0.label == "Published canvas" },
                                      "missing title node: \(first.nodes)")
        let closeNode = try XCTUnwrap(first.nodes.first { $0.label == "Close" },
                                      "missing close node: \(first.nodes)")
        let canvasMinX = titleNode.bounds.minX
        let canvasMinY = titleNode.bounds.maxY + 16
        let canvasRect = CGRect(
            x: canvasMinX,
            y: canvasMinY,
            width: 256,
            height: min(256, max(64, closeNode.bounds.minY - 16 - canvasMinY))
        )

        var firstColors: [UInt32] = []
        var secondColors: [UInt32] = []
        for row in 1...4 {
            for col in 1...4 {
                let pt = CGPoint(
                    x: canvasRect.minX + canvasRect.width * CGFloat(col) / 5.0,
                    y: canvasRect.minY + canvasRect.height * CGFloat(row) / 5.0
                )
                firstColors.append(first.color(at: pt))
                secondColors.append(second.color(at: pt))
            }
        }

        let vividFirst = firstColors.filter {
            Self.channelDistance($0, Self.pageBackground) > 35
                && Self.channelDistance($0, 0x00_0000) > 35
                && Self.channelDistance($0, 0xFF_FFFF) > 35
        }
        XCTAssertGreaterThan(vividFirst.count, firstColors.count / 2,
                             "published canvas did not draw vivid Metal pixels: \(firstColors.map { String(format: "%06x", $0) })")

        let maxDelta = zip(firstColors, secondColors).map { Self.channelDistance($0, $1) }.max() ?? 0
        XCTAssertGreaterThan(maxDelta, 20,
                             "published canvas did not animate across Metal frames (maxDelta=\(maxDelta))")

        // Background outside the 256×256 canvas stays `#0d1214`.
        let outside = first.color(at: CGPoint(x: canvasRect.maxX + 20, y: canvasRect.midY))
        XCTAssertLessThanOrEqual(Self.channelDistance(outside, Self.pageBackground), 4,
                                 "background outside canvas was #\(String(format: "%06x", outside))")

        await host.end()
    }

    // MARK: Helpers

    private struct LoadedFixture {
        let publication: NuxPublication
        let planBytes: Data
        let viewsBytes: Data
        let assetBytes: [String: Data]
    }

    private func loadFixture() throws -> LoadedFixture {
        let folder = try bytesFolder("canvas-shader")
        var entry = try jsonObject(folder.appendingPathComponent("manifest.json"))
        let provenance = try jsonObject(folder.appendingPathComponent("provenance.json"))
        let identity = try XCTUnwrap(provenance["identity"] as? [String: Any], "provenance missing identity")
        entry.merge(identity) { _, added in added }
        let data = try JSONSerialization.data(withJSONObject: entry)
        let publication = try JSONDecoder().decode(NuxPublication.self, from: data)
        let planBytes = try Data(contentsOf: folder.appendingPathComponent(publication.plan.key))
        let viewsBytes = try Data(contentsOf: folder.appendingPathComponent(publication.views.key))
        var assetBytes: [String: Data] = [:]
        for asset in publication.assets {
            assetBytes[asset.key] = try Data(contentsOf: folder.appendingPathComponent(asset.key))
        }
        return LoadedFixture(publication: publication, planBytes: planBytes, viewsBytes: viewsBytes,
                             assetBytes: assetBytes)
    }

    private func jsonObject(_ url: URL) throws -> [String: Any] {
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try XCTUnwrap(raw as? [String: Any], "\(url.path) is not a JSON object")
    }

    private func beginHost() async throws -> (NuxHost, UIViewController, NuxFiles) {
        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [PublishedCanvasNetwork.self]
        let session = URLSession(configuration: sessionConfiguration)
        let files = NuxFiles(directory: directory.appendingPathComponent("files", isDirectory: true), session: session)
        let services = NuxExperienceServices(directory: directory, files: files, store: NoStore(), install: UUID(),
                                             tracks: NoTracks())
        let host = NuxHost(presentingFrom: { presenting })
        await host.begin(services)
        host.personIs(person)
        return (host, presenting, files)
    }

    private func presentedPage(on presenting: UIViewController) async throws -> NuxieMachineScreenViewController {
        func current() -> NuxieMachineScreenViewController? {
            (presenting.presentedViewController as? NuxieMachineSegmentController)?.topViewController
                as? NuxieMachineScreenViewController
        }
        try await waitUntil("the Experience page is presented") { current() != nil }
        return try XCTUnwrap(current())
    }

    private func readRenderedPage(page: NuxieMachineScreenViewController, loop: NuxieMachineScreenLoop,
                                  attachmentName: String) async throws -> CanvasRenderedPage {
        try await loop.lane.inLane {
            let fetched = await loop.edge.drawing(for: page.shown)
            let drawing = try XCTUnwrap(fetched, "edge has no drawing for the presented page")
            let facts = page.surfaceFacts
            let drawn = try XCTUnwrap(facts.drawn, "surface has not recorded a drawn size")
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
            let completed = CanvasDrawSignal()
            let frame = try await drawing.player.renderFrame(
                layoutScaleFactor: scale,
                drawable: .available(NuxieNativeDrawable(drawable)),
                clearColor: drawing.canvas,
                readback: NuxieNativeFrameReadback(buffer: buffer, bytesPerRow: bytesPerRow),
                capturesSemantics: true,
                completion: { completed.fire() }
            )
            try await completed.wait(seconds: 2)
            XCTAssertEqual(frame.outcome.disposition, .presented)
            let source = buffer.contents().assumingMemoryBound(to: UInt8.self)
            var pixels = Data(capacity: width * height * 4)
            for row in 0..<height {
                pixels.append(source + row * bytesPerRow, count: width * 4)
            }
            try Self.attachPNG(pixels: pixels, width: width, height: height, name: attachmentName)
            let nodes = try XCTUnwrap(frame.semantics, "rendered frame has no semantic snapshot")
                .tree.visibleReadingOrder
            return CanvasRenderedPage(pixels: pixels, width: width, height: height, scale: CGFloat(scale), nodes: nodes)
        }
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

    private static func recoveryView(in page: NuxieMachineScreenViewController) throws -> ExperienceShellRecoveryView {
        try XCTUnwrap(view("nuxie-experience-recovery-shell", in: page) as? ExperienceShellRecoveryView)
    }

    private static func view(_ identifier: String, in page: NuxieMachineScreenViewController) throws -> UIView {
        let found = matchingViews(identifier, in: page.view)
        XCTAssertEqual(found.count, 1, "expected 1 view with id \(identifier), found \(found.count)")
        return try XCTUnwrap(found.first, "no view with id \(identifier)")
    }

    private static func matchingViews(_ identifier: String, in root: UIView) -> [UIView] {
        (root.accessibilityIdentifier == identifier ? [root] : [])
            + root.subviews.flatMap { matchingViews(identifier, in: $0) }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func channelDistance(_ a: UInt32, _ b: UInt32) -> Int {
        [16, 8, 0].map { shift in
            abs(Int((a >> UInt32(shift)) & 0xFF) - Int((b >> UInt32(shift)) & 0xFF))
        }.max() ?? 0
    }

    private struct NoStore: NuxStoreService {
        func product(id: String) async throws -> NuxStoreProduct? { nil }
        func purchase(id: String, for person: UInt64, from publication: NuxPublication) async -> NuxPurchaseStatus {
            .failed
        }
        func restore(for person: UInt64) async -> NuxPurchaseStatus { .failed }
    }

    private struct NoTracks: NuxTrackService {
        func capture(_ track: NuxTrack) async -> Bool { true }
    }
}

private let person: UInt64 = 1

private struct CanvasRenderedPage {
    let pixels: Data
    let width: Int
    let height: Int
    let scale: CGFloat
    let nodes: [NuxieNativeSemanticNode]

    func color(at point: CGPoint) -> UInt32 {
        let x = max(0, min(width - 1, Int((point.x * scale).rounded())))
        let y = max(0, min(height - 1, Int((point.y * scale).rounded())))
        let offset = (y * width + x) * 4
        let blue = UInt32(pixels[offset])
        let green = UInt32(pixels[offset + 1])
        let red = UInt32(pixels[offset + 2])
        return (red << 16) | (green << 8) | blue
    }
}

private final class CanvasDrawSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() {
        lock.withLock { fired = true }
    }

    func wait(seconds: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if lock.withLock({ fired }) { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("timed out waiting for Metal readback completion")
    }
}

private final class PublishedCanvasNetwork: URLProtocol {
    static let host = "assets.canvas-shader.nuxie.test"
    static let assetBase = URL(string: "https://\(host)/")!

    private static let state = State()

    static func serve(_ files: [String: Data]) {
        state.serve(files)
    }

    static func clear() {
        state.clear()
    }

    static var requestedPaths: [String] {
        state.requestedPaths
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == host
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == Self.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        guard let body = Self.state.recordAndLookup(url.path) else {
            if let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil) {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            } else {
                client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            }
            return
        }
        let headers = [
            "Content-Type": "application/octet-stream",
            "Content-Length": String(body.count),
        ]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var files: [String: Data] = [:]
        private var requested: [String] = []

        func serve(_ files: [String: Data]) {
            lock.withLock {
                self.files = files
                self.requested = []
            }
        }

        func clear() {
            lock.withLock {
                self.files = [:]
                self.requested = []
            }
        }

        func recordAndLookup(_ path: String) -> Data? {
            lock.withLock {
                requested.append(path)
                return files[path]
            }
        }

        var requestedPaths: [String] {
            lock.withLock { requested }
        }
    }
}
#endif
