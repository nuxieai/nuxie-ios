// swift-tools-version: 5.9
import Foundation
import PackageDescription

let localRuntimePath = ".artifacts/Nux.xcframework"
let localTestsOnlyRuntimePath = ".artifacts/Nux-tests-only-engine.xcframework"
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let localRuntimeURL = packageRoot.appendingPathComponent(localRuntimePath)
let localTestsOnlyRuntimeURL = packageRoot.appendingPathComponent(localTestsOnlyRuntimePath)
let releasedRuntimeBaseURL = "https://github.com/nuxieai/nux/releases/download"
let releasedRuntimeURL = releasedRuntimeBaseURL + "/nux-apple-v0.19.0/Nux.xcframework.zip"
let releasedRuntimeChecksum = "2ed4533c8388e519a54b134b9dad9578cfcbb617610c4789f8c940b80afd4e8b"
let unstagedRuntimeMessage = "No Nux xcframework is staged at .artifacts/Nux.xcframework. Stage one with `make stage-runtime-xcframework NUX_RUNTIME_XCFRAMEWORK=<path to a built Nux.xcframework>`. NUX_RUNTIME_USE_LOCAL=0 selects the pinned release runtime instead."

// The Nux machine's runtime C ABI (NuxMachineC) is unified inside
// Nux.xcframework across all iOS device and simulator slices (arm64 and
// x86_64). Only local tests-only compiler support (NuxMachineTestSupport)
// stages .artifacts/NuxMachine.xcframework alongside an engine-only
// .artifacts/Nux-tests-only-engine.xcframework so exactly one NuxMachineC
// implementation and session table is linked.
let localMachinePath = ".artifacts/NuxMachine.xcframework"
let localMachineURL = packageRoot.appendingPathComponent(localMachinePath)
let unstagedMachineMessage = "No NuxMachine xcframework is staged at .artifacts/NuxMachine.xcframework. Stage one with `make stage-machine-xcframework NUX_MACHINE_XCFRAMEWORK=<path to a built NuxMachine.xcframework>`. NUX_MACHINE_USE_LOCAL=0 selects the pinned release machine instead."
let localRuntimeSelection = ProcessInfo.processInfo.environment["NUX_RUNTIME_USE_LOCAL"]
let localMachineSelection = ProcessInfo.processInfo.environment["NUX_MACHINE_USE_LOCAL"]
let machineIsStaged = FileManager.default.fileExists(atPath: localMachineURL.path)
let machineCarriesCompiler: Bool = {
    guard machineIsStaged else { return false }
    return [
        "ios-arm64-simulator/Headers/NuxMachineC/nux_machine_compile.h",
        "ios-arm64_x86_64-simulator/Headers/NuxMachineC/nux_machine_compile.h",
        "ios-x86_64-simulator/Headers/NuxMachineC/nux_machine_compile.h",
        "ios-arm64/Headers/NuxMachineC/nux_machine_compile.h",
        "ios-arm64-simulator/Headers/nux_machine_compile.h",
        "ios-arm64_x86_64-simulator/Headers/nux_machine_compile.h",
        "ios-x86_64-simulator/Headers/nux_machine_compile.h",
        "ios-arm64/Headers/nux_machine_compile.h",
    ].contains { relative in
        FileManager.default.fileExists(atPath: localMachineURL.appendingPathComponent(relative).path)
    }
}()
let machineTestsOnly: Bool = {
    if let localRuntimeSelection, localRuntimeSelection != "0" && localRuntimeSelection != "1" {
        fatalError("NUX_RUNTIME_USE_LOCAL must be unset, 1 or 0")
    }
    switch localMachineSelection {
    case "1":
        guard machineIsStaged else {
            fatalError(unstagedMachineMessage)
        }
        guard machineCarriesCompiler else {
            fatalError("NUX_MACHINE_USE_LOCAL=1 requires a tests-only NuxMachine.xcframework (with nux_machine_compile.h); the production NuxMachine runtime ABI is unified inside Nux.xcframework — stage a unified Nux.xcframework instead.")
        }
        if localRuntimeSelection == "0" {
            fatalError("NUX_MACHINE_USE_LOCAL=1 cannot be combined with NUX_RUNTIME_USE_LOCAL=0 in SwiftPM because the pinned remote Nux.xcframework already exports NuxMachineC; fetch/stage Nux.xcframework locally with `make fetch-runtime-xcframework` and unset NUX_RUNTIME_USE_LOCAL (or set NUX_RUNTIME_USE_LOCAL=1).")
        }
        return true
    case nil:
        // Explicit remote runtime selection must always resolve the pinned
        // remote release archive rather than a local stripped engine.
        if localRuntimeSelection == "0" {
            return false
        }
        return machineCarriesCompiler
    case "0":
        return false
    default:
        fatalError("NUX_MACHINE_USE_LOCAL must be unset, 1 or 0")
    }
}()
let machineSupportsSimX86_64: Bool = {
    guard machineTestsOnly else { return true }
    let plistURL = localMachineURL.appendingPathComponent("Info.plist")
    if let data = try? Data(contentsOf: plistURL),
       let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
       let libs = plist["AvailableLibraries"] as? [[String: Any]] {
        return libs.contains { lib in
            (lib["SupportedPlatform"] as? String) == "ios"
                && (lib["SupportedPlatformVariant"] as? String) == "simulator"
                && ((lib["SupportedArchitectures"] as? [String])?.contains("x86_64") ?? false)
        }
    }
    return false
}()
func xcframeworkHeaderContains(_ root: URL, _ token: String) -> Bool {
    let candidates = [
        "ios-arm64/Headers/NuxMachineC/nux_machine.h",
        "ios-arm64-simulator/Headers/NuxMachineC/nux_machine.h",
        "ios-arm64_x86_64-simulator/Headers/NuxMachineC/nux_machine.h",
        "ios-x86_64-simulator/Headers/NuxMachineC/nux_machine.h",
        "ios-arm64/Headers/nux_machine.h",
        "ios-arm64-simulator/Headers/nux_machine.h",
        "ios-arm64_x86_64-simulator/Headers/nux_machine.h",
        "ios-x86_64-simulator/Headers/nux_machine.h",
        "macos-arm64_x86_64/Headers/NuxMachineC/nux_machine.h",
        "macos-arm64/Headers/NuxMachineC/nux_machine.h",
        "macos-arm64_x86_64/Headers/nux_machine.h",
        "macos-arm64/Headers/nux_machine.h",
    ]
    return candidates.contains { relative in
        let headerURL = root.appendingPathComponent(relative)
        guard let contents = try? String(contentsOf: headerURL, encoding: .utf8) else {
            return false
        }
        return contents.contains(token)
    }
}

