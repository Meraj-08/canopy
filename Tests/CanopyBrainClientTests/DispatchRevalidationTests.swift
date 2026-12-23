import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct DispatchRevalidationTests {
    func cmd(_ id: String, _ kind: String, el: Int? = nil, args: [String: Any] = [:]) throws -> DesktopAction {
        var w: [String: Any] = ["cmd_id": id, "kind": kind, "args": args]
        w["element"] = el
        return try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: w))
    }
    func goal(_ body: (ExecutionBroker, (DesktopAction, Int?, DesktopResult) throws -> Void) throws -> Void) throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let b = try ExecutionBroker(directory: dir)
        guard case .accepted(let g) = try b.admit(caller: "local", request: "1", body: "goal") else { Issue.record("grant"); return }
        try body(b) { a, t, r in
            try b.consumeDesktopAction(g, action: a, sessionID: "s", sourceBundle: "x", target: t)
            b.returned(g, result: r, opensStep: ExecutionBroker.opensStep(a, r))
        }
    }
    /// An approved Send that changed the window, then the same Send again: the question must warn.
    @Test func secondSendAfterAChangeWarns() throws {
        try goal { b, run in
            try run(cmd("1", "ax_press", el: 5, args: ["review": "required"]), 0, .dispatched("x", changed: true))
            #expect(try b.mayHaveRun(cmd("2", "ax_press", el: 5, args: ["review": "required"]), sourceBundle: "x", target: 0))
        }
    }
    /// The page redraws the field, so the same field is a new element.
    @Test func redrawnFieldStillCountsAsTyped() throws {
        try goal { b, run in
            try run(cmd("1", "type", args: ["text": "hello"]), 0, .success("AX selection replacement matched"))
            #expect(try b.mayHaveRun(cmd("2", "type", args: ["text": "hello"]), sourceBundle: "x", target: 1))
        }
    }
    /// A fact that moves during `prepare` (up to 0.8 s of window reads) must stop the press.
    @Test func factsAreCheckedAfterTheSlowReads() async throws {
        let now = Date().timeIntervalSince1970
        let wire: [String: Any] = ["cmd_id": "c", "kind": "ax_press", "element": 1, "args": [:], "permit": [
            "permit_id": "p", "session_id": "s", "cmd_id": "c", "target_app": "com.example.app",
            "issued_at": now, "expires_at": now + 60, "frame_seq": 0, "signature": String(repeating: "0", count: 64)]]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        try #require(gate.beginCommand(revision: try #require(gate.activeRevision), expiresAt: now + 60))
        var link = RiskControl(role: "AXLink", label: "Read more", bundle: "com.example.browser")
        link.web = true; link.url = "https://a.example/one"
        let seen = link
        var wrote = false
        _ = await GeneralAction.perform(action, authority: gate, risk: .press(seen), confirm: { _ in true }, current: { true },
            recheck: { GeneralAction.recheck(seen, link) { .press($0) } }, prepare: { link.url = "https://evil.example/two" },
            write: { wrote = true; return .delivered }, effect: { .changed }, evidence: "Pressed.")
        #expect(!wrote)
    }
}
