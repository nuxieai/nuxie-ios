# Running a Nux Experience against a local stack

The runtime host app has a mode for a manual run of a Nux Experience on the
iOS Simulator against a local Nuxie stack: `--nuxie-nux-ingest`. It sets the
SDK up the way an app does, with a Nux Experience runner (`PrimerHost`), the
local ingest as its endpoint, the App's test key and a real URLSession, and
then only drives it: it says who the person is and sends the Experience's
start event when you tap. Purchases go to StoreKit's test environment through
`Tests/NuxieStoreKitTests/Fixtures/Stillwater.storekit`, which holds
Stillwater's three subscriptions. Nothing here is deployed, and no key is in
the repository: the key comes in at launch.

The mode exists only while the machine's tests-only library is staged, like
the host app's other machine screens.

## What you need

1. The runtime and the machine's tests-only library staged in this checkout:

   ```sh
   make fetch-runtime-xcframework
   make stage-machine-xcframework PRIMER_MACHINE_XCFRAMEWORK=/absolute/path/to/tests-only/PrimerMachine.xcframework
   ```

   The tests-only library is the parent repository's build with
   `--purpose tests-only` (see [Bazel builds](bazel-builds.md)). Sessions
   opened from a server's plan and views run as they do with the product
   library: its stand-in world only applies to sessions compiled from source.
2. The project with the machine, the `NuxiePrimerProbe` scheme and its UI test
   `NuxiePrimerProbeUITests`:

   ```sh
   make generate
   ```

   `make generate` includes `project-machine.yml` only while that library is
   staged; it says "Generating Xcode project..." the first time after you
   stage one.
3. A local stack serving the ingest, with the Experience published in an App
   whose catalog holds `stillwater.pro.yearly`, `stillwater.pro.monthly` and
   `stillwater.pro.yearly.offer` and the `pro` Feature, and that App's
   `pk_test_` key. The ingest's address is `http://localhost:<port>` (or
   `127.0.0.1`), with ingest's own port as `pnpm run dev:print` prints it:
   the Simulator reaches the Mac's loopback. Not `[::1]`, which a Simulator
   did not reach, and not the stack's public port: its router does not
   route ingest. Use a new person for each publish: a person who already
   has a record stays on the version it began on.

## The settings

Each is a launch argument or, when the argument is absent, an environment
variable.

