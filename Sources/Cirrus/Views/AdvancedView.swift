import SwiftUI
import WebKit

/// Kopia's own web interface, for settings Cirrus doesn't cover (policies, retention, maintenance).
struct AdvancedView: View {
    @Environment(BackupStore.self) private var store

    var body: some View {
        if let config = store.config {
            KopiaWebView(config: config)
                .frame(minWidth: 900, minHeight: 600)
        } else {
            Text("The backup engine isn't set up.")
                .font(Typo.mono(11))
                .foregroundStyle(Ink.black)
                .frame(minWidth: 400, minHeight: 200)
        }
    }
}

private struct KopiaWebView: NSViewRepresentable {
    let config: EngineConfig

    func makeCoordinator() -> Coordinator { Coordinator(config: config) }

    func makeNSView(context: Context) -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: config.baseURL))
        return view
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let config: EngineConfig
        init(config: EngineConfig) { self.config = config }

        func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                     completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPBasic,
               challenge.previousFailureCount == 0 {
                completionHandler(.useCredential,
                                  URLCredential(user: config.username, password: config.password, persistence: .forSession))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        }
    }
}
