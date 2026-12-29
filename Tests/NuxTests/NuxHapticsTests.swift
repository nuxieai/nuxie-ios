import CryptoKit
import Foundation
import XCTest
@testable import Nux
#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import UIKit
#endif

/// End-to-end standalone `Nux` haptics integration tests using real compiled
/// PRMP v44 Primer plans (`nux build`), verifying:
/// - `nux.bundle.v2` manifest `"hasHaptics": true` and strict `planFormat == 44` admission (v33..v43 rejected)
/// - Pre-start `device.supportsHaptics` branching in `NuxSession`
/// - `NuxSession` normal `.exited` completion preserving `SessionActionOwner` `"buzz"`
/// - `NuxSession.dismiss()` cancelling `SessionActionOwner` `"buzz"` immediately
/// - `NuxConfiguration.hapticsEnabled = false` suppression
/// - Real `keyframes` `haptic` sensory track playback in `NuxViewController`
final class NuxHapticsTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nux-haptics-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    // MARK: - Compiled Primer v44 Haptic Fixtures (plus legacy v36/v35 rejection fixtures)

    private static let immediateFinishV44Base64: String = [
        "UFJNUCwAAQAAAAAAAAABAAAAAAAAAAABCwAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAAAgcGAAAABAAAAAAH",
        "CgAAAAEAAAAABwsAAAAAAAAAAAcLAAAAAwAAAAAOAAAAAwAAAAMAAAAAAAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAA",
        "AwAAAAYAAAABAAAAAAUAAAAHAAAABAAAAAAFAAAACAAAAAAAAAAABwAAAA0AAAAGAAAAAAcAAAAOAAAABgAAAAAHAAAADwAA",
        "AAEAAAAABwAAABAAAAAGAAAAAAgAAAATAAAABgAAAAAKAAAABAAAAAAAAAAACgAAAAUAAAACAAAAAAoAAAAGAAAAAQAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAEAAAACAAAABQAAAAAAAAACAAAAAAABAAAAAAAAAQAAABQAAAAJAAAAAAAAAAAAAAAGAAAA",
        "DQAAAAAAAQAAAAABAAAACQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAQAAAAAAAAD/////AQEBAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAKAAAAAgAAAAQAAAAAAAEAAAAAAAAA",
        "AAAAAAACAAAAAAAAAAIAAAAAAAAAAAAAAAAAAwAAAAAAAAADAAAAAAAAAAADAAAACwAAAA4AAACZAQAAAAAAAgAAAABI7gEA",
        "AAAAAgAAAAMAAAAApAEBAAAAAAUAAAAAAAAAAJkBAAUAAAACAAAAAEjuAQAAAAAHAAAAAgAAAACGAAEAAAAACQAAAAEAAAAA",
        "hwABAgAAAAoAAAACAAAAAIkAAQIAAAAMAAAABAAAAAAUAAEEAAAAEAAAAAAAAAAAEgABBQAAABAAAAABAAAAAJAAAQQAAAAR",
        "AAAAAgAAAACQAAEEAAAAEwAAAAIAAAAAnAIBAgAAABUAAAAAAAAAAKQBAQAAAAAVAAAAAAAAAAAVAAAABAAFFwAAAO4BBwIA",
        "AABI7gIBAAAASe4CAQAAAE7uAgIAAAAEAAUYAAAA7gEHCgAAAEjuAgAAAABJ7gIBAAAAGQECAAAAABABBwQAAAAMAQUZAAAA",
        "FwEIGgAAABIBAQAAgEFyAQEAAIC/hgEBAAAAACUABAAAAP8hAQJ0aGd3IAEBAADIQyEBAnpzcG8gAQEAAIBBAgAAAAAAAAAB",
        "AAAABAAAABIBAgAAAAABAAAACAAAACABAgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAEKAAAAAAABAAAACwAA",
        "AAwAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAABAAAAAQEWAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAABAAAAEgAAAAgAAAABAAAB",
        "AAAAAAAAAAAAAAAAAAAAAAEAAAARAAAABwAAAAEBAQAAAAAAAAAAAQAAAAYAAABvcGVuZWQAAAAAAQAAAAEAAAAAAAAAAAAb",
        "AAAAAAAAACEAAABjb20uYWNtZS5oYXB0aWNzLmltbWVkaWF0ZV9maW5pc2gDAAAAbmF2AgAAAGlkBQAAAHJvdXRlBgAAAHBh",
        "cmFtcwUAAABxdWVyeQcAAABlbnRyaWVzBAAAAG5leHQEAAAASG9tZQkAAABmb250LXNpemUEAAAAaG9tZQEAAAAvBgAAAG9u",
        "TGluZRQAAABwcmVmZXJzUmVkdWNlZE1vdGlvbggAAABwbGF0Zm9ybQ8AAABzdXBwb3J0c0hhcHRpY3MGAAAAZGV2aWNlBgAA",
        "AHJlcG9ydAkAAABzdXBwb3J0ZWQCAAAAZ28EAAAAYnV6egYAAABvcGVuZWQGAAAAY29sdW1uBAAAAHRleHQEAAAARG9uZQYA",
        "AABTeXN0ZW0TAAAANQEwSwIBAAAAAAAA8D8gMEYAAAAALgMAAAAsBAAAAAcAAAAAHAMACgEAPQAAAAADFQAAAAHNzMzMzMzs",
        "P04BOwQwAQAAAAYEAAAAAgACAAMAAAAAAgA="
    ].joined()

    private static let immediateFinishV36Base64: String = [
        "UFJNUCQAAQAAAAAAAAABAAAAAAAAAAABCwAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAAAgcGAAAABAAAAAAH",
        "CgAAAAEAAAAABwsAAAAAAAAAAAcLAAAAAwAAAAAOAAAAAwAAAAMAAAAAAAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAA",
        "AwAAAAYAAAABAAAAAAUAAAAHAAAABAAAAAAFAAAACAAAAAAAAAAABwAAAA0AAAAGAAAAAAcAAAAOAAAABgAAAAAHAAAADwAA",
        "AAEAAAAABwAAABAAAAAGAAAAAAgAAAATAAAABgAAAAAKAAAABAAAAAAAAAAACgAAAAUAAAACAAAAAAoAAAAGAAAAAQAAAAAA",
        "AAAAAAAAAAAAAAABAAAAAgAAAAUAAAAAAAAAAgAAAAAAAQAAAAAAAAEAAAAUAAAACQAAAAAAAAAAAAAABgAAAA0AAAAAAAEA",
        "AAAAAQAAAAkAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAA",
        "AAAA/////wEBAQAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAACgAAAAIAAAAEAAAAAAABAAAAAAAAAAAAAAAAAgAA",
        "AAAAAAACAAAAAAAAAAAAAAAAAAMAAAAAAAAAAwAAAAAAAAAAAwAAAAsAAAAOAAAAmQEAAAAAAAIAAAAASO4BAAAAAAIAAAAD",
        "AAAAAKQBAQAAAAAFAAAAAAAAAACZAQAFAAAAAgAAAABI7gEAAAAABwAAAAIAAAAAhgABAAAAAAkAAAABAAAAAIcAAQIAAAAK",
        "AAAAAgAAAACJAAECAAAADAAAAAQAAAAAFAABBAAAABAAAAAAAAAAABIAAQUAAAAQAAAAAQAAAACQAAEEAAAAEQAAAAIAAAAA",
        "kAABBAAAABMAAAACAAAAAJwCAQIAAAAVAAAAAAAAAACkAQEAAAAAFQAAAAAAAAAAFQAAAAQABRcAAADuAQcCAAAASO4CAQAA",
        "AEnuAgEAAABO7gICAAAABAAFGAAAAO4BBwoAAABI7gIAAAAASe4CAQAAABkBAgAAAAAQAQcEAAAADAEFGQAAABcBCBoAAAAS",
        "AQEAAIBBcgEBAACAv4YBAQAAAAAlAAQAAAD/IQECdGhndyABAQAAyEMhAQJ6c3BvIAEBAACAQQIAAAAAAAAAAQAAAAQAAAAS",
        "AQIAAAAAAQAAAAgAAAAgAQIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAABCgAAAAAAAQAAAAsAAAAMAAAAAAAA",
        "AAAAAAAAAAAAAQAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAB",
        "ARYAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAEAAAASAAAACAAAAAEAAAEAAAAAAAAAAAAAAAAAAAAA",
        "AQAAABEAAAAHAAAAAQEBAAAAAAAAAAABAAAABgAAAG9wZW5lZAAAAAABAAAAAQAAAAAAAAAAABsAAAAAAAAAIQAAAGNvbS5h",
        "Y21lLmhhcHRpY3MuaW1tZWRpYXRlX2ZpbmlzaAMAAABuYXYCAAAAaWQFAAAAcm91dGUGAAAAcGFyYW1zBQAAAHF1ZXJ5BwAA",
        "AGVudHJpZXMEAAAAbmV4dAQAAABIb21lCQAAAGZvbnQtc2l6ZQQAAABob21lAQAAAC8GAAAAb25MaW5lFAAAAHByZWZlcnNS",
        "ZWR1Y2VkTW90aW9uCAAAAHBsYXRmb3JtDwAAAHN1cHBvcnRzSGFwdGljcwYAAABkZXZpY2UGAAAAcmVwb3J0CQAAAHN1cHBv",
        "cnRlZAIAAABnbwQAAABidXp6BgAAAG9wZW5lZAYAAABjb2x1bW4EAAAAdGV4dAQAAABEb25lBgAAAFN5c3RlbRMAAAA1ATBL",
        "AgEAAAAAAADwPyAwRgAAAAAuAwAAACwEAAAABwAAAAAcAwAKAQA9AAAAAAMVAAAAAc3MzMzMzOw/TgE7BDABAAAABgQAAAAC",
        "AAIAAwAAAAACAA=="
    ].joined()

    private static let immediateFinishV35Base64: String = [
        "UFJNUCMAAQAAAAAAAAABAAAAAAAAAAABCwAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAAAgcGAAAABAAAAAAH",
        "CgAAAAEAAAAABwsAAAAAAAAAAAcLAAAAAwAAAAAOAAAAAwAAAAMAAAAAAAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAA",
        "AwAAAAYAAAABAAAAAAUAAAAHAAAABAAAAAAFAAAACAAAAAAAAAAABwAAAA0AAAAGAAAAAAcAAAAOAAAABgAAAAAHAAAADwAA",
        "AAEAAAAABwAAABAAAAAGAAAAAAgAAAATAAAABgAAAAAKAAAABAAAAAAAAAAACgAAAAUAAAACAAAAAAoAAAAGAAAAAQAAAAAA",
        "AAAAAAAAAAAAAAABAAAAAgAAAAUAAAAAAAAAAgAAAAAAAQAAAAAAAAEAAAAUAAAACQAAAAAAAAAAAAAABgAAAA0AAAAAAAEA",
        "AAAAAQAAAAkAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAA",
        "AAAA/////wAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAoAAAACAAAABAAAAAAAAQAAAAAAAAAAAAAAAAIAAAAAAAAAAgAAAAAA",
        "AAAAAAAAAAADAAAAAAAAAAMAAAAAAAAAAAMAAAALAAAADgAAAJkBAAAAAAACAAAAAEjuAQAAAAACAAAAAwAAAACkAQEAAAAA",
        "BQAAAAAAAAAAmQEABQAAAAIAAAAASO4BAAAAAAcAAAACAAAAAIYAAQAAAAAJAAAAAQAAAACHAAECAAAACgAAAAIAAAAAiQAB",
        "AgAAAAwAAAAEAAAAABQAAQQAAAAQAAAAAAAAAAASAAEFAAAAEAAAAAEAAAAAkAABBAAAABEAAAACAAAAAJAAAQQAAAATAAAA",
        "AgAAAACcAgECAAAAFQAAAAAAAAAApAEBAAAAABUAAAAAAAAAABUAAAAEAAUXAAAA7gEHAgAAAEjuAgEAAABJ7gIBAAAATu4C",
        "AgAAAAQABRgAAADuAQcKAAAASO4CAAAAAEnuAgEAAAAZAQIAAAAAEAEHBAAAAAwBBRkAAAAXAQgaAAAAEgEBAACAQXIBAQAA",
        "gL+GAQEAAAAAJQAEAAAA/yEBAnRoZ3cgAQEAAMhDIQECenNwbyABAQAAgEECAAAAAAAAAAEAAAAEAAAAEgECAAAAAAEAAAAI",
        "AAAAIAECAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAQoAAAAAAAEAAAALAAAADAAAAAAAAAAAAAAAAAAAAAEA",
        "AAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAQEWAAAAAAEAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAABAAAAEgAAAAgAAAABAAABAAAAAAAAAAAAAAAAAAAAAAEAAAARAAAABwAA",
        "AAEBAQAAAAAAAAAAAQAAAAYAAABvcGVuZWQAAAAAAQAAAAEAAAAAAAAAAAAbAAAAAAAAACEAAABjb20uYWNtZS5oYXB0aWNz",
        "LmltbWVkaWF0ZV9maW5pc2gDAAAAbmF2AgAAAGlkBQAAAHJvdXRlBgAAAHBhcmFtcwUAAABxdWVyeQcAAABlbnRyaWVzBAAA",
        "AG5leHQEAAAASG9tZQkAAABmb250LXNpemUEAAAAaG9tZQEAAAAvBgAAAG9uTGluZRQAAABwcmVmZXJzUmVkdWNlZE1vdGlv",
        "bggAAABwbGF0Zm9ybQ8AAABzdXBwb3J0c0hhcHRpY3MGAAAAZGV2aWNlBgAAAHJlcG9ydAkAAABzdXBwb3J0ZWQCAAAAZ28E",
        "AAAAYnV6egYAAABvcGVuZWQGAAAAY29sdW1uBAAAAHRleHQEAAAARG9uZQYAAABTeXN0ZW0TAAAANQEwSwIBAAAAAAAA8D8g",
        "MEYAAAAALgMAAAAsBAAAAAcAAAAAHAMACgEAPQAAAAADFQAAAAHNzMzMzMzsP04BOwQwAQAAAAYEAAAAAgACAAMAAAAAAgA="
    ].joined()

    private static let openBuzzV44Base64: String = [
        "UFJNUCwAAQAAAAAAAAABAAAAAAAAAAABDgAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAABwYAAAAAAAAAAAcG",
        "AAAAAAAAAAACBwYAAAAEAAAAAAcKAAAAAQAAAAAHCwAAAAAAAAAABwsAAAAAAAAAAAcLAAAAAwAAAAAOAAAAAwAAAAMAAAAA",
        "AAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAAAwAAAAYAAAABAAAAAAUAAAAHAAAABAAAAAAFAAAACAAAAAAAAAAACQAA",
        "AA8AAAAIAAAAAAkAAAAQAAAACAAAAAAJAAAAEQAAAAEAAAAACQAAABIAAAAIAAAAAAoAAAAVAAAACAAAAAANAAAABAAAAAAA",
        "AAAADQAAAAUAAAACAAAAAA0AAAAGAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAACAAAABQAAAAAAAAACAAAAAAAB",
        "AAAAAAAAAgAAABYAAAALAAAAAAAAAAEAAAAGAAAAEAAAAAAAAQoAAAAMAAAAAQAAAAAAAAAWAAAABgAAAAAAAQEAAAAAAAAA",
        "AAAAAAEAAAAJAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAA",
        "AAAAAP////8BAQEAAAAAAAAAAAEAAAAAAAAACgAAAAIGAAAAAAAAAAAAAAABAAAAAAAAAAAAAAALAAAAAgAAAAQAAAAAAAEA",
        "AAAAAAAAAAAAAAAEAAAAAAAAAAIAAAAAAAAAAAAAAAAAAwAAAAAAAAADAAAAAAAAAAADAAAACwAAAAAAAAADAAAAAAAAAAAO",
        "AAAABAAAAAAAAAADAgAAAAAAAAASAAAACwAAAB0AAACZAQAAAAAAAgAAAABI7gEAAAAAAgAAAAMAAAAApAEBAAAAAAUAAAAA",
        "AAAAAJkBAAUAAAACAAAAAEjuAQAAAAAHAAAAAgAAAACGAAEAAAAACQAAAAEAAAAAhwABAgAAAAoAAAACAAAAAIkAAQIAAAAM",
        "AAAABAAAAAAUAAEEAAAAEAAAAAAAAAAAEgABBQAAABAAAAABAAAAAJAAAQQAAAARAAAAAgAAAACQAAEEAAAAEwAAAAIAAAAA",
        "nAIBAgAAABUAAAAAAAAAAKQBAQAAAAAVAAAAAAAAAACZAQAVAAAAAwAAAAEBAAAASO4BAAAAABgAAAAFAAAAAJwCAQAAAAAd",
        "AAAAAgAAAACkAQEAAAAAHwAAAAAAAAAAmQEAHwAAAAIAAAAASO4BAAAAACEAAAACAAAAAIYAAQAAAAAjAAAAAQAAAACHAAEC",
        "AAAAJAAAAAIAAAAAiQABAgAAACYAAAAEAAAAABQAAQQAAAAqAAAAAAAAAAASAAEFAAAAKgAAAAEAAAAAkAABBAAAACsAAAAC",
        "AAAAAJAAAQQAAAAtAAAAAgAAAACcAgECAAAALwAAAAAAAAAApAEBAAAAAC8AAAAAAAAAAC8AAAAEAAUZAAAA7gEHAgAAAEju",
        "AgEAAABJ7gIBAAAATu4CAgAAAAQABRoAAADuAQcKAAAASO4CAAAAAEnuAgEAAAAZAQIAAAAAEAEHBAAAAAwBBRsAAAAXAQgc",
        "AAAAEgEBAACAQXIBAQAAgL+GAQEAAAAAJQAEAAAA/yEBAnRoZ3cgAQEAAMhDIQECenNwbyABAQAAgEEEAAUKAAAAgQACCAAA",
        "AO4BBwMAAABI7gIBAAAASe4CAQAAALbuAgEAAAC67gMBTu4CAgAAANYDAgEAAADbAwIgAAAABAAFGgAAAO4BBwoAAABI7gIA",
        "AAAASe4CAQAAABkBAgAAAAAQAQcEAAAADAEFHQAAABcBCBwAAAASAQEAAIBBcgEBAACAv4YBAQAAAAAlAAQAAAD/IQECdGhn",
        "dyABAQAAyEMhAQJ6c3BvIAEBAACAQQQAAAAAAAAAAQAAAAQAAAASAQIAAAAAAQAAAAgAAAAgAQIAAAAAAwAAAAQAAAASAQIA",
        "AAAAAwAAAAgAAAAgAQIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAABDQAAAAAAAQAAAA0AAAAOAAAAAAAAAAAA",
        "AAAAAAAAAQAAAAAAAAAAAQAAAAABAAAAAAAAAAAAAAEAAAAAAAAAAAEAAAAAAAAAAgEAAAABAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAQAAAAAAAAABAAAADAAAAAcAAAACAAAAAAAAAAAAAAAAAAABAAAAAQEYAAAAAAEAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAEAAAAAAAAAAAABAAAAFAAAAAoAAAABAAABAAAAAAAAAAAAAAAAAAAAAAEAAAATAAAACQAAAAEBAQAAAAAAAAAA",
        "AQAAAAYAAABvcGVuZWQAAAAAAQAAAAEAAAAAAAAAAAAeAAAAAAAAABoAAABjb20uYWNtZS5oYXB0aWNzLm9wZW5fYnV6egMA",
        "AABuYXYCAAAAaWQFAAAAcm91dGUGAAAAcGFyYW1zBQAAAHF1ZXJ5BwAAAGVudHJpZXMEAAAAbmV4dAQAAABIb21lBgAAAGZp",
        "bmlzaAkAAABmb250LXNpemUDAAAAdGFwBAAAAGhvbWUBAAAALwYAAABvbkxpbmUUAAAAcHJlZmVyc1JlZHVjZWRNb3Rpb24I",
        "AAAAcGxhdGZvcm0PAAAAc3VwcG9ydHNIYXB0aWNzBgAAAGRldmljZQYAAAByZXBvcnQJAAAAc3VwcG9ydGVkBQAAAGJlZ2lu",
        "BAAAAGJ1enoGAAAAb3BlbmVkBgAAAGNvbHVtbgQAAAB0ZXh0BgAAAEFjdGl2ZQYAAABTeXN0ZW0GAAAARmluaXNoHAAAADUB",
        "MEsCAQAAAAAAAPA/IDBGAAAAAC4DAAAALAQAAAAHAAAAABwDAAoBAD0AAAAAAxcAAAABzczMzMzM7D9OAQwAAAAANQIAAAAA",
        "AAA1AzYAAAAABDADFwAAAAHNzMzMzMzsP04BOwQwAQAAAAYEAAAAAgACAAMAAAAAAgA="
    ].joined()

    private static let keyframesAndButtonsV44Base64: String = [
        "UFJNUCwAAQAAAAAAAAABAAAAAAAAAAABDgAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAABwYAAAAAAAAAAAcG",
        "AAAAAAAAAAACBwYAAAAEAAAAAAcKAAAAAQAAAAAHCwAAAAAAAAAABwsAAAAAAAAAAAcLAAAAAwAAAAAOAAAAAwAAAAMAAAAA",
        "AAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAAAwAAAAYAAAABAAAAAAUAAAAHAAAABAAAAAAFAAAACAAAAAAAAAAACQAA",
        "AA8AAAAIAAAAAAkAAAAQAAAACAAAAAAJAAAAEQAAAAEAAAAACQAAABIAAAAIAAAAAAoAAAAVAAAACAAAAAANAAAABAAAAAAA",
        "AAAADQAAAAUAAAACAAAAAA0AAAAGAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAACAAAABQAAAAAAAAACAAAAAAAB",
        "AAAAAAAAAgAAABYAAAALAAAAAAAAAAEAAAAGAAAADwAAAAAAAQoAAAAMAAAAAQAAAAAAAAAVAAAABgAAAAAAAQEAAAAAAAAA",
        "AAAAAAEAAAAJAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAA",
        "AAAAAP////8BAQEAAAAAAAAAAAEAAAAAAAAACgAAAAIGAAAAAAAAAAAAAAABAAAAAAAAAAAAAAALAAAAAgAAAAQAAAAAAAEA",
        "AAAAAAAAAAAAAAAEAAAAAAAAAAIAAAAAAAAAAAAAAAAAAwAAAAAAAAADAAAAAAAAAAADAAAACwAAAAAAAAADAAAAAAAAAAAO",
        "AAAABAAAAAAAAAADAgAAAAAAAAASAAAACwAAAB0AAACZAQAAAAAAAgAAAABI7gEAAAAAAgAAAAMAAAAApAEBAAAAAAUAAAAA",
        "AAAAAJkBAAUAAAACAAAAAEjuAQAAAAAHAAAAAgAAAACGAAEAAAAACQAAAAEAAAAAhwABAgAAAAoAAAACAAAAAIkAAQIAAAAM",
        "AAAABAAAAAAUAAEEAAAAEAAAAAAAAAAAEgABBQAAABAAAAABAAAAAJAAAQQAAAARAAAAAgAAAACQAAEEAAAAEwAAAAIAAAAA",
        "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",
        "AAABAAAAEwAAAAkAAAABAQEAAAAAAAAAAAEAAAAGAAAAb3BlbmVkAAAAAAEAAAABAAAAAAAAAAAAIwAAAAAAAAAmAAAAY29t",
        "LmFjbWUuaGFwdGljcy5rZXlmcmFtZXNfYW5kX2J1dHRvbnMDAAAAbmF2AgAAAGlkBQAAAHJvdXRlBgAAAHBhcmFtcwUAAABx",
        "dWVyeQcAAABlbnRyaWVzBAAAAG5leHQEAAAASG9tZQYAAABmaW5pc2gJAAAAZm9udC1zaXplAwAAAHRhcAQAAABob21lAQAA",
        "AC8GAAAAb25MaW5lFAAAAHByZWZlcnNSZWR1Y2VkTW90aW9uCAAAAHBsYXRmb3JtDwAAAHN1cHBvcnRzSGFwdGljcwYAAABk",
        "ZXZpY2UGAAAAcmVwb3J0CQAAAHN1cHBvcnRlZAUAAABiZWdpbgkAAABzZWxlY3Rpb24EAAAAYnV6egYAAABvcGVuZWQGAAAA",
        "Y29sdW1uBAAAAHRleHQFAAAAUmVhZHkGAAAAU3lzdGVtBgAAAEZpbmlzaAcAAABtb3Rpb24wDAAAAG1vdGlvbjAucmVzdAwA",
        "AABtb3Rpb24uc3RpbGwJAAAAY2VsZWJyYXRlGwAAADUBMEsCAQAAAAAAAPA/IDBGAAAAAC4DAAAALAQAAAAHAAAAABwDAAoB",
        "AD0AAAAAAxcAAABOAAwAAAAANQIAAAAAAAA1AzYAAAAABDADGAAAAAHNzMzMzMzsP04BOwQwAQAAAAYEAAAAAgACAAMAAAAA",
        "AgA="
    ].joined()

    private static let compiledManifestJSON: String = "{\"assets\":[],\"bundleId\":\"com.acme.haptics.immediate_finish\",\"capabilities\":{\"clientExterns\":[{\"kind\":\"send\",\"library\":null,\"name\":\"report\"}],\"entryEvents\":[{\"name\":\"opened\",\"params\":[]}],\"hasHaptics\":true,\"hasModel3d\":false,\"hasNativeShaders\":false,\"hasScripts\":false,\"libraries\":[\"nux/app\"],\"requiredClientResources\":[]},\"compiler\":{\"name\":\"nux\",\"shaderTargets\":[\"wgsl\",\"glsl\",\"metal\",\"spirv\"],\"version\":\"0.19.0\"},\"createdAt\":\"2026-12-23T20:00:00Z\",\"expiresAt\":null,\"minRuntime\":{\"engineApi\":4,\"planFormat\":44},\"mode\":\"standalone\",\"program\":{\"contentType\":\"application/octet-stream\",\"key\":\"plan.bin\",\"sha256\":\"46279de6ddb17440b927c453c5d7a4cc4103b882f90f6d93dd2c95d2dfe00fe6\",\"sizeBytes\":1682},\"schema\":\"nux.bundle.v2\",\"version\":1}"

    // MARK: - Cross-Platform Manifest & Public API Checks (iOS + macOS)

    func testCompiledManifestParsesHasHapticsCapabilityAndEnforcesStrictV44() throws {
        let manifest = try NuxBundleManifest.parse(from: Data(Self.compiledManifestJSON.utf8))
        XCTAssertEqual(manifest.capabilities?.hasHaptics, true)
        XCTAssertEqual(manifest.minRuntime?.planFormat, 44)
        XCTAssertNoThrow(try manifest.validatePolicy(expectedBundleId: "com.acme.haptics.immediate_finish", minimumVersion: 1))

        let v35Plan = try XCTUnwrap(Data(base64Encoded: Self.immediateFinishV35Base64))
        let v36Plan = try XCTUnwrap(Data(base64Encoded: Self.immediateFinishV36Base64))
        let v44Plan = try XCTUnwrap(Data(base64Encoded: Self.immediateFinishV44Base64))
        XCTAssertNoThrow(try NuxBundleManifest.validatePlanBinaryHeader(v44Plan))
        XCTAssertThrowsError(try NuxBundleManifest.validatePlanBinaryHeader(v36Plan)) { error in
            XCTAssertEqual(error as? NuxError, .unsupportedPlanFormat(required: 36, supported: 44))
        }
        XCTAssertThrowsError(try NuxBundleManifest.validatePlanBinaryHeader(v35Plan)) { error in
            XCTAssertEqual(error as? NuxError, .unsupportedPlanFormat(required: 35, supported: 44))
        }

        for retiredFormat in [33, 34, 35, 36, 37, 43] {
            let retiredManifestBytes = try NuxTestFixtures.makeManifestBytes(
                bundleId: "com.acme.haptics.v\(retiredFormat)",
                version: 1,
                planFormat: retiredFormat,
                planBytes: v44Plan
            )
            let retiredManifest = try NuxBundleManifest.parse(from: retiredManifestBytes)
            XCTAssertThrowsError(
                try retiredManifest.validatePolicy(expectedBundleId: "com.acme.haptics.v\(retiredFormat)", minimumVersion: 1)
            ) { error in
                XCTAssertEqual(error as? NuxError, .unsupportedPlanFormat(required: retiredFormat, supported: 44))
            }
        }
    }

    func testPublicNuxHapticPresetCanonicalPulsesAndConfigurationDefaults() {
        XCTAssertEqual(NuxHapticPreset.allCases.count, 11)
        XCTAssertEqual(NuxHapticPreset.buzz.canonicalPulses, [NuxHapticPulse(delayMs: 0, durationMs: 1000, intensity: 1.0)])
        XCTAssertEqual(NuxHapticPreset.success.canonicalPulses.count, 2)
        XCTAssertEqual(NuxHapticPreset.error.canonicalPulses.count, 4)

        let defaults = NuxConfiguration()
        XCTAssertTrue(defaults.hapticsEnabled)
        XCTAssertNil(defaults.hapticAdapter)

        let recorder = RecordingNuxHapticAdapter()
        let custom = NuxConfiguration(hapticsEnabled: false, hapticAdapter: recorder)
        XCTAssertFalse(custom.hapticsEnabled)
        XCTAssertNotNil(custom.hapticAdapter)
    }

    #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)

    private func loadSignedArchiveBundle(
        planBase64: String,
        bundleId: String,
        planFormat: Int
    ) async throws -> NuxLoadedBundle {
        let planBytes = try XCTUnwrap(Data(base64Encoded: planBase64))
        let (priv, rawPub) = try NuxTestFixtures.makeKeyPair(seedByte: 0x55)
        let pub = try NuxPublicKey(id: "haptics-test-key", rawBytes: rawPub.rawBytes)
        let manifestBytes = try NuxTestFixtures.makeManifestBytes(
            bundleId: bundleId,
            version: 1,
            planFormat: planFormat,
            planBytes: planBytes
        )
        let signatureBytes = try NuxTestFixtures.signManifest(
            manifestBytes: manifestBytes,
            signers: [("haptics-test-key", priv, "2026-12-20T00:00:00Z")]
        )
        let archiveBytes = try NuxTestFixtures.makeBundleArchive(
            manifestBytes: manifestBytes,
            signatureBytes: signatureBytes,
            planBytes: planBytes
        )
        let archiveURL = tempRoot.appendingPathComponent("\(bundleId)-v\(planFormat)-\(UUID().uuidString).nux")
        try archiveBytes.write(to: archiveURL)

        let loader = NuxLoader(cacheDirectory: tempRoot.appendingPathComponent("cache-\(UUID().uuidString)"))
        let trust = NuxTrustPolicy.signed(publicKeys: [pub], bundleId: bundleId, minimumVersion: 1)
        return try await loader.load(.archive(url: archiveURL, trust: trust))
    }

    @MainActor
    private func waitUntil(
        _ description: @autoclosure () -> String,
        timeout: TimeInterval = 5.0,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for: \(description())")
                return
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @MainActor
    func testStandaloneSessionAdmitsV44RejectsV36AndV35AndPreservesBuzzOnExit() async throws {
        // Legacy PRMP v36 and v35 archives (both manifest and binary header) must be rejected fail-closed.
        do {
            _ = try await loadSignedArchiveBundle(
                planBase64: Self.immediateFinishV36Base64,
                bundleId: "com.acme.haptics.immediate_finish",
                planFormat: 36
            )
            XCTFail("Expected PRMP v36 manifest to fail with unsupportedPlanFormat")
        } catch let error as NuxError {
            XCTAssertEqual(error, .unsupportedPlanFormat(required: 36, supported: 44))
        }
        do {
            _ = try await loadSignedArchiveBundle(
                planBase64: Self.immediateFinishV36Base64,
                bundleId: "com.acme.haptics.immediate_finish",
                planFormat: 44
            )
            XCTFail("Expected PRMP v36 plan.bin header inside v44 manifest to fail with unsupportedPlanFormat")
        } catch let error as NuxError {
            XCTAssertEqual(error, .unsupportedPlanFormat(required: 36, supported: 44))
        }
        do {
            _ = try await loadSignedArchiveBundle(
                planBase64: Self.immediateFinishV35Base64,
                bundleId: "com.acme.haptics.immediate_finish",
                planFormat: 35
            )
            XCTFail("Expected PRMP v35 manifest to fail with unsupportedPlanFormat")
        } catch let error as NuxError {
            XCTAssertEqual(error, .unsupportedPlanFormat(required: 35, supported: 44))
        }

        for expectedSupported in [true, false] {
            let loaded = try await loadSignedArchiveBundle(
                planBase64: Self.immediateFinishV44Base64,
                bundleId: "com.acme.haptics.immediate_finish",
                planFormat: 44
            )
            let reported = AtomicBox<[Bool]>([])
            let outcomes = AtomicBox<[NuxOutcome]>([])
            let adapter = RecordingNuxHapticAdapter()

            let session = try NuxSession(
                bundle: loaded,
                configuration: NuxConfiguration(
                    hapticsEnabled: true,
                    hapticAdapter: adapter,
                    sendHandlers: [
                        NuxExternKey(name: "report"): { args in
                            if case .bool(let value)? = args["supported"] {
                                reported.mutate { $0.append(value) }
                            }
                            return .ok()
                        },
                    ],
                    onOutcome: { outcome in
                        outcomes.mutate { $0.append(outcome) }
                    }
                )
            )
            session.supportsHapticsOverride = expectedSupported
            try await session.start()

            try await waitUntil("v44 immediate_finish reaches exited outcome") {
                !outcomes.value.isEmpty
            }
            // Immediately calling close() after .exited must await the committed `.finished`
            // close task rather than racing a `.cancelled` teardown that kills `"buzz"`.
            await session.close()

            XCTAssertEqual(
                reported.value,
                [expectedSupported],
                "Pre-start device.supportsHaptics must match \(expectedSupported) for PRMP v44"
            )
            XCTAssertEqual(outcomes.value, [.exited])
            XCTAssertEqual(adapter.playedPresets.count, 1)
            XCTAssertEqual(adapter.playedPresets.first?.preset, .buzz)
            XCTAssertEqual(adapter.playedPresets.first?.intensity ?? 0, 0.9, accuracy: 0.001)
            XCTAssertEqual(
                adapter.stopCount,
                0,
                "Normal .exited completion + immediate close() must preserve SessionActionOwner buzz (v44)"
            )
        }
    }

    @MainActor
    func testStandaloneSessionDismissCancelsActiveBuzzImmediately() async throws {
        let loaded = try await loadSignedArchiveBundle(
            planBase64: Self.openBuzzV44Base64,
            bundleId: "com.acme.haptics.open_buzz",
            planFormat: 44
        )
        let outcomes = AtomicBox<[NuxOutcome]>([])
        let adapter = RecordingNuxHapticAdapter()

        let session = try NuxSession(
            bundle: loaded,
            configuration: NuxConfiguration(
                hapticsEnabled: true,
                hapticAdapter: adapter,
                sendHandlers: [NuxExternKey(name: "report"): { _ in .ok() }],
                onOutcome: { outcome in
                    outcomes.mutate { $0.append(outcome) }
                }
            )
        )
        session.supportsHapticsOverride = true
        try await session.start()

        try await waitUntil("open_buzz fires buzz preset") {
            adapter.playedPresets.count == 1
        }
        XCTAssertEqual(adapter.playedPresets.first?.preset, .buzz)
        XCTAssertEqual(adapter.stopCount, 0)

        await session.dismiss(reason: "user_cancelled")
        try await waitUntil("open_buzz reaches dismissed outcome") {
            !outcomes.value.isEmpty
        }
        XCTAssertEqual(outcomes.value, [.dismissed(reason: "user_cancelled")])
        XCTAssertGreaterThanOrEqual(
            adapter.stopCount,
            1,
            "Explicit dismiss must cancel active SessionActionOwner buzz immediately"
        )
    }

    @MainActor
    func testHapticsEnabledFalseSuppressesAllPlayback() async throws {
        let loaded = try await loadSignedArchiveBundle(
            planBase64: Self.immediateFinishV44Base64,
            bundleId: "com.acme.haptics.immediate_finish",
            planFormat: 44
        )
        let outcomes = AtomicBox<[NuxOutcome]>([])
        let adapter = RecordingNuxHapticAdapter()

        let session = try NuxSession(
            bundle: loaded,
            configuration: NuxConfiguration(
                hapticsEnabled: false,
                hapticAdapter: adapter,
                sendHandlers: [NuxExternKey(name: "report"): { _ in .ok() }],
                onOutcome: { outcome in
                    outcomes.mutate { $0.append(outcome) }
                }
            )
        )
        session.supportsHapticsOverride = true
        try await session.start()

        try await waitUntil("disabled-haptics session completes") {
            !outcomes.value.isEmpty
        }
        XCTAssertEqual(outcomes.value, [.exited])
        XCTAssertTrue(adapter.playedPresets.isEmpty)
        XCTAssertTrue(adapter.playedPulses.isEmpty)
    }

    @MainActor
    func testKeyframesHapticTrackEmitsPulsesAndSelectionPresetInRenderedViewController() async throws {
        let loaded = try await loadSignedArchiveBundle(
            planBase64: Self.keyframesAndButtonsV44Base64,
            bundleId: "com.acme.haptics.keyframes_and_buttons",
            planFormat: 44
        )
        let adapter = RecordingNuxHapticAdapter()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let vc = NuxViewController(
            loadedBundle: loaded,
            configuration: NuxConfiguration(
                hapticsEnabled: true,
                hapticAdapter: adapter,
                sendHandlers: [NuxExternKey(name: "report"): { _ in .ok() }]
            )
        )
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.view.layoutIfNeeded()

        try await waitUntil("v44 keyframes haptic track emits selection preset and pulses", timeout: 6.0) {
            adapter.playedPresets.contains(where: { $0.preset == .selection })
                && !adapter.playedPulses.isEmpty
        }

        let allPulses = adapter.playedPulses.flatMap { $0 }
        XCTAssertTrue(
            allPulses.contains(where: { $0.durationMs == 30 && abs($0.intensity - 0.8) < 0.01 }),
            "Expected 30ms@0.8 pulse from keyframes celebrate haptic track (v44), got \(allPulses)"
        )

        await vc.dismissExperience()
        window.isHidden = true
        window.rootViewController = nil
    }
    #endif
}

