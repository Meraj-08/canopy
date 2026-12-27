import CanopyBrainClient
import Foundation

/// Only identifiers survive between turns. The workspace renders the exact text
/// again from the selected conversation and asks before making a new request.
struct ModelSwitchOffer: Equatable {
    let entryID: UUID
    let conversationID: UUID
    let model: PlannerModelSelection
    let generation: Int
}

struct ModelSwitchReview: Equatable {
    let offer: ModelSwitchOffer
    let request: String
    let draftRevision: UUID
    let settingsRevision: Int

    static func compose(goal: String, followUp: String) -> String? {
        let request = followUp.isEmpty ? goal :
            "Previous request (context only)\n\(goal)\n\nFollow-up\n\(followUp)"
        guard !goal.isEmpty, request.utf8.count <= 4096, !request.contains("[redacted]"),
              RequestGuard.allows(request) else { return nil }
        let scan = PromptInjectionFilter().sanitizeUntrusted(request)
        guard !scan.detectedInjection, scan.redactionResult.redactionCount == 0 else { return nil }
        return request
    }

    var recipient: String {
        let model = offer.model
        return "\(ModelIdentity(model).company ?? "this Mac") (\(model.providerSpec))"
    }
}

extension LiveSessionController {
    func recordModelIntent(goal: String) {
        guard !external, !conversations.isPrivate,
              draft.isTypedSubmission(draft.text),
              draft.text.trimmingCharacters(in: .whitespacesAndNewlines) == goal,
              let entry = conversations.selectedConversation?.entries.last,
              entry.id == activeEntryID, entry.goal == goal,
              ModelSwitchReview.compose(goal: goal, followUp: "") != nil else { return }
        modelIntentID = entry.id
    }

    /// Switching ends the old task, including any checkpoint. A new model
    /// never inherits a socket, an observation, an approval or a writer.
    func retireModelSession() {
        modelSwitchOffer = nil
        if currentTurn?.usedAppNotes == true || authority?.hasUnresolvedWrite == true || pausedTask != nil {
            modelIntentID = nil
        }
        if isRunning || currentTurn != nil || liveEnabled || pausedTask != nil || grant != nil {
            emergencyStop(reason: "Stopped for a model change.")
        } else {
            detachSession()
            invalidateGuidance()
        }
        discardPausedTask()
        taskView.canUndo = false
        disclosedChecker = nil
        beginHandoffProgress(goal: "", mode: activeMode)
        appExperience = AppExperience()
        requiresFreshSetupPlan = true
    }

    private func eligibleIntent(_ entry: ConversationEntry) -> Bool {
        entry.steps.isEmpty && [.completed, .preview, .stopped].contains(entry.status)
    }

    func offerModelIntent(to model: PlannerModelSelection) {
        guard !conversations.isPrivate, let chat = conversations.selectedConversation,
              let entry = chat.entries.last, entry.id == modelIntentID, entry.id == activeEntryID,
              eligibleIntent(entry) else { return }
        modelSwitchOffer = ModelSwitchOffer(entryID: entry.id, conversationID: chat.id,
                                            model: model, generation: generation)
    }

    func dismissModelSwitch() {
        modelIntentID = nil
        modelSwitchOffer = nil
    }

    var modelSwitchNotice: String? {
        guard let offer = modelSwitchOffer, offer.generation == generation,
              let company = ModelIdentity(offer.model).company, !conversations.isPrivate,
              preferredPlannerModel == offer.model else { return nil }
        let unsent = "Pip hasn’t resent your request to the selected model."
        if plannerLocalOnly || !plannerRoutes.confirmed {
            return "\(unsent) Confirm online access for \(company) in Settings to continue."
        }
        if !hasModelSwitchAccess(to: offer.model) {
            return "\(unsent) Authorize your \(company) plan in Settings to continue."
        }
        if !sharingChoices.allows(.text, company: company) {
            return "\(unsent) Text sharing with \(company) is off in Privacy."
        }
        return nil
    }

    private func hasModelSwitchAccess(to model: PlannerModelSelection) -> Bool {
        !isSubscriptionModel(model) || (plannerCloudConsent && isSupportedSubscriptionModel(model))
    }

    func allowsModelIntent(_ offer: ModelSwitchOffer) -> Bool {
        let model = offer.model
        guard generation == offer.generation, !external, !conversations.isPrivate,
              conversations.selectedID == offer.conversationID, conversations.failure == nil,
              conversations.loadState == .readable, !conversations.unsavedFinish,
              !preferences.unreadable, preferredPlannerModel == model, hasModelSwitchAccess(to: model),
              plannerRoutes.personal == [model.providerSpec], routeRefusal == nil else { return false }
        if ModelIdentity.isLocal(model) { return !model.modelID.lowercased().contains("cloud") }
        guard let company = SharingCompany(providerSpec: model.providerSpec) else { return false }
        return !plannerLocalOnly && plannerRoutes.confirmed && sharingChoices.allows(.text, company)
    }

    func maySendModelReview(_ shown: ModelSwitchReview) -> Bool {
        guard allowsModelIntent(shown.offer), activeMode == .dryRun, isRunning, !liveEnabled,
              grant == nil, boundTarget == nil, currentTurn != nil,
              connectedProviders == [shown.offer.model.providerSpec],
              let entries = conversations.selectedConversation?.entries, entries.count >= 2,
              entries.last?.id == currentTurn?.entryID, entries.last?.goal == shown.request,
              entries.last?.status == .running,
              entries[entries.count - 2].id == shown.offer.entryID,
              eligibleIntent(entries[entries.count - 2]) else { return false }
        return taskSharing.allows(.text, providerSpec: shown.offer.model.providerSpec)
    }

    var modelSwitchReview: ModelSwitchReview? {
        guard let offer = modelSwitchOffer, allowsModelIntent(offer),
              canApplySetup, canRecord, connection == nil, pausedTask == nil, currentTurn == nil,
              !backgroundSchedule.running, pipWatch.phase == .closed,
              let entry = conversations.selectedConversation?.entries.last,
              entry.id == offer.entryID, entry.id == activeEntryID, eligibleIntent(entry) else { return nil }
        let followUp = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard followUp.isEmpty || draft.isTypedSubmission(draft.text),
              let request = ModelSwitchReview.compose(goal: entry.goal, followUp: followUp) else { return nil }
        return ModelSwitchReview(offer: offer, request: request, draftRevision: draft.revision,
                                 settingsRevision: preferences.effective.revision)
    }

    @discardableResult
    func sendModelSwitchReview(_ shown: ModelSwitchReview) -> Bool {
        guard shown == modelSwitchReview, admitRequest(shown.request), canStart(.dryRun, target: nil) else { return false }
        // Windowless Plan only, even if the source task used Act. Never submit
        // a correction, Resume, an app note selection or a saved execution mode.
        enterPlanOnly()
        guard beginTurn(goal: shown.request, target: nil, mode: .dryRun) else {
            leavePlanOnly()
            return false
        }
        guard reserve(shown.request, mode: .dryRun) else {
            finishTurn(.refused, summary: statusLine)
            leavePlanOnly()
            return false
        }
        enterTask(resuming: false)
        clearSubmittedDraft()
        start(shown.request, mode: .dryRun, target: nil, notes: nil, modelReview: shown)
        return true
    }
}
