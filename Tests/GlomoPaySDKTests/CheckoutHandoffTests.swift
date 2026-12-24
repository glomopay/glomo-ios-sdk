import XCTest

@testable import GlomoPaySDK

private let handoffURL = "https://glomo.one/pay/a%2Fb?token=t_1#frag"

private func handoff(_ overrides: [String: Any?] = [:]) -> [String: Any] {
    var payload: [String: Any] = [
        "v": 1,
        "resource": ["type": "order", "id": "order_abc123"],
        "journeyId": "jrn_abc123",
        "at": "2026-12-23T06:00:00.000Z",
        "flow": "payment",
        "url": handoffURL,
    ]
    for (key, value) in overrides {
        if let value { payload[key] = value } else { payload.removeValue(forKey: key) }
    }
    return payload
}

private func message(_ type: String, _ payload: [String: Any]) -> [String: Any] {
    ["type": "message", "data": ["type": type, "payload": payload]]
}

private func handoffEnvelope(_ payload: [String: Any]) -> [String: Any] {
    message("checkout.handoff", payload)
}

final class CheckoutHandoffTests: XCTestCase {
    private let trusted: Set<String> = ["https://checkout.glomopay.com"]
    private let glomoFrame = BridgeMessageSender(origin: "https://checkout.glomopay.com", isMainFrame: true)
    private var opened: [URL] = []
    private var openedStage: [String: Any] {
        message("checkout.stage_changed", handoff(["stage": "opened", "url": nil]))
    }

    private func makeRouter(
        listener: HandoffRecordingListener?,
        reporter: HandoffReporter = HandoffReporter(),
        onComplete: @escaping (GlomoPayResult) -> Void = { _ in },
        opens: Bool = true
    ) -> GlomoPayEventRouter {
        GlomoPayEventRouter(
            listener: listener,
            onComplete: onComplete,
            onAppHandoff: { [weak self] url, completion in
                self?.opened.append(url)
                completion(opens)
            },
            analytics: HandoffAnalytics(),
            errorReporter: reporter,
            trustedOrigins: trusted
        )
    }

    func testTheAppOpensOnceAndTheMerchantHearsOneHandoffStage() {
        let listener = HandoffRecordingListener()

        makeRouter(listener: listener).handle(body: handoffEnvelope(handoff()), sender: glomoFrame)

        XCTAssertEqual(opened.map(\.absoluteString), [handoffURL])
        XCTAssertEqual(listener.log, ["stage:checkout_handoff"])
        let stage = try! XCTUnwrap(listener.stages.first)
        XCTAssertEqual(stage.resource.id, "order_abc123")
        XCTAssertEqual(stage.journeyId, "jrn_abc123")
        XCTAssertEqual(stage.version, 1)
    }

    func testAPaymentResultAfterTheHandoffReachesTheMerchant() {
        let listener = HandoffRecordingListener()
        var result: GlomoPayResult?
        let router = makeRouter(listener: listener, onComplete: { result = $0 })

        router.handle(body: handoffEnvelope(handoff()), sender: glomoFrame)
        router.handle(
            body: message(
                "payment.success",
                ["orderId": "order_abc123", "paymentId": "pay_1", "signature": "sig_1"]
            ),
            sender: glomoFrame
        )

        XCTAssertEqual(listener.log, ["stage:checkout_handoff", "success"])
        guard case .success? = result else { return XCTFail("expected a success result") }
    }

    func testClosingTheWaitingScreenReportsTheLastStageThePageReached() {
        let listener = HandoffRecordingListener()
        let router = makeRouter(listener: listener)

        router.handle(body: openedStage, sender: glomoFrame)
        router.handle(body: handoffEnvelope(handoff()), sender: glomoFrame)
        router.deliverTermination(source: .userDismiss)
        router.deliverNativeClose(source: .userDismiss)

        XCTAssertEqual(
            listener.log,
            ["stage:opened", "stage:checkout_handoff", "terminate:userDismiss", "closed:user_dismissed"]
        )
        XCTAssertEqual(listener.closes.first?.lastStage, "opened")
    }