private final class RecordingNuxHapticAdapter: NuxHapticAdapter, @unchecked Sendable {
    struct PresetEvent: Equatable, Sendable {
        let preset: NuxHapticPreset
        let intensity: Float
    }

    private let lock = NSLock()
    private var _prepareCount = 0
    private var _playedPresets: [PresetEvent] = []
    private var _playedPulses: [[NuxHapticPulse]] = []
    private var _stopCount = 0

    var prepareCount: Int { lock.withLock { _prepareCount } }
    var playedPresets: [PresetEvent] { lock.withLock { _playedPresets } }
    var playedPulses: [[NuxHapticPulse]] { lock.withLock { _playedPulses } }
    var stopCount: Int { lock.withLock { _stopCount } }

    func prepare() {
        lock.withLock { _prepareCount += 1 }
    }

    func playPreset(_ preset: NuxHapticPreset, intensity: Float, ownerKey: UInt64) {
        lock.withLock { _playedPresets.append(PresetEvent(preset: preset, intensity: intensity)) }
    }

    func playPulses(_ pulses: [NuxHapticPulse], ownerKey: UInt64) {
        lock.withLock { _playedPulses.append(pulses) }
    }

    func stop(ownerKey: UInt64) {
        lock.withLock { _stopCount += 1 }
    }

    func stopAll() {
        lock.withLock { _stopCount += 1 }
    }
}

private final class AtomicBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ value: T) {
        self.storage = value
    }

    var value: T {
        lock.withLock { storage }
    }

    func mutate(_ body: (inout T) -> Void) {
        lock.withLock { body(&storage) }
    }
}
