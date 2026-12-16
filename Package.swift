// swift-tools-version: 5.9
import Foundation
import PackageDescription

let localRuntimePath = ".artifacts/Nux.xcframework"
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let localRuntimeURL = packageRoot.appendingPathComponent(localRuntimePath)
let releasedRuntimeBaseURL = "https://github.com/nuxieai/nux/releases/download"
let releasedRuntimeURL = releasedRuntimeBaseURL + "/nux-apple-v0.11.0/Nux.xcframework.zip"
let releasedRuntimeChecksum = "56785f6d1e290b05ed7ee806524b25996fa9be522385506bc29d3a461798eec6"
let unstagedRuntimeMessage = "No Nux xcframework is staged at .artifacts/Nux.xcframework. Stage one with `make stage-runtime-xcframework NUX_RUNTIME_XCFRAMEWORK=<path to a built Nux.xcframework>`. NUX_RUNTIME_USE_LOCAL=0 selects the pinned release runtime instead."

func makeNuxBinaryTarget() -> Target {
    // Unset: a staged runtime wins when one exists (development); otherwise the
    // pinned release (SwiftPM customers never stage one). 1 requires the stage;
    // 0 always selects the pinned release.
    let localRuntimeSelection = ProcessInfo.processInfo.environment["NUX_RUNTIME_USE_LOCAL"]
    let runtimeIsStaged = FileManager.default.fileExists(atPath: localRuntimeURL.path)
    switch localRuntimeSelection {
    case "1":
        guard runtimeIsStaged else {
            fatalError(unstagedRuntimeMessage)
        }
        return .binaryTarget(name: "NuxBinary", path: localRuntimePath)
    case nil where runtimeIsStaged:
        return .binaryTarget(name: "NuxBinary", path: localRuntimePath)
    case nil, "0":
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

// The Nux machine's module runs an Experience from the plan a server
// compiled. It is linked into Nuxie on iOS whenever a machine library is
// available: a locally staged product or tests-only library at
// .artifacts/NuxMachine.xcframework, or a pinned release once published
// (UNIV-7665). Keeping the release pin directly in Package.swift (mirrored
// in Runtime/machine-artifact.json) ensures SwiftPM invalidates its manifest
// cache on every release pin update, matching Nux above.
// NuxMachine depends only on NuxEngine and NuxMachineBinary; standalone Nux
// and Nuxie depend on NuxEngine (and NuxMachine on iOS).
let localMachinePath = ".artifacts/NuxMachine.xcframework"
let localMachineURL = packageRoot.appendingPathComponent(localMachinePath)
let releasedMachineURL: String? = "https://github.com/nuxieai/nuxie-ios/releases/download/nux-machine-v0.12.0/NuxMachine.xcframework.zip"
let releasedMachineChecksum: String? = "5cb9cd446579247d4d57098a14c80e4d295d411455577f8304673cba0639026d"
let releasedMachineTargets: [String] = ["aarch64-apple-ios", "aarch64-apple-ios-sim"]
let unstagedMachineMessage = "No NuxMachine xcframework is staged at .artifacts/NuxMachine.xcframework. Stage one with `make stage-machine-xcframework NUX_MACHINE_XCFRAMEWORK=<path to a built NuxMachine.xcframework>`. NUX_MACHINE_USE_LOCAL=0 selects the pinned release machine instead."

func makeNuxMachineBinaryTarget() -> Target? {
    // Unset: a staged machine library wins when one exists (development);
    // otherwise the pinned release constants above (remain nil until a public
    // NuxMachine.xcframework.zip release is published and pinned in UNIV-7665).
    // 1 requires the stage; 0 selects the pinned release (or nil while unpinned).
    let localMachineSelection = ProcessInfo.processInfo.environment["NUX_MACHINE_USE_LOCAL"]
    let machineIsStaged = FileManager.default.fileExists(atPath: localMachineURL.path)
    switch localMachineSelection {
    case "1":
        guard machineIsStaged else {
            fatalError(unstagedMachineMessage)
        }
        return .binaryTarget(name: "NuxMachineBinary", path: localMachinePath)
    case nil where machineIsStaged:
        return .binaryTarget(name: "NuxMachineBinary", path: localMachinePath)
    case nil, "0":
        break
    default:
        fatalError("NUX_MACHINE_USE_LOCAL must be unset, 1 or 0")
    }

    guard let url = releasedMachineURL, !url.isEmpty,
          let checksum = releasedMachineChecksum, !checksum.isEmpty else {
        return nil
    }
    return .binaryTarget(
        name: "NuxMachineBinary",
        url: url,
        checksum: checksum
    )
}

func machineLocalSimSupportsX86_64(at bundleURL: URL) -> Bool {
    let infoPlistURL = bundleURL.appendingPathComponent("Info.plist")
    if let data = try? Data(contentsOf: infoPlistURL),
       let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
       let libraries = plist["AvailableLibraries"] as? [[String: Any]] {
        return libraries.contains { library in
            let platform = library["SupportedPlatform"] as? String
            let variant = library["SupportedPlatformVariant"] as? String
            let architectures = library["SupportedArchitectures"] as? [String] ?? []
            return platform == "ios" && variant == "simulator" && architectures.contains("x86_64")
        }
    }
    return FileManager.default.fileExists(
        atPath: bundleURL.appendingPathComponent("ios-arm64_x86_64-simulator").path
    ) || FileManager.default.fileExists(
        atPath: bundleURL.appendingPathComponent("ios-x86_64-simulator").path
    )
}

func machineRemoteSimSupportsX86_64() -> Bool {
    releasedMachineTargets.contains("x86_64-apple-ios")
}

let nuxMachineBinaryTarget = makeNuxMachineBinaryTarget()
let machineAvailable = nuxMachineBinaryTarget != nil
let machineUsesLocal = (ProcessInfo.processInfo.environment["NUX_MACHINE_USE_LOCAL"] != "0")
    && FileManager.default.fileExists(atPath: localMachineURL.path)
let machineSimSupportsX86_64: Bool = {
    guard machineAvailable else { return false }
    if machineUsesLocal {
        return machineLocalSimSupportsX86_64(at: localMachineURL)
    }
    // Remote archives are arm64-only unless their pinned targets list x86_64-apple-ios.
    return machineRemoteSimSupportsX86_64()
}()
let machineSwiftDefines: [SwiftSetting] = (machineAvailable ? [
    .define("NUX_MACHINE_ENABLED", .when(platforms: [.iOS])),
] : []) + (machineSimSupportsX86_64 ? [
    .define("NUX_MACHINE_SIM_X86_64", .when(platforms: [.iOS])),
] : [])
// The library says what it is by its headers: only the tests-only library
// carries the compiler's header.
let machineTestsOnly = machineUsesLocal && [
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
let machineTargets: [Target] = nuxMachineBinaryTarget.map { binaryTarget in
    [
        binaryTarget,
        .target(
            name: "NuxMachine",
            dependencies: [
                "NuxEngine",
                .target(name: "NuxMachineBinary", condition: .when(platforms: [.iOS])),
            ],
            path: "Sources/NuxMachine",
            exclude: ["BUILD.bazel"],
            swiftSettings: [
                .enableExperimentalFeature("StrictConcurrency"),
            ] + machineSwiftDefines
        ),
    ] + (machineTestsOnly ? [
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
            ] + machineSwiftDefines
        ),
    ] : [])
} ?? []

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
            ]
        ),
        .target(
            name: "Nux",
            dependencies: [
                "NuxEngine",
            ] + (machineAvailable ? [
                .target(name: "NuxMachine", condition: .when(platforms: [.iOS])),
            ] : []),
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
                .linkedFramework("Security", .when(platforms: [.iOS])),
            ]
        ),
        .target(
            name: "Nuxie",
            dependencies: [
                "NuxEngine",
                "Nux",
            ] + (machineAvailable ? [
                .target(name: "NuxMachine", condition: .when(platforms: [.iOS])),
            ] : []),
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
            dependencies: ["Nux"],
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
            ] + (machineAvailable ? [
                .target(name: "NuxMachine", condition: .when(platforms: [.iOS])),
            ] : []),
            path: "Tests/NuxieUnitTests",
            resources: [
                .process("Fixtures")
            ],
            swiftSettings: machineSwiftDefines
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