    func testARepeatedHandoffNeitherOpensTheAppNorReportsTheStageAgain() {
        let listener = HandoffRecordingListener()
        let router = makeRouter(listener: listener)

        router.handle(body: handoffEnvelope(handoff()), sender: glomoFrame)
        router.handle(body: handoffEnvelope(handoff()), sender: glomoFrame)
        router.handle(body: handoffEnvelope(handoff(["url": nil])), sender: glomoFrame)

        XCTAssertEqual(opened.map(\.absoluteString), [handoffURL])
        XCTAssertEqual(listener.log, ["stage:checkout_handoff"])
        XCTAssertTrue(listener.sdkErrors.isEmpty)
    }

    func testACheckoutTheCustomerAlreadyClosedOpensNothing() {
        let listener = HandoffRecordingListener()
        let router = makeRouter(listener: listener)

        router.deliverTermination(source: .userDismiss)
        router.handle(body: handoffEnvelope(handoff()), sender: glomoFrame)

        XCTAssertEqual(opened, [])
        XCTAssertEqual(listener.log, ["terminate:userDismiss"])
    }

    func testACloseWhileTheAppIsOpeningIsTheLastEvent() {
        for opens in [true, false] {
            let listener = HandoffRecordingListener()
            var finishOpening: ((Bool) -> Void)?
            let router = GlomoPayEventRouter(
                listener: listener,
                onComplete: { _ in },
                onAppHandoff: { _, completion in finishOpening = completion },
                analytics: HandoffAnalytics(),
                errorReporter: HandoffReporter(),
                trustedOrigins: trusted
            )

            router.handle(body: openedStage, sender: glomoFrame)
            router.handle(body: handoffEnvelope(handoff()), sender: glomoFrame)
            router.deliverTermination(source: .userDismiss)
            router.deliverNativeClose(source: .userDismiss)
            finishOpening?(opens)

            XCTAssertNotNil(finishOpening)
            XCTAssertEqual(
                listener.log,
                ["stage:opened", "terminate:userDismiss", "closed:user_dismissed"],
                "opens: \(opens)"
            )
            XCTAssertTrue(listener.sdkErrors.isEmpty, "opens: \(opens)")
        }
    }

    func testTheQueryStringDoesNotTravelToTheHostApp() {
        let listener = HandoffRecordingListener()

        makeRouter(listener: listener).handle(body: handoffEnvelope(handoff()), sender: glomoFrame)

        let stage = try! XCTUnwrap(listener.stages.first)
        XCTAssertEqual(stage.rawPayload?["url"], "https://glomo.one/pay/a%2Fb")
    }

    func testOnlyAnHTTPSURLOnAGlomoDomainIsOpened() {
        let rejected = [
            "http://glomo.one/pay/order_abc123",
            "https://attackerglomo.one/pay/order_abc123",
            "https://glomo.one.attacker.example/pay/order_abc123",
            "https://glomo.one:8443/pay/order_abc123",
            "https://user:pass@glomo.one/pay/order_abc123",
            "glomo://pay/order_abc123",
            "intent://pay/order_abc123#Intent;scheme=https;package=com.attacker;end",
            "javascript:alert(1)",
        ]

        for url in rejected {
            opened = []
            let listener = HandoffRecordingListener()
            let reporter = HandoffReporter()
            var result: GlomoPayResult?

            makeRouter(listener: listener, reporter: reporter, onComplete: { result = $0 })
                .handle(body: handoffEnvelope(handoff(["url": url])), sender: glomoFrame)

            XCTAssertEqual(opened, [], "opened \(url)")
            XCTAssertEqual(listener.log, [], "reported a stage for \(url)")
            XCTAssertEqual(reporter.operations, ["checkout_handoff_url"], "no report for \(url)")
            XCTAssertEqual(listener.sdkErrors.count, 1, "merchant not told about \(url)")
            guard case .failure? = result else { return XCTFail("checkout left open for \(url)") }
        }
    }

