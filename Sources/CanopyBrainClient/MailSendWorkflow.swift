import CryptoKit
import Foundation

/// Complete local observations only. Unreadable fields (including hidden Bcc or
/// attachments) must make the entire observation unavailable.
struct MailEnvelope: Encodable {
    struct Attachment: Encodable {
        var name: String
        var contents: Data
    }

    var account, from: String
    var to, cc, bcc: [String]
    var subject, body: String
    var attachments: [Attachment]

    // Bind exact bytes, ordered recipient groups and file contents. Swift String
    // equality alone would also accept canonically equivalent Unicode edits.
    var fingerprint: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self) else { return nil }
        return SHA256.hash(data: data).hexString
    }

    var review: String? {
        let recipients = to + cc + bcc
        guard !recipients.isEmpty,
              ([account, from] + recipients + attachments.map(\.name)).allSatisfy({
                  !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else { return nil }
        let files = attachments.map {
            "\($0.name.debugDescription) (\($0.contents.count) bytes, SHA256 \(SHA256.hash(data: $0.contents).hexString))"
        }
        return """
        Account \(account.debugDescription)
        From \(from.debugDescription)
        To \(to)
        Cc \(cc)
        Bcc \(bcc)
        Subject \(subject.debugDescription)
        Body \(body.debugDescription)
        Attachments \(files.isEmpty ? "none" : files.joined(separator: ", "))
        """
    }
}

private extension SHA256.Digest {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

struct MailSentReceipt {
    let id: UUID
    let draftID: UUID
    let envelope: MailEnvelope

    static func provesSend(before: [Self], after: [Self], draftID: UUID, fingerprint: String) -> Bool {
        let old = Set(before.map(\.id))
        guard old.count == before.count, Set(after.map(\.id)).count == after.count,
              !before.contains(where: { $0.draftID == draftID }) else { return false }
        let candidates = after.filter {
            $0.draftID == draftID || (!old.contains($0.id) && $0.envelope.fingerprint == fingerprint)
        }
        guard candidates.count == 1, let receipt = candidates.first else { return false }
        return !old.contains(receipt.id) && receipt.draftID == draftID && receipt.envelope.fingerprint == fingerprint
    }
}

#if DEBUG
/// No native adapter or write callback. The fixture supplies an independent,
/// complete Sent readback, including nil for unavailable proof.
@MainActor
final class OfflineMailDraft {
    let id = UUID()
    var envelope: MailEnvelope? { didSet { revision &+= 1 } }
    var sent: [MailSentReceipt]? = [] { didSet { revision &+= 1 } }
    var afterSend: [MailSentReceipt]?
    private(set) var revision: UInt64 = 0
    private(set) var attempts = 0

    init(_ envelope: MailEnvelope) { self.envelope = envelope }

    fileprivate func submit() {
        attempts += 1
        envelope = nil
        sent = afterSend
    }
}

extension MailWorkflow where Handle == Int {
    func simulateSend(_ action: DesktopAction, draft: OfflineMailDraft, authority: LiveExecutionAuthority,
                      repeated: Bool, pace: CursorSpeedPreset, sleep: (Duration) async throws -> Void,
                      risk: () -> ActionRisk,
                      confirm: @escaping @MainActor (ActionConfirmation, @escaping @MainActor () -> Bool) async -> Bool) async -> DesktopResult {
        let args = action.args
        guard action.kind == "mail", args.operation == "send", args.review == "required",
              action.element == nil, !args.hasRepeat, !repeated, authority.mode == .drive,
              args.value == nil, args.keys == nil, args.app == nil, args.position == nil,
              args.button == nil, args.expect == nil, args.x == nil, args.y == nil, args.dx == nil,
              args.dy == nil, args.count == nil, args.ms == nil, args.modifiers == nil,
              args.dest_app == nil, args.display == nil, args.dest_display == nil, args.canvas_op == nil,
              args.points == nil, args.save_stamp == nil, args.everydayFields.allSatisfy({ $0 == nil }),
              let turn = authority.activeRevision, !authority.hasUnresolvedWrite,
              current(), grounded(), selectionReady(), draft.attempts == 0,
              let envelope = draft.envelope, let detail = envelope.review, let fingerprint = envelope.fingerprint,
              args.target == draft.id.uuidString, args.text == fingerprint,
              let before = draft.sent, Set(before.map(\.id)).count == before.count,
              !before.contains(where: { $0.draftID == draft.id }) else {
            return .refused("A fresh, complete Mail draft and Sent history are required.")
        }
        let decision = risk()
        guard case .ask = decision else { return .refused("Mail requires final approval.") }
        let revision = draft.revision
        let generation = reviewState.generation
        let valid: @MainActor () -> Bool = {
            authority.activeRevision == turn && !Task.isCancelled &&
                self.reviewState.generation == generation && self.current() && self.grounded() &&
                self.selectionReady() && draft.revision == revision && draft.attempts == 0
        }
        return await GeneralAction.perform(action, authority: authority, risk: decision,
            pace: pace, sleep: sleep, confirm: { reason in
                guard valid() else { return false }
                return await confirm(.init(app: "Mail", title: "Simulate sending this message?",
                    detail: detail, reason: reason, mailPlan: true), valid)
            }, selectionMatches: valid, selectionReady: selectionReady, current: current,
            recheck: risk, requireVerification: true, grounded: grounded,
            precommit: { valid() ? nil : .refused("The Mail draft changed.") },
            write: {
                draft.submit()
                return .delivered
            }, effect: {
                guard let after = draft.sent, MailSentReceipt.provesSend(before: before, after: after,
                    draftID: draft.id, fingerprint: fingerprint) else { return .none }
                return .verified("Offline Mail simulation verified one new matching Sent receipt.")
            }, evidence: "", timing: .init(settle: .zero))
    }
}
#endif
