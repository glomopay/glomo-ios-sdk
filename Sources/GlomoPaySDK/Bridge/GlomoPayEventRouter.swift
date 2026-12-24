import Foundation

final class GlomoPayEventRouter {
    private weak var listener: GlomoPayListener?
    private let onComplete: (GlomoPayResult) -> Void
    private let onWindowOpen: (URL) -> Void
    private let onWindowClose: () -> Void
    private let onAppHandoff: (URL, @escaping (Bool) -> Void) -> Void
    private let onBridgeReady: () -> Void
    private let analytics: AnalyticsTracking
    private let errorReporter: SDKErrorReporting
    private let trustedOrigins: Set<String>
    private var terminalDelivered = false

    /// Supplies the envelope for a close the SDK writes, so it has to be a payload it validated.
    private var lastRecognisedStage: GlomoCheckoutStageChangedEvent?

    /// How far the customer got, read off every delivered stage rather than only the recognised
    /// ones. See `CheckoutPosition`.
    private var lastPosition: CheckoutPosition?

    private var closedDelivered = false

    /// A page that reloads or re-renders sends its handoff again; the app must not open twice.
    private var handoffHandled = false

    /// Deliberately not `terminalDelivered`: this SDK reports a termination even after a payment
    /// result - a host closing from `onPaymentSuccess` is still told the checkout closed - so the
    /// outcome latch cannot stand in for this one.
    private var terminationDelivered = false

    private var hasEnded: Bool { terminalDelivered || terminationDelivered || closedDelivered }

    /// The types a bank or 3-D Secure page must not be able to send.
    ///
    /// `message` carries every payment and lifecycle event, including `payment.success`.
    /// `dependencies.failed_to_load` is the checkout page reporting its own failure, and from
    /// anyone else it is a way to put a live checkout on the error screen.
    ///
    /// `window.open`, `window.close` and `bridge.ready` are absent on purpose.
    /// `GlomoPayInjectionScripts.flow` replaces `window.open`/`window.close`/`location` on the
    /// bank's own document, so those arrive from bank origins by design — a bank calling
    /// `window.close()` is how the overlay dismisses after a challenge, and gating it would strand
    /// the user on a finished page. They are also unprivileged: `window.open` is validated and
    /// only navigates the overlay the user is already in.
    private static let privilegedTypes: Set<String> = ["message", "dependencies.failed_to_load"]

    /// Raised by the SDK, not reported by the page, so it is not one of the v1 stages.
    private static let handoffStage = "checkout_handoff"

    private static let handoffError = SdkError(type: .unknown, message: "Unable to open the Glomo app.")

    init(
        listener: GlomoPayListener?,
        onComplete: @escaping (GlomoPayResult) -> Void,
        onWindowOpen: @escaping (URL) -> Void = { _ in },
        onWindowClose: @escaping () -> Void = {},
        onAppHandoff: @escaping (URL, @escaping (Bool) -> Void) -> Void = { _, completion in completion(false) },
        onBridgeReady: @escaping () -> Void = {},
        analytics: AnalyticsTracking,
        errorReporter: SDKErrorReporting,
        trustedOrigins: Set<String> = []
    ) {
        self.listener = listener
        self.onComplete = onComplete
        self.onWindowOpen = onWindowOpen
        self.onWindowClose = onWindowClose
        self.onAppHandoff = onAppHandoff
        self.onBridgeReady = onBridgeReady
        self.analytics = analytics
        self.errorReporter = errorReporter
        self.trustedOrigins = trustedOrigins
    }

    /// The bridge boundary: everything a WebView can reach arrives here.
    ///
    /// `sender` is WebKit's own attribution of the frame that posted. It defaults to a main-frame
    /// send with no origin, which is never trusted, so a caller that forgets it drops every
    /// privileged type rather than waving it through.
    func handle(body: Any, sender: BridgeMessageSender = BridgeMessageSender(origin: nil, isMainFrame: true)) {
        do {
            let envelope = try dictionary(from: body)
            if let type = envelope["type"] as? String, Self.privilegedTypes.contains(type) {
                guard sender.isMainFrame, TrustedOrigin.isTrusted(sender.origin, in: trustedOrigins) else {
                    reportUntrustedMessage(type: type, sender: sender)
                    return
                }
            }
            handle(envelope: envelope)
        } catch {
            emitError(message: error.localizedDescription)
        }
    }

