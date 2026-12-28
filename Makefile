.PHONY: test-runtime-executor test-macos-runtime-executor test-nux test-macos-nux test-video test-experience-input generate test test-ios test-xcode test-unit test-storekit test-native-runtime test-runtime-reference-ui test-macos-unit test-macos-unit-runner test-integration test-e2e test-experience-runtime-ui test-flow-runtime-ui test-all build-ios-device build-macos build-reference-app verify-customer-framework verify-runtime-reference-app verify-runtime-native-archive verify-runtime-artifact install-reference-app clean help coverage coverage-html coverage-json coverage-summary install-deps check-xcodegen check-storekit-test-toolchain check-privacy-manifest check-public-api check-event-catalog check-product-neutrality test-product-neutrality check-runtime-module-boundary test-runtime-module-boundary test-runtime-consumer-boundary check-runtime-package-pin check-sdk-guidance check-provider-adapters stage-runtime-xcframework fetch-runtime-xcframework fetch-runtime-xcframework-clean check-staged-runtime-xcframework check-local-runtime-xcframework check-concurrency-warnings stage-machine-xcframework build-machine test-machine

XCODEGEN_STAMP := .xcodegen.stamp
.DEFAULT_GOAL := help
XCODEGEN_INPUTS := .xcodegen.inputs
XCODEPROJ := NuxieSDK.xcodeproj
SCHEME_UNIT := NuxieSDKUnitTests
SCHEME_STOREKIT := NuxieSDKStoreKitTests
SCHEME_MACOS_UNIT := NuxieSDKMacUnitTests
SCHEME_INTEGRATION := NuxieSDKIntegrationTests
SCHEME_E2E := NuxieSDKE2ETests
SCHEME_EXPERIENCE_RUNTIME_UI := NuxieExperienceRuntimeUITests
SCHEME_RUNTIME_REFERENCE_UI := NuxieExperienceRuntimeReferenceUITests
SCHEME_IOS := NuxieSDK
SCHEME_MACOS := NuxieSDKMac
SCHEME_REFERENCE_APP := NuxieExperienceRuntimeReferenceApp
SCHEME ?= $(SCHEME_UNIT)
DERIVED_DATA := DerivedData
DEFAULT_TEST_SIMULATOR = $(shell python3 scripts/bazel/simulator_selection.py)
DEFAULT_SIMULATOR_OS = $(firstword $(DEFAULT_TEST_SIMULATOR))
DEFAULT_SIMULATOR_NAME = $(wordlist 2,20,$(DEFAULT_TEST_SIMULATOR))
TEST_SIMULATOR_OS ?= $(if $(DEFAULT_SIMULATOR_OS),$(DEFAULT_SIMULATOR_OS),26.3)
TEST_SIMULATOR_NAME ?= $(if $(DEFAULT_SIMULATOR_NAME),$(DEFAULT_SIMULATOR_NAME),iPhone 17 Pro)
TEST_DESTINATION ?= platform=iOS Simulator,name=$(TEST_SIMULATOR_NAME),OS=$(TEST_SIMULATOR_OS)
XCODEBUILD_TEST_FLAGS ?=
STOREKIT_REQUIRE_AVAILABLE ?= 1
NUX_RUNTIME_XCFRAMEWORK ?=
# 1 stages and checks a local runtime that holds the arm64 iOS simulator slice
# alone (nux's build-nux-capi-xcframeworks.sh --simulator-only).
# Unset, the staged runtime must carry all five Apple targets.
NUX_RUNTIME_SIMULATOR_ONLY ?=
RUNTIME_SLICE_OPTION := $(if $(filter 1,$(NUX_RUNTIME_SIMULATOR_ONLY)),--simulator-only,)
RUNTIME_ARTIFACTS_DIR := .artifacts
STAGED_RUNTIME_XCFRAMEWORK := $(RUNTIME_ARTIFACTS_DIR)/Nux.xcframework
NUX_MACHINE_XCFRAMEWORK ?=
STAGED_MACHINE_XCFRAMEWORK := $(RUNTIME_ARTIFACTS_DIR)/NuxMachine.xcframework
UNSTAGED_RUNTIME_MESSAGE := No Nux xcframework is staged at .artifacts/Nux.xcframework. Stage one with `make stage-runtime-xcframework NUX_RUNTIME_XCFRAMEWORK=<path to a built Nux.xcframework>`. NUX_RUNTIME_USE_LOCAL=0 selects the pinned release runtime instead.
RUNTIME_ARTIFACT_METADATA := Runtime/artifact.json
DOWNLOADED_RUNTIME_ARCHIVE := $(RUNTIME_ARTIFACTS_DIR)/Nux.xcframework.zip
NUX_RUNTIME_REFERENCE_APP := $(CURDIR)/.bazel-artifacts/build/ios-simulator/Debug/NuxieExperienceRuntimeReference.app
NUXIE_FRAMEWORK ?= $(CURDIR)/.bazel-artifacts/build/ios-simulator/Debug/Nuxie.framework
BAZEL_SDK_OUTPUT ?= $(CURDIR)/.bazel-artifacts/sdk

