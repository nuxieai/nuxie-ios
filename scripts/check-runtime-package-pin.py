#!/usr/bin/env python3

import json
import os
import pathlib
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.parse


ALLOWED_MACHINE_TARGETS = {
    "aarch64-apple-ios",
    "aarch64-apple-ios-sim",
    "x86_64-apple-ios",
}
REQUIRED_MACHINE_TARGETS = {
    "aarch64-apple-ios",
    "aarch64-apple-ios-sim",
}
RELEASE_TAG_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
RELEASED_MACHINE_TARGETS_RE = re.compile(
    r"^\s*let\s+releasedMachineTargets\s*:\s*\[String\]\s*=\s*(\[[^\]]*\])\s*$",
    re.MULTILINE,
)


def parse_released_machine_targets(package_swift_text: str) -> list[str]:
    matches = RELEASED_MACHINE_TARGETS_RE.findall(package_swift_text)
    if len(matches) != 1:
        fail("Package.swift must declare releasedMachineTargets: [String] once")
    raw_literal = matches[0]
    try:
        parsed = json.loads(raw_literal)
    except json.JSONDecodeError as error:
        fail(f"Package.swift releasedMachineTargets is not a plain string array literal: {error}")
    if not isinstance(parsed, list) or not all(isinstance(item, str) for item in parsed):
        fail("Package.swift releasedMachineTargets must contain only strings")
    return parsed


def fail(message: str) -> None:
    raise SystemExit(f"runtime-package-pin: {message}")


def package_environment(local_selection=None, machine_selection="0"):
    environment = dict(os.environ)
    environment.pop("NUXIE_RUNTIME_USE_LOCAL", None)
    environment.pop("PRIMER_MACHINE_USE_LOCAL", None)
    if local_selection is not None:
        environment["NUXIE_RUNTIME_USE_LOCAL"] = local_selection
    if machine_selection is not None:
        environment["PRIMER_MACHINE_USE_LOCAL"] = machine_selection
    return environment


def package_command(package_path: pathlib.Path) -> list[str]:
    return ["swift", "package", "dump-package", "--package-path", str(package_path)]


def dump_package(
    package_path: pathlib.Path, local_selection=None, machine_selection="0"
) -> dict:
    try:
        result = subprocess.run(
            package_command(package_path),
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=package_environment(local_selection, machine_selection),
        )
        return json.loads(result.stdout)
    except (subprocess.CalledProcessError, json.JSONDecodeError) as error:
        fail(f"cannot inspect Package.swift: {error}")


def require_dump_failure(
    package_path: pathlib.Path,
    local_selection,
    expected: str,
    machine_selection="0",
) -> None:
    result = subprocess.run(
        package_command(package_path),
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=package_environment(local_selection, machine_selection),
    )
    if result.returncode == 0 or expected not in result.stderr:
        fail(
            "Package.swift did not reject "
            f"NUXIE_RUNTIME_USE_LOCAL={local_selection!r} "
            f"PRIMER_MACHINE_USE_LOCAL={machine_selection!r}"
        )


def nuxie_swift_defines(manifest: dict) -> set[str]:
    defines: set[str] = set()
    for target in manifest.get("targets", []):
        if target.get("name") != "Nuxie":
            continue
        for setting in target.get("settings", []):
            kind = setting.get("kind", {})
            if isinstance(kind, dict) and "define" in kind:
                value = kind["define"]
                if isinstance(value, str):
                    defines.add(value)
                elif isinstance(value, dict):
                    name = value.get("_0") or value.get("name")
                    if isinstance(name, str):
                        defines.add(name)
    return defines


