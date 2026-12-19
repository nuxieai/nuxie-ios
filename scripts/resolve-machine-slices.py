#!/usr/bin/env python3
"""Resolve iOS device/simulator slice paths and purpose from NuxMachine.xcframework/Info.plist."""

import pathlib
import plistlib
import shlex
import sys


COMPILE_MODULEMAP = 'module NuxMachineCompileC {\n    header "nux_machine_compile.h"\n    export *\n}\n'


def _ensure_compile_headers(bundle: pathlib.Path, slice_id: str, headers_dir: pathlib.Path) -> str:
    modulemap = headers_dir / "module.modulemap"
    if modulemap.is_file() and "module NuxMachineCompileC" in modulemap.read_text(encoding="utf-8"):
        return headers_dir.as_posix()
    shim_dir = bundle.parent / ".nux-machine-compile-headers" / slice_id
    shim_dir.mkdir(parents=True, exist_ok=True)
    for header_name in ("nux_machine.h", "nux_machine_compile.h"):
        source = headers_dir / header_name
        target = shim_dir / header_name
        if source.is_file():
            if target.exists() or target.is_symlink():
                target.unlink()
            target.symlink_to(source.resolve())
    (shim_dir / "module.modulemap").write_text(COMPILE_MODULEMAP, encoding="utf-8")
    return shim_dir.as_posix()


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
    sim_h_dir = sim_h_root / "NuxMachineC" if (sim_h_root / "NuxMachineC" / "module.modulemap").is_file() else sim_h_root
    sim_l = f"{bundle.as_posix()}/{sim['LibraryIdentifier']}/{sim['LibraryPath']}"
    dev_h_root = pathlib.Path(f"{bundle.as_posix()}/{dev['LibraryIdentifier']}/{dev['HeadersPath']}")
    dev_h_dir = dev_h_root / "NuxMachineC" if (dev_h_root / "NuxMachineC" / "module.modulemap").is_file() else dev_h_root
    dev_l = f"{bundle.as_posix()}/{dev['LibraryIdentifier']}/{dev['LibraryPath']}"
    has_compiler = (
        (sim_h_dir / "nux_machine_compile.h").is_file()
        or (dev_h_dir / "nux_machine_compile.h").is_file()
    )
    if has_compiler:
        sim_h = _ensure_compile_headers(bundle, sim["LibraryIdentifier"], sim_h_dir)
        dev_h = _ensure_compile_headers(bundle, dev["LibraryIdentifier"], dev_h_dir)
    else:
        sim_h = sim_h_dir.as_posix()
        dev_h = dev_h_dir.as_posix()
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
