#if canImport(UIKit) && canImport(WebKit)
import UIKit
import WebKit

/// Native iOS host for checkout presentation, WebView isolation, bridge routing, bank-flow
/// overlays, education content, open-timeout diagnostics, and terminal callback delivery.
public final class GlomoPayCheckoutViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, UIAdaptivePresentationControllerDelegate {
    public let config: GlomoPayConfig
    public let requestedOrderType: String
    public weak var listener: GlomoPayListener?

    private let apiClient: GlomoPayApiClient
    private let sessionID: String
    private let analytics: AnalyticsTracking
    private let errorReporter: SDKErrorReporting
    private var webView: WKWebView!
    private var flowWebView: WKWebView?
    private var flowOverlay: UIView?
    private var flowLoadingView: UIView?
    private var flowProgressView: UIProgressView?
    private var flowErrorView: UIView?
    private var progressView: UIProgressView!
    /// Readable internally so host-based tests can check when it clears. See `eventRouter`.
    private(set) var loadingView: UIView!
    private var loadingLabel: UILabel!
    private var errorView: UIView?
    private(set) var currentURL: URL?
    private var didRetryMainDocument = false
    private var didRetryAfterProcessTermination = false
    private var didTerminate = false
    private var didTrackSDKLoaded = false
    private var progressObservation: NSKeyValueObservation?
    /// Origins allowed to send a privileged bridge message, and the only ones the main WebView
    /// may navigate to. Resolved once from the config the checkout opened with.
    private lazy var trustedOrigins: Set<String> = TrustedOrigin.pageOrigins(for: config)

    private var bridgeHandler: GlomoPayJavaScriptBridge?
    private var flowBridgeHandler: GlomoPayJavaScriptBridge?
    private var carouselWebView: WKWebView?
    private var carouselBridgeHandler: GlomoPayJavaScriptBridge?
    private var carouselContainer: UIView?
    private var carouselState: EducationCarouselState = .pending
    private var carouselFractionConstraint: NSLayoutConstraint?
    private var carouselZeroConstraint: NSLayoutConstraint?
    private var toolbarFractionConstraint: NSLayoutConstraint?
    private var toolbarFixedConstraint: NSLayoutConstraint?
    /// Internal, not private, so host-based tests can put a bridge message onto the real path -
    /// router in, controller behaviour out - instead of asserting against a parallel fake. It is
    /// not part of the public surface: `@testable import` reaches internal, merchants do not.
    var eventRouter: GlomoPayEventRouter!
    /// How the controller runs its own JavaScript on the main WebView. Internal for the same
    /// reason as `eventRouter`: the iOS test run has no app host, so a real WebView there never
    /// loads a page or runs a script, and tests observe the call here instead.
    var scriptEvaluator: @MainActor (WKWebView, String) -> Void = { webView, script in
        webView.evaluateJavaScript(script, completionHandler: nil)
    }
    /// Internal for tests, which have no app host to background or to open a link from.
    var linkOpener: @MainActor (URL, @escaping (Bool) -> Void) -> Void = { url, completion in
        UIApplication.shared.open(url, options: [:], completionHandler: completion)
    }
    var isAppInBackground: @MainActor () -> Bool = { UIApplication.shared.applicationState == .background }
    private var pendingHandoff: (() -> Void)?
    private var networkSnapshotCollector: IOSNetworkPathSnapshotCollector?
    /// What `config.appColorScheme` currently resolves to. Held so a host appearance change can
    /// be told from a trait change that moved something else - a size class, a rotation.
    ///
    /// This is the *request*. It is what the page is told, over the URL parameter and the injected
    /// setter, and the page decides against the merchant's own settings. What the SDK paints is
    /// ``presentedColorScheme``, which is not the same thing.
    private var resolvedColorScheme: ResolvedColorScheme = .light
    /// The merchant's `dark_mode_enabled` flag, from the order response.
    ///
    /// False until the fetch answers, and on every path that never fetches. Read with an identity
    /// check against `true`, so an absent, null or non-boolean value is light rather than a guess.
    private var darkModeEnabled = false
    /// Reassigned by ``setAppColorScheme(_:)``; the rest of the config never changes.
    private var appColorScheme: GlomoColorScheme

    /// The carousel URL the SDK loaded, kept so a page-finished can be matched to its origin.
    private var carouselURL: URL?
    private var didStartCheckout = false
    private var didShowCheckout = false
    private var isDisappearingInteractively = false
    private var openFunnel = CheckoutOpenFunnel()
    private var openWatchdog: Task<Void, Never>?
    private var renderWatchdog: Task<Void, Never>?
    var flowTypeState: CheckoutFlowTypeState

    /// One non-persistent store, shared by the main, flow and carousel WebViews.
    ///
    /// Shared because the 3DS redirect chain depends on it: the bank sets cookies in the flow
    /// WebView that the checkout document reads back. Non-persistent because `.default()` is the
    /// app-wide store, so checkout cookies, localStorage and cache leaked into the merchant
    /// application's own WKWebViews and back, and a second checkout started against whatever the
    /// first one left behind. This dies with the controller, which is why nothing has to be
    /// cleared at start or teardown - and why nothing clears app-wide state, which would destroy
    /// the 3DS session mid-redirect.
    private let checkoutDataStore = WKWebsiteDataStore.nonPersistent()

    public convenience init(
        config: GlomoPayConfig,
        orderType: String = "auto",
        listener: GlomoPayListener? = nil,
        apiClient: GlomoPayApiClient? = nil
    ) {
        self.init(
            config: config,
            orderType: orderType,
            listener: listener,
            apiClient: apiClient,
            telemetryRuntime: .shared
        )
    }

    init(
        config: GlomoPayConfig,
        orderType: String,
        listener: GlomoPayListener?,
        apiClient: GlomoPayApiClient?,
        telemetryRuntime: SDKTelemetryRuntime
    ) {
        let normalizedOrderType = orderType.lowercased()
        let sessionID = UUID().uuidString.lowercased()
        let errorReporter = SDKErrorReporterFactory.create(
            config: config,
            sessionID: sessionID,
            flowType: normalizedOrderType,
            runtime: telemetryRuntime
        )
        self.config = config
        self.appColorScheme = config.appColorScheme
        self.requestedOrderType = normalizedOrderType
        self.flowTypeState = CheckoutFlowTypeState(requestedOrderType: normalizedOrderType)
        self.listener = listener
        self.apiClient = apiClient ?? GlomoPayApiClient(publicKey: config.publicKey)
        self.sessionID = sessionID
        self.errorReporter = errorReporter
        self.analytics = AnalyticsFactory.create(
            config: config,
            sessionID: sessionID,
            flowType: normalizedOrderType,
            errorReporter: errorReporter,
            runtime: telemetryRuntime
        )
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
        sheetPresentationController?.prefersGrabberVisible = true
        sheetPresentationController?.prefersScrollingExpandsWhenScrolledToEdge = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        resolvedColorScheme = appColorScheme.resolve(hostIsDark: hostIsDark)
        registerForColorSchemeChanges()
        view.backgroundColor = .systemBackground
        eventRouter = GlomoPayEventRouter(
            listener: listener,
            onComplete: { [weak self] result in self?.handleResult(result) },
            onWindowOpen: { [weak self] url in self?.openFlow(url) },
            onWindowClose: { [weak self] in self?.closeFlowFromPage() },
            onAppHandoff: { [weak self] url, completion in self?.openGlomoApp(url, completion: completion) },
            onBridgeReady: { [weak self] in self?.markBridgeReady() },
            analytics: analytics,
            errorReporter: errorReporter,
            trustedOrigins: trustedOrigins
        )
        configureWebView()
        configureLoadingView()
        configureNavigationBar()
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentationController?.delegate = self
        navigationController?.presentationController?.delegate = self
        if currentURL == nil && errorView == nil {
            startCheckout()
        }
    }

