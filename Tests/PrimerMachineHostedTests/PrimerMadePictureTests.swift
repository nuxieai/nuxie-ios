#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import CryptoKit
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

/// A published Experience whose start component shows one picture made by
/// `nuxie/media` (`bytes/made-picture`, whose views name
/// `.nuxie/media/<sha256>.png` and whose manifest lists it under
/// `nux/assets/sha256/<sha256>`), served over an ingest-style HTTP stub and
/// opened through `PrimerHost` on the simulator.
///
/// The picture is the same 120 by 60 four-quadrant PNG as `views-picture`:
/// red (#d83030) top left, green (#30a848) top right, blue (#3058d8) bottom
/// left, and yellow (#f0c820) bottom right, drawn with `fit="fill"` in a
/// 200 by 200 box at (20, 20) over #0d1214.
@MainActor
final class PrimerMadePictureTests: XCTestCase {
    private static let pictureHash = "bbd19cd88f82bd05a2d5b1f9f0e414f0ae0099eed91b335e25446cadffbb0a1f"
    private static let picturePath = ".nuxie/media/\(pictureHash).png"
    private static let pictureKey = "nux/assets/sha256/\(pictureHash)"

    private static let red: UInt32 = 0xD8_3030
    private static let green: UInt32 = 0x30_A848
    private static let blue: UInt32 = 0x30_58D8
    private static let yellow: UInt32 = 0xF0_C820
    private static let pageBackground: UInt32 = 0x0D_1214
    private static let pictureBox = CGRect(x: 20, y: 20, width: 200, height: 200)

    private var directory: URL!
    private var window: UIWindow?

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        MadePictureNetwork.clear()
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        MadePictureNetwork.clear()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Serves the published Experience as ingest does (assetBase + key), opens
    /// it through `PrimerHost`, and verifies:
    /// (a) the made picture is fetched by its `nux/assets/sha256/<h>` key,
    ///     its SHA-256 is verified, and its exact bytes are stored under
    ///     `PrimerFiles`; and
    /// (b) the rendered page draws all four quadrants in the picture's colors
    ///     inside the 200 by 200 box, the #0d1214 page background outside it,
    ///     and exposes the `"Made picture"` image element at the box's bounds.
    func testPublishedMadePictureIsFetchedByKeyVerifiedAndDrawnInItsColors() async throws {
        let fixture = try loadFixture()
        let asset = try XCTUnwrap(fixture.publication.assets.first)
        XCTAssertEqual(fixture.publication.assets.count, 1)
        XCTAssertEqual(asset.path, Self.picturePath)
        XCTAssertEqual(asset.key, Self.pictureKey)
        XCTAssertEqual(asset.sha256, Self.pictureHash)

        MadePictureNetwork.serve([
            "/\(fixture.publication.plan.key)": fixture.planBytes,
            "/\(fixture.publication.views.key)": fixture.viewsBytes,
            "/\(asset.key)": fixture.pictureBytes,
        ])

        let (host, presenting, files) = try await beginHost()
        await host.profile([fixture.publication], assetBase: MadePictureNetwork.assetBase, person: person, admission: 1)

        // Wait until plan, views, and the prefetched made picture are on disk,
        // and the Experience's device is open.
        let planPlace = await files.place(fixture.publication.plan.sha256)
        let viewsPlace = await files.place(fixture.publication.views.sha256)
        let picturePlace = await files.place(asset.sha256)
        try await waitUntil("plan, views, and made picture are stored on disk") {
            FileManager.default.fileExists(atPath: planPlace.path)
                && FileManager.default.fileExists(atPath: viewsPlace.path)
                && FileManager.default.fileExists(atPath: picturePlace.path)
        }
        try await waitUntil("the Experience device opens") {
            host.told(fixture.publication.experienceId) != nil
        }

        // (a) Fetched by its published key and stored verified under its SHA-256.
        let requested = MadePictureNetwork.requestedPaths
        XCTAssertTrue(requested.contains("/\(Self.pictureKey)"),
                      "expected request for /\(Self.pictureKey), got \(requested)")
        let storedBytes = try Data(contentsOf: picturePlace)
        XCTAssertEqual(storedBytes, fixture.pictureBytes)
        XCTAssertEqual(Self.sha256Hex(storedBytes), Self.pictureHash)

        // Start the Experience on `opened` and wait until the page has drawn.
        await host.offer(PrimerEvent(name: "opened", at: Date(), values: [:], person: person))
        let page = try await presentedPage(on: presenting)
        try await waitUntil("the page finishes loading assets and draws a frame") {
            page.assets == .ready && page.framesDrawn > 0
        }
        XCTAssertTrue(try Self.view("nuxie-experience-loading-shell", in: page).isHidden,
                      "loading view stayed visible after the picture drew")
        XCTAssertTrue(try Self.recoveryView(in: page).isHidden,
                      "recovery view showed for a valid made picture")

        // (b) Read back the rendered Metal frame from the live runtime player
        //     and verify the picture's four quadrant colors and background.
        let presenter = try XCTUnwrap(host.presenter(fixture.publication.experienceId), "no active presenter")
        let loop = try XCTUnwrap(presenter.screenLoop, "presenter has no screen loop")
        let rendered = try await readRenderedPage(page: page, loop: loop, attachmentName: "made-picture-valid")
        rendered.expect([
            ("top left quadrant", CGPoint(x: 70, y: 70), Self.red),
            ("top right quadrant", CGPoint(x: 170, y: 70), Self.green),
            ("bottom left quadrant", CGPoint(x: 70, y: 170), Self.blue),
            ("bottom right quadrant", CGPoint(x: 170, y: 170), Self.yellow),
            ("right of box (page background)", CGPoint(x: 300, y: 100), Self.pageBackground),
            ("below box (page background)", CGPoint(x: 70, y: 350), Self.pageBackground),
        ])

        let images = rendered.nodes.filter { $0.role == NuxieNativeSemanticRole.image.rawValue }
        XCTAssertEqual(images.map(\.label), ["Made picture"], "image elements: \(images)")
        if let image = images.first {
            XCTAssertEqual(image.bounds.minX, Self.pictureBox.minX, accuracy: 0.5)
            XCTAssertEqual(image.bounds.minY, Self.pictureBox.minY, accuracy: 0.5)
            XCTAssertEqual(image.bounds.width, Self.pictureBox.width, accuracy: 0.5)
            XCTAssertEqual(image.bounds.height, Self.pictureBox.height, accuracy: 0.5)
        }

        await host.end()
    }

