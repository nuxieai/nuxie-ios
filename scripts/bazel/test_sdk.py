import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import zipfile


spec = importlib.util.spec_from_file_location("sdk_frontend", Path(__file__).with_name("sdk.py"))
sdk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sdk)
plist_spec = importlib.util.spec_from_file_location("sdk_app_plist", Path(__file__).with_name("app-plist.py"))
app_plist = importlib.util.module_from_spec(plist_spec)
plist_spec.loader.exec_module(app_plist)
consumer_spec = importlib.util.spec_from_file_location("sdk_consumer", Path(__file__).with_name("check-consumer.py"))
consumer = importlib.util.module_from_spec(consumer_spec)
consumer_spec.loader.exec_module(consumer)


class ConsumerArtifactContractTests(unittest.TestCase):
    def test_unstaged_runtime_stop_message_matches_all_entry_points(self):
        message = sdk.UNSTAGED_RUNTIME_MESSAGE
        for detail in (
            "No Nux xcframework is staged at .artifacts/Nux.xcframework.",
            "make stage-runtime-xcframework NUX_RUNTIME_XCFRAMEWORK=<path to a built Nux.xcframework>",
            "NUX_RUNTIME_USE_LOCAL=0 selects the pinned release runtime instead.",
        ):
            self.assertIn(detail, message)
        # Swift, Starlark, Python and Make cannot import one language constant.
        # Compare the copies and ensure each missing-stage stop uses its copy.
        entry_points = {
            "Package.swift": (
                r'^let unstagedRuntimeMessage = "([^"]+)"$',
                "fatalError(unstagedRuntimeMessage)",
            ),
            "scripts/bazel/runtime.bzl": (
                r'^_UNSTAGED_RUNTIME_MESSAGE = "([^"]+)"$',
                "fail(_UNSTAGED_RUNTIME_MESSAGE)",
            ),
            "scripts/bazel/sdk.py": (
                r'^UNSTAGED_RUNTIME_MESSAGE = "([^"]+)"$',
                "raise ValueError(UNSTAGED_RUNTIME_MESSAGE)",
            ),
            "Makefile": (
                r'^UNSTAGED_RUNTIME_MESSAGE := (.+)$',
                "echo '$(UNSTAGED_RUNTIME_MESSAGE)' >&2;",
            ),
        }
        for path, (declaration, stop) in entry_points.items():
            with self.subTest(path=path):
                source = (sdk.ROOT / path).read_text()
                match = re.search(declaration, source, re.MULTILINE)
                self.assertIsNotNone(match, "Missing runtime stop message declaration")
                self.assertEqual(match.group(1), message)
                self.assertIn(stop, source)

    def test_apple_platform_requests_also_select_the_legacy_bundle_cpu(self):
        for platform, architectures in sdk.PLATFORMS.items():
            for architecture, apple_platform in architectures.items():
                with self.subTest(platform=platform, architecture=architecture):
                    flags = sdk.options("Release", platform, architecture)
                    self.assertIn("--apple_platforms=@apple_support//platforms:" + apple_platform, flags)
                    expected_cpu = "--macos_cpus=" + architecture if platform == "macos" else "--ios_multi_cpus=" + apple_platform.removeprefix("ios_")
                    self.assertIn(expected_cpu, flags)

    def test_framework_platform_uses_actual_macho_load_command(self):
        framework = Path("/private/stage/Nuxie.framework")
        for sdk_platform, expected in [("ios-device", "IOS"), ("ios-simulator", "IOSSIMULATOR"), ("macos", "MACOS")]:
            with self.subTest(platform=sdk_platform), patch.object(sdk, "run", return_value=
                    "Load command 8\n      cmd LC_BUILD_VERSION\n platform " + expected + "\n    minos 15.0\n") as run:
                sdk.verify_framework_platform(framework, sdk_platform, "arm64")
                run.assert_called_once_with(["xcrun", "vtool", "-arch", "arm64", "-show-build",
                                             "/private/stage/Nuxie.framework/Nuxie"], capture=True)

    def test_device_framework_rejects_simulator_or_missing_build_metadata(self):
        for metadata in ("platform IOSSIMULATOR\n", "", "platform IOS\nplatform IOSSIMULATOR\n"):
            with self.subTest(metadata=metadata), patch.object(sdk, "run", return_value=metadata):
                with self.assertRaisesRegex(ValueError, "expected IOS"):
                    sdk.verify_framework_platform(Path("/private/Nuxie.framework"), "ios-device", "arm64")

    def test_configured_outputs_load_external_inputs_from_the_bazel_execution_root(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workspace = root / "worktree"
            workspace.mkdir()
            execution_root = root / "isolated-output/execroot/_main"
            files = ["bazel-out/ios-arm64/bin/NuxieSDK.zip",
                     "external/+runtime+nux_runtime_release/Nux.xcframework/Info.plist"]
            for name in files:
                file = execution_root / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text("configured output: " + name)

            def bazel_response(command, *, capture=False):
                self.assertTrue(capture)
                if "cquery" in command:
                    self.assertIn("--platforms=selected-ios-platform", command)
                    return "\n".join(files)
                self.assertEqual(command[-3:], ["info", "execution_root", "--noshow_progress"])
                return str(execution_root)

            with patch.object(sdk, "ROOT", workspace), patch.object(sdk, "run", side_effect=bazel_response), \
                    patch.dict("os.environ", {"NUXIE_BAZEL_BIN": "selected-bazel"}, clear=True):
                result = sdk.outputs("//:NuxieSDK", ["--platforms=selected-ios-platform"])
            self.assertEqual([file.read_text() for file in result],
                             ["configured output: " + name for name in files])
            self.assertTrue(all(file.is_relative_to(execution_root) for file in result))
            self.assertFalse((workspace / "external").exists())

    def test_installed_policy_uses_guarded_frontend_and_owns_job_and_output_options(self):
        with patch.dict('os.environ', {'NUXIE_CI_RUNNER_POLICY_VERSION': '2'}, clear=True):
            self.assertEqual(sdk.bazel_command(), [str(sdk.ROOT / 'scripts/bazel/bazel.sh')])
            self.assertFalse(any(value.startswith('--jobs') for value in sdk.options('Debug', 'ios-device', 'arm64')))
        with patch.dict('os.environ', {'NUXIE_CI_RUNNER_POLICY_VERSION': '2', 'NUXIE_IOS_BAZEL_OUTPUT_BASE': '/caller'}, clear=True):
            with self.assertRaises(ValueError):
                sdk.bazel_command()

    def test_cache_override_reaches_bazel_without_overriding_worktree_output_base(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with patch.object(sdk, "ROOT", root), \
                    patch.dict("os.environ", {"NUXIE_BAZEL_BIN": "selected-bazel",
                                              "NUXIE_BAZEL_CACHE_DIR": str(root / "shared cache")}, clear=True):
                command = sdk.bazel_command()
            self.assertEqual(command, ["selected-bazel", "--nosystem_rc", "--nohome_rc",
                                       "--bazelrc=" + str(root / ".bazel-cache.local.bazelrc")])
            self.assertIn(str(root / "shared cache/actions"),
                          (root / ".bazel-cache.local.bazelrc").read_text())

    def test_owned_output_preserves_unrelated_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "ios-device/Release/Nuxie.framework/Nuxie"
            binary.parent.mkdir(parents=True)
            binary.write_bytes(b"owned output")
            result = sdk.manifest(root, [], "c" * 40, False,
                                  {"release": "pin", "url": "url", "checksum": "hash"},
                                  {"buildSourceRevision": "b" * 40, "runtimeIdentity": "identity"})
            (root / "sdk-artifacts.json").write_text(json.dumps(result))
            sdk.check_owned_output(root)
            unrelated = root / "my-notes.txt"
            unrelated.write_text("retain this file")
            with self.assertRaises(ValueError):
                sdk.check_owned_output(root)
            self.assertEqual(unrelated.read_text(), "retain this file")
            self.assertEqual(binary.read_bytes(), b"owned output")

    def test_runtime_inputs_follow_exact_platform_slice_metadata(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            runtime = root / "runtime/Nux.xcframework"
            libraries = []
            for identifier, target, variant, architectures in [
                ("device", "ios", "", ["arm64"]),
                ("simulator", "ios", "simulator", ["arm64", "x86_64"]),
                ("mac", "macos", "", ["arm64", "x86_64"]),
            ]:
                headers = runtime / identifier / "Headers"
                headers.mkdir(parents=True)
                (headers / "module.modulemap").write_text("module NuxC {}")
                (runtime / identifier / "runtime.a").write_bytes(b"archive")
                libraries.append({"LibraryIdentifier": identifier, "LibraryPath": "runtime.a",
                                  "HeadersPath": "Headers", "SupportedPlatform": target,
                                  "SupportedPlatformVariant": variant, "SupportedArchitectures": architectures})
            (runtime / "Info.plist").write_bytes(plistlib.dumps({"AvailableLibraries": libraries}))
            selected = sdk.runtime_dependencies(root, "ios-simulator", ["arm64", "x86_64"])
            self.assertEqual(selected["module"], "NuxC")
            self.assertEqual(selected["library"], "runtime/Nux.xcframework/simulator/runtime.a")
            self.assertEqual(selected["moduleMap"], "runtime/Nux.xcframework/simulator/Headers/module.modulemap")
            self.assertEqual(sdk.runtime_dependencies(root, "ios-device", ["arm64"])["library"],
                             "runtime/Nux.xcframework/device/runtime.a")
            with self.assertRaises(ValueError):
                sdk.runtime_dependencies(root, "ios-device", ["x86_64"])
            (runtime / "simulator/Headers/module.modulemap").unlink()
            with self.assertRaises(ValueError):
                sdk.runtime_dependencies(root, "ios-simulator", ["arm64"])

    def test_manifest_retains_exact_release_and_source_identity(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            file = root / "ios-device/Release/Nuxie.framework/Nuxie"
            file.parent.mkdir(parents=True)
            file.write_bytes(b"native sdk binary")
            resource = root / "ios-device/Release/Nuxie_Nuxie.bundle/timezone-bundle.json"
            resource.parent.mkdir(parents=True)
            resource.write_bytes(b"{}")
            artifact = {"release": "nux-apple-v0.10.0", "url": "https://example.test/pinned.zip", "checksum": "a" * 64}
            artifact_set = {"buildSourceRevision": "b" * 40, "runtimeIdentity": "0.10.13@" + "b" * 40}
            result = sdk.manifest(root, [{"platform": "ios-device"}], "c" * 40, False, artifact, artifact_set, "d" * 64)
            self.assertEqual(result["schemaVersion"], 1)
            self.assertEqual(result["sdk"], "ios")
            self.assertEqual(result["runtime"], {
                **artifact, "sourceCommit": "b" * 40, "identity": "0.10.13@" + "b" * 40,
                "path": "runtime/Nux.xcframework",
            })
            self.assertFalse(result["sourceDirty"])
            self.assertEqual(result["sourceContentDigest"], "d" * 64)
            self.assertEqual(result["artifacts"][0]["path"], "ios-device/Release/Nuxie.framework/Nuxie")
            self.assertEqual(result["artifacts"][0]["sha256"], hashlib.sha256(b"native sdk binary").hexdigest())
            self.assertEqual(result["artifacts"][0]["size"], 17)
            self.assertEqual(result["artifacts"][1]["kind"], "resource-file")
            self.assertEqual(result, sdk.manifest(root, [{"platform": "ios-device"}], "c" * 40, False, artifact, artifact_set, "d" * 64))

    def test_manifest_records_framework_symlink_contract(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "Nuxie.framework/Versions/A/Nuxie"
            binary.parent.mkdir(parents=True)
            binary.write_bytes(b"native binary")
            (root / "Nuxie.framework/Nuxie").symlink_to("Versions/A/Nuxie")
            result = sdk.manifest(root, [], "c" * 40, True,
                                  {"release": "pin", "url": "url", "checksum": "hash"},
                                  {"buildSourceRevision": "b" * 40, "runtimeIdentity": "identity"})
            self.assertEqual(result["symlinks"], [{"path": "Nuxie.framework/Nuxie", "target": "Versions/A/Nuxie"}])
            self.assertEqual(len(result["artifacts"]), 1)
            self.assertTrue(result["sourceDirty"])

    def test_owning_target_output_rejects_unrelated_frameworks(self):
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / "NuxieSDK.zip"
            archive.write_bytes(b"archive")
            self.assertEqual(sdk.owning_archive([archive, Path(directory) / "TestHost.zip"], "NuxieSDK"), archive)
            with self.assertRaises(ValueError):
                sdk.owning_archive([Path(directory) / "TestHost.zip"], "NuxieSDK")
            with self.assertRaises(ValueError):
                sdk.owning_archive([archive, archive], "NuxieSDK")

    def test_framework_extraction_preserves_macos_links(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / "sdk.zip"
            with zipfile.ZipFile(archive, "w") as bundle:
                bundle.writestr("Nuxie.framework/Versions/A/Nuxie", b"native")
                link = zipfile.ZipInfo("Nuxie.framework/Nuxie")
                link.external_attr = 0o120777 << 16
                bundle.writestr(link, "Versions/A/Nuxie")
            stage = root / "stage"
            stage.mkdir()
            framework = sdk.extract_framework(archive, stage)
            self.assertTrue((framework / "Nuxie").is_symlink())
            self.assertEqual((framework / "Nuxie").read_bytes(), b"native")

    def test_framework_archive_cannot_write_outside_stage(self):
        for entry, content, mode in [
            ("../escape", b"escape", 0o100644),
            ("Nuxie.framework/link", b"../../escape", 0o120777),
        ]:
            with self.subTest(entry=entry), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                archive = root / "sdk.zip"
                with zipfile.ZipFile(archive, "w") as bundle:
                    member = zipfile.ZipInfo(entry)
                    member.external_attr = mode << 16
                    bundle.writestr(member, content)
                stage = root / "stage"
                stage.mkdir()
                with self.assertRaises(ValueError):
                    sdk.extract_framework(archive, stage)
                self.assertFalse((root / "escape").exists())

    def test_distribution_rejects_local_runtime_before_any_bazel_action(self):
        args = argparse.Namespace(output="/tmp/unused-sdk-output", platform=["ios-device"], configuration="Release")
        for selection in (None, "1"):
            with patch.dict("os.environ", {}, clear=True), patch.object(sdk, "run") as run:
                if selection is not None:
                    os.environ["NUX_RUNTIME_USE_LOCAL"] = selection
                with self.assertRaises(ValueError):
                    sdk.prepare(args)
                run.assert_not_called()

    def test_distribution_rejects_dirty_source_before_any_bazel_action(self):
        with tempfile.TemporaryDirectory() as directory:
            args = argparse.Namespace(output=directory, platform=["ios-device"], configuration="Release")
            with patch.dict("os.environ", {"NUX_RUNTIME_USE_LOCAL": "0"}), \
                    patch.object(sdk, "source_identity", return_value=("a" * 40, True, "b" * 64)), \
                    patch.object(sdk, "run") as run:
                with self.assertRaisesRegex(ValueError, "requires committed source"):
                    sdk.prepare(args)
                run.assert_not_called()

    def test_distribution_rejects_unsupported_architecture_before_any_bazel_action(self):
        with tempfile.TemporaryDirectory() as directory:
            args = argparse.Namespace(output=directory, platform=["ios-device"], configuration="Release", architecture=["x86_64"])
            with patch.dict("os.environ", {"NUX_RUNTIME_USE_LOCAL": "0"}), \
                    patch.object(sdk, "source_identity", return_value=("a" * 40, False, "b" * 64)), \
                    patch.object(sdk, "run") as run:
                with self.assertRaisesRegex(ValueError, "supported by each requested SDK platform"):
                    sdk.prepare(args)
                run.assert_not_called()

    def test_source_addressed_consumer_rejects_development_artifacts_before_swiftc(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / "sdk-artifacts.json"
            manifest.write_text(json.dumps({"sourceDirty": True, "sourceContentDigest": "a" * 64}))
            with patch.object(consumer, "checked") as checked:
                with self.assertRaisesRegex(ValueError, "requires committed source"):
                    consumer.verify(manifest, "ios-device", "Release", "arm64")
                checked.assert_not_called()


class SourceIdentityTests(unittest.TestCase):
    def test_git_content_identity_covers_dirty_source_and_excludes_owned_outputs(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            def git(*args):
                return subprocess.run(["git", *args], cwd=root, check=True, text=True, capture_output=True).stdout.strip()
            git("init", "--quiet")
            (root / ".gitignore").write_text((sdk.ROOT / ".gitignore").read_text())
            source = root / "Swift source.swift"
            source.write_text("public let version = 1\n")
            git("add", ".")
            git("-c", "user.name=SDK Contract", "-c", "user.email=sdk-contract@example.test",
                "commit", "--quiet", "-m", "fixture")
            output = root / "products"
            with patch.object(sdk, "ROOT", root):
                initial = sdk.source_identity([output])
                self.assertEqual(initial[0], git("rev-parse", "HEAD"))
                self.assertFalse(initial[1])
                self.assertEqual(len(initial[2]), 64)
                output.mkdir()
                (output / "sdk-artifacts.json").write_text("generated output")
                for name in ("output/pipeline/bazel/invocation.bep.json", "output/native-products/ios/Debug/sdk-artifacts.json",
                             "output/native-products/ios/Release/sdk-artifacts.json"):
                    generated = root / name
                    generated.parent.mkdir(parents=True, exist_ok=True)
                    generated.write_text("generated output")
                self.assertEqual(sdk.source_identity([output]), initial)
                source.write_text("public let version = 2\n")
                modified = sdk.source_identity([output])
                self.assertEqual(modified[0], initial[0])
                self.assertTrue(modified[1])
                self.assertNotEqual(modified[2], initial[2])
                source.write_text("public let version = 1\n")
                self.assertEqual(sdk.source_identity([output]), initial)
                added = root / "untracked.swift\n"
                added.write_text("public let added = true\n")
                untracked = sdk.source_identity([output])
                self.assertTrue(untracked[1])
                self.assertNotEqual(untracked[2], initial[2])
                added.unlink()
                source.unlink()
                deleted = sdk.source_identity([output])
                self.assertTrue(deleted[1])
                self.assertNotEqual(deleted[2], initial[2])


class NativeCommandSelectionTests(unittest.TestCase):
    def test_make_default_destination_excludes_simctl_status_and_trailing_whitespace(self):
        with tempfile.TemporaryDirectory() as directory:
            binary = Path(directory) / "xcrun"
            inventory = {
                "runtimes": [{"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-0", "version": "27.0", "isAvailable": True,
                              "supportedDeviceTypes": [{"identifier": "pro-max"}]}],
                "devicetypes": [{"identifier": "pro-max", "name": "iPhone 18 Pro Max", "productFamily": "iPhone",
                                 "minRuntimeVersion": 27 << 16, "maxRuntimeVersion": 0xffffffff}],
                "devices": {"iOS-27-0": [{"name": "Custom name", "udid": "0E2E4AD4", "state": "Shutdown"}]},
            }
            binary.write_text("#!/bin/sh\ncat <<'DEVICES'\n" + json.dumps(inventory) + "\nDEVICES\n")
            binary.chmod(0o755)
            for inherited in ({}, {"MAKEFLAGS": " -- TEST_DESTINATION=inherited",
                                   "MAKEOVERRIDES": "TEST_DESTINATION=inherited"}):
                with self.subTest(inherited=inherited):
                    environment = {key: value for key, value in {**os.environ, **inherited}.items()
                                   if key not in {"TEST_DESTINATION", "TEST_SIMULATOR_NAME", "TEST_SIMULATOR_OS",
                                                  "MAKEFLAGS", "GNUMAKEFLAGS", "MFLAGS", "MAKEOVERRIDES"}}
                    # Parent make command-line variables travel through MAKEFLAGS
                    # too; this dry run must exercise the repository's defaults.
                    environment["PATH"] = directory + os.pathsep + environment["PATH"]
                    result = subprocess.run(["make", "--no-print-directory", "-n", "test-native-runtime"],
                                            cwd=sdk.ROOT, env=environment, text=True, capture_output=True, check=True)
                    self.assertIn("--destination 'platform=iOS Simulator,name=iPhone 18 Pro Max,OS=27.0'", result.stdout)
                    self.assertNotIn("0E2E4AD4", result.stdout)
                    self.assertNotIn("Shutdown", result.stdout)

    def command(self, argv):
        env_patch = {} if "NUX_RUNTIME_USE_LOCAL" in os.environ else {"NUX_RUNTIME_USE_LOCAL": "0"}
        with patch.dict("os.environ", env_patch), patch.object(sdk, "default_test_simulator", return_value=("27.1", "iPhone 17 Pro")), patch.object(sdk, "pool_dispatch", return_value=None), patch("sys.argv", ["sdk.py", *argv]), patch.object(sdk, "bazel_command", return_value=["bazel"]), \
                patch.object(sdk, "run") as run, patch.object(sdk, "publish_build"), \
                patch.object(sdk, "verify_test_results"), \
                patch.object(sdk.platform, "machine", return_value="arm64"):
            sdk.main()
            return run.call_args.args[0]

    def test_pool_dispatch_keeps_suite_filter_and_remote_failure(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            installed = home / '.local/share/nuxie-homelab'; installed.mkdir(parents=True)
            receipt = home / 'received.json'
            (installed / 'sdk-task.py').write_text(
                'import json\nfrom pathlib import Path\n'
                'def route(root, arguments, **kwargs):\n'
                ' Path(' + repr(str(receipt)) + ').write_text(json.dumps({"arguments": arguments, "platform": kwargs["platform"]}))\n'
                ' return 17\n')
            args = ['test', '--suite', 'unit', '--test-filter', 'Module/Class/test']
            with patch.object(Path, 'home', return_value=home), patch('sys.argv', ['sdk.py', *args]), \
                    patch.dict(os.environ, {'_NUXIE_POOL_NESTED': '0'}), patch.object(sdk, 'run') as run:
                with self.assertRaises(SystemExit) as result: sdk.main()
                self.assertEqual(result.exception.code, 17)
                run.assert_not_called()
            self.assertEqual(json.loads(receipt.read_text()), {'arguments': args, 'platform': 'macos'})

    def test_pool_requires_only_xcode_for_macos_tests_and_keeps_ios_preflight(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            installed = home / ".local/share/nuxie-homelab"; installed.mkdir(parents=True)
            receipt = home / "received.json"
            (installed / "sdk-task.py").write_text(
                "import json\nfrom pathlib import Path\n"
                "def route(root, arguments, **kwargs):\n"
                " Path(" + repr(str(receipt)) + ").write_text(json.dumps(kwargs))\n"
                " return 0\n")
            for arguments, requirements in [
                (["--suite", "macos-runtime-executor"], ["xcode"]),
                (["--scheme", "NuxExecutorMacTests"], ["xcode"]),
                (["--suite", "macos-unit"], ["xcode"]),
                (["--suite", "runtime-executor"], None),
                (["--gate"], None),
                (["--suite", "macos-runtime-executor", "--platform", "ios-simulator"], None),
            ]:
                with self.subTest(arguments=arguments), patch.object(Path, "home", return_value=home), \
                        patch("sys.argv", ["sdk.py", "test", *arguments]), \
                        patch.dict(os.environ, {"_NUXIE_POOL_NESTED": "0"}), patch.object(sdk, "run") as run, \
                        patch.object(sdk, "STAGED_MACHINE", "missing/NuxMachine.xcframework"), \
                        patch.object(sdk, "STAGED_RUNTIME", "missing/Nux.xcframework"):
                    sdk.main()
                    run.assert_not_called()
                    actual = json.loads(receipt.read_text())
                    self.assertEqual(actual, {"platform": "macos", "outputs": {},
                        **({"requirements": requirements} if requirements is not None else {})})

    def test_pool_ships_a_staged_machine_library_with_the_task(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            installed = home / ".local/share/nuxie-homelab"; installed.mkdir(parents=True)
            receipt = home / "received.json"
            (installed / "sdk-task.py").write_text(
                "import json\nfrom pathlib import Path\n"
                "def route(root, arguments, **kwargs):\n"
                " Path(" + repr(str(receipt)) + ").write_text(json.dumps({k: str(v) for k, v in kwargs.get('input_files', {}).items()}))\n"
                " return 0\n")
            staged = home / "checkout"
            headers = staged / ".artifacts/NuxMachine.xcframework/ios-arm64-simulator/Headers"
            headers.mkdir(parents=True)
            (headers / "nux_machine_compile.h").write_text("")
            for arguments in (["--suite", "machine"], ["--gate"]):
                with self.subTest(arguments=arguments), patch.object(Path, "home", return_value=home), \
                        patch("sys.argv", ["sdk.py", "test", *arguments]), \
                        patch.dict(os.environ, {"_NUXIE_POOL_NESTED": "0"}), patch.object(sdk, "run") as run, \
                        patch.object(sdk, "ROOT", staged):
                    sdk.main()
                    run.assert_not_called()
                    self.assertEqual(json.loads(receipt.read_text()), {
                        ".artifacts/NuxMachine.xcframework": str(staged / ".artifacts/NuxMachine.xcframework")})

    def test_nested_pool_frontend_does_not_submit_itself_again(self):
        with patch.dict(os.environ, {'_NUXIE_POOL_NESTED': '1'}):
            self.assertIsNone(sdk.pool_dispatch(type('Args', (), {'command': 'test'})()))

    def test_pool_preparation_keeps_the_local_output_ownership_guard(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            with patch.object(sdk, 'ROOT', root), patch.dict(os.environ, {'NUX_RUNTIME_USE_LOCAL': '0'}):
                args = argparse.Namespace(output=str(root))
                with self.assertRaisesRegex(ValueError, 'dedicated artifact output'):
                    sdk.preparation_output(args)
                output = root / 'foreign'; output.mkdir(); (output/'mine').write_text('keep')
                args.output = str(output)
                with self.assertRaises(ValueError): sdk.preparation_output(args)
                self.assertEqual((output/'mine').read_text(), 'keep')

    def test_direct_test_frontend_selects_a_supported_host_simulator(self):
        command = self.command(['test', '--suite', 'unit'])
        self.assertIn('--ios_simulator_device=iPhone 17 Pro', command)
        self.assertIn('--ios_simulator_version=27.1', command)

    def test_macos_default_build_selects_macos_framework(self):
        command = self.command(["build", "--platform", "macos"])
        self.assertEqual(command[-1], "//:sdk_macos")
        self.assertIn("--platforms=@apple_support//platforms:macos_arm64", command)

    def test_release_device_build_uses_owning_sdk_target(self):
        command = self.command(["build", "--platform", "ios-device", "--configuration", "Release"])
        self.assertEqual(command[-1], "//:sdk")
        self.assertIn("--compilation_mode=opt", command)
        self.assertIn("--platforms=@apple_support//platforms:ios_arm64", command)
        self.assertIn("--ios_minimum_os=15.0", command)
        self.assertIn("--remote_download_outputs=all", command)

    def test_executor_suites_select_runtime_only_targets_and_platforms(self):
        for suite, target, platform in [
            ("runtime-executor", "NuxExecutorTests", "ios_sim_arm64"),
            ("macos-runtime-executor", "NuxExecutorMacTests", "macos_arm64"),
        ]:
            for selector in (["--suite", suite], ["--scheme", target]):
                with self.subTest(selector=selector):
                    command = self.command(["test", *selector])
                    self.assertEqual(command[-1], "//:" + target)
                    self.assertIn("--platforms=@apple_support//platforms:" + platform, command)
                    self.assertFalse(any(arg.startswith("--test_filter=") for arg in command))
                    self.assertEqual(any(arg.startswith("--ios_simulator_device=") for arg in command),
                                     platform == "ios_sim_arm64")
                    command = self.command(["test", *selector, "--test-filter",
                                            target + "/NuxExecutorTests/testExecutorShutdownIsIdempotentAndRejectsNewWork"])
                    self.assertIn("--test_filter=" + target +
                                  ".NuxExecutorTests/testExecutorShutdownIsIdempotentAndRejectsNewWork", command)

    def test_focused_runtime_suite_selects_runtime_executor_target(self):
        command = self.command(["test", "--suite", "native-runtime"])
        self.assertEqual(command[-1], "//:NuxExecutorTests")

    def test_make_scheme_and_xcode_selector_preserve_destination_and_filter(self):
        command = self.command(["test", "--scheme", "NuxieSDKUnitTests",
                                "--destination", "platform=iOS Simulator,name=iPhone 17 Pro,OS=26.5",
                                "--xcodebuild-test-flags=-quiet -only-testing:NuxieSDKUnitTests/NuxieNativeRuntimeTests"])
        self.assertEqual(command[-1], "//:NuxieSDKUnitTests")
        self.assertIn("--test_filter=NuxieSDKUnitTests.NuxieNativeRuntimeTests", command)
        self.assertIn("--ios_simulator_device=iPhone 17 Pro", command)
        self.assertIn("--ios_simulator_version=26.5", command)

    def test_all_suites_keep_macos_compilation_separate_from_ios(self):
        with patch.dict("os.environ", {"NUX_RUNTIME_USE_LOCAL": "0"}), patch.object(sdk, "default_test_simulator", return_value=("27.1", "iPhone 17 Pro")), patch.object(sdk, "pool_dispatch", return_value=None), patch("sys.argv", ["sdk.py", "test"]), patch.object(sdk, "bazel_command", return_value=["bazel"]), \
                patch.object(sdk, "verify_test_results"), \
                patch.object(sdk, "run") as run, patch.object(sdk.platform, "machine", return_value="arm64"):
            sdk.main()
        commands = [call.args[0] for call in run.call_args_list]
        expected = [
            ("NuxieSDKUnitTests", "ios_sim_arm64"),
            ("NuxExecutorTests", "ios_sim_arm64"),
            ("NuxTests", "ios_sim_arm64"),
            ("NuxieSDKIntegrationTests", "ios_sim_arm64"),
            ("NuxieSDKMacUnitTests", "macos_arm64"),
            ("NuxExecutorMacTests", "macos_arm64"),
            ("NuxMacTests", "macos_arm64"),
        ]
        self.assertEqual(len(commands), len(expected))
        for command, (target, platform) in zip(commands, expected):
            self.assertEqual(command[-1], "//:" + target)
            self.assertIn("--platforms=@apple_support//platforms:" + platform, command)

    def test_xcode_method_selectors_use_the_swift_runtime_class_identifier(self):
        command = self.command(["test", "--suite", "unit", "--test-filter",
                                "NuxieSDKUnitTests/ConformanceVectorTests/testCanonicalFixture"])
        self.assertIn("--test_filter=NuxieSDKUnitTests.ConformanceVectorTests/testCanonicalFixture", command)

    def test_xctest_zero_case_result_is_rejected_even_when_bazel_succeeds(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = root / "NuxieSDKUnitTests/test.log"
            log.parent.mkdir()
            log.write_text("Test Suite 'Selected tests' passed.\n"
                           "Executed 0 tests, with 0 failures (0 unexpected) in 0.000 seconds\n")
            with patch.object(sdk, "run", return_value=str(root)):
                with self.assertRaisesRegex(ValueError, "executed no XCTest cases"):
                    sdk.verify_test_results(["//:NuxieSDKUnitTests"])
                log.write_text("Test Suite 'ConformanceVectorTests' passed.\n"
                               "Executed 3 tests, with 0 failures (0 unexpected) in 0.001 seconds\n")
                sdk.verify_test_results(["//:NuxieSDKUnitTests"])
                log.unlink()
                with self.assertRaisesRegex(ValueError, "test log is missing"):
                    sdk.verify_test_results(["//:NuxieSDKUnitTests"])

    # The parallel lines are copied from a machine UI run with Xcode's
    # parallel testing on (pool request f1d461a1), which has no count line.
    PARALLEL_CLONE = "Clone 1 of NuxieSDKTest-5fc46178d2724179a97d31ce89192e76 - NuxMachineUITests-Runner (88694)"
    PARALLEL_START = ("** TEST EXECUTE SUCCEEDED **\n\nTesting started\n"
                      f"Test suite 'StillwaterPaywallPlansUITests' started on '{PARALLEL_CLONE}'\n")

    def verify_ui_log(self, text):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = root / "Tests/NuxMachineUITests/NuxMachineUITests/test.log"
            log.parent.mkdir(parents=True)
            log.write_text(text)
            with patch.object(sdk, "run", return_value=str(root)):
                sdk.verify_test_results(["//Tests/NuxMachineUITests:NuxMachineUITests"])

    def test_a_parallel_log_whose_tests_all_pass_counts_them_as_executed(self):
        self.verify_ui_log(self.PARALLEL_START
                           + "Test case 'StillwaterPaywallPlansUITests.testTheEveningOfferJoinsAndLeavesThePlans()' "
                           f"passed on '{self.PARALLEL_CLONE}' (39.243 seconds)\n"
                           + "Test case 'StillwaterPaywallPlansUITests.testTheOpenPaywallFollowsThePhone()' "
                           f"passed on '{self.PARALLEL_CLONE}' (12.897 seconds)\n")

    def test_a_parallel_log_with_a_failing_test_still_counts_its_tests_as_executed(self):
        # As for a serial log, which counts "Executed N tests" whatever their
        # failures; the test's own exit status reports the failure.
        self.verify_ui_log(self.PARALLEL_START
                           + "Test case 'StillwaterPaywallPlansUITests.testTheEveningOfferJoinsAndLeavesThePlans()' "
                           f"passed on '{self.PARALLEL_CLONE}' (39.243 seconds)\n"
                           + "Test case 'StillwaterPaywallPlansUITests.testTheOpenPaywallFollowsThePhone()' "
                           f"failed on '{self.PARALLEL_CLONE}' (12.897 seconds)\n")

    def test_a_parallel_log_with_no_test_cases_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "executed no XCTest cases"):
            self.verify_ui_log(self.PARALLEL_START)

    def test_ci_uses_owned_output_root_batch_mode_and_standalone_launcher(self):
        with patch.dict("os.environ", {"CI": "1", "NUXIE_BAZEL_OUTPUT_USER_ROOT": "/tmp/owned CI"}, clear=True), \
                patch.object(sdk.shutil, "which", return_value=None), \
                patch.object(sdk, "ROOT", Path("/isolated/standalone")), \
                patch.object(sdk, "installed_bazelisk", return_value="/cache/verified-bazelisk"):
            command = sdk.bazel_command()
        self.assertEqual(command, ["/cache/verified-bazelisk", "--nosystem_rc", "--nohome_rc",
                                   "--output_user_root=/tmp/owned CI", "--batch"])

    def test_explicit_batch_and_storekit_diagnostic_environment_are_preserved(self):
        # The cleared environment selects the pinned runtime, so the result doesn't depend on a staged local one.
        with patch.dict("os.environ", {"NUXIE_BAZEL_BIN": "bazel", "NUXIE_BAZEL_BATCH": "1",
                                       "NUXIE_STOREKIT_REQUIRE_AVAILABLE": "0", "NUX_RUNTIME_USE_LOCAL": "0"}, clear=True):
            self.assertIn("--batch", sdk.bazel_command())
            command = self.command(["test", "--suite", "storekit"])
        self.assertIn("--test_env=NUXIE_STOREKIT_REQUIRE_AVAILABLE=0", command)

    def test_framework_publication_is_checked_before_replacing_previous_output(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / "NuxieSDK.zip"
            with zipfile.ZipFile(archive, "w") as zip:
                zip.writestr("Nuxie.framework/Nuxie", b"new framework")
            previous = root / ".bazel-artifacts/build/ios-simulator/Debug/Nuxie.framework/Nuxie"
            previous.parent.mkdir(parents=True)
            previous.write_bytes(b"previous framework")
            with patch.object(sdk, "ROOT", root), patch.object(sdk, "outputs", return_value=[archive]), \
                    patch.object(sdk, "stage_framework_dependencies", return_value=[]), \
                    patch.object(sdk, "run", side_effect=subprocess.CalledProcessError(1, "audit")):
                with self.assertRaises(subprocess.CalledProcessError):
                    sdk.publish_build("//:sdk", [], "ios-simulator", "Debug")
            self.assertEqual(previous.read_bytes(), b"previous framework")
            with patch.object(sdk, "ROOT", root), patch.object(sdk, "outputs", return_value=[archive]), \
                    patch.object(sdk, "stage_framework_dependencies", return_value=[]), patch.object(sdk, "run"):
                sdk.publish_build("//:sdk", [], "ios-simulator", "Debug")
            self.assertEqual(previous.read_bytes(), b"new framework")

    def test_framework_publication_retains_owning_runtime_module_and_platform_c_headers(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            module = root / "compiled/NuxEngine.swiftmodule"
            module.parent.mkdir()
            module.write_bytes(b"configured runtime module")
            nux_module = root / "compiled/Nux.swiftmodule"
            nux_module.write_bytes(b"configured standalone module")
            runtime = root / "Nux.xcframework"
            libraries = []
            for identifier, variant in [("device", ""), ("simulator", "simulator")]:
                headers = runtime / identifier / "Headers"
                headers.mkdir(parents=True)
                (headers / "module.modulemap").write_text("module NuxC { header \"nux.h\" }")
                (headers / "nux.h").write_text(identifier + " C ABI")
                libraries.append({"LibraryIdentifier": identifier, "HeadersPath": "Headers",
                                  "SupportedPlatform": "ios", "SupportedPlatformVariant": variant,
                                  "SupportedArchitectures": ["arm64"]})
            (runtime / "Info.plist").write_bytes(plistlib.dumps({"AvailableLibraries": libraries}))
            stage = root / "stage"
            stage.mkdir()
            flags = ["--platforms=simulator"]
            with patch.object(sdk, "outputs", return_value=[module, nux_module]) as outputs, \
                    patch.object(sdk, "runtime_root", return_value=runtime), \
                    patch.object(sdk, "bazel_command", return_value=["bazel"]), \
                    patch.object(sdk, "run") as build:
                sdk.stage_framework_dependencies("NuxieSDK", flags, "ios-simulator", stage)
            build.assert_called_once_with(["bazel", "build", *flags,
                "--aspects=//scripts/bazel:sdk.bzl%sdk_runtime_imports_aspect",
                "--output_groups=sdk_runtime_imports", "//:NuxieSDK"])
            outputs.assert_called_once_with('filter("^(//:NuxEngine|//:Nux|//Sources/NuxMachine:NuxMachine)$", deps(//:NuxieSDK))', flags)
            self.assertEqual((stage / "NuxEngine.swiftmodule").read_bytes(), module.read_bytes())
            self.assertEqual((stage / "Nux.swiftmodule").read_bytes(), nux_module.read_bytes())
            self.assertEqual((stage / "runtime-headers/nux.h").read_text(), "simulator C ABI")

    def test_framework_publication_retains_configured_machine_module_when_present(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            runtime_module = root / "compiled/NuxEngine.swiftmodule"
            nux_module = root / "compiled/Nux.swiftmodule"
            machine_module = root / "compiled/NuxMachine.swiftmodule"
            runtime_module.parent.mkdir()
            runtime_module.write_bytes(b"configured runtime module")
            nux_module.write_bytes(b"configured standalone module")
            machine_module.write_bytes(b"configured machine module")
            runtime = root / "Nux.xcframework"
            headers = runtime / "simulator/Headers"
            headers.mkdir(parents=True)
            (headers / "module.modulemap").write_text('module NuxC { header "nux.h" }')
            (headers / "nux.h").write_text("simulator C ABI")
            (runtime / "Info.plist").write_bytes(plistlib.dumps({"AvailableLibraries": [
                {"LibraryIdentifier": "simulator", "HeadersPath": "Headers",
                 "SupportedPlatform": "ios", "SupportedPlatformVariant": "simulator",
                 "SupportedArchitectures": ["arm64"]}
            ]}))
            stage = root / "stage"
            stage.mkdir()
            flags = ["--platforms=simulator"]
            with patch.object(sdk, "outputs", return_value=[runtime_module, nux_module, machine_module]) as outputs, \
                    patch.object(sdk, "runtime_root", return_value=runtime), \
                    patch.object(sdk, "bazel_command", return_value=["bazel"]), \
                    patch.object(sdk, "run"):
                sdk.stage_framework_dependencies("NuxieSDK", flags, "ios-simulator", stage)
            outputs.assert_called_once_with('filter("^(//:NuxEngine|//:Nux|//Sources/NuxMachine:NuxMachine)$", deps(//:NuxieSDK))', flags)
            self.assertEqual((stage / "NuxMachine.swiftmodule").read_bytes(), machine_module.read_bytes())

    def test_preparation_rejects_local_machine_override_and_skips_pool_machine_stage(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            with patch.object(sdk, "ROOT", root), patch.dict(os.environ, {
                "NUX_RUNTIME_USE_LOCAL": "0",
                "NUX_MACHINE_USE_LOCAL": "1",
            }):
                args = argparse.Namespace(output=str(root / "out"))
                with self.assertRaisesRegex(ValueError, "cannot use a local NuxMachine stage"):
                    sdk.preparation_output(args)

    def test_consumer_checker_supports_per_architecture_machine_dependencies(self):
        spec = importlib.util.spec_from_file_location("check_consumer", Path(__file__).resolve().parent / "check-consumer.py")
        check_consumer = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(check_consumer)
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fw = root / "ios-simulator/Release/Nuxie.framework"
            (fw / "Headers").mkdir(parents=True)
            (fw / "Headers/Nuxie.h").write_bytes(b"// header")
            res = root / "ios-simulator/Release/Nuxie_Nuxie.bundle"
            res.mkdir(parents=True)
            for name in ("PrivacyInfo.xcprivacy", "timezone-bundle.json", "LICENSE-unicode.txt"):
                (res / name).write_text("ok")
            engine_res = root / "ios-simulator/Release/Nuxie_NuxEngine.bundle"
            engine_res.mkdir(parents=True)
            (engine_res / "PrivacyInfo.xcprivacy").write_text("ok")
            (root / "runtime/Nux.xcframework/sim/Headers").mkdir(parents=True)
            (root / "runtime/NuxMachine.xcframework/sim/Headers").mkdir(parents=True)
            for arch, mods in (("arm64", ("Nuxie", "Nux", "NuxEngine", "NuxMachine")), ("x86_64", ("Nuxie", "Nux", "NuxEngine"))):
                static = root / f"ios-simulator/Release/static/{arch}"
                static.mkdir(parents=True)
                (static / "Nuxie.h").write_bytes(b"// header")
                for mod in mods:
                    (static / f"{mod}.swiftmodule").write_bytes(b"mod")
            manifest = {
                "sourceDirty": False,
                "products": [{
                    "platform": "ios-simulator",
                    "configuration": "Release",
                    "framework": "ios-simulator/Release/Nuxie.framework",
                    "architectures": ["arm64", "x86_64"],
                    "swiftDependencies": ["NuxEngine", "Nux", "NuxMachine"],
                    "swiftModules": [
                        {"module": "Nuxie", "architecture": "arm64", "path": "ios-simulator/Release/static/arm64/Nuxie.swiftmodule"},
                        {"module": "Nux", "architecture": "arm64", "path": "ios-simulator/Release/static/arm64/Nux.swiftmodule"},
                        {"module": "NuxEngine", "architecture": "arm64", "path": "ios-simulator/Release/static/arm64/NuxEngine.swiftmodule"},
                        {"module": "NuxMachine", "architecture": "arm64", "path": "ios-simulator/Release/static/arm64/NuxMachine.swiftmodule"},
                        {"module": "Nuxie", "architecture": "x86_64", "path": "ios-simulator/Release/static/x86_64/Nuxie.swiftmodule"},
                        {"module": "Nux", "architecture": "x86_64", "path": "ios-simulator/Release/static/x86_64/Nux.swiftmodule"},
                        {"module": "NuxEngine", "architecture": "x86_64", "path": "ios-simulator/Release/static/x86_64/NuxEngine.swiftmodule"},
                    ],
                    "swiftHeaders": [
                        {"module": "Nuxie", "architecture": "arm64", "path": "ios-simulator/Release/static/arm64/Nuxie.h"},
                        {"module": "Nuxie", "architecture": "x86_64", "path": "ios-simulator/Release/static/x86_64/Nuxie.h"},
                    ],
                    "resourceBundles": [
                        "ios-simulator/Release/Nuxie_Nuxie.bundle",
                        "ios-simulator/Release/Nuxie_NuxEngine.bundle",
                    ],
                    "nativeDependencies": [
                        {"module": "NuxC", "headers": "runtime/Nux.xcframework/sim/Headers"},
                        {"module": "NuxMachineC", "headers": "runtime/NuxMachine.xcframework/sim/Headers", "architectures": ["arm64"]},
                    ],
                }],
            }
            manifest_path = root / "sdk-artifacts.json"
            manifest_path.write_text(json.dumps(manifest))
            calls = []
            with patch.object(check_consumer.subprocess, "check_output", return_value="/sdk"), \
                    patch.object(check_consumer, "checked", side_effect=calls.append):
                check_consumer.verify(manifest_path, "ios-simulator", "Release", "arm64")
                check_consumer.verify(manifest_path, "ios-simulator", "Release", "x86_64")
            self.assertEqual(len(calls), 4)
            # arm64 includes NuxMachineC headers; x86_64 does not
            self.assertIn(str(root / "runtime/NuxMachine.xcframework/sim/Headers"), calls[0])
            self.assertNotIn(str(root / "runtime/NuxMachine.xcframework/sim/Headers"), calls[2])

    def test_validate_machine_selection_rejects_missing_local_stage_before_pool(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            with patch.object(sdk, "ROOT", root), patch.dict(os.environ, {"NUX_MACHINE_USE_LOCAL": "1"}):
                with self.assertRaisesRegex(ValueError, "No NuxMachine xcframework is staged"):
                    sdk.validate_machine_selection("build")
            with patch.object(sdk, "ROOT", root), patch.dict(os.environ, {"NUX_MACHINE_USE_LOCAL": "bogus"}):
                with self.assertRaisesRegex(ValueError, "NUX_MACHINE_USE_LOCAL must be unset, 1 or 0"):
                    sdk.validate_machine_selection("build")

    def test_staged_machine_purpose_reads_universal_simulator_slice_and_symlinks(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = root / "real/NuxMachine.xcframework"
            headers = bundle / "ios-arm64_x86_64-simulator/Headers"
            headers.mkdir(parents=True)
            (headers / "nux_machine_compile.h").write_text("")
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"AvailableLibraries": [
                {"LibraryIdentifier": "ios-arm64_x86_64-simulator", "HeadersPath": "Headers",
                 "SupportedPlatform": "ios", "SupportedPlatformVariant": "simulator",
                 "SupportedArchitectures": ["arm64", "x86_64"]},
            ]}))
            link = root / "NuxMachine.xcframework"
            link.symlink_to(bundle)
            self.assertEqual(sdk.staged_machine_purpose(link), "tests-only")
            (headers / "nux_machine_compile.h").unlink()
            self.assertEqual(sdk.staged_machine_purpose(link), "product")
            nested = headers / "NuxMachineC"
            nested.mkdir()
            (nested / "nux_machine_compile.h").write_text("")
            self.assertEqual(sdk.staged_machine_purpose(link), "tests-only")

    def test_machine_dependencies_resolves_nested_nux_machine_c_modulemap(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = root / "runtime/NuxMachine.xcframework"
            slice_dir = bundle / "ios-arm64-simulator"
            nested = slice_dir / "Headers/NuxMachineC"
            nested.mkdir(parents=True)
            (slice_dir / "libnux_machine_capi.a").write_bytes(b"archive")
            (nested / "module.modulemap").write_text('module NuxMachineC { header "nux_machine.h" }\n')
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"AvailableLibraries": [
                {"LibraryIdentifier": "ios-arm64-simulator", "LibraryPath": "libnux_machine_capi.a",
                 "HeadersPath": "Headers", "SupportedPlatform": "ios",
                 "SupportedPlatformVariant": "simulator", "SupportedArchitectures": ["arm64"]},
            ]}))
            dep = sdk.machine_dependencies(root, "ios-simulator", ["arm64"])
            self.assertEqual(dep["headers"], "runtime/NuxMachine.xcframework/ios-arm64-simulator/Headers")
            self.assertEqual(dep["moduleMap"], "runtime/NuxMachine.xcframework/ios-arm64-simulator/Headers/NuxMachineC/module.modulemap")

    def test_machine_and_runtime_root_materialize_when_pruned_from_execroot(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            machine_info = root / "execroot/external/+runtime+nux_machine/NuxMachine.xcframework/Info.plist"
            runtime_info = root / "execroot/external/+runtime+nux_runtime_release/Nux.xcframework/Info.plist"
            calls = []

            def fake_run(command, **kwargs):
                calls.append(command)
                if "@nux_machine//:xcframework" in command:
                    machine_info.parent.mkdir(parents=True, exist_ok=True)
                    machine_info.write_text("plist")
                elif "@nux_runtime_release//:xcframework" in command:
                    runtime_info.parent.mkdir(parents=True, exist_ok=True)
                    runtime_info.write_text("plist")

            with patch.object(sdk, "bazel_command", return_value=["bazel"]), \
                    patch.object(sdk, "outputs", return_value=[machine_info]), \
                    patch.object(sdk, "run", side_effect=fake_run):
                resolved = sdk.machine_root(["--cpu=ios_sim_arm64"])
            self.assertEqual(resolved, machine_info.parent)
            self.assertEqual(calls, [["bazel", "build", "--cpu=ios_sim_arm64", "@nux_machine//:xcframework"]])

            calls.clear()
            with patch.object(sdk, "bazel_command", return_value=["bazel"]), \
                    patch.object(sdk, "outputs", return_value=[runtime_info]), \
                    patch.object(sdk, "run", side_effect=fake_run):
                resolved = sdk.runtime_root(["--cpu=ios_sim_arm64"])
            self.assertEqual(resolved, runtime_info.parent)
            self.assertEqual(calls, [["bazel", "build", "--cpu=ios_sim_arm64", "@nux_runtime_release//:xcframework"]])


class AuthoredAppMetadataTests(unittest.TestCase):
    def test_application_publication_uses_the_authored_bundle_archive_from_its_alias(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / "NuxieExperienceRuntimeHost.ipa"
            with zipfile.ZipFile(archive, "w") as bundle:
                bundle.writestr("Payload/NuxieExperienceRuntimeHost.app/Info.plist", b"authored bundle")
            with patch.object(sdk, "ROOT", root), patch.object(sdk, "outputs", return_value=[archive]):
                sdk.publish_build("//:NuxieExperienceRuntimeHostApp", [], "ios-simulator", "Debug")
            published = root / ".bazel-artifacts/build/ios-simulator/Debug/NuxieExperienceRuntimeHost.app/Info.plist"
            self.assertEqual(published.read_bytes(), b"authored bundle")

    def test_app_version_resolution_retains_native_settings_and_authored_metadata(self):
        source = sdk.ROOT / "Tests/ExperienceRuntimeHostApp/Sources/Info.plist"
        authored = plistlib.loads(source.read_bytes())
        resolved = plistlib.loads(app_plist.app_plist(source.read_bytes(), "0.1.0", "1"))
        self.assertEqual(resolved["CFBundleShortVersionString"], "0.1.0")
        self.assertEqual(resolved["CFBundleVersion"], "1")
        self.assertEqual(resolved["CFBundleExecutable"], "$(EXECUTABLE_NAME)")
        self.assertEqual(resolved["CFBundleIdentifier"], "$(PRODUCT_BUNDLE_IDENTIFIER)")
        for key in authored.keys() - {"CFBundleShortVersionString", "CFBundleVersion"}:
            self.assertEqual(resolved[key], authored[key])


if __name__ == "__main__":
    unittest.main()
