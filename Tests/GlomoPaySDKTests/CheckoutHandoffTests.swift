import XCTest

@testable import GlomoPaySDK

private let handoffURL = "https://glomo.one/pay/order_abc123?token=t_1"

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

private func handoffEnvelope(_ payload: [String: Any]?) -> [String: Any] {
    var data: [String: Any] = ["type": "checkout.handoff"]
    if let payload { data["payload"] = payload }
    return ["type": "message", "data": data]
}

final class CheckoutHandoffTests: XCTestCase {
    private let trusted: Set<String> = ["https://checkout.glomopay.com"]
    private let glomoFrame = BridgeMessageSender(origin: "https://checkout.glomopay.com", isMainFrame: true)
    private var opened: [URL] = []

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

    func testTheHandoffEndsTheSDKsInvolvement() {
        let listener = HandoffRecordingListener()
        var result: GlomoPayResult?
        let router = makeRouter(listener: listener, onComplete: { result = $0 })

        router.handle(body: handoffEnvelope(handoff()), sender: glomoFrame)
        // What the SDK would write on a dismissal after the customer left for the other app.
        router.deliverNativeClose(source: .userDismiss)

        XCTAssertEqual(listener.log, ["stage:checkout_handoff"])
        XCTAssertTrue(listener.closes.isEmpty)
        XCTAssertNil(result)
    }

    func testTheQueryStringDoesNotTravelToTheHostApp() {
        let listener = HandoffRecordingListener()

        makeRouter(listener: listener).handle(body: handoffEnvelope(handoff()), sender: glomoFrame)

        let stage = try! XCTUnwrap(listener.stages.first)
        XCTAssertEqual(stage.rawPayload?["url"], "https://glomo.one/pay/order_abc123")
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

            makeRouter(listener: listener, reporter: reporter)
                .handle(body: handoffEnvelope(handoff(["url": url])), sender: glomoFrame)

            XCTAssertEqual(opened, [], "opened \(url)")
            XCTAssertEqual(listener.log, [], "reported a stage for \(url)")
            XCTAssertEqual(reporter.operations, ["checkout_handoff_url"], "no report for \(url)")
        }
    }

    func testAHandoffWithoutAURLIsReportedAndDropped() {
        let listener = HandoffRecordingListener()
        let reporter = HandoffReporter()

        makeRouter(listener: listener, reporter: reporter)
            .handle(body: handoffEnvelope(handoff(["url": nil])), sender: glomoFrame)

        XCTAssertEqual(opened, [])
        XCTAssertEqual(listener.log, [])
        XCTAssertEqual(reporter.operations, ["checkout_handoff_url"])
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

    func onPaymentSuccess(_ payload: GlomoPayPayload) { log.append("success") }
    func onPaymentFailure(_ payload: GlomoPayPayload) { log.append("failure") }
    func onSdkError(_ errors: [SdkError]) { sdkErrors.append(errors) }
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
