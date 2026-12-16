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
import sys
from pathlib import Path

SLICES = {("ios", ""): "device", ("ios", "simulator"): "simulator"}
PURPOSES = ("product", "tests-only")
COMPILER_HEADER = "nux_machine_compile.h"
REQUIRED_MACHINE_SYMBOLS = (
    "nux_machine_report_said",
    "nux_machine_held_copy",
    "nux_machine_taken_number",
    "nux_machine_call_arrival_json",
    "nux_machine_start_entry_client_reads",
    "nux_machine_move_scrub",
    "nux_machine_move_release",
    "nux_machine_session_open_standalone",
    "nux_machine_set_outbox_limits",
    "NUX_MACHINE_HOST_FAULT_ENGINE_DEADLINE",
    "NUX_MACHINE_OUTBOX_FULL",
    "NUX_MACHINE_OUTBOX_ENTRY_TOO_LARGE",
    "NUX_MACHINE_SERVER_UNAVAILABLE",
)
FORBIDDEN_MACHINE_SYMBOLS = (
    "NUX_MACHINE_TOO_MUCH_UNSAID",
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
        missing = [sym for sym in REQUIRED_MACHINE_SYMBOLS if sym not in header_text]
        if missing:
            fail(
                f"{library['LibraryIdentifier']} nux_machine.h is missing required symbols {missing}"
            )
        forbidden = [sym for sym in FORBIDDEN_MACHINE_SYMBOLS if sym in header_text]
        if forbidden:
            fail(
                f"{library['LibraryIdentifier']} nux_machine.h still defines removed symbols {forbidden}"
            )
        modulemap = headers / "module.modulemap"
        if not modulemap.is_file() or "module NuxMachineC" not in modulemap.read_text():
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
