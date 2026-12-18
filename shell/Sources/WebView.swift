import SwiftUI
import WebKit
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Another app's job: Safari for a link that is not the engine's (and the Workspace on macOS, so this file
/// type-checks on a Mac that has no iOS SDK).
enum External {
    static func open(_ url: URL) {
        #if os(iOS)
        UIApplication.shared.open(url)
        #elseif os(macOS)
        NSWorkspace.shared.open(url)
        #endif
    }
}

/// The web client in a WKWebView: one coordinator on both platforms, a thin representable on each.
///
/// Pages on the engine's host stay in the app; any other link opens in Safari. The cookie store is WKWebView's
/// persistent default, so the engine's session cookie (docs/plans/ipad/02-engine-remote.md §2.4) behaves exactly as
/// it does in Safari.
#if os(iOS)
struct WebView: UIViewRepresentable {
    let url: URL

    func makeCoordinator() -> WebCoordinator { WebCoordinator() }

    func makeUIView(context: Context) -> WKWebView {
        WebCoordinator.makeWebView(url: url, coordinator: context.coordinator)
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#elseif os(macOS)
struct WebView: NSViewRepresentable {
    let url: URL

    func makeCoordinator() -> WebCoordinator { WebCoordinator() }

    func makeNSView(context: Context) -> WKWebView {
        WebCoordinator.makeWebView(url: url, coordinator: context.coordinator)
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#endif

final class WebCoordinator: NSObject, WKNavigationDelegate {
    static func makeWebView(url: URL, coordinator: WebCoordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        #endif
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = coordinator
        view.allowsBackForwardNavigationGestures = true
        view.load(URLRequest(url: url))
        return view
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else {
            decisionHandler(.cancel)
            return
        }
        let web = scheme == "https" || scheme == "http"
        let onEngine = web && url.host == ServerSettings.engineURL.host
        if onEngine {
            if navigationAction.targetFrame == nil && navigationAction.navigationType == .linkActivated {
                // a link on the engine's page that asked for a new window: show it here instead
                webView.load(navigationAction.request)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        } else {
            // another site, another scheme, a mailto: never the app's
            decisionHandler(.cancel)
            External.open(url)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // the engine not answering (the Pi is off, the iPad is away): say so in plain words
        if (error as NSError).code == NSURLErrorCancelled { return }
        let engine = ServerSettings.engineURL
        let html = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>body{font:-apple-system-body;margin:2em;color:#1b1a18}h1{font-size:1.3em}</style></head>
        <body><h1>\(engine.host ?? "The engine") is not answering</h1>
        <p>Check that the Form Studio engine is running and that this device is on its network.</p>
        <p><a href="\(engine.absoluteString)">Reload</a></p></body></html>
        """
        webView.loadHTMLString(html, baseURL: engine)
    }
}