func xcframeworkCapiHeaderContains(_ root: URL, _ token: String) -> Bool {
    let candidates = [
        "ios-arm64/Headers/nux_capi.generated.h",
        "ios-arm64-simulator/Headers/nux_capi.generated.h",
        "ios-arm64_x86_64-simulator/Headers/nux_capi.generated.h",
        "ios-x86_64-simulator/Headers/nux_capi.generated.h",
        "macos-arm64_x86_64/Headers/nux_capi.generated.h",
        "macos-arm64/Headers/nux_capi.generated.h",
    ]
    return candidates.contains { relative in
        let headerURL = root.appendingPathComponent(relative)
        guard let contents = try? String(contentsOf: headerURL, encoding: .utf8) else {
            return false
        }
        return contents.contains(token)
    }
}

func xcframeworkDeclaresSceneSystemBars(_ root: URL) -> Bool {
    xcframeworkHeaderContains(root, "nux_machine_scene_system_bars")
}

func xcframeworkDeclaresSceneComponentArtboards(_ root: URL) -> Bool {
    xcframeworkHeaderContains(root, "nux_machine_scene_component_artboard_count")
}

func xcframeworkDeclaresPresentationSettled(_ root: URL) -> Bool {
    xcframeworkHeaderContains(root, "nux_machine_presentation_settled")
}

func xcframeworkDeclaresSwipePressesInteractive(_ root: URL) -> Bool {
    xcframeworkHeaderContains(root, "NUX_MACHINE_SWIPE_PRESSES_INTERACTIVE")
}

func xcframeworkDeclaresAudioProcessorCAPI(_ root: URL) -> Bool {
    xcframeworkCapiHeaderContains(root, "nux_audio_mixer_render_planar")
}

