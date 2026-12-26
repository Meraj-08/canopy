import Foundation
import Testing
@testable import CanopyBrainClient

/// Section 7 (one approval for 2..5 visible steps) and Section 2 (single upfront
/// rename approval in Finder).
@MainActor
struct StepListApprovalTests {
    private func noteStep(kind: StepListApproval.CandidateStep.Kind, risk: ActionRisk = .run,
                          control: RiskControl? = nil, targetsNew: Bool = false) -> StepListApproval.CandidateStep {
        StepListApproval.CandidateStep(
            kind: kind, bundle: "com.apple.Notes", appName: "Notes", windowTitle: "Lab",
            control: control, risk: risk, targetsNewControl: targetsNew, isPrivatePlace: false
        )
    }

    @Test func newNoteAndNewReminderListsAreApprovedAsOneQuestion() {
        let notePlan = StepListApproval.evaluateList([
            noteStep(kind: .createItem(.newNoteToBody, label: "New Note")),
            noteStep(kind: .type(text: "Groceries", fieldName: "Note", replaces: false),
                     risk: .ask("Others may see this text as soon as it is typed."), targetsNew: true),
            noteStep(kind: .pressReturn, risk: .ask("Return can insert a new line or submit."), targetsNew: true),
            noteStep(kind: .type(text: "milk", fieldName: "Note", replaces: false),
                     risk: .ask("Others may see this text as soon as it is typed."), targetsNew: true)
        ], appleSigned: true, windowClear: true, userRequest: "Create a note titled Groceries with milk")

        if case .list(let steps, _) = notePlan {
            #expect(steps.count == 4)
            if case .type(let text, _, let fromRequest, let isPrivate) = steps[1].action {
                #expect(text == "Groceries" && fromRequest && !isPrivate)
            } else { Issue.record("Expected type step") }
        } else {
            Issue.record("Expected eligible list, got \(notePlan)")
        }

        // Text not in user request is marked Written by Canopy (isFromRequest == false).
        let generatedPlan = StepListApproval.evaluateList([
            StepListApproval.CandidateStep(
                kind: .createItem(.newReminderToTitle, label: "New Reminder"),
                bundle: "com.apple.reminders", appName: "Reminders", windowTitle: "Errands"
            ),
            StepListApproval.CandidateStep(
                kind: .type(text: "Suggested item", fieldName: "Title", replaces: false),
                bundle: "com.apple.reminders", appName: "Reminders", windowTitle: "Errands",
                risk: .ask("Others may see this text as soon as it is typed."), targetsNewControl: true
            ),
            StepListApproval.CandidateStep(
                kind: .pressReturn, bundle: "com.apple.reminders", appName: "Reminders", windowTitle: "Errands",
                risk: .ask("Return can insert a new line or submit."), targetsNewControl: true
            )
        ], appleSigned: true, windowClear: true, userRequest: "Add a reminder for soap")

        if case .list(let steps, _) = generatedPlan {
            if case .type(_, _, let fromRequest, let isPrivate) = steps[1].action {
                #expect(!fromRequest && !isPrivate)
            } else { Issue.record("Expected type step") }
        } else {
            Issue.record("Expected eligible reminder list")
        }
    }

    @Test func forbiddenStepsAreNeverAllowedInAList() {
        let base = noteStep(kind: .createItem(.newNoteToBody, label: "New Note"))
        let goodType = noteStep(kind: .type(text: "milk", fieldName: "Note", replaces: false), targetsNew: true)

        // 1 step or > 5 steps rejected.
        if case .ineligible = StepListApproval.evaluateList([base], appleSigned: true, windowClear: true, userRequest: "x") {}
        else { Issue.record("1 step must be ineligible") }
        if case .ineligible = StepListApproval.evaluateList([base, goodType, goodType, goodType, goodType, goodType],
                                                            appleSigned: true, windowClear: true, userRequest: "x") {}
        else { Issue.record("6 steps must be ineligible") }

        // Send, delete, pay, passwords/secrets, links, checkboxes, dialogs, web, replacing, repeats all rejected.
        let badSteps: [StepListApproval.CandidateStep] = [
            noteStep(kind: .type(text: "hi", fieldName: "Note", replaces: false), risk: .ask("This may send or publish something."), targetsNew: true),
            noteStep(kind: .type(text: "hi", fieldName: "Note", replaces: false), risk: .ask("This may delete or discard something."), targetsNew: true),
            noteStep(kind: .type(text: "hi", fieldName: "Note", replaces: false), risk: .ask("This may spend or move money."), targetsNew: true),
            noteStep(kind: .type(text: "sk-ant-api03-" + String(repeating: "Ab3", count: 30), fieldName: "Note", replaces: false), targetsNew: true),
            noteStep(kind: .type(text: "hi", fieldName: "Note", replaces: true), targetsNew: true),
            StepListApproval.CandidateStep(kind: .type(text: "hi", fieldName: "Name", replaces: false),
                                           bundle: "com.apple.Safari", appName: "Safari", windowTitle: "Contact",
                                           control: RiskControl(role: "AXTextField", label: "Name", bundle: "com.apple.Safari", web: true)),
            noteStep(kind: .type(text: "hi", fieldName: "Note", replaces: false),
                     control: RiskControl(role: "AXCheckBox", label: "Pack", bundle: "com.apple.reminders")),
            noteStep(kind: .type(text: "hi", fieldName: "Note", replaces: false),
                     control: RiskControl(role: "AXLink", label: "Schedule", bundle: "com.apple.Safari", url: "https://a.test/#x")),
            noteStep(kind: .type(text: "hi", fieldName: "Note", replaces: false),
                     control: RiskControl(role: "AXButton", label: "OK", bundle: "com.apple.Notes", surface: .dialog)),
            StepListApproval.CandidateStep(kind: .type(text: "hi", fieldName: "Note", replaces: false),
                                           bundle: "com.apple.Notes", appName: "Notes", windowTitle: "Lab", repeated: true, targetsNewControl: true)
        ]
        for (i, bad) in badSteps.enumerated() {
            if case .ineligible = StepListApproval.evaluateList([base, bad], appleSigned: true, windowClear: true, userRequest: "hi") {}
            else { Issue.record("Forbidden step \(i) must be ineligible") }
        }

        // Control that does not exist yet WITHOUT a valid creation pair is rejected.
        let orphanNew = noteStep(kind: .type(text: "milk", fieldName: "Note", replaces: false), targetsNew: true)
        let selectRow = noteStep(kind: .selectRow(name: "Trip"))
        if case .ineligible = StepListApproval.evaluateList([selectRow, orphanNew], appleSigned: true, windowClear: true, userRequest: "milk") {}
        else { Issue.record("targetsNewControl after selectRow must be ineligible") }
    }

