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
        TaskTextPermission.company(for: model)
    }
}

extension LiveSessionController {
    private static let textKey = "canopy.modelTextChoice.v1"

    var taskTextPermission: TaskTextPermission? {
        guard !external, let choice = activeTextChoice, choice.sendNamesAndText else { return nil }
        return TaskTextPermission(model: choice.model)
    }

    func canShareText(with model: PlannerModelSelection) -> Bool {
        !external && !plannerLocalOnly && preferredPlannerModel == model &&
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
        if activeTextChoice?.sendNamesAndText != choice.sendNamesAndText {
            if isRunning || liveEnabled || pausedTask != nil { emergencyStop(reason: "Sharing changed") }
            else if connection != nil || connectionAttempt != nil { detachSession() }
        }
        sharingRevision = UUID()
        defaults.set(data, forKey: Self.textKey)
        return activeTextChoice == choice
    }

    func setTaskText(_ enabled: Bool, for choice: ModelTextChoice, revision: UUID) {
        guard revision == sharingRevision, activeTextChoice == choice,
              let updated = ModelTextChoice(model: choice.model, company: choice.company,
                                            sendNamesAndText: enabled) else { return }
        saveTextChoice(updated, revision: revision)
    }
}