func xcframeworkDeclaresIslandFrameCoveredByOverlay(_ root: URL) -> Bool {
    xcframeworkCapiHeaderContains(root, "covered_by_overlay")
}

func xcframeworkDeclaresControlBlur(_ root: URL) -> Bool {
    xcframeworkHeaderContains(root, "NUX_MACHINE_CONTROL_BLUR")
}

func releaseTagVersion(_ url: String) -> (Int, Int, Int)? {
    guard let marker = url.range(of: "/nux-apple-v") else { return nil }
    let tail = url[marker.upperBound...]
    let tag = tail.split(separator: "/").first ?? ""
    let core = tag.split(whereSeparator: { $0 == "-" || $0 == "+" }).first ?? ""
    let parts = core.split(separator: ".")
    guard parts.count == 3,
          let major = Int(parts[0]),
          let minor = Int(parts[1]),
          let patch = Int(parts[2]) else { return nil }
    return (major, minor, patch)
}

func releaseTagSupportsSceneSystemBars(_ url: String) -> Bool {
    guard let version = releaseTagVersion(url) else { return false }
    return version > (0, 16, 0)
}

func releaseTagSupportsSceneComponentArtboards(_ url: String) -> Bool {
    guard let version = releaseTagVersion(url) else { return false }
    return version >= (0, 18, 0)
}

func releaseTagSupportsPresentationSettled(_ url: String) -> Bool {
    guard let version = releaseTagVersion(url) else { return false }
    return version >= (0, 19, 0)
}

func releaseTagSupportsSwipePressesInteractive(_ url: String) -> Bool {
    guard let version = releaseTagVersion(url) else { return false }
    return version >= (0, 18, 0)
}

func releaseTagSupportsAudioProcessorCAPI(_ url: String) -> Bool {
    guard let version = releaseTagVersion(url) else { return false }
    return version >= (0, 18, 0)
}

func releaseTagSupportsIslandFrameCoveredByOverlay(_ url: String) -> Bool {
    guard let version = releaseTagVersion(url) else { return false }
    return version >= (0, 19, 0)
}

func releaseTagSupportsControlBlur(_ url: String) -> Bool {
    guard let version = releaseTagVersion(url) else { return false }
    return version >= (0, 19, 0)
}

let runtimeHasAudioProcessorCAPI: Bool = {
    let runtimeIsStaged = FileManager.default.fileExists(atPath: localRuntimeURL.path)
    if localRuntimeSelection != "0" && runtimeIsStaged {
        if machineTestsOnly && FileManager.default.fileExists(atPath: localTestsOnlyRuntimeURL.path) {
            return xcframeworkDeclaresAudioProcessorCAPI(localTestsOnlyRuntimeURL)
        }
        return xcframeworkDeclaresAudioProcessorCAPI(localRuntimeURL)
    }
    return releaseTagSupportsAudioProcessorCAPI(releasedRuntimeURL)
}()

let runtimeHasIslandFrameCoveredByOverlay: Bool = {
    let runtimeIsStaged = FileManager.default.fileExists(atPath: localRuntimeURL.path)
    if localRuntimeSelection != "0" && runtimeIsStaged {
        if machineTestsOnly && FileManager.default.fileExists(atPath: localTestsOnlyRuntimeURL.path) {
            return xcframeworkDeclaresIslandFrameCoveredByOverlay(localTestsOnlyRuntimeURL)
        }
        return xcframeworkDeclaresIslandFrameCoveredByOverlay(localRuntimeURL)
    }
    return releaseTagSupportsIslandFrameCoveredByOverlay(releasedRuntimeURL)
}()

let engineSwiftDefines: [SwiftSetting] = {
    var defines: [SwiftSetting] = []
    if runtimeHasAudioProcessorCAPI {
        defines.append(.define("NUX_AUDIO_PROCESSOR_CAPI", .when(platforms: [.iOS, .macOS])))
    }
    if runtimeHasIslandFrameCoveredByOverlay {
        defines.append(.define("NUX_ISLAND_FRAME_COVERED_BY_OVERLAY", .when(platforms: [.iOS, .macOS])))
    }
    return defines
}()

