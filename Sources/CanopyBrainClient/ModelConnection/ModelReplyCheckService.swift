import Foundation

/// Only reviewed text APIs have a stored account for this check.
public enum ModelReplyAccount: String, Sendable {
    case openai = "OPENAI_API_KEY"
    case anthropic = "ANTHROPIC_API_KEY"
    case gemini = "GEMINI_API_KEY"

    public init?(provider: String) {
        switch provider {
        case "openai": self = .openai
        case "anthropic": self = .anthropic
        case "gemini": self = .gemini
        default: return nil
        }
    }

    var recipient: String {
        switch self {
        case .openai: "OpenAI"
        case .anthropic: "Anthropic"
        case .gemini: "Google"
        }
    }
}

/// The launcher returns this exact request after authorizing only its account.
public struct ModelReplyAuthorization: Sendable, Equatable {
    public let model: PlannerModelSelection
    public let account: ModelReplyAccount
    public let sessionID, requestID: UUID
}

/// Sharing approval covers only the fixed test sentence. The app retains
/// sendNamesAndText separately. Neither setting adds task or screen input.
public struct ModelReplyConsent: Sendable {
    public let model: PlannerModelSelection
    public let recipient: String
    public let useApproved, sharingApproved, billingApproved: Bool
    public let maxSpendUSD: Double

    public init(model: PlannerModelSelection, recipient: String, useApproved: Bool,
                sharingApproved: Bool, billingApproved: Bool, maxSpendUSD: Double) {
        self.model = model
        self.recipient = recipient
        self.useApproved = useApproved
        self.sharingApproved = sharingApproved
        self.billingApproved = billingApproved
        self.maxSpendUSD = maxSpendUSD
    }
}

public struct ModelReplyProof: Sendable, Equatable {
    public let model: PlannerModelSelection
    public let sessionID: UUID
}

public enum ModelReplyCheckError: Error, Equatable {
    case rejected(String)
}

private struct ReplyRequest: Encodable, Sendable {
    struct Consent: Encodable, Sendable {
        let model, recipient: String
        let use, sharing, billing: Bool
        let max_usd: Double
    }
    let request_id, session_id: UUID
    let model: String
    let local_only, verified_local: Bool
    let consent: Consent?
}

private struct ReplyResult: Decodable {
    let schema_version: Int
    let request_id, session_id: UUID
    let model, code: String
}

/// One instance per settings/onboarding context. Cancel on selection, privacy or
/// session changes. Compare both proof fields again before updating the UI.
public actor ModelReplyCheckService {
    public typealias ConfigureAPI = @Sendable (ModelReplyAuthorization, Process) throws -> ModelReplyAuthorization
    private let root: URL
    private let configureAPI: ConfigureAPI?
    private var active: Task<Data, Error>?
    private var current: UUID?

    /// The host can authorize the single selected API on the isolated process.
    /// Discovery, local models and subscription tools never invoke this hook.
    public init(repoRoot: URL, configureAPI: ConfigureAPI? = nil) {
        root = repoRoot
        self.configureAPI = configureAPI
    }

    public func cancel() {
        current = nil
        active?.cancel()
        active = nil
    }

    public func check(_ model: PlannerModelSelection, sessionID: UUID, localOnly: Bool,
                      consent: ModelReplyConsent? = nil, verifiedLocal: Bool = false) async throws -> ModelReplyProof {
        cancel()
        try Task.checkCancellation()
        let account = ModelReplyAccount(provider: model.routeID)
        let plans = ["codex-app-server": "OpenAI", "grok-acp": "xAI", "antigravity-acp": "Google"]
        let recipient = account?.recipient ?? plans[model.routeID]
        let local = ["ollama", "lmstudio", "vllm"].contains(model.routeID)
        guard PlannerModelSelection(providerSpec: model.providerSpec) == model,
              local || recipient != nil else { throw ModelReplyCheckError.rejected("unsupported") }
        let approval: ReplyRequest.Consent?
        if local {
            guard verifiedLocal, !model.modelID.lowercased().contains("cloud") else {
                throw ModelReplyCheckError.rejected("local_unverified")
            }
            approval = nil
        } else {
            guard !localOnly, let consent, consent.model == model, consent.recipient == recipient,
                  consent.useApproved, consent.sharingApproved, consent.billingApproved else {
                throw ModelReplyCheckError.rejected("consent_required")
            }
            guard consent.maxSpendUSD.isFinite, consent.maxSpendUSD > 0 else {
                throw ModelReplyCheckError.rejected("budget_exceeded")
            }
            approval = .init(model: model.providerSpec, recipient: consent.recipient,
                             use: true, sharing: true, billing: true, max_usd: consent.maxSpendUSD)
        }
        let id = UUID()
        let request = ReplyRequest(request_id: id, session_id: sessionID, model: model.providerSpec,
                                   local_only: localOnly, verified_local: local && verifiedLocal, consent: approval)
        current = id
        let task = Task.detached(priority: .userInitiated) { [root, configureAPI] in
            try await ModelConnectionService.run(request, root: root, module: "canopy_brain.connection_reply") { process in
                guard let account else { return }
                let authorization = ModelReplyAuthorization(model: model, account: account,
                                                          sessionID: sessionID, requestID: id)
                // Validate names only. The launcher owns the store and all secret handling.
                guard let configureAPI, let baseline = process.environment?.keys,
                      let receipt = try? configureAPI(authorization, process), receipt == authorization,
                      let configured = process.environment?.keys,
                      Set(configured) == Set(baseline).union([account.rawValue]) else {
                    throw ModelReplyCheckError.rejected("auth_required")
                }
            }
        }
        active = task
        defer { if current == id { active = nil; current = nil } }
        let outcome = await withTaskCancellationHandler {
            await task.result
        } onCancel: { task.cancel() }
        try Task.checkCancellation()
        guard current == id else { throw CancellationError() }
        let data = try outcome.get()
        guard let result = try? JSONDecoder().decode(ReplyResult.self, from: data),
              result.schema_version == 1, result.request_id == id, result.session_id == sessionID,
              result.model == model.providerSpec else { throw ModelConnectionError.invalidReport }
        guard result.code == "answered" else {
            let known = ["unsupported", "local_unverified", "consent_required", "price_unknown", "budget_exceeded",
                         "quota_exhausted", "quota_unknown", "auth_required", "billing_unverified",
                         "key_override_unknown", "offline"]
            throw ModelReplyCheckError.rejected(known.contains(result.code) ? result.code : "unverified")
        }
        try Task.checkCancellation()
        return ModelReplyProof(model: model, sessionID: sessionID)
    }
}
