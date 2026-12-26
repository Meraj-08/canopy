import CryptoKit
import Foundation

/// Non-secret metadata. The caller must display recipient before asking to use this model.
public struct CompatibleServer: Codable, Equatable, Sendable {
    public let baseURL: String
    public let model: String
    public let inputPerMillion, outputPerMillion: Double?

    enum CodingKeys: String, CodingKey {
        case baseURL = "base_url", model
        case inputPerMillion = "input_per_million", outputPerMillion = "output_per_million"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let server = try Self(
            baseURL: fields.decode(String.self, forKey: .baseURL),
            model: fields.decode(String.self, forKey: .model),
            inputPerMillion: fields.decodeIfPresent(Double.self, forKey: .inputPerMillion),
            outputPerMillion: fields.decodeIfPresent(Double.self, forKey: .outputPerMillion)
        ) else {
            throw DecodingError.dataCorruptedError(forKey: .baseURL, in: fields, debugDescription: "Invalid server settings")
        }
        self = server
    }

    public init?(baseURL: String, model: String, inputPerMillion: Double? = nil, outputPerMillion: Double? = nil) {
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard base.utf8.count <= 512,
              base.wholeMatch(of: #/https?://(?:[a-z0-9.-]+|\[::1\])(?::[1-9][0-9]{0,4})?(?:/[a-zA-Z0-9._~-]+)*/#) != nil,
              let url = URLComponents(string: base), let host = url.host, !host.isEmpty,
              (1...65535).contains(url.port ?? 443),
              !url.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              model.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9_./:+-]{0,159}/#) != nil,
              !["fake:", "sk-", "ghp-", "eyj", "aiza", "xai-"].contains(where: model.lowercased().hasPrefix)
        else { return nil }
        if !["127.0.0.1", "[::1]", "::1", "localhost"].contains(host) {
            guard url.scheme == "https", host.contains("."),
                  host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                      $0.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/) != nil
                  }), host.split(separator: ".").last?.allSatisfy(\.isLetter) == true else { return nil }
        }
        if inputPerMillion != nil || outputPerMillion != nil {
            guard let inputPerMillion, let outputPerMillion,
                  [inputPerMillion, outputPerMillion].allSatisfy({ $0 > 0 && $0 <= 1_000_000 }) else { return nil }
        }
        self.baseURL = base
        self.model = model
        self.inputPerMillion = inputPerMillion
        self.outputPerMillion = outputPerMillion
    }

    public var recipient: String { baseURL + "/chat/completions" }
    public var selection: PlannerModelSelection { .init(routeID: "compatible", modelID: model) }
    public var keychainAccount: String {
        "CANOPY_COMPATIBLE_" + SHA256.hash(data: Data(recipient.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    public var priceKnown: Bool { inputPerMillion != nil }
    public var priceDescription: String {
        guard let inputPerMillion, let outputPerMillion else { return "Price unknown. Nothing will be sent." }
        return "Your estimate per million tokens is $\(inputPerMillion) in and $\(outputPerMillion) out."
    }
}

/// Only supplied after approval for this session. Does not authorize a fallback.
public enum HostedModel: Equatable, Sendable {
    case deepSeekFlash, deepSeekPro
    case compatible(CompatibleServer)

    public init?(selection: PlannerModelSelection, server: CompatibleServer?) {
        if selection == Self.deepSeekFlash.selection { self = .deepSeekFlash }
        else if selection == Self.deepSeekPro.selection { self = .deepSeekPro }
        else if let server, server.priceKnown, selection == server.selection { self = .compatible(server) }
        else { return nil }
    }

    public var selection: PlannerModelSelection {
        switch self {
        case .deepSeekFlash: .init(routeID: "deepseek", modelID: "deepseek-flash")
        case .deepSeekPro: .init(routeID: "deepseek", modelID: "deepseek-v4-pro")
        case .compatible(let server): server.selection
        }
    }

    public var recipient: String {
        if case .compatible(let server) = self { return server.recipient }
        return "DeepSeek"
    }

    public var disclosure: String {
        let price: String
        switch self {
        case .deepSeekFlash: price = "Up to $0.30 in and $1.20 out per million tokens."
        case .deepSeekPro: price = "Up to $1.32 in and $3.96 out per million tokens."
        case .compatible(let server): price = server.priceDescription
        }
        return "Your requests go to \(recipient). \(price)"
    }

    public var keychainAccount: String {
        if case .compatible(let server) = self { return server.keychainAccount }
        return ModelReplyAccount.deepseek.rawValue
    }
}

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

public enum HostedModelError: Error, Equatable {
    case consentRequired, priceUnknown, keyRequired, invalidSpendingLimit
}

extension BrainProcessManager {
    static func selectsHostedAccount(_ providerChain: String) -> Bool {
        providerChain.split(separator: ",").contains { spec in
            guard let model = PlannerModelSelection(providerSpec: String(spec)) else { return false }
            return ["deepseek", "compatible"].contains(model.routeID)
        }
    }

    static func configureHostedAccount(in environment: inout [String: String], plan: BrainLaunchPlan,
                                       approved: HostedModel?, secrets: any SecretStoring) throws {
        let custom = ModelReplyAccount.compatible.rawValue
        let deepseek = ModelReplyAccount.deepseek.rawValue
        for key in [deepseek, custom, "CANOPY_COMPATIBLE_SERVER"] { environment[key] = nil }
        let selected = selectsHostedAccount(plan.providerChain)
        guard selected || approved != nil else { return }
        for name in knownKeyEnvVars { environment[name] = nil }
        guard let approved, plan.providerChain == approved.selection.providerSpec,
              !plan.localOnly, plan.executablePath != "/usr/bin/env", plan.maxSpendUSD > 0 else {
            throw HostedModelError.consentRequired
        }
        if case .compatible(let server) = approved {
            guard server.priceKnown else { throw HostedModelError.priceUnknown }
            environment["CANOPY_COMPATIBLE_SERVER"] = String(decoding: try JSONEncoder().encode(server), as: UTF8.self)
        }
        guard let key = try? secrets.getSecret(for: approved.keychainAccount),
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw HostedModelError.keyRequired
        }
        environment[approved.selection.routeID == "compatible" ? custom : deepseek] = key
    }
}

/// Created for one Use action. Keep in memory only after that exact model answers.
public struct HostedLaunchApproval: Sendable {
    public let model: HostedModel
    private let revision: UUID

    public init?(model: HostedModel, secrets: any SecretStoring) {
        guard let revision = secrets.keyRevision(for: model.keychainAccount) else { return nil }
        self.model = model
        self.revision = revision
    }

    public func isCurrent(in secrets: any SecretStoring) -> Bool {
        secrets.keyRevision(for: model.keychainAccount) == revision
    }

    public func approvedModel(for record: Preferences.Record, chain: String,
                              secrets: any SecretStoring) -> HostedModel? {
        let routes = record.plannerRoutes
        guard !record.localOnly, routes.confirmed, routes.preferred == model.selection,
              routes.providers == [chain], routes.fallback == nil, routes.paired.isEmpty,
              chain == model.selection.providerSpec,
              HostedModel(selection: model.selection, server: record.compatibleServer) == model,
              isCurrent(in: secrets) else { return nil }
        return model
    }
}
