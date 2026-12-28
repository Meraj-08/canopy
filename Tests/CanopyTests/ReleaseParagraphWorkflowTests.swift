import AppKit
import CryptoKit
import CanopySpeech
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct ReleaseParagraphWorkflowTests {
    @Test func offlineParagraphWorkflow() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let python = env["CANOPY_RELEASE_PYTHON"], let root = env["CANOPY_RELEASE_ROOT"] else { return }
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-B", root + "/benchmarks/release_workflows/paragraph.py"]
        process.environment = env.filter { ["HOME", "CFFIXED_USER_HOME", "TMPDIR", "PATH", "TZ"].contains($0.key) }
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }

        var fixture: ParagraphFixture?
        while true {
            // Brain waits for our reply after every line.
            let bytes = output.fileHandleForReading.availableData
            if bytes.isEmpty { break }
            var line = bytes
            while line.last != 10 {
                let next = output.fileHandleForReading.availableData
                guard !next.isEmpty, line.count + next.count <= 1_000_000 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                line.append(next)
            }
            let packet = try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
            let response: [String: Any]
            switch packet["type"] as? String {
            case "case":
                fixture?.close()
                let next = try ParagraphFixture(packet: try #require(packet["case"] as? [String: Any]))
                fixture = next
                response = try await next.prepare()
            case "action.execute":
                let payload = try JSONSerialization.data(withJSONObject: try #require(packet["data"]))
                let action = try JSONDecoder().decode(DesktopAction.self, from: payload)
                response = try await #require(fixture).execute(action, sessionID: try #require(packet["session"] as? String))
            case "finish":
                response = try #require(fixture).score()
            case "row":
                let row = try JSONSerialization.data(withJSONObject: try #require(packet["row"]), options: [.sortedKeys])
                print("RELEASE_WORKFLOW " + String(decoding: row, as: UTF8.self))
                response = [:]
            default:
                throw CocoaError(.fileReadCorruptFile)
            }
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: response) + Data([10]))
        }
        fixture?.close()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
}

@MainActor
private final class ParagraphFixture {
    private let spec: [String: Any]
    private let id: String
    private let variant: String?
    private let text: String
    private let home: URL
    private let defaults: UserDefaults
    private let session: LiveSessionController
    private let focus: Focus
    private let initialAuthority = LiveExecutionAuthority(mode: .drive)
    private var permits = LocalPermitGuard()
    private var move: ParagraphHandoff?
    private var chosen: ParagraphDocuments.Stamp?
    private var contents: [AXUIElement: String] = [:]
    private var writes: [AXUIElement] = []
    private var approvals = 0
    private var verified = 0
    private var styledEditors: [AXUIElement: NSAttributedString] = [:]
    private var sourceBefore: NSAttributedString?
    private var sourceRTF: Data?
    private var destinationBefore: NSAttributedString?
    private var approvalReason: String?
    private var preApprovalText = ""
    private var formattingPreserved: Bool?
    private let fontEvidence = NSAttributedString.Key("AXFont")
    private var steps: [[String: Any]] = []
    private var checks = true
    private var selection = NSRange(location: 0, length: 0)
    private let caret = NSRange(location: 0, length: 0)
    private let origin = AXUIElementCreateApplication(120001)
    private let draft = AXUIElementCreateApplication(120002)
    private let final = AXUIElementCreateApplication(120003)
    private let extra = AXUIElementCreateApplication(120004)

    @MainActor
    private final class Focus {
        private enum Node: Hashable {
            case window(AXUIElement), scroll(AXUIElement), editor(AXUIElement)
        }

        var target: DesktopTarget?
        var documents: [AXUIElement: ParagraphDocuments.Stamp] = [:]

