import AppKit
@testable import CanopyBrainClient
import CanopyCore
import CanopySpeech
import Foundation
import SwiftUI
import Testing
@testable import Canopy

@MainActor
@Suite("Creative workflow interaction", .serialized)
struct CreativeWorkflowInteractionTests {
    private func makeSession(writer: ExecutionBroker? = nil,
                             foreground: @escaping @MainActor () -> DesktopTarget? = { nil }) throws
        -> (LiveSessionController, () -> Void) {
        let domain = "CreativeWorkflow." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defaults.set(false, forKey: "canopy.autoStartBrain")
        let choice = VoiceChoice(defaults: defaults, environment: [:], helper: nil, listMicrophones: { [] })
        let session = LiveSessionController(defaults: defaults, foreground: foreground,
                                            voiceChoice: choice, isolatedWriter: writer)
        session.setHUDVisible(true)
        session.activeMode = .drive
        return (session, { defaults.removePersistentDomain(forName: domain) })
    }

    private func startActiveStroke(on session: LiveSessionController, writer: ExecutionBroker,
                                   commandID: String = "stroke-1") throws
        -> (LiveExecutionAuthority, BrainConnection, ExecutionBroker.Grant) {
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(
            #"{"cmd_id":"\#(commandID)","kind":"canvas","args":{"canvas_op":"draw"}}"#.utf8))
        gate.received(.execute(action))
        let revision = try #require(gate.activeRevision)
        try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 30,
                                       commandID: commandID))
        let grant = try writer.local(commandID)
        try writer.consume(grant, command: commandID, body: Data([1]))
        let socket = BrainConnection(authority: gate)
        session.grant = grant
        session.authority = gate
        session.connection = socket
        session.isRunning = true
        session.taskStarted = true
        try #require(session.beginTurn(goal: "Draw a curve", target: nil, mode: .drive))
        return (gate, socket, grant)
    }

    private func renderedSize<V: View>(of view: V) throws -> CGSize {
        let image = try RenderSupport.image(of: view)
        #expect(RenderSupport.colourCount(image) > 20)
        return image.size
    }

    @Test(arguments: [false, true])
    func stopOrTakeoverDuringStrokeSurfacesHistoryCheckInPanelAndMenuBarAndClearsOnRelease(takeover: Bool) throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try ExecutionBroker(directory: directory)
        let (session, cleanup) = try makeSession(writer: writer)
        defer { session.emergencyStop(); cleanup() }

        let (gate, socket, grant) = try startActiveStroke(on: session, writer: writer)
        try #require(gate.commitWrite())

        // Stop or human takeover mid-stroke must fence writes, retain the history socket,
        // and preserve BOTH typed facts: control released (companion.state == .stopped)
        // and unresolved ink (taskState == .ended(.mayHaveChanged)).
        session.emergencyStop(
            reason: takeover ? "Pip stopped because you took over." : "Stopped",
            takeover: takeover
        )
        writer.returned(grant, verified: false)

        #expect(!session.isRunning && !gate.isActive && !gate.commitWrite())
        #expect(session.pausedTask == nil)
        #expect(session.connection === socket && session.stoppedWrite != nil)
        #expect(session.taskState == .ended(.mayHaveChanged))
        #expect(session.companion.state == .stopped)
        let stopped = session.hudPresentation()
        #expect(stopped.activity == .stoppedUnverified && stopped.stoppedNeedsCheck)
        #expect(stopped.look == .unverified)
        #expect(stopped.compactLabel?.title == "Stopped · Check window")
        #expect(stopped.accessibilityValue == stopped.compactLabel?.title)

        let talk = PanelTalk()
        let panelBeforeNotice = try renderedSize(
            of: ConnectedCommandPanel(session: session, openPip: {}, openHistory: {},
                                      openSettings: {}, hidePip: {}, closePanel: {}, talk: talk)
        )
        let menuBeforeNotice = try renderedSize(
            of: ConnectedMenuBar(session: session, openPip: {}, openHistory: {}, openSettings: {})
        )

        let token = UUID()
        let wire = #"{"type":"history.check","session":"s","data":{"token":"\#(token.uuidString)","app":"com.apple.freeform","kind":"canvas","cmd_id":"stroke-1"}}"#
        let notice = try #require(HistoryCheck(wire: wire, session: "s"))
        session.receiveHistoryCheck(notice)
        #expect(session.canCheckHistory(token, on: socket))

        // Both Pip's expanded panel and the menu bar must render the pending check notice
        // inside their designed widths without expanding Pip horizontally.
        let panelWithNotice = try renderedSize(
            of: ConnectedCommandPanel(session: session, openPip: {}, openHistory: {},
                                      openSettings: {}, hidePip: {}, closePanel: {}, talk: talk)
        )
        #expect(panelWithNotice.width <= Theme.Size.panelWidth + 1)
        #expect(panelWithNotice.height > panelBeforeNotice.height + 40)

        let menuWithNotice = try renderedSize(
            of: ConnectedMenuBar(session: session, openPip: {}, openHistory: {}, openSettings: {})
        )
        #expect(menuWithNotice.width <= 341)
        #expect(menuWithNotice.height > menuBeforeNotice.height + 40)

        // A rejected release keeps the uncertain state, stopped control state, and native write fence intact.
        session.checkingHistory = token
        session.receiveHistoryCheck(.result(false, token: token))
        #expect(session.historyCheck == notice && session.connection === socket)
        #expect(session.taskState == .ended(.mayHaveChanged))
        #expect(session.companion.state == .stopped)
        #expect(writer.hasBlockingReceipts)

        // Confirmed release clears the stale warning back to idle (never false success).
        session.checkingHistory = token
        session.receiveHistoryCheck(.result(true, token: token))
        #expect(session.historyCheck == nil && session.connection == nil)
        #expect(!writer.hasBlockingReceipts)
        #expect(session.taskState == .idle)
        #expect(session.hudActivity() == .idle)
        #expect(session.statusLine == "Checked. You can make a new request.")

        let panelAfterRelease = try renderedSize(
            of: ConnectedCommandPanel(session: session, openPip: {}, openHistory: {},
                                      openSettings: {}, hidePip: {}, closePanel: {}, talk: talk)
        )
        #expect(panelAfterRelease.height < panelWithNotice.height)
    }

    @Test func historyCheckReleaseKeepsUncertainStateWhileAnotherBlockingReceiptRemains() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try ExecutionBroker(directory: directory)
        let (session, cleanup) = try makeSession(writer: writer)
        defer { session.emergencyStop(); cleanup() }

        // Seed an older unacknowledged write receipt alongside the current stopped stroke.
        let older = try writer.local("earlier-stroke")
        try writer.consume(older, command: "earlier", body: Data([9]))
        writer.returned(older, verified: false)
        writer.finish(older, stopped: true)
        try #require(writer.hasBlockingReceipts)

        // Acknowledge older? No — leave it unacknowledged, and simulate a Brain-only history check
        // release where the broker still blocks future writes.
        let socket = BrainConnection()
        session.connection = socket
        session.endTask(.stopped, summary: "Stopped", unresolved: true)
        session.companion.finishTask(status: "unverified", text: "Check target", listening: false)
        let token = UUID()
        session.receiveHistoryCheck(.check(token, "Check the canvas."))
        session.checkingHistory = token
        session.receiveHistoryCheck(.result(true, token: token))

        #expect(writer.hasBlockingReceipts)
        #expect(session.statusLine.contains("Changes are still blocked"))
        #expect(session.taskState == .ended(.mayHaveChanged))
        #expect(session.hudActivity() == .unverified)
    }

    @Test func remoteStopWithPreDeliveredHistoryCheckRetainsMatchingNotice() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try ExecutionBroker(directory: directory)
        let (session, cleanup) = try makeSession(writer: writer)
        defer { session.emergencyStop(); cleanup() }

        let (gate, socket, grant) = try startActiveStroke(on: session, writer: writer, commandID: "stroke-voice")
        try #require(gate.commitWrite())

        // Brain's voice_stop delivers history.check (with cmd_id) right before task.updated(stopped).
        let token = UUID()
        let notice = HistoryCheck.check(token, "Pip may have drawn part of a stroke on the canvas in com.apple.freeform.",
                                        command: "stroke-voice")
        session.receiveHistoryCheck(notice)
        writer.returned(grant, verified: false)

        await session.handleServerEvent(.taskUpdated(status: "stopped", summary: "Interrupted"))

        #expect(!session.isRunning && !gate.isActive)
        #expect(session.connection === socket)
        #expect(session.historyCheck == notice)
        #expect(session.canCheckHistory(token, on: socket))
        #expect(session.taskState == .ended(.mayHaveChanged))
        #expect(session.companion.state == .stopped)
        #expect(session.hudPresentation().accessibilityValue == "Stopped · Check window")
    }

    @Test func handoffWithPendingHistoryCheckMapsToUncertainAcrossExpandedAndCollapsedPip() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try ExecutionBroker(directory: directory)
        let (session, cleanup) = try makeSession(writer: writer)
        defer { session.emergencyStop(); cleanup() }

        let socket = BrainConnection()
        session.connection = socket
        session.isRunning = true
        session.taskStarted = true
        let token = UUID()
        let wire = #"{"type":"history.check","session":"s","data":{"token":"\#(token.uuidString)","app":"com.apple.freeform","kind":"canvas"}}"#
        let notice = try #require(HistoryCheck(wire: wire, session: "s"))
        session.receiveHistoryCheck(notice)

        await session.handleServerEvent(.taskUpdated(status: "handoff", summary: "Check the canvas."))

        #expect(!session.isRunning)
        #expect(session.historyCheck == notice && session.connection === socket)
        #expect(session.taskState == .ended(.mayHaveChanged))
        #expect(session.hudActivity() == .unverified)

        session.checkingHistory = token
        session.receiveHistoryCheck(.result(true, token: token))
        #expect(session.historyCheck == nil && session.connection == nil)
        #expect(session.taskState == .idle)
        #expect(session.hudActivity() == .idle)
    }

    @Test func collapsedPipMatchesExpandedOutcomeWithoutFalseSuccess() async throws {
        let (session, cleanup) = try makeSession()
        defer { session.emergencyStop(); cleanup() }

        // Completed status with only a sent (unverified) step must never show Finished on collapsed Pip.
        session.isRunning = true
        session.taskStarted = true
        session.taskView = TaskView(
            request: "Draw a square", app: "com.apple.freeform", started: Date(),
            steps: [TaskStepItem(id: 0, text: "Draw stroke", mark: .sent)],
            state: .working
        )
        await session.handleServerEvent(.taskUpdated(status: "completed", summary: "Sent stroke"))
        #expect(session.taskState == .ended(.sentNotChecked))
        #expect(session.hudActivity() == .unverified)

        // Partial stroke outcome must stay unverified on collapsed Pip, not collapse to Ready/idle.
        session.isRunning = true
        session.taskStarted = true
        session.taskView = TaskView(
            request: "Draw a curve", app: "com.apple.freeform", started: Date(),
            steps: [TaskStepItem(id: 0, text: "Draw stroke", mark: .checked)],
            state: .working
        )
        await session.handleServerEvent(.taskUpdated(status: "partial", summary: "Stopped partway"))
        #expect(session.taskState == .ended(.partly))
        #expect(session.hudActivity() == .unverified)

        // Dispatched status without proof must stay unverified on collapsed Pip.
        session.isRunning = true
        session.taskStarted = true
        session.taskView = TaskView(request: "Draw a circle", app: "com.apple.freeform", started: Date(), state: .working)
        await session.handleServerEvent(.taskUpdated(status: "dispatched", summary: "Sent"))
        #expect(session.taskState == .ended(.sentNotChecked))
        #expect(session.hudActivity() == .unverified)

        // Verified continuation must report Finished on both expanded and collapsed Pip.
        session.isRunning = true
        session.taskStarted = true
        session.taskView = TaskView(
            request: "Draw a line", app: "com.apple.freeform", started: Date(),
            steps: [TaskStepItem(id: 0, text: "Draw stroke", mark: .checked)],
            state: .working
        )
        await session.handleServerEvent(.taskUpdated(status: "verified", summary: "I saw the drawing along the sent path."))
        #expect(session.taskState == .ended(.checked("I saw the drawing along the sent path.")))
        #expect(session.hudActivity() == .finished)

        // Written reply without action steps stays a neutral reply, never Finished.
        session.isRunning = true
        session.taskStarted = true
        session.taskView = TaskView(request: "What color is the brush?", app: "com.apple.freeform",
                                    started: Date(), state: .working)
        await session.handleServerEvent(.taskUpdated(status: "preview", summary: "The brush is blue."))
        #expect(session.taskState == .ended(.reply("The brush is blue.")))
        #expect(session.hudActivity() == .idle)
    }

    @Test func statusUpdateProseDoesNotOverwriteStructuredGuidanceOrTerminalState() async throws {
        let (session, cleanup) = try makeSession()
        defer { session.emergencyStop(); cleanup() }

        // While Guiding, generic status prose updates statusLine without replacing .guiding.
        session.isRunning = true
        session.taskStarted = true
        session.companion.transition(to: .guiding, text: "Guiding")
        await session.handleServerEvent(.statusUpdate("Looking at controls…"))
        #expect(session.statusLine == "Looking at controls…")
        #expect(session.companion.state == .guiding)

        // While awaiting approval, generic prose must not replace .confirming.
        session.pendingApproval = "Review this step."
        session.companion.transition(to: .confirming, text: "Review this step.")
        await session.handleServerEvent(.statusUpdate("Waiting…"))
        #expect(session.companion.state == .confirming)
        session.pendingApproval = nil

        // Once stopped/ended, late status prose must not flip companion back to .thinking.
        session.isRunning = false
        session.taskStarted = false
        session.endTask(.uncertain, summary: "Check target", unresolved: true)
        session.companion.finishTask(status: "unverified", text: "Check target", listening: false)
        await session.handleServerEvent(.statusUpdate("Late status"))
        #expect(session.statusLine == "Late status")
        #expect(session.hudActivity() == .unverified)
        #expect(session.companion.state != .thinking)
    }

    @Test func strokeRevisionSurfacesInCommandPanelAndMenuBarViaTaskNotice() throws {
        let (session, cleanup) = try makeSession()
        defer { session.emergencyStop(); cleanup() }

        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let bounds = CGRect(x: 100, y: 100, width: 900, height: 650)
        let wave = [CGPoint(x: 220, y: 300), CGPoint(x: 500, y: 360), CGPoint(x: 780, y: 300)]
        let plan = ActiveStrokePlan(strokes: [wave], safeRect: bounds, commandID: "stroke-live")
        gate.strokePlan = plan
        session.authority = gate
        session.connection = BrainConnection(authority: gate)
        session.isRunning = true
        session.taskStarted = true
        session.taskView = TaskView(request: "Draw a wave", app: "com.apple.freeform",
                                    started: Date(), state: .working)

        let panel = PanelConnection(session: session, stopPending: false, mode: .act,
                                    openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
        let menuBefore = try renderedSize(
            of: ConnectedMenuBar(session: session, openPip: {}, openHistory: {}, openSettings: {})
        )

        _ = panel.perform(.correct("a bit left"))
        #expect(session.statusLine == "Moving the rest of the drawing left.")
        #expect(session.taskView.notice == "Moving the rest of the drawing left.")
        #expect(panel.state.task.notice == "Moving the rest of the drawing left.")

        let menuWithNotice = try renderedSize(
            of: ConnectedMenuBar(session: session, openPip: {}, openHistory: {}, openSettings: {})
        )
        #expect(menuWithNotice.width <= 341)
        #expect(menuWithNotice.height > menuBefore.height)

        _ = panel.perform(.correct("smaller"))
        #expect(session.taskView.notice == "Drawing the rest smaller.")
        _ = panel.perform(.correct("stop there"))
        #expect(session.taskView.notice == "Stopping the drawing here.")

        // Ending the task clears the transient running stroke notice.
        session.endTask(.stopped, summary: "Stopped", unresolved: false)
        #expect(session.taskView.notice == nil)
    }

    @Test func runningCorrectionBeforeConnectionStagesCleanDraftWithoutInsteadPrefixLoop() throws {
        let target = try #require(DesktopTarget(pid: 99_993, bundle: "com.apple.freeform", window: nil))
        let (session, cleanup) = try makeSession(foreground: { target })
        defer { session.emergencyStop(); cleanup() }
        try #require(session.preferences.update {
            $0.driveConsent = true
            $0.confirmations = true
            $0.localOnly = true
        })

        // Task is starting (.looking) with no connection established yet.
        session.isRunning = true
        session.taskView = TaskView(request: "Draw a line", app: target.bundle, started: Date(), state: .looking)

        let panel = PanelConnection(session: session, stopPending: false, mode: .act,
                                    openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
        _ = panel.perform(.correct("make it shorter"))

        // The staged draft must NOT be overwritten back to "Instead, make it shorter",
        // otherwise explicitly submitting it fails with "No paused task in this conversation."
        #expect(!session.isRunning)
        #expect(session.pausedTask == nil)
        #expect(session.draft.text == "make it shorter")
        #expect(!session.draft.notice.isEmpty)

        // Explicit next submit runs cleanly instead of failing as an orphaned correction.
        _ = panel.perform(.submit(session.draft.text))
        #expect(session.isRunning)
        #expect(session.statusLine != "No paused task in this conversation.")
    }

    @Test func unresolvedAcknowledgementProtectsUnrelatedTypedDraftAndClearsInvalidatedData() throws {
        let (session, cleanup) = try makeSession()
        defer { session.emergencyStop(); cleanup() }

        // 1. An unrelated new typed draft is preserved on acknowledgement and never auto-dispatched.
        session.endTask(.stopped, summary: "Stopped", unresolved: true)
        session.companion.transition(to: .stopped, text: "Stopped")
        session.draft.editorText.wrappedValue = "Draw a blue triangle"
        try #require(session.draft.isTypedSubmission("Draw a blue triangle"))

        session.settleDraftAfterUnresolvedAcknowledgement(hasBlockingReceipts: false)
        #expect(!session.isRunning)
        #expect(session.draft.text == "Draw a blue triangle")
        #expect(session.draft.isTypedSubmission("Draw a blue triangle"))
        #expect(session.taskState == .idle)
        #expect(session.hudActivity() == .idle)
        #expect(session.statusLine == "Thanks. Review your request and send it when ready.")

        // 2. Voice-derived, Resume replay, and sensitive drafts ARE cleared on acknowledgement.
        session.endTask(.stopped, summary: "Stopped", unresolved: true)
        session.draft.load("Resume", voiceDerived: false)
        session.settleDraftAfterUnresolvedAcknowledgement(hasBlockingReceipts: false)
        #expect(!session.isRunning && session.draft.text.isEmpty)
        #expect(session.statusLine == "Thanks. You can type a new task.")

        session.endTask(.stopped, summary: "Stopped", unresolved: true)
        session.draft.load("click this", voiceDerived: true)
        session.draft.pendingTranscript = "stale voice"
        session.settleDraftAfterUnresolvedAcknowledgement(hasBlockingReceipts: false)
        #expect(!session.isRunning && session.draft.text.isEmpty && session.draft.pendingTranscript == nil)

        // 3. If another blocking receipt still remains, uncertainty stays active.
        session.endTask(.stopped, summary: "Stopped", unresolved: true)
        session.draft.editorText.wrappedValue = "Keep my typed draft"
        session.settleDraftAfterUnresolvedAcknowledgement(hasBlockingReceipts: true)
        #expect(!session.isRunning && session.draft.text == "Keep my typed draft")
        #expect(session.taskState == .ended(.mayHaveChanged))
        #expect(session.statusLine == "Changes are still blocked. Start a new review.")
    }

    @Test func parkedUncertainStrokeKeepsUnverifiedActivityAndAcceptsExplicitNewRequest() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try ExecutionBroker(directory: directory)
        let target = try #require(DesktopTarget(pid: 99_991, bundle: "com.apple.freeform", window: nil))
        let (session, cleanup) = try makeSession(writer: writer, foreground: { target })
        defer { session.emergencyStop(); cleanup() }
        try #require(session.preferences.update {
            $0.driveConsent = true
            $0.confirmations = true
            $0.localOnly = true
        })

        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let socket = BrainConnection(authority: gate)
        session.authority = gate
        session.connection = socket
        session.isRunning = true
        session.taskStarted = true
        session.requestedVoice = VoiceRoute(selection: UUID(), recording: UUID(), language: "en", modelID: WhisperModel.base.id)
        session.micEnabled = true
        session.isLiveStreaming = true
        try #require(gate.commitWrite())

        // Voice pause drains and parks on an uncertain stroke with no checkpoint.
        session.beginLiveCorrection(on: socket)
        session.completeLiveCorrectionPause(resumeID: nil, uncertain: true)

        #expect(session.correctionPhase == .parked)
        #expect(session.pausedTask == nil)
        #expect(session.taskState == .ended(.mayHaveChanged))
        #expect(session.hudActivity() == .unverified)
        #expect(session.hudPresentation().accessibilityValue == "Unverified · Mic on")

        // Resume must still be refused (no silent resume/replay).
        _ = session.sendCommand("Resume", mode: .drive)
        #expect(!session.isRunning && session.correctionPhase == .parked && !gate.commitWrite())
        #expect(session.statusLine == "No safe checkpoint. Check the window and start a new request.")

        // An explicit new typed request exits parked state cleanly instead of silently failing.
        session.draft.editorText.wrappedValue = "Draw a fresh circle"
        #expect(session.submitDraft())
        #expect(session.correctionPhase == .idle)
        #expect(session.isRunning)
    }

    @Test func agedPausedCheckpointConfirmsFromParkedVoiceStateOnSingleContinue() throws {
        let target = try #require(DesktopTarget(pid: 99_992, bundle: "com.apple.freeform", window: nil))
        let (session, cleanup) = try makeSession(foreground: { target })
        defer { session.emergencyStop(); cleanup() }
        try #require(session.preferences.update {
            $0.driveConsent = true
            $0.confirmations = true
            $0.localOnly = true
        })

        let resumeID = UUID()
        let steps = try JSONDecoder().decode([TaskStep].self, from: Data(
            #"[{"request":"Finish outline","condition":"","state":"pending","done":false}]"#.utf8))
        session.taskSteps = steps
        session.progressConversation = session.conversations.selectedID
        session.progressPrivate = session.conversations.isPrivate
        session.drivePause.hold(resumeID, now: .now - .seconds(301))
        let allowed = session.drivePause.allowsResume(confirmed: false)
        try #require(!allowed)
        try #require(session.drivePause.reviewing)
        session.correctionPhase = .parked
        session.isLiveStreaming = true
        session.micEnabled = true
        session.connection = BrainConnection()

        let panel = PanelConnection(session: session, stopPending: false, mode: .act,
                                    openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
        _ = panel.perform(.continueTask)

        #expect(session.correctionPhase == .idle)
        #expect(session.isRunning)
    }
}
