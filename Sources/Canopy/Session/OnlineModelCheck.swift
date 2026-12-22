import CanopyBrainClient
import Foundation

/// One fixed-sentence approval from the host. Status checks and task-text
/// choices cannot manufacture this approval or increase its spend limit.
@MainActor
final class OnlineModelCheck {
    private let root: URL
    private let consent: ModelReplyConsent
    private let remainingUSD: Double
    private let revision: UUID
    private weak var session: LiveSessionController?
    private var consumed = false

    init(root: URL, session: LiveSessionController, consent: ModelReplyConsent, remainingUSD: Double) {
        self.root = root
        self.session = session
        self.consent = consent
        self.remainingUSD = remainingUSD
        revision = session.sharingRevision
    }

    private func withinBudget(_ session: LiveSessionController) -> Bool {
        let saved = session.defaults.object(forKey: "canopy.maxSpendUSD") == nil
            ? session.maxUSD : session.defaults.double(forKey: "canopy.maxSpendUSD")
        return saved.isFinite && session.maxUSD.isFinite && remainingUSD.isFinite &&
            consent.maxSpendUSD.isFinite && consent.maxSpendUSD > 0 &&
            consent.maxSpendUSD <= min(saved, session.maxUSD, remainingUSD)
    }

    func check(_ model: PlannerModelSelection, id: UUID, for owner: LiveSessionController) async throws -> ModelReplyProof {
        try Task.checkCancellation()
        guard !consumed else { throw CancellationError() }
        consumed = true
        guard let session, session === owner, session.sharingRevision == revision,
              session.canShareText(with: model), model == consent.model,
              ModelTextChoice.company(for: model) == consent.recipient,
              consent.useApproved, consent.sharingApproved, consent.billingApproved,
              withinBudget(session),
              !session.isRunning, !session.liveEnabled else {
            throw ModelReplyCheckError.rejected("consent_required")
        }
        session.pendingReply?.cancel()
        let job = Task {
            try Task.checkCancellation()
            guard session.sharingRevision == revision, session.canShareText(with: model),
                  withinBudget(session) else { throw CancellationError() }
            if ModelReplyAccount(provider: model.routeID) != nil {
                guard let supplier = SelectedReplyKey(repoRoot: root, model: model, sessionID: id,
                    localOnly: session.plannerLocalOnly, consent: consent, remainingUSD: remainingUSD,
                    secrets: session.keychain) else { throw ModelReplyCheckError.rejected("auth_required") }
                return try await withTaskCancellationHandler {
                    try await supplier.check()
                } onCancel: { supplier.revoke() }
            }
            return try await ModelReplyCheckService(repoRoot: root).check(model, sessionID: id,
                localOnly: session.plannerLocalOnly, consent: consent)
        }
        session.pendingReply = job
        defer { if session.pendingReply == job { session.pendingReply = nil } }
        let proof = try await withTaskCancellationHandler {
            try await job.value
        } onCancel: { job.cancel() }
        try Task.checkCancellation()
        guard session.pendingReply == job, !job.isCancelled, session.sharingRevision == revision,
              session.canShareText(with: model), proof.sessionID == id, proof.model == model,
              withinBudget(session) else { throw CancellationError() }
        return proof
    }
}
