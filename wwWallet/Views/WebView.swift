//
//  WebView.swift
//  wwWallet
//
//  Created by Jens Utbult on 2024-11-29.
//

import SwiftUI
@preconcurrency import WebKit
import OSLog

struct WebView: UIViewRepresentable {

    static let isSecureTextEntry = "__isSecureTextEntry__"

    let url: URL
    let model: BridgeModel

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url, model: model)
    }
    
    @MainActor
    class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {

        var url: URL {
            didSet {
                pendingCallback = nil
                proximity.stop()
            }
        }
        let model: BridgeModel
        private var pendingCallback: URL?
        let proximity = ProximityBridge()
        
        private let log = Logger(with: Coordinator.self)

        init(url: URL, model: BridgeModel) {
            self.url = url
            self.model = model
        }
        
        lazy var wkWebView: WKWebView = {
            let ucc = WKUserContentController()

            ucc.addUserScript(.sharedScript!)

            ucc.addUserScript(.bundledScript(named: "Bridge", ["isLocked": "\(Lock.isLocked)"])!)

            // Webauthn
            ucc.addPageHandler(named: "__webauthn_create_interface__") { [weak self] message in
                return try await self?.model.didReceiveCreate(message)
            }

            ucc.addPageHandler(named: "__webauthn_get_interface__") { [weak self] message in
                return try await self?.model.didReceiveGet(message)
            }

            ucc.addPageHandler(named: "__login_status_changed__") { [weak self] message in
                if message.frameInfo.isMainFrame, message.body as? String == "locked" {
                    self?.proximity.stop()
                }
                return try await self?.model.loginStatusChanged(message)
            }

            // Scan Physical ID (FaceTec). Fire-and-forget from the JS side; result
            // (credentialOfferURI) is fed back via model.loadURLCallback on success.
            ucc.addPageHandler(named: "__startScanPhysicalId__") { [weak self] message in
                return try await self?.model.startScanPhysicalId(message)
            }

            ucc.addUserScript(.nativeWrapperScript!)

            ucc.addPageHandler(named: "__proximity__") { [weak self] message in
                guard let self else { throw CancellationError() }
                return try proximity.handle(message, host: url.host)
            }

            let configuration = WKWebViewConfiguration()
            configuration.limitsNavigationsToAppBoundDomains = true
            configuration.userContentController = ucc

            let wkWebView = WKWebView(frame: .zero, configuration: configuration)

            model.loadURLCallback = { [weak self] url, asCallback in
                guard let self else { return }
                pendingCallback = asCallback ? url : nil
                if !asCallback {
                    wkWebView.load(URLRequest(url: url))
                } else if !wkWebView.isLoading {
                    openPendingCallback(in: wkWebView)
                }
            }

            let request = URLRequest(url: url)

            wkWebView.isInspectable = true
            wkWebView.navigationDelegate = self
            wkWebView.uiDelegate = self
            wkWebView.load(request)

            return wkWebView
        }()
        

        // A cold launch can redirect the wallet root to its tenant before the callback.
        private func openPendingCallback(in webView: WKWebView) {
            guard let link = pendingCallback, let page = webView.url, page.host == url.host,
                  let target = Self.callbackURL(for: link, on: page) else { return }

            pendingCallback = nil
            webView.load(URLRequest(url: target))
        }

        nonisolated static func callbackURL(for link: URL, on page: URL) -> URL? {
            guard var target = URLComponents(url: page, resolvingAgainstBaseURL: false),
                  let source = URLComponents(url: link, resolvingAgainstBaseURL: false) else { return nil }

            let path = target.percentEncodedPath.split(separator: "/")
            if let id = path.firstIndex(of: "id"), id + 1 < path.count {
                target.percentEncodedPath = "/" + path.prefix(id + 2).joined(separator: "/") + "/cb"
            } else {
                target.percentEncodedPath = "/cb"
            }
            target.percentEncodedQuery = source.percentEncodedQuery
            target.fragment = nil
            return target.url
        }

        // MARK: WKNavigationDelegate

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            proximity.stop()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            proximity.stop()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            openPendingCallback(in: webView)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void)
        {
            if let url = navigationAction.request.url {

                log.info("Decide Policy for URL: \(url)")

                // Open all foreign web pages and app schemes like "eid" for the AusweisApp
                // externally. Only wwWallet code is allowed inside the app.
                if url.scheme != self.url.scheme || url.host != self.url.host {
                    UIApplication.shared.open(url)

                    return decisionHandler(.cancel)
                }
            }

            decisionHandler(.allow)
        }


        // MARK: WKUIDelegate

        func webView(
            _ webView: WKWebView,
            runJavaScriptAlertPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo
        ) async {
            await withCheckedContinuation { continuation in
                let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)

                alert.addAction(.init(title: NSLocalizedString("Ok", comment: ""), style: .default) { _ in
                    continuation.resume()
                })

                webView.window?.rootViewController?.top.present(alert, animated: true)
            }
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptTextInputPanelWithPrompt prompt: String,
            defaultText: String?,
            initiatedByFrame frame: WKFrameInfo
        ) async -> String? {
            await withCheckedContinuation { continuation in
                let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)

                alert.addAction(.init(title: NSLocalizedString("Ok", comment: ""), style: .default) { _ in
                    continuation.resume(returning: alert.textFields?.first?.text)
                })

                alert.addAction(.init(title: NSLocalizedString("Cancel", comment: ""), style: .cancel) { _ in
                    continuation.resume(returning: nil)
                })

                alert.addTextField { tf in
                    if defaultText == WebView.isSecureTextEntry {
                        tf.isSecureTextEntry = true
                    }
                    else {
                        tf.placeholder = defaultText
                    }
                }

                webView.window?.rootViewController?.top.present(alert, animated: true)
            }
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptConfirmPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo
        ) async -> Bool {
            await withCheckedContinuation { continuation in
                let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)

                alert.addAction(.init(title: NSLocalizedString("Ok", comment: ""), style: .default) { _ in
                    continuation.resume(returning: true)
                })

                alert.addAction(.init(title: NSLocalizedString("Cancel", comment: ""), style: .cancel) { _ in
                    continuation.resume(returning: false)
                })

                webView.window?.rootViewController?.top.present(alert, animated: true)
            }
        }
    }
    
    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.proximity.stop()
    }

    func makeUIView(context: Context) -> WKWebView {
        return context.coordinator.wkWebView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        webView.uiDelegate = context.coordinator

        // When the host changes, update the coordinator and reload the web page.
        if url.host != context.coordinator.url.host {
            context.coordinator.url = url

            if webView.url?.host != url.host {
                webView.load(URLRequest(url: url))
            }
        }
    }
}