    /// Serves tampered bytes (same length as the real PNG, different SHA-256)
    /// for the made picture's key and verifies:
    /// (c) `PrimerFiles` refuses the mismatched bytes and writes nothing to disk,
    ///     no runtime player opens and zero frames are drawn, and the page
    ///     shows the recovery view (`ExperienceShellRecoveryView` with
    ///     `"Something Went Wrong"`, `"There was a problem loading this content."`,
    ///     `"Try Again"`, and the close control) with the loading view hidden.
    func testTamperedMadePictureBytesAreRefusedNotDrawnAndShowRecoveryView() async throws {
        let fixture = try loadFixture()
        let asset = try XCTUnwrap(fixture.publication.assets.first)

        // Flip the final byte so sizeBytes matches (197) while SHA-256 does not.
        var tampered = fixture.pictureBytes
        XCTAssertEqual(tampered.count, asset.sizeBytes)
        tampered[tampered.count - 1] ^= 0xFF
        XCTAssertNotEqual(Self.sha256Hex(tampered), Self.pictureHash)

        MadePictureNetwork.serve([
            "/\(fixture.publication.plan.key)": fixture.planBytes,
            "/\(fixture.publication.views.key)": fixture.viewsBytes,
            "/\(asset.key)": tampered,
        ])

        let (host, presenting, files) = try await beginHost()
        await host.profile([fixture.publication], assetBase: MadePictureNetwork.assetBase, person: person, admission: 1)

        // Wait until plan and views are stored and the Experience device opens.
        let planPlace = await files.place(fixture.publication.plan.sha256)
        let viewsPlace = await files.place(fixture.publication.views.sha256)
        let picturePlace = await files.place(asset.sha256)
        try await waitUntil("plan and views are stored on disk") {
            FileManager.default.fileExists(atPath: planPlace.path)
                && FileManager.default.fileExists(atPath: viewsPlace.path)
        }
        try await waitUntil("the Experience device opens") {
            host.told(fixture.publication.experienceId) != nil
        }

        // Open the Experience; the page asks for `.nuxie/media/<h>.png`, whose
        // tampered bytes fail SHA-256 verification.
        await host.offer(PrimerEvent(name: "opened", at: Date(), values: [:], person: person))
        let page = try await presentedPage(on: presenting)
        try await waitUntil("the recovery view shows after the hash mismatch", seconds: 5) {
            try !Self.recoveryView(in: page).isHidden
        }

        // The tampered key was requested, refused, and never written to disk.
        let requested = MadePictureNetwork.requestedPaths
        XCTAssertTrue(requested.contains("/\(Self.pictureKey)"),
                      "expected request for /\(Self.pictureKey), got \(requested)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: picturePlace.path),
                       "tampered picture bytes were written to \(picturePlace.path)")

        // No runtime player opened and no frame was drawn.
        XCTAssertEqual(page.assets,
                       .failed([PrimerMachineAssetFailure(path: Self.picturePath, reason: .unavailable)]))
        XCTAssertEqual(page.framesDrawn, 0, "a frame drew despite the picture hash mismatch")
        let presenter = try XCTUnwrap(host.presenter(fixture.publication.experienceId), "no active presenter")
        let edge = try XCTUnwrap(presenter.screenLoop?.edge, "presenter has no edge")
        let player = await edge.screen()
        XCTAssertNil(player, "runtime player opened without verified picture bytes")

        // Assert the exact UI shown today: ExperienceShellRecoveryView (.unavailable)
        // with the close button visible and the loading shell hidden.
        let recovery = try Self.recoveryView(in: page)
        XCTAssertFalse(recovery.isHidden)
        XCTAssertTrue(recovery.visibleTextLabels.contains("Something Went Wrong"),
                      "unexpected recovery labels: \(recovery.visibleTextLabels)")
        XCTAssertTrue(recovery.visibleTextLabels.contains("There was a problem loading this content."),
                      "unexpected recovery labels: \(recovery.visibleTextLabels)")
        XCTAssertEqual(recovery.primaryActionButton.titleLabelForTesting.text, "Try Again")
        let closeControl = try Self.view("nuxie-experience-close", in: page)
        XCTAssertFalse(closeControl.isHidden, "close button was hidden on the recovery view")
        XCTAssertEqual(closeControl.accessibilityLabel, "Close")
        XCTAssertTrue(try Self.view("nuxie-experience-loading-shell", in: page).isHidden,
                      "loading view stayed visible under the recovery view")

        await host.end()
    }

