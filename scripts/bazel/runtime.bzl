"""Import the staged runtime by default, or the explicit pinned release.

The same extension looks for the Nux machine's tests-only library at
.artifacts/NuxMachine.xcframework. Its repository always exists; it holds the
library and says MACHINE_STAGED = True only when one is staged, so the
machine's packages declare targets only then.
"""

_UNSTAGED_RUNTIME_MESSAGE = "No Nux xcframework is staged at .artifacts/Nux.xcframework. Stage one with `make stage-runtime-xcframework NUX_RUNTIME_XCFRAMEWORK=<path to a built Nux.xcframework>`. NUX_RUNTIME_USE_LOCAL=0 selects the pinned release runtime instead."

_BUILD = """\
load("@rules_apple//apple:apple.bzl", "apple_static_xcframework_import")
package(default_visibility = ["//visibility:public"])
apple_static_xcframework_import(
    name = "runtime",
    xcframework_imports = glob(["Nux.xcframework/**"]),
    sdk_frameworks = [
        "CoreGraphics", "CoreHaptics", "CoreText", "CoreVideo", "CryptoKit", "Foundation",
        "ImageIO", "Metal", "QuartzCore", "Security",
    ],
)
filegroup(name = "xcframework", srcs = glob(["Nux.xcframework/**"]))
"""

def _runtime_repository_impl(ctx):
    metadata_path = ctx.path(ctx.attr.metadata)
    metadata = json.decode(ctx.read(metadata_path))
    repo_root = metadata_path.dirname.dirname
    local = ctx.getenv("NUX_RUNTIME_USE_LOCAL", "1")
    if local not in ["0", "1"]:
        fail("NUX_RUNTIME_USE_LOCAL must be unset, 1 or 0")

    # Watch any local tests-only NuxMachine.xcframework: when present, strip
    # NuxMachineC and localize _nux_machine_* out of the runtime view so the
    # tests-only compiler archive is the sole machine implementation.
    staged_machine = repo_root.get_child(".artifacts/NuxMachine.xcframework")
    ctx.watch(staged_machine)
    machine_local = ctx.getenv("NUX_MACHINE_USE_LOCAL", "")
    if machine_local not in ["", "0", "1"]:
        fail("NUX_MACHINE_USE_LOCAL must be unset, 1 or 0")
    if machine_local != "0" and staged_machine.exists:
        ctx.watch_tree(staged_machine)
    if machine_local == "1":
        if not staged_machine.exists:
            fail(_UNSTAGED_MACHINE_MESSAGE)
        if not _bundle_carries_compiler(ctx, staged_machine):
            fail("NUX_MACHINE_USE_LOCAL=1 requires a tests-only NuxMachine.xcframework (with nux_machine_compile.h); the production NuxMachine runtime ABI is unified inside Nux.xcframework — stage a unified Nux.xcframework instead.")
    tests_only_machine = (
        machine_local != "0"
        and staged_machine.exists
        and _bundle_carries_compiler(ctx, staged_machine)
    )

    if local == "1":
        staged = repo_root.get_child(".artifacts/Nux.xcframework")
        if not staged.exists:
            fail(_UNSTAGED_RUNTIME_MESSAGE)
        ctx.watch_tree(staged)
        raw_runtime = staged
    else:
        ctx.download_and_extract(
            url = metadata["url"],
            sha256 = metadata["checksum"],
            type = "zip",
            output = "_raw" if tests_only_machine else "",
        )
        raw_runtime = ctx.path("_raw/Nux.xcframework") if tests_only_machine else ctx.path("Nux.xcframework")
        if not raw_runtime.get_child("Info.plist").exists:
            fail("The pinned archive did not contain Nux.xcframework")

    if tests_only_machine:
        stripper = repo_root.get_child("scripts/strip-machine-from-runtime.py")
        ctx.watch(stripper)
        result = ctx.execute(["python3", str(stripper), str(raw_runtime), str(ctx.path("Nux.xcframework"))])
        if result.return_code != 0:
            fail("Failed to prepare tests-only engine runtime without NuxMachineC:\n" + result.stderr)
    elif local == "1":
        ctx.symlink(raw_runtime, "Nux.xcframework")

    runtime_has_system_bars = _bundle_has_scene_system_bars(ctx, raw_runtime)
    runtime_has_component_artboards = _bundle_has_scene_component_artboards(ctx, raw_runtime)
    runtime_has_presentation_settled = _bundle_has_presentation_settled(ctx, raw_runtime)
    runtime_has_control_blur = _bundle_has_control_blur(ctx, raw_runtime)
    runtime_has_audio_processor_capi = _bundle_has_audio_processor_capi(ctx, raw_runtime)
    runtime_has_island_frame_covered_by_overlay = _bundle_has_island_frame_covered_by_overlay(ctx, raw_runtime)
    ctx.file("BUILD.bazel", _BUILD)
    ctx.file(
        "source-root.bzl",
        "SDK_SOURCE_ROOT = " + repr(str(repo_root)) + "\n" +
        "RUNTIME_HAS_SCENE_SYSTEM_BARS = " + repr(runtime_has_system_bars) + "\n" +
        "RUNTIME_HAS_SCENE_COMPONENT_ARTBOARDS = " + repr(runtime_has_component_artboards) + "\n" +
        "RUNTIME_HAS_PRESENTATION_SETTLED = " + repr(runtime_has_presentation_settled) + "\n" +
        "RUNTIME_HAS_CONTROL_BLUR = " + repr(runtime_has_control_blur) + "\n" +
        "RUNTIME_HAS_AUDIO_PROCESSOR_CAPI = " + repr(runtime_has_audio_processor_capi) + "\n" +
        "RUNTIME_HAS_ISLAND_FRAME_COVERED_BY_OVERLAY = " + repr(runtime_has_island_frame_covered_by_overlay) + "\n",
    )

