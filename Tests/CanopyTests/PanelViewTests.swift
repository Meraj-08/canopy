import AppKit
import CanopyBrainClient
import CanopyCore
import SwiftUI
import Testing
@testable import Canopy

/// Example data for the pictures. It exists only here, never in the app.
private enum Sample {
    static let online = ModelRow(id: "a", name: "GPT-6 Luna", company: "OpenAI", state: .working)
    static let local = ModelRow(id: "b", name: "Qwen 3 8B", state: .working)
    static let steps = [TaskStepItem(id: 1, text: "Opened Finder", mark: .checked),
                        TaskStepItem(id: 2, text: "Made a new folder", mark: .checked),
                        TaskStepItem(id: 3, text: "Typing \u{201C}Receipts\u{201D}", mark: .working)]
    static let mixed = [TaskStepItem(id: 1, text: "Opened Finder", mark: .checked),
                        TaskStepItem(id: 2, text: "Pressed New Folder", mark: .sent),
                        TaskStepItem(id: 3, text: "Typed \u{201C}Receipts\u{201D}", mark: .unsure),
                        TaskStepItem(id: 4, text: "Move the PDF files", mark: .skipped),
                        TaskStepItem(id: 5, text: "Open the folder", mark: .failed)]
    static let done = [TaskStepItem(id: 1, text: "Opened Finder", mark: .checked),
                       TaskStepItem(id: 2, text: "Made a new folder", mark: .checked),
                       TaskStepItem(id: 3, text: "Named it \u{201C}Receipts\u{201D}", mark: .checked)]
    static let sent = [TaskStepItem(id: 1, text: "Opened Finder", mark: .checked),
                       TaskStepItem(id: 2, text: "Pressed New Folder", mark: .sent),
                       TaskStepItem(id: 3, text: "Typed \u{201C}Receipts\u{201D}", mark: .sent)]

    static func task(_ state: TaskState, _ steps: [TaskStepItem] = done, blocker: Blocker? = nil, undo: Bool = false,
                     usedModel: Bool = true) -> PanelState {
        PanelState(task: TaskView(request: "Create a folder named Receipts", app: "Finder", started: Date(timeIntervalSinceNow: -12.4),
                                  steps: steps, state: state, blocker: blocker, canUndo: undo, usedModel: usedModel),
                   model: online, savedRecipients: saved(online), canSpeak: true)
    }

    static func idle(_ blocker: Blocker? = nil, model: ModelRow? = online, app: String? = "Notes") -> PanelState {
        PanelState(task: TaskView(app: app, blocker: blocker), model: model, localModel: local,
                   savedRecipients: saved(model), canSpeak: true)
    }

    /// The sample's saved companies. A missing model is unknown, not an empty grant.
    static func saved(_ model: ModelRow?) -> SavedRecipients? {
        guard let model else { return nil }
        if let company = model.company, !company.isEmpty {
            return SavedRecipients(main: .company(company))
        }
        return SavedRecipients(main: .onThisMac)
    }

    static let ends: [(String, PanelState)] = [
        ("checked", task(.ended(.checked("The folder \u{201C}Receipts\u{201D} is on your Desktop.")), undo: true)),
        ("checked-no-model", task(.ended(.checked("Finder is open.")), [done[0]], usedModel: false)),
        ("sent-not-checked", task(.ended(.sentNotChecked), sent)),
        ("partly", task(.ended(.partly), mixed)),
        ("may-have-changed", task(.ended(.mayHaveChanged), [done[0], mixed[2]])),
        ("not-possible", task(.ended(.notPossible("Finder has no window where a folder can be made.")), [done[0], mixed[4]])),
        ("question", task(.ended(.question("Which month, April or May?")), [])),
        ("stopped", task(.ended(.stopped), [done[0], done[1], mixed[2]])),
        ("taken-over", task(.ended(.takenOver), [done[0], done[1]])),
        ("paused", task(.ended(.paused(until: Date(timeIntervalSinceNow: 1700))), [done[0], done[1]])),
        ("needs-whole-request", task(.ended(.needsWholeRequest(pending: "wait for my confirmation")), [done[0]]))
    ]

    static let blockers: [(String, Blocker)] = [
        ("no-model", .noModel), ("model-retired", .modelRetired("GPT-6 Luna")), ("signed-out", .signedOut),
        ("plan-used-up", .planUsedUp(resets: nil)), ("bad-key", .badKey),
        ("charges-can-accept", .chargesUnclear(canAccept: true)), ("charges-grok", .chargesUnclear(canAccept: false)),
        ("offline", .offline), ("slow", .slow), ("local-server-off", .localServerOff), ("spending-limit", .spendingLimit(2)),
        ("price-unknown", .priceUnknown), ("no-accessibility", .noAccessibility), ("permission-lost", .permissionLost),
        ("no-screen-recording", .noScreenRecording), ("names-and-text", .needsNamesAndText), ("no-window", .noWindow),
        ("unreadable-window", .unreadableWindow), ("window-too-big", .windowTooBig), ("password", .passwordOnScreen),
        ("secret", .secretOnScreen), ("secret-in-request", .secretInRequest),
        ("human-check", .humanCheck), ("restarted", .helperRestarted(changed: nil)), ("busy", .busy),
        ("needs-pointer", .needsPointer), ("no-input-monitoring", .noInputMonitoring)
    ]

