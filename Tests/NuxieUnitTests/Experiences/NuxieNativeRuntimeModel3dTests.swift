import Foundation
import XCTest
@testable import NuxEngine

/// Unit tests covering `NuxieNativeRuntime.EmptySurfaceAsset.model3d` (UNIV-8547).
final class NuxieNativeRuntimeModel3dTests: XCTestCase {
    func test_empty_surface_model3d_asset_preserves_name_and_bytes() {
        let glbMagic = Data([0x67, 0x6C, 0x54, 0x46, 0x02, 0x00, 0x00, 0x00])
        let asset = NuxieNativeRuntime.EmptySurfaceAsset.model3d(
            name: "assets/trophy.glb",
            bytes: glbMagic
        )
        XCTAssertEqual(
            asset,
            .model3d(name: "assets/trophy.glb", bytes: glbMagic)
        )
    }
}
