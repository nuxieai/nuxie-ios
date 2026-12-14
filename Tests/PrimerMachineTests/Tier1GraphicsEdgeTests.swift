#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import CryptoKit
import Foundation
import Nuxie
import XCTest
import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime

/// End-to-end iOS Simulator Metal qualification for Tier 1 declarative graphics
/// primitives compiled from `.pr` with zero Luau scripts:
/// - `<shader geometry="custom" vertices=6 depth=true>` vs `depth=false` control
/// - `<shader>` with `@pass` multi-pass offscreen texture sampling and uniform scaling
/// - `<shader-paint>` on a layout box, `<text>`, and `<svg>` (clipped to glyphs/stroke)
/// - `<shader-effect>` capturing descendant child content into `nux_layer` on Metal
/// - `<model3d>` with valid binary glTF 2.0 `.glb` payload and `auto-rotate`
/// - Trust boundary: default untrusted shader registration blocks native Metal execution
final class Tier1GraphicsEdgeTests: XCTestCase {
    private final class BundleAnchor {}

    private struct MissingDrawableError: Error, CustomStringConvertible {
        let detail: String
        var description: String { detail }
    }

    private static let tick: Float = 1.0 / 60.0
    private static let now: Int64 = 9 * 3_600_000
    private static let backgroundHex: UInt32 = 0x08_0C10

    private static let depthWgsl = """
    @vertex
    fn vs_main(@builtin(vertex_index) vid: u32) -> NuxVert {
        var out: NuxVert;
        var p = vec2<f32>(-1.0, -1.0);
        if (vid == 0u || vid == 3u) { p = vec2<f32>(-1.0, -1.0); }
        else if (vid == 1u || vid == 4u) { p = vec2<f32>(3.0, -1.0); }
        else { p = vec2<f32>(-1.0, 3.0); }
        let is_near = vid < 3u;
        let z = select(0.8, 0.2, is_near);
        out.pos = vec4<f32>(p, z, 1.0);
        out.uv = select(vec2<f32>(0.0, 1.0), vec2<f32>(1.0, 0.0), is_near);
        return out;
    }

    @fragment
    fn fs_main(in: NuxVert) -> @location(0) vec4<f32> {
        return vec4<f32>(in.uv.y * 0.9, in.uv.x * 0.9, 0.15, 1.0);
    }
    """

    private static let multipassWgsl = """
    struct Inputs {
        /// default=1.0 range=0..2
        intensity: f32,
    };

    /// @pass extract scale=0.5
    @fragment
    fn fs_extract(in: NuxVert) -> @location(0) vec4<f32> {
        return vec4<f32>(0.15, 0.85, 0.9, 1.0);
    }

    /// @pass composite reads=extract
    @fragment
    fn fs_composite(in: NuxVert) -> @location(0) vec4<f32> {
        let bloom = textureSample(extract, extract_sampler, in.uv);
        return vec4<f32>(bloom.rgb * input.intensity, 1.0);
    }
    """

    private static let paintWgsl = """
    struct Inputs {
        /// default=1.0 range=0..1
        strength: f32,
    };

    fn paint(p: NuxPaint) -> vec4<f32> {
        return vec4<f32>(0.95 * input.strength, 0.55, 0.12, 1.0);
    }
    """

    private static let effectWgsl = """
    struct Inputs {
        /// default=1.0 range=0..1
        amount: f32,
    };

    @fragment
    fn fs_main(in: NuxVert) -> @location(0) vec4<f32> {
        let c = textureSample(nux_layer, nux_sampler, in.uv);
        return vec4<f32>(c.r, c.g, min(1.0, c.b + input.amount * 0.75), max(c.a, 1.0));
    }
    """

    /// Layout coordinates (in points, inside 390x844 with padding=16, gap=12):
    /// - Row 1 (y: 16..136):
    ///   - `depth_shader` (depth=true): (16..126, 16..136) -> near green wins
    ///   - `depth_off_shader` (depth=false): (138..248, 16..136) -> far red drawn second wins
    ///   - `multipass_shader` (intensity=0.5): (260..370, 16..136) -> composite != extract
    /// - Row 2 (y: 148..268):
    ///   - `painted_box`: (16..176, 148..268)
    ///   - `effect_box`: (188..348, 148..268), dark container (#101820) with padded child (#c02010) at (218..318, 178..238)
    /// - `headline` text box (y: 280..320, explicit height=40) with `shader-paint target="headline"`
    /// - `wave` svg box (y: 332..392, 160x60) with `shader-paint target="wave"`
    /// - `cube` model3d box (y: 404..564, 160x160) with `auto-rotate=90`
    private static let program = #"""
    use shader, shader-paint, shader-effect, model3d from "nuxie/graphics"

    routes nav
      home "/"