def validate_machine_metadata(machine_metadata: dict) -> bool:
    """Validate Runtime/machine-artifact.json and return True when pinned."""
    if not isinstance(machine_metadata, dict):
        fail("machine artifact metadata must be a JSON object")
    if set(machine_metadata) != {"release", "url", "checksum", "targets"}:
        fail("machine artifact metadata must contain only release, url, checksum, and targets")
    for key in ("release", "url", "checksum"):
        if not isinstance(machine_metadata[key], str):
            fail(f"machine artifact metadata {key} must be a string")
    targets = machine_metadata["targets"]
    if not isinstance(targets, list) or not all(isinstance(item, str) for item in targets):
        fail("machine artifact metadata targets must be a list of strings")

    populated = any(
        (
            bool(machine_metadata["release"]),
            bool(machine_metadata["url"]),
            bool(machine_metadata["checksum"]),
            bool(targets),
        )
    )
    if not populated:
        return False

    if not (
        machine_metadata["release"]
        and machine_metadata["url"]
        and machine_metadata["checksum"]
        and targets
    ):
        fail("machine-artifact.json must either leave release/url/checksum/targets empty or populate all four")
    release = machine_metadata["release"]
    if RELEASE_TAG_RE.fullmatch(release) is None or ".." in release:
        fail(f"machine-artifact.json release tag is invalid: {release!r}")
    if re.fullmatch(r"[0-9a-f]{64}", machine_metadata["checksum"]) is None:
        fail("machine-artifact.json checksum is not a lowercase SHA-256")

    parsed_url = urllib.parse.urlsplit(machine_metadata["url"])
    url_pattern = rf"^/nuxieai/[^/]+/releases/download/{re.escape(release)}/[^/]+\.zip$"
    if (
        parsed_url.scheme != "https"
        or parsed_url.netloc != "github.com"
        or re.fullmatch(url_pattern, parsed_url.path) is None
        or parsed_url.query
        or parsed_url.fragment
    ):
        fail("machine-artifact.json URL is not an immutable nuxieai GitHub release zip asset")

    if targets != sorted(set(targets)):
        fail("machine-artifact.json targets must be sorted and unique")
    unknown_targets = set(targets) - ALLOWED_MACHINE_TARGETS
    if unknown_targets:
        fail(f"machine-artifact.json contains unsupported targets: {sorted(unknown_targets)}")
    if not REQUIRED_MACHINE_TARGETS.issubset(targets):
        fail("machine-artifact.json targets must include aarch64-apple-ios and aarch64-apple-ios-sim")
    return True


def validate_machine_manifest(
    machine_metadata: dict,
    machine_manifest: dict,
    package_swift_text: str | None = None,
) -> None:
    """Verify dumped Package.swift manifest matches Runtime/machine-artifact.json."""
    pinned = validate_machine_metadata(machine_metadata)
    if package_swift_text is not None:
        declared_targets = parse_released_machine_targets(package_swift_text)
        if declared_targets != machine_metadata["targets"]:
            fail(
                "Package.swift releasedMachineTargets differs from "
                "Runtime/machine-artifact.json targets"
            )
    machine_targets = [
        target
        for target in machine_manifest.get("targets", [])
        if target.get("name") == "PrimerMachineBinary"
    ]
    defines = nuxie_swift_defines(machine_manifest)
    if pinned:
        if len(machine_targets) != 1:
            fail("Package.swift must declare one PrimerMachineBinary when machine-artifact.json is populated")
        target = machine_targets[0]
        if target.get("type") != "binary" or target.get("path") is not None:
            fail("PRIMER_MACHINE_USE_LOCAL=0 must select the pinned remote PrimerMachineBinary")
        if (
            target.get("url") != machine_metadata["url"]
            or target.get("checksum") != machine_metadata["checksum"]
        ):
            fail("Package.swift PrimerMachineBinary pin differs from Runtime/machine-artifact.json")
        if "PRIMER_MACHINE_ENABLED" not in defines:
            fail("Package.swift must define PRIMER_MACHINE_ENABLED when PrimerMachineBinary is pinned")
        expects_x86_64 = "x86_64-apple-ios" in machine_metadata["targets"]
        has_x86_64 = "PRIMER_MACHINE_SIM_X86_64" in defines
        if has_x86_64 != expects_x86_64:
            fail(
                "Package.swift PRIMER_MACHINE_SIM_X86_64 define disagrees with "
                "Runtime/machine-artifact.json targets"
            )
    else:
        if machine_targets:
            fail("Package.swift declares a pinned PrimerMachineBinary while Runtime/machine-artifact.json is empty")
        if "PRIMER_MACHINE_ENABLED" in defines or "PRIMER_MACHINE_SIM_X86_64" in defines:
            fail("Package.swift defines machine Swift flags while Runtime/machine-artifact.json is empty")