    /// A privileged message from a frame that is not one of ours. Reported, never raised on
    /// `onSdkError`: before the page's first event that raise is the terminal error screen, so it
    /// would hand any bank page a way to end a checkout it can no longer speak for.
    private func reportUntrustedMessage(type: String, sender: BridgeMessageSender) {
        errorReporter.capture(
            operation: "bridge_message_untrusted_origin",
            error: RouterError("Bridge message from an untrusted frame"),
            context: [
                "message_type": type,
                "is_main_frame": sender.isMainFrame,
                // The origin, never the URL: a bank redirect carries whatever the acquirer put in
                // its query string.
                "origin": sender.origin ?? "unknown",
            ]
        )
    }

    /// Dispatches an already-decoded envelope.
    ///
    /// Deliberately ungated: `handle(body:sender:)` is the bridge boundary and the only thing a
    /// WebView can reach, so the frame check belongs there and this stays the SDK's own
    /// dispatcher. Anything that starts feeding this from a WebView has to bring the check along.
    func handle(envelope: [String: Any]) {
        guard let type = envelope["type"] as? String, !type.isEmpty else {
            emitError(message: "Bridge message is missing a type")
            return
        }

        switch type {
        case "bridge.ready":
            // "The page is alive" is known here, by which case received the message - no host
            // event channel and no unprefixed-name heuristic needed to derive it.
            onBridgeReady()
        case "window.open":
            // URL(string:) is a parse, not a check: it happily returns a valid URL for
            // javascript:, data: and file:. Validate before anything can navigate.
            guard let rawURL = envelope["url"] as? String,
                  Validator.isValidUrl(rawURL),
                  let url = URL(string: rawURL) else {
                let scheme = (envelope["url"] as? String)
                    .flatMap { URLComponents(string: $0)?.scheme?.lowercased() } ?? "none"
                analytics.trackActionFailed(.navigation(.invalidWindowOpenURL, scheme: scheme, webViewType: .main))
                // A page sending an unusable window.open URL is a contract break, not noise:
                // Flutter drops it silently and that is the part not worth copying.
                errorReporter.capture(
                    operation: "window_open_rejected",
                    error: RouterError("window.open URL rejected"),
                    context: ["scheme": scheme]
                )
                emitError(message: "window.open has an invalid URL")
                return
            }
            analytics.trackPageViewed(.bankRedirect, urlOrigin: AnalyticsSanitizer.bankRedirectURL(url))
            onWindowOpen(url)
        case "window.close":
            onWindowClose()
        case "message":
            if let data = envelope["data"] as? [String: Any] {
                handlePaymentEvent(data)
            }
        case "dependencies.failed_to_load":
            let message = envelope["message"] as? String ?? "Checkout dependencies failed to load"
            analytics.trackCheckoutFailed(.dependenciesFailedToLoad)
            errorReporter.capture(
                operation: "checkout_dependencies",
                error: RouterError(message),
                context: ["source": "bridge"]
            )
        default:
            break
        }
    }

