import CanopyBrainClient
import Foundation

/// Saving what the user picked on the introduction and Settings screens.
extension LiveSessionController {
    /// Call only after the user pressed Use for this exact model and it answered.
    func saveChosenModel(_ model: PlannerModelSelection) -> Bool {
        let local = ModelIdentity.isLocal(model), plan = ModelIdentity.isPlan(model)
        guard local || ModelIdentity(model).isKnown, !plan || isSupportedSubscriptionModel(model) else { return false }
        let saved = preferences.update {
            let wasLocalOnly = $0.localOnly
            if !local { $0.localOnly = false }
            $0.subscriptionAllowCloud = plan
            $0.preferredPlannerModel = model.providerSpec
            $0.providerManagedPlannerModel = plan ? model.providerSpec : nil
            $0.providerChain = ""
            $0.retiredModel = nil
            $0.integration = BrainIntegrationMode.canopyUsesPlanner.rawValue
            let backup = $0.plannerFallback.flatMap(PlannerModelSelection.init(providerSpec:))
            // The sheet named one company. A backup from another one must not come online with it.
            let unnamed = backup.map { wasLocalOnly && !ModelIdentity.isLocal($0) && ModelIdentity($0).company != ModelIdentity(model).company } ?? false
            if let backup, unnamed || !Self.canBackUp(model, with: backup) { $0.plannerFallback = nil }
            $0.savedRouteDigest = nil
        }
        guard saved, preferredPlannerModel == model else { return false }
        requiresFreshSetupPlan = true
        return true
    }

    /// Nil means stop and tell the user.
    func saveBackupModel(_ model: PlannerModelSelection?) -> Bool {
        if let model {
            guard let main = preferredPlannerModel, Self.canBackUp(main, with: model),
                  ModelIdentity.isLocal(model) || !plannerLocalOnly else { return false }
        }
        guard preferences.update({
            $0.plannerFallback = model?.providerSpec
            $0.savedRouteDigest = nil
        }), plannerFallback == model else { return false }
        requiresFreshSetupPlan = true
        return true
    }

    /// Never from this Mac to an online company, and never from a plan to a paid key.
    static func canBackUp(_ main: PlannerModelSelection, with backup: PlannerModelSelection) -> Bool {
        guard main != backup else { return false }
        if ModelIdentity.isLocal(backup) { return true }
        if ModelIdentity.isLocal(main) { return false }
        return ModelIdentity.isPlan(main) == ModelIdentity.isPlan(backup)
    }

    func forgetModels(where matches: (PlannerModelSelection) -> Bool) {
        let main = preferredPlannerModel.map(matches) == true
        let backup = plannerFallback.map(matches) == true
        guard main || backup else { return }
        preferences.update {
            if main {
                $0.preferredPlannerModel = nil
                $0.providerManagedPlannerModel = nil
                $0.subscriptionAllowCloud = false
            }
            if main || backup { $0.plannerFallback = nil }
            $0.savedRouteDigest = nil
        }
        requiresFreshSetupPlan = true
    }

    /// A saved change reaches a running helper only between tasks. Continue keeps its place.
    func applyModelChangeWhenIdle() {
        guard requiresFreshSetupPlan, connection != nil, canApplySetup, pausedTask == nil else { return }
        detachSession()
    }

    /// Settings > Advanced > Restart helper.
    func restartHelper() async {
        guard canApplySetup else { return }
        if connection != nil { detachSession() }
        requiresFreshSetupPlan = true
        await processManager.stop()
    }
}
