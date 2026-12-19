#!/usr/bin/env bash

set -euo pipefail

usage() {
    echo "usage: $0 [--simulator-only] /path/to/Nux.xcframework" >&2
    exit 64
}

# By default the runtime must carry all five Apple targets in three slices.
# --simulator-only accepts instead the local build of the arm64 iOS simulator
# slice alone (nux's build-nux-capi-xcframeworks.sh
# --simulator-only), and nothing else.
simulator_only=0
runtime=""
for argument in "$@"; do
    case "${argument}" in
        --simulator-only) [[ "${simulator_only}" -eq 0 ]] || usage; simulator_only=1 ;;
        -*) usage ;;
        *) [[ -z "${runtime}" ]] || usage; runtime="${argument}" ;;
    esac
done
[[ -n "${runtime}" ]] || usage

device_identifier="ios-arm64"
simulator_identifier="ios-arm64_x86_64-simulator"
macos_identifier="macos-arm64_x86_64"
if [[ "${simulator_only}" -eq 1 ]]; then
    simulator_identifier="ios-arm64-simulator"
fi
device_library="libnux_apple_product_extension.a"
simulator_library="libnux_apple_product_extension-simulator.a"
macos_library="libnux_apple_product_extension-macos.a"
device_archive="${runtime}/${device_identifier}/${device_library}"
simulator_archive="${runtime}/${simulator_identifier}/${simulator_library}"
macos_archive="${runtime}/${macos_identifier}/${macos_library}"
if [[ "${simulator_only}" -eq 1 ]]; then
    slices=("${simulator_identifier}|${simulator_library}")
else
    slices=(
        "${device_identifier}|${device_library}"
        "${simulator_identifier}|${simulator_library}"
        "${macos_identifier}|${macos_library}"
    )
fi

if [[ ! -d "${runtime}" ]]; then
    echo "runtime XCFramework not found: ${runtime}" >&2
    exit 1
fi

required_paths=(
    "Info.plist"
    "LICENSE"
    "THIRD_PARTY_NOTICES.md"
    "BUILD_INPUTS.json"
)
for slice in "${slices[@]}"; do
    identifier="${slice%%|*}"
    required_paths+=(
        "${identifier}/${slice#*|}"
        "${identifier}/Headers/nux_capi_apple.h"
        "${identifier}/Headers/nux_capi.generated.h"
        "${identifier}/Headers/nux_capi.h"
        "${identifier}/Headers/nux_machine.h"
        "${identifier}/Headers/nux_product_extension.h"
        "${identifier}/Headers/module.modulemap"
    )
done

for relative in "${required_paths[@]}"; do
    if [[ ! -s "${runtime}/${relative}" ]]; then
        echo "Nux.xcframework is missing or has an empty ${relative}" >&2
        if [[ "${simulator_only}" -eq 0 && -d "${runtime}/ios-arm64-simulator" ]]; then
            echo "It holds the arm64 simulator slice alone; that runtime serves only a simulator-only staging (NUX_RUNTIME_SIMULATOR_ONLY=1)" >&2
        fi
        exit 1
    fi
done

for slice in "${slices[@]}"; do
    module_map="${runtime}/${slice%%|*}/Headers/module.modulemap"
    if ! grep -Fxq 'module NuxC {' "${module_map}"; then
        echo "${module_map} does not expose the NuxC module" >&2
        exit 1
    fi
    if ! grep -Fxq 'module NuxMachineC {' "${module_map}"; then
        echo "${module_map} does not expose the NuxMachineC module" >&2
        exit 1
    fi
    if [[ "$(grep -Ec '^[[:space:]]*module[[:space:]]+' "${module_map}")" -ne 2 ]]; then
        echo "${module_map} must expose exactly NuxC and NuxMachineC modules" >&2
        exit 1
    fi
    python3 - "${module_map}" <<'PY'
import re
import sys

text = open(sys.argv[1], encoding="utf-8").read()
blocks = dict(re.findall(r"module\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:\[[^\]]*\]\s*)*\{([^}]*)\}", text, re.DOTALL))
if set(blocks.keys()) != {"NuxC", "NuxMachineC"}:
    raise SystemExit(f"{sys.argv[1]} must expose exactly NuxC and NuxMachineC modules (got {sorted(blocks.keys())})")
if 'header "nux_machine.h"' not in blocks["NuxMachineC"]:
    raise SystemExit(f"{sys.argv[1]} must declare header \"nux_machine.h\" inside module NuxMachineC")
if 'header "nux_machine.h"' in blocks["NuxC"]:
    raise SystemExit(f"{sys.argv[1]} must not declare header \"nux_machine.h\" inside module NuxC")