    static let ambiguousApps = PanelAppChoice(
        requested: "Code",
        candidates: ["Visual Studio Code", "CodeRunner", "Xcode", "CodeEdit", "Nova"]
    )!

    /// The state each blocker is most likely seen in.
    static func blocked(_ blocker: Blocker) -> PanelState {
        switch blocker {
        case .noModel: return idle(blocker, model: nil)
        case .slow, .busy: return task(.working, [done[0]], blocker: blocker)
        case .spendingLimit, .passwordOnScreen, .secretOnScreen, .humanCheck:
            return task(.ended(.paused(until: Date(timeIntervalSinceNow: 1700))), [done[0]], blocker: blocker)
        case .secretInRequest: return idle(blocker)
        case .noWindow: return idle(blocker, app: nil)
        case .localServerOff: return idle(blocker, model: local)
        default: return idle(blocker)
        }
    }
}

@MainActor
@Suite(.serialized)
struct PanelViewTests {
    private func panel(_ state: PanelState, _ mode: PipMode = .act, text: String = "") -> some View {
        PipWithPanel(panel: CommandPanel(state: state, mode: .constant(mode), text: .constant(text)) { _ in })
            .padding(36)
            .background(.canopyCanvas)
    }

    private func shoot(_ name: String, _ state: PanelState, _ mode: PipMode = .act, text: String = "",
                       looks: [RenderSupport.Look] = RenderSupport.Look.both) throws {
        for image in try RenderSupport.pictures(name, of: panel(state, mode, text: text), looks: looks) {
            #expect(RenderSupport.colourCount(image) > 20, "\(name) is empty")
            // Pip and the gap take 48 points, the margins 72.
            #expect(image.size.height <= Theme.Size.panelMaxHeight + 120, "\(name) is \(image.size.height) high")
        }
    }

    // MARK: Pictures

    @Test func idle() throws {
        try shoot("idle-act", Sample.idle())
        try shoot("idle-guide", Sample.idle(), .guide)
        try shoot("idle-watch", Sample.idle(model: Sample.local), .watch)
        try shoot("idle-no-window", Sample.idle(app: nil))
        try shoot("idle-no-model", Sample.idle(model: nil))
        var listening = Sample.idle()
        listening.dictation = .listening
        try shoot("idle-listening", listening)
        try shoot("idle-act", Sample.idle(), looks: [.init(highContrast: true, reduceTransparency: true),
                                                     .init(dark: true, highContrast: true, reduceTransparency: true)])
    }

    @Test func running() throws {
        try shoot("running-looking", Sample.task(.looking, []))
        try shoot("running", Sample.task(.working, Sample.steps))
        try shoot("running-sent", Sample.task(.working, Sample.sent + [TaskStepItem(id: 4, text: "Opening the folder", mark: .working)]))
        try shoot("running-correction", Sample.task(.working, Sample.steps), text: "Actually, name it Receipts 2026")
        try shoot("running-asking", Sample.task(.asking, Sample.done))
        var stopping = Sample.task(.working, Sample.steps)
        stopping.stopPending = true
        try shoot("running-stop-pending", stopping)
        let many = (1...24).map { TaskStepItem(id: $0, text: "Moved file \($0) to Receipts", mark: $0 == 24 ? .working : .checked) }
        try shoot("running-long", Sample.task(.working, many))
        // Marks where C1 puts its card. The card itself is not drawn here.
        let state = Sample.task(.asking, Sample.done)
        try RenderSupport.pictures("running-asking-place-for-card", of: PipWithPanel(panel: CommandPanel(
            state: state, mode: .constant(.act), text: .constant("")) { _ in } approval: {
                Text("Approval card goes here (C1)").frame(maxWidth: .infinity, minHeight: 90).border(.gray)
            }).padding(36).background(.canopyCanvas))
    }

    @Test func neutralReply() throws {
        let reply = Sample.task(.ended(.reply("Preview only. No changes were made.")), [])
        try shoot("end-reply", reply)
    }

    @Test func ends() throws {
        for (name, state) in Sample.ends {
            let kept = name == "needs-whole-request" ? "Actually, call it Bills" : ""
            try shoot("end-\(name)", state, text: kept)
        }
    }

    @Test func blockers() throws {
        for (name, blocker) in Sample.blockers {
            let kept = blocker == .secretInRequest ? "Type my code 482193 into Notes" : "Rename these notes by date"
            try shoot("blocked-\(name)", Sample.blocked(blocker), text: kept)
        }
        var voice = Sample.idle()
        voice.liveVoiceAsked = true
        try shoot("blocked-live-voice-unavailable", voice, .guide, text: "Talk me through this")
    }

