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
        "CoreGraphics", "CoreText", "CoreVideo", "CryptoKit", "Foundation",
        "ImageIO", "Metal", "QuartzCore", "Security",
    ],
)
filegroup(name = "xcframework", srcs = glob(["Nux.xcframework/**"]))
"""

def _runtime_repository_impl(ctx):
    metadata_path = ctx.path(ctx.attr.metadata)
    metadata = json.decode(ctx.read(metadata_path))
    local = ctx.getenv("NUX_RUNTIME_USE_LOCAL", "1")
    if local not in ["0", "1"]:
        fail("NUX_RUNTIME_USE_LOCAL must be unset, 1 or 0")
    if local == "1":
        staged = metadata_path.dirname.dirname.get_child(".artifacts/Nux.xcframework")
        if not staged.exists:
            fail(_UNSTAGED_RUNTIME_MESSAGE)
        ctx.watch_tree(staged)
        ctx.symlink(staged, "Nux.xcframework")
    else:
        ctx.download_and_extract(
            url = metadata["url"],
            sha256 = metadata["checksum"],
            type = "zip",
        )
        if not ctx.path("Nux.xcframework/Info.plist").exists:
            fail("The pinned archive did not contain Nux.xcframework")
    ctx.file("BUILD.bazel", _BUILD)
    ctx.file("source-root.bzl", "SDK_SOURCE_ROOT = " + repr(str(metadata_path.dirname.dirname)) + "\n")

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

_COMPILE_MODULEMAP = """\
module NuxMachineCompileC {
    header "nux_machine_compile.h"
    export *
}
"""

def _stage_tests_only_xcframework(ctx, staged):
    """Materialize a tests-only XCFramework exposing NuxMachineCompileC instead of NuxMachineC.

    The production Nux.xcframework already defines module NuxMachineC across all
    slices; isolating the compiler-only module avoids Clang module redefinition
    errors in Bazel when NuxMachineTestSupport imports both targets.
    """
    info_plist = staged.get_child("Info.plist")
    if info_plist.exists:
        ctx.symlink(info_plist, "NuxMachine.xcframework/Info.plist")
    for entry in staged.readdir():
        if entry.basename == "Info.plist":
            continue
        if not entry.is_dir:
            ctx.symlink(entry, "NuxMachine.xcframework/" + entry.basename)
            continue
        slice_rel = "NuxMachine.xcframework/" + entry.basename
        for child in entry.readdir():
            if child.basename != "Headers" or not child.is_dir:
                ctx.symlink(child, slice_rel + "/" + child.basename)
                continue
            headers_rel = slice_rel + "/Headers"
            for hdr in child.readdir():
                if hdr.is_dir and hdr.basename in ("NuxMachineC", "NuxMachineCompileC"):
                    nested_rel = headers_rel + "/" + hdr.basename
                    for nested in hdr.readdir():
                        if nested.basename == "module.modulemap":
                            ctx.file(nested_rel + "/module.modulemap", _COMPILE_MODULEMAP)
                        else:
                            ctx.symlink(nested, nested_rel + "/" + nested.basename)
                elif hdr.basename == "module.modulemap":
                    ctx.file(headers_rel + "/module.modulemap", _COMPILE_MODULEMAP)
                else:
                    ctx.symlink(hdr, headers_rel + "/" + hdr.basename)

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
        available = True
        simulator_archs = _detect_machine_simulator_archs(ctx, staged)
        if purpose == "tests-only":
            _stage_tests_only_xcframework(ctx, staged)
            ctx.file("BUILD.bazel", _MACHINE_BUILD.format(testonly = "True"))
        else:
            ctx.file("BUILD.bazel", "")
    else:
        ctx.file("BUILD.bazel", "")
    ctx.file("staged.bzl", "MACHINE_STAGED = " + repr(available) + "\n" +
             "MACHINE_PURPOSE = " + repr(purpose) + "\n" +
             "MACHINE_SIMULATOR_ARCHS = " + repr(simulator_archs) + "\n")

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
