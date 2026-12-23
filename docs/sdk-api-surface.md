# Nuxie iOS SDK — Public API Surface

This document explains the customer-facing SDK contract. The declaration
inventories in `api/public-api.txt` and `api/public-api-ios.txt` are the
executable source of truth for exported API. The corresponding `spi-api`
inventories cover test and companion SPI only.

The SDK is pre-1.0. It talks exclusively to the Nuxie Sync Service
(`https://sdk.nuxie.ai`) via a single unified SQLite store (`sync.db`) and
executes published Nux Experiences; there is no legacy Journey/IR/Profile
compatibility layer.

## Module boundary

Applications configure and use the `NuxieSDK.shared` facade plus SwiftUI feature
primitives (`@NuxieFeature`, `NuxieFeatureGate`, `.nuxiePreviewFeatures(...)`).
Sync wire models, SQLite storage, and StoreKit persistence stores are internal
implementation details.

`make check-public-api` builds the macOS and iOS frameworks, compares the exact
declaration inventories, and runs Swift API Digester against the checked-in
customer baselines. Intentional API changes update those baselines with
`scripts/check-public-api.sh --update` after review.

## Lifecycle

| Entry point | Semantics |
| --- | --- |
| `setup(with: NuxieConfiguration) throws` | Validates configuration, opens `sync.db`, synchronously hydrates cached feature facts into `features` on frame 0, and starts background sync, StoreKit observation, and lifecycle tracking. Calling it again while configured is a warning no-op. |
| `shutdown() async` | Cancels foreground/sync loops, stops StoreKit observation, closes `sync.db`, and drops the object graph. Most applications do not call it. |
| `delegate: NuxieDelegate?` | Receives feature changes (`featureAccessDidUpdate`) and authored Run App Action requests (`nuxie(_:didRequestAppAction:)`). |
| `isSetup: Bool` | Whether the facade has a live object graph. |
| `version: String` | SDK version. |

## Events & Experiences

| Entry point | Semantics |
| --- | --- |
| `trigger(_:properties:)` | Fire-and-forget event capture persisted durably in `sync.db` (routed to `/v1/events` or `/v1/sync`) and offered immediately to any active Nux Experience runner. |
| `dismiss() async` | Dismisses the currently presented Nux Experience, if any. |
| `navigate(to:) -> Bool` | Main actor. Hands a link the app opened to the Experience on screen. Returns `true` when the Experience handled it and `false` when the SDK is not set up, no Experience on screen listens for addresses, or none matched. |

Names beginning with `$` are reserved for SDK events. The canonical event list
lives in `fixtures/events/catalog.json`.

## Identity

| Entry point | Semantics |
| --- | --- |
| `identify(_:userProperties:userPropertiesSetOnce:)` | Transitions the install to a known user and optionally sets user properties (`$set` / `$set_once`) in FIFO order in `sync.db`. |
| `reset() async` | Resets the install, mints a fresh install UUID and anonymous distinct ID, clears cached features, and withdraws active Experiences. |
| `getDistinctId()` / `getAnonymousId()` / `isIdentified` | Read the current identity. |

## Features & SwiftUI

| Entry point | Semantics |
| --- | --- |
| `features: FeatureInfo` | `@MainActor` observable snapshot hydrated synchronously from `sync.db` during `setup()` (frame-0, zero loading flash on launch 2+). |
| `@NuxieFeature("pro")` | SwiftUI property wrapper subscribed strictly to one feature key with `.removeDuplicates()`, preventing unrelated balance updates from re-rendering views. |
| `NuxieFeatureGate("pro") { ... } locked: { ... }` | Declarative SwiftUI gate view with optional `loading:` slot and `requiredBalance:`. |
| `.nuxiePreviewFeatures(...)` / `FeatureInfo.preview(...)` | Zero-network SwiftUI `#Preview` helpers. |
| `hasFeature(_:requiredBalance:refresh:)` | Evaluates feature access in 0ms from cached `facts` unless `refresh == true`, initial facts are not loaded yet, or a metered feature's `staleAt` has passed (in which case it refreshes via `POST /v1/sync`). |
| `spendFeature(_:amount:operation:)` | Authoritative 1-RTT metered spend via `POST /v1/spend`. Flushes pending local StoreKit purchases first when `.reconciling`, commits returned `facts` directly into `features`, and supports caller-supplied idempotency keys. |
| `refreshFeatures()` | Forces a `POST /v1/sync` round-trip and returns all evaluated features. |

