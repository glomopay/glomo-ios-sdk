# Changelog

All notable changes to the GlomoPay iOS SDK are documented here.
This project follows [Semantic Versioning](https://semver.org/).

Starting with 1.0.0, the public API follows Semantic Versioning. Breaking
public API changes require a new major release.

## Unreleased

### Added

- LRS orders that are completed in the Glomo app now hand off to it: the SDK opens the app and
  reports `stage: checkout_handoff` once through `onCheckoutStageChanged`. Checkout stays open on a
  waiting screen, so `onPaymentSuccess` or `onPaymentFailure` can still follow. A customer who
  closes checkout first produces the usual close callbacks, which do not mean the payment failed:
  wait for the webhook. If the app is not installed, the link can open in the browser instead and
  `checkout_handoff` is still reported. If nothing can open the link, or the page sends no usable
  one, `onSdkError` fires and checkout closes. Other orders are unaffected.

### Changed

- `onCheckoutStageChanged` and `onCheckoutClosed` no longer document a per-business switch for
  checkout progress events. They fire on LRS checkouts.
- The SDK now identifies itself and its version to the checkout page, and tags its own error
  reports with the merchant, so a problem seen on the page or in the SDK can be traced to a
  merchant and an SDK build. No integration change.

### Fixed

- **`onPaymentTerminate` no longer fires twice for one checkout.** When the customer dismissed the
  sheet while the page's own close was still in flight, both paths reported the ending: you were
  told the checkout terminated, then that it closed, then that it terminated again. A merchant
  treating `onPaymentTerminate` as "the checkout ended" - closing a screen, logging an abandonment,
  releasing a lock - ran that handler twice. It now fires at most once, and no termination follows
  the close. Other callbacks still can: a `payment.success` already in flight when the customer
  dismisses delivers `onPaymentSuccess` after `onCheckoutClosed`, because only the close itself is
  blocked. Unchanged from before: calling `close()` from inside a result callback still reports
  `onPaymentTerminate` with `.programmatic`.

## [1.3.0] - 2026-11-27

### Added

- **`onCheckoutStageChanged` on `GlomoPayListener`**, reporting how far a customer got through an
  LRS checkout. It fires each time they reach a new stage - bank selected, details submitted, bank
  authentication, handed off to the bank, awaiting confirmation - and carries the bank, the journey
  type and the step within a stage where there is one. Stages arrive in order and each stage and
  step pair fires at most once, so a drop-off funnel can be built by appending.
- **`onCheckoutClosed` on `GlomoPayListener`**, delivered at most once per checkout with the
  last stage the page reported and why it ended (`user_dismissed`, `user_cancelled`,
  `completed`, `error`, `confirmation_timeout`). This is what lets a customer who abandoned at the
  bank be told apart from one who never chose a bank. When the customer swipes the sheet away, taps
  Close or leaves the SDK's connection-error screen, the SDK reports the close itself - `completed`
  after a successful payment, `error` after a failed one or from the error screen, and
  `user_dismissed` otherwise. A checkout closed by your own code before it reached a payment result
  reports none. On a declined payment `lastStage` is the stage before `failed`, because the page
  reports the failure ahead of that stage and the checkout closes on the failure.
- **Types for the above**: `GlomoCheckoutStageChangedEvent`, `GlomoCheckoutClosedEvent`,
  `GlomoCheckoutResource`, `GlomoCheckoutSegment`, and the `GlomoCheckoutStages` /
  `GlomoCheckoutCloseReasons` constants. The event types are `Sendable`.

Both callbacks need checkout progress events switched on for your business - talk to your Glomo
contact. Until then the checkout behaves exactly as it does today and neither fires. Only v1
payloads are delivered: an empty or differently versioned payload reports nothing.
`onPaymentTerminate` is unchanged; `onCheckoutClosed` adds where the customer stopped rather than
replacing it, and on the close path `onPaymentTerminate` comes first - though a late one can still
land while the sheet dismisses. No progress events arrive after
the close, it is not guaranteed - a checkout closed from your own code before it reached a payment
result reports none - and it is not a payment outcome: after a dismissal the payment can still
complete on the server, so read that from the payment status API or your webhook.

Source-compatible: both have default implementations in a protocol extension, so an existing
listener compiles and behaves unchanged.

Treat `stage`, `step`, `provider`, `method` and `reason` as open strings: new values can appear
without a new payload version, and the SDK forwards them rather than filtering them out. Anything
the contract adds later is reachable through `rawPayload`.

## [1.2.0] - 2026-11-12

### Changed

- **Payment and page-lifecycle bridge messages are now accepted only from Glomo checkout pages,
  and only from a page's main frame.** The bank and 3-D Secure pages shown in the redirect overlay
  can no longer report a payment result or put a checkout on the error screen. Bank-driven
  navigation is unaffected: a bank page closing the overlay after a 3-D Secure challenge works
  exactly as before. No integration change is required, and the callbacks your app receives from a
  normal payment are unchanged.
- **The main checkout WebView is now restricted to Glomo origins.** It only ever loaded Glomo
  pages; that is now enforced rather than assumed, and a top-level navigation anywhere else is
  blocked and reported. Subframe loads - card entry, 3-D Secure, server-to-server - are
  unaffected, and the bank redirect overlay is deliberately not restricted by host, since the
  bank decides where it goes next.
- The injected `message` relay now forwards only same-document messages. A third-party frame
  embedded in a Glomo page can no longer have a payment event relayed on its behalf.
- The trusted-origin rule matches Glomo domains by suffix rather than by an exact host list, so a
  checkout host that moves or redirects between `glomopay.com` and `glomo.one` keeps working in an
  SDK version that shipped before the move. Configured origins that are not on a Glomo domain - the
  education carousel and your own `server` - are trusted exactly as before.
- The allow-list is derived from the base URLs this SDK navigates to, including a custom
  `GlomoPayConfig.server`, so a self-hosted checkout is covered without extra setup.
- Three visible changes on upgrade from 1.1.0. All are the intended end state, and the account setting cannot roll them back - only a downgrade can:
  - Dark mode **off** for your account: a host app on `.dark`, or on `.auto` with the device in dark, used to show a dark screen in front of a checkout that then rendered light. It is light throughout now.
  - Dark mode **off** for your account: the loading screen followed the device, so a `.light` host app on a dark device showed a dark loading screen before a light checkout. It is light now.
  - Dark mode **on** for your account: the loading screen is light until the order loads and then dark, where it used to be dark from the first frame. The gap is one order request, and it closes before the page paints.
- The dark loading screen uses the checkout page's own background colour rather than black, so there is no seam at the edges while the page settles.
- Checkouts opened with an explicit `orderType`, and subscription checkouts, stay light throughout: those paths do not load the order, so the account setting is not available to them.

### Fixed

- The checkout no longer paints a colour scheme the page will not render. What the SDK draws before the page's first paint - the loading screen, the checkout WebView and the LRS education carousel - now follows both the scheme your app asked for and whether dark mode is switched on for your Glomo account. What is sent to the page is unchanged: `appColorScheme` still reaches it in full and the page still decides.
- A WebView told `light` no longer reports `dark` to the page's own `prefers-color-scheme` media query, which could render part of the checkout in the wrong scheme.

## [1.1.0] - 2026-10-29

### Added

- `GlomoPayConfig.appColorScheme` (`.auto` | `.light` | `.dark`, default `.auto`) provides the Glomo checkout page the preferred colour scheme. It requests rather than forces: the page decides (based on backend configuration), against your merchant dashboard settings.
  - `.auto` follows the checkout's own trait collection, so an app that sets `overrideUserInterfaceStyle` gets what it set. The parameter is defaulted and goes last, so existing `GlomoPayConfig` call sites compile unchanged.
- `GlomoPayCheckoutHandle.setAppColorScheme(_:)` changes the scheme of a checkout that is already presented. The page is told through the bridge rather than reloaded, so a payment in flight survives the change. A host appearance change reaches an open checkout on its own while the scheme is `.auto`.
- `GlomoColorScheme` enum.

### Changed

- Improved SDK diagnostics and observability revamp to better assist merchants.
- The checkout and carousel WebViews now have their `overrideUserInterfaceStyle` pinned to the
  scheme the checkout resolved. `WKWebView` reports `prefers-color-scheme` from its trait
  collection, which inherits the host app, so without this a page told `dark` would still match
  `prefers-color-scheme: light` in its own CSS whenever the host app was light. The bank and 3DS
  WebView is unchanged: it is sent no scheme and its appearance is not pinned. Nothing to
  configure.

## [1.0.0] - 2026-10-01

- Minimum supported iOS is now 16.0 and distribution is Swift Package Manager only. CocoaPods
  metadata and CI are removed.
- `GlomoPayListener.onUserJourneyCompleted(_:)` is a new **required** callback with no
  protocol-extension default, so every integration must add it. Required on purpose, and
  deliberately breaking the pattern the extension's other default sets: the SDK cannot tell which
  merchants have bank transfers enabled - the order decides that, server side - so a default body
  would let a host upgrade, keep compiling, and silently stop hearing about a journey it used to be
  told about.
- `payment.bank_transfer_submitted` no longer reaches `onPaymentSuccess`. Hosts that fulfil orders
  from `onPaymentSuccess` were being told a payment had completed when no money had moved.
- `GlomoPayListener.onEvent` is removed, `GlomoPayConfig.devMode` is replaced by a build-time flag,
  `autoCloseOnConnectionError` moved onto `GlomoPayConfig`, `startCheckout` now returns a handle,
  and `CheckoutStatus`, `TerminationSource.backButton`, `GlomoPayResult` and
  `GlomoPaySDK.checkoutURL` are gone from the public surface.

### Pre-release fixes

- `Package.swift` no longer reads `GLOMO_INTERNAL_BUILD` from the build environment. SwiftPM
  evaluates the manifest with the builder's environment, so any build, a merchant's included,
  could set the variable and relax the jailbreak/debugger block on live keys; the comment
  claiming otherwise was wrong. The published manifest now reads no environment and defines no
  compilation conditions, and a test fails if it does either. Internal builds pass
  `-Xswiftc -DGLOMO_INTERNAL_BUILD` (or `OTHER_SWIFT_FLAGS`) explicitly; see CONTRIBUTING.md. The
  flag is not a security boundary - whoever compiles source-distributed code can define any
  condition - and is reported as `dev_mode` on every Mixpanel and Sentry event.
- Analytics string values are now redacted like every other value. The `String` branch of the
  sanitiser only truncated, so an email, a 6+ digit number, a PAN or a passport/voter ID inside a
  free-text property (`error_message`, `failure_reason`, ...) reached Mixpanel, contrary to
  `docs/integration.md`. Identifier fields (`order_id`, `public_key`, `session_id`, ...), values
  that are wholly a UUID, and device/host-app metadata (`$app_version_string`,
  `$app_build_number`, `payment_id`, ...) keep their previous treatment, so the order_id join and
  host-app version segmentation are unchanged.
- The LRS education carousel now reads the hosted page's actual contract,
  `{ type: 'lrs.has_education_steps', value: true }`, which the page sends only when it has
  content. The SDK was reading `{ event, hasContent }`, which the page never sends, so the
  carousel never appeared on signal. It is now shown only on that message; `value: false`, other
  shapes and silence leave it hidden, matching React Native. The DOM-polling fallback that guessed
  from rendered text is removed, and `Education Steps Shown` fires on the signal.

### Flutter v2 parity

- `onPaymentFailure` is delivered on the checkout's failure event instead of requiring a signature
  that a failure payload has never carried. The callback previously could not fire for a
  backend-confirmed decline in any build, and the host received an `onSdkError` describing the SDK's
  own guard instead. A payload with no `orderId` is still delivered and captured as
  `thin_payment_failure_payload`.
- Added `GlomoPayUserJourneyPayload` and `GlomoPayUserJourneyType`, and routed
  `payment.bank_transfer_submitted` to `onUserJourneyCompleted`. Journey fields are read coercively
  in both camelCase and snake_case, extending the style `GlomoPayPayload(json:)` already used - a
  cast would throw inside the delivery path after the one-result latch is spent, losing the transfer
  entirely. A payload with no `orderId` is rejected but captured as `thin_bank_transfer_payload`
  rather than surfacing as a generic SDK error.
- The journey type ships with one member. Pay-via-bank is sunset on iOS: the
  `glomoCheckoutJourneyTerminate` case and the `Pay Via Bank Completed` event are removed, because
  an event that fires with no callback, payload type or enum member behind it made dashboards show a
  live-looking signal for a journey no merchant is told about. If the page still emits it, it now
  falls through as `Unsupported Functionality Used`, which is the correct outcome - worth confirming
  with the web team rather than assuming.
- Removed the duplicate `dependencies.failed_to_load` handler that tracked the same failure twice
  for one message, and with the `onEvent` removal the SDK-invented `checkout.dependencies_failed`
  alias is gone too. The page's failure keeps the page's own name. No dialog is drawn over the
  page's own error screen and no console output is interpreted; both were already correct.
- The page's `accept` types are reported but no longer retained. With no document picker to filter,
  the stored value had no reader - and it was read a run loop turn before it was written, so the
  first upload of a session filtered on nothing. That race is gone with the property rather than
  fixed.

### Blocking parity fixes

- Order-fetch failure now terminates the checkout and reports the cause instead of resolving to
  "standard" and opening the standard checkout, which routed LRS orders to the wrong host. The
  test that asserted the fallback was removed.
- `GlomoPayAPIError` cases now travel to the caller instead of being flattened into `.network`:
  a timeout and a transport failure report through `onConnectionError`, a non-2xx status and an
  unparseable response through `onSdkError`. No case carries the response body any more - it
  reached analytics and Sentry as `localizedDescription`, unredacted.
- Added the LRS education carousel: a hosted third WebView above the bank page with Flutter's
  5% bar / 15% strip proportions, a fixed 48pt bar when hidden, the page's
  `{ event, hasContent }` contract, and a 3-second DOM-poll fallback. The router's availability
  read was matching a `value` field the page never sends.
- Back in the bank overlay now always closes the overlay instead of walking the bank page's
  history, which made the exit unreachable once a redirect chain left history behind. Edge-swipe
  history gestures are disabled on both WebViews.
- Added the `window.opener` stub to the flow injection, so bank pages that report results through
  `opener.postMessage` are heard instead of completing at the bank silently.
- The bank flow WebView now allows only `http`, `https`, `about`, `blob` and `data` navigations
  and reports blocked attempts as `Non HTTP Navigation Attempted`. The main WebView is
  deliberately unfiltered: it only loads GlomoPay's own checkout document.
- Added `Validator.isValidUrl` and gated the bridge's `window.open` on it. `URL(string:)` is a
  parse, not a check, so `javascript:`, `data:` and `file:` URLs from the page became navigations.
  A rejected URL is captured rather than dropped silently.
- `NSURLErrorCancelled` is no longer reported as a connection error. WebKit delivers it routinely
  - superseded provisional navigations, client-side redirects, `stopLoading()` - and with
    auto-close on it terminated live checkouts for a non-event. `closeFlow()` now clears the
    navigation delegate before `stopLoading()`.
- `shouldAutoClose` is decided from the mapped error type instead of the sign of the error code.
  Every `NSURLErrorDomain` code is negative and every `WKErrorDomain` code is positive, so the
  old rule closed on all unmapped iOS errors and exempted genuine WebKit failures.

### Merchant readiness

- Added the checkout-open funnel with the five shared wire names, a `Checkout Open Timeout` event
  carrying `last_step` and a required `reason`, a companion `Checkout Opened After Timeout`, and a
  15-second advisory render timeout. There was previously no timeout of any kind behind
  "Loading checkout...", so a page that never rendered left the user on a spinner with no error,
  no retry and no callback. The outer watchdog is derived from the order-API timeout plus the
  render budget plus a margin, never hard-coded.
- Added `bridge.ready` to the injection and the router, which is both the final funnel step and
  what stands the timeouts down.
- `autoCloseOnConnectionError` moved to `GlomoPayConfig`. It was a property on the checkout view
  controller, which `startCheckout` constructs internally and never exposes, so no merchant
  integrating from the README could reach it.
- Replaced merchant-settable `devMode` with the compile-time `GLOMO_INTERNAL_BUILD` condition,
  which internal builds pass on the command line and the published package never defines.
  `devMode: true`
  with a live key used to skip the jailbreak and debugger block entirely, and the sample app
  shipped it enabled by default.
  `GlomoPayLogger.devMode` was a public `static var` any merchant could set process-wide while the
  controller also assigned it from the config; it is now internal and compile-time only. Analytics
  still reports `dev_mode`, and telemetry is still gated on token/DSN presence alone.
- The checkout's WebViews now share one `nonPersistent()` website data store instead of the
  app-wide `.default()` one, which was never cleared: checkout cookies, localStorage and cache
  persisted into the merchant application's own WebViews and into the next checkout. Nothing clears
  app-wide website data, which would destroy a 3DS session mid-redirect.
- `startCheckout` returns a `GlomoPayCheckoutHandle` with `close()`, so a host can dismiss an
  in-flight checkout. `TerminationSource.programmatic` is no longer dead.
- Every host callback now goes through one delivery point, on the main queue, that reports a
  released listener as `Listener Unavailable` in analytics and Sentry. The listener is weak, which
  previously meant a host passing an object it did not otherwise retain got no callbacks, no error
  and no signal at all. The retention contract is documented at the `startCheckout` call site and
  in the README.
- Moved every user-facing string into a `GlomoPayLocalizable` table a host can override, and gave
  the bank-flow error path a real surface with retry and cancel. It previously reached into the
  loading view's subviews by type to find a label and wrote an untranslated `NSError` description
  into it, with no controls. The main error panel gained a Cancel button.
- Added an iOS-simulator `xcodebuild test` job. `swift test` builds for macOS, where
  `canImport(UIKit)` is false, so the checkout controller - every WebView behaviour in the SDK - was
  compiled out of the test binary and never executed. Added 20 tests that run it: bridge message in
  and host callback out (success, signature-less failure, bank-transfer journey), the flow overlay
  open / back / page-close cycle, a rejected `window.open` URL never opening an overlay, the
  cancelled-navigation and real-load-failure paths, an unmapped WebKit failure showing retry instead
  of closing, and order-fetch timeout and status failures terminating without navigating. The
  controller's event router is internal rather than private so those tests exercise the real path
  instead of a parallel fake.

### Removed

- The Sentry SDK dependency (`sentry-cocoa`, previously pinned `exact: 9.19.1` in `Package.swift`
  and `Sentry/Core = 9.19.1` in the podspec). SwiftPM resolves one version per package for the
  whole app, so any merchant on a different Sentry version could not install this SDK at all.
  SDK error reporting now sends Sentry envelopes over `URLSession` with the same message, tags,
  extras, breadcrumbs, allowlist and sanitisation. No public API change. The Sentry dependency
  is gone; the macOS 12 floor, raised on this release line to match Sentry 9.29+, stays, since
  macOS only hosts `swift test`. Sentry issue grouping may change for new events, which no longer carry a raw
  capture-site stack trace (unsymbolicated without the merchant's dSYMs) or an offline retry
  spool. Events now identify as `glomo-ios-sdk/<SDK version>` (`sdk.name`, `sentry_client`,
  `User-Agent`) instead of `sentry.cocoa/9.19.1`, matching Android's `glomo-android-sdk`, so
  Sentry-side filters, alerts and dashboards matching `sdk.name:sentry.cocoa` must be updated.
  `release` is now `glomo-ios-sdk@<SDK version>` and `environment` is `glomo-ios-sdk`, matching
  Android, and `dist` is no longer sent: Sentry releases are now per SDK version instead of per
  host app version (previously the host's `bundleId@version+build`, with `environment`
  `production`). The host bundle id is no longer sent anywhere; the host app's version and build
  are only in `contexts.app`.
  `contexts` is reduced to `os` (name, version, build), `device` (hardware model, family,
  simulator) and `app` (host version and build); sentry-cocoa's battery, memory, orientation,
  thermal, locale, timezone and view-controller-name fields are no longer sent. The SDK sends no
  IP and no user object, and sets `infer_ip: never`; Sentry derives approximate location
  (country, region, city) at ingest and does not store the device IP. The privacy manifest's coarse-location entry now also lists
  the app-functionality purpose. Events are tagged `order_id` with the checkout's order (or
  subscription) id, the join key to backend logs. Discarded events (rate limited, over the
  in-flight bound, 5xx or transport failure) are counted and reported on the next event that
  goes out as `extra.dropped_since_last_send`. The HTTP body is gzip-compressed, as
  sentry-cocoa's was.
- `CheckoutStatus`, which was declared, referenced nowhere, and carried the member set that
  reported a submitted bank transfer as `paymentSuccessful`.
- `TerminationSource.backButton`, which has no meaning on iOS: the escapes are the navigation bar's
  Close button and interactive sheet dismissal, both reported as `userDismiss`.
- `GlomoPayListener.onEvent` and its protocol-extension default, along with roughly 30 emit sites.
  It is not part of the integration contract. Everything with diagnostic value moved to analytics,
  which is sanitised and does not depend on a host implementing anything; the only signals that had
  no analytics counterpart were `navigation.committed` and `flow.page_committed`, which the open
  funnel now covers. Page events the SDK does not route are tracked as
  `Unsupported Functionality Used` rather than forwarded.
- `GlomoPaySDK.checkoutURL(for:orderType:)` is now internal - it had no call sites outside tests.
- The `runOpenPanelWith` document picker. WebKit's own sheet offers Camera, Photo Library and
  Files on every supported OS; the SDK's picker removed those options on iOS 18.4+. See the
  file-upload section in the README for the recorded decision and its cost.
- `FileAcceptTypeResolver` and the `File Picker Error` event, which existed only for that picker.
  The abandoned-completion-handler risk goes with them: WebKit's contract is that the open-panel
  handler is called exactly once, and the SDK stored it and relied on document-picker delegate
  callbacks to discharge it - nothing did if the checkout was dismissed while the picker was up.
  With no delegate implementation there is no handler to hold.

## [0.0.1] - 2026-08-01

### Added

- Initial native Swift SDK package for iOS 15 and later.
- CocoaPods specification with `glomo-ios-sdk` version `0.0.1`.
- Swift Package Manager support through `Package.swift`.
- Typed checkout configuration, payload, result, error, and listener contracts.
- Native modal `WKWebView` checkout flow with loading, retry, navigation, and cancellation handling.
- Standard and LRS checkout support with automatic order-based checkout detection.
- JavaScript bridge and Flutter-compatible payment event routing.
- Device compliance checks, local logging, and XCTest coverage.
- Direct Mixpanel REST analytics implementing the shared native SDK event contract.
- Isolated Sentry reporting for explicitly captured SDK and analytics failures.
- Analytics PII filtering, bank redirect URL origin sanitization, and privacy manifest.
- One-time iOS device performance snapshot on `SDK Initialized` for checkout reliability diagnostics.

### Changed

- Renamed the CocoaPods pod and Swift Package product to `glomo-ios-sdk` while
  preserving the `GlomoPaySDK` Swift module and public API.
- Updated distribution metadata and documentation for the new repository name.
- Analytics failures are fire-and-forget and cannot interrupt the checkout journey.
- Mixpanel and Sentry client configuration is bundled by the SDK, so merchants do not add
  telemetry values to their application `Info.plist`.
- Battery monitoring now starts before the initialization snapshot, preserves host-app state,
  and reports unavailable process-memory readings as null.
- The initialization snapshot now includes a bounded one-shot network-path reading, with null
  Wi-Fi and cellular values retained for unsatisfied paths or timeouts.
- Subscription analytics now use the subscription ID for Mixpanel `order_id` and `distinct_id`.
- Analytics delivery payloads and transport/error-reporting boundaries are now concurrency-safe
  with `Sendable` types.
