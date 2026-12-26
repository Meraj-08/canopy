import AppKit
import CanopyBrainClient
import Foundation
import WebKit

/// Production isolated WebKit controller for real interactive DOM workflows.
///
/// Runs pages in a non-persistent `WKWebView` with content JavaScript enabled, while executing
/// all inspection, mutation, settlement, and readback scripts in a dedicated isolated `WKContentWorld`.
/// Preserves exact origin binding, single-use navigation permits, explicit user approval with
/// post-approval revalidation, immediate stop, credential/secret gating, and untrusted content isolation.
@MainActor
public final class BrowserController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    static let controllerWorld = WKContentWorld.world(name: "CanopyBrowserController")

    private let fixtureOrigin: URL?
    public let isPrivateOrIncognito: Bool
    private let requireWindow: Bool

    public let view: WKWebView
    @Published public private(set) var currentURL: URL?
    @Published public private(set) var boundOrigin: String?
    @Published public private(set) var loading = false
    @Published public private(set) var canGoBack = false
    @Published public private(set) var zoom = 1.0
    @Published public private(set) var stopped = false
    @Published public private(set) var needsCheck = false
    @Published public private(set) var lastObservation: DOMPageObservation?

    private weak var boundWindow: NSWindow?
    private var boundOriginURL: URL?
    private var navigationID: UUID?
    private var requested: WKNavigation?
    private let stoppedNavigations = NSHashTable<WKNavigation>(options: [.weakMemory, .objectPointerPersonality])
    private var allowedMainFrame: URL?
    private var mainFramePermit = false
    private var lastLoadError: String?
    private var readyWaiters: [(id: UUID, continuation: CheckedContinuation<PageReadyOutcome, Never>)] = []
    private var webObservations: [NSKeyValueObservation] = []
    private var awaitingSameDocumentBack = false
    private var running = false
    private var domVersion = 0
    private var activeNavigationHistory: [URL] = []

    // Kept in memory only on the controller; never serialized or exposed outside.
    private var latestRawSnapshot: RawObservation?
    private var latestRevisionToken: String?

    @MainActor
    private final class DiscardedNavigation: NSObject, WKNavigationDelegate {
        static let shared = DiscardedNavigation()

        func webView(
            _ webView: WKWebView,
            decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            decisionHandler(.cancel)
        }
    }

    public convenience init(isPrivateOrIncognito: Bool = false, requireWindow: Bool = true) {
        self.init(fixtureOrigin: nil, isPrivateOrIncognito: isPrivateOrIncognito, requireWindow: requireWindow)
    }

    init(fixtureOrigin: URL?, isPrivateOrIncognito: Bool = false, requireWindow: Bool = true) {
        if let fixtureOrigin, BrowserControlPolicy.isValidFixtureOrigin(fixtureOrigin) {
            self.fixtureOrigin = fixtureOrigin
        } else {
            self.fixtureOrigin = nil
        }
        self.isPrivateOrIncognito = isPrivateOrIncognito
        self.requireWindow = requireWindow

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        webView.allowsBackForwardNavigationGestures = false
        webView.pageZoom = 1.0
        self.view = webView
        super.init()

        webView.navigationDelegate = self
        webView.uiDelegate = self

        let settle: @Sendable (WKWebView) -> Void = { [weak self] wv in
            Task { @MainActor [weak self, weak wv] in
                guard let self, let wv, self.view === wv, !self.stopped else { return }
                self.settleSameDocumentBack(
                    to: wv.url,
                    canGoBack: wv.canGoBack,
                    title: wv.title,
                    isLoading: wv.isLoading
                )
            }
        }
        webObservations = [
            webView.observe(\.url) { wv, _ in settle(wv) },
            webView.observe(\.isLoading) { wv, _ in settle(wv) },
        ]
    }

    // MARK: - Stop & Lifecycle

    /// Immediately halts all browser activity, revokes permits, detaches delegates, and discards state.
    public func stop() {
        stopped = true
        if let requested {
            stoppedNavigations.add(requested)
        }
        requested = nil
        navigationID = nil
        mainFramePermit = false
        allowedMainFrame = nil
        awaitingSameDocumentBack = false
        loading = false
        canGoBack = false
        needsCheck = false
        boundOrigin = nil
        boundOriginURL = nil
        currentURL = nil
        lastObservation = nil
        latestRawSnapshot = nil
        latestRevisionToken = nil
        activeNavigationHistory.removeAll()
        webObservations.forEach { $0.invalidate() }
        webObservations.removeAll()
        resolveReadyWaiters(.cancelled)
        view.isHidden = true
        view.navigationDelegate = DiscardedNavigation.shared
        view.uiDelegate = nil
        view.stopLoading()
        view.pauseAllMediaPlayback(completionHandler: nil)
    }

    // MARK: - URL Policy

    func permits(_ url: URL, allowFragment: Bool = false) -> Bool {
        BrowserControlPolicy.permits(url, fixtureOrigin: fixtureOrigin, allowFragment: allowFragment)
    }

    private func normalizedOrigin(of url: URL, allowFragment: Bool = false) -> String? {
        BrowserControlPolicy.originString(of: url, fixtureOrigin: fixtureOrigin, allowFragment: allowFragment)
    }

    // Review cards are local. Planner observations may redact even part of the site name.
    private func approvalOrigin(for url: URL) throws -> String {
        guard let boundOrigin, boundOrigin == normalizedOrigin(of: url, allowFragment: true) else {
            throw BrowserControllerError.stale("The site no longer matches the browser session.")
        }
        return boundOrigin
    }

    // MARK: - Core Guards

    private func validateActiveState(
        authorized: @MainActor () -> Bool,
        expectLoaded: Bool,
        expectedURL: URL? = nil,
        expectedNavID: UUID? = nil
    ) throws {
        try Task.checkCancellation()
        guard !stopped else { throw BrowserControllerError.stopped }
        guard !isPrivateOrIncognito else { throw BrowserControllerError.privateWindow }
        guard authorized() else { throw BrowserControllerError.unauthorized }
        if requireWindow {
            guard let host = view.window else {
                throw BrowserControllerError.stale("Browser view is no longer attached to a window.")
            }
            if let existing = boundWindow {
                guard existing === host else {
                    throw BrowserControllerError.stale("Browser view moved to a different window.")
                }
            } else {
                boundWindow = host
            }
        }
        guard !needsCheck else { throw BrowserControllerError.challenge }
        guard !loading, !view.isLoading else {
            throw BrowserControllerError.stale("Page is still loading.")
        }
        if expectLoaded {
            if let lastLoadError { throw BrowserControllerError.unavailable(lastLoadError) }
            guard let url = view.url, let current = currentURL, url == current,
                  let originURL = boundOriginURL else {
                throw BrowserControllerError.stale("No loaded page matches the bound browser session.")
            }
            guard BrowserControlPolicy.sameOrigin(url, originURL) else {
                throw BrowserControllerError.originMismatch(
                    expected: normalizedOrigin(of: originURL) ?? originURL.absoluteString,
                    actual: url.absoluteString
                )
            }
            if let expectedURL, url != expectedURL {
                throw BrowserControllerError.unexpectedNavigation(
                    expected: expectedURL.absoluteString,
                    actual: url.absoluteString
                )
            }
            if let expectedNavID, navigationID != expectedNavID {
                throw BrowserControllerError.stale("The page navigated while the action was pending.")
            }
            if WebTarget.humanCheck(url, title: view.title) {
                needsCheck = true
                throw BrowserControllerError.challenge
            }
        }
    }

    func isCurrentRevision(_ token: String) -> Bool {
        !running && !stopped && !loading && !view.isLoading && navigationID != nil
            && latestRevisionToken == token && lastObservation?.revisionToken == token
            && currentURL == view.url && latestRawSnapshot?.url == currentURL?.absoluteString
    }

    private func beginExclusive() throws {
        guard !stopped else { throw BrowserControllerError.stopped }
        guard !isPrivateOrIncognito else { throw BrowserControllerError.privateWindow }
        guard !running else { throw BrowserControllerError.busy }
        latestRevisionToken = nil
        running = true
    }

    // MARK: - Public Operations

    /// Opens an approved URL in the isolated WebKit view, binding the session to its exact origin.
    public func open(
        _ rawURL: URL,
        authorized: @MainActor () -> Bool,
        approve: @MainActor (BrowserActionReview) async -> Bool
    ) async throws -> BrowserStepResult {
        try beginExclusive()
        defer { running = false }

        let destination = normalizeURL(rawURL)
        try validateActiveState(authorized: authorized, expectLoaded: false)
        guard permits(destination), let origin = normalizedOrigin(of: destination) else {
            throw BrowserControllerError.unsafeURL(destination.absoluteString)
        }
        if let boundOriginURL, !BrowserControlPolicy.sameOrigin(destination, boundOriginURL) {
            throw BrowserControllerError.originMismatch(
                expected: boundOrigin ?? boundOriginURL.absoluteString,
                actual: origin
            )
        }
        let priorNav = navigationID
        let priorURL = currentURL

        let review = BrowserActionReview(
            kind: .open,
            origin: origin,
            summary: "Open \(destination.absoluteString)",
            destinationURL: destination
        )
        guard await approve(review) else { throw BrowserControllerError.declined }
        try validateActiveState(authorized: authorized, expectLoaded: false)
        guard navigationID == priorNav, currentURL == priorURL else {
            throw BrowserControllerError.stale("Page state changed during approval.")
        }

        let obs = try await performPermittedLoad(destination, authorized: authorized, isBack: false)
        let readback = BrowserReadback(
            origin: obs.origin,
            path: obs.path,
            title: obs.title,
            summary: "Loaded \(obs.origin)\(obs.path) · \(obs.title)",
            domChanged: true,
            urlChanged: true,
            liveRegions: obs.liveRegions,
            excerpt: obs.textSummary.isEmpty ? nil : obs.textSummary,
            untrusted: true
        )
        return BrowserStepResult(action: .open(destination), summary: readback.summary, readback: readback, observation: obs)
    }

    /// Captures a fresh, sanitized, secret-free observation of the current live DOM.
    public func observe(authorized: @MainActor () -> Bool) async throws -> DOMPageObservation {
        try beginExclusive()
        defer { running = false }
        try validateActiveState(authorized: authorized, expectLoaded: true)
        return try await observeInternal(authorized: authorized, requireNoCredentials: false)
    }

    /// Follows a uniquely matched visible link on the same origin with explicit approval and readback.
    public func followLink(
        named rawTitle: String,
        authorized: @MainActor () -> Bool,
        approve: @MainActor (BrowserActionReview) async -> Bool
    ) async throws -> BrowserStepResult {
        try beginExclusive()
        defer { running = false }

        let needle = VideoResult.normalize(rawTitle)
        guard !needle.isEmpty, BrowserControlPolicy.safeUserText(rawTitle, maxLength: 512) else {
            throw BrowserControllerError.invalidRequest("Enter the exact visible link name.")
        }
        try validateActiveState(authorized: authorized, expectLoaded: true)
        let sourceURL = try requireCurrentURL()
        let navID = navigationID

        let before = try await observeInternal(authorized: authorized, requireNoCredentials: true)
        let destination = try resolveUniqueLink(named: needle, in: latestRawSnapshot, sourceURL: sourceURL)
        guard let origin = normalizedOrigin(of: destination) else {
            throw BrowserControllerError.unsafeURL(destination.absoluteString)
        }
        if let boundOriginURL, !BrowserControlPolicy.sameOrigin(destination, boundOriginURL) {
            throw BrowserControllerError.originMismatch(
                expected: boundOrigin ?? boundOriginURL.absoluteString,
                actual: origin
            )
        }

        let review = BrowserActionReview(
            kind: .followLink,
            origin: origin,
            summary: "Follow link “\(rawTitle.trimmingCharacters(in: .whitespacesAndNewlines))” to \(destination.absoluteString)",
            destinationURL: destination,
            controlLabel: rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard await approve(review) else { throw BrowserControllerError.declined }
        try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: sourceURL, expectedNavID: navID)

        _ = try await observeInternal(authorized: authorized, requireNoCredentials: true)
        let rechecked = try resolveUniqueLink(named: needle, in: latestRawSnapshot, sourceURL: sourceURL)
        guard rechecked == destination else {
            throw BrowserControllerError.stale("The link changed during approval.")
        }
        try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: sourceURL, expectedNavID: navID)

        let obs = try await performPermittedLoad(destination, authorized: authorized, isBack: false)
        let readback = BrowserReadback(
            origin: obs.origin,
            path: obs.path,
            title: obs.title,
            summary: "Opened “\(obs.title)” at \(obs.origin)\(obs.path)",
            domChanged: true,
            urlChanged: destination != sourceURL || obs.revisionToken != before.revisionToken,
            liveRegions: obs.liveRegions,
            excerpt: obs.textSummary.isEmpty ? nil : obs.textSummary,
            untrusted: true
        )
        return BrowserStepResult(action: .followLink(rawTitle), summary: readback.summary, readback: readback, observation: obs)
    }

    /// Activates a unique visible safe interactive DOM control (tab, filter, toggle, button)
    /// and awaits bounded dynamic DOM settlement with readback verification.
    public func clickControl(
        named rawLabel: String,
        group rawGroup: String? = nil,
        authorized: @MainActor () -> Bool,
        approve: @MainActor (BrowserActionReview) async -> Bool
    ) async throws -> BrowserStepResult {
        try beginExclusive()
        defer { running = false }

        let needle = VideoResult.normalize(rawLabel)
        let groupNeedle = rawGroup.map(VideoResult.normalize)
        guard !needle.isEmpty, BrowserControlPolicy.safeUserText(rawLabel, maxLength: 256) else {
            throw BrowserControllerError.invalidRequest("Enter the exact visible control name.")
        }
        try validateActiveState(authorized: authorized, expectLoaded: true)
        let sourceURL = try requireCurrentURL()
        let navID = navigationID

        let before = try await observeInternal(authorized: authorized, requireNoCredentials: true)
        guard let beforeRaw = latestRawSnapshot, let token = latestRevisionToken else {
            throw BrowserControllerError.stale("Observation unavailable.")
        }
        let target = try resolveUniqueControl(
            needle: needle,
            groupNeedle: groupNeedle,
            in: before,
            raw: beforeRaw
        )

        let origin = try approvalOrigin(for: sourceURL)
        let review = BrowserActionReview(
            kind: .clickControl,
            origin: origin,
            summary: "Click “\(target.label)” on \(origin)",
            controlLabel: target.label,
            controlGroup: target.group.isEmpty ? nil : target.group
        )
        guard await approve(review) else { throw BrowserControllerError.declined }
        try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: sourceURL, expectedNavID: navID)

        let fresh = try await observeInternal(authorized: authorized, requireNoCredentials: true, priorToken: token)
        guard let freshRaw = latestRawSnapshot, let freshToken = latestRevisionToken else {
            throw BrowserControllerError.stale("Observation unavailable after approval.")
        }
        let rechecked = try resolveUniqueControl(
            needle: needle,
            groupNeedle: groupNeedle,
            in: fresh,
            raw: freshRaw
        )
        guard freshRaw.sameControls,
              rechecked.id == target.id,
              rechecked.label == target.label,
              rechecked.group == target.group,
              rechecked.role == target.role,
              freshRaw.controls.count == beforeRaw.controls.count,
              freshRaw.controls[rechecked.id - 1].matchesIdentity(beforeRaw.controls[target.id - 1]) else {
            throw BrowserControllerError.stale("The control changed during approval.")
        }
        try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: sourceURL, expectedNavID: navID)

        let replyJSON = try await evalController(
            Self.clickAndSettleScript,
            arguments: [
                "token": freshToken,
                "address": sourceURL.absoluteString,
                "controlId": rechecked.id,
                "settleTimeoutMs": 2200,
                "quietMs": 120
            ]
        )
        guard let reply = try? JSONDecoder().decode(ControlClickReply.self, from: Data(replyJSON.utf8)) else {
            throw BrowserControllerError.uncertain("Could not decode control activation result. Check the page before retrying.")
        }
        switch reply.state {
        case "clicked": break
        case "changed":
            throw BrowserControllerError.stale("The control changed before activation. Nothing was clicked.")
        case "challenge":
            needsCheck = true
            throw BrowserControllerError.challenge
        case "credentials":
            throw BrowserControllerError.credentials
        default:
            throw BrowserControllerError.uncertain("Control activation state could not be confirmed.")
        }

        // Handle same-origin SPA pushState / replaceState updates safely.
        try await reconcilePostActionURL(previousURL: sourceURL, authorized: authorized)

        let after = try await observeInternal(authorized: authorized, requireNoCredentials: true)
        let urlChanged = currentURL != sourceURL
        // Updates that finished while the card was open cannot verify this click.
        let domChanged = urlChanged
            || after.liveRegions != fresh.liveRegions
            || after.textSummary != fresh.textSummary
            || after.fields != fresh.fields
            || after.links != fresh.links
            || after.controls != fresh.controls

        guard domChanged else {
            throw BrowserControllerError.unverified("Clicked “\(target.label)”, but no DOM update or state change was observed.")
        }

        let liveSummary = after.liveRegions.map(\.text).filter { !$0.isEmpty }.joined(separator: " · ")
        let summaryText = liveSummary.isEmpty
            ? "Activated “\(target.label)” on \(after.origin)\(after.path)."
            : "Activated “\(target.label)” · \(liveSummary)"
        let readback = BrowserReadback(
            origin: after.origin,
            path: after.path,
            title: after.title,
            summary: summaryText,
            domChanged: true,
            urlChanged: urlChanged,
            liveRegions: after.liveRegions,
            excerpt: liveSummary.isEmpty ? (after.textSummary.isEmpty ? nil : after.textSummary) : liveSummary,
            untrusted: true
        )
        return BrowserStepResult(
            action: .clickControl(label: rawLabel, group: rawGroup),
            summary: summaryText,
            readback: readback,
            observation: after
        )
    }

    /// Runs an approved search either via interactive live DOM search/filtering or a safe same-origin GET search form.
    public func search(
        _ rawQuery: String,
        authorized: @MainActor () -> Bool,
        approve: @MainActor (BrowserActionReview) async -> Bool
    ) async throws -> BrowserStepResult {
        try beginExclusive()
        defer { running = false }

        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, BrowserControlPolicy.safeUserText(query, maxLength: 200) else {
            throw BrowserControllerError.invalidRequest("Enter a short, non-sensitive search query.")
        }
        try validateActiveState(authorized: authorized, expectLoaded: true)
        let sourceURL = try requireCurrentURL()
        let navID = navigationID

        _ = try await observeInternal(authorized: authorized, requireNoCredentials: true)
        let plan = try await inspectSearchTarget(sourceURL: sourceURL, query: query)

        switch plan {
        case .getNavigation(let destination, let fieldLabel):
            guard permits(destination), let origin = normalizedOrigin(of: destination) else {
                throw BrowserControllerError.unsafeURL(destination.absoluteString)
            }
            if let boundOriginURL, !BrowserControlPolicy.sameOrigin(destination, boundOriginURL) {
                throw BrowserControllerError.originMismatch(
                    expected: boundOrigin ?? boundOriginURL.absoluteString,
                    actual: origin
                )
            }
            let review = BrowserActionReview(
                kind: .search,
                origin: origin,
                summary: "Search “\(query)” at \(destination.absoluteString)",
                destinationURL: destination,
                controlLabel: fieldLabel,
                literalQuery: query
            )
            guard await approve(review) else { throw BrowserControllerError.declined }
            try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: sourceURL, expectedNavID: navID)

            let rechecked = try await inspectSearchTarget(sourceURL: sourceURL, query: query)
            guard case .getNavigation(let recheckedURL, _) = rechecked, recheckedURL == destination else {
                throw BrowserControllerError.stale("Search form changed during approval.")
            }
            let obs = try await performPermittedLoad(destination, authorized: authorized, isBack: false)
            let readback = BrowserReadback(
                origin: obs.origin,
                path: obs.path,
                title: obs.title,
                summary: "Search results loaded for “\(query)” · \(obs.title)",
                domChanged: true,
                urlChanged: true,
                liveRegions: obs.liveRegions,
                excerpt: obs.textSummary.isEmpty ? nil : obs.textSummary,
                untrusted: true
            )
            return BrowserStepResult(action: .search(query), summary: readback.summary, readback: readback, observation: obs)

        case .liveDOM(let token, let fieldLabel, let triggerButtonLabel):
            let origin = try approvalOrigin(for: sourceURL)
            let review = BrowserActionReview(
                kind: .search,
                origin: origin,
                summary: "Search “\(query)” in “\(fieldLabel)” on \(origin)",
                controlLabel: fieldLabel,
                literalQuery: query
            )
            guard await approve(review) else { throw BrowserControllerError.declined }
            try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: sourceURL, expectedNavID: navID)

            let rechecked = try await inspectSearchTarget(sourceURL: sourceURL, query: query, approvedToken: token)
            guard case .liveDOM(_, let freshLabel, let freshTrigger) = rechecked,
                  freshLabel == fieldLabel, freshTrigger == triggerButtonLabel else {
                throw BrowserControllerError.stale("Search input changed during approval.")
            }
            let fresh = try await observeInternal(authorized: authorized, requireNoCredentials: true)
            try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: sourceURL, expectedNavID: navID)
            let replyJSON = try await evalController(
                Self.liveSearchScript,
                arguments: [
                    "token": token,
                    "address": sourceURL.absoluteString,
                    "query": query,
                    "settleTimeoutMs": 2200,
                    "quietMs": 120
                ]
            )
            guard let reply = try? JSONDecoder().decode(LiveSearchReply.self, from: Data(replyJSON.utf8)) else {
                throw BrowserControllerError.uncertain("Could not confirm live search execution.")
            }
            switch reply.state {
            case "applied": break
            case "changed":
                throw BrowserControllerError.stale("Search input changed before typing.")
            case "triggerChanged":
                throw BrowserControllerError.uncertain(
                    "The query was entered, but the page changed and the search button was skipped. Check the results before retrying."
                )
            case "rejected":
                throw BrowserControllerError.rejected("The search input rejected that query.")
            case "challenge":
                needsCheck = true
                throw BrowserControllerError.challenge
            case "credentials":
                throw BrowserControllerError.credentials
            default:
                throw BrowserControllerError.uncertain("Live search outcome is uncertain.")
            }
            guard reply.readbackValue == query else {
                throw BrowserControllerError.unverified("Search input does not hold the approved query.")
            }

            try await reconcilePostActionURL(previousURL: sourceURL, authorized: authorized)
            let after = try await observeInternal(authorized: authorized, requireNoCredentials: true)
            let urlChanged = currentURL != sourceURL
            // Transient mutations (e.g. focus styling) are useful only for settling.
            let domChanged = urlChanged
                || after.liveRegions != fresh.liveRegions
                || after.textSummary != fresh.textSummary
                || after.links != fresh.links
            guard domChanged else {
                throw BrowserControllerError.unverified("The query was typed, but no results update was observed.")
            }
            let liveSummary = after.liveRegions.map(\.text).filter { !$0.isEmpty }.joined(separator: " · ")
            let summaryText = liveSummary.isEmpty
                ? "Searched “\(query)” on \(after.origin)\(after.path)."
                : "Searched “\(query)” · \(liveSummary)"
            let readback = BrowserReadback(
                origin: after.origin,
                path: after.path,
                title: after.title,
                summary: summaryText,
                domChanged: domChanged,
                urlChanged: urlChanged,
                liveRegions: after.liveRegions,
                excerpt: liveSummary.isEmpty ? (after.textSummary.isEmpty ? nil : after.textSummary) : liveSummary,
                untrusted: true
            )
            return BrowserStepResult(action: .search(query), summary: summaryText, readback: readback, observation: after)
        }
    }

    /// Fills one or more visible form fields on the live DOM with explicit approval, revalidation,
    /// dynamic settlement, and exact readback verification. Never submits the form.
    public func fillForm(
        entries: [DOMFormEntry],
        expectedRevision: String? = nil,
        authorized: @MainActor () -> Bool,
        approve: @MainActor (BrowserActionReview) async -> Bool
    ) async throws -> BrowserStepResult {
        if let expectedRevision, !isCurrentRevision(expectedRevision) {
            throw BrowserControllerError.stale("The field observation is no longer current.")
        }
        try beginExclusive()
        defer { running = false }

        try validateActiveState(authorized: authorized, expectLoaded: true)
        let sourceURL = try requireCurrentURL()
        let navID = navigationID

        let before = try await observeInternal(
            authorized: authorized, requireNoCredentials: true, priorToken: expectedRevision ?? ""
        )
        guard !before.hasCredentials else { throw BrowserControllerError.credentials }
        guard let beforeRaw = latestRawSnapshot, let beforeToken = latestRevisionToken, !beforeRaw.overflow else {
            throw BrowserControllerError.gated("This page has too many fields to verify safely.")
        }
        if expectedRevision != nil && (!beforeRaw.sameFields || !before.complete) {
            throw BrowserControllerError.stale("The form changed before review. Nothing was written.")
        }
        guard !entries.isEmpty, entries.count <= DOMFormPolicy.entryLimit else {
            throw BrowserControllerError.invalidRequest("Provide between 1 and \(DOMFormPolicy.entryLimit) form entries.")
        }

        var changes: [DOMFormReview.Change] = []
        var wire: [[String: Any]] = []
        var used: Set<Int> = []
        for entry in entries {
            guard let field = before.fields.first(where: { $0.id == entry.field }),
                  used.insert(entry.field).inserted else {
                throw BrowserControllerError.invalidRequest("Invalid or duplicate form field #\(entry.field).")
            }
            guard field.gate == nil, !field.label.isEmpty else {
                throw BrowserControllerError.gated("Field “\(field.label)” is restricted.")
            }
            guard DOMFormPolicy.accepts(entry.value, in: field) else {
                throw BrowserControllerError.invalidRequest("Value is not permitted for field “\(field.label)”.")
            }
            if case .text(let text) = entry.value, RequestSecrets.blocks(text) {
                throw BrowserControllerError.rejected("Secret or credential values cannot be entered automatically.")
            }
            let sameNamed = before.fields.filter {
                $0.label == field.label && $0.group == field.group && $0.kind == field.kind
            }
            guard sameNamed.count == 1 else {
                throw BrowserControllerError.ambiguous("Multiple fields share the label “\(field.label)”.")
            }
            changes.append(.init(
                label: field.label,
                group: field.group,
                value: entry.value,
                replaces: field.filled && ![.checkbox, .radio].contains(field.kind)
            ))
            var item: [String: Any] = ["field": entry.field, "kind": field.kind.rawValue]
            switch entry.value {
            case .text(let text), .option(let text): item["text"] = text
            case .checked(let on): item["on"] = on
            }
            wire.append(item)
        }

        let fieldSummary = changes.map(\.label).joined(separator: ", ")
        let origin = try approvalOrigin(for: sourceURL)
        let review = BrowserActionReview(
            kind: .fillForm,
            origin: origin,
            summary: "Update \(fieldSummary) on \(origin) (without submitting)",
            formChanges: changes
        )
        guard await approve(review) else { throw BrowserControllerError.declined }
        try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: sourceURL, expectedNavID: navID)

        let fresh = try await observeInternal(authorized: authorized, requireNoCredentials: true, priorToken: beforeToken)
        guard !fresh.hasCredentials else { throw BrowserControllerError.credentials }
        guard let freshRaw = latestRawSnapshot, let freshToken = latestRevisionToken, !freshRaw.overflow else {
            throw BrowserControllerError.stale("Form state could not be revalidated.")
        }
        guard freshRaw.sameFields,
              freshRaw.fields.count == beforeRaw.fields.count,
              zip(freshRaw.fields, beforeRaw.fields).allSatisfy({ $0.matches($1) }) else {
            throw BrowserControllerError.stale("The form changed during approval. Nothing was written.")
        }
        try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: sourceURL, expectedNavID: navID)

        let writeJSON = try await evalController(
            Self.formWriteAndSettleScript,
            arguments: [
                "token": freshToken,
                "address": sourceURL.absoluteString,
                "entries": wire,
                "settleTimeoutMs": 1800,
                "quietMs": 120
            ]
        )
        guard let reply = try? JSONDecoder().decode(FormWriteReply.self, from: Data(writeJSON.utf8)) else {
            throw BrowserControllerError.uncertain("Could not confirm form write. Check the page before repeating.")
        }
        switch reply.state {
        case "sent": break
        case "changed":
            throw BrowserControllerError.stale("The form changed right before dispatch. Nothing was written.")
        case "rejected":
            throw BrowserControllerError.rejected("The page rejected the value for field #\(reply.field). Nothing was written.")
        case "challenge":
            needsCheck = true
            throw BrowserControllerError.challenge
        case "credentials":
            throw BrowserControllerError.credentials
        default:
            throw BrowserControllerError.uncertain("The form write did not finish cleanly. Check the page before repeating.")
        }

        // Verify exact readback in isolated world after settlement.
        let verifyJSON = try await evalController(
            Self.formVerifyScript,
            arguments: [
                "token": freshToken,
                "address": sourceURL.absoluteString,
                "entries": wire
            ]
        )
        guard let mismatched = try? JSONDecoder().decode([Int].self, from: Data(verifyJSON.utf8)),
              navigationID == navID, view.url == sourceURL, !loading, !view.isLoading else {
            throw BrowserControllerError.uncertain("Could not verify written field values after settlement.")
        }
        guard mismatched.isEmpty else {
            throw BrowserControllerError.unverified("Field(s) \(mismatched.map(String.init).joined(separator: ", ")) did not retain the approved value.")
        }

        let after = try await observeInternal(authorized: authorized, requireNoCredentials: true)
        guard !after.hasCredentials else { throw BrowserControllerError.credentials }
        guard boundOrigin == origin, view.url == sourceURL else {
            throw BrowserControllerError.uncertain("Page changed unexpectedly after filling.")
        }

        let action: BrowserPlannedAction
        if entries.count == 1, let single = entries.first, let change = changes.first {
            switch single.value {
            case .text(let value): action = .fillField(label: change.label, value: value)
            case .checked(let on): action = .setCheckbox(label: change.label, checked: on)
            case .option(let opt): action = .chooseOption(label: change.label, option: opt)
            }
        } else {
            action = .readForm
        }
        let liveSummary = after.liveRegions.map(\.text).filter { !$0.isEmpty }.joined(separator: " · ")
        let summaryText = liveSummary.isEmpty
            ? "Verified \(fieldSummary) on \(after.origin). Canopy did not submit the form."
            : "Verified \(fieldSummary) on \(after.origin) · \(liveSummary). Canopy did not submit the form."
        let readback = BrowserReadback(
            origin: after.origin,
            path: after.path,
            title: after.title,
            summary: summaryText,
            domChanged: true,
            urlChanged: false,
            liveRegions: after.liveRegions,
            excerpt: liveSummary.isEmpty ? nil : liveSummary,
            untrusted: true
        )
        return BrowserStepResult(action: action, summary: summaryText, readback: readback, observation: after)
    }

    /// Navigates back one step using WebKit's real `WKBackForwardList` (supports both cross-document
    /// history and same-document SPA `pushState` / `#fragment` history) with explicit approval.
    public func goBack(
        authorized: @MainActor () -> Bool,
        approve: @MainActor (BrowserActionReview) async -> Bool
    ) async throws -> BrowserStepResult {
        try beginExclusive()
        defer { running = false }

        try validateActiveState(authorized: authorized, expectLoaded: true)
        let sourceURL = try requireCurrentURL()
        let navID = navigationID
        guard view.canGoBack, let backItem = view.backForwardList.backItem else {
            throw BrowserControllerError.invalidRequest("There is no previous page in browser history.")
        }
        let destination = backItem.url
        guard let origin = normalizedOrigin(of: destination, allowFragment: true),
              let boundOriginURL,
              BrowserControlPolicy.sameOrigin(destination, boundOriginURL) else {
            throw BrowserControllerError.unsafeURL(destination.absoluteString)
        }

        let review = BrowserActionReview(
            kind: .goBack,
            origin: origin,
            summary: "Go back to \(destination.absoluteString)",
            destinationURL: destination
        )
        guard await approve(review) else { throw BrowserControllerError.declined }
        try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: sourceURL, expectedNavID: navID)
        guard view.canGoBack, view.backForwardList.backItem?.url == destination else {
            throw BrowserControllerError.stale("Browser history changed during approval.")
        }

        let obs = try await performPermittedBack(expecting: destination, authorized: authorized)
        let readback = BrowserReadback(
            origin: obs.origin,
            path: obs.path,
            title: obs.title,
            summary: "Returned to \(obs.origin)\(obs.path) · \(obs.title)",
            domChanged: true,
            urlChanged: true,
            liveRegions: obs.liveRegions,
            excerpt: obs.textSummary.isEmpty ? nil : obs.textSummary,
            untrusted: true
        )
        return BrowserStepResult(action: .goBack, summary: readback.summary, readback: readback, observation: obs)
    }

    /// Scrolls smoothly/instantly to a unique visible heading or section in the isolated content world.
    public func scrollTo(
        _ rawSection: String,
        authorized: @MainActor () -> Bool
    ) async throws -> BrowserStepResult {
        try beginExclusive()
        defer { running = false }

        let needle = VideoResult.normalize(rawSection)
        guard !needle.isEmpty, BrowserControlPolicy.safeUserText(rawSection, maxLength: 256) else {
            throw BrowserControllerError.invalidRequest("Enter the exact visible section name.")
        }
        try validateActiveState(authorized: authorized, expectLoaded: true)
        let sourceURL = try requireCurrentURL()
        let navID = navigationID

        let rawJSON = try await evalController(
            Self.scrollToScript,
            arguments: ["needle": needle, "address": sourceURL.absoluteString]
        )
        try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: sourceURL, expectedNavID: navID)
        guard let reply = try? JSONDecoder().decode(ScrollReply.self, from: Data(rawJSON.utf8)),
              URL(string: reply.url) == sourceURL else {
            throw BrowserControllerError.stale("Page changed while scrolling.")
        }
        if reply.challenge || WebTarget.humanCheck(sourceURL, title: reply.title) {
            needsCheck = true
            throw BrowserControllerError.challenge
        }
        if reply.count == 0 {
            throw BrowserControllerError.absent("Could not find exact visible section “\(rawSection)”.")
        }
        if reply.count > 1 {
            throw BrowserControllerError.ambiguous("Multiple visible sections match “\(rawSection)”.")
        }
        let obs = try await observeInternal(authorized: authorized, requireNoCredentials: false)
        let moved = abs(reply.afterY - reply.beforeY) > 0.5
        let summaryText = moved ? "Scrolled to “\(rawSection)”." : "Section “\(rawSection)” is already in view."
        let readback = BrowserReadback(
            origin: obs.origin,
            path: obs.path,
            title: obs.title,
            summary: summaryText,
            domChanged: moved,
            urlChanged: false,
            liveRegions: obs.liveRegions,
            excerpt: nil,
            untrusted: true
        )
        return BrowserStepResult(action: .scrollTo(rawSection), summary: summaryText, readback: readback, observation: obs)
    }

    /// Adjusts zoom within [0.5, 2.5] and verifies exact zoom readback with unchanged origin/URL.
    public func zoom(
        delta: Double,
        authorized: @MainActor () -> Bool
    ) async throws -> BrowserStepResult {
        try beginExclusive()
        defer { running = false }

        try validateActiveState(authorized: authorized, expectLoaded: true)
        let sourceURL = try requireCurrentURL()
        let navID = navigationID
        let targetZoom = min(2.5, max(0.5, zoom + delta))
        zoom = targetZoom
        view.pageZoom = targetZoom
        try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: sourceURL, expectedNavID: navID)
        guard abs(view.pageZoom - targetZoom) < 0.001 else {
            throw BrowserControllerError.unverified("Could not verify updated page zoom.")
        }
        let obs = try await observeInternal(authorized: authorized, requireNoCredentials: false)
        let pct = Int((view.pageZoom * 100).rounded())
        let summaryText = "Zoom set to \(pct)%."
        let readback = BrowserReadback(
            origin: obs.origin,
            path: obs.path,
            title: obs.title,
            summary: summaryText,
            domChanged: false,
            urlChanged: false,
            liveRegions: obs.liveRegions,
            excerpt: nil,
            untrusted: true
        )
        return BrowserStepResult(action: .zoom(delta), summary: summaryText, readback: readback, observation: obs)
    }

    /// Reads sanitized visible untrusted text from the current page (refusing credential pages and never exporting input values).
    public func readPage(authorized: @MainActor () -> Bool) async throws -> BrowserStepResult {
        try beginExclusive()
        defer { running = false }

        try validateActiveState(authorized: authorized, expectLoaded: true)
        let obs = try await observeInternal(authorized: authorized, requireNoCredentials: true)
        guard !obs.textSummary.isEmpty else {
            throw BrowserControllerError.absent("No readable page text was found.")
        }
        let summaryText = "Page text (untrusted) · \(obs.origin)\(obs.path)\n\(obs.textSummary)"
        let readback = BrowserReadback(
            origin: obs.origin,
            path: obs.path,
            title: obs.title,
            summary: summaryText,
            domChanged: false,
            urlChanged: false,
            liveRegions: obs.liveRegions,
            excerpt: obs.textSummary,
            untrusted: true
        )
        return BrowserStepResult(action: .readPage, summary: summaryText, readback: readback, observation: obs)
    }

    /// Reads sanitized untrusted text from a specific visible live region, section, or labelled region.
    public func readSection(
        _ rawSection: String,
        authorized: @MainActor () -> Bool
    ) async throws -> BrowserStepResult {
        try beginExclusive()
        defer { running = false }

        let needle = VideoResult.normalize(rawSection)
        guard !needle.isEmpty, BrowserControlPolicy.safeUserText(rawSection, maxLength: 256) else {
            throw BrowserControllerError.invalidRequest("Enter the exact section or status name to read.")
        }
        try validateActiveState(authorized: authorized, expectLoaded: true)
        let sourceURL = try requireCurrentURL()
        let obs = try await observeInternal(authorized: authorized, requireNoCredentials: true)

        if needle == "status" || needle == "live status" || needle == "updates" {
            let liveText = obs.liveRegions.map(\.text).filter { !$0.isEmpty }.joined(separator: " · ")
            guard !liveText.isEmpty else {
                throw BrowserControllerError.absent("No visible status or live update region found.")
            }
            let summaryText = "Status (untrusted) · \(liveText)"
            let readback = BrowserReadback(
                origin: obs.origin,
                path: obs.path,
                title: obs.title,
                summary: summaryText,
                domChanged: false,
                urlChanged: false,
                liveRegions: obs.liveRegions,
                excerpt: liveText,
                untrusted: true
            )
            return BrowserStepResult(action: .readSection(rawSection), summary: summaryText, readback: readback, observation: obs)
        }

        let json = try await evalController(
            Self.readSectionScript,
            arguments: ["needle": needle, "address": sourceURL.absoluteString, "token": obs.revisionToken]
        )
        guard let reply = try? JSONDecoder().decode(SectionReadReply.self, from: Data(json.utf8)),
              URL(string: reply.url) == sourceURL else {
            throw BrowserControllerError.stale("Page changed while reading section.")
        }
        if reply.challenge { needsCheck = true; throw BrowserControllerError.challenge }
        if reply.count == 0 {
            throw BrowserControllerError.absent("Could not find visible section “\(rawSection)”.")
        }
        if reply.count > 1 {
            throw BrowserControllerError.ambiguous("Multiple visible sections match “\(rawSection)”.")
        }
        let sanitized = BrowserControlPolicy.sanitizeUntrustedExcerpt(reply.text, limit: 1500)
        guard !sanitized.isEmpty else {
            throw BrowserControllerError.absent("Section “\(rawSection)” has no readable text.")
        }
        let summaryText = "Section “\(rawSection)” (untrusted) · \(sanitized)"
        let readback = BrowserReadback(
            origin: obs.origin,
            path: obs.path,
            title: obs.title,
            summary: summaryText,
            domChanged: false,
            urlChanged: false,
            liveRegions: obs.liveRegions,
            excerpt: sanitized,
            untrusted: true
        )
        return BrowserStepResult(action: .readSection(rawSection), summary: summaryText, readback: readback, observation: obs)
    }

    // MARK: - Internal Navigation & Readiness

    private func normalizeURL(_ url: URL) -> URL {
        url.path.isEmpty ? url.appendingPathComponent("") : url
    }

    private func requireCurrentURL() throws -> URL {
        guard let url = currentURL ?? view.url else {
            throw BrowserControllerError.stale("Open a page first.")
        }
        return url
    }

    private func performPermittedLoad(
        _ destination: URL,
        authorized: @MainActor () -> Bool,
        isBack: Bool
    ) async throws -> DOMPageObservation {
        try validateActiveState(authorized: authorized, expectLoaded: false)
        resolveReadyWaiters(.cancelled)
        loading = true
        lastLoadError = nil
        needsCheck = false
        let navID = UUID()
        navigationID = navID
        allowedMainFrame = destination
        mainFramePermit = true
        let request = URLRequest(url: destination, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        let nav = view.load(request)
        requested = nav
        if nav == nil {
            loading = false
            mainFramePermit = false
            allowedMainFrame = nil
            throw BrowserControllerError.unavailable("Could not start web navigation.")
        }
        defer {
            mainFramePermit = false
            awaitingSameDocumentBack = false
        }

        let ready = await waitForReady(expecting: destination, timeout: .seconds(25))
        return try await finishNavigation(
            ready: ready,
            expectedURL: destination,
            expectedNavID: navID,
            authorized: authorized,
            isBack: isBack
        )
    }

    private func performPermittedBack(
        expecting destination: URL,
        authorized: @MainActor () -> Bool
    ) async throws -> DOMPageObservation {
        try validateActiveState(authorized: authorized, expectLoaded: true)
        resolveReadyWaiters(.cancelled)
        lastLoadError = nil
        needsCheck = false
        let navID = UUID()
        navigationID = navID
        allowedMainFrame = destination
        mainFramePermit = true
        awaitingSameDocumentBack = true
        let nav = view.goBack()
        requested = nav
        if view.url == destination && !view.isLoading {
            awaitingSameDocumentBack = false
            loading = false
        }
        defer {
            mainFramePermit = false
            awaitingSameDocumentBack = false
        }
        let ready = await waitForReady(expecting: destination, timeout: .seconds(20))
        return try await finishNavigation(
            ready: ready,
            expectedURL: destination,
            expectedNavID: navID,
            authorized: authorized,
            isBack: true
        )
    }

    private func finishNavigation(
        ready: PageReadyOutcome,
        expectedURL: URL,
        expectedNavID: UUID,
        authorized: @MainActor () -> Bool,
        isBack: Bool
    ) async throws -> DOMPageObservation {
        mainFramePermit = false
        switch ready {
        case .ready(let actual):
            guard actual == expectedURL else {
                throw BrowserControllerError.unexpectedNavigation(
                    expected: expectedURL.absoluteString,
                    actual: actual.absoluteString
                )
            }
        case .humanCheck:
            needsCheck = true
            throw BrowserControllerError.challenge
        case .unexpectedAddress(let expected, let actual):
            throw BrowserControllerError.unexpectedNavigation(
                expected: expected.absoluteString,
                actual: actual?.absoluteString ?? "none"
            )
        case .failed(let message):
            throw BrowserControllerError.unavailable(message)
        case .cancelled:
            throw stopped ? BrowserControllerError.stopped : BrowserControllerError.stale("Navigation was cancelled.")
        case .timedOut:
            view.stopLoading()
            loading = false
            throw BrowserControllerError.unavailable("Timed out waiting for page load.")
        }

        guard !stopped else { throw BrowserControllerError.stopped }
        guard authorized() else { throw BrowserControllerError.unauthorized }
        guard navigationID == expectedNavID, view.url == expectedURL else {
            throw BrowserControllerError.stale("Page changed immediately after load.")
        }

        if boundOriginURL == nil {
            boundOriginURL = expectedURL
            boundOrigin = normalizedOrigin(of: expectedURL)
        }
        currentURL = expectedURL
        canGoBack = view.canGoBack
        if isBack {
            if activeNavigationHistory.count > 1 { activeNavigationHistory.removeLast() }
        } else {
            activeNavigationHistory.append(expectedURL)
        }

        // Wait briefly for initial dynamic hydration/DOMContentLoaded microtasks to settle.
        _ = try? await evalController(Self.waitQuietScript, arguments: ["timeoutMs": 600, "quietMs": 80])
        try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: expectedURL, expectedNavID: expectedNavID)

        let obs = try await observeInternal(authorized: authorized, requireNoCredentials: false)
        if obs.hasChallenge {
            needsCheck = true
            throw BrowserControllerError.challenge
        }
        return obs
    }

    private func reconcilePostActionURL(previousURL: URL, authorized: @MainActor () -> Bool) async throws {
        try Task.checkCancellation()
        guard !stopped else { throw BrowserControllerError.stopped }
        guard authorized() else { throw BrowserControllerError.unauthorized }
        guard let latestURL = view.url else {
            throw BrowserControllerError.stale("Page URL became unavailable.")
        }
        if latestURL != previousURL {
            guard let boundOriginURL, BrowserControlPolicy.sameOrigin(latestURL, boundOriginURL) else {
                throw BrowserControllerError.originMismatch(
                    expected: boundOrigin ?? previousURL.absoluteString,
                    actual: latestURL.absoluteString
                )
            }
            if WebTarget.humanCheck(latestURL, title: view.title) {
                needsCheck = true
                throw BrowserControllerError.challenge
            }
            guard permits(latestURL, allowFragment: true) else {
                throw BrowserControllerError.unexpectedNavigation(
                    expected: previousURL.absoluteString,
                    actual: latestURL.absoluteString
                )
            }
            currentURL = latestURL
            canGoBack = view.canGoBack
            activeNavigationHistory.append(latestURL)
        }
    }

    private func waitForReady(
        expecting expectedURL: URL,
        timeout: Duration
    ) async -> PageReadyOutcome {
        var outcome: PageReadyOutcome
        if loading || view.isLoading || awaitingSameDocumentBack {
            let waiterID = UUID()
            let timeoutTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                self?.resolveReadyWaiter(id: waiterID, outcome: .timedOut)
            }
            outcome = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled, !stopped else {
                        continuation.resume(returning: .cancelled)
                        return
                    }
                    if !loading && !view.isLoading && !awaitingSameDocumentBack {
                        continuation.resume(returning: immediateReadyOutcome())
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
        } else {
            outcome = immediateReadyOutcome()
        }

        if case .ready(let actual) = outcome {
            if needsCheck || WebTarget.humanCheck(actual, title: view.title) {
                needsCheck = true
                return .humanCheck(actual)
            }
            if actual != expectedURL {
                return .unexpectedAddress(expected: expectedURL, actual: actual)
            }
            if let latestURL = view.url, latestURL != expectedURL {
                return .unexpectedAddress(expected: expectedURL, actual: latestURL)
            }
        }
        return outcome
    }

    private func immediateReadyOutcome() -> PageReadyOutcome {
        if stopped { return .cancelled }
        if let lastLoadError { return .failed(lastLoadError) }
        if needsCheck || WebTarget.humanCheck(view.url, title: view.title) {
            return .humanCheck(view.url)
        }
        if let url = view.url { return .ready(url) }
        return .cancelled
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

    private func settleSameDocumentBack(to url: URL?, canGoBack: Bool, title: String?, isLoading: Bool) {
        self.canGoBack = canGoBack
        guard awaitingSameDocumentBack, !loading, !isLoading, let url else { return }
        // Ignore stale KVO emissions still carrying the pre-back URL.
        if let expected = allowedMainFrame, url != expected, url == currentURL { return }
        awaitingSameDocumentBack = false
        needsCheck = WebTarget.humanCheck(url, title: title)
        if needsCheck {
            resolveReadyWaiters(.humanCheck(url))
        } else {
            resolveReadyWaiters(.ready(url))
        }
    }

    // MARK: - Internal Observation & Target Resolution

    private func evalController(_ script: String, arguments: [String: Any] = [:]) async throws -> String {
        try Task.checkCancellation()
        guard !stopped else { throw BrowserControllerError.stopped }
        return try await withCheckedThrowingContinuation { continuation in
            view.callAsyncJavaScript(script, arguments: arguments, in: nil, in: Self.controllerWorld) { result in
                switch result {
                case .success(let value):
                    if let string = value as? String {
                        continuation.resume(returning: string)
                    } else {
                        continuation.resume(throwing: BrowserControllerError.unavailable("Browser script returned no data."))
                    }
                case .failure(let error):
                    continuation.resume(throwing: BrowserControllerError.unavailable(error.localizedDescription))
                }
            }
        }
    }

    private func observeInternal(
        authorized: @MainActor () -> Bool,
        requireNoCredentials: Bool,
        priorToken: String = ""
    ) async throws -> DOMPageObservation {
        try validateActiveState(authorized: authorized, expectLoaded: true)
        let url = try requireCurrentURL()
        let navID = navigationID
        let token = UUID().uuidString

        let json = try await evalController(
            Self.observeScript,
            arguments: [
                "token": token,
                "prior": priorToken,
                "fieldLimit": DOMFormPolicy.fieldLimit,
                "controlLimit": 200,
                "linkLimit": 300
            ]
        )
        try validateActiveState(authorized: authorized, expectLoaded: true, expectedURL: url, expectedNavID: navID)
        guard let raw = try? JSONDecoder().decode(RawObservation.self, from: Data(json.utf8)),
              URL(string: raw.url) == url,
              let origin = normalizedOrigin(of: url, allowFragment: true) else {
            throw BrowserControllerError.stale("Page state changed during observation.")
        }
        if raw.hasMetaRefresh {
            throw BrowserControllerError.unexpectedNavigation(
                expected: url.absoluteString,
                actual: "meta-refresh"
            )
        }
        let hasChallenge = raw.challenge || WebTarget.humanCheck(url, title: raw.title)
        if hasChallenge {
            needsCheck = true
            throw BrowserControllerError.challenge
        }

        let fields = raw.fields.enumerated().map { DOMFormPolicy.field($1, id: $0 + 1) }
        let hasCredentials = raw.credentials || fields.contains { $0.gate == .credential }
        if requireNoCredentials && hasCredentials {
            throw BrowserControllerError.credentials
        }

        let controls: [DOMControlElement] = raw.controls.enumerated().map { index, item in
            let allTexts = [item.label, item.group] + item.hints
            let gate: DOMControlElement.Gate?
            if BrowserControlPolicy.isCredentialText(allTexts) {
                gate = .credential
            } else if BrowserControlPolicy.isRiskyControl(label: item.label, hints: item.hints, isSubmit: item.isSubmit) {
                gate = .risky
            } else if !allTexts.allSatisfy(DOMFormPolicy.safe) {
                gate = .unsafeText
            } else if item.locked {
                gate = .locked
            } else {
                gate = nil
            }
            let safeLabel = DOMFormPolicy.safe(item.label) ? item.label : ""
            let safeGroup = DOMFormPolicy.safe(item.group) ? item.group : ""
            return DOMControlElement(
                id: index + 1,
                role: item.role,
                label: gate == .unsafeText ? "" : safeLabel,
                group: gate == .unsafeText ? "" : safeGroup,
                selected: item.selected,
                expanded: item.expanded,
                pressed: item.pressed,
                gate: gate
            )
        }

        let links: [DOMLinkElement] = raw.links.enumerated().map { index, item in
            let safeLabel = DOMFormPolicy.safe(item.label)
            let resolved = URL(string: item.rawHref, relativeTo: url)?.absoluteURL
            let sameOrigin = resolved.map { BrowserControlPolicy.sameOrigin($0, url) } ?? false
            let permitted = resolved.map {
                !item.rawHref.contains("/../")
                    && !item.rawHref.contains("/./")
                    && $0.absoluteString == item.resolvedHref
                    && permits($0)
            } ?? false
            let gate: DOMLinkElement.Gate?
            if !safeLabel {
                gate = .unsafeText
            } else if !sameOrigin {
                gate = .crossOrigin
            } else if !permitted {
                gate = .unsafeURL
            } else {
                gate = nil
            }
            return DOMLinkElement(
                id: index + 1,
                label: safeLabel ? item.label : "",
                path: gate == nil && !item.privatePath ? resolved?.path : nil,
                sameOrigin: sameOrigin,
                gate: gate
            )
        }

        let sections = raw.sections.compactMap { s -> String? in
            let cleaned = BrowserControlPolicy.sanitizeUntrustedExcerpt(s, limit: 180)
            return cleaned.isEmpty ? nil : cleaned
        }

        let liveRegions: [DOMReadbackItem] = raw.liveRegions.compactMap { item in
            let cleaned = BrowserControlPolicy.sanitizeUntrustedExcerpt(item.text, limit: 500)
            guard !cleaned.isEmpty else { return nil }
            let safeLabel = DOMFormPolicy.safe(item.label) ? item.label : ""
            return DOMReadbackItem(role: item.role, label: safeLabel, text: cleaned, untrusted: true)
        }

        let safeTitle = BrowserControlPolicy.sanitizeUntrustedExcerpt(raw.title, limit: 180)
        let safeSummary = hasCredentials ? "" : BrowserControlPolicy.sanitizeUntrustedExcerpt(raw.textSummary, limit: 1500)

        domVersion += 1
        let observation = DOMPageObservation(
            origin: raw.privateOrigin ? "[redacted]" : origin,
            path: raw.privatePath ? "[redacted]" : (url.path.isEmpty ? "/" : url.path),
            title: safeTitle,
            revisionToken: token,
            domVersion: domVersion,
            complete: raw.complete && !raw.overflow,
            hasCredentials: hasCredentials,
            hasChallenge: false,
            canGoBack: view.canGoBack,
            zoom: view.pageZoom,
            links: links,
            controls: controls,
            fields: fields,
            sections: sections,
            liveRegions: liveRegions,
            textSummary: safeSummary,
            untrusted: true
        )
        latestRawSnapshot = raw
        latestRevisionToken = token
        lastObservation = observation
        return observation
    }

    private func resolveUniqueLink(
        named needle: String,
        in raw: RawObservation?,
        sourceURL: URL
    ) throws -> URL {
        guard let raw else { throw BrowserControllerError.stale("No observation available.") }
        guard !raw.linkOverflow else {
            throw BrowserControllerError.ambiguous("Too many links on the page to match uniquely.")
        }
        let matches = raw.links.filter { VideoResult.normalize($0.label) == needle }
        guard let first = matches.first else {
            throw BrowserControllerError.absent("No visible link matches “\(needle)”.")
        }
        guard matches.count == 1 else {
            throw BrowserControllerError.ambiguous("Multiple visible links match “\(needle)”.")
        }
        guard DOMFormPolicy.safe(first.label) else {
            throw BrowserControllerError.gated("That link text failed safety checks.")
        }
        guard !first.rawHref.isEmpty,
              !first.rawHref.contains("/../"),
              !first.rawHref.contains("/./"),
              let destination = URL(string: first.rawHref, relativeTo: sourceURL)?.absoluteURL,
              destination.absoluteString == first.resolvedHref,
              permits(destination) else {
            throw BrowserControllerError.unsafeURL(first.resolvedHref)
        }
        return destination
    }

    private func resolveUniqueControl(
        needle: String,
        groupNeedle: String?,
        in observation: DOMPageObservation,
        raw: RawObservation
    ) throws -> DOMControlElement {
        guard !raw.controlOverflow else {
            throw BrowserControllerError.ambiguous("Too many controls on the page to match uniquely.")
        }
        let matchingIndices = raw.controls.indices.filter { idx in
            let item = raw.controls[idx]
            guard VideoResult.normalize(item.label) == needle else { return false }
            if let groupNeedle, !groupNeedle.isEmpty {
                return VideoResult.normalize(item.group) == groupNeedle
            }
            return true
        }
        guard let firstIndex = matchingIndices.first else {
            throw BrowserControllerError.absent("No visible control matches “\(needle)”.")
        }
        guard matchingIndices.count == 1 else {
            throw BrowserControllerError.ambiguous("Multiple visible controls match “\(needle)”.")
        }
        let control = observation.controls[firstIndex]
        switch control.gate {
        case .risky:
            throw BrowserControllerError.riskyControl(raw.controls[firstIndex].label)
        case .credential:
            throw BrowserControllerError.credentials
        case .unsafeText:
            throw BrowserControllerError.gated("Control label failed untrusted-content checks.")
        case .locked:
            throw BrowserControllerError.gated("Control “\(control.label)” is disabled.")
        case nil:
            guard !control.label.isEmpty else {
                throw BrowserControllerError.gated("Control has no safe visible label.")
            }
            return control
        }
    }

    private enum SearchPlan {
        case getNavigation(URL, fieldLabel: String)
        case liveDOM(token: String, fieldLabel: String, triggerButtonLabel: String?)
    }

    private func inspectSearchTarget(sourceURL: URL, query: String, approvedToken: String? = nil) async throws -> SearchPlan {
        let token = approvedToken ?? UUID().uuidString
        let json = try await evalController(
            Self.inspectSearchScript,
            arguments: ["token": token, "recheck": approvedToken != nil]
        )
        guard let raw = try? JSONDecoder().decode(RawSearchTarget.self, from: Data(json.utf8)),
              URL(string: raw.url) == sourceURL, raw.mode != "changed" else {
            throw BrowserControllerError.stale("Page changed while locating search input.")
        }
        if raw.challenge { needsCheck = true; throw BrowserControllerError.challenge }
        if raw.credentials { throw BrowserControllerError.credentials }
        if raw.count == 0 {
            throw BrowserControllerError.absent("No visible unlocked search input found on this page.")
        }
        if raw.count > 1 {
            throw BrowserControllerError.ambiguous("Multiple visible search inputs found.")
        }
        guard !raw.locked, DOMFormPolicy.safe(raw.label), raw.hints.allSatisfy(DOMFormPolicy.safe) else {
            throw BrowserControllerError.gated("Search input is locked or failed safety checks.")
        }
        let label = raw.label.isEmpty ? "Search" : raw.label

        if raw.mode == "get_nav",
           let actionHref = raw.actionHref,
           let paramName = raw.paramName,
           var parts = URLComponents(string: actionHref),
           parts.query == nil, parts.fragment == nil,
           ["q", "query", "search"].contains(paramName) {
            parts.queryItems = [URLQueryItem(name: paramName, value: query)]
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let destination = parts.url else {
                throw BrowserControllerError.unsafeURL(actionHref)
            }
            return .getNavigation(destination, fieldLabel: label)
        }

        if let trigger = raw.triggerLabel, !trigger.isEmpty {
            if BrowserControlPolicy.isRiskyControl(label: trigger, hints: raw.triggerHints, isSubmit: false) {
                throw BrowserControllerError.riskyControl(trigger)
            }
        }
        return .liveDOM(token: token, fieldLabel: label, triggerButtonLabel: raw.triggerLabel)
    }

    // MARK: - WKNavigationDelegate

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard !stopped, webView === view else {
            decisionHandler(.cancel)
            return
        }
        // Refuse popups (targetFrame == nil) and all subframe navigations.
        guard let frame = action.targetFrame, frame.isMainFrame else {
            decisionHandler(.cancel)
            return
        }
        guard mainFramePermit,
              action.request.httpMethod == "GET",
              let url = action.request.url,
              url == allowedMainFrame,
              navigationID != nil,
              permits(url, allowFragment: awaitingSameDocumentBack),
              boundOriginURL.map({ BrowserControlPolicy.sameOrigin(url, $0) }) ?? true else {
            decisionHandler(.cancel)
            return
        }
        mainFramePermit = false
        decisionHandler(.allow)
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor response: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        guard !stopped, webView === view,
              response.isForMainFrame,
              response.canShowMIMEType,
              navigationID != nil,
              let url = response.response.url,
              url == allowedMainFrame else {
            decisionHandler(.cancel)
            return
        }
        if let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
            lastLoadError = "HTTP \(http.statusCode)"
            decisionHandler(.cancel)
            return
        }
        if let mime = response.response.mimeType?.lowercased(),
           mime != "text/html" && mime != "application/xhtml+xml" {
            lastLoadError = "Unsupported content type (\(mime))."
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard !stopped, webView === view else { return }
        if let navigation, stoppedNavigations.contains(navigation) { return }
        if navigation !== requested {
            // Unexpected navigation (e.g. page-initiated) — refuse immediately.
            webView.stopLoading()
            loading = false
            mainFramePermit = false
            lastLoadError = "Unexpected navigation blocked."
            resolveReadyWaiters(.failed("Unexpected navigation blocked."))
            return
        }
        awaitingSameDocumentBack = false
        loading = true
        lastLoadError = nil
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !stopped, navigation === requested else { return }
        mainFramePermit = false
        canGoBack = webView.canGoBack
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !stopped, navigation === requested else { return }
        awaitingSameDocumentBack = false
        loading = false
        canGoBack = webView.canGoBack
        let url = webView.url
        needsCheck = WebTarget.humanCheck(url, title: webView.title)
        if needsCheck {
            resolveReadyWaiters(.humanCheck(url))
        } else if let lastLoadError {
            resolveReadyWaiters(.failed(lastLoadError))
        } else if let url {
            resolveReadyWaiters(.ready(url))
        } else {
            resolveReadyWaiters(.cancelled)
        }
    }

    private func handleNavigationFailure(_ error: Error) {
        loading = false
        awaitingSameDocumentBack = false
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            resolveReadyWaiters(.cancelled)
            return
        }
        lastLoadError = error.localizedDescription
        resolveReadyWaiters(.failed(error.localizedDescription))
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !stopped, navigation === requested else { return }
        handleNavigationFailure(error)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !stopped, navigation === requested else { return }
        handleNavigationFailure(error)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !stopped else { return }
        requested = nil
        navigationID = nil
        mainFramePermit = false
        loading = false
        awaitingSameDocumentBack = false
        lastLoadError = "The webpage process terminated unexpectedly."
        resolveReadyWaiters(.failed("The webpage process terminated unexpectedly."))
    }

    // MARK: - WKUIDelegate

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }

    public func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        completionHandler()
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        completionHandler(false)
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        completionHandler(nil)
    }

    // MARK: - Decodable Payloads (Internal Only)

    private struct RawObservation: Decodable {
        struct RawControl: Decodable {
            let role: String
            let label: String
            let group: String
            let hints: [String]
            let locked: Bool
            let isSubmit: Bool
            let selected: Bool?
            let expanded: Bool?
            let pressed: Bool?

            func matchesIdentity(_ other: Self) -> Bool {
                role == other.role && label == other.label && group == other.group
                    && hints == other.hints && locked == other.locked && isSubmit == other.isSubmit
                    && selected == other.selected && expanded == other.expanded && pressed == other.pressed
            }
        }

        struct RawLink: Decodable {
            let label: String
            let rawHref: String
            let resolvedHref: String
            let privatePath: Bool
        }

        struct RawLiveRegion: Decodable {
            let role: String
            let label: String
            let text: String
        }

        let url: String
        let title: String
        let challenge: Bool
        let credentials: Bool
        let hasMetaRefresh: Bool
        let privateOrigin: Bool
        let privatePath: Bool
        let overflow: Bool
        let linkOverflow: Bool
        let controlOverflow: Bool
        let complete: Bool
        let sameFields: Bool
        let sameControls: Bool
        let fields: [DOMFormRaw.Field]
        let controls: [RawControl]
        let links: [RawLink]
        let sections: [String]
        let liveRegions: [RawLiveRegion]
        let textSummary: String
    }

    private struct ControlClickReply: Decodable {
        let state: String
    }

    private struct RawSearchTarget: Decodable {
        let url: String
        let challenge: Bool
        let credentials: Bool
        let count: Int
        let mode: String
        let label: String
        let hints: [String]
        let locked: Bool
        let actionHref: String?
        let paramName: String?
        let triggerLabel: String?
        let triggerHints: [String]
    }

    private struct LiveSearchReply: Decodable {
        let state: String
        let readbackValue: String
    }

    private struct FormWriteReply: Decodable {
        let state: String
        let field: Int
    }

    private struct ScrollReply: Decodable {
        let url: String
        let title: String
        let challenge: Bool
        let count: Int
        let beforeY: Double
        let afterY: Double
    }

    private struct SectionReadReply: Decodable {
        let url: String
        let challenge: Bool
        let count: Int
        let text: String
    }

    // MARK: - Isolated Content-World Scripts

    private static let domSupportJS = #"""
    const parentOf = e => e.parentElement || (e.getRootNode() instanceof ShadowRoot ? e.getRootNode().host : null);
    const hiddenByStyle = (node, style) => node.matches('[hidden],[inert],[aria-hidden="true"]')
      || style.display === 'none' || style.visibility !== 'visible' || style.opacity === '0';
    const rendered = e => {
      if (!e || !e.getClientRects().length) return false;
      for (let node = e; node; node = parentOf(node)) {
        if (hiddenByStyle(node, getComputedStyle(node))) return false;
      }
      return true;
    };
    const hasArea = e => Array.from(e.getClientRects()).some(r => r.width > 0 && r.height > 0);
    const visible = e => rendered(e) && hasArea(e);
    // An empty results container may have zero height until its asynchronous request finishes.
    const pageBusy = () => Array.from(document.querySelectorAll('[aria-busy="true"]')).some(rendered);
    const clean = s => (s || '').replace(/\s+/g, ' ').trim();
    const locked = e => e.matches(':disabled') || !!e.readOnly
      || e.getAttribute('aria-disabled') === 'true'
      || e.getAttribute('aria-readonly') === 'true';
    const TEXT_TYPES = ['text','email','tel','url','search','number','date','time','month','week','datetime-local','password'];
    const kindOf = e => {
      if (e instanceof HTMLTextAreaElement) return 'multiline';
      if (e instanceof HTMLSelectElement) return e.multiple ? null : 'choice';
      if (e instanceof HTMLInputElement) {
        if (e.type === 'checkbox' || e.type === 'radio') return e.type;
        return TEXT_TYPES.includes(e.type) ? 'text' : null;
      }
      return null;
    };
    const textWithoutInputs = e => {
      if (!e || !visible(e)) return '';
      // Keep adjacent inline text intact so highlighting cannot split a private value.
      // Only rendered line and block breaks introduce spaces between text nodes.
      const parts = [];
      const collect = node => {
        if (node.nodeType === Node.TEXT_NODE) {
          parts.push(node.nodeValue);
          return;
        }
        if (node.nodeType !== Node.ELEMENT_NODE || node.matches('input,select,textarea,script,style,noscript')) return;
        const style = getComputedStyle(node);
        if (hiddenByStyle(node, style)) return;
        if (node.tagName === 'BR') { parts.push(' '); return; }
        if (style.display !== 'contents' && !hasArea(node)) return;
        const boundary = style.display !== 'contents' && !style.display.startsWith('inline');
        if (boundary) parts.push(' ');
        if (node.tagName === 'DETAILS' && !node.open) {
          const summary = node.querySelector(':scope > summary');
          if (summary) collect(summary);
        } else {
          for (const child of node.childNodes) collect(child);
        }
        if (boundary) parts.push(' ');
      };
      collect(e);
      return clean(parts.join(''));
    };
    const labelOfField = e => {
      const ids = clean(e.getAttribute('aria-labelledby')).split(' ').filter(Boolean);
      const named = clean(ids.map(id => textWithoutInputs(e.getRootNode().getElementById?.(id))).join(' '));
      return named || clean(e.getAttribute('aria-label'))
        || clean(Array.from(e.labels || []).map(l => textWithoutInputs(l)).join(' '))
        || clean(e.title) || clean(e.placeholder);
    };
    // A role on a native submitter, its child or its label does not prevent form submission.
    // The DOM type includes the default for buttons with missing or invalid type attributes.
    const isSubmitControl = e => {
      const target = e.closest('button,input,label');
      const control = target instanceof HTMLLabelElement ? target.control : target;
      return (control instanceof HTMLButtonElement && control.type === 'submit')
        || (control instanceof HTMLInputElement && ['submit','image'].includes(control.type));
    };
    const labelOfControl = e => {
      const ids = clean(e.getAttribute('aria-labelledby')).split(' ').filter(Boolean);
      const named = clean(ids.map(id => textWithoutInputs(e.getRootNode().getElementById?.(id))).join(' '));
      if (named) return named;
      const aria = clean(e.getAttribute('aria-label'));
      if (aria) return aria;
      if (e instanceof HTMLInputElement) return clean(e.value) || clean(e.title);
      return textWithoutInputs(e) || clean(e.title);
    };
    const groupOf = e => {
      const set = e.closest('fieldset,[role="group"],[role="radiogroup"],[role="tablist"],[role="region"],section,form');
      if (!set) return '';
      const aria = clean(set.getAttribute('aria-label'));
      if (aria) return aria;
      const legend = set.querySelector(':scope > legend');
      if (legend) return textWithoutInputs(legend);
      const heading = set.querySelector(':scope > h1,:scope > h2,:scope > h3,:scope > h4');
      return heading ? textWithoutInputs(heading) : '';
    };
    const actionOf = Object.getOwnPropertyDescriptor(HTMLFormElement.prototype, 'action').get;
    const methodOf = Object.getOwnPropertyDescriptor(HTMLFormElement.prototype, 'method').get;
    const hasChallengeDOM = () => (\#(BrowserPage.domChallengeCheckJS));
    const visibleSearchFields = () => {
      const fields = [];
      const walk = root => {
        for (const e of root.querySelectorAll('*')) {
          if (e.shadowRoot) walk(e.shadowRoot);
          if ((e instanceof HTMLInputElement || e instanceof HTMLTextAreaElement || e instanceof HTMLSelectElement)
              && visible(e)) fields.push(e);
        }
      };
      walk(document);
      return fields;
    };
    const hasCredentialInputs = (elements) => elements.some(e =>
      e.type === 'password'
      || /password|one-time-code|cc-/i.test(e.getAttribute('autocomplete') || '')
    );
    // WebKit can suspend animation frames while a window is hidden.
    const nextFrameOrTimeout = () => new Promise(resolve => {
      const frame = requestAnimationFrame(() => { clearTimeout(timer); resolve(); });
      const timer = setTimeout(() => { cancelAnimationFrame(frame); resolve(); }, 50);
    });

    const waitForSettlement = async (timeoutMs, quietMs) => {
      let lastMutation = performance.now();
      const observer = new MutationObserver(records => {
        if (records.length > 0) lastMutation = performance.now();
      });
      if (document.documentElement) {
        observer.observe(document.documentElement, {
          subtree: true, childList: true, attributes: true, characterData: true
        });
      }
      const start = performance.now();
      await nextFrameOrTimeout();
      while (performance.now() - start < timeoutMs) {
        const busy = pageBusy();
        const quietFor = performance.now() - lastMutation;
        if (!busy && quietFor >= quietMs) break;
        await new Promise(r => setTimeout(r, 30));
      }
      observer.disconnect();
    };
    """#

    private static let waitQuietScript = domSupportJS + #"""
    await waitForSettlement(timeoutMs, quietMs);
    return 'ok';
    """#

    private static let observeScript = domSupportJS + #"""
    const hasMetaRefresh = !!document.querySelector('meta[http-equiv="refresh" i]');
    const challenge = hasChallengeDOM();
    // A status region can echo a prefilled value even when its form is hidden.
    // Only a value explicitly approved for this element may appear in readback.
    const privateValues = new Set();
    const scanAll = () => {
      const fields = [], controls = [], links = [], sections = [], liveRegions = [];
      let complete = true, visited = 0, overflow = false, linkOverflow = false;
      const walk = root => {
        for (const e of root.querySelectorAll('*')) {
          if (++visited > 50000) { overflow = true; return; }
          if (e.shadowRoot) walk(e.shadowRoot);
          if (e instanceof HTMLInputElement || e instanceof HTMLTextAreaElement || e instanceof HTMLSelectElement) {
            const kind = kindOf(e);
            if (kind === 'text' || kind === 'multiline') {
              for (const value of [e.defaultValue, e.value]) {
                if (value && value !== globalThis.canopyApprovedValues?.get(e)) privateValues.add(clean(value));
              }
            }
            if (!visible(e)) continue;
            if (kind) {
              fields.push(e);
            } else if (e instanceof HTMLInputElement && ['button','submit','reset'].includes(e.type)) {
              controls.push(e);
            } else if (e instanceof HTMLInputElement && e.type !== 'hidden') {
              complete = false;
            }
          } else if (e instanceof HTMLButtonElement || e.tagName === 'SUMMARY'
              || (e.matches && e.matches('[role="button"],[role="tab"],[role="switch"]'))) {
            if (visible(e)) controls.push(e);
          } else if (e instanceof HTMLAnchorElement && e.hasAttribute('href')) {
            if (visible(e)) links.push(e);
          } else if ((e instanceof HTMLIFrameElement || e.tagName === 'OBJECT' || e.tagName === 'EMBED'
              || (e.isContentEditable && !parentOf(e)?.isContentEditable)) && visible(e)) {
            complete = false;
          }
          if (visible(e)) {
            if (e.matches && e.matches('h1,h2,h3,h4,h5,h6,[role="heading"]')) {
              const t = textWithoutInputs(e);
              if (t && sections.length < 80) sections.push(t);
            }
            if (e.matches && e.matches('[role="status"],[role="alert"],[aria-live],output,[data-status],[data-readback]')) {
              const t = textWithoutInputs(e);
              if (t && liveRegions.length < 24) {
                liveRegions.push({
                  role: e.getAttribute('role') || e.tagName.toLowerCase(),
                  label: clean(e.getAttribute('aria-label') || e.getAttribute('data-label') || ''),
                  text: t
                });
              }
            }
          }
        }
      };
      if (!challenge && !hasMetaRefresh) walk(document);
      if (links.length > linkLimit) linkOverflow = true;
      return { fields, controls, links, sections, liveRegions, complete, overflow, linkOverflow };
    };

    const scanned = scanAll();
    const credentials = hasCredentialInputs(scanned.fields);
    let overflow = scanned.overflow;
    if (scanned.fields.length > fieldLimit || scanned.fields.some(e => e instanceof HTMLSelectElement &&
        (e.options.length > 300 || Array.from(e.options).some(o => o.label.length > 200)))) {
      overflow = true;
    }
    const listedFields = scanned.fields.slice(0, fieldLimit);
    const listedControls = scanned.controls.slice(0, controlLimit);
    const listedLinks = scanned.links.slice(0, linkLimit);

    const fieldIdentity = e => JSON.stringify([
      kindOf(e), labelOfField(e), groupOf(e), e.type, e.name, e.id,
      e.getAttribute('autocomplete'), e.placeholder, e.title, e.getAttribute('aria-description'),
      e.required, e.getAttribute('aria-required'), locked(e),
      e.form ? [actionOf.call(e.form), methodOf.call(e.form)] : null,
      e instanceof HTMLSelectElement ? Array.from(e.options, o => [o.label, o.value, o.matches(':disabled')]) : null
    ]);
    const fieldState = e => JSON.stringify([e.value, e.checked, e.selectedIndex]);
    const controlIdentity = e => JSON.stringify([
      e.getAttribute('role') || e.tagName.toLowerCase(),
      labelOfControl(e), groupOf(e), e.name || '', e.id || '', e.title || '',
      e.getAttribute('aria-selected'), e.getAttribute('aria-expanded'),
      e.getAttribute('aria-pressed'), e.getAttribute('aria-checked'),
      e.tagName === 'SUMMARY' ? e.closest('details')?.open : null,
      locked(e), isSubmitControl(e)
    ]);

    const fieldIds = listedFields.map(fieldIdentity);
    const fieldStates = listedFields.map(fieldState);
    const controlIds = listedControls.map(controlIdentity);

    const matchesField = (e, i, checkState = true) =>
      e && e.isConnected && visible(e) && fieldIds[i] === fieldIdentity(e) && (!checkState || fieldStates[i] === fieldState(e));
    const matchesControl = (e, i) =>
      e && e.isConnected && visible(e) && controlIds[i] === controlIdentity(e);
    const unchangedFields = () => {
      const now = scanAll();
      return !now.overflow && !hasCredentialInputs(now.fields)
        && now.fields.length === listedFields.length
        && listedFields.every((e, i) => e === now.fields[i] && matchesField(e, i, false));
    };

    const previous = globalThis.canopyController;
    const sameFields = !!previous && previous.token === prior
      && previous.fields.length === listedFields.length
      && listedFields.every((e, i) => e === previous.fields[i] && previous.matchesField(e, i, true));
    const sameControls = !!previous && previous.token === prior
      && previous.controls.length === listedControls.length
      && listedControls.every((e, i) => e === previous.controls[i] && previous.matchesControl(e, i));

    const redact = text => {
      if (scanned.overflow || privateValues.size > fieldLimit) return '';
      for (const value of privateValues) {
        if (value) text = text.replaceAll(value, '[redacted]');
      }
      return text;
    };
    const privatePath = path => {
      try {
        const decoded = decodeURIComponent(path);
        return redact(decoded) !== decoded;
      } catch { return true; }
    };
    globalThis.canopyController = {
      token,
      fields: listedFields,
      controls: listedControls,
      matchesField,
      matchesControl,
      unchangedFields,
      scanAll,
      redact
    };

    const outFields = listedFields.map(e => {
      const r = e.getBoundingClientRect();
      const kind = kindOf(e);
      return {
        kind,
        label: redact(labelOfField(e)).slice(0, 9000),
        group: redact(groupOf(e)).slice(0, 9000),
        // Keep original labels in the private safety checks, never the planner snapshot.
        hints: [labelOfField(e), groupOf(e), e.type, e.getAttribute('autocomplete'), e.name, e.id, e.placeholder, e.title, e.getAttribute('aria-description')]
          .map(s => clean(s).slice(0, 9000)),
        required: e.required || e.getAttribute('aria-required') === 'true',
        locked: locked(e),
        valid: e.validity.valid,
        filled: kind === 'checkbox' || kind === 'radio' ? e.checked : e.value !== '',
        checked: kind === 'checkbox' || kind === 'radio' ? e.checked : null,
        options: kind === 'choice' ? Array.from(e.options).filter(o => !o.matches(':disabled')).slice(0, 300).map(o => redact(clean(o.label)).slice(0, 200)) : [],
        selected: kind === 'choice' ? Array.from(e.selectedOptions).map(o => redact(clean(o.label)).slice(0, 200)) : [],
        frame: [r.x, r.y, r.width, r.height]
      };
    });

    const boolAttr = (e, attr) => {
      const v = e.getAttribute(attr);
      return v === 'true' ? true : (v === 'false' ? false : null);
    };

    const outControls = listedControls.map(e => {
      const role = e.getAttribute('role') || (e.tagName === 'SUMMARY' ? 'disclosure' : 'button');
      const details = e.tagName === 'SUMMARY' ? e.closest('details') : null;
      return {
        role: redact(role),
        label: redact(labelOfControl(e)).slice(0, 512),
        group: redact(groupOf(e)).slice(0, 512),
        hints: [labelOfControl(e), groupOf(e), e.name, e.id, e.title, e.getAttribute('aria-description'), e.getAttribute('data-action'), e.type]
          .map(s => clean(s).slice(0, 512)),
        locked: locked(e),
        isSubmit: isSubmitControl(e),
        selected: boolAttr(e, 'aria-selected'),
        expanded: details ? details.open : boolAttr(e, 'aria-expanded'),
        pressed: boolAttr(e, 'aria-pressed') ?? boolAttr(e, 'aria-checked')
      };
    });

    const outLinks = listedLinks.map(e => ({
      label: redact(textWithoutInputs(e)).slice(0, 512),
      privatePath: privatePath(e.pathname),
      rawHref: (e.getAttribute('href') || '').trim().slice(0, 4096),
      resolvedHref: (e.href || '').slice(0, 4096)
    })).filter(l => l.label.length > 0);

    const textSummary = (!challenge && !credentials && document.body)
      ? redact(textWithoutInputs(document.body)).slice(0, 4000)
      : '';

    return JSON.stringify({
      url: location.href,
      title: redact(clean(document.title)),
      privateOrigin: redact(location.origin) !== location.origin,
      privatePath: privatePath(location.pathname),
      challenge,
      credentials,
      hasMetaRefresh,
      overflow,
      linkOverflow: scanned.overflow || scanned.linkOverflow,
      controlOverflow: scanned.overflow || scanned.controls.length > controlLimit,
      complete: scanned.complete && !overflow,
      sameFields,
      sameControls,
      fields: outFields,
      controls: outControls,
      links: outLinks,
      sections: scanned.sections.map(t => redact(t).slice(0, 200)),
      liveRegions: scanned.liveRegions.map(item => ({
        role: redact(item.role), label: redact(item.label).slice(0, 120), text: redact(item.text).slice(0, 600)
      })),
      textSummary
    });
    """#

    private static let clickAndSettleScript = domSupportJS + #"""
    const ctrl = globalThis.canopyController;
    const reply = state => JSON.stringify({ state });
    if (!ctrl || ctrl.token !== token || location.href !== address) return reply('changed');
    const e = ctrl.controls[controlId - 1];
    if (!e || !ctrl.matchesControl(e, controlId - 1) || locked(e)) return reply('changed');
    if (hasChallengeDOM()) return reply('challenge');
    const beforeScan = ctrl.scanAll();
    if (hasCredentialInputs(beforeScan.fields)) return reply('credentials');
    if (beforeScan.overflow || beforeScan.controls.length !== ctrl.controls.length
        || !beforeScan.controls.every((candidate, i) => candidate === ctrl.controls[i] && ctrl.matchesControl(candidate, i))) {
      return reply('changed');
    }

    // Consume one-shot token before triggering click.
    ctrl.token = null;
    e.click();
    await waitForSettlement(settleTimeoutMs, quietMs);
    if (hasChallengeDOM()) return reply('challenge');
    const afterScan = ctrl.scanAll();
    if (hasCredentialInputs(afterScan.fields)) return reply('credentials');
    return reply('clicked');
    """#

    private static let inspectSearchScript = domSupportJS + #"""
    const challenge = hasChallengeDOM();
    const allFields = challenge ? [] : visibleSearchFields();
    const credentials = hasCredentialInputs(allFields);
    const searchInputs = allFields.filter(e =>
      e instanceof HTMLInputElement && (e.type === 'search' || e.getAttribute('role') === 'searchbox')
    );
    if (challenge || credentials || searchInputs.length !== 1) {
      return JSON.stringify({
        url: location.href, challenge, credentials, count: searchInputs.length,
        mode: 'none', label: '', hints: [], locked: false,
        actionHref: null, paramName: null, triggerLabel: null, triggerHints: []
      });
    }
    const input = searchInputs[0];
    const form = input.form;
    const isLocked = locked(input);
    const label = labelOfField(input);
    const hints = [input.type, input.getAttribute('autocomplete'), input.name, input.id, input.placeholder, input.title]
      .map(s => clean(s).slice(0, 512));

    let mode = 'live';
    let actionHref = null;
    let paramName = null;
    let trigger = null;

    if (form && !form.hasAttribute('data-live-search')) {
      const rawAction = (form.getAttribute('action') || '').trim();
      const method = (form.getAttribute('method') || 'get').toLowerCase();
      if (rawAction && !rawAction.startsWith('#') && method === 'get' && !form.hasAttribute('target')
          && ['q', 'query', 'search'].includes(input.name)) {
        const resolved = new URL(rawAction, location.href);
        if (resolved.pathname !== location.pathname) {
          mode = 'get_nav';
          actionHref = resolved.href;
          paramName = input.name;
        }
      }
    }

    if (mode === 'live') {
      const container = () => input.form || input.closest('[role="search"],section,div') || document;
      const findTrigger = () => {
        const buttons = Array.from(container().querySelectorAll('button[type="button"],[role="button"]')).filter(b =>
          !isSubmitControl(b) && visible(b) && !locked(b)
            && ['search','filter','find','apply filter'].includes(labelOfControl(b).toLowerCase())
        );
        return buttons.length === 1 ? buttons[0] : null;
      };
      trigger = findTrigger();
      if (recheck) {
        const saved = globalThis.canopySearch;
        if (!saved || saved.token !== token || saved.input !== input || saved.trigger !== trigger
            || !saved.matches() || saved.value !== input.value) mode = 'changed';
      } else {
        const root = container();
        const identity = () => JSON.stringify([
          labelOfField(input), input.name, input.id, input.type, input.placeholder, input.title,
          input.getAttribute('role'), input.getAttribute('autocomplete'), input.maxLength,
          form && [actionOf.call(form), methodOf.call(form), form.getAttribute('target')],
          trigger && [labelOfControl(trigger), trigger.name, trigger.id, trigger.title, trigger.type,
                      trigger.getAttribute('role'), trigger.getAttribute('data-action')]
        ]);
        const approved = identity();
        const matches = () => input.isConnected && visible(input) && !locked(input)
          && input.form === form && container() === root && findTrigger() === trigger && identity() === approved;
        globalThis.canopySearch = { token, input, trigger, matches, value: input.value };
      }
    }

    return JSON.stringify({
      url: location.href,
      challenge: false,
      credentials: false,
      count: 1,
      mode,
      label: label.slice(0, 512),
      hints,
      locked: isLocked,
      actionHref,
      paramName,
      triggerLabel: trigger ? labelOfControl(trigger).slice(0, 256) : null,
      triggerHints: trigger ? [trigger.name, trigger.id, trigger.title, trigger.type, trigger.getAttribute('data-action')]
        .map(s => clean(s)) : []
    });
    """#

    private static let liveSearchScript = domSupportJS + #"""
    const s = globalThis.canopySearch;
    const reply = (state, readbackValue = '') => JSON.stringify({ state, readbackValue });
    if (!s || s.token !== token || location.href !== address || !s.matches()
        || s.input.value !== s.value) return reply('changed');
    const input = s.input;
    if (hasChallengeDOM()) return reply('challenge');
    if (hasCredentialInputs(visibleSearchFields())) return reply('credentials');

    const probe = input.cloneNode(false);
    probe.value = query;
    if (probe.value !== query || (input.maxLength >= 0 && query.length > input.maxLength)) {
      return reply('rejected');
    }

    globalThis.canopySearch = null;
    input.value = query;
    input.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
    input.dispatchEvent(new Event('change', { bubbles: true }));
    if (s.trigger) {
      // Page handlers can replace or repurpose the approved button synchronously.
      if (location.href !== address || input.value !== query || !s.matches()) return reply('triggerChanged');
      if (hasChallengeDOM()) return reply('challenge');
      if (hasCredentialInputs(visibleSearchFields())) return reply('credentials');
      s.trigger.click();
    }
    await waitForSettlement(settleTimeoutMs, quietMs);
    if (hasChallengeDOM()) return reply('challenge');
    if (hasCredentialInputs(visibleSearchFields())) return reply('credentials');
    if (input.value === query) (globalThis.canopyApprovedValues ??= new WeakMap()).set(input, query);
    return reply('applied', input.value);
    """#

    private static let formWriteAndSettleScript = domSupportJS + #"""
    const ctrl = globalThis.canopyController;
    const reply = (state, field = 0) => JSON.stringify({ state, field });
    if (!ctrl || ctrl.token !== token || location.href !== address || !ctrl.unchangedFields()) {
      return reply('changed');
    }
    if (hasChallengeDOM()) return reply('challenge');

    const work = [];
    for (const entry of entries) {
      const e = ctrl.fields[entry.field - 1];
      if (!e || !ctrl.matchesField(e, entry.field - 1) || locked(e) || e.type === 'password' || kindOf(e) !== entry.kind) {
        return reply('changed', entry.field);
      }
      if (entry.kind === 'choice') {
        const matches = Array.from(e.options).filter(o => !o.matches(':disabled') && clean(o.label) === entry.text);
        if (matches.length !== 1) return reply('changed', entry.field);
        work.push([e, entry, matches[0]]);
      } else {
        if (entry.kind === 'text' || entry.kind === 'multiline') {
          const probe = e.cloneNode(false);
          probe.value = entry.text;
          if (probe.value !== entry.text || (e.maxLength >= 0 && entry.text.length > e.maxLength)) {
            return reply('rejected', entry.field);
          }
        }
        work.push([e, entry, null]);
      }
    }

    // Consume one-shot token before first DOM mutation.
    ctrl.token = null;
    const notify = e => {
      e.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
      e.dispatchEvent(new Event('change', { bubbles: true }));
    };

    for (const [e, entry, option] of work) {
      if (location.href !== address || !ctrl.matchesField(e, entry.field - 1)
          || hasChallengeDOM() || !ctrl.unchangedFields()
          || (option && !Array.from(e.options).includes(option))) {
        return reply('partial', entry.field);
      }
      if (entry.kind === 'checkbox' || entry.kind === 'radio') {
        if (e.checked !== entry.on) e.click();
      } else if (option) {
        if (!option.selected) { option.selected = true; notify(e); }
      } else if (e.value !== entry.text) {
        e.value = entry.text;
        notify(e);
      }
    }

    globalThis.canopyControllerFilled = {
      receipt: token,
      fields: ctrl.fields,
      matchesField: ctrl.matchesField
    };
    await waitForSettlement(settleTimeoutMs, quietMs);
    if (hasChallengeDOM()) return reply('challenge');
    if (hasCredentialInputs(ctrl.scanAll().fields)) return reply('credentials');
    return reply('sent');
    """#

    private static let formVerifyScript = domSupportJS + #"""
    const filled = globalThis.canopyControllerFilled;
    if (!filled || filled.receipt !== token || location.href !== address) return 'null';
    const wrong = entries.filter(entry => {
      const e = filled.fields[entry.field - 1];
      if (!e || !filled.matchesField(e, entry.field - 1, false) || !e.validity.valid || kindOf(e) !== entry.kind) {
        return true;
      }
      if (entry.kind === 'checkbox' || entry.kind === 'radio') return e.checked !== entry.on;
      if (entry.kind === 'choice') {
        return e.selectedOptions.length !== 1 || clean(e.selectedOptions[0].label) !== entry.text;
      }
      return e.value !== entry.text;
    }).map(entry => entry.field);
    if (!wrong.length) {
      const approved = globalThis.canopyApprovedValues ??= new WeakMap();
      for (const entry of entries) {
        if (entry.kind === 'text' || entry.kind === 'multiline') approved.set(filled.fields[entry.field - 1], entry.text);
      }
    }
    return JSON.stringify(wrong);
    """#

    private static let scrollToScript = domSupportJS + #"""
    const norm = s => (s || '').replace(/\s+/g, ' ').trim().normalize('NFC').toLowerCase();
    const beforeY = window.scrollY || 0;
    const challenge = hasChallengeDOM();
    if (challenge || location.href !== address) {
      return JSON.stringify({ url: location.href, title: document.title || '', challenge, count: 0, beforeY, afterY: beforeY });
    }
    const candidates = Array.from(document.querySelectorAll('h1,h2,h3,h4,h5,h6,dt,th,p,li,a,button,span,div,section,[role="heading"]'))
      .filter(e => visible(e) && norm(textWithoutInputs(e)) === needle);
    const leaves = candidates.filter(e => !candidates.some(other => other !== e && e.contains(other)));
    if (leaves.length !== 1) {
      return JSON.stringify({ url: location.href, title: document.title || '', challenge: false, count: leaves.length, beforeY, afterY: beforeY });
    }
    const target = leaves[0];
    target.scrollIntoView({ behavior: 'instant', block: 'center' });
    const rect = target.getBoundingClientRect();
    if (rect.bottom <= 0 || rect.top >= innerHeight || rect.right <= 0 || rect.left >= innerWidth) {
      throw new Error('Section outside viewport');
    }
    return JSON.stringify({
      url: location.href, title: document.title || '', challenge: false,
      count: 1, beforeY, afterY: window.scrollY || 0
    });
    """#

    private static let readSectionScript = domSupportJS + #"""
    const norm = s => (s || '').replace(/\s+/g, ' ').trim().normalize('NFC').toLowerCase();
    const challenge = hasChallengeDOM();
    if (challenge || location.href !== address) {
      return JSON.stringify({ url: location.href, challenge, count: 0, text: '' });
    }
    // Reuse the observation's private values and include any fields changed since then.
    const ctrl = globalThis.canopyController;
    if (!ctrl || ctrl.token !== token || ctrl.scanAll().overflow) {
      return JSON.stringify({ url: location.href, challenge: false, count: 0, text: '' });
    }
    const regions = Array.from(document.querySelectorAll('section,article,[role="region"],[role="status"],[role="alert"],[aria-live],dl'))
      .filter(visible);
    const matched = [];
    for (const r of regions) {
      const aria = norm(r.getAttribute('aria-label') || '');
      const heading = r.querySelector(':scope > h1,:scope > h2,:scope > h3,:scope > h4,:scope > dt');
      const headingText = heading ? norm(textWithoutInputs(heading)) : '';
      if (aria === needle || headingText === needle) {
        matched.push(textWithoutInputs(r));
      }
    }
    if (matched.length === 0) {
      const headings = Array.from(document.querySelectorAll('h1,h2,h3,h4,h5,h6,[role="heading"]'))
        .filter(h => visible(h) && norm(textWithoutInputs(h)) === needle);
      for (const h of headings) {
        const container = h.closest('section,article,div');
        matched.push(textWithoutInputs(container || h));
      }
    }
    return JSON.stringify({
      url: location.href,
      challenge: false,
      count: matched.length,
      text: matched.length === 1 ? ctrl.redact(matched[0]).slice(0, 3000) : ''
    });
    """#
}