.PHONY: bazel-build-ios-simulator bazel-build-ios-device bazel-build-macos bazel-test bazel-prepare bazel-contract-test

bazel-build-ios-simulator:
	@scripts/bazel/sdk.sh build --platform ios-simulator

bazel-build-ios-device:
	@scripts/bazel/sdk.sh build --platform ios-device --configuration Release

bazel-build-macos:
	@scripts/bazel/sdk.sh build --platform macos

bazel-test:
	@scripts/bazel/sdk.sh test

bazel-prepare:
	@scripts/bazel/sdk.sh prepare --output "$(BAZEL_SDK_OUTPUT)"

bazel-contract-test:
	@NUXIE_CI_RUNNER_POLICY_VERSION=1 python3 -B -m unittest discover -s scripts/bazel -p 'test_*.py'
	@python3 -c 'import sys; sys.path.insert(0, "scripts/bazel"); import sdk; sdk.run(sdk.bazel_command() + ["test", "//scripts/bazel:xcresult_test", "//scripts/bazel:simulator_ownership_test", "//scripts/bazel:simulator_pool_test", "//scripts/bazel:simulator_runner_test"])'

# Default target
help:
	@echo "Available targets:"
	@echo "  generate         - Generate Xcode project using XcodeGen"
	@echo "  test             - Run the full unit + native-runtime + integration + macOS gate (includes hosted input)"
	@echo "  test-ios         - Alias for the full test gate"
	@echo "  test-unit        - Run unit tests"
	@echo "  test-video       - Run hosted video tests (TEST_DESTINATION selects simulator or device)"
	@echo "  test-storekit    - Run real StoreKitTest native-purchase qualification (Xcode 26.6+)"
	@echo "  test-runtime-executor - Run runtime-only executor lifecycle tests on iOS"
	@echo "  test-macos-runtime-executor - Run runtime-only executor lifecycle tests on macOS"
	@echo "  test-native-runtime - Test the Swift-owned runtime and product harness"
	@echo "  test-runtime-reference-ui - Prove first-frame presentation in the standalone app"
	@echo "  test-macos-unit  - Run unit tests on macOS"
	@echo "  test-integration - Run integration tests"
	@echo "  test-e2e         - Run the example app end-to-end tests"
	@echo "  test-experience-input - Run hosted UIKit editor contract tests"
	@echo "  test-experience-runtime-ui - Run signed release runtime UI tests"
	@echo "  test-all         - Run unit + native-runtime + hosted input + integration + macOS tests"
	@echo "  build-ios-device - Link and audit the Release framework for a generic iOS device"
	@echo "  build-macos      - Build macOS framework target"
	@echo "  build-reference-app - Build the signed release runtime reference app"
	@echo "  verify-customer-framework - Audit the assembled Nuxie.framework"
	@echo "  verify-runtime-native-archive - Audit the framework and runtime archives for Rust-only linkage"
	@echo "  verify-runtime-artifact - Verify the released archive checksum, slices, headers, and ABI"
	@echo "  verify-runtime-reference-app - Audit the app's runtime symbols and dependencies"
	@echo "  install-reference-app - Install the reference app on the selected simulator"
	@echo "  fetch-runtime-xcframework - Download, checksum, verify, and stage the released runtime"
	@echo "  fetch-runtime-xcframework-clean - Re-download and qualify without reusing a cached archive"
	@echo "  stage-runtime-xcframework - Verify and stage NUX_RUNTIME_XCFRAMEWORK for local development (NUX_RUNTIME_SIMULATOR_ONLY=1 for a simulator-only build)"
	@echo "  stage-machine-xcframework - Verify and stage a local tests-only NUX_MACHINE_XCFRAMEWORK for compiler tests"
	@echo "  build-machine    - Build the NuxMachine module for the simulator"
	@echo "  test-machine     - Run the Nux machine suite and its sheet UI test on a simulator (needs the tests-only library staged)"
	@echo "  check-staged-runtime-xcframework - Validate the stage (NUX_RUNTIME_USE_LOCAL=0 checks the release pin)"
	@echo "  check-local-runtime-xcframework - Structurally validate the staged local runtime"
	@echo "  check-privacy-manifest - Validate the SDK-wide privacy inventory"
	@echo "  check-public-api    - Reject accidental changes to the supported SDK facade"
	@echo "  check-event-catalog - Validate event catalog emitters against SDK sources"
	@echo "  check-product-neutrality - Reject Editor-product-specific SDK support"
	@echo "  test-product-neutrality - Prove the product-neutrality guard fails closed"
	@echo "  check-runtime-module-boundary - Enforce SDK -> Swift runtime -> FFI layering"
	@echo "  check-runtime-consumer-boundary - Reject Rust build and runtime source ownership"
	@echo "  check-runtime-package-pin - Match SwiftPM binary target to release metadata"
	@echo "  check-concurrency-warnings - Fail if strict-concurrency warnings exceed the baseline (0)"
	@echo "  check-sdk-guidance - Verify top-level SDK examples match the public surface"
	@echo "  check-provider-adapters - Compile maintained provider sources and prove SPI stays hidden"
	@echo "  coverage         - Run tests with code coverage (Swift Package Manager)"
	@echo "  coverage-html    - Generate HTML coverage report"
	@echo "  coverage-json    - Export coverage as JSON (Xcode)"
	@echo "  coverage-summary - Show coverage summary"
	@echo "  clean            - Remove generated Xcode project files and coverage data"
	@echo "  install-deps     - Install required dependencies (XcodeGen)"

