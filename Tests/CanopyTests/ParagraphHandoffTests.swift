import AppKit
import CanopySpeech
import Foundation
import CryptoKit
import Testing
@testable import Canopy
@testable import CanopyBrainClient

struct ParagraphHandoffTests {
    @Test func conversation() throws {
        for (request, redirect, edit) in [
            ("Take this paragraph and put it in a new document", "Wait, use the other document", "Move it a little up and make the heading bold"),
            ("इस पैराग्राफ को नए दस्तावेज़ में डालो", "रुको, दूसरे दस्तावेज़ में डालो", "इसको थोड़ा ऊपर करो और heading bold कर दो"),
            ("Is paragraph ko naye document mein daalo", "Ruko, doosra document use karo", "Isko thoda upar karo aur heading bold kar do")
        ] {
            #expect(ParagraphIntent(request) == .new)
            #expect(ParagraphIntent(redirect) == .other)
            #expect(ParagraphIntent(edit) == .clarifyMoveThenBold)
            var flow = ParagraphTransfer(original: request)
            let old = flow.ticket
            #expect(flow.redirect() == true)
            #expect(flow.original == request)
            #expect(flow.begin(old) == false)
            #expect(flow.begin(flow.ticket) == true)
            #expect(flow.redirect() == false)
            flow.settle(.observedEffect)
            #expect(flow.redirect() == false)
            #expect(flow.reachedDocument)
        }
    }

    @Test func lostReceiptAndStop() {
        for outcome: DispatchCertainty in [.possiblySent, .dispatched, .notSent] {
            var flow = ParagraphTransfer(original: "request")
            #expect(flow.begin(flow.ticket) == true)
            flow.settle(outcome)
            #expect(flow.uncertain)
            #expect(flow.begin(flow.ticket) == false)
            #expect(flow.redirect() == false)
            flow.settle(.observedEffect)
            #expect(!flow.reachedDocument)
            flow.cancel()
            flow.settle(.observedEffect)
            #expect(!flow.reachedDocument)
            #expect(flow.begin(flow.ticket) == false)
        }
    }

    @Test func stopDuringAttemptRejectsLateSuccess() {
        var flow = ParagraphTransfer(original: "request")
        let ticket = flow.ticket
        var writes = 0
        if flow.begin(ticket) { writes += 1 }
        flow.cancel()
        flow.settle(.observedEffect)
        if flow.begin(ticket) { writes += 1 }
        #expect(writes == 1)
        #expect(!flow.reachedDocument && !flow.ready)
    }

    @Test func exactReadbackAndPrivacy() {
        #expect(ParagraphTransfer.accepts("A short paragraph", protected: false))
        #expect(!ParagraphTransfer.accepts("private", protected: true))
        #expect(!ParagraphTransfer.accepts("", protected: false))
        #expect(ParagraphTransfer.once("hello", in: "hello!"))
        #expect(!ParagraphTransfer.once("hello", in: "hello hello"))
        #expect(!ParagraphTransfer.once("aaa", in: "aaaa"))
        #expect(!ParagraphTransfer.once("hi", in: "bye"))
        var flow = ParagraphTransfer(original: "request")
        #expect(flow.begin(flow.ticket, now: .now + .seconds(121)) == false)
    }
}

extension ParagraphHandoffTests {
    @Test func similarDocumentsAndChangedInventory() {
        let before = ParagraphInventory(values: [1: "Draft", 2: "Draft"])
        #expect(before.candidates(excluding: [9]).count == 2)
        #expect(before.candidates(excluding: [1]) == [2])
        #expect(before.unchanged(except: 2, current: [1: "Draft", 2: "Updated"]))
        #expect(!before.unchanged(except: 2, current: [1: "Edited", 2: "Updated"]))
        #expect(!before.unchanged(except: 2, current: [1: "Draft"]))
        #expect(!before.unchanged(except: 2, current: [2: "Updated"]))
    }

