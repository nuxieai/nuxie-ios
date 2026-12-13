# Configuration lifecycle

`NuxieConfiguration` is a setup builder. `NuxieSDK.setup(with:)` snapshots its
values, so mutating the builder after setup does not partially reconfigure a
running SDK.

## Setup-only values

These values are fixed until `shutdown()` followed by a new `setup(with:)`:

- API key and environment (`.production` or `.development`)
- logging and redaction policy
- Test Store enablement (`testStoreEnabled`, `pk_test_` keys in Debug builds only)
- Nux Experience enablement (`experiencesEnabled`, default `true`; set to `false` to opt out of experience presentation and downloads)

Application lifecycle events (`$app_installed`, `$app_updated`, `$app_opened`,
`$app_backgrounded`) are captured automatically on launch and foreground/background
transitions.

## Runtime controls

The supported live settings have explicit propagation semantics:

- `try NuxieSDK.shared.setPurchaseDelegate(...)` changes the delegate used by
  subsequent purchase and restore calls.
- `try NuxieSDK.shared.setPurchaseHandlingMode(...)` changes whether subsequent
  observed StoreKit transactions are finished by Nuxie (`.full`) or left to the
  host app / external billing SDK (`.observer`).

The purchase delegate and purchase handling mode supplied on the configuration
builder become the initial runtime values. Later mutation of the builder is
intentionally ignored.
