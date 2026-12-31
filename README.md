<p align="center">
  <a href="https://nuxie.ai" target="_blank" rel="noopener">
    <img alt="Nuxie" src="https://nuxie.ai/favicon-192.png" width="64" height="64" />
  </a>
</p>

<div align="center">
  <strong>Nuxie Apple SDK</strong>
  <br />
  Bring targeted in‑app Experiences, paywalls, feature gating, and analytics to your iOS or macOS app.
  <br /><br />
  <a href="https://nuxie.ai" target="_blank" rel="noopener">Website</a>
</div>

---

## What is Nuxie?

Nuxie is a platform for running targeted in‑app experiences such as paywalls, upgrade prompts, surveys, and onboarding flows — without shipping new app releases. This SDK connects your iOS or macOS app to Nuxie's Sync Service (`https://sdk.nuxie.ai`) using a single durable SQLite store (`sync.db`) so you can track events, identify users, check & spend metered features in 0ms, verify StoreKit 2 purchases, and present Nux Experiences.

Learn more at https://nuxie.ai

## Features

- **Unified Sync Engine (`sync.db`)**: durable offline-first event queue, identity transitions, long-poll live refresh, and server-authoritative feature facts in one SQLite database.
- **0ms SwiftUI-First Features**: synchronous cold-start hydration on launch 2+, `@NuxieFeature("pro")` per-feature view invalidation, `NuxieFeatureGate`, `#Preview` support via `.nuxiePreviewFeatures(...)`, and 1-RTT atomic `spendFeature(_:amount:operation:)`.
- **StoreKit 2 + Test Store**: durable purchase outbox, `.full` / `.observer` transaction finishing ownership, RevenueCat & Superwall adapters, and Debug-only `NuxieTestStore`.
- **Automatic Lifecycle Events**: `$app_installed`, `$app_updated`, `$app_opened`, and `$app_backgrounded` are captured automatically.
- **Privacy & Redaction**: process-stable keyed digest log redaction enabled by default (`redactSensitiveData = true`).

## Requirements

- iOS 15+
- macOS 12+ for non-rendering SDK behavior
- Swift 5.9+ language support; iOS source builds require Xcode 27.1+ for the UIKit hinge APIs.