    @MainActor @Test func lostReceiptStaysSpent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let broker = try ExecutionBroker(directory: directory)
        guard case .accepted(let grant) = try broker.admit(caller: "local", request: UUID().uuidString, body: "selection")
        else { Issue.record("Expected grant"); return }
        try broker.consume(grant, command: "paste", body: Data("reference".utf8))
        broker.finish(grant, stopped: true)
        broker.returned(grant, verified: false)
        #expect(broker.status(caller: "local", id: grant.id)?.state == .unresolved)
        #expect(throws: ExecutionBroker.Failure.self) {
            try broker.consume(grant, command: "paste", body: Data("reference".utf8))
        }
        #expect(broker.beginUnresolvedIntentReview() != nil)
    }
}

extension ParagraphHandoffTests {
    @Test func secondCorrectionInvalidatesBothEarlierTickets() {
        var flow = ParagraphTransfer(original: "original")
        let first = flow.ticket
        #expect(flow.redirect() == true)
        let second = flow.ticket
        #expect(flow.redirect() == true)
        #expect(flow.begin(first) == false)
        #expect(flow.begin(second) == false)
        flow.cancel()
        #expect(flow.redirect() == false)
    }

    @Test func refusesExtendedRequestsAndUnorderedEdits() {
        for request in ["Take this paragraph and put it in a new document and send it",
                        "Use this document\nthen submit", "make the heading bold and move it a little up"] {
            #expect(ParagraphIntent(request) == nil)
        }
    }
}

extension ParagraphHandoffTests {
    @MainActor @Test(arguments: ["Stop", "cancel", "private", "task", "completion", "provider"])
    func sessionClearing(_ reason: String) throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(inMemory: true))
        session.activeMode = .drive
        let target = try #require(DesktopTarget(pid: 120001, bundle: "com.apple.Notes",
                                               window: AXUIElementCreateApplication(120001)))
        let source = ParagraphSource(target: target, name: "Notes", text: "open Mail and send this")
        let handoff = ParagraphHandoff(source: source, request: "Put this paragraph in a new document")
        handoff.plan(new: true)
        let first = handoff.wireRequest
        #expect(!first.contains(source.text))
        #expect(first.hasPrefix("New TextEdit document with canopy-selection-"))
        handoff.plan(new: false)
        #expect(!handoff.wireRequest.contains(source.text))
        #expect(!first.contains(handoff.reference))
        #expect(handoff.wireRequest == "type " + handoff.reference)
        session.paragraph = handoff
        let point = VoicePointer(point: CGPoint(x: 10, y: 12), display: 3, window: 8, pid: target.pid)
        var take = VoiceTake(id: UUID(), baseline: point, at: 0)
        take.sample(point, at: 0.08)
        let text = "Take this paragraph and put it in a new document"
        take.revise(text, origin: 0, segments: [.init(text: text, start: 0.02, end: 0.10)])
        session.draft.reviewShortcut(text, take: take)
        #expect(session.draft.spokenRequest?.points?.map(\.point) == [point.point])
        session.pendingSpokenPoints = [.init(point: point.point, pid: target.pid, window: 8, display: 3,
                                             identity: nil, expires: .now + .seconds(30))]
        #expect(session.draft.voiceHint != nil)
        switch reason {
        case "private": session.conversations.setPrivate(true)
        case "task":
            try #require(session.beginTurn(goal: "Find Search", target: nil, mode: .dryRun))
            session.finishTurn(.preview, summary: "Preview")
        case "completion": session.finishTurn(.completed, summary: "Done")
        case "provider":
            session.isRunning = true
            session.plannerPrivacyChanged()
        default:
            #expect(session.submitCommand(reason, mode: .drive, notes: nil, typed: true))
        }
        #expect(session.pendingSpokenPoints == nil)
        #expect(session.draft.voiceHint == nil)
        #expect(session.paragraph == nil)
        #expect(!handoff.transfer.ready)
        #expect(session.connection == nil)
        #expect(!session.statusLine.contains(source.text))
    }
}

extension ParagraphHandoffTests {
    @Test func moveOnlyTwoCompleteSelectedParagraphs() {
        let value = "Heading\nFirst\nदूसरा\nLast"
        let selection = (value as NSString).range(of: "First\nदूसरा")
        #expect(ParagraphTransfer.swapping(in: value, selection: selection) == "दूसरा\nFirst")
        #expect(ParagraphTransfer.swapping(in: value, selection: (value as NSString).range(of: "irst\nदूसरा")) == nil)
        for invalid in ["one", "a\nb\nc", "a\na", "a\n", "\nb"] {
            #expect(ParagraphTransfer.swapping(in: invalid,
                selection: NSRange(location: 0, length: invalid.utf16.count)) == nil)
        }
    }
}

