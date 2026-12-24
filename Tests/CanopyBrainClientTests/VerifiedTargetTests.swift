import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Verified visual and lesson targeting")
struct VerifiedTargetTests {
    private func decode(_ json: String) throws -> DesktopAction {
        try JSONDecoder().decode(DesktopAction.self, from: Data(json.utf8))
    }

    @Test func downsampledRetinaWindowRequiresExactButton() throws {
        let display = DisplayGeometry(id: 3, widthPt: 1920, heightPt: 1080, scale: 2, originX: -1920)
        let window = WindowCaptureScope(pid: 18, bundle: "test", windowID: 9,
                                        bounds: CGRect(x: -1600, y: 40, width: 1200, height: 800), display: display)
        let size = CGSize(width: 1440, height: 960)
        let point = try #require(window.axPoint(fromImagePixel: CGPoint(x: 120, y: 60), imageSizePx: size))
        #expect(point == CGPoint(x: -1500, y: 90))
        #expect(window.axPoint(fromImagePixel: CGPoint(x: 1440, y: 100), imageSizePx: size) == nil)
        let button = AXElementSnapshot(ref: 7, role: "AXButton", label: "Show Sidebar", frame: [-1520,80,100,20])
        let json = #"{"cmd_id":"1","kind":"visual_click","args":{"x":120,"y":60,"target":"Show Sidebar","expect":"Hide Sidebar"}}"#
        let action = try decode(json)
        #expect(VerifiedTarget.visual(action, at: point, elements: [button]) == button)
        #expect(VerifiedTarget.visual(action, at: .zero, elements: [button]) == nil)
        #expect(VerifiedTarget.visual(action, at: point, elements: [button, button]) == nil)
        let similar = AXElementSnapshot(ref: 8, role: "AXButton", label: "Shоw Sidebar", frame: button.frame)
        #expect(VerifiedTarget.visual(action, at: point, elements: [button, similar]) == nil)
        let bad = try decode(json.replacingOccurrences(of: "Hide Sidebar", with: "Hide Toolbar"))
        #expect(VerifiedTarget.visual(bad, at: point, elements: [button]) == nil)
        #expect(action.signedContent(signature: "s") != bad.signedContent(signature: "s"))
    }

    @Test func approvalBindsStepAndNonce() throws {
        let nonce = String(repeating: "a", count: 32)
        let json = #"{"cmd_id":"review-\#(nonce)","kind":"lesson_press","element":4,"args":{"target":"Remove Background","expect":"Background Removed","value":"\#(nonce)"}}"#
        let action = try decode(json)
        func matches(_ action: DesktopAction) -> Bool {
            VerifiedTarget.matches(action, ref: 4, target: "Remove Background", expect: "Background Removed", nonce: nonce)
        }
        #expect(matches(action))
        for (old, new) in [("review-", "other-"), ("Background Removed", "Layer Mask"),
                           ("Remove Background", "Properties"), ("element\":4", "element\":5"),
                           ("value\":", "x\":1,\"value\":")] {
            let changed = try decode(json.replacingOccurrences(of: old, with: new))
            #expect(!matches(changed))
        }
        #expect(!VerifiedTarget.lesson(target: "Properties", expect: "Quick Actions", nonce: nonce.uppercased()))
        #expect(VerifiedTarget.statusPath(["AXStaticText", "AXStatusBar", "AXWindow"]))
        #expect(!VerifiedTarget.statusPath(["AXStaticText", "AXWindow"]))
        #expect(!VerifiedTarget.statusPath(["AXStaticText", "AXStatusItem", "AXWebArea", "AXWindow"]))
    }

