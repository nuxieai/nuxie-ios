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


def fail(message: str) -> None:
    raise SystemExit(f"runtime-package-pin: {message}")


def package_environment(local_selection=None, machine_selection="0"):
    environment = dict(os.environ)
    environment.pop("NUX_RUNTIME_USE_LOCAL", None)
    environment.pop("NUX_MACHINE_USE_LOCAL", None)
    if local_selection is not None:
        environment["NUX_RUNTIME_USE_LOCAL"] = local_selection
    if machine_selection is not None:
        environment["NUX_MACHINE_USE_LOCAL"] = machine_selection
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
            f"NUX_RUNTIME_USE_LOCAL={local_selection!r} "
            f"NUX_MACHINE_USE_LOCAL={machine_selection!r}"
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


def verify_unified_machine_manifest(manifest: dict) -> None:
    """Verify NuxMachine is wired directly to the unified NuxBinary on all iOS slices."""
    targets = {target.get("name"): target for target in manifest.get("targets", [])}
    if "NuxMachine" not in targets:
        fail("Package.swift must declare NuxMachine backed by the unified NuxBinary")
    if "NuxMachineBinary" in targets:
        fail("Package.swift must not declare a separate remote NuxMachineBinary")
    defines = nuxie_swift_defines(manifest)
    for required in ("NUX_MACHINE_ENABLED", "NUX_MACHINE_SIM_X86_64"):
        if required not in defines:
            fail(f"Package.swift must define {required} on iOS for the unified runtime")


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
    if version_match is None or tuple(map(int, version_match.groups())) < (0, 1, 0):
        fail("artifact-set must select a valid Nux runtime release (0.1.0 or newer)")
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
    if metadata["release"] != f"nux-apple-v{runtime_version}":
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
        or full_artifact.get("bundleName") != "Nux.xcframework"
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
        ios_artifact.get("archiveName") != "Nux-iOS.xcframework.zip"
        or ios_artifact.get("bundleName") != "Nux.xcframework"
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
    expected_prefix = f"/nuxieai/nux/releases/download/{metadata['release']}/"
    if (
        parsed_url.scheme != "https"
        or parsed_url.netloc != "github.com"
        or not parsed_url.path.startswith(expected_prefix)
        or not parsed_url.path.endswith(".zip")
        or parsed_url.query
        or parsed_url.fragment
    ):
        fail("URL is not an immutable nux release asset")

    def runtime_target(manifest: dict) -> dict:
        targets = [
            target
            for target in manifest.get("targets", [])
            if target.get("name") == "NuxBinary"
        ]
        if len(targets) != 1:
            fail("Package.swift must declare one NuxBinary target")
        return targets[0]

    def require_remote_target(manifest: dict) -> None:
        target = runtime_target(manifest)
        if target.get("type") != "binary" or target.get("path") is not None:
            fail("NUX_RUNTIME_USE_LOCAL=0 must select the pinned remote binary")
        if (
            target.get("url") != metadata["url"]
            or target.get("checksum") != metadata["checksum"]
        ):
            fail("Package.swift binary target differs from Runtime/artifact.json")

    package_root = pathlib.Path(__file__).resolve().parent.parent
    require_remote_target(dump_package(package_root, "0"))

    # Development uses the stage when one exists; customers get the pinned release.
    with tempfile.TemporaryDirectory(prefix="nux-runtime-package-pin-") as temporary:
        fixture_root = pathlib.Path(temporary)
        shutil.copy2(package_root / "Package.swift", fixture_root / "Package.swift")
        local_runtime = fixture_root / ".artifacts" / "Nux.xcframework"
        local_runtime.mkdir(parents=True)

        require_remote_target(dump_package(fixture_root, "0"))
        for selection in (None, "1"):
            local_target = runtime_target(dump_package(fixture_root, selection))
            if local_target.get("type") != "binary" or local_target.get("url") is not None:
                fail("default and explicit local selection must produce a local binary target")
            if pathlib.Path(local_target.get("path", "")).name != "Nux.xcframework":
                fail("local runtime selection did not use the staged XCFramework")

        require_dump_failure(
            fixture_root,
            "invalid",
            "NUX_RUNTIME_USE_LOCAL must be unset, 1 or 0",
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
            "No Nux xcframework is staged at .artifacts/Nux.xcframework.",
        )
        require_dump_failure(
            missing_fixture,
            "0",
            "No NuxMachine xcframework is staged at .artifacts/NuxMachine.xcframework.",
            machine_selection="1",
        )

    # Verify Package.swift wires NuxMachine directly onto the unified NuxBinary.
    verify_unified_machine_manifest(dump_package(package_root, "0", "0"))
    require_dump_failure(
        package_root,
        "0",
        "NUX_MACHINE_USE_LOCAL must be unset, 1 or 0",
        machine_selection="invalid",
    )

    print(f"Runtime package pin passed: {metadata['release']} URL and checksum are atomic")


if __name__ == "__main__":
    main()