let machineHasSceneSystemBars: Bool = {
    if machineTestsOnly {
        return xcframeworkDeclaresSceneSystemBars(localMachineURL)
    }
    let runtimeIsStaged = FileManager.default.fileExists(atPath: localRuntimeURL.path)
    if localRuntimeSelection != "0" && runtimeIsStaged {
        return xcframeworkDeclaresSceneSystemBars(localRuntimeURL)
    }
    return releaseTagSupportsSceneSystemBars(releasedRuntimeURL)
}()

let machineHasSceneComponentArtboards: Bool = {
    if machineTestsOnly {
        return xcframeworkDeclaresSceneComponentArtboards(localMachineURL)
    }
    let runtimeIsStaged = FileManager.default.fileExists(atPath: localRuntimeURL.path)
    if localRuntimeSelection != "0" && runtimeIsStaged {
        return xcframeworkDeclaresSceneComponentArtboards(localRuntimeURL)
    }
    return releaseTagSupportsSceneComponentArtboards(releasedRuntimeURL)
}()

let machineHasPresentationSettled: Bool = {
    if machineTestsOnly {
        return xcframeworkDeclaresPresentationSettled(localMachineURL)
    }
    let runtimeIsStaged = FileManager.default.fileExists(atPath: localRuntimeURL.path)
    if localRuntimeSelection != "0" && runtimeIsStaged {
        return xcframeworkDeclaresPresentationSettled(localRuntimeURL)
    }
    return releaseTagSupportsPresentationSettled(releasedRuntimeURL)
}()

let machineHasSwipePressesInteractiveHeader: Bool = {
    if machineTestsOnly {
        return xcframeworkDeclaresSwipePressesInteractive(localMachineURL)
    }
    let runtimeIsStaged = FileManager.default.fileExists(atPath: localRuntimeURL.path)
    if localRuntimeSelection != "0" && runtimeIsStaged {
        return xcframeworkDeclaresSwipePressesInteractive(localRuntimeURL)
    }
    return releaseTagSupportsSwipePressesInteractive(releasedRuntimeURL)
}()

let machineHasControlBlur: Bool = {
    if machineTestsOnly {
        return xcframeworkDeclaresControlBlur(localMachineURL)
    }
    let runtimeIsStaged = FileManager.default.fileExists(atPath: localRuntimeURL.path)
    if localRuntimeSelection != "0" && runtimeIsStaged {
        return xcframeworkDeclaresControlBlur(localRuntimeURL)
    }
    return releaseTagSupportsControlBlur(releasedRuntimeURL)
}()

let machineSwiftDefines: [SwiftSetting] = {
    var defines: [SwiftSetting] = [
        .define("NUX_MACHINE_ENABLED", .when(platforms: [.iOS])),
    ]
    if machineSupportsSimX86_64 {
        defines.append(.define("NUX_MACHINE_SIM_X86_64", .when(platforms: [.iOS])))
    }
    if machineHasSceneSystemBars {
        defines.append(.define("NUX_MACHINE_SCENE_SYSTEM_BARS", .when(platforms: [.iOS])))
    }
    if machineHasSceneComponentArtboards {
        defines.append(.define("NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS", .when(platforms: [.iOS, .macOS])))
    }
    if machineHasPresentationSettled {
        defines.append(.define("NUX_MACHINE_PRESENTATION_SETTLED", .when(platforms: [.iOS])))
    }
    if machineHasSwipePressesInteractiveHeader {
        defines.append(.define("NUX_MACHINE_SWIPE_PRESSES_INTERACTIVE_HEADER", .when(platforms: [.iOS])))
    }
    if machineHasControlBlur {
        defines.append(.define("NUX_MACHINE_CONTROL_BLUR", .when(platforms: [.iOS])))
    }
    return defines
}()

