import CanopyBrainClient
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
    private(set) var deadline: ContinuousClock.Instant?
    @Published private(set) var secondsLeft: Double
    @Published private(set) var gate = ApprovalReadGate()
    @Published private(set) var answer: ApprovalAnswer?
    private var ownerDeadline: ContinuousClock.Instant?
    private let now: () -> ContinuousClock.Instant
    private let reply: (ApprovalAnswer) -> Void
    private var clock: Task<Void, Never>?
    private var finished = false

    /// The native owner classifies the original operation before any lossy
    /// conversion to a presentation card. Unknown facts require handoff.
    struct Classification: Equatable {
        enum Kind: Equatable { case type, replace(before: Data?), unknown }
        enum Privacy { case nonprivate, sensitive, unknown }
        var kind: Kind
        var privacy: Privacy
        var count: Int?

        func permitsReview(of card: ApprovalCard, contents: Data) -> Bool {
            guard privacy == .nonprivate, count == 1, !card.mayHaveWorked,
                  card.press == nil, card.address == nil else { return false }
            switch (kind, card.situation) {
            case (.type, .type(let text, isPrivate: false)):
                return contents == Data(text.utf8)
            case (.replace(.some(let original)), .replace(.some(let before), let text)):
                return original == Data(before.utf8) && contents == Data(text.utf8)
            default:
                return false
            }
        }
    }

    /// The owner supplies a fresh question ID and canonical action bytes
    /// including the original value, without permits or credentials. The
    /// object identifies the selection inside the window, even across renames.
    struct Context: Equatable {
        let question: UUID
        let task: UUID
        let session: String
        let command: String
        let permit: String
        let turn: UUID
        let generation: UInt64
        let authority: UUID
        let revision: UInt64
        let action: Data
        let classification: Classification?
        let card: ApprovalCard
        let target: InputTargetIdentity
        let object: UUID
        let contents: Data
        let scope: CaptureGrantBinding

        var isBound: Bool {
            !session.isEmpty && !command.isEmpty && !permit.isEmpty &&
                !action.isEmpty && !contents.isEmpty && target.hasStrictIdentity &&
                target.windowBounds.width.isFinite && target.windowBounds.height.isFinite &&
                scope.windowID == target.windowID &&
                scope.captureGeneration == target.captureGeneration && scope.displayID == target.displayID &&
                scope.isActionable
        }
    }

    /// Keep one instance on the original command. Record the first accepted
    /// decision before normalization and pass it to review only after cleanup.
    /// A normal refusal, even a notSent refusal, cannot stand in for deferral.
    @MainActor
    final class Settlement {
        enum Outcome { case deferred(DesktopResult), declined, unavailable }
        private var owner: Context?
        private var accepted: Outcome?

        init(owner: Context) { self.owner = owner }

        @discardableResult
        func accept(_ outcome: Outcome) -> Bool {
            guard owner != nil, accepted == nil else { return false }
            accepted = outcome
            return true
        }

        fileprivate func consume(for question: Context) -> Bool {
            defer { owner = nil; accepted = nil }
            guard owner == question, case .deferred(let receipt) = accepted else { return false }
            return receipt.isCleanUnsentResult
        }
    }

    enum Review { case timed, untimed, handoff }
    private let review: Review?
    private var stillCurrent: (() -> Bool)?
    private var requestFresh: ((UUID) -> Void)?
    private var validating = false
    private var pending: UUID?
    private var requestedAt: Double = 0
    private var matches: ((Context) -> Bool)?
    private var wallTime: () -> Double = { Date().timeIntervalSince1970 }
    private var paused: Duration?
    private(set) var responseID: UUID?
    @Published private(set) var isWaiting = false

    // An unsigned, scoped edit stays inside the original review clock. Rotate
    // the click identity on both transitions so an old Yes cannot cross Wait.
    @Published private(set) var editPhase: UUID?
    private var editCurrent: (() -> Bool)?

    func toggleEditWait(for phase: UUID) {
        guard editPhase == phase, tick() != nil, editPhase == phase else { return }
        editPhase = UUID()
        isWaiting.toggle()
    }

    var requiresHandoff: Bool { review == .handoff }

    /// - Parameter deadline: may be sooner than the card's own limit, never later.
    init(_ card: ApprovalCard, deadline: ContinuousClock.Instant? = nil,
         editCurrent: (() -> Bool)? = nil,
         now: @escaping () -> ContinuousClock.Instant = { .now }, reply: @escaping (ApprovalAnswer) -> Void) {
        review = nil
        self.card = card
        ownerDeadline = deadline
        self.editCurrent = editCurrent
        if case .draftCorrection = card.situation {
            editPhase = nil // Read-only. No Wait or Continue phase.
        } else {
            editPhase = editCurrent == nil ? nil : UUID()
        }
        self.now = now
        self.reply = reply
        secondsLeft = Self.seconds(card.limit)
    }

    /// Contextual review holds no live dispatch permission, even before Wait.
    /// The owner must retire the original command first. A positive decision
    /// can only accompany a separately checked, freshly permitted exact action.
    init?(reviewing context: Context, mode: Review,
          settlement: Settlement, current: @escaping () -> Context?,
          requestFresh: ((Context, UUID) -> Void)?,
          wallTime: @escaping () -> Double = { Date().timeIntervalSince1970 },
          now: @escaping () -> ContinuousClock.Instant = { .now },
          decision: @escaping (Context, ApprovalAnswer) -> Void) {
        guard settlement.consume(for: context), context.isBound, current() == context,
              !Task.isCancelled else { return nil }
        self.wallTime = wallTime
        if let requestFresh { self.requestFresh = { requestFresh(context, $0) } }
        matches = { $0 == context }
        card = context.card
        self.now = now
        reply = { decision(context, $0) }
        stillCurrent = { current() == context }
        review = context.classification?.permitsReview(of: card, contents: context.contents) == true
            ? mode : .handoff
        secondsLeft = review == .timed ? 10 : 0
    }

    /// The panel calls start only after ordering the question on screen.
    func becameVisible() {
        guard !finished else { return }
        guard let review else {
            // Fitting the view and installing takeover monitoring spend no
            // reading time. An independent owner expiry still wins.
            guard deadline == nil else { return }
            let limit = now() + card.limit
            deadline = min(ownerDeadline ?? limit, limit)
            tick()
            return
        }
        guard pending == nil, responseID == nil else { return }
        if review == .timed { deadline = now() + .seconds(10) }
        responseID = UUID()
        tick()
    }

    /// For a trusted final only. Snapshot responseID at input onset. Old
    /// callbacks cannot unpause, answer a replacement, or approve on Continue.
    func respond(_ input: String, for id: UUID) {
        guard responseID == id, tick() != nil, responseID == id else { return }
        // Consume even an ambiguous or unread final. A duplicate cannot become
        // valid later just because the user scrolled or another phase began.
        responseID = UUID()
        switch input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "stop", "cancel": withdraw()
        case "no": finish(.declined)
        case "wait":
            guard !isWaiting, !requiresHandoff else { return }
            if let deadline {
                let remaining = deadline - now()
                guard remaining > .zero else { return finish(.expired) }
                paused = remaining
                self.deadline = nil
                secondsLeft = Self.seconds(remaining)
            }
            isWaiting = true
        case "continue":
            guard isWaiting else { return }
            // tick revalidated the original binding, even while paused.
            if let paused { deadline = now() + paused }
            paused = nil
            isWaiting = false
        case "yes":
            guard !requiresHandoff, !isWaiting, !mustScroll else { return }
            if let deadline, now() >= deadline { return finish(.expired) }
            guard let requestFresh else { return withdraw() }
            let request = UUID()
            requestedAt = wallTime()
            pending = request
            responseID = nil
            self.requestFresh = nil
            requestFresh(request)
        default: break
        }
    }

    /// Final veto after pacing. The owner must independently validate the
    /// signed action and broker grant. This question never issues either.
    func complete(_ request: UUID, action: Context, permit: DispatchPermitToken?,
                  validate: (Context, DispatchPermitToken) -> Bool) {
        // Claim before current(), clock or grant callbacks can reenter.
        guard pending == request, !validating else { return }
        validating = true
        defer { validating = false }
        guard tick() != nil, pending == request else { return }
        let time = wallTime()
        guard matches?(action) == true, !mustScroll, let permit,
              permit.sessionID == action.session, !permit.cmdID.isEmpty, permit.cmdID != action.command,
              !permit.permitID.isEmpty, permit.permitID != action.permit,
              permit.targetApp == action.target.bundleID, permit.windowID == action.target.windowID,
              permit.captureGeneration == action.scope.captureGeneration,
              permit.displayID == action.scope.displayID, permit.displayScale == action.scope.displayScale,
              permit.issuedAt.isFinite, permit.expiresAt.isFinite,
              requestedAt <= permit.issuedAt, permit.issuedAt <= time, time < permit.expiresAt else { return withdraw() }
        guard validate(action, permit), pending == request, tick() != nil,
              pending == request, !mustScroll, (permit.issuedAt..<permit.expiresAt).contains(wallTime())
        else { return withdraw() }
        finish(.allowed)
    }

    var mustScroll: Bool { !card.details.isEmpty && !gate.reachedEnd }
    var canSayYes: Bool {
        guard review == nil, let deadline else { return false }
        return answer == nil && !isWaiting && !mustScroll && now() < deadline
    }

    func start() {
        becameVisible()
        guard clock == nil, answer == nil else { return }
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
        if review == nil, deadline == nil {
            if let ownerDeadline, now() >= ownerDeadline { finish(.expired) }
            return nil
        }
        if let editCurrent {
            if let deadline, now() >= deadline { finish(.expired); return nil }
            guard !Task.isCancelled, editCurrent(), !finished else {
                withdraw()
                return nil
            }
        }
        if let stillCurrent {
            guard responseID != nil || pending != nil else { return nil }
            guard stillCurrent(), !Task.isCancelled, !finished else {
                withdraw()
                return nil
            }
        }
        let time = now()
        guard let deadline else { return time + .seconds(1) }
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
    func sayYes(_ press: Press = .other, phase: UUID? = nil) {
        guard phase == editPhase, tick() != nil, phase == editPhase, canSayYes,
              press == .realClick || card.yesAnswer != .allowed else { return }
        finish(card.yesAnswer)
    }

    func sayNo() {
        guard tick() != nil else { return }
        finish(.declined)
    }

    /// An owner-specific cleanup callback cannot dismiss a replacement.
    func withdraw(ifOwnedBy owner: Context) {
        if matches?(owner) == true { withdraw() }
    }

    func withdraw() {
        guard answer == nil else { return }
        finish(.withdrawn)
    }

    private func finish(_ value: ApprovalAnswer) {
        guard !finished else { return }
        finished = true
        editCurrent = nil
        editPhase = nil
        responseID = nil
        paused = nil
        isWaiting = false
        pending = nil
        matches = nil
        requestFresh = nil
        stillCurrent = nil
        answer = value
        clock?.cancel()
        clock = nil
        reply(value)
    }

    private static func seconds(_ duration: Duration) -> Double {
        max(0, duration / .seconds(1))
    }
}
