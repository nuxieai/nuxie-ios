# Changelog

## 0.12.1

Updates the embedded runtime to [nux-apple-v0.14.0](https://github.com/nuxieai/nux/releases/tag/nux-apple-v0.14.0).

**Breaking standalone bundle format change (`PRMP` v30 → v33):** `NuxBundleManifest.supportedPlanFormat` is updated from `30` to `33` to match `nux-apple-v0.14.0`. Standalone `.nux` bundles built for `0.12.0` (`planFormat: 30`) will be rejected by manifest and binary-header validation. Consumers using standalone bundles must rebuild with a PRMP v33-compatible `nux` compiler (`0.14.0+`), re-sign signed bundles, and increment the bundle `version` when anti-rollback protection is enabled (since `NuxAntiRollbackStore` rejects modified manifests at the same version).

Nux Apple 0.14.0

Source: `611beb370e111ac9f621fcf730e29c3c3b309b46`

Slim-runtime size comparison against immutable `apple-runtime-v0.4.0` (`e2c8ecff2cd80f47b07909888a5fb3699593348d`; SIZE_REPORT SHA-256 `992a2a852993ab5e550bdd218184fae9dd1d3cdb129e96d0a8d19ecc092198af`):

| Artifact | Metric | Before (bytes) | After (bytes) | Delta (bytes) |
| --- | --- | ---: | ---: | ---: |
| full-apple | compressedBytes | 82078954 | 21300838 | -60778116 |
| full-apple | expandedBytes | 252039298 | 49790062 | -202249236 |
| ios-only | compressedBytes | 49176625 | 12941289 | -36235336 |
| ios-only | expandedBytes | 150926259 | 30384103 | -120542156 |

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
