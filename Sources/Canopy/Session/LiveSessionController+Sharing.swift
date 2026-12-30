import CanopyBrainClient
import Foundation

/// Turning a choice on waits for the next task. Turning one off always applies at once,
/// even when it could not be saved.
struct SharingGate {
    private var atTaskStart = SharingChoices()
    private var withdrawn = SharingChoices()
    private var reported = SharingChoices()
    private var given = SharingChoices()
    private(set) var revision: UInt64 = 0
    // A pending local review can outlive a withdrawal and restoration between
    // messages, even while idle with no task or connection to invalidate.
    private(set) var choiceRevision: UInt64 = 0
    private(set) var staged: SharingScope?
    // Display only. Staging a grant does not mean the send completed.
    var confirmedObservation: Int? {
        didSet { if confirmedObservation == nil { confirmedWindowText = false } }
    }
    var confirmedWindowText = false

    mutating func beginTask(saved: SharingChoices) {
        revision &+= 1
        staged = nil
        confirmedObservation = nil
        atTaskStart = choices(saved: saved)
        reported = SharingChoices()
        given = SharingChoices()
    }

    /// The brain uses these choices until it gets another observation.
    mutating func give(saved: SharingChoices, scope: SharingScope, includePictures: Bool) -> SharingChoices {
        staged = scope
        confirmedObservation = nil
        given = duringTask(saved: saved)
        // A saved choice for a different model is never a capability for this connection.
        let recipients = Set(scope.providers.compactMap(SharingCompany.init(providerSpec:)))
        for company in given.companies {
            if !recipients.contains(company) {
                if company != scope.checker { given.set(.text, company, false) }
                given.set(.notes, company, false)
            }
            if !includePictures || scope.active != scope.primary || scope.primary.flatMap(SharingCompany.init(providerSpec:)) != company {
                given.set(.pictures, company, false)
            }
        }
        return given
    }
    var stagedIncludesPictures: Bool { given.companies.contains { given.allows(.pictures, $0) } }

    func withdrawnSinceGiven(saved: SharingChoices) -> SharingChoices { given.subtracting(duringTask(saved: saved)) }

    mutating func turn(_ kind: SharingKind, _ company: SharingCompany, on: Bool) {
        let withdrawing = !on
        if withdrawn.allows(kind, company) != withdrawing { choiceRevision &+= 1 }
        withdrawn.set(kind, company, withdrawing)
        if !on { atTaskStart.set(kind, company, false) }
    }

    mutating func savedChoicesWillChange(from old: SharingChoices?, to next: SharingChoices?) {
        if old != next { choiceRevision &+= 1 }
    }

    func choices(saved: SharingChoices) -> SharingChoices { saved.subtracting(withdrawn) }
    func duringTask(saved: SharingChoices) -> SharingChoices { choices(saved: saved).intersection(atTaskStart) }
    /// What this task could share when it started and no longer may. Each loss is returned once.
    mutating func newlyLost(saved: SharingChoices) -> SharingChoices {
        let lost = atTaskStart.subtracting(duringTask(saved: saved)).subtracting(reported)
        reported = atTaskStart.subtracting(duringTask(saved: saved))
        return lost
    }
}

/// Captured before any suspension. A fallback may reorder the configured chain,
/// but cannot change its membership or inherit another route's image permission.
struct SharingScope: Equatable {
    let session: Int
    let task: UInt64
    let screen: Int
    let stream: ObjectIdentifier?
    let consent: UInt64?
    let providers: Set<String>
    let target: DesktopTarget?
    let observation: UUID?
    let capture: CaptureGrantBinding?
    var active: String?
    let primary: String?
    let checker: SharingCompany?

    func matches(_ current: Self, includingPictures: Bool) -> Bool {
        // Only text may follow a fallback within the same approved provider chain.
        var expected = self
        if !includingPictures { expected.active = current.active }
        return expected == current
    }
}

extension LiveSessionController {
    var sharingScope: SharingScope {
        SharingScope(session: generation, task: sharingGate.revision, screen: screenGeneration,
                     stream: screenCaptureEnabled ? windowStream.map(ObjectIdentifier.init) : nil,
                     consent: screenCaptureEnabled ? windowStream?.consentRevision : nil,
                     providers: Set(connectedProviders), target: boundTarget, observation: executor?.sharingObservationID,
                     capture: executor?.currentCaptureBinding, active: connectedProviders.first, primary: imageProvider, checker: checkerCompany)
    }

