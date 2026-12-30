import CanopyBrainClient
import Foundation

/// One local request. The entry handle is pinned at admission, never looked up by
/// selection, and never used as authority to run or resume a command.
@MainActor
final class ConversationTurn {
    let entryID: UUID
    private let store: ConversationStore
    private(set) var canCompareDraft: Bool
    func invalidateDraftComparison() {
        canCompareDraft = false
        draftComparison = nil
    }
    var draftComparison: PendingDraftCorrection?
    private let liveVoice: Bool
    private let transientReply: Bool
    private var appNotesName: String?
    private(set) var lastResultID: String?
    private var pendingAction: (id: String, kind: String)?
    private var writtenReply: String?
    private var finished = false
    private var uncertainCommands = Set<String>()
    private(set) var hasVerifiedAction = false
    // Local terminal evidence only. Never copied to conversation history or a subsequent request.
    private(set) var confirmedDraftDecline = false
    func confirmDraftDecline() {
        guard !finished, !uncertain else { return }
        confirmedDraftDecline = true
    }

    var previewObservationRetired = false
    private(set) var observationVerifiedAt: Date?
    private(set) var appNotesUse: AnswerProvenance.AppNotesUse?
    var uncertain: Bool { !uncertainCommands.isEmpty }
    var usedAppNotes: Bool { appNotesName != nil }

    init?(store: ConversationStore, requestID: UUID, goal: String, target: String?,
          mode: BrainExecutionMode, liveVoice: Bool = false, transientReply: Bool = false, typed: Bool = false) {
        guard let id = store.begin(goal: liveVoice ? "Live voice request" : goal, target: target,
                                   mode: mode.rawValue, requestID: requestID,
                                   excludeFromMemory: !typed || liveVoice || transientReply) else { return nil }
        self.store = store
        self.entryID = id
        canCompareDraft = typed && mode == .drive && !liveVoice && !transientReply
        self.liveVoice = liveVoice
        self.transientReply = transientReply
    }

    func receiveReply(_ text: String) {
        guard !finished, !liveVoice, !transientReply, !usedAppNotes else { return }
        writtenReply = text
    }

    func useAppNotes(for appName: String, revision: UUID, at date: Date = .now) {
        appNotesName = appName
        if !store.isPrivate { appNotesUse = .init(revision: revision, includedAt: date) }
        writtenReply = nil
    }

    func discardAppNotesMarker() {
        appNotesName = nil
        appNotesUse = nil
    }

    func pending(id: String, review: Bool, kind: String = "") {
        guard !finished else { return }
        let kind = review && kind.isEmpty ? "edit" : kind
        pendingAction = (id, kind)
        let waiting = kind == "lesson_press" ? "Waiting for lesson approval" : "Waiting for edit approval"
        store.recordStep(ConversationStep(id: id,
            summary: review ? waiting : "Checking action outcome",
            verification: .pending), for: entryID, operation: .init(kind: kind))
    }

    func recordReview(id: String, decision: TaskProgressNote.Review.Decision) {
        guard !finished, pendingAction?.id == id else { return }
        store.recordReview(decision, stepID: id, for: entryID)
    }

    /// A denied handoff has no executor callback to close its pending step.
    func recordLessonReview(id: String, approved: Bool, allowed: Bool) {
        guard !finished, pendingAction?.id == id, pendingAction?.kind == "lesson_press" else { return }
        if allowed {
            recordReview(id: id, decision: .approved)
        } else {
            recordReview(id: id, decision: approved ? .invalidated : .notApproved)
            record(id: id, kind: "lesson_press", verified: false, certainty: .notSent)
        }
    }

    func record(id: String, kind: String, result: DesktopResult) {
        let saveCounts = !store.isPrivate && !liveVoice && !transientReply && !usedAppNotes
        record(id: id, kind: kind, verified: result.ok && result.verified && !result.partialChange,
               certainty: result.partialChange ? .possiblySent : result.dispatchCertainty,
               counts: saveCounts ? TaskProgressNote.ArchiveCounts(kind: kind, result: result) : nil)
    }

    func record(id: String, kind: String, verified: Bool, certainty: DispatchCertainty) {
        record(id: id, kind: kind, verified: verified, certainty: certainty, counts: nil)
    }