    @Test func ambiguousAppChooser() throws {
        var state = Sample.idle(model: nil)
        state.ambiguousApp = Sample.ambiguousApps
        try shoot("ambiguous-app", state, text: "open Code")
        var hindi = Sample.idle(model: nil)
        hindi.ambiguousApp = PanelAppChoice(
            requested: "नोट्स",
            candidates: ["Notes", "FieldNotes", "Stickies"]
        )
        try shoot("ambiguous-app-hindi", hindi, text: "नोट्स खोलो")
    }

    @Test func directCommands() throws {
        let images = try RenderSupport.pictures("direct-commands", of: DirectCommandList(fill: { _ in }, close: {})
            .padding(16).frame(width: Theme.Size.panelWidth)
            .canopyPanelSurface(shadow: true).padding(24).background(.canopyCanvas))
        for image in images {
            #expect(RenderSupport.colourCount(image) > 20)
            #expect(image.size.height >= 260, "direct-commands clipped at \(image.size.height)")
        }
    }

    @Test func hindi() throws {
        let request = "मेरे सभी नोट्स को तारीख़ के हिसाब से नाम दो और फिर उन्हें \u{201C}रसीदें दो हज़ार छब्बीस\u{201D} नाम के फ़ोल्डर में रख दो"
        var state = Sample.task(.working, [
            TaskStepItem(id: 1, text: "Notes खोला", mark: .checked),
            TaskStepItem(id: 2, text: "\u{201C}कल सुबह दस बजे की मीटिंग के लिए ज़रूरी काग़ज़ात\u{201D} का नाम बदला", mark: .sent),
            TaskStepItem(id: 3, text: "\u{201C}रसीदें दो हज़ार छब्बीस\u{201D} नाम का फ़ोल्डर बना रहा है", mark: .working)])
        state.task.request = request
        state.task.app = "Notes"
        try shoot("hindi-running", state)
        try shoot("hindi-typed", Sample.idle(), text: request)
        state.task.state = .ended(.needsWholeRequest(pending: "मेरे हाँ कहने तक रुको"))
        try shoot("hindi-needs-whole-request", state, text: "नहीं, सिर्फ़ आज के नोट्स")
    }

    @Test func menuBar() throws {
        func shoot(_ name: String, _ state: PanelState, text: String = "") throws {
            try RenderSupport.pictures("menu-bar-\(name)", of: MenuBarPanel(
                state: state, mode: .constant(.act), text: .constant(text)) { _ in }.background(.canopySurface))
        }
        try shoot("idle", Sample.idle())
        try shoot("running", Sample.task(.working, Sample.steps))
        try shoot("done", Sample.ends[0].1)
        try shoot("no-model", Sample.idle(.noModel, model: nil), text: "Rename these notes by date")
        var ambiguous = Sample.idle(model: nil)
        ambiguous.ambiguousApp = Sample.ambiguousApps
        try shoot("ambiguous-app", ambiguous, text: "open Code")
    }

    @Test func passwordHumanCheckSecretAndSignedOutHideTheTaskField() throws {
        let cases: [(String, Blocker)] = [
            ("blocked-password", .passwordOnScreen),
            ("blocked-human-check", .humanCheck),
            ("blocked-secret", .secretOnScreen),
            ("blocked-signed-out", .signedOut),
        ]
        for (name, blocker) in cases {
            let state = Sample.blocked(blocker)
            let presentation = PanelPresentation(state: state, mode: .act)
            #expect(!presentation.showsComposer)
            #expect(!presentation.composerTakesFocus)
            #expect(!presentation.composerAllowsDefaultAction)
            let labels = presentation.controlLabels
            #expect(!labels.contains("Your request"))
            #expect(!labels.contains("Start"))
            #expect(!labels.contains("Dictate a draft to review before sending"))
            try shoot(name, state, text: "my password is blue horse")
        }
    }

    // MARK: Rules

    @Test func everyBlockerIsPictured() {
        // Adding a case breaks this switch, so it cannot be forgotten above.
        func number(_ blocker: Blocker) -> Int {
            switch blocker {
            case .noModel: 0
            case .signedOut: 1
            case .planUsedUp: 2
            case .badKey: 3
            case .chargesUnclear(let can): can ? 4 : 5
            case .modelRetired: 6
            case .priceUnknown: 7
            case .offline: 8
            case .slow: 9
            case .localServerOff: 10
            case .spendingLimit: 11
            case .noAccessibility: 12
            case .permissionLost: 13
            case .noScreenRecording: 14
            case .needsNamesAndText: 15
            case .noWindow: 16
            case .unreadableWindow: 17
            case .windowTooBig: 18
            case .passwordOnScreen: 19
            case .secretOnScreen: 20
            case .secretInRequest: 21
            case .humanCheck: 22
            case .helperRestarted: 23
            case .busy: 24
            case .needsPointer: 25
            case .noInputMonitoring: 26
            }
        }
        #expect(Set(Sample.blockers.map { number($0.1) }) == Set(0...26))
    }

