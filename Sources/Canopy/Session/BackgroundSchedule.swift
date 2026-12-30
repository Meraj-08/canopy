import ApplicationServices
import CanopyBrainClient
import CryptoKit
import Foundation

/// One ordered batch in the current composer. Each app owns one window and
/// one effect. Never store a grant, observation, reply or approval here.
struct BackgroundSchedule {
    struct Step: Identifiable {
        let id = UUID()
        let target: DesktopTarget
        let document: Data
        let goal: String
        let repeatsEdit: Bool

        // Match the single-line local Type route. Never derive a new goal
        // from a model response, AX value, selection or clipboard.
        var literal: String? {
            guard goal.unicodeScalars.count <= 200, goal.lowercased().hasPrefix("type "),
                  goal.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            let text = goal.dropFirst(5).trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : text
        }
    }

    private enum Effect {
        case ready, dispatched(String), verified, failed
    }

    private(set) var steps: [Step] = []
    private(set) var running = false
    private var effect = Effect.ready
    private var singleStep = false
    var current: Step? { running ? steps.first : nil }
    var scope: TakeoverScope? { running ? .apps(Set(steps.map(\.target.pid))) : nil }

    func available(_ target: DesktopTarget) -> Bool {
        !running && steps.count < 8 && target.window != nil &&
            !target.bundle.isEmpty && target.bundle != "*" &&
            !steps.contains { $0.target.pid == target.pid ||
                $0.target.bundle.caseInsensitiveCompare(target.bundle) == .orderedSame }
    }

    mutating func append(_ draft: String, to target: DesktopTarget, document: Data, repeatingEdit: Bool) -> Bool {
        guard available(target) else { return false }
        let goal: String
        if repeatingEdit {
            guard draft.isEmpty, let text = steps.last?.literal else { return false }
            goal = "Type " + text
        } else {
            goal = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !goal.isEmpty, RequestGuard.allows(goal) else { return false }
        steps.append(Step(target: target, document: document, goal: goal, repeatsEdit: repeatingEdit))
        return true
    }

    mutating func start() -> Bool {
        guard !running, !steps.isEmpty else { return false }
        singleStep = steps.count == 1
        running = true
        return true
    }

    // Finishing earlier steps must not turn the tail of a batch into a single request.
    func waitableStep(for review: EditReview, in target: DesktopTarget) -> Step? {
        guard singleStep, let step = current, !step.repeatsEdit, step.literal != nil,
              target.bundle == "com.apple.TextEdit", review.targetApp == target.bundle,
              review.mode == .background, allows(review.command, in: target) else { return nil }
        return step
    }

    /// Only one effect can leave a step, including when the planner changes
    /// command IDs. The native executor still checks the permit and edit lease.
    func allows(_ action: DesktopAction, in target: DesktopTarget) -> Bool {
        guard let current, current.target == target, case .ready = effect,
              action.args.dest_app == nil, action.args.dest_display == nil else { return false }
        if let literal = current.literal {
            return action.kind == "type" && action.args.text?.utf8.elementsEqual(literal.utf8) == true
        }
        return ["move_window", "maximize", "ax_press", "click", "scroll", "type", "ax_set"].contains(action.kind)
    }

    mutating func dispatch(_ action: DesktopAction, in target: DesktopTarget) -> Bool {
        guard allows(action, in: target) else { return false }
        effect = .dispatched(action.id)
        return true
    }

    mutating func record(_ result: DesktopResult, for command: String, in target: DesktopTarget) {
        guard current?.target == target, case .dispatched(let id) = effect, id == command else { return }
        let verified = result.ok && result.verified && !result.partialChange && result.dispatchCertainty == .observedEffect
        effect = verified ? .verified : .failed
    }

    enum Completion { case stale, stopped, next, done }

    mutating func finish(_ id: UUID, completed: Bool) -> Completion {
        guard current?.id == id else { return .stale }
        guard completed, case .verified = effect else {
            self = Self()
            return .stopped
        }
        steps.removeFirst()
        effect = .ready
        running = !steps.isEmpty
        return running ? .next : .done
    }
}

extension DesktopTarget {
    /// Detect a window reused for a different document while waiting. Retain
    /// only a comparison digest, never an AX title or a document path.
    @MainActor static func backgroundDocument(_ target: DesktopTarget) -> Data? {
        guard let window = target.window else { return nil }
        var values = [String]()
        for key in [kAXDocumentAttribute, kAXTitleAttribute] {
            var value: CFTypeRef?
            switch AXUIElementCopyAttributeValue(window, key as CFString, &value) {
            case .success:
                guard let text = (value as? URL)?.absoluteString ?? (value as? String) else { return nil }
                values.append(text)
            case .attributeUnsupported, .noValue: values.append("")
            default: return nil
            }
        }
        guard let bytes = try? JSONEncoder().encode(values) else { return nil }
        return Data(SHA256.hash(data: bytes))
    }
}

extension LiveSessionController {
    var queueDestinations: [AppExperience.Route] {
        backgroundDestinations.filter { backgroundSchedule.available($0.target) }
    }