# Check if XcodeGen is installed
check-xcodegen:
	@which xcodegen > /dev/null || (echo "XcodeGen not found. Run 'make install-deps' to install." && exit 1)

check-storekit-test-toolchain:
	@version=$$(xcodebuild -version | awk '/^Xcode / { print $$2 }'); \
	VERSION="$$version" python3 -c 'import os, sys; p = [int(x) for x in os.environ["VERSION"].split(".")[:2]]; p += [0] * (2 - len(p)); sys.exit(0 if tuple(p) >= (26, 6) else 1)' \
		|| (echo "StoreKit qualification requires Xcode 26.6 or newer (found $$version)." >&2; exit 1)

# Install dependencies
install-deps:
	@echo "Installing XcodeGen..."
	@brew install xcodegen || echo "Homebrew not found. Please install XcodeGen manually: https://github.com/yonaskolb/XcodeGen"
	@echo "Installing jq (event catalog gate)..."
	@command -v jq >/dev/null 2>&1 || brew install jq || echo "Homebrew not found. Please install jq manually: https://jqlang.github.io/jq/"

check-privacy-manifest:
	@scripts/validate-privacy-manifest.py Sources/Nuxie/PrivacyInfo.xcprivacy
	@scripts/validate-privacy-manifest.py --profile runtime Sources/NuxEngine/PrivacyInfo.xcprivacy

check-public-api:
	@bash scripts/test-swift-module-search-path.sh
	@scripts/check-public-api.sh

check-event-catalog:
	@scripts/check-event-catalog.sh

check-product-neutrality:
	@scripts/check-product-neutrality.sh

test-product-neutrality:
	@scripts/test-check-product-neutrality.sh

check-runtime-module-boundary: test-runtime-module-boundary
	@bash scripts/check-runtime-module-boundary.sh

test-runtime-module-boundary:
	@bash scripts/test-check-runtime-module-boundary.sh

check-runtime-consumer-boundary:
	@bash scripts/check-runtime-consumer-boundary.sh

check-runtime-package-pin:
	@python3 scripts/check-runtime-package-pin.py Runtime/artifact.json