_MACHINE_BUILD = """\
load("@rules_apple//apple:apple.bzl", "apple_static_xcframework_import")
package(default_visibility = ["//visibility:public"])
apple_static_xcframework_import(
    name = "machine",
    testonly = {testonly},
    xcframework_imports = glob(["NuxMachine.xcframework/**"]),
)
filegroup(
    name = "xcframework",
    testonly = {testonly},
    srcs = glob(["NuxMachine.xcframework/**"]),
)
"""

_UNSTAGED_MACHINE_MESSAGE = "No NuxMachine xcframework is staged at .artifacts/NuxMachine.xcframework. Stage one with `make stage-machine-xcframework NUX_MACHINE_XCFRAMEWORK=<path to a built NuxMachine.xcframework>`. NUX_MACHINE_USE_LOCAL=0 selects the pinned release machine instead."

_COMPILER_HEADER_PATHS = [
    "ios-arm64/Headers/NuxMachineC/nux_machine_compile.h",
    "ios-arm64-simulator/Headers/NuxMachineC/nux_machine_compile.h",
    "ios-arm64_x86_64-simulator/Headers/NuxMachineC/nux_machine_compile.h",
    "ios-x86_64-simulator/Headers/NuxMachineC/nux_machine_compile.h",
    "ios-arm64/Headers/nux_machine_compile.h",
    "ios-arm64-simulator/Headers/nux_machine_compile.h",
    "ios-arm64_x86_64-simulator/Headers/nux_machine_compile.h",
    "ios-x86_64-simulator/Headers/nux_machine_compile.h",
]

_MACHINE_HEADER_PATHS = [
    "ios-arm64/Headers/NuxMachineC/nux_machine.h",
    "ios-arm64-simulator/Headers/NuxMachineC/nux_machine.h",
    "ios-arm64_x86_64-simulator/Headers/NuxMachineC/nux_machine.h",
    "ios-x86_64-simulator/Headers/NuxMachineC/nux_machine.h",
    "ios-arm64/Headers/nux_machine.h",
    "ios-arm64-simulator/Headers/nux_machine.h",
    "ios-arm64_x86_64-simulator/Headers/nux_machine.h",
    "ios-x86_64-simulator/Headers/nux_machine.h",
    "macos-arm64_x86_64/Headers/NuxMachineC/nux_machine.h",
    "macos-arm64/Headers/NuxMachineC/nux_machine.h",
    "macos-arm64_x86_64/Headers/nux_machine.h",
    "macos-arm64/Headers/nux_machine.h",
]