    // MARK: Helpers

    private struct LoadedFixture {
        let publication: PrimerPublication
        let planBytes: Data
        let viewsBytes: Data
        let pictureBytes: Data
    }

    private func loadFixture() throws -> LoadedFixture {
        let folder = try bytesFolder("made-picture")
        var entry = try jsonObject(folder.appendingPathComponent("manifest.json"))
        let provenance = try jsonObject(folder.appendingPathComponent("provenance.json"))
        let identity = try XCTUnwrap(provenance["identity"] as? [String: Any], "provenance missing identity")
        entry.merge(identity) { _, added in added }
        let data = try JSONSerialization.data(withJSONObject: entry)
        let publication = try JSONDecoder().decode(PrimerPublication.self, from: data)
        let planBytes = try Data(contentsOf: folder.appendingPathComponent(publication.plan.key))
        let viewsBytes = try Data(contentsOf: folder.appendingPathComponent(publication.views.key))
        let asset = try XCTUnwrap(publication.assets.first)
        let pictureBytes = try Data(contentsOf: folder.appendingPathComponent(asset.key))
        return LoadedFixture(publication: publication, planBytes: planBytes, viewsBytes: viewsBytes,
                             pictureBytes: pictureBytes)
    }

    private func jsonObject(_ url: URL) throws -> [String: Any] {
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try XCTUnwrap(raw as? [String: Any], "\(url.path) is not a JSON object")
    }