# Project generation uses the explicitly staged runtime without fetching.
# project-machine-sdk.yml always joins because NuxMachineC is unified inside
# .artifacts/Nux.xcframework; project-machine.yml additionally joins while the
# local tests-only compiler library is staged.
generate: check-staged-runtime-xcframework check-xcodegen check-privacy-manifest
	@set -eu; \
	MACHINE_SDK=YES; \
	MACHINE=NO; \
	RUNTIME_XCFRAMEWORK="$(STAGED_RUNTIME_XCFRAMEWORK)"; \
	SIM_HEADERS=".artifacts/NuxMachine.xcframework/ios-arm64-simulator/Headers"; \
	SIM_LIB=".artifacts/NuxMachine.xcframework/ios-arm64-simulator/libnux_machine_capi.a"; \
	DEV_HEADERS=".artifacts/NuxMachine.xcframework/ios-arm64/Headers"; \
	DEV_LIB=".artifacts/NuxMachine.xcframework/ios-arm64/libnux_machine_capi.a"; \
	SIM_X86_64_COND="NUX_MACHINE_ENABLED NUX_MACHINE_SIM_X86_64"; \
	SIM_X86_64_LDFLAG='$$(NUX_MACHINE_FORCE_LOAD)'; \
	if [ "$${NUX_MACHINE_USE_LOCAL-}" = "1" ] && [ ! -f "$(STAGED_MACHINE_XCFRAMEWORK)/Info.plist" ]; then \
		echo "No NuxMachine xcframework is staged at $(STAGED_MACHINE_XCFRAMEWORK)." >&2; \
		exit 1; \
	fi; \
	if [ "$${NUX_MACHINE_USE_LOCAL-}" != "0" ] && [ -f "$(STAGED_MACHINE_XCFRAMEWORK)/Info.plist" ]; then \
		eval "$$(python3 scripts/resolve-machine-slices.py "$(STAGED_MACHINE_XCFRAMEWORK)")"; \
		if [ "$$MACHINE" != "YES" ]; then \
			if [ "$${NUX_MACHINE_USE_LOCAL-}" = "1" ]; then \
				echo "NUX_MACHINE_USE_LOCAL=1 requires a tests-only NuxMachine.xcframework; the production NuxMachine runtime ABI is unified inside Nux.xcframework." >&2; \
				exit 1; \
			fi; \
			SIM_X86_64_COND="NUX_MACHINE_ENABLED NUX_MACHINE_SIM_X86_64"; \
			SIM_X86_64_LDFLAG='$$(NUX_MACHINE_FORCE_LOAD)'; \
		fi; \
	fi; \
	if [ "$$MACHINE" = "YES" ]; then \
		RUNTIME_XCFRAMEWORK="$(RUNTIME_ARTIFACTS_DIR)/Nux-tests-only-engine.xcframework"; \
		python3 scripts/strip-machine-from-runtime.py "$(STAGED_RUNTIME_XCFRAMEWORK)" "$$RUNTIME_XCFRAMEWORK"; \
	fi; \
	SYSBARS_HEADER_ROOT="$(STAGED_RUNTIME_XCFRAMEWORK)"; \
	if [ "$$MACHINE" = "YES" ]; then \
		SYSBARS_HEADER_ROOT="$(STAGED_MACHINE_XCFRAMEWORK)"; \
	fi; \
	SYSBARS_COND=""; \
	if grep -Rqs "nux_machine_scene_system_bars" "$$SYSBARS_HEADER_ROOT" --include="nux_machine.h" 2>/dev/null; then \
		SYSBARS_COND="NUX_MACHINE_SCENE_SYSTEM_BARS"; \
	fi; \
	COMP_ARTBOARDS_COND=""; \
	if grep -Rqs "nux_machine_scene_component_artboard_count" "$$SYSBARS_HEADER_ROOT" --include="nux_machine.h" 2>/dev/null; then \
		COMP_ARTBOARDS_COND="NUX_MACHINE_SCENE_COMPONENT_ARTBOARDS"; \
	fi; \
	PRESENTATION_SETTLED_COND=""; \
	if grep -Rqs "nux_machine_presentation_settled" "$$SYSBARS_HEADER_ROOT" --include="nux_machine.h" 2>/dev/null; then \
		PRESENTATION_SETTLED_COND="NUX_MACHINE_PRESENTATION_SETTLED"; \
	fi; \
	AUDIO_PROC_COND=""; \
	if grep -Rqs "nux_audio_mixer_render_planar" "$$RUNTIME_XCFRAMEWORK" --include="nux_capi.generated.h" 2>/dev/null; then \
		AUDIO_PROC_COND="NUX_AUDIO_PROCESSOR_CAPI"; \
	fi; \
	COVERED_OVERLAY_COND=""; \
	if grep -Rqs "covered_by_overlay" "$$RUNTIME_XCFRAMEWORK" --include="nux_capi.generated.h" 2>/dev/null; then \
		COVERED_OVERLAY_COND="NUX_ISLAND_FRAME_COVERED_BY_OVERLAY"; \
	fi; \
	CONTROL_BLUR_COND=""; \
	if grep -Rqs "NUX_MACHINE_CONTROL_BLUR" "$$SYSBARS_HEADER_ROOT" --include="nux_machine.h" 2>/dev/null; then \
		CONTROL_BLUR_COND="NUX_MACHINE_CONTROL_BLUR"; \
	fi; \
	CURRENT_HASH=$$( (echo "machine_sdk=$$MACHINE_SDK machine=$$MACHINE runtime=$$RUNTIME_XCFRAMEWORK sim_h=$$SIM_HEADERS sim_l=$$SIM_LIB dev_h=$$DEV_HEADERS dev_l=$$DEV_LIB x86=$$SIM_X86_64_COND sysbars=$$SYSBARS_COND compartboards=$$COMP_ARTBOARDS_COND presentationsettled=$$PRESENTATION_SETTLED_COND audioproc=$$AUDIO_PROC_COND coveredoverlay=$$COVERED_OVERLAY_COND controlblur=$$CONTROL_BLUR_COND"; cat project.yml project-machine-sdk.yml project-machine.yml; find Sources Tests Examples -type f -print | sort) | shasum -a 256 | awk '{print $$1}' ); \
	STORED_HASH=$$(cat "$(XCODEGEN_INPUTS)" 2>/dev/null || true); \
	if [ -d "$(XCODEPROJ)" ] && [ "$$CURRENT_HASH" = "$$STORED_HASH" ]; then \
		echo "Xcode project is up to date."; \
	else \
		echo "Generating Xcode project..."; \
		NUX_RUNTIME_XCFRAMEWORK_PATH=$$RUNTIME_XCFRAMEWORK \
		NUXIE_XCODEGEN_MACHINE_SDK=$$MACHINE_SDK \
		NUXIE_XCODEGEN_MACHINE=$$MACHINE \
		NUX_MACHINE_SIM_HEADERS=$$SIM_HEADERS \
		NUX_MACHINE_SIM_LIB=$$SIM_LIB \
		NUX_MACHINE_DEV_HEADERS=$$DEV_HEADERS \
		NUX_MACHINE_DEV_LIB=$$DEV_LIB \
		NUX_MACHINE_SIM_X86_64_CONDITION=$$SIM_X86_64_COND \
		NUX_MACHINE_SIM_X86_64_LDFLAG=$$SIM_X86_64_LDFLAG \
		NUX_MACHINE_SYSTEM_BARS_CONDITION=$$SYSBARS_COND \
		NUX_MACHINE_COMPONENT_ARTBOARDS_CONDITION=$$COMP_ARTBOARDS_COND \
		NUX_MACHINE_PRESENTATION_SETTLED_CONDITION=$$PRESENTATION_SETTLED_COND \
		NUX_MACHINE_CONTROL_BLUR_CONDITION=$$CONTROL_BLUR_COND \
		NUX_AUDIO_PROCESSOR_CAPI_CONDITION=$$AUDIO_PROC_COND \
		NUX_ISLAND_FRAME_COVERED_BY_OVERLAY_CONDITION=$$COVERED_OVERLAY_COND \
		xcodegen generate; \
		echo "$$CURRENT_HASH" > "$(XCODEGEN_INPUTS)"; \
		touch "$(XCODEGEN_STAMP)"; \
	fi

