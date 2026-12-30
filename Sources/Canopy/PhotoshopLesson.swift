import CanopyBrainClient
import Foundation

/// The Brain suggests a step. Only the local, complete, bound AX scan can
/// establish that a control or effect is actually present.
struct LessonSample: Equatable {
    static let app = "com.adobe.Photoshop"
    let workflow: LessonWorkflow
    let bundle: String
    let scope: UUID
    let document: String
    let window: UInt32
    let generation: UInt64
    let step: LessonStep
    let control: AXElementSnapshot
    let frame: CGRect
    let remaining: Set<LessonStep>
    let clickTargets: [LessonStep: AXElementSnapshot]
    let evidenceControls: [AXElementSnapshot]

    init?(scope: UUID, document: String, binding: CaptureGrantBinding,
          elements: [AXElementSnapshot], statusVerified: Bool,
          workflow: LessonWorkflow = .photoshop, bundle: String = LessonSample.app) {
        guard workflow.supports(bundle), let window = binding.windowID, window > 0,
              !document.isEmpty, binding.captureGeneration > 0, binding.isActionable,
              !elements.contains(where: \.secure) else { return nil }

        let step: LessonStep
        let control: AXElementSnapshot
        var remaining = Set<LessonStep>()
        var clickTargets: [LessonStep: AXElementSnapshot] = [:]
        var evidenceControls: [AXElementSnapshot] = []
        func usable(_ element: AXElementSnapshot, button: Bool) -> Bool {
            element.enabled == button && element.ambiguous != true &&
                element.role == (button ? "AXButton" : "AXStaticText") &&
                element.ref > 0 && element.frame.count == 4 && element.frame.allSatisfy(\.isFinite) &&
                element.frame[2] > 0 && element.frame[3] > 0
        }
        if workflow == .photoshop {
            let steps: [LessonStep] = [.properties, .quickActions, .removeBackground, .completed]
            var visible: [LessonStep: AXElementSnapshot] = [:]
            for element in elements {
                guard let candidate = steps.first(where: { $0.label == element.label }) else { continue }
                guard visible[candidate] == nil, usable(element, button: candidate != .completed) else { return nil }
                visible[candidate] = element
            }
            guard let candidate = steps.last(where: { visible[$0] != nil }), let element = visible[candidate],
                  candidate != .completed || (statusVerified && visible[.removeBackground] == nil) else { return nil }
            (step, control) = (candidate, element)
            evidenceControls.append(element)
            if candidate != .completed { clickTargets[candidate] = element }
        } else if workflow.isManualPack {
            func unique(_ roles: Set<String>, label: String? = nil, in candidates: [AXElementSnapshot]) -> AXElementSnapshot? {
                let matches = candidates.filter { label == nil ? roles.contains($0.role) : $0.label == label }
                guard matches.count == 1, let item = matches.first, roles.contains(item.role), item.enabled,
                      !item.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      item.ref > 0, item.ambiguous != true, item.frame.count == 4,
                      item.frame.allSatisfy(\.isFinite), item.frame[2] > 0, item.frame[3] > 0 else { return nil }
                return item
            }
            if workflow == .formField {
                guard let field = unique(["AXTextField"], in: elements) else { return nil }
                (step, control) = (field.focused ? .completed : .formField, field)
            } else {
                let editors = elements.filter { $0.role == "AXTextArea" && $0.label == "Text Box" }
                let buttons = elements.filter { $0.role == "AXButton" && $0.label == "Text Box" }
                if editors.contains(where: \.focused) {
                    guard let editor = unique(["AXTextArea"], label: "Text Box", in: editors) else { return nil }
                    (step, control) = (.completed, editor)
                } else if !buttons.isEmpty {
                    guard let button = unique(["AXButton"], label: "Text Box", in: buttons) else { return nil }
                    (step, control) = (.slideTextBox, button)
                } else if bundle == "com.apple.iWork.Keynote" {
                    guard let button = unique(["AXButton"], label: "Text", in: elements) else { return nil }
                    (step, control) = (.slideTextBox, button)
                } else {
                    guard let button = unique(["AXButton", "AXTab", "AXRadioButton"], label: "Insert", in: elements) else { return nil }
                    (step, control) = (.slideInsert, button)
                }
            }
            evidenceControls.append(control)
            if step != .completed { clickTargets[step] = control }
        } else {
            let buttons = workflow.buttons
            var controls: [LessonStep: AXElementSnapshot] = [:]
            guard let last = buttons.last else { return nil }
            for button in buttons {
                guard let inverse = button.inverse else { return nil }
                let matches = elements.filter { $0.label == button.label || $0.label == inverse.label }
                guard matches.count == 1, let element = matches.first, usable(element, button: true) else { return nil }
                if element.label == button.label {
                    remaining.insert(button)
                    clickTargets[button] = element
                }
                controls[button] = element
                evidenceControls.append(element)
            }
            step = buttons.first(where: { remaining.contains($0) }) ?? .completed
            guard let element = controls[step == .completed ? last : step] else { return nil }
            control = element
        }

        self.workflow = workflow
        self.bundle = bundle
        self.scope = scope
        self.document = document
        self.window = window
        generation = binding.captureGeneration
        self.step = step
        self.control = control
        self.remaining = remaining
        self.clickTargets = clickTargets
        self.evidenceControls = evidenceControls
        frame = CGRect(x: control.frame[0], y: control.frame[1], width: control.frame[2], height: control.frame[3])
    }

