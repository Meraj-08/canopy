import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy

struct OnboardingStateTests {
    /// A settings store of its own, removed afterwards. Never the user's.
    private func withStore(_ body: (OnboardingStore, UserDefaults) throws -> Void) throws {
        let name = "canopy.tests.onboarding.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(OnboardingStore(defaults: defaults), defaults)
    }

    @Test(arguments: OnboardingStep.allCases)
    func quittingAtAStepComesBackThere(step: OnboardingStep) throws {
        try withStore { store, _ in
            #expect(store.load() == .nothing)
            var state = OnboardingState()
            while state.step != step { state.next() }
            #expect(store.save(state))
            guard case .state(let loaded) = store.load() else { Issue.record("not saved"); return }
            #expect(loaded.step == step)
            #expect(loaded.opensAtLaunch)
        }
    }

    @Test func finishedOrSkippedNeverOpensByItselfAgain() throws {
        for end in [OnboardingState.Ending.finished, .skipped] {
            try withStore { store, _ in
                var state = OnboardingState()
                if end == .finished { state.finish() } else { state.skip() }
                #expect(store.save(state))
                #expect(store.load() == .state(state))
                #expect(!state.opensAtLaunch)
                #expect(state.ending == end)
                // Looking again, moving about and closing half way changes nothing.
                state.showAgain()
                #expect(state.step == .welcome)
                state.next()
                state.back()
                #expect(!state.opensAtLaunch)
                state.skip()
                #expect(state.ending == end)
            }
        }
    }

    @Test func reopeningForMacOSComesBackOnce() {
        var state = OnboardingState()
        state.finish()
        state.showAgain()
        state.go(to: .permissions)
        state.willReopen()
        #expect(state.opensAtLaunch)
        #expect(state.step == .permissions)
        state.didOpen()
        #expect(!state.opensAtLaunch)
    }

    @Test func stepsStopAtBothEnds() {
        var state = OnboardingState()
        state.back()
        #expect(state.step == .welcome)
        for _ in 0..<9 { state.next() }
        #expect(state.step == .firstTask)
        #expect(state.ending == nil)
    }

    @Test func unreadableOrNewerSettingsAreLeftAlone() throws {
        for value in [Data("not json".utf8), Data(#"{"version":2,"state":{"step":1,"returnsOnce":false}}"#.utf8)] {
            try withStore { store, defaults in
                defaults.set(value, forKey: OnboardingStore.key)
                #expect(store.load() == .unreadable)
                #expect(!store.save(OnboardingState()))
                #expect(defaults.data(forKey: OnboardingStore.key) == value)
            }
        }
    }

    @Test func earlierSetupsKeepTheirPlace() {
        typealias Earlier = OnboardingState.Earlier
        #expect(OnboardingState(earlier: Earlier()).opensAtLaunch)
        #expect(!OnboardingState(earlier: Earlier(completed: true, openPage: "share")).opensAtLaunch)
        #expect(!OnboardingState(earlier: Earlier(usedBefore: true)).opensAtLaunch)
        let places: [(String, OnboardingStep)] = [("agent", .model), ("share", .model), ("permissions", .permissions),
                                                  ("voice", .firstTask), ("practice", .firstTask), ("other", .welcome)]
        for (page, step) in places {
            let state = OnboardingState(earlier: Earlier(openPage: page, usedBefore: true))
            #expect(state.step == step)
            #expect(state.opensAtLaunch)
        }
    }
}

struct OnboardingWordsTests {
    private let choice = Example.plan("codex", "ChatGPT plan (Codex)", "OpenAI", .signedIn)

    @Test func firstTaskDefaultsToActAndNeedsTextBeforeStart() {
        var draft = OnboardingDraft()
        #expect(draft.mode == .act)
        #expect(draft.text.isEmpty)
        #expect(draft.request(hasModel: true) == nil)
        draft.text = "  \n"
        #expect(draft.request(hasModel: false) == nil)
        draft.text = " Open Finder "
        #expect(draft.request(hasModel: true) == .init(text: "Open Finder", mode: .act))
        draft.mode = .guide
        #expect(draft.request(hasModel: true)?.mode == .guide)
        #expect(draft.request(hasModel: false)?.mode == .act)
        #expect(OnboardingDraft(.act).request(hasModel: true) == .act)
        #expect(OnboardingDraft(.guide).request(hasModel: true) == .guide)
    }

