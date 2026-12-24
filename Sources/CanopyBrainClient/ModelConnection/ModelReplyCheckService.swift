import Foundation

/// Only reviewed text APIs have a stored account for this check.
public enum ModelReplyAccount: String, Sendable {
    case deepseek = "DEEPSEEK_API_KEY"
    case compatible = "CANOPY_COMPATIBLE_API_KEY"
    case openai = "OPENAI_API_KEY"
    case anthropic = "ANTHROPIC_API_KEY"
    case gemini = "GEMINI_API_KEY"

    public init?(provider: String) {
        switch provider {
        case "deepseek": self = .deepseek
        case "compatible": self = .compatible
        case "openai": self = .openai
        case "anthropic": self = .anthropic
        case "gemini": self = .gemini
        default: return nil
        }
    }

    var recipient: String {
        switch self {
        case .deepseek: "DeepSeek"
        case .compatible: "" // Requires the specific server below.
        case .openai: "OpenAI"
        case .anthropic: "Anthropic"
        case .gemini: "Google"
        }
    }
}

/// The launcher supplies this exact request after authorizing only its account.
public struct ModelReplyAuthorization: Sendable, Equatable {
    public let model: PlannerModelSelection
    public let account: ModelReplyAccount
    public let sessionID, requestID: UUID
    public internal(set) var compatible: CompatibleServer? = nil
}

/// Sharing approval covers only the fixed test sentence. The app retains
/// sendNamesAndText separately. Neither setting adds task or screen input.
public struct ModelReplyConsent: Sendable {
    public let model: PlannerModelSelection
    public let recipient: String
    public let useApproved, sharingApproved, billingApproved: Bool
    public let maxSpendUSD: Double
    public let compatible: CompatibleServer?

    public init(model: PlannerModelSelection, recipient: String, useApproved: Bool,
                sharingApproved: Bool, billingApproved: Bool, maxSpendUSD: Double,
                compatible: CompatibleServer? = nil) {
        self.model = model
        self.recipient = recipient
        self.useApproved = useApproved
        self.sharingApproved = sharingApproved
        self.billingApproved = billingApproved
        self.maxSpendUSD = maxSpendUSD
        self.compatible = compatible
    }
}

public struct ModelReplyProof: Sendable, Equatable {
    public let model: PlannerModelSelection
    public let sessionID: UUID
    var keyRevision: UUID? = nil
    /// Conservative amount to count against the API spending limit.
    public internal(set) var reservedUSD: Double = 0
    /// Catalog cost of reported usage, not an invoice or a refund of the reservation.
    public internal(set) var usageUSD: Double? = nil
    public var usageDifferenceUSD: Double? { usageUSD.map { $0 - reservedUSD } }
    public internal(set) var compatible: CompatibleServer? = nil
}

public enum ModelReplyCheckError: LocalizedError, Equatable {
    case rejected(String, reservedUSD: Double = 0)
    case toolsUnverified(ModelAccountCheck)

    public var code: String {
        switch self {
        case .rejected(let code, _): code
        case .toolsUnverified: "tools_unverified"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .toolsUnverified(let plan):
            let name = switch plan {
            case .codex: "Codex"
            case .antigravity: "Gemini via Antigravity"
            case .grok: "Grok"
            }
            return "Canopy can't yet confirm that \(name)'s own tools are off"
        case .rejected("timeout", _): return ModelConnectionError.timedOut.errorDescription
        default: return nil
        }
    }

    public var reservedUSD: Double {
        switch self {
        case .rejected(_, let amount): amount
        case .toolsUnverified: 0
        }
    }
}

struct InterruptedReply: Error {
    let output: Data
    let expired: Bool
}

private struct ReplyRequest: Encodable, Sendable {
    struct Consent: Encodable, Sendable {
        let model, recipient: String
        let use, sharing, billing: Bool
        let max_usd: Double?
    }
    let request_id, session_id: UUID
    let model: String
    let local_only, verified_local, reservation_notice: Bool
    let consent: Consent?
    let compatible: CompatibleServer?
}

private struct ReplyResult: Decodable {
    let schema_version: Int
    let request_id, session_id: UUID
    let model, code: String
    let reserved_usd, usage_usd: Double?
    let recipient: String?
}