    public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        if !didTerminate {
            terminate(source: .userDismiss)
        }
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isDisappearingInteractively = transitionCoordinator?.isInteractive == true
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        progressObservation?.invalidate()
        guard !didTerminate, !isDisappearingInteractively,
              isBeingDismissed || navigationController?.isBeingDismissed == true else { return }
        analytics.trackCheckoutClosed(.merchant, page: visiblePage)
    }

    deinit {
        progressObservation?.invalidate()
    }

    private func configureWebView() {
        let webConfiguration = WKWebViewConfiguration()
        webConfiguration.websiteDataStore = checkoutDataStore
        let userContentController = WKUserContentController()
        userContentController.addUserScript(WKUserScript(
            source: GlomoPayInjectionScripts.bootstrap(devMode: SDKBuildFlags.internalBuild),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        userContentController.addUserScript(WKUserScript(
            source: GlomoPayInjectionScripts.credentialedRequestsFix,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        userContentController.addUserScript(WKUserScript(
            source: GlomoPayInjectionScripts.iosInputZoomFix,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        userContentController.addUserScript(WKUserScript(
            source: GlomoPayInjectionScripts.iosViewportFitFix,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        userContentController.addUserScript(WKUserScript(
            source: GlomoPayInjectionScripts.main,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        bridgeHandler = GlomoPayJavaScriptBridge { [weak self] body, sender in
            DispatchQueue.main.async { self?.eventRouter.handle(body: body, sender: sender) }
        }
        if let bridgeHandler {
            userContentController.add(bridgeHandler, name: "GlomoPayBridge")
        }
        webConfiguration.userContentController = userContentController
        webView = WKWebView(frame: .zero, configuration: webConfiguration)
        applyInterfaceStyle(to: webView)
        advanceOpenStep(.webViewCreated)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // A left-edge swipe would walk the checkout web app back through steps it does not
        // expect to be re-entered, and the same gesture on a bank page walks history that never
        // drains. Neither WebView gets it.
        webView.allowsBackForwardNavigationGestures = false
        view.addSubview(webView)

        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        progressObservation = webView.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] webView, _ in
            DispatchQueue.main.async {
                self?.progressView?.progress = Float(webView.estimatedProgress)
            }
        }
    }

    private func configureLoadingView() {
        loadingView = UIView()
        loadingView.translatesAutoresizingMaskIntoConstraints = false
        // Pinned rather than left to inherit: `.systemBackground` follows the device, so without
        // this a dark phone gets a dark loading view in front of a page that will render light.
        // Light until the merchant flag says otherwise; `applyPresentedColorScheme` re-pins it.
        loadingView.overrideUserInterfaceStyle = presentedColorScheme == .dark ? .dark : .light
        loadingView.backgroundColor = CheckoutSurfaceColors.loadingBackground

        let indicator = UIActivityIndicatorView(style: .large)
        indicator.translatesAutoresizingMaskIntoConstraints = false
        indicator.startAnimating()
        loadingView.addSubview(indicator)

        loadingLabel = UILabel()
        loadingLabel.translatesAutoresizingMaskIntoConstraints = false
        loadingLabel.text = GlomoPayStrings.loadingCheckout
        loadingLabel.textColor = .secondaryLabel
        loadingLabel.textAlignment = .center
        loadingView.addSubview(loadingLabel)

        view.addSubview(loadingView)
        NSLayoutConstraint.activate([
            loadingView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            loadingView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            loadingView.topAnchor.constraint(equalTo: view.topAnchor),
            loadingView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            indicator.centerXAnchor.constraint(equalTo: loadingView.centerXAnchor),
            indicator.centerYAnchor.constraint(equalTo: loadingView.centerYAnchor, constant: -16),
            loadingLabel.topAnchor.constraint(equalTo: indicator.bottomAnchor, constant: 12),
            loadingLabel.leadingAnchor.constraint(equalTo: loadingView.leadingAnchor, constant: 24),
            loadingLabel.trailingAnchor.constraint(equalTo: loadingView.trailingAnchor, constant: -24),
        ])

        progressView = UIProgressView(progressViewStyle: .default)
        progressView.translatesAutoresizingMaskIntoConstraints = false
        progressView.progressTintColor = view.tintColor
        view.addSubview(progressView)
        NSLayoutConstraint.activate([
            progressView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progressView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            progressView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
        ])
    }

    private func configureNavigationBar() {
        navigationItem.title = GlomoPayStrings.checkoutTitle
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(closeTapped)
        )
    }

    private func startCheckout() {
        guard !didStartCheckout else { return }
        didStartCheckout = true
        startOpenWatchdog()
        continueCheckout()
        startNetworkSnapshotCollection()
    }

    // MARK: - Checkout-open funnel

    private func advanceOpenStep(_ step: CheckoutOpenStep) {
        guard openFunnel.advance(step), step == .bridgeReady else { return }
        didShowCheckout = true
        analytics.trackPageViewed(.checkout)
    }

    /// The outer budget: nothing behind the spinner used to clear it, so a page that never
    /// rendered left the user waiting with no error, no retry and no callback.
    private func startOpenWatchdog() {
        openWatchdog?.cancel()
        let budget = CheckoutOpenBudget.watchdog
        openWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.didTerminate else { return }
            self.reportOpenTimeout()
        }
    }

    /// Advisory by design: it reports and offers retry, and does not close the checkout, because
    /// the page may be seconds away and `autoCloseOnConnectionError` defaults to true.
    private func startRenderWatchdog() {
        renderWatchdog?.cancel()
        let budget = CheckoutOpenBudget.renderTimeout
        renderWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.didTerminate, !self.openFunnel.didOpen else { return }
            self.reportOpenTimeout()
            self.deliverConnectionError(
                ConnectionError(
                    type: .timeout,
                    message: GlomoPayStrings.checkoutTakingLonger,
                    failedURL: self.currentURL,
                    shouldAutoClose: false
                ),
                page: .openTimeout
            )
        }
    }

    private func reportOpenTimeout() {
        guard let lastStep = openFunnel.timeout() else { return }
        analytics.trackCheckoutFailed(.openTimeout(lastStep: lastStep))
    }

    private func markBridgeReady() {
        advanceOpenStep(.bridgeReady)
        // A second attempt, not a fix. Bridge-ready is injected at page load rather than after
        // the page's app mounts, so it does not reliably land after `glomoSetColorScheme` is
        // defined - it just catches the cases where it does. What actually closes that window is
        // the page seeding from the parked `window.__glomoColorScheme__` on mount; see KAN-9555.
        if let webView { pushColorScheme(to: webView, loaded: webView.url, expected: currentURL) }
        cancelOpenWatchdogs()
        loadingView.isHidden = true
        progressView.isHidden = true
        errorView?.removeFromSuperview()
        errorView = nil
    }

    private func cancelOpenWatchdogs() {
        openWatchdog?.cancel()
        renderWatchdog?.cancel()
        openWatchdog = nil
        renderWatchdog = nil
    }

    private func startNetworkSnapshotCollection() {
        guard !didTerminate else { return }
        let collector = IOSAnalyticsProperties.makeNetworkSnapshotCollector()
        networkSnapshotCollector = collector
        collector.collect { [weak self] networkProperties in
            DispatchQueue.main.async {
                guard let self, !self.didTerminate else { return }
                self.networkSnapshotCollector = nil
                self.analytics.updateNetworkSnapshotProperties(networkProperties)
            }
        }
    }

    private func continueCheckout() {
        if !didTrackSDKLoaded {
            didTrackSDKLoaded = true
            analytics.trackSDKLoaded()
        }
        let errors = Validator.validate(config: config)
        guard errors.isEmpty else {
            analytics.trackCheckoutFailed(.invalidInitParams(AnalyticsInvalidInitParams(errors.first)))
            deliverSdkErrors(errors)
            return
        }

        let compliance = DeviceComplianceChecker().check(
            strict: CompliancePolicy.requiresStrictCheck(config)
        )
        guard compliance.isCompliant else {
            let blockReason: AnalyticsComplianceBlock = compliance.isDebuggerAttached
                ? .debuggerAttached
                : .jailbreakDetected
            analytics.trackCheckoutFailed(.complianceBlocked(blockReason))
            let message = compliance.isDebuggerAttached
                ? "Device is being debugged."
                : "Device is rooted or jailbroken."
            let errors = [SdkError(type: .deviceForbidden, message: message)]
            deliverSdkErrors(errors)
            return
        }

        loadingView.isHidden = false
        Task { [weak self] in
            guard let self else { return }
            guard let type = await self.resolveOrderType() else { return }
            guard !self.didTerminate else { return }
            guard let url = ConfigManager.getCheckoutURL(
                self.config,
                orderType: type,
                journeyID: self.sessionID,
                colorScheme: self.resolvedColorScheme
            ) else {
                self.analytics.trackCheckoutFailed(.invalidInitParams(.invalidServer))
                await self.showConnectionError(ConnectionError(type: .unknown, message: "Unable to build checkout URL"))
                return
            }
            self.loadCheckout(url: url, orderType: type)
        }
    }

    /// Returns nil when the checkout has been terminated instead of resolved.
    ///
    /// The order type is only knowable from a successful fetch; guessing "standard" routes LRS
    /// traffic to the wrong checkout host. The previous catch block resolved to "standard" and
    /// opened the standard checkout, with a comment asserting a Flutter behaviour Flutter does
    /// not have at either tag - it finishes with an error and never navigates the WebView.
    /// A fallback here would be a product decision with the LRS owner, not a catch block.
    private func resolveOrderType() async -> String? {
        if requestedOrderType != "auto" || config.isSubscription || config.orderId == nil {
            let resolved = requestedOrderType == "auto" ? "standard" : requestedOrderType
            flowTypeState.resolve(resolved)
            analytics.updateFlowType(resolved)
            errorReporter.updateFlowType(resolved)
            return resolved
        }

        do {
            let response = try await apiClient.fetchOrderResponse(config.orderId!)
            let type = ConfigManager.detectOrderType(response.order)
            darkModeEnabled = ConfigManager.darkModeEnabled(response.order)
            applyPresentedColorScheme()
            flowTypeState.resolve(type)
            analytics.updateFlowType(type)
            errorReporter.updateFlowType(type)
            analytics.trackOrderFetchSucceeded(httpStatus: response.statusCode)
            return type
        } catch {
            let reason = Self.orderFetchFailureReason(error)
            trackOrderFetchFailure(error)
            errorReporter.capture(
                operation: "order_type_detection",
                error: error,
                context: ["failure_reason": reason]
            )
            await failCheckoutForOrderFetch(error)
            return nil
        }
    }

    /// Typed, so each cause reports what it actually is: a phone with no signal and a backend
    /// returning 500 must not reach the host through the same callback.
    @MainActor
    private func failCheckoutForOrderFetch(_ error: Error) {
        guard !didTerminate else { return }
        guard let apiError = error as? GlomoPayAPIError else {
            deliverSdkErrors([SdkError(type: .unknown, message: "Unable to determine checkout type.")])
            return
        }
        switch apiError {
        case .requestTimeout:
            deliverOrderConnectionError(ConnectionError(
                type: .timeout,
                message: "Order request timed out.",
                shouldAutoClose: true
            ))
        case .transport:
            deliverOrderConnectionError(ConnectionError(
                type: .noInternet,
                message: "Unable to fetch the order. Please check your connection.",
                shouldAutoClose: true
            ))
        case let .failedToLoadOrder(statusCode):
            // The server answered, so connectivity is fine: this is an SDK/backend fault.
            deliverSdkErrors([SdkError(
                type: .networkError,
                message: "Failed to load order. Status: \(statusCode)"
            )])
        case .invalidOrderResponse, .invalidOrderURL:
            deliverSdkErrors([SdkError(type: .unknown, message: "Malformed order response.")])
        }
    }

    private func trackOrderFetchFailure(_ error: Error) {
        if let apiError = error as? GlomoPayAPIError, let analyticsError = AnalyticsAPIError(apiError) {
            var httpStatus: Int?
            if case let .failedToLoadOrder(statusCode) = apiError { httpStatus = statusCode }
            analytics.trackOrderFetchFailed(analyticsError, httpStatus: httpStatus)
        }
        guard !didTerminate else { return }
        analytics.trackCheckoutFailed(.orderFetchFailed(AnalyticsOrderFetchFailure(error)))
    }

    @MainActor
    private func deliverOrderConnectionError(_ error: ConnectionError) {
        loadingView.isHidden = true
        progressView.isHidden = true
        errorReporter.capture(
            operation: "order_fetch_connection",
            error: error,
            context: ["error_type": error.type.rawValue]
        )
        deliverToListener { $0.onConnectionError(error) }
        terminate(source: .connectionError)
    }

    /// Never carries the response body, and never a localizedDescription that might.
    private static func orderFetchFailureReason(_ error: Error) -> String {
        guard let apiError = error as? GlomoPayAPIError else { return "unknown" }
        switch apiError {
        case .requestTimeout: return "timeout"
        case let .transport(code): return "transport:\(code)"
        case let .failedToLoadOrder(statusCode): return "http_status:\(statusCode)"
        case .invalidOrderResponse: return "malformed_response"
        case .invalidOrderURL: return "invalid_order_url"
        }
    }

    @MainActor
    private func loadCheckout(url: URL, orderType: String) {
        currentURL = url
        flowTypeState.resolve(orderType)
        analytics.updateFlowType(orderType)
        errorReporter.updateFlowType(orderType)
        advanceOpenStep(.urlResolved)
        startRenderWatchdog()
        webView.load(mainDocumentRequest(for: url))
    }

    /// The chokepoint for every main-document load the SDK performs: the first one, the recovery
    /// reload after a web-content process termination, and Retry. The colour scheme is stamped
    /// here rather than at each call site so none of them can be the one that forgets, and
    /// `currentURL` is deliberately left holding the unstamped URL so each load re-stamps from
    /// the scheme current at that moment.
    ///
    /// Internal rather than private so the simulator leg can assert what a replayed load carries.
    func mainDocumentRequest(for url: URL) -> URLRequest {
        var request = URLRequest(url: withColorScheme(url, resolvedColorScheme))
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("en-IN,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("1", forHTTPHeaderField: "Upgrade-Insecure-Requests")
        return request
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if webView === carouselWebView { return }
        if webView === flowWebView {
            flowLoadingView?.isHidden = false
            flowProgressView?.isHidden = false
            return
        }
        loadingView.isHidden = false
        progressView.isHidden = false
        loadingLabel.text = GlomoPayStrings.loadingCheckout
        advanceOpenStep(.navigationStarted)
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView === carouselWebView { return }
        if webView === flowWebView {
            return
        }
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // No carousel fallback here: a page that never signals content stays hidden.
        if webView === carouselWebView {
            pushColorScheme(to: webView, loaded: webView.url, expected: carouselURL)
            return
        }
        if webView === flowWebView {
            flowLoadingView?.isHidden = true
            flowProgressView?.isHidden = true
            return
        }
        advanceOpenStep(.navigationFinished)
        pushColorScheme(to: webView, loaded: webView.url, expected: currentURL)
        // Load-bearing: this starts the round-trip that ends in markBridgeReady(), the only thing
        // that hides the loading view. CheckoutControllerTests pins it.
        scriptEvaluator(webView, GlomoPayInjectionScripts.sendBridgeReadyAfterNativeLoad)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView === carouselWebView {
            handleCarouselFailure(error)
            return
        }
        if webView === flowWebView {
            handleFlowError(error, url: webView.url)
            return
        }
        handleWebError(error, url: webView.url)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView === carouselWebView {
            handleCarouselFailure(error)
            return
        }
        if webView === flowWebView {
            handleFlowError(error, url: webView.url)
            return
        }
        handleWebError(error, url: webView.url)
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if webView === carouselWebView {
            decisionHandler(.allow)
            return
        }
        if let response = navigationResponse.response as? HTTPURLResponse,
           !(200..<400).contains(response.statusCode) {
            let error = ConnectionError.fromHTTPStatus(response.statusCode, failedURL: response.url)
            if webView === flowWebView {
                analytics.trackActionFailed(.webViewLoad(
                    .httpError,
                    webViewType: .flow,
                    httpStatus: response.statusCode,
                    isRecoverable: error.isRecoverable,
                    urlOrigin: AnalyticsSanitizer.bankRedirectURL(response.url)
                ))
                showFlowError(error, as: .httpError)
            } else {
                deliverConnectionError(error, page: .httpError, failure: .httpError)
            }
        }
        decisionHandler(.allow)
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if webView === carouselWebView {
            decisionHandler(FlowNavigationPolicy.allows(navigationAction.request.url) ? .allow : .cancel)
            return
        }
        if webView === self.webView {
            // Main frame only. `decidePolicyFor` fires for subframe loads too, and the checkout
            // page embeds third-party frames - card entry, s2s, 3-D Secure - whose hosts are not
            // ours and must keep loading.
            guard navigationAction.targetFrame?.isMainFrame == true else {
                decisionHandler(.allow)
                return
            }
            let url = navigationAction.request.url
            let scheme = FlowNavigationPolicy.scheme(of: url)
            // `about:` and `blob:` are WebKit's own intermediate documents, not a navigation
            // anyone chose.
            if scheme == "about" || scheme == "blob" {
                decisionHandler(.allow)
                return
            }
            if TrustedOrigin.isTrusted(TrustedOrigin.origin(of: url), in: trustedOrigins) {
                decisionHandler(.allow)
                return
            }
            // Cancelled and reported. Checkout's only off-origin main-frame
            // navigation is the merchant `callbackUrl` redirect, and the page reads that from
            // its own query string - which this SDK never writes, so the redirect cannot be
            // reached from a WebView the SDK opened. The LRS page's same-window bank redirect is
            // a fallback for when `window.open` returns nothing; the injected shim always returns
            // a window object, so the overlay is what gets used. Matches the Android SDK.
            analytics.trackActionFailed(.navigation(.externalHost, scheme: scheme, webViewType: .main))
            errorReporter.capture(
                operation: "main_webview_navigation_blocked",
                error: CheckoutNavigationError("Main WebView navigation off a GlomoPay origin"),
                // The origin, never the URL: a bank or callback URL carries payment identifiers.
                context: ["origin": TrustedOrigin.origin(of: url) ?? "unknown"]
            )
            GlomoPayLogger.log("Blocked main-frame navigation off a GlomoPay origin")
            decisionHandler(.cancel)
            return
        }
        if webView === flowWebView {
            // The allowlist belongs here and not on the main WebView, which only ever loads
            // GlomoPay's own checkout document. WKWebView never hands an unknown scheme to the
            // system, so a upi:// or intent:// navigation would fail quietly and leave the user
            // on a bank page that appears to have done nothing.
            guard FlowNavigationPolicy.allows(navigationAction.request.url) else {
                let scheme = FlowNavigationPolicy.scheme(of: navigationAction.request.url)
                analytics.trackActionFailed(.navigation(.nonHTTPScheme, scheme: scheme, webViewType: .flow))
                GlomoPayLogger.log("Blocked non-HTTP bank navigation: \(scheme)")
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
            return
        }
        decisionHandler(.allow)
    }

    private func handleWebError(_ error: Error, url: URL?) {
        let nsError = error as NSError
        // WebKit cancels navigations as a matter of course - a superseded provisional
        // navigation, a client-side redirect during load, stopLoading(). Reporting that as a
        // connection error terminated live checkouts for a non-event.
        if ConnectionError.isCancellation(domain: nsError.domain, errorCode: nsError.code) {
            GlomoPayLogger.log("Ignoring cancelled main navigation")
            return
        }
        if nsError.code == -1017 && !didRetryMainDocument, let retryURL = url ?? currentURL {
            didRetryMainDocument = true
            // Stamped like every other main-document load - this one builds its own request
            // rather than going through mainDocumentRequest, so it has to do it itself.
            var request = URLRequest(url: withColorScheme(retryURL, resolvedColorScheme))
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
            request.setValue("en-IN,en;q=0.9", forHTTPHeaderField: "Accept-Language")
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            webView.load(request)
            return
        }

        let connectionError = ConnectionError.fromWebResourceError(
            description: error.localizedDescription,
            errorCode: nsError.code,
            failedURL: url,
            domain: nsError.domain
        )
        deliverConnectionError(connectionError, page: .connectionError, failure: .connectionError)
    }

    private func openFlow(_ url: URL) {
        closeFlow()

        let overlay = UIView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.backgroundColor = .systemBackground
        overlay.layer.zPosition = 100

        let toolbar = UIView()
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.backgroundColor = .systemBackground

        let back = UIButton(type: .system)
        back.translatesAutoresizingMaskIntoConstraints = false
        back.setTitle(GlomoPayStrings.back, for: .normal)
        back.addTarget(self, action: #selector(flowBackTapped), for: .touchUpInside)
        toolbar.addSubview(back)

        let flowConfiguration = WKWebViewConfiguration()
        flowConfiguration.websiteDataStore = checkoutDataStore
        let userContentController = WKUserContentController()
        userContentController.addUserScript(WKUserScript(
            source: GlomoPayInjectionScripts.bootstrap(devMode: SDKBuildFlags.internalBuild),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        userContentController.addUserScript(WKUserScript(
            source: GlomoPayInjectionScripts.credentialedRequestsFix,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        userContentController.addUserScript(WKUserScript(
            source: GlomoPayInjectionScripts.iosInputZoomFix,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        userContentController.addUserScript(WKUserScript(
            source: GlomoPayInjectionScripts.iosViewportFitFix,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        userContentController.addUserScript(WKUserScript(
            source: GlomoPayInjectionScripts.flow,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        let flowBridge = GlomoPayJavaScriptBridge { [weak self] body, sender in
            DispatchQueue.main.async { self?.eventRouter.handle(body: body, sender: sender) }
        }
        flowBridgeHandler = flowBridge
        userContentController.add(flowBridge, name: "GlomoPayFlowBridge")
        flowConfiguration.userContentController = userContentController

        let flow = WKWebView(frame: .zero, configuration: flowConfiguration)
        // Left exactly as it was before colour scheme shipped. Pinning it would let a merchant on
        // `.dark` darken the bank's own 3DS page, which is neither ours to restyle nor gated on
        // the merchant's dark-mode flag the way the checkout page is.
        flow.translatesAutoresizingMaskIntoConstraints = false
        flow.navigationDelegate = self
        flow.uiDelegate = self
        flow.allowsBackForwardNavigationGestures = false

        let loading = makeFlowLoadingView()
        let progress = UIProgressView(progressViewStyle: .default)
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.progressTintColor = view.tintColor

        let carouselHost = UIView()
        carouselHost.translatesAutoresizingMaskIntoConstraints = false
        carouselHost.backgroundColor = .systemBackground
        carouselHost.clipsToBounds = true
        carouselHost.isHidden = true
        carouselContainer = carouselHost

        overlay.addSubview(toolbar)
        overlay.addSubview(carouselHost)
        overlay.addSubview(flow)
        overlay.addSubview(loading)
        overlay.addSubview(progress)

        // Flutter's proportions: a 5% back bar plus a 15% carousel strip when the carousel has
        // something to show, and a fixed 48pt bar when it does not. Both variants are built now
        // and swapped in applyCarouselLayout(), so no height is recomputed by hand.
        toolbarFixedConstraint = toolbar.heightAnchor.constraint(
            equalToConstant: CGFloat(EducationCarouselLayout.hidden.barHeight ?? 48)
        )
        toolbarFractionConstraint = toolbar.heightAnchor.constraint(
            equalTo: overlay.heightAnchor,
            multiplier: CGFloat(EducationCarouselLayout.showing.barFraction ?? 0.05)
        )
        carouselZeroConstraint = carouselHost.heightAnchor.constraint(equalToConstant: 0)
        carouselFractionConstraint = carouselHost.heightAnchor.constraint(
            equalTo: overlay.heightAnchor,
            multiplier: CGFloat(EducationCarouselLayout.showing.carouselFraction)
        )

        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            toolbar.topAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.topAnchor),
            back.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: 16),
            back.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            carouselHost.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            carouselHost.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            carouselHost.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            flow.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            flow.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            flow.topAnchor.constraint(equalTo: carouselHost.bottomAnchor),
            flow.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            loading.leadingAnchor.constraint(equalTo: flow.leadingAnchor),
            loading.trailingAnchor.constraint(equalTo: flow.trailingAnchor),
            loading.topAnchor.constraint(equalTo: flow.topAnchor),
            loading.bottomAnchor.constraint(equalTo: flow.bottomAnchor),
            progress.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            progress.topAnchor.constraint(equalTo: flow.topAnchor),
        ])

        flowWebView = flow
        flowOverlay = overlay
        flowLoadingView = loading
        flowProgressView = progress
        view.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: view.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        carouselState = .pending
        applyCarouselLayout()
        prepareCarouselIfNeeded(host: carouselHost)
        flow.load(URLRequest(url: url))
    }

    // MARK: - LRS education carousel

    private var isLRSCheckout: Bool {
        flowTypeState.currentOrderType.lowercased() == "lrs" && !config.isSubscription
    }

    /// Loads the hosted carousel above the bank page for LRS orders.
    ///
    /// The strip stays hidden until the page says it has content, so a non-LRS order and an LRS
    /// order with nothing to teach both render the bank page at full height.
    /// The host's effective appearance, as this checkout sees it.
    ///
    /// Read off the view controller rather than off a WebView: the WebViews have their interface
    /// style pinned to the resolved scheme (see ``applyInterfaceStyle(to:)``), so asking one of
    /// them would return our own answer back.
    private var hostIsDark: Bool {
        traitCollection.userInterfaceStyle == .dark
    }

    /// Pins a WebView's reported appearance to the scheme we sent the page.
    ///
    /// WKWebView has no algorithmic darkening to switch off - that part of the Android work is a
    /// no-op here. The iOS-specific risk is the opposite one: WKWebView reports
    /// `prefers-color-scheme` from its trait collection, which inherits the host app. Without
    /// this, a page told `colorScheme=dark` over the URL would still match
    /// `prefers-color-scheme: light` in its own CSS whenever the host app is light, and render
    /// half of each.
    private func applyInterfaceStyle(to webView: WKWebView) {
        webView.overrideUserInterfaceStyle = presentedColorScheme == .dark ? .dark : .light
    }

    /// The scheme the SDK may actually paint, as opposed to the one it asks the page for.
    ///
    /// The page only goes dark for a merchant whose `dark_mode_enabled` flag is on; with it off it
    /// renders light whatever the URL said. Painting our surfaces from the request alone therefore
    /// flashes dark before a light page for every merchant who has not switched dark mode on, and
    /// leaves `prefers-color-scheme` inside the WebView disagreeing with the scheme on the URL -
    /// which is the exact split-rendering this file pins the interface style to prevent.
    ///
    /// False-by-default is load-bearing: before the fetch answers, and on every path that never
    /// fetches, this is light, which is what the surfaces already were.
    private var presentedColorScheme: ResolvedColorScheme {
        darkModeEnabled ? resolvedColorScheme : .light
    }

    /// Re-pins every surface the SDK paints before the page does.
    ///
    /// Two callers, and both are needed: the merchant flag landing, which is the first moment a
    /// surface may legitimately turn dark, and ``applyColorScheme(_:)``, which is the only thing
    /// that runs when the host changes appearance mid-checkout.
    ///
    /// The root view is deliberately left alone: an override there reaches the flow WebView,
    /// which must keep inheriting the host, and the controller's own traits are what `hostIsDark`
    /// reads.
    private func applyPresentedColorScheme() {
        let style: UIUserInterfaceStyle = presentedColorScheme == .dark ? .dark : .light
        loadingView?.overrideUserInterfaceStyle = style
        if let webView { applyInterfaceStyle(to: webView) }
        if let carouselWebView { applyInterfaceStyle(to: carouselWebView) }
    }

    /// Watches the host's appearance for as long as the checkout is up.
    ///
    /// `registerForTraitChanges` where it exists; `traitCollectionDidChange` below it, which is
    /// deprecated from iOS 17 and is the reason the registration is preferred rather than the
    /// only path.
    private func registerForColorSchemeChanges() {
        if #available(iOS 17.0, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: GlomoPayCheckoutViewController, _) in
                controller.syncColorScheme()
            }
        }
    }

    @available(iOS, deprecated: 17.0, message: "registerForTraitChanges covers iOS 17 and above")
    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #available(iOS 17.0, *) { return }
        guard traitCollection.userInterfaceStyle != previousTraitCollection?.userInterfaceStyle else { return }
        syncColorScheme()
    }

    /// The merchant changed the scheme through `GlomoPayCheckoutHandle.setAppColorScheme`.
    func setAppColorScheme(_ scheme: GlomoColorScheme) {
        appColorScheme = scheme
        syncColorScheme()
    }

    private func syncColorScheme() {
        applyColorScheme(appColorScheme.resolve(hostIsDark: hostIsDark))
    }

    /// Hands `resolved` to the live pages, if it actually moved.
    ///
    /// Never reloads to apply a scheme: that would lose a payment in flight. The injected setter
    /// is the whole of the live path. Any *later* load the SDK performs carries the new scheme
    /// because every one of them is stamped in `mainDocumentRequest(for:)`.
    ///
    /// The script is gated per surface on the page actually being ours, exactly as the
    /// page-finished push is - a WebView that has navigated off our origin is not ours to
    /// restyle. The appearance is re-pinned regardless, through ``applyPresentedColorScheme()``:
    /// that is a property of the surface rather than of the page on it, and it has to be right
    /// for the Glomo page the surface returns to. Going through that method rather than pinning
    /// the two WebViews inline is what keeps ``loadingView`` in step - it is shown again on every
    /// main-frame navigation, on Retry and on process-termination recovery, so a stale style
    /// there outlives the change that caused it.
    ///
    /// The flow WebView is excluded entirely - it holds the bank's page on the bank's origin.
    private func applyColorScheme(_ resolved: ResolvedColorScheme) {
        guard !didTerminate, resolved != resolvedColorScheme else { return }
        let previous = resolvedColorScheme
        resolvedColorScheme = resolved

        applyPresentedColorScheme()

        let script = GlomoPayInjectionScripts.colorScheme(resolved)
        for (target, expected) in [(webView, currentURL), (carouselWebView, carouselURL)] {
            guard let target else { continue }
            guard mayPushColorScheme(loaded: target.url, expected: expected) else { continue }
            scriptEvaluator(target, script)
        }

        analytics.trackColorSchemeChanged(
            newValue: resolved.wireName,
            previousValue: previous.wireName,
            appColorScheme: appColorScheme.rawValue
        )
    }

    /// Re-sends the scheme to a page that has just loaded, on our own origins only.
    ///
    /// Compared against the URL the SDK asked for rather than a domain list, so a `server`
    /// override still themes while a page reached by redirect off our origin never does.
    ///
    /// There is deliberately no document-start user script for this. `glomoSetColorScheme` does
    /// not exist that early, and a script registered once carries the string it was registered
    /// with - so it would pin the scheme the checkout opened with and quietly undo every later
    /// change. The URL parameter covers the boot case instead.
    private func pushColorScheme(to webView: WKWebView, loaded: URL?, expected: URL?) {
        guard sameOrigin(loaded, expected) else { return }
        scriptEvaluator(webView, GlomoPayInjectionScripts.colorScheme(resolvedColorScheme))
    }

    private func sameOrigin(_ lhs: URL?, _ rhs: URL?) -> Bool {
        sameColorSchemeOrigin(lhs, rhs)
    }

    private func prepareCarouselIfNeeded(host: UIView) {
        guard isLRSCheckout,
              let url = ConfigManager.getCarouselURL(config, colorScheme: resolvedColorScheme)
        else { return }
        carouselURL = url

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = checkoutDataStore
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(
            source: GlomoPayInjectionScripts.carousel(),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        let bridge = GlomoPayJavaScriptBridge { [weak self] body, _ in
            DispatchQueue.main.async { self?.handleCarouselMessage(body) }
        }
        carouselBridgeHandler = bridge
        controller.add(bridge, name: "GlomoCarouselBridge")
        configuration.userContentController = controller

        let carousel = WKWebView(frame: .zero, configuration: configuration)
        applyInterfaceStyle(to: carousel)
        carousel.translatesAutoresizingMaskIntoConstraints = false
        carousel.navigationDelegate = self
        carousel.allowsBackForwardNavigationGestures = false
        carousel.scrollView.isScrollEnabled = false
        carousel.isOpaque = false
        carouselWebView = carousel

        host.addSubview(carousel)
        NSLayoutConstraint.activate([
            carousel.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            carousel.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            carousel.topAnchor.constraint(equalTo: host.topAnchor),
            carousel.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        carousel.load(URLRequest(url: url))
    }

    /// Only the content signal changes anything. Every other message, including `value: false`,
    /// is ignored, so the carousel stays as it was (hidden unless already shown).
    private func handleCarouselMessage(_ body: Any) {
        let isSignal: Bool
        if let text = body as? String {
            isSignal = EducationCarouselContract.isContentSignal(rawMessage: text)
        } else if let dictionary = body as? [String: Any] {
            isSignal = EducationCarouselContract.isContentSignal(dictionary)
        } else {
            isSignal = false
        }
        guard isSignal, carouselState != .failed else { return }
        setCarouselState(.hasContent)
    }

    private func handleCarouselFailure(_ error: Error) {
        let nsError = error as NSError
        guard !ConnectionError.isCancellation(domain: nsError.domain, errorCode: nsError.code) else { return }
        analytics.trackActionFailed(.educationCarousel(.webViewError))
        setCarouselState(.failed)
    }

    private func setCarouselState(_ state: EducationCarouselState) {
        guard carouselState != state else { return }
        carouselState = state
        if state == .hasContent {
            analytics.trackPageViewed(.educationCarousel)
        }
        applyCarouselLayout()
    }

    private func applyCarouselLayout() {
        let layout = EducationCarouselContract.layout(
            state: carouselState,
            isLRSOrder: isLRSCheckout,
            isSubscription: config.isSubscription
        )
        carouselContainer?.isHidden = !layout.showsCarousel
        toolbarFractionConstraint?.isActive = false
        toolbarFixedConstraint?.isActive = false
        carouselFractionConstraint?.isActive = false
        carouselZeroConstraint?.isActive = false
        if layout.showsCarousel {
            toolbarFractionConstraint?.isActive = true
            carouselFractionConstraint?.isActive = true
        } else {
            toolbarFixedConstraint?.isActive = true
            carouselZeroConstraint?.isActive = true
        }
        flowOverlay?.setNeedsLayout()
    }

    private func destroyCarousel() {
        carouselWebView?.navigationDelegate = nil
        carouselWebView?.stopLoading()
        carouselWebView?.configuration.userContentController.removeAllUserScripts()
        carouselWebView?.configuration.userContentController
            .removeScriptMessageHandler(forName: "GlomoCarouselBridge")
        carouselWebView?.removeFromSuperview()
        carouselWebView = nil
        carouselBridgeHandler = nil
        carouselContainer = nil
        carouselState = .pending
        carouselFractionConstraint = nil
        carouselZeroConstraint = nil
        toolbarFractionConstraint = nil
        toolbarFixedConstraint = nil
    }

    // Deliberately no `runOpenPanelWith` implementation.
    //
    // That delegate method is @available(iOS 18.4, *), and WKUIDelegate's contract is that when
    // it is not implemented "the web view will match the file upload behavior of Safari". So
    // implementing it produced two different upload experiences across the live fleet: on
    // 16.0-18.3 WebKit's own sheet offered Camera, Photo Library and Files, while on 18.4+ the
    // SDK replaced that sheet with a UIDocumentPickerViewController - removing capture options
    // the platform provided for free, on a KYC field where photographing a document is the
    // common case. WebKit's sheet is closer to the intended behaviour than a document picker is,
    // and it is the same on every supported OS.
    //
    // The cost of this position, recorded so it is not rediscovered as a bug: no picker
    // telemetry (the hosted page tracks its own file-input click) and no control over
    // accept-type behaviour - which v2.0.0 asks for anyway, since `accept` selects which picker
    // opens and never restricts what may be chosen. Revisit only as the full picker: an action
    // sheet with camera / photo library / files, PHPickerViewController, the camera permission
    // and refusal callback, and the capture caps that keep uploads under the bank's limit.

    private func closeFlow() {
        // Delegate first, then stop: stopLoading() delivers NSURLErrorCancelled, and clearing
        // the delegate afterwards let that cancellation arrive against an overlay already being
        // torn down.
        flowWebView?.navigationDelegate = nil
        flowWebView?.uiDelegate = nil
        flowWebView?.stopLoading()
        destroyCarousel()
        flowWebView?.configuration.userContentController.removeAllUserScripts()
        flowWebView?.configuration.userContentController.removeScriptMessageHandler(forName: "GlomoPayFlowBridge")
        flowWebView?.removeFromSuperview()
        flowOverlay?.removeFromSuperview()
        flowWebView = nil
        flowBridgeHandler = nil
        flowOverlay = nil
        flowLoadingView = nil
        flowProgressView = nil
        flowErrorView?.removeFromSuperview()
        flowErrorView = nil
    }

    private func closeFlowFromPage() {
        if let flowWebView {
            analytics.trackBankRedirectSubmitted(urlOrigin: AnalyticsSanitizer.bankRedirectURL(flowWebView.url))
        }
        closeFlow()
    }

    private func handleFlowError(_ error: Error, url: URL?) {
        let nsError = error as NSError
        if ConnectionError.isCancellation(domain: nsError.domain, errorCode: nsError.code) {
            GlomoPayLogger.log("Ignoring cancelled bank-flow navigation")
            return
        }
        let connectionError = ConnectionError.fromWebResourceError(
            description: error.localizedDescription,
            errorCode: nsError.code,
            failedURL: url,
            domain: nsError.domain
        )
        analytics.trackActionFailed(.webViewLoad(
            .connectionError,
            webViewType: .flow,
            isRecoverable: connectionError.isRecoverable,
            urlOrigin: AnalyticsSanitizer.bankRedirectURL(url)
        ))
        showFlowError(connectionError, as: .connectionError)
        errorReporter.capture(
            operation: "flow_webview_connection",
            error: connectionError,
            context: ["error_type": connectionError.type.rawValue, "error_code": nsError.code]
        )
    }

    private func showFlowError(_ error: ConnectionError, as failure: AnalyticsLoadError) {
        flowLoadingView?.isHidden = true
        flowProgressView?.isHidden = true
        guard let overlay = flowOverlay, let flow = flowWebView else { return }
        flowErrorView?.removeFromSuperview()
        let panel = makeErrorPanel(
            message: error.type == .timeout
                ? GlomoPayStrings.securePageTakingLonger
                : GlomoPayStrings.connectionErrorMessage(for: error.type),
            retry: #selector(flowRetryTapped),
            cancel: #selector(flowBackTapped)
        )
        overlay.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: flow.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: flow.trailingAnchor),
            panel.topAnchor.constraint(equalTo: flow.topAnchor),
            panel.bottomAnchor.constraint(equalTo: flow.bottomAnchor),
        ])
        flowErrorView = panel
        analytics.trackPageViewed(.error, errorCode: AnalyticsErrorPageCode(failure))
    }

    @objc private func flowRetryTapped() {
        analytics.trackCTAClicked(.retry, page: visiblePage)
        flowErrorView?.removeFromSuperview()
        flowErrorView = nil
        flowLoadingView?.isHidden = false
        flowProgressView?.isHidden = false
        flowWebView?.reload()
    }

    private func makeFlowLoadingView() -> UIView {
        let loading = UIView()
        loading.translatesAutoresizingMaskIntoConstraints = false
        loading.backgroundColor = .systemBackground
        let indicator = UIActivityIndicatorView(style: .large)
        indicator.translatesAutoresizingMaskIntoConstraints = false
        indicator.startAnimating()
        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.text = GlomoPayStrings.openingSecurePage
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        loading.addSubview(indicator)
        loading.addSubview(label)
        NSLayoutConstraint.activate([
            indicator.centerXAnchor.constraint(equalTo: loading.centerXAnchor),
            indicator.centerYAnchor.constraint(equalTo: loading.centerYAnchor, constant: -18),
            label.topAnchor.constraint(equalTo: indicator.bottomAnchor, constant: 12),
            label.leadingAnchor.constraint(equalTo: loading.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: loading.trailingAnchor, constant: -24),
        ])
        return loading
    }

    /// Closes the overlay, unconditionally.
    ///
    /// This control returns the user to checkout; it does not walk the bank page's own history.
    /// History-walking here makes the exit unreachable, because bank redirect chains leave
    /// history that never drains - `canGoBack` is true from the second hop onward, so the close
    /// path became unreachable and the user was welded inside the overlay. Flutter removed this
    /// twice; there is one control on the overlay and it always means close.
    @objc private func flowBackTapped() {
        guard flowWebView != nil else { return }
        analytics.trackCTAClicked(.backToCheckout, page: visiblePage)
        closeFlow()
    }

    /// Opens the Glomo app on the handoff link.
    ///
    /// Handed to the system rather than opened with `universalLinksOnly`, because the SDK has no
    /// App Store fallback: where no installed app claims the link, the browser taking it is the
    /// useful outcome and the one Android's implicit intent produces too.
    ///
    /// FIXME: no build of the Glomo app on `main` of glomopay/mobile-app-ios declares a verified
    /// Associated Domain for a real glomo.one host yet, so until one does this opens the link in
    /// the browser rather than in the app.
    private func openGlomoApp(_ url: URL, completion: @escaping (Bool) -> Void) {
        // iOS refuses to open a link from the background, which would end a live checkout.
        guard !isAppInBackground() else {
            pendingHandoff = { [weak self] in self?.openGlomoApp(url, completion: completion) }
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(openPendingHandoff),
                name: UIApplication.didBecomeActiveNotification,
                object: nil
            )
            return
        }
        linkOpener(url, completion)
    }

    @objc private func openPendingHandoff() {
        NotificationCenter.default.removeObserver(
            self,
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        let handoff = pendingHandoff
        pendingHandoff = nil
        if !didTerminate { handoff?() }
    }

    private func handleResult(_ result: GlomoPayResult) {
        if !didTerminate { trackCheckoutClosed(for: result) }
        didTerminate = true
        cancelOpenWatchdogs()
        closeFlow()
        switch result {
        case .success, .failure, .userJourney, .cancelled:
            flushTerminalErrorReports()
            dismiss(animated: true)
        }
    }

    private func trackCheckoutClosed(for result: GlomoPayResult) {
        let page = visiblePage
        let hadListener = listener != nil
        switch result {
        case .success:
            analytics.trackCheckoutClosed(.sdk, page: page, paymentEvent: .paymentSuccess, hadListener: hadListener)
        case let .failure(_, code):
            // Only the SDK's own failures carry a code, and those are not a declined payment.
            analytics.trackCheckoutClosed(
                .sdk,
                page: page,
                paymentEvent: code == nil ? .paymentFailure : nil,
                hadListener: hadListener
            )
        case let .userJourney(journey):
            switch journey.journeyType {
            case .bankTransferSubmitted:
                analytics.trackCheckoutClosed(
                    .sdk,
                    page: page,
                    paymentEvent: .bankTransferSubmitted,
                    hadListener: hadListener
                )
            }
        case .cancelled:
            analytics.trackCheckoutClosed(.userDismiss, page: page)
        }
    }

    private var visiblePage: AnalyticsPageName {
        if errorView != nil || flowErrorView != nil { return .error }
        if flowOverlay != nil { return .bankRedirect }
        return openFunnel.didOpen ? .checkout : .loading
    }

    private func showConnectionError(_ error: ConnectionError) async {
        await MainActor.run { self.deliverConnectionError(error, page: .other) }
    }

    private func deliverConnectionError(
        _ error: ConnectionError,
        page: AnalyticsErrorPageCode,
        failure: AnalyticsLoadError? = nil
    ) {
        guard !didTerminate else { return }
        loadingView.isHidden = true
        progressView.isHidden = true
        if let failure { trackConnectionFailure(error, as: failure) }
        errorReporter.capture(
            operation: "webview_connection",
            error: error,
            context: ["error_type": error.type.rawValue, "status_code": error.statusCode]
        )
        deliverToListener { $0.onConnectionError(error) }
        showErrorView(error)
        if config.autoCloseOnConnectionError && error.shouldAutoClose {
            terminate(source: .connectionError)
        } else {
            analytics.trackPageViewed(.error, errorCode: page)
        }
    }

    private func trackConnectionFailure(_ error: ConnectionError, as failure: AnalyticsLoadError) {
        guard didShowCheckout else {
            analytics.trackCheckoutFailed(.connectionError(AnalyticsConnectionFailure(error)))
            return
        }
        analytics.trackActionFailed(.webViewLoad(
            failure,
            webViewType: .main,
            httpStatus: error.statusCode,
            isRecoverable: error.isRecoverable,
            urlOrigin: AnalyticsSanitizer.urlOrigin(error.failedURL)
        ))
    }

    private func showErrorView(_ error: ConnectionError) {
        errorView?.removeFromSuperview()
        let panel = makeErrorPanel(
            // Keep `error.message` as the host-facing diagnostic. System NSError and HTTP
            // descriptions are not localised or useful as customer-facing checkout copy.
            message: GlomoPayStrings.connectionErrorMessage(for: error.type),
            retry: #selector(retryTapped),
            cancel: #selector(closeTapped)
        )
        view.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            panel.topAnchor.constraint(equalTo: view.topAnchor),
            panel.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        errorView = panel
    }

    /// One surface for both WebViews: a title, the message, and both a retry and a way out.
    ///
    /// The flow overlay used to reach into the loading view's subviews by type to find a label,
    /// write an untranslated `NSError.localizedDescription` into it, and offer no control at all.
    private func makeErrorPanel(message: String, retry: Selector, cancel: Selector) -> UIView {
        let panel = UIView()
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.backgroundColor = .systemBackground

        let title = UILabel()
        title.text = GlomoPayStrings.connectionErrorTitle
        title.font = .preferredFont(forTextStyle: .title2)
        title.textAlignment = .center
        title.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(title)

        let body = UILabel()
        // The mapped message, not a raw NSError description: those are untranslated and often
        // meaningless to a paying user.
        body.text = message
        body.numberOfLines = 0
        body.textAlignment = .center
        body.textColor = .secondaryLabel
        body.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(body)

        let actions = UIStackView()
        actions.axis = .horizontal
        actions.spacing = 24
        actions.alignment = .center
        actions.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(actions)

        let retryButton = UIButton(type: .system)
        retryButton.setTitle(GlomoPayStrings.retry, for: .normal)
        retryButton.addTarget(self, action: retry, for: .touchUpInside)
        let cancelButton = UIButton(type: .system)
        cancelButton.setTitle(GlomoPayStrings.cancel, for: .normal)
        cancelButton.addTarget(self, action: cancel, for: .touchUpInside)
        actions.addArrangedSubview(retryButton)
        actions.addArrangedSubview(cancelButton)

        NSLayoutConstraint.activate([
            title.centerXAnchor.constraint(equalTo: panel.centerXAnchor),
            title.centerYAnchor.constraint(equalTo: panel.centerYAnchor, constant: -70),
            body.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 12),
            body.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 28),
            body.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -28),
            actions.topAnchor.constraint(equalTo: body.bottomAnchor, constant: 24),
            actions.centerXAnchor.constraint(equalTo: panel.centerXAnchor),
        ])
        return panel
    }

    @objc private func retryTapped() {
        analytics.trackCTAClicked(.retry, page: visiblePage)
        errorView?.removeFromSuperview()
        errorView = nil
        didRetryMainDocument = false
        didRetryAfterProcessTermination = false
        // A retry is a new open attempt: it gets its own funnel and its own timeout budget,
        // otherwise the second attempt could never report a timeout of its own.
        openFunnel = CheckoutOpenFunnel()
        guard let currentURL else {
            didStartCheckout = false
            startCheckout()
            return
        }
        startOpenWatchdog()
        loadCheckout(url: currentURL, orderType: orderTypeForCurrentCheckoutLoad())
    }

    func orderTypeForCurrentCheckoutLoad() -> String {
        flowTypeState.currentOrderType
    }

    @objc private func closeTapped() {
        terminate(source: .userDismiss)
    }

    /// Dismisses this checkout from host code. Safe to call more than once; after the checkout
    /// has already finished it does nothing.
    @MainActor
    public func closeCheckout() {
        terminate(source: .programmatic)
    }

    /// Every host callback goes through here, on the main queue, and a dropped listener is
    /// reported instead of disappearing.
    ///
    /// `listener` is weak on purpose - the SDK does not keep a merchant object alive - but that
    /// means a host passing something it does not otherwise retain (a coordinator, a short-lived
    /// handler) could run a checkout to completion and be told nothing at all. That is now
    /// visible in Sentry, and as `had_listener` on the analytics close. The retention contract
    /// is documented at `GlomoPaySDK.startCheckout` and in the README.
    @discardableResult
    private func deliverToListener(_ deliver: (GlomoPayListener) -> Void) -> Bool {
        guard let listener else {
            errorReporter.capture(
                operation: "listener_unavailable",
                error: CheckoutMonitoringError.listenerReleased,
                context: ["session_id": sessionID]
            )
            return false
        }
        deliver(listener)
        return true
    }

    private func terminate(source: TerminationSource) {
        guard !didTerminate else { return }
        analytics.trackCheckoutClosed(Self.closeTrigger(for: source), page: visiblePage)
        didTerminate = true
        cancelOpenWatchdogs()
        // Through the router, so this claims the same latch the page's own `checkout.closed`
        // would. The direct call is the pre-router fallback only.
        if let eventRouter {
            eventRouter.deliverTermination(source: source)
        } else {
            deliverToListener { $0.onPaymentTerminate(source) }
        }
        eventRouter?.deliverNativeClose(source: closeSource(for: source))
        flushTerminalErrorReports()
        dismiss(animated: true)
    }

    private func deliverSdkErrors(_ errors: [SdkError]) {
        if !didTerminate { analytics.trackCheckoutClosed(.sdk, page: visiblePage) }
        didTerminate = true
        if let first = errors.first {
            errorReporter.capture(operation: "sdk_error", error: first, context: ["error_type": first.type.rawValue])
        }
        deliverToListener { $0.onSdkError(errors) }
        flushTerminalErrorReports()
        dismiss(animated: true)
    }

    private func flushTerminalErrorReports() {
        SDKErrorReporterTerminalFlusher.flush(errorReporter)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === carouselWebView {
            // The carousel is decoration: losing it must not touch the payment WebViews.
            analytics.trackActionFailed(.educationCarousel(.contentProcessTerminated))
            setCarouselState(.failed)
            destroyCarousel()
            return
        }
        let isFlow = webView === flowWebView
        analytics.trackActionFailed(.webViewLoad(.contentProcessTerminated, webViewType: isFlow ? .flow : .main))
        errorReporter.capture(
            operation: "webview_process",
            error: CheckoutMonitoringError.webContentProcessTerminated,
            context: ["webview_type": isFlow ? "flow" : "main"]
        )

        switch WebContentProcessRecovery.action(
            isFlow: isFlow,
            didRetryMain: didRetryAfterProcessTermination,
            hasCurrentURL: currentURL != nil
        ) {
        case .closeFlow:
            closeFlow()
        case .reloadMain:
            guard let currentURL else { return }
            didRetryAfterProcessTermination = true
            let flowType = orderTypeForCurrentCheckoutLoad()
            analytics.updateFlowType(flowType)
            errorReporter.updateFlowType(flowType)
            loadingView.isHidden = false
            progressView.isHidden = false
            loadingLabel.text = GlomoPayStrings.recoveringCheckout
            webView.load(mainDocumentRequest(for: currentURL))
        case .reportMainFailure:
            deliverConnectionError(
                ConnectionError(
                    type: .unknown,
                    message: "The checkout WebView stopped unexpectedly.",
                    failedURL: currentURL
                ),
                page: .contentProcessTerminated
            )
        }
    }

    /// Leaving the SDK's own error screen is an error exit however it is done, while
    /// `onPaymentTerminate` keeps reporting the gesture it has always reported.
    private func closeSource(for source: TerminationSource) -> TerminationSource {
        guard source == .userDismiss, errorView != nil || flowErrorView != nil else { return source }
        return .connectionError
    }

    private static func closeTrigger(for source: TerminationSource) -> AnalyticsCloseTrigger {
        switch source {
        case .userDismiss: return .userDismiss
        case .programmatic: return .merchant
        case .connectionError: return .sdk
        }
    }
}

private enum CheckoutMonitoringError: Error {
    case webContentProcessTerminated
    case listenerReleased
}
#endif

/// Carries a fixed sentence to the error tracker. The reporter sends the type, never the message,
/// so this exists to name the event rather than to describe it.
private struct CheckoutNavigationError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
