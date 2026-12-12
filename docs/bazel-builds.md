# Native Bazel builds

The SDK has direct Swift, Apple framework, application, and XCTest targets.
Select Xcode with `xcode-select`; `.bazelversion` pins Bazel. The frontend installs checksum-pinned Bazelisk automatically in a user-owned tool cache when no explicit launcher is configured.
`MODULE.bazel` pins the Swift/Apple rules, and the authored `Package.resolved`
continues to pin Quick, Nimble, and their transitive test dependencies.

## Worktree caches

When the Nuxie homelab client is installed, `make test` and this frontend's
`build`, `test` and `prepare` commands run on an automatically selected compatible
pool Mac. The whole invocation stays together there: source preparation, Bazel,
output queries, XCTest verification and the complete `make test` gate. No
worktree-specific wrapper installation is needed. The selected host uses its own
Xcode and simulator installation, sharing its compiler cache and reserving its
normal local-build CPU/memory budget.

Explicit simulator UUIDs are translated to device/runtime requirements before
placement. Unavailable runtimes cause a refusal before execution. The Apple
rules own their disposable test simulators; other simulators stay untouched.
Physical-device qualification still requires a device-connected host.

Requested frameworks and prepared distributions are delivered atomically to
their original caller paths. The request's logs, test XML, available XCResult
archives and profiles live under `.nuxie/homelab/<request>/`. A failed test
returns its failure without falling back to a local build. A configured pool
with an outdated SDK-task client fails clearly and needs a client update.
Without a configured pool the frontend retains its ordinary local behavior.

Bazel shares action products, dependency downloads, and fetched repositories
with `nuxie-runtime` and the other Nuxie SDKs under `~/.cache/nuxie/bazel`.
Each checkout has its own output base, `bazel-*` links, and prepared SDK outputs.
Matching compile actions reuse the shared cache across worktrees.

Set an absolute `NUXIE_BAZEL_CACHE_DIR` when using `scripts/bazel/sdk.sh` to
relocate only the reusable caches. `NUXIE_IOS_BAZEL_OUTPUT_BASE`, when explicitly
set, must be unique to the checkout. The default already provides isolation.
CI uses batch mode and accepts an absolute `NUXIE_BAZEL_OUTPUT_USER_ROOT` for guarded per-agent output storage. The shared action/repository caches still follow `NUXIE_BAZEL_CACHE_DIR`, and every checkout retains a distinct output base. Set `NUXIE_BAZEL_JOBS` to bound compilation.
Run `python3 -B -m unittest discover -s scripts/bazel -p 'test_cache.py'` for the
cache override checks.

## SDK targets

SDK main uses the staged runtime and cannot be consumed from outside until the next release, so consumers stay on a tagged version.

The public `//:Nuxie` and `//:NuxieRuntime` targets export static Swift and native
link providers. A wrapper can depend on `//:Nuxie` when linking its existing
bridge framework. Resources propagate as `Nuxie_Nuxie.bundle`. This preserves
wrappers that package their own dynamic bridge without introducing another SDK
framework to embed.

```sh
scripts/bazel/sdk.sh build --platform ios-simulator
scripts/bazel/sdk.sh build --platform ios-device --configuration Release
scripts/bazel/sdk.sh test --suite unit
scripts/bazel/sdk.sh test --suite native-runtime
scripts/bazel/sdk.sh test --suite runtime-executor
scripts/bazel/sdk.sh test --suite macos-runtime-executor
scripts/bazel/sdk.sh test --suite hosted-input
scripts/bazel/sdk.sh test --suite integration
scripts/bazel/sdk.sh test --suite macos-unit
```