    var appName: String {
        switch bundle {
        case "com.apple.finder": "Finder"
        case "com.apple.Preview": "Preview"
        case "com.apple.Safari": "Safari"
        case "com.apple.TextEdit": "TextEdit"
        default: "Photoshop"
        }
    }

    func expectedEffect(after clicked: LessonStep) -> String? {
        workflow == .photoshop ? clicked.next?.label : clicked.inverse?.label
    }

    var expectedEffect: String? { expectedEffect(after: step) }

    func verifiesManualAdvance(from previous: Self) -> Bool {
        guard workflow.isManualPack, workflow == previous.workflow, scope == previous.scope,
              bundle == previous.bundle, document == previous.document, window == previous.window,
              generation > previous.generation else { return false }
        switch (previous.step, step) {
        case (.slideInsert, .slideTextBox), (.slideTextBox, .completed): return true
        case (.formField, .completed):
            return control.ref == previous.control.ref && control.label == previous.control.label && frame == previous.frame
        default: return false
        }
    }

    static func frame(of control: AXElementSnapshot) -> CGRect {
        CGRect(x: control.frame[0], y: control.frame[1], width: control.frame[2], height: control.frame[3])
    }

    func liveControlsMatch(_ frameForRef: (Int) -> CGRect?) -> Bool {
        evidenceControls.allSatisfy { control in
            frameForRef(control.ref) == Self.frame(of: control)
        }
    }

    func sameCueControls(as previous: Self) -> Bool {
        if workflow.allowsReviewedPress { return evidenceControls == previous.evidenceControls }
        return evidenceControls.elementsEqual(previous.evidenceControls) { current, prior in
            current.ref == prior.ref && current.frame == prior.frame &&
                current.role == prior.role && current.label == prior.label
        }
    }

    func clickedStep(at point: CGPoint) -> LessonStep? {
        let matches = clickTargets.filter { Self.frame(of: $0.value).contains(point) }
        return matches.count == 1 ? matches.first?.key : nil
    }

    var cue: String {
        switch step {
        case .properties: "Open Properties"
        case .quickActions: "Expand Quick Actions"
        case .removeBackground: "Remove Background"
        case .formField, .slideTextBox: control.label
        case .completed: "Verified"
        default: step.label
        }
    }

    var waitingMessage: String {
        if workflow == .photoshop { return "\(cue). I’ll wait for \(expectedEffect ?? "the result")." }
        switch step {
        case .slideInsert: return "Open Insert. I’ll look for Text Box."
        case .slideTextBox:
            return control.label == "Text" ? "Click Text to add a box to the slide."
                                           : "Click Text Box and place it on the slide."
        case .formField: return "Click “\(control.label)”. I’ll check where focus lands."
        default: return "Click \(cue). I’ll check the change."
        }
    }

    /// A click needs a visible target. A verified result can stand on its own.
    func canContinue(cueShown: Bool) -> Bool {
        step == .completed || cueShown
    }

    /// A new Drive session has new AX references. Only identity, never a
    /// previous reference, permission, or approval, survives this comparison.
    func matchesAfterSwitch(_ previous: Self) -> Bool {
        scope != previous.scope && workflow == previous.workflow && bundle == previous.bundle &&
            document == previous.document && window == previous.window &&
            step == previous.step && frame == previous.frame && step != .completed &&
            control.role == previous.control.role && control.label == previous.control.label &&
            expectedEffect == previous.expectedEffect
    }
}

struct PhotoshopLesson {
    enum Phase: Equatable {
        case initial, waiting, clicked, rechecking, paused, requested, handoff, reviewing, approved, ready, dispatched, verified
    }

    let id: UUID
    let workflow: LessonWorkflow
    private(set) var phase: Phase = .initial
    var refreshRequested = false
    private(set) var sample: LessonSample?
    private(set) var review: LessonEvent.Review?
    private var clickedStep: LessonStep?
    private var used = Set<String>()
    private var deadline: ContinuousClock.Instant?

    init(id: UUID, workflow: LessonWorkflow = .photoshop) {
        self.id = id
        self.workflow = workflow
    }

    static func canOfferHandoff(_ workflow: LessonWorkflow, mode: BrainExecutionMode,
                                consent: Bool, granted: Bool) -> Bool {
        workflow == .photoshop || (workflow.allowsReviewedPress && mode == .drive && consent && granted)
    }

