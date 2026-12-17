import SwiftUI
import WebKit

@MainActor
final class BrowserPage: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let target: WebTarget
    @Published var search: String
    @Published private(set) var location: URL?
    @Published private(set) var loading = false
    @Published private(set) var page: WKWebView?
    @Published private(set) var error: String?
    @Published private(set) var needsCheck = false
    @Published private(set) var zoom = 1.0
    @Published private(set) var canGoBack = false
    @Published var videoTitle = "" { didSet { clearVideo() } }
    @Published private(set) var videoMatch: VideoResult?
    @Published private(set) var videoStatus: String?
    @Published private(set) var checkingVideo = false
    private var expectedWatch: URL?
    private var videoToken = UUID()
    private let loadRequest: (WKWebView, URLRequest) -> WKNavigation?

    @Published private(set) var evidence: String?
    private var observation = UUID()

    private(set) var navigationID: UUID?
    private var requested: WKNavigation?
    private(set) var verifiedEvidence: (url: URL, summary: String)?
    private(set) var reading = false

    func relinquish() {
        clearVideo()
        navigationID = nil
        requested = nil
        invalidateEvidence()
    }

    func readValues() {
        guard let view = page, let source = view.url, !loading, !needsCheck,
              error == nil, !WebTarget.humanCheck(source, title: view.title) else { return }
        let token = UUID()
        observation = token
        reading = true
        verifiedEvidence = nil
        evidence = nil
        view.evaluateJavaScript("document.body?.innerText.slice(0,50000) ?? ''", in: nil,
                                in: .defaultClient) { [weak self, weak view] result in
            guard let self, let view, self.page === view, view.url == source,
                  token == self.observation, !self.loading, !self.needsCheck else { return }
            self.reading = false
            guard case .success(let raw) = result, let text = raw as? String else {
                self.evidence = "Page text unavailable."
                return
            }
            let values = PageEvidence.values(for: self.target, url: source, title: view.title ?? "", text: text)
            let time = Date.now.formatted(date: .omitted, time: .standard)
            self.evidence = values.isEmpty ? "No matching values found. Review this page." :
                time + " · Page mentions " + values.joined(separator: " · ")
            if !values.isEmpty, let summary = self.evidence {
                self.verifiedEvidence = (source, summary)
            }
        }
    }

    private func invalidateEvidence() {
        observation = UUID()
        reading = false
        verifiedEvidence = nil
        evidence = nil
    }

    init(_ target: WebTarget, loadRequest: @escaping (WKWebView, URLRequest) -> WKNavigation? = { $0.load($1) }) {
        self.target = target
        self.search = target.seed
        self.loadRequest = loadRequest
    }

    func open(_ url: URL?) {
        clearVideo()
        guard let url, WebTarget.permitted(url) else {
            error = "Use a valid search or HTTPS link."
            return
        }
        let view: WKWebView
        if let page { view = page }
        else {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.mediaTypesRequiringUserActionForPlayback = .all
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
            view = WKWebView(frame: .zero, configuration: configuration)
            view.navigationDelegate = self
            view.uiDelegate = self
            view.allowsBackForwardNavigationGestures = true
            view.pageZoom = zoom
            page = view
        }
        invalidateEvidence()
        loading = true
        error = nil
        location = url
        needsCheck = false
        navigationID = UUID()
        requested = loadRequest(view, URLRequest(url: url, timeoutInterval: 35))
    }

    private func clearVideo() {
        videoToken = UUID()
        videoMatch = nil
        videoStatus = nil
        expectedWatch = nil
        checkingVideo = false
    }

    /// First activation previews the exact link. A separate activation repeats
    /// discovery, then navigates only if the source, title and ID still match.
    func checkVideo() async {
        guard target == .video, let view = page, !checkingVideo,
              !needsCheck, !loading, error == nil else { return }
        let previous = videoMatch
        let query = search
        var token = videoToken
        checkingVideo = true
        defer {
            if token == videoToken {
                checkingVideo = false
                expectedWatch = nil
            }
        }
        do {
            let match = try await VideoResult.find(in: view, query: query, title: videoTitle)
            try Task.checkCancellation()
            guard token == videoToken, search == query, view === page, !loading,
                  !needsCheck, error == nil, view.url == match.source else { throw VideoError.stale }
            guard let previous else {
                videoMatch = match
                videoStatus = match.destination.absoluteString
                return
            }
            guard previous == match else { throw VideoError.stale }
            open(match.destination)
            token = videoToken
            expectedWatch = match.destination
            checkingVideo = true
            videoStatus = "Verifying video…"
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while loading || view.isLoading {
                guard videoToken == token else { return }
                guard ContinuousClock.now < deadline else {
                    view.stopLoading()
                    loading = false
                    throw VideoError.mismatch
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard videoToken == token, view === page, error == nil else { throw VideoError.stale }
            try await match.verify(in: view)
            guard videoToken == token, !needsCheck, view.url == match.destination else { return }
            videoStatus = "Verified video ID and title · " + videoTitle
        } catch {
            guard token == videoToken else { return }
            videoMatch = nil
            if error as? VideoError == .challenge { needsCheck = true }
            videoStatus = error.localizedDescription
        }
    }

    func reset() {
        relinquish()
        page?.navigationDelegate = nil
        page?.uiDelegate = nil
        page?.stopLoading()
        page?.pauseAllMediaPlayback(completionHandler: nil)
        page = nil
        location = nil
        error = nil
        loading = false
        needsCheck = false
        zoom = 1
        canGoBack = false
    }

    func cancel() {
        relinquish()
        page?.stopLoading()
        page?.pauseAllMediaPlayback(completionHandler: nil)
        loading = false
    }

    func magnify(_ delta: Double) {
        zoom = min(2.5, max(0.5, zoom + delta))
        page?.pageZoom = zoom
    }

    func acknowledge() { needsCheck = false }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if action.targetFrame?.isMainFrame == false {
            decisionHandler(.allow)
        } else if let expectedWatch, action.request.url != expectedWatch || action.targetFrame == nil {
            decisionHandler(.cancel)
            loading = false
            error = VideoError.mismatch.localizedDescription
        } else if !WebTarget.permitted(action.request.url) {
            decisionHandler(.cancel)
        } else if action.targetFrame == nil {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated { open(action.request.url) }
        } else { decisionHandler(.allow) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
            error = "HTTP \(http.statusCode) · Check the page or retry."
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if navigation !== requested { relinquish() }
        invalidateEvidence()
        loading = true
        error = nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        location = webView.url
        canGoBack = webView.canGoBack
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        location = webView.url
        canGoBack = webView.canGoBack
        needsCheck = WebTarget.humanCheck(location, title: webView.title)
    }

    private func failed(_ failure: Error) {
        let nsError = failure as NSError
        guard !(nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) else { return }
        loading = false
        error = failure.localizedDescription
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loading = false
        error = "The webpage closed unexpectedly. Reload to retry."
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }
}

struct WebSurface: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
