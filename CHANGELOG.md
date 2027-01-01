# Changelog

## 0.18.0

- **Coexistence & migration support (Wave A & Wave E):** adds `passiveStoreSync` coexistence mode (default `true` with opt-out via `NuxieConfiguration.passiveStoreSync` / `NuxieSDK.shared.setPassiveStoreSync(_:)`), read-only StoreKit 2 observation in `.observer`/delegate mode, `NuxieAdaptyPurchaseDelegate` reference adapter, and sync migration directives (`migrationState`, `isInMigrationCanaryCohort`, `NuxieBillingAuthority`, `NuxieConfiguration.allowRemoteBillingAuthoritySwitch`).
- **Embedded runtime performance & Primer updates (`nux-apple-v0.20.0`):** direct-to-screen leading shaders, static leaf box filter and shader caches, Primer-native instance overrides, preview route jump, and native `appId` verification on identity-bound v1 manifests.

Updates the embedded runtime to [nux-apple-v0.20.0](https://github.com/nuxieai/nux/releases/tag/nux-apple-v0.20.0).

Nux Apple 0.20.0

Source: `26d4eb69370589345adfd748b0766772d41bbe01`

Slim-runtime size comparison against immutable `apple-runtime-v0.4.0` (`e2c8ecff2cd80f47b07909888a5fb3699593348d`; SIZE_REPORT SHA-256 `992a2a852993ab5e550bdd218184fae9dd1d3cdb129e96d0a8d19ecc092198af`):

| Artifact | Metric | Before (bytes) | After (bytes) | Delta (bytes) |
| --- | --- | ---: | ---: | ---: |
| full-apple | compressedBytes | 82078954 | 19344121 | -62734833 |
| full-apple | expandedBytes | 252039298 | 41964419 | -210074879 |
| ios-only | compressedBytes | 49176625 | 11691184 | -37485441 |
| ios-only | expandedBytes | 150926259 | 25645023 | -125281236 |

## 0.17.0

Updates the embedded runtime to [nux-apple-v0.19.0](https://github.com/nuxieai/nux/releases/tag/nux-apple-v0.19.0).

- **Breaking standalone bundle & wire format change (`PRMP` v37 → v44, wire v7 → v8):** `NuxBundleManifest.minSupportedPlanFormat` and `supportedPlanFormat` enforce a strict `PRMP` v44 floor to match `nux-apple-v0.19.0` (adding mutation `then(val)`/`else(err)` failure handling, `parse_digits`/`parse_int`/`parse_number`/`append` builtins, generalized `presentationend=` and reactive `e.presented`, anchored overlays + declarative `focus=`/`blur=`, single-flight `drop` default mutation mode + explicit `latest`, associated-value enums, declarative resource `retry=backoff(...)`, and strict `WIRE_VERSION = 8`). Standalone `.nux` bundles built for `0.16.x` (`planFormat: 37`) or earlier are rejected fail-closed; rebuild bundles with `nux@0.19.0+`.

Nux Apple 0.19.0

Source: `ff814b3301eff225168321ec459d9e501bcb3a19`

Slim-runtime size comparison against immutable `apple-runtime-v0.4.0` (`e2c8ecff2cd80f47b07909888a5fb3699593348d`; SIZE_REPORT SHA-256 `992a2a852993ab5e550bdd218184fae9dd1d3cdb129e96d0a8d19ecc092198af`):

| Artifact | Metric | Before (bytes) | After (bytes) | Delta (bytes) |
| --- | --- | ---: | ---: | ---: |
| full-apple | compressedBytes | 82078954 | 19234250 | -62844704 |
| full-apple | expandedBytes | 252039298 | 41746747 | -210292551 |
| ios-only | compressedBytes | 49176625 | 11623403 | -37553222 |
| ios-only | expandedBytes | 150926259 | 25513951 | -125412308 |

## 0.16.0

Updates the embedded runtime to [nux-apple-v0.18.0](https://github.com/nuxieai/nux/releases/tag/nux-apple-v0.18.0).

- **Breaking standalone bundle format change (`PRMP` v36 → v37, wire v7):** `NuxBundleManifest.minSupportedPlanFormat` and `supportedPlanFormat` enforce a strict `PRMP` v37 floor to match `nux-apple-v0.18.0` (adding unified `needs` capabilities, `app.open` / `AppOpen`, and finite owed timed tasks `within <dur> [else <action>]`). Standalone `.nux` bundles built for `0.15.x` (`planFormat: 36`) or earlier pre-v37 plans are rejected by manifest and binary-header validation. Rebuild standalone bundles with a PRMP v37-compatible `nux` compiler (`0.18.0+`), re-sign signed bundles, and increment the bundle `version` when anti-rollback protection is enabled.
- **SDK custom data & signed customer identity proofs:** Adds cached public custom data accessors (`getPublishedCustomData()`, `getPublicCustomRecords(filter:)`, `getPublishedCustomTypeDefinitions(filter:)`), live authenticated customer custom data fetching (`fetchCustomData(filter:proof:)` via `GET /v1/custom-data`), and in-memory-only signed identity proof binding (`identify(_:userProperties:userPropertiesSetOnce:proof:)`, `setIdentityProof(_:)`, `identityProof`) sent as `X-Nuxie-Identity-Proof`.
- **Scene3d & Luau audio routing and lifecycle:** Routes `nux/audio` `play_audio` and `stop_audio` sends to `Scene3dAudioPlayer`, wires `AVAudioSourceNode` host pull for Luau audio processors, makes Scene3d audio startup non-blocking, and hardens audio session preclaim, interruption, and restart recovery.
- **Component artboard materialization & NuxMachine runtime improvements:** Fixes `Input<Component>` artboard materialization on empty surfaces, 0-byte component artboard commits, live template refresh isolation with step-deadline guards, and pre-first-step deferral to avoid `settleAssets` stalls; enables 1:1 native UIKit interactive pop/dismiss transitions, prevents black transition flashes with the shared Metal renderer, optimizes idle semantics capture, recovers non-fatally from `HandleMismatch` semantics errors, and adds optional `localServerCallHandler` support for local review hosts.

Nux Apple 0.18.0

Source: `f8ddd659a0dbf21eb2e18356ce8a972ceed98eec`

Slim-runtime size comparison against immutable `apple-runtime-v0.4.0` (`e2c8ecff2cd80f47b07909888a5fb3699593348d`; SIZE_REPORT SHA-256 `992a2a852993ab5e550bdd218184fae9dd1d3cdb129e96d0a8d19ecc092198af`):

| Artifact | Metric | Before (bytes) | After (bytes) | Delta (bytes) |
| --- | --- | ---: | ---: | ---: |
| full-apple | compressedBytes | 82078954 | 18141684 | -63937270 |
| full-apple | expandedBytes | 252039298 | 39503479 | -212535819 |
| ios-only | compressedBytes | 49176625 | 10974529 | -38202096 |
| ios-only | expandedBytes | 150926259 | 24179776 | -126746483 |

## 0.15.1

Fixes preview `Show` live-swap timing and UIKit modal teardown serialization while keeping the embedded runtime at [nux-apple-v0.17.0](https://github.com/nuxieai/nux/releases/tag/nux-apple-v0.17.0) (C-API ABI v5, `PRMP` v36).

- **Preview `Show` sync ordering:** Defers `/v1/wait` preview push commands when `changed == true` until the follow-up `/v1/sync` publishes the updated Draft catalog (without coalescing onto pre-change syncs), delivers preview commands off the serial sync lane, and syncs before handling periodic preview heartbeat commands.
- **Smooth preview live-swap without premature dismissal:** Keeps the currently open preview Experience visible while the updated `.nux` plan finishes downloading and opening, then awaits full UIKit sheet dismissal and copy release before presenting the replacement—preventing `edge.no-host` presentation collisions on live Draft updates.

## 0.15.0

Adds host-app QR preview links and retires the `NuxieRuntimeMode.staging` / `pk_draft` staging key namespace. The embedded runtime remains [nux-apple-v0.17.0](https://github.com/nuxieai/nux/releases/tag/nux-apple-v0.17.0) (C-API ABI v5, `PRMP` v36).

**Breaking API & channel-mode change (`NuxieRuntimeMode.staging` and `pk_draft` retired):** Removes `NuxieRuntimeMode.staging` and the `pk_draft` staging key namespace; draft previews are now unified under host-app `PreviewSession` links (`ps:*`). `NuxieSDK.handleDeepLink(_:claimQueryParameter:)` now returns `NuxieDeepLinkResult?` (covering both `.previewSession(PreviewSessionInfo)` and `.webClaim(WebClaimRedemptionResult)`), alongside a static `NuxieSDK.handleDeepLink(_:claimQueryParameter:) -> Bool` convenience method.

- **Host-app QR preview links, build gating & URL scheme discovery:** Adds `NuxiePreviewMode` (`.automatic`, `.enabled`, `.disabled`) via `NuxieConfiguration.previewMode` (failing closed on App Store builds by default), canonical custom-scheme and Universal Link preview parsing, `Info.plist` URL scheme discovery on `/v1/sync`, `platform_runtime_identifier` QA-build matching, and `PreviewSessionError.previewDisabledInBuild` / `.userCancelled`.
- **Preview confirmation lifecycle & runtime hardening:** Hardens non-Debug confirmation alert lifecycle and detached-alert detection, transition generation fencing, task registration, atomic preview session commits, UIKit dismissal watchdog handling, isolated transport/sync clearing, and publishing feature snapshots outside the lifecycle lock.

## 0.14.0

Updates the embedded runtime to [nux-apple-v0.17.0](https://github.com/nuxieai/nux/releases/tag/nux-apple-v0.17.0) (C-API ABI v5, zero legacy `.riv` runtime code).

**Breaking standalone bundle format change (`PRMP` v35 → v36):** `NuxBundleManifest.minSupportedPlanFormat` and `NuxBundleManifest.supportedPlanFormat` now enforce a strict `PRMP` v36 floor to match `nux-apple-v0.17.0`. Standalone `.nux` bundles built for `0.13.0` (`planFormat: 35`) or earlier formats are rejected by manifest and binary-header validation. Consumers using standalone bundles must rebuild with a PRMP v36-compatible `nux` compiler (`0.17.0+`), re-sign signed bundles, and increment the bundle `version` when anti-rollback protection is enabled (since `NuxAntiRollbackStore` rejects modified manifests at the same version).

- **C-API ABI v5 & zero `.riv` runtime:** Adopts `nux-apple-v0.17.0`, removing legacy `.riv` runtime paths and reducing embedded `Nux.xcframework` size by ~4.4 MB compressed (`full-apple`: 21.2 MB → 16.8 MB; `ios-only`: 12.9 MB → 10.2 MB; `aarch64-apple-ios` slice: 8.9 MB → 6.7 MB; linked `swift-ios-arm64`: 6.1 MB → 4.6 MB).
- **Root status-bar & home-bar appearance (`PRMP` v36):** Wires Primer root `status-bar`, `home-bar`, color scheme, and backdrop metadata into UIKit view controllers.
- **Draft preview & staging keys:** Adds `pk_draft` staging key support, W25 `PreviewSession` redemption, `show_experience` push delivery, and fail-closed `410` handling.

Nux Apple 0.17.0

Source: `a9f419961e97c3181dd49ce5e6e725c03d7400d9`

Slim-runtime size comparison against immutable `apple-runtime-v0.4.0` (`e2c8ecff2cd80f47b07909888a5fb3699593348d`; SIZE_REPORT SHA-256 `992a2a852993ab5e550bdd218184fae9dd1d3cdb129e96d0a8d19ecc092198af`):

| Artifact | Metric | Before (bytes) | After (bytes) | Delta (bytes) |
| --- | --- | ---: | ---: | ---: |
| full-apple | compressedBytes | 82078954 | 16784099 | -65294855 |
| full-apple | expandedBytes | 252039298 | 36537374 | -215501924 |
| ios-only | compressedBytes | 49176625 | 10165313 | -39011312 |
| ios-only | expandedBytes | 150926259 | 22401768 | -128524491 |

## 0.13.0

Updates the embedded runtime to [nux-apple-v0.16.0](https://github.com/nuxieai/nux/releases/tag/nux-apple-v0.16.0) and unifies `Nux` and `NuxMachine` into the single `Nux.xcframework` native runtime artifact.

**Breaking standalone bundle format change (`PRMP` v30 → v35):** `NuxBundleManifest.minSupportedPlanFormat` and `NuxBundleManifest.supportedPlanFormat` now enforce a strict `PRMP` v35 floor to match `nux-apple-v0.16.0`. Standalone `.nux` bundles built for `0.12.0` (`planFormat: 30`) or intermediate pre-v35 formats are rejected by manifest and binary-header validation. Consumers using standalone bundles must rebuild with a PRMP v35-compatible `nux` compiler (`0.16.0+`), re-sign signed bundles, and increment the bundle `version` when anti-rollback protection is enabled (since `NuxAntiRollbackStore` rejects modified manifests at the same version).

- **Core Haptics & UIKit haptic playback (Phase 1 & 2):** Adds Core Haptics (`CHHapticEngine`) and UIKit feedback generator haptic playback with host-configurable opt-out/override support (`NuxHapticAdapter`, `NuxHapticPreset`, `NuxHapticPulse`), Luau scripting haptics, Exit & Follow haptic tracks, and reusable `haptic <name>` tokens.
- **Exhaustive permissions, StoreKit sheets, and capability manifests:** Adds the optional `NuxPermissions` library product (`NuxSystemPermissionsProvider`), exhaustive system permission adapters, StoreKit sheets (`NuxStoreKitAdapter` / `NuxStoreDelegate`), and `requiredCapabilities` manifest declarations.
- **Health, Auth, System, and Screen Time adapters (Phase 3C):** Adds `NuxHealthAdapter` and optional `NuxHealth` (`NuxHealthKitAdapter`), `NuxAuthAdapter`, `NuxSystemAdapter`, and the optional `NuxFamilyControls` Screen Time provider (`NuxFamilyControlsPermissionsProvider`).
- **Runtime, media scheduling, and wrapper bridge improvements:** Unifies `Nux` + `NuxMachine` onto a shared process-wide Metal renderer with chunked streaming downloads, inline SHA-256 verification, priority media scheduling with in-place download promotion, shared compiled plan per-screen asset scoping, compiler-derived fast-launch gating, generic Web Surface Sessions, `NuxStandaloneBridgeCore`/`NuxBridgeWire` for wrapper SDKs, and `reduceMotion`/`reduceTransparency` accessibility wiring.

Nux Apple 0.16.0

Source: `3cbc514bf1d5955d051bb631bfe73e5c288f2b6b`

Slim-runtime size comparison against immutable `apple-runtime-v0.4.0` (`e2c8ecff2cd80f47b07909888a5fb3699593348d`; SIZE_REPORT SHA-256 `992a2a852993ab5e550bdd218184fae9dd1d3cdb129e96d0a8d19ecc092198af`):

| Artifact | Metric | Before (bytes) | After (bytes) | Delta (bytes) |
| --- | --- | ---: | ---: | ---: |
| full-apple | compressedBytes | 82078954 | 21196484 | -60882470 |
| full-apple | expandedBytes | 252039298 | 48197994 | -203841304 |
| ios-only | compressedBytes | 49176625 | 12878461 | -36298164 |
| ios-only | expandedBytes | 150926259 | 29424823 | -121501436 |

## 0.12.0

- Adds standalone zero-cloud Nux + Primer runtime APIs (`NuxLoader`, `NuxView`, `NuxViewController`, `NuxPresenter`, `NuxPresentationHandle`, `NuxTrustPolicy`, `NuxSessionConfiguration`) for running compiled `.nux` bundles from the app bundle, local disk, or self-hosted HTTPS URLs without a Nuxie API key or cloud calls.
- Adds unified Ed25519 bundle signature verification (`nux.sig.v2`), monotonic anti-rollback version watermarks, deduplicated `.cacheFirstThenRefresh` background refreshes, and checkpoint-preserving `NuxPresentationHandle.teardown()`.
- Pins the published product `NuxMachine` native artifact [nux-machine-v0.12.0](https://github.com/nuxieai/nuxie-ios/releases/tag/nux-machine-v0.12.0) alongside embedded Nux runtime [nux-apple-v0.11.0](https://github.com/nuxieai/nux/releases/tag/nux-apple-v0.11.0).

## [0.11.0]

- Adds `<scene3d>` procedural Luau 3D and `Material3D` runtime support via [nux-apple-v0.11.0](https://github.com/nuxieai/nux/releases/tag/nux-apple-v0.11.0).
- Adds bounded `AVAudioEngine`-backed Scene3D audio playback in `NuxMachine` with voice caps, loop deduplication, mute/pause controls, and ambient audio session management.
- Pins the published product `NuxMachine` runtime artifact [nux-machine-v0.11.0](https://github.com/nuxieai/nuxie-ios/releases/tag/nux-machine-v0.11.0) (`aarch64-apple-ios`, `aarch64-apple-ios-sim`).

Nux runtime 0.11.0

Source: `7c4b74b44693db91d4dc1aa28dc544414a0599d3`

Slim-runtime size comparison against immutable `apple-runtime-v0.4.0` (`e2c8ecff2cd80f47b07909888a5fb3699593348d`; SIZE_REPORT SHA-256 `992a2a852993ab5e550bdd218184fae9dd1d3cdb129e96d0a8d19ecc092198af`):

| Artifact | Metric | Before (bytes) | After (bytes) | Delta (bytes) |
| --- | --- | ---: | ---: | ---: |
| full-apple | compressedBytes | 82078954 | 29925201 | -52153753 |
| full-apple | expandedBytes | 252039298 | 77771314 | -174267984 |
| ios-only | compressedBytes | 49176625 | 18221065 | -30955560 |
| ios-only | expandedBytes | 150926259 | 47396821 | -103529438 |

## 0.10.0

Updates the embedded runtime to [nux-apple-v0.10.0](https://github.com/nuxieai/nux/releases/tag/nux-apple-v0.10.0).

Nux runtime 0.10.0

Source: `96ea74a20ea3dd4ebe4d3b16d8c85ab87897844c`

Slim-runtime size comparison against immutable `apple-runtime-v0.4.0` (`e2c8ecff2cd80f47b07909888a5fb3699593348d`; SIZE_REPORT SHA-256 `992a2a852993ab5e550bdd218184fae9dd1d3cdb129e96d0a8d19ecc092198af`):

| Artifact | Metric | Before (bytes) | After (bytes) | Delta (bytes) |
| --- | --- | ---: | ---: | ---: |
| full-apple | compressedBytes | 82078954 | 27282439 | -54796515 |
| full-apple | expandedBytes | 252039298 | 70385732 | -181653566 |
| ios-only | compressedBytes | 49176625 | 16646763 | -32529862 |
| ios-only | expandedBytes | 150926259 | 43002664 | -107923595 |

The Apple framework and Swift module are now `Nux`. Change direct Swift imports to `import Nux`. The embedded native C module is now `NuxC`.

## 1.1.0

Updates the embedded runtime to [apple-runtime-v1.2.0](https://github.com/nuxieai/nuxie-runtime/releases/tag/apple-runtime-v1.2.0).

Nuxie runtime 1.2.0

Source: `826d2cc24d4ee7ec0900ab32b00af8ef8e27f17b`

Slim-runtime size comparison against immutable `apple-runtime-v0.4.0` (`e2c8ecff2cd80f47b07909888a5fb3699593348d`; SIZE_REPORT SHA-256 `992a2a852993ab5e550bdd218184fae9dd1d3cdb129e96d0a8d19ecc092198af`):

| Artifact | Metric | Before (bytes) | After (bytes) | Delta (bytes) |
| --- | --- | ---: | ---: | ---: |
| full-apple | compressedBytes | 82078954 | 57069399 | -25009555 |
| full-apple | expandedBytes | 252039298 | 161583848 | -90455450 |
| ios-only | compressedBytes | 49176625 | 34497188 | -14679437 |
| ios-only | expandedBytes | 150926259 | 97761975 | -53164284 |

## 1.0.0

First public 1.0.0 release of the Nuxie Apple SDK.

Uses [Apple runtime 1.0.0](https://github.com/nuxieai/nuxie-runtime/releases/tag/apple-runtime-v1.0.0) with an immutable URL and checksum.
