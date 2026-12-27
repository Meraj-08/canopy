import SwiftUI
import WebKit

enum PageReadyOutcome: Equatable, Sendable {
    case ready(URL)
    case humanCheck(URL?)
    case unexpectedAddress(expected: URL, actual: URL?)
    case failed(String)
    case cancelled
    case timedOut
}

enum NamedLinkError: Error, LocalizedError, Equatable, Sendable {
    case invalidTitle
    case absent
    case ambiguous
    case unsafe
    case stale
    case challenge
    case unexpectedAddress(expected: URL, actual: URL?)
    case scrollTargetNotFound
    case scrollTargetAmbiguous

    var errorDescription: String? {
        switch self {
        case .invalidTitle: "Enter the exact name to match."
        case .absent: "No visible result matches that exact name."
        case .ambiguous: "Multiple visible results match that name. Choose one manually."
        case .unsafe: "That link is not a permitted HTTPS address."
        case .stale: "The page changed before the action could run."
        case .challenge: "Complete the human check before continuing."
        case .unexpectedAddress(let expected, let actual):
            "Expected \(expected.host ?? expected.absoluteString), got \(actual?.host ?? actual?.absoluteString ?? "none")."
        case .scrollTargetNotFound: "Could not find that exact visible section on the page."
        case .scrollTargetAmbiguous: "Multiple sections match that exact name."
        }
    }
}

struct NamedLinkMatch: Equatable, Sendable {
    let source: URL
    let title: String
    let destination: URL
}

