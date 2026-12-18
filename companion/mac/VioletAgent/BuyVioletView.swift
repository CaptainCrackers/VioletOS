// In-app Violet purchase pane: loads TellViolet's existing checkout inside the main area,
// keeps all payment collection in Stripe, handles redirects and wallet fallback, and hands off
// browser-required flows (such as Apple Pay in Safari or wallet popups) to the system browser.
import AppKit
import SwiftUI
import WebKit

struct BuyVioletPage: View {
    let entryURL: URL
    let openVioletTab: () -> Void

    @StateObject private var model: BuyVioletWebModel

    init(entryURL: URL = BuyVioletCheckout.entryURL(), openVioletTab: @escaping () -> Void = {}) {
        self.entryURL = entryURL
        self.openVioletTab = openVioletTab
        _model = StateObject(wrappedValue: BuyVioletWebModel(entryURL: entryURL))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let notice = model.notice {
                noticeBanner(notice)
            }
            ZStack {
                BuyVioletWebView(model: model)
                    .opacity(model.loadError == nil ? 1 : 0)

                if let error = model.loadError {
                    errorState(error)
                } else if model.isInitialLoad {
                    loadingState
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Violet.ground)
        .onAppear { model.startIfNeeded() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Shop Violet")
                    .font(Violet.text(14).weight(.medium))
                    .foregroundStyle(Violet.ink)
                Text(subtitle)
                    .font(Violet.text(11.5))
                    .foregroundStyle(Violet.inkSoft)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if model.canGoBack || model.pageState != .checkout {
                Button {
                    model.returnToStart()
                } label: {
                    Text("Restart")
                }
                .buttonStyle(Pill(height: 28))
                .help("Return to the start of Violet checkout")
            }
            Button {
                model.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(Pill(height: 28))
            .help("Reload checkout")
            .accessibilityLabel("Reload checkout")

            Button {
                model.openCurrentInBrowser()
            } label: {
                HStack(spacing: 5) {
                    Text("Open in browser")
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .semibold))
                }
            }
            .buttonStyle(Pill(height: 28))
            .help("Open checkout in your default browser (recommended for Apple Pay in Safari)")
        }
        .padding(.horizontal, 20)
        .padding(.top, 52)
        .padding(.bottom, 12)
        .background(Violet.ground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Violet.line).frame(height: 1)
        }
    }

    private var subtitle: String {
        switch model.pageState {
        case .checkout:
            return model.isLoading ? "Loading secure checkout…" : "Secure checkout via TellViolet and Stripe"
        case .stripeHosted:
            return "Completing payment securely on Stripe"
        case .orderConfirmed:
            return "Order confirmed"
        }
    }

    private func noticeBanner(_ notice: BuyVioletWebModel.Notice) -> some View {
        HStack(spacing: 10) {
            Image(systemName: notice.icon)
                .font(.system(size: 12.5))
                .foregroundStyle(notice.isProblem ? Violet.problemInk : Violet.inkSoft)
            Text(notice.text)
                .font(Violet.text(12.5))
                .foregroundStyle(Violet.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if notice.showsPairButton {
                Button("Open Violet tab") {
                    openVioletTab()
                }
                .buttonStyle(Pill(kind: .dark, height: 26))
            }
            if notice.showsBrowserButton {
                Button("Open in browser") {
                    model.openCurrentInBrowser()
                }
                .buttonStyle(Pill(height: 26))
            }
            Button {
                model.dismissNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Violet.inkSoft)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notice")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(notice.isProblem ? Violet.problemTile : Violet.fill)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Violet.line).frame(height: 1)
        }
    }

    private var loadingState: some View {
        VStack(spacing: 14) {
            AgentRing(mode: .load).frame(width: 34, height: 34)
            Text("Loading TellViolet checkout…")
                .font(Violet.text(13.5))
                .foregroundStyle(Violet.inkSoft)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Violet.ground)
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 16) {
            Text("Couldn’t load checkout")
                .font(Violet.display(24))
                .foregroundStyle(Violet.ink)
            Text(message)
                .font(Violet.text(13.5))
                .foregroundStyle(Violet.inkSoft)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            HStack(spacing: 8) {
                Button("Try again") { model.reload() }
                    .buttonStyle(Pill(kind: .dark, height: 34))
                Button("Open in browser") { model.openCurrentInBrowser() }
                    .buttonStyle(Pill(height: 34))
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Violet.ground)
    }
}

