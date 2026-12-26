import SwiftUI
import WebKit

@available(iOS 17.0, *)
struct LoginWebView: UIViewRepresentable {
    @ObservedObject var coordinator: LoginCoordinator

    func makeUIView(context: Context) -> WKWebView {
        coordinator.webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // The coordinator owns navigation and keeps the view alive across scene changes.
    }
}