# XcodeGen consumes the staged path directly. Runtime contributors can point
# this target at a local runtime build. SwiftPM and Bazel use it by default;
# NUX_RUNTIME_USE_LOCAL=0 explicitly selects the pinned release.
stage-runtime-xcframework:
	@set -eu; \
	source="$(NUX_RUNTIME_XCFRAMEWORK)"; \
	if [ -z "$$source" ]; then \
		echo "Set NUX_RUNTIME_XCFRAMEWORK to a built Nux.xcframework" >&2; \
		exit 1; \
	fi; \
	if [ ! -d "$$source" ]; then \
		echo "Runtime XCFramework not found: $$source" >&2; \
		exit 1; \
	fi; \
	mkdir -p "$(RUNTIME_ARTIFACTS_DIR)"; \
	temporary=$$(mktemp -d "$(RUNTIME_ARTIFACTS_DIR)/.runtime-stage.XXXXXX"); \
	trap 'rm -rf "$$temporary"' EXIT; \
	candidate="$$temporary/Nux.xcframework"; \
	ditto "$$source" "$$candidate"; \
	scripts/verify-runtime-artifact.sh --xcframework "$$candidate" $(RUNTIME_SLICE_OPTION); \
	rm -rf "$(STAGED_RUNTIME_XCFRAMEWORK)"; \
	mv "$$candidate" "$(STAGED_RUNTIME_XCFRAMEWORK)"; \
	rm -rf "$(RUNTIME_ARTIFACTS_DIR)/Nux-tests-only-engine.xcframework"; \
	if [ -f "$(STAGED_MACHINE_XCFRAMEWORK)/Info.plist" ] && [ "$$(python3 scripts/resolve-machine-slices.py --purpose "$(STAGED_MACHINE_XCFRAMEWORK)")" = "tests-only" ]; then \
		python3 scripts/strip-machine-from-runtime.py "$(STAGED_RUNTIME_XCFRAMEWORK)" "$(RUNTIME_ARTIFACTS_DIR)/Nux-tests-only-engine.xcframework"; \
	fi; \
	rm -f .build/manifest.db; \
	echo "Staged $(STAGED_RUNTIME_XCFRAMEWORK)"

# The Nux machine's library is the product one (no compiler) or the tests-only
# one (the .pr compiler and a fixed stand-in world). Staging either adds the
# NuxMachine module; the tests-only one also adds its test support, its
# simulator suite and the host app's machine screen. Without
# .artifacts/NuxMachine.xcframework none of them exists.
stage-machine-xcframework:
	@set -eu; \
	source="$(NUX_MACHINE_XCFRAMEWORK)"; \
	if [ -z "$$source" ]; then \
		echo "Set NUX_MACHINE_XCFRAMEWORK to a built NuxMachine.xcframework" >&2; \
		exit 1; \
	fi; \
	metadata="$$(dirname "$$source")/NuxMachine.metadata.json"; \
	scripts/verify-machine-xcframework.py "$$source" "$$metadata"; \
	mkdir -p "$(RUNTIME_ARTIFACTS_DIR)"; \
	temporary=$$(mktemp -d "$(RUNTIME_ARTIFACTS_DIR)/.machine-stage.XXXXXX"); \
	trap 'rm -rf "$$temporary"' EXIT; \
	ditto "$$source" "$$temporary/NuxMachine.xcframework"; \
	cp "$$metadata" "$$temporary/NuxMachine.metadata.json"; \
	scripts/verify-machine-xcframework.py "$$temporary/NuxMachine.xcframework" "$$temporary/NuxMachine.metadata.json"; \
	rm -rf "$(STAGED_MACHINE_XCFRAMEWORK)"; \
	mv -f "$$temporary/NuxMachine.metadata.json" "$(RUNTIME_ARTIFACTS_DIR)/NuxMachine.metadata.json"; \
	mv "$$temporary/NuxMachine.xcframework" "$(STAGED_MACHINE_XCFRAMEWORK)"; \
	rm -rf "$(RUNTIME_ARTIFACTS_DIR)/Nux-tests-only-engine.xcframework"; \
	if [ -d "$(STAGED_RUNTIME_XCFRAMEWORK)" ] && [ "$$(python3 scripts/resolve-machine-slices.py --purpose "$(STAGED_MACHINE_XCFRAMEWORK)")" = "tests-only" ]; then \
		python3 scripts/strip-machine-from-runtime.py "$(STAGED_RUNTIME_XCFRAMEWORK)" "$(RUNTIME_ARTIFACTS_DIR)/Nux-tests-only-engine.xcframework"; \
	fi; \
	rm -f .build/manifest.db; \
	echo "Staged $(STAGED_MACHINE_XCFRAMEWORK) (pass NUX_MACHINE_USE_LOCAL=1 for SwiftPM if a prior manifest was cached)"

