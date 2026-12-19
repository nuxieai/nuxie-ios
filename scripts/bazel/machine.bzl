"""The Nux machine's module, its test support, its simulator suite, the
runtime host app's screen for it and its UI test.

The module is declared whenever a machine library is staged at
.artifacts/NuxMachine.xcframework: the product library (no compiler) or the
tests-only one (the .pr compiler and a fixed stand-in world). Everything
else here exists only while the tests-only library is staged, and the
module itself is testonly then. With nothing staged these macros declare
nothing, so the SDK's graph is the graph without the machine. Nothing in
the Nuxie product depends on them.
"""

load("@nux_machine//:staged.bzl", "MACHINE_PURPOSE")
load("@rules_apple//apple:ios.bzl", "ios_ui_test", "ios_unit_test")
load("@rules_apple//apple:resources.bzl", "apple_resource_group")
load("@rules_swift//swift:swift_library.bzl", "swift_library")
load("//scripts/bazel:sdk.bzl", "sdk_ios_test_runner", "sdk_nux_machine_copts", "sdk_test_library")

_TESTS_ONLY = MACHINE_PURPOSE == "tests-only"

def nux_machine_module(name):
    """The Swift module over the unified NuxMachineC ABI (or tests-only compiler archive when staged)."""
    swift_library(
        name = name,
        testonly = _TESTS_ONLY,
        module_name = "NuxMachine",
        package_name = "Nuxie",
        srcs = native.glob(["*.swift"]),
        copts = ["-swift-version", "5", "-strict-concurrency=complete"] + sdk_nux_machine_copts(),
        # NuxMachine is independent of Nuxie and Nux; standalone Nux and Nuxie depend on it on iOS.
        deps = ["//:NuxEngine", "@nux_machine//:machine" if _TESTS_ONLY else "@nux_runtime_release//:runtime"],
        visibility = [
            "//:__pkg__",
            "//Sources/NuxMachineTestSupport:__pkg__",
            "//Tests/ExperienceRuntimeHostApp/Machine:__pkg__",
            "//Tests/NuxMachineHostedTests:__pkg__",
            "//Tests/NuxMachineTests:__pkg__",
        ],
    )

def nux_machine_test_support(name):
    """The compile session, the stand-in store and the fixture readers the tests and host use."""
    if not _TESTS_ONLY:
        return
    swift_library(
        name = name,
        testonly = True,
        module_name = name,
        package_name = "Nuxie",
        srcs = native.glob(["*.swift"]),
        copts = ["-swift-version", "5", "-strict-concurrency=complete"] + sdk_nux_machine_copts(),
        deps = ["//:Nuxie", "//Sources/NuxMachine", "@nux_machine//:machine"],
        visibility = [
            "//Tests/ExperienceRuntimeHostApp/Machine:__pkg__",
            "//Tests/NuxMachineHostedTests:__pkg__",
            "//Tests/NuxMachineTests:__pkg__",
        ],
    )

def nux_machine_tests(name):
    """The simulator suite that drives the plan's compiled views with the machine."""
    if not _TESTS_ONLY:
        return
    sdk_test_library(
        name = name + "_sources",
        module_name = name,
        srcs = native.glob(["*.swift"]),
        strict_concurrency = True,
        deps = [
            "//:Nuxie",
            "//:Nux",
            "//:NuxEngine",
            "//Sources/NuxMachine",
            "//Sources/NuxMachineTestSupport",
        ],
    )
    apple_resource_group(
        name = name + "_fixtures",
        testonly = True,
        structured_resources = native.glob(["Fixtures/**"]),
        # Package-relative: the bundle holds stillwater/<file>.
        strip_structured_resources_prefixes = ["Fixtures"],
        # The staged runtime host app bundles the same files.
        visibility = ["//:__pkg__"],
    )
    # The same hostless runner as the SDK's unit suites, which is private
    # to the root package.
    sdk_ios_test_runner(
        name = name + "_runner",
        create_xcresult_bundle = True,
        reuse_simulator = False,
        xcodebuild_args = ["-parallel-testing-enabled", "NO"],
    )
    ios_unit_test(
        name = name,
        bundle_id = "com.nuxie.sdk.machine-tests",
        minimum_os_version = "15.0",
        runner = ":" + name + "_runner",
        deps = [":" + name + "_sources"],
        resources = [":" + name + "_fixtures"],
        size = "large",
    )

