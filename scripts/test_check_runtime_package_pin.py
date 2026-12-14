#!/usr/bin/env python3
"""Unit tests for scripts/check-runtime-package-pin.py runtime and PrimerMachine pin checks."""

from __future__ import annotations

import copy
import importlib.util
import json
import pathlib
import unittest


SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parent


def load_pin_module():
    spec = importlib.util.spec_from_file_location(
        "check_runtime_package_pin",
        SCRIPTS_DIR / "check-runtime-package-pin.py",
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load check-runtime-package-pin.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


pin = load_pin_module()

FAKE_RELEASE = "primer-machine-v1.0.0"
FAKE_URL = f"https://github.com/nuxieai/nuxie-ios/releases/download/{FAKE_RELEASE}/PrimerMachine.xcframework.zip"
FAKE_CHECKSUM = "a" * 64
ARM64_TARGETS = ["aarch64-apple-ios", "aarch64-apple-ios-sim"]
UNIVERSAL_TARGETS = ["aarch64-apple-ios", "aarch64-apple-ios-sim", "x86_64-apple-ios"]


def make_manifest(
    url: str | None = None,
    checksum: str | None = None,
    defines: list[str] | None = None,
    path: str | None = None,
) -> dict:
    targets: list[dict] = [
        {
            "name": "Nuxie",
            "settings": [
                {"kind": {"define": {"_0": name}}, "tool": "swift"}
                for name in (defines or [])
            ],
        }
    ]
    if url is not None or path is not None:
        entry: dict = {"name": "PrimerMachineBinary", "type": "binary"}
        if url is not None:
            entry["url"] = url
        if checksum is not None:
            entry["checksum"] = checksum
        if path is not None:
            entry["path"] = path
        targets.append(entry)
    return {"targets": targets}


class MachinePinValidationTests(unittest.TestCase):
    def test_unpinned_empty_metadata_and_manifest_pass(self):
        metadata = {"release": "", "url": "", "checksum": "", "targets": []}
        self.assertFalse(pin.validate_machine_metadata(metadata))
        pin.validate_machine_manifest(metadata, make_manifest())

    def test_unpinned_metadata_rejects_unexpected_binary_target_or_defines(self):
        metadata = {"release": "", "url": "", "checksum": "", "targets": []}
        with self.assertRaises(SystemExit):
            pin.validate_machine_manifest(
                metadata,
                make_manifest(url=FAKE_URL, checksum=FAKE_CHECKSUM, defines=["PRIMER_MACHINE_ENABLED"]),
            )
        with self.assertRaises(SystemExit):
            pin.validate_machine_manifest(
                metadata,
                make_manifest(defines=["PRIMER_MACHINE_ENABLED"]),
            )

    def test_partial_pin_is_rejected(self):
        for partial in (
            {"release": FAKE_RELEASE, "url": "", "checksum": "", "targets": []},
            {"release": FAKE_RELEASE, "url": FAKE_URL, "checksum": "", "targets": ARM64_TARGETS},
            {"release": FAKE_RELEASE, "url": FAKE_URL, "checksum": FAKE_CHECKSUM, "targets": []},
            {"release": "", "url": FAKE_URL, "checksum": FAKE_CHECKSUM, "targets": ARM64_TARGETS},
        ):
            with self.subTest(partial=partial), self.assertRaises(SystemExit):
                pin.validate_machine_metadata(partial)

    def test_pinned_arm64_only_manifest_passes_and_rejects_x86_64_define(self):
        metadata = {
            "release": FAKE_RELEASE,
            "url": FAKE_URL,
            "checksum": FAKE_CHECKSUM,
            "targets": ARM64_TARGETS,
        }
        self.assertTrue(pin.validate_machine_metadata(metadata))
        pin.validate_machine_manifest(
            metadata,
            make_manifest(url=FAKE_URL, checksum=FAKE_CHECKSUM, defines=["PRIMER_MACHINE_ENABLED"]),
        )
        with self.assertRaises(SystemExit):
            pin.validate_machine_manifest(
                metadata,
                make_manifest(
                    url=FAKE_URL,
                    checksum=FAKE_CHECKSUM,
                    defines=["PRIMER_MACHINE_ENABLED", "PRIMER_MACHINE_SIM_X86_64"],
                ),
            )

    def test_pinned_universal_manifest_requires_x86_64_define(self):
        metadata = {
            "release": FAKE_RELEASE,
            "url": FAKE_URL,
            "checksum": FAKE_CHECKSUM,
            "targets": UNIVERSAL_TARGETS,
        }
        pin.validate_machine_manifest(
            metadata,
            make_manifest(
                url=FAKE_URL,
                checksum=FAKE_CHECKSUM,
                defines=["PRIMER_MACHINE_ENABLED", "PRIMER_MACHINE_SIM_X86_64"],
            ),
        )
        with self.assertRaises(SystemExit):
            pin.validate_machine_manifest(
                metadata,
                make_manifest(url=FAKE_URL, checksum=FAKE_CHECKSUM, defines=["PRIMER_MACHINE_ENABLED"]),
            )

    def test_mismatched_url_checksum_or_invalid_targets_are_rejected(self):
        metadata = {
            "release": FAKE_RELEASE,
            "url": FAKE_URL,
            "checksum": FAKE_CHECKSUM,
            "targets": ARM64_TARGETS,
        }
        with self.assertRaises(SystemExit):
            pin.validate_machine_manifest(
                metadata,
                make_manifest(url=FAKE_URL, checksum="b" * 64, defines=["PRIMER_MACHINE_ENABLED"]),
            )
        with self.assertRaises(SystemExit):
            pin.validate_machine_metadata({**metadata, "url": "https://example.com/bad.zip"})
        with self.assertRaises(SystemExit):
            pin.validate_machine_metadata({**metadata, "checksum": "not-a-sha"})
        with self.assertRaises(SystemExit):
            pin.validate_machine_metadata({**metadata, "targets": ["aarch64-apple-ios"]})
        with self.assertRaises(SystemExit):
            pin.validate_machine_metadata({**metadata, "targets": list(reversed(ARM64_TARGETS))})
        for bad_release in ("v1..2", "../escape", "bad/slash"):
            with self.subTest(bad_release=bad_release), self.assertRaises(SystemExit):
                pin.validate_machine_metadata({**metadata, "release": bad_release})

    def test_package_swift_released_machine_targets_must_match_metadata_in_both_states(self):
        unpinned_meta = {"release": "", "url": "", "checksum": "", "targets": []}
        pin.validate_machine_manifest(
            unpinned_meta,
            make_manifest(),
            package_swift_text="let releasedMachineTargets: [String] = []\n",
        )
        with self.assertRaises(SystemExit):
            pin.validate_machine_manifest(
                unpinned_meta,
                make_manifest(),
                package_swift_text='let releasedMachineTargets: [String] = ["aarch64-apple-ios"]\n',
            )

        pinned_meta = {
            "release": FAKE_RELEASE,
            "url": FAKE_URL,
            "checksum": FAKE_CHECKSUM,
            "targets": ARM64_TARGETS,
        }
        pin.validate_machine_manifest(
            pinned_meta,
            make_manifest(url=FAKE_URL, checksum=FAKE_CHECKSUM, defines=["PRIMER_MACHINE_ENABLED"]),
            package_swift_text='let releasedMachineTargets: [String] = ["aarch64-apple-ios", "aarch64-apple-ios-sim"]\n',
        )
        with self.assertRaises(SystemExit):
            pin.validate_machine_manifest(
                pinned_meta,
                make_manifest(url=FAKE_URL, checksum=FAKE_CHECKSUM, defines=["PRIMER_MACHINE_ENABLED"]),
                package_swift_text='let releasedMachineTargets: [String] = ["aarch64-apple-ios", "aarch64-apple-ios-sim", "x86_64-apple-ios"]\n',
            )
        with self.assertRaises(SystemExit):
            pin.parse_released_machine_targets("// missing declaration\n")


class ArtifactSetValidationTests(unittest.TestCase):
    def setUp(self):
        self.metadata = json.loads((REPO_ROOT / "Runtime/artifact.json").read_text(encoding="utf-8"))
        self.artifact_set = json.loads((REPO_ROOT / "Runtime/artifact-set.json").read_text(encoding="utf-8"))

    def test_committed_artifact_set_passes_validation(self):
        pin.validate_artifact_set(self.artifact_set, self.metadata)
        min_version, max_version = pin.validate_luau_bytecode_bounds(self.artifact_set)
        self.assertGreaterEqual(min_version, 1)
        self.assertLessEqual(min_version, max_version)

    def test_accepts_ordered_luau_bytecode_bounds(self):
        for min_version, max_version in ((1, 1), (3, 11), (6, 6), (3, 13), (1, 255), (255, 255)):
            with self.subTest(min_version=min_version, max_version=max_version):
                candidate = copy.deepcopy(self.artifact_set)
                candidate["luauBytecodeVersionMin"] = min_version
                candidate["luauBytecodeVersionMax"] = max_version
                pin.validate_artifact_set(candidate, self.metadata)
                self.assertEqual(
                    pin.validate_luau_bytecode_bounds(candidate),
                    (min_version, max_version),
                )

    def test_rejects_missing_luau_bytecode_bounds(self):
        for keys in (
            ("luauBytecodeVersionMin",),
            ("luauBytecodeVersionMax",),
            ("luauBytecodeVersionMin", "luauBytecodeVersionMax"),
        ):
            with self.subTest(keys=keys):
                candidate = copy.deepcopy(self.artifact_set)
                for key in keys:
                    del candidate[key]
                with self.assertRaises(SystemExit) as raised:
                    pin.validate_artifact_set(candidate, self.metadata)
                self.assertIn("missing", str(raised.exception))

    def test_rejects_bool_non_int_and_out_of_range_luau_bytecode_bounds(self):
        invalid_values = (True, False, None, 0, -1, -3, 256, 1000, 3.0, 11.5, "3", [3], {"min": 3})
        for field in ("luauBytecodeVersionMin", "luauBytecodeVersionMax"):
            for value in invalid_values:
                with self.subTest(field=field, value=value):
                    candidate = copy.deepcopy(self.artifact_set)
                    candidate[field] = value
                    with self.assertRaises(SystemExit) as raised:
                        pin.validate_artifact_set(candidate, self.metadata)
                    self.assertIn(f"{field} must be an integer in 1..255", str(raised.exception))

    def test_rejects_inverted_luau_bytecode_bounds(self):
        for min_version, max_version in ((4, 3), (12, 11), (2, 1)):
            with self.subTest(min_version=min_version, max_version=max_version):
                candidate = copy.deepcopy(self.artifact_set)
                candidate["luauBytecodeVersionMin"] = min_version
                candidate["luauBytecodeVersionMax"] = max_version
                with self.assertRaises(SystemExit) as raised:
                    pin.validate_artifact_set(candidate, self.metadata)
                self.assertIn("must be <=", str(raised.exception))

    def test_rejects_non_object_or_non_int_schema_version(self):
        with self.assertRaises(SystemExit):
            pin.validate_artifact_set([], self.metadata)
        for good_schema in (6, 7):
            with self.subTest(good_schema=good_schema):
                candidate = copy.deepcopy(self.artifact_set)
                candidate["schemaVersion"] = good_schema
                pin.validate_artifact_set(candidate, self.metadata)
        for bad_schema in (6.0, 7.0, True, "6", "7", 5, 8):
            with self.subTest(bad_schema=bad_schema):
                candidate = copy.deepcopy(self.artifact_set)
                candidate["schemaVersion"] = bad_schema
                with self.assertRaises(SystemExit):
                    pin.validate_artifact_set(candidate, self.metadata)


if __name__ == "__main__":
    unittest.main()
