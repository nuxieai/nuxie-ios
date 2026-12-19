#!/usr/bin/env bash

set -euo pipefail

metadata=""
archive=""
xcframework=""
# --simulator-only verifies the local build of the arm64 iOS simulator slice
# alone instead of the five-target runtime. Nothing selects it by default.
simulator_only=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --metadata) metadata="${2:-}"; shift 2 ;;
        --archive) archive="${2:-}"; shift 2 ;;
        --xcframework) xcframework="${2:-}"; shift 2 ;;
        --simulator-only) simulator_only=1; shift ;;
        *) echo "unknown argument: $1" >&2; exit 64 ;;
    esac
done

if [[ -z "${xcframework}" ]]; then
    echo "usage: $0 [--metadata artifact.json --archive runtime.zip] --xcframework runtime.xcframework [--simulator-only]" >&2
    exit 64
fi
if [[ -n "${metadata}" || -n "${archive}" ]]; then
    if [[ -z "${metadata}" || -z "${archive}" ]]; then
        echo "--metadata and --archive must be supplied together" >&2
        exit 64
    fi
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/.." && pwd)"
device="${xcframework}/ios-arm64/libnux_apple_product_extension.a"
simulator_identifier="ios-arm64_x86_64-simulator"
validation_options=()
if [[ "${simulator_only}" -eq 1 ]]; then
    simulator_identifier="ios-arm64-simulator"
    validation_options=(--simulator-only)
fi
simulator="${xcframework}/${simulator_identifier}/libnux_apple_product_extension-simulator.a"
macos="${xcframework}/macos-arm64_x86_64/libnux_apple_product_extension-macos.a"
device_headers="${xcframework}/ios-arm64/Headers"
simulator_headers="${xcframework}/${simulator_identifier}/Headers"
macos_headers="${xcframework}/macos-arm64_x86_64/Headers"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/nux-runtime-consumer-verify.XXXXXX")"
trap 'rm -rf "${temporary}"' EXIT

if [[ -n "${metadata}" ]]; then
    expected_checksum="$(python3 "${script_dir}/json-scalar.py" "${metadata}" checksum string)"
    actual_checksum="$(swift package compute-checksum "${archive}")"
    if [[ "${actual_checksum}" != "${expected_checksum}" ]]; then
        echo "Runtime archive checksum differs from ${metadata}" >&2
        echo "expected: ${expected_checksum}" >&2
        echo "actual:   ${actual_checksum}" >&2
        exit 1
    fi
    archived="${temporary}/archived"
    mkdir -p "${archived}"
    ditto -x -k "${archive}" "${archived}"
    if ! diff -rq "${archived}/Nux.xcframework" "${xcframework}" >/dev/null; then
        echo "Staged XCFramework differs from the checksummed archive" >&2
        exit 1
    fi
    artifact_set="$(dirname "${metadata}")/artifact-set.json"
    expected_build_inputs_hash="$(python3 "${script_dir}/json-scalar.py" "${artifact_set}" buildInputsHash string)"
    actual_build_inputs_hash="$(shasum -a 256 "${xcframework}/BUILD_INPUTS.json" | awk '{ print $1 }')"
    if [[ "${actual_build_inputs_hash}" != "${expected_build_inputs_hash}" ]]; then
        echo "Runtime BUILD_INPUTS.json differs from the pinned release manifest" >&2
        echo "expected: ${expected_build_inputs_hash}" >&2
        echo "actual:   ${actual_build_inputs_hash}" >&2
        exit 1
    fi
fi

"${script_dir}/validate-runtime-xcframework.sh" \
    ${validation_options[@]+"${validation_options[@]}"} "${xcframework}"

if [[ "${simulator_only}" -eq 1 ]]; then
    # One slice carries the headers every slice of a full runtime shares, so
    # the header checks and the device and macOS header compiles read it.
    device_headers="${simulator_headers}"
    macos_headers="${simulator_headers}"
fi

expected_headers="$(printf '%s\n' module.modulemap nux_capi.generated.h nux_capi.h nux_capi_apple.h nux_machine.h nux_product_extension.h)"
for headers in "${device_headers}" "${simulator_headers}" "${macos_headers}"; do
    actual_headers="$(cd "${headers}" && find . -mindepth 1 -print | sed 's#^\./##' | LC_ALL=C sort)"
    if [[ "${actual_headers}" != "${expected_headers}" ]]; then
        echo "Unexpected public headers in ${headers}" >&2
        diff -u <(printf '%s\n' "${expected_headers}") <(printf '%s\n' "${actual_headers}") >&2 || true
        exit 1
    fi
done
for public_header in module.modulemap nux_capi.generated.h nux_capi.h nux_capi_apple.h nux_machine.h nux_product_extension.h; do
    cmp "${device_headers}/${public_header}" "${simulator_headers}/${public_header}"
    cmp "${device_headers}/${public_header}" "${macos_headers}/${public_header}"
done

nm_tool="$(xcrun --find nm-classic 2>/dev/null || command -v nm)"
if [[ "${simulator_only}" -eq 1 ]]; then
    libraries=("${simulator}")
else
    libraries=("${device}")
    for arch in arm64 x86_64; do
        thin="${temporary}/libnux_apple_runtime-simulator-${arch}.a"
        lipo "${simulator}" -thin "${arch}" -output "${thin}"
        libraries+=("${thin}")
    done
    for arch in arm64 x86_64; do
        thin="${temporary}/libnux_apple_runtime-macos-${arch}.a"
        lipo "${macos}" -thin "${arch}" -output "${thin}"
        libraries+=("${thin}")
    done
