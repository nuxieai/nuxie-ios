#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
import Foundation
import XCTest
@testable import NuxEngine
#if os(iOS) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Metal
import QuartzCore
@testable import NuxMachine
#endif

/// Cross-platform (iOS Simulator + macOS) tests for `NuxieNativeRuntime.openEmptySurface`
/// component artboard materialization, validation, and failure cleanup.
final class PrimerComponentArtboardsEngineTests: XCTestCase {
    func test_openEmptySurface_registers_empty_component_artboards_and_avoids_template_collision() async throws {
        let runtime = try await NuxieNativeRuntime.openEmptySurface(
            width: 390,
            height: 844,
            assets: [],
            componentArtboards: [
                .init(name: "nux:component:0", width: 80, height: 40, commands: Data()),
                .init(name: "nux:component:template", width: 64, height: 32, commands: Data()),
            ],
            pixelWidth: 390,
            pixelHeight: 844,
            sharedRenderer: nil
        )
        defer {
            let target = runtime
            Task { try? await target.close() }
        }

        let artboards = try await runtime.artboards()
        let names = artboards.map(\.name)
        XCTAssertTrue(names.contains("nux:component:0"), "Expected nux:component:0 in \(names)")
        XCTAssertTrue(names.contains("nux:component:template"), "Expected caller artboard in \(names)")
        XCTAssertTrue(names.contains("nux:component:template_"), "Expected disambiguated template in \(names)")
        try await runtime.close()
    }

    func test_openEmptySurface_rejects_invalid_component_artboard_descriptors_and_malformed_nxcb() async {
        do {
            let runtime = try await NuxieNativeRuntime.openEmptySurface(
                width: 390,
                height: 844,
                assets: [],
                componentArtboards: [
                    .init(name: "", width: 80, height: 40, commands: Data()),
                ],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: nil
            )
            try? await runtime.close()
            XCTFail("Expected empty component artboard name to fail")
        } catch NuxieNativeRuntimeError.invalidNativeValue {
            // Expected
        } catch {
            XCTFail("Unexpected error for empty name: \(error)")
        }

        for badSize in [(Float(0), Float(40)), (Float(80), Float(-1)), (Float.nan, Float(40)), (Float(80), Float.infinity)] {
            do {
                let runtime = try await NuxieNativeRuntime.openEmptySurface(
                    width: 390,
                    height: 844,
                    assets: [],
                    componentArtboards: [
                        .init(name: "nux:component:0", width: badSize.0, height: badSize.1, commands: Data()),
                    ],
                    pixelWidth: 390,
                    pixelHeight: 844,
                    sharedRenderer: nil
                )
                try? await runtime.close()
                XCTFail("Expected invalid size \(badSize) to fail")
            } catch NuxieNativeRuntimeError.invalidNativeValue {
                // Expected
            } catch {
                XCTFail("Unexpected error for size \(badSize): \(error)")
            }
        }

        // Malformed NXCB command bytes must fail cleanly with a refusal diagnostic
        // and tear down temporary handles without leaking.
        do {
            let runtime = try await NuxieNativeRuntime.openEmptySurface(
                width: 390,
                height: 844,
                assets: [],
                componentArtboards: [
                    .init(name: "nux:component:0", width: 80, height: 40, commands: Data([0xDE, 0xAD, 0xBE, 0xEF])),
                ],
                pixelWidth: 390,
                pixelHeight: 844,
                sharedRenderer: nil
            )
            try? await runtime.close()
            XCTFail("Expected malformed NXCB bytes to be refused")
        } catch NuxieNativeRuntimeError.callFailed(let diagnostic) {
            XCTAssertEqual(diagnostic.code, "component_artboard_commands_refused")
            XCTAssertFalse(diagnostic.message.isEmpty)
        } catch {
            XCTFail("Expected callFailed for malformed NXCB, got \(error)")
        }
    }
}

#if os(iOS) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
/// End-to-end iOS Simulator Metal tests proving `NuxMachineSession.sceneComponentArtboards`
/// and `NuxMachineEdge` materialize referenced `Input<Component>` artboards (`"nux:component:<id>"`)
/// in topological order on empty `NuxFile` surfaces and render nested `<canvas>` component visuals.
final class PrimerComponentArtboardsTests: XCTestCase {
    private struct SyncMemoryByteSource: NuxMachineByteSource {
        let files: [String: Data]

        func bytes(for path: String) async throws -> Data {
            guard let data = files[path] else {
                throw NuxMachineByteSourceFault.noFile(path)
            }
            return data
        }

        func cachedBytesSync(for path: String, maxBytes: Int) -> Data? {
            guard let data = files[path], data.count <= maxBytes else { return nil }
            return data
        }
    }

    private struct MemoryByteSource: NuxMachineByteSource {
        let files: [String: Data]

        func bytes(for path: String) async throws -> Data {
            guard let data = files[path] else {
                throw NuxMachineByteSourceFault.noFile(path)
            }
            return data
        }
    }

    private struct NoopStore: NuxMachineStore {
        func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error> {
            Task { throw NuxMachineStoreFault.unknownExtern(call.externName) }
        }
    }

