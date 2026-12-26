import Foundation

/// Section 7 (one approval for a visible list of 2 to 5 steps) and Section 2
/// (one upfront approval to rename an existing item in Finder).
///
/// The Mac builds every step's facts natively. A list approval never bypasses
/// single-use permits, state rechecks, risk rules, Stop, Esc×2, or takeover.
package enum StepListApproval {
    /// One native step summary shown on the approval card.
    package struct StepSummary: Equatable, Sendable {
        package enum Action: Equatable, Sendable {
            case open
            case press(String?)
            case select(String?)
            case type(String, into: String?, isFromRequest: Bool, isPrivate: Bool)
        }
        package let action: Action
        package let app: String
        package let window: String

        package init(action: Action, app: String, window: String) {
            self.action = action
            self.app = app
            self.window = window
        }
    }

    /// Fixed pairs where step `i` creates a control that does not exist yet for step `i+1`.
    package enum CreationPair: String, Equatable, Sendable {
        case newNoteToBody
        case newReminderToTitle
        case newEventToTitle
    }

    /// Native specification of one planned step evaluated by the Mac.
    struct CandidateStep: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case createItem(CreationPair, label: String)
            case type(text: String, fieldName: String, replaces: Bool)
            case pressReturn
            case selectRow(name: String)
            case menu(section: String, item: String)
            case other(String)
        }

        let kind: Kind
        let bundle: String
        let appName: String
        let windowTitle: String
        let control: RiskControl?
        let risk: ActionRisk
        let repeated: Bool
        let hasRepeat: Bool
        /// True when this step targets a control that will be created by the immediately preceding step.
        let targetsNewControl: Bool
        let isPrivatePlace: Bool

        init(
            kind: Kind, bundle: String, appName: String, windowTitle: String,
            control: RiskControl? = nil, risk: ActionRisk = .run,
            repeated: Bool = false, hasRepeat: Bool = false,
            targetsNewControl: Bool = false, isPrivatePlace: Bool = false
        ) {
            self.kind = kind
            self.bundle = bundle
            self.appName = appName
            self.windowTitle = windowTitle
            self.control = control
            self.risk = risk
            self.repeated = repeated
            self.hasRepeat = hasRepeat
            self.targetsNewControl = targetsNewControl
            self.isPrivatePlace = isPrivatePlace
        }
    }

    /// Snapshot of native window/control state rechecked before EVERY step in a list.
    package struct StateSnapshot: Equatable, Sendable {
        package var pid: pid_t
        package var bundle: String
        package var windowID: Int?
        package var document: String?
        package var selection: [String]
        package var controlRole: String?
        package var controlName: String?
        package var currentText: String?

        package init(
            pid: pid_t, bundle: String, windowID: Int? = nil, document: String? = nil,
            selection: [String] = [], controlRole: String? = nil,
            controlName: String? = nil, currentText: String? = nil
        ) {
            self.pid = pid
            self.bundle = bundle
            self.windowID = windowID
            self.document = document
            self.selection = selection
            self.controlRole = controlRole
            self.controlName = controlName
            self.currentText = currentText
        }
    }

    package enum Plan: Equatable, Sendable {
        case list([StepSummary], reasons: [String])
        case rename(from: String, to: String, app: String, window: String)
        case ineligible(String)
    }

    /// Apps where typed text may be seen by others (or synced immediately).
    private static let sharedTypingBundles: Set<String> = [
        "com.apple.Notes", "com.apple.reminders", "com.apple.iCal"
    ]

    package static func mayBeSeenByOthers(bundle: String) -> Bool {
        sharedTypingBundles.contains(bundle)
    }

    /// True only when the exact text (ignoring outer whitespace and case) appears in the user's request.
    /// Anything else is marked "Written by Canopy".
    package static func isTextFromRequest(_ text: String, userRequest: String) -> Bool {
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !userRequest.isEmpty else { return false }
        return userRequest.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// Evaluates whether 2..5 steps may be combined into ONE approval card.
    /// Every disallowed category ("never in a list") rejects the whole list so each step asks on its own.
    static func evaluateList(
        _ steps: [CandidateStep], appleSigned: Bool, windowClear: Bool,
        userRequest: String
    ) -> Plan {
        guard appleSigned, windowClear else {
            return .ineligible("List approval requires a verified Apple app and a clear window.")
        }
        guard (2...5).contains(steps.count) else {
            return .ineligible("A list approval must have between 2 and 5 steps.")
        }
        var summaries: [StepSummary] = []
        var reasons: [String] = []
        var previousCreation: CreationPair?
        for (index, step) in steps.enumerated() {
            if let rejection = rejectReason(step, index: index, previousCreation: previousCreation) {
                return .ineligible(rejection)
            }
            if case .ask(let reason) = step.risk, !reasons.contains(reason) {
                reasons.append(reason)
            }
            switch step.kind {
            case .createItem(let pair, let label):
                summaries.append(StepSummary(action: .press(label), app: step.appName, window: step.windowTitle))
                previousCreation = pair
            case .type(let text, let fieldName, _):
                let fromRequest = isTextFromRequest(text, userRequest: userRequest)
                let isPrivate = step.isPrivatePlace && !mayBeSeenByOthers(bundle: step.bundle)
                summaries.append(StepSummary(
                    action: .type(text, into: fieldName, isFromRequest: fromRequest, isPrivate: isPrivate),
                    app: step.appName, window: step.windowTitle
                ))
                // Typing into a newly created item keeps the item open for a following line or Return.
            case .pressReturn:
                summaries.append(StepSummary(action: .press("Return"), app: step.appName, window: step.windowTitle))
                if previousCreation == .newReminderToTitle || previousCreation == .newEventToTitle {
                    previousCreation = nil
                }
            case .selectRow(let name):
                summaries.append(StepSummary(action: .select(name), app: step.appName, window: step.windowTitle))
                previousCreation = nil
            case .menu(let section, let item):
                summaries.append(StepSummary(action: .press("\(section) > \(item)"), app: step.appName, window: step.windowTitle))
                previousCreation = nil
            case .other:
                return .ineligible("Unsupported step in a list.")
            }
        }
        return .list(summaries, reasons: reasons)
    }

    /// Section 2 exception: renaming ONE existing item in Finder asks once before typing:
    /// "Rename “plan.txt” to “trip.txt”?" covering Return (start rename) + type + Return (commit).
    package static func evaluateRename(
        from oldName: String, to newName: String, parentFolder: URL?,
        bundle: String, appName: String, windowTitle: String,
        appleSigned: Bool, windowClear: Bool, selectedCount: Int,
        hasOpenNameEditor: Bool
    ) -> Plan {
        guard bundle == "com.apple.finder", appleSigned, windowClear,
              selectedCount == 1, !hasOpenNameEditor,
              !oldName.isEmpty, oldName != newName,
              validRenameTarget(newName) else {
            return .ineligible("Rename requires one selected Finder item and a valid new name.")
        }
        if let parentFolder {
            guard MadeFolder.isFree(parentFolder.appending(path: newName)) else {
                return .ineligible("A file or folder with that name already exists.")
            }
        }
        return .rename(from: oldName, to: newName, app: appName, window: windowTitle)
    }

    /// Allows renaming files with extensions (e.g. "trip.txt") while rejecting slashes,
    /// colons, leading dots, whitespace edges, control/bidi chars, and secrets.
    static func validRenameTarget(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 200,
              !name.hasPrefix("."), !name.contains("/"), !name.contains(":"),
              name.first?.isWhitespace == false, name.last?.isWhitespace == false,
              PromptInjectionFilter().redactSecrets(name).redactionCount == 0 else { return false }
        return name.unicodeScalars.allSatisfy {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: false
            default: true
            }
        }
    }

    private static func rejectReason(_ step: CandidateStep, index: Int, previousCreation: CreationPair?) -> String? {
        if case .refuse = step.risk { return "Refused steps cannot be in a list." }
        if step.repeated || step.hasRepeat { return "Repeated steps need their own question." }
        if ActionRisk.isBrowser(step.bundle) { return "Web browser steps cannot be in a list." }
        if ["com.apple.systempreferences", "com.apple.systemsettings"].contains(step.bundle) {
            return "System settings steps cannot be in a list."
        }
        if case .ask(let reason) = step.risk {
            let category = ActionRisk.category(for: reason)
            if category == .send || category == .delete || category == .pay {
                return "Sending, deleting and paying always need their own question."
            }
            let lower = reason.lowercased()
            if lower.contains("password") || lower.contains("code") || lower.contains("payment") ||
                lower.contains("permission") || lower.contains("account") || lower.contains("access") ||
                lower.contains("overwrite") || lower.contains("replace") {
                return "Sensitive or overwriting steps need their own question."
            }
        }
        if let control = step.control {
            if control.web || control.page != nil { return "Web content cannot be in a list." }
            if control.secure || control.sensitiveWord { return "Secure fields cannot be in a list." }
            if control.surface == .dialog { return "Dialog buttons need their own question." }
            if control.role == "AXLink" || control.url != nil { return "Links need their own question." }
            if control.role == "AXCheckBox" { return "Checkboxes need their own question." }
        }
        if step.targetsNewControl {
            guard index > 0, let pair = previousCreation else {
                return "Controls that do not exist yet are allowed only for New Note, New Reminder or New Event."
            }
            guard creationPairMatches(pair, step: step) else {
                return "Step does not match the created control pair."
            }
        }
        switch step.kind {
        case .createItem(let pair, _):
            guard pairAllowed(pair, bundle: step.bundle) else { return "Unexpected app for created item." }
            return nil
        case .type(let text, _, let replaces):
            if replaces { return "Replacing text cannot be in a list." }
            guard RequestGuard.allows(text),
                  PromptInjectionFilter().redactSecrets(text).redactionCount == 0,
                  text.utf16.count <= 2048 else {
                return "Secrets or long text cannot be in a list."
            }
            return nil
        case .pressReturn:
            guard ["com.apple.Notes", "com.apple.reminders", "com.apple.iCal", "com.apple.TextEdit"].contains(step.bundle) else {
                return "Return in this app needs its own question."
            }
            return nil
        case .selectRow:
            guard QuietRowSelection.quietApps.contains(step.bundle) else {
                return "Selecting a row in this app needs its own question."
            }
            return nil
        case .menu, .other:
            return "Only listed safe step kinds may be grouped."
        }
    }

    private static func pairAllowed(_ pair: CreationPair, bundle: String) -> Bool {
        switch pair {
        case .newNoteToBody: bundle == "com.apple.Notes"
        case .newReminderToTitle: bundle == "com.apple.reminders"
        case .newEventToTitle: bundle == "com.apple.iCal"
        }
    }

    private static func creationPairMatches(_ pair: CreationPair, step: CandidateStep) -> Bool {
        guard pairAllowed(pair, bundle: step.bundle) else { return false }
        switch (pair, step.kind) {
        case (.newNoteToBody, .type(_, _, false)), (.newNoteToBody, .pressReturn),
             (.newReminderToTitle, .type(_, _, false)), (.newReminderToTitle, .pressReturn),
             (.newEventToTitle, .type(_, _, false)), (.newEventToTitle, .pressReturn):
            return true
        default:
            return false
        }
    }
}

