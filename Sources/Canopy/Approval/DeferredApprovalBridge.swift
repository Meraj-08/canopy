#if DEBUG
import CanopyBrainClient
import Foundation

/// One isolated command pair, owned by the test connection. No live panel,
/// microphone, app adapter or general executor can install this route.
@MainActor
final class DeferredApprovalBridge {
    struct Snapshot: Equatable {
        let context: ApprovalSession.Context
        let taskID: String
        let field: Data
        let selection: NSRange

        var matchesSelection: Bool {
            guard !taskID.isEmpty, selection.location != NSNotFound, selection.location >= 0,
                  selection.length >= 0, let text = String(data: field, encoding: .utf8),
                  selection.location <= text.utf16.count,
                  selection.length <= text.utf16.count - selection.location,
                  let range = Range(selection, in: text) else { return false }
            switch context.classification?.kind {
            case .type: return range.isEmpty
            case .replace(.some(let before)): return !range.isEmpty && Data(text[range].utf8) == before
            default: return false
            }
        }
    }

    private let original: Snapshot
    private let current: () -> Snapshot?
    private let authority: LiveExecutionAuthority
    private let commands: DeferredCommandProbe
    private(set) var review: ApprovalSession?
    private(set) var request: UUID?
    private var closed = false
    private var completing = false
    private var prepared: DesktopAction?
    private var refreshedQuestion: UUID?
    private var usedQuestions = Set<UUID>()
    private var result: DesktopResult?

    init(original: Snapshot, current: @escaping () -> Snapshot?, authority: LiveExecutionAuthority,
         commands: DeferredCommandProbe) {
        self.original = original
        self.current = current
        self.authority = authority
        self.commands = commands
    }

    private func check() -> ApprovalSession.Context? {
        guard !closed, !Task.isCancelled, current() == original,
              authority.activeRevision == original.context.revision, !closed, !Task.isCancelled else { return nil }
        return original.context
    }

    /// Invoked only for a native Wait. Never reinterpret a refusal as Wait.
    func deferOriginal(_ action: DesktopAction, raw: DesktopResult, mode: ApprovalSession.Review,
                       wallTime: @escaping () -> Double = { Date().timeIntervalSince1970 },
                       now: @escaping () -> ContinuousClock.Instant = { .now }) -> Bool {
        let context = original.context
        guard review == nil, !closed else { return false }
        guard mode != .handoff, context.isBound, check() != nil,
              context.classification?.permitsReview(of: context.card, contents: context.contents) == true,
              original.matchesSelection, action.id == context.command,
              action.permit?.permitID == context.permit, action.permit?.sessionID == context.session,
              action.permit?.targetApp == context.target.bundleID,
              DeferredCommandProbe.content(of: action) == context.action,
              action.args.text.map({ Data($0.utf8) }) == context.contents,
              raw.isCleanUnsentResult, commands.retire(action, question: context.question, raw: raw) else {
            withdraw()
            return false
        }
        let settlement = ApprovalSession.Settlement(owner: context)
        guard settlement.accept(.deferred(raw)),
              let session = ApprovalSession(reviewing: context, mode: mode, settlement: settlement,
                current: { [weak self] in self?.check() },
                requestFresh: { [weak self] _, id in self?.request = id }, wallTime: wallTime, now: now,
                decision: { [weak self] _, answer in self?.decided(answer) }) else {
            withdraw()
            return false
        }
        review = session
        session.becameVisible()
        guard let id = session.responseID else { withdraw(); return false }
        session.respond("wait", for: id)
        return session.isWaiting && !closed
    }

    struct Binding: Codable, Equatable {
        let session, task, command, permit: String
        let question: UUID
    }

    /// The injected owner echoes the accepted binding after its correlated
    /// observation. Neither an old callback nor Continue requests a permit.
    func refreshed(_ accepted: Binding, question: UUID) -> Bool {
        let c = original.context
        guard let review, review.isWaiting, let id = review.responseID, !usedQuestions.contains(question),
              question != c.question, accepted == Binding(session: c.session, task: original.taskID,
                  command: c.command, permit: c.permit, question: c.question) else { return false }
        usedQuestions.insert(question)
        refreshedQuestion = question
        review.respond("continue", for: id)
        return !closed && !review.isWaiting && request == nil
    }

    /// Consume the signed command after pacing, before asking the Brain
    /// owner for its final one-use check. No simulated effect yet.
    func prepare(_ action: DesktopAction, for id: UUID, question: UUID) -> Bool {
        guard !closed, !completing, id == request, refreshedQuestion == question,
              let review else { return false }
        completing = true
        guard review.tick() != nil, !closed, commands.validate(action, task: original.taskID, question: question, request: id),
              commands.ready(action, on: authority) else {
            withdraw()
            return false
        }
        prepared = action
        return true
    }

    func complete(_ decision: DeferredCommandProbe.Decision?) -> DesktopResult? {
        guard !closed, let id = request, let action = prepared, let review else { return nil }
        prepared = nil
        request = nil
        guard commands.accept(decision) else {
            withdraw()
            return nil
        }
        review.complete(id, action: original.context, permit: action.permit) { [commands, authority] _, _ in
            commands.ready(action, on: authority)
        }
        if !closed { withdraw() }
        return result
    }

    private func decided(_ answer: ApprovalAnswer) {
        guard !closed else { return }
        if answer == .allowed, completing, check() != nil {
            result = commands.finish()
        } else {
            commands.close()
        }
        closed = true
        request = nil
    }

    func withdraw() {
        guard !closed else { return }
        closed = true
        request = nil
        review?.withdraw(ifOwnedBy: original.context)
        commands.close()
    }
}
#endif
