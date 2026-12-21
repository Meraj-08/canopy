import CanopyBrainClient
import Foundation

/// A hidden offer has no draft text until the user chooses to review it.
struct VoiceDraftReview {
    enum Stage: Equatable { case idle, available, editing }

    private(set) var stage: Stage = .idle
    private var command: VoiceDraftCommand?
    private var expires: ContinuousClock.Instant?

    mutating func offer(_ command: VoiceDraftCommand, now: ContinuousClock.Instant) {
        guard stage != .editing else { return }
        self.command = command
        self.expires = now.advanced(by: .seconds(20))
        stage = .available
    }

    mutating func reveal(now: ContinuousClock.Instant) -> String? {
        guard stage == .available, isCurrent(now: now), let command else { return nil }
        self.command = nil
        stage = .editing
        return command.text
    }

    func isCurrent(now: ContinuousClock.Instant) -> Bool {
        expires.map { now < $0 } ?? false
    }
}

struct VoiceDraftBinding: Equatable {
    let recording: UUID
    let captureGeneration: Int
    let screenGeneration: Int
    let target: DesktopTarget

    func matches(recording: UUID?, generation: Int, screenGeneration: Int, target: DesktopTarget?) -> Bool {
        self.recording == recording && self.captureGeneration == generation &&
            self.screenGeneration == screenGeneration && self.target == target
    }
}