    private func record(id: String, kind: String, verified: Bool, certainty: DispatchCertainty,
                        counts: TaskProgressNote.ArchiveCounts?) {
        guard !finished else { return }
        lastResultID = id
        if pendingAction?.id == id { pendingAction = nil }
        // A successful zero-input readback (including an already matching
        // placement) is evidence of a check only. Dispatch alone proves nothing.
        let operation = TaskProgressNote.Operation(kind: kind)
        let inspection = certainty == .notSent && (operation == .check || operation == .window)
        let confirmed = verified && (certainty == .observedEffect || inspection)
        let state: ConversationStep.Verification = confirmed ? .verified : certainty == .notSent ? .refused : .uncertain
        if confirmed { hasVerifiedAction = true }
        if state == .uncertain { uncertainCommands.insert(id) }
        // Neither AX evidence nor action arguments belong in conversation history.
        let recorded: TaskProgressNote.Operation = confirmed && inspection ? .check : operation
        let label = TaskProgressNote.MailStep(kind: kind)?.rawValue ?? recorded.rawValue
        store.recordStep(ConversationStep(id: id, summary: label, verification: state),
                         for: entryID, operation: recorded, mailArchiveCounts: counts)
    }

    func confirmInterruptedEdit(_ id: String) {
        guard liveVoice, !finished, uncertainCommands.remove(id) != nil else { return }
        record(id: id, kind: "edit", verified: true, certainty: .observedEffect)
    }

    /// Called after the current, scoped native result has been delivered.
    func recordVerifiedObservation(_ result: DesktopResult, for action: DesktopAction, at date: Date = .now) {
        guard !finished, !store.isPrivate, result.ok, result.verified, !result.partialChange,
              action.kind != "inspect" else { return }
        if result.dispatchCertainty != .observedEffect {
            guard result.dispatchCertainty == .notSent else { return }
            switch (action.kind, action.args.operation) {
            case ("verify", _), ("mail", "read"), ("mail", "search"):
                break
            case ("move_window", _), ("maximize", _):
                guard action.args.position != "undo" else { return }
            default:
                return
            }
        }
        observationVerifiedAt = date
    }

    static func status(_ status: String) -> ConversationEntry.Status {
        switch status {
        case "preview": .preview
        case "completed", "verified", "response": .completed
        case "refused", "denied", "declined", "expired": .refused
        case "blocked", "stale", "unavailable": .blocked
        case "uncertain", "unverified": .uncertain
        case "stopped", "cancelled": .stopped
        case "interrupted": .interrupted
        default: .failed
        }
    }

    func finish(_ status: ConversationEntry.Status, summary: String, unresolved: Bool = false) {
        guard !finished else { return }
        if let pending = pendingAction {
            record(id: pending.id, kind: pending.kind,
                   verified: false, certainty: unresolved || status == .uncertain ? .possiblySent : .notSent)
        }
        finished = true
        let risky = uncertain || unresolved || status == .uncertain
        let result: ConversationEntry.Status = risky ? .uncertain : status
        let text: String
        if risky {
            text = "A desktop change may have occurred. Check the target before trying again."
        } else if transientReply {
            text = "Preview with app notes · " + result.rawValue.capitalized
        } else if let appNotesName {
            text = "Used your notes for \(appNotesName). The reply was not saved."
        } else if liveVoice {
            text = "Live voice request · " + result.rawValue.capitalized
        } else {
            text = result == .completed ? writtenReply ?? summary : summary
        }
        let filtered = PromptInjectionFilter().sanitizeUntrusted(text)
        store.recordReply(filtered.detectedInjection ? "[Untrusted content omitted]" : filtered.sanitizedText, for: entryID)
        store.finish(entryID, status: result, excludeFromMemory: usedAppNotes)
    }
}

@MainActor
final class PendingDraftCorrection {
    var comparison: DraftComparison?
    let entry: UUID
    let revision: UUID
    let deadline: ContinuousClock.Instant
    let current: @MainActor () -> Bool
    let compare: @MainActor (Substring) -> Bool

    init(entry: UUID, revision: UUID, deadline: ContinuousClock.Instant,
         current: @escaping @MainActor () -> Bool, compare: @escaping @MainActor (Substring) -> Bool) {
        self.entry = entry
        self.revision = revision
        self.deadline = deadline
        self.current = current
        self.compare = compare
    }
}