    event client opened()

    component App
      on opened
        begin
      action begin
        nav = push(nav, path("home"))
      view
        for e in stack(nav) key=e.id
          Home()

    component Home
      state intensity = 0.5
      state strength = 1.0
      view
        column width=390 height=844 background-color="#080c10" padding=16 gap=12
          row gap=12
            shader "shaders/depth.wgsl" id="depth_shader" width=110 height=120 geometry="custom" vertices=6 depth=true
            shader "shaders/depth.wgsl" id="depth_off_shader" width=110 height=120 geometry="custom" vertices=6 depth=false
            shader "shaders/multipass.wgsl" id="multipass_shader" width=110 height=120 intensity=intensity
          row gap=12
            column id="painted_box" width=160 height=120 background-color="#202020"
              shader-paint "shaders/paint.wgsl" strength=strength
            column id="effect_box" width=160 height=120 padding=30 background-color="#101820"
              shader-effect "shaders/effect.wgsl" pad=8 amount=1.0
              column id="effect_child" width=100 height=60 background-color="#c02010"
          text "Painted Glyphs" id="headline" height=40 font-size=28 font-weight=700 color="#ffffff"
          shader-paint "shaders/paint.wgsl" target="headline" strength=strength
          svg id="wave" viewBox="0 0 160 60" width=160 height=60
            path d="M 10 30 Q 50 5 80 30 T 150 30" fill="none" stroke="#ffffff" stroke-width=10 stroke-linecap="round"
          shader-paint "shaders/paint.wgsl" target="wave" strength=strength
          model3d "assets/cube.glb" id="cube" width=160 height=160 yaw=15 auto-rotate=90
    """#

    private static func fixtureBytes(_ filename: String) throws -> Data {
        let folder = try XCTUnwrap(
            Bundle(for: BundleAnchor.self).url(forResource: "tier1-graphics", withExtension: nil),
            "test bundle carries tier1-graphics/"
        )
        let url = folder.appendingPathComponent("shaders").appendingPathComponent(filename)
        return try Data(contentsOf: url)
    }

    /// Asymmetric 3D tetrahedron/wedge mesh so yaw rotation clearly changes the projected silhouette.
    private static func minimalValidGlb() -> Data {
        let vertices: [Float] = [
            // Front face
            -0.8, -0.5,  0.35,   0.8, -0.5,  0.10,   0.0,  0.8,  0.20,
            // Back/side faces tilted in Z so yaw rotates the visible silhouette
             0.8, -0.5,  0.10,  -0.2, -0.5, -0.80,   0.0,  0.8,  0.20,
            -0.2, -0.5, -0.80,  -0.8, -0.5,  0.35,   0.0,  0.8,  0.20,
        ]
        var bin = Data()
        for f in vertices {
            var bits = f.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { bin.append(contentsOf: $0) }
        }
        let gltf = """
        {"asset":{"version":"2.0"},"buffers":[{"byteLength":\(bin.count)}],"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":\(bin.count)}],"accessors":[{"bufferView":0,"componentType":5126,"count":9,"type":"VEC3","min":[-0.8,-0.5,-0.8],"max":[0.8,0.8,0.35]}],"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],"nodes":[{"mesh":0}],"scenes":[{"nodes":[0]}],"scene":0}
        """
        var jsonBytes = Data(gltf.utf8)
        while jsonBytes.count % 4 != 0 {
            jsonBytes.append(0x20)
        }
        let total = UInt32(12 + 8 + jsonBytes.count + 8 + bin.count)
        var glb = Data()
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { glb.append(contentsOf: $0) }
        }
        glb.append(contentsOf: "glTF".utf8)
        appendU32(2)
        appendU32(total)
        appendU32(UInt32(jsonBytes.count))
        appendU32(0x4E4F_534A)
        glb.append(jsonBytes)
        appendU32(UInt32(bin.count))
        appendU32(0x004E_4942)
        glb.append(bin)
        return glb
    }

    private struct MapByteSource: PrimerMachineByteSource {
        let payloads: [String: Data]

        func bytes(for path: String) async throws -> Data {
            guard let data = payloads[path] else {
                throw NSError(
                    domain: "Tier1GraphicsEdgeTests",
                    code: 404,
                    userInfo: [NSLocalizedDescriptionKey: "missing test payload for \(path)"]
                )
            }
            return data
        }
    }

    private static func rgbChannels(_ hex: UInt32) -> (r: Int, g: Int, b: Int) {
        (Int((hex >> 16) & 0xFF), Int((hex >> 8) & 0xFF), Int(hex & 0xFF))
    }

    private static func isNear(_ hex: UInt32, target: UInt32, tolerance: Int = 8) -> Bool {
        let a = rgbChannels(hex)
        let b = rgbChannels(target)
        return abs(a.r - b.r) <= tolerance && abs(a.g - b.g) <= tolerance && abs(a.b - b.b) <= tolerance
    }

    private static func scanRegion(
        in look: Look,
        rect: CGRect,
        step: Int = 2
    ) -> [UInt32] {
        var samples: [UInt32] = []
        var y = Int(rect.minY)
        while y < Int(rect.maxY) {
            var x = Int(rect.minX)
            while x < Int(rect.maxX) {
                samples.append(look.color(at: CGPoint(x: x, y: y)))
                x += step
            }
            y += step
        }
        return samples
    }

    /// Qualification requires an actual Metal drawable; convert `XCTSkip` from `Pixels.render`
    /// into a hard test failure so these cases can never pass vacuously without rendering.
    private static func renderMetalFrame(
        _ screen: NuxieNativeRuntime,
        width: Int,
        height: Int,
        scale: Float,
        capturesSemantics: Bool
    ) async throws -> (pixels: Data, semantics: NuxieNativeSemanticCapture?) {
        do {
            return try await Pixels.render(
                screen,
                width: width,
                height: height,
                scale: scale,
                capturesSemantics: capturesSemantics
            )
        } catch let skip as XCTSkip {
            throw MissingDrawableError(
                detail: "Metal drawable unavailable during Tier 1 qualification: \(skip.message ?? String(describing: skip))"
            )
        }
    }

    private static func makePlanAndPayloads() throws -> (PrimerMachinePlanSource, MapByteSource) {
        let depthRstb = try fixtureBytes("depth.rstb")
        let multipassRstb = try fixtureBytes("multipass.rstb")
        let paintRstb = try fixtureBytes("paint.rstb")
        let effectRstb = try fixtureBytes("effect.rstb")
        let glb = minimalValidGlb()

        let plan = PrimerMachinePlanSource(
            files: [
                PrimerMachineSourceFile(path: "main.pr", text: program),
                PrimerMachineSourceFile(path: "shaders/depth.wgsl", text: depthWgsl),
                PrimerMachineSourceFile(path: "shaders/multipass.wgsl", text: multipassWgsl),
                PrimerMachineSourceFile(path: "shaders/paint.wgsl", text: paintWgsl),
                PrimerMachineSourceFile(path: "shaders/effect.wgsl", text: effectWgsl),
            ],
            assets: [
                PrimerMachineAsset(path: "assets/cube.glb", kind: .model3d, byteCount: UInt64(glb.count)),
            ],
            root: "main",
            app: "app",
            experience: "tier1-graphics",
            version: 1
        )
        let bytes = MapByteSource(payloads: [
            "shaders/depth.wgsl": depthRstb,
            "shaders/multipass.wgsl": multipassRstb,
            "shaders/paint.wgsl": paintRstb,
            "shaders/effect.wgsl": effectRstb,
            "assets/cube.glb": glb,
        ])
        return (plan, bytes)
    }

    func test_tier1_graphics_scene_opens_steps_and_renders_on_metal_simulator() async throws {
        let (plan, bytes) = try Self.makePlanAndPayloads()

        // 1. Verify compilation emits zero Luau scripts and registers all Tier 1 assets.
        let session = try PrimerMachineSession(compiling: plan)
        let sceneAssets = try session.sceneAssets()
        XCTAssertFalse(
            sceneAssets.contains { if case .script = $0 { return true }; return false },
            "Tier 1 declarative graphics scene must emit zero Luau scripts"
        )
        XCTAssertTrue(sceneAssets.contains(.shader(path: "shaders/depth.wgsl")))
        XCTAssertTrue(sceneAssets.contains(.shader(path: "shaders/multipass.wgsl")))
        XCTAssertTrue(sceneAssets.contains(.shader(path: "shaders/paint.wgsl")))
        XCTAssertTrue(sceneAssets.contains(.shader(path: "shaders/effect.wgsl")))
        XCTAssertTrue(sceneAssets.contains(.model3d(path: "assets/cube.glb")))

        // 2. Drive the full PrimerMachineEdge on real iOS Simulator Metal with trusted exporter fixtures.
        let owner = CounterOwner()
        let edge = try PrimerMachineEdge(
            plan: plan,
            store: PrimerMachineStandInStore(),
            bytes: bytes,
            trustsNativeShaders: true,
            onReport: { owner.heard($0) }
        )
        do {
            await edge.start(event: "opened", now: Self.now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: Self.now)

            let presented = await edge.screen()
            let screen = try XCTUnwrap(presented, "Tier 1 graphics screen was not presented")
            try await screen.setLayoutSize(width: Float(Look.size.width), height: Float(Look.size.height))
            _ = try await screen.resize(
                pixelWidth: UInt32(Look.scale) * UInt32(Look.size.width),
                pixelHeight: UInt32(Look.scale) * UInt32(Look.size.height)
            )
            for step in 1...2 {
                await edge.frame(elapsedSeconds: Self.tick, now: Self.now + Int64(step) * 16)
            }
            let fault = await edge.fault
            XCTAssertNil(fault, "Tier 1 graphics frame faulted: \(String(describing: fault))")

            let width = Look.scale * Int(Look.size.width)
            let height = Look.scale * Int(Look.size.height)
            let (pixels1, semantics1) = try await Self.renderMetalFrame(
                screen,
                width: width,
                height: height,
                scale: Float(Look.scale),
                capturesSemantics: true
            )
            try await Pixels.attach(pixels1, width: width, height: height, name: "tier1-graphics-frame1")
            let capture1 = try XCTUnwrap(semantics1, "Tier 1 graphics frame produced no semantic snapshot")
            let look1 = Look(pixels: pixels1, nodes: capture1.tree.visibleReadingOrder)

            // Depth-tested custom geometry shader at (16..126, 16..136) vs depth=false control at (138..248, 16..136):
            // Both submit 6 vertices (near green z=0.2 first, far red z=0.8 second).
            // With depth=true, near green must occlude far red; with depth=false, far red must overwrite near green.
            let depthOnColor = Self.rgbChannels(look1.color(at: CGPoint(x: 71, y: 76)))
            XCTAssertGreaterThan(depthOnColor.g, 180, "depth=true near green triangle must render on Metal: \(depthOnColor)")
            XCTAssertLessThan(depthOnColor.r, 60, "depth=true far red triangle must be occluded by near green: \(depthOnColor)")

            let depthOffColor = Self.rgbChannels(look1.color(at: CGPoint(x: 193, y: 76)))
            XCTAssertGreaterThan(depthOffColor.r, 180, "depth=false control must draw second (far) red triangle (proving vertices=6): \(depthOffColor)")
            XCTAssertLessThan(depthOffColor.g, 60, "depth=false control must let far red overwrite near green: \(depthOffColor)")

            // Multi-pass @pass shader at (260..370, 16..136):
            // `extract` outputs ~(38, 217, 230); `composite` scales by intensity=0.5 -> ~(19, 108, 115).
            // Bounding strictly below extract (~217/230) and above background (~12/16) proves both passes ran.
            let multipassColor = Self.rgbChannels(look1.color(at: CGPoint(x: 315, y: 76)))
            XCTAssertTrue(
                (80...140).contains(multipassColor.g),
                "@pass composite green must match 0.5*extract (~108), not raw extract (~217) or bg: \(multipassColor)"
            )
            XCTAssertTrue(
                (85...145).contains(multipassColor.b),
                "@pass composite blue must match 0.5*extract (~115), not raw extract (~230) or bg: \(multipassColor)"
            )
            XCTAssertLessThan(multipassColor.r, 45, "@pass composite red channel must stay low: \(multipassColor)")

            // Box <shader-paint> at (16..176, 148..268): outputs warm amber (0.95, 0.55, 0.12).
            let paintBoxColor = Self.rgbChannels(look1.color(at: CGPoint(x: 96, y: 208)))
            XCTAssertGreaterThan(paintBoxColor.r, 190, "box shader-paint red channel must render amber: \(paintBoxColor)")
            XCTAssertGreaterThan(paintBoxColor.g, 100, "box shader-paint green channel must render amber: \(paintBoxColor)")
            XCTAssertLessThan(paintBoxColor.b, 80, "box shader-paint blue channel must stay low: \(paintBoxColor)")

            // Container <shader-effect> at (188..348, 148..268):
            // Outer padding has dark container #101820 -> low red + boosted blue;
            // Inner child `effect_child` at (218..318, 178..238) has #c02010 -> high red + boosted blue.
            // Checking both proves `nux_layer` captures descendant subtree content rather than only container background.
            let effectPaddingColor = Self.rgbChannels(look1.color(at: CGPoint(x: 198, y: 158)))
            XCTAssertLessThan(effectPaddingColor.r, 50, "shader-effect container padding must keep dark red channel: \(effectPaddingColor)")
            XCTAssertGreaterThan(effectPaddingColor.b, 170, "shader-effect container padding must receive blue boost: \(effectPaddingColor)")

            let effectChildColor = Self.rgbChannels(look1.color(at: CGPoint(x: 268, y: 208)))
            XCTAssertGreaterThan(effectChildColor.r, 160, "shader-effect must capture child #c02010 red into nux_layer: \(effectChildColor)")
            XCTAssertLessThan(effectChildColor.g, 70, "shader-effect must preserve low green from child #c02010: \(effectChildColor)")
            XCTAssertGreaterThan(effectChildColor.b, 170, "shader-effect must boost child blue channel on Metal: \(effectChildColor)")

            // Text <shader-paint target="headline"> at (16..276, 280..320):
            // Must draw amber glyphs (not fallback white) AND stay clipped to glyph masks (retaining background pixels).
            let textSamples = Self.scanRegion(in: look1, rect: CGRect(x: 16, y: 280, width: 260, height: 40), step: 1)
            let textAmber = textSamples.filter {
                let c = Self.rgbChannels($0)
                return c.r > 170 && c.g > 85 && c.b < 75
            }.count
            let textWhite = textSamples.filter {
                let c = Self.rgbChannels($0)
                return c.r > 220 && c.g > 220 && c.b > 220
            }.count
            let textBackground = textSamples.filter { Self.isNear($0, target: Self.backgroundHex, tolerance: 8) }.count
            XCTAssertGreaterThan(textAmber, 30, "text shader-paint target='headline' must draw amber glyphs on Metal")
            XCTAssertEqual(textWhite, 0, "text shader-paint target='headline' must override white fallback color")
            XCTAssertGreaterThan(textBackground, 500, "text shader-paint must remain clipped to glyphs rather than filling the box")

            // SVG <shader-paint target="wave"> at (16..176, 332..392):
            // Must draw amber stroke (not fallback white) AND stay clipped to stroke path (retaining background pixels).
            let svgSamples = Self.scanRegion(in: look1, rect: CGRect(x: 16, y: 332, width: 160, height: 60), step: 1)
            let svgAmber = svgSamples.filter {
                let c = Self.rgbChannels($0)
                return c.r > 170 && c.g > 85 && c.b < 75
            }.count
            let svgWhite = svgSamples.filter {
                let c = Self.rgbChannels($0)
                return c.r > 220 && c.g > 220 && c.b > 220
            }.count
            let svgBackground = svgSamples.filter { Self.isNear($0, target: Self.backgroundHex, tolerance: 8) }.count
            XCTAssertGreaterThan(svgAmber, 40, "svg shader-paint target='wave' must draw amber stroke on Metal")
            XCTAssertEqual(svgWhite, 0, "svg shader-paint target='wave' must override white fallback stroke")
            XCTAssertGreaterThan(svgBackground, 500, "svg shader-paint must remain clipped to the stroke rather than filling the box")

            // 3D model <model3d> at (16..176, 404..564):
            // Must rasterize visible non-background pixels AND change silhouette after advancing auto-rotate=90.
            let modelRect = CGRect(x: 16, y: 404, width: 160, height: 160)
            let modelSamples1 = Self.scanRegion(in: look1, rect: modelRect, step: 2)
            let modelLit1 = modelSamples1.filter { !Self.isNear($0, target: Self.backgroundHex, tolerance: 12) }.count
            XCTAssertGreaterThan(modelLit1, 20, "model3d must rasterize visible pixels on Metal")

            // Advance 0.75s (~67.5 deg yaw at auto-rotate=90) and verify the rendered model updates.
            for step in 1...45 {
                await edge.frame(elapsedSeconds: Self.tick, now: Self.now + 32 + Int64(step) * 16)
            }
            let fault2 = await edge.fault
            XCTAssertNil(fault2, "Tier 1 graphics rotation frames faulted: \(String(describing: fault2))")
            let (pixels2, _) = try await Self.renderMetalFrame(
                screen,
                width: width,
                height: height,
                scale: Float(Look.scale),
                capturesSemantics: false
            )
            try await Pixels.attach(pixels2, width: width, height: height, name: "tier1-graphics-frame2")
            let look2 = Look(pixels: pixels2, nodes: [])
            let modelSamples2 = Self.scanRegion(in: look2, rect: modelRect, step: 2)
            let modelLit2 = modelSamples2.filter { !Self.isNear($0, target: Self.backgroundHex, tolerance: 12) }.count
            XCTAssertGreaterThan(modelLit2, 20, "model3d must remain visible after rotation")
            let changedPixels = zip(modelSamples1, modelSamples2).filter { a, b in
                !Self.isNear(a, target: b, tolerance: 12)
            }.count
            XCTAssertGreaterThan(
                changedPixels,
                10,
                "model3d auto-rotate=90 must change rendered silhouette across 0.75s"
            )

            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_default_untrusted_shader_registration_blocks_native_metal_drawing() async throws {
        let (plan, bytes) = try Self.makePlanAndPayloads()

        // Default `trustsNativeShaders: false` registers shaders via portable `nux_file_register_shader`.
        // The surface opens and steps without faulting, while native Metal shader execution is blocked.
        let owner = CounterOwner()
        let edge = try PrimerMachineEdge(
            plan: plan,
            store: PrimerMachineStandInStore(),
            bytes: bytes,
            onReport: { owner.heard($0) }
        )
        do {
            await edge.start(event: "opened", now: Self.now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: Self.now)

            let presented = await edge.screen()
            let screen = try XCTUnwrap(presented, "untrusted shader screen was not presented")
            try await screen.setLayoutSize(width: Float(Look.size.width), height: Float(Look.size.height))
            _ = try await screen.resize(
                pixelWidth: UInt32(Look.scale) * UInt32(Look.size.width),
                pixelHeight: UInt32(Look.scale) * UInt32(Look.size.height)
            )
            for step in 1...2 {
                await edge.frame(elapsedSeconds: Self.tick, now: Self.now + Int64(step) * 16)
            }
            let fault = await edge.fault
            XCTAssertNil(fault, "untrusted shader scene must not fault: \(String(describing: fault))")

            let width = Look.scale * Int(Look.size.width)
            let height = Look.scale * Int(Look.size.height)
            let (pixels, _) = try await Self.renderMetalFrame(
                screen,
                width: width,
                height: height,
                scale: Float(Look.scale),
                capturesSemantics: false
            )
            let look = Look(pixels: pixels, nodes: [])

            // Neither custom depth shaders nor multipass shader may draw native MSL pixels without provenance.
            let depthOnHex = look.color(at: CGPoint(x: 71, y: 76))
            let depthOffHex = look.color(at: CGPoint(x: 193, y: 76))
            let multipassHex = look.color(at: CGPoint(x: 315, y: 76))
            XCTAssertTrue(
                Self.isNear(depthOnHex, target: Self.backgroundHex, tolerance: 8),
                "untrusted depth=true shader must not execute native Metal MSL (got #\(String(format: "%06x", depthOnHex)))"
            )
            XCTAssertTrue(
                Self.isNear(depthOffHex, target: Self.backgroundHex, tolerance: 8),
                "untrusted depth=false shader must not execute native Metal MSL (got #\(String(format: "%06x", depthOffHex)))"
            )
            XCTAssertTrue(
                Self.isNear(multipassHex, target: Self.backgroundHex, tolerance: 8),
                "untrusted multipass shader must not execute native Metal MSL (got #\(String(format: "%06x", multipassHex)))"
            )

            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    private final class RecordingByteSource: PrimerMachineByteSource, @unchecked Sendable {
        private let lock = NSLock()
        private let payloads: [String: Data]
        private var filePaths: [String] = []
        private var shaderPaths: [String] = []

        init(payloads: [String: Data]) {
            self.payloads = payloads
        }

        func bytes(for path: String) async throws -> Data {
            lock.withLock { filePaths.append(path) }
            guard let data = payloads[path] else {
                throw PrimerMachineByteSourceFault.noFile(path)
            }
            return data
        }

        func shaderBytes(for path: String) async throws -> Data {
            lock.withLock { shaderPaths.append(path) }
            guard let data = payloads[path] else {
                throw PrimerMachineByteSourceFault.noFile(path)
            }
            return data
        }

        var recordedFilePaths: [String] { lock.withLock { filePaths } }
        var recordedShaderPaths: [String] { lock.withLock { shaderPaths } }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func makePublishedTier1Source(
        in root: URL,
        depthKind: String = "shader",
        depthContentType: String = "application/octet-stream"
    ) throws -> (
        plan: PrimerMachinePlanSource,
        files: PrimerFiles,
        byteSource: PrimerByteSource,
        depthSHA256: String,
        depthBytes: Data
    ) {
        let depthRstb = try fixtureBytes("depth.rstb")
        let multipassRstb = try fixtureBytes("multipass.rstb")
        let paintRstb = try fixtureBytes("paint.rstb")
        let effectRstb = try fixtureBytes("effect.rstb")
        let glb = minimalValidGlb()

        let sourceDir = root.appendingPathComponent("source", isDirectory: true)
        let deviceDir = root.appendingPathComponent("device", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)

        let publishedFiles: [(path: String, kind: String, key: String, contentType: String, data: Data)] = [
            ("shaders/depth.wgsl", depthKind, "shaders/depth.rstb", depthContentType, depthRstb),
            ("shaders/multipass.wgsl", "shader", "shaders/multipass.rstb", "application/octet-stream", multipassRstb),
            ("shaders/paint.wgsl", "shader", "shaders/paint.rstb", "application/octet-stream", paintRstb),
            ("shaders/effect.wgsl", "shader", "shaders/effect.rstb", "application/octet-stream", effectRstb),
            ("assets/cube.glb", "model3d", "assets/cube.glb", "model/gltf-binary", glb),
        ]

        for entry in publishedFiles {
            let destination = sourceDir.appendingPathComponent(entry.key)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try entry.data.write(to: destination)
        }

        let assetsJSON = publishedFiles.map { entry in
            """
            {"path": "\(entry.path)", "kind": "\(entry.kind)", "key": "\(entry.key)", \
            "sha256": "\(sha256Hex(entry.data))", "sizeBytes": \(entry.data.count), \
            "contentType": "\(entry.contentType)"}
            """
        }.joined(separator: ",")

        let publication = try JSONDecoder().decode(PrimerPublication.self, from: Data("""
            {"schema": "nuxie.nux-publication.v1", "experienceId": "exp_tier1",
             "experienceVersionId": "ver_tier1", "versionNumber": 1, "environment": "test",
             "appPlatformId": "app_ios", "buildId": "build_tier1",
             "plan": {"key": "plan.bin", "sha256": "\(String(repeating: "a", count: 64))", "sizeBytes": 1},
             "views": {"key": "views.bin", "sha256": "\(String(repeating: "b", count: 64))", "sizeBytes": 1},
             "assets": [\(assetsJSON)]}
            """.utf8))

        let (plan, _) = try makePlanAndPayloads()
        let files = PrimerFiles(directory: deviceDir, session: .shared)
        let byteSource = PrimerByteSource(publication: publication, base: sourceDir, files: files, asking: { _ in })
        return (plan, files, byteSource, sha256Hex(depthRstb), depthRstb)
    }

    func test_edge_routes_shader_assets_exclusively_through_shader_bytes() async throws {
        let (plan, mapSource) = try Self.makePlanAndPayloads()
        let spy = RecordingByteSource(payloads: mapSource.payloads)
        let owner = CounterOwner()
        let edge = try PrimerMachineEdge(
            plan: plan,
            store: PrimerMachineStandInStore(),
            bytes: spy,
            trustsNativeShaders: false,
            onReport: { owner.heard($0) }
        )
        do {
            await edge.start(event: "opened", now: Self.now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: Self.now)

            XCTAssertEqual(
                Set(spy.recordedShaderPaths),
                ["shaders/depth.wgsl", "shaders/multipass.wgsl", "shaders/paint.wgsl", "shaders/effect.wgsl"],
                "every .shader scene asset must fetch via shaderBytes(for:)"
            )
            XCTAssertEqual(
                Set(spy.recordedFilePaths),
                ["assets/cube.glb"],
                "non-shader assets must fetch via bytes(for:) and shader paths must never use bytes(for:)"
            )
            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_verified_primer_byte_source_loads_and_renders_published_tier1_shaders_on_metal_simulator() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let published = try Self.makePublishedTier1Source(in: root)
        let owner = CounterOwner()
        let edge = try PrimerMachineEdge(
            plan: published.plan,
            store: PrimerMachineStandInStore(),
            bytes: published.byteSource,
            trustsNativeShaders: true,
            onReport: { owner.heard($0) }
        )
        do {
            await edge.start(event: "opened", now: Self.now)
            await edge.assetsAnswered()
            await edge.frame(elapsedSeconds: 0, now: Self.now)

            let presented = await edge.screen()
            let screen = try XCTUnwrap(presented, "published Tier 1 screen was not presented")
            try await screen.setLayoutSize(width: Float(Look.size.width), height: Float(Look.size.height))
            _ = try await screen.resize(
                pixelWidth: UInt32(Look.scale) * UInt32(Look.size.width),
                pixelHeight: UInt32(Look.scale) * UInt32(Look.size.height)
            )
            for step in 1...2 {
                await edge.frame(elapsedSeconds: Self.tick, now: Self.now + Int64(step) * 16)
            }
            let fault = await edge.fault
            XCTAssertNil(fault, "published Tier 1 frame faulted: \(String(describing: fault))")

            let width = Look.scale * Int(Look.size.width)
            let height = Look.scale * Int(Look.size.height)
            let (pixels, _) = try await Self.renderMetalFrame(
                screen,
                width: width,
                height: height,
                scale: Float(Look.scale),
                capturesSemantics: false
            )
            let look = Look(pixels: pixels, nodes: [])

            let depthOnColor = Self.rgbChannels(look.color(at: CGPoint(x: 71, y: 76)))
            XCTAssertGreaterThan(depthOnColor.g, 180, "verified published depth=true shader must render green: \(depthOnColor)")
            XCTAssertLessThan(depthOnColor.r, 60, "verified published depth=true shader must occlude far red: \(depthOnColor)")

            let depthOffColor = Self.rgbChannels(look.color(at: CGPoint(x: 193, y: 76)))
            XCTAssertGreaterThan(depthOffColor.r, 180, "verified published depth=false shader must render red: \(depthOffColor)")

            let multipassColor = Self.rgbChannels(look.color(at: CGPoint(x: 315, y: 76)))
            XCTAssertTrue((80...140).contains(multipassColor.g), "verified published multipass green: \(multipassColor)")
            XCTAssertTrue((85...145).contains(multipassColor.b), "verified published multipass blue: \(multipassColor)")

            let paintBoxColor = Self.rgbChannels(look.color(at: CGPoint(x: 96, y: 208)))
            XCTAssertGreaterThan(paintBoxColor.r, 190, "verified published shader-paint must render amber: \(paintBoxColor)")

            try await edge.close()
        } catch {
            try? await edge.close()
            throw error
        }
    }

    func test_verified_primer_byte_source_wrong_kind_and_tampered_cache_fail_closed_even_when_trusted() async throws {
        // 1. Wrong asset kind ("image") must fail closed even when `trustsNativeShaders: true`.
        let wrongKindRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: wrongKindRoot) }

        let wrongKind = try Self.makePublishedTier1Source(in: wrongKindRoot, depthKind: "image")
        let wrongKindOwner = CounterOwner()
        let wrongKindEdge = try PrimerMachineEdge(
            plan: wrongKind.plan,
            store: PrimerMachineStandInStore(),
            bytes: wrongKind.byteSource,
            trustsNativeShaders: true,
            onReport: { wrongKindOwner.heard($0) }
        )
        do {
            await wrongKindEdge.start(event: "opened", now: Self.now)
            await wrongKindEdge.assetsAnswered()
            await wrongKindEdge.frame(elapsedSeconds: 0, now: Self.now)

            let screen = await wrongKindEdge.screen()
            XCTAssertNil(screen, "wrong asset kind for a shader must hold the screen and fail closed")
            let failedPaths = wrongKindOwner.reports.flatMap { report -> [PrimerMachineAssetFailure] in
                guard case .delivered(_, let rows) = report else { return [] }
                return rows.flatMap { row -> [PrimerMachineAssetFailure] in
                    guard case .assets(.failed(let failures)) = row else { return [] }
                    return failures
                }
            }
            XCTAssertTrue(
                failedPaths.contains(PrimerMachineAssetFailure(path: "shaders/depth.wgsl", reason: .unavailable)),
                "expected shaders/depth.wgsl asset failure for wrong kind; got \(failedPaths)"
            )
            try await wrongKindEdge.close()
        } catch {
            try? await wrongKindEdge.close()
            throw error
        }

        // 2. Tampered cached shader under `<dir>/sha256/<hex>` must fail closed even when `trustsNativeShaders: true`.
        let tamperedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tamperedRoot) }

        let tampered = try Self.makePublishedTier1Source(in: tamperedRoot)
        let cachedShaderURL = await tampered.files.place(tampered.depthSHA256)
        try FileManager.default.createDirectory(
            at: cachedShaderURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var corruptedBytes = tampered.depthBytes
        corruptedBytes[0] ^= 0xFF
        try corruptedBytes.write(to: cachedShaderURL, options: .atomic)

        let tamperedOwner = CounterOwner()
        let tamperedEdge = try PrimerMachineEdge(
            plan: tampered.plan,
            store: PrimerMachineStandInStore(),
            bytes: tampered.byteSource,
            trustsNativeShaders: true,
            onReport: { tamperedOwner.heard($0) }
        )
        do {
            await tamperedEdge.start(event: "opened", now: Self.now)
            await tamperedEdge.assetsAnswered()
            await tamperedEdge.frame(elapsedSeconds: 0, now: Self.now)

            let screen = await tamperedEdge.screen()
            XCTAssertNil(screen, "tampered cached shader must hold the screen and fail closed")
            let failedPaths = tamperedOwner.reports.flatMap { report -> [PrimerMachineAssetFailure] in
                guard case .delivered(_, let rows) = report else { return [] }
                return rows.flatMap { row -> [PrimerMachineAssetFailure] in
                    guard case .assets(.failed(let failures)) = row else { return [] }
                    return failures
                }
            }
            XCTAssertTrue(
                failedPaths.contains(PrimerMachineAssetFailure(path: "shaders/depth.wgsl", reason: .unavailable)),
                "expected shaders/depth.wgsl asset failure for tampered cache; got \(failedPaths)"
            )

            // Retrying after invalidation refetches verified bytes from origin and opens the screen.
            await tamperedEdge.refreshAssets()
            await tamperedEdge.assetsAnswered()
            await tamperedEdge.frame(elapsedSeconds: 0, now: Self.now + 16)
            let recoveredScreen = await tamperedEdge.screen()
            XCTAssertNotNil(recoveredScreen, "Try Again after tampered cache invalidation should recover cleanly")
            try await tamperedEdge.close()
        } catch {
            try? await tamperedEdge.close()
            throw error
        }
    }
}
#endif