On iOS, the SDK talks to the Nuxie runtime through the pure-Swift `Nux` module backed by a versioned XCFramework release from [`nux`](https://github.com/nuxieai/nux). Application and SDK contributors do not build Rust from this repository.

## Installation (Swift Package Manager)

Add the package to your app:

1. Xcode -> File -> Add Package Dependencies...
   - Package URL: `https://github.com/nuxieai/nuxie-ios`
   - Add the `Nuxie` product to your app target

Or via `Package.swift`:

```swift
dependencies: [
  .package(url: "https://github.com/nuxieai/nuxie-ios", from: "1.0.0")
]
```

## Quick Start

Initialize early in your app entry point with your API key from the Nuxie dashboard.

SwiftUI App:

```swift
import SwiftUI
import Nuxie

@main
struct MyApp: App {
  init() {
    let config = NuxieConfiguration(apiKey: "pk_test_...") // pk_live_... in App Store builds
    config.logLevel = .info

    do { try NuxieSDK.shared.setup(with: config) }
    catch { print("Nuxie setup failed: \(error)") }
  }

  var body: some Scene { WindowGroup { ContentView() } }
}
```

Identify a user (login):

```swift
NuxieSDK.shared.identify(
  "user_123",
  userProperties: ["plan": "free"],
  userPropertiesSetOnce: ["signup_at": Date()]
)
```

Trigger an event:

```swift
NuxieSDK.shared.trigger(
  "premium_feature_tapped",
  properties: ["feature": "pro_filters"]
)
```

Check & gate features in SwiftUI (0ms cached reads, zero flash on launch 2+):

```swift
struct ProBadge: View {
  @NuxieFeature("pro") var pro

  var body: some View {
    if pro.isAllowed {
      Label("Pro", systemImage: "star.fill")
    }
  }
}

struct ExportView: View {
  var body: some View {
    NuxieFeatureGate("pro") {
      ExportButton()
    } locked: {
      UpgradeBanner()
    }
  }
}
```

Spend metered credits atomically (1-RTT server authoritative):

```swift
let result = try await NuxieSDK.shared.spendFeature("ai_credits", amount: 1)
if result.spent {
  // Proceed — NuxieSDK.shared.features is already updated to result.balance
}
```

Logout / reset install:

```swift
await NuxieSDK.shared.reset()
```

## API Overview

- `NuxieSDK.shared.setup(with:)`: initialize the SDK and synchronously hydrate cached features from `sync.db`.
- `NuxieSDK.shared.identify(_:userProperties:userPropertiesSetOnce:)`: identify a user and set traits.
- `NuxieSDK.shared.trigger(_:properties:)`: capture an event for delivery and local Nux Experience evaluation.
- `await NuxieSDK.shared.reset()`: reset the install, mint a new install UUID and anonymous ID, and clear cached state.
- `NuxieSDK.shared.features`: observable `@MainActor` `FeatureInfo` snapshot.
- `try await NuxieSDK.shared.hasFeature(_:requiredBalance:refresh:)`: 0ms cached check with automatic refresh when unknown or stale.
- `try await NuxieSDK.shared.spendFeature(_:amount:operation:)`: 1-RTT authoritative metered spend.
- `try await NuxieSDK.shared.refreshFeatures()`: force a `/v1/sync` refresh.
- `await NuxieSDK.shared.restorePurchases()`: restore purchases via native StoreKit 2, active delegate, or Test Store.
- `await NuxieSDK.shared.dismiss()` / `NuxieSDK.shared.navigate(to:)`: control presented Experiences.
- `await NuxieSDK.shared.shutdown()`: tear down services cleanly.

## Configuration Highlights

Create with `NuxieConfiguration(apiKey:)` and optionally set:

- `environment`: `.production` by default (use `.production` for Debug, TestFlight, and App Store builds; the publishable key selects test vs live data).
- `testStoreEnabled`: enables the Debug-only Nuxie Test Store (`pk_test_` keys only).
- `logLevel`, `enableConsoleLogging`, `redactSensitiveData`: logging & redaction controls.
- `purchaseDelegate`, `purchaseHandlingMode` (`.full` or `.observer`), and `passiveStoreSync` (`true` by default): StoreKit checkout, transaction finishing ownership, and optional read-only StoreKit 2 sync during provider coexistence.

### Nuxie Test Store (Debug builds)

```swift
let config = NuxieConfiguration(apiKey: "pk_test_demo")
#if DEBUG
config.testStoreEnabled = true
#endif
try NuxieSDK.shared.setup(with: config)
```

Setup refuses `testStoreEnabled = true` with a `pk_live_` key or in Release builds. The sheet presents explicit Purchased, Pending, Cancelled, and Failed purchase outcomes plus restore outcomes without calling StoreKit or charging an account.

### Purchases (optional)

Native StoreKit 2 checkout works out of the box. Provide a `NuxiePurchaseDelegate` only when RevenueCat, Superwall, Adapty, or your own billing stack owns checkout:

```swift
NuxieRevenueCatPurchaseDelegate().configure(configuration)

// Or:
NuxieSuperwallPurchaseDelegate().configure(configuration)

// Or:
NuxieAdaptyPurchaseDelegate().configure(configuration)

// To disable passive read-only StoreKit 2 observation while another SDK owns billing:
configuration.passiveStoreSync = false
```

Verified StoreKit outcomes from checkout, `Transaction.updates`, and startup recovery enter one transaction committer. It deduplicates by transaction identity, persists evidence in the durable purchase outbox, and submits verified JWS receipts to `POST /v1/purchase` so the same transaction surfacing through several StoreKit paths produces one completion and one sync. External delegate declarations bypass StoreKit evidence and deduplicate only per callback operation.

## Need Help?

- Learn more and get access at https://nuxie.ai

## License

Licensed under the terms in `LICENSE`.
