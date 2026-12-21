import CanopyBrainClient
import Foundation

/// The Brain suggests a step. Only the local, complete, bound AX scan can
/// establish that a control or effect is actually present.
struct LessonSample: Equatable {
    static let app = "com.adobe.Photoshop"
    let scope: UUID
    let document: String
    let window: UInt32
    let generation: UInt64
    let step: LessonStep
    let control: AXElementSnapshot
    let frame: CGRect

    init?(scope: UUID, document: String, binding: CaptureGrantBinding,
          elements: [AXElementSnapshot], statusVerified: Bool) {
        guard let window = binding.windowID, window > 0, !document.isEmpty,
              binding.captureGeneration > 0, !binding.isHeld, !binding.isRevoked,
              !binding.hasSecureControl, binding.omissionReason == nil,
              !elements.contains(where: { $0.secure }) else { return nil }
        var visible: [LessonStep: AXElementSnapshot] = [:]
        for control in elements {
            guard let step = LessonStep.allCases.first(where: { $0.label == control.label }) else { continue }
            guard visible[step] == nil, control.enabled == (step != .completed), control.ambiguous != true,
                  control.role == (step == .completed ? "AXStaticText" : "AXButton"),
                  control.ref > 0, control.frame.count == 4, control.frame.allSatisfy(\.isFinite),
                  control.frame[2] > 0, control.frame[3] > 0 else { return nil }
            visible[step] = control
        }
        guard let step = LessonStep.allCases.last(where: { visible[$0] != nil }),
              let control = visible[step],
              step != .completed || (statusVerified && visible[.removeBackground] == nil) else { return nil }
        self.scope = scope
        self.document = document
        self.window = window
        generation = binding.captureGeneration
        self.step = step
        self.control = control
        frame = CGRect(x: control.frame[0], y: control.frame[1], width: control.frame[2], height: control.frame[3])
    }

    /// A click needs a visible target. A verified result can stand on its own.
    func canContinue(cueShown: Bool) -> Bool {
        step == .completed || cueShown
    }

    /// A new Drive session has new AX references. Only identity, never a
    /// previous reference, permission, or approval, survives this comparison.
    func matchesAfterSwitch(_ previous: Self) -> Bool {
        document == previous.document && window == previous.window &&
            step == previous.step && frame == previous.frame && step != .completed
    }
}

struct PhotoshopLesson {
    enum Phase: Equatable {
        case initial, waiting, clicked, requested, handoff, reviewing, approved, ready, dispatched, verified
    }

    let id: UUID
    private(set) var phase: Phase = .initial
    private(set) var sample: LessonSample?
    private(set) var review: LessonEvent.Review?
    private var used = Set<String>()
    private var deadline: ContinuousClock.Instant?

    init(id: UUID) { self.id = id }

    static func acceptsTypedHandoff(_ text: String, waitingForClick: Bool) -> Bool {
        waitingForClick &&
            text.range(of: #"(?i)^\s*(?:pip[, ]+)?actually,?\s+you do it[.!]?\s*$"#, options: .regularExpression) != nil
    }

    mutating func observe(_ fresh: LessonSample, revalidate: Bool = false) -> Bool {
        guard revalidate == (phase == .approved) else { return false }
        if let previous = sample {
            guard previous.scope == fresh.scope, previous.window == fresh.window,
                  previous.document == fresh.document, fresh.generation > previous.generation else { return false }
            switch phase {
            case .clicked, .dispatched:
                guard fresh.step == previous.step.next else { return false }
                phase = phase == .dispatched ? .verified : .initial
            case .requested, .approved, .verified:
                guard fresh.control == previous.control, fresh.step == previous.step else { return false }
                phase = revalidate ? .ready : .handoff
            default: return false
            }
        } else if phase != .initial || fresh.step == .completed { return false }
        sample = fresh
        return true
    }

    mutating func accept(_ update: LessonEvent.Update) -> Bool {
        guard let sample, id == update.lesson_id, sample.step == update.step else { return false }
        if update.step == .completed {
            return update.status == "completed" && (phase == .initial || phase == .verified)
        }
        guard phase == .initial, update.status == "waiting_user", update.ref == sample.control.ref else { return false }
        phase = .waiting
        return true
    }

    mutating func refresh(_ fresh: LessonSample) -> Bool {
        guard phase == .waiting, let previous = sample, previous.scope == fresh.scope,
              previous.document == fresh.document, previous.window == fresh.window,
              previous.control == fresh.control, previous.generation < fresh.generation else { return false }
        sample = fresh
        return true
    }

    mutating func click(window: UInt32, point: CGPoint) -> Bool {
        guard phase == .waiting, let sample, window == sample.window, sample.frame.contains(point) else { return false }
        phase = .clicked
        return true
    }

    mutating func handoff() -> Bool {
        guard phase == .waiting else { return false }
        phase = .requested
        return true
    }

    func canSwitchToDrive(_ update: LessonEvent.Update, mode: BrainExecutionMode) -> Bool {
        (mode == .guide || mode == .dryRun) && phase == .handoff && update.lesson_id == id &&
            update.step == sample?.step && update.status == "blocked" && update.switch_required == true
    }

    mutating func offer(_ request: LessonEvent.Review, now: ContinuousClock.Instant = .now) -> Bool {
        guard phase == .handoff, let sample, request.lesson_id == id,
              request.target_app == LessonSample.app, request.scope_id == sample.scope,
              request.window_id == sample.window, request.lesson_document_id == sample.document,
              request.command.element == sample.control.ref, request.label == sample.step.label,
              request.command.args.expect == sample.step.next?.label,
              used.insert(request.review_id).inserted else { return false }
        review = request
        deadline = now + .seconds(30)
        phase = .reviewing
        return true
    }

    mutating func approve(_ request: LessonEvent.Review, now: ContinuousClock.Instant = .now) -> Bool {
        guard phase == .reviewing, review == request, let deadline, now < deadline else { return false }
        phase = .approved
        return true
    }

    mutating func consume(_ command: DesktopAction, now: ContinuousClock.Instant = .now) -> Bool {
        guard phase == .ready, let expected = review?.command,
              let deadline, now < deadline, command.id == expected.id,
              command.kind == expected.kind, command.args == expected.args,
              command.element == expected.element, command.permit != nil,
              command.actionProof?.isEmpty == false else { return false }
        review = nil
        phase = .dispatched
        return true
    }
}