    private func beginHost() async throws -> (PrimerHost, UIViewController, PrimerFiles) {
        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [MadePictureNetwork.self]
        let session = URLSession(configuration: sessionConfiguration)
        let files = PrimerFiles(directory: directory.appendingPathComponent("files", isDirectory: true), session: session)
        let services = PrimerExperienceServices(directory: directory, files: files, store: NoStore(), install: UUID(),
                                             tracks: NoTracks())
        let host = PrimerHost(presentingFrom: { presenting })
        await host.begin(services)
        host.personIs(person)
        return (host, presenting, files)
    }

    private func presentedPage(on presenting: UIViewController) async throws -> PrimerMachineScreenViewController {
        func current() -> PrimerMachineScreenViewController? {
            (presenting.presentedViewController as? PrimerMachineSegmentController)?.topViewController
                as? PrimerMachineScreenViewController
        }
        try await waitUntil("the Experience page is presented") { current() != nil }
        return try XCTUnwrap(current())
    }

    /// Reads back one rendered Metal frame from the live page's runtime player
    /// inside the screen loop's lane, so the readback never races a live draw.
    private func readRenderedPage(page: PrimerMachineScreenViewController, loop: PrimerMachineScreenLoop,
                                  attachmentName: String) async throws -> RenderedPage {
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
            let completed = DrawSignal()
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
            return RenderedPage(pixels: pixels, width: width, height: height, scale: CGFloat(scale), nodes: nodes)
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

    private static func recoveryView(in page: PrimerMachineScreenViewController) throws -> ExperienceShellRecoveryView {
        try XCTUnwrap(view("nuxie-experience-recovery-shell", in: page) as? ExperienceShellRecoveryView)
    }

    private static func view(_ identifier: String, in page: PrimerMachineScreenViewController) throws -> UIView {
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

    private struct NoStore: PrimerStoreService {
        func product(id: String) async throws -> PrimerStoreProduct? { nil }
        func purchase(id: String, for person: UInt64, from publication: PrimerPublication) async -> PrimerPurchaseStatus {
            .failed
        }
        func restore(for person: UInt64) async -> PrimerPurchaseStatus { .failed }
    }

    private struct NoTracks: PrimerTrackService {
        func capture(_ track: PrimerTrack) async -> Bool { true }
    }
}

private let person: UInt64 = 1

/// BGRA pixels and semantic nodes read back from the presented page's runtime.
private struct RenderedPage {
    let pixels: Data
    let width: Int
    let height: Int
    let scale: CGFloat
    let nodes: [NuxieNativeSemanticNode]

    func color(at point: CGPoint) -> UInt32 {
        let x = Int((point.x * scale).rounded(.down))
        let y = Int((point.y * scale).rounded(.down))
        precondition(x >= 0 && x < width && y >= 0 && y < height,
                     "point \(point) scaled by \(scale) is out of bounds (\(width)x\(height))")
        let offset = pixels.startIndex + (y * width + x) * 4
        let blue = UInt32(pixels[offset])
        let green = UInt32(pixels[offset + 1])
        let red = UInt32(pixels[offset + 2])
        return red << 16 | green << 8 | blue
    }

    func expect(_ points: [(name: String, at: CGPoint, color: UInt32)],
                file: StaticString = #filePath, line: UInt = #line) {
        for (name, at, want) in points {
            let got = color(at: at)
            let near = [16, 8, 0].allSatisfy { shift in
                abs(Int((got >> UInt32(shift)) & 0xFF) - Int((want >> UInt32(shift)) & 0xFF)) <= 6
            }
            XCTAssertTrue(near,
                          "\(name) at \(at) is #\(String(format: "%06x", got)), not #\(String(format: "%06x", want))",
                          file: file, line: line)
        }
    }
}

/// Completion latch for `NuxieNativeRuntime.renderFrame`.
private final class DrawSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() { lock.withLock { fired = true } }

    func wait(seconds: Double) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !lock.withLock({ fired }) {
            guard Date() < deadline else {
                throw NSError(domain: "PrimerMadePictureTests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "the rendered frame did not complete"])
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}

/// URLProtocol stub that serves a publication's files under `assetBase` and
/// records every requested URL path.
private final class MadePictureNetwork: URLProtocol {
    static let host = "assets.made-picture.nuxie.test"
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