## Purchases & Configuration

Customer options on `NuxieConfiguration`:

- `apiKey` (`pk_live_...` Production, `pk_draft_...` Staging, or legacy `pk_test_...`) and `environment` (`.production` or `.development`)
- `channelMode` (read-only `NuxieRuntimeMode` inferred from `apiKey`) and `showPreviewOverlay` (default `true`, iOS preview pill + fail-closed ended sheet)
- `logLevel`, `enableConsoleLogging`, and `redactSensitiveData`
- `testStoreEnabled` for Debug-build purchase testing with a `pk_test_` key
- `purchaseDelegate` and `purchaseHandlingMode` (`.full` or `.observer`)
- `experiencesEnabled` (default `true`): enables published Nux Experience execution on iOS when `NuxMachine` is linked. Setting `experiencesEnabled = false` disables experience subscriptions, file downloads, and presentation while keeping feature gating, event tracking, and StoreKit billing active. On macOS, Mac Catalyst, or builds without a linked `NuxMachine` binary, no experience runner starts even when `experiencesEnabled` is `true`.

`setPurchaseDelegate(_:)` and `setPurchaseHandlingMode(_:)` update future
purchase behavior. `restorePurchases()` syncs with the App Store (or active
delegate/Test Store) and submits verified transactions to `POST /v1/purchase`.

## Staging Channels & Preview Sessions

| Entry point | Semantics |
| --- | --- |
| `runtimeMode: NuxieRuntimeMode` | Active runtime mode: `production`, `staging`, `previewSession`, or `legacyTest`. Staging (`pk_draft_...`) and Preview Sessions (`ps:*`) persist in separate local storage namespaces so caches never cross-contaminate Production. |
| `preview: PreviewInfo` | `@MainActor` observable snapshot of the current `PreviewSessionState` (`.inactive`, `.active(PreviewSessionInfo)`, or fail-closed `.ended(session:reason:)`). |
| `canHandlePreviewURL(_:)` / `handlePreviewURL(_:deviceName:)` | Parses preview deep links (`<scheme>://nuxie-preview?token=...`) and Universal Links (`https://.../preview?token=...`) and redeems them via `POST /v1/preview/redeem`. |
| `startPreviewSession(token:deviceName:)` | Redeems a single-use bootstrap token (or pasted preview URL) for an isolated `PreviewSession`, attaching `X-Nuxie-Preview-Session` to every subsequent request. |
| `resetPreviewSession(resetClock:)` | Calls `POST /v1/preview/reset`, advances `state_generation`, wipes the prior preview generation cache, and restarts cleanly inside the preview session. |
| `exitPreviewSession()` | Explicitly exits an active or fail-closed `.ended` preview session, deletes isolated preview credentials and storage, and restores the untouched base channel. |
| `checkPreviewHeartbeat()` | Calls `GET /v1/preview/heartbeat`, dispatching any monotonically newer remote `show_experience` push (`push_seq`) and failing closed on `410 preview_session_ended`. |
| `simulatePreviewPurchase(productId:transactionId:)` | Runs a simulated catalog purchase via `POST /v1/preview/simulate-purchase` inside an active `PreviewSession` without touching StoreKit or `NuxiePurchaseDelegate`. |
| `.nuxiePreviewOverlay()` | SwiftUI view modifier mounting `NuxiePreviewPillView` and the blocking `PreviewSessionEndedOverlay` sheet. |