build-machine:
	@scripts/bazel/sdk.sh build //Sources/NuxMachine

test-machine:
	@scripts/bazel/sdk.sh test --suite machine \
		$(if $(filter command line environment override,$(origin TEST_DESTINATION) $(origin TEST_SIMULATOR_NAME) $(origin TEST_SIMULATOR_OS)),--destination '$(TEST_DESTINATION)')

# Download and stage the immutable release declared in Runtime/artifact.json.
# The fetcher checks the archive before extraction and the verifier checks the
# public Apple contract without compiling or inspecting Rust source.
fetch-runtime-xcframework:
	@set -eu; \
	scripts/fetch-runtime-xcframework.sh \
		"$(RUNTIME_ARTIFACT_METADATA)" \
		"$(DOWNLOADED_RUNTIME_ARCHIVE)" \
		"$(STAGED_RUNTIME_XCFRAMEWORK)"; \
	rm -rf "$(RUNTIME_ARTIFACTS_DIR)/Nux-tests-only-engine.xcframework"; \
	if [ -f "$(STAGED_MACHINE_XCFRAMEWORK)/Info.plist" ] && [ "$$(python3 scripts/resolve-machine-slices.py --purpose "$(STAGED_MACHINE_XCFRAMEWORK)")" = "tests-only" ]; then \
		python3 scripts/strip-machine-from-runtime.py "$(STAGED_RUNTIME_XCFRAMEWORK)" "$(RUNTIME_ARTIFACTS_DIR)/Nux-tests-only-engine.xcframework"; \
	fi; \
	rm -f .build/manifest.db

# Final release qualification must prove that a cached migration archive cannot
# influence selection. The fetch remains atomic: the existing stage is replaced
# only after the newly downloaded archive passes the slim-runtime contract.
fetch-runtime-xcframework-clean:
	@set -eu; \
	scripts/fetch-runtime-xcframework.sh \
		"$(RUNTIME_ARTIFACT_METADATA)" \
		"$(DOWNLOADED_RUNTIME_ARCHIVE)" \
		"$(STAGED_RUNTIME_XCFRAMEWORK)" \
		--fresh; \
	rm -rf "$(RUNTIME_ARTIFACTS_DIR)/Nux-tests-only-engine.xcframework"; \
	if [ -f "$(STAGED_MACHINE_XCFRAMEWORK)/Info.plist" ] && [ "$$(python3 scripts/resolve-machine-slices.py --purpose "$(STAGED_MACHINE_XCFRAMEWORK)")" = "tests-only" ]; then \
		python3 scripts/strip-machine-from-runtime.py "$(STAGED_RUNTIME_XCFRAMEWORK)" "$(RUNTIME_ARTIFACTS_DIR)/Nux-tests-only-engine.xcframework"; \
	fi; \
	rm -f .build/manifest.db

verify-runtime-artifact:
	@scripts/verify-runtime-artifact.sh \
		--metadata "$(RUNTIME_ARTIFACT_METADATA)" \
		--archive "$(DOWNLOADED_RUNTIME_ARCHIVE)" \
		--xcframework "$(STAGED_RUNTIME_XCFRAMEWORK)"

check-staged-runtime-xcframework:
	@set -eu; \
	case "$${NUX_RUNTIME_USE_LOCAL-1}" in \
		0) \
			scripts/verify-runtime-artifact.sh \
				--metadata "$(RUNTIME_ARTIFACT_METADATA)" \
				--archive "$(DOWNLOADED_RUNTIME_ARCHIVE)" \
				--xcframework "$(STAGED_RUNTIME_XCFRAMEWORK)" \
			;; \
		1) $(MAKE) --no-print-directory check-local-runtime-xcframework ;; \
		*) echo "NUX_RUNTIME_USE_LOCAL must be unset, 1 or 0" >&2; exit 64 ;; \
	esac

check-local-runtime-xcframework:
	@if [ ! -d "$(STAGED_RUNTIME_XCFRAMEWORK)" ]; then \
		echo '$(UNSTAGED_RUNTIME_MESSAGE)' >&2; \
		exit 1; \
	fi
	@scripts/verify-runtime-artifact.sh --xcframework "$(STAGED_RUNTIME_XCFRAMEWORK)" $(RUNTIME_SLICE_OPTION)

