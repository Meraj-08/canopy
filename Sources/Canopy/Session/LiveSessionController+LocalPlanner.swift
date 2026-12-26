import CanopyBrainClient

extension LiveSessionController {
    var localPlannerChosen: Bool {
        preferences.value.localPlannerConsent == true && !localPlannerWithdrawn
    }

    var localPlannerOffered: Bool {
        canApplySetup && pausedTask == nil && preferences.effective.supportsLocalPlanner
    }

    @discardableResult
    func setLocalPlanner(_ enabled: Bool) -> Bool {
        if enabled {
            guard localPlannerOffered else { return false }
        } else {
            // A stale settings writer can prevent persistence. Revoke in this run anyway.
            localPlannerWithdrawn = true
            if localPlannerConnected || connectionAttempt != nil || pausedTask != nil {
                plannerPrivacyChanged()
            }
        }
        let saved = preferences.update { $0.localPlannerConsent = enabled ? true : nil }
        if enabled && saved {
            localPlannerWithdrawn = false
            if connection != nil { detachSession() }
        }
        objectWillChange.send()
        return saved
    }

    /// Check the saved chain, including routes that permittedChain would filter out.
    func localPlannerRefusal(for mode: BrainExecutionMode) -> String? {
        guard localPlannerChosen, !external, mode == .drive else { return nil }
        let saved = preferences.effective
        guard saved.localPlannerConsent == true, saved.supportsLocalPlanner else {
            return "Local planning needs models on this Mac only. Check your models and backup or turn it off in Privacy."
        }
        return nil
    }

    func stopIfLocalPlannerWithdrawn() -> Bool {
        guard localPlannerConnected else { return false }
        let saved = preferences.effective
        guard localPlannerChosen, activeMode == .drive, !external, saved.localPlannerConsent == true,
              saved.driveConsent, saved.confirmations, saved.supportsLocalPlanner else {
            emergencyStop(reason: "Local planning settings changed.")
            return true
        }
        return false
    }

    /// Recheck after helper startup, before each attempt. A failed general negotiation
    /// must never be retried as an ordinary connection for the same task.
    func requestLocalPlanner(mode: BrainExecutionMode, general: Bool, providers: String,
                             launchedWithLiveView: Bool) throws -> Bool {
        guard localPlannerChosen, mode == .drive, !external else { return false }
        guard localPlannerRefusal(for: mode) == nil, !launchedWithLiveView,
              providers == plannerRoutes.personal.joined(separator: ",") else {
            throw BrainRouteError.unexpectedProvider
        }
        return general && !backgroundSchedule.running
    }

    /// Apply after general executor setup and before any limited retry.
    func admitLocalPlanner(_ native: DesktopActionExecutor, mode: BrainExecutionMode) -> Bool {
        native.worksBehind = false
        return native.generalActions && mode == .drive && !external && !backgroundSchedule.running &&
            localPlannerChosen && localPlannerRefusal(for: mode) == nil
    }

    func localPlannerSettingsChanged(from old: Preferences.Record, to next: Preferences.Record) -> Bool {
        guard old.localPlannerConsent == true || next.localPlannerConsent == true else { return false }
        return old.localPlannerConsent != next.localPlannerConsent || old.providerChain != next.providerChain ||
            old.preferredPlannerModel != next.preferredPlannerModel || old.plannerFallback != next.plannerFallback ||
            old.integration != next.integration || old.localOnly != next.localOnly ||
            old.subscriptionAllowCloud != next.subscriptionAllowCloud ||
            old.providerManagedPlannerModel != next.providerManagedPlannerModel
    }
}

extension DesktopAction {
    /// A minimized AX handle can outlive the last visible window. Never use
    /// its controls for a subsequent command, even with a new permit.
    func supportsWindowlessTarget(_ target: DesktopTarget?) -> Bool {
        guard let target, element == nil else { return false }
        switch kind {
        case "open": return true
        case "verify": return args.expect == target.bundle
        case "new_document": return target.window == nil && target.bundle == "com.apple.TextEdit"
        default: return false
        }
    }
}
