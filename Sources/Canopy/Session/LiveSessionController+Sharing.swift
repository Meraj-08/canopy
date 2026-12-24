import CanopyBrainClient
import Foundation

/// Turning a choice on waits for the next task. Turning one off always applies at once,
/// even when it could not be saved.
struct SharingGate {
    private var atTaskStart = SharingChoices()
    private var withdrawn = SharingChoices()

    mutating func beginTask(saved: SharingChoices) { atTaskStart = choices(saved: saved) }

    mutating func turn(_ kind: SharingKind, _ company: SharingCompany, on: Bool) {
        withdrawn.set(kind, company, !on)
    }

    func choices(saved: SharingChoices) -> SharingChoices { saved.subtracting(withdrawn) }
    func duringTask(saved: SharingChoices) -> SharingChoices { choices(saved: saved).intersection(atTaskStart) }
}

extension LiveSessionController {
    private var savedSharing: SharingChoices {
        preferences.unreadable ? SharingChoices() : preferences.value.sharing ?? SharingChoices()
    }

    /// The user's current choices, for Settings.
    var sharingChoices: SharingChoices { sharingGate.choices(saved: savedSharing) }

    /// What the current task may share. Never more than when it started.
    var taskSharing: SharingChoices { sharingGate.duringTask(saved: savedSharing) }

    func beginSharingForTask() {
        if !taskStarted { sharingGate.beginTask(saved: savedSharing) }
    }

    /// False means the choice was not saved. Turning off still applies until Canopy quits.
    @discardableResult
    func setSharing(_ kind: SharingKind, company name: String, enabled: Bool) -> Bool {
        guard let company = SharingCompany(name: name) else { return false }
        if !enabled {
            let wasOn = sharingChoices.allows(kind, company)
            sharingGate.turn(kind, company, on: false)
            if wasOn { sharingTurnedOff([company]) }
        }
        let saved = preferences.update {
            var choices = $0.sharing ?? SharingChoices()
            choices.set(kind, company, enabled)
            $0.sharing = choices
        }
        if enabled && saved { sharingGate.turn(kind, company, on: true) }
        objectWillChange.send()
        return saved
    }

    /// Covers changes that did not come from setSharing, such as starting with fresh settings.
    func savedSharingWillChange(from old: SharingChoices?, to next: SharingChoices?) {
        let removed = (old ?? SharingChoices()).subtracting(next ?? SharingChoices())
        sharingTurnedOff(removed.companies)
    }

    private func sharingTurnedOff(_ companies: Set<SharingCompany>) {
        let routes = connectedProviders + preferences.value.providerChain.split(separator: ",").map(String.init)
            + [preferredPlannerModel, plannerFallback, plannerSwitch.pending?.model].compactMap { $0?.providerSpec }
        guard let company = routes.compactMap(SharingCompany.init(providerSpec:)).first(where: companies.contains)
        else { return }
        if pausedTask != nil || isRunning || liveEnabled || connectionAttempt != nil {
            emergencyStop(reason: "Pip stopped because you turned off sharing with \(company.name)")
        } else if connection != nil {
            detachSession()
        }
    }

    /// Only the selected model may receive a picture. With no model, nothing leaves this Mac.
    var picturesAllowed: Bool {
        connectedProviders.first.map { taskSharing.allows(.pictures, providerSpec: $0) } ?? true
    }

    var textAllowed: Bool {
        connectedProviders.contains { taskSharing.allows(.text, providerSpec: $0) }
    }
}
