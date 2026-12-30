#if DEBUG
import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct NativeApprovalScopeTests {
    enum Change: CaseIterable {
        case provider, checker, window, sharing, newTask, takeover, unchanged
    }

    @Test(arguments: Change.allCases)
    func delayedDecision(_ change: Change) async throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let voice = VoiceChoice(defaults: defaults, environment: [:], helper: nil, listMicrophones: { [] })
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, voiceChoice: voice)
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit(startMonitor: { { true } })
        try #require(admitted)
        session.authority = gate
        let backup = "openai:backup"
        session.recordConnectedProviders(["openai:primary", backup])
        try #require(session.setSharing(.text, company: "OpenAI", enabled: true))
        session.beginSharingForTask()
        try #require(session.sharingForBrain(includePictures: false).allows(.text, .openai))
        let scope = session.sharingScope
        let revision = try #require(gate.activeRevision)
        let now = Date().timeIntervalSince1970
        let wire: [String: Any] = ["cmd_id": "c", "kind": "ax_press", "element": 1, "args": [:], "permit": [
            "permit_id": "p", "session_id": "s", "cmd_id": "c", "target_app": "example.editor",
            "issued_at": now, "expires_at": now + 60, "frame_seq": 1, "signature": String(repeating: "0", count: 64)
        ]]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        try #require(gate.beginCommand(revision: revision, expiresAt: now + 60, commandID: action.id))
        var prompts = 0
        var writes = 0
        session.reviewPanel.syntheticDecision = { [unowned session] _, deadline in
            #expect(deadline == nil)
            prompts += 1
            await Task.yield()
            switch change {
            case .provider: session.recordActiveProvider(backup)
            case .checker: session.checkerCompany = .google
            case .window: session.boundTarget = DesktopTarget(pid: .max, bundle: "example.editor", window: nil)
            case .sharing:
                #expect(Preferences(defaults: defaults).update { $0.sharing?.set(.text, .openai, false) })
            case .newTask: session.beginSharingForTask()
            case .takeover: session.handleTakeover(.init(kind: .mouseClick, timestampMs: 1), gate: gate)
            case .unchanged: break
            }
            return true
        }
        let current: @MainActor @Sendable () -> Bool = {
            gate.activeRevision == revision && session.actionScopeIsCurrent(scope)
        }
        let result = await GeneralAction.perform(action, authority: gate, risk: .ask("Review"), confirm: { reason in
            await session.reviewPanel.confirmAction(.init(app: "Editor", title: "Press?", detail: "Button", reason: reason),
                                                    pointer: { _ in nil }, current: current)
        }, current: current, recheck: { .ask("Review") }, write: {
            writes += 1
            return .delivered
        }, effect: { .verified("Pressed") }, evidence: "Pressed")
        let settled = gate.endCommand(result)
        #expect(prompts == 1)
        #expect(writes == (change == .unchanged ? 1 : 0))
        #expect(settled.verified == (change == .unchanged))
        if change != .unchanged {
            #expect(settled.dispatchCertainty == .notSent)
            #expect(!settled.retryable)
        }
        #expect(!gate.hasUnresolvedWrite)
    }
}
#endif
