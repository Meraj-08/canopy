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
        if plannerSwitch.pending != nil {
            return plannerSwitch.active?.providerSpec ?? preferredPlannerModel?.providerSpec ?? "Configured route"
        }
        if let chosen = preferredPlannerModel ?? plannerSwitch.active { return chosen.providerSpec }
        // Surface a catalog selection without displaying arbitrary custom endpoint text.
        guard let first = configuredProviderChain.split(separator: ",").first else { return "No planner configured" }
        return RouteCatalog.options(for: .planning).first { !$0.providerSpec.isEmpty && $0.providerSpec == String(first) }?.providerSpec
            ?? "Configured route"
    }

    var plannerModelStatus: String? {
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
        guard plannerSwitch.pending == nil, !external else { return false }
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
        if let provider = PlannerModelCatalog.subscriptionProviders.first(where: { $0.id == model.routeID }) {
            return canSelectPlannerModel && provider.canSignIn
        }
        return canSelectPlannerModel && !isRunning
    }

    func isSelectedPlannerModel(_ model: PlannerModelSelection) -> Bool {
        (plannerSwitch.pending?.model ?? preferredPlannerModel) == model
    }

    var plannerLocalOnly: Bool { Preferences.localOnly(defaults) }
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
        guard canApplySetup, model.finishSetup() else { return false }
        if connection != nil { detachSession() }
        requiresFreshSetupPlan = true
        persistPlannerModel(nil)
        selectPlannerFallback(nil)
        plannerSwitch = PlannerSwitchState()
        plannerSelectionError = nil
        maxUSD = model.maxSpendUSD
        return true
    }

    func selectPlannerFallback(_ model: PlannerModelSelection?) {
        guard !isRunning, !liveEnabled, model.map(isSupportedSubscriptionModel(_:)) ?? true else { return }
        plannerFallback = model
        defaults.set(model?.providerSpec, forKey: "canopy.plannerFallback")
        defaults.removeObject(forKey: "canopy.savedRouteDigest")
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
        preferredPlannerModel = model
        defaults.set(model?.providerSpec, forKey: "canopy.preferredPlannerModel")
        defaults.set(allowProviderManagedBilling ? model?.providerSpec : nil,
                                  forKey: "canopy.providerManagedPlannerModel")
        defaults.removeObject(forKey: "canopy.savedRouteDigest")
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
        if pausedTask != nil || isRunning || liveEnabled { emergencyStop(reason: "Planner privacy settings changed") }
        else if connection != nil || connectionAttempt != nil { detachSession() }
        writtenHints.cancel()
        revokeTextChoice()
        // A disconnected process still holds its old credentials. Serialize
        // retirement before allowing a reconnect, even for the same model.
        requiresFreshSetupPlan = true
        credentialShutdown = Task { [credentialShutdown, processManager] in
            await credentialShutdown?.value
            await processManager.stop()
        }
    }
}
