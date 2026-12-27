import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

struct WebFrameTests {
    @Test(arguments: ["AXScrollArea", "AXGroup"])
    func frameTitlesCannotChooseBetweenButtons(wrapper: String) throws {
        let roles = ["AXWindow", "AXWebArea", wrapper, "AXWebArea", "AXButton", wrapper, "AXWebArea", "AXButton"]
        let parents = [-1, 0, 1, 2, 3, 1, 5, 6]
        let titles = ["", "", "", "First", "Next", "", "Second", "Next"]
        let reader = AXNodeReader<Int>(text: { node, key in
            key == kAXRoleAttribute ? roles[node] : key == kAXTitleAttribute ? titles[node] : ""
        }, frame: { CGRect(x: 10, y: $0 * 20, width: 50, height: 15) }, parent: { parents[$0] },
        children: { node, _ in (parents.indices.filter { parents[$0] == node }, .complete) }, acceptsText: { _ in false })
        let page = BrowserPage.resolve(window: 0, withinBudget: { true }, role: reader.role,
                                       hidden: { _ in false }, children: reader.children)
        #expect(page == 1)
        let scan = AXWindowScan.again(0, bundle: wrapper == "AXGroup" ? "com.google.Chrome" : "com.apple.Safari",
                                      limit: 100, reader: reader, label: reader.rawLabel)
        let group = try #require(scan.groups["Next"])
        #expect(group.place(of: 4)?.distinct == false)
        #expect(group.place(of: 7)?.distinct == false)
        let twin = try #require(group.place(of: 4))
        let wire = try JSONEncoder().encode(twin)
        let fields = try #require(JSONSerialization.jsonObject(with: wire) as? [String: Any])
        #expect(fields["across_frames"] as? Bool == true)
        #expect(fields["context"] == nil)
    }

    @Test func loadRetiresReferences() {
        let watch = PinnedWindowWatch(pinnedPID: 42, overlayPIDs: [], ownAction: { false })
        watch.rearm()
        watch.endSettlingForTesting()
        watch.note(.init("AXLoadComplete" as CFString), sourcePID: 42)
        #expect(watch.takeStale(ownAction: false))
    }
}

extension WebFrameTests {
    private typealias Path = WebFramePath<Int>
    private func capture(_ urls: [String], inner: Int = 3, document: Int = 9,
                         hidden: Bool = false, width: CGFloat = 600, tab: Int = 1) -> Path? {
        let nodes = Array([1, 2, inner].prefix(urls.count))
        return Path.capture(areas: nodes, tabs: [tab: true]) { node in
            let last = node == nodes.last
            return .init(area: node, url: urls[nodes.firstIndex(of: node)!],
                         bounds: CGRect(x: 0, y: 0, width: last ? width : 600, height: 400),
                         children: last ? [document] : [node + 1], hidden: last && hidden)
        }
    }

    @Test func staleFrameNeverCommits() throws {
        let page = "https://shop.test/cart"
        let urls = [page, "https://shop.test/embed", "https://pay.test/card"]
        let before = try #require(capture(urls))
        #expect(before == capture(urls))
        for after in [capture(urls, inner: 4), capture(urls, document: 10), capture(urls, hidden: true),
                      capture(urls, width: 0), capture(urls, tab: 2), capture([page, urls[1], urls[2] + "#step"]),
                      capture([page + "/next", urls[1], urls[2]]), capture([page, urls[1] + "?new", urls[2]])] {
            let result = ReferenceCovering.hold(stale: before != after, drive: true, kind: "ax_press",
                role: "AXButton", frame: CGRect(x: 10, y: 10, width: 60, height: 40), windowFrame: nil,
                boundsChanged: false, midpointCovered: false, webControl: true)
            #expect(result?.dispatchCertainty == .notSent)
            #expect(result?.canLookAgain == true)
        }
        #expect(!before.contains(CGPoint(x: 601, y: 5)))
        let covered = ReferenceCovering.hold(stale: false, drive: false, kind: "ax_press", role: "AXButton",
            frame: CGRect(x: 10, y: 10, width: 60, height: 40), windowFrame: nil,
            boundsChanged: false, midpointCovered: true, webControl: true)
        #expect(covered?.dispatchCertainty == .notSent)
        let simple = try #require(capture([page]))
        #expect(simple == capture([page]))
        #expect(simple.contains(CGPoint(x: 40, y: 30)))
        #expect(simple.site.review(.run) == .run)
    }

    @Test func originRaisesRiskWithoutLeakingPath() throws {
        let page = "https://shop.test"
        let payment = try #require(capture([page, page, "https://pay.test:8443/login?token=private"]))
        #expect(payment.site.detail == "Frame from https://pay.test:8443")
        #expect(payment.site.review(.run).asks)
        #expect(payment.site.review(.refuse("secure")) == .refuse("secure"))
        for address in ["", "about:blank", "data:text/html,hello", "https://shop.test:444", "http://shop.test"] {
            #expect(capture([page, address])?.site.review(.run).asks == true)
        }
        #expect(capture([page, "", page])?.site.review(.run).asks == true)
        #expect(capture([page, page + ":443/embed"])?.site.review(.run) == .run)
    }
}

