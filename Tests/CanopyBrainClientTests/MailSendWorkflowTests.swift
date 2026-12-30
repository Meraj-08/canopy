#if DEBUG
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct MailSendWorkflowTests {
    private var message: MailEnvelope {
        .init(account: "Work", from: "me@example.invalid", to: ["a@example.invalid", "b@example.invalid"],
              cc: ["c@example.invalid"], bcc: ["d@example.invalid"], subject: "Café", body: "One\nTwo",
              attachments: [.init(name: "file.txt", contents: Data([1, 2]))])
    }

    private func receipt(_ draft: OfflineMailDraft, _ envelope: MailEnvelope? = nil,
                         id: UUID = UUID()) -> MailSentReceipt {
        .init(id: id, draftID: draft.id, envelope: envelope ?? message)
    }

    private func run(_ app: SyntheticMail, _ draft: OfflineMailDraft, attach: Bool = true,
                     review: String = "required") async throws -> DesktopResult {
        if attach { app.executor.isolatedMail?.offlineDraft = draft }
        let args = ["operation": "send", "target": draft.id.uuidString,
                    "text": try #require(message.fingerprint), "review": review]
        let action = try NativeGateTests().signed("mail", args: args, bundle: "com.apple.mail", id: UUID().uuidString)
        #expect(MailRequest(action) == nil)
        return await app.executor.execute(action, sessionID: "ss", mode: .drive, grant: app.grant)
    }

    @Test func uniqueNewSentReceiptAfterFinalReview() async throws {
        let app = try SyntheticMail(), draft = OfflineMailDraft(message)
        let old = receipt(OfflineMailDraft(message))
        draft.sent = [old]
        draft.afterSend = [old, receipt(draft)]
        let result = try await run(app, draft)
        #expect(result.ok && result.verified && result.approved)
        #expect(result.dispatchCertainty == .observedEffect)
        #expect(result.evidence.contains("simulation") && !result.evidence.contains("@"))
        #expect(app.questions.count == 1 && app.writes.isEmpty && draft.attempts == 1)
        let question = try #require(app.questions.first)
        #expect(question.category == .send && question.mailPlan)
        for field in ["Work", "me@", "To", "a@", "b@", "Cc", "c@", "Bcc", "d@", "Café", "One\\nTwo", "file.txt", "2 bytes"] {
            #expect(question.detail.contains(field))
        }
        draft.envelope = message
        #expect(try await !run(app, draft).ok)
        #expect(draft.attempts == 1 && app.questions.count == 1)
    }

    private var edits: [(inout MailEnvelope) -> Void] {
        [{ $0.account = "Personal" }, { $0.from = "other@example.invalid" },
         { $0.to.removeLast() }, { $0.cc = [] }, { $0.bcc.append("x@example.invalid") },
         { $0.subject = "Cafe\u{301}" }, { $0.body += " " }, { $0.attachments = [] },
         { $0.attachments[0].name = "new.txt" }, { $0.attachments[0].contents = Data([2, 1]) }]
    }

    @Test func changesOrManualSendWithdrawPendingApprovalEvenIfRestored() async throws {
        for edit in edits + [{ _ in }] {
            let app = try SyntheticMail(), draft = OfflineMailDraft(message)
            var changed = message
            edit(&changed)
            let manual = changed.fingerprint == message.fingerprint
            var asked = false
            app.executor.confirmAction = { _, valid in
                asked = true
                #expect(valid())
                if manual { draft.sent = [receipt(draft)] } else { draft.envelope = changed }
                #expect(!valid())
                draft.envelope = message
                #expect(!valid())
                return true
            }
            let result = try await run(app, draft)
            #expect(asked && !result.ok && !result.approved && result.dispatchCertainty == .notSent)
            #expect(draft.attempts == 0 && !app.authority.hasUnresolvedWrite)
        }
    }

    @Test func missingAmbiguousStaleOrMismatchedProofFencesResend() async throws {
        let draft = OfflineMailDraft(message), old = receipt(OfflineMailDraft(message))
        let good = receipt(draft)
        var histories: [[MailSentReceipt]?] = [nil, [], [old], [good, good], [good, receipt(draft)],
            [receipt(draft, id: old.id)], [receipt(OfflineMailDraft(message))],
            [good, receipt(OfflineMailDraft(message))]]
        for edit in edits {
            var changed = message
            edit(&changed)
            histories.append([receipt(draft, changed)])
        }
        for history in histories {
            let app = try SyntheticMail(), fixture = OfflineMailDraft(message)
            fixture.sent = [old]
            fixture.afterSend = history?.map {
                .init(id: $0.id, draftID: $0.draftID == draft.id ? fixture.id : $0.draftID, envelope: $0.envelope)
            }
            let result = try await run(app, fixture)
            #expect(!result.ok && !result.verified && !result.retryable && result.evidence.isEmpty)
            #expect(result.dispatchCertainty == .possiblySent && app.authority.hasUnresolvedWrite)
            fixture.envelope = message
            #expect(try await !run(app, fixture).ok)
            #expect(fixture.attempts == 1 && app.questions.count == 1)
        }
    }

    @Test func changeAfterApprovalStillStopsBeforeCommit() async throws {
        for replace in [false, true] {
            let app = try SyntheticMail(), draft = OfflineMailDraft(message)
            app.executor.actionPace = .calm
            app.executor.paceSleep = { [weak app] _ in
                if replace { app?.executor.isolatedMail?.offlineDraft = OfflineMailDraft(message) }
                else { draft.sent = [receipt(draft)] }
            }
            let result = try await run(app, draft)
            #expect(app.questions.count == 1 && draft.attempts == 0)
            #expect(!result.ok && !result.approved && result.dispatchCertainty == .notSent)
        }
    }

    @Test func noImplicitApprovalOrLiveFallback() async throws {
        for scenario in ["decline", "disabled", "consent", "review", "stale", "manual", "unknown", "unattached"] {
            let app = try SyntheticMail(), draft = OfflineMailDraft(message)
            switch scenario {
            case "decline": app.onReview = { _ in false }
            case "disabled": app.executor.confirmAction = nil
            case "consent": app.executor.generalConsent = { false }
            case "stale": draft.envelope?.body += "changed"
            case "manual": draft.sent = [receipt(draft)]
            case "unknown": draft.sent = nil
            default: break
            }
            let result = try await run(app, draft, attach: scenario != "unattached",
                                       review: scenario == "review" ? "optional" : "required")
            #expect(!result.ok && !result.approved && result.dispatchCertainty == .notSent)
            #expect(draft.attempts == 0 && app.writes.isEmpty)
            #expect(app.questions.count == (scenario == "decline" ? 1 : 0))
        }
    }
}
#endif
