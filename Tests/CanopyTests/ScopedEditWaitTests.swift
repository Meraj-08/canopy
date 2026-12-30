import ApplicationServices
@testable import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct ScopedEditWaitTests {
    private func review(text: String = "Blue sky", extra: String = "", replace: Bool = false) throws -> EditReview {
        let wire = #"""
        {"review_id":"0123456789abcdef0123456789abcdef","task_id":"t",
         "mode":"background","target_app":"com.apple.TextEdit",
         "editor_ref":1,"editor_role":"AXTextArea","editor_label":"Draft",
         "command":{"cmd_id":"review-0123456789abcdef0123456789abcdef",
                    "kind":"type","args":{"text":"\#(text)"\#(extra)}}}
        """#
        let json = replace ? wire.replacingOccurrences(of: #""kind":"type","args":{"text""#,
                                                       with: #""kind":"ax_set","element":1,"args":{"value""#) : wire
        return try JSONDecoder().decode(EditReview.self, from: Data(json.utf8))
    }

    private func target(_ pid: pid_t = 99101, bundle: String = "com.apple.TextEdit") throws -> DesktopTarget {
        try #require(DesktopTarget(pid: pid, bundle: bundle, window: AXUIElementCreateApplication(pid)))
    }

    private func card() -> ApprovalCard {
        ApprovalCard(situation: .type("Blue sky", isPrivate: false), app: "TextEdit")
    }

    @Test func onlyOneExplicitLiteral() throws {
        let app = try target(), other = try target(99102, bundle: "fixture.other")
        let request = try review()
        var queue = BackgroundSchedule()
        let queued = queue.append("Type Blue sky", to: app, document: Data([1]), repeatingEdit: false)
        try #require(queued)
        #expect(queue.waitableStep(for: request, in: app) == nil)
        let started = queue.start()
        try #require(started)
        #expect(queue.waitableStep(for: request, in: app) != nil)
        #expect(queue.waitableStep(for: request, in: other) == nil)
        let changed = try review(text: "Blue Sky")
        #expect(queue.waitableStep(for: changed, in: app) == nil)
        queue = BackgroundSchedule()
        let queuedOther = queue.append("Type Blue sky", to: other, document: Data([2]), repeatingEdit: false)
        try #require(queuedOther)
        let queuedLast = queue.append("Type Blue sky", to: app, document: Data([1]), repeatingEdit: false)
        try #require(queuedLast)
        let startedBatch = queue.start()
        try #require(startedBatch)
        let first = try #require(queue.current)
        let dispatched = queue.dispatch(request.command, in: other)
        try #require(dispatched)
        queue.record(.success("verified"), for: request.command.id, in: other)
        _ = queue.finish(first.id, completed: true)
        #expect(queue.current?.target == app)
        #expect(queue.waitableStep(for: request, in: app) == nil)
    }

    @Test func onlyAnUnspentExactCaretEditCanWait() throws {
        let now = ContinuousClock.now, end = now + .seconds(10)
        func identity(_ focus: Int, _ length: Int) -> AXEditorIdentity<Int> {
            .init(pid: 99101, scope: UUID(), window: 1, field: 2, focus: focus,
                  selection: NSRange(location: 0, length: length), text: "Tea", writeAttribute: kAXSelectedTextAttribute)
        }
        let field = identity(2, 0)
        let request = try review(text: "Café")
        var lease = AXEditLease(review: request, identity: field, expires: end)
        #expect(lease.canWaitForLiteral("Café", current: field, now: now))
        #expect(!lease.canWaitForLiteral("Cafe\u{301}", current: field, now: now))
        #expect(!lease.canWaitForLiteral("Café", current: field, now: end))
        for other in [identity(3, 0), identity(2, 3)] {
            let changed = AXEditLease(review: request, identity: other, expires: end)
            #expect(!changed.canWaitForLiteral("Café", current: other, now: now))
        }
        let sensitive = try review(text: "password")
        let privateLease = AXEditLease(review: sensitive, identity: field, expires: end)
        #expect(!privateLease.canWaitForLiteral("password", current: field, now: now))
        let replacement = try review(text: "Café", replace: true)
        #expect(replacement.valid && replacement.command.kind == "ax_set")
        let conflicting = AXEditLease(review: replacement, identity: field, expires: end)
        #expect(!conflicting.canWaitForLiteral("Café", current: field, now: now))
        let extra = try review(text: "Café", extra: #","review":"required""#)
        let flagged = AXEditLease(review: extra, identity: field, expires: end)
        #expect(!flagged.canWaitForLiteral("Café", current: field, now: now))
        let approved = lease.approve(request, current: field, now: now)
        #expect(approved)
        #expect(!lease.canWaitForLiteral("Café", current: field, now: now))
    }

    @Test func validationCannotRunPastDeadline() throws {
        var time = ContinuousClock.now
        let end = time + .seconds(3)
        var slow = false
        var replies = [ApprovalAnswer]()
        let session = ApprovalSession(card(), deadline: end, editCurrent: {
            if slow { time = end }
            return true
        }, now: { time }) { replies.append($0) }
        session.becameVisible()
        session.read(length: 20, seenTo: 20, visible: 20)
        let phase = try #require(session.editPhase)
        slow = true
        session.sayYes(.realClick, phase: phase)
        #expect(replies == [.expired])
    }

    @Test func ordinaryCardsKeepTheirExistingDeadlineAndButtons() {
        let session = ApprovalSession(card()) { _ in }
        session.becameVisible()
        #expect(session.editPhase == nil)
        session.read(length: 20, seenTo: 20, visible: 20)
        session.sayYes(.realClick)
        #expect(session.answer == .allowed)
    }

    private func issuedAction(for request: EditReview) throws -> DesktopAction {
        let now = Date().timeIntervalSince1970
        let id = request.command.id
        let wire: [String: Any] = [
            "cmd_id": id, "kind": "type", "args": ["text": request.text],
            "permit": ["permit_id": "fixture", "session_id": "s", "cmd_id": id,
                       "target_app": request.targetApp, "issued_at": now, "expires_at": now + 30,
                       "frame_seq": 0, "signature": "fixture"]
        ]
        return try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
    }

    @Test(arguments: ["yes", "uncertain", "stopAtHold", "expiredAtHold", "expire", "stop", "decline", "revoked", "field", "target", "late"])
    func boundedWait(_ outcome: String) async throws {
        let request = try review(), app = try target()
        let scope = UUID()
        func editor(_ text: String, field: Int = 2) -> AXEditorIdentity<Int> {
            .init(pid: app.pid, scope: scope, window: 1, field: field, focus: field,
                  selection: NSRange(location: 0, length: 0), text: text, writeAttribute: kAXSelectedTextAttribute)
        }
        // Simulate reading for two seconds. Leave a short real interval for the
        // synchronous cover check to cross the very same monotonic deadline.
        let end = ContinuousClock.now + (outcome == "expiredAtHold" ? .milliseconds(500) : .seconds(10))
        var time = end - .seconds(5)
        var current = editor("Café")
        var lease = AXEditLease(review: request, identity: current, expires: end)
        var queue = BackgroundSchedule()
        let queued = queue.append("Type Blue sky", to: app, document: Data([1]), repeatingEdit: false)
        try #require(queued)
        let started = queue.start()
        try #require(started)
        let step = try #require(queue.waitableStep(for: request, in: app))
        var tickets = EditReviewAdmission()
        let ticket = EditReviewAdmission.Ticket(reviewID: request.reviewID, taskID: request.taskID,
                                                generation: 1, revision: 1, deadline: end)
        let offered = tickets.offer(ticket)
        try #require(offered)
        let gate = LiveExecutionAuthority(mode: .background)
        let admitted = gate.admit(detector: nil)
        try #require(admitted)
        let revision = try #require(gate.activeRevision)
        var replies = [ApprovalAnswer]()
        var writes = 0
        let session = ApprovalSession(card(), deadline: end, editCurrent: {
            gate.activeRevision == revision && lease.canWaitForLiteral("Blue sky", current: current, now: time)
        }, now: { time }) { answer in
            replies.append(answer)
            guard tickets.resolve(ticket, allow: answer == .allowed, generation: 1, revision: 1, now: time) == .approve,
                  lease.approve(request, current: current, now: time) else { return }
            #expect(lease.approved)
        }
        session.becameVisible()
        session.read(length: 20, seenTo: 20, visible: 20)
        let initial = try #require(session.editPhase)
        session.toggleEditWait(for: initial)
        let waiting = try #require(session.editPhase)
        session.toggleEditWait(for: initial)
        session.sayYes(.realClick, phase: waiting)
        #expect(session.isWaiting && !session.canSayYes && replies.isEmpty)
        time += .seconds(2)
        switch outcome {
        case "expire": time = end
        case "stop": session.withdraw()
        case "decline": session.sayNo()
        case "revoked": gate.revoke()
        case "field": current = editor("Cafe\u{301}")
        case "target": current = editor("Café", field: 3)
        default: break
        }
        session.tick()
        session.toggleEditWait(for: waiting)
        if session.answer == nil {
            #expect(!session.isWaiting && session.deadline == end && session.secondsLeft == 3)
            let fresh = try #require(session.editPhase)
            session.toggleEditWait(for: waiting)
            session.sayYes(.realClick, phase: initial)
            session.sayYes(.other, phase: fresh)
            #expect(replies.isEmpty && writes == 0)
            session.sayYes(.realClick, phase: fresh)
            session.sayYes(.realClick, phase: fresh)
        }
        session.sayYes(.realClick, phase: initial)
        if lease.approved {
            let action = try issuedAction(for: request)
            if outcome == "late" { current = editor("other") }
            if lease.permits(action, mode: .background, bundle: app.bundle, current: current, now: time),
               queue.dispatch(action, in: app) {
                let permit = try #require(action.permit)
                let began = gate.beginCommand(revision: revision, expiresAt: permit.expiresAt, commandID: action.id)
                try #require(began)
                var held = false
                let result = await GeneralAction.perform(action, authority: gate, risk: .run,
                    confirm: nil, current: { current == lease.identity }, recheck: { .run },
                    ready: { lease.permits(action, mode: .background, bundle: app.bundle, current: current, now: time) },
                    requireVerification: true, requestDeadline: lease.expires, precommit: {
                        held = true
                        #expect(ContinuousClock.now < lease.expires)
                        if outcome == "expiredAtHold" {
                            let remaining = ContinuousClock.now.duration(to: lease.expires)
                            Thread.sleep(forTimeInterval: max(0, remaining / .seconds(1)) + 0.01)
                        }
                        if outcome == "stopAtHold" { gate.revoke() }
                        return nil
                    },
                    write: { writes += 1; return outcome == "uncertain" ? .unknown : .delivered },
                    effect: { outcome == "uncertain" ? .none : .verified("matched") },
                    evidence: "fixture", timing: .init(settle: .milliseconds(10), interval: .milliseconds(1)))
                #expect(held)
                let settled = gate.endCommand(result)
                if outcome == "uncertain" { #expect(settled.dispatchCertainty == .possiblySent) }
                if writes == 0 { #expect(settled.dispatchCertainty == .notSent) }
                queue.record(settled, for: action.id, in: app)
            }
        }
        #expect(replies.count == 1)
        switch outcome {
        case "expire": #expect(replies == [.expired])
        case "decline": #expect(replies == [.declined])
        case "yes", "uncertain", "late", "stopAtHold", "expiredAtHold": #expect(replies == [.allowed])
        default: #expect(replies == [.withdrawn])
        }
        #expect(writes == (["yes", "uncertain"].contains(outcome) ? 1 : 0))
        if ["yes", "uncertain", "stopAtHold", "expiredAtHold"].contains(outcome) {
            let repeated = queue.dispatch(request.command, in: app)
            #expect(!repeated)
            let result = queue.finish(step.id, completed: true)
            #expect(result == (outcome == "yes" ? .done : .stopped))
        }
    }
}