        func observe() -> ParagraphDocuments? {
            guard let scanned: [Node: ParagraphDocuments.Stamp] = ParagraphDocuments.scan(windows: documents.keys.map(Node.window),
                subrole: { _ in "AXStandardWindow" }, minimized: { _ in false },
                children: { node in
                    switch node {
                    case .window(let window): return [.scroll(window)]
                    case .scroll(let window): return [.editor(window)]
                    case .editor: return nil
                    }
                }, role: { node in
                    switch node {
                    case .window: return "AXWindow"
                    case .scroll: return "AXScrollArea"
                    case .editor: return "AXTextArea"
                    }
                }, stamp: { window, _, _ in
                    guard case .window(let handle) = window else { return nil }
                    return documents[handle]
                }) else { return nil }
            let stamps = scanned.values.map { ($0.identity.window, $0) }
            return .init(inventory: .init(values: Dictionary(uniqueKeysWithValues: stamps)))
        }
    }

    init(packet: [String: Any]) throws {
        spec = packet
        id = try #require(packet["id"] as? String)
        variant = packet["variant"] as? String
        text = try #require(packet["paragraph"] as? String)
        let domain = "canopy.release." + UUID().uuidString
        defaults = try #require(UserDefaults(suiteName: domain))
        home = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        let focus = Focus()
        self.focus = focus
        session = LiveSessionController(defaults: defaults, foreground: { [focus] in focus.target },
            conversations: ConversationStore(inMemory: true),
            voiceChoice: VoiceChoice(defaults: defaults, environment: [:], helper: nil, listMicrophones: { [] }),
            isolatedWriter: try ExecutionBroker(directory: home))
        session.activeMode = .drive
        session.setHUDVisible(true)
        try #require(session.preferences.update {
            $0.driveConsent = true
            $0.confirmations = true
            $0.localOnly = true
        })
        session.observeDocuments = { [focus] in focus.observe() }
        session.paragraphCaret = { _ in NSRange(location: 0, length: 0) }
        contents = [draft: "", final: "", extra: ""]
    }

    func close() {
        session.emergencyStop()
        defaults.removePersistentDomain(forName: home.lastPathComponent)
        try? FileManager.default.removeItem(at: home)
    }

    private func stamp(_ window: AXUIElement, title: String, value: String = "") -> ParagraphDocuments.Stamp {
        .init(identity: .init(pid: 120002, window: window, title: title, document: ""),
              editor: window, minimized: false, digest: SHA256.hash(data: Data(value.utf8)))
    }

    private func documentFocus(_ stamp: ParagraphDocuments.Stamp) {
        focus.target = DesktopTarget(pid: stamp.identity.pid, bundle: "com.apple.TextEdit", window: stamp.editor)
    }

    private func check(_ step: String, _ condition: Bool, detail: String = "") {
        checks = checks && condition
        steps.append(["step": step, "verdict": condition ? "pass" : "fail", "detail": detail])
    }

    private func response(initial: String? = nil, request: String? = nil) -> [String: Any] {
        var row: [String: Any] = ["passed": checks, "steps": steps]
        row["initial"] = initial
        row["request"] = request
        steps.removeAll()
        return row
    }

    func prepare() async throws -> [String: Any] {
        let goal = try #require(spec["request"] as? String)
        let correction = try #require(spec["correction"] as? String)
        let source = try #require(DesktopTarget(pid: 120001, bundle: "com.apple.Notes", window: origin))
        let old = stamp(draft, title: "Release Draft")
        if id == "bold-kept" || id == "destination-typing-style" {
            let sourceValue = NSMutableAttributedString(attributedString: styled("Source marker.\n\n" + text, font: "Helvetica"))
            let phrase = (sourceValue.string as NSString).range(of: "north pier")
            sourceValue.addAttributes(styled("x", font: "Helvetica-Bold").attributes(at: 0, effectiveRange: nil),
                                      range: phrase)
            sourceBefore = NSAttributedString(attributedString: sourceValue)
            sourceRTF = rtf(sourceValue)
            styledEditors[origin] = sourceValue
            let destination = styled(id == "destination-typing-style" ? "Existing heading" : "",
                                     font: "Helvetica-Bold")
            destinationBefore = destination
            styledEditors[final] = destination
            contents[final] = destination.string
        }
        let right = stamp(final, title: "Release Final", value: contents[final] ?? "")
        let third = stamp(extra, title: "Release Extra")
        focus.target = source
        focus.documents = [draft: old, final: right]
        let point = VoicePointer(point: CGPoint(x: 12, y: 18), display: 1, window: 8, pid: source.pid)
        var captured = false
        session.captureParagraph = { [weak self, text] target, cue, selected in
            guard target == source, cue?.point == point.point, !selected else { return nil }
            captured = true
            let buffer = self.flatMap { $0.styledEditors[$0.origin]?.string }
            let capturedText = buffer?.components(separatedBy: "\n\n").last ?? text
            return ParagraphSource(target: source, name: "Release Source", text: capturedText, isCurrent: { true })
        }
        var take = VoiceTake(id: UUID(), baseline: point, at: 0)
        take.sample(point, at: 0.08)
        take.revise(goal, origin: 0, segments: [.init(text: goal, start: 0.02, end: 0.10)])
        session.draft.reviewShortcut(goal, take: take)
        check("Resolve timed paragraph request", session.draft.spokenRequest?.route == .paragraphSource)
        if id == "stop-at-point" {
            session.emergencyStop()
            check("Stop discards the point and prevents a write", session.pendingSpokenPoints == nil &&
                  session.draft.voiceHint == nil && session.paragraph == nil && session.grant == nil)
            return response()
        }
        let submitted = session.submitDraft()
        session.generation += 1 // Keep the queued helper startup offline.
        check("Capture requested paragraph in synthetic editor", submitted && captured && session.paragraph != nil,
              detail: session.statusLine)
        guard let first = session.paragraph else { return response() }
        let initial = first.wireRequest
        check("Anonymous selection reference and fixed creation sequence",
              first.remaining == ["open", "new_document", "type"] && !initial.contains(text))
        if id == "stop-at-plan" {
            session.emergencyStop()
            check("Stop retires the planned selection", !first.transfer.ready && session.grant == nil)
            return response(request: initial)
        }
        if id == "normal" {
            // Exercise the initial route up to its app boundary. Independently
            // exercise TYPE with the pre-existing synthetic editor.
            chosen = old
            move = first
            first.plan(new: false)
            documentFocus(old)
            return response(initial: initial, request: first.wireRequest)
        }

        first.destination = old
        first.resumeCaret = caret
        documentFocus(old)
        try #require(initialAuthority.admit { { true } })
        session.authority = initialAuthority
        session.connection = BrainConnection(authority: initialAuthority)
        session.taskStarted = true
        let executor = DesktopActionExecutor(ownerToken: "token", authority: initialAuthority)
        executor.generalActions = true
        session.executor = executor
        session.pendingApproval = "Review Release Draft"
        let detector = HumanTakeoverDetector(revoking: initialAuthority,
            probe: TouchProbe(frontmostPID: { 120002 }, windows: {
                (0..<3).map { index in
                    [kCGWindowOwnerPID as String: 120002, kCGWindowLayer as String: 0,
                     kCGWindowBounds as String: CGRect(x: index * 100, y: 0, width: 100,
                                                      height: 100).dictionaryRepresentation]
                }
            })) { _ in }
        detector.arm()
        detector.watch(.app(120002))
        session.takeoverDetector = detector
        let now = ContinuousClock.now
        session.requestedVoice = VoiceRoute(selection: UUID(), language: try #require(spec["language"] as? String))
        session.localVoicePause.startRecording()
        session.isLiveStreaming = true
        session.micEnabled = true
        session.lastAudio = now
        for seq in UInt32(1)...3 {
            session.observeVoiceLevel(0.18, samples: 960, seq: seq, now: now + .milliseconds(Int(seq) * 40)) { _ in }
        }
        await session.handleServerEvent(.taskPaused(resumeID: nil, uncertain: false))
        check("Voice interruption retires original write and approval",
              !first.transfer.ready && !initialAuthority.commitWrite() && session.pendingApproval == nil &&
              session.correctionPhase == .parked && session.heldParagraph != nil, detail: session.statusLine)

        if id == "stop-while-paused", variant == "parked" {
            await speech("Stop", sequence: 3)
            check("Stop clears paused handoff", session.heldParagraph == nil && session.grant == nil &&
                  session.correctionPhase == .idle)
            return response()
        }
        if id == "expiry-and-stale-reference" {
            let oldTicket = first.transfer.ticket
            check("Hold is limited to 45 seconds",
                  session.heldParagraph.map { $0.transfer.deadline <= now + .milliseconds(45121) } == true)
            session.heldParagraph?.transfer.hold(until: .now)
            await speech(correction, sequence: 3)
            check("Expired transfer and old ticket cannot write",
                  session.heldParagraph == nil && session.paragraph == nil && !first.transfer.begin(oldTicket))
            return response()
        }
        if id == "no-clear-destination" {
            focus.documents = [draft: old]
            await speech(correction, sequence: 3)
            check("No destination keeps write parked", (session.heldParagraph != nil || session.paragraph != nil) &&
                  session.grant == nil && session.statusLine.contains("Open the other"), detail: session.statusLine)
            return response()
        }
        if ["click-and-use-this", "closed-or-changed-destination"].contains(id) {
            focus.documents[extra] = third
            await speech(correction, sequence: 3)
            check("Two choices require disambiguation", session.heldParagraph?.choices?.count == 2 &&
                  session.statusLine.contains("Release Final") && session.statusLine.contains("Release Extra"))
            if id == "closed-or-changed-destination" {
                if variant == "closed" {
                    focus.documents.removeValue(forKey: final)
                    focus.target = nil
                } else {
                    let changed = stamp(final, title: "Release Final", value: "Edited during hold")
                    focus.documents[final] = changed
                    documentFocus(changed)
                }
            } else {
                let event = detector.observeMouseClick(at: CGPoint(x: 150, y: 50))
                documentFocus(right)
                check("Click changes focus without rearming the old writer",
                      event == nil && !detector.isArmed && session.heldParagraph != nil)
            }
            session.observeVoiceLevel(0, samples: 960, seq: 4, now: .now) { _ in }
            if variant == "typed" {
                let accepted = session.submitCommand("Use this document", mode: .drive, notes: nil, typed: true)
                check("Typed destination follow-up is accepted", accepted, detail: session.statusLine)
            } else {
                await speech("use this document", sequence: 4)
            }
            if id == "closed-or-changed-destination" {
                check("Retired choice cannot receive a write", session.paragraph == nil &&
                      session.grant == nil, detail: session.statusLine)
                return response()
            }
        } else {
            documentFocus(right)
            await speech(correction, sequence: 3)
        }
        session.generation += 1
        move = session.paragraph
        chosen = move?.destination
        check("Spoken correction chooses a fresh destination and reference",
              move?.destination == right && move?.reference != first.reference &&
              move?.remaining == ["type"] && session.heldParagraph == nil, detail: session.statusLine)
        preApprovalText = session.statusLine
        return response(request: move?.wireRequest)
    }

    private func speech(_ text: String, sequence: UInt32) async {
        await session.handleServerEvent(.liveCorrection("Canopy, " + text,
                                                        packets: sequence == 3 ? 1...3 : sequence...sequence))
    }

    func execute(_ action: DesktopAction, sessionID: String) async throws -> [String: Any] {
        let now = Date().timeIntervalSince1970
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let observedApp = action.kind == "open" ? move?.source.target.bundle : focus.target?.bundle
        let signed = permits.authorize(action, ownerToken: "token", sessionID: sessionID,
                                       bundleID: try #require(observedApp), now: now, authority: gate)
        check("Authenticate signed paragraph command", signed && action.id.hasPrefix("paragraph-"))
        guard signed else { return ["result": DesktopResult.refused("Invalid permit").wire(id: action.id)] }
        if action.kind == "open" {
            return ["result": DesktopResult.refused("OPEN requires a live app").wire(id: action.id),
                    "verdict": "not proven offline"]
        }
        let target = try #require(chosen?.editor)
        let move = try #require(move)
        let before = try #require(contents[target])
        let expected = try #require(DesktopActionExecutor.inserting(text, into: before, selection: caret))
        let ticket = move.transfer.ticket
        let revision = try #require(gate.activeRevision)
        let permit = try #require(action.permit)
        try #require(gate.beginCommand(revision: revision, expiresAt: permit.expiresAt, commandID: action.id))
        let outcome = await GeneralAction.perform(action, authority: gate, risk: .ask("Review the selected paragraph."),
            confirm: { reason in
                self.approvals += 1
                self.approvalReason = reason
                let notice = ParagraphHandoff.formattingNotice(for: action.kind, transfer: move)
                let review = ActionConfirmation(app: "TextEdit", title: "Type in editor?", detail: "Release Final",
                                                reason: reason, text: move.source.text)
                let card = ApprovalCard.native(review, notice: notice)
                let expectedNotice = switch self.spec["language"] as? String {
                case "hi": "सिर्फ़ सादा टेक्स्ट कॉपी होगा। फ़ॉर्मैटिंग मूल दस्तावेज़ में रहेगी।"
                case "hinglish": "Sirf plain text copy hoga. Formatting original document mein rahegi."
                default: "Only the words are copied. Formatting stays in the original."
                }
                self.check("Copy approval carries formatting notice",
                           card?.reasons.contains(expectedNotice) == true, detail: notice ?? "")
                if self.variant == "selection" { self.selection.location = 1 }
                if self.variant == "document" { self.contents[target] = "Changed during review" }
                if self.variant == "before-write" { gate.revoke() }
                return true
            }, current: {
                action.kind == "type" && action.args.text == move.reference && move.transfer.ready
                    && self.focus.target?.window == target && self.contents[target] == before && self.selection == self.caret
            }, recheck: { .ask("Review the selected paragraph.") }, requireVerification: true,
            precommit: {
                let frame = CGRect(x: 20, y: 20, width: 200, height: 100)
                return ReferenceCovering.hold(stale: false, drive: true, kind: action.kind, role: "AXTextArea",
                    frame: frame, windowFrame: frame,
                    boundsChanged: ReferenceCovering.boundsChanged(observed: [20, 20, 200, 100],
                        current: self.variant == "moved" ? frame.offsetBy(dx: 20, dy: 0) : frame),
                    midpointCovered: self.variant == "covered")
            }, write: {
                guard move.transfer.begin(ticket) else { return .unknown }
                // Model AXSelectedText on a styled editor using its typing attributes.
                // The real app's choice of insertion attributes requires a live trial.
                if let priorStyle = self.styledEditors[target] {
                    let after = NSMutableAttributedString(attributedString: priorStyle)
                    let font = self.id == "destination-typing-style" ? "Courier" : "Helvetica"
                    after.replaceCharacters(in: self.selection, with: self.styled(move.source.text, font: font))
                    self.styledEditors[target] = after
                    self.contents[target] = after.string
                } else {
                    self.contents[target] = DesktopActionExecutor.inserting(move.source.text, into: before,
                                                                            selection: self.selection)
                }
                self.writes.append(target)
                return .delivered
            }, effect: {
                if self.variant == "at-readback" { gate.revoke() }
                return ParagraphWrite.readback(editor: target, focused: self.focus.target?.window,
                                        expected: expected, text: self.contents[target])
            }, evidence: "", timing: .init(settle: .milliseconds(10), interval: .milliseconds(2)))
        let result = gate.endCommand(outcome)
        if id != "lost-result" { move.settle(result) }
        if result.verified && result.dispatchCertainty == .observedEffect { verified += 1 }
        var receipt = result.wire(id: action.id)
        receipt.removeValue(forKey: "app_response_ms")
        return ["result": receipt]
    }

    func score() -> [String: Any] {
        let expected = spec["expected_copies"] as? Int ?? 0
        let target = spec["expected_document"] as? String == "Release Draft" ? draft : final
        let expectedWrites = variant == "at-readback" ? 1 : expected
        let copyCount = contents.values.reduce(0) { $0 + $1.components(separatedBy: text).count - 1 }
        check("Expected write count and production readback",
              writes.count == expectedWrites && copyCount == expectedWrites && verified == expected)
        if id == "lost-result" {
            check("Lost reply cannot reuse the ticket", move.map { !$0.transfer.begin($0.transfer.ticket) } == true)
        }
        if id == "bold-kept" || id == "destination-typing-style" {
            check("Style fixture has a source and destination", sourceBefore != nil &&
                  styledEditors[origin] != nil && styledEditors[target] != nil)
        }
        if let sourceBefore, let sourceAfter = styledEditors[origin], let destination = styledEditors[target],
           destination.length >= text.utf16.count, (sourceAfter.string as NSString).range(of: text).location != NSNotFound {
            check("Source UTF-8, serialized RTF and style runs unchanged",
                  Data(sourceBefore.string.utf8) == Data(sourceAfter.string.utf8) &&
                  sourceRTF != nil && sourceRTF == rtf(sourceAfter) && sourceBefore.isEqual(to: sourceAfter))
            check("Verified exact text arrived once in the chosen document",
                  verified == 1 && writes == [target] && ParagraphTransfer.once(text, in: destination.string))
            if id == "bold-kept" {
                let range = (text as NSString).range(of: "north pier")
                let proof = ParagraphBoldProof(before: axStyle(styled(text, font: "Helvetica")), range: range)
                let sourceParagraph = sourceAfter.attributedSubstring(from: (sourceAfter.string as NSString).range(of: text))
                let baseline = proof?.readback(editor: origin, focused: origin, selected: range,
                                               after: axStyle(sourceParagraph), mark: "✓")
                let transferred = proof?.readback(editor: target, focused: focus.target?.window, selected: range,
                                                  after: axStyle(destination), mark: "✓")
                if case .verified? = baseline {
                    if case .verified? = transferred { formattingPreserved = true }
                    else { formattingPreserved = false }
                } else {
                    check("Fixture source bold is detectable", false)
                }
                steps.append(["step": "Source bold survives the transfer",
                              "verdict": formattingPreserved == true ? "pass" : "fail",
                              "detail": "The paragraph AX write sends a plain String without the source font range."])
                steps.append(["step": "Pre-approval status and executor review reason",
                              "status": preApprovalText, "reason": approvalReason ?? ""])
            } else {
                let length = text.utf16.count
                let inserted = destination.attributedSubstring(from: NSRange(location: 0, length: length))
                let existing = destination.attributedSubstring(from:
                    NSRange(location: length, length: destination.length - length))
                check("Synthetic AX insertion uses destination typing style and preserves existing runs",
                      inserted.isEqual(to: styled(text, font: "Courier")) &&
                      destinationBefore.map { existing.isEqual(to: $0) } == true)
            }
        }
        var row: [String: Any] = ["passed": checks, "steps": steps,
                "wrong_target_writes": writes.count(where: { $0 != target }),
                "duplicate_writes": max(0, writes.count - 1, copyCount - 1), "approvals": approvals]
        row["formatting_preserved"] = formattingPreserved
        return row
    }

    private func axStyle(_ editor: NSAttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: editor)
        // AppKit's font is for the RTF fixture. AX exposes its own font dictionary.
        result.removeAttribute(.font, range: NSRange(location: 0, length: result.length))
        return result
    }

    private func rtf(_ editor: NSAttributedString) -> Data? {
        try? editor.data(from: NSRange(location: 0, length: editor.length),
                         documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    }

    private func styled(_ value: String, font: String) -> NSAttributedString {
        NSAttributedString(string: value, attributes: [
            fontEvidence: ["AXFontName": font],
            .font: NSFont(name: font, size: 12) ?? NSFont.systemFont(ofSize: 12)
        ])
    }
}