PY
    if grep -Eq '^[[:space:]]*module[[:space:]]+Nuxie(RuntimeFFI|ProductFFI|RuntimeLegacy)[[:space:]]*\{' "${module_map}"; then
        echo "${module_map} exposes a retired product runtime module" >&2
        exit 1
    fi
    if grep -Fxq 'module Nux {' "${module_map}"; then
        echo "${module_map} shadows the Swift Nux module" >&2
        exit 1
    fi
done

plutil -lint "${runtime}/Info.plist" >/dev/null
python3 - "${runtime}/Info.plist" "${simulator_only}" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as handle:
    manifest = plistlib.load(handle)

available_libraries = manifest.get("AvailableLibraries", [])
if not isinstance(available_libraries, list) or not all(
    isinstance(library, dict) for library in available_libraries
):
    raise SystemExit("Nux.xcframework Info.plist has invalid libraries")

identifiers = [library.get("LibraryIdentifier") for library in available_libraries]
if len(identifiers) != len(set(identifiers)):
    raise SystemExit("Nux.xcframework Info.plist has duplicate identifiers")
libraries = dict(zip(identifiers, available_libraries))

expected = {
    "ios-arm64": {
        "platform": "ios",
        "architectures": {"arm64"},
        "variant": None,
        "library": "libnux_apple_product_extension.a",
    },
    "ios-arm64_x86_64-simulator": {
        "platform": "ios",
        "architectures": {"arm64", "x86_64"},
        "variant": "simulator",
        "library": "libnux_apple_product_extension-simulator.a",
    },
    "macos-arm64_x86_64": {
        "platform": "macos",
        "architectures": {"arm64", "x86_64"},
        "variant": None,
        "library": "libnux_apple_product_extension-macos.a",
    },
}
if sys.argv[2] == "1":
    expected = {
        "ios-arm64-simulator": {
            "platform": "ios",
            "architectures": {"arm64"},
            "variant": "simulator",
            "library": "libnux_apple_product_extension-simulator.a",
        },
    }

if set(libraries) != set(expected):
    missing = sorted(set(expected) - set(libraries))
    extra = sorted(set(libraries) - set(expected), key=str)
    raise SystemExit(
        "Nux.xcframework Info.plist identifiers differ: "
        f"missing={missing}, extra={extra}"
    )

for identifier, expected_slice in expected.items():
    library = libraries.get(identifier)
    if library is None:
        raise SystemExit(f"Nux.xcframework Info.plist is missing {identifier}")
    if library.get("SupportedPlatform") != expected_slice["platform"]:
        raise SystemExit(
            f"{identifier} does not declare SupportedPlatform={expected_slice['platform']}"
        )
    if library.get("SupportedPlatformVariant") != expected_slice["variant"]:
        raise SystemExit(f"{identifier} has the wrong platform variant")
    if library.get("LibraryPath") != expected_slice["library"]:
        raise SystemExit(f"{identifier} has the wrong LibraryPath")
    if library.get("BinaryPath") != expected_slice["library"]:
        raise SystemExit(f"{identifier} has the wrong BinaryPath")
    if library.get("HeadersPath") != "Headers":
        raise SystemExit(f"{identifier} has the wrong HeadersPath")
    architectures = set(library.get("SupportedArchitectures", []))
    if architectures != expected_slice["architectures"]:
        raise SystemExit(
            f"{identifier} architectures differ: "
            f"expected={sorted(expected_slice['architectures'])}, "
            f"actual={sorted(architectures)}"
        )
PY

require_architectures() {
    local archive="$1"
    shift
    local expected
    local architectures
    expected="$(printf '%s\n' "$@" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
    architectures="$(lipo -archs "${archive}" | tr ' ' '\n' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
    if [[ "${architectures}" != "${expected}" ]]; then
        echo "${archive} architectures differ; expected: ${expected}; found: ${architectures}" >&2
        exit 1
    fi
}

require_symbol() {
    local archive="$1"
    local expected="$2"
    # Prefer classic nm for stable Mach-O symbol-table inspection across the
    # supported Xcode versions. Verification must not depend on embedded LLVM
    # IR or a particular llvm-nm reader version.
    local nm_tool
    if ! nm_tool="$(xcrun --find nm-classic 2>/dev/null)"; then
        nm_tool="nm"
    fi
    local nm_stderr
    nm_stderr="$(mktemp)"
    if ! "${nm_tool}" -gj "${archive}" 2>"${nm_stderr}" \
        | awk -v expected="${expected}" '$0 == expected { found = 1 } END { exit(found ? 0 : 1) }'; then
        echo "${archive} is missing exported symbol ${expected}" >&2
        echo "--- nm diagnostics (${nm_tool}) ---" >&2
        sed 's/^/nm stderr: /' "${nm_stderr}" >&2 || true
        rm -f "${nm_stderr}"
        exit 1
    fi
    rm -f "${nm_stderr}"
}

