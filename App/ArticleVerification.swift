import SwiftUI
import WebKit

struct ArticleVerificationRequest: Identifiable {
    let id = UUID()
    let url: URL
}

@MainActor private final class VerificationBrowser: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    @Published var ready = false
    @Published var message = "Complete the site’s check, then choose Use Article."
    private var successfulResponse = false
    private var attempts = VerificationAttempts()
    private var stopped = false

    init(url: URL) {
        let configuration = WKWebViewConfiguration()
        // Separate browser session; never export verification cookies to URLSession.
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.load(URLRequest(url: url))
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        ready = false
        successfulResponse = false
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard !stopped, let frame = action.targetFrame,
              VerificationNavigation.allows(action.request.url, isMainFrame: frame.isMainFrame) else {
            decisionHandler(.cancel); return
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if response.isForMainFrame {
            let http = response.response as? HTTPURLResponse
            let challenge = http?.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge"
            successfulResponse = http?.statusCode == 200 && !challenge
            if !attempts.record(isChallenge: challenge) {
                stopped = true; ready = false
                message = "Verification keeps restarting in this browser. Use Open in Browser to read the article in Safari."
                decisionHandler(.cancel)
                webView.stopLoading()
                return
            }
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { ready = successfulResponse }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !stopped else { return }
        ready = false; message = error.localizedDescription
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !stopped else { return }
        ready = false; message = error.localizedDescription
    }
    func capture(original: URL) async throws -> String {
        guard ready, let current = webView.url,
              current.host == original.host, current.path == original.path else {
            throw VerificationError.wrongPage
        }
        let result = try await webView.evaluateJavaScript("document.querySelector('#challenge-running, #challenge-stage') ? null : document.documentElement.outerHTML", in: nil, in: .defaultClient)
        guard ready, webView.url == current, let html = result as? String,
              !html.isEmpty, html.utf8.count <= 5 * 1024 * 1024 else { throw VerificationError.unavailable }
        return html
    }
}

private enum VerificationError: LocalizedError {
    case wrongPage, unavailable
    var errorDescription: String? {
        switch self {
        case .wrongPage: return "Finish verification and return to the original article before importing it."
        case .unavailable: return "The page is not ready to import. Try again after the article loads."
        }
    }
}

@MainActor struct ArticleVerification: View {
    let request: ArticleVerificationRequest
    let accept: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser: VerificationBrowser
    @State private var importing = false
    @State private var failure: String?
    init(request: ArticleVerificationRequest, accept: @escaping (String) async throws -> Void) {
        self.request = request; self.accept = accept
        _browser = StateObject(wrappedValue: VerificationBrowser(url: request.url))
    }
    var body: some View {
        NavigationStack {
            VStack {
                Text(request.url.host ?? "Website").font(.headline)
                Text(failure ?? browser.message).font(.caption).padding(.horizontal)
                VerificationWebView(webView: browser.webView)
                HStack {
                    Link("Open in Browser", destination: request.url)
                    Button(importing ? "Importing…" : "Use Article") {
                        importing = true; failure = nil
                        Task { @MainActor in
                            defer { importing = false }
                            do {
                                let html = try await browser.capture(original: request.url)
                                try await accept(html)
                                dismiss()
                            } catch { failure = error.localizedDescription }
                        }
                    }.disabled(!browser.ready || importing)
                }.padding()
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(importing) } }
        }
        .interactiveDismissDisabled(importing)
        .onDisappear { browser.webView.stopLoading() }
    }
}

#if os(iOS)
private struct VerificationWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
private struct VerificationWebView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif
