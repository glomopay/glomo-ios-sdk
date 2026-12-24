# Glomo iOS SDK

Native Swift implementation of the GlomoPay checkout SDK. The public contract is intentionally aligned with the Flutter and Kotlin SDKs.

Current release: `1.3.0`

## Installation with Swift Package Manager

Add the Git repository URL in Xcode and select the `v1.3.0` release tag:

```text
https://github.com/glomopay/glomo-ios-sdk.git
```

The package product is named `glomo-ios-sdk`. The Swift module remains
`GlomoPaySDK`, so merchant applications continue to use `import GlomoPaySDK`.
The SDK is distributed through Swift Package Manager only and supports iOS 16.0
and later.

## SDK capabilities

- Swift Package Manager library targeting iOS 16+
- Flutter-compatible configuration, identifiers, modes, URL generation, payloads, results, and validation
- `URLSession` order API client with Bearer authentication and JSON parsing
- Injectable HTTP client for deterministic API tests without live network calls
- Native `WKWebView` checkout controller with modal presentation, loading state, retry, and navigation/error handling
- Dedicated `Bridge` layer for WKScriptMessageHandler, injection scripts, and Flutter/Kotlin-compatible event routing
- Isolated `Security` layer for jailbreak/debugger checks with Flutter/Kotlin strict-mode policy
- Internal-only developer logging, gated on an SDK build-time flag with no merchant-facing switch
- Direct Mixpanel REST analytics with the shared native event contract, PII filtering, and bank URL sanitization
- Isolated Sentry error reporting for SDK/analytics failures over plain `URLSession`, with no Sentry SDK dependency
- Bundled privacy manifest covering analytics and SDK diagnostics
- Document-start JavaScript bridge for checkout, bank overlays, carousel availability, and payment events
- XCTest coverage for validation, URL generation, API errors, payloads, bridge events, security policy, and iOS WebView safeguards

## Checkout flow

1. `GlomoPaySDK.startCheckout` validates the configuration.
2. A native page-sheet modal presents `GlomoPayCheckoutViewController`.
3. The checkout document loads in `WKWebView` with browser-like iOS headers.
4. HTTP/WebView errors expose retry and cancellation behavior; iOS `-1017` receives one controlled document retry.
5. JavaScript events are routed through `WKScriptMessageHandler` and normalized by the bridge event router.
6. Standard and LRS checkout URLs use the same Flutter/Kotlin query contract.

### Order type detection

The order type is resolved from a successful order fetch, or the checkout does not open. A
failed fetch is reported by cause - a timeout or transport failure through `onConnectionError`,
a non-2xx status or an unparseable response through `onSdkError` - and the session ends. The SDK
does not fall back to standard checkout, because guessing would route LRS traffic to the wrong
checkout host. Any fallback is a product decision, not a catch block.

### Bank flow overlay

Back in the overlay always closes the overlay and returns the user to checkout. It does not walk
the bank page's own history: redirect chains leave history that never drains, so history-walking
makes the exit unreachable. Edge-swipe history gestures are disabled on both WebViews for the
same reason.

The overlay allows `http`, `https`, `about`, `blob` and `data` navigations and blocks everything
else. WKWebView never hands an unknown scheme to the system, so a `upi://` or `intent://`
navigation would otherwise fail silently and leave the user on a bank page that appears to have
done nothing. Blocked attempts are reported as `Non HTTP Navigation Attempted`. Whether iOS
should open such URLs through `UIApplication` is a separate product decision.

### LRS education carousel

For LRS orders the overlay shows a 5% back bar and a 15% education strip above the bank page,
loaded from the hosted carousel. The strip appears only when the page posts
`{ type: 'lrs.has_education_steps', value: true }`, which it sends only when it has content.
Silence, `value: false` or any other shape leaves it hidden, matching React Native; there is no
DOM-polling fallback. When there is nothing to show, the bar is a fixed 48pt and the bank page
takes the rest.

### Payment outcomes and journeys

`onPaymentFailure` is delivered on the checkout's failure event itself. Do not expect a `signature`
on it: that field exists so a host can verify a *success*, and a failure payload has never carried
one. The page's response travels verbatim in `rawResponse`.

`onUserJourneyCompleted` is **required** - it has no default implementation - and reports a
non-payment journey. Today that is submitted bank-transfer details, carrying
`GlomoPayUserJourneyPayload`: a journey type, order ID, sender account number, transaction
reference, status and raw response. It is deliberately not a `GlomoPayPayload`, because there is no
`paymentId` and no `signature` here and no money has moved. Reconcile it server-side against the
order; never fulfil an order from it. This used to arrive through `onPaymentSuccess`, which told
hosts a payment had completed when it had not.