/// Active, time-bounded, state-checked grant for ONE approved list (or Finder rename).
/// Rechecks app process, window, document, control, selection, text and risk before
/// every single step. Any difference, Stop, Esc×2, takeover or uncertain result voids the rest.
@MainActor
final class StepListGrant {
    struct ExpectedStep: Equatable, Sendable {
        let label: String
        let kind: String
        let text: String?
        let keys: String?
        /// Exact expected state before this step runs.
        let expectedState: StepListApproval.StateSnapshot
        /// Allowed risk reasons that were explicitly shown on the approval card.
        let shownReasons: Set<String>
        /// True when the previous step must have created one new, empty, focused field in the same window.
        let expectsNewEmptyFocusedField: Bool

        init(
            label: String, kind: String, text: String? = nil, keys: String? = nil,
            expectedState: StepListApproval.StateSnapshot,
            shownReasons: Set<String> = [],
            expectsNewEmptyFocusedField: Bool = false
        ) {
            self.label = label
            self.kind = kind
            self.text = text
            self.keys = keys
            self.expectedState = expectedState
            self.shownReasons = shownReasons
            self.expectsNewEmptyFocusedField = expectsNewEmptyFocusedField
        }
    }

    enum RecheckResult: Equatable, Sendable {
        case approved(index: Int, total: Int)
        case voided(String)
    }

