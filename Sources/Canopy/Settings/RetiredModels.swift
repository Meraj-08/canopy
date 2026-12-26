import CanopyBrainClient
import CanopyEngine
import Foundation

/// Models their companies have switched off. The same list as `UNAVAILABLE` in
/// `brain/src/canopy_brain/egress/catalog.py`. A test compares the two.
enum RetiredModels {
    static let all: Set<String> = [
        "gemini:gemini-2.5-flash", "gemini-live:gemini-2.5-flash",
        "anthropic:claude-sonnet-4-20250514",
        "openai:gpt-5", "openai:gpt-5-2025-08-07", "openai:gpt-4o-realtime-preview",
        "openai-realtime:gpt-4o-realtime-preview"
    ]

    @Sendable static func exists(_ spec: String) -> Bool {
        !all.contains(PlannerModelSelection(providerSpec: spec)?.providerSpec ?? spec)
    }
}

/// How people see a saved model: its name, and who receives the data.
struct ModelIdentity: Equatable {
    var name: String
    /// Nil when it runs on this Mac.
    var company: String?
    var isKnown = true

    static let localServers = ["ollama": "Ollama", "lmstudio": "LM Studio", "vllm": "vLLM"]
    static let keyAccounts = ["DeepSeek": ModelReplyAccount.deepseek.rawValue,
                              "OpenAI": "OPENAI_API_KEY", "Anthropic": "ANTHROPIC_API_KEY",
                              "Google": "GEMINI_API_KEY", "OpenRouter": "OPENROUTER_API_KEY"]
    static let plans = ["codex-app-server": "ChatGPT plan (Codex)", "codex-acp": "ChatGPT plan (Codex)",
                        "antigravity-acp": "Gemini plan (Antigravity)", "grok-acp": "Grok plan"]
    private static let companies = ["deepseek": "DeepSeek",
                                    "openai": "OpenAI", "anthropic": "Anthropic", "gemini": "Google", "openrouter": "OpenRouter",
                                    "codex-app-server": "OpenAI", "codex-acp": "OpenAI", "antigravity-acp": "Google", "grok-acp": "xAI"]

    init(_ model: PlannerModelSelection) {
        if let server = Self.localServers[model.routeID] {
            name = "\(model.modelID) with \(server)"
        } else {
            switch model.providerSpec {
            case "deepseek:deepseek-flash": name = "DeepSeek Flash"
            case "deepseek:deepseek-v4-pro": name = "DeepSeek V4 Pro"
            default: name = Self.plans[model.routeID] ?? RunReceipt.friendlyModelName(model.modelID)
            }
            company = Self.companies[model.routeID]
            isKnown = company != nil
        }
    }

    static func isLocal(_ model: PlannerModelSelection) -> Bool { localServers[model.routeID] != nil }
    static func isPlan(_ model: PlannerModelSelection) -> Bool { plans[model.routeID] != nil }
}