    @Test func liveVoiceUnavailableUsesWrittenGuideFallback() {
        var state = Sample.idle()
        state.liveVoiceAsked = true
        let message = PanelPresentation(state: state, mode: .guide).blocker
        #expect(message == .liveVoiceGuide)
        #expect(message?.title == "Live voice guiding isn't available right now")
        #expect(message?.choices == [.init("Guide me in writing", .guideInWriting)])
        #expect(state.look(in: .guide) == .blocked)
    }

    @Test func aPendingStopIsNotShownAsStopped() {
        var state = Sample.task(.working, Sample.steps)
        state.stopPending = true
        let presentation = PanelPresentation(state: state, mode: .act)
        #expect(presentation.showsStop)
        #expect(presentation.outcome == nil)
        #expect(state.task.isRunning)
        #expect(state.look(in: .act) == .thinking)
        #expect(state.look(in: .guide) != .stopped)
        let confirmed = Sample.task(.ended(.stopped), Sample.steps)
        #expect(confirmed.look(in: .act) == .stopped)
        #expect(PanelMessage(end: .stopped, task: confirmed.task).title == "Stopped")
    }

    @Test func secretInRequestAndSecretOnScreenAreDistinct() {
        for model in [Sample.online, Sample.local, nil] {
            let state = PanelState(task: TaskView(blocker: .secretInRequest), model: model, localModel: Sample.local)
            let message = PanelMessage(blocker: .secretInRequest, state: state)
            #expect(message.title == "Canopy stopped")
            #expect(message.line == "Your request seems to contain a password, code or card number, so Canopy stopped. \(PanelCopy.typePasswordsYourself)")
            #expect(message.choices == [.init("Edit request", .editRequest)])
            #expect(!message.choices.contains { $0.action == .continueTask })
            #expect(!message.choices.contains { $0.action == .useLocalModel })
            #expect(state.look(in: .act) == .blocked)
        }

        let onScreen = PanelMessage(blocker: .secretOnScreen, state: Sample.idle(.secretOnScreen))
        #expect(onScreen.title == "There's a code or secret in this window")
        #expect(onScreen.line == "Pip sent nothing from it to OpenAI. Close it or move it out of view, then continue.")
        #expect(onScreen.line?.contains("A task may go to") != true)
        #expect(onScreen.choices.map(\.action) == [.continueTask, .useLocalModel])
        var mixed = Sample.idle(.secretOnScreen, model: nil)
        mixed.savedRecipients = SavedRecipients(main: .company("OpenAI"), backup: .unknown)
        let mixedCard = PanelMessage(blocker: .secretOnScreen, state: mixed)
        #expect(mixedCard.line == "Pip sent nothing from it to OpenAI. Close it or move it out of view, then continue.")
        #expect(PanelCopy.recipients(mixed)?.contains("backup model whose company") == true)
        #expect(mixedCard.line != PanelCopy.recipients(mixed))
    }

    @Test func secretOnScreenPicture() throws {
        try shoot("blocked-secret", Sample.idle(.secretOnScreen))
        var mixed = Sample.idle(.secretOnScreen, model: nil)
        mixed.savedRecipients = SavedRecipients(main: .company("OpenAI"), backup: .unknown)
        try shoot("blocked-secret-known-and-unknown", mixed)
    }

