import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct MenuBarRecipientDisclosureTests {
    @Test func unavailableDefaultFailsClosed() {
        let disclosure = MenuBarRecipientDisclosure.unavailable
        #expect(disclosure.tone == .caution)
        #expect(disclosure.headline.contains("unknown"))
        #expect(disclosure.voiceLabel == "Unknown")
        #expect(disclosure.windowLabel == "Unknown")
        #expect(disclosure.fallbackLabel == nil)
        #expect(disclosure.footnote?.contains("Diagnostics") == true)
    }

    @Test func externalAgentSessionDisclosesUnknownRecipientWithoutFallback() {
        var input = CanopyDiagnosticInput()
        input.integrationMode = .externalAgentUsesCanopy
        input.plannerRecipient = .openAI
        input.plannerFallbackRecipient = .anthropic
        input.activeMode = .background
        input.isRunning = true

        let disclosure = MenuBarRecipientDisclosure.from(input: input)
        #expect(disclosure.tone == .caution)
        #expect(disclosure.headline == "External agent · recipient unknown")
        #expect(disclosure.plannerLabel == "External agent (unknown)")
        #expect(disclosure.fallbackLabel == nil)
        #expect(disclosure.footnote?.contains("outside Canopy") == true)
    }

    @Test func unknownRouteStaysUnverifiedAndDoesNotClaimLocal() {
        var input = CanopyDiagnosticInput()
        input.plannerRecipient = .unknown
        input.speechRecipient = .unknown
        input.isRunning = true

        let disclosure = MenuBarRecipientDisclosure.from(input: input)
        #expect(disclosure.tone == .caution)
        #expect(disclosure.headline == "Recipient unverified")
        #expect(disclosure.plannerLabel.contains("unverified"))
        #expect(!disclosure.plannerLabel.lowercased().contains("local"))
    }

    @Test func openRouterNamesDownstreamHostAndDistinctFallback() {
        var input = CanopyDiagnosticInput()
        input.plannerRecipient = .openRouter
        input.plannerFallbackRecipient = .anthropic
        input.activeMode = .dryRun

        let disclosure = MenuBarRecipientDisclosure.from(input: input)
        #expect(disclosure.headline == "Ready · shares when you ask")
        #expect(disclosure.plannerLabel == "OpenRouter (downstream host)")
        #expect(disclosure.fallbackLabel == "Fallback: Anthropic")
        #expect(disclosure.footnote?.contains("Dry run") == true)
    }

    @Test func everyPossibleRecipientIsNamedBeforeAndDuringFallback() {
        let chain = ["openai:first", "anthropic:second", "gemini:third", "anthropic:fourth"]
        var input = CanopyDiagnosticInput()
        for active in [CanopyDiagnosticRecipient.openAI, .anthropic, .unknown] {
            input.plannerRecipient = active
            let disclosure = MenuBarRecipientDisclosure.from(input: input, providers: chain)
            let labels = disclosure.plannerLabel + (disclosure.fallbackLabel ?? "")
            for name in ["OpenAI", "Anthropic", "Google Gemini"] {
                #expect(labels.components(separatedBy: name).count == 2)
                #expect(disclosure.accessibilitySummary.contains(name))
            }
            #expect(!labels.contains("second"))
        }
    }

    @Test func identicalFallbackIsOmitted() {
        var input = CanopyDiagnosticInput()
        input.plannerRecipient = .openAI
        input.plannerFallbackRecipient = .openAI

        let disclosure = MenuBarRecipientDisclosure.from(input: input)
        #expect(disclosure.fallbackLabel == nil)
    }

    @Test func microphoneStatesAvoidFalseLiveClaims() {
        var enabled = CanopyDiagnosticInput()
        enabled.plannerRecipient = .localRuntime
        enabled.speechRecipient = .openAI
        enabled.microphoneEnabled = true
        enabled.microphoneStreaming = false

        let enabledDisclosure = MenuBarRecipientDisclosure.from(input: enabled)
        #expect(enabledDisclosure.headline == "Mic on · not streaming")
        #expect(enabledDisclosure.voiceLabel == "On · not streaming → OpenAI")
        #expect(enabledDisclosure.tone == .caution)

        var active = enabled
        active.microphoneStreaming = true
        let activeDisclosure = MenuBarRecipientDisclosure.from(input: active)
        #expect(activeDisclosure.headline == "Audio streaming → OpenAI")
        #expect(activeDisclosure.voiceLabel == "Streaming → OpenAI (pre-wake-word)")
        #expect(activeDisclosure.tone == .active)

        var inconsistent = CanopyDiagnosticInput()
        inconsistent.plannerRecipient = .localRuntime
        inconsistent.speechRecipient = .localWhisper
        inconsistent.microphoneEnabled = false
        inconsistent.microphoneStreaming = true
        let inconsistentDisclosure = MenuBarRecipientDisclosure.from(input: inconsistent)
        #expect(inconsistentDisclosure.headline == "Sharing state unknown")
        #expect(inconsistentDisclosure.voiceLabel == "Unknown state → This Mac (whisper-cli)")
        #expect(inconsistentDisclosure.tone == .caution)
    }

    @Test func windowCaptureStatesAvoidFalseLiveClaims() {
        var enabled = CanopyDiagnosticInput()
        enabled.plannerRecipient = .openAI
        enabled.windowSharingEnabled = true

        let enabledDisclosure = MenuBarRecipientDisclosure.from(input: enabled)
        #expect(enabledDisclosure.headline == "Window on · frame unverified")
        #expect(enabledDisclosure.windowLabel == "On · frame state unknown → OpenAI")
        #expect(!enabledDisclosure.windowLabel.lowercased().contains("active"))
        #expect(!enabledDisclosure.windowLabel.lowercased().contains("live"))
        #expect(enabledDisclosure.tone == .caution)

        var statusSuggestedHold = enabled
        statusSuggestedHold.statusText = "Observation held: target window changed"
        let statusSuggestedDisclosure = MenuBarRecipientDisclosure.from(input: statusSuggestedHold)
        #expect(statusSuggestedDisclosure.headline == "Window on · frame unverified")
        #expect(statusSuggestedDisclosure.windowLabel == "On · frame state unknown → OpenAI")
        #expect(!statusSuggestedDisclosure.windowLabel.lowercased().contains("none shared"))
        #expect(statusSuggestedDisclosure.tone == .caution)

        var snapshotHeldUnconfirmed = CanopyDiagnosticInput()
        snapshotHeldUnconfirmed.plannerRecipient = .openAI
        snapshotHeldUnconfirmed.windowSharingEnabled = true
        snapshotHeldUnconfirmed.statusText = "target changed"
        let heldSnapshot = CanopyDiagnosticsModel.snapshot(input: snapshotHeldUnconfirmed)
        let unconfirmedDisclosure = MenuBarRecipientDisclosure.from(snapshot: heldSnapshot)
        #expect(unconfirmedDisclosure.headline == "Window on · frame unverified")
        #expect(unconfirmedDisclosure.windowLabel == "On · frame state unknown → OpenAI")

        let confirmedDisclosure = MenuBarRecipientDisclosure.from(
            snapshot: heldSnapshot,
            confirmedWindowHold: true
        )
        #expect(confirmedDisclosure.headline == "Window held · none shared")
        #expect(confirmedDisclosure.windowLabel == "Held · none shared")
        #expect(confirmedDisclosure.tone == .neutral)
    }

    @Test func connectedRouteUsesAuthoritativeStatusInsteadOfMutableDefaults() {
        let activeHosted = MenuBarRecipientDisclosure.resolvePlannerRecipient(
            integrationMode: .canopyUsesPlanner,
            connectionState: .connected,
            isRunning: true,
            plannerModelStatus: "Active: openai:gpt-5",
            preferredPlannerModel: nil,
            providerChain: "fake:demo"
        )
        #expect(activeHosted == .openAI)

        let lastUsedHosted = MenuBarRecipientDisclosure.resolvePlannerRecipient(
            integrationMode: .canopyUsesPlanner,
            connectionState: .connected,
            isRunning: true,
            plannerModelStatus: "Last used: openrouter:vendor/model · Selected: fake:demo",
            preferredPlannerModel: PlannerModelSelection(providerSpec: "fake:demo"),
            providerChain: "fake:demo"
        )
        #expect(lastUsedHosted == .openRouter)

        let unconfirmedDuringRun = MenuBarRecipientDisclosure.resolvePlannerRecipient(
            integrationMode: .canopyUsesPlanner,
            connectionState: .connected,
            isRunning: true,
            plannerModelStatus: nil,
            preferredPlannerModel: nil,
            providerChain: "fake:demo"
        )
        #expect(unconfirmedDuringRun == .unknown)

        let pendingSwitch = MenuBarRecipientDisclosure.resolvePlannerRecipient(
            integrationMode: .canopyUsesPlanner,
            connectionState: .connected,
            isRunning: true,
            plannerModelStatus: "Switch pending: fake:demo",
            preferredPlannerModel: PlannerModelSelection(providerSpec: "fake:demo"),
            providerChain: "fake:demo"
        )
        #expect(pendingSwitch == .unknown)

        let idleConfigured = MenuBarRecipientDisclosure.resolvePlannerRecipient(
            integrationMode: .canopyUsesPlanner,
            connectionState: .disconnected,
            isRunning: false,
            plannerModelStatus: nil,
            preferredPlannerModel: nil,
            providerChain: "fake:demo"
        )
        #expect(idleConfigured == .demo)
    }

    @Test func liveSpeechRecipientNeverDefaultsToLocalAndHonorsBrainMismatch() {
        // No saved role routes and no Brain-reported live STT route (e.g. CANOPY_STT=openai):
        // must fail closed to .unknown with caution tone, never localWhisper.
        let unconfirmedLive = MenuBarRecipientDisclosure.resolveSpeechRecipient(
            liveRouteReportedByBrain: nil,
            savedRouteSpec: nil,
            microphoneActive: true
        )
        #expect(unconfirmedLive == .unknown)

        var activeUnconfirmed = CanopyDiagnosticInput()
        activeUnconfirmed.plannerRecipient = .localRuntime
        activeUnconfirmed.speechRecipient = unconfirmedLive
        activeUnconfirmed.microphoneEnabled = true
        activeUnconfirmed.microphoneStreaming = true
        let activeDisclosure = MenuBarRecipientDisclosure.from(input: activeUnconfirmed)
        #expect(activeDisclosure.headline == "Audio streaming · recipient unverified")
        #expect(activeDisclosure.voiceLabel == "Streaming → Unknown / custom (unverified)")
        #expect(activeDisclosure.tone == .caution)
        #expect(activeDisclosure.footnote?.contains("Brain") == true)

        var enabledUnconfirmed = activeUnconfirmed
        enabledUnconfirmed.microphoneStreaming = false
        let enabledDisclosure = MenuBarRecipientDisclosure.from(input: enabledUnconfirmed)
        #expect(enabledDisclosure.headline == "Mic on · not streaming")
        #expect(enabledDisclosure.tone == .caution)

        // Mismatch: saved route says local whisper, Brain reports OpenAI live route.
        let mismatchedLive = MenuBarRecipientDisclosure.resolveSpeechRecipient(
            liveRouteReportedByBrain: "openai:gpt-4o-mini-transcribe",
            savedRouteSpec: "local:whisper-cli",
            microphoneActive: true
        )
        #expect(mismatchedLive == .openAI)

        var activeMismatch = activeUnconfirmed
        activeMismatch.speechRecipient = mismatchedLive
        let mismatchDisclosure = MenuBarRecipientDisclosure.from(input: activeMismatch)
        #expect(mismatchDisclosure.headline == "Audio streaming → OpenAI")
        #expect(mismatchDisclosure.voiceLabel == "Streaming → OpenAI (pre-wake-word)")
        #expect(mismatchDisclosure.tone == .active)

        // Saved route alone is also ignored while mic is active without Brain confirmation.
        let savedOnlyWhileLive = MenuBarRecipientDisclosure.resolveSpeechRecipient(
            liveRouteReportedByBrain: nil,
            savedRouteSpec: "local:whisper-cli",
            microphoneActive: true
        )
        #expect(savedOnlyWhileLive == .unknown)

        // Confirmed local Whisper reported by Brain can show local tone.
        let confirmedLocal = MenuBarRecipientDisclosure.resolveSpeechRecipient(
            liveRouteReportedByBrain: "local:whisper-cli",
            savedRouteSpec: nil,
            microphoneActive: true
        )
        #expect(confirmedLocal == .localWhisper)

        // Missing saved route while mic is off stays unknown rather than inventing localWhisper.
        let missingWhileOff = MenuBarRecipientDisclosure.resolveSpeechRecipient(
            liveRouteReportedByBrain: nil,
            savedRouteSpec: nil,
            microphoneActive: false
        )
        #expect(missingWhileOff == .unknown)
    }

    @Test func localOnlyBlocksRemotePlannerRoute() {
        var input = CanopyDiagnosticInput()
        input.plannerRecipient = .anthropic
        input.localOnly = true

        let disclosure = MenuBarRecipientDisclosure.from(input: input)
        #expect(disclosure.headline == "Blocked by Local-only")
        #expect(disclosure.tone == .caution)
        #expect(disclosure.footnote?.contains("blocks this remote planner route") == true)
    }

    @Test func demoSimulationDisclosesOfflineStatus() {
        var idle = CanopyDiagnosticInput()
        idle.plannerRecipient = .demo
        let idleDisclosure = MenuBarRecipientDisclosure.from(input: idle)
        #expect(idleDisclosure.headline == "Offline · no external recipient")
        #expect(idleDisclosure.tone == .local)

        var running = idle
        running.isRunning = true
        let runningDisclosure = MenuBarRecipientDisclosure.from(input: running)
        #expect(runningDisclosure.headline == "Offline simulation running")
        #expect(runningDisclosure.tone == .local)
    }

    @Test func disclosureExcludesEndpointsKeysAndRawIdentifiers() {
        var input = CanopyDiagnosticInput()
        input.plannerRecipient = .openRouter
        input.speechRecipient = .openAI
        input.target = .bound("com.example.SecretApp")
        input.statusText = "POST https://api.example.invalid/v1/chat Bearer sk-secret-123456"
        input.plannerStatusText = "openrouter:vendor/model-alpha"
        input.microphoneEnabled = true
        input.windowSharingEnabled = true

        let disclosure = MenuBarRecipientDisclosure.from(input: input)
        let combined = [
            disclosure.headline,
            disclosure.plannerLabel,
            disclosure.fallbackLabel ?? "",
            disclosure.voiceLabel,
            disclosure.windowLabel,
            disclosure.footnote ?? "",
            disclosure.accessibilitySummary
        ].joined(separator: "\n")

        #expect(!combined.contains("https://"))
        #expect(!combined.contains("api.example.invalid"))
        #expect(!combined.contains("sk-secret-123456"))
        #expect(!combined.contains("com.example.SecretApp"))
        #expect(!combined.contains("model-alpha"))
    }

    @Test func menuBarPopoverViewSupportsLegacyAndDisclosureInitializers() {
        var text = ""
        var mode = BrainExecutionMode.dryRun
        var mic = false
        var screen = false
        var diagnosticsOpened = false

        let legacyView = MenuBarPopoverView(
            commandText: Binding(get: { text }, set: { text = $0 }),
            executionMode: Binding(get: { mode }, set: { mode = $0 }),
            micEnabled: Binding(get: { mic }, set: { mic = $0 }),
            screenCaptureEnabled: Binding(get: { screen }, set: { screen = $0 }),
            isRunning: false,
            onRun: {},
            onUndo: {},
            onStop: {},
            onOpenMain: {},
            onOpenOnboarding: {}
        )
        #expect(legacyView.recipientDisclosure == .unavailable)
        #expect(legacyView.onOpenDiagnostics == nil)

        let disclosedView = MenuBarPopoverView(
            commandText: Binding(get: { text }, set: { text = $0 }),
            executionMode: Binding(get: { mode }, set: { mode = $0 }),
            micEnabled: Binding(get: { mic }, set: { mic = $0 }),
            screenCaptureEnabled: Binding(get: { screen }, set: { screen = $0 }),
            isRunning: false,
            recipientDisclosure: .from(input: CanopyDiagnosticInput()),
            onOpenDiagnostics: { diagnosticsOpened = true },
            onRun: {},
            onUndo: {},
            onStop: {},
            onOpenMain: {},
            onOpenOnboarding: {}
        )
        disclosedView.onOpenDiagnostics?()
        #expect(diagnosticsOpened)
        #expect(disclosedView.recipientDisclosure.headline == "Offline · no external recipient")
    }
}