The journey type carries one member. Pay-via-bank (lean / open finance) is sunset and unsupported
on iOS - matching Flutter and diverging from the RN SDK on purpose - so there is no member for it
and no event behind it.

### Checkout progress

`onCheckoutStageChanged` and `onCheckoutClosed` report how far a customer got, so an abandoned
checkout can be attributed to the step it stopped at rather than counted as one undifferentiated
failure. Both have default implementations, so neither is required.

Both fire on LRS checkouts only. On any other flow neither runs and the checkout behaves exactly
as it does today.

Payment stages arrive in this order, and each stage and step pair fires at most once -
`customer_auth` repeats once per step - so a funnel can be built by appending:
`opened` (step `consent` or `bank_list`), `method_selected`, `details_submitted`,
`attempt_created`, `customer_auth` (step `otp`, `document_upload`, `txn_summary` or `agreements`),
`provider_handoff`, `awaiting_confirmation`, then `confirmed` or `failed`. `step` appears only on
`opened` and `customer_auth`; `errorCode` only on `failed`. `provider` is the bank and
`journeyType` is `redirect` or `native`.

An order the customer finishes in the Glomo app also reports `checkout_handoff`, at most once, when
the SDK opens that app. It is not a step in the order above. Checkout stays open on a waiting
screen, so `onPaymentSuccess` or `onPaymentFailure` still follows if the order settles while it is
open. If the customer closes checkout first, `onPaymentTerminate` fires, and `onCheckoutClosed`
under the rules below; its `lastStage` is never `checkout_handoff`. The payment can still complete
after that, so wait for your webhook.

If the Glomo app is not installed, the link can open in the browser instead, and `checkout_handoff`
is still reported. If nothing can open the link, or the page sends no usable one, `onSdkError` fires
and checkout closes.

`onCheckoutClosed` fires at most once per checkout, with `lastStage`, `lastStep` and a `reason` of
`user_dismissed`, `user_cancelled`, `completed`, `error` or `confirmation_timeout`. `lastStage` is
the last stage the page reported, including one this SDK version has never heard of, and is
absent only when the page itself closed without ever reporting a stage.

Swipe-dismiss, the Close button and the SDK's own connection-error screen never reach the page, so
the SDK writes that close itself. The reason is `completed` after a successful payment or a
submitted bank transfer, `error` after a failed payment, a failed handoff to the Glomo app or from
the error screen, and `user_dismissed` otherwise - so a customer who finished paying and then dismissed the sheet is not
counted as an abandonment. The SDK writes a close only once it has seen a stage it recognises,
because an absent `lastStage` is a claim in its own right and it will not make one it cannot
support. A checkout your own code closes before it reached a payment result reports none: the
contract has no reason for it.

**On a declined payment, `lastStage` is the stage before `failed`.** The checkout page reports the
failure to the SDK before it reports the `failed` stage, and the checkout closes on the failure, so
the stage behind it is not delivered. The reason is still `error`. This is the page's ordering and
is being corrected there; nothing in your integration has to change when it is.

**No progress events arrive after `onCheckoutClosed`** - no stage changes, and no second close.
Other callbacks are not covered by that: on the close path itself `onPaymentTerminate` comes first,
but a late one can still land in the window while the checkout is dismissing.

A close is not guaranteed, for two separate reasons: a checkout your own code closes before it
reached a payment result reports none, and so does one the customer leaves before the SDK has seen
a stage it recognises - an absent `lastStage` would claim the checkout never opened. Treat
`onCheckoutClosed` as "how far they got, when we can say", not as an end-of-checkout hook.

**A close is not a payment outcome.** After a dismissal the payment can still complete on the
server. Use the payment status API or your webhook to decide whether money moved; `reason:
completed` means the customer finished what the checkout asked of them, not that the payment
settled.

`onCheckoutClosed` does not replace `onPaymentTerminate`, which still reports terminations as
before.

Only v1 payloads are delivered: where the page sends an empty or differently versioned payload,
neither callback fires. `checkout_handoff` is not covered by this, because the SDK reports it itself.

`stage`, `step`, `provider`, `method` and `reason` are plain `String`s, not enums, because the
contract adds values without a new payload version. Match on what you care about and ignore the
rest - `GlomoCheckoutStages` and `GlomoCheckoutCloseReasons` name today's values but are not closed
sets, and anything the contract adds later is reachable through `rawPayload`.

### Listener retention and callback rules

The SDK holds the listener **weakly**: it does not keep a merchant object alive. Retain it for at
least as long as the checkout. A coordinator or handler that nothing else references will be
released mid-checkout, and the payment result cannot then be delivered - the SDK captures that to
Sentry and sends `had_listener: false` on `sdk_checkout_closed`, but the result is still gone.