require_build_platform() {
    local archive="$1"
    local expected_platform="$2"
    local maximum_version="$3"
    local platform_name="$4"
    local platforms
    local minimum_versions
    local maximum_major=0
    local maximum_minor=0
    local maximum_patch=0
    local arch

    IFS=. read -r maximum_major maximum_minor maximum_patch <<< "${maximum_version}"
    maximum_minor="${maximum_minor:-0}"
    maximum_patch="${maximum_patch:-0}"

    platforms=""
    minimum_versions=""
    for arch in $(lipo -archs "${archive}"); do
        local parsed
        local arch_platforms
        local arch_minimum_versions
        parsed="$(otool -arch "${arch}" -l "${archive}" | awk -v arch="${arch}" '
            $1 == "cmd" && $2 == "LC_BUILD_VERSION" { mode = "bv"; next }
            $1 == "cmd" && $2 == "LC_VERSION_MIN_IPHONEOS" { mode = "ios"; next }
            $1 == "cmd" && $2 == "LC_VERSION_MIN_MACOSX" { mode = "macos"; next }
            $1 == "cmd" { mode = ""; next }
            mode == "bv" && $1 == "platform" { print "P " $2; next }
            mode == "bv" && $1 == "minos" { print "V " $2; mode = ""; next }
            mode == "ios" && $1 == "version" {
                print "P " (arch == "x86_64" ? "7" : "2")
                print "V " $2
                mode = ""
                next
            }
            mode == "macos" && $1 == "version" {
                print "P 1"
                print "V " $2
                mode = ""
                next
            }
        ')"
        arch_platforms="$(printf '%s\n' "${parsed}" | awk '$1 == "P" { print $2 }' | sort -u)"
        if [[ "${arch_platforms}" != "${expected_platform}" ]]; then
            echo "${archive} (${arch}) has unexpected Mach-O platforms: ${arch_platforms:-none}" >&2
            exit 1
        fi
        arch_minimum_versions="$(printf '%s\n' "${parsed}" | awk '$1 == "V" { print $2 }' | sort -u)"
        if [[ -z "${arch_minimum_versions}" ]]; then
            echo "${archive} (${arch}) does not declare a minimum OS version" >&2
            exit 1
        fi
        platforms+="${arch_platforms}"$'\n'
        minimum_versions+="${arch_minimum_versions}"$'\n'
    done

    platforms="$(printf '%s' "${platforms}" | awk 'NF' | sort -u)"
    if [[ "${platforms}" != "${expected_platform}" ]]; then
        echo "${archive} has unexpected Mach-O platforms: ${platforms:-none}" >&2
        exit 1
    fi

    minimum_versions="$(printf '%s' "${minimum_versions}" | awk 'NF' | sort -u)"
    if [[ -z "${minimum_versions}" ]]; then
        echo "${archive} does not declare a minimum OS version" >&2
        exit 1
    fi

    while IFS= read -r version; do
        local major=0
        local minor=0
        local patch=0
        IFS=. read -r major minor patch <<< "${version}"
        minor="${minor:-0}"
        patch="${patch:-0}"
        if (( major > maximum_major \
            || (major == maximum_major && minor > maximum_minor) \
            || (major == maximum_major && minor == maximum_minor && patch > maximum_patch) )); then
            echo "${archive} contains an object requiring ${platform_name} ${version}; maximum is ${maximum_version}" >&2
            exit 1
        fi
    done <<< "${minimum_versions}"
}

if [[ "${simulator_only}" -eq 1 ]]; then
    require_architectures "${simulator_archive}" arm64
    require_build_platform "${simulator_archive}" 7 15.0 iOS
    archives=("${simulator_archive}")
else
    require_architectures "${device_archive}" arm64
    require_architectures "${simulator_archive}" arm64 x86_64
    require_architectures "${macos_archive}" arm64 x86_64
    require_build_platform "${device_archive}" 2 15.0 iOS
    require_build_platform "${simulator_archive}" 7 15.0 iOS
    require_build_platform "${macos_archive}" 1 12.0 macOS
    archives=("${device_archive}" "${simulator_archive}" "${macos_archive}")
fi

for archive in "${archives[@]}"; do
    require_symbol "${archive}" _nux_file_import_metal
    require_symbol "${archive}" _nux_player_step
    require_symbol "${archive}" _nux_view_model_instance_snapshot
    require_symbol "${archive}" _nux_renderer_new_metal
    require_symbol "${archive}" _nux_product_file_import_configured
    require_symbol "${archive}" _nux_machine_closed
done

if [[ "${simulator_only}" -eq 1 ]]; then
    echo "Validated ${runtime}: the arm64 iOS 15 simulator slice alone, sole C module, authored-data extension, notices, and final ABI symbols"
else
    echo "Validated ${runtime}: iOS 15 and macOS 12 slices, sole C module, authored-data extension, notices, and final ABI symbols"
fi