    @Test func ambiguousAppChoiceClampsToFivePreservesIndicesAndGuardsLifecycle() {
        #expect(PanelAppChoice(requested: "Code", candidates: []) == nil)
        #expect(PanelAppChoice(requested: "Code", candidates: ["Xcode"]) == nil)
        #expect(PanelAppChoice(requested: "   ", candidates: ["Xcode", "CodeEdit"]) == nil)
        #expect(PanelAppChoice(requested: "Code", candidates: ["Xcode", "xcode", "  "]) == nil)

        // Preserves original zero-based indices even if a blank slot appears before a valid name.
        let clamped = PanelAppChoice(
            requested: "  Code  ",
            candidates: ["App 1", "", "App 2", "App 3", "App 4", "App 5", "App 6"]
        )
        #expect(clamped?.requested == "Code")
        #expect(clamped?.candidates.count == PanelAppChoice.limit)
        #expect(clamped?.options == [
            .init(index: 0, name: "App 1"),
            .init(index: 2, name: "App 2"),
            .init(index: 3, name: "App 3"),
            .init(index: 4, name: "App 4")
        ])

        // Choosing stays disabled while the original task is still running.
        var running = Sample.task(.working, Sample.steps)
        running.ambiguousApp = clamped
        let runningPresentation = PanelPresentation(state: running, mode: .act)
        #expect(runningPresentation.activeAmbiguousApp == clamped)
        #expect(!runningPresentation.canChooseAmbiguousApp)
        #expect(runningPresentation.showsStop)
        #expect(AmbiguousAppFocus.move(from: nil, direction: .down, candidateCount: 4, canChoose: false) == .cancel)

        // Once the task ends, choosing is enabled and Pip waits for an explicit pick.
        var ended = Sample.idle(model: nil)
        ended.ambiguousApp = clamped
        let endedPresentation = PanelPresentation(state: ended, mode: .act)
        #expect(endedPresentation.canChooseAmbiguousApp)
        #expect(ended.look(in: .act) == .waitingApproval)

        // Offline session handoff: dismissal, stale/replaced choice rejection, and exact selection.
        var active: PanelAppChoice? = PanelAppChoice(requested: "Code", candidates: ["Xcode", "CodeEdit"])!
        let firstID = active!.id
        var submitted: [(UUID, Int)] = []
        func dispatch(_ action: PanelAction) -> Bool {
            switch action {
            case .dismissAppChoice(let id):
                guard active?.id == id else { return false }
                active = nil
                return true
            case .chooseApp(let id, let index):
                guard let current = active, current.id == id, current.options.contains(where: { $0.index == index }) else {
                    return false
                }
                active = nil
                submitted.append((id, index))
                return true
            default:
                return false
            }
        }

        // Replacing the choice invalidates the stale ID for both dismissal and selection.
        let replacement = PanelAppChoice(requested: "Notes", candidates: ["Notes", "FieldNotes"])!
        active = replacement
        #expect(!dispatch(.dismissAppChoice(id: firstID)))
        #expect(!dispatch(.chooseApp(id: firstID, index: 0)))
        #expect(active?.id == replacement.id)
        #expect(submitted.isEmpty)

        // Exact selection on the current ID consumes the choice once; a second tap is rejected.
        #expect(dispatch(.chooseApp(id: replacement.id, index: 1)))
        #expect(active == nil)
        #expect(submitted.count == 1 && submitted[0] == (replacement.id, 1))
        #expect(!dispatch(.chooseApp(id: replacement.id, index: 1)))

        // Explicit dismissal clears the current choice without submitting anything.
        let third = PanelAppChoice(requested: "Mail", candidates: ["Mail", "Mimestream"])!
        active = third
        #expect(dispatch(.dismissAppChoice(id: third.id)))
        #expect(active == nil)
        #expect(submitted.count == 1)
    }

    @Test func onlyACheckedEndSaysDoneOrLooksFinished() {
        for (name, state) in Sample.ends {
            guard let end = state.task.end else { Issue.record("no end"); continue }
            let message = PanelMessage(end: end, task: state.task)
            let checked = if case .checked = end { true } else { false }
            #expect((message.title == "Done") == checked, "\(name)")
            #expect((message.tone == .success) == checked, "\(name)")
            #expect((state.look(in: .act) == .done) == checked, "\(name)")
        }
    }

    @Test func aStepStillWorkingAtTheEndMayHaveHappened() {
        let state = Sample.task(.ended(.stopped), Sample.steps)
        #expect(state.task.shownSteps.map(\.mark) == [.checked, .checked, .unsure])
        let line = PanelMessage(end: .stopped, task: state.task).line
        #expect(line == "2 steps were done before you stopped. 1 step may have happened. Pip did not check.")
        #expect(Sample.task(.working, Sample.steps).task.shownSteps.last?.mark == .working)
    }

    @Test func aRefusedCorrectionOffersNoContinue() {
        let state = Sample.ends.last!.1
        let message = PanelMessage(end: state.task.end!, task: state.task)
        #expect(message.title == "This task still has: wait for my confirmation.")
        #expect(message.line == "Tell me the whole request again.")
        #expect(message.choices.isEmpty)
    }

    @Test func grokWithItsOwnSettingsFileCannotBeUsed() {
        let no = PanelMessage(blocker: .chargesUnclear(canAccept: false), state: Sample.idle())
        #expect(no.choices.map(\.action) == [.chooseModel])
        let yes = PanelMessage(blocker: .chargesUnclear(canAccept: true), state: Sample.idle())
        #expect(yes.choices.map(\.title) == ["Use GPT-6 Luna", "Choose another"])
    }

    @Test func onlyAHostFactMaySayNothingWasSent() {
        for blocker in [Blocker.priceUnknown, .modelRetired("GPT-6 Luna"), .offline, .spendingLimit(2)] {
            var unsent = Sample.idle(blocker)
            unsent.requestSent = .no
            unsent.task.steps = []
            #expect((PanelMessage(blocker: blocker, state: unsent).line ?? "").contains("Nothing was sent."))
            var unknown = unsent
            unknown.requestSent = .unknown
            let line = PanelMessage(blocker: blocker, state: unknown).line ?? ""
            #expect(!line.contains("Nothing was sent."))
            #expect(line.contains("No steps were done."))
            var sent = Sample.task(.working, blocker: blocker)
            sent.requestSent = .yes
            let after = PanelMessage(blocker: blocker, state: sent).line ?? ""
            #expect(!after.contains("Nothing was sent."))
            #expect(!after.contains("No steps were done."))
        }
    }

    private func expectedMixed(_ main: String, _ backup: String) -> String {
        switch (main, backup) {
        case ("company", "unknown"), ("company", "blank"):
            "A task may go to OpenAI, and to a backup model whose company Canopy can't tell."
        case ("unknown", "company"), ("blank", "company"):
            "A task may go to a model whose company Canopy can't tell, and to Anthropic."
        case ("mac", "unknown"), ("mac", "blank"):
            "A task may stay on this Mac, or go to a backup model whose company Canopy can't tell."
        case ("unknown", "mac"), ("blank", "mac"):
            "A task may go to a model whose company Canopy can't tell, or stay on this Mac."
        case ("none", "unknown"), ("none", "blank"):
            "A task may go to a backup model whose company Canopy can't tell."
        case ("unknown", "none"), ("blank", "none"):
            "A task may go to a model whose company Canopy can't tell."
        default:
            "Canopy can't tell which company a task may go to."
        }
    }

    @Test func savedMainAndBackupAreNamedForEveryState() {
        let places: [(String, SavedPlace)] = [
            ("none", .none), ("mac", .onThisMac), ("company", .company("OpenAI")),
            ("unknown", .unknown), ("blank", .blank),
        ]
        let states = [
            Sample.idle(),
            Sample.task(.working, Sample.steps),
            Sample.idle(.needsNamesAndText),
        ]
        for (mainName, main) in places {
            for (backupName, backup) in places {
                var backupPlace = backup
                if case .company = backupPlace { backupPlace = .company("Anthropic") }
                let saved = SavedRecipients(main: main, backup: backupPlace)
                let line = saved.line
                let cell = "\(mainName)/\(backupName)"
                let blocked = mainName == "unknown" || mainName == "blank" || backupName == "unknown" || backupName == "blank"
                if blocked {
                    #expect(!line.mayGrant, Comment(rawValue: cell))
                    #expect(line.text == expectedMixed(mainName, backupName), Comment(rawValue: cell))
                } else if mainName == "none", backupName == "none" {
                    #expect(line.text == nil, Comment(rawValue: cell))
                    #expect(!line.mayGrant, Comment(rawValue: cell))
                } else {
                    #expect(line.mayGrant, Comment(rawValue: cell))
                    #expect(line.text == expectedKnown(mainName, backupName), Comment(rawValue: cell))
                    #expect(line.text?.contains("A task may go to On this Mac") != true, Comment(rawValue: cell))
                }
                #expect(line.text?.contains("the company that runs your model") != true, Comment(rawValue: cell))
                #expect(line.text?.contains("OpenAI or OpenAI") != true, Comment(rawValue: cell))
                for var state in states {
                    state.savedRecipients = saved
                    state.model = nil
                    let message = PanelMessage(blocker: .needsNamesAndText, state: state)
                    let grants = message.choices.contains { $0.action == .shareNamesAlways || $0.action == .shareNamesOnce }
                    #expect(grants == line.mayGrant, Comment(rawValue: cell))
                    #expect(message.line?.contains("the company that runs your model") != true, Comment(rawValue: cell))
                    #expect(message.line == PanelCopy.recipients(state), Comment(rawValue: cell))
                    #expect(PanelCopy.recipients(state) == line.text, Comment(rawValue: cell))
                }
            }
        }
        let same = SavedRecipients(main: .company("OpenAI"), backup: .company("openai"))
        #expect(same.line.text == "A task may go to OpenAI.")
        let bothHere = SavedRecipients(main: .onThisMac, backup: .onThisMac)
        #expect(bothHere.line.text == "Tasks stay on this Mac.")
        let localThenOnline = SavedRecipients(main: .onThisMac, backup: .company("Anthropic"))
        #expect(localThenOnline.line.text == "A task may go to Anthropic.")
        let onlineThenLocal = SavedRecipients(main: .company("OpenAI"), backup: .onThisMac)
        #expect(onlineThenLocal.line.text == "A task may go to OpenAI.")
    }

    private func expectedKnown(_ main: String, _ backup: String) -> String {
        switch (main, backup) {
        case ("none", "mac"), ("mac", "none"), ("mac", "mac"):
            "Tasks stay on this Mac."
        case ("none", "company"), ("mac", "company"):
            "A task may go to Anthropic."
        case ("company", "none"), ("company", "mac"):
            "A task may go to OpenAI."
        case ("company", "company"):
            "A task may go to OpenAI or Anthropic."
        default:
            ""
        }
    }

    @Test func aRunningCorrectionIsASeparateCallback() {
        var state = Sample.task(.working, Sample.steps)
        #expect(!PanelPresentation(state: state, mode: .act).showsComposer)
        state.canCorrect = true
        state.savedRecipients = SavedRecipients(main: .company("OpenAI"), backup: .unknown)
        let shown = PanelPresentation(state: state, mode: .act)
        #expect(shown.showsComposer)
        #expect(shown.composerCorrects)
        #expect(PanelCopy.recipients(state) == "A task may go to OpenAI, and to a backup model whose company Canopy can't tell.")
        #expect(state.recipientLine.text?.contains("OpenAI") == true)
        state.task.state = .ended(.paused(until: Date(timeIntervalSince1970: 1_800)))
        #expect(PanelPresentation(state: state, mode: .act).composerCorrects)
        state.task.state = .working
        state.canCorrect = false
        state.task.blocker = .passwordOnScreen
        #expect(!PanelPresentation(state: state, mode: .act).showsComposer)
    }

    @Test func changedStates() throws {
        var asking = Sample.task(.asking, Sample.done)
        asking.approvalNeedsPicture = true
        let wide = try RenderSupport.image(of: CommandPanel(
            state: asking, mode: .constant(.act), text: .constant("")) { _ in } approval: {
                Color.clear.frame(width: asking.approvalWidth, height: 48)
            })
        #expect(wide.size.width == Theme.Size.approvalWidthWithPicture)
        asking.approvalNeedsPicture = false
        let plain = try RenderSupport.image(of: CommandPanel(
            state: asking, mode: .constant(.act), text: .constant("")) { _ in } approval: {
                Color.clear.frame(width: Theme.Size.approvalWidth, height: 48)
            })
        #expect(plain.size.width == Theme.Size.approvalWidth)
        let menu = try RenderSupport.image(of: MenuBarPanel(
            state: asking, mode: .constant(.act), text: .constant("")) { _ in })
        #expect(menu.size.width == 340)
        try RenderSupport.pictures("menu-asking", of: MenuBarPanel(
            state: asking, mode: .constant(.act), text: .constant("")) { _ in })

        var privateTask = Sample.idle()
        privateTask.supportsPrivateTasks = true
        privateTask.isPrivate = true
        try shoot("private-not-saved", privateTask)
        var unsent = Sample.idle(.offline)
        unsent.requestSent = .no
        try shoot("blocked-offline", unsent)
        var retired = Sample.idle(.modelRetired("GPT-6 Luna"))
        retired.requestSent = .unknown
        try shoot("blocked-model-retired", retired)
        try shoot("blocked-names-and-text", Sample.idle(.needsNamesAndText))
        var mixed = Sample.idle(.needsNamesAndText, model: nil)
        mixed.savedRecipients = SavedRecipients(main: .company("OpenAI"), backup: .unknown)
        try shoot("blocked-names-known-and-unknown", mixed)
        try shoot("running", Sample.task(.working, Sample.steps))
    }

    @Test func passwordsAreTypedByTheUser() {
        let field = PanelMessage(blocker: .passwordOnScreen, state: Sample.idle(.passwordOnScreen))
        let typed = PanelMessage(blocker: .secretInRequest, state: Sample.idle(.secretInRequest))
        #expect(field.line?.contains(PanelCopy.typePasswordsYourself) == true)
        #expect(typed.line?.contains(PanelCopy.typePasswordsYourself) == true)
        #expect(typed.choices.map(\.title) == ["Edit request"])
    }

    @Test func aLocalModelIsOfferedOnlyWhenThereIsOne() {
        var state = Sample.idle()
        #expect(PanelMessage(blocker: .offline, state: state).choices.contains { $0.action == .useLocalModel })
        state.localModel = nil
        #expect(!PanelMessage(blocker: .offline, state: state).choices.contains { $0.action == .useLocalModel })
    }

    @Test func plainWordsOnly() {
        let banned = ["brain", "planner", "provider", "route", "digest", "chain", "fallback", "token", "dry run",
                      "preflight", "ax ", "mcp", "receipt ", "consent", "permit ", "bundle", "error", "!"]
        let messages = Sample.blockers.map { PanelMessage(blocker: $0.1, state: Sample.blocked($0.1)) }
            + [.liveVoiceGuide]
            + Sample.ends.map { PanelMessage(end: $0.1.task.end!, task: $0.1.task) }
        for message in messages {
            let words = ([message.title, message.line ?? ""] + message.choices.map(\.title)).joined(separator: " ").lowercased()
            for word in banned {
                #expect(!words.contains(word), "\(word) in: \(words)")
            }
            #expect(words.range(of: #"\bcli\b"#, options: .regularExpression) == nil, "cli in: \(words)")
        }
    }

    @Test func amountsAreWrittenLikeMoney() {
        #expect(PanelMessage(blocker: .spendingLimit(2), state: .init()).title == "You reached your $2 limit")
        #expect(PanelMessage(blocker: .spendingLimit(Decimal(string: "2.5")!), state: .init()).title == "You reached your $2.50 limit")
    }
}