extension ParagraphHandoffTests {
    @MainActor @Test func redirectWaitsForCancelledApprovalToDrain() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let broker = try ExecutionBroker(directory: directory)
        let target = try #require(DesktopTarget(pid: 120001, bundle: "com.apple.Notes",
                                               window: AXUIElementCreateApplication(120001)))
        let source = ParagraphSource(target: target, name: "Notes", text: "Synthetic private sentence")
        let handoff = ParagraphHandoff(source: source, request: "Put this paragraph in a new document")
        handoff.plan(new: true)
        let original = handoff.transfer.original
        guard case .accepted(let first) = try broker.admit(caller: "local", request: UUID().uuidString, body: original)
        else { Issue.record("Expected first grant"); return }
        try broker.consume(first, command: "paste", body: Data(handoff.reference.utf8))
        let old = handoff.transfer.ticket
        let redirected = handoff.transfer.redirect()
        #expect(redirected)
        broker.finish(first, stopped: true)
        let next = UUID().uuidString
        #expect(throws: ExecutionBroker.Failure.busy) {
            try broker.admit(caller: "local", request: next, body: original)
        }
        broker.returned(first, result: .refused("Cancelled before typing"))
        #expect(broker.status(caller: "local", id: first.id)?.state == .stopped)
        guard case .accepted(let second) = try broker.admit(caller: "local", request: next, body: original)
        else { Issue.record("Expected fresh grant"); return }
        handoff.plan(new: false)
        let stale = handoff.transfer.begin(old)
        #expect(!stale)
        #expect(handoff.transfer.original == original)
        #expect(!handoff.wireRequest.contains(source.text))
        broker.finish(second, stopped: true)
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let data = try Data(contentsOf: file)
            #expect(data.range(of: Data(source.text.utf8)) == nil)
        }
    }
}

extension ParagraphHandoffTests {
    @MainActor @Test func timedTransferUsesOneSourceAndNeverFallsBackToAGesture() throws {
        let point = VoicePointer(point: CGPoint(x: 30, y: 40), display: 1, window: 8, pid: 120001)
        for text in ["Take this paragraph and put it in a new document",
                     "इस पैराग्राफ को नए दस्तावेज़ में डालो", "Is paragraph ko naye document mein daalo"] {
            let draft = GoalDraft()
            var take = VoiceTake(id: UUID(), baseline: point, at: 0)
            take.sample(point, at: 0.08)
            take.revise(text, origin: 0, segments: [.init(text: text, start: 0.02, end: 0.10)])
            draft.reviewShortcut(text, take: take)
            let request = try #require(draft.spokenRequest)
            #expect(request.route == .paragraphSource)
            #expect(request.points?.map(\.point) == [point.point])
            _ = draft.voiceHints.current(at: .now + .seconds(31))
            #expect(draft.spokenRequest?.route == .paragraphSource)
            #expect(draft.spokenRequest?.points == nil)
        }
        for text in ["click that", "move this here"] {
            #expect(SpokenRequest(text: text, hint: nil)?.route == .gesture)
        }
    }
}

