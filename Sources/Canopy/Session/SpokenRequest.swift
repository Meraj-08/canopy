import CanopyBrainClient
import CanopySpeech
import Foundation

extension SpokenPoint.Identity: VoicePointerWitness {
    package func matches(_ other: any VoicePointerWitness) -> Bool {
        self == other as? Self
    }
}

struct SpokenRequest {
    enum Route { case gesture, paragraphSource }
    let route: Route
    let points: [SpokenPoint]?

    init?(text: String, hint: VoiceHint?) {
        let words = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?।"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let source = "(?:that|this(?: one)?|यह|इसे|इसको|yeh|ise|isko)"
        let here = "(?:here|यहाँ|यहां|yahan|yaha)"
        let finish = "(?:करो|कर दो|karo|kar do)"
        let click = "(?:(?:click|press|क्लिक) \(source)|\(source) (?:पर |pe |par )?(?:(?:click|press|क्लिक)(?: \(finish))?|दबाओ|dabao))"
        let move = "(?:(?:move|drag) \(source) \(here)|\(source) \(here) (?:(?:move|drag|मूव|ड्रैग) \(finish)|रखो|रख दो|rakho|rakh do))"
        func matches(_ pattern: String) -> Bool {
            words.range(of: "^(?:please )?\(pattern)$", options: .regularExpression) != nil
        }
        let paragraph = ParagraphIntent(text)
        if paragraph == .selected {
            route = .paragraphSource
            points = []
            return
        }
        if paragraph == .new {
            route = .paragraphSource
        } else if matches(click) || matches(move) {
            route = .gesture
        } else {
            return nil
        }
        guard let hint, let samples = hint.points, samples.count == (matches(move) ? 2 : 1),
              hint.expires > .now else { points = nil; return }
        points = samples.map {
            SpokenPoint(point: $0.point, pid: $0.pid, window: $0.window, display: $0.display,
                        identity: $0.witness as? SpokenPoint.Identity, expires: hint.expires)
        }
    }
}

extension GoalDraft {
    var spokenRequest: SpokenRequest? {
        guard reviewingVoice, pendingTranscript == nil else { return nil }
        return SpokenRequest(text: text, hint: voiceHint)
    }
}

extension LiveSessionController {
    static let pointAgain = "I couldn’t verify what you meant. Point again and repeat the request."
}

extension LiveSessionController {
    func sendSpokenRequest(_ text: String, on conn: BrainConnection,
                           target: DesktopTarget?, turn: UInt64) async throws {
        guard let points = pendingSpokenPoints, let executor, let target, let detector = takeoverDetector,
              let owner = currentTurn, let grant, let first = points.first,
              points.count == 1 ? executor.generalActions : target.bundle == "com.apple.finder"
        else { throw CancellationError() }
        pendingSpokenPoints = nil
        let current: @MainActor @Sendable () -> Bool = { [self] in
            connection === conn && self.executor === executor && currentTurn === owner &&
                self.grant == grant && authority?.activeRevision == turn && isRunning && !taskStarted &&
                activeMode == .drive && !external && screenCaptureEnabled && !micEnabled &&
                detector.isMonitoring && detector.isArmed && preferences.effective.confirmations &&
                preferences.effective.driveConsent && first.expires > .now && foreground() == target
        }
        guard current() else { throw CancellationError() }
        var confirmed: [Int: SpokenCandidate] = [:]
        for (index, point) in points.enumerated() {
            if let choice = executor.clarification(for: point) {
                pendingApproval = "Check the outlined item."
                let accepted = await reviewPanel.clarifyPoint(choice, pointer: {
                    self.approvalPointer(detector, window: $0)
                }, current: current)
                guard currentTurn === owner else { throw CancellationError() }
                pendingApproval = nil
                guard accepted, choice.canConfirm, current() else { throw CancellationError() }
                confirmed[index] = choice
            }
        }
        if !confirmed.isEmpty {
            try await observeTarget(on: conn, target: target)
            guard current() else { throw CancellationError() }
        }
        let binding = try executor.bindSpoken(points, grantID: grant.id, confirmed: confirmed)
        guard current() else { throw CancellationError() }
        try await conn.sendPointedRequest(text, binding: binding)
    }
}