    func queueDraft(_ destination: UUID, repeatingEdit: Bool = false) {
        guard !requiresLocalMemoryReply(draft.text) else {
            draft.notice = "Send this question directly. It can’t be queued as a background action."
            return
        }
        guard let route = queueDestinations.first(where: { $0.id == destination }),
              // A queue step stores only text and cannot preserve the review binding.
              draft.followUpReview == nil,
              backgroundWindow(route.target.pid) == route.target, let document = backgroundDocument(route.target) else {
            draft.notice = draft.followUpReview == nil ? "That window changed or is already queued."
                : "Submit this follow-up in the reviewed window. It can’t be queued."
            return
        }
        if !repeatingEdit {
            guard canSubmitDraft, draft.readyToSubmit(isPrivate: conversations.isPrivate) else { return }
            let goal = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard LiveCorrectionCommand(goal, recognizesCorrection: Self.isMidTaskCorrection) == nil,
                  !GeneralActionAccess.startsLesson(goal), !Self.isNewTextEditSubmission(goal) else {
                draft.notice = "Queue a single action inside the selected window."
                return
            }
        }
        guard backgroundSchedule.append(draft.text, to: route.target, document: document, repeatingEdit: repeatingEdit) else { return }
        clearSubmittedDraft()
    }

    private func windowMatches(_ step: BackgroundSchedule.Step) -> Bool {
        backgroundWindow(step.target.pid) == step.target && backgroundDocument(step.target) == step.document
    }

    private func canBeginBackgroundStep() -> Bool {
        guard canBeginTyped(), activeMode == .background else { return false }
        guard inputMonitoringAllowed() else {
            taskView.blocker = .noInputMonitoring
            draft.notice = "Enable Input Monitoring so Pip can stop when you use a queued app."
            return false
        }
        return true
    }

    func runBackgroundQueue() {
        guard !backgroundSchedule.running, !backgroundSchedule.steps.isEmpty, grant == nil,
              draft.text.isEmpty, !backgroundDestinations.isEmpty, canBeginBackgroundStep() else { return }
        let destinations = backgroundDestinations
        guard backgroundSchedule.steps.allSatisfy({ step in
            destinations.contains { $0.target == step.target } && windowMatches(step)
        }), backgroundQueueIsBehind else {
            draft.notice = "Check the queued windows and leave those apps in the background."
            return
        }
        guard backgroundSchedule.start() else { return }
        // Drop any previous conversation, review and geometry before the first step.
        detachSession()
        startBackgroundStep()
    }

    func backgroundAppActivated(_ pid: pid_t) {
        guard backgroundSchedule.running, backgroundSchedule.steps.contains(where: { $0.target.pid == pid }) else { return }
        emergencyStop(reason: "Queue stopped because a selected app came to the front.", takeover: true)
    }

    private var backgroundQueueIsBehind: Bool {
        guard let front = frontmostPID() else { return false }
        return !backgroundSchedule.steps.contains { $0.target.pid == front }
    }

    private func startBackgroundStep() {
        guard let step = backgroundSchedule.current else { return }
        guard grant == nil, backgroundDestinations.contains(where: { $0.target == step.target }),
              backgroundQueueIsBehind, windowMatches(step), canBeginBackgroundStep(),
              backgroundSchedule.current?.id == step.id,
              submitBackgroundStep(step.goal, step.target),
              isRunning else {
            backgroundSchedule = BackgroundSchedule()
            draft.notice = "Queue stopped before the next app. Check the window and permissions."
            return
        }
    }

    func backgroundStepIsCurrent(_ target: DesktopTarget?) -> Bool {
        guard let step = backgroundSchedule.current else { return true }
        return activeMode == .background && !liveEnabled && !external && !conversations.isPrivate &&
            target == step.target && backgroundQueueIsBehind && windowMatches(step) &&
            authority?.isActive == true && takeoverDetector?.isArmed == true && takeoverDetector?.isMonitoring == true
    }

    func finishBackgroundStep(_ id: UUID, completed: Bool) {
        let result = backgroundSchedule.finish(id, completed: completed && historyCheck == nil)
        guard result != .stale else { return }
        // Retire the old event stream before acquiring the next writer grant.
        detachSession(preservingHistoryCheck: result == .stopped && historyCheck != nil)
        taskView.canUndo = false
        switch result {
        case .next: startBackgroundStep()
        case .stopped: draft.notice = "Queue stopped. Check the last app before trying again."
        case .done: draft.notice = "All queued changes verified."
        case .stale: break
        }
    }
}