    /// Read again each time. Settings that are damaged, or changed by something else, count as off.
    private var savedSharing: SharingChoices { preferences.effective.sharing ?? SharingChoices() }

    /// The checker is known only after the handshake. A saved grant may predate
    /// its use as a checker. Name a separate recipient before the first observation.
    func discloseChecker(_ checker: SharingCompany?, providers: [String]) -> Bool {
        guard let checker, !providers.contains(where: { SharingCompany(providerSpec: $0) == checker }) else {
            disclosedChecker = nil
            return true
        }
        guard sharingChoices.allows(.text, checker) else {
            disclosedChecker = nil
            return true
        }
        guard disclosedChecker != checker else { return true }
        let reason = "Canopy stopped before sending. \(checker.name) can check steps using text on screen. "
            + "Turn this off in Settings under Permissions, or try again to continue."
        emergencyStop(reason: reason)
        // The panel's generic stopped state shows a step count instead of the reason.
        guard taskView.state != .ended(.mayHaveChanged) else { return false }
        taskView.blocker = nil
        taskView.state = .ended(.notPossible(reason))
        disclosedChecker = checker
        return false
    }

    /// A stopped first attempt has no connection. Keep the checker visible for retry.
    var checkerRecipient: SharingCompany? {
        guard !plannerLocalOnly, let company = checkerCompany ?? disclosedChecker,
              sharingChoices.allows(.text, company) else { return nil }
        return company
    }

    /// Include paired and connected routes even when the model picker shows another route.
    var sharingPlannerCompanies: [String] {
        var names: [String] = []
        for provider in plannerRoutes.providers + connectedProviders {
            if let name = SharingCompany(providerSpec: provider)?.name, !names.contains(name) { names.append(name) }
        }
        return names
    }

    /// The user's current choices, for Settings.
    var sharingChoices: SharingChoices { sharingGate.choices(saved: savedSharing) }

    /// What the current task may share. Never more than when it started.
    var taskSharing: SharingChoices { sharingGate.duringTask(saved: savedSharing) }

    func beginSharingForTask() {
        guard !taskStarted else { return }
        // The brain starts each task on the configured primary, even on a reused connection.
        if let imageProvider, connectedProviders.first != imageProvider {
            recordActiveProvider(imageProvider)
        }
        sharingGate.beginTask(saved: savedSharing)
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
        sharingGate.savedChoicesWillChange(from: old, to: next)
        let removed = (old ?? SharingChoices()).subtracting(next ?? SharingChoices())
        sharingTurnedOff(removed.companies)
    }

    /// Catches a choice that something else turned off in the saved settings.
    /// An observation that is about to be sent carries the current choices, so it needs no refresh.
    func stopIfSharingWithdrawn(refresh: Bool = false) -> Bool {
        stopIfLocalPlannerWithdrawn() || sharingTurnedOff(sharingGate.newlyLost(saved: savedSharing).companies, refresh: refresh)
    }

    func sharingForBrain(includePictures: Bool = true) -> SharingChoices {
        // A local planner has no company recipients, even if other models have saved grants.
        localPlannerConnected ? SharingChoices() : sharingGate.give(saved: savedSharing, scope: sharingScope, includePictures: includePictures)
    }

    /// AX-only replies use ax.result directly. No ax.text.confirm is expected.
    func sendVoiceAXReply(scope: SharingScope, stillCurrent: @MainActor () -> Bool,
                          reply: @MainActor (SharingChoices) async throws -> Void) async throws -> Bool {
        func valid() -> Bool {
            !Task.isCancelled && scope.matches(sharingScope, includingPictures: false) &&
                stillCurrent() && !stopIfSharingWithdrawn()
        }
        guard valid() else { return false }
        try await reply(sharingForBrain(includePictures: false))
        return valid()
    }

