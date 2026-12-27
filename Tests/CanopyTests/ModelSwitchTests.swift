import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct ModelSwitchTests {
    private let first = PlannerModelSelection(routeID: "ollama", modelID: "first")
    private let local = PlannerModelSelection(routeID: "ollama", modelID: "second")
    private let hosted = PlannerModelSelection(routeID: "openai", modelID: "gpt-6-luna")
    private let goal = "Explain sorting"

    private func fixture(_ body: (LiveSessionController) throws -> Void) rethrows {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defaults.set(false, forKey: "canopy.autoStartBrain")
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.setHUDVisible(true)
        session.selectPlannerModel(first)
        session.activeMode = .dryRun
        // No suspension until the old turn and any reviewed turn have been
        // stopped. Their queued connection attempts must fail the generation check.
        defer { session.emergencyStop() }
        try body(session)
    }

    private func submit(_ session: LiveSessionController) throws {
        session.draft.editorText.wrappedValue = goal
        try #require(session.submitDraft())
        try #require(session.isRunning)
    }

    @Test func switchRetiresAuthorityAndOnlyExplicitReviewStartsANewPlan() throws {
        try fixture { session in
            try submit(session)
            let previous = session.generation
            let gate = LiveExecutionAuthority(mode: .dryRun)
            try #require(gate.admit(detector: nil))
            session.authority = gate
            session.currentTurn?.receiveReply("Hidden reply")
            session.recordConnectedProviders([first.providerSpec])
            session.screenCaptureEnabled = true
            session.selectPlannerModel(local)
            #expect(!gate.isActive && session.generation > previous)
            #expect(!session.isRunning && !session.liveEnabled && session.connection == nil)
            #expect(session.grant == nil && session.authority == nil && session.pausedTask == nil)
            #expect(session.connectedProviders.isEmpty && session.lastGoalText.isEmpty)
            #expect(session.conversations.selectedConversation?.entries.count == 1)
            let old = try #require(session.modelSwitchReview)
            #expect(old.request == goal)
            session.draft.editorText.wrappedValue = "Give an example"
            #expect(!session.sendModelSwitchReview(old))
            let shown = try #require(session.modelSwitchReview)
            #expect(shown.request == "Previous request (context only)\nExplain sorting\n\nFollow-up\nGive an example")
            session.activeMode = .drive
            try #require(session.sendModelSwitchReview(shown))
            #expect(session.activeMode == .dryRun && session.grant == nil && session.boundTarget == nil)
            #expect(session.activeRequest == shown.request && session.draft.text.isEmpty)
            #expect(!session.sendModelSwitchReview(shown))
            session.beginSharingForTask()
            session.recordConnectedProviders([first.providerSpec])
            #expect(!session.maySendModelReview(shown))
            session.recordConnectedProviders([local.providerSpec])
            #expect(session.maySendModelReview(shown))
            session.emergencyStop()
            #expect(!session.maySendModelReview(shown))
        }
    }

    @Test(arguments: ["response", "handoff", "failed", "stale", "uncertainWrite"])
    func actReplyOnlyOffersTheTypedQuestion(_ outcome: String) async throws {
        let mac = TestMac()
        defer { mac.erase() }
        let session = mac.launch().session
        session.setHUDVisible(true)
        session.selectPlannerModel(first)
        session.activeMode = .drive
        session.draft.editorText.wrappedValue = goal
        try #require(session.beginTurn(goal: goal, target: nil, mode: .drive))
        session.recordModelIntent(goal: goal)
        try #require(session.modelIntentID != nil)
        session.clearSubmittedDraft()
        session.isRunning = true
        session.taskStarted = true
        if outcome == "uncertainWrite" {
            session.currentTurn?.record(id: "edit", kind: "type", verified: false, certainty: .possiblySent)
        }
        let reply = "Equal keys keep their original order."
        let status = outcome == "uncertainWrite" ? "response" : outcome
        await session.handleServerEvent(.plannerResult(status: status, summary: reply))
        session.selectPlannerModel(local)
        if outcome == "response" {
            let entry = try #require(session.conversations.selectedConversation?.entries.last)
            #expect(entry.status == .completed && entry.reply == reply)
            #expect(session.modelSwitchReview?.request == goal)
        } else {
            #expect(session.modelSwitchOffer == nil && session.modelSwitchReview == nil)
        }
        #expect(!session.isRunning && session.grant == nil)
    }

    @Test func hostedRequestNeedsConfirmationAndItsOwnCurrentTextChoice() throws {
        try fixture { session in
            try submit(session)
            session.setSharing(.text, company: "Google", enabled: true)
            session.selectPlannerModel(hosted)
            #expect(session.modelSwitchReview == nil)
            let online = try #require(session.onlineConfirmation)
            try #require(session.confirmOnline(online))
            #expect(session.modelSwitchReview == nil)
            session.setSharing(.pictures, company: "OpenAI", enabled: true)
            #expect(session.modelSwitchReview == nil)
            session.setSharing(.text, company: "OpenAI", enabled: true)
            let shown = try #require(session.modelSwitchReview)
            #expect(shown.recipient.contains("OpenAI") && shown.request == goal)
            session.setSharing(.text, company: "OpenAI", enabled: false)
            #expect(!session.sendModelSwitchReview(shown))
            session.setSharing(.text, company: "OpenAI", enabled: true)
            #expect(!session.sendModelSwitchReview(shown))
            let current = try #require(session.modelSwitchReview)
            try #require(session.sendModelSwitchReview(current))
            session.recordConnectedProviders([hosted.providerSpec])
            session.beginSharingForTask()
            #expect(session.maySendModelReview(current))
            session.setSharing(.text, company: "OpenAI", enabled: false)
            #expect(!session.isRunning && !session.maySendModelReview(current))
        }
    }

    @Test func pausedHostedModelStillAllowsLocalCommandsButCannotResend() throws {
        try fixture { session in
            try submit(session)
            session.selectPlannerModel(hosted)
            let online = try #require(session.onlineConfirmation)
            try #require(session.confirmOnline(online))
            try #require(session.setSharing(.text, company: "OpenAI", enabled: true))
            let shown = try #require(session.modelSwitchReview)

            try #require(session.preferences.update { $0.localOnly = true })
            #expect(session.preferredPlannerModel == hosted && session.needsOnlineConfirmation)
            #expect(session.modelSwitchReview == nil && !session.sendModelSwitchReview(shown))
            let selected = session.plannerRoutes.route(pairedRequest: false)
            #expect(selected == [hosted.providerSpec])
            #expect(session.permittedChain(selected.joined(separator: ",")).isEmpty)
            session.draft.editorText.wrappedValue = "open Safari"
            try #require(session.submitDraft())
            #expect(session.activeMode == .dryRun && session.activeRequest == "open Safari")
        }
    }

    @Test func subscriptionNeedsPlanAccessAfterConfirmingANewCompany() throws {
        try fixture { session in
            let codex = PlannerModelSelection(routeID: "codex-app-server", modelID: "chat")
            let antigravity = PlannerModelSelection(routeID: "antigravity-acp", modelID: "gemini")
            try #require(session.saveChosenModel(codex))
            try submit(session)
            session.selectPlannerModel(antigravity)
            let offer = try #require(session.modelSwitchOffer)
            session.draft.editorText.wrappedValue = "Show an example"
            let unsent = "Pip hasn’t resent your request to the selected model."
            #expect(session.modelSwitchNotice == "\(unsent) Confirm online access for Google in Settings to continue.")
            let online = try #require(session.onlineConfirmation)
            try #require(session.confirmOnline(online))
            try #require(session.setSharing(.text, company: "Google", enabled: true))
            #expect(!session.plannerCloudConsent && !session.allowsModelIntent(offer))
            #expect(session.modelSwitchNotice == "\(unsent) Authorize your Google plan in Settings to continue.")
            #expect(session.modelSwitchReview == nil && !session.isRunning)
            #expect(session.draft.text == "Show an example" && session.modelSwitchOffer == offer)

            // Settings verifies this exact plan before saving it.
            try #require(session.saveChosenModel(antigravity))
            let review = try #require(session.modelSwitchReview)
            #expect(review.request.hasSuffix("Show an example") && session.modelSwitchNotice == nil)
            try #require(session.preferences.update { $0.subscriptionAllowCloud = false })
            #expect(!session.sendModelSwitchReview(review))
            #expect(session.draft.text == "Show an example" && session.modelSwitchOffer == offer)
        }
    }

    @Test func noticesOnlyDescribeTheResendAfterACompletedHostedRequest() throws {
        try fixture { session in
            try #require(session.saveChosenModel(hosted))
            try submit(session)
            session.finishTurn(.completed, summary: "Original answer")
            session.isRunning = false
            session.selectPlannerModel(.init(routeID: "gemini", modelID: "gemini-3.5-flash-lite"))
            let unsent = "Pip hasn’t resent your request to the selected model."
            #expect(session.modelSwitchNotice == "\(unsent) Confirm online access for Google in Settings to continue.")
            let online = try #require(session.onlineConfirmation)
            try #require(session.confirmOnline(online))
            #expect(session.modelSwitchNotice == "\(unsent) Text sharing with Google is off in Privacy.")
            #expect(session.conversations.selectedConversation?.entries.last?.reply == "Original answer")
        }
    }

    @Test func localPlannerConsentDoesNotMoveWithEitherPicker() throws {
        try fixture { session in
            try #require(session.preferences.update { $0.localPlannerConsent = true })
            session.selectPlannerModel(local)
            #expect(!session.localPlannerChosen)
            try #require(session.preferences.update { $0.localPlannerConsent = true })
            try #require(session.saveChosenModel(first))
            #expect(!session.localPlannerChosen)
        }
    }

    @Test func dismissalSurvivesAnotherSwitch() throws {
        try fixture { session in
            try submit(session)
            session.selectPlannerModel(local)
            let shown = try #require(session.modelSwitchReview)
            session.dismissModelSwitch()
            session.selectPlannerModel(first)
            #expect(session.modelSwitchOffer == nil && !session.sendModelSwitchReview(shown))
        }
    }

    @Test func oldReviewCannotFollowASecondSwitchOrChatChange() throws {
        try fixture { session in
            try submit(session)
            session.selectPlannerModel(local)
            let original = try #require(session.modelSwitchReview)
            session.selectPlannerModel(first)
            session.selectPlannerModel(local)
            #expect(!session.sendModelSwitchReview(original))
            let latest = try #require(session.modelSwitchReview)
            _ = session.conversations.newConversation()
            #expect(!session.sendModelSwitchReview(latest) && session.modelSwitchOffer == nil)
        }
    }

    @Test(arguments: ["private", "loaded", "step", "secret", "uncertain", "reply"])
    func omittedContext(_ kind: String) throws {
        try fixture { session in
            if kind == "private" { session.conversations.setPrivate(true) }
            if kind == "loaded" {
                session.draft.load(goal)
                try #require(session.submitDraft())
            } else {
                try submit(session)
            }
            if kind == "step", let id = session.activeEntryID {
                session.conversations.recordStep(.init(id: "effect", summary: "Changed", verification: .verified), for: id)
            }
            if kind == "uncertain" { session.emergencyStop(unresolvedEffect: true) }
            session.selectPlannerModel(local)
            if kind == "secret" { session.draft.editorText.wrappedValue = "My password is blue horse 42" }
            if kind == "reply" { session.draft.load("Untrusted history reply") }
            #expect(session.modelSwitchReview == nil && !session.isRunning)
            if kind == "private" { #expect(session.modelIntentID == nil && session.modelSwitchOffer == nil) }
        }
    }

    @Test func delayedHostedCheckCannotOverrideNewLocalChoiceOrRestoreBackup() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        await run.connections.look().value
        await run.connections.use("gemini:gemini-4-carbon", agreed: true)?.value
        await run.connections.use("ollama:qwen3-vl:8b", agreed: false, as: .backup)?.value
        try #require(run.session.plannerFallback != nil)
        mac.checks.pauseNextReply()
        defer { mac.checks.releaseReply() }
        mac.checks.answer = .success(0.005)
        let check = try #require(run.connections.use(hosted.providerSpec, agreed: true))
        for _ in 0..<500 where !mac.checks.isWaiting { await Task.yield() }
        try #require(mac.checks.isWaiting)
        let old = BrainConnection()
        run.session.connection = old
        run.session.selectPlannerModel(local)
        mac.checks.releaseReply()
        await check.value
        #expect(run.session.preferredPlannerModel == local)
        #expect(run.session.plannerFallback == nil && !run.connections.isChecking)
        #expect(!run.connections.canRetry(hosted.providerSpec))
        #expect(abs(run.session.replyReservationsUSD - 0.005) < 0.000001)
        await run.session.handleServerEvent(.plannerModelSwitch(id: UUID(), status: "applied", model: hosted, code: nil))
        #expect(run.session.preferredPlannerModel == local && run.session.connectedProviders.isEmpty)

        // Queued immediate events must not settle or charge the next turn.
        let session = run.session
        try #require(session.beginTurn(goal: goal, target: nil, mode: .dryRun))
        session.connection = BrainConnection()
        session.isRunning = true
        defer { session.emergencyStop() }
        await session.receiveDuringAction(.taskUpdated(status: "completed", summary: "Late"), on: old)
        await session.receiveDuringAction(.budgetReservation(UUID(), committedUSD: 0.1), on: old)
        #expect(session.isRunning && session.activeRequest == goal)
        #expect(!session.unreportedReservation && session.committedUSD == 0)
    }
}
