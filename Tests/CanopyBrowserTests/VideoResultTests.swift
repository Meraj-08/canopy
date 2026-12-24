import Foundation
import Testing
import WebKit
@testable import CanopyBrowser

@MainActor
struct VideoResultTests {
    private let id = "abcdefghijk"
    private let title = "A + B's Hindi यात्रा"
    private let query = "travel"

    @Test func stripsUntrustedParameters() {
        let safe = "https://www.youtube.com/watch?v=" + id
        #expect(VideoResult.watchURL(safe + "&autoplay=1#fragment")?.absoluteString == safe)
        #expect(VideoResult.watchURL("https://www.youtube.com/watch?%76=" + id + "&list=example")?.absoluteString == safe)
        for value in [
            safe + "&v=" + id, safe + "1", safe + "%0A", "javascript:alert(1)",
            "https://www.youtube.com.evil.example/watch?v=" + id,
            "https://user@www.youtube.com/watch?v=" + id,
            "https://www.youtube.com:8080/watch?v=" + id,
            "http://www.youtube.com/watch?v=" + id
        ] { #expect(VideoResult.watchURL(value) == nil) }
    }

    @Test(arguments: [
        "https://www.youtube.com:/watch?v=abcdefghijk",
        "https://www%2eyoutube.com/watch?v=abcdefghijk",
        "https://www.youtube.com/w%61tch?v=abcdefghijk",
        "https://www.youtube.com/watch/?v=abcdefghijk",
        "https://www.youtube.com/watch?v=abcdefghijk&tracking=%"
    ])
    func rejectsMalformedWatchDestinations(_ destination: String) {
        #expect(VideoResult.watchURL(destination) == nil)
    }

    /// Render real WebKit documents at production-shaped base URLs using only
    /// bundled HTML. The loader handles each request and CSP blocks subresources.
    private func fixture(
        results: String,
        destination: String? = nil,
        shouldLoad: @escaping (URL) -> Bool = { _ in true }
    ) async throws -> BrowserPage {
        let page = BrowserPage(.video) { view, request in
            guard let url = request.url, shouldLoad(url) else { return nil }
            let watch = destination ?? "<title>\(title) - YouTube</title><p>1.5M views</p>"
            let html = request.url?.path == "/watch" ? watch : "<title>Search</title>" + results
            view.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
            return view.loadHTMLString("""
            <!doctype html><meta charset="UTF-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'">
            \(html)
            """, baseURL: request.url)
        }
        page.search = query
        page.videoTitle = title
        page.open(WebTarget.video.destination(query))
        for _ in 0..<150 where page.loading { try await Task.sleep(for: .milliseconds(50)) }
        try #require(page.error == nil && !page.loading)
        return page
    }

    private var link: String {
        "<a id='video' href='/watch?v=\(id)'>\(title)</a>"
    }

    @Test func nearTitlesAloneNeverOfferAnOpen() async throws {
        let page = try await fixture(results: """
        <a href="/watch?v=12345678901">\(title) live</a>
        <a href="/watch?v=\(id)">A + B's Hindi यात्रा!</a>
        """)
        defer { page.reset() }
        let source = page.location
        await page.checkVideo()
        #expect(page.videoMatch == nil)
        #expect(page.verifiedVideo == nil)
        #expect(page.location == source)
    }

    @Test func previewThenVerify() async throws {
        let page = try await fixture(results: """
        <div hidden>\(link)</div>
        <a href="/watch?v=12345678901">\(title) extra</a>
        \(link)
        """)
        defer { page.reset() }
        await page.checkVideo()
        let match = try #require(page.videoMatch).match
        #expect(page.location == match.source)
        await page.checkVideo()
        #expect(page.location == match.destination)
        #expect(page.videoStatus?.hasPrefix("Verified") == true)
        #expect(page.videoMatch == nil)
        #expect(page.verifiedVideo == match)
    }

    @Test func normalizedLinkDoesNotBecomeAReviewedDestination() async throws {
        let page = try await fixture(results: "<a href='/other/../watch?v=\(id)'>\(title)</a>")
        defer { page.reset() }
        let source = page.location
        await page.checkVideo()
        #expect(page.videoMatch == nil)
        #expect(page.location == source)
        #expect(page.videoStatus == VideoError.unsafe.localizedDescription)
    }

    @Test func changedLinkStopsBeforeNavigation() async throws {
        let page = try await fixture(results: link)
        defer { page.reset() }
        await page.checkVideo()
        let first = try #require(page.videoMatch).match
        let view = try #require(page.page)
        _ = try await view.evaluateJavaScript("document.querySelector('a').href='/watch?v=12345678901'")
        await page.checkVideo()
        #expect(page.location == first.source)
        #expect(page.videoMatch == nil)
        #expect(page.videoStatus == VideoError.stale.localizedDescription)
    }

    @Test func rejectDuplicateAndChallenge() async throws {
        let duplicate = try await fixture(results: link + link)
        defer { duplicate.reset() }
        await duplicate.checkVideo()
        #expect(duplicate.videoMatch == nil)
        #expect(duplicate.videoStatus == VideoError.ambiguous.localizedDescription)
        let blocked = try await fixture(results: "<p>Verify you are human</p>" + link)
        defer { blocked.reset() }
        await blocked.checkVideo()
        #expect(blocked.needsCheck)
        #expect(blocked.videoMatch == nil)
        blocked.acknowledge()
        await blocked.checkVideo()
        #expect(blocked.needsCheck)
    }

    @Test func wrongTitleFailsPostcondition() async throws {
        let page = try await fixture(results: link, destination: "<title>Unrelated</title>")
        defer { page.reset() }
        await page.checkVideo()
        try #require(page.videoMatch != nil)
        await page.checkVideo()
        #expect(page.videoStatus == VideoError.mismatch.localizedDescription)
    }

    @Test func challengeAfterNavigationNeverVerifies() async throws {
        let page = try await fixture(results: link, destination: """
        <title>\(title) - YouTube</title><div id="challenge-form">Check</div>
        """)
        defer { page.reset() }
        await page.checkVideo()
        try #require(page.videoMatch != nil)
        await page.checkVideo()
        #expect(page.needsCheck)
        #expect(page.videoStatus == VideoError.challenge.localizedDescription)
    }

    @Test func resetDiscardsPendingPreview() async throws {
        let page = try await fixture(results: link)
        await page.checkVideo()
        try #require(page.videoMatch != nil)
        page.reset()
        await page.checkVideo()
        #expect(page.videoMatch == nil)
        #expect(page.page == nil)
        #expect(!page.checkingVideo)
    }

    @Test func replacementNavigationRejectsTheOldConfirmationEvenAtTheSameURL() async throws {
        var destinations = 0
        let page = try await fixture(results: link, shouldLoad: { url in
            if url.path == "/watch" { destinations += 1 }
            return true
        })
        defer { page.reset() }
        await page.checkVideo(opening: nil)
        let reviewed = try #require(page.videoMatch)

        page.open(reviewed.match.source)
        for _ in 0..<150 where page.loading { try await Task.sleep(for: .milliseconds(50)) }
        try #require(page.location == reviewed.match.source && !page.loading)
        await page.checkVideo(opening: nil)
        #expect(page.videoMatch?.match == reviewed.match)
        await page.checkVideo(opening: reviewed)
        #expect(destinations == 0)
        #expect(page.videoMatch == nil)
        #expect(page.verifiedVideo == nil)
        #expect(page.videoStatus == VideoError.stale.localizedDescription)
    }

    @Test func stopInvalidatesAnExplicitConfirmation() async throws {
        let page = try await fixture(results: link)
        defer { page.reset() }
        await page.checkVideo(opening: nil)
        let reviewed = try #require(page.videoMatch)
        page.cancel()
        await page.checkVideo(opening: reviewed)
        #expect(page.location == reviewed.match.source)
        #expect(page.videoMatch == nil)
        #expect(page.verifiedVideo == nil)
    }

    @Test func missingNavigationAcknowledgementDoesNotResend() async throws {
        var opens = 0
        let page = try await fixture(results: link, shouldLoad: { url in
            if url.path != "/watch" { return true }
            opens += 1
            return false
        })
        defer { page.reset() }
        await page.checkVideo(opening: nil)
        let reviewed = try #require(page.videoMatch)
        await page.checkVideo(opening: reviewed)
        await page.checkVideo(opening: reviewed)
        #expect(opens == 1)
        #expect(page.videoMatch == nil)
        #expect(page.verifiedVideo == nil)
    }

    @Test func scopedNavigationPermitAllowsOneExactMainFrameGET() throws {
        let page = BrowserPage(.video, scopedVideoLookup: true) { view, request in
            view.loadHTMLString("<p>Offline fixture</p>", baseURL: request.url)
        }
        defer { page.reset() }
        page.search = query
        let url = try #require(WebTarget.video.destination(query))
        page.open(url)
        var post = URLRequest(url: url)
        post.httpMethod = "POST"
        let decoy = try #require(WebTarget.video.destination(query + " decoy"))
        #expect(!page.consumeScopedNavigation(post, isMainFrame: true))
        #expect(!page.consumeScopedNavigation(URLRequest(url: url), isMainFrame: false))
        #expect(!page.consumeScopedNavigation(URLRequest(url: decoy), isMainFrame: true))
        #expect(page.consumeScopedNavigation(URLRequest(url: url), isMainFrame: true))
        #expect(!page.consumeScopedNavigation(URLRequest(url: url), isMainFrame: true))
    }
}