/// Verifies the control labels, visibility, and keyboard focus rules that drive the
/// SwiftUI panel views. Headless `NSHostingView.accessibilityChildren()` returns empty
/// without a visible window or active VoiceOver session, so live VoiceOver traversal
/// is verified in the app (G12).
@MainActor
@Suite(.serialized)
struct PanelAccessibilityTests {
    private func controls(_ state: PanelState, text: String = "", mode: PipMode = .act) throws -> [String] {
        // Also verify the view renders offscreen without crashing or showing a window.
        let image = try RenderSupport.image(of: PipWithPanel(panel: CommandPanel(
            state: state, mode: .constant(mode), text: .constant(text)) { _ in }))
        #expect(RenderSupport.colourCount(image) > 20)
        return PanelPresentation(state: state, mode: mode).controlLabels
    }

    @Test func stopIsThereInEveryRunningState() throws {
        for state in [TaskState.looking, .working, .asking] {
            for mode in PipMode.allCases {
                let presentation = PanelPresentation(state: Sample.task(state), mode: mode)
                #expect(presentation.showsStop, "\(state) \(mode)")
                #expect(presentation.controlLabels.contains("Stop"), "\(state) \(mode)")
            }
        }
        for (name, blocker) in Sample.blockers {
            let presentation = PanelPresentation(state: Sample.task(.working, blocker: blocker), mode: .act)
            #expect(presentation.showsStop, "\(name)")
            #expect(presentation.controlLabels.contains("Stop"), "\(name)")
        }
        let idle = try controls(Sample.idle())
        #expect(!idle.contains("Stop"))
        var pending = Sample.task(.working, Sample.steps)
        pending.stopPending = true
        let pendingNames = try controls(pending)
        #expect(pendingNames.contains("Stop"))
        #expect(!pendingNames.contains("Stopped"))
    }