    let taskID: UUID
    let approvedAt: ContinuousClock.Instant
    let firstStepDeadline: ContinuousClock.Instant
    let totalDeadline: ContinuousClock.Instant
    private(set) var steps: [ExpectedStep]
    private(set) var cursor = 0
    private(set) var completedLabels: [String] = []
    private(set) var isVoid = false

    init(taskID: UUID, steps: [ExpectedStep], approvedAt: ContinuousClock.Instant = .now) {
        self.taskID = taskID
        self.steps = steps
        self.approvedAt = approvedAt
        self.firstStepDeadline = approvedAt + .seconds(30)
        self.totalDeadline = approvedAt + .seconds(90)
    }

    var isFinished: Bool { isVoid || cursor >= steps.count }

    /// Rechecks every required invariant right before executing step `cursor`.
    /// On any mismatch, voids the remaining steps and reports exactly what was done.
    func consumeStep(
        taskID: UUID, kind: String, text: String?, keys: String?,
        currentState: StepListApproval.StateSnapshot,
        currentRisk: ActionRisk,
        newFieldIsSingleEmptyFocused: Bool = false,
        authorityActive: Bool = true,
        now: ContinuousClock.Instant = .now
    ) -> RecheckResult {
        guard !isVoid, cursor < steps.count else {
            return .voided(summary("No approved steps remain."))
        }
        guard authorityActive, taskID == self.taskID else {
            return voidWith("The task stopped or changed.")
        }
        if cursor == 0, now > firstStepDeadline {
            return voidWith("The 30-second window to start the approved steps expired.")
        }
        guard now <= totalDeadline else {
            return voidWith("The 90-second limit for the approved steps expired.")
        }
        let expected = steps[cursor]
        guard expected.kind == kind, expected.text == text, expected.keys == keys else {
            return voidWith("The next step did not match what you approved.")
        }
        // Recheck pid, bundle, window, document, selection.
        guard currentState.pid == expected.expectedState.pid,
              currentState.bundle == expected.expectedState.bundle,
              currentState.windowID == expected.expectedState.windowID,
              currentState.document == expected.expectedState.document,
              currentState.selection == expected.expectedState.selection else {
            return voidWith("The window, document or selection changed.")
        }
        if expected.expectsNewEmptyFocusedField {
            guard newFieldIsSingleEmptyFocused, currentState.currentText == "" else {
                return voidWith("Expected one new, empty, focused field in the same window.")
            }
        } else {
            if let expRole = expected.expectedState.controlRole, currentState.controlRole != expRole {
                return voidWith("The target control changed.")
            }
            if let expName = expected.expectedState.controlName, currentState.controlName != expName {
                return voidWith("The target control name changed.")
            }
            if let expText = expected.expectedState.currentText, currentState.currentText != expText {
                return voidWith("The text in the field changed.")
            }
        }
        // Recheck risk: any refusal or any NEW reason not shown on the card voids the rest.
        switch currentRisk {
        case .refuse(let reason):
            return voidWith(reason)
        case .ask(let reason):
            guard expected.shownReasons.contains(reason) else {
                return voidWith("A new risk appeared: \(reason)")
            }
        case .run:
            break
        }
        let index = cursor
        cursor += 1
        return .approved(index: index, total: steps.count)
    }

    /// Record the outcome of the step just run. Any uncertain or failed result voids the rest.
    func recordOutcome(verified: Bool, certainty: DispatchCertainty) -> String? {
        guard cursor > 0, cursor <= steps.count else { return nil }
        let label = steps[cursor - 1].label
        if verified || certainty == .dispatched {
            completedLabels.append(label)
            return nil
        }
        isVoid = true
        return summary("The result of “\(label)” could not be confirmed, so the remaining steps were cancelled.")
    }

    /// Explicitly void remaining steps on Stop, Esc×2, takeover or task end.
    func void(reason: String) -> String {
        isVoid = true
        return summary(reason)
    }

    private func voidWith(_ reason: String) -> RecheckResult {
        isVoid = true
        return .voided(summary(reason))
    }

    func summary(_ reason: String) -> String {
        if completedLabels.isEmpty {
            return "No steps were run. \(reason)"
        }
        let done = completedLabels.joined(separator: ", ")
        return "Done (\(completedLabels.count) of \(steps.count)): \(done). Remaining steps were cancelled. \(reason)"
    }
}
