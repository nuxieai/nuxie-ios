#!/usr/bin/env bash

set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "usage: $0 /path/to/NuxieExperienceRuntimeReference.app" >&2
    exit 64
fi

app_path="$1"
repository_root="$(cd "$(dirname "$0")/.." && pwd)"
info_plist="${app_path}/Info.plist"

if [[ ! -d "${app_path}" || ! -f "${info_plist}" ]]; then
    echo "runtime reference app was not found at ${app_path}" >&2
    exit 1
fi

bundle_executable="$(plutil -extract CFBundleExecutable raw "${info_plist}")"
main_executable="${app_path}/${bundle_executable}"
payload_executable="${main_executable}"
debug_payload="${app_path}/${bundle_executable}.debug.dylib"

if [[ ! -f "${main_executable}" ]]; then
    echo "runtime reference executable is missing: ${main_executable}" >&2
    exit 1
fi

if [[ -f "${debug_payload}" ]]; then
    payload_executable="${debug_payload}"
fi

if find "${app_path}" \
    \( -iname 'RiveRuntime.framework' -o -iname '*rive-ios*' -o -iname 'librive*' \) \
    -print -quit | grep -q .; then
    echo "runtime reference app contains an upstream Rive SDK artifact" >&2
    exit 1
fi

linked_dependencies="$({ otool -L "${main_executable}"; otool -L "${payload_executable}"; })"
if grep -Eiq 'RiveRuntime|rive-ios|/librive' <<< "${linked_dependencies}"; then
    echo "runtime reference app still links an upstream Rive SDK dependency" >&2
    exit 1
fi

exported_symbols="$(nm -gj "${payload_executable}")"
if grep -Eq '(^|_)_?ZN4rive' <<< "${exported_symbols}"; then
    echo "runtime reference app exports a Rive C++ namespace symbol" >&2
    exit 1
fi

symbol_executable="${payload_executable}"
nuxie_framework_executable="${app_path}/Frameworks/Nuxie.framework/Nuxie"
if [[ -f "${nuxie_framework_executable}" ]]; then
    symbol_executable="${nuxie_framework_executable}"
fi
exported_symbols="$(nm -gj "${symbol_executable}")"

for expected_symbol in \
    _nux_file_new_empty_metal \
    _nux_file_register_image \
    _nux_player_step \
    _nux_renderer_new_metal \
    _nux_product_file_register_shader; do
    if ! grep -Fxq "${expected_symbol}" <<< "${exported_symbols}"; then
        echo "runtime reference app is missing ${expected_symbol}" >&2
        exit 1
    fi
done

privacy_manifest=""
for candidate in \
    "${app_path}/Frameworks/Nuxie.framework/PrivacyInfo.xcprivacy" \
    "${app_path}/Nuxie_Nuxie.bundle/PrivacyInfo.xcprivacy" \
    "${app_path}/Frameworks/Nuxie.framework/Nuxie_Nuxie.bundle/PrivacyInfo.xcprivacy"; do
    if [[ -f "${candidate}" ]]; then
        privacy_manifest="${candidate}"
        break
    fi
done
if [[ -z "${privacy_manifest}" ]]; then
    privacy_manifest="$(find "${app_path}" -name PrivacyInfo.xcprivacy -type f -print -quit)"
fi
if [[ -z "${privacy_manifest}" ]]; then
    echo "runtime reference app is missing PrivacyInfo.xcprivacy" >&2
    exit 1
fi

python3 "${repository_root}/scripts/validate-privacy-manifest.py" "${privacy_manifest}"

for engine_manifest in \
    "${app_path}/Nuxie_NuxEngine.bundle/PrivacyInfo.xcprivacy" \
    "${app_path}/Frameworks/Nuxie.framework/Nuxie_NuxEngine.bundle/PrivacyInfo.xcprivacy"; do
    if [[ -f "${engine_manifest}" ]]; then
        python3 "${repository_root}/scripts/validate-privacy-manifest.py" --profile runtime "${engine_manifest}"
    fi
done

echo "runtime reference app audit passed: Rust runtime and privacy manifest present, upstream Rive SDK binaries absent"