def nux_machine_hosted_tests(name):
    """The Nux host's tests, run in the runtime host app.

    A record's pages come up and go only in a window of an app's scene, and
    the machine suite above is hostless, with no scene.
    """
    if not _TESTS_ONLY:
        return
    sdk_test_library(
        name = name + "_sources",
        module_name = name,
        srcs = native.glob(["*.swift"]),
        strict_concurrency = True,
        deps = [
            "//:Nuxie",
            "//:Nux",
            "//:NuxEngine",
            "//Sources/NuxMachine",
            "//Sources/NuxMachineTestSupport",
        ],
    )
    sdk_ios_test_runner(
        name = name + "_runner",
        create_xcresult_bundle = True,
        reuse_simulator = False,
        xcodebuild_args = ["-parallel-testing-enabled", "NO"],
    )
    ios_unit_test(
        name = name,
        bundle_id = "com.nuxie.sdk.machine-hosted-tests",
        minimum_os_version = "15.0",
        runner = ":" + name + "_runner",
        # Its bundle carries the machine suite's fixtures.
        test_host = "//:NuxieExperienceRuntimeHostApp",
        deps = [":" + name + "_sources"],
        size = "large",
    )

def nux_machine_host(name):
    """The runtime host app's screen that starts a record and presents its sheet."""
    if not _TESTS_ONLY:
        return
    swift_library(
        name = name,
        testonly = True,
        module_name = name,
        package_name = "Nuxie",
        srcs = native.glob(["*.swift"]),
        copts = ["-swift-version", "5", "-strict-concurrency=complete"],
        deps = ["//:Nuxie", "//Sources/NuxMachine", "//Sources/NuxMachineTestSupport"],
        visibility = ["//:__pkg__"],
    )

def nux_machine_ui_tests(name):
    """The UI test that plays the paywall as a sheet in the runtime host app."""
    if not _TESTS_ONLY:
        return
    sdk_test_library(
        name = name + "_sources",
        module_name = name,
        srcs = native.glob(["*.swift"]),
    )
    # A simulator of its own for each run, removed after, as the machine
    # suite's runner does. Xcode runs the test classes three at a time, a
    # class to each of three clones it makes of that simulator in its own
    # testing device set ("Clone <n> of <the simulator's name>"); the
    # simulator pool deletes any of those clones still there with the
    # simulator. Xcode prints no "Executed N tests" line in this mode, so the
    # frontend counts its "Test case '...' passed on '<clone>'" lines.
    sdk_ios_test_runner(
        name = name + "_runner",
        create_xcresult_bundle = True,
        reuse_simulator = False,
        xcodebuild_args = ["-parallel-testing-enabled", "YES", "-parallel-testing-worker-count", "3"],
        # Its simulator boots with English and the Japanese Romaji keyboard, as a
        # person adds them in Settings, for the Japanese composition test (Q2).
        create_simulator_action = "//scripts/bazel:simulator_create_japanese_keyboard",
    )
    ios_ui_test(
        name = name,
        bundle_id = "com.nuxie.sdk.machine-uitests",
        minimum_os_version = "15.0",
        runner = ":" + name + "_runner",
        test_host = "//:NuxieExperienceRuntimeHostApp",
        deps = [":" + name + "_sources"],
        size = "large",
        # Measured 2026-11-27: the suite's 34 tests take about 890 s on a
        # pool simulator, at the 900 s a large test gets, and one more test
        # takes it past. This limit (3600 s) only stops a hung run; no test
        # is trimmed for it.
        timeout = "eternal",
    )
