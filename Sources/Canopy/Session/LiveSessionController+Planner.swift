import AppKit
import Combine
import CryptoKit
import CanopyBrainClient
import CanopyOverlay
import CanopySpeech
import Foundation
import os
import SwiftUI

extension LiveSessionController {
    var plannerModelTitle: String {
        guard hasPlannerModel else { return preferences.value.retiredModel ?? "No model" }
        if plannerSwitch.pending != nil {
            return plannerSwitch.active?.providerSpec ?? preferredPlannerModel?.providerSpec ?? "Configured route"
        }
        if let chosen = preferredPlannerModel ?? plannerSwitch.active { return chosen.providerSpec }
        // Surface a catalog selection without displaying arbitrary custom endpoint text.
        let first = preferences.effective.providerChain.split(separator: ",").first
        return RouteCatalog.options(for: .planning).first { !$0.providerSpec.isEmpty && $0.providerSpec == first.map(String.init) }?.providerSpec
            ?? "Configured route"
    }

    var plannerModelStatus: String? {
        if preferences.effective.needsRouteSelection == true { return "Your saved models changed. Choose a model again in Settings." }
        if needsOnlineConfirmation { return "Confirm online access in Settings to use your saved model." }
        if let pending = plannerSwitch.pending { return "Switch pending: \(pending.model.providerSpec)" }
        if let error = plannerSelectionError ?? plannerSwitch.error { return error }
        if let active = plannerSwitch.active {
            if let preferredPlannerModel, preferredPlannerModel != active {
                return "Last used: \(active.providerSpec) · Selected: \(preferredPlannerModel.providerSpec)"
            }
            return "Active: \(active.providerSpec)"
        }
        if let preferredPlannerModel { return "Selected: \(preferredPlannerModel.providerSpec)" }
        return nil
    }

    var canSelectPlannerModel: Bool {
        guard !preferences.unreadable, plannerSwitch.pending == nil, !external else { return false }
        return Self.plannerSelectionAllowed(idle: !isRunning && !liveEnabled,
                                            switchAvailable: taskStarted && plannerSwitchSupported,
                                            lesson: lesson, resuming: lessonResume)
    }

    static func plannerSelectionAllowed(idle: Bool, switchAvailable: Bool,
                                        lesson: PhotoshopLesson?, resuming lessonResume: LessonSample?) -> Bool {
        guard lesson == nil && lessonResume == nil else { return false }
        return idle || switchAvailable
    }

    func canSelectPlannerModel(_ model: PlannerModelSelection) -> Bool {
        guard model.routeID.lowercased() != "fake" else { return false }
        if let provider = PlannerModelCatalog.provider(for: model.routeID) {
            return canSelectPlannerModel && provider.canSignIn
        }
        return canSelectPlannerModel && !isRunning
    }

    func isSelectedPlannerModel(_ model: PlannerModelSelection) -> Bool {
        guard let selected = plannerSwitch.pending?.model ?? preferredPlannerModel else { return false }
        // Older versions saved Codex under its other name.
        return selected.modelID == model.modelID
            && ModelAccountCheck.canonicalRoute(selected.routeID) == ModelAccountCheck.canonicalRoute(model.routeID)
    }

    var plannerLocalOnly: Bool { preferences.effective.localOnly }
    var plannerRoutes: Preferences.PlannerRoutes { preferences.effective.plannerRoutes }

    var routeRefusal: String? {
        let routes = plannerRoutes
        let selected = routes.route(pairedRequest: external)
        if !routes.confirmed && selected.contains(where: { !Preferences.PlannerRoutes.local($0) }),
           external || !plannerLocalOnly {
            return "Confirm the online companies in Settings before using this model."
        }
        return nil
    }

    struct OnlineConfirmation: Equatable {
        let revision: Int
        let providers: [String]
        let companies: [String]?
    }

    var onlineConfirmation: OnlineConfirmation? {
        let saved = preferences.effective
        guard saved.localOnly else { return nil }
        let routes = saved.plannerRoutes
        guard routes.companies != [] else { return nil }
        return OnlineConfirmation(revision: saved.revision, providers: routes.providers, companies: routes.companies)
    }

    var needsOnlineConfirmation: Bool { onlineConfirmation != nil }

    @discardableResult
    func confirmOnline(_ shown: OnlineConfirmation) -> Bool {
        guard shown.companies != nil, shown == onlineConfirmation else { return false }
        return preferences.update { $0.localOnly = false }
    }

    func permittedChain(_ chain: String) -> String {
        guard plannerLocalOnly else { return chain }
        let providers = chain.components(separatedBy: ",")
        guard let primary = providers.first, Preferences.PlannerRoutes.local(primary) else { return "" }
        return providers.filter { Preferences.PlannerRoutes.local($0) }.joined(separator: ",")
    }

    var plannerCloudConsent: Bool { preferences.effective.subscriptionAllowCloud }

