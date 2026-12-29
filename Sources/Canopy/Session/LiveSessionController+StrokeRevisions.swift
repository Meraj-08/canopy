import CanopyBrainClient
import CanopySpeech
import Foundation

/// In-flight drawing changes. While Canopy is drawing, a narrow set of spoken or typed
/// phrases ("a bit left", "smaller", "stop there") edits the undrawn remainder of the active
/// stroke plan instead of pausing the task. Anything else keeps the pause-and-review path.
extension LiveSessionController {
    private var activeDrawing: ActiveStrokePlan? {
        guard activeMode == .drive, taskStarted, isRunning, admitsLiveCorrections,
              correctionPhase == .idle, pausedTask == nil, let authority, authority.isActive,
              let plan = authority.strokePlan, !plan.isFinished else { return nil }
        return plan
    }

    var admitsInFlightStrokeRevision: Bool { activeDrawing != nil }

    /// Called by the socket reader while the ordered event consumer awaits native execution.
    /// A final requires the same command, speech onset and unchanged drawing revision.
    func receiveStrokeTranscript(command: String, sequence: UInt32, final: String?,
                                 packets: ClosedRange<UInt32>? = nil) {
        guard isLiveStreaming else { return }
        guard let plan = activeDrawing else {
            // The reader records the unwritten command before the ordered consumer
            // marks a native action pending. Honor speech during that gap and approval.
            if final == nil, authority?.awaitingFirstWrite(of: command) == true {
                _ = handleLiveCorrection("pause", mode: activeMode, spoken: true)
            }
            return
        }
        guard plan.commandID == command else { return }
        guard let final else { return plan.beginSpeech(sequence) }
        guard let addressed = SpokenInterrupt.addressedText(final) else { return }
        if SpokenInterrupt.matches(final) {
            emergencyStop(reason: "Stopped", stopTiming: .init(inputMs: nil))
            return
        }
        guard plan.consumeSpeech(sequence) else { return }
        if let edit = StrokeRevisionParser.parse(addressed) {
            localVoicePause.consumeStrokeSpeech(through: packets?.upperBound)
            reportStrokeRevision(edit, plan.apply(edit))
        } else if handleLiveCorrection(final, mode: activeMode, spoken: true) == .unrecognized {
            _ = handleLiveCorrection("pause", mode: activeMode, spoken: true)
        }
    }

    func handleTypedStrokeRevision(_ text: String, mode: BrainExecutionMode) -> LiveCorrectionHandling? {
        guard mode == activeMode, let plan = activeDrawing,
              let edit = StrokeRevisionParser.parse(text) else { return nil }
        reportStrokeRevision(edit, plan.apply(edit))
        return .handled
    }

    private func reportStrokeRevision(_ edit: StrokeEdit, _ result: StrokeRevisionResult) {
        let message: String = switch result {
        case .applied:
            Self.strokeRevisionStatus(edit)
        case .rejected(let reason):
            switch reason {
            case .outOfBounds: "That change exceeds the drawing bounds. Drawing continues unchanged."
            case .finished, .nothingLeft: "The drawing is already finished."
            case .limitReached: "Too many changes for one drawing. Say Stop and start a new request."
            }
        }
        statusLine = message
        taskView.notice = message
    }

    static func strokeRevisionStatus(_ edit: StrokeEdit) -> String {
        switch edit {
        case .shift(let direction, _): "Moving the rest of the drawing \(direction.rawValue)."
        case .scale(let grow, _): grow ? "Drawing the rest larger." : "Drawing the rest smaller."
        case .stopHere: "Stopping the drawing here."
        case .skipRest: "Finishing this stroke, then stopping."
        }
    }
}
