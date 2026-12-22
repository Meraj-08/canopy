import Foundation

/// Only the explicitly requested company may receive an account status check.
/// Codex manages ChatGPT login itself, including for third-party App Server clients.
/// https://openai.com/index/unlocking-the-codex-harness/
/// https://developers.openai.com/codex/app-server/
public enum ModelAccountCheck: String, Sendable {
    case codex = "codex-app-server"
    case antigravity = "antigravity-acp"
    case grok = "grok-acp"
}

public struct ModelConnection: Decodable, Identifiable, Equatable, Sendable {
    public enum Status: String, Decodable, Sendable, CaseIterable {
        case ready, unknown, unsupported, offline
        case consentRequired = "consent_required", notInstalled = "not_installed"
        case signedOut = "signed_out", limitReached = "limit_reached", wrongVersion = "wrong_version"
        case keyUnknown = "key_unknown", keyMissing = "key_missing", keyUnverified = "key_unverified"
        case billingUnverified = "billing_unverified", quotaUnknown = "quota_unknown"
        case modelUnavailable = "model_unavailable"
        case modelUnverified = "model_unverified", localUnverified = "local_unverified"
        case accessDenied = "access_denied", noModel = "no_model"
    }

    public let routeID: String
    public let name: String
    public let recipient: String
    public let local: Bool
    public let installed: Bool?
    public let signedIn: Bool?
    public let keyStored: Bool?
    public let usable: Bool
    public let code: Status
    public let detail: String
    public let models: [String]
    public let providerSpec: String?
    public let resetAt: Int?
    public var id: String { routeID }

    enum CodingKeys: String, CodingKey {
        case routeID = "route_id", signedIn = "signed_in", keyStored = "key_stored"
        case providerSpec = "provider_spec", resetAt = "reset_at"
        case name, recipient, local, installed, usable, code, detail, models
    }

    /// A candidate for the disclosure sheet, never permission to send a task.
    public var needsCreditAgreement: Bool {
        ModelAccountCheck(rawValue: routeID) != nil && signedIn == true &&
            code == .billingUnverified && !models.isEmpty
    }

    public var selection: PlannerModelSelection? {
        guard usable, let providerSpec else { return nil }
        return PlannerModelSelection(providerSpec: providerSpec)
    }
}

public struct ModelConnectionReport: Sendable {
    public let connections: [ModelConnection]
    public let recommended: ModelConnection?
    public let recommendationReason: String?
    public var hasUsableModel: Bool { connections.contains(where: \.usable) }

    /// Only a successful reply from the exact selection in the current session counts.
    public let working: PlannerModelSelection?

    private struct Wire: Decodable {
        let schema_version: Int
        let state: String
        let recommended: String?
        let connections: [ModelConnection]
    }

    init(data: Data, request: ConnectionRequest, answered: PlannerModelSelection?) throws {
        let wire = try JSONDecoder().decode(Wire.self, from: data)
        let rows = wire.connections
        let first = rows.first(where: \.usable)
        guard wire.schema_version == 1, Set(rows.map(\.id)).count == rows.count,
              wire.state == (first == nil ? "no_model" : "ready"), wire.recommended == first?.id
        else { throw ModelConnectionError.invalidReport }

        for row in rows {
            let localVendor = ["ollama-local": "ollama", "lmstudio-local": "lmstudio", "vllm-local": "vllm"][row.id]
            let account = ModelAccountCheck(rawValue: row.id)
            if account != nil && row.id != request.check_online {
                guard [.notInstalled, .consentRequired, .unsupported].contains(row.code)
                else { throw ModelConnectionError.invalidReport }
            }
            guard row.local == (localVendor != nil),
                  row.usable == (row.code == .ready), row.usable == (row.providerSpec != nil),
                  row.signedIn == nil || row.id == request.check_online,
                  row.keyStored == request.stored_keys[row.id],
                  row.id != "claude-code" || row.code == .unsupported
            else { throw ModelConnectionError.invalidReport }
            guard row.usable else { continue }
            guard let model = row.selection, row.models.contains(model.modelID),
                  model.providerSpec == row.providerSpec, row.installed == true
            else { throw ModelConnectionError.invalidReport }
            if let localVendor {
                guard model.routeID == localVendor,
                      request.verified_local[row.id]?.contains(model.modelID) == true
                else { throw ModelConnectionError.invalidReport }
            } else {
                guard account != nil, row.signedIn == true,
                      model.routeID == row.id else { throw ModelConnectionError.invalidReport }
            }
        }

        connections = rows
        working = answered.flatMap { model in rows.contains { $0.selection == model } ? model : nil }
        if let local = rows.first(where: { $0.local && $0.usable && $0.selection == answered }) {
            recommended = local
            recommendationReason = "This model answered on this Mac."
        } else if let plan = rows.first(where: { !$0.local && ($0.usable || $0.needsCreditAgreement) }) {
            recommended = plan
            recommendationReason = "You’re already signed in."
        } else if !rows.contains(where: { $0.code == .limitReached }),
                  !rows.contains(where: { $0.code == .modelUnavailable }),
                  let key = rows.first(where: { $0.keyStored == true && $0.code == .keyUnverified }) {
            recommended = key
            recommendationReason = "You’ve saved a key. You pay per use."
        } else {
            recommended = nil
            recommendationReason = nil
        }
    }
}

struct ConnectionRequest: Encodable, Sendable {
    let check_online: String?
    let managed_billing: Bool
    let stored_keys: [String: Bool]
    let verified_local: [String: [String]]
    var saved_api_model: String? = nil
}

public enum ModelConnectionError: Error, Equatable {
    case invalidReport, helperUnavailable, requestTooLarge
}