# Strict-concurrency warning ratchet (Swift 6 compatibility): clean-builds the
# iOS framework (SWIFT_STRICT_CONCURRENCY=complete) into a scratch DerivedData
# and fails if unique strict-concurrency warnings exceed the baseline.
# Ratchet down, never up.
CONCURRENCY_DERIVED_DATA := DerivedData-concurrency
CONCURRENCY_WARNING_BASELINE := 0

check-concurrency-warnings: check-staged-runtime-xcframework generate
	@scripts/check-concurrency-warnings.sh "$(XCODEPROJ)" "$(SCHEME_IOS)" "$(CONCURRENCY_DERIVED_DATA)" "$(CONCURRENCY_WARNING_BASELINE)"

check-sdk-guidance:
	@bash scripts/check-sdk-guidance.sh

check-provider-adapters:
	@bash scripts/check-provider-adapter-boundary.sh

# Run tests on iOS simulator
test-xcode: test-product-neutrality
	@scripts/bazel/sdk.sh test --scheme "$(SCHEME)" --destination '$(TEST_DESTINATION)' --xcodebuild-test-flags="$(XCODEBUILD_TEST_FLAGS)"
	@$(MAKE) bazel-build-ios-simulator

# The native Bazel runner owns simulator tests. Preserve the existing signed
# physical-device diagnostic through Xcode's device test runner.
test-video:
	@case '$(TEST_DESTINATION)' in \
		platform=iOS,*) $(MAKE) test-video-device ;; \
		*) $(MAKE) test-xcode SCHEME=NuxieVideoDeviceTests ;; \
	esac

.PHONY: test-video-device
test-video-device: test-product-neutrality check-staged-runtime-xcframework generate
	@xcodebuild test -project "$(XCODEPROJ)" -scheme NuxieVideoDeviceTests \
		-configuration Debug -derivedDataPath "$(DERIVED_DATA)" \
		-destination '$(TEST_DESTINATION)' $(XCODEBUILD_TEST_FLAGS)
	@$(MAKE) verify-customer-framework NUXIE_FRAMEWORK="$(DERIVED_DATA)/Build/Products/Debug-iphoneos/Nuxie.framework"

# UIKit target-action delivery requires an application host.
test-unit: SCHEME = $(SCHEME_UNIT)
test-unit: test-xcode

# This gate must not turn an unavailable StoreKitTest daemon into a green run.
# Set STOREKIT_REQUIRE_AVAILABLE=0 only to compile the suite and inspect its
# explicit XCTest skips while diagnosing an Xcode/simulator-runtime mismatch.
test-storekit: check-storekit-test-toolchain
	@NUXIE_STOREKIT_REQUIRE_AVAILABLE=$(STOREKIT_REQUIRE_AVAILABLE) scripts/bazel/sdk.sh test --suite storekit --destination '$(TEST_DESTINATION)' --xcodebuild-test-flags="$(XCODEBUILD_TEST_FLAGS)"

test-runtime-executor:
	@scripts/bazel/sdk.sh test --suite runtime-executor --destination '$(TEST_DESTINATION)' --xcodebuild-test-flags="$(XCODEBUILD_TEST_FLAGS)"

test-macos-runtime-executor:
	@scripts/bazel/sdk.sh test --suite macos-runtime-executor --xcodebuild-test-flags="$(XCODEBUILD_TEST_FLAGS)"

test-nux:
	@scripts/bazel/sdk.sh test --suite nux --destination '$(TEST_DESTINATION)' --xcodebuild-test-flags="$(XCODEBUILD_TEST_FLAGS)"

test-macos-nux:
	@scripts/bazel/sdk.sh test --suite macos-nux --xcodebuild-test-flags="$(XCODEBUILD_TEST_FLAGS)"

test-native-runtime:
	@scripts/bazel/sdk.sh test --suite native-runtime --destination '$(TEST_DESTINATION)' --xcodebuild-test-flags="$(XCODEBUILD_TEST_FLAGS)"

test-runtime-reference-ui:
	@scripts/bazel/sdk.sh test --suite reference-ui --destination '$(TEST_DESTINATION)'
	@$(MAKE) build-reference-app

test-macos-unit:
	@scripts/bazel/sdk.sh test --suite macos-unit --xcodebuild-test-flags="$(XCODEBUILD_TEST_FLAGS)"

test-macos-unit-runner:
	@bash scripts/test-run-macos-unit-tests.sh

test-integration: SCHEME = $(SCHEME_INTEGRATION)
test-integration: test-xcode

test-e2e: SCHEME = $(SCHEME_E2E)
test-e2e: test-xcode

test-experience-runtime-ui:
	@scripts/bazel/sdk.sh test --suite runtime-ui --destination '$(TEST_DESTINATION)' --xcodebuild-test-flags="$(XCODEBUILD_TEST_FLAGS)"

# Compatibility for the SHA-pinned trusted workflow. Remove after test.yml is
# repinned to a revision that calls test-experience-runtime-ui.
test-flow-runtime-ui: test-experience-runtime-ui

