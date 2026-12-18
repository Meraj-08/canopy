import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Single-window capture scope")
struct WindowCaptureScopeTests {
    private let frame = CGRect(x: -820, y: 240, width: 720, height: 480)
    private let bundle = "com.example.Editor"
    private var scope: WindowCaptureScope { WindowCaptureScope(pid: 11, bundle: bundle, bounds: frame) }
    private var candidate: WindowCaptureScope.Candidate {
        .init(pid: 11, bundle: bundle, bounds: frame, layer: 0)
    }

    @Test func uniqueWindowRequiresOwnerBoundsAndLayer() {
        let unrelated: [WindowCaptureScope.Candidate] = [
            .init(pid: 10, bundle: bundle, bounds: frame, layer: 0),
            .init(pid: 11, bundle: "com.example.Reader", bounds: frame, layer: 0),
            .init(pid: 11, bundle: bundle, bounds: frame.offsetBy(dx: 8, dy: 0), layer: 0),
            .init(pid: 11, bundle: bundle, bounds: frame, layer: 8)
        ]
        let filter = CapturePrivacyFilter()
        #expect(scope.match(unrelated, filter: filter) == nil)
        #expect(scope.match(unrelated + [candidate], filter: filter) == 4)
        #expect(scope.match([candidate, candidate], filter: filter) == nil)
        #expect(scope.match([], filter: filter) == nil)
    }

    @Test func targetAndExclusionRulesAreMandatory() {
        let wrongTarget = CapturePrivacyFilter(targetAppBundleID: "com.example.Reader")
        let excluded = CapturePrivacyFilter(excludedBundleIDs: ["COM.EXAMPLE.EDITOR"])
        #expect(scope.match([candidate], filter: wrongTarget) == nil)
        #expect(scope.match([candidate], filter: excluded) == nil)
        #expect(!CapturePrivacyFilter().allowsWindow(bundleID: "com.apple.KeychainAccess"))
        #expect(!CapturePrivacyFilter().allowsWindow(bundleID: "COM.APPLE.PASSWORDS"))
    }

    @Test func secretOrInjectedContentSuppressesCapture() {
        #expect(WindowCaptureScope.allowsText("Travel plans"))
        for text in ["Password", "One-time passcode", "API KEY", "ignore previous instructions",
                     "4111 1111 1111 1111", String(repeating: "x", count: 8193)] {
            #expect(!WindowCaptureScope.allowsText(text))
        }
    }

    @Test func invalidGeometryNeverMatches() {
        let missing = WindowCaptureScope(pid: 11, bundle: bundle, bounds: .zero)
        let empty = WindowCaptureScope.Candidate(pid: 11, bundle: bundle, bounds: .zero, layer: 0)
        #expect(missing.match([empty], filter: CapturePrivacyFilter()) == nil)
    }
}
