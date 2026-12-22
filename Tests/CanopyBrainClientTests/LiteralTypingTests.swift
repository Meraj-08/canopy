import Foundation
import Testing
@testable import CanopyBrainClient

/// A literal command may arrive without a Brain review flag. The Mac must
/// still decide from the destination. No AX calls, input events or monitors.
@MainActor
struct LiteralTypingTests {
    private enum Expected { case run, ask, refuse }

    private enum Peer: CaseIterable {
        case planner, external, paired, lesson, missing, denied

        @MainActor var general: Bool {
            DesktopActionExecutor.allowsGeneralActions(requested: self != .missing && self != .paired && self != .lesson,
                granted: self != .missing && self != .denied, paired: self == .paired,
                integration: self == .external ? .externalAgentUsesCanopy : .canopyUsesPlanner)
        }
    }

    private func check(_ field: RiskControl, _ expected: Expected) async throws {
        for mode in [BrainExecutionMode.drive, .background] {
            for peer in Peer.allCases {
                #expect(peer.general == (peer == .planner))
                for text in ["Canopy test", "password"] {
                    try await exercise(field, expected, mode: mode, peer: peer, text: text)
                }
            }
        }
    }

    private func exercise(_ field: RiskControl, _ expected: Expected, mode: BrainExecutionMode,
                          peer: Peer, text: String) async throws {
        let gate = LiveExecutionAuthority(mode: mode)
        let admitted = gate.admit(startMonitor: { { true } })
        try #require(admitted)
        let revision = try #require(gate.activeRevision)
        let now = Date().timeIntervalSince1970
        let wire: [String: Any] = ["cmd_id": "c", "kind": "type", "args": ["text": text], "permit": [
            "permit_id": "p", "session_id": "s", "cmd_id": "c", "target_app": field.bundle,
            "issued_at": now, "expires_at": now + 20, "frame_seq": 0, "signature": String(repeating: "0", count: 64)
        ]]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        let unreviewed = ActionRisk.route(action, bundle: field.bundle, general: peer.general)
        #expect(unreviewed == (peer == .planner ? .text : nil))
        try #require(ActionRisk.route(action, bundle: field.bundle, general: peer.general, reviewedEdit: true) == .text)
        let literal = try #require(action.args.text)
        #expect(action.args.review == nil)
        try #require(gate.beginCommand(revision: revision, expiresAt: now + 20))
        var questions = 0, writes = 0
        func risk() -> ActionRisk {
            GeneralAction.recheck(field, field) { .text(literal, into: $0, replaces: false) }
        }
        let result = await GeneralAction.perform(action, authority: gate, risk: risk(),
            confirm: { _ in questions += 1; return false }, current: { true }, recheck: risk,
            write: { writes += 1; return .delivered }, effect: { .verified("Fixture") }, evidence: "Fixture")
        let context = "\(peer) \(mode) \(field.bundle) [\(field.label)] \(text)"
        #expect(questions == (expected == .ask ? 1 : 0), "\(context)")
        #expect(writes == (expected == .run ? 1 : 0), "\(context)")
        #expect(gate.endCommand(result).ok == (expected == .run), "\(context)")
    }

    @Test func nativeDecisionWithoutBrainReview() async throws {
        for app in ["com.apple.MobileSMS", "com.apple.Notes", "com.apple.mail", "com.apple.AddressBook", "com.apple.reminders", "com.apple.iCal"] {
            try await check(RiskControl(role: "AXTextArea", label: "Body", bundle: app), .ask)
        }
        for label in ["Code", "Username", "Credential", ""] {
            try await check(RiskControl(role: "AXTextField", label: label, bundle: "com.example.app"), .ask)
        }
        for (subrole, label) in [("AXSecureTextField", "Draft"), ("", "Password"), ("", "OTP")] {
            let secure = AXTreeCrawler.isSecureField(role: "AXTextField", subrole: subrole, title: label, descriptionText: "")
            try #require(secure)
            try await check(RiskControl(role: "AXTextField", subrole: subrole, label: label,
                                        bundle: "com.apple.mail", secure: secure), .refuse)
        }
        try await check(RiskControl(role: "AXTextField", label: "Draft", bundle: "com.example.app"), .run)
        try await check(RiskControl(role: "AXTextArea", bundle: "com.apple.TextEdit"), .run)
    }

