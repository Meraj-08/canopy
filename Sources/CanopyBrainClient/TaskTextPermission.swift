import Foundation

/// Explicit optional text disclosure for a single selected planner.
/// Does not authorize media, tools, cloud routing or a fallback recipient.
public struct TaskTextPermission: Sendable, Equatable {
    let provider: String
    let company: String

    package init?(model: PlannerModelSelection) {
        guard let recipient = Self.company(for: model),
              PlannerModelSelection(providerSpec: model.providerSpec) == model else { return nil }
        provider = model.providerSpec
        company = recipient
    }

    package static func company(for model: PlannerModelSelection) -> String? {
        switch model.routeID {
        case "openai", "codex-app-server": "OpenAI"
        case "gemini", "antigravity-acp": "Google"
        case "anthropic": "Anthropic"
        case "grok-acp": "xAI"
        default: nil
        }
    }
}