    private actor Gate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func open() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.resume()
            }
        }

        func wait() async {
            if opened { return }
            await withCheckedContinuation { continuation in
                if opened {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }
        }
    }

    private enum Fixtures {
        static let nestedPlanBase64 = """
        UFJNUCQAAQAAAAAAAAABAAAAAAAAAAABCAAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAABwYAAAAAAAAAAAcG
        AAAAAwAAAAAJAAAAAwAAAAMAAAAAAAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAAAwAAAAYAAAABAAAAAAUAAAAHAAAA
        BAAAAAAFAAAACAAAAAAAAAAABwAAAAQAAAAAAAAAAAcAAAAFAAAAAgAAAAAHAAAABgAAAAEAAAAAAAAAAAAAAAAAAAAAAQAA
        AAIAAAAFAAAAAAAAAAIAAAAAAAEAAAAAAAABAAAADgAAAAYAAAAAAAAAAQAAAAIAAAAGAAAAAAABAQAAAAAAAAAAAAAAAwAA
        AAkAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAAAAAAA////
        /wEBAUgd4f9IHeH/CgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AwAAAAAAAAD/////AQEB62Ml/+tjJf8LAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAACAAAAAAAAAP////8BAQEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFAAAAAAAAAAIA
        AAAAAAAAAAAAAAAABQAAAAEAAAACAAAAAAAAAAAABQAAAAUAAAABAAAAAwEAAAAAAAAACgAAAAUAAAACAAAAAgAAAAAAAAAA
        AA8AAAADAAAAAgAAAAMDAAAAAAAAABIAAAAFAAAAFwAAAJkBAAAAAAACAAAAAQEAAABI7gEAAAAAAgAAAAkAAAAAFAABAAAA
        AAsAAAAAAAAAABIAAQIAAAALAAAAAQAAAACkAQEAAAAADAAAAAAAAAAAmQEADAAAAAIAAAABAQAAAEjuAQAAAAAOAAAACQAA
        AAAUAAEAAAAAFwAAAAAAAAAAEgABAgAAABcAAAABAAAAAKQBAQAAAAAYAAAAAAAAAACZAQAYAAAAAgAAAAECAAAASO4BAAAA
        ABoAAAAKAAAAAFsCAQAAAAAkAAAAAgAAAABtAgECAAAAJgAAAAIAAAAApAEBAAAAACgAAAAAAAAAAJkBACgAAAACAAAAAEju
        AQAAAAAqAAAACQAAAACkAQEAAAAAMwAAAAAAAAAAmQEAMwAAAAIAAAABAQAAAEjuAQAAAAA1AAAACgAAAABbAgEAAAAAPwAA
        AAIAAAAAbQIBAgAAAEEAAAACAAAAAKQBAQAAAABDAAAAAAAAAABDAAAABAAFEAAAAO4BBwQAAABI7gIBAAAASe4CAQAAAE7u
        AgIAAABd7gIBAAAAXu4BAACgQl/uAQAAAABg7gIBAAAAYe4BAAAgQmLuAQAAAAAlAARIHeH/BAAFEAAAAO4BBwQAAABI7gIB
        AAAASe4CAQAAAE7uAgIAAABd7gIBAAAAXu4BAABIQ1/uAQAAAABg7gIBAAAAYe4BAADwQmLuAQAAAAAlAATrYyX/BAAFEQAA
        AO4BBwQAAABI7gIAAAAASe4CAQAAAEvuAgEAAABM7gIBAAAAXe4CAQAAAF7uAQAAoEJf7gEAAAAAYO4CAQAAAGHuAQAAIEJi
        7gEAAAAABAAFEQAAAFADCBIAAAAEAAUTAAAAbAMIFAAAAAQABRUAAADuAQcCAAAASO4CAQAAAEnuAgEAAABO7gICAAAAXe4C
        AQAAAF7uAQAAcENf7gEAAAAAYO4CAQAAAGHuAQAAIENi7gEAAAAABAAFFgAAAO4BBwQAAABI7gIAAAAASe4CAQAAAEvuAgEA
        AABM7gIBAAAAXe4CAQAAAF7uAQAAcENf7gEAAAAAYO4CAQAAAGHuAQAAIENi7gEAAAAABAAFFgAAAFADCBcAAAAEAAUYAAAA
        bAMIGQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAABBwAAAAAAAQAAAAwAAAANAAAAAAAAAAAAAAAC
        AAAAAQAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAABAQ8AAAAA
        AQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAcA
        AABzdGFydGVkAAAAAAIAAAAFGQAAAHNjcmlwdHMvYmFkZ2VfaG9sZGVyLmx1YXUFEgAAAHNjcmlwdHMvc3RhZ2UubHVhdQAA
        AAAAAAAAGgAAAAAAAAAQAAAAY29tcC1uZXN0ZWQtdGVzdAMAAABuYXYCAAAAaWQFAAAAcm91dGUGAAAAcGFyYW1zBQAAAHF1
        ZXJ5BwAAAGVudHJpZXMEAAAAbmV4dAUAAABCYWRnZQQAAABDYXJkBAAAAEhvbWUEAAAAaG9tZQEAAAAvBQAAAGJlZ2luBwAA
        AHN0YXJ0ZWQDAAAAYm94BQAAAGlubmVyGQAAAHNjcmlwdHMvYmFkZ2VfaG9sZGVyLmx1YXUFAAAAYmFkZ2UPAAAAbnV4OmNv
        bXBvbmVudDowBgAAAGNvbHVtbgUAAABzdGFnZRIAAABzY3JpcHRzL3N0YWdlLmx1YXUEAAAAY2FyZA8AAABudXg6Y29tcG9u
        ZW50OjEIAAAANQEwDAAAAAA1AgAAAAAAADUDNgAAAAAEMAAAAAA=
        """
        static let nestedStageScriptBase64 = """
        AAcDBQRpbnN0BGNhcmQIaW5zdGFuY2UHYWR2YW5jZQRkcmF3AAMFAgAAAAAgDwIAqgAAAABNAgwAAAAAgA8CAHsBAAAATQII
        AAAAAAAPAgB7AQAAABQCAhQCAAAAFQICAhACAKoAAAAADwIAqgAAAABNAg0AAAAAAA8CAKoAAAAABAQAABQCAtIDAAAAFQID
        AQ8CAKoAAAAABgQBABQCArQEAAAAFQIDARYAAQAFAwEDAgMDAwQDBQAIBQEYAAAAAAAAAAABAAAAAAAAAgAAAAEAAAAAAAEA
        AAAAAAIJAAAAAAIAAQAAAAU2AAEACQEAABABALQAAAAAFgACAAIDBQUBAAARAAEYAAEAAAASAAAAAAIAAAECAAVBAAAAQAAA
        AEABAQBGAAAAFgECAAIGAAYBAgABAQABGAAHCQAAAQAAAAAC
        """
        static let nestedBadgeHolderScriptBase64 = """
        AAcDBQRpbnN0BWJhZGdlCGluc3RhbmNlB2FkdmFuY2UEZHJhdwADBQIAAAAAIA8CAKoAAAAATQIMAAAAAIAPAgCgAQAAAE0C
        CAAAAAAADwIAoAEAAAAUAgIUAgAAABUCAgIQAgCqAAAAAA8CAKoAAAAATQINAAAAAAAPAgCqAAAAAAQEAAAUAgLSAwAAABUC
        AwEPAgCqAAAAAAYEAQAUAgK0BAAAABUCAwEWAAEABQMBAwIDAwMEAwUACAUBGAAAAAAAAAAAAQAAAAAAAAIAAAABAAAAAAAB
        AAAAAAACCQAAAAACAAEAAAAFNgABAAkBAAAQAQC0AAAAABYAAgACAwUFAQAAEQABGAABAAAAEgAAAAACAAABAgAFQQAAAEAA
        AABAAQEARgAAABYBAgACBgAGAQIAAQEAARgABwkAAAEAAAAAAg==
        """

        static let multiPlanBase64 = """
        UFJNUCQAAQAAAAAAAAABAAAAAAAAAAABCQAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAABwYAAAAAAAAAAAcG
        AAAAAAAAAAAHBgAAAAMAAAAACQAAAAMAAAADAAAAAAAAAAADAAAABAAAAAAAAAAAAwAAAAUAAAACAAAAAAMAAAAGAAAAAQAA
        AAAFAAAABwAAAAQAAAAABQAAAAgAAAAAAAAAAAgAAAAEAAAAAAAAAAAIAAAABQAAAAIAAAAACAAAAAYAAAABAAAAAAAAAAAA
        AAAAAAAAAAEAAAACAAAABQAAAAAAAAACAAAAAAABAAAAAAAAAgAAABAAAAAGAAAAAAAAAAEAAAACAAAABgAAAAAAAREAAAAH
        AAAAAQAAAAEAAAAIAAAABgAAAAAAAQIAAAAAAAAAAAAAAAEAAAAAAAAAAwAAAAkAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAA/////wEBAQue9f8LnvX/CgAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAwAAAAAAAAD/////AQEB62Ml/+tjJf8LAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAAAAAAAP////8BAQEA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFAAAAAAAAAAIAAAAAAAAAAAAAAAAABQAAAAEAAAACAAAAAAAA
        AAAABQAAAAUAAAABAAAAAwEAAAAAAAAACgAAAAQAAAACAAAAAgAAAAAAAAAAAA4AAAADAAAAAgAAAAMDAAAAAAAAABEAAAAF
        AAAAFgAAAJkBAAAAAAACAAAAAEjuAQAAAAACAAAACQAAAAAUAAEAAAAACwAAAAAAAAAAEgABAgAAAAsAAAABAAAAAKQBAQAA
        AAAMAAAAAAAAAACZAQAMAAAAAgAAAAEBAAAASO4BAAAAAA4AAAAJAAAAABQAAQAAAAAXAAAAAAAAAAASAAECAAAAFwAAAAEA
        AAAApAEBAAAAABgAAAAAAAAAAJkBABgAAAACAAAAAQIAAABI7gEAAAAAGgAAAAoAAAAAWwIBAAAAACQAAAACAAAAAKQBAQAA
        AAAmAAAAAAAAAACZAQAmAAAAAgAAAABI7gEAAAAAKAAAAAkAAAAApAEBAAAAADEAAAAAAAAAAJkBADEAAAACAAAAAQEAAABI
        7gEAAAAAMwAAAAoAAAAAWwIBAAAAAD0AAAACAAAAAG0CAQIAAAA/AAAAAgAAAACkAQEAAAAAQQAAAAAAAAAAQQAAAAQABRQA
        AADuAQcEAAAASO4CAQAAAEnuAgEAAABO7gICAAAAXe4CAQAAAF7uAQAAcENf7gEAAAAAYO4CAQAAAGHuAQAAIENi7gEAAAAA
        JQAEC571/wQABRQAAADuAQcEAAAASO4CAQAAAEnuAgEAAABO7gICAAAAXe4CAQAAAF7uAQAASENf7gEAAAAAYO4CAQAAAGHu
        AQAA8EJi7gEAAAAAJQAE62Ml/wQABRUAAADuAQcDAAAASO4CAAAAAEnuAgEAAABL7gIBAAAATO4CAQAAAF3uAgEAAABe7gEA
        AKBCX+4BAAAAAGDuAgEAAABh7gEAACBCYu4BAAAAAAQABRUAAABQAwgWAAAABAAFFwAAAO4BBwIAAABI7gIBAAAASe4CAQAA
        AE7uAgIAAABd7gIBAAAAXu4BAABwQ1/uAQAAAABg7gIBAAAAYe4BAAAgQ2LuAQAAAAAEAAUYAAAA7gEHBAAAAEjuAgAAAABJ
        7gIBAAAAS+4CAQAAAEzuAgEAAABd7gIBAAAAXu4BAABwQ1/uAQAAAABg7gIBAAAAYe4BAAAgQ2LuAQAAAAAEAAUYAAAAUAMI
        GQAAAAQABRoAAABsAwgbAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAEIAAAAAAACAAAADAAAAA0A
        AAAAAAAAAAAAAAAAAAABAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQ4AAAAPAAAAAAAAAAAAAAACAAAAAQAAAAAAAAAAAQAA
        AAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAABARIAAAAAAQAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAQEBEwAAAAABAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAACAAAABwAAAHN0YXJ0ZWQAAAAACQAAAGdvX3NlY29uZAAAAAACAAAABRkAAABzY3JpcHRzL3NlY29uZF9p
        bm5lci5sdWF1BRkAAABzY3JpcHRzL3NlY29uZF9zdGFnZS5sdWF1AAAAAAAAAAAcAAAAAAAAAA8AAABjb21wLW11bHRpLXRl
        c3QDAAAAbmF2AgAAAGlkBQAAAHJvdXRlBgAAAHBhcmFtcwUAAABxdWVyeQcAAABlbnRyaWVzBAAAAG5leHQFAAAARmlyc3QK
        AAAAU2Vjb25kQ2FyZAYAAABTZWNvbmQFAAAAZmlyc3QBAAAALwYAAABzZWNvbmQHAAAAL3NlY29uZAUAAABiZWdpbgsAAABv
        cGVuX3NlY29uZAcAAABzdGFydGVkCQAAAGdvX3NlY29uZAMAAABib3gFAAAAaW5uZXIZAAAAc2NyaXB0cy9zZWNvbmRfaW5u
        ZXIubHVhdQYAAABjb2x1bW4FAAAAc3RhZ2UZAAAAc2NyaXB0cy9zZWNvbmRfc3RhZ2UubHVhdQQAAABjYXJkDwAAAG51eDpj
        b21wb25lbnQ6MQ4AAAA1ATAMAAAAADUCAAAAAAAANQM2AAAAAAQwDAAAAAA1AgEAAAAAADUDNgAAAAAEMAAAAAA=
        """
        static let multiSecondStageScriptBase64 = """
        AAcDBQRpbnN0BGNhcmQIaW5zdGFuY2UHYWR2YW5jZQRkcmF3AAMFAgAAAAAgDwIAqgAAAABNAgwAAAAAgA8CAHsBAAAATQII
        AAAAAAAPAgB7AQAAABQCAhQCAAAAFQICAhACAKoAAAAADwIAqgAAAABNAg0AAAAAAA8CAKoAAAAABAQAABQCAtIDAAAAFQID
        AQ8CAKoAAAAABgQBABQCArQEAAAAFQIDARYAAQAFAwEDAgMDAwQDBQAIBQEYAAAAAAAAAAABAAAAAAAAAgAAAAEAAAAAAAEA
        AAAAAAIJAAAAAAIAAQAAAAU2AAEACQEAABABALQAAAAAFgACAAIDBQUBAAARAAEYAAEAAAASAAAAAAIAAAECAAVBAAAAQAAA
        AEABAQBGAAAAFgECAAIGAAYBAgABAQABGAAHCQAAAQAAAAAC
        """
        static let multiSecondInnerScriptBase64 = """
        AAcDEwRQYXRoA25ldwRwYXRoBlZlY3RvcgJ4eQZtb3ZlVG8GbGluZVRvBWNsb3NlBVBhaW50BHdpdGgFc3R5bGUEZmlsbAVj
        b2xvcgVDb2xvcgNyZ2IFcGFpbnQEaW5pdAhkcmF3UGF0aARkcmF3AAQHAQAAAABKDAECAAAEAIAVAQECEAEAYQMAAAAPAQBh
        AwAAAAQEAABLNgQEBAAAAAUFBAAMAwcAABhQgBUDAwAUAQEXCAAAABUBAAEPAQBhAwAAAAQEUABLNgQEBAAAAAUFBAAMAwcA
        ABhQgBUDAwAUAQFZCQAAABUBAAEPAQBhAwAAAAQEUABLNgQECgAAAAUFCgAMAwcAABhQgBUDAwAUAQFZCQAAABUBAAEPAQBh
        AwAAAAQEAABLNgQECgAAAAUFCgAMAwcAABhQgBUDAwAUAQFZCQAAABUBAAEPAQBhAwAAABQBAYMLAAAAFQECAQwBDgAANMCA
        NgISAAwDFQAAUDCBBAQQAAQFuQAEBoEAFQMEAhADAkQRAAAAFQECAhABADEWAAAAAwEBABYBAgAXAwEDAgQABACAAwMCAAAA
        AAAAAAADBAMFBAAYUIADBgMHAgAAAAAAAERAAwgDCQMKBAA0wIADCwMMAw0IAg8QAAAAEf////8DDgMPBABQMIEDEAAGEQEY
        AAAAAAABAAAAAAAAAAAAAAABAAAAAAAAAAAAAAABAAAAAAAAAAAAAAABAAAAAAAAAAAAAAABAAAAAAEAAAAAAAAAAAAAAAAA
        AQAHAAAAAAYCAAAAAAgPBABhAAAAAA8FADEBAAAAFAIBxwIAAAAVAgQBFgABAAMDAwMQAxIAEBMBGAAAAAAAAAABEQAAAAAC
        AAIAAAAINgACAAkBAAAQAQATAAAAAAkBAQAQAQC0AQAAABYAAgADAxEDEwUCAAEAEwABGAABAAABAAAAFAAAAAADAAABAgAH
        QQAAAEAAAABAAQEAQAICAEYAAABGAAEAFgICAAMGAAYBBgIDAAECAQABGAAFCgMAAAABAAAAAAM=
        """

        static let fallbackPlanBase64 = """
        UFJNUCQAAQAAAAAAAAABAAAAAAAAAAABCAAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAABwYAAAAAAAAAAAcG
        AAAAAwAAAAAJAAAAAwAAAAMAAAAAAAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAAAwAAAAYAAAABAAAAAAUAAAAHAAAA
        BAAAAAAFAAAACAAAAAAAAAAABwAAAAQAAAAAAAAAAAcAAAAFAAAAAgAAAAAHAAAABgAAAAEAAAAAAAAAAAAAAAAAAAAAAQAA
        AAIAAAAFAAAAAAAAAAIAAAAAAAEAAAAAAAABAAAADwAAAAYAAAAAAAAAAQAAAAgAAAAGAAAAAAABAQAAAAAAAAAAAAAAAgAA
        AAkAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAAAAAAA////
        /wEBAYG5EP+BuRD/DAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AgAAAAAAAAD/////AQEBAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAAAAAAAAEAAAAKAAAAAgAAAAQAAAAAAAEAAAAAAQAAAAsA
        AAAGAAAAAgAAAAAAAQAAAAAAAAAAAAAAAAMAAAAAAAAAAgAAAAAAAAAAAAAAAAAFAAAAAQAAAAIAAAAAAAAAAAAFAAAAAwAA
        AAEAAAADAQAAAAAAAAAIAAAABQAAAA0AAACZAQAAAAAAAgAAAAEBAAAASO4BAAAAAAIAAAAJAAAAABQAAQAAAAALAAAAAAAA
        AAASAAECAAAACwAAAAEAAAAApAEBAAAAAAwAAAAAAAAAAJkBAAwAAAACAAAAAEjuAQAAAAAOAAAACQAAAACkAQEAAAAAFwAA
        AAAAAAAAmQEAFwAAAAIAAAABAQAAAEjuAQAAAAAZAAAACgAAAABbAgEAAAAAIwAAAAIAAAAAbQIBAgAAACUAAAACAAAAAKQB
        AQAAAAAnAAAAAAAAAAAnAAAABAAFEQAAAO4BBwQAAABI7gIBAAAASe4CAQAAAE7uAgIAAABd7gIAAAAAXu4BAAAAAF/uAQAA
        AABg7gIAAAAAYe4BAAAAAGLuAQAAAAAlAASBuRD/BAAFEgAAAO4BBwIAAABI7gIBAAAASe4CAQAAAE7uAgIAAABd7gIBAAAA
        Xu4BAACWQ1/uAQAAAABg7gIBAAAAYe4BAABIQ2LuAQAAAAAEAAUTAAAA7gEHBAAAAEjuAgAAAABJ7gIBAAAAS+4CAQAAAEzu
        AgEAAABd7gIBAAAAXu4BAACWQ1/uAQAAAABg7gIBAAAAYe4BAABIQ2LuAQAAAAAEAAUTAAAAUAMIFAAAAAQABRUAAABsAwgW
        AAAABgAAAAAAAAAAAAAAAQAAAF3uEgAAAAAAAAAAAQAAAF7uGAABAAAAAAAAAAABAAAAX+4ZAAEBAAAAAAAAAAEAAABg7hIB
        AAAAAAAAAAEAAABh7hgAAQEAAAAAAAAAAQAAAGLuGQABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAQcAAAAA
        AAEAAAANAAAADgAAAAAAAAAAAAAAAQAAAAEAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAABAAAAAQEQAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAEAAAAHAAAAc3RhcnRlZAAAAAABAAAABRIAAABzY3JpcHRzL3N0YWdlLmx1YXUAAAAAAAAAABcA
        AAAAAAAAEgAAAGNvbXAtZmFsbGJhY2stdGVzdAMAAABuYXYCAAAAaWQFAAAAcm91dGUGAAAAcGFyYW1zBQAAAHF1ZXJ5BwAA
        AGVudHJpZXMEAAAAbmV4dAgAAABGbGV4Q2FyZAUAAAB3aWR0aAYAAABoZWlnaHQEAAAASG9tZQQAAABob21lAQAAAC8FAAAA
        YmVnaW4HAAAAc3RhcnRlZAMAAABib3gGAAAAY29sdW1uBQAAAHN0YWdlEgAAAHNjcmlwdHMvc3RhZ2UubHVhdQQAAABjYXJk
        DwAAAG51eDpjb21wb25lbnQ6MA4AAAA1ATBLBwEAAAAAAABEQB8wSwgwDAAAAAA1AgAAAAAAADUDNgAAAAAEMAAAAAA=
        """
        static let fallbackStageScriptBase64 = """
        AAcDBQRpbnN0BGNhcmQIaW5zdGFuY2UHYWR2YW5jZQRkcmF3AAMFAgAAAAAgDwIAqgAAAABNAgwAAAAAgA8CAHsBAAAATQII
        AAAAAAAPAgB7AQAAABQCAhQCAAAAFQICAhACAKoAAAAADwIAqgAAAABNAg0AAAAAAA8CAKoAAAAABAQAABQCAtIDAAAAFQID
        AQ8CAKoAAAAABgQBABQCArQEAAAAFQIDARYAAQAFAwEDAgMDAwQDBQAIBQEYAAAAAAAAAAABAAAAAAAAAgAAAAEAAAAAAAEA
        AAAAAAIJAAAAAAIAAQAAAAU2AAEACQEAABABALQAAAAAFgACAAIDBQUBAAARAAEYAAEAAAASAAAAAAIAAAECAAVBAAAAQAAA
        AEABAQBGAAAAFgECAAIGAAYBAgABAQABGAAHCQAAAQAAAAAC
        """

        static let emptyPlanBase64 = """
        UFJNUCQAAQAAAAAAAAABAAAAAAAAAAABCQAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAAAgcGAAAAAAAAAAAH
        BgAAAAMAAAAACQAAAAMAAAADAAAAAAAAAAADAAAABAAAAAAAAAAAAwAAAAUAAAACAAAAAAMAAAAGAAAAAQAAAAAFAAAABwAA
        AAQAAAAABQAAAAgAAAAAAAAAAAgAAAAEAAAAAAAAAAAIAAAABQAAAAIAAAAACAAAAAYAAAABAAAAAAAAAAAAAAAAAAAAAAEA
        AAACAAAABQAAAAAAAAACAAAAAAABAAAAAAAAAQAAAA4AAAAHAAAAAAAAAAEAAAAGAAAABgAAAAAAAQEAAAAAAAAAAAAAAAIA
        AAAJAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAACAAAAAAAAAP//
        //8BAQEAAAAAAAAAAAsAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAIAAAAAAAAA/////wEBAQAAAAAAAAAAAAAAAAEAAAAAAAAACgAAAAYAAAACAAAAAgAAAAAAAAAAAAAAAAABAAAAAAAAAAEB
        BAAAAAIAAAAAAAAAAAAAAAEAAAAAAQAAAAEAAAAAAAEAAAAAAAAAAgEBAAAAAAAAAAAAAAAAAAAAAAMAAAAAAAAAAQAAAAAA
        AAAABQAAAAEAAAACAAAAAAAAAAAABQAAAAMAAAABAAAAAwEAAAAAAAAACAAAAAUAAAANAAAAmQEAAAAAAAIAAAABAQAAAEju
        AQAAAAACAAAACQAAAAAUAAEAAAAACwAAAAAAAAAAEgABAgAAAAsAAAABAAAAAKQBAQAAAAAMAAAAAAAAAACZAQAMAAAAAgAA
        AABI7gEAAAAADgAAAAkAAAAApAEBAAAAABcAAAAAAAAAAJkBABcAAAACAAAAAQEAAABI7gEAAAAAGQAAAAoAAAAAWwIBAAAA
        ACMAAAACAAAAAG0CAQIAAAAlAAAAAgAAAACkAQEAAAAAJwAAAAAAAAAAJwAAAAQABRAAAADuAQcEAAAASO4CAQAAAEnuAgEA
        AABO7gICAAAAXe4CAQAAAF7uAQAAIEJf7gEAAAAAYO4CAQAAAGHuAQAAIEJi7gEAAAAAJQAE62Ml/wQABREAAADuAQcCAAAA
        SO4CAQAAAEnuAgEAAABO7gICAAAAXe4CAQAAAF7uAQAA8EJf7gEAAAAAYO4CAQAAAGHuAQAAoEJi7gEAAAAABAAFEgAAAO4B
        BwQAAABI7gIAAAAASe4CAQAAAEvuAgEAAABM7gIBAAAAXe4CAQAAAF7uAQAA8EJf7gEAAAAAYO4CAQAAAGHuAQAAoEJi7gEA
        AAAABAAFEgAAAFADCBMAAAAEAAUUAAAAbAMIFQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAABCAAA
        AAAAAQAAAAwAAAANAAAAAAAAAAAAAAABAAAAAQAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAEAAAABAQ8AAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAQAAAAcAAABzdGFydGVkAAAAAAEAAAAFEgAAAHNjcmlwdHMvcHJvYmUubHVhdQAAAAAAAAAA
        FgAAAAAAAAAPAAAAY29tcC1lbXB0eS10ZXN0AwAAAG5hdgIAAABpZAUAAAByb3V0ZQYAAABwYXJhbXMFAAAAcXVlcnkHAAAA
        ZW50cmllcwQAAABuZXh0CQAAAEVtcHR5Q29tcAQAAABzaG93BAAAAEhvbWUEAAAAaG9tZQEAAAAvBQAAAGJlZ2luBwAAAHN0
        YXJ0ZWQDAAAAYm94BgAAAGNvbHVtbgUAAABwcm9iZRIAAABzY3JpcHRzL3Byb2JlLmx1YXUJAAAAZW1wdHlDb21wDwAAAG51
        eDpjb21wb25lbnQ6MAwAAAA1ATACADAYAAAwDAAAAAA1AgAAAAAAADUDNgAAAAAEMAAAAAA=
        """
        static let emptyProbeScriptBase64 = """
        AAcDFwRQYXRoA25ldwRwYXRoBlZlY3RvcgJ4eQZtb3ZlVG8GbGluZVRvBWNsb3NlBVBhaW50BHdpdGgFc3R5bGUEZmlsbAVj
        b2xvcgVDb2xvcgNyZ2IFZ3JlZW4DcmVkBGluaXQJZW1wdHlDb21wCGluc3RhbmNlB2FkdmFuY2UEZHJhdwhkcmF3UGF0aAAE
        BwEAAAAAWAwBAgAABACAFQEBAhABAGEDAAAADwEAYQMAAAAEBAAASzYEBAQAAAAFBQQADAMHAAAYUIAVAwMAFAEBFwgAAAAV
        AQABDwEAYQMAAAAEBHgASzYEBAQAAAAFBQQADAMHAAAYUIAVAwMAFAEBWQkAAAAVAQABDwEAYQMAAAAEBHgASzYEBAoAAAAF
        BQoADAMHAAAYUIAVAwMAFAEBWQkAAAAVAQABDwEAYQMAAAAEBAAASzYEBAoAAAAFBQoADAMHAAAYUIAVAwMAFAEBWQkAAAAV
        AQABDwEAYQMAAAAUAQGDCwAAABUBAgEMAQ4AADTAgDYCEgAMAxUAAFAwgQQEEAAEBbkABAaBABUDBAIQAwJEEQAAABUBAgIQ
        AQC7FgAAAAwBDgAANMCANgISAAwDFQAAUDCBBAThAAQFHQAEBkgAFQMEAhADAkQRAAAAFQECAhABAE8XAAAAAwEBABYBAgAY
        AwEDAgQABACAAwMCAAAAAAAAAAADBAMFBAAYUIADBgMHAgAAAAAAAFRAAwgDCQMKBAA0wIADCwMMAw0IAg8QAAAAEf////8D
        DgMPBABQMIEDEAMRAAoSARgAAAAAAAEAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAEA
        AAAAAQAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAEACwAAAAAHAgAAAAAlDwMAwQAAAABNAwcAAAAAAA8CAMEAAAAAFAIC
        FAEAAAAVAgICFwABAAICAABNAhEAAAAAAAQFAAAUAwLSAgAAABUDAwEGBQEAFAMCtAMAAAAVAwMBDwUAYQQAAAAPBgC7BQAA
        ABQDAccGAAAAFQMEARYAAQAPBQBhBAAAAA8GAE8HAAAAFAMBxwYAAAAVAwQBFgABAAgDEwMUAxUDFgMDAxADFwMRABUWARgA
        AAAAAAAAAAAAAAEAAQAAAAEAAAABAAAAAAAAAAIAAAAAAAACFgAAAAACAAIAAAAINgACAAkBAAAQAQATAAAAAAkBAQAQAQC0
        AQAAABYAAgADAxIDFgUCAAEAHwABGAABAAABAAAAIAAAAAADAAABAgAHQQAAAEAAAABAAQEAQAICAEYAAABGAAEAFgICAAMG
        AAYBBgIDAAECAQABGAAJCwoAAAABAAAAAAM=
        """

        static let themedPlanBase64 = """
        UFJNUCQAAQAAAAAAAAABAAAAAAAAAAABCwAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAAAgcGAAAAAAAAAAAH
        BgAAAAAAAAAABwYAAAAAAAAAAAcGAAAAAwAAAAAJAAAAAwAAAAMAAAAAAAAAAAMAAAAEAAAAAAAAAAADAAAABQAAAAIAAAAA
        AwAAAAYAAAABAAAAAAUAAAAHAAAABAAAAAAFAAAACAAAAAAAAAAACgAAAAQAAAAAAAAAAAoAAAAFAAAAAgAAAAAKAAAABgAA
        AAEAAAAAAAAAAAAAAAAAAAAAAgAAAAIAAAAFAAAAAAAAAAIAAAAAAAEAAAkAAAAGAAAAAgAAAAIAAAAAAAEBAAAAAAADAAAA
        EgAAAAcAAAAAAAAAAgAAAAoAAAAIAAAAAAABEwAAAAgAAAACAAAAAgAAABIAAAAIAAAAAAABFgAAAAkAAAAEAAAAAAAAACAA
        AAACAAAAAAADBAAAAAAAAAAAAAAAAAAAAAEAAAABAAAAAAAAAAEAAAABAAAAAwAAAAoAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAAAAAAA/////wEBAetjJf9IHeH/DAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAD/////AQEBAAAAAAAAAAAN
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAAAAAAAP////8B
        AQEAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAQAAAAsAAAAEAAAABgAAAAAAAQAAAAAAAAAAAAAAAAUAAAAAAAAAAgAA
        AAAAAAAAAAAAAAAFAAAAAQAAAAIAAAAAAAAAAAAFAAAAAwAAAAEAAAADAQAAAAAAAAAIAAAABQAAAAIAAAACAAAAAAAAAAAA
        DQAAAAMAAAACAAAAAwMAAAAAAAAAEAAAAAUAAAAVAAAAmQEAAAAAAAIAAAABAQAAAEjuAQAAAAACAAAACQAAAAAUAAEAAAAA
        CwAAAAAAAAAAEgABAgAAAAsAAAABAAAAAKQBAQAAAAAMAAAAAAAAAACZAQAMAAAAAgAAAABI7gEAAAAADgAAAAkAAAAApAEB
        AAAAABcAAAAAAAAAAJkBABcAAAACAAAAAQEAAABI7gEAAAAAGQAAAAoAAAAAWwIBAAAAACMAAAACAAAAAG0CAQIAAAAlAAAA
        AgAAAACkAQEAAAAAJwAAAAAAAAAAmQEAJwAAAAIAAAAASO4BAAAAACkAAAAJAAAAAKQBAQAAAAAyAAAAAAAAAACZAQAyAAAA
        AgAAAAEBAAAASO4BAAAAADQAAAAKAAAAAFsCAQAAAAA+AAAAAgAAAABtAgECAAAAQAAAAAIAAAAApAEBAAAAAEIAAAAAAAAA
        AEIAAAAEAAUXAAAA7gEHBAAAAEjuAgEAAABJ7gIBAAAATu4CAgAAAF3uAgEAAABe7gEAACBDX+4BAAAAAGDuAgEAAABh7gEA
        AMhCYu4BAAAAACUABAAAAAAEAAUYAAAA7gEHAgAAAEjuAgEAAABJ7gIBAAAATu4CAgAAAF3uAgEAAABe7gEAACBDX+4BAAAA
        AGDuAgEAAABh7gEAAMhCYu4BAAAAAAQABRkAAADuAQcEAAAASO4CAAAAAEnuAgEAAABL7gIBAAAATO4CAQAAAF3uAgEAAABe
        7gEAACBDX+4BAAAAAGDuAgEAAABh7gEAAMhCYu4BAAAAAAQABRkAAABQAwgaAAAABAAFGwAAAGwDCBwAAAAEAAUYAAAA7gEH
        AgAAAEjuAgEAAABJ7gIBAAAATu4CAgAAAF3uAgEAAABe7gEAACBDX+4BAAAAAGDuAgEAAABh7gEAAMhCYu4BAAAAAAQABR0A
        AADuAQcEAAAASO4CAAAAAEnuAgEAAABL7gIBAAAATO4CAQAAAF3uAgEAAABe7gEAACBDX+4BAAAAAGDuAgEAAABh7gEAAMhC
        Yu4BAAAAAAQABR0AAABQAwgaAAAABAAFGwAAAGwDCBwAAAABAAAAAAAAAAAAAAADAAAAJQAFAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAEAAAAAAQoAAAAAAAIAAAAOAAAADwAAAAAAAAAAAAAAAQAAAAMAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAB
        EAAAABEAAAAAAAAAAAAAAAIAAAAFAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAgAAAAEBFQAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAQUAAAECAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAABQAAAAaAAAABgAAAAAAAAFkAAAAAAAAAAEAAAAAAQEA
        AAABIgAAAAIAAAAAAAEAAAAHAAAAc3RhcnRlZAAAAAABAAAABRcAAABzY3JpcHRzL2ZyZXNoX2RyYXcubHVhdQAAAAAAAAAA
        HgAAAAAAAAAQAAAAY29tcC10aGVtZWQtdGVzdAMAAABuYXYCAAAAaWQFAAAAcm91dGUGAAAAcGFyYW1zBQAAAHF1ZXJ5BwAA
        AGVudHJpZXMEAAAAbmV4dAUAAABhcm1lZAoAAABUaGVtZWRDYXJkEAAAAGJhY2tncm91bmQtY29sb3IFAAAARmlyc3QGAAAA
        U2Vjb25kBQAAAGZpcnN0AQAAAC8GAAAAc2Vjb25kBwAAAC9zZWNvbmQFAAAAYmVnaW4LAAAAc2hvd19zZWNvbmQHAAAAYWR2
        YW5jZQcAAABzdGFydGVkBwAAAGF0IHJlc3QDAAAAYm94BgAAAGNvbHVtbgsAAABzdGFnZV9maXJzdBcAAABzY3JpcHRzL2Zy
        ZXNoX2RyYXcubHVhdQQAAABjYXJkDwAAAG51eDpjb21wb25lbnQ6MAwAAABzdGFnZV9zZWNvbmQkAAAANQEwAgAwSwEtBAAA
        AAcAAAAALAUAAAAHAQAAADAMAAAAADUCAAAAAAAANQM2AAAAAAIBNgEAAAAEMAwAAAAANQIBAAAAAAA1AzYAAAAAAgA2AQAA
        AAQwDAEAAAAtBAAAAEQsBQAAAAIAMAQwDAEAAAAwAgAAAAMHAAAAI2UxMWQ0OAMHAAAAIzI1NjNlYg==
        """
        static let themedFreshDrawScriptBase64 = """
        AAcDBARjYXJkCGluc3RhbmNlB2FkdmFuY2UEZHJhdwADBgIAAAAAFA8CAHsAAAAATQIQAAAAAAAPAgB7AAAAABQCAhQBAAAA
        FQICAk0CCQAAAAAABAUAABQDAtICAAAAFQMDAQYFAQAUAwK0AwAAABUDAwEWAAEABAMBAwIDAwMEAAcEARgAAAAAAQAAAAAB
        AAEAAAABAAAAAwgAAAAAAgABAAAABTYAAQAJAQAAEAEAtAAAAAAWAAIAAgMEBQEAABAAARgAAQAAABEAAAAAAgAAAQIABUEA
        AABAAAAAQAEBAEYAAAAWAQIAAgYABgECAAEBAAEYAAYJAAABAAAAAAI=
        """

        static func decode(_ base64: String) throws -> Data {
            let compact = base64.components(separatedBy: .whitespacesAndNewlines).joined()
            guard let data = Data(base64Encoded: compact) else {
                throw NSError(domain: "PrimerComponentArtboardsTests", code: 1)
            }
            return data
        }
    }

    private func renderReadbackBGRA(
        player: NuxieNativeRuntime,
        width: Int,
        height: Int
    ) async throws -> (bytes: [UInt8], bytesPerRow: Int) {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        try await player.setLayoutSize(width: Float(width), height: Float(height))
        _ = try await player.resize(pixelWidth: UInt32(width), pixelHeight: UInt32(height))
        let drawableOpt: NuxieNativeDrawable? = await MainActor.run {
            let layer = CAMetalLayer()
            layer.device = device
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = false
            layer.drawableSize = CGSize(width: width, height: height)
            layer.maximumDrawableCount = 2
            layer.allowsNextDrawableTimeout = true
            return layer.nextDrawable().map(NuxieNativeDrawable.init)
        }
        let nativeDrawable = try XCTUnwrap(drawableOpt, "Expected CAMetalDrawable")
        let bytesPerRow = (width * 4 + 255) & ~255
        let buffer = try XCTUnwrap(
            device.makeBuffer(length: bytesPerRow * height, options: .storageModeShared)
        )
        let gate = Gate()
        let rendered = try await player.renderFrame(
            layoutScaleFactor: 1.0,
            drawable: .available(nativeDrawable),
            clearColor: 0x00000000,
            readback: NuxieNativeFrameReadback(buffer: buffer, bytesPerRow: bytesPerRow),
            semanticsMode: .none,
            completion: { Task { await gate.open() } }
        )
        await gate.wait()
        XCTAssertEqual(rendered.outcome.disposition, .presented)
        let ptr = buffer.contents().assumingMemoryBound(to: UInt8.self)
        let copy = Array(UnsafeBufferPointer(start: ptr, count: bytesPerRow * height))
        return (copy, bytesPerRow)
    }

    private func pixelRGBA(
        in bgra: [UInt8],
        bytesPerRow: Int,
        x: Int,
        y: Int
    ) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let offset = y * bytesPerRow + x * 4
        return (r: bgra[offset + 2], g: bgra[offset + 1], b: bgra[offset], a: bgra[offset + 3])
    }

    func test_sceneComponentArtboards_topological_order_fallback_dimensions_and_empty_plan() throws {
        try XCTSkipUnless(
            NuxMachineSession.supportsSceneComponentArtboards,
            "Linked Nux.xcframework predates NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS"
        )

        // 1. Nested `Home -> Card (200x120) -> Badge (80x40)` returns topological order:
        //    Badge precedes Card, and Card's NXCB references Badge's artboard name.
        let nestedSession = try NuxMachineSession(plan: try Fixtures.decode(Fixtures.nestedPlanBase64))
        let nested = try nestedSession.sceneComponentArtboards(fallbackWidth: 390, fallbackHeight: 844)
        XCTAssertEqual(nested.count, 2)
        XCTAssertTrue(nested[0].name.hasPrefix("nux:component:"))
        XCTAssertTrue(nested[1].name.hasPrefix("nux:component:"))
        XCTAssertNotEqual(nested[0].name, nested[1].name)
        XCTAssertEqual(nested[0].width, 80, accuracy: 0.01)
        XCTAssertEqual(nested[0].height, 40, accuracy: 0.01)
        XCTAssertEqual(nested[1].width, 200, accuracy: 0.01)
        XCTAssertEqual(nested[1].height, 120, accuracy: 0.01)
        XCTAssertFalse(nested[0].nxcb.isEmpty)
        XCTAssertFalse(nested[1].nxcb.isEmpty)
        XCTAssertNotNil(
            nested[1].nxcb.range(of: Data(nested[0].name.utf8)),
            "Card NXCB must reference nested Badge artboard name \(nested[0].name)"
        )

        // 2. Fallback-sized component (`width="calc(env(width) - 40)"`, `height="env(height)"`)
        //    uses supplied fallback dimensions and reflects them in the lowered NXCB batch.
        let fallbackSession = try NuxMachineSession(plan: try Fixtures.decode(Fixtures.fallbackPlanBase64))
        let wide = try fallbackSession.sceneComponentArtboards(fallbackWidth: 412, fallbackHeight: 915)
        XCTAssertEqual(wide.count, 1)
        XCTAssertEqual(wide[0].width, 412, accuracy: 0.01)
        XCTAssertEqual(wide[0].height, 915, accuracy: 0.01)
        XCTAssertFalse(wide[0].nxcb.isEmpty)

        let narrow = try fallbackSession.sceneComponentArtboards(fallbackWidth: 320, fallbackHeight: 600)
        XCTAssertEqual(narrow.count, 1)
        XCTAssertEqual(narrow[0].width, 320, accuracy: 0.01)
        XCTAssertEqual(narrow[0].height, 600, accuracy: 0.01)
        XCTAssertNotEqual(
            wide[0].nxcb,
            narrow[0].nxcb,
            "env(width)/env(height) bindings inside component artboard must respond to fallback size"
        )

        // 3. Plan with no Input<Component> bindings returns an empty list cleanly.
        let slicePlanURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/views-slice-1/plan.bin")
        let plainSession = try NuxMachineSession(plan: try Data(contentsOf: slicePlanURL))
        XCTAssertEqual(try plainSession.sceneComponentArtboards(), [])
    }

    func test_nested_input_component_materializes_and_renders_expected_pixels_on_metal() async throws {
        try XCTSkipUnless(
            NuxMachineSession.supportsSceneComponentArtboards,
            "Linked Nux.xcframework predates NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS"
        )

        let plan = try Fixtures.decode(Fixtures.nestedPlanBase64)
        let bytes = MemoryByteSource(files: [
            "scripts/stage.luau": try Fixtures.decode(Fixtures.nestedStageScriptBase64),
            "scripts/badge_holder.luau": try Fixtures.decode(Fixtures.nestedBadgeHolderScriptBase64),
        ])
        let session = try NuxMachineSession(plan: plan)
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: bytes,
            onReport: { _ in }
        )
        defer {
            let target = edge
            Task { try? await target.close() }
        }

        await edge.start(event: "started", now: 1_000)
        let initialFault = await edge.fault
        XCTAssertNil(initialFault, "Start must not fault: \(String(describing: initialFault))")

        let shownOpt = await edge.shown
        let shown = try XCTUnwrap(shownOpt)
        await edge.place(
            NuxMachineScreenPlace(top: 0, right: 0, bottom: 0, left: 0, width: 240, height: 160),
            for: shown,
            now: 1_016
        )

        // Step a couple of frames so held asset loads open the player and Luau init/draw executes.
        for stepIndex in 0..<5 {
            _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_032 + Int64(stepIndex) * 16)
            if await edge.screen(for: shown) != nil {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let faultAfterOpen = await edge.fault
        XCTAssertNil(faultAfterOpen, "Edge must open without fault: \(String(describing: faultAfterOpen))")

        let playerOpt = await edge.screen(for: shown)
        let player = try XCTUnwrap(playerOpt, "Expected opened player for Home")
        try await player.setLayoutSize(width: 240, height: 160)
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_200)

        let (bgra, bytesPerRow) = try await renderReadbackBGRA(player: player, width: 240, height: 160)

        // Nested Badge (#e11d48) occupies (0..80, 0..40) inside Card: proves Card's `self.badge:instance()` != nil.
        let badgePixel = pixelRGBA(in: bgra, bytesPerRow: bytesPerRow, x: 40, y: 20)
        XCTAssertEqual(Int(badgePixel.r), 0xe1, accuracy: 4, "Badge red mismatch: \(badgePixel)")
        XCTAssertEqual(Int(badgePixel.g), 0x1d, accuracy: 4, "Badge green mismatch: \(badgePixel)")
        XCTAssertEqual(Int(badgePixel.b), 0x48, accuracy: 4, "Badge blue mismatch: \(badgePixel)")
        XCTAssertEqual(Int(badgePixel.a), 0xff, accuracy: 2, "Badge alpha mismatch: \(badgePixel)")

        // Card (#2563eb) occupies (0..200, 0..120) around Badge: proves Home's `self.card:instance()` != nil.
        let cardPixel = pixelRGBA(in: bgra, bytesPerRow: bytesPerRow, x: 140, y: 80)
        XCTAssertEqual(Int(cardPixel.r), 0x25, accuracy: 4, "Card red mismatch: \(cardPixel)")
        XCTAssertEqual(Int(cardPixel.g), 0x63, accuracy: 4, "Card green mismatch: \(cardPixel)")
        XCTAssertEqual(Int(cardPixel.b), 0xeb, accuracy: 4, "Card blue mismatch: \(cardPixel)")
        XCTAssertEqual(Int(cardPixel.a), 0xff, accuracy: 2, "Card alpha mismatch: \(cardPixel)")

        // Outside Card (220, 140) remains clear (0, 0, 0, 0).
        let outsidePixel = pixelRGBA(in: bgra, bytesPerRow: bytesPerRow, x: 220, y: 140)
        XCTAssertEqual(outsidePixel.a, 0, "Expected clear pixel outside Card, got \(outsidePixel)")

        try await edge.close()
    }

    func test_multi_route_per_screen_asset_scoping_with_offscreen_component_artboard() async throws {
        try XCTSkipUnless(
            NuxMachineSession.supportsSceneComponentArtboards,
            "Linked Nux.xcframework predates NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS"
        )

        let plan = try Fixtures.decode(Fixtures.multiPlanBase64)

        // Route "first" has NO component artboards and NO scripts, while route "second"
        // uses `SecondCard` -> `scripts/second_inner.luau`. Starting on "first" with an
        // empty byte source must NOT fault even though `second`'s scripts are not registered
        // on `first`'s per-screen NuxFile!
        let firstSession = try NuxMachineSession(plan: plan)
        let firstEdge = NuxMachineEdge(
            session: firstSession,
            store: NoopStore(),
            bytes: MemoryByteSource(files: [:]),
            onReport: { _ in }
        )
        defer {
            let target = firstEdge
            Task { try? await target.close() }
        }

        await firstEdge.start(event: "started", now: 1_000)
        let firstFault = await firstEdge.fault
        XCTAssertNil(firstFault, "Opening route 'first' must not fault when off-screen component assets are absent: \(String(describing: firstFault))")
        let firstShownOpt = await firstEdge.shown
        let firstShown = try XCTUnwrap(firstShownOpt)
        let firstPlayerOpt = await firstEdge.screen(for: firstShown)
        let firstPlayer = try XCTUnwrap(firstPlayerOpt)
        try await firstPlayer.setLayoutSize(width: 240, height: 160)
        _ = await firstEdge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_016)
        let (firstBgra, firstRow) = try await renderReadbackBGRA(player: firstPlayer, width: 240, height: 160)
        let amberPixel = pixelRGBA(in: firstBgra, bytesPerRow: firstRow, x: 120, y: 80)
        XCTAssertEqual(Int(amberPixel.r), 0xf5, accuracy: 4, "First route amber mismatch: \(amberPixel)")
        XCTAssertEqual(Int(amberPixel.g), 0x9e, accuracy: 4, "First route amber mismatch: \(amberPixel)")
        XCTAssertEqual(Int(amberPixel.b), 0x0b, accuracy: 4, "First route amber mismatch: \(amberPixel)")
        try await firstEdge.close()

        // Route "second" supplies its scoped scripts and renders both SecondCard (#2563eb)
        // and its nested Luau script draw (#10b981).
        let secondSession = try NuxMachineSession(plan: plan)
        let secondBytes = MemoryByteSource(files: [
            "scripts/second_stage.luau": try Fixtures.decode(Fixtures.multiSecondStageScriptBase64),
            "scripts/second_inner.luau": try Fixtures.decode(Fixtures.multiSecondInnerScriptBase64),
        ])
        let secondEdge = NuxMachineEdge(
            session: secondSession,
            store: NoopStore(),
            bytes: secondBytes,
            onReport: { _ in }
        )
        defer {
            let target = secondEdge
            Task { try? await target.close() }
        }

        await secondEdge.start(event: "go_second", now: 2_000)
        let secondShownOpt = await secondEdge.shown
        let secondShown = try XCTUnwrap(secondShownOpt)
        for stepIndex in 0..<5 {
            _ = await secondEdge.frame(elapsedSeconds: 1.0 / 60.0, now: 2_016 + Int64(stepIndex) * 16)
            if await secondEdge.screen(for: secondShown) != nil {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let secondFault = await secondEdge.fault
        XCTAssertNil(secondFault, "Route 'second' must open without fault: \(String(describing: secondFault))")
        let secondPlayerOpt = await secondEdge.screen(for: secondShown)
        let secondPlayer = try XCTUnwrap(secondPlayerOpt)
        try await secondPlayer.setLayoutSize(width: 240, height: 160)
        _ = await secondEdge.frame(elapsedSeconds: 1.0 / 60.0, now: 2_200)
        let (secondBgra, secondRow) = try await renderReadbackBGRA(player: secondPlayer, width: 240, height: 160)
        let greenPixel = pixelRGBA(in: secondBgra, bytesPerRow: secondRow, x: 40, y: 20)
        XCTAssertEqual(Int(greenPixel.r), 0x10, accuracy: 4, "SecondCard inner script green mismatch: \(greenPixel)")
        XCTAssertEqual(Int(greenPixel.g), 0xb9, accuracy: 4, "SecondCard inner script green mismatch: \(greenPixel)")
        XCTAssertEqual(Int(greenPixel.b), 0x81, accuracy: 4, "SecondCard inner script green mismatch: \(greenPixel)")
        let bluePixel = pixelRGBA(in: secondBgra, bytesPerRow: secondRow, x: 140, y: 80)
        XCTAssertEqual(Int(bluePixel.r), 0x25, accuracy: 4, "SecondCard blue mismatch: \(bluePixel)")
        XCTAssertEqual(Int(bluePixel.g), 0x63, accuracy: 4, "SecondCard blue mismatch: \(bluePixel)")
        XCTAssertEqual(Int(bluePixel.b), 0xeb, accuracy: 4, "SecondCard blue mismatch: \(bluePixel)")
        try await secondEdge.close()
    }

    func test_held_screen_uses_last_place_size_as_component_artboard_fallback() async throws {
        try XCTSkipUnless(
            NuxMachineSession.supportsSceneComponentArtboards,
            "Linked Nux.xcframework predates NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS"
        )

        final class GatedByteSource: NuxMachineByteSource, @unchecked Sendable {
            let gate = Gate()
            let files: [String: Data]
            init(files: [String: Data]) { self.files = files }
            func bytes(for path: String) async throws -> Data {
                await gate.wait()
                guard let data = files[path] else {
                    throw NuxMachineByteSourceFault.noFile(path)
                }
                return data
            }
        }

        let plan = try Fixtures.decode(Fixtures.fallbackPlanBase64)
        let bytes = GatedByteSource(files: [
            "scripts/stage.luau": try Fixtures.decode(Fixtures.fallbackStageScriptBase64),
        ])
        let session = try NuxMachineSession(plan: plan)
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: bytes,
            onReport: { _ in }
        )
        defer {
            let target = edge
            Task { try? await target.close() }
        }

        // Start while `scripts/stage.luau` is gated -> screen is held with no player yet.
        await edge.start(event: "started", now: 1_000)
        let shownOpt = await edge.shown
        let shown = try XCTUnwrap(shownOpt)
        let heldPlayer = await edge.screen(for: shown)
        XCTAssertNil(heldPlayer, "Screen must be held while gated script asset has not arrived")

        // Deliver `place` (200 x 160) while held -> `FlexCard` (`width = calc(env(width) - 40) = 160`,
        // `height = env(height) = 160`) must materialize at 200 x 160 once assets settle,
        // NOT the default 390 x 844 (which would paint width 350 and cover x = 185!).
        await edge.place(
            NuxMachineScreenPlace(top: 0, right: 0, bottom: 0, left: 0, width: 200, height: 160),
            for: shown,
            now: 1_016
        )
        await bytes.gate.open()

        for stepIndex in 0..<10 {
            _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_032 + Int64(stepIndex) * 16)
            if await edge.screen(for: shown) != nil {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let fault = await edge.fault
        XCTAssertNil(fault, "Held screen must open cleanly once script arrives: \(String(describing: fault))")
        let playerOpt = await edge.screen(for: shown)
        let player = try XCTUnwrap(playerOpt)
        try await player.setLayoutSize(width: 300, height: 200)
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_400)

        let (bgra, bytesPerRow) = try await renderReadbackBGRA(player: player, width: 300, height: 200)
        // Inside FlexCard (width = 200 - 40 = 160, height = 160): x = 80, y = 80 is #10b981!
        let inside = pixelRGBA(in: bgra, bytesPerRow: bytesPerRow, x: 80, y: 80)
        XCTAssertEqual(Int(inside.r), 0x10, accuracy: 4, "FlexCard inside green mismatch: \(inside)")
        XCTAssertEqual(Int(inside.g), 0xb9, accuracy: 4, "FlexCard inside green mismatch: \(inside)")
        XCTAssertEqual(Int(inside.b), 0x81, accuracy: 4, "FlexCard inside green mismatch: \(inside)")
        // Outside FlexCard's 160px width (but inside default 350px width): x = 185, y = 80 must be clear!
        let outside = pixelRGBA(in: bgra, bytesPerRow: bytesPerRow, x: 185, y: 80)
        XCTAssertEqual(outside.a, 0, "Expected clear pixel at x=185 proving place(200x160) drove fallback size (width=160, not 350), got \(outside)")

        try await edge.close()
    }

    func test_sync_cached_immediate_open_refreshes_component_artboard_on_first_place() async throws {
        try XCTSkipUnless(
            NuxMachineSession.supportsSceneComponentArtboards,
            "Linked Nux.xcframework predates NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS"
        )

        let plan = try Fixtures.decode(Fixtures.fallbackPlanBase64)
        let bytes = SyncMemoryByteSource(files: [
            "scripts/stage.luau": try Fixtures.decode(Fixtures.fallbackStageScriptBase64),
        ])
        let session = try NuxMachineSession(plan: plan)
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: bytes,
            onReport: { _ in }
        )
        defer {
            let target = edge
            Task { try? await target.close() }
        }

        // Warm launch: synchronous cache hits open the player immediately inside `start(...)`
        // BEFORE `place(...)` arrives (materializing initially at default 390 x 844).
        await edge.start(event: "started", now: 1_000)
        let shownOpt = await edge.shown
        let shown = try XCTUnwrap(shownOpt)
        let playerOpt = await edge.screen(for: shown)
        let player = try XCTUnwrap(playerOpt, "Sync-cached screen must open immediately during start()")

        // First `place(200 x 160)` arrives before Frame 0: must refresh the already-committed
        // `FlexCard` template so `calc(env(width) - 40)` becomes 160 (NOT stale 350!).
        await edge.place(
            NuxMachineScreenPlace(top: 0, right: 0, bottom: 0, left: 0, width: 200, height: 160),
            for: shown,
            now: 1_016
        )
        let fault = await edge.fault
        XCTAssertNil(fault, "Refreshing component artboard on first place must not fault: \(String(describing: fault))")

        try await player.setLayoutSize(width: 300, height: 200)
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_032)

        let (bgra, bytesPerRow) = try await renderReadbackBGRA(player: player, width: 300, height: 200)
        let inside = pixelRGBA(in: bgra, bytesPerRow: bytesPerRow, x: 80, y: 80)
        XCTAssertEqual(Int(inside.r), 0x10, accuracy: 4, "FlexCard inside green mismatch: \(inside)")
        XCTAssertEqual(Int(inside.g), 0xb9, accuracy: 4, "FlexCard inside green mismatch: \(inside)")
        XCTAssertEqual(Int(inside.b), 0x81, accuracy: 4, "FlexCard inside green mismatch: \(inside)")
        let outside = pixelRGBA(in: bgra, bytesPerRow: bytesPerRow, x: 185, y: 80)
        XCTAssertEqual(
            outside.a,
            0,
            "Expected clear pixel at x=185 proving immediate-open place(200x160) refreshed FlexCard from 350px to 160px, got \(outside)"
        )

        try await edge.close()
    }

    func test_empty_zero_byte_component_artboard_is_committed_and_instantiable_by_script() async throws {
        try XCTSkipUnless(
            NuxMachineSession.supportsSceneComponentArtboards,
            "Linked Nux.xcframework predates NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS"
        )

        let plan = try Fixtures.decode(Fixtures.emptyPlanBase64)
        let session = try NuxMachineSession(plan: plan)
        let artboards = try session.sceneComponentArtboards(fallbackWidth: 120, fallbackHeight: 80)
        XCTAssertEqual(artboards.count, 1)
        XCTAssertTrue(artboards[0].name.hasPrefix("nux:component:"))
        XCTAssertTrue(
            artboards[0].nxcb.isEmpty,
            "Expected 0-byte NXCB batch for empty component, got \(artboards[0].nxcb.count) bytes"
        )

        let bytes = SyncMemoryByteSource(files: [
            "scripts/probe.luau": try Fixtures.decode(Fixtures.emptyProbeScriptBase64),
        ])
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: bytes,
            onReport: { _ in }
        )
        defer {
            let target = edge
            Task { try? await target.close() }
        }

        await edge.start(event: "started", now: 1_000)
        let fault = await edge.fault
        XCTAssertNil(fault, "Opening empty 0-byte component artboard must not fault: \(String(describing: fault))")
        let shownOpt = await edge.shown
        let shown = try XCTUnwrap(shownOpt)
        let playerOpt = await edge.screen(for: shown)
        let player = try XCTUnwrap(playerOpt)

        try await player.setLayoutSize(width: 120, height: 80)
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_016)

        let (bgra, bytesPerRow) = try await renderReadbackBGRA(player: player, width: 120, height: 80)
        // `probe.luau` paints green (#10b981) iff `self.emptyComp:instance() ~= nil`, red (#e11d48) otherwise.
        let center = pixelRGBA(in: bgra, bytesPerRow: bytesPerRow, x: 60, y: 40)
        XCTAssertEqual(Int(center.r), 0x10, accuracy: 4, "Expected green proving 0-byte component artboard was committed & instantiable, got \(center)")
        XCTAssertEqual(Int(center.g), 0xb9, accuracy: 4, "Expected green proving 0-byte component artboard was committed & instantiable, got \(center)")
        XCTAssertEqual(Int(center.b), 0x81, accuracy: 4, "Expected green proving 0-byte component artboard was committed & instantiable, got \(center)")

        try await edge.close()
    }

    func test_environment_change_refreshes_committed_component_artboards_on_open_page() async throws {
        try XCTSkipUnless(
            NuxMachineSession.supportsSceneComponentArtboards,
            "Linked Nux.xcframework predates NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS"
        )

        let plan = try Fixtures.decode(Fixtures.themedPlanBase64)
        let bytes = SyncMemoryByteSource(files: [
            "scripts/fresh_draw.luau": try Fixtures.decode(Fixtures.themedFreshDrawScriptBase64),
        ])
        let session = try NuxMachineSession(plan: plan)
        let edge = NuxMachineEdge(
            session: session,
            store: NoopStore(),
            bytes: bytes,
            onReport: { _ in }
        )
        defer {
            let target = edge
            Task { try? await target.close() }
        }

        let lightEnv = NuxMachineEnvironment(dark: false, textSize: 17)
        let darkEnv = NuxMachineEnvironment(dark: true, textSize: 17)

        await edge.environment(lightEnv, now: 900)
        await edge.start(event: "started", now: 1_000)
        let shownOpt = await edge.shown
        let shown = try XCTUnwrap(shownOpt)
        let playerOpt = await edge.screen(for: shown)
        let player = try XCTUnwrap(playerOpt)

        try await player.setLayoutSize(width: 160, height: 100)
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_016)
        let (lightBgra, lightRow) = try await renderReadbackBGRA(player: player, width: 160, height: 100)
        let lightPixel = pixelRGBA(in: lightBgra, bytesPerRow: lightRow, x: 80, y: 50)
        XCTAssertEqual(Int(lightPixel.r), 0x25, accuracy: 4, "Expected light #2563eb before dark toggle, got \(lightPixel)")
        XCTAssertEqual(Int(lightPixel.g), 0x63, accuracy: 4, "Expected light #2563eb before dark toggle, got \(lightPixel)")
        XCTAssertEqual(Int(lightPixel.b), 0xeb, accuracy: 4, "Expected light #2563eb before dark toggle, got \(lightPixel)")

        // Toggle dark mode on the ALREADY-OPEN page, then trigger an in-page `presentation="none"`
        // transition (`second`) inside the SAME native page & `NuxFile` (`playerAfter === player`).
        // The newly mounted row must clone the refreshed dark `#e11d48` template from the live file!
        await edge.environment(darkEnv, now: 1_050)
        let faultAfterDark = await edge.fault
        XCTAssertNil(faultAfterDark, "Environment refresh must not fault: \(String(describing: faultAfterDark))")

        await edge.wake(now: 1_100)
        let pageAfterWakeOpt = await edge.shown
        let pageAfterWake = try XCTUnwrap(pageAfterWakeOpt)
        XCTAssertEqual(pageAfterWake, shown, "In-page 'none' row must remain on the same native page")
        let playerAfterWakeOpt = await edge.screen(for: pageAfterWake)
        let playerAfterWake = try XCTUnwrap(playerAfterWakeOpt)
        XCTAssertTrue(playerAfterWake === player, "In-page transition must reuse the already-open NuxFile player")

        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_116)
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_132)
        let (darkBgra, darkRow) = try await renderReadbackBGRA(player: playerAfterWake, width: 160, height: 100)
        let darkPixel = pixelRGBA(in: darkBgra, bytesPerRow: darkRow, x: 80, y: 50)
        XCTAssertEqual(Int(darkPixel.r), 0xe1, accuracy: 4, "Expected dark #e11d48 on in-page row after dark toggle, got \(darkPixel)")
        XCTAssertEqual(Int(darkPixel.g), 0x1d, accuracy: 4, "Expected dark #e11d48 on in-page row after dark toggle, got \(darkPixel)")
        XCTAssertEqual(Int(darkPixel.b), 0x48, accuracy: 4, "Expected dark #e11d48 on in-page row after dark toggle, got \(darkPixel)")

        try await edge.close()
    }

    func test_partial_live_update_preserves_dedicated_scratch_template_after_colliding_caller_artboard() async throws {
        try XCTSkipUnless(
            NuxMachineSession.supportsSceneComponentArtboards,
            "Linked Nux.xcframework predates NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS"
        )

        let session = try NuxMachineSession(plan: try Fixtures.decode(Fixtures.nestedPlanBase64))
        let components = try session.sceneComponentArtboards(fallbackWidth: 390, fallbackHeight: 844)
        let badge = try XCTUnwrap(components.first)
        XCTAssertFalse(badge.nxcb.isEmpty)

        // Batch 1 commits a non-empty caller artboard literally named `"nux:component:template"`,
        // forcing the scratch template onto `"nux:component:template_"`.
        let runtime = try await NuxieNativeRuntime.openEmptySurface(
            width: 390,
            height: 844,
            assets: [],
            componentArtboards: [
                .init(name: "nux:component:template", width: badge.width, height: badge.height, commands: badge.nxcb),
            ],
            pixelWidth: 390,
            pixelHeight: 844,
            sharedRenderer: nil
        )
        defer {
            let target = runtime
            Task { try? await target.close() }
        }

        // Batch 2 performs a partial live update naming only `"nux:component:0"`: it MUST reuse
        // the dedicated never-committed `"nux:component:template_"` scratch slot rather than
        // instantiating the committed `"nux:component:template"` caller artboard (which would fail
        // with `IdNotAboveMark`).
        try await runtime.materializeComponentArtboards([
            .init(name: "nux:component:0", width: badge.width, height: badge.height, commands: badge.nxcb),
        ])

        let artboardNames = try await runtime.artboards().map(\.name)
        XCTAssertTrue(artboardNames.contains("nux:component:template"))
        XCTAssertTrue(artboardNames.contains("nux:component:template_"))
        XCTAssertTrue(artboardNames.contains("nux:component:0"))
        try await runtime.close()
    }

    func test_component_artboard_materialization_enforces_engine_step_deadline_and_quarantines_shared_lane() async throws {
        try XCTSkipUnless(
            NuxMachineSession.supportsSceneComponentArtboards,
            "Linked Nux.xcframework predates NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS"
        )

        final class CapturedPlayer: @unchecked Sendable {
            private let lock = NSLock()
            private var value: NuxieNativeRuntime?
            func set(_ runtime: NuxieNativeRuntime) { lock.withLock { value = runtime } }
            func get() -> NuxieNativeRuntime? { lock.withLock { value } }
        }

        // 1. Stall during `openPlayer` component-artboard materialization -> must trip
        //    `engine.deadline`, quarantine the shared executor lane, and not hang.
        let plan = try Fixtures.decode(Fixtures.fallbackPlanBase64)
        let bytes = SyncMemoryByteSource(files: [
            "scripts/stage.luau": try Fixtures.decode(Fixtures.fallbackStageScriptBase64),
        ])
        let openGate = Gate()
        let capturedOpenPlayer = CapturedPlayer()
        let openSession = try NuxMachineSession(plan: plan)
        let openEdge = NuxMachineEdge(
            session: openSession,
            store: NoopStore(),
            bytes: bytes,
            engineStepDeadline: 0.05,
            deliverPress: { try openSession.scenePress($0, on: $1, now: $2) },
            componentMaterializer: { player, _ in
                capturedOpenPlayer.set(player)
                await openGate.wait()
            },
            onReport: { _ in }
        )
        defer {
            let target = openEdge
            Task {
                await openGate.open()
                try? await target.close()
            }
        }

        await openEdge.start(event: "started", now: 1_000)
        let openFault = await openEdge.fault
        XCTAssertEqual(openFault?.code, "engine.deadline", "Expected engine.deadline on stalled open materialization, got \(String(describing: openFault))")
        let stalledOpenPlayer = try XCTUnwrap(capturedOpenPlayer.get())
        XCTAssertTrue(stalledOpenPlayer.isExecutorQuarantined, "Stalled open materialization must quarantine the shared executor lane")
        await openGate.open()
        try await openEdge.close()

        // 2. Stall during live `place` refresh materialization -> must also trip
        //    `engine.deadline`, quarantine the shared lane, and recover cleanly.
        let refreshGate = Gate()
        let capturedRefreshPlayer = CapturedPlayer()
        final class AtomicCount: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func next() -> Int { lock.withLock { count += 1; return count } }
        }
        let callCount = AtomicCount()
        let refreshSession = try NuxMachineSession(plan: plan)
        let refreshEdge = NuxMachineEdge(
            session: refreshSession,
            store: NoopStore(),
            bytes: bytes,
            engineStepDeadline: 0.05,
            deliverPress: { try refreshSession.scenePress($0, on: $1, now: $2) },
            componentMaterializer: { player, descriptors in
                if callCount.next() == 1 {
                    try await player.materializeComponentArtboards(descriptors)
                } else {
                    capturedRefreshPlayer.set(player)
                    await refreshGate.wait()
                }
            },
            onReport: { _ in }
        )
        defer {
            let target = refreshEdge
            Task {
                await refreshGate.open()
                try? await target.close()
            }
        }

        await refreshEdge.start(event: "started", now: 2_000)
        let initialFault = await refreshEdge.fault
        XCTAssertNil(initialFault)
        let shownOpt = await refreshEdge.shown
        let shown = try XCTUnwrap(shownOpt)

        await refreshEdge.place(
            NuxMachineScreenPlace(top: 0, right: 0, bottom: 0, left: 0, width: 200, height: 160),
            for: shown,
            now: 2_016
        )
        let refreshFault = await refreshEdge.fault
        XCTAssertEqual(refreshFault?.code, "engine.deadline", "Expected engine.deadline on stalled place refresh, got \(String(describing: refreshFault))")
        let stalledRefreshPlayer = try XCTUnwrap(capturedRefreshPlayer.get())
        XCTAssertTrue(stalledRefreshPlayer.isExecutorQuarantined, "Stalled refresh materialization must quarantine the shared executor lane")
        await refreshGate.open()
        try await refreshEdge.close()
    }
}
#endif
#endif
