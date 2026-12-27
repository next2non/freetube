import Foundation
import Combine
import WebKit
import OSLog

/// Drives the `WKWebView`-based login flow per CLAUDE.md §9.
/// - Loads `accounts.google.com`.
/// - Watches for redirects to `youtube.com` after sign-in.
/// - Reads cookies from `WKWebsiteDataStore.default().httpCookieStore`.
/// - Verifies all required cookies (`SAPISID`, `__Secure-3PAPISID`, `LOGIN_INFO`, `SID`, `HSID`,
///   `SSID`, `APISID`) are present before storing the cookie header in Keychain.
@available(iOS 17.0, *)
@MainActor
final class LoginCoordinator: NSObject, ObservableObject, WKNavigationDelegate {
    enum State: Equatable {
        case idle
        case loading
        case awaitingCredentials
        case verifying
        case succeeded
        case failed(String)
    }

    @Published private(set) var state: State = .idle

    func resetState() {
        state = .idle
    }

    private let log = AppLog(subsystem: "com.leshko.freetube", category: "LoginCoordinator")
    private let session = SessionManager.shared

    /// Start URL that tells Google "this is a YouTube sign-in" via the `service=youtube` and
    /// `continue=youtube.com/signin?...` parameters. Without these, accounts.google.com just
    /// returns to `myaccount.google.com` after successful login and never visits YouTube — so
    /// no YouTube cookies (SAPISID, LOGIN_INFO, etc.) are ever set in the WKWebView's data
    /// store, and the login flow silently captures nothing. Forcing the post-login bounce to
    /// `youtube.com` is the same trick yt-dlp / NewPipe / Invidious use for browser-based auth.
    static let startURL: URL = {
        var components = URLComponents(string: "https://accounts.google.com/ServiceLogin")!
        components.queryItems = [
            URLQueryItem(name: "service", value: "youtube"),
            URLQueryItem(name: "uilel", value: "3"),
            URLQueryItem(name: "passive", value: "true"),
            URLQueryItem(name: "continue", value: "https://www.youtube.com/signin?action_handle_signin=true&next=%2F")
        ]
        return components.url!
    }()
    static let signedInHostFragment = "youtube.com"

    /// Fallback URL to load if we detect Google sign-in completed but the redirect to YouTube
    /// didn't happen automatically (some accounts land on `myaccount.google.com` after sign-in).
    /// Loading youtube.com directly causes YouTube's edge to set its session cookies (SAPISID,
    /// LOGIN_INFO, …) for the now-authenticated Google session.
    static let youTubeLandingURL = URL(string: "https://www.youtube.com/")!

    /// One web view and ephemeral cookie store for the entire presentation. SwiftUI can
    /// remount its representable when returning from Mail; never start navigation again.
    private(set) lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.load(URLRequest(url: Self.startURL))
        return view
    }()
    private var cookieCheckInProgress = false
    private var hasRedirectedToYouTube = false
    private var lastFinishedURL: URL?

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        lastFinishedURL = webView.url
        handleNavigation(to: webView.url, in: webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // If iOS actually terminates WebKit, restore its last page rather than starting
        // from scratch. A Google challenge may still require restarting if it expired.
        if let url = webView.url ?? lastFinishedURL {
            webView.load(URLRequest(url: url))
        }
    }

    func handleNavigation(to url: URL?, in webView: WKWebView) {
        guard let url, let host = url.host?.lowercased(), state != .succeeded else { return }
        log.info("[login] navigation finished on host=\(host, privacy: .public)")
        if host == "youtube.com" || host.hasSuffix(".youtube.com") {
            guard !cookieCheckInProgress else { return }
            cookieCheckInProgress = true
            Task { await captureCookies(from: webView) }
        } else if host == "myaccount.google.com",
                  !hasRedirectedToYouTube {
            // Only the actual account landing page is a safe post-login signal.
            // CheckCookie and /b/ routes may belong to the verification challenge.
            hasRedirectedToYouTube = true
            webView.load(URLRequest(url: Self.youTubeLandingURL))
        } else {
            state = .awaitingCredentials
        }
    }

    private func captureCookies(from webView: WKWebView) async {
        defer { cookieCheckInProgress = false }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        // Cookies can arrive shortly after didFinish. Leave the page usable while waiting.
        for attempt in 0..<5 {
            let cookies = await store.allCookies()
            guard let host = webView.url?.host?.lowercased(),
                  host == "youtube.com" || host.hasSuffix(".youtube.com") else { return }
            if let header = CookieStore.shared.makeHeader(from: cookies) {
                state = .verifying
                await session.signIn(with: header, cookies: cookies)
                state = .succeeded
                return
            }
            if attempt < 4 { try? await Task.sleep(for: .milliseconds(400)) }
        }
        state = .awaitingCredentials
        log.notice("[login] waiting for completed sign-in")
    }

    /// Wipe WKWebView data store at sign-out time (called from `AccountViewModel.signOut`).
    static func clearWebData() async {
        let types: Set<String> = [
            WKWebsiteDataTypeCookies,
            WKWebsiteDataTypeLocalStorage,
            WKWebsiteDataTypeSessionStorage,
            WKWebsiteDataTypeIndexedDBDatabases,
            WKWebsiteDataTypeWebSQLDatabases
        ]
        await WKWebsiteDataStore.default()
            .removeData(ofTypes: types, modifiedSince: .distantPast)
    }
}
