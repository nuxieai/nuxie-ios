import CryptoKit
import Foundation
import XCTest
@testable import Nux
#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import UIKit
#endif

/// End-to-end standalone `Nux` haptics integration tests using real compiled
/// PRMP v34 and v35 Primer plans (`nux build`), verifying:
/// - `nux.bundle.v2` manifest `"hasHaptics": true` and `planFormat` `33...35` admission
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

    // MARK: - Compiled Primer v34 & v35 Haptic Fixtures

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

    private static let immediateFinishV34Base64: String = [
        "UFJNUCIAAQAAAAAAAAABAAAAAAAAAAABCwAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAAAgcGAAAABAAAAAAH",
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

    private static let openBuzzV35Base64: String = [
        "UFJNUCMAAQAAAAAAAAABAAAAAAAAAAABDgAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAABwYAAAAAAAAAAAcG",
        "AAAAAAAAAAACBwYAAAAEAAAAAAcKAAAAAQAAAAAHCwAAAAAAAAAABwsAAAAAAAAAAAcLAAAAAwAAAAAOAAAAAwAAAAMAAAAA",
        "AAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAAAwAAAAYAAAABAAAAAAUAAAAHAAAABAAAAAAFAAAACAAAAAAAAAAACQAA",
        "AA8AAAAIAAAAAAkAAAAQAAAACAAAAAAJAAAAEQAAAAEAAAAACQAAABIAAAAIAAAAAAoAAAAVAAAACAAAAAANAAAABAAAAAAA",
        "AAAADQAAAAUAAAACAAAAAA0AAAAGAAAAAQAAAAAAAAAAAAAAAAAAAAABAAAAAgAAAAUAAAAAAAAAAgAAAAAAAQAAAAAAAAIA",
        "AAAWAAAACwAAAAAAAAABAAAABgAAABAAAAAAAAEKAAAADAAAAAEAAAAAAAAAFgAAAAYAAAAAAAEBAAAAAAAAAAAAAAABAAAA",
        "CQAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAD/////",
        "AQAAAAAAAAAKAAAAAgYAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAsAAAACAAAABAAAAAAAAQAAAAAAAAAAAAAAAAQAAAAAAAAA",
        "AgAAAAAAAAAAAAAAAAADAAAAAAAAAAMAAAAAAAAAAAMAAAALAAAAAAAAAAMAAAAAAAAAAA4AAAAEAAAAAAAAAAMCAAAAAAAA",
        "ABIAAAALAAAAHQAAAJkBAAAAAAACAAAAAEjuAQAAAAACAAAAAwAAAACkAQEAAAAABQAAAAAAAAAAmQEABQAAAAIAAAAASO4B",
        "AAAAAAcAAAACAAAAAIYAAQAAAAAJAAAAAQAAAACHAAECAAAACgAAAAIAAAAAiQABAgAAAAwAAAAEAAAAABQAAQQAAAAQAAAA",
        "AAAAAAASAAEFAAAAEAAAAAEAAAAAkAABBAAAABEAAAACAAAAAJAAAQQAAAATAAAAAgAAAACcAgECAAAAFQAAAAAAAAAApAEB",
        "AAAAABUAAAAAAAAAAJkBABUAAAADAAAAAQEAAABI7gEAAAAAGAAAAAUAAAAAnAIBAAAAAB0AAAACAAAAAKQBAQAAAAAfAAAA",
        "AAAAAACZAQAfAAAAAgAAAABI7gEAAAAAIQAAAAIAAAAAhgABAAAAACMAAAABAAAAAIcAAQIAAAAkAAAAAgAAAACJAAECAAAA",
        "JgAAAAQAAAAAFAABBAAAACoAAAAAAAAAABIAAQUAAAAqAAAAAQAAAACQAAEEAAAAKwAAAAIAAAAAkAABBAAAAC0AAAACAAAA",
        "AJwCAQIAAAAvAAAAAAAAAACkAQEAAAAALwAAAAAAAAAALwAAAAQABRkAAADuAQcCAAAASO4CAQAAAEnuAgEAAABO7gICAAAA",
        "BAAFGgAAAO4BBwoAAABI7gIAAAAASe4CAQAAABkBAgAAAAAQAQcEAAAADAEFGwAAABcBCBwAAAASAQEAAIBBcgEBAACAv4YB",
        "AQAAAAAlAAQAAAD/IQECdGhndyABAQAAyEMhAQJ6c3BvIAEBAACAQQQABQoAAACBAAIIAAAA7gEHAwAAAEjuAgEAAABJ7gIB",
        "AAAAtu4CAQAAALruAwFO7gICAAAA1gMCAQAAANsDAiAAAAAEAAUaAAAA7gEHCgAAAEjuAgAAAABJ7gIBAAAAGQECAAAAABAB",
        "BwQAAAAMAQUdAAAAFwEIHAAAABIBAQAAgEFyAQEAAIC/hgEBAAAAACUABAAAAP8hAQJ0aGd3IAEBAADIQyEBAnpzcG8gAQEA",
        "AIBBBAAAAAAAAAABAAAABAAAABIBAgAAAAABAAAACAAAACABAgAAAAADAAAABAAAABIBAgAAAAADAAAACAAAACABAgAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAENAAAAAAABAAAADQAAAA4AAAAAAAAAAAAAAAAAAAABAAAAAAAAAAABAAAA",
        "AAEAAAAAAAAAAAAAAQAAAAAAAAAAAQAAAAAAAAACAQAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAABAAAADAAAAAcA",
        "AAACAAAAAAAAAAAAAAAAAAABAAAAAQEYAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAABAAAAFAAAAAoA",
        "AAABAAABAAAAAAAAAAAAAAAAAAAAAAEAAAATAAAACQAAAAEBAQAAAAAAAAAAAQAAAAYAAABvcGVuZWQAAAAAAQAAAAEAAAAA",
        "AAAAAAAeAAAAAAAAABoAAABjb20uYWNtZS5oYXB0aWNzLm9wZW5fYnV6egMAAABuYXYCAAAAaWQFAAAAcm91dGUGAAAAcGFy",
        "YW1zBQAAAHF1ZXJ5BwAAAGVudHJpZXMEAAAAbmV4dAQAAABIb21lBgAAAGZpbmlzaAkAAABmb250LXNpemUDAAAAdGFwBAAA",
        "AGhvbWUBAAAALwYAAABvbkxpbmUUAAAAcHJlZmVyc1JlZHVjZWRNb3Rpb24IAAAAcGxhdGZvcm0PAAAAc3VwcG9ydHNIYXB0",
        "aWNzBgAAAGRldmljZQYAAAByZXBvcnQJAAAAc3VwcG9ydGVkBQAAAGJlZ2luBAAAAGJ1enoGAAAAb3BlbmVkBgAAAGNvbHVt",
        "bgQAAAB0ZXh0BgAAAEFjdGl2ZQYAAABTeXN0ZW0GAAAARmluaXNoHAAAADUBMEsCAQAAAAAAAPA/IDBGAAAAAC4DAAAALAQA",
        "AAAHAAAAABwDAAoBAD0AAAAAAxcAAAABzczMzMzM7D9OAQwAAAAANQIAAAAAAAA1AzYAAAAABDADFwAAAAHNzMzMzMzsP04B",
        "OwQwAQAAAAYEAAAAAgACAAMAAAAAAgA="
    ].joined()

    private static let keyframesAndButtonsV35Base64: String = [
        "UFJNUCMAAQAAAAAAAAABAAAAAAAAAAABDgAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAABwYAAAAAAAAAAAcG",
        "AAAAAAAAAAACBwYAAAAEAAAAAAcKAAAAAQAAAAAHCwAAAAAAAAAABwsAAAAAAAAAAAcLAAAAAwAAAAAOAAAAAwAAAAMAAAAA",
        "AAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAAAwAAAAYAAAABAAAAAAUAAAAHAAAABAAAAAAFAAAACAAAAAAAAAAACQAA",
        "AA8AAAAIAAAAAAkAAAAQAAAACAAAAAAJAAAAEQAAAAEAAAAACQAAABIAAAAIAAAAAAoAAAAVAAAACAAAAAANAAAABAAAAAAA",
        "AAAADQAAAAUAAAACAAAAAA0AAAAGAAAAAQAAAAAAAAAAAAAAAAAAAAABAAAAAgAAAAUAAAAAAAAAAgAAAAAAAQAAAAAAAAIA",
        "AAAWAAAACwAAAAAAAAABAAAABgAAAA8AAAAAAAEKAAAADAAAAAEAAAAAAAAAFQAAAAYAAAAAAAEBAAAAAAAAAAAAAAABAAAA",
        "CQAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAD/////",
        "AQAAAAAAAAAKAAAAAgYAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAsAAAACAAAABAAAAAAAAQAAAAAAAAAAAAAAAAQAAAAAAAAA",
        "AgAAAAAAAAAAAAAAAAADAAAAAAAAAAMAAAAAAAAAAAMAAAALAAAAAAAAAAMAAAAAAAAAAA4AAAAEAAAAAAAAAAMCAAAAAAAA",
        "ABIAAAALAAAAHQAAAJkBAAAAAAACAAAAAEjuAQAAAAACAAAAAwAAAACkAQEAAAAABQAAAAAAAAAAmQEABQAAAAIAAAAASO4B",
        "AAAAAAcAAAACAAAAAIYAAQAAAAAJAAAAAQAAAACHAAECAAAACgAAAAIAAAAAiQABAgAAAAwAAAAEAAAAABQAAQQAAAAQAAAA",
        "AAAAAAASAAEFAAAAEAAAAAEAAAAAkAABBAAAABEAAAACAAAAAJAAAQQAAAATAAAAAgAAAACcAgECAAAAFQAAAAAAAAAApAEB",
        "AAAAABUAAAAAAAAAAJkBABUAAAADAAAAAQEAAABI7gEAAAAAGAAAAAUAAAAAnAIBAAAAAB0AAAACAAAAAKQBAQAAAAAfAAAA",
        "AAAAAACZAQAfAAAAAgAAAABI7gEAAAAAIQAAAAIAAAAAhgABAAAAACMAAAABAAAAAIcAAQIAAAAkAAAAAgAAAACJAAECAAAA",
        "JgAAAAQAAAAAFAABBAAAACoAAAAAAAAAABIAAQUAAAAqAAAAAQAAAACQAAEEAAAAKwAAAAIAAAAAkAABBAAAAC0AAAACAAAA",
        "AJwCAQIAAAAvAAAAAAAAAACkAQEAAAAALwAAAAAAAAAALwAAAAQABRoAAADuAQcCAAAASO4CAQAAAEnuAgEAAABO7gICAAAA",
        "BAAFGwAAAO4BBwoAAABI7gIAAAAASe4CAQAAABkBAgAAAAAQAQcEAAAADAEFHAAAABcBCB0AAAASAQEAAIBBcgEBAACAv4YB",
        "AQAAAAAlAAQAAAD/IQECdGhndyABAQAAyEMhAQJ6c3BvIAEBAACAQQQABQoAAACBAAIIAAAA7gEHAwAAAEjuAgEAAABJ7gIB",
        "AAAAtu4CAQAAALruAwFO7gICAAAA1gMCAQAAANsDAiAAAAAEAAUbAAAA7gEHCgAAAEjuAgAAAABJ7gIBAAAAGQECAAAAABAB",
        "BwQAAAAMAQUeAAAAFwEIHQAAABIBAQAAgEFyAQEAAIC/hgEBAAAAACUABAAAAP8hAQJ0aGd3IAEBAADIQyEBAnpzcG8gAQEA",
        "AIBBBAAAAAAAAAABAAAABAAAABIBAgAAAAABAAAACAAAACABAgAAAAADAAAABAAAABIBAgAAAAADAAAACAAAACABAgAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAaAAAADwAAAAAAAAABAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAaAAAAHwAAAAAAAwAAABwAAwAAAAQAAAAcAAcAAAAEAAAAGQALAAAAAQAAABoADAAAAAEAAAAe",
        "AA0AAAAEAAAAHgARAAAABAAAABoAFQAAAAEAAABq6hYAAAADAAAAauoZAAAAAwAAAB8AHAAAAAMAAAAZAB8AAAABAAAAGgAg",
        "AAAAAQAAAB4AIQAAAAMAAAAfACQAAAADAAAANQAnAAAAAQAAADkAKAAAAAEAAAA/ACkAAAAAAAAAQQApAAAABQAAAD4ALgAA",
        "AAAAAABAAC4AAAAAAAAAPQAuAAAAAgAAAEEAMAAAAAUAAAA9ADUAAAACAAAAQQA3AAAABQAAAD0APAAAAAIAAAA+AAAAOQAC",
        "LAEAADgAAugDAAA3AAUfAAAAPwABAACAPkAAAc3MzD1BAAEAAIA+QgABAACAPz8AAQAAgD5AAAHNzMw9QQABAACAPkIAAQAA",
        "gD8zAAIAAAAANQACEgAAAEMAAgAAAABEAAICAAAARQAHAQAAAEYAAQAAAABDAAIsAQAARAACAgAAAEUABwIAAABGAAEAAIA/",
        "NQACAAAAAEMAAgAAAACX6gIeAAAAmOoBzcxMP0MAApYAAACX6gIUAAAAmOoBAAAAPzkAAgEAAAA4AALoAwAANwAFIAAAADMA",
        "AgAAAAA1AAISAAAAQwACAAAAAEQAAgAAAABGAAEAAIA/OQACAAAAADgAAugDAAA3AAUhAAAANwAFIgAAAIoABR8AAACXAAID",
        "AAAAmAACAAAAAJ4AAgAAAACgAAIAAAAAGQICAQAAAJUABwAAAAAkAQEAAIA/lwACBAAAAJgAAgwAAACeAAIAAAAAoAACZAAA",
        "ABkCAgEAAACVAAcKAAAAJAEBAACAP5cAAgUAAACYAAIMAAAAngACAAAAAKAAAmQAAAAZAgIBAAAAlQAHDgAAACQBAQAAgD8B",
        "AAAAAgEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAABDQAAAAAAAQAAAA0AAAAOAAAA",
        "AAAAAAAAAAAAAAAAAQAAAAAAAAAAAQAAAAABAAAAAAAAAAAAAAEAAAAAAAAAAAEAAAAAAAAAAgEAAAABAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAEAAAAAAAAAAQAAAAwAAAAHAAAAAgAAAAAAAAAAAAAAAAAAAQAAAAEBGQAAAAABAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAABAAAAAAAAAAAAAQAAABQAAAAKAAAAAQAAAQAAAAAAAAAAAAAAAAAAAAABAAAAEwAAAAkAAAABAQEAAAAAAAAAAAEA",
        "AAAGAAAAb3BlbmVkAAAAAAEAAAABAAAAAAAAAAAAIwAAAAAAAAAmAAAAY29tLmFjbWUuaGFwdGljcy5rZXlmcmFtZXNfYW5k",
        "X2J1dHRvbnMDAAAAbmF2AgAAAGlkBQAAAHJvdXRlBgAAAHBhcmFtcwUAAABxdWVyeQcAAABlbnRyaWVzBAAAAG5leHQEAAAA",
        "SG9tZQYAAABmaW5pc2gJAAAAZm9udC1zaXplAwAAAHRhcAQAAABob21lAQAAAC8GAAAAb25MaW5lFAAAAHByZWZlcnNSZWR1",
        "Y2VkTW90aW9uCAAAAHBsYXRmb3JtDwAAAHN1cHBvcnRzSGFwdGljcwYAAABkZXZpY2UGAAAAcmVwb3J0CQAAAHN1cHBvcnRl",
        "ZAUAAABiZWdpbgkAAABzZWxlY3Rpb24EAAAAYnV6egYAAABvcGVuZWQGAAAAY29sdW1uBAAAAHRleHQFAAAAUmVhZHkGAAAA",
        "U3lzdGVtBgAAAEZpbmlzaAcAAABtb3Rpb24wDAAAAG1vdGlvbjAucmVzdAwAAABtb3Rpb24uc3RpbGwJAAAAY2VsZWJyYXRl",
        "GwAAADUBMEsCAQAAAAAAAPA/IDBGAAAAAC4DAAAALAQAAAAHAAAAABwDAAoBAD0AAAAAAxcAAABOAAwAAAAANQIAAAAAAAA1",
        "AzYAAAAABDADGAAAAAHNzMzMzMzsP04BOwQwAQAAAAYEAAAAAgACAAMAAAAAAgA="
    ].joined()

    private static let keyframesAndButtonsV34Base64: String = [
        "UFJNUCIAAQAAAAAAAAABAAAAAAAAAAABDgAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAABwYAAAAAAAAAAAcG",
        "AAAAAAAAAAACBwYAAAAEAAAAAAcKAAAAAQAAAAAHCwAAAAAAAAAABwsAAAAAAAAAAAcLAAAAAwAAAAAOAAAAAwAAAAMAAAAA",
        "AAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAAAwAAAAYAAAABAAAAAAUAAAAHAAAABAAAAAAFAAAACAAAAAAAAAAACQAA",
        "AA8AAAAIAAAAAAkAAAAQAAAACAAAAAAJAAAAEQAAAAEAAAAACQAAABIAAAAIAAAAAAoAAAAVAAAACAAAAAANAAAABAAAAAAA",
        "AAAADQAAAAUAAAACAAAAAA0AAAAGAAAAAQAAAAAAAAAAAAAAAAAAAAABAAAAAgAAAAUAAAAAAAAAAgAAAAAAAQAAAAAAAAIA",
        "AAAWAAAACwAAAAAAAAABAAAABgAAAA8AAAAAAAEKAAAADAAAAAEAAAAAAAAAFQAAAAYAAAAAAAEBAAAAAAAAAAAAAAABAAAA",
        "CQAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAD/////",
        "AQAAAAAAAAAKAAAAAgYAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAsAAAACAAAABAAAAAAAAQAAAAAAAAAAAAAAAAQAAAAAAAAA",
        "AgAAAAAAAAAAAAAAAAADAAAAAAAAAAMAAAAAAAAAAAMAAAALAAAAAAAAAAMAAAAAAAAAAA4AAAAEAAAAAAAAAAMCAAAAAAAA",
        "ABIAAAALAAAAHQAAAJkBAAAAAAACAAAAAEjuAQAAAAACAAAAAwAAAACkAQEAAAAABQAAAAAAAAAAmQEABQAAAAIAAAAASO4B",
        "AAAAAAcAAAACAAAAAIYAAQAAAAAJAAAAAQAAAACHAAECAAAACgAAAAIAAAAAiQABAgAAAAwAAAAEAAAAABQAAQQAAAAQAAAA",
        "AAAAAAASAAEFAAAAEAAAAAEAAAAAkAABBAAAABEAAAACAAAAAJAAAQQAAAATAAAAAgAAAACcAgECAAAAFQAAAAAAAAAApAEB",
        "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",
        "AAAGAAAAb3BlbmVkAAAAAAEAAAABAAAAAAAAAAAAIwAAAAAAAAAmAAAAY29tLmFjbWUuaGFwdGljcy5rZXlmcmFtZXNfYW5k",
        "X2J1dHRvbnMDAAAAbmF2AgAAAGlkBQAAAHJvdXRlBgAAAHBhcmFtcwUAAABxdWVyeQcAAABlbnRyaWVzBAAAAG5leHQEAAAA",
        "SG9tZQYAAABmaW5pc2gJAAAAZm9udC1zaXplAwAAAHRhcAQAAABob21lAQAAAC8GAAAAb25MaW5lFAAAAHByZWZlcnNSZWR1",
        "Y2VkTW90aW9uCAAAAHBsYXRmb3JtDwAAAHN1cHBvcnRzSGFwdGljcwYAAABkZXZpY2UGAAAAcmVwb3J0CQAAAHN1cHBvcnRl",
        "ZAUAAABiZWdpbgkAAABzZWxlY3Rpb24EAAAAYnV6egYAAABvcGVuZWQGAAAAY29sdW1uBAAAAHRleHQFAAAAUmVhZHkGAAAA",
        "U3lzdGVtBgAAAEZpbmlzaAcAAABtb3Rpb24wDAAAAG1vdGlvbjAucmVzdAwAAABtb3Rpb24uc3RpbGwJAAAAY2VsZWJyYXRl",
        "GwAAADUBMEsCAQAAAAAAAPA/IDBGAAAAAC4DAAAALAQAAAAHAAAAABwDAAoBAD0AAAAAAxcAAABOAAwAAAAANQIAAAAAAAA1",
        "AzYAAAAABDADGAAAAAHNzMzMzMzsP04BOwQwAQAAAAYEAAAAAgACAAMAAAAAAgA="
    ].joined()

    private static let compiledManifestJSON: String = "{\"assets\":[],\"bundleId\":\"com.acme.haptics.immediate_finish\",\"capabilities\":{\"clientExterns\":[{\"kind\":\"send\",\"library\":null,\"name\":\"report\"}],\"entryEvents\":[{\"name\":\"opened\",\"params\":[]}],\"hasHaptics\":true,\"hasModel3d\":false,\"hasNativeShaders\":false,\"hasScripts\":false,\"libraries\":[\"nux/app\"],\"requiredClientResources\":[]},\"compiler\":{\"name\":\"nux\",\"shaderTargets\":[\"wgsl\",\"glsl\",\"metal\",\"spirv\"],\"version\":\"0.15.0\"},\"createdAt\":\"2026-12-20T08:00:10Z\",\"expiresAt\":null,\"minRuntime\":{\"engineApi\":4,\"planFormat\":35},\"mode\":\"standalone\",\"program\":{\"contentType\":\"application/octet-stream\",\"key\":\"plan.bin\",\"sha256\":\"9715a558c31529f68d2341887fe3e235ff3bce453bb4ab98e2cbcf9ec81368ea\",\"sizeBytes\":1655},\"schema\":\"nux.bundle.v2\",\"version\":1}"

    // MARK: - Cross-Platform Manifest & Public API Checks (iOS + macOS)

    func testCompiledManifestParsesHasHapticsCapabilityAndValidatesV34AndV35() throws {
        let manifest = try NuxBundleManifest.parse(from: Data(Self.compiledManifestJSON.utf8))
        XCTAssertEqual(manifest.capabilities?.hasHaptics, true)
        XCTAssertEqual(manifest.minRuntime?.planFormat, 35)
        XCTAssertNoThrow(try manifest.validatePolicy(expectedBundleId: "com.acme.haptics.immediate_finish", minimumVersion: 1))

        let v34Plan = try XCTUnwrap(Data(base64Encoded: Self.immediateFinishV34Base64))
        let v35Plan = try XCTUnwrap(Data(base64Encoded: Self.immediateFinishV35Base64))
        XCTAssertNoThrow(try NuxBundleManifest.validatePlanBinaryHeader(v34Plan))
        XCTAssertNoThrow(try NuxBundleManifest.validatePlanBinaryHeader(v35Plan))

        let v34ManifestBytes = try NuxTestFixtures.makeManifestBytes(
            bundleId: "com.acme.haptics.v34",
            version: 1,
            planFormat: 34,
            planBytes: v34Plan
        )
        let v34Manifest = try NuxBundleManifest.parse(from: v34ManifestBytes)
        XCTAssertNoThrow(try v34Manifest.validatePolicy(expectedBundleId: "com.acme.haptics.v34", minimumVersion: 1))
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
    func testStandaloneSessionAdmitsV34AndV35SupportsHapticsPreStartAndPreservesBuzzOnExit() async throws {
        for (format, b64) in [(34, Self.immediateFinishV34Base64), (35, Self.immediateFinishV35Base64)] {
            for expectedSupported in [true, false] {
                let loaded = try await loadSignedArchiveBundle(
                    planBase64: b64,
                    bundleId: "com.acme.haptics.immediate_finish",
                    planFormat: format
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

                try await waitUntil("v\(format) immediate_finish reaches exited outcome") {
                    !outcomes.value.isEmpty
                }
                // Immediately calling close() after .exited must await the committed `.finished`
                // close task rather than racing a `.cancelled` teardown that kills `"buzz"`.
                await session.close()

                XCTAssertEqual(
                    reported.value,
                    [expectedSupported],
                    "Pre-start device.supportsHaptics must match \(expectedSupported) for PRMP v\(format)"
                )
                XCTAssertEqual(outcomes.value, [.exited])
                XCTAssertEqual(adapter.playedPresets.count, 1)
                XCTAssertEqual(adapter.playedPresets.first?.preset, .buzz)
                XCTAssertEqual(adapter.playedPresets.first?.intensity ?? 0, 0.9, accuracy: 0.001)
                XCTAssertEqual(
                    adapter.stopCount,
                    0,
                    "Normal .exited completion + immediate close() must preserve SessionActionOwner buzz (v\(format))"
                )
            }
        }
    }

    @MainActor
    func testStandaloneSessionDismissCancelsActiveBuzzImmediately() async throws {
        let loaded = try await loadSignedArchiveBundle(
            planBase64: Self.openBuzzV35Base64,
            bundleId: "com.acme.haptics.open_buzz",
            planFormat: 35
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
            planBase64: Self.immediateFinishV35Base64,
            bundleId: "com.acme.haptics.immediate_finish",
            planFormat: 35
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
        for (format, b64) in [(34, Self.keyframesAndButtonsV34Base64), (35, Self.keyframesAndButtonsV35Base64)] {
            let loaded = try await loadSignedArchiveBundle(
                planBase64: b64,
                bundleId: "com.acme.haptics.keyframes_and_buttons",
                planFormat: format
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

            try await waitUntil("v\(format) keyframes haptic track emits selection preset and pulses", timeout: 6.0) {
                adapter.playedPresets.contains(where: { $0.preset == .selection })
                    && !adapter.playedPulses.isEmpty
            }

            let allPulses = adapter.playedPulses.flatMap { $0 }
            XCTAssertTrue(
                allPulses.contains(where: { $0.durationMs == 30 && abs($0.intensity - 0.8) < 0.01 }),
                "Expected 30ms@0.8 pulse from keyframes celebrate haptic track (v\(format)), got \(allPulses)"
            )

            await vc.dismissExperience()
            window.isHidden = true
            window.rootViewController = nil
        }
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