Callbacks arrive on the main queue. They must not throw or trap: Swift has no catchable exception
mechanism, so a force-unwrap of nil or an out-of-range index inside a callback traps the host
process and the SDK cannot contain it.

`startCheckout` returns a `GlomoPayCheckoutHandle`. Retain it to dismiss that session with
`handle.close()`; the listener then receives `onPaymentTerminate(.programmatic)` once. Calls after
the checkout has finished do nothing.

There is no `onEvent`. The diagnostic channel it provided is not part of the integration
contract; everything with diagnostic value goes to Mixpanel and Sentry instead.

### Load timeouts and the open funnel

The checkout records a monotonic open funnel - `webview_created`, `url_resolved`,
`navigation_started`, `navigation_finished`, `bridge_ready` - so a checkout that never opened
reports the step it reached. Two budgets sit behind the spinner:

- a 15-second render timeout, which is **advisory**: it reports `onConnectionError` with
  `shouldAutoClose` false and shows a retry surface, because the page may be seconds away;
- an outer watchdog, derived from the order-API timeout plus the render budget plus a margin
  rather than hard-coded, which reports `sdk_checkout_failed` with `error_code: open_timeout` and
  `last_step`.

If the page arrives after a timeout was reported, it still sends `sdk_page_viewed` with
`page_name: checkout`, so a late open shows as both events in one journey.

`autoCloseOnConnectionError` is set on `GlomoPayConfig`. It defaults to true and applies only to
failures marked as closing: an advisory timeout, a cancelled navigation and an unmapped WebKit
failure all show the retry surface instead.

### Dark mode

`GlomoPayConfig.appColorScheme` tells the Glomo checkout page which scheme to present. It defaults
to `.auto`.

```swift
let config = GlomoPayConfig(
    publicKey: "test_public_key",
    orderId: "order_example",
    appColorScheme: .auto // .auto | .light | .dark
)
```

**It requests a scheme, it does not force one.** The page decides, against your merchant dashboard
settings. Setting `.dark` does not guarantee a dark checkout.

**What `.auto` resolves to here.** The checkout's own trait collection, so an app that sets
`overrideUserInterfaceStyle` gets what it set rather than what the device is on. What `.auto`
derives from is a per-platform decision and differs across the Glomo SDKs; only `.light` and
`.dark` mean the same thing everywhere.

**Changing it mid-checkout is supported**, through the handle:

```swift
let handle = GlomoPaySDK.shared.startCheckout(from: self, config: config, listener: self)
// later, without dismissing and re-presenting
handle.setAppColorScheme(.dark)
```

The page is told through the bridge rather than by reloading it, so a payment in flight survives
the change. Do not dismiss and re-present the checkout to change the scheme. A host appearance
change reaches an open checkout on its own while the scheme is `.auto`; nothing is needed from the
host for that.

**`WKWebView` has no algorithmic darkening to switch off**, so there is no iOS counterpart to the
Android setting. The iOS-specific concern is the opposite one: `WKWebView` reports
`prefers-color-scheme` from its trait collection, which inherits the host app. The checkout and
carousel WebViews therefore have their `overrideUserInterfaceStyle` pinned to the scheme the
checkout resolved, so a page told `dark` cannot still match `prefers-color-scheme: light` in its
own CSS and render half of each.

The bank and 3DS WebView is deliberately left alone. The SDK sends it no scheme - it is the bank's
page, not ours - and pinning its appearance would let a merchant on `.dark` darken it even where
the merchant's own dark-mode setting is off.

**Three names, one concept.** The property is `appColorScheme`, the URL parameter the page reads is
`colorScheme`, and the page hook the SDK calls is `window.glomoSetColorScheme`. The wire names were
not renamed along with the property.

### Session isolation

The checkout's WebViews share one `WKWebsiteDataStore.nonPersistent()` store - shared because the
3DS redirect chain depends on it, non-persistent so checkout cookies, localStorage and cache never
reach the merchant application's own `WKWebView` instances and a second checkout never starts
against what the first one left behind. The SDK never clears app-wide website data: doing so would
destroy a 3DS session mid-redirect.

### Developer flag

