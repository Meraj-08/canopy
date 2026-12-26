import Foundation
import WebKit

private final class SnapshotTransport: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                          ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
}

/// Only the approved GET goes over the wire. Render a one-use UTF-8 snapshot
/// with policy ahead of all site markup, including preloads and form controls.
@MainActor
final class BrowserSnapshotLoader {
    private let fixtureOrigin: URL?
    private var pending: (URL, String)?
    private var active: URLSession?

    init(fixtureOrigin: URL? = nil) {
        self.fixtureOrigin = fixtureOrigin
    }

    func permits(_ url: URL) -> Bool {
        guard url.user == nil, url.password == nil, url.fragment == nil,
              !WebTarget.humanCheck(url, title: nil),
              let decoded = url.absoluteString.removingPercentEncoding, !decoded.contains("%"),
              DOMFormPolicy.safe(decoded),
              decoded.range(of: #"(?i)\b(delete|send|submit|buy|purchase|checkout|pay|unsubscribe|logout|login|password|token|secret|approve|confirm|transfer|signout)\b"#,
                            options: .regularExpression) == nil else { return false }
        if let fixtureOrigin {
            return url.scheme == "http" && url.host == "127.0.0.1" && url.port != nil
                && fixtureOrigin.scheme == url.scheme && fixtureOrigin.host == url.host && fixtureOrigin.port == url.port
        }
        return WebTarget.permitted(url)
    }

    func stop() {
        active?.invalidateAndCancel()
        active = nil
        pending = nil
    }

    func fetch(_ url: URL) async throws {
        guard permits(url), active == nil else { throw NamedLinkError.unsafe }
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config, delegate: SnapshotTransport(), delegateQueue: nil)
        active = session
        defer { session.invalidateAndCancel(); active = nil }
        let html = try await Self.read(url, session: session)
        try Task.checkCancellation()
        guard active === session else { throw WebTaskError.cancelled }
        pending = (url, html)
    }

    nonisolated private static func read(_ url: URL, session: URLSession) async throws -> String {
        let (bytes, response) = try await session.bytes(from: url)
        let limit = 2_000_000
        guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200,
              response.mimeType == "text/html", response.expectedContentLength <= limit else {
            throw WebTaskError.unavailable
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw WebTaskError.unavailable }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard let html = String(data: data, encoding: .utf8) else { throw WebTaskError.unavailable }
        return html
    }

    func render(_ url: URL, in view: WKWebView) -> WKNavigation? {
        defer { pending = nil }
        guard let pending, pending.0 == url else { return nil }
        let prefix = """
        <!doctype html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        """
        return view.loadHTMLString(prefix + pending.1, baseURL: url)
    }
}
