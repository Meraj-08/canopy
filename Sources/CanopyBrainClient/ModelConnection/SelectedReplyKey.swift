import Foundation

/// One Use approval for a fixed test sentence. Revoke on selection, privacy,
/// key replacement, deletion or session change. Never authorizes subsequent task requests.
public final class SelectedReplyKey: @unchecked Sendable {
    private let lock = NSLock()
    private var consumed = false
    private var revoked = false
    private let session: UUID
    private let model: PlannerModelSelection
    private let account: ModelReplyAccount
    private let keychainAccount: String
    private let approvedRevision: UUID?
    private let secrets: any SecretStoring
    private let root: URL
    private let consent: ModelReplyConsent
    private var active: ModelReplyCheckService?

    public init?(repoRoot: URL, model: PlannerModelSelection, sessionID: UUID,
                 localOnly: Bool, consent: ModelReplyConsent?, remainingUSD: Double,
                 secrets: any SecretStoring) {
        guard !localOnly, let account = ModelReplyAccount(provider: model.routeID),
              PlannerModelSelection(providerSpec: model.providerSpec) == model,
              let consent, consent.model == model, (account == .compatible) == (consent.compatible != nil),
              consent.compatible == nil || consent.compatible?.selection == model,
              consent.recipient == (consent.compatible?.recipient ?? account.recipient),
              consent.useApproved, consent.sharingApproved, consent.billingApproved,
              remainingUSD.isFinite, consent.maxSpendUSD.isFinite,
              consent.maxSpendUSD > 0, consent.maxSpendUSD <= remainingUSD,
              let plan = try? BrainProcessManager.makeLaunchPlan(repoRoot: repoRoot),
              plan.executablePath != "/usr/bin/env" else { return nil }
        self.root = repoRoot
        self.consent = consent
        self.session = sessionID
        self.model = model
        self.account = account
        self.secrets = secrets
        keychainAccount = consent.compatible?.keychainAccount ?? account.rawValue
        self.approvedRevision = secrets.keyRevision(for: keychainAccount)
    }

    public func revoke() {
        let service = lock.withLock {
            revoked = true
            return active
        }
        if let service { Task { await service.cancel() } }
    }

    public func check() async throws -> ModelReplyProof {
        let service = ModelReplyCheckService(repoRoot: root, keyRevision: { [secrets] in
            secrets.keyRevision(for: $0)
        }, configureAPI: configureAPI)
        try lock.withLock {
            guard !revoked, !consumed, active == nil else { throw ModelReplyCheckError.rejected("auth_required") }
            active = service
        }
        defer { lock.withLock { active = nil; consumed = true } }
        let proof = try await service.check(model, sessionID: session, localOnly: false, consent: consent)
        guard !Task.isCancelled, lock.withLock({ !revoked }), proof.sessionID == session, proof.model == model else {
            throw ModelReplyCheckError.rejected("cancelled", reservedUSD: proof.reservedUSD)
        }
        return proof
    }

    private var configureAPI: ModelReplyCheckService.ConfigureAPI {
        { [self] request, supply in
            let denied = ModelReplyCheckError.rejected("auth_required")
            guard !Task.isCancelled, request.model == model, request.account == account,
                  request.sessionID == session, request.compatible == consent.compatible else { throw denied }
            try lock.withLock {
                guard !consumed, !revoked else { throw denied }
                consumed = true
            }
            // A slow store lookup must not block revocation. Never propagate
            // store errors or include account values in diagnostics.
            guard approvedRevision == secrets.keyRevision(for: keychainAccount),
                  let key = try? secrets.getSecret(for: keychainAccount),
                  approvedRevision == secrets.keyRevision(for: keychainAccount),
                  !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw denied }
            try lock.withLock {
                guard !revoked, !Task.isCancelled else { throw denied }
                try supply(request, key)
            }
        }
    }
}