fi

# Validate the declarations that an Apple consumer actually sees. The
# committed generated header describes every platform extension behind
# mutually exclusive feature guards, so scanning its raw text would treat
# Android-only declarations as part of the Apple link contract.
public_headers="${temporary}/public-headers-apple.h"
public_headers_input="${temporary}/public-headers-input.c"
printf '#include "nux_product_extension.h"\n#include "nux_machine.h"\n' > "${public_headers_input}"
xcrun --sdk iphoneos clang \
    -E -P -x c \
    -target arm64-apple-ios15.0 \
    -I"${device_headers}" \
    "${public_headers_input}" \
    -o "${public_headers}"

for library in "${libraries[@]}"; do
    symbols="${temporary}/$(basename "${library}").symbols"
    "${nm_tool}" -gjU "${library}" > "${symbols}"
    python3 "${script_dir}/apple_runtime_contract.py" \
        symbols \
        "${public_headers}" \
        "${symbols}"
done

xcrun --sdk iphoneos clang -std=c11 -Wall -Wextra -Werror \
    -target arm64-apple-ios15.0 \
    -I"${device_headers}" \
    -fsyntax-only "${repo_root}/Tests/RuntimeContract/capi_header_smoke.c"
xcrun --sdk macosx clang -std=c11 -Wall -Wextra -Werror \
    -target arm64-apple-macos12.0 \
    -I"${macos_headers}" \
    -fsyntax-only "${repo_root}/Tests/RuntimeContract/capi_header_smoke.c"

link_capi_c_smoke() {
    local sdk="$1"
    local target="$2"
    local headers="$3"
    local library="$4"
    local label="$5"
    local output="${temporary}/libNuxCCSmoke-${label}.dylib"
    xcrun --sdk "${sdk}" clang \
        -dynamiclib -std=c11 -Wall -Wextra -Werror \
        -target "${target}" -I"${headers}" \
        "${repo_root}/Tests/RuntimeContract/capi_header_smoke.c" "${library}" \
        -framework Foundation -framework QuartzCore -framework Metal \
        -framework CoreGraphics -framework ImageIO -framework CoreVideo -framework Security \
        -o "${output}"
    [[ "$(lipo -archs "${output}")" == "${target%%-*}" ]]
}

link_capi_swift_smoke() {
    local sdk="$1"
    local target="$2"
    local headers="$3"
    local library="$4"
    local label="$5"
    local output="${temporary}/libNuxCSmoke-${label}.dylib"
    local sdk_path
    sdk_path="$(xcrun --sdk "${sdk}" --show-sdk-path)"
    xcrun --sdk "${sdk}" swiftc \
        -emit-library -parse-as-library -warnings-as-errors \
        -sdk "${sdk_path}" -target "${target}" \
        -I "${headers}" "${library}" \
        -framework Foundation -framework QuartzCore -framework Metal \
        -framework CoreGraphics -framework ImageIO -framework CoreVideo -framework Security \
        "${repo_root}/Tests/RuntimeContract/capi_swift_import_smoke.swift" \
        -o "${output}"
    [[ "$(lipo -archs "${output}")" == "${target%%-*}" ]]
}

if [[ "${simulator_only}" -eq 1 ]]; then
    link_capi_c_smoke iphonesimulator arm64-apple-ios15.0-simulator "${simulator_headers}" "${simulator}" simulator-arm64
    link_capi_swift_smoke iphonesimulator arm64-apple-ios15.0-simulator "${simulator_headers}" "${simulator}" simulator-arm64
    echo "Runtime consumer verification passed: checksum, slim headers, complete ABI plus authored-data extension, and arm64 simulator C/Swift links (simulator-only runtime)"
    exit 0
fi

link_capi_c_smoke iphoneos arm64-apple-ios15.0 "${device_headers}" "${device}" device-arm64
link_capi_c_smoke iphonesimulator arm64-apple-ios15.0-simulator "${simulator_headers}" "${simulator}" simulator-arm64
link_capi_c_smoke iphonesimulator x86_64-apple-ios15.0-simulator "${simulator_headers}" "${simulator}" simulator-x86_64
link_capi_c_smoke macosx arm64-apple-macosx12.0 "${macos_headers}" "${macos}" macos-arm64
link_capi_c_smoke macosx x86_64-apple-macosx12.0 "${macos_headers}" "${macos}" macos-x86_64

link_capi_swift_smoke iphoneos arm64-apple-ios15.0 "${device_headers}" "${device}" device-arm64
link_capi_swift_smoke iphonesimulator arm64-apple-ios15.0-simulator "${simulator_headers}" "${simulator}" simulator-arm64
link_capi_swift_smoke iphonesimulator x86_64-apple-ios15.0-simulator "${simulator_headers}" "${simulator}" simulator-x86_64
link_capi_swift_smoke macosx arm64-apple-macosx12.0 "${macos_headers}" "${macos}" macos-arm64
link_capi_swift_smoke macosx x86_64-apple-macosx12.0 "${macos_headers}" "${macos}" macos-x86_64

echo "Runtime consumer verification passed: checksum, slim headers, complete ABI plus authored-data extension, and five-slice C/Swift links"
