import Foundation
import WebKit

public enum WebJob: Sendable, Equatable {
    case trains, weather(String), route(String), video(String)

    var target: WebTarget {
        switch self {
        case .trains: .rail
        case .weather: .weather
        case .route: .maps
        case .video: .video
        }
    }

    func query() throws -> String {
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
    func accepts(_ url: URL) -> Bool {
        guard WebTarget.permitted(url), url.port == nil,
              let query = try? query(), let original = target.destination(query),
              original.host == url.host else { return false }
        func parameter(_ name: String) -> String? {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let matches = items.filter { $0.name == name }
            return matches.count == 1 ? matches.first?.value : nil
        }
        switch self {
        case .trains: return url.path == original.path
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

    private func release() {
        run = nil
        if Self.owner === self { Self.owner = nil }
    }
}
