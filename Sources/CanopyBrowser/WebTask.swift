import Foundation
import WebKit

public enum WebJob: Sendable, Equatable {
    case trains, weather(String), route(String), video(String)

    public var target: WebTarget {
        switch self {
        case .trains: .rail
        case .weather: .weather
        case .route: .maps
        case .video: .video
        }
    }

    public func query() throws -> String {
        let raw: String
        switch self {
        case .trains: return target.seed
        case .weather(let value), .route(let value), .video(let value): raw = value
        }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 450,
              value.rangeOfCharacter(from: .controlCharacters) == nil else { throw WebTaskError.invalidRequest }
        if case .weather = self, !value.localizedCaseInsensitiveContains("weather") {
            return value + " weather now"
        }
        return value
    }

    /// Limit returned evidence to the original query. Redirects to login, consent
    /// or another search are left open for a person to handle.
    public func accepts(_ url: URL) -> Bool {
        guard WebTarget.permitted(url), url.port == nil,
              let query = try? query(), let original = target.destination(query),
              original.host == url.host else { return false }
        func parameter(_ name: String) -> String? {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let matches = items.filter { $0.name == name }
            return matches.count == 1 ? matches.first?.value : nil
        }
        switch self {
        case .trains:
            guard url.path == original.path else { return false }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if let dateParam = items.first(where: { $0.name.caseInsensitiveCompare("date") == .orderedSame })?.value {
                return WebTarget.isValidISODate(dateParam)
            }
            return true
        case .weather: return url.path == "/search" && parameter("q") == query
        case .video: return url.path == "/results" && parameter("search_query") == query
        case .route:
            if url.path == original.path {
                return parameter("origin") == query && parameter("destination") == "Kempegowda International Airport, Bengaluru"
            }
            // Maps often replaces the request URL with an equivalent path.
            let parts = url.pathComponents.map { $0.replacingOccurrences(of: "+", with: " ") }
            return parts.count >= 5 && parts[1] == "maps" && parts[2] == "dir"
                && parts[3].localizedCaseInsensitiveContains(query)
                && parts[4].localizedCaseInsensitiveContains("Kempegowda International Airport")
        }
    }
}

public enum WebTaskError: LocalizedError, Sendable, Equatable {
    case humanCheck, unavailable, invalidRequest, cancelled, busy, navigationChanged, noEvidence

    public var errorDescription: String? {
        switch self {
        case .humanCheck: "Complete the site’s human check in Web, then retry."
        case .unavailable: "The site could not be loaded. Check the Web pane."
        case .invalidRequest: "Enter a short, nonempty search or starting point."
        case .cancelled: "Web lookup stopped."
        case .busy: "A web lookup is already running."
        case .navigationChanged: "The web page or selected pane changed. Inspect it before retrying."
        case .noEvidence: "No matching page evidence found in time. Inspect the Web pane."
        }
    }
}

@MainActor
public final class WebTask {
    private static weak var owner: WebTask?
    private var run: (job: WebJob, page: BrowserPage, id: UUID)?
    private var deadline = ContinuousClock.now
    private var nextRead = ContinuousClock.now

    public private(set) var boundTab: BrowserTabIdentity?
    public private(set) var lastBlocker: BrowserTargetBlocker?
    public private(set) var lastVerification: StructuredEvidenceVerification?

    public init() {}

    public func start(_ job: WebJob) throws {
        try Task.checkCancellation()
        guard Self.owner == nil else { throw WebTaskError.busy }
        let query = try job.query()
        guard let url = job.target.destination(query) else { throw WebTaskError.invalidRequest }
        let page = try BrowserView.selectForTask(job.target)
        guard !page.needsCheck && !WebTarget.humanCheck(page.page?.url, title: page.page?.title) else {
            throw WebTaskError.humanCheck
        }
        page.search = query
        page.open(url)
        guard let id = page.navigationID else { throw WebTaskError.unavailable }
        Self.owner = self
        run = (job, page, id)
        boundTab = page.tabIdentity
        lastBlocker = nil
        lastVerification = nil
        deadline = .now.advanced(by: .seconds(42))
        nextRead = .now
    }