/// One instance per settings/onboarding context. Cancel on key saves or deletions, selection, privacy or
/// session changes. Compare both proof fields again before updating the UI.
public actor ModelReplyCheckService {
    /// Validate the live grant and supply exactly one matching account value.
    /// The synchronous supplier cannot escape or change the helper process.
    public typealias ConfigureAPI = @Sendable (
        ModelReplyAuthorization, (ModelReplyAuthorization, String) throws -> Void
    ) throws -> Void
    private let root: URL
    private let helperTimeout: TimeInterval
    private let keyRevision: @Sendable (String) -> UUID?
    private let configureAPI: ConfigureAPI?
    private var active: Task<Data, Error>?
    private var current: UUID?

    /// The host can authorize the single selected API on the isolated process.
    /// Discovery, local models and subscription tools never invoke this hook.
    public init(repoRoot: URL, configureAPI: ConfigureAPI? = nil) {
        self.init(repoRoot: repoRoot, keyRevision: { _ in nil }, configureAPI: configureAPI)
    }

    public init(repoRoot: URL, keyRevision: @escaping @Sendable (String) -> UUID?,
                configureAPI: ConfigureAPI?) {
        self.init(repoRoot: repoRoot, helperTimeout: 55, keyRevision: keyRevision, configureAPI: configureAPI)
    }

    init(repoRoot: URL, helperTimeout: TimeInterval, keyRevision: @escaping @Sendable (String) -> UUID?,
         configureAPI: ConfigureAPI?) {
        root = repoRoot
        self.helperTimeout = helperTimeout
        self.keyRevision = keyRevision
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
        let server = consent?.compatible
        guard (account == .compatible) == (server != nil), server == nil || server?.selection == model else {
            throw ModelReplyCheckError.rejected("consent_required")
        }
        let recipient = server?.recipient ?? account?.recipient ?? ModelAccountCheck(rawValue: model.routeID)?.recipient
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
            if server?.priceKnown == false || (account == .deepseek &&
                ![HostedModel.deepSeekFlash.selection, HostedModel.deepSeekPro.selection].contains(model)) {
                throw ModelReplyCheckError.rejected("price_unknown")
            }
            guard account == nil || (consent.maxSpendUSD.isFinite && consent.maxSpendUSD > 0) else {
                throw ModelReplyCheckError.rejected("budget_exceeded")
            }
            approval = .init(model: model.providerSpec, recipient: consent.recipient,
                             use: true, sharing: true, billing: true, max_usd: account == nil ? nil : consent.maxSpendUSD)
        }
        let revision = account.flatMap { keyRevision(server?.keychainAccount ?? $0.rawValue) }
        let id = UUID()
        let request = ReplyRequest(request_id: id, session_id: sessionID, model: model.providerSpec,
                                   local_only: localOnly, verified_local: local && verifiedLocal,
                                   reservation_notice: account != nil, consent: approval, compatible: server)
        current = id
        let task = Task.detached(priority: .userInitiated) { [root, configureAPI, helperTimeout] in
            let authorization = account.map {
                ModelReplyAuthorization(model: model, account: $0, sessionID: sessionID, requestID: id, compatible: server)
            }
            return try await ModelConnectionService.run(
                request, root: root, module: "canopy_brain.connection_reply",
                authorization: authorization, configureAPI: configureAPI, timeout: helperTimeout
            )
        }
        active = task
        defer { if current == id { active = nil; current = nil } }
        let outcome = await withTaskCancellationHandler {
            await task.result
        } onCancel: { task.cancel() }
        let data: Data
        let interrupted: InterruptedReply?
        switch outcome {
        case .success(let output):
            data = output
            interrupted = nil
        case .failure(let stop as InterruptedReply):
            data = stop.output
            interrupted = stop
        case .failure(let error):
            try Task.checkCancellation()
            guard current == id else { throw CancellationError() }
            throw error
        }

        func validated(_ line: Data) throws -> ReplyResult {
            guard let result = try? JSONDecoder().decode(ReplyResult.self, from: line),
                  result.schema_version == 1, result.request_id == id, result.session_id == sessionID,
                  result.model == model.providerSpec, result.recipient == server?.recipient else { throw ModelConnectionError.invalidReport }
            let amount = result.reserved_usd ?? 0
            guard amount.isFinite, amount >= 0, amount <= (approval?.max_usd ?? 0) else {
                throw ModelConnectionError.invalidReport
            }
            return result
        }

        // API helpers flush a reservation before sending. Never add the
        // terminal result to the same reservation or treat it as a second call.
        let lines = data.split(separator: 0x0A, maxSplits: 1)
        guard let first = lines.first else { throw ModelConnectionError.invalidReport }
        let notice = try validated(first)
        let amount = notice.reserved_usd ?? 0
        if Task.isCancelled || current != id {
            if amount > 0 { throw ModelReplyCheckError.rejected("cancelled", reservedUSD: amount) }
            throw CancellationError()
        }
        if let interrupted {
            throw ModelReplyCheckError.rejected(interrupted.expired ? "timeout" : "unverified", reservedUSD: amount)
        }
        let result: ReplyResult
        if notice.code == "reserved" {
            guard amount > 0 else { throw ModelConnectionError.invalidReport }
            guard lines.count == 2, let final = try? validated(lines[1]), final.reserved_usd == amount else {
                throw ModelReplyCheckError.rejected("unverified", reservedUSD: amount)
            }
            result = final
        } else {
            guard lines.count == 1, account == nil || notice.code != "answered" || amount > 0 else {
                throw ModelConnectionError.invalidReport
            }
            result = notice
        }
        guard result.code == "answered" else {
            if result.code == "tools_unverified", let plan = ModelAccountCheck(rawValue: model.routeID) {
                throw ModelReplyCheckError.toolsUnverified(plan)
            }
            let known = ["unsupported", "local_unverified", "consent_required", "price_unknown", "budget_exceeded",
                         "quota_exhausted", "quota_unknown", "auth_required", "billing_unverified",
                         "key_override_unknown", "offline", "timeout"]
            throw ModelReplyCheckError.rejected(known.contains(result.code) ? result.code : "unverified", reservedUSD: amount)
        }
        if Task.isCancelled {
            if amount > 0 { throw ModelReplyCheckError.rejected("cancelled", reservedUSD: amount) }
            throw CancellationError()
        }
        guard revision == account.flatMap({ keyRevision(server?.keychainAccount ?? $0.rawValue) }) else {
            throw ModelReplyCheckError.rejected("key_changed", reservedUSD: amount)
        }
        return ModelReplyProof(model: model, sessionID: sessionID, keyRevision: revision, reservedUSD: amount,
                               usageUSD: result.usage_usd.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
                               compatible: server)
    }
}
