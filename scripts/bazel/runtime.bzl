"""Import the staged runtime by default, or the explicit pinned release.

The same extension looks for the Nux machine's tests-only library at
.artifacts/PrimerMachine.xcframework. Its repository always exists; it holds the
library and says MACHINE_STAGED = True only when one is staged, so the
machine's packages declare targets only then.
"""

_UNSTAGED_RUNTIME_MESSAGE = "No NuxieRuntime xcframework is staged at .artifacts/NuxieRuntime.xcframework. Stage one with `make stage-runtime-xcframework NUXIE_RUNTIME_XCFRAMEWORK=<path to a built NuxieRuntime.xcframework>`. NUXIE_RUNTIME_USE_LOCAL=0 selects the pinned release runtime instead."

_BUILD = """\
load("@rules_apple//apple:apple.bzl", "apple_static_xcframework_import")
package(default_visibility = ["//visibility:public"])
apple_static_xcframework_import(
    name = "runtime",
    xcframework_imports = glob(["NuxieRuntime.xcframework/**"]),
    sdk_frameworks = [
        "CoreGraphics", "CoreText", "CoreVideo", "CryptoKit", "Foundation",
        "ImageIO", "Metal", "QuartzCore", "Security",
    ],
)
filegroup(name = "xcframework", srcs = glob(["NuxieRuntime.xcframework/**"]))
"""

def _runtime_repository_impl(ctx):
    metadata_path = ctx.path(ctx.attr.metadata)
    metadata = json.decode(ctx.read(metadata_path))
    local = ctx.getenv("NUXIE_RUNTIME_USE_LOCAL", "1")
    if local not in ["0", "1"]:
        fail("NUXIE_RUNTIME_USE_LOCAL must be unset, 1 or 0")
    if local == "1":
        staged = metadata_path.dirname.dirname.get_child(".artifacts/NuxieRuntime.xcframework")
        if not staged.exists:
            fail(_UNSTAGED_RUNTIME_MESSAGE)
        ctx.watch_tree(staged)
        ctx.symlink(staged, "NuxieRuntime.xcframework")
    else:
        ctx.download_and_extract(
            url = metadata["url"],
            sha256 = metadata["checksum"],
            type = "zip",
        )
        if not ctx.path("NuxieRuntime.xcframework/Info.plist").exists:
            fail("The pinned archive did not contain NuxieRuntime.xcframework")
    ctx.file("BUILD.bazel", _BUILD)
    ctx.file("source-root.bzl", "SDK_SOURCE_ROOT = " + repr(str(metadata_path.dirname.dirname)) + "\n")

_MACHINE_BUILD = """\
load("@rules_apple//apple:apple.bzl", "apple_static_xcframework_import")
package(default_visibility = ["//visibility:public"])
apple_static_xcframework_import(
    name = "machine",
    testonly = {testonly},
    xcframework_imports = glob(["PrimerMachine.xcframework/**"]),
)
filegroup(
    name = "xcframework",
    testonly = {testonly},
    srcs = glob(["PrimerMachine.xcframework/**"]),
)
"""

_UNSTAGED_MACHINE_MESSAGE = "No PrimerMachine xcframework is staged at .artifacts/PrimerMachine.xcframework. Stage one with `make stage-machine-xcframework PRIMER_MACHINE_XCFRAMEWORK=<path to a built PrimerMachine.xcframework>`. PRIMER_MACHINE_USE_LOCAL=0 selects the pinned release machine instead."

_COMPILER_HEADER_PATHS = [
    "ios-arm64/Headers/primer_machine_compile.h",
    "ios-arm64-simulator/Headers/primer_machine_compile.h",
    "ios-arm64_x86_64-simulator/Headers/primer_machine_compile.h",
    "ios-x86_64-simulator/Headers/primer_machine_compile.h",
]

def _bundle_carries_compiler(ctx, bundle):
    """Return True if any slice in bundle carries primer_machine_compile.h."""
    for rel in _COMPILER_HEADER_PATHS:
        if bundle.get_child(rel).exists:
            return True
    for slice_name in ["ios-arm64", "ios-arm64-simulator", "ios-arm64_x86_64-simulator", "ios-x86_64-simulator"]:
        modulemap = bundle.get_child(slice_name + "/Headers/module.modulemap")
        if modulemap.exists and "primer_machine_compile.h" in ctx.read(modulemap):
            return True
    return False