_CAPI_HEADER_PATHS = [
    "ios-arm64/Headers/nux_capi.generated.h",
    "ios-arm64-simulator/Headers/nux_capi.generated.h",
    "ios-arm64_x86_64-simulator/Headers/nux_capi.generated.h",
    "ios-x86_64-simulator/Headers/nux_capi.generated.h",
    "macos-arm64_x86_64/Headers/nux_capi.generated.h",
    "macos-arm64/Headers/nux_capi.generated.h",
]

def _bundle_has_audio_processor_capi(ctx, bundle):
    """Return True if any slice's nux_capi.generated.h declares nux_audio_mixer_render_planar."""
    for rel in _CAPI_HEADER_PATHS:
        header = bundle.get_child(rel)
        if header.exists and "nux_audio_mixer_render_planar" in ctx.read(header):
            return True
    return False

def _bundle_has_island_frame_covered_by_overlay(ctx, bundle):
    """Return True if any slice's nux_capi.generated.h declares covered_by_overlay."""
    for rel in _CAPI_HEADER_PATHS:
        header = bundle.get_child(rel)
        if header.exists and "covered_by_overlay" in ctx.read(header):
            return True
    return False

def _bundle_has_control_blur(ctx, bundle):
    """Return True if any slice's nux_machine.h declares NUX_MACHINE_CONTROL_BLUR."""
    for rel in _MACHINE_HEADER_PATHS:
        header = bundle.get_child(rel)
        if header.exists and "NUX_MACHINE_CONTROL_BLUR" in ctx.read(header):
            return True
    return False

def _bundle_has_scene_system_bars(ctx, bundle):
    """Return True if any slice's nux_machine.h declares nux_machine_scene_system_bars."""
    for rel in _MACHINE_HEADER_PATHS:
        header = bundle.get_child(rel)
        if header.exists and "nux_machine_scene_system_bars" in ctx.read(header):
            return True
    return False

def _bundle_has_scene_component_artboards(ctx, bundle):
    """Return True if any slice's nux_machine.h declares nux_machine_scene_component_artboard_count."""
    for rel in _MACHINE_HEADER_PATHS:
        header = bundle.get_child(rel)
        if header.exists and "nux_machine_scene_component_artboard_count" in ctx.read(header):
            return True
    return False

def _bundle_has_presentation_settled(ctx, bundle):
    """Return True if any slice's nux_machine.h declares nux_machine_presentation_settled."""
    for rel in _MACHINE_HEADER_PATHS:
        header = bundle.get_child(rel)
        if header.exists and "nux_machine_presentation_settled" in ctx.read(header):
            return True
    return False

def _bundle_carries_compiler(ctx, bundle):
    """Return True if any slice in bundle carries nux_machine_compile.h."""
    for rel in _COMPILER_HEADER_PATHS:
        if bundle.get_child(rel).exists:
            return True
    for slice_name in ["ios-arm64", "ios-arm64-simulator", "ios-arm64_x86_64-simulator", "ios-x86_64-simulator"]:
        for rel in ("/Headers/NuxMachineC/module.modulemap", "/Headers/module.modulemap"):
            modulemap = bundle.get_child(slice_name + rel)
            if modulemap.exists and "nux_machine_compile.h" in ctx.read(modulemap):
                return True
    return False

def _detect_machine_simulator_archs(ctx, bundle):
    """Detect simulator architectures present in NuxMachine.xcframework."""
    archs = []
    # Check both single-arch and fat simulator slice identifiers.
    sim_arm64 = bundle.get_child("ios-arm64-simulator")
    sim_fat = bundle.get_child("ios-arm64_x86_64-simulator")
    sim_x86_64 = bundle.get_child("ios-x86_64-simulator")
    if sim_arm64.exists or sim_fat.exists:
        archs.append("arm64")
    if sim_x86_64.exists or sim_fat.exists:
        archs.append("x86_64")
    if not archs:
        info = bundle.get_child("Info.plist")
        if info.exists:
            text = ctx.read(info)
            if "ios-arm64" in text and "simulator" in text:
                archs.append("arm64")
            if "x86_64" in text and "simulator" in text:
                archs.append("x86_64")
    return archs

