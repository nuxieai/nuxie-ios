#!/usr/bin/env bash

set -euo pipefail

if [[ $# -lt 3 || $# -gt 4 || ( $# -eq 4 && "$4" != "--fresh" ) ]]; then
    echo "usage: $0 <artifact-metadata> <archive-destination> <xcframework-destination> [--fresh]" >&2
    exit 64
fi

metadata="$1"
archive_destination="$2"
xcframework_destination="$3"
fresh_download="${4:-}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/.." && pwd)"
expected_artifacts_dir="${repo_root}/.artifacts"
mkdir -p "${expected_artifacts_dir}"
if [[ -L "${expected_artifacts_dir}" ]]; then
    echo "Refusing to stage through a symlinked .artifacts directory" >&2
    exit 1
fi
resolved_archive_destination="$(
    cd "$(dirname "${archive_destination}")"
    printf '%s/%s\n' "$(pwd -P)" "$(basename "${archive_destination}")"
)"
resolved_xcframework_destination="$(
    cd "$(dirname "${xcframework_destination}")"
    printf '%s/%s\n' "$(pwd -P)" "$(basename "${xcframework_destination}")"
)"
if [[ "${resolved_archive_destination}" != "${expected_artifacts_dir}/PrimerMachine.xcframework.zip" ]] \
    || [[ "${resolved_xcframework_destination}" != "${expected_artifacts_dir}/PrimerMachine.xcframework" ]]; then
    echo "Machine fetch destinations must be the repository .artifacts paths" >&2
    exit 1
fi
archive_destination="${resolved_archive_destination}"
xcframework_destination="${resolved_xcframework_destination}"
url="$(python3 "${script_dir}/json-scalar.py" "${metadata}" url string)"
expected_checksum="$(python3 "${script_dir}/json-scalar.py" "${metadata}" checksum string)"
release="$(python3 "${script_dir}/json-scalar.py" "${metadata}" release string)"

if [[ -z "${release}" || -z "${url}" || -z "${expected_checksum}" ]]; then
    echo "No PrimerMachine release is pinned in ${metadata} yet (UNIV-7665)." >&2
    echo "Stage a local build with: make stage-machine-xcframework PRIMER_MACHINE_XCFRAMEWORK=<path to PrimerMachine.xcframework>" >&2
    exit 1
fi
if [[ ! "${url}" =~ ^https://github\.com/nuxieai/[^/]+/releases/download/${release}/[^/]+\.zip$ ]]; then
    echo "Machine URL is not an immutable ${release} release asset: ${url}" >&2
    exit 1
fi
if [[ ! "${expected_checksum}" =~ ^[0-9a-f]{64}$ ]]; then
    echo "Machine checksum is not a lowercase SHA-256 in ${metadata}" >&2
    exit 1
fi

artifacts_dir="${expected_artifacts_dir}"
temporary="$(mktemp -d "${artifacts_dir}/.machine-fetch.XXXXXX")"
trap 'rm -rf "${temporary}"' EXIT
candidate_archive="${temporary}/PrimerMachine.xcframework.zip"

if [[ "${fresh_download}" != "--fresh" ]] \
    && [[ -f "${archive_destination}" ]] \
    && [[ "$(swift package compute-checksum "${archive_destination}")" == "${expected_checksum}" ]]; then
    cp "${archive_destination}" "${candidate_archive}"
else
    curl --fail --location --retry 3 --retry-all-errors \
        --output "${candidate_archive}" "${url}"
fi

actual_checksum="$(swift package compute-checksum "${candidate_archive}")"
if [[ "${actual_checksum}" != "${expected_checksum}" ]]; then
    echo "Machine checksum mismatch" >&2
    echo "expected: ${expected_checksum}" >&2
    echo "actual:   ${actual_checksum}" >&2
    exit 1
fi

unpacked="${temporary}/unpacked"
mkdir -p "${unpacked}"
ditto -x -k "${candidate_archive}" "${unpacked}"
candidate_xcframework="${unpacked}/PrimerMachine.xcframework"
if [[ ! -d "${candidate_xcframework}" ]]; then
    echo "Machine archive does not contain top-level PrimerMachine.xcframework" >&2
    exit 1
fi

# Release archives fetched through Runtime/machine-artifact.json must always be
# product builds (never tests-only compiler-bearing archives).
if [[ -f "${unpacked}/PrimerMachine.metadata.json" ]]; then
    archive_purpose="$(python3 "${script_dir}/json-scalar.py" "${unpacked}/PrimerMachine.metadata.json" purpose string)"
    if [[ "${archive_purpose}" != "product" ]]; then
        echo "Machine release archive declares purpose '${archive_purpose}'; release pins require 'product'" >&2
        exit 1
    fi
fi
product_metadata="${temporary}/PrimerMachine.product.metadata.json"
printf '{"purpose":"product","module":"PrimerMachineC"}\n' > "${product_metadata}"
python3 "${script_dir}/verify-machine-xcframework.py" \
    "${candidate_xcframework}" \
    "${product_metadata}"

rm -f "${archive_destination}"
rm -rf "${xcframework_destination}"
mv "${candidate_archive}" "${archive_destination}"
mv "${candidate_xcframework}" "${xcframework_destination}"
if [[ -f "${unpacked}/PrimerMachine.metadata.json" ]]; then
    mv -f "${unpacked}/PrimerMachine.metadata.json" "${expected_artifacts_dir}/PrimerMachine.metadata.json"
else
    mv -f "${product_metadata}" "${expected_artifacts_dir}/PrimerMachine.metadata.json"
fi
rm -f "${repo_root}/.build/manifest.db"
echo "Staged ${release} at ${xcframework_destination}"
