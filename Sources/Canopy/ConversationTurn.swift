import CanopyBrainClient
import Foundation

/// One local request. The entry handle is pinned at admission, never looked up by
/// selection, and never used as authority to run or resume a command.
@MainActor
final class ConversationTurn {
    let entryID: UUID
    private let started = ContinuousClock.now
    private(set) var observations = 0
    private(set) var firstVerifiedMS: Int?
    var elapsedMS: Int {
        let elapsed = started.duration(to: .now).components
        return Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
    }

    func recordObservation() {
        if !finished { observations += 1 }
    }

    private let mayRecordActivity: Bool
    private(set) var effects = [String: Bool]()
    private let store: ConversationStore
    private let liveVoice: Bool
    private let transientReply: Bool
    private var pendingAction: String?
    private var writtenReply: String?
    private var finished = false
    private var uncertainCommands = Set<String>()
    var uncertain: Bool { !uncertainCommands.isEmpty }

    init?(store: ConversationStore, requestID: UUID, goal: String, target: String?,
          mode: BrainExecutionMode, liveVoice: Bool = false, transientReply: Bool = false) {
        guard let id = store.begin(goal: liveVoice ? "Live voice request" : goal, target: target,
                                   mode: mode.rawValue, requestID: requestID) else { return nil }
        self.store = store
        mayRecordActivity = !store.isPrivate && !transientReply
        self.entryID = id
        self.liveVoice = liveVoice
        self.transientReply = transientReply
    }

    func receiveReply(_ text: String) {
        guard !finished, !liveVoice else { return }
        writtenReply = text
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
        let state: ConversationStep.Verification = verified ? .verified : certainty == .notSent ? .refused
            : certainty == .dispatched ? .sent : .uncertain
        if certainty != .notSent {
            let confirmed = verified && certainty == .observedEffect
            effects[id] = confirmed
            if confirmed && firstVerifiedMS == nil { firstVerifiedMS = elapsedMS }
        }
        if state == .uncertain { uncertainCommands.insert(id) }
        // Neither AX evidence nor action arguments belong in conversation history.
        let label = kind.replacingOccurrences(of: "_", with: " ").capitalized
        store.recordStep(ConversationStep(id: id, summary: label, verification: state), for: entryID)
    }

    func confirmInterruptedEdit(_ id: String) {
        guard liveVoice, !finished, uncertainCommands.remove(id) != nil else { return }
        record(id: id, kind: "edit", verified: true, certainty: .observedEffect)
    }

    static func status(_ status: String) -> ConversationEntry.Status {
        switch status {
        case "preview": .preview
        case "completed", "verified", "response": .completed
        case "refused", "denied", "declined", "expired": .refused
        case "blocked", "stale", "unavailable": .blocked
        case "uncertain", "unverified": .uncertain
        case "dispatched": .sent
        case "stopped", "cancelled": .stopped
        case "interrupted": .interrupted
        default: .failed
        }
    }

    func finish(_ status: ConversationEntry.Status, summary: String, unresolved: Bool = false,
                onFinish: ((ConversationTurn, ConversationEntry.Status) -> Void)? = nil) {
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
        } else if liveVoice {
            text = "Live voice request · " + result.rawValue.capitalized
        } else {
            text = result == .completed ? writtenReply ?? summary : summary
        }
        let filtered = PromptInjectionFilter().sanitizeUntrusted(text)
        store.recordReply(filtered.detectedInjection ? "[Untrusted content omitted]" : filtered.sanitizedText, for: entryID)
        store.finish(entryID, status: result)
        if mayRecordActivity && !store.isPrivate { onFinish?(self, result) }
    }
}