func makeNuxBinaryTarget() -> Target {
    // Unset: a staged runtime wins when one exists (development); otherwise the
    // pinned release (SwiftPM customers never stage one). 1 requires the stage;
    // 0 always selects the pinned release.
    let runtimeIsStaged = FileManager.default.fileExists(atPath: localRuntimeURL.path)
    switch localRuntimeSelection {
    case "1":
        guard runtimeIsStaged else {
            fatalError(unstagedRuntimeMessage)
        }
        if machineTestsOnly {
            guard FileManager.default.fileExists(atPath: localTestsOnlyRuntimeURL.path) else {
                fatalError("Tests-only NuxMachine.xcframework requires .artifacts/Nux-tests-only-engine.xcframework; run `make stage-machine-xcframework NUX_MACHINE_XCFRAMEWORK=<path>` after staging Nux.xcframework.")
            }
            return .binaryTarget(name: "NuxBinary", path: localTestsOnlyRuntimePath)
        }
        return .binaryTarget(name: "NuxBinary", path: localRuntimePath)
    case nil where runtimeIsStaged:
        if machineTestsOnly {
            guard FileManager.default.fileExists(atPath: localTestsOnlyRuntimeURL.path) else {
                fatalError("Tests-only NuxMachine.xcframework requires .artifacts/Nux-tests-only-engine.xcframework; run `make stage-machine-xcframework NUX_MACHINE_XCFRAMEWORK=<path>` after staging Nux.xcframework.")
            }
            return .binaryTarget(name: "NuxBinary", path: localTestsOnlyRuntimePath)
        }
        return .binaryTarget(name: "NuxBinary", path: localRuntimePath)
    case nil:
        if machineTestsOnly {
            guard FileManager.default.fileExists(atPath: localTestsOnlyRuntimeURL.path) else {
                fatalError("Tests-only NuxMachine.xcframework requires .artifacts/Nux-tests-only-engine.xcframework; run `make fetch-runtime-xcframework` and `make stage-machine-xcframework NUX_MACHINE_XCFRAMEWORK=<path>`.")
            }
            return .binaryTarget(name: "NuxBinary", path: localTestsOnlyRuntimePath)
        }
    case "0":
        break
    default:
        fatalError("NUX_RUNTIME_USE_LOCAL must be unset, 1 or 0")
    }

    return .binaryTarget(
        name: "NuxBinary",
        url: releasedRuntimeURL,
        checksum: releasedRuntimeChecksum
    )
}

let nuxBinaryTarget = makeNuxBinaryTarget()

let machineTargets: [Target] = [
    .target(
        name: "NuxMachine",
        dependencies: [
            "NuxEngine",
            .target(name: machineTestsOnly ? "NuxMachineBinary" : "NuxBinary", condition: .when(platforms: [.iOS])),
        ],
        path: "Sources/NuxMachine",
        exclude: ["BUILD.bazel"],
        swiftSettings: [
            .enableExperimentalFeature("StrictConcurrency"),
        ] + machineSwiftDefines,
        linkerSettings: [
            .linkedFramework("CoreHaptics", .when(platforms: [.iOS])),
        ]
    ),
] + (machineTestsOnly ? [
    .binaryTarget(name: "NuxMachineBinary", path: localMachinePath),
    .target(
        name: "NuxMachineTestSupport",
        dependencies: [
            "Nuxie",
            "NuxMachine",
            .target(name: "NuxMachineBinary", condition: .when(platforms: [.iOS])),
        ],
        path: "Sources/NuxMachineTestSupport",
        exclude: ["BUILD.bazel"],
        swiftSettings: [
            .enableExperimentalFeature("StrictConcurrency"),
        ] + machineSwiftDefines,
        linkerSettings: [
            .linkedFramework("CoreHaptics", .when(platforms: [.iOS])),
        ]
    ),
] : [])

