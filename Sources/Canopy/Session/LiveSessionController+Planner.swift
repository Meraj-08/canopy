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
        let first = preferences.value.providerChain.split(separator: ",").first
        return RouteCatalog.options(for: .planning).first { !$0.providerSpec.isEmpty && $0.providerSpec == first.map(String.init) }?.providerSpec
            ?? "Configured route"
    }

    var plannerModelStatus: String? {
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
        if let provider = PlannerModelCatalog.subscriptionProviders.first(where: { $0.id == model.routeID }) {
            return canSelectPlannerModel && provider.canSignIn
        }
        return canSelectPlannerModel && !isRunning
    }

    func isSelectedPlannerModel(_ model: PlannerModelSelection) -> Bool {
        (plannerSwitch.pending?.model ?? preferredPlannerModel) == model
    }

    var plannerLocalOnly: Bool { preferences.unreadable || Preferences.localOnly(defaults) }
    // Keep in sync with the brain’s local egress allowlist.
    private func isLocalProvider(_ spec: String) -> Bool {
        guard let model = PlannerModelSelection(providerSpec: spec) else { return false }
        return ["ollama", "lmstudio", "vllm"].contains(model.routeID)
    }

    var needsOnlineConfirmation: Bool {
        guard plannerLocalOnly else { return false }
        let saved = preferredPlannerModel?.providerSpec ?? preferences.value.providerChain
        return saved.split(separator: ",").contains { !isLocalProvider(String($0)) }
    }

    func permittedChain(_ chain: String) -> String {
        guard plannerLocalOnly else { return chain }
        let providers = chain.components(separatedBy: ",")
        guard let primary = providers.first, isLocalProvider(primary) else { return "" }
        return providers.filter { isLocalProvider($0) }.joined(separator: ",")
    }

    var plannerCloudConsent: Bool { defaults.bool(forKey: "canopy.subscriptionAllowCloud") }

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

    func applySetup(_ model: FirstRunSetupModel) -> Bool {
        guard canApplySetup, !preferences.unreadable, model.finishSetup(using: preferences) else { return false }
        if connection != nil { detachSession() }
        requiresFreshSetupPlan = true
        plannerSwitch = PlannerSwitchState()
        plannerSelectionError = nil
        maxUSD = model.maxSpendUSD
        return true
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
        guard let model, let conn = connection, let request = plannerSwitch.begin(model) else { return }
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
        PlannerModelCatalog.subscriptionProviders.contains { $0.id == model.routeID }
    }

    func isSupportedSubscriptionModel(_ model: PlannerModelSelection) -> Bool {
        PlannerModelCatalog.subscriptionProviders.contains { $0.id == model.routeID && $0.canSignIn }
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
        if pausedTask != nil || isRunning || liveEnabled { emergencyStop(reason: "Planner privacy settings changed") }
        else if connection != nil { detachSession() }
    }
}