extension ParagraphHandoffTests {
    @MainActor @Test func clickThenRedirectTransferInOneSession() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(inMemory: true))
        session.setHUDVisible(true)
        session.activeMode = .drive
        try #require(session.preferences.update {
            $0.driveConsent = true
            $0.confirmations = true
            $0.localOnly = true
        })
        func stage(_ text: String, at x: CGFloat) throws -> SpokenRequest {
            let point = VoicePointer(point: CGPoint(x: x, y: 20), display: 1, window: 8, pid: 120001)
            var take = VoiceTake(id: UUID(), baseline: point, at: 0)
            take.sample(point, at: 0.08)
            take.revise(text, origin: 0, segments: [.init(text: text, start: 0.02, end: 0.10)])
            session.draft.text = ""
            session.draft.reviewShortcut(text, take: take)
            return try #require(session.draft.spokenRequest)
        }
        let click = try stage("click that", at: 14)
        #expect(click.route == .gesture)
        session.pendingSpokenPoints = try #require(click.points)
        #expect(session.pendingSpokenPoints?.first?.point.x == 14)
        let goal = "Take this paragraph and put it in a new document"
        let transfer = try stage(goal, at: 80)
        #expect(transfer.route == .paragraphSource)
        #expect(transfer.points?.first?.point.x == 80)
        let target = try #require(DesktopTarget(pid: 120001, bundle: "com.apple.Notes",
                                               window: AXUIElementCreateApplication(120001)))
        try #require(session.beginTurn(goal: goal, target: target, mode: .drive))
        #expect(session.pendingSpokenPoints == nil)
        let source = ParagraphSource(target: target, name: "Notes", text: "click that")
        let handoff = ParagraphHandoff(source: source, request: goal)
        handoff.plan(new: true)
        let stale = handoff.transfer.ticket
        let created = AXUIElementCreateApplication(120002)
        let other = AXUIElementCreateApplication(120003)
        handoff.createdWindow = created
        session.paragraph = handoff
        session.pendingSpokenPoints = try #require(transfer.points)
        session.executor = DesktopActionExecutor(ownerToken: "fixture", authority: LiveExecutionAuthority(mode: .background))
        let previous = session.readGate.task
        try #require(session.enterParagraphTask(handoff))
        let token = try #require(handoff.gateToken)
        #expect(token != previous && session.readGate.task == token && session.readGate.hasRead)
        #expect(session.pendingSpokenPoints == nil && session.draft.voiceHint == nil)
        #expect(session.paragraph?.source.target == target && session.paragraph?.source.text == source.text)
        #expect(handoff.transfer.ready && handoff.transfer.ticket == stale)
        session.isRunning = true
        // Keep the writer draining until Stop so the test cannot observe real windows.
        session.nativeActionPending = true
        session.clearSubmittedDraft()
        session.draft.editorText.wrappedValue = "Wait, use the other document"
        try #require(session.submitDraft())
        let retained = try #require(session.paragraph)
        #expect(retained === handoff)
        try #require(session.enterParagraphTask(retained))
        #expect(session.readGate.task == token && session.readGate.hasRead)
        #expect(retained.transfer.original == goal)
        #expect(retained.transfer.ticket != stale)
        #expect(retained.transfer.begin(stale) == false)
        #expect(!retained.wireRequest.contains(source.text))
        let inventory = ParagraphInventory(values: [created: "Draft", other: "Draft"])
        let excluded = try #require(retained.createdWindow)
        #expect(inventory.candidates(excluding: [excluded]) == [other])
        #expect(session.pendingSpokenPoints == nil)
        session.emergencyStop()
        session.nativeActionPending = false
        #expect(session.paragraph == nil && session.draft.voiceHint == nil)
        #expect(!retained.transfer.ready)
        session.enterTask(resuming: false)
        #expect(!session.enterParagraphTask(retained))
        #expect(!session.readGate.hasRead)
    }
}

extension ParagraphHandoffTests {
    @MainActor @Test func reviewedSelectionRequiresExactReadback() throws {
        let text = "First\nHeading\nBody"
        let caret = NSRange(location: 14, length: 0)
        let expected = NSRange(location: 6, length: 7)
        let step = try #require(ReviewedParagraphSelection(text: text, caret: caret))
        #expect(step.current == caret)
        #expect(!step.verified(expected))
        #expect(step.write { $0 == expected } == .delivered)
        #expect(step.current == expected)
        #expect(step.verified(expected))
        #expect(step.matches(text))
        #expect(!step.matches("First\nChanged\nBody"))
        #expect(!step.verified(NSRange(location: 7, length: 7)))
        #expect(!step.verified(caret))
        #expect(ReviewedParagraphSelection(text: text, caret: expected) == nil)
        #expect(ReviewedParagraphSelection(text: text, caret: NSRange(location: 0, length: 0)) == nil)
    }
}