def write_machine_info_plist(bundle_root: pathlib.Path, sim_archs: list[str]) -> None:
    sim_id = (
        "ios-arm64_x86_64-simulator"
        if "x86_64" in sim_archs and "arm64" in sim_archs
        else "ios-x86_64-simulator"
        if sim_archs == ["x86_64"]
        else "ios-arm64-simulator"
    )
    bundle_root.mkdir(parents=True, exist_ok=True)
    plist = {
        "AvailableLibraries": [
            {
                "LibraryIdentifier": "ios-arm64",
                "LibraryPath": "libprimer_machine_capi.a",
                "HeadersPath": "Headers",
                "SupportedPlatform": "ios",
                "SupportedArchitectures": ["arm64"],
            },
            {
                "LibraryIdentifier": sim_id,
                "LibraryPath": "libprimer_machine_capi.a",
                "HeadersPath": "Headers",
                "SupportedPlatform": "ios",
                "SupportedPlatformVariant": "simulator",
                "SupportedArchitectures": sim_archs,
            },
        ],
        "CFBundlePackageType": "XFWK",
    }
    with open(bundle_root / "Info.plist", "wb") as handle:
        plistlib.dump(plist, handle)


def verify_machine_slice_detection(package_root: pathlib.Path) -> None:
    """Verify Package.swift detects arm64-only vs universal simulator slices for local and remote pins."""
    original_manifest = (package_root / "Package.swift").read_text(encoding="utf-8")
    with tempfile.TemporaryDirectory(prefix="nuxie-machine-package-pin-") as temporary:
        base = pathlib.Path(temporary)

        # 1. Local staged arm64-only XCFramework -> PRIMER_MACHINE_ENABLED only.
        local_arm64 = base / "local-arm64"
        local_arm64.mkdir()
        (local_arm64 / "Package.swift").write_text(original_manifest, encoding="utf-8")
        write_machine_info_plist(
            local_arm64 / ".artifacts" / "PrimerMachine.xcframework", ["arm64"]
        )
        arm64_defines = nuxie_swift_defines(dump_package(local_arm64, "0", "1"))
        if "PRIMER_MACHINE_ENABLED" not in arm64_defines or "PRIMER_MACHINE_SIM_X86_64" in arm64_defines:
            fail("arm64-only local PrimerMachine.xcframework must not define PRIMER_MACHINE_SIM_X86_64")

        # 2. Local staged universal XCFramework -> PRIMER_MACHINE_ENABLED + PRIMER_MACHINE_SIM_X86_64.
        local_uni = base / "local-universal"
        local_uni.mkdir()
        (local_uni / "Package.swift").write_text(original_manifest, encoding="utf-8")
        write_machine_info_plist(
            local_uni / ".artifacts" / "PrimerMachine.xcframework", ["arm64", "x86_64"]
        )
        uni_defines = nuxie_swift_defines(dump_package(local_uni, "0", "1"))
        if "PRIMER_MACHINE_ENABLED" not in uni_defines or "PRIMER_MACHINE_SIM_X86_64" not in uni_defines:
            fail("universal local PrimerMachine.xcframework must define PRIMER_MACHINE_SIM_X86_64")

        # 3. Invalid env selection, missing local stage, and unset customer path.
        missing_local = base / "missing-local"
        missing_local.mkdir()
        (missing_local / "Package.swift").write_text(original_manifest, encoding="utf-8")
        require_dump_failure(
            missing_local,
            "0",
            "PRIMER_MACHINE_USE_LOCAL must be unset, 1 or 0",
            machine_selection="invalid",
        )
        require_dump_failure(
            missing_local,
            "0",
            "No PrimerMachine xcframework is staged at .artifacts/PrimerMachine.xcframework.",
            machine_selection="1",
        )
        # Unstaged customer checkout with PRIMER_MACHINE_USE_LOCAL unset must match explicit 0.
        unstaged_customer = dump_package(missing_local, "0", None)
        unstaged_explicit = dump_package(missing_local, "0", "0")
        if nuxie_swift_defines(unstaged_customer) != nuxie_swift_defines(unstaged_explicit):
            fail("unset PRIMER_MACHINE_USE_LOCAL disagreed with PRIMER_MACHINE_USE_LOCAL=0 when unstaged")

        # 4. Synthetic pinned remote manifests (arm64-only vs universal) read releasedMachineTargets
        # directly without any Runtime/machine-artifact.json fallback file.
        fake_url = "https://github.com/nuxieai/nuxie-ios/releases/download/primer-machine-v0.0.1/PrimerMachine.xcframework.zip"
        fake_checksum = "a" * 64
        for name, targets, expect_x86_64 in (
            ("remote-arm64", ["aarch64-apple-ios", "aarch64-apple-ios-sim"], False),
            ("remote-universal", ["aarch64-apple-ios", "aarch64-apple-ios-sim", "x86_64-apple-ios"], True),
        ):
            fixture = base / name
            fixture.mkdir(parents=True)
            patched, url_count = re.subn(
                r"let releasedMachineURL: String\? = .*",
                f'let releasedMachineURL: String? = "{fake_url}"',
                original_manifest,
                count=1,
            )
            patched, checksum_count = re.subn(
                r"let releasedMachineChecksum: String\? = .*",
                f'let releasedMachineChecksum: String? = "{fake_checksum}"',
                patched,
                count=1,
            )
            swift_targets = ", ".join(f'"{t}"' for t in targets)
            patched, targets_count = re.subn(
                r"let releasedMachineTargets: \[String\] = .*",
                f"let releasedMachineTargets: [String] = [{swift_targets}]",
                patched,
                count=1,
            )
            if (url_count, checksum_count, targets_count) != (1, 1, 1):
                fail("Package.swift release pin constants could not be patched cleanly")
            (fixture / "Package.swift").write_text(patched, encoding="utf-8")
            pin_doc = {
                "release": "primer-machine-v0.0.1",
                "url": fake_url,
                "checksum": fake_checksum,
                "targets": targets,
            }
            for selection in ("0", None):
                manifest = dump_package(fixture, "0", selection)
                validate_machine_manifest(pin_doc, manifest, package_swift_text=patched)
                has_x86_64 = "PRIMER_MACHINE_SIM_X86_64" in nuxie_swift_defines(manifest)
                if has_x86_64 != expect_x86_64:
                    fail(
                        f"synthetic {name} fixture (PRIMER_MACHINE_USE_LOCAL={selection!r}) "
                        f"produced unexpected PRIMER_MACHINE_SIM_X86_64={has_x86_64}"
                    )


