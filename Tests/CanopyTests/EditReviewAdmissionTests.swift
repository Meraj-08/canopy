import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

struct EditReviewAdmissionTests {
    private let now = ContinuousClock.now

    private func ticket(_ id: String = "review-1", generation: Int = 1,
                        revision: UInt64 = 1) -> EditReviewAdmission.Ticket {
        .init(reviewID: id, taskID: "task-1", generation: generation, revision: revision,
              deadline: now + .seconds(30))
    }

    @Test func approvalDeclineAndExpiryEachConsumeOneDecision() {
        for decision in [EditReviewAdmission.Decision.approve, .decline, .expired] {
            var admission = EditReviewAdmission()
            let review = ticket()
            let offered = admission.offer(review)
            #expect(offered)
            let duplicate = admission.offer(review)
            #expect(!duplicate)
            let time = decision == .expired ? review.deadline : now
            #expect(admission.resolve(review, allow: decision != .decline, generation: 1, revision: 1,
                                      now: time) == decision)
            #expect(admission.resolve(review, allow: true, generation: 1, revision: 1, now: time) == nil)
            let replayed = admission.offer(review)
            #expect(!replayed)
        }
    }

    @Test func stopAndReplacementFenceOldCallbacks() {
        var admission = EditReviewAdmission()
        let original = ticket()
        let offered = admission.offer(original)
        #expect(offered)
        #expect(admission.resolve(original, allow: true, generation: 1, revision: nil, now: now) == nil)
        #expect(admission.resolve(original, allow: true, generation: 2, revision: 1, now: now) == nil)
        #expect(admission.resolve(original, allow: true, generation: 1, revision: 2, now: now) == nil)
        admission.invalidate()
        #expect(admission.resolve(original, allow: true, generation: 1, revision: 1, now: now) == nil)
        let replacement = ticket("review-2", generation: 2, revision: 2)
        let replacementOffered = admission.offer(replacement)
        #expect(replacementOffered)
        #expect(admission.resolve(original, allow: true, generation: 2, revision: 2, now: now) == nil)
        #expect(admission.resolve(replacement, allow: false, generation: 2, revision: 2, now: now) == .decline)
    }
}