    /// Keep this observation's exact permissions across the socket suspension.
    /// Another eligible recipient cannot authorize a withdrawn company's text.
    func sendSharedVoiceText(on conn: BrainConnection, query: String,
                             stage: @MainActor (SharingChoices) async throws -> Void,
                             stillCurrent: @MainActor () -> Bool) async throws -> Bool {
        guard !Task.isCancelled, connection === conn, stillCurrent(), !stopIfSharingWithdrawn() else { return false }
        let scope = sharingScope
        let staged = sharingForBrain(includePictures: false)
        let generation = observationGeneration
        return try await WindowFrameStream.sendVoiceText(
            stage: { try await stage(staged) },
            stillCurrent: {
                guard connection === conn, generation == observationGeneration else { return false }
                guard scope.matches(sharingScope, includingPictures: false) else {
                    emergencyStop(reason: "The shared window or recipient changed. Share again to continue.", interrupted: true)
                    return false
                }
                let validWindow = stillCurrent()
                let withdrawn = staged.subtracting(taskSharing).companies
                if let company = SharingCompany.allCases.first(where: withdrawn.contains) {
                    emergencyStop(reason: "Canopy stopped because sharing with \(company.name) was turned off", interrupted: true)
                    return false
                }
                return validWindow
            },
            confirm: { try await conn.confirmVoiceText(query) }
        )
    }

    /// A paid request may be waiting for this Mac's confirmation. The brain prepared it with the choices
    /// it was last given, for any company, including one that only checks steps. All must still be on.
    func stopIfBrainHasWithdrawnSharing() -> Bool {
        if let staged = sharingGate.staged,
           !staged.matches(sharingScope, includingPictures: sharingGate.stagedIncludesPictures) ||
            (staged.stream != nil && (sharingGate.stagedIncludesPictures || textAllowed) && windowStream?.consentIsCurrent != true) {
            emergencyStop(reason: "The shared window or recipient changed. Share again to continue.", interrupted: true)
            return true
        }
        let companies = sharingGate.withdrawnSinceGiven(saved: savedSharing).companies
        guard let company = SharingCompany.allCases.first(where: companies.contains) else { return false }
        emergencyStop(reason: "Canopy stopped because sharing with \(company.name) was turned off", interrupted: true)
        return true
    }

    /// True when the task or connection was ended.
    @discardableResult
    private func sharingTurnedOff(_ companies: Set<SharingCompany>, refresh: Bool = true) -> Bool {
        guard !companies.isEmpty else { return false }
        let routes = connectedProviders + preferences.value.providerChain.split(separator: ",").map(String.init)
            + [preferredPlannerModel, plannerFallback, plannerSwitch.pending?.model].compactMap { $0?.providerSpec }
        let recipients = routes.compactMap(SharingCompany.init(providerSpec:)) + [checkerCompany].compactMap { $0 }
        guard let company = recipients.first(where: companies.contains)
        else {
            // The brain may use another company to check a step. Its last observation still carries the old choice.
            if refresh { retireObservation() }
            return false
        }
        if pausedTask != nil || isRunning || liveEnabled || connectionAttempt != nil {
            emergencyStop(reason: "Canopy stopped because you turned off sharing with \(company.name)")
        } else if connection != nil {
            detachSession()
        } else {
            return false
        }
        return true
    }

    private func retireObservation() {
        guard taskStarted, let connection else { return }
        retireTurnObservation()
        Task {
            do { try await connection.invalidateAXObservation() } catch {
                guard self.connection === connection else { return }
                emergencyStop(reason: "Canopy stopped because it could not turn off sharing")
            }
        }
    }

    /// Only the selected model may receive a picture. With no model, nothing leaves this Mac.
    var picturesAllowed: Bool {
        guard let active = connectedProviders.first else { return true }
        return active == imageProvider && taskSharing.allows(.pictures, providerSpec: active)
    }

    /// Rows and visible text are read only when a model that may get this window is
    /// allowed to have them. A task that stays on this Mac needs no company's choice.
    func readsScreenText(sharesWindow: Bool) -> Bool {
        !external && (sharesWindow && textAllowed || plannerLocalOnly)
    }

    var textAllowed: Bool {
        let choices = taskSharing
        return connectedProviders.contains { choices.allows(.text, providerSpec: $0) }
            || checkerCompany.map { choices.allows(.text, $0) } == true
    }
}
