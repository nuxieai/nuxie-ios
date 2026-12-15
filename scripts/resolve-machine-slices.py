#!/usr/bin/env python3
"""Resolve iOS device/simulator slice paths and purpose from NuxMachine.xcframework/Info.plist."""

import pathlib
import plistlib
import shlex
import sys


def resolve(bundle: pathlib.Path) -> dict:
    info_plist = bundle / "Info.plist"
    if not info_plist.is_file():
        raise SystemExit(f"NuxMachine.xcframework is missing Info.plist: {bundle}")
    libs = plistlib.loads(info_plist.read_bytes()).get("AvailableLibraries", [])
    sim = next(
        (l for l in libs if l.get("SupportedPlatform") == "ios" and l.get("SupportedPlatformVariant") == "simulator"),
        None,
    )
    dev = next(
        (l for l in libs if l.get("SupportedPlatform") == "ios" and not l.get("SupportedPlatformVariant")),
        None,
    )
    if sim is None or dev is None:
        raise SystemExit("NuxMachine.xcframework must contain iOS device and simulator slices")
    sim_h_root = pathlib.Path(f"{bundle.as_posix()}/{sim['LibraryIdentifier']}/{sim['HeadersPath']}")
    sim_h = (sim_h_root / "NuxMachineC").as_posix() if (sim_h_root / "NuxMachineC" / "module.modulemap").is_file() else sim_h_root.as_posix()
    sim_l = f"{bundle.as_posix()}/{sim['LibraryIdentifier']}/{sim['LibraryPath']}"
    dev_h_root = pathlib.Path(f"{bundle.as_posix()}/{dev['LibraryIdentifier']}/{dev['HeadersPath']}")
    dev_h = (dev_h_root / "NuxMachineC").as_posix() if (dev_h_root / "NuxMachineC" / "module.modulemap").is_file() else dev_h_root.as_posix()
    dev_l = f"{bundle.as_posix()}/{dev['LibraryIdentifier']}/{dev['LibraryPath']}"
    has_compiler = (
        (pathlib.Path(sim_h) / "nux_machine_compile.h").is_file()
        or (pathlib.Path(dev_h) / "nux_machine_compile.h").is_file()
    )
    sim_has_x86_64 = "x86_64" in sim.get("SupportedArchitectures", [])
    return {
        "sim_h": sim_h,
        "sim_l": sim_l,
        "dev_h": dev_h,
        "dev_l": dev_l,
        "purpose": "tests-only" if has_compiler else "product",
        "sim_has_x86_64": sim_has_x86_64,
    }


def main() -> None:
    if len(sys.argv) == 3 and sys.argv[1] == "--purpose":
        info = resolve(pathlib.Path(sys.argv[2]))
        print(info["purpose"])
        return
    if len(sys.argv) != 2:
        raise SystemExit("usage: resolve-machine-slices.py [--purpose] <NuxMachine.xcframework>")
    info = resolve(pathlib.Path(sys.argv[1]))
    print(f"SIM_HEADERS={shlex.quote(info['sim_h'])}")
    print(f"SIM_LIB={shlex.quote(info['sim_l'])}")
    print(f"DEV_HEADERS={shlex.quote(info['dev_h'])}")
    print(f"DEV_LIB={shlex.quote(info['dev_l'])}")
    print(f"MACHINE={'YES' if info['purpose'] == 'tests-only' else 'NO'}")
    print(f"SIM_X86_64_COND={shlex.quote('NUX_MACHINE_ENABLED NUX_MACHINE_SIM_X86_64') if info['sim_has_x86_64'] else ''}")
    print(f"SIM_X86_64_LDFLAG={shlex.quote('$(SRCROOT)/' + info['sim_l'] + ' $(NUX_MACHINE_FORCE_LOAD)') if info['sim_has_x86_64'] else ''}")


if __name__ == "__main__":
    main()