    @Test func everyControlHasAName() throws {
        let names = try controls(Sample.idle(), text: "x")
        for name in ["Your request", "Dictate a draft to review before sending", "Start", "Model", "More", "Close Canopy’s panel"] {
            #expect(names.contains(name), "\(name) is missing from \(names)")
        }
    }

    @Test func aRefusedCorrectionHasNoContinueOnScreen() throws {
        var state = Sample.ends.last!.1
        for blocker in [nil, Blocker.passwordOnScreen] {
            state.task.blocker = blocker
            let names = try controls(state, text: "Actually, call it Bills")
            #expect(!names.contains("Continue"))
            #expect(names.contains("Your request") == (blocker == nil))
        }
    }

    @Test func typedSecretHasEditRequestOnlyAndNoContinue() throws {
        let paused = Sample.task(.ended(.paused(until: Date(timeIntervalSinceNow: 1700))), [Sample.done[0]], blocker: .secretInRequest)
        let pausedPresentation = PanelPresentation(state: paused, mode: .act)
        #expect(pausedPresentation.blocker?.choices == [.init("Edit request", .editRequest)])
        #expect(pausedPresentation.outcome?.choices.contains { $0.action == .continueTask } != true)
        let pausedNames = try controls(paused, text: "card 4111")
        #expect(pausedNames.contains("Edit request"))
        #expect(!pausedNames.contains("Continue"))

        let idle = Sample.idle(.secretInRequest)
        let idleNames = try controls(idle, text: "card 4111")
        #expect(idleNames.contains("Edit request"))
        #expect(!idleNames.contains("Continue"))
        #expect(idleNames.contains("Your request"))
    }

