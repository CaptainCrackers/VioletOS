// In-app Violet purchase rules, apart from how the WebView is drawn: when the sidebar offers Buy Violet,
// which TellViolet checkout URL opens, and how Stripe redirects, wallet popups, cancellations, and order
// confirmation pages are routed. Foundation only, so Tests/BuyVioletHost.swift checks all of it.
import Foundation

// MARK: sidebar visibility

/// Whether the sidebar shows the Buy Violet row.
/// Shown for a fresh install, when only the local emulator is paired, or after unpairing the last physical
/// Violet. Hidden whenever at least one physical Violet is paired, even while that phone is temporarily offline.
enum BuyVioletVisibility {
    /// Relay address used by the local VioletOS emulator (mirrors PhoneLink.emulatorRelay).
    static let emulatorRelay = "http://agent-relay.violet"

    static func isEmulator(relay: String, name: String) -> Bool {
        _ = name
        let trimmedRelay = relay.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmedRelay == emulatorRelay
    }

    static func isEmulator(_ phone: PairedPhone) -> Bool {
        isEmulator(relay: phone.relay, name: phone.name)
    }

    static func hasPairedPhysicalPhone(_ phones: [PairedPhone]) -> Bool {
        phones.contains { !isEmulator($0) }
    }

    static func shouldShow(phones: [PairedPhone]) -> Bool {
        !hasPairedPhysicalPhone(phones)
    }
}

// MARK: checkout configuration

enum BuyVioletCheckout {
    static let liveURL = URL(string: "https://tellviolet.com/")!
    static let cardFallbackURL = URL(string: "https://tellviolet.com/checkout/")!
    static let tellVioletHost = "tellviolet.com"

    /// Resolves the checkout entry URL. Ships pointing at TellViolet's live express checkout;
    /// allows `VIOLET_CHECKOUT_URL` only for TellViolet HTTPS routes or loopback test harnesses.
    static func entryURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        guard let raw = environment["VIOLET_CHECKOUT_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              isAllowedEntryURL(url) else {
            return liveURL
        }
        return url
    }

    static func isAllowedEntryURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return false }
        if scheme == "https" && host == tellVioletHost {
            return url.path.hasPrefix("/checkout")
        }
        if (scheme == "http" || scheme == "https") && (host == "127.0.0.1" || host == "localhost") {
            return true
        }
        return false
    }
}

// MARK: navigation, redirects, and browser handoff policy

enum BuyVioletNavigation {
    enum BrowserHandoffReason: Equatable {
        case walletOrPopup
        case externalLink
    }

    enum Action: Equatable {
        case allowInApp
        case openInBrowser(URL, reason: BrowserHandoffReason)
        case returnToCheckoutCancelled
        case block
    }

    enum PageState: Equatable {
        case checkout
        case stripeHosted
        case orderConfirmed
    }

    /// Hosts that require a full browser (Safari / Chrome) rather than an embedded WKWebView:
    /// Apple Pay / Apple ID, Google Pay / Google OAuth, and Stripe Link standalone flows.
    private static let browserRequiredWalletHosts: Set<String> = [
        "pay.google.com",
        "accounts.google.com",
        "apple.com",
        "www.apple.com",
        "appleid.apple.com",
        "idmsa.apple.com",
        "app.link.com",
        "link.com",
        "www.link.com",
    ]

    /// Legal/marketing paths on stripe.com that should open in the user's browser rather than replacing checkout.
    private static let stripeExternalPaths: [String] = [
        "/privacy",
        "/terms",
        "/legal",
        "/cookies",
        "/guides",
        "/contact",
        "/about",
    ]

