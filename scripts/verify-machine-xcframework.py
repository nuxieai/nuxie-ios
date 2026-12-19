#!/usr/bin/env python3
"""Check a NuxMachine.xcframework before it is staged.

The Nux machine's library comes in two purposes. The product library opens
the plan a server compiled and carries no compiler. The tests-only library
also carries the .pr compiler and a fixed stand-in world, with its header
nux_machine_compile.h. Its builder writes NuxMachine.metadata.json beside
the bundle; this check requires that file to name one of the two, the
bundle's headers to match it, and the bundle to hold one static library and
the NuxMachineC module for the device and the simulator.
"""

import json
import plistlib
import re
import sys
from pathlib import Path

SLICES = {("ios", ""): "device", ("ios", "simulator"): "simulator"}
PURPOSES = ("product", "tests-only")
COMPILER_HEADER = "nux_machine_compile.h"
REQUIRED_MACHINE_SYMBOLS = (
    "nux_machine_session_open_standalone",
    "nux_machine_take_round_refusal",
    "nux_machine_resume",
    "nux_machine_resource_count",
    "nux_machine_resource_info",
    "nux_machine_set_resource",
    "nux_machine_set_resource_json",
    "nux_machine_row_call_library",
    "nux_machine_verify_ed25519_strict",
    "nux_machine_verify_manifest_signature",
    "nux_machine_report_said",
    "nux_machine_held_copy",
    "nux_machine_taken_number",
    "nux_machine_call_arrival_json",
    "nux_machine_start_entry_client_reads",
    "nux_machine_presentation_begin_interactive",
    "nux_machine_presentation_scrub",
    "nux_machine_presentation_release",
    "nux_machine_presentation_force_settle_interactive",
    "nux_machine_presentation_begin_native_interactive",
    "nux_machine_presentation_end_native_interactive",
    "nux_machine_start_entry_surface",
    "nux_machine_is_waiting_web_surface",
    "nux_machine_effect_open_web_surface_route",
    "nux_machine_effect_open_web_surface_query",
    "nux_machine_effect_open_web_surface_param_count",
    "nux_machine_effect_open_web_surface_param",
    "nux_machine_effect_open_web_surface_state_count",
    "nux_machine_effect_open_web_surface_state_value",
    "nux_machine_web_surface_resume",
    "nux_machine_web_surface_cancel",
    "NUX_MACHINE_HOST_FAULT_ENGINE_DEADLINE",
    "NUX_MACHINE_ROW_OPEN_WEB_SURFACE",
    "NUX_MACHINE_ENTRY_SURFACE_CLIENT",
    "NUX_MACHINE_ENTRY_SURFACE_SERVER",
    "NUX_MACHINE_ENTRY_SURFACE_WEB",
    "NUX_MACHINE_WEB_RETURN_PUSH",
    "NUX_MACHINE_WEB_RETURN_REPLACE",
    "NUX_MACHINE_WEB_RETURN_GO",
)
REQUIRED_TESTS_ONLY_SYMBOLS = (
    "NUX_MACHINE_STDLIB_NAMESPACE_NUX",
)


def fail(message: str) -> None:
    print(f"NuxMachine.xcframework: {message}", file=sys.stderr)
    raise SystemExit(1)


def main() -> None:
    if len(sys.argv) != 3:
        fail("usage: verify-machine-xcframework.py <NuxMachine.xcframework> <NuxMachine.metadata.json>")
    bundle, metadata_path = Path(sys.argv[1]), Path(sys.argv[2])
    if bundle.name != "NuxMachine.xcframework" or not bundle.is_dir():
        fail(f"{bundle} is not a NuxMachine.xcframework directory")
    if not metadata_path.is_file():
        fail(f"its metadata file is missing: {metadata_path}")
    metadata = json.loads(metadata_path.read_text())
    purpose = metadata.get("purpose")
    if purpose not in PURPOSES:
        fail(f"its metadata says purpose {purpose!r}, not one of {PURPOSES}")
    if metadata.get("module") != "NuxMachineC":
        fail(f"its metadata names module {metadata.get('module')!r}, not 'NuxMachineC'")

    libraries = plistlib.loads((bundle / "Info.plist").read_bytes()).get("AvailableLibraries", [])
    found = {}
    for library in libraries:
        key = (library.get("SupportedPlatform"), library.get("SupportedPlatformVariant", ""))
        if key not in SLICES or key in found:
            fail(f"unexpected or repeated slice {library.get('LibraryIdentifier')}")
        if "arm64" not in library.get("SupportedArchitectures", []):
            fail(f"{library.get('LibraryIdentifier')} has no arm64 code")
        root = bundle / library["LibraryIdentifier"]
        if not (root / library["LibraryPath"]).is_file():
            fail(f"{library['LibraryIdentifier']} has no library {library['LibraryPath']}")
        headers_root = root / library.get("HeadersPath", "")
        if (headers_root / "module.modulemap").exists():
            fail(
                f"{library['LibraryIdentifier']} places module.modulemap directly under Headers/, "
                "which collides with Nux.xcframework in Xcode; nest headers under Headers/NuxMachineC/"
            )
        headers = headers_root / "NuxMachineC"
        header_file = headers / "nux_machine.h"
        if not header_file.is_file():
            fail(f"{library['LibraryIdentifier']} has no Headers/NuxMachineC/nux_machine.h")
        header_text = header_file.read_text()
        header_code = re.sub(r"//[^\n]*", "", re.sub(r"/\*.*?\*/", "", header_text, flags=re.DOTALL))
        missing = [
            sym
            for sym in REQUIRED_MACHINE_SYMBOLS
            if not re.search(
                rf"\b{re.escape(sym)}\s*\(" if sym.startswith("nux_machine_") else rf"\b{re.escape(sym)}\s*=",
                header_code,
            )
        ]
        if missing:
            fail(
                f"{library['LibraryIdentifier']} nux_machine.h is missing required symbols {missing}"
            )
        modulemap = headers / "module.modulemap"
        modulemap_text = modulemap.read_text() if modulemap.is_file() else ""
        has_valid_module = "module NuxMachineC" in modulemap_text or (
            purpose == "tests-only" and "module NuxMachineCompileC" in modulemap_text
        )
        if not has_valid_module:
            fail(f"{library['LibraryIdentifier']} has no module map declaring NuxMachineC")
        carries_compiler = (headers / COMPILER_HEADER).is_file() or (headers_root / COMPILER_HEADER).is_file()
        if carries_compiler != (purpose == "tests-only"):
            said = "carries" if carries_compiler else "lacks"
            fail(f"{library['LibraryIdentifier']} {said} {COMPILER_HEADER}, but its metadata says {purpose!r}")
        if carries_compiler:
            compile_header_text = (headers / COMPILER_HEADER).read_text()
            missing_compile = [sym for sym in REQUIRED_TESTS_ONLY_SYMBOLS if sym not in compile_header_text]
            if missing_compile:
                fail(
                    f"{library['LibraryIdentifier']} {COMPILER_HEADER} is missing {missing_compile}; "
                    "rebuild the tests-only NuxMachine.xcframework from nuxie-dev with the nux/* stdlib split "
                    "(UNIV-8656) and restage it with `make stage-machine-xcframework NUX_MACHINE_XCFRAMEWORK=<path>`"
                )
        found[key] = library["LibraryIdentifier"]
    if set(found) != set(SLICES):
        fail("it needs an iOS device slice and an iOS simulator slice")
    print(f"NuxMachine.xcframework: {purpose}, device and simulator slices, NuxMachineC module")


if __name__ == "__main__":
    main()
