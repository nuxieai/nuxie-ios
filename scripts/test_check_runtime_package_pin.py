#!/usr/bin/env python3
"""Unit tests for scripts/check-runtime-package-pin.py runtime and NuxMachine pin checks."""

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

def make_manifest(
    *,
    has_machine_target: bool = True,
    has_separate_machine_binary: bool = False,
    defines: list[str] | None = None,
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
    if has_machine_target:
        targets.append({"name": "NuxMachine", "type": "regular"})
    if has_separate_machine_binary:
        targets.append({"name": "NuxMachineBinary", "type": "binary"})
    return {"targets": targets}


class UnifiedMachineManifestTests(unittest.TestCase):
    def test_unified_manifest_passes(self):
        pin.verify_unified_machine_manifest(
            make_manifest(defines=["NUX_MACHINE_ENABLED", "NUX_MACHINE_SIM_X86_64"])
        )

    def test_rejects_separate_machine_binary_or_missing_defines(self):
        with self.assertRaises(SystemExit):
            pin.verify_unified_machine_manifest(
                make_manifest(
                    has_separate_machine_binary=True,
                    defines=["NUX_MACHINE_ENABLED", "NUX_MACHINE_SIM_X86_64"],
                )
            )
        with self.assertRaises(SystemExit):
            pin.verify_unified_machine_manifest(
                make_manifest(defines=["NUX_MACHINE_ENABLED"])
            )
        with self.assertRaises(SystemExit):
            pin.verify_unified_machine_manifest(
                make_manifest(
                    has_machine_target=False,
                    defines=["NUX_MACHINE_ENABLED", "NUX_MACHINE_SIM_X86_64"],
                )
            )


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