    private func handlePaymentEvent(_ data: [String: Any]) {
        let eventName = (data["type"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? data["event"] as? String
            ?? data["status"] as? String


        var payloadData = data
        if let nested = data["payload"] as? [String: Any] {
            payloadData.merge(nested) { _, nestedValue in nestedValue }
        }

        switch eventName {
        case "payment.success", "success":
            let payload = GlomoPayPayload(json: payloadData)
            guard Validator.isValidPaymentPayload(payload) else {
                analytics.trackActionFailed(.paymentPayload(.dropped, pageEvent: .paymentSuccess))
                emitError(message: "Invalid payment success payload")
                return
            }
            complete(.success(payload))
        // A submitted bank transfer is a journey, not a payment: there is no paymentId and no
        // signature, so there is nothing a host's backend can verify. Reporting it through
        // onPaymentSuccess told merchants money had moved when it had not.
        case "payment.bank_transfer_submitted":
            let journey = GlomoPayUserJourneyPayload(
                journeyType: .bankTransferSubmitted,
                json: payloadData
            )
            guard !journey.orderId.isEmpty else {
                // Rejected, but never silently, and not as a generic SDK error either: a dropped
                // journey must leave a trace that says which journey it was.
                errorReporter.capture(
                    operation: "thin_bank_transfer_payload",
                    error: RouterError("Bank transfer payload carried no orderId"),
                    context: ["keys": SentryScrubber.schemaKeys(Array(payloadData.keys)).joined(separator: ",")]
                )
                return
            }
            complete(.userJourney(journey))
        // Delivered on the event name alone. The previous rule also required a signature, which a
        // failure payload has never carried - that field exists so a host can verify a success -
        // so onPaymentFailure never fired for a confirmed decline, and the host got an
        // onSdkError describing the SDK's own guard instead. Do not substitute another schema
        // check here: replacing one guess about the page's schema with another invites the same
        // silent misroute the next time that schema moves.
        case "payment.failure", "payment.failed", "failed", "payment.error":
            let payload = GlomoPayPayload(json: payloadData)
            if payload.orderId.isEmpty {
                errorReporter.capture(
                    operation: "thin_payment_failure_payload",
                    error: RouterError("Payment failure payload carried no orderId"),
                    context: ["keys": SentryScrubber.schemaKeys(Array(payloadData.keys)).joined(separator: ",")]
                )
            }
            // Delivered either way: the payload travels as-is in rawResponse.
            complete(.failure(message: "Payment failed", code: nil), payload: payload)
        case "payment.pending", "pending":
            break
        case "payment.cancelled", "cancelled":
            complete(.cancelled, termination: .userDismiss)
        case "checkout.closed":
            // No payload when progress events are off for the merchant: onPaymentTerminate only.
            let closedPayload = data["payload"] as? [String: Any]
            complete(.cancelled, termination: .userDismiss)
            if isDeliverableCheckoutPayload(closedPayload), let closedPayload, !closedDelivered {
                closedDelivered = true
                let event = GlomoCheckoutClosedEvent(json: closedPayload)
                deliverToListener(reportingRelease: false) { $0.onCheckoutClosed(event) }
            }
        case "checkout.stage_changed":
            // Nothing follows the close. The page keeps sending while the sheet dismisses - on a
            // decline it reports `payment.failure` before the `failed` stage - and a stage after
            // the close would contradict an event the merchant has already acted on.
            guard !closedDelivered else { return }
            let stagePayload = data["payload"] as? [String: Any]
            guard isDeliverableCheckoutPayload(stagePayload), let stagePayload else { return }
            let event = GlomoCheckoutStageChangedEvent(json: stagePayload)
            if event.isRecognised { lastRecognisedStage = event }
            if !event.stage.isEmpty { lastPosition = CheckoutPosition(stage: event.stage, step: event.step) }
            deliverToListener(reportingRelease: false) { $0.onCheckoutStageChanged(event) }
        // No `glomoCheckoutJourneyTerminate` case. Pay-via-bank is sunset and unsupported on iOS:
        // the event used to be tracked as Pay Via Bank Completed with no callback, no payload type
        // and no enum member behind it, which made a dashboard show a live-looking signal for a
        // journey no merchant is told about. If the page still emits it, it now falls through to
        // the default branch and is ignored, which is the correct outcome.
        case "checkout.handoff":
            handleAppHandoff(data)
        case "lrs.has_education_steps":
            // The page's contract is { type: 'lrs.has_education_steps', value: true }, sent only
            // when there is content; anything else is not a signal.
            if EducationCarouselContract.isContentSignal(payloadData) {
                analytics.trackPageViewed(.educationCarousel)
            }
        case "lrs.education_steps_failed", "lrs.education_steps_failed_to_show":
            let failure = AnalyticsEducationCarouselError(pageReason: payloadData["reason"])
            analytics.trackActionFailed(.educationCarousel(failure))
        // No second `dependencies.failed_to_load` handler. The envelope-level case already tracks
        // it; handling it here too tracked the same failure twice for one message. The page reports
        // it under its own name and the SDK keeps it that way - it used to be re-emitted as
        // `checkout.dependencies_failed`, an SDK-invented alias for a web event, which made an
        // event the page owns look like one the SDK raised. No dialog is drawn over the page's own
        // error screen and no console output is interpreted; that half was already correct.
        default:
            break
        }
    }

    /// The checkout is handing the order to the Glomo app: the page has moved to a waiting screen
    /// and sent the link to open it on.
    ///
    /// Checkout stays open: the page reports the payment result from its waiting screen, and the
    /// customer can still close it. The stage is deliberately not recorded as a position. The SDK
    /// synthesises it, so a close written later must not quote it as one the page reported.
    private func handleAppHandoff(_ data: [String: Any]) {
        guard !handoffHandled, !hasEnded else { return }
        handoffHandled = true
        let envelope = data["payload"] as? [String: Any] ?? [:]
        let raw = envelope["url"] as? String ?? data["url"] as? String
        guard let target = raw.flatMap(Self.glomoHandoffURL), let host = target.host else {
            analytics.trackActionFailed(.appHandoff(.invalidHandoffURL, host: nil))
            errorReporter.capture(
                operation: "checkout_handoff_url",
                error: RouterError("Handoff carried no url the SDK will open"),
                context: ["keys": SentryScrubber.schemaKeys(Array(envelope.keys)).joined(separator: ",")]
            )
            failHandoff()
            return
        }
        onAppHandoff(target) { [weak self] opened in
            self?.completeAppHandoff(envelope: envelope, target: target, host: host, opened: opened)
        }
    }

    private func completeAppHandoff(envelope: [String: Any], target: URL, host: String, opened: Bool) {
        guard opened else {
            analytics.trackActionFailed(.appHandoff(.noHandoffTarget, host: host))
            errorReporter.capture(
                operation: "checkout_handoff_launch",
                error: Self.handoffError,
                context: ["handoff_host": host]
            )
            failHandoff()
            return
        }
        analytics.trackAppHandoffSubmitted(host: host)
        // The system answers asynchronously, so the checkout can end in between.
        guard !hasEnded else { return }
        var payload = envelope
        payload["stage"] = Self.handoffStage
        payload["url"] = Self.withoutQuery(target)
        let event = GlomoCheckoutStageChangedEvent(json: payload)
        deliverToListener(reportingRelease: false) { $0.onCheckoutStageChanged(event) }
    }

    /// Ends the checkout: the customer would otherwise sit on a waiting screen for an app that never
    /// opens. onSdkError, not onConnectionError, because nothing about this is connectivity.
    private func failHandoff() {
        guard !hasEnded else { return }
        let error = Self.handoffError
        deliverToListener { $0.onSdkError([error]) }
        complete(.failure(message: error.message, code: "UNKNOWN"))
    }

    /// The link to open, or nil for anything the SDK will not hand to the system: https on a Glomo
    /// domain, default port, no credentials. `intent://` and custom schemes never get that far.
    private static func glomoHandoffURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty,
              url.port == nil,
              url.user == nil,
              url.password == nil,
              TrustedOrigin.isGlomoHost(host)
        else { return nil }
        return url
    }

    /// The link without its query. `rawPayload` is the field a host reads and logs, and what the
    /// page puts in a handoff link's query is the page's business rather than something to pass on
    /// by default. The link handed to the system is untouched.
    private static func withoutQuery(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.query = nil
        components.fragment = nil
        return components.string ?? url.absoluteString
    }

    /// Reports a termination once per checkout, whichever path ended it.
    ///
    /// The controller calls this for a dismissal, a back gesture or `handle.close()`; the page's
    /// own `checkout.closed` reaches it through `complete`. Both are needed because
    /// `dismiss(animated:)` returns long before the WebView goes away: a close already in flight
    /// when the customer dismisses used to find the latch unclaimed and report a second ending,
    /// after `onCheckoutClosed` had already said the checkout was over.
    func deliverTermination(source: TerminationSource) {
        guard !terminationDelivered else { return }
        terminationDelivered = true
        deliverToListener { $0.onPaymentTerminate(source) }
    }

    /// Writes the close the page never sent. Needs a recognised stage: an absent `lastStage`
    /// would claim the checkout never opened. A result writes its own close, below, so no outcome
    /// can be set by the time this runs.
    func deliverNativeClose(source: TerminationSource) {
        guard let last = lastRecognisedStage,
              let reason = GlomoCheckoutCloseReasons.forClose(
                  source: source, lastStage: (lastPosition?.stage ?? last.stage)
              )
        else { return }
        writeClose(reason)
    }

    private func writeClose(_ reason: String) {
        guard !closedDelivered, let last = lastRecognisedStage else { return }
        closedDelivered = true
        let position = lastPosition ?? CheckoutPosition(stage: last.stage, step: last.step)
        let event = last.synthesisedClose(reason: reason, at: Self.iso8601Now(), position: position)
        deliverToListener(reportingRelease: false) { $0.onCheckoutClosed(event) }
    }

    private static func iso8601Now() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    @discardableResult
    private func complete(_ result: GlomoPayResult, payload: GlomoPayPayload? = nil, termination: TerminationSource? = nil) -> Bool {
        guard !terminalDelivered else { return false }
        // Set before the callback runs, so a host that re-enters cannot produce a second result.
        terminalDelivered = true
        switch result {
        case .cancelled:
            deliverTermination(source: termination ?? .userDismiss)
        default:
            deliverToListener { listener in
                switch result {
                case .success(let payload):
                    listener.onPaymentSuccess(payload)
                case .failure:
                    if let payload { listener.onPaymentFailure(payload) }
                case .userJourney(let journey):
                    listener.onUserJourneyCompleted(journey)
                case .cancelled:
                    break
                }
            }
        }
        // `.userJourney` is submitted, not settled, but the customer finished what the checkout
        // asked of them and the contract has no separate reason for that.
        switch result {
        case .success, .userJourney: writeClose(GlomoCheckoutCloseReasons.completed)
        case .failure: writeClose(GlomoCheckoutCloseReasons.error)
        case .cancelled: break
        }
        onComplete(result)
        return true
    }

    /// The listener is weak, so a host that let it go gets no result. That is worth reporting -
    /// but not once per stage, which is why checkout progress passes `reportingRelease: false`.
    private func deliverToListener(
        reportingRelease: Bool = true,
        _ deliver: (GlomoPayListener) -> Void
    ) {
        guard let listener else {
            guard reportingRelease else { return }
            errorReporter.capture(
                operation: "listener_unavailable",
                error: RouterError("Listener was released before a terminal result was delivered"),
                context: ["source": "bridge"]
            )
            return
        }
        deliver(listener)
    }

    private func emitError(message: String) {
        let error = SdkError(type: .unknown, message: message)
        errorReporter.capture(operation: "bridge_message", error: error, context: ["error_type": "unknown"])
        deliverToListener { $0.onSdkError([error]) }
    }

    private func dictionary(from body: Any) throws -> [String: Any] {
        if let dictionary = body as? [String: Any] { return dictionary }
        if let string = body as? String,
           let data = string.data(using: .utf8),
           let dictionary = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return dictionary
        }
        throw NSError(domain: "GlomoPayBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to parse WebView bridge message"])
    }
}

private struct RouterError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