    @Test func awaitingStopConfirmationRemainsInProgress() {
        var task = OnboardingTask(phase: .task(Example.task(.working)))
        #expect(task.isRunning)
        task.phase = .task(Example.task(.ended(.stopped)))
        #expect(!task.isRunning)
    }

    @Test func claudePlanIsNeverOffered() {
        let plan = Example.plan("claude-code", "Claude", "Anthropic", .signedIn)
        let key = Example.claudeKey(.keySaved)
        let models = OnboardingModels(search: .found([plan, key]), asking: plan.id)
        #expect(models.choices.map(\.id) == [key.id])
        #expect(models.askingChoice == nil)
        #expect(OnboardingModels(search: .found([plan])).visibleSearch == .nothingFound)
    }

    @Test func claudeKeyEnablesContinueOnlyAfterReplyAndIsNeverRecommended() {
        var models = OnboardingModels()
        for state in [ModelState.keySaved, .checking, .working] {
            let key = Example.claudeKey(state)
            models.search = .found([key])
            #expect(models.choices.first?.row.state == state)
            #expect(models.choices.first?.row.recommended == nil)
            #expect(models.checking?.id == (state == .checking ? key.id : nil))
            #expect(models.working?.id == (state == .working ? key.id : nil))
            #expect(models.continueTitle == (state == .working ? "Continue" : "Continue without a model"))
        }
    }

    @Test func onlyACheckedResultSaysDone() {
        let task = Example.task(.idle)
        let ends: [TaskEnd] = [.sentNotChecked, .partly, .mayHaveChanged, .notPossible("No."), .question("Which?"), .stopped,
                               .takenOver, .paused(until: Date()), .needsWholeRequest(pending: "wait for me")]
        for end in ends {
            let result = OnboardingResult(task, end: end)
            #expect(!result.isDone)
            #expect(!result.title.contains("Done"))
            #expect(result.look != .done)
        }
        #expect(OnboardingResult(task, end: .checked("Typed.")).isDone)
    }

    @Test func aPlanThatCannotBeConfirmedOffersNoUse() {
        let problem = OnboardingProblem(.chargesUnclear(canAccept: false), with: choice)
        #expect(problem.choices.map(\.action) == [.chooseAnother])
    }

    @Test func noProblemMovesToAnotherModelOrAgreesByItself() {
        let blockers: [Blocker] = [.signedOut, .planUsedUp(resets: nil), .badKey, .chargesUnclear(canAccept: true),
                                   .modelRetired("GPT-4"), .priceUnknown, .offline, .slow, .localServerOff, .busy]
        for blocker in blockers {
            let problem = OnboardingProblem(blocker, with: choice)
            #expect(!problem.choices.isEmpty)
            for option in problem.choices {
                if case .use = option.action { Issue.record("\(blocker) agrees without the sheet") }
            }
        }
    }

    @Test func aFailedCheckNeedsARealReason() {
        var models = OnboardingModels(search: .found([choice]), failed: "codex")
        #expect(models.problem == nil)
        models.search = .found([Example.plan("codex", "ChatGPT plan (Codex)", "OpenAI", .blocked(.offline))])
        #expect(models.problem?.title == "You’re offline")
    }
}

/// Pictures for review, and proof that every state draws.
@MainActor
struct OnboardingPictureTests {
    private func picture(_ name: String, _ screen: OnboardingScreen, draft: OnboardingRequest? = nil,
                         looks: [RenderSupport.Look] = RenderSupport.Look.both) throws {
        let view = OnboardingFlow(screen: screen, draft: draft) { _ in }
        for image in try RenderSupport.pictures(name, of: view, size: Theme.Size.onboarding, looks: looks) {
            #expect(RenderSupport.colourCount(image) > 20)
        }
    }