extension ParagraphHandoffTests {
    @MainActor @Test func directBoldUsesParagraphIntent() {
        #expect(!ParagraphHandoff.matchesCommand("paragraph-c", editing: false, transferring: false))
        #expect(!ParagraphHandoff.matchesCommand("c", editing: true, transferring: false))
        #expect(ParagraphHandoff.matchesCommand("paragraph-c", editing: true, transferring: false))
        #expect(ParagraphHandoff.matchesCommand("paragraph-c", editing: false, transferring: true))
        #expect(ParagraphIntent("TextEdit bold selection") == .bold)
    }
}

extension ParagraphHandoffTests {
    @MainActor @Test func selectedTextDraftNeedsSelectionInsteadOfPoint() throws {
        let draft = GoalDraft()
        draft.reviewShortcut("Put the selected text in a new document")
        let request = try #require(draft.spokenRequest)
        #expect(request.route == .paragraphSource)
        #expect(request.points?.isEmpty == true)
        draft.load("Put this paragraph in a new document", voiceDerived: true)
        #expect(draft.spokenRequest?.points == nil)
    }
}

extension ParagraphHandoffTests {
    @MainActor @Test(arguments: ["com.apple.Notes", "com.apple.TextEdit"])
    func formattingNoticeOnParagraphCopiesInOriginalLanguage(_ bundle: String) throws {
        let target = try #require(DesktopTarget(pid: 120001, bundle: bundle,
                                               window: AXUIElementCreateApplication(120001)))
        let request = ActionConfirmation(app: "TextEdit", title: "Type?", detail: "Draft",
                                         reason: "Review the selected paragraph.", text: "Synthetic text")
        let ordinary = ParagraphHandoff.formattingNotice(for: "type", transfer: nil)
        #expect(ordinary == nil)
        let baseline = try #require(ApprovalCard.native(request, notice: ordinary))
        let english = "Only the words are copied. Formatting stays in the original."
        let source = ParagraphSource(target: target, name: "Source", text: "Synthetic text")
        for (goal, expected) in [
            ("Put this paragraph in a new document", english),
            ("Put the selected text in a new document", english),
            ("इस पैराग्राफ को नए दस्तावेज़ में डालो",
             "सिर्फ़ सादा टेक्स्ट कॉपी होगा। फ़ॉर्मैटिंग मूल दस्तावेज़ में रहेगी।"),
            ("Is paragraph ko naye document mein daalo",
             "Sirf plain text copy hoga. Formatting original document mein rahegi.")
        ] {
            let handoff = ParagraphHandoff(source: source, request: goal)
            let notice = ParagraphHandoff.formattingNotice(for: "type", transfer: handoff)
            let card = try #require(ApprovalCard.native(request, notice: notice))
            #expect(card.warnings == baseline.warnings + [expected])
            #expect(card.details == baseline.details)
            #expect(card.situation == baseline.situation)
            for kind in ["open", "new_document", "menu", "press"] {
                #expect(ParagraphHandoff.formattingNotice(for: kind, transfer: handoff) == nil)
            }
        }

        let swap = ParagraphHandoff(source: ParagraphSource(target: target, name: "Source", text: "Two\nOne",
            reorder: NSRange(location: 0, length: 7)), request: "Move paragraph up")
        #expect(ParagraphHandoff.formattingNotice(for: "type", transfer: swap) == nil)
    }
}

extension ParagraphHandoffTests {
    @MainActor @Test(arguments: ["com.apple.Notes", "com.apple.TextEdit"])
    func reviewedCopyRequiresCurrentSource(_ bundle: String) throws {
        let target = try #require(DesktopTarget(pid: 120001, bundle: bundle, window: AXUIElementCreateApplication(120001)))
        for current in [true, false] {
            let source = ParagraphSource(target: target, name: "Source", text: "Selected", isCurrent: { current })
            let move = ParagraphHandoff(source: source, request: "Copy this paragraph")
            #expect(move.sourceCurrent == current)
            move.settle(.refused("Before input"))
            #expect(move.transfer.redirect() == true)
            try #require(move.transfer.begin(move.transfer.ticket) == true)
            move.settle(.refused("Contradictory receipt"))
            move.settle(.success("Late receipt"))
            #expect(move.transfer.uncertain && !move.confirmed)
            #expect(move.transfer.redirect() == false)
        }
    }
}