    static func acceptsTypedHandoff(_ text: String, waitingForClick: Bool) -> Bool {
        guard waitingForClick else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasSuffix("?") else { return false }
        let collapsed = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let pattern = #"(?i)^(?:(?:pip|canopy)[,.:! ]+)?(?:(?:actually|okay|ok)[, ]+|please\s+)?(?:(?:you\s+)?do\s+(?:it|this(?:\s+step)?)(?:\s+for\s+me)?|(?:you\s+)?take\s+over|go\s+ahead\s+and\s+do\s+(?:it|this))[.!]?$"#
        return collapsed.range(of: pattern, options: .regularExpression) != nil
    }

    mutating func observe(_ fresh: LessonSample, revalidate: Bool = false) -> Bool {
        guard revalidate == (phase == .approved), fresh.workflow == workflow else { return false }
        if let previous = sample {
            guard previous.scope == fresh.scope, previous.window == fresh.window,
                  previous.document == fresh.document, previous.bundle == fresh.bundle, fresh.generation > previous.generation else { return false }
            switch phase {
            case .clicked, .dispatched:
                if workflow == .photoshop {
                    guard fresh.step == previous.step.next else { return false }
                } else if workflow.isManualPack {
                    guard phase == .clicked, fresh.verifiesManualAdvance(from: previous) else { return false }
                } else {
                    if phase == .dispatched {
                        guard workflow.allowsReviewedPress, fresh.step == .completed,
                              fresh.control.label == previous.expectedEffect else { return false }
                    } else {
                        guard let clickedStep, !fresh.remaining.contains(clickedStep),
                              fresh.remaining.isStrictSubset(of: previous.remaining) else { return false }
                    }
                }
                phase = phase == .dispatched ? .verified : .initial
                clickedStep = nil
            case .paused, .rechecking:
                // Resume from a fresh view of the same surface. Resume alone
                // cannot turn a completed-looking state into verified success.
                guard fresh.step != .completed else { return false }
                phase = .initial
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
        guard let sample, id == update.lesson_id, (sample.step == update.step || (workflow != .photoshop && sample.step != .completed && update.step == .adaptive)),
              (update.workflow ?? .photoshop) == workflow else { return false }
        if update.step == .completed {
            return update.status == "completed" && (phase == .initial || phase == .verified)
        }
        guard phase == .initial, update.status == "waiting_user", update.ref == sample.control.ref else { return false }
        phase = .waiting
        return true
    }

    mutating func refresh(_ fresh: LessonSample) -> Bool {
        guard phase == .waiting, let previous = sample, previous.scope == fresh.scope,
              previous.document == fresh.document, previous.window == fresh.window, previous.bundle == fresh.bundle,
              fresh.workflow == workflow, fresh.step == previous.step, fresh.remaining == previous.remaining,
              fresh.sameCueControls(as: previous),
              previous.generation < fresh.generation else { return false }
        sample = fresh
        return true
    }

    mutating func click(window: UInt32, point: CGPoint) -> Bool {
        guard phase == .waiting, let sample, window == sample.window,
              let clicked = sample.clickedStep(at: point) else { return false }
        clickedStep = clicked
        phase = .clicked
        return true
    }

    mutating func recheck(_ fresh: LessonSample) -> Bool {
        guard !workflow.isManualPack, phase == .waiting, let previous = sample, previous.scope == fresh.scope,
              previous.bundle == fresh.bundle, previous.document == fresh.document,
              previous.window == fresh.window, previous.generation < fresh.generation,
              previous.workflow == fresh.workflow, fresh.step != .completed,
              fresh.step != previous.step || fresh.remaining != previous.remaining ||
                (workflow.allowsReviewedPress && fresh.control != previous.control) else { return false }
        // Brain must acknowledge a changed reference or frame before the user
        // can hand it over. Approval itself still requires an exact match.
        phase = .rechecking
        return true
    }

    mutating func pause(_ update: LessonEvent.Update) -> Bool {
        guard phase == .waiting, id == update.lesson_id, update.status == "paused",
              update.ref == nil, (update.workflow ?? .photoshop) == workflow else { return false }
        phase = .paused
        return true
    }

    mutating func handoff() -> Bool {
        guard workflow.allowsReviewedPress, phase == .waiting else { return false }
        phase = .requested
        return true
    }

    func canSwitchToDrive(_ update: LessonEvent.Update, mode: BrainExecutionMode) -> Bool {
        workflow == .photoshop && (mode == .guide || mode == .dryRun) && phase == .handoff && update.lesson_id == id &&
            (update.workflow ?? .photoshop) == workflow &&
            update.step == sample?.step && update.status == "blocked" && update.switch_required == true
    }

    mutating func offer(_ request: LessonEvent.Review, now: ContinuousClock.Instant = .now) -> Bool {
        guard workflow.allowsReviewedPress, phase == .handoff, let sample, request.lesson_id == id,
              request.target_app == sample.bundle, request.scope_id == sample.scope,
              request.window_id == sample.window, request.lesson_document_id == sample.document,
              request.command.element == sample.control.ref, request.label == sample.control.label,
              request.command.args.target == sample.control.label,
              request.command.args.expect == sample.expectedEffect,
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
