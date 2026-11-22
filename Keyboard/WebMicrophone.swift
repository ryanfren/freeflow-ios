import WebKit

// Adapted from InPlace (MIT, github.com/plotarmordev/inplace-dictation-keyboard):
// DictationCore/Sources/DictationCore/WebMicrophone.swift and MicEvent.swift.

/// What the capture page reports back to native code.
enum MicEvent: Equatable {
    /// The page has loaded and can be asked to open the microphone.
    case ready
    /// The microphone is open; audio chunks follow at `sampleRate`.
    case live(sampleRate: Double)
    /// A chunk of 16-bit little-endian mono PCM and its peak amplitude (0...1).
    case audio(pcm: Data, level: Float)
    /// The microphone was released, by request or because of `reason`.
    case ended(reason: String)

    /// Decodes a script message body; returns `nil` for anything malformed.
    init?(message body: Any) {
        guard let body = body as? [String: Any] else { return nil }
        if let encoded = body["pcm"] as? String {
            guard let pcm = Data(base64Encoded: encoded), !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { return nil }
            self = .audio(pcm: pcm, level: (body["level"] as? NSNumber)?.floatValue ?? 0)
            return
        }
        switch body["state"] as? String {
        case "ready":
            self = .ready
        case "live":
            guard let rate = (body["rate"] as? NSNumber)?.doubleValue, rate > 0 else { return nil }
            self = .live(sampleRate: rate)
        case "ended":
            self = .ended(reason: body["reason"] as? String ?? "unknown")
        default:
            return nil
        }
    }
}

/// Captures the microphone through a `WKWebView`.
///
/// A keyboard extension cannot run an audio engine of its own, but WebKit records in its
/// own helper processes under the containing app's microphone permission. The page behind
/// `webView` opens the microphone with `getUserMedia` and streams PCM back as `MicEvent`s.
///
/// `webView` has no visible content. The owner must keep it in an on-screen view hierarchy,
/// because WebKit pauses capture for pages that are not visible.
@MainActor
final class WebMicrophone {
    let webView: WKWebView
    var onEvent: ((MicEvent) -> Void)?

    private let bridge = Bridge()

    init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        #if targetEnvironment(simulator)
        // In the simulator WebKit gives pages a synthetic test tone instead of the Mac's
        // microphone unless its mock capture devices are switched off.
        if configuration.preferences.responds(to: NSSelectorFromString("_setMockCaptureDevicesEnabled:")) {
            configuration.preferences.setValue(false, forKey: "mockCaptureDevicesEnabled")
        }
        #endif
        // The page starts its AudioContext from script, without a touch.
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // Serving the page from a custom scheme makes it a secure context, which
        // `getUserMedia` and audio worklets require, without any network access.
        configuration.setURLSchemeHandler(bridge, forURLScheme: Bridge.scheme)
        configuration.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: "mic")
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.uiDelegate = bridge
        webView.navigationDelegate = bridge
        bridge.receive = { [weak self] in self?.onEvent?($0) }
        webView.load(URLRequest(url: Bridge.page))
    }

    func open() {
        webView.evaluateJavaScript("void Mic.open()")
    }

    func close() {
        webView.evaluateJavaScript("Mic.close()")
    }

    /// A file of the capture page, bundled in the extension's `Web` folder.
    nonisolated static func resource(_ name: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: nil, subdirectory: "Web")
    }
}

/// The WebKit-facing half of `WebMicrophone`. WebKit retains its handlers, so they live in a
/// separate object to avoid a reference cycle with the web view's owner.
private final class Bridge: NSObject, WKURLSchemeHandler, WKScriptMessageHandlerWithReply, WKUIDelegate, WKNavigationDelegate {
    static let scheme = "freeflow-mic"
    static let page = URL(string: "\(scheme)://page/mic.html")!

    var receive: ((MicEvent) -> Void)?

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url,
              let file = WebMicrophone.resource(url.lastPathComponent),
              let body = try? Data(contentsOf: file)
        else { return task.didFailWithError(URLError(.fileDoesNotExist)) }
        let type = file.pathExtension == "html" ? "text/html" : "text/javascript"
        task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: body.count, textEncodingName: "utf-8"))
        task.didReceive(body)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    /// The reply doubles as the acknowledgement the page uses to detect a stalled keyboard.
    @MainActor
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
        if let event = MicEvent(message: message.body) { receive?(event) }
        return (nil, nil)
    }

    @MainActor
    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        // The system-level microphone permission still applies; this only skips the
        // per-page prompt, and only for our own page.
        origin.protocol == Self.scheme && type == .microphone ? .grant : .deny
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        receive?(.ended(reason: "web-process-terminated"))
        webView.load(URLRequest(url: Self.page))
    }
}
