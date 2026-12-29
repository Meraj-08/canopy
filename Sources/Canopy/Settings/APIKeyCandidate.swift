import CanopyBrainClient
import Foundation

/// The destination shown on the sheet. The secret never becomes part of this value.
struct APIKeyCandidate: Sendable {
    static let custom = "Custom provider"
    static let accountsKey = "canopy.customProviderAccounts"
    static func customAccounts(_ defaults: UserDefaults) -> [String] {
        (defaults.stringArray(forKey: accountsKey) ?? []).filter {
            $0.wholeMatch(of: /CANOPY_COMPATIBLE_[a-f0-9]{64}/) != nil
        }
    }
    static let models = [
        "OpenAI": ["gpt-6.2-sol", "gpt-6-luna"],
        "Google": ["gemini-3.5-flash-lite"],
        "Anthropic": ["claude-sonnet-5-6"],
        "DeepSeek": ["deepseek-flash", "deepseek-v4-pro"]
    ]
    let company: String
    let model: PlannerModelSelection
    let server: CompatibleServer?
    let account: String
    let hosted: HostedModel?
    var recipient: String { server?.recipient ?? company }

    init?(company: String, model: String, server: CompatibleServer? = nil) {
        self.company = company
        self.server = server
        if company == Self.custom {
            guard let server, server.model == model, server.priceKnown else { return nil }
            self.model = server.selection
            account = server.keychainAccount
            hosted = .compatible(server)
        } else {
            let routes = ["OpenAI": "openai", "Google": "gemini", "Anthropic": "anthropic", "DeepSeek": "deepseek"]
            guard server == nil, Self.models[company]?.contains(model) == true,
                  let route = routes[company], let key = ModelReplyAccount(provider: route) else { return nil }
            self.model = .init(routeID: route, modelID: model)
            account = key.rawValue
            hosted = company == "DeepSeek" ? (model == "deepseek-flash" ? .deepSeekFlash : .deepSeekPro) : nil
        }
    }

    init?(hosted: HostedModel) {
        switch hosted {
        case .compatible(let server):
            self.init(company: Self.custom, model: server.model, server: server)
        case .deepSeekFlash, .deepSeekPro:
            self.init(company: "DeepSeek", model: hosted.selection.modelID)
        }
    }

    var taskDisclosure: String {
        if hosted != nil {
            return "Tasks send your request, the app identifier and basic button and field names. Screen text, pictures and app notes stay off for this connection."
        }
        return "Tasks send your request, the app identifier, basic control names and any extra context you allow for this provider."
    }

    static func failure(_ error: Error) -> String {
        switch (error as? ModelReplyCheckError)?.code {
        case "auth_required", "key_changed": "Check the API key and try again."
        case "budget_exceeded", "price_unknown": "Check the prices and spending limit. The test allows up to $0.01."
        case "quota_exhausted": "The provider reported a usage limit. Check your account."
        case "offline", "timeout": "The server didn’t respond. Check the address and connection."
        default: "Couldn’t verify a reply from this model. Check the destination, model and key."
        }
    }
}