@MainActor
struct ApprovalPointerTests {
    @Test(arguments: [false, true], ["ax_set", "lesson_press"])
    func prematureDispatchStopsBeforeClearingReview(settling: Bool, kind: String) async throws {
        let domain = "ApprovalPointerTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let gate = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: gate)
        detector.arm(initialCursor: .zero)
        let admitted = gate.admit(startMonitor: { { detector.isArmed } })
        try #require(admitted)
        session.authority = gate
        session.takeoverDetector = detector
        let id = detector.openReview(window: 42, overlay: nil)
        if settling { try #require(detector.beginSettling(for: id)) }
        let data = try JSONSerialization.data(withJSONObject: ["cmd_id": "review-1", "kind": kind, "args": [:]])
        let action = try JSONDecoder().decode(DesktopAction.self, from: data)
        await session.handleServerEvent(.execute(action))
        #expect(session.statusLine.contains("before approval was complete"))
        #expect(!gate.isActive)
        #expect(!gate.commitWrite())
    }

    @Test(arguments: [EditReviewAdmission.Decision.approve, .decline, .expired])
    func dispatchRequiresCompletedApproval(decision: EditReviewAdmission.Decision) async throws {
        let gate = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: gate)
        detector.arm(initialCursor: .zero)
        let admitted = gate.admit(startMonitor: { { detector.isArmed } })
        try #require(admitted)
        let revision = try #require(gate.activeRevision)
        var admission = EditReviewAdmission()
        let json = #"""
        {"review_id":"0123456789abcdef0123456789abcdef","task_id":"task-1",
         "mode":"drive","target_app":"com.apple.TextEdit","editor_ref":1,
         "editor_label":"","editor_role":"AXTextArea",
         "command":{"cmd_id":"review-0123456789abcdef0123456789abcdef",
                    "kind":"type","args":{"text":"Example"}}}
        """#
        let review = try JSONDecoder().decode(EditReview.self, from: Data(json.utf8))
        let editor = AXEditorIdentity(pid: 101, scope: UUID(), window: 1, field: 2, focus: 2,
                                      selection: NSRange(location: 0, length: 0), text: "", writeAttribute: "AXValue")
        let deadline = ContinuousClock.now + (decision == .expired ? .milliseconds(150) : .seconds(30))
        var lease = AXEditLease(review: review, identity: editor, expires: deadline)
        let ticket = EditReviewAdmission.Ticket(reviewID: review.reviewID, taskID: review.taskID, generation: 1,
                                                revision: revision, deadline: deadline)
        let offered = admission.offer(ticket)
        try #require(offered)
        let pointer = ApprovalPointer(detector: detector, window: 42, overlay: nil) {}
        var outcome: EditReviewAdmission.Decision?
        if decision == .decline {
            pointer.cancel()
            outcome = admission.resolve(ticket, allow: false, generation: 1, revision: revision)
        } else {
            pointer.allow(deadline: deadline) { allowed in
                outcome = admission.resolve(ticket, allow: allowed, generation: 1, revision: gate.activeRevision)
            }
            #expect(detector.reviewPending)
            #expect(!gate.commitWrite())
            await pointer.waiter?.value
        }
        withExtendedLifetime(pointer) {}
        #expect(outcome == decision)
        #expect(!detector.reviewPending)
        if outcome == .approve {
            let accepted = lease.approve(review, current: editor)
            try #require(accepted)
        }
        // Try the same action even after a negative reply.
        let wrote = lease.permits(review.command, mode: .drive, bundle: review.targetApp, current: editor)
            && gate.commitWrite()
        #expect(wrote == (decision == .approve))
        #expect(gate.hasUnresolvedWrite == wrote)
    }

    @Test(arguments: [false, true])
    func revalidateAfterMovement(targetChanged: Bool) async throws {
        let gate = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: gate)
        detector.arm(initialCursor: .zero)
        let admitted = gate.admit(startMonitor: { { detector.isArmed } })
        try #require(admitted)
        let revision = try #require(gate.activeRevision)
        var admission = EditReviewAdmission()
        let ticket = EditReviewAdmission.Ticket(reviewID: "review", taskID: "task", generation: 1,
                                                revision: revision, deadline: .now + .seconds(30))
        let offered = admission.offer(ticket)
        try #require(offered)
        var shown = 0, replies = 0, writes = 0
        let pointer = ApprovalPointer(detector: detector, window: 84, overlay: nil) { shown += 1 }
        detector.observeMouseMove(to: CGPoint(x: 50, y: 10))
        @MainActor final class Target { var generation = 1 }
        let target = Target()
        pointer.allow(deadline: ticket.deadline) { approved in
            replies += 1
            if admission.resolve(ticket, allow: approved, generation: target.generation,
                                 revision: gate.activeRevision) == .approve, gate.commitWrite() {
                writes += 1
            }
        }
        pointer.allow(deadline: ticket.deadline) { _ in Issue.record("Duplicate reply") }
        #expect(!gate.commitWrite())
        // Deliver motion and any target replacement before the waiter can resume.
        detector.observeMouseMove(to: CGPoint(x: 200, y: 20))
        if targetChanged { target.generation += 1 }
        #expect(!gate.commitWrite())
        await pointer.waiter?.value
        withExtendedLifetime(pointer) {}
        #expect(shown == 1 && replies == 1)
        #expect(writes == (targetChanged ? 0 : 1))
    }

    @Test(arguments: [false, true])
    func cancelledOrExpired(cancel: Bool) async throws {
        let detector = HumanTakeoverDetector { _ in }
        detector.arm(initialCursor: .zero)
        let pointer = ApprovalPointer(detector: detector, window: 84, overlay: nil) {}
        detector.observeMouseMove(to: CGPoint(x: 55, y: 22))
        var replies: [Bool] = []
        let deadline = ContinuousClock.now + (cancel ? .seconds(30) : .milliseconds(150))
        pointer.allow(deadline: deadline) { replies.append($0) }
        #expect(detector.reviewPending)
        if cancel { pointer.cancel() }
        await pointer.waiter?.value
        #expect(!detector.reviewPending)
        withExtendedLifetime(pointer) {}
        #expect(replies == (cancel ? [] : [false]))
    }
}
