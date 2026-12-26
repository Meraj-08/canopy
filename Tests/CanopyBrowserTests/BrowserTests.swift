import Foundation
import Testing
import WebKit
@testable import CanopyBrowser

struct BrowserTests {
    @Test func destinations() throws {
        let hosts = ["www.google.com", "pixabay.com", "www.google.com", "www.youtube.com", "www.ixigo.com"]
        #expect(WebTarget.lookupTargets.map { $0.destination($0.seed)?.host ?? "" } == hosts)
        #expect(WebTarget.rail.destination("")?.path == "/by-train-rail/bengaluru-to-mysore-by-train")
        #expect(WebTarget.music.destination("")?.absoluteString == "https://pixabay.com/music/")
        #expect(WebTarget.video.destination(" ") == nil)
        #expect(WebTarget.maps.destination("") == nil)
        #expect(WebTarget.weather.destination(String(repeating: "x", count: 513)) == nil)
    }

    @Test func routeTreatsInputAsData() throws {
        let text = "ವಿಧಾನ ಸೌಧ + A&B?#/ =, Bengaluru"
        let url = try #require(WebTarget.maps.destination(text))
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.first { $0.name == "origin" }?.value == text)
        #expect(items.first { $0.name == "destination" }?.value == "Kempegowda International Airport, Bengaluru")
        #expect(url.fragment == nil)
        #expect(!url.absoluteString.contains("+"))
        #expect(items.count == 4)
    }

    @Test func navigationBoundaries() {
        for link in ["file:///private/tmp/data", "http://foo.com", "javascript:void(0)",
                     "https://example.com@host.com/path", "canopy://run"] {
            #expect(!WebTarget.permitted(URL(string: link)))
        }
        #expect(WebTarget.permitted(WebTarget.video.destination("my channel")))
        #expect(WebTarget.humanCheck(URL(string: "https://www.google.com/sorry/index"), title: nil))
        #expect(WebTarget.humanCheck(nil, title: "Verify you are human"))
        #expect(!WebTarget.humanCheck(WebTarget.music.destination(""), title: "Pixabay"))
    }

    @MainActor @Test func initialStateAndZoomLimits() {
        let page = BrowserPage(.rail)
        #expect(page.page == nil)
        #expect(page.location == nil)
        page.magnify(100)
        #expect(page.zoom == 2.5)
        page.magnify(-100)
        #expect(page.zoom == 0.5)
        page.open(URL(string: "file:///tmp/a"))
        #expect(page.error != nil)
        #expect(page.page == nil)
        page.reset()
        #expect(page.error == nil)
        #expect(page.zoom == 1)
    }

    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_WEB_SMOKE"] == "1"))
    func liveNavigation() async throws {
        let page = BrowserPage(.rail)
        defer { page.reset() }
        page.open(page.target.destination(page.search))
        let view = try #require(page.page)
        #expect(!view.configuration.websiteDataStore.isPersistent)
        let deadline = ContinuousClock.now.advanced(by: .seconds(40))
        while page.loading && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(!page.loading)
        #expect(page.error == nil)
        #expect(view.url?.host == "www.ixigo.com")
        let title = (view.title ?? "").lowercased()
        #expect(title.contains("bengaluru") && title.contains("mysore"))
        #expect(!page.needsCheck)
        print("ixigo", view.title ?? "", page.error ?? "", "human check", page.needsCheck)
        page.readValues()
        for _ in 0..<50 where page.evidence == nil { try await Task.sleep(for: .milliseconds(100)) }
        print("Observed", page.evidence ?? "none")
        #expect(page.evidence?.lowercased().contains("trains") == true)
        page.magnify(0.25)
        #expect(view.pageZoom == 1.25)
    }
}

extension BrowserTests {
    @Test func sourceBoundValues() throws {
        let route = try #require(WebTarget.maps.destination("Bangalore"))
        #expect(PageEvidence.values(for: .maps, url: route, title: "Maps", text: "1 hr 47 min via NH 48") == ["1 hr 47 min", "NH 48"])
        let weather = try #require(WebTarget.weather.destination("Bangalore"))
        #expect(PageEvidence.values(for: .weather, url: weather, title: "Today", text: "28°C and 82 °F") == ["28°C", "82 °F"])
        let watch = try #require(URL(string: "https://www.youtube.com/watch?v=demo"))
        #expect(PageEvidence.values(for: .video, url: watch, title: "Demo", text: "1.5M views") == ["1.5M views"])
        #expect(PageEvidence.values(for: .video, url: watch, title: "Just a moment", text: "1.5M views").isEmpty)
        #expect(PageEvidence.values(for: .video, url: route, title: "Demo", text: "1.5M views").isEmpty)
    }
}

extension BrowserTests {
    @Test func routeCountExcludesOtherDestinations() throws {
        let route = try #require(WebTarget.rail.destination(""))
        #expect(PageEvidence.values(for: .rail, url: route, title: "Bengaluru to Mysore Trains - 20 Trains",
                                    text: "17 trains to a different city") == ["20 Trains"])
        #expect(PageEvidence.values(for: .rail, url: route, title: "Other city", text: "17 trains").isEmpty)
    }
}
