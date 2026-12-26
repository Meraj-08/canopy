import Foundation
import WebKit

enum BrowserInstruction {
    case text(String), reviewedTranscript(String)

    enum Command {
        case open(URL), follow(String), search(String), scroll(String), back, zoom(Double), read
    }

    func parse() throws -> Command {
        let raw: String
        switch self {
        case .text(let text), .reviewedTranscript(let text): raw = text
        }
        guard raw.utf16.count <= 1024, DOMFormPolicy.safe(raw),
              raw.rangeOfCharacter(from: .newlines) == nil else { throw WebTaskError.invalidRequest }
        let text = raw.trimmingCharacters(in: .whitespaces)
        switch text.lowercased() {
        case "go back": return .back
        case "zoom in": return .zoom(0.1)
        case "zoom out": return .zoom(-0.1)
        case "read page": return .read
        default: break
        }
        guard let match = text.wholeMatch(of: /(?i)(open|follow result|scroll to|search) (?:"([^"]+)"|([^"]+))/)
        else { throw WebTaskError.invalidRequest }
        let value = String(match.2 ?? match.3 ?? "").trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { throw WebTaskError.invalidRequest }
        switch match.1.lowercased() {
        case "open":
            guard let url = URL(string: value, encodingInvalidCharacters: false) else { throw WebTaskError.invalidRequest }
            return .open(url.path.isEmpty ? url.appendingPathComponent("") : url)
        case "follow result": return .follow(value)
        case "scroll to": return .scroll(value)
        default:
            guard value.count <= 200 else { throw WebTaskError.invalidRequest }
            return .search(value)
        }
    }
}

/// One disposable tab, one native window, one user instruction at a time.
/// Neither page content nor a model can enqueue or approve another step.
@MainActor
final class BrowserWorkflowBridge {
    let view: WKWebView
    private let page: BrowserPage
    private let loader: BrowserSnapshotLoader
    private weak var window: NSWindow?
    private var history: [URL] = []
    private var navigation: UUID?
    private var running = false
    private(set) var stopped = false

