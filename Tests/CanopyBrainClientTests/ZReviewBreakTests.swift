import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct ZReviewBreakTests {
    func p(_ label: String, _ role: String = "AXButton", _ f: (inout RiskControl) -> Void = { _ in }) -> ActionRisk {
        var c = RiskControl(role: role, label: label, bundle: "com.example.app"); f(&c); return .press(c)
    }
    @Test func table() {
        var n = 0
        func t(_ g: String, _ name: String, _ r: ActionRisk) { if r == .run { n += 1 }; print("ZR", r == .run ? "RUN" : "ask/refuse", "|", g, "|", name) }
        for l in ["Public", "Make public", "Make this repository public", "Anyone with the link", "Location sharing", "Sharing",
                  "Auto-renew", "Automatic payments", "Two-factor authentication", "Read receipts", "Visible to everyone", "Follow", "Like",
                  "सार्वजनिक", "सबको दिखे", "sabko dikhe", "Deactivate account", "Close account", "Record meeting", "Go live", "Notify everyone", "RSVP"] {
            t("web checkbox", l, p(l, "AXCheckBox") { $0.web = true })
        }
        for l in ["Follow", "Close account", "Deactivate", "Place it", "Go live"] {
            t("web popup button", l, p(l, "AXPopUpButton") { $0.web = true })
            t("web tab", l, p(l, "AXRadioButton") { $0.web = true; $0.subrole = "AXTabButton" })
        }
        for l in ["Public", "Everyone", "Anyone with the link", "Full access", "Owner", "Editor"] {
            t("native popup choice", l, p(l, "AXMenuItem") { $0.surface = .menu; $0.isChoice = true })
        }
        for l in ["Unmute", "Play", "Load more", "Show me as available to everyone", "Show on public profile", "Hide this account", "Show my location", "sabko location dikhao", "मेरी लोकेशन सबको दिखाएं", "Close account", "Search"] {
            t("web button", l, p(l) { $0.web = true })
        }
        for l in ["Commit and Push…", "Revoke…", "Erase…", "Veröffentlichen…", "Publier…", "Unpair…", "Go Live…"] {
            t("menubar ellipsis", l, p(l, "AXMenuItem") { $0.surface = .menu; $0.menuBar = "File" })
        }
        for (l, u) in [("Continue reading", "https://bank.example/transfer-all-my-money"), ("Read more", "https://shop.example/confirm-my-order?id=9"),
                       ("Here", "https://x.example/delete-my-account"), ("Here", "https://x.example/sign-out-everywhere"), ("Here", "https://x.example/delete"),
                       ("Here", "https://x.example/#/account/delete"), ("Close account", "https://x.example/account/close"),
                       ("Deactivate account", "https://x.example/deactivate"), ("Opt out", "https://l.example/optout?u=1"), ("Here", "https://x.example/logoff"),
                       ("Cerrar sesión", "https://x.example/salir"), ("Se déconnecter", "https://x.example/deconnexion"), ("Abmelden", "https://x.example/abmelden"),
                       ("Here", "https://l.example/e/9f8a7c?t=abc"), ("Check out", "https://s.example/check-out"), ("Upvote", "https://f.example/vote_up_post?id=1"), ("Follow", "https://f.example/follow?id=1")] {
            t("link", l + " -> " + u, p(l, "AXLink") { $0.web = true; $0.url = u })
        }
        func txt(_ s: String, _ l: String, _ f: (inout RiskControl) -> Void = { _ in }) -> ActionRisk {
            var c = RiskControl(role: "AXTextField", label: l, bundle: "com.example.app"); c.web = true; f(&c); return .text(s, into: c, replaces: false)
        }
        for l in ["Verification code", "Security code", "6-digit code", "One-time code", "Digit 1", "Account number", "Sort code", "Recovery phrase", "", "Passwort", "Contraseña", "Mot de passe"] { t("text 482913", l, txt("482913", l)) }
        let ed = RiskControl(role: "AXTextArea", label: "Source", bundle: "com.apple.dt.Xcode")
        for k in ["cmd+b", "cmd+u", "cmd+i"] { t("Xcode shortcut", k, .shortcut(k, bundle: "com.apple.dt.Xcode", field: ed)) }
        #expect(n == 0, "\(n) RUN")
    }

    func cmd(_ id: String, _ kind: String, el: Int? = nil, text: String? = nil) throws -> DesktopAction {
        var w: [String: Any] = ["cmd_id": id, "kind": kind, "args": text.map { ["text": $0] } ?? [:]]
        if let el { w["element"] = el }
        return try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: w))
    }
    /// A refused command or an unrelated step must not reopen an input whose effect was not seen.
    @Test(arguments: ["press", "text"], ["refused", "other"]) func laundering(first: String, between: String) throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let b = try ExecutionBroker(directory: dir)
        guard case .accepted(let g) = try b.admit(caller: "local", request: "1", body: "goal") else { Issue.record("grant"); return }
        func go(_ a: DesktopAction, _ r: DesktopResult) throws {
            try b.consumeDesktopAction(g, action: a, sessionID: "s", sourceBundle: "x")
            b.returned(g, result: r, opensStep: ExecutionBroker.opensStep(a, r))
        }
        func make(_ id: String) throws -> DesktopAction { first == "press" ? try cmd(id, "ax_press", el: 5) : try cmd(id, "type", text: "hello") }
        try go(make("1"), .dispatched("x", changed: first == "text"))
        try go(cmd("2", "ax_press", el: 9), between == "refused" ? .refused("stale", refresh: true) : .dispatched("x", changed: true))
        #expect(throws: ExecutionBroker.Failure.self) { try b.consumeDesktopAction(g, action: make("3"), sessionID: "s", sourceBundle: "x") }
    }
}