extension WebFrameTests {
    @MainActor @Test func approvedEditDoesNotTransferIntoAnotherSite() {
        var field = RiskControl(role: "AXTextField", label: "City", bundle: "com.apple.Safari")
        field.web = true
        field.page = "https://pay.test/form"
        field.frameSite = WebFrameSite(["https://shop.test", "https://pay.test/form"])
        #expect(GeneralAction.reviewedText("Pune", into: field, replaces: false, approvedDestination: true).asks)
        field.secure = true
        if case .refuse = ActionRisk.text("Pune", into: field, replaces: false) {} else {
            Issue.record("Secure field should remain blocked")
        }
    }
}

extension WebFrameTests {
    @MainActor @Test func nativeControlSkipsFrameReadsAndKeepsTheOriginalHold() {
        // A local opaque handle only. No Accessibility requests go to a process.
        let button = AXUIElementCreateApplication(pid_t.max)
        let references = WebFrameReferences()
        var reads = 0
        func chain() -> [AXUIElement]? {
            reads += 1
            return nil
        }
        let frameCurrent = references.matches(button, chain: chain(), tabs: [:],
            selected: { _ in reads += 1; return nil },
            page: nil, browser: false, children: { _, _ in reads += 1; return ([], .unavailable) })
        #expect(reads == 0)
        #expect(frameCurrent)
        for (stale, covered) in [(false, false), (false, true), (true, false)] {
            let result = ReferenceCovering.hold(stale: stale || !frameCurrent, drive: true,
                kind: "ax_press", role: "AXButton", frame: CGRect(x: 10, y: 10, width: 60, height: 40),
                windowFrame: nil, boundsChanged: false, midpointCovered: covered, webControl: references.contains(button))
            if stale || covered {
                #expect(result?.dispatchCertainty == .notSent)
                #expect(result?.canLookAgain == true)
            } else {
                #expect(result == nil)
            }
        }
    }
}

extension WebFrameTests {
    @Test func approvalUsesTheActualTargetBeforeItsDetail() {
        let page = WebFrameSite(["https://shop.test"])
        let field = WebFrameSite(["https://shop.test", "https://pay.test"])
        func detail(_ kind: String, target: WebFrameSite? = nil, ref: WebFrameSite? = nil) -> String? {
            WebFrameSite.approvalDetail(kind: kind, target: target, referenced: ref, focused: field)
        }
        #expect(detail("pixel_click", target: page) == nil)
        #expect(detail("pixel_click", target: field) == "Frame from https://pay.test")
        #expect(detail("menu") == nil)
        #expect(detail("scroll") == nil)
        #expect(detail("ax_set", ref: field) == field.detail)
        #expect(detail("type") == field.detail)
        #expect(detail("press") == field.detail)
    }

    @Test func documentNoticesRespectWindowOwnership() {
        let pinned = AXUIElementCreateApplication(pid_t.max)
        let other = AXUIElementCreateApplication(pid_t.max - 1)
        let watch = PinnedWindowWatch(pinnedPID: 42, window: pinned, overlayPIDs: [], ownAction: { false })
        watch.endSettlingForTesting()
        for name in ["AXLoadComplete", "AXLayoutComplete", "AXSelectedChildrenChanged"] {
            let notice = PinnedWindowWatch.Notice(name as CFString)
            watch.note(notice, sourcePID: 42, sourceWindow: other)
            #expect(!watch.takeStale(ownAction: false))
            watch.note(notice, sourcePID: 42, sourceWindow: pinned)
            #expect(watch.takeStale(ownAction: false))
            watch.note(notice, sourcePID: 42, sourceWindow: nil)
            #expect(watch.takeStale(ownAction: false))
        }
    }

    @Test func offscreenWebScrollStillChecksDocumentIdentity() throws {
        let urls = ["https://shop.test", "https://shop.test/list"]
        let original = try #require(capture(urls))
        let window = CGRect(x: 0, y: 0, width: 600, height: 400)
        func hold(_ current: Path?, y: CGFloat = 500, moved: Bool = false, hit: Bool = false) -> DesktopResult? {
            let bar = CGRect(x: 575, y: y, width: 15, height: 90)
            let point = CGPoint(x: bar.midX, y: bar.midY)
            return ReferenceCovering.hold(stale: original != current, drive: true, kind: "scroll", role: "AXScrollBar",
                frame: bar, windowFrame: window, boundsChanged: moved,
                midpointCovered: !hit || !original.contains(point), webControl: true)
        }
        #expect(hold(capture(urls)) == nil)
        #expect(hold(capture(urls, document: 10))?.dispatchCertainty == .notSent)
        #expect(hold(capture(urls, hidden: true))?.dispatchCertainty == .notSent)
        #expect(hold(original, moved: true)?.dispatchCertainty == .notSent)
        #expect(hold(original, y: 100)?.dispatchCertainty == .notSent)
        #expect(hold(original, y: 100, hit: true) == nil)
    }
}