final class BuyVioletWebModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    struct Notice: Equatable {
        let icon: String
        let text: String
        var isProblem = false
        var showsBrowserButton = false
        var showsPairButton = false
    }

    let entryURL: URL
    @Published var isLoading = true
    @Published var isInitialLoad = true
    @Published var canGoBack = false
    @Published var currentURL: URL
    @Published var pageState: BuyVioletNavigation.PageState = .checkout
    @Published var loadError: String?
    @Published var notice: Notice?

    fileprivate weak var webView: WKWebView?
    private var started = false
    private var previousURL: URL?

    init(entryURL: URL) {
        self.entryURL = entryURL
        self.currentURL = entryURL
        super.init()
    }

    func startIfNeeded() {
        guard !started, let webView else { return }
        started = true
        load(entryURL, in: webView)
    }

    func reload() {
        loadError = nil
        if let webView {
            if webView.url == nil {
                load(entryURL, in: webView)
            } else {
                isLoading = true
                webView.reload()
            }
        }
    }

    func returnToStart() {
        loadError = nil
        notice = nil
        guard let webView else { return }
        load(entryURL, in: webView)
    }

    func dismissNotice() {
        notice = nil
    }

    func openCurrentInBrowser() {
        let target: URL
        if pageState == .orderConfirmed {
            target = currentURL
        } else if let host = currentURL.host?.lowercased(),
                  host == BuyVioletCheckout.tellVioletHost || BuyVioletNavigation.isStripeHost(host) {
            target = currentURL
        } else {
            target = entryURL
        }
        NSWorkspace.shared.open(target)
    }

    private func load(_ url: URL, in webView: WKWebView) {
        isLoading = true
        loadError = nil
        currentURL = url
        pageState = BuyVioletNavigation.pageState(for: url)
        webView.load(URLRequest(url: url))
    }

    // MARK: WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let isMain = navigationAction.targetFrame?.isMainFrame ?? false
        let isNewWindow = navigationAction.targetFrame == nil
        let action = BuyVioletNavigation.decide(
            url: url,
            targetFrameIsMain: isMain,
            isNewWindow: isNewWindow,
            previousURL: previousURL ?? webView.url,
            entryURL: entryURL
        )

        switch action {
        case .allowInApp:
            if isNewWindow {
                load(url, in: webView)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        case .openInBrowser(let target, let reason):
            NSWorkspace.shared.open(target)
            if reason == .walletOrPopup {
                notice = Notice(
                    icon: "safari",
                    text: "Opened in your browser so Stripe can finish wallet authentication.",
                    showsBrowserButton: false
                )
            }
            decisionHandler(.cancel)
        case .returnToCheckoutCancelled:
            notice = Notice(
                icon: "arrow.uturn.backward.circle",
                text: "Checkout was cancelled. You were not charged.",
                showsBrowserButton: false
            )
            load(entryURL, in: webView)
            decisionHandler(.cancel)
        case .block:
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        loadError = nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let url = webView.url {
            previousURL = currentURL
            currentURL = url
            pageState = BuyVioletNavigation.pageState(for: url)
        }
        canGoBack = webView.canGoBack
        isInitialLoad = false
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        isInitialLoad = false
        canGoBack = webView.canGoBack
        if let url = webView.url {
            currentURL = url
            pageState = BuyVioletNavigation.pageState(for: url)
            if pageState == .orderConfirmed {
                notice = Notice(
                    icon: "checkmark.circle",
                    text: "Order confirmed. Once your Violet arrives, pair it from the Violet tab.",
                    showsPairButton: true
                )
            }
        }
        checkExpressWalletFallback(in: webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleLoadError(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleLoadError(error)
    }

    private func handleLoadError(_ error: Error) {
        let nsError = error as NSError
        // Ignore expected cancellations (such as redirects or browser handoffs).
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        isLoading = false
        isInitialLoad = false
        loadError = error.localizedDescription
    }

    /// Reads the existing `#status` element text on TellViolet's express checkout page (without mutating
    /// Stripe's DOM or payment form) so that if express wallets are unavailable in WKWebView, we surface
    /// a helpful hint to continue with card below or open in Safari for Apple Pay.
    private func checkExpressWalletFallback(in webView: WKWebView) {
        guard pageState == .checkout,
              let path = webView.url?.path,
              path.hasPrefix("/checkout-express") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self, weak webView] in
            guard let self, let webView, self.pageState == .checkout, self.notice == nil else { return }
            webView.evaluateJavaScript("document.querySelector('#status')?.textContent || ''") { [weak self] value, _ in
                guard let self, let text = value as? String,
                      text.localizedCaseInsensitiveContains("unavailable") else { return }
                DispatchQueue.main.async {
                    if self.notice == nil && self.pageState == .checkout {
                        self.notice = Notice(
                            icon: "creditcard",
                            text: "Express wallets aren’t available in this window. Use “Continue with card” below, or open in Safari for Apple Pay.",
                            showsBrowserButton: true
                        )
                    }
                }
            }
        }
    }

    // MARK: WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        let action = BuyVioletNavigation.decide(
            url: url,
            targetFrameIsMain: false,
            isNewWindow: true,
            previousURL: webView.url,
            entryURL: entryURL
        )
        switch action {
        case .allowInApp:
            load(url, in: webView)
        case .openInBrowser(let target, let reason):
            NSWorkspace.shared.open(target)
            if reason == .walletOrPopup {
                notice = Notice(
                    icon: "safari",
                    text: "Opened in your browser so Stripe can finish wallet authentication.",
                    showsBrowserButton: false
                )
            }
        case .returnToCheckoutCancelled:
            load(entryURL, in: webView)
        case .block:
            break
        }
        return nil
    }
}

private struct BuyVioletWebView: NSViewRepresentable {
    @ObservedObject var model: BuyVioletWebModel

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = model
        webView.uiDelegate = model
        webView.allowsBackForwardNavigationGestures = true
        webView.setValue(false, forKey: "drawsBackground")
        model.webView = webView
        model.startIfNeeded()
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if model.webView !== webView {
            model.webView = webView
            model.startIfNeeded()
        }
    }
}