    private func model(_ models: OnboardingModels) -> OnboardingScreen { .init(step: .model, models: models) }
    private func task(_ task: OnboardingTask) -> OnboardingScreen { .init(step: .firstTask, task: task) }

    @Test func welcome() throws {
        try picture("1-welcome", .init(), looks: [.light, .dark, .init(highContrast: true, reduceTransparency: true)])
    }

    @Test func modelViewportEndsBetweenRows() {
        let edges: [CGFloat] = [100, 155, 220]
        #expect(ModelRowEdges.viewport(180, edges: edges) == 155)
        #expect(ModelRowEdges.viewport(155, edges: edges) == 155)
        #expect(ModelRowEdges.viewport(240, edges: edges) == 240)
        #expect(ModelRowEdges.viewport(80, edges: edges) == 80)
    }

    @Test func planShowsTheModelBeingChecked() throws {
        let models = OnboardingModels(search: .found(Example.choices(codex: .checking)))
        let choice = try #require(models.checking)
        #expect(choice.displayName.contains(choice.modelName))
        #expect(choice.displayName.contains(choice.row.name))
    }

    @Test func modelStates() throws {
        try picture("2-model", model(.init(search: .found(Example.choices))))
        try picture("2-model-looking", model(.init()))
        try picture("2-model-nothing-found", model(.init(search: .nothingFound)))
        try picture("2-model-could-not-look", model(.init(search: .couldNotLook)))
        try picture("2-model-checking", model(.init(search: .found(Example.choices(codex: .checking)))))
        try picture("2-model-working", model(.init(search: .found(Example.choices(codex: .working)))))
        try picture("2-claude-key-working", model(.init(search: .found([Example.claudeKey(.working)]))))
        try picture("2-model-failed", model(.init(search: .found(Example.choices(codex: .blocked(.offline))), failed: "codex")))
    }

    @Test func agreement() throws {
        for (name, charge) in [("2-sheet", nil), ("2-sheet-plan", Example.charge)] {
            var choice = Example.choices[0]
            choice.charge = charge
            try RenderSupport.pictures(name, of: OnboardingAgreement(choice: choice) { _ in })
        }
    }

    @Test func permissionStates() throws {
        func screen(_ accessibility: OnboardingPermission, _ recording: OnboardingPermission) -> OnboardingScreen {
            .init(step: .permissions, permissions: .init(accessibility: accessibility, screenRecording: recording))
        }
        try picture("3-permissions", screen(.missing, .missing))
        try picture("3-permissions-waiting", screen(.waiting, .missing))
        try picture("3-permissions-recording-waiting", screen(.allowed, .waiting))
        try picture("3-permissions-some-apps", screen(.chosenAppsOnly, .allowed))
        try picture("3-permissions-reopen", screen(.allowed, .needsReopen))
        try picture("3-permissions-older-copy", screen(.olderCopy, .missing))
        try picture("3-permissions-allowed", screen(.allowed, .allowed))
    }

    @Test func firstTaskStates() throws {
        try picture("4-task", task(.init()))
        try picture("4-task-shortcut", .init(step: .firstTask, registeredShortcut: .controlOptionSpace))
        try picture("4-task-picked", task(.init()), draft: .act)
        try picture("4-task-hindi", task(.init()), draft: .init(text: Example.hindi, mode: .guide))
        try picture("4-task-no-model", task(.init(hasModel: false)))
        try picture("4-task-no-accessibility", task(.init(hasAccessibility: false)))
        try picture("4-task-pointer", task(.init(phase: .askingPointer)))
        try picture("4-task-input-waiting", task(.init(phase: .inputMonitoring(.waiting))))
        try picture("4-task-input-monitoring", task(.init(phase: .inputMonitoring(.needsReopen))))
        try picture("4-task-running", task(.init(phase: .task(Example.task(.working)))))
        try picture("4-task-done", task(.init(phase: .task(Example.task(.ended(.checked("The line is in a new TextEdit document.")))))))
        let failed = TaskView(request: OnboardingRequest.act.text, app: "TextEdit", steps: [
            TaskStepItem(id: 1, text: "Open TextEdit", mark: .failed)
        ], state: .ended(.notPossible("TextEdit didn’t open. Nothing was typed.")))
        try picture("4-task-failed", task(.init(phase: .task(failed))))
        try picture("4-task-not-done", task(.init(phase: .task(Example.task(.ended(.sentNotChecked), last: .sent)))))
    }

