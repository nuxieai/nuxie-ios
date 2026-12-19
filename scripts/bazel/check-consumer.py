#!/usr/bin/env python3
"""Prove a prepared SDK's static/framework imports using only its manifest."""

import argparse
import json
from pathlib import Path
import subprocess
import tempfile


def checked(command):
    subprocess.run(command, check=True)


def verify(manifest_path: Path, platform: str, configuration: str, architecture: str, allow_dirty: bool = False) -> None:
    root = manifest_path.parent
    manifest = json.loads(manifest_path.read_text())
    if manifest.get("sourceDirty") and not allow_dirty:
        raise ValueError("Source-addressed SDK consumption requires committed source")
    products = [product for product in manifest["products"]
                if product["platform"] == platform and product["configuration"] == configuration
                and architecture in product["architectures"]]
    if len(products) != 1:
        raise ValueError("Expected one prepared SDK product for the selected platform/configuration/architecture")
    product = products[0]
    active_native = [
        dep for dep in product["nativeDependencies"]
        if "architectures" not in dep or architecture in dep["architectures"]
    ]
    if not active_native:
        raise ValueError("The prepared SDK is missing native dependencies for the selected architecture")
    modules = {item["module"]: root / item["path"] for item in product["swiftModules"]
               if item["architecture"] == architecture}
    expected_modules = {"Nuxie", "Nux", "NuxEngine"}
    if "NuxMachine" in product.get("swiftDependencies", []) and platform != "macos":
        expected_modules.add("NuxMachine")
    if set(modules) != expected_modules or not all(path.is_file() for path in modules.values()):
        raise ValueError(
            f"The prepared SDK must include Swift modules {sorted(expected_modules)} for {architecture}; got {sorted(modules)}"
        )
    headers = [root / item["path"] for item in product["swiftHeaders"]
               if item["module"] == "Nuxie" and item["architecture"] == architecture]
    framework = root / product["framework"]
    framework_header = framework / "Headers/Nuxie.h"
    if len(headers) != 1 or framework_header.read_bytes() != headers[0].read_bytes():
        raise ValueError("The framework must export its owning Swift header")
    required_bundles = {
        "Nuxie_Nuxie.bundle": ("PrivacyInfo.xcprivacy", "timezone-bundle.json", "LICENSE-unicode.txt"),
        "Nuxie_NuxEngine.bundle": ("PrivacyInfo.xcprivacy",),
    }
    found_bundles = {}
    for bundle in product["resourceBundles"]:
        resources = root / bundle
        found_bundles[resources.name] = resources
    if set(found_bundles) != set(required_bundles):
        raise ValueError(
            f"The prepared SDK must include resource bundles {sorted(required_bundles)}; got {sorted(found_bundles)}"
        )
    for bundle_name, required_files in required_bundles.items():
        resources = found_bundles[bundle_name]
        if not all((resources / name).is_file() for name in required_files):
            raise ValueError(f"The prepared SDK is missing a required {bundle_name} resource")
    sdk = "macosx" if platform == "macos" else "iphonesimulator" if platform == "ios-simulator" else "iphoneos"
    target = architecture + ("-apple-macosx12.0" if platform == "macos" else "-apple-ios15.0")
    if platform == "ios-simulator":
        target += "-simulator"
    sdk_path = subprocess.check_output(["xcrun", "--sdk", sdk, "--show-sdk-path"], text=True).strip()
    with tempfile.TemporaryDirectory(prefix="nuxie-sdk-consumer-") as temporary:
        stage = Path(temporary)
        consumer = stage / "Consumer.swift"
        consumer.write_text('import Nuxie\nimport Nux\nimport NuxEngine\nimport NuxC\n'
                            'func configure() -> NuxieConfiguration { NuxieConfiguration(apiKey: "consumer-api-key") }\n')
        common = ["xcrun", "--sdk", sdk, "swiftc", "-typecheck", "-swift-version", "5", "-target", target,
                  "-sdk", sdk_path]
        for dep in active_native:
            headers_dir = root / dep["headers"]
            common += ["-I", str(headers_dir)]
            module_map = dep.get("moduleMap")
            if module_map:
                module_dir = (root / module_map).parent
                if module_dir != headers_dir:
                    common += ["-I", str(module_dir)]
        # Framework mode intentionally excludes the standalone Nuxie module.
        runtime_modules = stage / "runtime-modules"
        runtime_modules.mkdir()
        (runtime_modules / "NuxEngine.swiftmodule").symlink_to(modules["NuxEngine"])
        (runtime_modules / "Nux.swiftmodule").symlink_to(modules["Nux"])
        if "NuxMachine" in modules:
            (runtime_modules / "NuxMachine.swiftmodule").symlink_to(modules["NuxMachine"])
        checked(common + ["-F", str(framework.parent), "-I", str(runtime_modules), str(consumer)])
        checked(common + ["-I", str(modules["Nuxie"].parent), str(consumer)])
    print(f"SDK consumer imports passed: {platform}/{configuration}/{architecture}, framework and static modules")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("--platform", choices=("ios-device", "ios-simulator", "macos"), required=True)
    parser.add_argument("--configuration", choices=("Debug", "Release"), default="Release")
    parser.add_argument("--architecture", choices=("arm64", "x86_64"), required=True)
    parser.add_argument("--allow-dirty", action="store_true", help="Check explicitly selected development artifacts")
    args = parser.parse_args()
    verify(args.manifest.resolve(), args.platform, args.configuration, args.architecture, args.allow_dirty)
