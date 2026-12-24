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
        if let provider = PlannerModelCatalog.subscriptionProviders.first(where: { $0.id == model.routeID }) {
            return canSelectPlannerModel && provider.canSignIn
        }
        return canSelectPlannerModel && !isRunning
    }

    func isSelectedPlannerModel(_ model: PlannerModelSelection) -> Bool {
        (plannerSwitch.pending?.model ?? preferredPlannerModel) == model
    }

    var plannerLocalOnly: Bool { preferences.effective.localOnly }
    // Keep in sync with the brain’s local egress allowlist.
    private func isLocalProvider(_ spec: String) -> Bool {
        guard let model = PlannerModelSelection(providerSpec: spec) else { return false }
        return ["ollama", "lmstudio", "vllm"].contains(model.routeID)
    }

    struct OnlineConfirmation: Equatable {
        let revision: Int
        let providers: [String]
        let companies: [String]?
    }

    var onlineConfirmation: OnlineConfirmation? {
        let saved = preferences.effective
        guard saved.localOnly else { return nil }
        var providers = saved.providerChain.split(separator: ",").map(String.init)
        if saved.integration == BrainIntegrationMode.canopyUsesPlanner.rawValue,
           let preferred = saved.preferredPlannerModel {
            providers = [preferred]
            if let fallback = saved.plannerFallback { providers.append(fallback) }
        }
        let online = providers.filter { !isLocalProvider($0) }
        guard !online.isEmpty else { return nil }
        let names = ["openai": "OpenAI", "codex-acp": "OpenAI", "anthropic": "Anthropic",
                     "gemini": "Google", "antigravity-acp": "Google", "grok-acp": "xAI"]
        var companies: [String] = []
        for spec in online {
            guard let model = PlannerModelSelection(providerSpec: spec), let name = names[model.routeID] else {
                return OnlineConfirmation(revision: saved.revision, providers: providers, companies: nil)
            }
            if !companies.contains(name) { companies.append(name) }
        }
        return OnlineConfirmation(revision: saved.revision, providers: providers, companies: companies)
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
        guard let primary = providers.first, isLocalProvider(primary) else { return "" }
        return providers.filter { isLocalProvider($0) }.joined(separator: ",")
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
        guard !plannerLocalOnly, plannerCloudConsent, isSupportedSubscriptionModel(model),
              let fallback = plannerFallback, fallback != model, isSupportedSubscriptionModel(fallback) else { return nil }
        return fallback
    }

    func plannerPrivacyChanged() {
        if pausedTask != nil || isRunning || liveEnabled || connectionAttempt != nil { emergencyStop(reason: "Planner privacy settings changed") }
        else if connection != nil { detachSession() }
    }
}
