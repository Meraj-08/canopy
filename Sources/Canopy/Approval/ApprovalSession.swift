import SwiftUI

enum ApprovalAnswer: Equatable, Sendable {
    /// This one step, once.
    case allowed
    /// The user says they signed in. No step is allowed by this.
    case signedIn
    /// The user looked at the app after an interrupted task. No step is allowed by this.
    case checked
    case declined
    /// Nobody answered in time. Means no.
    case expired
    /// Canopy took the question back, for example after Stop. Means no.
    case withdrawn
}

/// Remembers whether the end of the scrolling part has been on screen.
/// Closed until a real measurement says so.
struct ApprovalReadGate: Equatable {
    private(set) var length: CGFloat = 0
    private(set) var reachedEnd = false

    /// - Parameters:
    ///   - length: height of everything there is to read.
    ///   - seenTo: how far down the visible part reaches.
    ///   - visible: height of the visible part.
    mutating func update(length: CGFloat, seenTo: CGFloat, visible: CGFloat) {
        guard length.isFinite, seenTo.isFinite, length > 0, visible > 1 else { return }
        // More text appeared, so the end moved.
        if length > self.length + 1 { reachedEnd = false }
        self.length = length
        if seenTo >= length - 1 { reachedEnd = true }
    }
}

/// One question and its one answer. The rules are here and not only in the
/// buttons, so no way of pressing them gets around the clock or the text.
@MainActor
final class ApprovalSession: ObservableObject {
    let card: ApprovalCard
    let deadline: ContinuousClock.Instant
    @Published private(set) var secondsLeft: Double
    @Published private(set) var gate = ApprovalReadGate()
    @Published private(set) var answer: ApprovalAnswer?
    private let now: () -> ContinuousClock.Instant
    private let reply: (ApprovalAnswer) -> Void
    private var clock: Task<Void, Never>?

    /// - Parameter deadline: may be sooner than the card's own limit, never later.
    init(_ card: ApprovalCard, deadline: ContinuousClock.Instant? = nil,
         now: @escaping () -> ContinuousClock.Instant = { .now }, reply: @escaping (ApprovalAnswer) -> Void) {
        let latest = now() + card.limit
        self.card = card
        self.deadline = min(deadline ?? latest, latest)
        self.now = now
        self.reply = reply
        secondsLeft = Self.seconds(self.deadline - now())
    }

    var mustScroll: Bool { !card.details.isEmpty && !gate.reachedEnd }
    var canSayYes: Bool { answer == nil && !mustScroll && now() < deadline }

    func start() {
        guard clock == nil else { return }
        clock = Task { [weak self] in
            while !Task.isCancelled, let next = self?.tick() {
                try? await Task.sleep(until: next, clock: .continuous)
            }
        }
    }

    /// Returns when to look again, or nil once there is an answer.
    @discardableResult
    func tick() -> ContinuousClock.Instant? {
        guard answer == nil else { return nil }
        let time = now()
        secondsLeft = Self.seconds(deadline - time)
        guard time < deadline else {
            finish(.expired)
            return nil
        }
        return min(deadline, time + .seconds(1))
    }

    func read(length: CGFloat, seenTo: CGFloat, visible: CGFloat) {
        var next = gate
        next.update(length: length, seenTo: seenTo, visible: visible)
        if next != gate { gate = next }
    }

    enum Press { case realClick, other }

    /// Only a real click allows a step. The cards that allow nothing also take
    /// a press from VoiceOver or another assistive tool.
    func sayYes(_ press: Press = .other) {
        guard tick() != nil, canSayYes, press == .realClick || card.yesAnswer != .allowed else { return }
        finish(card.yesAnswer)
    }

    func sayNo() {
        guard tick() != nil else { return }
        finish(.declined)
    }

    func withdraw() {
        guard answer == nil else { return }
        finish(.withdrawn)
    }

    private func finish(_ value: ApprovalAnswer) {
        guard answer == nil else { return }
        answer = value
        clock?.cancel()
        clock = nil
        reply(value)
    }

    private static func seconds(_ duration: Duration) -> Double {
        max(0, duration / .seconds(1))
    }
}