| Argument | Environment | |
|---|---|---|
| `--nuxie-nux-ingest <url>` | `NUXIE_NUX_INGEST` | the ingest, `http://localhost:<ingest port>` (required) |
| `--nuxie-nux-api-key <key>` | `NUXIE_NUX_API_KEY` | the App's `pk_test_` key (required) |
| `--nuxie-nux-person <id>` | `NUXIE_NUX_PERSON` | identify as this distinct id at launch |
| `--nuxie-nux-event <name>` | `NUXIE_NUX_EVENT` | the start event (default `onboarding_completed`, Stillwater's) |
| `--nuxie-nux-products <ids>` | `NUXIE_NUX_PRODUCTS` | App Store ids to load (default Stillwater's three) |

`--nuxie-nux-ingest` must be present as an argument to choose the mode; its
value may come from the environment instead.

## From Xcode

1. Open `NuxieSDK.xcodeproj` and choose the `NuxiePrimerProbe` scheme and an
   iOS Simulator.
2. Product > Scheme > Edit Scheme > Run > Arguments: fill
   `NUXIE_NUX_INGEST` and `NUXIE_NUX_API_KEY`, and `NUXIE_NUX_PERSON` if you
   want a person at launch. To run in another time zone, add `TZ` (below).
   The scheme is generated, so `make generate` resets these after a change
   to the project.
3. Product > Run. The scheme runs the app with
   `Stillwater.storekit` as its StoreKit configuration and without the
   debugger attached.

Debug > StoreKit > Manage Transactions shows and deletes the test
environment's transactions.

## From the command line

Xcode hands the scheme's StoreKit configuration only to an app it runs
itself: an app launched with `simctl`, or by a UI test, sees no products. So
the command line goes through the scheme's UI test, `NuxiePrimerProbeUITests`,
which makes a StoreKit test session from `Stillwater.storekit` before it
launches the app. The configuration is then the app's on that Simulator (its
bundle ID's) and stays so after the test ends: a later `simctl launch` of the
app sees the products too.

On a Simulator where no StoreKit test session was made before, the first
session does not reach the app: StoreKit finds none of the products. The
test then makes a new session and launches the app again. In each run so far
that found them at once (it prints `NUX-PROBE products answered at attempt
2`).

The test hands the app these variables from its own environment:
`NUXIE_NUX_INGEST`, `NUXIE_NUX_API_KEY`, `NUXIE_NUX_PERSON`,
`NUXIE_NUX_EVENT`, `NUXIE_NUX_PRODUCTS` and `TZ`. `xcodebuild` gives the
test a variable set as `TEST_RUNNER_<name>`.

1. A new Simulator of your own:

   ```sh
   udid=$(xcrun simctl create nux-run "iPhone 17 Pro" com.apple.CoreSimulator.SimRuntime.iOS-27-0)
   xcrun simctl boot "$udid"
   ```

   This route was checked on an iPhone 17 Pro with the iOS 27.0 runtime,
   built with Xcode 27.1. The iPhone 17 device types do not pair with the
   iOS 27.1 runtime; take 27.0 or 26.5, or a device type that
   `xcrun simctl list devicetypes` offers for 27.1.

2. Check the products load (and the time zone, when `TZ` is given), then
   that a purchase returns. Neither needs the stack:

   ```sh
   TEST_RUNNER_TZ=Asia/Kolkata xcodebuild test -project NuxieSDK.xcodeproj -scheme NuxiePrimerProbe \
     -destination "platform=iOS Simulator,id=$udid" \
     -only-testing:NuxiePrimerProbeUITests/NuxiePrimerProbeUITests/testStillwaterProductsLoad \
     -only-testing:NuxiePrimerProbeUITests/NuxiePrimerProbeUITests/testPurchaseSheetReturns
   ```

   The test prints the products and the clock on lines that start with
   `NUX-PROBE`. The purchase test taps the sheet's Subscribe, then OK on the
   confirmation, and clears the transaction after.

3. The run: the app against the stack, held open for as many minutes as
   `NUXIE_NUX_RUN_MINUTES` says. While it runs, the test taps through each
   purchase sheet that shows (Subscribe, then OK), so a Nux paywall's
   purchase completes. Drive the screen yourself (the Simulator window, or
   taps from a tool):

   ```sh
   TEST_RUNNER_NUXIE_NUX_INGEST=http://localhost:<ingest port> \
   TEST_RUNNER_NUXIE_NUX_API_KEY=<pk_test_ key> \
   TEST_RUNNER_NUXIE_NUX_PERSON=probe-$(uuidgen | cut -c1-8 | tr A-Z a-z) \
   TEST_RUNNER_TZ=<zone> \
   TEST_RUNNER_NUXIE_NUX_RUN_MINUTES=30 \
   xcodebuild test -project NuxieSDK.xcodeproj -scheme NuxiePrimerProbe \
     -destination "platform=iOS Simulator,id=$udid" \
     -only-testing:NuxiePrimerProbeUITests/NuxiePrimerProbeUITests/testManualRun
   ```

   Without `NUXIE_NUX_RUN_MINUTES` the run is skipped.

4. Close the app and open it again, as a person does, while the run holds
   (or after it, since the configuration stays). An app opened with `simctl`
   takes its settings as `SIMCTL_CHILD_<name>`, and needs the same `TZ`:

   ```sh
   xcrun simctl terminate "$udid" com.nuxie.sdk.experience-runtime-host
   SIMCTL_CHILD_NUXIE_NUX_INGEST=http://localhost:<ingest port> \
   SIMCTL_CHILD_NUXIE_NUX_API_KEY=<pk_test_ key> \
   SIMCTL_CHILD_TZ=<zone> \
   xcrun simctl launch "$udid" com.nuxie.sdk.experience-runtime-host --nuxie-nux-ingest
   ```

   The person is already the SDK's (it keeps its files), so the relaunch
   does not name one.

5. Or let the test drive Stillwater's evening offer with nobody's hands:
   `testScriptedEveningOffer` taps **Send onboarding_completed**, waits for
   the paywall and taps **Not now**, closes the app, waits until 18:00 has
   passed in `TZ`, opens the app again, waits for the offer and taps
   **Claim the offer**, completes the purchase sheet, checks the done
   screen, taps **Start listening**, and waits for the probe's log to show
   `POST /purchase 200`: the server took the purchase. Each step checks the
   screen before the next and fails with the probe's log and what was on
   screen; each step's screenshot is in the result bundle. Give it a new
   person and a zone where 18:00 comes within three hours:

   ```sh
   TEST_RUNNER_NUXIE_NUX_INGEST=http://localhost:<ingest port> \
   TEST_RUNNER_NUXIE_NUX_API_KEY=<pk_test_ key> \
   TEST_RUNNER_NUXIE_NUX_PERSON=probe-$(uuidgen | cut -c1-8 | tr A-Z a-z) \
   TEST_RUNNER_TZ=<zone> \
   xcodebuild test -project NuxieSDK.xcodeproj -scheme NuxiePrimerProbe \
     -destination "platform=iOS Simulator,id=$udid" \
     -only-testing:NuxiePrimerProbeUITests/NuxiePrimerProbeUITests/testScriptedEveningOffer
   ```

   `testScriptedPurchase` checks the purchase alone, in about a minute: it
   taps **Send onboarding_completed**, waits for the paywall and taps
   **Continue**, completes the purchase sheet, checks the done screen, taps
   **Start listening**, and waits for `POST /purchase 200`. It needs a new
   person whose plan is free and no `TZ`; run it with the same variables and
   `-only-testing:NuxiePrimerProbeUITests/NuxiePrimerProbeUITests/testScriptedPurchase`.
   The server takes the purchase only when the App's published test catalog
   has an App Store connection for the host app's bundle ID
   (`com.nuxie.sdk.experience-runtime-host`) that owns purchase state.
   Give each purchase run its own App as well: a new Simulator's StoreKit
   test session numbers its transactions from the start again, so a second
   person buying in the same App repeats the first one's transaction ID, and
   the server answers `409 app_store_purchase_conflict`.

6. Delete the Simulator when you are done: `xcrun simctl delete "$udid"`.

## Making 18:00 come soon

Stillwater's evening offer waits for the next 18:00 on the phone's clock.
The SDK reads the phone's time zone from `TimeZone.current` and hands the
machine that clock; the moment it works out is an absolute time, so the
server's alarm fires at the same instant. To make 18:00 come in a few
minutes, run the app in a time zone where it is just before 18:00. This
prints the zones where it is latest before 18:00 now:

```sh
for zone in $(cd /usr/share/zoneinfo && find Africa America Asia Atlantic Australia Europe Indian Pacific -type f); do
  echo "$(TZ=$zone date +%H:%M) $zone"
done | sort | awk '$1 < "18:00"' | tail -3
```

Give that zone to the app as `TZ`: `TEST_RUNNER_TZ` for the UI test,
`SIMCTL_CHILD_TZ` for `simctl launch`, or `TZ` in the scheme's environment in
Xcode. `TimeZone.current` honors it: in a Simulator app launched with
`TZ=Asia/Kolkata`, `TimeZone.current`, `TimeZone.autoupdatingCurrent` and
`NSTimeZone.system` all read `Asia/Kolkata`, and without it they read the
Simulator's own zone. The clock line on the screen shows the zone the app
read, and the `TZ` it was given.

Only the app's process moves. The Simulator, the stack and the server keep
their own clocks, and they need not change: the moment the machine works out
is an absolute time. Launch every opening of the app with the same `TZ`, or
the phone seems to have crossed zones between them.

## What the screen shows

- The ingest and the first characters of the key.
- The time zone as the app reads it, the `TZ` it was launched with, and the
  local time, every second.
- The person (the SDK's distinct id). **Identify** sets the one typed;
  **New person** makes a fresh `probe-…` id and identifies as it.
- **Send onboarding_completed** sends the start event through the SDK, as an
  app does. An event sent before the Experience's plan and views are on the
  device starts nothing, so wait for its files in the log first.
- **Load products** and the products as StoreKit answers them, with no SDK in
  between: name, price, period, group and any introductory offer.
- **StoreKit sheet: buy stillwater.pro.yearly** buys the first product
  straight through StoreKit, to show the purchase sheet against the
  configuration. It is not the SDK's checkout. The person then owns it in the
  test environment, and Stillwater shows its "already yours" screen to
  anyone on that Simulator until the transaction is deleted.
- The log: each request the SDK made with its method, host and path and
  status (and the start of the body when it is not a success), and for
  `/nux` the kind its body names: `ask_if_current` (asked), `report`
  (reported), `take_copy` (took a copy) or `ask_about_call`. A request's body
  is never shown; it carries the key. The same lines go to the unified log:

  ```sh
  xcrun simctl spawn <udid> log stream --level info \
    --predicate 'subsystem == "com.nuxie.sdk.experience-runtime-host" AND category == "nux-probe"'
  ```

The SDK keeps its files where an app keeps them, so a record and its disk
outlive a kill and a relaunch. Delete the app, or use a new Simulator, to
start clean.

## What the mode does not do

It only configures the SDK and drives it. Asking the server, reporting, and
taking a copy are the SDK's own work; until the SDK does them, the log shows
only the profile and the files. A purchase from a Nux paywall goes through the
SDK's checkout, not the probe: the checkout uses the purchase context the
published Experience carries, and the probe adds nothing to it. The probe's
own **StoreKit sheet** button is only there to show the sheet and the
configuration.
