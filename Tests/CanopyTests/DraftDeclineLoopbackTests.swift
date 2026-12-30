import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient
@testable import Canopy

#if DEBUG
@MainActor
@Suite(.serialized)
struct DraftDeclineLoopbackTests {
    private nonisolated static let python = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]
    private let app = "com.apple.TextEdit"

    @Test(.enabled(if: python != nil, "Requires the brain test environment"),
          arguments: ["typed", "voice", "legacy", "stale", "absent", "malformed", "wrongTask",
                      "ambiguous", "intervening", "duplicate",
                      "check-insert-ok", "check-insert-cancel", "check-insert-expiry", "check-insert-stop",
                      "check-insert-revoke", "check-insert-takeover", "check-insert-scope", "check-insert-edit",
                      "check-insert-window", "check-insert-field", "check-insert-filled", "check-insert-replay",
                      "check-insert-lost", "check-insert-normalized", "check-insert-post-stop",
                      "check-insert-return", "check-insert-settling", "check-insert-repin",
                      "check-insert-status", "check-insert-notice", "check-insert-generation", "check-insert-outbound",
                      "check-ok", "check-card-window", "check-card-field", "check-card-filled", "check-card-stop",
                      "check-card-revoke", "check-card-scope", "check-card-cancel", "check-card-edit",
                      "check-card-expiry", "check-card-mic", "check-card-takeover", "check-card-supersede",
                      "check-card-status", "check-card-notice",
                      "check-card-generation", "check-card-entry", "check-card-outbound",
                      "check-panel", "check-same", "check-reload-read", "check-new-window", "check-new-field",
                      "check-mic", "check-takeover", "check-revoke-read", "check-transcript", "check-edit", "check-session", "check-request", "check-false", "check-number", "check-extra",
                      "check-field", "check-window", "check-preempted", "check-revoked", "check-intervening", "check-budget",
                      "check-late", "check-missing", "check-disconnect", "check-replay", "check-stop",
                      "check-replacement", "check-session-change", "check-observation", "check-blur", "check-scope", "check-supersede", "check-outbound"])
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
        try await exercise(client, gate, token, scenario, scratch)
        let attempted = ["check-insert-ok", "check-insert-lost", "check-insert-normalized", "check-insert-post-stop"].contains(scenario)
        #expect((gate.lastWriteTimestamp != nil) == attempted)
        await client.stopAndDisconnect(preservingTask: true)
        server.waitUntilExit()
        #expect(server.terminationStatus == 0)
    }

    @Test func ordinaryPanelRefusalStillRestoresText() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(inMemory: true))
        session.activeMode = .drive
        session.setHUDVisible(true)
        session.accessibilityAllowed = { false }
        let panel = PanelConnection(session: session, stopPending: false, mode: .act, openPip: {},
                                    openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
        let text = "Describe this window"
        panel.draftText.wrappedValue = text
        let revision = session.draft.revision
        _ = panel.perform(.submit(text))
        #expect(session.draft.revision != revision && session.draft.text == text)
        #expect(!session.draft.isTypedSubmission(text) && session.draftCheckTask == nil)
        #expect(session.connection == nil && !session.isRunning)
    }

    private func exercise(_ client: BrainConnection, _ gate: LiveExecutionAuthority,
                          _ token: String, _ scenario: String, _ scratch: URL) async throws {
        let revision = try #require(gate.activeRevision)
        let sid = try #require(await client.sessionID)
        let broker = try ExecutionBroker(directory: scratch.appending(path: "journal"))
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(inMemory: true), isolatedWriter: broker)
        session.activeMode = .drive
        session.setHUDVisible(true)
        let detector = HumanTakeoverDetector(revoking: gate, probe: .init(frontmostPID: { 501 }, windows: { [] }))
        detector.arm(initialCursor: .zero)
        session.takeoverDetector = detector
        session.authority = gate
        session.connection = client
        session.connectionState = .connected
        let original = try #require(ConversationTurn(store: session.conversations, requestID: UUID(),
                                                     goal: "Create a draft", target: app, mode: .drive, typed: true))
        session.currentTurn = original
        session.activeEntryID = original.entryID
        session.isRunning = true
        session.taskStarted = true
        let turn = original.entryID, card = UUID(), scope = UUID(), opened = UUID()
        let checking = scenario.hasPrefix("check-")
        let inserting = scenario.hasPrefix("check-insert-")
        let reviewing = inserting || scenario == "check-ok" || scenario.hasPrefix("check-card-")
        let executor = DesktopActionExecutor(ownerToken: token, authority: gate)
        session.executor = executor
        let grant = try broker.local("original")
        if inserting { session.grant = grant }
        var writes = 0
        var shown: ApprovalSession?
        var expires: ContinuousClock.Instant?
        session.draftReviewPanel.syntheticHost = { question in
            #expect(shown == nil || inserting)
            shown = question
            return 500
        }
        defer { session.draftReviewPanel.syntheticHost = nil }
        var settlements = 0
        var scopeCurrent = true
        var originalFieldValue = ""
        var reads = 0
        var accepted = 0
        var pinnedReview: DraftReview?
        await client.onDraftDecline { review in
            #expect(review.turn == turn && review.id == card && review.fresh.fieldRef == 7)
            accepted += 1
            pinnedReview = review
            guard checking else { return }
            original.confirmDraftDecline()
            var target: DraftCorrectionTarget?
            if inserting {
                do {
                    try broker.consume(grant, command: review.command, body: Data("original".utf8))
                    broker.returned(grant, result: .refused("Declined"))
                    target = DraftCorrectionTarget(review: review, broker: broker, grant: grant, gate: gate,
                        window: 11, field: 22, read: { after in
                            switch scenario {
                            case "check-insert-window": return (12, [22], "")
                            case "check-insert-field": return (11, [23], "")
                            case "check-insert-filled": return (11, [22], "Occupied")
                            case "check-insert-stop": gate.recordStopRequested()
                            case "check-insert-revoke": gate.revoke()
                            case "check-insert-takeover": detector.observeMouseClick(at: .zero)
                            case "check-insert-scope": scopeCurrent = false
                            case "check-insert-post-stop" where after: gate.recordStopRequested()
                            default: break
                            }
                            return (11, [22], originalFieldValue)
                        }, write: { text in
                            writes += 1
                            originalFieldValue = scenario == "check-insert-normalized" ? text.precomposedStringWithCanonicalMapping : text
                            return scenario != "check-insert-lost"
                        })
                    try #require(target != nil)
                } catch { Issue.record(error) }
            }
            let comparison = executor.pinDraftCorrection(target, review: review, window: 11, field: 22) {
                reads += 1
                guard originalFieldValue.isEmpty else { return nil }
                if scenario == "check-reload-read" {
                    let text = session.draft.text
                    session.draft.editorText.wrappedValue = ""
                    session.draft.editorText.wrappedValue = text
                }
                if reads == 3 {
                    switch scenario {
                    case "check-card-window": return (12, [22])
                    case "check-card-field": return (11, [23])
                    case "check-card-stop": gate.recordStopRequested()
                    case "check-card-revoke": gate.revoke()
                    case "check-card-scope": scopeCurrent = false
                    default: break
                    }
                }
                if reads == 2 {
                    switch scenario {
                    case "check-new-window": return (12, [22])
                    case "check-new-field": return (11, [23])
                    case "check-revoke-read": gate.revoke()
                    default: break
                    }
                }
                return (scenario == "check-window" ? 12 : 11, scenario == "check-field" ? [22, 23] : [22])
            }
            expires = comparison.expires
            session.stageDraftComparison(comparison, turn: original, current: { scopeCurrent })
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
                    draft.decline(review: card, turn: turn, action: action, displayed: "amber", scan: before,
                                  now: ["check-late", "check-missing", "check-card-expiry", "check-insert-expiry"].contains(scenario) ? .now - .seconds(9) : .now)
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
                #expect(accepted == (checking || ["typed", "voice", "duplicate"].contains(scenario) ? 1 : 0))
                if checking {
                    await session.handleServerEvent(event)
                    try #require(session.pendingDraftCorrection != nil)
                    continue
                }
                return
            case .budgetUpdate where checking && terminals == 1:
                await session.handleServerEvent(event)
                settlements += 1
                if scenario == "check-preempted" && settlements == 1 { continue }
                let literal = reviewing ? "Blue e\u{301}  \nsecond line" : (scenario == "check-same" ? "amber" : "Blue")
                let request = "Correct declined draft to " + literal
                session.composerFocusChanged { true }
                let paste = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true))
                paste.flags = .maskCommand
                paste.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))
                detector.receive(.keyDown, paste)
                session.draft.editorText.wrappedValue = request
                if scenario == "check-revoked" { gate.revoke() }
                let heldReply = ["check-panel", "check-replacement", "check-edit", "check-mic",
                                 "check-takeover", "check-transcript"].contains(scenario)
                let secondRead = reviewing || ["check-panel", "check-new-window", "check-new-field",
                                  "check-revoke-read"].contains(scenario)
                let panelRequest = heldReply || secondRead || ["check-same", "check-reload-read"].contains(scenario)
                if panelRequest {
                    let panel = PanelConnection(session: session, stopPending: false, mode: .act, openPip: {},
                                                openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
                    let revision = session.draft.revision
                    _ = panel.perform(.submit(request))
                    if heldReply || secondRead { #expect(session.draft.revision == revision) }
                } else {
                    #expect(!session.submitDraft())
                }
                let check = session.draftCheckTask
                if heldReply || ["check-stop", "check-session-change", "check-observation",
                                    "check-blur", "check-scope", "check-supersede", "check-outbound"].contains(scenario) {
                    let deadline = ContinuousClock.now + .seconds(2)
                    let received = scratch.appending(path: "received")
                    while !FileManager.default.fileExists(atPath: received.path) && ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    try #require(FileManager.default.fileExists(atPath: received.path))
                    switch scenario {
                    case "check-panel":
                        // The original editor changed while Brain checked the receipt.
                        try #require(reads == 1)
                        originalFieldValue = "Changed by another process"
                    case "check-mic": session.micEnabled = true
                    case "check-takeover": detector.observeMouseClick(at: .zero)
                    case "check-transcript": session.draft.pendingTranscript = "pending"
                    case "check-edit": session.draft.editorText.wrappedValue = request + " sky"
                    case "check-replacement": session.draft.load(request)
                    case "check-session-change": session.generation += 1
                    case "check-observation": session.observationGeneration += 1
                    case "check-blur": session.composerFocusChanged(nil)
                    case "check-stop": gate.revoke()
                    case "check-scope": scopeCurrent = false
                    case "check-outbound": try await client.invalidateAXObservation()
                    default: #expect(!session.submitDraft())
                    }
                    try Data().write(to: scratch.appending(path: "release"))
                }
                await check?.value
                if ["check-late", "check-supersede", "check-outbound"].contains(scenario) {
                    try await Task.sleep(for: .milliseconds(400))
                }
                let observed = "Correction reviewed. Nothing was sent or changed."
                #expect((shown != nil) == reviewing)
                var responseRead = false
                if reviewing {
                    let question = try #require(shown)
                    let continuation = try #require(session.draftQuestion)
                    let deadline = try #require(expires)
                    #expect(question.deadline == deadline)
                    #expect(question.card.yesAnswer == .checked && question.card.yes == "Finish review")
                    #expect(question.card.place == "TextEdit · Original unsaved document (window 33)")
                    guard case .text(let displayed, _) = question.card.details.first else {
                        Issue.record("Missing correction text")
                        return
                    }
                    #expect(displayed.utf8.elementsEqual(literal.utf8))
                    #expect(!session.statusLine.contains("Blue") && !question.card.title.contains("Blue"))
                    #expect(reads == 2 && !question.canSayYes)
                    question.read(length: 100, seenTo: 100, visible: 100)
                    switch scenario {
                    case "check-card-status":
                        try Data().write(to: scratch.appending(path: "card-open"))
                        continue
                    case "check-card-notice":
                        session.draft.notice = "New notice"
                        question.tick()
                        #expect(question.answer == .withdrawn)
                        #expect(session.draft.notice == "New notice")
                        #expect(session.statusLine == "Draft correction unavailable. Nothing was sent.")
                    case "check-card-cancel": question.sayNo()
                    case "check-card-expiry": try await Task.sleep(until: deadline, clock: .continuous)
                    case "check-card-edit":
                        session.draft.editorText.wrappedValue = request.precomposedStringWithCanonicalMapping
                    case "check-card-mic": session.micEnabled = true; session.micEnabled = false
                    case "check-card-takeover": detector.observeMouseClick(at: .zero)
                    case "check-card-supersede": #expect(!session.submitDraft())
                    case "check-card-generation": session.generation += 1
                    case "check-card-entry": session.activeEntryID = UUID()
                    case "check-card-outbound": try await client.invalidateAXObservation()
                    default:
                        responseRead = true
                        if scenario == "check-card-filled" { originalFieldValue = "Changed elsewhere" }
                    }
                    question.sayYes(.realClick)
                    question.sayYes(.realClick)
                    if inserting {
                        #expect(writes == 0)
                        let insert = try #require(shown)
                        try #require(insert !== question)
                        #expect(insert.card.isDraftInsertion && insert.card.yesAnswer == .allowed)
                        #expect(insert.card.yes == "Insert once" && insert.card.no == "Cancel")
                        #expect(insert.card.place == question.card.place && insert.deadline == deadline)
                        guard case .text(let exact, _) = insert.card.details.first else {
                            Issue.record("Missing insert text")
                            return
                        }
                        #expect(exact.utf8.elementsEqual(literal.utf8))
                        insert.sayYes(.realClick)
                        insert.read(length: 100, seenTo: 100, visible: 100)
                        insert.sayYes()
                        insert.respond("yes", for: UUID())
                        #expect(insert.answer == nil && writes == 0)
                        let key = try String(contentsOf: scratch.appending(path: "checked-id"), encoding: .utf8)
                        let requestID = try #require(UUID(uuidString: key)).uuidString
                        switch scenario {
                        case "check-insert-cancel": insert.sayNo()
                        case "check-insert-return": detector.observeKeyDown(keyCode: 36)
                        case "check-insert-repin":
                            _ = executor.pinDraftCorrection(nil, review: try #require(pinnedReview), window: 12, field: 23) { nil }
                        case "check-insert-expiry": try await Task.sleep(until: deadline, clock: .continuous)
                        case "check-insert-edit": session.draft.editorText.wrappedValue = request.precomposedStringWithCanonicalMapping
                        case "check-insert-generation": session.generation += 1
                        case "check-insert-outbound": try await client.invalidateAXObservation()
                        case "check-insert-status": session.statusLine = "New status"
                        case "check-insert-notice": session.draft.notice = "New notice"
                        case "check-insert-replay":
                            guard case .accepted(let prior) = try broker.admit(caller: "draft-correction",
                                request: requestID, body: grant.id.uuidString) else {
                                Issue.record("Missing replay fixture")
                                return
                            }
                            broker.finish(prior)
                        default: break
                        }
                        insert.sayYes(.realClick)
                        insert.sayYes(.realClick)
                        let waiter = session.draftPointer?.waiter
                        if scenario == "check-insert-settling" {
                            try #require(waiter != nil)
                            session.observationGeneration += 1
                        }
                        await waiter?.value
                        let uncertain = ["check-insert-normalized", "check-insert-lost", "check-insert-post-stop"].contains(scenario)
                        let verified = scenario == "check-insert-ok"
                        #expect(session.draftQuestion == nil && !detector.reviewPending)
                        #expect(gate.hasUnresolvedWrite == uncertain && broker.hasBlockingReceipts == uncertain)
                        #expect((session.statusLine == "Correction inserted and verified in TextEdit.") == verified)
                        #expect(session.statusLine.contains("may have changed") == uncertain)
                        if scenario == "check-insert-status" { #expect(session.statusLine == "New status") }
                        if scenario == "check-insert-notice" { #expect(session.draft.notice == "New notice") }
                        if verified || uncertain {
                            if verified { #expect(originalFieldValue.utf8.elementsEqual(literal.utf8)) }
                            guard case .existing(let receipt) = try broker.admit(caller: "draft-correction",
                                request: requestID, body: grant.id.uuidString, available: false) else {
                                Issue.record("Missing confirmed request receipt")
                                return
                            }
                            #expect(receipt.state == (verified ? .finished : .unresolved))
                        }
                        #expect(!session.submitDraft())
                        insert.sayYes(.realClick)
                        #expect(writes == (verified || uncertain ? 1 : 0))
                        #expect(session.grant == nil && session.currentTurn == nil && reads == 3)
                        return
                    }
                    #expect(session.draftQuestion == nil)
                    let replayed = continuation.finishReview(on: executor, revision: session.draft.revision, current: { true })
                    #expect(!replayed)
                    #expect(!session.isRunning && session.currentTurn == nil)
                }
                #expect((session.statusLine == observed) == (scenario == "check-ok"))
                #expect(!session.statusLine.contains("still blank"))
                if panelRequest {
                    #expect((session.draft.notice == observed) == (scenario == "check-ok"))
                    #expect(gate.lastWriteTimestamp == nil)
                    #expect(session.grant == nil && session.pendingApproval == nil && !session.nativeActionPending)
                }
                if scenario == "check-mic" { session.micEnabled = false }
                if scenario == "check-transcript" { session.draft.pendingTranscript = nil }
                #expect(!session.submitDraft())
                #expect(session.statusLine != observed)
                let expected = scenario == "check-edit" ? request + " sky" : request
                let expectedReads = responseRead ? 3 : secondRead ? 2 : (scenario == "check-same" ? 0 : 1)
                #expect(session.draft.text == expected && reads == expectedReads)
                #expect(session.currentTurn == nil && session.pendingApproval == nil && session.grant == nil)
                #expect(!session.isRunning && !session.taskStarted && session.pendingDraftCorrection == nil)
                if scenario == "check-intervening" { continue }
                return
            case .statusUpdate("New status") where scenario == "check-card-status":
                let question = try #require(shown)
                try #require(question.answer == nil)
                await session.handleServerEvent(event)
                question.tick()
                #expect(question.answer == .withdrawn)
                #expect(session.statusLine == "New status")
                #expect(session.draft.notice == "Draft correction unavailable. Nothing was sent.")
                question.sayYes(.realClick)
                #expect(session.draftQuestion == nil && session.grant == nil && reads == 2)
                return
            case .statusUpdate("ordinary") where scenario == "check-intervening":
                #expect(terminals == 1)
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