    @Test func developmentEditorsWithoutBrainReview() async throws {
        for app in ["com.microsoft.VSCode", "com.jetbrains.intellij", "com.apple.dt.Xcode"] {
            try await check(RiskControl(role: "AXTextArea", label: "Source", bundle: app), .ask)
        }
    }

    @Test func everyPeerUsesClassifiedRoutes() throws {
        let routes: [String: ActionRisk.Route] = [
            "ax_set": .text, "ax_press": .button, "click": .button, "press": .shortcut,
            "menu": .menu, "select": .choice, "drag": .slider, "move_window": .window,
            "reviewed_click": .reviewedGesture, "lesson_press": .visual, "focus": .navigation
        ]
        for peer in Peer.allCases {
            for kind in Array(routes.keys) + ["undo", "unknown", "pixel_click"] {
                let args = kind == "move_window" ? ["position": "undo"] : [:]
                let wire: [String: Any] = ["cmd_id": "c", "kind": kind, "args": args]
                let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
                var expected = routes[kind]
                if kind == "pixel_click" && peer.general { expected = .pixel }
                if kind == "ax_set" && !peer.general { expected = nil }
                #expect(ActionRisk.route(action, bundle: "com.apple.mail", general: peer.general) == expected)
                #expect(ActionRisk.route(action, bundle: "com.apple.SecurityAgent", general: peer.general) == nil)
            }
        }
    }

    @Test func focusAndSlidersCannotTrustNamesAlone() {
        var control = RiskControl(role: "AXButton", label: "Zoom", bundle: "com.example.app")
        #expect(ActionRisk.focus(control) != .run)
        control.role = "AXSlider"
        control.web = true
        #expect(ActionRisk.slider(control) != .run)
        control.web = false
        #expect(ActionRisk.slider(control) == .run)
        control.hints = ["Send"]
        #expect(ActionRisk.slider(control) != .run)
    }

    // Saved requests, direct commands and resumes carry no trusted source flag.
    // They arrive with the same command shape and a fresh permit.
    @Test func dangerousControlsNeverRunSilently() async throws {
        for peer in Peer.allCases {
            for mode in [BrainExecutionMode.drive, .background] {
                for kind in ["ax_press", "click", "pixel_click"] {
                    for label in ["Send", "Delete", "Password"] {
                        try await exercisePress(kind, label: label, mode: mode, peer: peer)
                    }
                }
            }
        }
    }

    private func exercisePress(_ kind: String, label: String, mode: BrainExecutionMode, peer: Peer) async throws {
        let field = RiskControl(role: label == "Password" ? "AXTextField" : "AXButton",
                                label: label, bundle: "com.apple.mail", secure: label == "Password")
        let now = Date().timeIntervalSince1970
        var wire: [String: Any] = ["cmd_id": "c", "kind": kind, "args": [String: String](), "permit": [
            "permit_id": "p", "session_id": "s", "cmd_id": "c", "target_app": field.bundle,
            "issued_at": now, "expires_at": now + 20, "frame_seq": 0, "signature": String(repeating: "0", count: 64)
        ]]
        if kind == "pixel_click" { wire["args"] = ["x": 30, "y": 20, "target": "Next"] as [String: Any] }
        else { wire["element"] = 1 }
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        let route = ActionRisk.route(action, bundle: field.bundle, general: peer.general)
        if kind == "pixel_click" && !peer.general {
            #expect(route == nil)
            return
        }
        try #require(route == (kind == "pixel_click" ? .pixel : .button))
        func risk() -> ActionRisk {
            route == .pixel ? .pixel(field, described: "Next") : .press(field, among: nil)
        }
        #expect(ActionRisk.focus(field) != .run)
        let gate = LiveExecutionAuthority(mode: mode)
        let admitted = gate.admit(startMonitor: { { true } })
        try #require(admitted)
        let revision = try #require(gate.activeRevision)
        try #require(gate.beginCommand(revision: revision, expiresAt: now + 20))
        var questions = 0, writes = 0
        let result = await GeneralAction.perform(action, authority: gate, risk: risk(),
            confirm: { _ in questions += 1; return false }, current: { true }, recheck: risk,
            write: { writes += 1; return .delivered }, effect: { .verified("Fixture") }, evidence: "Fixture")
        #expect(writes == 0)
        #expect(questions == (field.secure ? 0 : 1))
        #expect(gate.endCommand(result).dispatchCertainty == .notSent)
    }
}