    func refreshPlannerModels() async {
        guard !plannerLocalOnly, !external else { return }
        guard let root = Self.locateRepoRoot() else {
            plannerCatalogStatus = "Canopy Brain is unavailable."
            return
        }
        plannerCatalogStatus = nil
        await plannerCatalog.refresh(repoRoot: root)
    }

    func signInToPlannerProvider(_ provider: PlannerCatalogProvider) async {
        guard !plannerLocalOnly, !external else { return }
        guard let root = Self.locateRepoRoot() else {
            plannerCatalogStatus = "Canopy Brain is unavailable."
            return
        }
        plannerCatalogStatus = nil
        await plannerCatalog.login(provider.id, repoRoot: root)
    }

    func needsManagedLaunch(running: Bool, active: BrainLaunchPlan?, requested: BrainLaunchPlan) -> Bool {
        requiresFreshSetupPlan || !running || active != requested
    }

    var canApplySetup: Bool {
        !isRunning && !liveEnabled && !isLiveStreaming && !external && !nativeActionPending
            && grant == nil && connectionAttempt == nil && plannerSwitch.pending == nil
    }

    func selectPlannerFallback(_ model: PlannerModelSelection?) {
        guard !isRunning, !liveEnabled, model.map(isSupportedSubscriptionModel(_:)) ?? true else { return }
        guard preferences.update({
            $0.plannerFallback = model?.providerSpec
            $0.savedRouteDigest = nil
        }) else { return }
        if connection != nil { detachSession() }
    }

    func selectPlannerModel(_ model: PlannerModelSelection?, allowProviderManagedBilling: Bool = false) {
        guard canSelectPlannerModel, model.map(canSelectPlannerModel(_:)) ?? !isRunning else { return }
        plannerSelectionError = nil
        if allowProviderManagedBilling {
            guard let model, plannerCatalog.providers.flatMap(\.models).contains(where: {
                $0.selection == model && $0.allowsProviderManagedBilling
            }) else { return }
        }
        if let model, isSubscriptionModel(model), (plannerLocalOnly || !plannerCloudConsent) {
            plannerSelectionError = "Enable subscription planner access in Settings before choosing this model."
            return
        }
        guard isRunning else {
            persistPlannerModel(model, allowProviderManagedBilling: allowProviderManagedBilling)
            if connection != nil { detachSession() }
            return
        }
        guard let model, let conn = connection else { return }
        var proposed = preferences.effective
        proposed.preferredPlannerModel = model.providerSpec
        guard let companies = proposed.plannerRoutes.companies,
              Set(companies).isSubset(of: plannerRoutes.companies ?? []) else {
            plannerSelectionError = "Stop this task and confirm the new company in Settings first."
            return
        }
        guard let request = plannerSwitch.begin(model) else { return }
        pendingProviderManagedBilling = allowProviderManagedBilling
        Task {
            guard connection === conn else { return }
            do {
                try await conn.switchPlannerModel(request, fallback: effectiveFallback(for: model),
                                                  allowSubscriptionCloud: plannerCloudConsent,
                                                  allowProviderManagedBilling: allowProviderManagedBilling)
            } catch {
                guard connection === conn else { return }
                plannerSwitch.finish(id: request.id, error: "Could not send the model switch request.")
            }
        }
    }

    func persistPlannerModel(_ model: PlannerModelSelection?, allowProviderManagedBilling: Bool = false) {
        guard preferences.update({
            $0.preferredPlannerModel = model?.providerSpec
            $0.providerManagedPlannerModel = allowProviderManagedBilling ? model?.providerSpec : nil
            $0.retiredModel = nil
            $0.savedRouteDigest = nil
        }) else {
            plannerSelectionError = "Pip couldn’t save your model choice."
            return
        }
    }

    func isSubscriptionModel(_ model: PlannerModelSelection) -> Bool {
        PlannerModelCatalog.provider(for: model.routeID) != nil
    }

    func isSupportedSubscriptionModel(_ model: PlannerModelSelection) -> Bool {
        PlannerModelCatalog.provider(for: model.routeID)?.canSignIn == true
    }

    func effectiveFallback(for model: PlannerModelSelection) -> PlannerModelSelection? {
        guard let fallback = plannerFallback, Self.canBackUp(model, with: fallback) else { return nil }
        if ModelIdentity.isLocal(fallback) { return fallback }
        guard !plannerLocalOnly else { return nil }
        guard isSubscriptionModel(model) || isSubscriptionModel(fallback) else { return fallback }
        guard plannerCloudConsent, isSupportedSubscriptionModel(model), isSupportedSubscriptionModel(fallback) else { return nil }
        return fallback
    }

    func plannerPrivacyChanged() {
        if pausedTask != nil || isRunning || liveEnabled || connectionAttempt != nil { emergencyStop(reason: "Planner privacy settings changed") }
        else if connection != nil { detachSession() }
    }
}