    @Test func finderRenameAsksOnceBeforeTypingAndRejectsClashes() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "rename-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: dir.appending(path: "plan.txt"))
        try Data("b".utf8).write(to: dir.appending(path: "taken.txt"))

        let ok = StepListApproval.evaluateRename(
            from: "plan.txt", to: "trip.txt", parentFolder: dir,
            bundle: "com.apple.finder", appName: "Finder", windowTitle: "Work",
            appleSigned: true, windowClear: true, selectedCount: 1, hasOpenNameEditor: false
        )
        #expect(ok == .rename(from: "plan.txt", to: "trip.txt", app: "Finder", window: "Work"))

        // Existing target name clashes -> ineligible.
        if case .ineligible = StepListApproval.evaluateRename(
            from: "plan.txt", to: "taken.txt", parentFolder: dir,
            bundle: "com.apple.finder", appName: "Finder", windowTitle: "Work",
            appleSigned: true, windowClear: true, selectedCount: 1, hasOpenNameEditor: false
        ) {} else { Issue.record("Name clash must be ineligible") }

        // Multiple selected items or open editor -> ineligible.
        if case .ineligible = StepListApproval.evaluateRename(
            from: "plan.txt", to: "trip.txt", parentFolder: dir,
            bundle: "com.apple.finder", appName: "Finder", windowTitle: "Work",
            appleSigned: true, windowClear: true, selectedCount: 2, hasOpenNameEditor: false
        ) {} else { Issue.record("Multiple selection must be ineligible") }
    }

    @Test func listGrantRechecksStateDeadlinesAndVoidsOnAnyChange() {
        let taskID = UUID()
        let t0 = ContinuousClock.now
        let s1 = StepListApproval.StateSnapshot(pid: 42, bundle: "com.apple.Notes", windowID: 7,
                                                selection: ["Lab"], controlRole: "AXButton", controlName: "New Note")
        let s2 = StepListApproval.StateSnapshot(pid: 42, bundle: "com.apple.Notes", windowID: 7,
                                                selection: ["Lab"], controlRole: "AXTextArea", controlName: "Note", currentText: "")
        let grant = StepListGrant(taskID: taskID, steps: [
            .init(label: "New Note", kind: "ax_press", expectedState: s1),
            .init(label: "Type Groceries", kind: "type", text: "Groceries", expectedState: s2,
                  shownReasons: ["Others may see this text as soon as it is typed."],
                  expectsNewEmptyFocusedField: true)
        ], approvedAt: t0)

        // Step 1 within 30s passes.
        let r1 = grant.consumeStep(taskID: taskID, kind: "ax_press", text: nil, keys: nil,
                                   currentState: s1, currentRisk: .run, now: t0 + .seconds(5))
        #expect(r1 == .approved(index: 0, total: 2))
        #expect(grant.recordOutcome(verified: true, certainty: .observedEffect) == nil)

        // If selection changed before step 2, remaining steps are voided and step 1 is reported done.
        var moved = s2
        moved.selection = ["Other"]
        let r2 = grant.consumeStep(taskID: taskID, kind: "type", text: "Groceries", keys: nil,
                                   currentState: moved, currentRisk: .ask("Others may see this text as soon as it is typed."),
                                   newFieldIsSingleEmptyFocused: true, now: t0 + .seconds(10))
        if case .voided(let msg) = r2 {
            #expect(msg.contains("Done (1 of 2): New Note"))
        } else {
            Issue.record("Expected voided on changed selection")
        }
        #expect(grant.isVoid)

        // First step past 30s voids immediately.
        let expiredFirst = StepListGrant(taskID: taskID, steps: [.init(label: "New Note", kind: "ax_press", expectedState: s1)], approvedAt: t0)
        if case .voided = expiredFirst.consumeStep(taskID: taskID, kind: "ax_press", text: nil, keys: nil,
                                                   currentState: s1, currentRisk: .run, now: t0 + .seconds(31)) {}
        else { Issue.record("Step 1 after 30s must void") }

        // New unshown risk reason voids.
        let newRiskGrant = StepListGrant(taskID: taskID, steps: [
            .init(label: "Type", kind: "type", text: "x", expectedState: s2, shownReasons: ["Others may see this text as soon as it is typed."])
        ], approvedAt: t0)
        if case .voided = newRiskGrant.consumeStep(taskID: taskID, kind: "type", text: "x", keys: nil,
                                                   currentState: s2, currentRisk: .ask("This looks like a password, code or payment detail."),
                                                   now: t0 + .seconds(2)) {}
        else { Issue.record("Unshown risk reason must void") }
    }
}
