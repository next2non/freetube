import Combine
import SwiftUI
import WebKit

/// A user-operated first-party YouTube page in an isolated, account-free store.
/// No credentials, fabricated tokens, injected scripts or automatic challenge solving.
@available(iOS 17.0, *)
@MainActor
final class GuestSessionCoordinator: NSObject, ObservableObject, WKNavigationDelegate {
    @Published private(set) var canSave = false
    @Published private(set) var message: String?
    @Published private(set) var isSaving = false

    private(set) lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.allowsBackForwardNavigationGestures = true
        if let url = URL(string: "https://www.youtube.com/") {
            view.load(URLRequest(url: url))
        }
        return view
    }()

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        canSave = false
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url else { return }
        canSave = isGuestLanding(url)
        message = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        canSave = false
        if (error as NSError).code != NSURLErrorCancelled {
            message = "Could not open YouTube. Check your connection and try again."
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Let ordinary page subframes load normally. Restrict main-frame
        // navigation to YouTube and Google's dedicated consent page.
        guard navigationAction.targetFrame?.isMainFrame != false else {
            decisionHandler(.allow)
            return
        }
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let host = url.host?.lowercased()
        let isConsentPage = url.scheme?.lowercased() == "https"
            && host == "consent.google.com"
            && url.user == nil && url.password == nil
            && (url.port == nil || url.port == 443)
        if ExtractorSessionCookie.isYouTubeSource(url.absoluteString) || isConsentPage {
            decisionHandler(.allow)
        } else {
            message = "This page requires leaving guest mode. If YouTube requires account verification, use the normal sign-in option."
            decisionHandler(.cancel)
        }
    }

    private func isGuestLanding(_ url: URL) -> Bool {
        guard ExtractorSessionCookie.isYouTubeSource(url.absoluteString),
              let host = url.host?.lowercased(),
              ["youtube.com", "www.youtube.com", "m.youtube.com"].contains(host) else { return false }
        let path = url.path.lowercased()
        return !["/signin", "/account", "/consent", "/verify"].contains { path.hasPrefix($0) }
    }

    func save() async -> Bool {
        guard canSave, !isSaving, AuthState.shared.status == .loggedOut else { return false }
        isSaving = true
        defer { isSaving = false }
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        guard AuthState.shared.status == .loggedOut,
              let currentURL = webView.url,
              isGuestLanding(currentURL),
              !ExtractorSessionCookie.containsAccountCookies(cookies) else {
            message = "Only a signed-out YouTube session can be saved here."
            return false
        }
        guard CookieStore.shared.storeGuestSession(from: cookies) else {
            message = "No guest visitor or consent session was available yet. Complete any consent prompt and try again."
            return false
        }
        return true
    }
}

@available(iOS 17.0, *)
private struct GuestSessionWebView: UIViewRepresentable {
    let coordinator: GuestSessionCoordinator

    func makeUIView(context: Context) -> WKWebView { coordinator.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

@available(iOS 17.0, *)
struct GuestSessionScreen: View {
    @StateObject private var coordinator = GuestSessionCoordinator()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text("Complete any consent or guest verification on YouTube without signing in. Then tap Use guest session.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                if let message = coordinator.message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                }
                GuestSessionWebView(coordinator: coordinator)
            }
            .navigationTitle("Guest session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Use guest session") {
                        Task {
                            if await coordinator.save() { dismiss() }
                        }
                    }
                    .disabled(!coordinator.canSave || coordinator.isSaving)
                }
            }
        }
    }
}