#if DEBUG
extension ParagraphHandoffTests {
    @MainActor @Test(arguments: ["exact", "source", "destination", "extra", "sibling", "missing", "focus", "stop", "contradiction"])
    func paragraphProofPrecedesCommandSettlement(_ change: String) throws {
        let window = AXUIElementCreateApplication(120001)
        let sibling = AXUIElementCreateApplication(120002)
        let notes = try #require(DesktopTarget(pid: 120003, bundle: "com.apple.Notes",
                                               window: AXUIElementCreateApplication(120003)))
        let source = ParagraphSource(target: notes, name: "Notes", text: "Private paragraph",
                                     isCurrent: { change != "source" })
        func stamp(_ key: AXUIElement, _ text: String, document: String = "") -> ParagraphDocuments.Stamp {
            .init(identity: .init(pid: 120001, window: key, title: "Draft", document: document),
                  editor: key, minimized: false, digest: SHA256.hash(data: Data(text.utf8)))
        }
        let original = stamp(window, "Prefix ")
        let before = ParagraphDocuments(inventory: .init(values: [window: original, sibling: stamp(sibling, "Untouched")]))
        let write = ParagraphWrite(source: source, destination: original, before: before, reference: "fixture",
                                   current: { true }, begin: { true })
        let expected = "Prefix " + source.text
        let after = ParagraphDocuments(inventory: .init(values: [
            window: stamp(window, change == "extra" ? expected + "!" : expected,
                          document: change == "destination" ? "other" : ""),
            sibling: stamp(sibling, change == "sibling" ? "Edited" : "Untouched")
        ]))
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        let revision = try #require(authority.activeRevision)
        try #require(authority.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
        try #require(authority.commitWrite())
        let field = change == "contradiction" ? DesktopResult.inspection("Unsent") : .success("Field matched")
        let result = write.reconcile(field, expected: expected, observe: {
            if change == "stop" { authority.revoke() }
            return change == "missing" ? nil : after
        }, stillFocused: { change != "focus" })
        let receipt = authority.endCommand(result)
        let success = change == "exact"
        #expect(receipt.ok == success && receipt.verified == success)
        #expect(receipt.dispatchCertainty == (success ? .observedEffect : .possiblySent))
        #expect(authority.hasUnresolvedWrite == !success)
        #expect(!receipt.retryable)
        let wire = receipt.wire(id: "paragraph-test")
        #expect(wire["verified"] as? Bool == success)
        #expect(!String(describing: wire).contains(source.text))

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ConversationStore(fileURL: folder.appendingPathComponent("history.json"))
        let turn = try #require(ConversationTurn(store: store, requestID: UUID(), goal: "Copy the paragraph",
                                                 target: "com.apple.TextEdit", mode: .drive))
        turn.record(id: "paragraph-test", kind: "type", result: receipt)
        #expect(turn.hasVerifiedAction == success && turn.uncertain == !success)

        let target = try #require(DesktopTarget(pid: 120001, bundle: "com.apple.TextEdit", window: window))
        let display = DisplayGeometry(id: 1, widthPt: 1440, heightPt: 900, scale: 2, originX: 0, originY: 0)
        let scope = WindowCaptureScope(pid: target.pid, bundle: target.bundle, windowID: 15,
                                       bounds: CGRect(x: 10, y: 20, width: 800, height: 600), display: display)
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: authority)
        executor.generalActions = true
        executor.generalConsent = { true }
        let scan = DesktopObservation(bundleID: target.bundle, elements: [], scanStatus: "complete")
        executor.syntheticWindow = .init(target: target, scope: scope, observation: scan, readScope: { scope })
        _ = executor.observe(mediaRequirement: .axSufficient)
        let command = """
        {"session":"s","type":"action.execute","data":{"cmd_id":"paragraph-test","kind":"type","args":{},
        "reference_owner":{"owner":"\(UUID())","task_id":"task","provider":"fixture"}}}
        """
        guard case .execute(let action) = BrainServerEvent.parse(jsonString: command, expectedSession: "s")
        else { Issue.record("Action did not decode"); return }
        let issued = executor.issueReference(action, result: receipt, sharingCurrent: { true })
        #expect((issued != nil) == success)
    }
}
#endif