`test` and `make test` run iOS unit, focused native-runtime, hosted input,
integration, macOS unit, and the dedicated executor lifecycle suites on both
platforms. Run `make test-runtime-executor` or `make test-macos-runtime-executor`
for just the nine executor lifecycle tests. These targets depend only on
`NuxieRuntime` and XCTest: they use the real native queue without the SDK,
Quick/Nimble, test-support module, or rendering fixtures. XcodeGen exposes
`NuxieRuntimeExecutorTests` and `NuxieRuntimeExecutorMacTests` schemes; SwiftPM
exposes the shared `NuxieRuntimeExecutorTests` test target.
StoreKit, video, runtime/reference UI, and E2E suites are separate selectors.
Use `--test-filter Module/Class[/method]` for a targeted run (the frontend
converts Xcode selectors to XCTest's Swift `Module.Class[/method]` identifiers) and
`--simulator-device` / `--simulator-os` to select an installed simulator. The
frontend rejects successful runner exits that execute zero XCTest cases. The
StoreKit suite requires native StoreKitTest availability; unavailable execution
cannot count as qualification.

The iOS unit and integration suites retain their authored hostless XCTest
authority. The pinned Apple rules' `ios_xctestrun_runner` creates an XCResult
and uses `xcodebuild test-without-building` with an isolated simulator clone.
The host prepares a blank device once per Xcode, runtime build and viewport,
then clones that blank for each action. Tests never run on the blank device or
inherit another test's app data. Only boot preparation queues behind a host
lock; the tests themselves may execute concurrently. At most four shutdown
blank device profiles are retained. Their ownership and preparation records live
in `~/Library/Application Support/NuxieBuild/Simulators`; CoreSimulator keeps the
device data in its normal device directory.
Exit and cancellation cleanup removes the action's clone, and subsequent
preparation reaps controller-owned orphan devices after their runner and
XCTest have ended. Unowned devices and existing pool jobs remain untouched.
Each step of preparation and cleanup prints its time to the test log.
Every suite runs its tests one at a time, except the machine UI suite: there
Xcode runs three test classes at once, each on a clone it makes of the
action's simulator in its own testing device set and names
"Clone <n> of <that simulator's name>". The simulator's name carries a random
token, so those names belong to this action alone. Removing the simulator also
removes any of them still there, by that name, and the test log says how many
it found and what it deleted; one whose XCTest is still running keeps the
action's record until a later preparation removes it. Nothing is killed.
In this mode xcodebuild prints no "Executed N tests" line, so the frontend
counts its per-test "Test case '...' passed on '<clone>'" lines instead.
When the runner's xcodebuild arguments turn parallel testing on, the action's
simulator is booted without waiting for it to go quiet; the blank device and
every serial suite's simulator still wait.
Xcode's test agent initializes UIKit and Metal; direct `simctl` process spawning
does not provide the same context. Bazel still compiles and packages every
Swift target directly, and the authored tests stay unchanged.
App archives use the authored bundle name; the original public application
target labels remain available as aliases.

Hosted suites retain the pinned `xctestrunner` and their original app execution
context. A declared patch handles XCResult activity arrays with no values,
including expected failures. `make bazel-contract-test` exercises the real
runner decoder with empty and populated attachment records.

The macOS runner sets `HOME` and Foundation's `CFFIXED_USER_HOME` in its
test process to a private directory under Bazel's `TEST_TMPDIR`. Its supported
pre-action updates only the runner-owned XCTest configuration. A separate
Bazel XCTest verifies that Foundation resolves Application Support there and
can write it while the normal Darwin sandbox remains enabled.

Debug uses Swift's debug configuration; Release uses its optimized
configuration. Both retain Swift 5 language mode, the supported iOS 15/macOS 12
deployment targets, and the SDK/runtime strict concurrency checks. XcodeGen's
unit/hosted exclusions, compilation conditions, fixture folders, app identities,
and app versions are retained by the corresponding targets. Source conformance
tests retain the existing checkout-based `#filePath` contract through a declared,
test-only source copy with `#sourceLocation`. Authored tests stay unchanged and
their inspected source and fixture files are declared test inputs. Production
compiler paths retain the shared-cache mapping provided by `rules_swift`.
The SDK and test-support modules retain XcodeGen's explicit testability in both
configurations; runtime adapters, applications, and tests use ordinary Debug
testability and omit it in Release. The published SwiftPM manifest is unchanged.

The Nux machine's library is staged at `.artifacts/PrimerMachine.xcframework` with `make stage-machine-xcframework PRIMER_MACHINE_XCFRAMEWORK=<path>`, from either of the parent's two builds. The product library opens the plan and views a server compiled and carries no compiler; staged, it adds the `PrimerMachine` module, and `make test` builds it (`make build-machine`). The tests-only library also carries the `.nux` compiler and a fixed stand-in world, with its header `primer_machine_compile.h`; staged, it adds the `PrimerMachineTestSupport` module, the machine's simulator suite and UI test, and the runtime host app's machine screens, and `make test` runs them (`make test-machine`). The graph reads which library is staged from that header, and the verifier checks the header against the metadata's `purpose`. With nothing staged, none of these targets exists.

`make test`, its focused suite targets, `make build-ios-device`, `make build-macos`, and `make build-reference-app` use the native Bazel graph. `make bazel-contract-test` checks frontend, cache, metadata, and publication contracts without compiling Swift. Frameworks and applications are published under checkout-local `.bazel-artifacts/build/<platform>/<configuration>/` after their native/privacy audits pass. XcodeGen remains available for IDE projects; the explicit concurrency-warning and coverage diagnostics retain their existing Xcode/SwiftPM machinery.

Framework publication also retains the configured `NuxieRuntime` Swift module
and C ABI headers so `make check-public-api` imports the same compiled SDK.
The provider adapter consumer smoke still verifies the published SwiftPM package
with third-party provider dependencies. Physical-device video qualification
uses the explicit `make test-video-device TEST_DESTINATION='platform=iOS,id=…'`
Xcode runner; the regular video simulator suite uses Bazel.

## Consumer artifacts

```sh
NUXIE_RUNTIME_USE_LOCAL=0 scripts/bazel/sdk.sh prepare \
  --output /absolute/output/sdk \
  --configuration Release \
  --platform ios-device \
  --platform ios-simulator
```

Each requested platform includes its supported architectures, `Nuxie.framework`,
the standalone `Nuxie_Nuxie.bundle`, static SDK/runtime libraries, Swift import
modules and headers, and the immutable runtime XCFramework. macOS remains
available for the SDK's existing non-rendering surface; iOS wrappers need only
device and simulator products. With no `--platform`, preparation retains all
three SDK platforms. A focused development/import check can select `--architecture arm64`; default preparation retains every supported architecture.

The output root contains `sdk-artifacts.json` with schema version 1, SDK source
revision, dirty state, and source content digest, the exact runtime release URL/checksum/source revision,
platform/configuration products, native C module/header/archive descriptors,
licenses, file SHA-256/size inventory, and framework symlinks. Products select
the exact configured Swift modules linked into their owning framework.
Preparation replaces only an output directory owned by a previous SDK manifest;
it rejects unrelated files. Distribution preparation uses the pinned released
runtime and requires `NUXIE_RUNTIME_USE_LOCAL=0`. Local builds/tests use
`.artifacts/NuxieRuntime.xcframework` when the switch is unset or 1. If absent,
stage it with `make stage-runtime-xcframework NUXIE_RUNTIME_XCFRAMEWORK=<path>`.
Preparation also checks each architecture's actual Mach-O build platform before
staging it, so an iOS simulator binary cannot be published as a device product.

Distribution preparation requires committed SDK source and checks that its
content identity stays unchanged throughout compilation. For an explicit local
development product, `prepare --allow-dirty` records the dirty state and the
digest of tracked and untracked source inputs. Source-addressed consumers reject
these development manifests; the import check accepts them only with its own
explicit `--allow-dirty` option.

Check the staged consumer interface without building SDK source:

```sh
scripts/bazel/check-consumer.py /absolute/output/sdk/sdk-artifacts.json \
  --platform ios-simulator --configuration Release --architecture arm64
```

The check imports `Nuxie`, `NuxieRuntime`, and `NuxieRuntimeC` in both framework
and static-module modes and checks the owning Swift header and required bundle
resources. Existing privacy/native-symbol/customer-framework audits remain the
distribution authority.

## Retained target names

All XcodeGen target names have a Bazel counterpart. Configure iOS targets
with `--config=ios-simulator` or `--config=ios-device`, and macOS targets with
`--config=macos`. `//:sdk_ios_device` and `//:sdk_ios_simulator` additionally expose
platform-bound framework artifacts.

| Targets | Native Bazel role |
| --- | --- |
| `NuxieRuntime`, `NuxieRuntimeMac` | Swift runtime adapter and Mac alias |
| `NuxieSDK`, `NuxieSDKMac` | SDK dynamic frameworks, including Swift import modules |
| `NuxieTestSupportiOS`, `NuxieTestSupportMac` | Shared test-support module aliases |
| `NuxieRuntimeExecutorTests`, `NuxieRuntimeExecutorMacTests` | Runtime-only executor lifecycle XCTest bundles |
| `NuxieSDKUnitTests` | Hostless UIKit and native Metal XCTest bundle |
| `NuxieSDKMacUnitTests`, `NuxieSDKIntegrationTests` | Unhosted XCTest bundles |
| `NuxieVideoDeviceTests`, `NuxieExperienceInputTests` | Hosted runtime/input XCTest bundles |
| `NuxieStoreKitTestHost`, `NuxieSDKStoreKitTests` | iOS 17 StoreKit host and qualification bundle |
| `NuxieExperienceRuntimeHostApp`, `NuxieExperienceRuntimeReferenceApp` | Runtime host and reference applications |
| `NuxieE2EApp`, `NuxieE2EAppTests`, `NuxieE2EAppUITests` | E2E application and test bundles |
| `NuxieExperienceRuntimeUITests`, `NuxieExperienceRuntimeReferenceUITests` | Runtime/reference UI qualification bundles |

Work is tracked by [UNIV-4176](https://universe.basis.dev/issue/UNIV-4176).