There is no merchant-settable `devMode`. The published package never defines the internal-build
compilation condition `GLOMO_INTERNAL_BUILD`, and `Package.swift` reads nothing from the build
environment. Glomo's internal builds pass it explicitly on the command line (see
[CONTRIBUTING.md](CONTRIBUTING.md#internal-builds)). The flag relaxes the jailbreak/debugger block
and enables verbose logging.

It is not a security boundary: the SDK is source-distributed, and whoever compiles it can define
any compilation condition. It is reported as `dev_mode` on every Mixpanel and Sentry event, so a
build that enables it shows up. It does not gate analytics or error reporting, which are decided
by Mixpanel token and Sentry DSN presence alone.

### User-facing strings

All user-facing text is looked up from a `GlomoPayLocalizable` table. A host can override any key
by declaring it in its own `GlomoPayLocalizable.strings`, because the main bundle is searched
before the SDK's.

### File upload

The SDK deliberately does not implement `WKUIDelegate.runOpenPanelWith`. That method is
iOS 18.4+, and WebKit's contract is that without it "the web view will match the file upload
behavior of Safari" - so WebKit's own sheet, with Camera, Photo Library and Files, is what every
supported OS version gets. Implementing it produced a document picker on 18.4+ that removed
capture options the platform provided for free, on KYC fields where photographing a document is
the common case.

Because WebKit presents Camera and Photo Library from the merchant application's process, hosts
must include these usage descriptions in their app `Info.plist`:

```xml
<key>NSCameraUsageDescription</key>
<string>Camera access is used to capture documents during checkout verification.</string>
<key>NSPhotoLibraryUsageDescription</key>
<string>Photo Library access is used to upload documents during checkout verification.</string>
```

The cost of this position is recorded so it is not rediscovered as a bug: there is no picker
telemetry (the hosted page tracks its own file-input click), no control over accept-type
behaviour, and no SDK-side image downscale on iOS. Typical iPhone captures are expected to stay
under the bank's 10 MB upload limit. If production uploads
start failing on file size, the fix is a downscale on the upload path, not a replacement picker.

## Analytics and diagnostics configuration

The SDK bundles its Glomo-owned Mixpanel project token and Sentry DSN in an SDK resource.
Merchant applications do not add either value to their `Info.plist`, build settings, or CI.
For local SDK development only, `GLOMOPAY_MIXPANEL_TOKEN` and `GLOMOPAY_SENTRY_DSN`
environment variables can override the bundled values. Blank or missing bundled values select
no-op implementations and never block checkout.

Mixpanel uses the REST `/track` endpoint rather than the native Mixpanel SDK. Analytics
requests are asynchronous, use a 10-second timeout, and are never retried during checkout.
Delivery failures are captured by the isolated SDK-owned Sentry client, which sends Sentry
envelopes over `URLSession` rather than embedding a Sentry SDK. It installs no global handlers
and no session, performance, network, or app-wide crash instrumentation.

See [Analytics and monitoring integration](docs/integration.md) for the event identity,
privacy boundaries, dependency compatibility, and release-build requirements.

## Package tests and sample app

Open `Package.swift` in Xcode to build and run the package tests. For manual UI integration testing, open [`SampleApp/GlomoPaySample.xcodeproj`](SampleApp/GlomoPaySample.xcodeproj). The sample app consumes this repository through a local Swift package reference and demonstrates validation, automatic checkout-type detection, native checkout presentation, callbacks, and bridge events.

See the [sample app guide](SampleApp/README.md) for run and optional analytics configuration instructions.

## Release versioning

Swift Package Manager takes the package version from the Git tag, so there is no version
field in `Package.swift`. The SDK's own version string lives in `GlomoPaySDKBuild.version`
(`Sources/GlomoPaySDK/Analytics/AnalyticsTracker.swift`) and is what Mixpanel and Sentry
report; it is not derived from the tag, so it must be updated by hand in the same commit.
Keep `GlomoPaySDKBuild.version`, `CHANGELOG.md`, and the Git release tag in step: for version
`1.3.0` that means `GlomoPaySDKBuild.version = "1.3.0"`, a `## [1.3.0]` changelog heading, and the
tag `v1.3.0` below.

There is no separate publish step. Swift Package Manager resolves the package directly from
this repository, so the tag on `main` is the release. Everything a merchant compiles must
therefore already be in the commit being tagged, which means the version bump and the
telemetry resource below both belong in the release pull request, not in a step performed at
tag time.

If the release environment's values have changed, regenerate the SDK-owned telemetry resource
in the release branch so the update is part of the merge commit. The script also accepts
`MIXPANEL_TOKEN` and `SENTRY_DSN` aliases:

```bash
GLOMOPAY_MIXPANEL_TOKEN="$MIXPANEL_TOKEN" \
GLOMOPAY_SENTRY_DSN="$SENTRY_DSN" \
./scripts/generate-telemetry-config.sh
```

Confirm that `Sources/GlomoPaySDK/Resources/GlomoPayTelemetryConfiguration.plist` contains
the release values. Because Swift Package Manager distributes this repository's tagged source,
the generated resource must be included in the release tag. Both values are client-side
credentials and are visible to anyone who can resolve the package. Never place a Sentry auth
token or symbol-upload credential in this file.

After the release pull request is merged, tag the merge commit on `main`:

```bash
git tag v1.3.0
git push origin v1.3.0
```

Tags are only ever created on `main`, never on a release branch.
