import CanopyBrainClient
import Foundation

/// Saving what the user picked on the introduction and Settings screens.
extension LiveSessionController {
    static let claudeSDKModel = "anthropic:claude-sonnet-5-6"
    static let claudeSDKDisconnectMessage = "Disconnect Claude Code in Settings → Intelligence before choosing or testing a model."

    func allowsClaudeSDKSelection(_ model: PlannerModelSelection?, asBackup: Bool = false) -> Bool {
        guard claudeSDKSelected else { return true }
        #if DEBUG
        return !asBackup && model?.providerSpec == Self.claudeSDKModel
        #else
        return false
        #endif
    }

    var canSelectClaudeSDK: Bool {
        canApplySetup && pausedTask == nil && !plannerLocalOnly && plannerFallback == nil
            && preferredPlannerModel?.providerSpec == Self.claudeSDKModel
    }

    func selectClaudeSDK(_ enabled: Bool) {
        #if !DEBUG
        guard !enabled else { return }
        #endif
        guard enabled != claudeSDKSelected, !enabled || canSelectClaudeSDK else { return }
        retireModelSession()
        if !enabled {
            forgetModels { $0.providerSpec == Self.claudeSDKModel }
            guard preferredPlannerModel?.providerSpec != Self.claudeSDKModel else { return }
        }
        defaults.set(enabled, forKey: "canopy.claudeSDKSelected")
        claudeSDKSelected = enabled
    }

    /// Call only after the user pressed Use for this exact model and it answered.
    func saveChosenModel(_ model: PlannerModelSelection, hosted: HostedModel? = nil, setupKeyVersion: String? = nil) -> Bool {
        guard allowsClaudeSDKSelection(model), canApplySetup, !reviewedVoice.isActive,
              lesson == nil, lessonResume == nil else { return false }
        let special = ["compatible", "deepseek"].contains(model.routeID)
        guard special == (hosted != nil), hosted == nil || hosted?.selection == model else { return false }
        let changed = preferredPlannerModel != model || preferences.value.hostedModel != hosted
        let local = ModelIdentity.isLocal(model), plan = ModelIdentity.isPlan(model)
        guard local || special || ModelIdentity(model).isKnown, !plan || isSupportedSubscriptionModel(model) else { return false }
        let change: (inout Preferences.Record) -> Void = {
            let wasLocalOnly = $0.localOnly
            if changed { $0.localPlannerConsent = nil }
            if !local { $0.localOnly = false }
            $0.subscriptionAllowCloud = plan
            $0.hostedModel = hosted
            $0.preferredPlannerModel = model.providerSpec
            $0.setupKeyVersion = setupKeyVersion
            $0.providerManagedPlannerModel = plan ? model.providerSpec : nil
            $0.providerChain = ""
            $0.retiredModel = nil
            $0.integration = BrainIntegrationMode.canopyUsesPlanner.rawValue
            let backup = $0.plannerFallback.flatMap(PlannerModelSelection.init(providerSpec:))
            // The sheet named one company. A backup from another one must not come online with it.
            let unnamed = backup.map { wasLocalOnly && !ModelIdentity.isLocal($0) && ModelIdentity($0).company != ModelIdentity(model).company } ?? false
            if let backup, changed || unnamed || !Self.canBackUp(model, with: backup) { $0.plannerFallback = nil }
        }
        if changed { retireModelSession() }
        guard save(change, agreeing: model), preferredPlannerModel == model else { return false }
        requiresFreshSetupPlan = true
        if changed { offerModelIntent(to: model) }
        return true
    }

    /// Nil means stop and tell the user.
    func saveBackupModel(_ model: PlannerModelSelection?) -> Bool {
        if let model {
            guard allowsClaudeSDKSelection(model, asBackup: true),
                  let main = preferredPlannerModel, Self.canBackUp(main, with: model),
                  ModelIdentity.isLocal(model) || !plannerLocalOnly else { return false }
        }
        guard save({ $0.plannerFallback = model?.providerSpec }, agreeing: model), plannerFallback == model else { return false }
        requiresFreshSetupPlan = true
        return true
    }

    /// Preferences keeps everything on this Mac when a company is new. The user just agreed to
    /// this one on its sheet, so finish that here, but never for a company they did not see.
    private func save(_ change: (inout Preferences.Record) -> Void, agreeing model: PlannerModelSelection?) -> Bool {
        var wanted = preferences.effective
        let before = wanted.localOnly ? [] : wanted.plannerRoutes.companies ?? []
        change(&wanted)
        // Check first, so a refusal changes nothing.
        if !wanted.localOnly {
            let recipient = wanted.approvedHostedModel?.recipient ?? model.flatMap { ModelIdentity($0).company }
            let seen = Set(before + [recipient].compactMap { $0 })
            guard let companies = wanted.plannerRoutes.companies, Set(companies).isSubset(of: seen) else { return false }
        }
        guard preferences.update(change) else { return false }
        guard !wanted.localOnly, preferences.effective.localOnly else { return true }
        return preferences.update {
            $0.localOnly = false
            $0.subscriptionAllowCloud = wanted.subscriptionAllowCloud
            $0.providerManagedPlannerModel = wanted.providerManagedPlannerModel
        } && !preferences.effective.localOnly
    }

    /// Never from this Mac to an online company, and never from a plan to a paid key.
    static func canBackUp(_ main: PlannerModelSelection, with backup: PlannerModelSelection) -> Bool {
        guard main != backup, ![main, backup].contains(where: { ["deepseek", "compatible"].contains($0.routeID) }) else { return false }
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
