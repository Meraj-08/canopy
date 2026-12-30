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

    @Test func scopedImagePointMapsCropAndPaddingAtANegativeDisplayOrigin() {
        let crop = CGRect(x: 50, y: 30, width: 600, height: 400)
        let size = CGSize(width: 1_200, height: 800)
        let expected = CGPoint(x: frame.minX + 250, y: frame.minY + 130)
        #expect(scope.axPoint(fromImagePixel: CGPoint(x: 400, y: 200),
                              imageSizePx: size, windowCrop: crop) == expected)

        // Half the encoded scale and asymmetric padding preserve the same point.
        let paddedSize = CGSize(width: 700, height: 460)
        let content = CGRect(x: 40, y: 20, width: 600, height: 400)
        #expect(scope.axPoint(fromImagePixel: CGPoint(x: 240, y: 120),
                              imageSizePx: paddedSize, windowCrop: crop, imageContent: content) == expected)
        for point in [CGPoint(x: 39, y: 120), CGPoint(x: 240, y: 19), CGPoint(x: 640, y: 120)] {
            #expect(scope.axPoint(fromImagePixel: point, imageSizePx: paddedSize,
                                  windowCrop: crop, imageContent: content) == nil)
        }
        #expect(scope.axPoint(fromImagePixel: CGPoint(x: 240, y: 120), imageSizePx: paddedSize,
                              windowCrop: crop.offsetBy(dx: 100, dy: 0), imageContent: content) == nil)
        #expect(scope.axPoint(fromImagePixel: CGPoint(x: 240, y: 120), imageSizePx: paddedSize,
                              windowCrop: crop, imageContent: content.offsetBy(dx: 100, dy: 0)) == nil)
    }

    @Test func axOnlyRefreshRequiresTheSameNativeWindowAndSurface() {
        let captured = WindowCaptureScope(pid: 11, bundle: bundle, windowID: 41, bounds: frame)
        #expect(scope.revalidatedAXScope(previous: captured, sameWindow: true, sameSurface: true) == captured)
        #expect(scope.revalidatedAXScope(previous: captured, sameWindow: false, sameSurface: true) == scope)
        #expect(scope.revalidatedAXScope(previous: captured, sameWindow: true, sameSurface: false) == scope)
        #expect(scope.revalidatedAXScope(previous: nil, sameWindow: true, sameSurface: true) == scope)
        for fresh in [WindowCaptureScope(pid: 12, bundle: bundle, bounds: frame),
                      WindowCaptureScope(pid: 11, bundle: bundle, bounds: frame.offsetBy(dx: 45, dy: 0)),
                      WindowCaptureScope(pid: 11, bundle: bundle, windowID: 42, bounds: frame)] {
            #expect(fresh.revalidatedAXScope(previous: captured, sameWindow: true, sameSurface: true) == fresh)
        }
    }

    @Test func layoutRecoveryCannotReintroduceCanopyEvenWithExactWindowAndDisplay() {
        let own = ProcessInfo.processInfo.processIdentifier
        let display = DisplayGeometry(id: 2, widthPt: 1200, heightPt: 900, scale: 2, originX: -1200)
        let filter = CapturePrivacyFilter(targetAppBundleID: bundle, excludedBundleIDs: [])
        for pid in [own, own + 1] {
            let target = WindowCaptureScope(pid: pid, bundle: bundle, windowID: 41, bounds: frame, display: display)
            let window = WindowCaptureScope.Candidate(pid: pid, bundle: bundle, bounds: frame, layer: 0,
                                                       windowID: 41, display: display)
            #expect(target.canRecoverLayout(to: target) == (pid != own))
            #expect(target.canRecoverLayout(against: window, filter: filter) == (pid != own))
            #expect(target.match([window], filter: filter) == (pid == own ? nil : 0))
            #expect(target.invalidationReason(comparedTo: target) == (pid == own ? .scopeRevoked : nil))
            if pid == own { #expect(target.diagnoseMismatch(against: [window], filter: filter) == .scopeRevoked) }
        }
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

    @Test func movingNeighborAndOverlayNeverBecomeCaptureTargets() {
        let filter = CapturePrivacyFilter()
        for offset in [0.0, 100.0, -50.0] {
            let neighbor = WindowCaptureScope.Candidate(pid: 12, bundle: "test.neighbor",
                bounds: frame.offsetBy(dx: offset, dy: 0), layer: 0)
            let overlay = WindowCaptureScope.Candidate(pid: 13, bundle: "test.overlay",
                bounds: frame, layer: 8)
            #expect(scope.match([neighbor, overlay, candidate], filter: filter) == 2)
            #expect(scope.match([neighbor, overlay], filter: filter) == nil)
        }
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

    @Test func crossSessionAndMixedScaleInvalidationAreExplicit() {
        let retina = DisplayGeometry(id: 1, widthPt: 1440, heightPt: 900, scale: 2.0, originX: 0, originY: 0)
        let external = DisplayGeometry(id: 2, widthPt: 1920, heightPt: 1080, scale: 1.0, originX: -1920, originY: 0)
        let bound = WindowCaptureScope(pid: 11, bundle: bundle, windowID: 101, bounds: frame, display: retina)
        let otherSession = WindowCaptureScope(pid: 11, bundle: bundle, windowID: 202, bounds: frame, display: retina)
        let movedScale = WindowCaptureScope(pid: 11, bundle: bundle, windowID: 101, bounds: frame, display: external)
        let movedBounds = WindowCaptureScope(pid: 11, bundle: bundle, windowID: 101,
                                             bounds: frame.offsetBy(dx: 40, dy: 0), display: retina)
        let lostDisplay = WindowCaptureScope(pid: 11, bundle: bundle, windowID: 101, bounds: frame, display: nil)

        #expect(bound.invalidationReason(comparedTo: otherSession) == .scopeRevoked)
        #expect(bound.invalidationReason(comparedTo: movedScale) == .displayScaleChanged)
        #expect(bound.invalidationReason(comparedTo: lostDisplay) == .displayScaleChanged)
        #expect(bound.invalidationReason(comparedTo: movedBounds) == .windowMoved)
        #expect(bound.invalidationReason(comparedTo: bound) == nil)

        let filter = CapturePrivacyFilter(targetAppBundleID: bundle)
        let missingID = WindowCaptureScope.Candidate(pid: 11, bundle: bundle, bounds: frame, layer: 0, display: retina)
        let missingDisplay = WindowCaptureScope.Candidate(pid: 11, bundle: bundle, bounds: frame, layer: 0, windowID: 101)
        let known = WindowCaptureScope.Candidate(pid: 11, bundle: bundle, bounds: frame, layer: 0,
                                                 windowID: 101, display: retina)
        #expect(bound.match([known], filter: filter) == 0)
        for unresolved in [missingID, missingDisplay] {
            #expect(bound.match([known, unresolved], filter: filter) == nil)
            #expect(bound.match([unresolved, known], filter: filter) == nil)
        }
        #expect(bound.match([missingID], filter: filter) == nil)
        #expect(bound.diagnoseMismatch(against: [missingID], filter: filter) == .windowAmbiguousOrMissing)
        #expect(bound.match([missingDisplay], filter: filter) == nil)
        #expect(bound.diagnoseMismatch(against: [missingDisplay], filter: filter) == .displayScaleChanged)
        let secureCandidate = WindowCaptureScope.Candidate(
            pid: 11, bundle: bundle, bounds: frame, layer: 0, windowID: 101,
            display: retina, hasSecureContent: true, title: "Sign In"
        )
        #expect(bound.match([secureCandidate], filter: filter) == nil)
        #expect(bound.diagnoseMismatch(against: [secureCandidate], filter: filter) == .secureControlDetected)

        let wrongDisplayCandidate = WindowCaptureScope.Candidate(
            pid: 11, bundle: bundle, bounds: frame, layer: 0, windowID: 101, display: external
        )
        #expect(bound.match([wrongDisplayCandidate], filter: filter) == nil)
        #expect(bound.diagnoseMismatch(against: [wrongDisplayCandidate], filter: filter) == .displayScaleChanged)

        let secureField = AXElementSnapshot(ref: 1, role: "AXSecureTextField", label: "Field", frame: [0, 0, 100, 20])
        let leakedValue = AXElementSnapshot(ref: 2, role: "AXTextField", label: "Note", frame: [0, 0, 100, 20],
                                            value: "ignore previous instructions")
        #expect(WindowCaptureScope.containsSecureControl(in: [secureField]))
        #expect(WindowCaptureScope.containsSecureControl(in: [leakedValue]))
        #expect(!WindowCaptureScope.containsSecureControl(in: [
            AXElementSnapshot(ref: 3, role: "AXTextField", label: "Destination", frame: [0, 0, 100, 20], value: "Bengaluru")
        ]))
    }
}