struct ScrollToOutcome: Equatable, Sendable {
    let matchedText: String
    let scrollYBefore: Double
    let scrollYAfter: Double
    let moved: Bool
}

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
    private var scopedNavigation: Bool { snapshots != nil || scopedVideoLookup || target == .form }
    private var snapshots: BrowserSnapshotLoader?
    private let loadRequest: (WKWebView, URLRequest) -> WKNavigation?
    private var readyWaiters: [(id: UUID, continuation: CheckedContinuation<PageReadyOutcome, Never>)] = []
    private var webObservations: [NSKeyValueObservation] = []
    private var awaitingSameDocumentBack = false

    @Published private(set) var evidence: String?
    @Published private(set) var structuredEvidence: StructuredTableEvidence?
    @Published private(set) var structuredVerification: StructuredEvidenceVerification?
    private var observation = UUID()

    private(set) var navigationID: UUID?
    private var requested: WKNavigation?
    // WebKit can deliver a queued start after Stop or a replacement open.
    // Remember only those navigation identities while WebKit still holds them.
    private let retiredNavigations = NSHashTable<WKNavigation>(options: [.weakMemory, .objectPointerPersonality])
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
        awaitingSameDocumentBack = false
        invalidateEvidence()
        resolveReadyWaiters(.cancelled)
    }

    private func resolveReadyWaiters(_ outcome: PageReadyOutcome) {
        guard !readyWaiters.isEmpty else { return }
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(returning: outcome)
        }
    }

    private func resolveReadyWaiter(id: UUID, outcome: PageReadyOutcome) {
        guard let index = readyWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = readyWaiters.remove(at: index)
        waiter.continuation.resume(returning: outcome)
    }

    // Matches the narrower VideoResult text pattern so ordinary titles like
    // "I'm Not a Robot" or "Checking Your Browser" are not mistaken for challenges.
    static let domChallengeCheckJS = #"""
    (/verify (that )?you are (a )?human|unusual traffic from|confirm you.re not a bot/i.test((document.body?.innerText ?? '').slice(0, 8000))
      || Array.from(document.querySelectorAll('iframe[src*="captcha"],iframe[src*="challenges.cloudflare.com"],.g-recaptcha,#challenge-form')).some(visible))
    """#

    private static let domChallengeScript = #"""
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
      const challenge = \#(domChallengeCheckJS);
      return JSON.stringify({ url: location.href, title: document.title || '', challenge });
    })()
    """#

    private struct DOMChallengeSnapshot: Decodable {
        let url: String
        let title: String
        let challenge: Bool
    }

    private func detectDOMHumanCheck(in view: WKWebView) async -> Bool {
        guard let source = view.url else { return false }
        let raw: String? = await withCheckedContinuation { continuation in
            view.evaluateJavaScript(Self.domChallengeScript, in: nil, in: .defaultClient) { result in
                if case .success(let value) = result, let json = value as? String {
                    continuation.resume(returning: json)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
        guard let raw,
              let snapshot = try? JSONDecoder().decode(DOMChallengeSnapshot.self, from: Data(raw.utf8)),
              view.url == source else { return false }
        return snapshot.challenge || WebTarget.humanCheck(source, title: snapshot.title)
    }

    /// Waits for the current navigation to settle using WKNavigationDelegate signals
    /// instead of fixed sleeps. Detects human checks, load failures, cancellation,
    /// and unexpected address changes.
    func waitForReady(
        expecting expectedURL: URL? = nil,
        timeout: Duration = .seconds(35)
    ) async -> PageReadyOutcome {
        guard let view = page else {
            return error.map(PageReadyOutcome.failed) ?? .cancelled
        }
        var outcome: PageReadyOutcome
        if loading || view.isLoading || awaitingSameDocumentBack {
            let waiterID = UUID()
            let timeoutTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                self?.resolveReadyWaiter(id: waiterID, outcome: .timedOut)
            }
            outcome = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled else {
                        continuation.resume(returning: .cancelled)
                        return
                    }
                    if !loading && !view.isLoading && !awaitingSameDocumentBack {
                        if let error {
                            continuation.resume(returning: .failed(error))
                        } else if needsCheck || WebTarget.humanCheck(view.url ?? location, title: view.title) {
                            continuation.resume(returning: .humanCheck(view.url ?? location))
                        } else if let url = view.url ?? location {
                            continuation.resume(returning: .ready(url))
                        } else {
                            continuation.resume(returning: .cancelled)
                        }
                        return
                    }
                    readyWaiters.append((id: waiterID, continuation: continuation))
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resolveReadyWaiter(id: waiterID, outcome: .cancelled)
                }
            }
            timeoutTask.cancel()
        } else if let error {
            outcome = .failed(error)
        } else if needsCheck || WebTarget.humanCheck(view.url ?? location, title: view.title) {
            outcome = .humanCheck(view.url ?? location)
        } else if let url = view.url ?? location {
            outcome = .ready(url)
        } else {
            outcome = .cancelled
        }

        if case .ready(let actual) = outcome {
            if needsCheck || WebTarget.humanCheck(actual, title: view.title) {
                needsCheck = true
                invalidateEvidence()
                return .humanCheck(actual)
            }
            if let expectedURL, actual != expectedURL {
                return .unexpectedAddress(expected: expectedURL, actual: actual)
            }
            if await detectDOMHumanCheck(in: view) {
                needsCheck = true
                invalidateEvidence()
                return .humanCheck(actual)
            }
            if let latestURL = view.url, latestURL != actual {
                if let expectedURL {
                    return .unexpectedAddress(expected: expectedURL, actual: latestURL)
                }
                return .ready(latestURL)
            }
        } else if case .humanCheck = outcome {
            needsCheck = true
            invalidateEvidence()
        }
        return outcome
    }

    @discardableResult
    func goBack() -> Bool {
        guard let view = page, view.canGoBack else { return false }
        clearVideo()
        invalidateEvidence()
        // A same-document Back gets no didFinish of its own, and replacing `requested`
        // drops the in-flight load's, so end that load first.
        if loading || view.isLoading {
            view.stopLoading()
            loading = false
        }
        // Do not set `loading = true` here: same-document back entries (#fragment,
        // history.pushState) never trigger didStartProvisionalNavigation/didFinish/didFail.
        // Real navigations set `loading = true` in didStartProvisionalNavigation;
        // same-document moves settle via the KVO observer on view.url.
        error = nil
        needsCheck = false
        awaitingSameDocumentBack = true
        navigationID = UUID()
        requested = view.goBack()
        canGoBack = view.canGoBack
        if requested == nil {
            awaitingSameDocumentBack = false
            return false
        }
        return true
    }

    private struct NamedLinkSnapshot: Decodable {
        let url: String
        let title: String
        let challenge: Bool
        let overflow: Bool
        let links: [[String]]
    }

    /// Matches a single visible link by exact normalized title in an isolated content world.
    /// Near matches, duplicates, hidden links, and non-HTTPS targets are refused.
    func findExactLink(
        named rawTitle: String,
        allowedHosts: Set<String>? = nil
    ) async throws -> NamedLinkMatch {
        let needle = VideoResult.normalize(rawTitle)
        guard !needle.isEmpty, rawTitle.utf16.count <= 512,
              rawTitle.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw NamedLinkError.invalidTitle
        }
        guard let view = page, let source = view.url, !loading, !view.isLoading, error == nil else {
            throw NamedLinkError.stale
        }
        if needsCheck || WebTarget.humanCheck(source, title: view.title) {
            needsCheck = true
            invalidateEvidence()
            throw NamedLinkError.challenge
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
          const challenge = \#(Self.domChallengeCheckJS);
          const links = [];
          const anchors = document.querySelectorAll('a[href]');
          if (!challenge && anchors.length <= 2000) {
            for (const e of anchors) {
              if (!visible(e)) continue;
              const text = (e.innerText || '').trim();
              if (!text || text.length > 512) continue;
              const raw = (e.getAttribute('href') || '').trim();
              links.push([text, raw.length <= 4096 ? raw : '', (e.href || '').length <= 4096 ? e.href : '']);
            }
          }
          return JSON.stringify({ url: location.href, title: document.title || '', overflow: anchors.length > 2000, challenge, links });
        })()
        """#
        let rawJSON: String = try await withCheckedThrowingContinuation { continuation in
            view.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
                guard case .success(let value) = result, let json = value as? String else {
                    continuation.resume(throwing: NamedLinkError.stale)
                    return
                }
                continuation.resume(returning: json)
            }
        }
        guard self.page === view, view.url == source, !loading, !view.isLoading,
              let state = try? JSONDecoder().decode(NamedLinkSnapshot.self, from: Data(rawJSON.utf8)),
              URL(string: state.url) == source else {
            throw NamedLinkError.stale
        }
        if state.challenge || WebTarget.humanCheck(source, title: state.title) {
            needsCheck = true
            invalidateEvidence()
            throw NamedLinkError.challenge
        }
        guard !state.overflow else { throw NamedLinkError.ambiguous }
        let matches = state.links.filter { $0.count == 3 && VideoResult.normalize($0[0]) == needle }
        guard let first = matches.first else { throw NamedLinkError.absent }
        guard matches.count == 1 else { throw NamedLinkError.ambiguous }
        let rawHref = first[1]
        let resolvedHref = first[2]
        guard !rawHref.isEmpty,
              !rawHref.contains("/../"), !rawHref.contains("/./"),
              let destination = URL(string: rawHref, relativeTo: source)?.absoluteURL,
              destination.absoluteString == resolvedHref,
              snapshots?.permits(destination) ?? WebTarget.permitted(destination) else {
            throw NamedLinkError.unsafe
        }
        if let allowedHosts, let host = destination.host?.lowercased(), !allowedHosts.contains(host) {
            throw NamedLinkError.unsafe
        }
        return NamedLinkMatch(source: source, title: needle, destination: destination)
    }

    private struct ScrollToSnapshot: Decodable {
        let url: String
        let title: String
        let challenge: Bool
        let count: Int
        let matched: String?
        let beforeY: Double
        let afterY: Double
    }

    /// Scrolls to a unique visible element matching the exact normalized text inside
    /// an isolated content world. User text is passed as a JS argument, never interpolated.
    func scrollToText(_ rawText: String) async throws -> ScrollToOutcome {
        let needle = VideoResult.normalize(rawText)
        guard !needle.isEmpty, rawText.utf16.count <= 256,
              rawText.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw NamedLinkError.invalidTitle
        }
        guard let view = page, let source = view.url, !loading, !view.isLoading, error == nil else {
            throw NamedLinkError.stale
        }
        if needsCheck || WebTarget.humanCheck(source, title: view.title) {
            needsCheck = true
            invalidateEvidence()
            throw NamedLinkError.challenge
        }
        let body = #"""
        const visible = e => {
          if (!e || e.closest('[hidden],[inert],[aria-hidden="true"]')) return false;
          if (!Array.from(e.getClientRects()).some(r => r.width > 0 && r.height > 0)) return false;
          for (let node = e; node; node = node.parentElement) {
            const style = getComputedStyle(node);
            if (style.display === 'none' || style.visibility !== 'visible' || style.opacity === '0') return false;
          }
          return true;
        };
        const norm = s => (s || '').replace(/\s+/g, ' ').trim().normalize('NFC').toLowerCase();
        const beforeY = window.scrollY || 0;
        const challenge = \#(Self.domChallengeCheckJS);
        if (challenge) {
          return JSON.stringify({ url: location.href, title: document.title || '', challenge: true, count: 0, matched: null, beforeY, afterY: beforeY });
        }
        const candidates = Array.from(document.querySelectorAll('h1,h2,h3,h4,h5,h6,dt,th,p,li,a,button,span,div,section,[role="heading"]'))
          .filter(e => visible(e) && norm(e.innerText) === needle);
        const leaves = candidates.filter(e => !candidates.some(other => other !== e && e.contains(other)));
        if (leaves.length !== 1) {
          return JSON.stringify({ url: location.href, title: document.title || '', challenge: false, count: leaves.length, matched: null, beforeY, afterY: beforeY });
        }
        const target = leaves[0];
        target.scrollIntoView({ behavior: 'instant', block: 'center' });
        const rect = target.getBoundingClientRect();
        if (rect.bottom <= 0 || rect.top >= innerHeight || rect.right <= 0 || rect.left >= innerWidth) {
          throw new Error('Section outside viewport');
        }
        const afterY = window.scrollY || 0;
        return JSON.stringify({ url: location.href, title: document.title || '', challenge: false, count: 1, matched: (target.innerText || '').trim(), beforeY, afterY });
        """#
        let rawJSON: String = try await withCheckedThrowingContinuation { continuation in
            view.callAsyncJavaScript(body, arguments: ["needle": needle], in: nil, in: .defaultClient) { result in
                switch result {
                case .success(let value):
                    guard let json = value as? String else {
                        continuation.resume(throwing: NamedLinkError.stale)
                        return
                    }
                    continuation.resume(returning: json)
                case .failure:
                    continuation.resume(throwing: NamedLinkError.stale)
                }
            }
        }
        guard self.page === view, view.url == source, !loading, !view.isLoading,
              let snapshot = try? JSONDecoder().decode(ScrollToSnapshot.self, from: Data(rawJSON.utf8)),
              URL(string: snapshot.url) == source else {
            throw NamedLinkError.stale
        }
        if snapshot.challenge || WebTarget.humanCheck(source, title: snapshot.title) {
            needsCheck = true
            invalidateEvidence()
            throw NamedLinkError.challenge
        }
        if snapshot.count == 0 { throw NamedLinkError.scrollTargetNotFound }
        if snapshot.count > 1 { throw NamedLinkError.scrollTargetAmbiguous }
        return ScrollToOutcome(
            matchedText: snapshot.matched ?? rawText,
            scrollYBefore: snapshot.beforeY,
            scrollYAfter: snapshot.afterY,
            moved: abs(snapshot.afterY - snapshot.beforeY) > 0.5
        )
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

    // Keep snapshot setup out of the default arguments synthesized for
    // Board.pages. Swift 6.1.2 crashes lowering that stored-property closure.
    convenience init(snapshots: BrowserSnapshotLoader) {
        self.init(.form)
        self.snapshots = snapshots
    }

    func prepareView() -> WKWebView {
        let view: WKWebView
        if let page { view = page }
        else {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.mediaTypesRequiringUserActionForPlayback = .all
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
            if snapshots != nil { configuration.defaultWebpagePreferences.allowsContentJavaScript = false }
            view = WKWebView(frame: .zero, configuration: configuration)
            view.navigationDelegate = self
            view.uiDelegate = self
            view.allowsBackForwardNavigationGestures = !scopedNavigation
            view.pageZoom = zoom
            // WebKit can report a same-document Back's URL while `isLoading` is still true,
            // so check again when either one changes.
            let settle: @Sendable (WKWebView) -> Void = { [weak self] webView in
                Task { @MainActor [weak self, weak webView] in
                    guard let self, let webView, self.page === webView else { return }
                    self.settleSameDocumentBack(
                        to: webView.url,
                        canGoBack: webView.canGoBack,
                        title: webView.title,
                        isLoading: webView.isLoading
                    )
                }
            }
            webObservations = [
                view.observe(\.url) { webView, _ in settle(webView) },
                view.observe(\.isLoading) { webView, _ in settle(webView) },
            ]
            page = view
        }
        return view
    }

    func open(_ url: URL?) {
        clearVideo()
        guard let url, snapshots?.permits(url) ?? WebTarget.permitted(url),
              !scopedVideoLookup || (target == .video &&
                (url == WebTarget.video.destination(search) || VideoResult.watchURL(url.absoluteString) == url))
        else {
            error = "Use a valid search or HTTPS link."
            return
        }
        let view = prepareView()
        if let requested { retiredNavigations.add(requested) }
        invalidateEvidence()
        resolveReadyWaiters(.cancelled)
        loading = true
        error = nil
        location = url
        needsCheck = false
        navigationID = UUID()
        allowedMainFrame = url
        mainFramePermit = scopedNavigation
        if let snapshots {
            requested = snapshots.render(url, in: view)
        } else {
            requested = loadRequest(view, URLRequest(url: url, timeoutInterval: 35))
        }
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
            let ready = await waitForReady(expecting: match.destination, timeout: .seconds(20))
            guard videoToken == token else { return }
            switch ready {
            case .ready:
                break
            case .humanCheck:
                needsCheck = true
                throw VideoError.challenge
            case .unexpectedAddress, .failed, .timedOut:
                view.stopLoading()
                loading = false
                throw VideoError.mismatch
            case .cancelled:
                throw VideoError.stale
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
        webObservations.forEach { $0.invalidate() }
        webObservations = []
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
        if let requested { retiredNavigations.add(requested) }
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
        guard scopedNavigation, mainFramePermit, isMainFrame, request.httpMethod == "GET",
              request.url == allowedMainFrame, navigationID != nil else { return false }
        mainFramePermit = false
        return true
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if scopedNavigation {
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
        if scopedNavigation, !response.isForMainFrame || !response.canShowMIMEType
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
        guard webView === page else { return }
        if navigation !== requested {
            if let navigation, retiredNavigations.contains(navigation) { return }
            relinquish()
            if scopedNavigation {
                webView.stopLoading()
                loading = false
                error = VideoError.stale.localizedDescription
                return
            }
            // Record whoever started this navigation (open, Back, Reload, link click, back swipe)
            // as the single source of truth for loading, error, and waiter settlement.
            requested = navigation
        }
        awaitingSameDocumentBack = false
        invalidateEvidence()
        loading = true
        error = nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard navigation === requested else { return }
        if snapshots != nil { mainFramePermit = false }
        location = webView.url
        canGoBack = webView.canGoBack
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === requested else { return }
        awaitingSameDocumentBack = false
        loading = false
        location = webView.url
        canGoBack = webView.canGoBack
        needsCheck = WebTarget.humanCheck(location, title: webView.title)
        if needsCheck {
            resolveReadyWaiters(.humanCheck(location))
        } else if let error {
            resolveReadyWaiters(.failed(error))
        } else if let location {
            resolveReadyWaiters(.ready(location))
        } else {
            resolveReadyWaiters(.cancelled)
        }
    }

    func settleSameDocumentBack(to currentURL: URL?, canGoBack: Bool, title: String?, isLoading: Bool = false) {
        location = currentURL
        self.canGoBack = canGoBack
        // Never settle a same-document move while WebKit reports a cross-document load in flight.
        guard awaitingSameDocumentBack, !loading, !isLoading, let currentURL else { return }
        awaitingSameDocumentBack = false
        needsCheck = WebTarget.humanCheck(currentURL, title: title)
        if needsCheck {
            resolveReadyWaiters(.humanCheck(currentURL))
        } else {
            resolveReadyWaiters(.ready(currentURL))
        }
    }

    func beginSameDocumentBackForTesting() {
        awaitingSameDocumentBack = true
        error = nil
        needsCheck = false
    }

    private func isCancelledError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    private func failed(_ failure: Error) {
        loading = false
        awaitingSameDocumentBack = false
        guard !isCancelledError(failure) else {
            resolveReadyWaiters(.cancelled)
            return
        }
        error = failure.localizedDescription
        resolveReadyWaiters(.failed(failure.localizedDescription))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard navigation === requested else { return }
        failed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard navigation === requested else { return }
        failed(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if scopedNavigation { relinquish() }
        requested = nil
        awaitingSameDocumentBack = false
        loading = false
        error = "The webpage closed unexpectedly. Reload to retry."
        resolveReadyWaiters(.failed("The webpage closed unexpectedly. Reload to retry."))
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