    public func poll() throws -> String? {
        guard let run else { throw WebTaskError.cancelled }
        let page = run.page
        do {
            try Task.checkCancellation()
            guard page.navigationID == run.id, BrowserView.isSelected(page.target),
                  let view = page.page else { throw WebTaskError.navigationChanged }
            if page.needsCheck || WebTarget.humanCheck(view.url, title: view.title) {
                throw WebTaskError.humanCheck
            }
            guard page.error == nil else { throw WebTaskError.unavailable }
            guard ContinuousClock.now < deadline else { throw WebTaskError.noEvidence }
            guard !page.loading && !view.isLoading else { return nil }
            guard let url = view.url, run.job.accepts(url) else { throw WebTaskError.navigationChanged }
            if case .video(let query) = run.job, let title = view.title,
               title.localizedCaseInsensitiveContains(query) {
                release()
                return "YouTube search loaded · " + url.absoluteString
            }
            if let evidence = page.verifiedEvidence, evidence.url == url {
                release()
                return evidence.summary + " · " + url.absoluteString
            }
            if !page.reading && ContinuousClock.now >= nextRead {
                nextRead = .now.advanced(by: .milliseconds(750))
                page.readValues()
            }
            return nil
        } catch {
            if error is CancellationError || error as? WebTaskError == .noEvidence { cancel() }
            else { release() }
            throw error
        }
    }

    public func cancel() {
        if let run, run.page.navigationID == run.id { run.page.cancel() }
        release()
    }

    /// Resolves and binds a specific browser profile, window, and tab before running or verifying evidence.
    /// Wrong-profile, ambiguous-title, or challenge-gated tabs fail closed with `BrowserTargetBlocker`.
    @discardableResult
    public func bindTarget(
        request: BrowserTargetRequest,
        candidates: [BrowserTabIdentity]
    ) throws -> BrowserTabIdentity {
        try Task.checkCancellation()
        lastBlocker = nil
        switch BrowserTargetResolver.resolve(request: request, candidates: candidates) {
        case .matched(let tab):
            boundTab = tab
            return tab
        case .blocked(let blocker):
            boundTab = nil
            lastBlocker = blocker
            throw blocker
        }
    }

    /// Revalidates the previously bound profile/window/tab and independently verifies structured row evidence.
    public func verifyBoundEvidence(
        for job: WebJob,
        currentCandidates: [BrowserTabIdentity],
        headers: [String] = [],
        rows: [ExtractedTableRow] = [],
        text: String = "",
        query: DepartureVerificationQuery = DepartureVerificationQuery(),
        requireActiveTab: Bool = false
    ) throws -> StructuredEvidenceVerification {
        try Task.checkCancellation()
        guard let bound = boundTab else {
            let blocker = BrowserTargetBlocker.noMatchingTab
            lastBlocker = blocker
            throw blocker
        }
        switch BrowserTargetResolver.revalidate(
            bound: bound,
            currentCandidates: currentCandidates,
            requireActiveTab: requireActiveTab
        ) {
        case .blocked(let blocker):
            boundTab = nil
            lastBlocker = blocker
            throw blocker
        case .matched(let current):
            guard job.accepts(current.url) else {
                let blocker = BrowserTargetBlocker.originMismatch(
                    expected: bound.origin ?? job.target.destination(job.target.seed)?.absoluteString ?? "",
                    actual: current.url.absoluteString
                )
                lastBlocker = blocker
                throw blocker
            }
            let verification = PageEvidence.verifyDepartures(
                for: job.target,
                url: current.url,
                title: current.title,
                headers: headers,
                rows: rows,
                text: text,
                query: query
            )
            lastVerification = verification
            return verification
        }
    }

    func bindPage(
        _ job: WebJob,
        request: BrowserTargetRequest,
        among pages: [BrowserPage],
        query: DepartureVerificationQuery = DepartureVerificationQuery()
    ) async throws -> StructuredEvidenceVerification {
        try Task.checkCancellation()
        let identities = pages.compactMap(\.tabIdentity)
        let tab = try bindTarget(request: request, candidates: identities)
        guard let page = pages.first(where: { $0.tabID == tab.tabID }),
              let view = page.page, let url = view.url, job.accepts(url) else {
            let blocker = BrowserTargetBlocker.tabSwappedOrMoved(expectedTabID: tab.tabID, actualTabID: nil)
            lastBlocker = blocker
            throw blocker
        }
        let verification = try await page.extractStructuredEvidence(query: query)
        // Revalidate after async extraction so tab/profile swaps during JS execution are rejected.
        let postIdentities = pages.compactMap(\.tabIdentity)
        switch BrowserTargetResolver.revalidate(bound: tab, currentCandidates: postIdentities) {
        case .blocked(let blocker):
            boundTab = nil
            lastBlocker = blocker
            throw blocker
        case .matched:
            lastVerification = verification
            return verification
        }
    }

    private func release() {
        run = nil
        if Self.owner === self { Self.owner = nil }
    }
}