let package = Package(
    name: "Nuxie",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v15),
        .macOS(.v12)
    ],
    products: [
        .library(
            name: "Nux",
            targets: ["Nux"]
        ),
        .library(
            name: "NuxPermissions",
            targets: ["NuxPermissions"]
        ),
        .library(
            name: "NuxHealth",
            targets: ["NuxHealth"]
        ),
        .library(
            name: "NuxFamilyControls",
            targets: ["NuxFamilyControls"]
        ),
        .library(
            name: "Nuxie",
            targets: ["Nuxie"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/Quick/Quick.git", from: "7.0.0"),
        .package(url: "https://github.com/Quick/Nimble.git", from: "13.0.0"),
    ],
    targets: [
        .target(
            name: "NuxEngine",
            dependencies: [
                .target(
                    name: "NuxBinary",
                    condition: .when(platforms: [.iOS, .macOS])
                )
            ],
            path: "Sources/NuxEngine",
            resources: [
                .process("PrivacyInfo.xcprivacy"),
            ],
            swiftSettings: [
                .enableExperimentalFeature("StrictConcurrency")
            ] + engineSwiftDefines
        ),
        .target(
            name: "Nux",
            dependencies: [
                "NuxEngine",
                .target(name: "NuxMachine", condition: .when(platforms: [.iOS])),
            ],
            path: "Sources/Nux",
            swiftSettings: [
                .enableExperimentalFeature("StrictConcurrency"),
            ] + machineSwiftDefines,
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedFramework("Foundation", .when(platforms: [.iOS])),
                .linkedFramework("QuartzCore", .when(platforms: [.iOS])),
                .linkedFramework("Metal", .when(platforms: [.iOS])),
                .linkedFramework("CoreGraphics", .when(platforms: [.iOS])),
                .linkedFramework("CoreVideo", .when(platforms: [.iOS])),
                .linkedFramework("CoreHaptics", .when(platforms: [.iOS])),
                .linkedFramework("Security", .when(platforms: [.iOS])),
            ]
        ),
        .target(
            name: "NuxPermissions",
            dependencies: ["Nux"],
            path: "Sources/NuxPermissions",
            swiftSettings: [
                .enableExperimentalFeature("StrictConcurrency"),
            ]
        ),
        .target(
            name: "NuxHealth",
            dependencies: ["Nux"],
            path: "Sources/NuxHealth",
            swiftSettings: [
                .enableExperimentalFeature("StrictConcurrency"),
            ]
        ),
        .target(
            name: "NuxFamilyControls",
            dependencies: ["Nux"],
            path: "Sources/NuxFamilyControls",
            swiftSettings: [
                .enableExperimentalFeature("StrictConcurrency"),
            ]
        ),
        .target(
            name: "Nuxie",
            dependencies: [
                "NuxEngine",
                "Nux",
                .target(name: "NuxMachine", condition: .when(platforms: [.iOS])),
            ],
            path: "Sources/Nuxie",
            resources: [
                .process("PrivacyInfo.xcprivacy"),
                .process("Resources/LICENSE-unicode.txt")
            ],
            swiftSettings: [
                // Phase 1 guardrail: surface data races as warnings now;
                // Phase 10 flips to Swift 6 language mode (errors).
                .enableExperimentalFeature("StrictConcurrency"),
            ] + machineSwiftDefines,
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedFramework("Foundation", .when(platforms: [.iOS])),
                .linkedFramework("QuartzCore", .when(platforms: [.iOS])),
                .linkedFramework("Metal", .when(platforms: [.iOS])),
                .linkedFramework("CoreGraphics", .when(platforms: [.iOS])),
                .linkedFramework("CoreVideo", .when(platforms: [.iOS])),
                .linkedFramework("CoreHaptics", .when(platforms: [.iOS])),
                .linkedFramework("Security", .when(platforms: [.iOS])),
            ]
        ),
        .target(
            name: "NuxieTestSupport",
            dependencies: [
                "Nuxie",
                "Nux",
                "NuxEngine",
                "Quick",
                "Nimble",
            ],
            path: "Tests/NuxieTestSupport"
        ),
        .testTarget(
            name: "NuxExecutorTests",
            dependencies: ["NuxEngine"],
            path: "Tests/NuxExecutorTests"
        ),
        .testTarget(
            name: "NuxTests",
            dependencies: ["Nux", "NuxPermissions", "NuxHealth", "NuxFamilyControls"],
            path: "Tests/NuxTests",
            swiftSettings: machineSwiftDefines
        ),
        .testTarget(
            name: "NuxieUnitTests",
            dependencies: [
                "Nuxie",
                "NuxieTestSupport",
                "Quick",
                "Nimble",
                "Nux",
                "NuxEngine",
                .target(name: "NuxMachine", condition: .when(platforms: [.iOS])),
            ],
            path: "Tests/NuxieUnitTests",
            resources: [
                .copy("Fixtures")
            ],
            swiftSettings: machineSwiftDefines + engineSwiftDefines
        ),
        .testTarget(
            name: "NuxieIntegrationTests",
            dependencies: [
                "Nuxie",
                "Nux",
                "NuxEngine",
                "NuxieTestSupport",
                "Quick",
                "Nimble",
            ],
            path: "Tests/NuxieIntegrationTests"
        ),
        nuxBinaryTarget,
    ] + machineTargets
)
