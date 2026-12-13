#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import XCTest
import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime

/// Unit and end-to-end tests covering `PRIMER_MACHINE_ASSET_MODEL3D = 9` decoding in
/// `PrimerMachineSession.sceneAssets()`, `PrimerMachineAsset.Kind.model3d`, and
/// `NuxieNativeRuntime.EmptySurfaceAsset.model3d` registration via `nux_file_register_model3d`
/// (UNIV-8547).
final class Model3dAssetTests: XCTestCase {
    private static func minimalValidGlb() -> Data {
        var bin = Data()
        for f: Float in [0, 0, 0, 1, 0, 0, 0, 1, 0] {
            var bits = f.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { bin.append(contentsOf: $0) }
        }
        let gltf = """
        {"asset":{"version":"2.0"},"buffers":[{"byteLength":\(bin.count)}],"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":36}],"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}],"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],"nodes":[{"mesh":0}],"scenes":[{"nodes":[0]}],"scene":0}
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

    func test_scene_asset_model3d_case_preserves_path() {
        let asset = PrimerMachineSceneAsset.model3d(path: "assets/cube.glb")
        XCTAssertEqual(asset, .model3d(path: "assets/cube.glb"))
        XCTAssertNotEqual(asset, .shader(path: "assets/cube.glb"))
    }

    func test_compiled_primer_model3d_decodes_kind_9_and_registers_glb_on_empty_surface() async throws {
        let glb = Self.minimalValidGlb()
        let program = """
        use model3d from "nuxie/graphics"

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
          view
            column width=390 height=844
              model3d "assets/cube.glb" id="cube" width=200 height=200 yaw=30
        """
        let plan = PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: program)],
            assets: [PrimerMachineAsset(path: "assets/cube.glb", kind: .model3d, byteCount: UInt64(glb.count))],
            root: "main",
            app: "app",
            experience: "model3d-test",
            version: 1
        )
        let session = try PrimerMachineSession(compiling: plan)
        let sceneAssets = try session.sceneAssets()
        XCTAssertEqual(sceneAssets, [.model3d(path: "assets/cube.glb")])

        // Open an empty Metal surface with the `.model3d` asset to prove
        // `nux_file_register_model3d` resolves and registers the GLB bytes cleanly.
        let runtime = try await NuxieNativeRuntime.openEmptySurface(
            width: 390,
            height: 844,
            assets: [.model3d(name: "assets/cube.glb", bytes: glb)],
            artboardIndex: 0,
            player: .defaultScene,
            pixelWidth: 390,
            pixelHeight: 844
        )
        try await runtime.close()
    }
}
#endif
