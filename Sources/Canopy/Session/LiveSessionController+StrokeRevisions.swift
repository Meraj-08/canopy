import CanopyBrainClient
import CanopySpeech
import Foundation

/// In-flight drawing changes. While Canopy is drawing, a narrow set of spoken or typed
/// phrases ("a bit left", "smaller", "stop there") edits the undrawn remainder of the active
/// stroke plan instead of pausing the task. Anything else keeps the pause-and-review path.
extension LiveSessionController {
    static let unsupportedStrokeLengthClarification =
        "Can’t shorten a line while drawing. Use “stop there”, “smaller”, “larger”, or a direction like “a bit left”, or Stop to redraw."

    private var activeDrawing: ActiveStrokePlan? {
        guard activeMode == .drive, taskStarted, isRunning, admitsLiveCorrections,
              correctionPhase == .idle, pausedTask == nil, let authority, authority.isActive,
              let plan = authority.strokePlan, !plan.isFinished else { return nil }
        return plan
    }

    var admitsInFlightStrokeRevision: Bool { activeDrawing != nil }

    /// Strict matcher for unambiguous line-shortening phrases during an active drawing.
    /// Never matches quoted text, negated phrases, Stop commands, existing stroke edits,
    /// or non-drawing writing requests (e.g. email/paragraph/text).
    static func isUnsupportedStrokeLengthRequest(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.utf8.count <= CommandIntentParser.maxUTF8Length,
              !raw.contains("\n"), !raw.contains("\r") else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let quotes = CharacterSet(charactersIn: "\"'“”‘’«»")
        if let first = trimmed.unicodeScalars.first, let last = trimmed.unicodeScalars.last,
           quotes.contains(first) || quotes.contains(last) {
            return false
        }
        if trimmed.contains("\"") || trimmed.contains("“") || trimmed.contains("”") { return false }
        if SpokenInterrupt.matches(trimmed) || CommandIntentParser.isBareStop(trimmed) { return false }
        if StrokeRevisionParser.parse(trimmed) != nil { return false }

        var text = trimmed
            .precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .,!?:;।॥"))

        let lead = #"^(?:actually|instead|now|please|oh)[,:]?\s+"#
        while let range = text.range(of: lead, options: .regularExpression), !range.isEmpty {
            text.removeSubrange(range)
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
        let negation = #"(?:^|\s)(?:don't|dont|do not|not|never|no)(?:\s|$)"#
        guard !text.isEmpty, text.range(of: negation, options: .regularExpression) == nil else { return false }

        let object = #"(?:it|that|this|the rest|the drawing|the line|the stroke|the curve|the path)"#
        let amount = #"(?:a (?:little|bit|touch)(?: more)?|slightly|a lot|much|way|even)"#
        let pattern = #"^(?:(?:make|draw|keep)\s+\#(object)\s+)?(?:\#(amount)\s+)?shorter(?:\s+\#(amount))?(?:\s+please)?$"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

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
        } else if Self.isUnsupportedStrokeLengthRequest(addressed) {
            localVoicePause.consumeStrokeSpeech(through: packets?.upperBound)
            clarifyUnsupportedStrokeLength(preserveDraftNotice: false)
        } else if handleLiveCorrection(final, mode: activeMode, spoken: true) == .unrecognized {
            _ = handleLiveCorrection("pause", mode: activeMode, spoken: true)
        }
    }

    func handleTypedStrokeRevision(_ text: String, mode: BrainExecutionMode) -> LiveCorrectionHandling? {
        guard mode == activeMode, let plan = activeDrawing else { return nil }
        if let edit = StrokeRevisionParser.parse(text) {
            reportStrokeRevision(edit, plan.apply(edit))
            return .handled
        }
        if Self.isUnsupportedStrokeLengthRequest(text) {
            clarifyUnsupportedStrokeLength(preserveDraftNotice: true)
            return .reviewDraft
        }
        return nil
    }

    private func clarifyUnsupportedStrokeLength(preserveDraftNotice: Bool) {
        let message = Self.unsupportedStrokeLengthClarification
        statusLine = message
        taskView.notice = message
        if preserveDraftNotice {
            draft.notice = message
        }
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
        if draft.notice == Self.unsupportedStrokeLengthClarification {
            draft.notice = ""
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