    // WKWebView holds its delegate weakly and may outlive the SwiftUI bridge.
    @MainActor
    private final class DiscardedNavigation: NSObject, WKNavigationDelegate {
        static let shared = DiscardedNavigation()

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            decisionHandler(.cancel)
        }
    }

    init(fixtureOrigin: URL? = nil) {
        loader = BrowserSnapshotLoader(fixtureOrigin: fixtureOrigin)
        page = BrowserPage(.form, snapshots: loader)
        view = page.prepareView()
    }

    func stop() {
        stopped = true
        loader.stop()
        view.isHidden = true
        view.navigationDelegate = DiscardedNavigation.shared
        page.cancel()
        history.removeAll()
    }

    func execute(_ input: BrowserInstruction, authorized: @MainActor () -> Bool,
                 approve: @MainActor (URL) async -> Bool) async throws -> String {
        guard !running else { throw WebTaskError.busy }
        running = true
        defer { running = false }
        let command = try input.parse()
        guard let host = view.window else { throw NamedLinkError.stale }
        if history.isEmpty { window = host }
        func check() throws {
            try Task.checkCancellation()
            guard !stopped, authorized(), window === host, view.window === host,
                  page.page === view, page.navigationID == navigation, !view.isLoading,
                  !page.loading, page.error == nil, !page.needsCheck,
                  view.url == history.last else { throw NamedLinkError.stale }
        }
        try check()
        if let current = history.last {
            _ = try await inspect(current)
            try check()
        }
        let destination: URL
        var back = false
        switch command {
        case .open(let url):
            guard url.query == nil else { throw NamedLinkError.unsafe }
            destination = url
        case .follow(let name):
            destination = try await page.findExactLink(named: name).destination
            guard destination.query == nil else { throw NamedLinkError.unsafe }
        case .search(let query):
            guard let current = history.last else { throw NamedLinkError.stale }
            destination = try await searchURL(current, query)
        case .back:
            guard history.count > 1 else { throw WebTaskError.invalidRequest }
            destination = history[history.count - 2]
            back = true
        case .read:
            guard let current = history.last else { throw NamedLinkError.stale }
            let result = try await inspect(current, read: true)
            try check()
            return "Page text (untrusted) · " + current.absoluteString + "\n" + result
        case .zoom(let change):
            guard let current = history.last else { throw NamedLinkError.stale }
            let before = view.pageZoom
            page.magnify(change)
            _ = try await inspect(current)
            try check()
            guard abs(view.pageZoom - (before + change)) < 0.001 else { throw WebTaskError.noEvidence }
            return "Zoom · \(Int((view.pageZoom * 100).rounded()))%"
        case .scroll(let name):
            let result = try await page.scrollToText(name)
            try check()
            return result.moved ? "Section reached." : "Section already in view."
        }
        try check()
        guard loader.permits(destination) else { throw NamedLinkError.unsafe }
        if let origin = history.first {
            guard destination.scheme == origin.scheme, destination.host == origin.host,
                  destination.port == origin.port else { throw NamedLinkError.unsafe }
        }
        guard await approve(destination) else { throw WebTaskError.cancelled }
        try check()
        if let current = history.last {
            _ = try await inspect(current)
            try check()
            switch command {
            case .follow(let name):
                guard try await page.findExactLink(named: name).destination == destination else { throw NamedLinkError.stale }
            case .search(let query):
                guard try await searchURL(current, query) == destination else { throw NamedLinkError.stale }
            default: break
            }
            try check()
        }
        try await loader.fetch(destination)
        try check()
        page.open(destination)
        navigation = page.navigationID
        if back { history.removeLast() } else { history.append(destination) }
        do {
            guard navigation != nil, case .ready = await page.waitForReady(expecting: destination) else {
                throw page.needsCheck ? NamedLinkError.challenge : NamedLinkError.stale
            }
            try check()
            let title = try await inspect(destination)
            try check()
            return "Loaded · " + destination.absoluteString + "\nPage title (untrusted) · " + title
        } catch {
            stop()
            throw error
        }
    }

    private func evaluate<T: Sendable>(_ script: String, _ arguments: [String: Any] = [:]) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            view.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { result in
                guard case .success(let value) = result, let typed = value as? T else {
                    continuation.resume(throwing: WebTaskError.noEvidence)
                    return
                }
                continuation.resume(returning: typed)
            }
        }
    }

    private func inspect(_ url: URL, read: Bool = false) async throws -> String {
        let script = #"""
        const visible = e => e.getClientRects().length && !e.closest('[hidden],[inert],[aria-hidden=true]');
        if (location.href !== address || document.readyState !== 'complete' ||
            !document.body || document.querySelector('meta[http-equiv="refresh" i],iframe,object,embed,input[type=password],input[autocomplete*="one-time-code"],input[autocomplete*="cc-"]')
            || \#(BrowserPage.domChallengeCheckJS)) return null;
        const body = document.body.innerText.trim();
        if (!body || /verify your humanity|captcha|human verification/i.test(body)) return null;
        if (read && document.querySelector('input,textarea,select,[contenteditable]')) return null;
        return (read ? body : document.title.trim() || body.split('\n')[0]).slice(0, read ? 1500 : 180);
        """#
        let result: String = try await evaluate(script, ["address": url.absoluteString, "read": read])
        let text = result.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard !text.isEmpty, !WebTarget.humanCheck(url, title: view.title),
              DOMFormPolicy.safe(text) else { throw WebTaskError.noEvidence }
        return text
    }

    private func searchURL(_ source: URL, _ query: String) async throws -> URL {
        // No submit, hidden inputs, button clicks or page-provided parameter values.
        let script = #"""
        const inputs = Array.from(document.querySelectorAll('input[type="search"]')).filter(e => {
          if (!Array.from(e.getClientRects()).some(r => r.width > 0 && r.height > 0)
              || e.closest('[hidden],[inert],[aria-hidden=true]')) return false;
          for (let p=e; p; p=p.parentElement) {
            const s = getComputedStyle(p);
            if (s.opacity === '0' || s.visibility !== 'visible') return false;
          }
          return true;
        });
        if (inputs.length !== 1) return null;
        const e = inputs[0], f = e.form;
        if (!f || e.matches(':disabled') || e.readOnly || !['q','query','search'].includes(e.name)
            || (f.getAttribute('method') || 'get').toLowerCase() !== 'get'
            || f.hasAttribute('target')) return null;
        return [new URL(f.getAttribute('action') || location.href, location.href).href, e.name];
        """#
        let pair: [String] = try await evaluate(script)
        guard pair.count == 2,
              var parts = URLComponents(string: pair[0]), parts.query == nil, parts.fragment == nil,
              parts.path == "/search", view.url == source else { throw WebTaskError.invalidRequest }
        parts.queryItems = [URLQueryItem(name: pair[1], value: query)]
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw WebTaskError.invalidRequest }
        return url
    }
}
