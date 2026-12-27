import CanopyBrainClient
import Foundation

/// One local request. The entry handle is pinned at admission, never looked up by
/// selection, and never used as authority to run or resume a command.
@MainActor
final class ConversationTurn {
    let entryID: UUID
    private let store: ConversationStore
    private let liveVoice: Bool
    private let transientReply: Bool
    private var appNotesName: String?
    private var pendingAction: String?
    private var writtenReply: String?
    private var finished = false
    private var uncertainCommands = Set<String>()
    private(set) var hasVerifiedAction = false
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

    func pending(id: String, review: Bool) {
        guard !finished else { return }
        pendingAction = id
        store.recordStep(ConversationStep(id: id,
            summary: review ? "Waiting for edit approval" : "Checking action outcome",
            verification: .pending), for: entryID)
    }

    func record(id: String, kind: String, verified: Bool, certainty: DispatchCertainty) {
        guard !finished else { return }
        if pendingAction == id { pendingAction = nil }
        let state: ConversationStep.Verification = verified ? .verified : certainty == .notSent ? .refused : .uncertain
        if verified { hasVerifiedAction = true }
        if state == .uncertain { uncertainCommands.insert(id) }
        // Neither AX evidence nor action arguments belong in conversation history.
        let label = kind.replacingOccurrences(of: "_", with: " ").capitalized
        store.recordStep(ConversationStep(id: id, summary: label, verification: state), for: entryID)
    }

    func confirmInterruptedEdit(_ id: String) {
        guard liveVoice, !finished, uncertainCommands.remove(id) != nil else { return }
        record(id: id, kind: "edit", verified: true, certainty: .observedEffect)
    }

    /// Called after the current, scoped native result has been delivered.
    func recordVerifiedObservation(_ result: DesktopResult, kind: String, at date: Date = .now) {
        guard !finished, !store.isPrivate, result.ok, result.verified, !result.partialChange,
              result.dispatchCertainty == .observedEffect ||
                (kind == "verify" && result.dispatchCertainty == .notSent) else { return }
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
        if let id = pendingAction {
            record(id: id, kind: unresolved ? "Unconfirmed desktop change" : "Action not sent",
                   verified: false, certainty: unresolved ? .possiblySent : .notSent)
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