def _detect_machine_simulator_archs(ctx, bundle):
    """Detect simulator architectures present in PrimerMachine.xcframework."""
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
    metadata_path = ctx.path(ctx.attr.machine_metadata) if ctx.attr.machine_metadata else None
    metadata = json.decode(ctx.read(metadata_path)) if metadata_path and metadata_path.exists else {}
    staged = ctx.path(ctx.attr.metadata).dirname.dirname.get_child(".artifacts/PrimerMachine.xcframework")
    # Watched whether or not it exists, so staging or removing the library
    # changes the graph on the next command.
    ctx.watch(staged)
    local = ctx.getenv("PRIMER_MACHINE_USE_LOCAL", "")
    if local not in ["", "0", "1"]:
        fail("PRIMER_MACHINE_USE_LOCAL must be unset, 1 or 0")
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
        ctx.symlink(staged, "PrimerMachine.xcframework")
        # The library says what it is by its headers: only the tests-only
        # library carries the compiler's header.
        purpose = "tests-only" if _bundle_carries_compiler(ctx, staged) else "product"
        available = True
        simulator_archs = _detect_machine_simulator_archs(ctx, staged)
        ctx.file("BUILD.bazel", _MACHINE_BUILD.format(testonly = repr(purpose == "tests-only")))
    elif metadata:
        release = metadata.get("release", "")
        url = metadata.get("url", "")
        checksum = metadata.get("checksum", "")
        declared_targets = metadata.get("targets", [])
        if type(declared_targets) != "list" or any([type(item) != "string" for item in declared_targets]):
            fail("Runtime/machine-artifact.json targets must be a list of strings")
        any_populated = bool(release) or bool(url) or bool(checksum) or bool(declared_targets)
        if any_populated:
            if not (release and url and checksum and declared_targets):
                fail("Runtime/machine-artifact.json must either leave release, url, checksum, and targets empty or populate all four")
            ctx.download_and_extract(
                url = url,
                sha256 = checksum,
                type = "zip",
            )
            extracted = ctx.path("PrimerMachine.xcframework")
            if not extracted.get_child("Info.plist").exists:
                fail("The pinned machine archive did not contain PrimerMachine.xcframework")
            # Release pins must always be product archives, never tests-only compiler archives.
            archive_meta = ctx.path("PrimerMachine.metadata.json")
            if archive_meta.exists:
                archive_purpose = json.decode(ctx.read(archive_meta)).get("purpose")
                if archive_purpose != "product":
                    fail("The pinned PrimerMachine release archive declares purpose " + repr(archive_purpose) + "; release pins require 'product'")
            if _bundle_carries_compiler(ctx, extracted):
                fail("The pinned PrimerMachine release archive carries primer_machine_compile.h (tests-only); release pins require a product archive")
            purpose = "product"
            available = True
            simulator_archs = _detect_machine_simulator_archs(ctx, extracted)
            has_ios_arm64 = extracted.get_child("ios-arm64").exists
            if ("aarch64-apple-ios" in declared_targets) != has_ios_arm64:
                fail("The pinned PrimerMachine release archive device slice disagrees with Runtime/machine-artifact.json targets")
            if ("aarch64-apple-ios-sim" in declared_targets) != ("arm64" in simulator_archs):
                fail("The pinned PrimerMachine release archive arm64 simulator slice disagrees with Runtime/machine-artifact.json targets")
            if ("x86_64-apple-ios" in declared_targets) != ("x86_64" in simulator_archs):
                fail("The pinned PrimerMachine release archive x86_64 simulator slice disagrees with Runtime/machine-artifact.json targets")
            ctx.file("BUILD.bazel", _MACHINE_BUILD.format(testonly = "False"))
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
        "machine_metadata": attr.label(allow_single_file = True),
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
    _runtime_repository(name = "nuxie_runtime_release", metadata = artifacts[0].metadata)
    _machine_repository(
        name = "primer_machine",
        metadata = artifacts[0].metadata,
        machine_metadata = artifacts[0].machine_metadata,
    )

runtime = module_extension(
    implementation = _runtime_impl,
    tag_classes = {
        "artifact": tag_class(attrs = {
            "metadata": attr.label(mandatory = True),
            "machine_metadata": attr.label(),
        }),
    },
)
