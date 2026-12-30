import Foundation
import Testing
@testable import CanopyBrainClient

#if DEBUG
@MainActor
@Suite(.serialized)
struct DraftDeclineLoopbackTests {
    private nonisolated static let python = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]
    private let app = "com.apple.TextEdit"

    @Test(.enabled(if: python != nil, "Requires the brain test environment"),
          arguments: ["typed", "voice", "legacy", "stale", "absent", "malformed", "wrongTask",
                      "ambiguous", "intervening", "duplicate"])
    func terminalReceipt(_ scenario: String) async throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let brain = tests.deletingLastPathComponent().appending(path: "brain")
        let scratch = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let token = BrainProcessManager.generateOwnerToken()
        let server = Process()
        let port = Pipe()
        server.standardOutput = port
        server.currentDirectoryURL = scratch
        server.environment = ["HOME": scratch.path, "CANOPY_OWNER_TOKEN": token,
                              "PYTHONPATH": "\(brain.path)/src:\(brain.path)/tests"]
        server.executableURL = URL(fileURLWithPath: try #require(Self.python))
        server.arguments = ["-Bs", tests.appending(path: "Fixtures/draft_decline_loopback.py").path, scenario]
        try server.run()
        defer { if server.isRunning { server.terminate() } }
        let line = String(decoding: port.fileHandleForReading.availableData, as: UTF8.self)
        let number = try #require(UInt16(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let url = try #require(URL(string: "ws://127.0.0.1:\(number)/v1/session"))
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit { { true } }
        try #require(admitted)
        let client = BrainConnection(url: url, ownerToken: token, authority: gate)
        try await client.connect(mode: .drive, driveConsent: true, reportTaskStarts: true, refreshVoice: true,
                                 generalActions: true, localOnly: true, integrationMode: .canopyUsesPlanner)
        try await exercise(client, gate, token, scenario)
        #expect(gate.lastWriteTimestamp == nil)
        await client.stopAndDisconnect(preservingTask: true)
        server.waitUntilExit()
        #expect(server.terminationStatus == 0)
    }

    private func exercise(_ client: BrainConnection, _ gate: LiveExecutionAuthority,
                          _ token: String, _ scenario: String) async throws {
        let revision = try #require(gate.activeRevision)
        let sid = try #require(await client.sessionID)
        let turn = UUID(), card = UUID(), scope = UUID(), opened = UUID()
        var accepted = 0
        await client.onDraftDecline { review in
            #expect(review.turn == turn && review.id == card && review.fresh.fieldRef == 7)
            accepted += 1
        }
        let events = await client.eventStream()
        func scan(_ ref: Int) -> DesktopObservation {
            let field = AXElementSnapshot(ref: ref, role: "AXTextArea", label: "Body",
                                          frame: [20, 20, 500, 300], focused: true, value: ref == 1 ? "existing" : nil)
            return DesktopObservation(bundleID: app, elements: [field], scopeID: ref == 1 ? opened : scope)
        }
        let initial = DesktopObservation(bundleID: "com.apple.Safari", elements: [])
        var binding = CaptureGrantBinding(captureGeneration: 1, windowID: 11, displayID: 1)
        var origin: DocumentBlankness.Origin?
        var permits = LocalPermitGuard()
        var actions = 0, terminals = 0
        let voice = scenario == "voice"
        func speak(_ sequence: UInt32) async throws {
            let samples = (0..<4800).map { Int16(14000 * sin(Double($0) * .pi / 40)) }
            let clip = samples.withUnsafeBytes { Data($0) } + Data(count: 960 * (sequence == 1 ? 14 : 26))
            try await client.sendAudioPCM16(clip, seq: sequence)
        }
        if voice {
            try await client.setLive(true, route: VoiceRoute(selection: UUID(), language: "en"))
        } else {
            try await client.sendAXElements([], activeApp: initial.bundleID, binding: binding, observation: initial)
            try await client.sendTextRequest("open TextEdit, create a new document, type amber")
        }
        for await event in events {
            switch event.lifecycleEvent {
            case .voiceReady:
                try await speak(1)
            case .voiceObservation(let id, _):
                if actions == 1 { binding = .init(captureGeneration: 3, windowID: 22, displayID: 1) }
                try await client.replyToVoiceQuery(id, observation: actions == 0 ? initial : scan(1), binding: binding)
            case .execute(let action):
                actions += 1
                try #require(actions <= 3)
                try #require(action.kind == ["open", "new_document", "type"][actions - 1])
                if actions > 1 {
                    let authorized = permits.authorize(action, ownerToken: token, sessionID: sid, bundleID: app,
                                                      now: Date().timeIntervalSince1970, binding: binding, authority: gate)
                    try #require(authorized)
                }
                let generation = binding.captureGeneration + 1
                if actions < 3 {
                    if actions == 2 {
                        let task = try #require(DraftReview.verifiedTask(action))
                        origin = .init(sessionID: sid, localTaskID: UUID(), revision: revision, creationID: action.id,
                                       scopeID: scope, windowID: 33, draftTaskID: scenario == "legacy" ? nil : task)
                    }
                    let observation = scan(actions)
                    binding = .init(captureGeneration: generation, windowID: actions == 1 ? 22 : 33, displayID: 1)
                    try await client.sendAXElements(observation.elements, activeApp: app, after: action.id,
                                                    binding: binding, observation: observation)
                    let evidence = actions == 1 ? "Frontmost application verified: com.apple.TextEdit (current Space=visible, minimized=no)"
                                               : "AX verified a new focused blank unsaved TextEdit document"
                    try await client.sendActionResult(id: action.id, result: .success(evidence))
                    continue
                }
                let source = try #require(origin)
                let draft = DeclinedDraft<Int>()
                let before = DocumentBlankness.Scan(origin: source, binding: UUID(), generation: generation - 1, fieldRef: 2)
                let after = DocumentBlankness.Scan(origin: source, binding: UUID(), generation: generation, fieldRef: 7)
                let permit = try #require(action.permit)
                let began = gate.beginCommand(revision: revision, expiresAt: permit.expiresAt, commandID: action.id)
                try #require(began)
                let decision = await GeneralAction.perform(action, authority: gate, risk: .run, confirm: { _ in
                    draft.decline(review: card, turn: turn, action: action, displayed: "amber", scan: before)
                    return false
                }, current: { true }, recheck: { .run }, write: {
                    Issue.record("Declined action reached the write boundary")
                    return .delivered
                }, effect: { .none }, evidence: "")
                let refusal = gate.endCommand(decision)
                try #require(refusal.isCleanUnsentResult)
                draft.settle(review: card, turn: turn, action: action, result: refusal, scan: before, window: 11, field: 22)
                var observation = scan(7)
                let matched = draft.compare(turn: turn, session: sid, command: action.id, window: 11, field: 22,
                                            matched: { observation.draftReview = $0 }) { _ in after }
                try #require(matched)
                binding = .init(captureGeneration: generation, windowID: 33, displayID: 1)
                try await client.sendAXElements(observation.elements, activeApp: app, after: action.id,
                                                binding: binding, observation: observation)
                try await client.sendActionResult(id: action.id, result: refusal, declinedDraft: action)
            case .taskUpdated(let status, _):
                if voice && actions == 1 && status == "completed" {
                    try await speak(2)
                    continue
                }
                try #require(status == "declined")
                terminals += 1
                if scenario == "duplicate" && terminals == 1 { continue }
                #expect(actions == 3)
                #expect(accepted == (["typed", "voice", "duplicate"].contains(scenario) ? 1 : 0))
                return
            case .error, .voiceUnavailable:
                Issue.record("Session failed before terminal decline")
                return
            default: break
            }
        }
        Issue.record("Connection closed before terminal decline")
    }
}
#endif