    static func isWalletBrowserHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        if browserRequiredWalletHosts.contains(lower) { return true }
        return lower.hasSuffix(".apple.com") || lower.hasSuffix(".link.com")
    }

    static func isStripeHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "stripe.com"
            || lower.hasSuffix(".stripe.com")
            || lower.hasSuffix(".stripecdn.com")
            || lower == "m.stripe.network"
            || lower.hasSuffix(".stripe.network")
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "127.0.0.1" || lower == "localhost"
    }

    static func isTellVioletCheckoutPath(_ path: String) -> Bool {
        path == "/checkout"
            || path.hasPrefix("/checkout/")
            || path.hasPrefix("/checkout-express")
            || path.hasPrefix("/checkout-live")
            || path.hasPrefix("/checkout-embedded")
            || path.hasPrefix("/checkout-test")
    }

    static func isOrderConfirmationURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let path = url.path
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let hasCompleteQuery = query.contains { $0.name == "complete" && ($0.value == "1" || $0.value == "true") }

        if host == BuyVioletCheckout.tellVioletHost || isLoopbackHost(host) {
            if path == "/checkout-live/complete" || path == "/checkout-live/complete/" { return true }
            if (path == "/checkout-live/return" || path == "/checkout-live/return/") &&
                (query.contains { $0.name == "session_id" || $0.name == "payment_intent" } || query.isEmpty) {
                return true
            }
            if (path == "/checkout-test" || path == "/checkout-test/") && hasCompleteQuery { return true }
        }
        return false
    }

    static func pageState(for url: URL?) -> PageState {
        guard let url, let host = url.host?.lowercased() else { return .checkout }
        if isOrderConfirmationURL(url) { return .orderConfirmed }
        if isStripeHost(host) { return .stripeHosted }
        return .checkout
    }

    /// Decides how WKWebView should handle a navigation or popup request during in-app checkout.
    static func decide(
        url: URL,
        targetFrameIsMain: Bool,
        isNewWindow: Bool,
        previousURL: URL?,
        entryURL: URL = BuyVioletCheckout.liveURL
    ) -> Action {
        let scheme = url.scheme?.lowercased() ?? ""

        // Subframes (Stripe Elements, Link iframes, 3DS ACS iframes) must stay in-app.
        if !targetFrameIsMain && !isNewWindow {
            if ["https", "http", "about", "blob", "data"].contains(scheme) {
                return .allowInApp
            }
            return .block
        }

        if scheme == "mailto" {
            return .openInBrowser(url, reason: .externalLink)
        }

        guard let host = url.host?.lowercased(), !host.isEmpty else {
            return scheme == "about" ? .allowInApp : .block
        }

        let entryIsLoopback = entryURL.host.map(isLoopbackHost) ?? false
        let allowedScheme = scheme == "https" || (scheme == "http" && entryIsLoopback && isLoopbackHost(host))
        guard allowedScheme else {
            return .block
        }

        // Wallet / OAuth hosts that require the system browser (Apple Pay, Google Pay, Link standalone).
        if isWalletBrowserHost(host) {
            return .openInBrowser(url, reason: .walletOrPopup)
        }

        // Popups (window.open / target="_blank")
        if isNewWindow {
            if host == BuyVioletCheckout.tellVioletHost && isTellVioletCheckoutPath(url.path) {
                return .allowInApp
            }
            if entryIsLoopback && isLoopbackHost(host) {
                return .allowInApp
            }
            let reason: BrowserHandoffReason = isStripeHost(host) && !isStripeExternalLegal(host: host, path: url.path)
                ? .walletOrPopup
                : .externalLink
            return .openInBrowser(url, reason: reason)
        }

        // Loopback test harness
        if entryIsLoopback && isLoopbackHost(host) {
            if (url.path == "/" || url.path.isEmpty), let prevHost = previousURL?.host, isStripeHost(prevHost) {
                return .returnToCheckoutCancelled
            }
            return .allowInApp
        }

        // TellViolet checkout routes
        if host == BuyVioletCheckout.tellVioletHost {
            if isTellVioletCheckoutPath(url.path) {
                return .allowInApp
            }
            // Stripe Checkout's live cancel_url is https://tellviolet.com/.
            // Intercepting that return keeps the user in checkout with a clear cancellation notice.
            if (url.path == "/" || url.path.isEmpty),
               let prevHost = previousURL?.host, isStripeHost(prevHost) {
                return .returnToCheckoutCancelled
            }
            if entryURL == BuyVioletCheckout.liveURL && (url.path == "/" || url.path.isEmpty) {
                return .allowInApp
            }
            return .openInBrowser(url, reason: .externalLink)
        }

        // Stripe payment / checkout / 3DS routes
        if isStripeHost(host) {
            if isStripeExternalLegal(host: host, path: url.path) {
                return .openInBrowser(url, reason: .externalLink)
            }
            return .allowInApp
        }

        // 3DS / bank challenge redirects initiated from an active Stripe checkout session
        if let prevHost = previousURL?.host, isStripeHost(prevHost) {
            return .allowInApp
        }

        return .openInBrowser(url, reason: .externalLink)
    }

    private static func isStripeExternalLegal(host: String, path: String) -> Bool {
        let lowerHost = host.lowercased()
        guard lowerHost == "stripe.com" || lowerHost == "www.stripe.com" || lowerHost == "support.stripe.com" else {
            return false
        }
        if lowerHost == "support.stripe.com" { return true }
        let lowerPath = path.lowercased()
        return stripeExternalPaths.contains { lowerPath == $0 || lowerPath.hasPrefix($0 + "/") }
    }
}