def _machine_repository_impl(ctx):
    staged = ctx.path(ctx.attr.metadata).dirname.dirname.get_child(".artifacts/NuxMachine.xcframework")
    # Watched whether or not it exists, so staging or removing the local
    # tests-only compiler library changes the graph on the next command.
    ctx.watch(staged)
    local = ctx.getenv("NUX_MACHINE_USE_LOCAL", "")
    if local not in ["", "0", "1"]:
        fail("NUX_MACHINE_USE_LOCAL must be unset, 1 or 0")
    purpose = None
    available = False
    simulator_archs = []
    has_system_bars = False
    has_component_artboards = False
    has_presentation_settled = False
    has_control_blur = False
    if local == "1":
        if not staged.exists:
            fail(_UNSTAGED_MACHINE_MESSAGE)
        use_local = True
    elif local == "0":
        use_local = False
    else:
        use_local = staged.exists

    if use_local:
        ctx.watch_tree(staged)
        # Only the tests-only library carries the compiler's header; the
        # production NuxMachine runtime ABI is unified inside Nux.xcframework.
        purpose = "tests-only" if _bundle_carries_compiler(ctx, staged) else "product"
        if local == "1" and purpose != "tests-only":
            fail("NUX_MACHINE_USE_LOCAL=1 requires a tests-only NuxMachine.xcframework (with nux_machine_compile.h); the production NuxMachine runtime ABI is unified inside Nux.xcframework — stage a unified Nux.xcframework instead.")
        available = purpose == "tests-only"
        simulator_archs = _detect_machine_simulator_archs(ctx, staged)
        has_system_bars = _bundle_has_scene_system_bars(ctx, staged)
        has_component_artboards = _bundle_has_scene_component_artboards(ctx, staged)
        has_presentation_settled = _bundle_has_presentation_settled(ctx, staged)
        has_control_blur = _bundle_has_control_blur(ctx, staged)
        if purpose == "tests-only":
            ctx.symlink(staged, "NuxMachine.xcframework")
            ctx.file("BUILD.bazel", _MACHINE_BUILD.format(testonly = "True"))
        else:
            purpose = None
            has_system_bars = False
            has_component_artboards = False
            has_presentation_settled = False
            has_control_blur = False
            ctx.file("BUILD.bazel", "")
    else:
        ctx.file("BUILD.bazel", "")
    ctx.file("staged.bzl", "MACHINE_STAGED = " + repr(available) + "\n" +
             "MACHINE_PURPOSE = " + repr(purpose) + "\n" +
             "MACHINE_SIMULATOR_ARCHS = " + repr(simulator_archs) + "\n" +
             "MACHINE_HAS_SCENE_SYSTEM_BARS = " + repr(has_system_bars) + "\n" +
             "MACHINE_HAS_SCENE_COMPONENT_ARTBOARDS = " + repr(has_component_artboards) + "\n" +
             "MACHINE_HAS_PRESENTATION_SETTLED = " + repr(has_presentation_settled) + "\n" +
             "MACHINE_HAS_CONTROL_BLUR = " + repr(has_control_blur) + "\n")

_machine_repository = repository_rule(
    implementation = _machine_repository_impl,
    attrs = {
        "metadata": attr.label(allow_single_file = True, mandatory = True),
    },
)

_runtime_repository = repository_rule(
    implementation = _runtime_repository_impl,
    attrs = {"metadata": attr.label(allow_single_file = True, mandatory = True)},
)

def _runtime_impl(ctx):
    artifacts = [tag for module in ctx.modules for tag in module.tags.artifact]
    if len(artifacts) != 1:
        fail("Exactly one immutable runtime artifact must be selected")
    _runtime_repository(name = "nux_runtime_release", metadata = artifacts[0].metadata)
    _machine_repository(
        name = "nux_machine",
        metadata = artifacts[0].metadata,
    )

runtime = module_extension(
    implementation = _runtime_impl,
    tag_classes = {
        "artifact": tag_class(attrs = {
            "metadata": attr.label(mandatory = True),
        }),
    },
)