    @Test func nativeLessonReviewRequiresAnExactInverseAndNativeChrome() throws {
        let nonce = String(repeating: "b", count: 32)
        let json = #"{"cmd_id":"review-\#(nonce)","kind":"lesson_press","element":7,"args":{"target":"Show Sidebar","expect":"Hide Sidebar","value":"\#(nonce)"}}"#
        let action = try decode(json)
        func allowed(_ workflow: LessonWorkflow, _ bundle: String, _ effect: String = "Hide Sidebar") -> Bool {
            VerifiedTarget.matches(action, ref: 7, target: "Show Sidebar", expect: effect, nonce: nonce,
                                   workflow: workflow, bundle: bundle)
        }
        #expect(allowed(.showSidebar, "com.apple.Safari"))
        #expect(!allowed(.showSidebar, "com.apple.Safari", "Hide Toolbar"))
        #expect(!allowed(.showSidebar, "com.apple.TextEdit"))
        #expect(!allowed(.showWorkspace, "com.apple.Safari"))
        #expect(!allowed(.hideSidebar, "com.apple.Safari"))
        #expect(VerifiedTarget.nativeLessonAncestry(["AXButton", "AXGroup", "AXToolbar", "AXWindow"]))
        #expect(!VerifiedTarget.nativeLessonAncestry(["AXButton", "AXToolbar", "AXWebArea", "AXWindow"]))
        #expect(!VerifiedTarget.nativeLessonAncestry(["AXButton", "AXToolbar", "AXScrollArea", "AXWindow"]))
        #expect(!VerifiedTarget.nativeLessonAncestry(["AXButton", "AXGroup", "AXWindow"]))
    }

    @Test func valueOnlyStatusRemainsCurrentUntilValuePathOrFrameChanges() {
        let marker = AXElementSnapshot(ref: 9, role: "AXStaticText", label: "Background Removed",
                                       frame: [10, 20, 130, 14], enabled: false)
        let path = ["AXStaticText", "AXGroup", "AXStatusBar", "AXWindow"]
        let frame = CGRect(x: 10, y: 20, width: 130, height: 14)
        #expect(VerifiedTarget.status(marker, value: marker.label, roles: path, frame: frame))
        #expect(!VerifiedTarget.status(marker, value: "Layer Mask", roles: path, frame: frame))
        #expect(!VerifiedTarget.status(marker, value: marker.label, roles: path, frame: frame.offsetBy(dx: 1, dy: 0)))
        #expect(!VerifiedTarget.status(marker, value: marker.label, roles: ["AXStaticText", "AXGroup", "AXWindow"], frame: frame))
    }

    @Test func statusReferenceSurvivesOnlyAnUnchangedContextAndHandle() {
        // Opaque fixture handles only. No accessibility requests.
        let original = AXUIElementCreateApplication(100_001)
        let other = AXUIElementCreateApplication(100_002)
        let marker = AXElementSnapshot(ref: 9, role: "AXStaticText", label: "Background Removed",
                                       frame: [10, 20, 130, 14], enabled: false)
        func previous(_ handle: AXUIElement, sameContext: Bool = true, label: String = "Background Removed") -> Int? {
            VerifiedTarget.previousReference(for: handle, role: marker.role, label: label,
                sameContext: sameContext, handles: [9: original], snapshots: [9: marker])
        }
        #expect(previous(original) == 9)
        #expect(previous(other) == nil)
        #expect(previous(original, sameContext: false) == nil)
        #expect(previous(original, label: "Changed") == nil)
    }

    @Test func documentIdentityAndRevocation() {
        let scope = WindowCaptureScope(pid: 12, bundle: VerifiedTarget.photoshop, windowID: 7,
                                       bounds: CGRect(x: 20, y: 20, width: 800, height: 600))
        let id = VerifiedTarget.documentID("file:///a.psd", scope: scope)
        #expect(id != nil)
        #expect(id == VerifiedTarget.documentID("file:///a.psd", scope: scope))
        #expect(id != VerifiedTarget.documentID("file:///b.psd", scope: scope))
        #expect(VerifiedTarget.documentID("", scope: scope) == nil)
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit(startMonitor: { { true } })
        #expect(admitted)
        gate.revoke()
        #expect(!gate.commitWrite())
    }
}