def validate_luau_bytecode_bounds(artifact_set: dict) -> tuple[int, int]:
    bounds: dict[str, int] = {}
    for key in ("luauBytecodeVersionMin", "luauBytecodeVersionMax"):
        if key not in artifact_set:
            fail(f"artifact-set is missing {key}")
        value = artifact_set[key]
        if not isinstance(value, int) or isinstance(value, bool) or not (1 <= value <= 255):
            fail(f"artifact-set {key} must be an integer in 1..255")
        bounds[key] = value
    min_version = bounds["luauBytecodeVersionMin"]
    max_version = bounds["luauBytecodeVersionMax"]
    if min_version > max_version:
        fail(
            "artifact-set luauBytecodeVersionMin "
            f"({min_version}) must be <= luauBytecodeVersionMax ({max_version})"
        )
    return min_version, max_version


def validate_artifact_set(artifact_set: object, metadata: dict) -> None:
    if not isinstance(artifact_set, dict):
        fail("artifact-set must be a JSON object")
    schema_version = artifact_set.get("schemaVersion")
    if (
        not isinstance(schema_version, int)
        or isinstance(schema_version, bool)
        or schema_version not in (6, 7)
    ):
        fail("artifact-set schemaVersion must be 6 or 7")
    source_revision = artifact_set.get("buildSourceRevision")
    release_revision = artifact_set.get("releaseRevision")
    build_inputs_hash = artifact_set.get("buildInputsHash")
    runtime_version = artifact_set.get("runtimeVersion")
    fingerprint = artifact_set.get("contractFingerprint")
    version_match = re.fullmatch(r"([0-9]+)\.([0-9]+)\.([0-9]+)", str(runtime_version))
    if version_match is None or tuple(map(int, version_match.groups())) < (0, 5, 0):
        fail("artifact-set must select the slim runtime release (0.5.0 or newer)")
    if (
        not isinstance(source_revision, str)
        or re.fullmatch(r"[0-9a-f]{40}", source_revision) is None
    ):
        fail("artifact-set buildSourceRevision is not a 40-char git revision")
    if release_revision != source_revision:
        fail("artifact-set releaseRevision differs from buildSourceRevision")
    if (
        not isinstance(build_inputs_hash, str)
        or re.fullmatch(r"[0-9a-f]{64}", build_inputs_hash) is None
    ):
        fail("artifact-set buildInputsHash is not a lowercase SHA-256")
    if (
        not isinstance(fingerprint, str)
        or re.fullmatch(r"[0-9a-f]{64}", fingerprint) is None
    ):
        fail("artifact-set fingerprint is not a lowercase SHA-256")
    if artifact_set.get("runtimeIdentity") != f"{runtime_version}@{source_revision}":
        fail("artifact-set runtime identity is inconsistent")
    if metadata["release"] != f"apple-runtime-v{runtime_version}":
        fail("artifact-set runtime version differs from release tag")
    validate_luau_bytecode_bounds(artifact_set)
    artifacts = artifact_set.get("artifacts")
    if (
        not isinstance(artifacts, list)
        or not all(isinstance(artifact, dict) for artifact in artifacts)
        or [artifact.get("kind") for artifact in artifacts]
        != [
            "full-apple",
            "ios-only",
        ]
    ):
        fail("artifact-set must contain ordered full-apple and ios-only artifacts")
    full_artifacts = [
        artifact
        for artifact in artifacts
        if artifact.get("kind") == "full-apple"
    ]
    if len(full_artifacts) != 1:
        fail("artifact-set must contain one full-apple artifact")
    full_artifact = full_artifacts[0]
    if (
        full_artifact.get("archiveName") != pathlib.PurePosixPath(metadata["url"]).name
        or full_artifact.get("bundleName") != "NuxieRuntime.xcframework"
        or full_artifact.get("swiftPackageChecksum") != metadata["checksum"]
    ):
        fail("artifact-set full-apple artifact differs from the package pin")
    if set(full_artifact.get("targets", [])) != {
        "aarch64-apple-darwin",
        "aarch64-apple-ios",
        "aarch64-apple-ios-sim",
        "x86_64-apple-darwin",
        "x86_64-apple-ios",
    }:
        fail("artifact-set full-apple target matrix is incomplete")
    ios_artifact = artifacts[1]
    if (
        ios_artifact.get("archiveName") != "NuxieRuntime-iOS.xcframework.zip"
        or ios_artifact.get("bundleName") != "NuxieRuntime.xcframework"
        or re.fullmatch(r"[0-9a-f]{64}", str(ios_artifact.get("swiftPackageChecksum"))) is None
    ):
        fail("artifact-set iOS-only artifact is incomplete")
    if set(ios_artifact.get("targets", [])) != {
        "aarch64-apple-ios",
        "aarch64-apple-ios-sim",
        "x86_64-apple-ios",
    }:
        fail("artifact-set iOS-only target matrix is incomplete")
    if ios_artifact.get("swiftPackageChecksum") == metadata["checksum"]:
        fail("full-apple and iOS-only archives must have distinct checksums")