    func testAHandoffWithoutAURLEndsTheCheckoutWithAnSDKError() {
        let listener = HandoffRecordingListener()
        let reporter = HandoffReporter()
        var result: GlomoPayResult?

        let router = makeRouter(listener: listener, reporter: reporter, onComplete: { result = $0 })
        router.handle(body: openedStage, sender: glomoFrame)
        router.handle(body: handoffEnvelope(handoff(["url": nil])), sender: glomoFrame)

        XCTAssertEqual(opened, [])
        XCTAssertEqual(listener.log, ["stage:opened", "closed:error"])
        XCTAssertEqual(listener.sdkErrors.first?.first?.type, .unknown)
        XCTAssertEqual(reporter.operations, ["checkout_handoff_url"])
        guard case .failure? = result else { return XCTFail("expected a failure result") }
    }

    func testAnAppThatCannotBeOpenedIsAnSDKErrorAndNotAConnectionError() {
        let listener = HandoffRecordingListener()
        let reporter = HandoffReporter()
        var result: GlomoPayResult?

        makeRouter(listener: listener, reporter: reporter, onComplete: { result = $0 }, opens: false)
            .handle(body: handoffEnvelope(handoff()), sender: glomoFrame)

        XCTAssertEqual(listener.sdkErrors.first?.first?.type, .unknown)
        XCTAssertTrue(listener.connectionErrors.isEmpty)
        XCTAssertTrue(listener.stages.isEmpty)
        XCTAssertEqual(reporter.operations, ["checkout_handoff_launch"])
        guard case .failure(_, let code)? = result else { return XCTFail("expected a failure result") }
        XCTAssertEqual(code, "UNKNOWN")
    }

    func testClosingFromTheHandoffErrorReportsNoTermination() {
        let listener = HandoffRecordingListener()
        let router = makeRouter(listener: listener, opens: false)
        listener.onError = { router.deliverTermination(source: .programmatic) }

        router.handle(body: openedStage, sender: glomoFrame)
        router.handle(body: handoffEnvelope(handoff()), sender: glomoFrame)

        XCTAssertEqual(listener.sdkErrors.count, 1)
        XCTAssertEqual(listener.log, ["stage:opened", "closed:error"])
    }

    func testAHandoffFromAnUntrustedFrameOpensNothing() {
        let listener = HandoffRecordingListener()
        let router = makeRouter(listener: listener)

        router.handle(
            body: handoffEnvelope(handoff()),
            sender: BridgeMessageSender(origin: "https://bank.example", isMainFrame: true)
        )
        router.handle(
            body: handoffEnvelope(handoff()),
            sender: BridgeMessageSender(origin: "https://checkout.glomopay.com", isMainFrame: false)
        )

        XCTAssertEqual(opened, [])
        XCTAssertEqual(listener.log, [])
    }
}

private final class HandoffRecordingListener: GlomoPayListener {
    var stages: [GlomoCheckoutStageChangedEvent] = []
    var closes: [GlomoCheckoutClosedEvent] = []
    var sdkErrors: [[SdkError]] = []
    var connectionErrors: [ConnectionError] = []
    var log: [String] = []
    var onError: (() -> Void)?

    func onPaymentSuccess(_ payload: GlomoPayPayload) { log.append("success") }
    func onPaymentFailure(_ payload: GlomoPayPayload) { log.append("failure") }
    func onSdkError(_ errors: [SdkError]) {
        sdkErrors.append(errors)
        onError?()
    }
    func onConnectionError(_ error: ConnectionError) { connectionErrors.append(error) }
    func onUserJourneyCompleted(_ payload: GlomoPayUserJourneyPayload) {}
    func onPaymentTerminate(_ source: TerminationSource) { log.append("terminate:\(source)") }
    func onCheckoutStageChanged(_ event: GlomoCheckoutStageChangedEvent) {
        stages.append(event)
        log.append("stage:\(event.stage)")
    }
    func onCheckoutClosed(_ event: GlomoCheckoutClosedEvent) {
        closes.append(event)
        log.append("closed:\(event.reason)")
    }
}

private final class HandoffReporter: SDKErrorReporting, @unchecked Sendable {
    private(set) var operations: [String] = []

    func updateFlowType(_ flowType: String) {}
    func addBreadcrumb(category: String, message: String, data: [String: Any?]) {}
    func capture(operation: String, error: Error, context: [String: Any?]) {
        operations.append(operation)
    }
}

private final class HandoffAnalytics: AnalyticsTracking {
    func track(_ event: String, properties: [String: Any?]) {}
    func updateFlowType(_ flowType: String) {}
}