    @Test(arguments: [false, true])
    func lastModelClearsFooter(checking: Bool) throws {
        let choices = Example.choices(codex: checking ? .checking : .signedIn)
        let last = try #require(choices.last)
        let screen = model(.init(search: .found(choices)))
        let view = ScrollViewReader { proxy in
            OnboardingFlow(screen: screen) { _ in }
                .onAppear { proxy.scrollTo(last.id, anchor: .top) }
        }
        let name = checking ? "2-model-checking-last-row" : "2-model-last-row"
        try RenderSupport.pictures(name, of: view, size: Theme.Size.onboarding)
    }

    @Test func longNamesKeepTheirButtons() throws {
        let local = ["Qwen3-VL 235B A22B Thinking with LM Studio", "मेरे मैक पर चलने वाला हिंदी मॉडल"]
        let models = OnboardingModels(search: .found(local.enumerated().map { index, name in
            OnboardingChoice(row: ModelRow(id: "local-\(index)", name: name,
                                           state: index == 0 ? .found : .notRunning), kind: .local)
        }))
        #expect(models.companiesToAsk.isEmpty)
        try picture("2-model-long-names", model(models))
    }
}

/// Example data. It lives here and nowhere in the app.
private enum Example {
    static let hindi = "टेक्स्टएडिट में एक नया दस्तावेज़ खोलो और उसमें लिखो कि कल सुबह दस बजे की बैठक अब शाम पाँच बजे होगी, फिर मुझे दिखाओ"
    static let charge = "This uses your OpenAI plan. If extra charges are turned on in your account, tasks can cost extra, and Canopy can’t check or limit that."

    static func plan(_ id: String, _ name: String, _ company: String, _ state: ModelState, recommended: String? = nil,
                     model: String? = nil) -> OnboardingChoice {
        .init(row: ModelRow(id: id, name: name, company: company, state: state, recommended: recommended), kind: .plan, model: model)
    }

    static func claudeKey(_ state: ModelState) -> OnboardingChoice {
        .init(row: ModelRow(id: "anthropic-api", name: "Claude", company: "Anthropic",
                            state: state, recommended: "Saved"), kind: .key)
    }

    static func choices(codex: ModelState) -> [OnboardingChoice] {
        [plan("codex", "ChatGPT plan (Codex)", "OpenAI", codex, recommended: codex == .signedIn ? "already signed in" : nil,
              model: "GPT-6.2 Sol"),
         plan("gemini", "Gemini plan (Antigravity)", "Google", .found),
         plan("grok", "Grok plan", "xAI", .notInstalled),
         .init(row: ModelRow(id: "ollama", name: "Qwen3-VL 8B with Ollama", state: .notRunning), kind: .local),
         .init(row: ModelRow(id: "claude", name: "Claude", company: "Anthropic", state: .found), kind: .key),
         .init(row: ModelRow(id: "key", name: "Use an API key", state: .found), kind: .key)]
    }
    static let choices = choices(codex: .signedIn)

    static func task(_ state: TaskState, last: StepMark? = nil) -> TaskView {
        let ended = if case .ended = state { true } else { false }
        return TaskView(request: OnboardingRequest.act.text, app: "TextEdit", steps: [
            TaskStepItem(id: 1, text: "Opened TextEdit with a new document", mark: .checked),
            TaskStepItem(id: 2, text: ended ? "Typed “Hello from Pip”" : "Typing “Hello from Pip”", mark: last ?? (ended ? .checked : .working))
        ], state: state)
    }
}