# The holistic gate: iOS unit + focused native-runtime + hosted UIKit input + integration
# (orchestration + conformance-fixture runners live in these schemes) + macOS unit
# + dedicated runtime executor lifecycle tests on both platforms.
test-all:
	@scripts/bazel/sdk.sh test --gate \
		$(if $(filter command line environment override,$(origin TEST_DESTINATION) $(origin TEST_SIMULATOR_NAME) $(origin TEST_SIMULATOR_OS)),--destination '$(TEST_DESTINATION)') \
		$(if $(XCODEBUILD_TEST_FLAGS),--xcodebuild-test-flags='$(XCODEBUILD_TEST_FLAGS)')

.PHONY: _test-sdk-gate
_test-sdk-gate: bazel-contract-test check-sdk-guidance check-provider-adapters check-event-catalog
	@$(MAKE) test-product-neutrality
	@scripts/bazel/sdk.sh test --suite all --destination '$(TEST_DESTINATION)' --xcodebuild-test-flags="$(XCODEBUILD_TEST_FLAGS)"
	@$(MAKE) bazel-build-ios-simulator
	@if [ "$${NUX_MACHINE_USE_LOCAL-}" != "0" ] && [ -f "$(STAGED_MACHINE_XCFRAMEWORK)/Info.plist" ]; then \
		purpose="$$(python3 scripts/resolve-machine-slices.py --purpose "$(STAGED_MACHINE_XCFRAMEWORK)")"; \
		if [ "$$purpose" = "tests-only" ]; then \
			$(MAKE) test-machine; \
		else \
			$(MAKE) build-machine; \
		fi; \
	elif [ -n "$$(python3 scripts/json-scalar.py "$(MACHINE_ARTIFACT_METADATA)" url string 2>/dev/null)" ]; then \
		$(MAKE) build-machine; \
	fi

# `make test` IS the holistic gate — running less locally is opt-in
# (test-unit / test-integration / test-macos-unit directly).
test: test-all
test-ios: test

build-ios-device:
	@scripts/bazel/sdk.sh build --platform ios-device --configuration Release

build-macos:
	@scripts/bazel/sdk.sh build --platform macos

build-reference-app:
	@scripts/bazel/sdk.sh build --platform ios-simulator //:NuxieExperienceRuntimeReferenceApp

verify-runtime-reference-app:
	@scripts/verify-runtime-reference-app.sh "$(NUX_RUNTIME_REFERENCE_APP)"

verify-customer-framework:
	@scripts/verify-customer-framework.sh "$(NUXIE_FRAMEWORK)"

verify-runtime-native-archive:
	@test -n "$(NUX_RUNTIME_XCFRAMEWORK)" || { echo "Set NUX_RUNTIME_XCFRAMEWORK." >&2; exit 1; }
	@scripts/verify-runtime-native-archive.sh \
		"$(NUXIE_FRAMEWORK)" \
		"$(NUX_RUNTIME_XCFRAMEWORK)"

install-reference-app: build-reference-app
	@APP_PATH="$(NUX_RUNTIME_REFERENCE_APP)"; \
	if [ -z "$$APP_PATH" ]; then \
		echo "Reference app bundle was not found."; \
		exit 1; \
	fi; \
	UDID="$$(xcrun simctl list devices available 2>/dev/null | awk -v name="$(TEST_SIMULATOR_NAME)" -v os="$(TEST_SIMULATOR_OS)" '\
		$$0 == "-- iOS " os " --" { in_os = 1; next } \
		in_os && /^-- / { exit } \
		in_os && index($$0, name " (") > 0 { print $$0; exit }' | sed -E 's/.*\(([0-9A-F-]+)\).*/\1/')"; \
	if [ -z "$$UDID" ]; then \
		echo "Could not resolve simulator for $(TEST_SIMULATOR_NAME) $(TEST_SIMULATOR_OS)."; \
		exit 1; \
	fi; \
	xcrun simctl boot "$$UDID" >/dev/null 2>&1 || true; \
	xcrun simctl install "$$UDID" "$$APP_PATH"; \
	xcrun simctl launch "$$UDID" com.nuxie.sdk.experience-runtime-reference

# Run tests with code coverage (Swift Package Manager)
coverage:
	@./scripts/coverage.sh swift

# Generate HTML coverage report
coverage-html:
	@./scripts/coverage.sh html --open

# Export coverage as JSON (using Xcode)
coverage-json:
	@./scripts/coverage.sh json

# Show coverage summary
coverage-summary:
	@./scripts/coverage.sh summary

# Clean generated files
clean:
	@echo "Cleaning generated files..."
	@rm -rf *.xcodeproj
	@rm -rf *.xcworkspace
	@rm -f "$(XCODEGEN_STAMP)"
	@rm -f "$(XCODEGEN_INPUTS)"
	@rm -rf DerivedData
	@rm -rf DerivedData-concurrency
	@rm -rf .build
	@rm -rf coverage
	@./scripts/coverage.sh clean 2>/dev/null || true
	@echo "Clean complete."