    @Test func ambiguousAppChooserExposesEveryCandidateAndCancelWithNoDefaultLaunch() throws {
        var state = Sample.idle(model: nil)
        state.ambiguousApp = Sample.ambiguousApps
        let presentation = PanelPresentation(state: state, mode: .act)
        #expect(!presentation.composerAllowsDefaultAction)
        #expect(!presentation.composerTakesFocus)

        let names = try controls(state, text: "open Code")
        #expect(names.contains("Which one do you mean?"))
        #expect(names.contains("Cancel"))
        for option in Sample.ambiguousApps.options {
            #expect(names.contains(option.name), "\(option.name) missing from \(names)")
        }

        // Keyboard navigation starts unfocused (no default selection) and cycles candidates -> cancel.
        var focus: AmbiguousAppFocus? = nil
        focus = AmbiguousAppFocus.move(from: focus, direction: .down, candidateCount: 5)
        #expect(focus == .candidate(0))
        for expected in 1..<5 {
            focus = AmbiguousAppFocus.move(from: focus, direction: .down, candidateCount: 5)
            #expect(focus == .candidate(expected))
        }
        focus = AmbiguousAppFocus.move(from: focus, direction: .down, candidateCount: 5)
        #expect(focus == .cancel)
        focus = AmbiguousAppFocus.move(from: focus, direction: .down, candidateCount: 5)
        #expect(focus == .candidate(0))
        focus = AmbiguousAppFocus.move(from: focus, direction: .up, candidateCount: 5)
        #expect(focus == .cancel)
        focus = AmbiguousAppFocus.move(from: focus, direction: .up, candidateCount: 5)
        #expect(focus == .candidate(4))
    }
}

/// Typed text survives an error, because only the owner clears it.
@MainActor
@Suite(.serialized)
struct PanelTextTests {
    @Test func anErrorKeepsTheTypedText() {
        final class Box { var text = "Rename these notes by date"; var actions: [PanelAction] = [] }
        let box = Box()
        let binding = Binding(get: { box.text }, set: { box.text = $0 })
        func show(_ state: PanelState) throws {
            _ = try RenderSupport.image(of: CommandPanel(state: state, mode: .constant(.act), text: binding) { box.actions.append($0) })
        }
        #expect(throws: Never.self) {
            try show(Sample.idle())
            for (_, blocker) in Sample.blockers { try show(Sample.blocked(blocker)) }
            var ambiguous = Sample.idle(model: nil)
            ambiguous.ambiguousApp = Sample.ambiguousApps
            try show(ambiguous)
        }
        #expect(box.text == "Rename these notes by date")
        #expect(box.actions.isEmpty)
    }
}