def main(argv=None) -> None:
    args = sys.argv[1:] if argv is None else argv
    if len(args) != 1:
        fail("usage: check-runtime-package-pin.py Runtime/artifact.json")

    metadata_path = pathlib.Path(args[0])
    try:
        metadata = json.loads(metadata_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        fail(f"cannot read {metadata_path}: {error}")

    if set(metadata) != {"release", "url", "checksum"}:
        fail("artifact metadata must contain only release, url, and checksum")
    if not all(isinstance(metadata[key], str) for key in metadata):
        fail("artifact metadata values must be strings")
    if re.fullmatch(r"[0-9a-f]{64}", metadata["checksum"]) is None:
        fail("checksum is not a lowercase SHA-256")

    artifact_set_path = metadata_path.with_name("artifact-set.json")
    try:
        artifact_set = json.loads(artifact_set_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        fail(f"cannot read {artifact_set_path}: {error}")
    validate_artifact_set(artifact_set, metadata)

    parsed_url = urllib.parse.urlsplit(metadata["url"])
    expected_prefix = f"/nuxieai/nuxie-runtime/releases/download/{metadata['release']}/"
    if (
        parsed_url.scheme != "https"
        or parsed_url.netloc != "github.com"
        or not parsed_url.path.startswith(expected_prefix)
        or not parsed_url.path.endswith(".zip")
        or parsed_url.query
        or parsed_url.fragment
    ):
        fail("URL is not an immutable nuxie-runtime release asset")

    def runtime_target(manifest: dict) -> dict:
        targets = [
            target
            for target in manifest.get("targets", [])
            if target.get("name") == "NuxieRuntimeBinary"
        ]
        if len(targets) != 1:
            fail("Package.swift must declare one NuxieRuntimeBinary target")
        return targets[0]

    def require_remote_target(manifest: dict) -> None:
        target = runtime_target(manifest)
        if target.get("type") != "binary" or target.get("path") is not None:
            fail("NUXIE_RUNTIME_USE_LOCAL=0 must select the pinned remote binary")
        if (
            target.get("url") != metadata["url"]
            or target.get("checksum") != metadata["checksum"]
        ):
            fail("Package.swift binary target differs from Runtime/artifact.json")

    package_root = pathlib.Path(__file__).resolve().parent.parent
    require_remote_target(dump_package(package_root, "0"))

    # Development uses the stage when one exists; customers get the pinned release.
    with tempfile.TemporaryDirectory(prefix="nuxie-runtime-package-pin-") as temporary:
        fixture_root = pathlib.Path(temporary)
        shutil.copy2(package_root / "Package.swift", fixture_root / "Package.swift")
        local_runtime = fixture_root / ".artifacts" / "NuxieRuntime.xcframework"
        local_runtime.mkdir(parents=True)

        require_remote_target(dump_package(fixture_root, "0"))
        for selection in (None, "1"):
            local_target = runtime_target(dump_package(fixture_root, selection))
            if local_target.get("type") != "binary" or local_target.get("url") is not None:
                fail("default and explicit local selection must produce a local binary target")
            if pathlib.Path(local_target.get("path", "")).name != "NuxieRuntime.xcframework":
                fail("local runtime selection did not use the staged XCFramework")

        require_dump_failure(
            fixture_root,
            "invalid",
            "NUXIE_RUNTIME_USE_LOCAL must be unset, 1 or 0",
        )
        missing_fixture = fixture_root / "missing-local"
        missing_fixture.mkdir()
        shutil.copy2(package_root / "Package.swift", missing_fixture / "Package.swift")
        # A SwiftPM customer never stages a runtime and never sets the variable:
        # it must resolve the pinned release, not stop.
        require_remote_target(dump_package(missing_fixture))
        require_dump_failure(
            missing_fixture,
            "1",
            "No NuxieRuntime xcframework is staged at .artifacts/NuxieRuntime.xcframework.",
        )

    # Also verify Package.swift's pinned PrimerMachine target stays in lockstep with
    # Runtime/machine-artifact.json so SwiftPM manifest caching never drifts.
    machine_metadata_path = metadata_path.with_name("machine-artifact.json")
    try:
        machine_metadata = json.loads(machine_metadata_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        fail(f"cannot read {machine_metadata_path}: {error}")

    package_swift_text = (package_root / "Package.swift").read_text(encoding="utf-8")
    machine_manifest = dump_package(package_root, "0", "0")
    validate_machine_manifest(machine_metadata, machine_manifest, package_swift_text=package_swift_text)
    verify_machine_slice_detection(package_root)

    print(f"Runtime package pin passed: {metadata['release']} URL and checksum are atomic")


if __name__ == "__main__":
    main()
