import SwiftUI
import WebKit

@MainActor
final class BrowserPage: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let target: WebTarget
    let profile: BrowserProfile
    let tabID: String
    let windowID: UInt32
    let isPrivateOrIncognito: Bool

    @Published var search: String
    @Published private(set) var location: URL?
    @Published private(set) var loading = false
    @Published private(set) var page: WKWebView?
    @Published private(set) var error: String?
    @Published private(set) var needsCheck = false
    @Published private(set) var zoom = 1.0
    @Published private(set) var canGoBack = false
    @Published var videoTitle = "" { didSet { clearVideo() } }
    @Published private(set) var videoMatch: VideoPreview?
    @Published private(set) var verifiedVideo: VideoResult?
    @Published private(set) var videoStatus: String?
    @Published private(set) var checkingVideo = false
    private var expectedWatch: URL?
    private var videoToken = UUID()
    private var allowedMainFrame: URL?
    private var mainFramePermit = false
    private let scopedVideoLookup: Bool
    private let loadRequest: (WKWebView, URLRequest) -> WKNavigation?

    @Published private(set) var evidence: String?
    @Published private(set) var structuredEvidence: StructuredTableEvidence?
    @Published private(set) var structuredVerification: StructuredEvidenceVerification?
    private var observation = UUID()

    private(set) var navigationID: UUID?
    private var requested: WKNavigation?
    private(set) var verifiedEvidence: (url: URL, summary: String)?
    private(set) var reading = false

    var tabIdentity: BrowserTabIdentity? {
        guard let url = page?.url ?? location else { return nil }
        return BrowserTabIdentity(
            profile: profile,
            windowID: windowID,
            tabID: tabID,
            tabIndex: nil,
            title: page?.title ?? "",
            url: url,
            isActiveTab: navigationID != nil || page != nil,
            isFocusedWindow: page != nil,
            isPrivateOrIncognito: isPrivateOrIncognito
        )
    }

    static func resolveTab(request: BrowserTargetRequest, among pages: [BrowserPage]) -> BrowserTargetResolution {
        let identities = pages.compactMap(\.tabIdentity)
        return BrowserTargetResolver.resolve(request: request, candidates: identities)
    }

    func relinquish() {
        clearVideo()
        navigationID = nil
        requested = nil
        mainFramePermit = false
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

    private struct DOMTableSnapshot: Decodable {
        let url: String
        let title: String
        let challenge: Bool
        let overflow: Bool
        let headers: [String]
        let rows: [[String]]
        let text: String
    }

    /// Reads visible table/row DOM structures inside an isolated content world and runs
    /// deterministic verification without relying on planner/model claims.
    func extractStructuredEvidence(
        query: DepartureVerificationQuery = DepartureVerificationQuery()
    ) async throws -> StructuredEvidenceVerification {
        guard let view = page, let source = view.url, !loading, !view.isLoading, error == nil else {
            throw WebTaskError.navigationChanged
        }
        if needsCheck || WebTarget.humanCheck(source, title: view.title) {
            needsCheck = true
            invalidateEvidence()
            throw WebTaskError.humanCheck
        }

        let token = UUID()
        observation = token
        reading = true
        defer {
            if observation == token {
                reading = false
            }
        }

        let script = #"""
        (() => {
          const visible = e => {
            if (!e || e.closest('[hidden],[inert],[aria-hidden="true"]')) return false;
            if (!Array.from(e.getClientRects()).some(r => r.width > 0 && r.height > 0)) return false;
            for (let node = e; node; node = node.parentElement) {
              const style = getComputedStyle(node);
              if (style.display === 'none' || style.visibility !== 'visible' || style.opacity === '0') return false;
            }
            return true;
          };
          const bodyText = (document.body?.innerText ?? '').slice(0, 50000);
          const headText = bodyText.slice(0, 8000);
          const challenge = /verify (that )?you are (a )?human|unusual traffic from|confirm you.re not a bot/i.test(headText)
            || Array.from(document.querySelectorAll('iframe[src*="captcha"],iframe[src*="challenges.cloudflare.com"],.g-recaptcha,#challenge-form')).some(visible);
          const headers = [];
          const rows = [];
          let overflow = false;
          if (!challenge) {
            const headerEls = document.querySelectorAll('table th, [role="table"] [role="columnheader"]');
            for (const h of headerEls) {
              if (!visible(h)) continue;
              const t = (h.innerText || '').trim().slice(0, 128);
              if (t && headers.length < 32) headers.push(t);
            }
            const rowEls = document.querySelectorAll('table tr, [role="table"] [role="row"], [data-departure-row], [data-row]');
            if (rowEls.length > 500) overflow = true;
            for (const r of Array.from(rowEls).slice(0, 500)) {
              if (!visible(r)) continue;
              const cellEls = r.querySelectorAll('td, [role="cell"], [role="gridcell"], [data-cell]');
              const cells = [];
              for (const c of cellEls) {
                if (!visible(c)) continue;
                const t = (c.innerText || '').trim().slice(0, 512);
                if (t) cells.push(t);
              }
              if (cells.length >= 2) rows.push(cells);
            }
          }
          return JSON.stringify({
            url: location.href,
            title: document.title || '',
            challenge,
            overflow,
            headers,
            rows,
            text: bodyText
          });
        })()
        """#

        let rawJSON: String = try await withCheckedThrowingContinuation { continuation in
            view.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
                guard case .success(let value) = result, let json = value as? String else {
                    continuation.resume(throwing: WebTaskError.navigationChanged)
                    return
                }
                continuation.resume(returning: json)
            }
        }

        try Task.checkCancellation()
        guard self.page === view, view.url == source, self.observation == token,
              !self.loading, !view.isLoading,
              let snapshot = try? JSONDecoder().decode(DOMTableSnapshot.self, from: Data(rawJSON.utf8)),
              URL(string: snapshot.url) == source else {
            throw WebTaskError.navigationChanged
        }

        if snapshot.challenge || WebTarget.humanCheck(source, title: snapshot.title) {
            needsCheck = true
            invalidateEvidence()
            throw WebTaskError.humanCheck
        }

        let extractedRows = snapshot.rows.enumerated().map { index, cells in
            ExtractedTableRow(rowIndex: index, cells: cells)
        }
        let verification = PageEvidence.verifyDepartures(
            for: target,
            url: source,
            title: snapshot.title,
            headers: snapshot.headers,
            rows: extractedRows,
            text: snapshot.text,
            query: query
        )
        structuredVerification = verification
        structuredEvidence = verification.evidence

        if verification.verified, !verification.earliestDepartures.isEmpty {
            let summary = verification.earliestDepartures.map {
                "\($0.serviceIdentifier) @ \($0.departureTime) (\($0.travelDate))"
            }.joined(separator: " · ")
            evidence = summary
            verifiedEvidence = (source, summary)
        } else if let failure = verification.failure {
            evidence = failure.localizedDescription
            verifiedEvidence = nil
        }

        return verification
    }

    private func invalidateEvidence() {
        observation = UUID()
        reading = false
        verifiedEvidence = nil
        evidence = nil
        structuredEvidence = nil
        structuredVerification = nil
    }

    init(
        _ target: WebTarget,
        profile: BrowserProfile = BrowserProfile(id: "canopy-default", name: "Canopy", browserBundleID: "com.canopy.WebKit"),
        tabID: String = UUID().uuidString,
        windowID: UInt32 = 0,
        isPrivateOrIncognito: Bool = false,
        scopedVideoLookup: Bool = false,
        loadRequest: @escaping (WKWebView, URLRequest) -> WKNavigation? = { $0.load($1) }
    ) {
        self.target = target
        self.profile = profile
        self.tabID = tabID
        self.windowID = windowID
        self.isPrivateOrIncognito = isPrivateOrIncognito
        self.scopedVideoLookup = scopedVideoLookup
        self.search = target.seed
        self.loadRequest = loadRequest
    }

    func open(_ url: URL?) {
        clearVideo()
        guard let url, WebTarget.permitted(url),
              !scopedVideoLookup || (target == .video &&
                (url == WebTarget.video.destination(search) || VideoResult.watchURL(url.absoluteString) == url))
        else {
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
            view.allowsBackForwardNavigationGestures = !scopedVideoLookup
            view.pageZoom = zoom
            page = view
        }
        invalidateEvidence()
        loading = true
        error = nil
        location = url
        needsCheck = false
        navigationID = UUID()
        allowedMainFrame = url
        mainFramePermit = scopedVideoLookup
        requested = loadRequest(view, URLRequest(url: url, timeoutInterval: 35))
        if requested == nil {
            relinquish()
            loading = false
            error = "The web request could not be started."
        }
    }

    private func clearVideo() {
        videoToken = UUID()
        videoMatch = nil
        verifiedVideo = nil
        videoStatus = nil
        expectedWatch = nil
        checkingVideo = false
    }

    /// First activation previews the exact link. A separate activation repeats
    /// discovery, then navigates only if the source, title and ID still match.
    func checkVideo() async {
        await checkVideo(opening: videoMatch)
    }

    /// An explicit open intent must still have the reviewed preview. A stale
    /// click cannot become a new search or use a replacement preview.
    func checkVideo(opening previous: VideoPreview?) async {
        guard !Task.isCancelled, target == .video, let view = page, !checkingVideo,
              !needsCheck, !loading, error == nil, let sourceID = navigationID else { return }
        guard videoMatch == previous, previous == nil || previous?.navigationID == sourceID else {
            clearVideo()
            videoStatus = VideoError.stale.localizedDescription
            return
        }
        let query = search
        var token = videoToken
        var dispatchedID: UUID?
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
                  navigationID == sourceID, !needsCheck, error == nil,
                  view.url == match.source else { throw VideoError.stale }
            guard let previous else {
                videoMatch = VideoPreview(navigationID: sourceID, match: match)
                videoStatus = match.destination.absoluteString
                return
            }
            guard previous.match == match else { throw VideoError.stale }
            open(match.destination)
            token = videoToken
            guard let destinationID = navigationID, destinationID != sourceID, error == nil else {
                throw VideoError.mismatch
            }
            dispatchedID = destinationID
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
            guard videoToken == token, navigationID == destinationID,
                  view === page, error == nil else { throw VideoError.stale }
            try await match.verify(in: view)
            try Task.checkCancellation()
            guard videoToken == token, navigationID == destinationID, view === page,
                  !needsCheck, !loading, !view.isLoading, error == nil,
                  view.url == match.destination else { throw VideoError.stale }
            verifiedVideo = match
            videoStatus = "Verified video ID and title · " + videoTitle
        } catch {
            guard token == videoToken else { return }
            if dispatchedID != nil || error is CancellationError {
                cancel()
            } else {
                videoMatch = nil
            }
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

    func consumeScopedNavigation(_ request: URLRequest, isMainFrame: Bool) -> Bool {
        guard scopedVideoLookup, mainFramePermit, isMainFrame, request.httpMethod == "GET",
              request.url == allowedMainFrame, navigationID != nil else { return false }
        mainFramePermit = false
        return true
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if scopedVideoLookup {
            let allowed = consumeScopedNavigation(action.request, isMainFrame: action.targetFrame?.isMainFrame == true)
            decisionHandler(allowed ? .allow : .cancel)
        } else if action.targetFrame?.isMainFrame == false {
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
        if scopedVideoLookup, !response.isForMainFrame || !response.canShowMIMEType
            || response.response.url != allowedMainFrame
            || navigationID == nil {
            decisionHandler(.cancel)
            return
        }
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
            error = "HTTP \(http.statusCode) · Check the page or retry."
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if navigation !== requested {
            relinquish()
            if scopedVideoLookup {
                webView.stopLoading()
                loading = false
                error = VideoError.stale.localizedDescription
                return
            }
        }
        invalidateEvidence()
        loading = true
        error = nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !scopedVideoLookup || navigation === requested else { return }
        location = webView.url
        canGoBack = webView.canGoBack
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !scopedVideoLookup || navigation === requested else { return }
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
        guard !scopedVideoLookup || navigation === requested else { return }
        failed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !scopedVideoLookup || navigation === requested else { return }
        failed(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if scopedVideoLookup { relinquish() }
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
