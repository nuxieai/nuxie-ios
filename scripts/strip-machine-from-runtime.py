#!/usr/bin/env python3
"""Create a tests-only engine-only view of Nux.xcframework without NuxMachineC.

Used ONLY when a local tests-only NuxMachine.xcframework (carrying the .pr
compiler and its own single machine session table) is staged alongside the
unified Nux.xcframework. Production builds never invoke this script.
"""

from __future__ import annotations

import pathlib
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile


PLATFORM_INFO = {
    ("ios", ""): ("ios", "15.0"),
    ("ios", "simulator"): ("ios-simulator", "15.0"),
    ("macos", ""): ("macos", "12.0"),
}


def strip_modulemap(text: str) -> str:
    stripped = re.sub(
        r"\n*module\s+NuxMachineC\s*\{[^{}]*\}\s*",
        "\n",
        text,
        flags=re.MULTILINE,
    ).strip()
    return stripped + "\n"


def localize_machine_symbols(
    archive: pathlib.Path,
    output: pathlib.Path,
    platform_name: str,
    min_version: str,
) -> None:
    nm_tool = shutil.which("nm-classic") or subprocess.check_output(
        ["xcrun", "--find", "nm"], text=True
    ).strip()
    archs = subprocess.check_output(
        ["xcrun", "lipo", "-archs", str(archive)], text=True
    ).split()
    with tempfile.TemporaryDirectory(prefix="nux-strip-machine-") as tmp:
        tmp_dir = pathlib.Path(tmp)
        thin_outputs: list[pathlib.Path] = []
        for arch in archs:
            thin_in = tmp_dir / f"in-{arch}.a"
            if len(archs) == 1:
                shutil.copy2(archive, thin_in)
            else:
                subprocess.run(
                    ["xcrun", "lipo", str(archive), "-thin", arch, "-output", str(thin_in)],
                    check=True,
                )
            syms = subprocess.check_output([nm_tool, "-gjU", str(thin_in)], text=True).splitlines()
            machine_syms = sorted({s.strip() for s in syms if s.strip().startswith("_nux_machine_")})
            if not machine_syms:
                thin_outputs.append(thin_in)
                continue
            hide_list = tmp_dir / f"hide-{arch}.txt"
            hide_list.write_text("\n".join(machine_syms) + "\n", encoding="utf-8")
            obj_out = tmp_dir / f"out-{arch}.o"
            subprocess.run(
                [
                    "xcrun",
                    "ld",
                    "-r",
                    "-arch",
                    arch,
                    "-platform_version",
                    platform_name,
                    min_version,
                    min_version,
                    "-all_load",
                    str(thin_in),
                    "-unexported_symbols_list",
                    str(hide_list),
                    "-o",
                    str(obj_out),
                ],
                check=True,
            )
            thin_out = tmp_dir / f"out-{arch}.a"
            subprocess.run(["xcrun", "ar", "rcs", str(thin_out), str(obj_out)], check=True)
            thin_outputs.append(thin_out)
        output.parent.mkdir(parents=True, exist_ok=True)
        if len(thin_outputs) == 1:
            shutil.copy2(thin_outputs[0], output)
        else:
            subprocess.run(
                ["xcrun", "lipo", "-create", *[str(p) for p in thin_outputs], "-output", str(output)],
                check=True,
            )


def strip_xcframework(source: pathlib.Path, destination: pathlib.Path) -> None:
    info_path = source / "Info.plist"
    if not info_path.is_file():
        raise SystemExit(f"Nux.xcframework is missing Info.plist: {source}")
    manifest = plistlib.loads(info_path.read_bytes())
    libraries = manifest.get("AvailableLibraries", [])

    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".nux-strip-") as tmp:
        stage = pathlib.Path(tmp) / "Nux.xcframework"
        stage.mkdir(parents=True)
        for entry in source.iterdir():
            if entry.is_file():
                shutil.copy2(entry, stage / entry.name)
        for library in libraries:
            identifier = library["LibraryIdentifier"]
            key = (library.get("SupportedPlatform", ""), library.get("SupportedPlatformVariant", ""))
            platform_name, min_version = PLATFORM_INFO[key]
            src_slice = source / identifier
            dst_slice = stage / identifier
            dst_headers = dst_slice / library["HeadersPath"]
            dst_headers.mkdir(parents=True, exist_ok=True)
            src_headers = src_slice / library["HeadersPath"]
            for header in src_headers.iterdir():
                if header.name == "nux_machine.h":
                    continue
                if header.name == "module.modulemap":
                    (dst_headers / "module.modulemap").write_text(
                        strip_modulemap(header.read_text(encoding="utf-8")),
                        encoding="utf-8",
                    )
                elif header.is_file():
                    shutil.copy2(header, dst_headers / header.name)
            lib_rel = library["LibraryPath"]
            localize_machine_symbols(
                src_slice / lib_rel,
                dst_slice / lib_rel,
                platform_name,
                min_version,
            )
        if destination.exists():
            shutil.rmtree(destination)
        stage.rename(destination)


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("usage: strip-machine-from-runtime.py <source-Nux.xcframework> <output-Nux.xcframework>")
    raw_source = pathlib.Path(sys.argv[1])
    raw_destination = pathlib.Path(sys.argv[2])
    if raw_destination.is_symlink():
        raise SystemExit(f"refusing to overwrite symlink destination: {raw_destination}")
    source = raw_source.resolve()
    destination = raw_destination.parent.resolve() / raw_destination.name
    if source == destination.resolve():
        raise SystemExit(f"source and destination must not resolve to the same path: {source}")
    strip_xcframework(source, destination)


if __name__ == "__main__":
    main()
