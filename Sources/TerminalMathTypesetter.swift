import CoreGraphics
import Foundation
import ImageIO
import WebKit

@MainActor
final class TerminalMathTypesetter: NSObject, WKNavigationDelegate {
    static let shared = TerminalMathTypesetter()

    /// The raster is independent of the screen backing scale. Divide its dimensions
    /// by this value to get em units, then apply the terminal's current font size.
    static let pixelsPerEm = 32

    private var webView: WKWebView?
    private var startupWaiters: [CheckedContinuation<WKWebView, Error>] = []

    func render(tex: String, display: Bool) async throws -> CGImage {
        guard !tex.isEmpty, tex.utf8.count <= 8192 else { throw TypesettingError.invalidSource }
        try Task.checkCancellation()
        let page = try await renderer()
        try Task.checkCancellation()
        let value = try await page.callAsyncJavaScript(
            "return await window.cmuxTypeset(tex, display, pixelsPerEm)",
            arguments: ["tex": tex, "display": display, "pixelsPerEm": Self.pixelsPerEm],
            in: nil,
            contentWorld: .page
        )
        try Task.checkCancellation()
        guard let encoded = value as? String, let data = Data(base64Encoded: encoded),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw TypesettingError.invalidBitmap
        }
        return image
    }

    private func renderer() async throws -> WKWebView {
        if let webView {
            if startupWaiters.isEmpty { return webView }
            return try await withCheckedThrowingContinuation { startupWaiters.append($0) }
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        for name in ["render", "tex-svg"] {
            guard let url = Bundle.main.url(forResource: name, withExtension: "js", subdirectory: "terminal-math") else {
                throw TypesettingError.missingResource(name)
            }
            let source = try String(contentsOf: url, encoding: .utf8)
            configuration.userContentController.addUserScript(
                WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
            )
        }
        let page = WKWebView(frame: .zero, configuration: configuration)
        page.navigationDelegate = self
        webView = page
        // No file:// base or read-access grant. Only the two native user scripts
        // execute; the page can decode in-memory SVG images but cannot fetch assets.
        return try await withCheckedThrowingContinuation { continuation in
            startupWaiters.append(continuation)
            page.loadHTMLString("""
                <!doctype html><html><head><meta charset="utf-8">
                <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
                </head><body></body></html>
                """, baseURL: nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishLoading(webView, error: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishLoading(webView, error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoading(webView, error: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishLoading(webView, error: TypesettingError.rendererTerminated)
    }

    private func finishLoading(_ page: WKWebView, error: Error?) {
        guard page === webView else { return }
        if let error {
            webView = nil
            for waiter in startupWaiters { waiter.resume(throwing: error) }
        } else {
            for waiter in startupWaiters { waiter.resume(returning: page) }
        }
        startupWaiters.removeAll()
    }

    private enum TypesettingError: LocalizedError {
        case invalidSource, invalidBitmap, rendererTerminated, missingResource(String)

        var errorDescription: String? {
            switch self {
            case .invalidSource: return "TeX must contain between 1 and 8192 UTF-8 bytes."
            case .invalidBitmap: return "The TeX renderer returned an invalid image."
            case .rendererTerminated: return "The TeX rendering process terminated."
            case .missingResource(let name): return "Missing bundled TeX resource: \(name).js."
            }
        }
    }
}
