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
        // and present one unverified meaning across expanded and collapsed Pip.
        session.emergencyStop(
            reason: takeover ? "Pip stopped because you took over." : "Stopped",
            takeover: takeover
        )
        writer.returned(grant, verified: false)

        #expect(!session.isRunning && !gate.isActive && !gate.commitWrite())
        #expect(session.pausedTask == nil)
        #expect(session.connection === socket && session.stoppedWrite != nil)
        #expect(session.taskState == .ended(.mayHaveChanged))
        #expect(session.hudActivity() == .unverified)

        let panelBeforeNotice = try renderedSize(
            of: ConnectedCommandPanel(session: session, openPip: {}, openHistory: {},
                                      openSettings: {}, hidePip: {}, closePanel: {})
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
                                      openSettings: {}, hidePip: {}, closePanel: {})
        )
        #expect(panelWithNotice.width <= Theme.Size.panelWidth + 1)
        #expect(panelWithNotice.height > panelBeforeNotice.height + 40)

        let menuWithNotice = try renderedSize(
            of: ConnectedMenuBar(session: session, openPip: {}, openHistory: {}, openSettings: {})
        )
        #expect(menuWithNotice.width <= 341)
        #expect(menuWithNotice.height > menuBeforeNotice.height + 40)

        // A rejected release keeps the uncertain state and native write fence intact.
        session.checkingHistory = token
        session.receiveHistoryCheck(.result(false, token: token))
        #expect(session.historyCheck == notice && session.connection === socket)
        #expect(session.taskState == .ended(.mayHaveChanged))
        #expect(session.hudActivity() == .unverified)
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
                                      openSettings: {}, hidePip: {}, closePanel: {})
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
        #expect(session.hudActivity() == .unverified)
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
