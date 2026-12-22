import CanopyBrainClient
import Foundation

/// Optional task text is distinct from the fixed model check, billing and images.
struct ModelTextChoice: Codable, Equatable {
    let model: PlannerModelSelection
    let company: String
    let sendNamesAndText: Bool

    init?(model: PlannerModelSelection, company: String, sendNamesAndText: Bool) {
        guard Self.company(for: model) == company,
              PlannerModelSelection(providerSpec: model.providerSpec) == model else { return nil }
        self.model = model
        self.company = company
        self.sendNamesAndText = sendNamesAndText
    }

    static func company(for model: PlannerModelSelection) -> String? {
        switch model.routeID {
        case "openai", "codex-app-server": "OpenAI"
        case "gemini", "antigravity-acp": "Google"
        case "anthropic": "Anthropic"
        case "grok-acp": "xAI"
        default: nil
        }
    }
}

extension LiveSessionController {
    private static let textKey = "canopy.modelTextChoice.v1"

    func canShareText(with model: PlannerModelSelection) -> Bool {
        !plannerLocalOnly && preferredPlannerModel == model &&
            defaults.string(forKey: "canopy.preferredPlannerModel") == model.providerSpec &&
            (ModelAccountCheck(rawValue: model.routeID) == nil || plannerCloudConsent) &&
            (defaults.string(forKey: "canopy.integrationMode") ?? BrainIntegrationMode.canopyUsesPlanner.rawValue)
                == BrainIntegrationMode.canopyUsesPlanner.rawValue
    }

    var activeTextChoice: ModelTextChoice? {
        guard let data = defaults.data(forKey: Self.textKey),
              let choice = try? JSONDecoder().decode(ModelTextChoice.self, from: data),
              ModelTextChoice.company(for: choice.model) == choice.company,
              canShareText(with: choice.model) else { return nil }
        return choice
    }

    func revokeTextChoice() {
        sharingRevision = UUID()
        defaults.removeObject(forKey: Self.textKey)
    }

    @discardableResult
    func saveTextChoice(_ choice: ModelTextChoice, revision: UUID) -> Bool {
        guard revision == sharingRevision, canShareText(with: choice.model),
              ModelTextChoice.company(for: choice.model) == choice.company,
              let data = try? JSONEncoder().encode(choice) else { return false }
        sharingRevision = UUID()
        defaults.set(data, forKey: Self.textKey)
        return activeTextChoice == choice
    }

    func setTaskText(_ enabled: Bool, for choice: ModelTextChoice, revision: UUID) {
        guard revision == sharingRevision, activeTextChoice == choice,
              let updated = ModelTextChoice(model: choice.model, company: choice.company,
                                            sendNamesAndText: enabled) else { return }
        if isRunning || liveEnabled || pausedTask != nil { emergencyStop(reason: "Sharing changed") }
        else if connection != nil { detachSession() }
        saveTextChoice(updated, revision: revision)
    }
}
