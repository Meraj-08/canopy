import CanopyBrainClient
import Foundation

/// The words, tone and buttons for one state. The first button is the main one.
struct PanelMessage: Equatable {
    struct Choice: Equatable {
        let title: String
        let action: PanelAction
        init(_ title: String, _ action: PanelAction) { self.title = title; self.action = action }
    }

    var title: String
    var line: String?
    var tone: Tone
    var symbol: String
    var choices: [Choice] = []
    /// Adds "What works without one", which opens a list inside the panel.
    var offersDirectCommands = false
}

/// How a task ended. Spec section 3.3.
extension PanelMessage {
    init(end: TaskEnd, task: TaskView) {
        let app = task.app
        switch end {
        case .reply(let text):
            self.init(title: "Pip’s reply", line: text, tone: .neutral, symbol: "text.bubble")
        case .checked(let result):
            let place = task.usedModel ? nil : "Done on this Mac, no model used."
            self.init(title: "Done", line: Self.join(result, place), tone: .success, symbol: "checkmark.circle.fill")
        case .sentNotChecked:
            let steps = Self.steps(task.count(.checked, .sent, .unsure))
            let place = app.map { " in \($0)" } ?? ""
            self.init(title: "Finished, please check",
                      line: Self.join("Pip did \(steps) but could not confirm the result\(place).",
                                      task.usedModel ? nil : "No model used."),
                      tone: .caution, symbol: "eye.circle.fill")
        case .partly:
            self.init(title: "Stopped partway", line: Self.tally(task), tone: .caution, symbol: "circle.lefthalf.filled")
        case .mayHaveChanged:
            self.init(title: "This may have changed something",
                      line: "Look at \(app ?? "the app") before trying again. Pip will not repeat it by itself.",
                      tone: .caution, symbol: "questionmark.circle.fill")
        case .notPossible(let reason):
            self.init(title: "I couldn't do this", line: reason, tone: .danger, symbol: "xmark.circle.fill")
        case .question(let question):
            self.init(title: question, line: nil, tone: .accent, symbol: "questionmark.bubble.fill")
        case .stopped:
            let done = task.count(.checked), open = task.count(.sent, .unsure)
            let first = done == 1 ? "1 step was done before you stopped."
                : done == 0 && open > 0 ? nil : "\(done == 0 ? "No" : "\(done)") steps were done before you stopped."
            let second = open == 0 ? nil : "\(Self.steps(open)) may have happened. Pip did not check."
            self.init(title: "Stopped", line: Self.join(first, second), tone: .neutral, symbol: "stop.circle.fill")
        case .takenOver:
            self.init(title: "You took over", line: "Pip stopped. \(PanelCopy.takeover).",
                      tone: .accent, symbol: "hand.raised.fill",
                      choices: [.init("Continue from here", .continueTask), .init("End task", .endTask)])
        case .paused(let until):
            // A clock time stays true for as long as this is on screen.
            self.init(title: "Paused", line: "Pip keeps your place until \(until.formatted(date: .omitted, time: .shortened)).",
                      tone: .accent, symbol: "pause.circle.fill",
                      choices: [.init("Continue", .continueTask), .init("End task", .endTask)])
        case .needsWholeRequest(let pending):
            // No Continue: a paused task can be continued only once.
            self.init(title: "This task still has: \(pending.trimmingCharacters(in: .init(charactersIn: ". "))).",
                      line: "Tell me the whole request again.", tone: .caution, symbol: "text.bubble.fill")
        }
    }

    /// "2 done, 1 sent but not checked, 1 not done", without the empty parts.
    private static func tally(_ task: TaskView) -> String? {
        let parts = [(task.count(.checked), "done"), (task.count(.sent), "sent but not checked"),
                     (task.count(.unsure), "may have happened"), (task.count(.skipped, .failed), "not done")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return parts.isEmpty ? nil : parts.joined(separator: ", ") + "."
    }

    private static func steps(_ count: Int) -> String { count == 1 ? "1 step" : "\(count) steps" }

    private static func join(_ parts: String?...) -> String? {
        let parts = parts.compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

/// Why Pip cannot start or go on. Spec section 3.9.
extension PanelMessage {
    init(blocker: Blocker, state: PanelState) {
        let model = state.model?.name ?? "The model"
        let company = state.model?.company
        let line = state.recipientLine
        let app = state.task.app
        let acted = state.task.hasActed
        let delivery = PanelCopy.delivery(state.requestSent, stepsDone: state.task.hasActed)
        let local: [Choice] = state.localModel == nil ? [] : [.init("Use a model on this Mac", .useLocalModel)]
        let lock = "lock.fill"

        switch blocker {
        case .noModel:
            self.init(title: "Pip needs a model for this",
                      line: Self.join("Without one, Pip can only follow direct commands, like \u{201C}open Safari\u{201D}.",
                                     acted ? "Pip stopped before the next step." : delivery),
                      tone: .caution, symbol: "cloud", choices: [.init("Connect a model", .connectModel)],
                      offersDirectCommands: true)
        case .modelRetired(let name):
            self.init(title: "\(name) is no longer available",
                      line: Self.join("\(company ?? "Its company") has retired it.", acted ? "Pip stopped before the next step." : delivery),
                      tone: .caution, symbol: "archivebox.fill", choices: [.init("Choose a new model", .chooseModel)])
        case .signedOut:
            self.init(title: company.map { "You're signed out of \($0)" } ?? "You're signed out",
                      line: "Sign in again to keep using \(state.model?.name ?? "this model")."
                          + (acted ? " Pip stopped before the next step." : ""),
                      tone: .caution, symbol: "person.crop.circle.badge.exclamationmark",
                      choices: [.init("Sign in", .signIn), .init("Choose another", .chooseModel)])
        case .planUsedUp(let resets):
            self.init(title: "You've used up your \(company.map { "\($0) " } ?? "")plan for now",
                      line: resets.map { "It resets \(Self.moment($0))." }
                          ?? "\(company ?? "The company") doesn't say when it resets.",
                      tone: .caution, symbol: "gauge.with.dots.needle.100percent",
                      choices: [.init("Choose another", .chooseModel), .init("Try again", .tryAgain)])
        case .badKey:
            self.init(title: "\(company ?? "The company") didn't accept your key",
                      line: acted ? "Check it, or add a new one. Pip stopped before the next step."
                          : "Check it, or add a new one.",
                      tone: .caution, symbol: "key.fill", choices: [.init("Replace key", .replaceKey)])
        case .chargesUnclear(canAccept: true):
            self.init(title: "This plan could cost extra",
                      line: "\(company ?? "The company") doesn't tell us whether extra charges are on. Canopy can't check or limit them.",
                      tone: .caution, symbol: "creditcard.fill",
                      choices: [.init("Use \(state.model?.name ?? "this model")", .acceptCharges), .init("Choose another", .chooseModel)])
        case .chargesUnclear(canAccept: false):
            // Only Grok reports this today.
            self.init(title: "Pip can't use your Grok plan on this Mac",
                      line: "Grok has a custom settings file here. It may hold private keys, so Canopy doesn't open it, "
                          + "and can't confirm that only your plan would be used.",
                      tone: .caution, symbol: "creditcard.fill", choices: [.init("Choose another", .chooseModel)])
        case .offline:
            // A failed connection is not "nothing was sent".
            self.init(title: "You're offline",
                      line: Self.join("\(model) needs the internet.", acted ? "Pip stopped before the next step." : delivery),
                      tone: .caution, symbol: "wifi.slash", choices: [.init("Try again", .tryAgain)] + local)
        case .slow:
            self.init(title: "\(model) is taking a while", line: "You can keep waiting, or stop and try later.",
                      tone: .accent, symbol: "hourglass",
                      choices: [.init("Keep waiting", .keepWaiting), .init("Stop", .stop)])
        case .localServerOff:
            self.init(title: "Ollama isn't running", line: "Open Ollama, then try again.",
                      tone: .caution, symbol: "desktopcomputer.trianglebadge.exclamationmark",
                      choices: [.init("Try again", .tryAgain)])
        case .spendingLimit(let limit):
            self.init(title: "You reached your \(Self.dollars(limit)) limit",
                      line: Self.join("Pip stopped before the next step.", delivery),
                      tone: .caution, symbol: "dollarsign.circle.fill", choices: [.init("Change limit", .changeLimit)])
        case .priceUnknown:
            self.init(title: "Canopy doesn't know what \(state.model?.name ?? "this model") costs",
                      line: Self.join("It can't keep to your limit.", acted ? "Pip stopped before the next step." : delivery),
                      tone: .caution, symbol: "dollarsign.circle.fill", choices: [.init("Choose another", .chooseModel)])
        case .noAccessibility:
            self.init(title: "Pip can't see your apps yet", line: "Allow Accessibility so Pip can click and type.",
                      tone: .caution, symbol: "accessibility", choices: [.init("Allow", .allowAccessibility)])
        case .permissionLost:
            self.init(title: "macOS needs you to allow Canopy again",
                      line: "Remove the old Canopy entry, then press Allow.",
                      tone: .caution, symbol: "accessibility", choices: [.init("Allow", .allowAccessibility)])
        case .noScreenRecording:
            self.init(title: "Pip can't look at this window", line: "Needed only for tasks that depend on a picture.",
                      tone: .caution, symbol: "rectangle.dashed.badge.record",
                      choices: [.init("Allow", .allowScreenRecording), .init("Try without it", .continueWithoutPicture)])
        case .needsNamesAndText:
            let grants: [Choice] = line.mayGrant
                ? [.init("Just this task", .shareNamesOnce), .init("Always", .shareNamesAlways)]
                : []
            self.init(title: "Pip needs to read names and text in \(app ?? "this app")",
                      line: PanelCopy.recipients(state),
                      tone: .accent, symbol: "cloud.fill",
                      choices: grants + [.init("Not now", .declineSharing)])
        case .noWindow:
            self.init(title: "Which app?", line: "Click the window you want, or name the app.",
                      tone: .accent, symbol: "macwindow.on.rectangle")
        case .needsPointer:
            self.init(title: "Turn on pointer and keyboard for Act?",
                      line: "Saves this for future Act tasks until you turn it off in Settings > Safety. "
                          + "Pip will switch apps, click and type, and still ask before sensitive steps. "
                          + "\(PanelCopy.takeover). Turning it on keeps your draft here without running it. "
                          + "Keep off remembers to leave it off in Act.",
                      tone: .accent, symbol: "cursorarrow.motionlines",
                      choices: [.init("Turn on for Act", .allowPointer), .init("Keep off", .declinePointer)])
        case .noInputMonitoring:
            self.init(title: "Pip needs Input Monitoring",
                      line: "It lets Pip notice when you take over. \(CanopyPermission.inputMonitoring.allowStep)",
                      tone: .caution, symbol: "keyboard", choices: [.init("Allow", .allowInputMonitoring)])
        case .unreadableWindow:
            self.init(title: "Pip can't read this window", line: "\(app ?? "This app") doesn't describe its buttons.",
                      tone: .caution, symbol: "eye.slash.fill", choices: [.init("Use a picture instead", .usePicture)])
        case .windowTooBig:
            self.init(title: "This window has too much for Pip to check",
                      line: "Close some panels or pick a smaller window.",
                      tone: .caution, symbol: "macwindow.badge.plus")
        case .passwordOnScreen:
            self.init(title: "There's a password field here",
                      line: "Pip stays away from it. \(PanelCopy.typePasswordsYourself) Finish signing in, then continue.",
                      tone: .accent, symbol: lock, choices: [.init("Continue", .continueTask)])
        case .secretOnScreen:
            // This window only. Whole-request routing stays in the footer.
            let sent = line.who.map { "Pip sent nothing from it to \($0)." } ?? "Pip sent nothing from it."
            self.init(title: "There's a code or secret in this window",
                      line: Self.join(sent, "Close it or move it out of view, then continue."),
                      tone: .caution, symbol: lock, choices: [.init("Continue", .continueTask)] + local)
        case .secretInRequest:
            // Section 3.9: Edit request only, no Continue; text stays in the field and out of History.
            self.init(title: "Canopy stopped",
                      line: "Your request seems to contain a password, code or card number, so Canopy stopped. "
                          + PanelCopy.typePasswordsYourself,
                      tone: .caution, symbol: lock, choices: [.init("Edit request", .editRequest)])
        case .humanCheck:
            self.init(title: "This page wants to know you're human", line: "That part is yours.",
                      tone: .accent, symbol: "person.fill.checkmark", choices: [.init("Continue", .continueTask)])
        case .helperRestarted(let changed):
            self.init(title: "Canopy had a problem and restarted",
                      line: changed == false ? "Nothing was changed."
                          : "\(changed == true ? "Something was changed" : "Something may have changed"). "
                              + "Look at \(app ?? "the app") before trying again.",
                      tone: .caution, symbol: "arrow.clockwise.circle.fill", choices: [.init("Try again", .tryAgain)])
        case .busy:
            self.init(title: "Pip is finishing something", line: "Your new request is kept here.",
                      tone: .accent, symbol: "clock.fill", choices: [.init("Stop it", .stop)])
        }
    }

    /// Section 3.9. Live voice is not a `Blocker`: the session sets `PanelState.liveVoiceAsked`.
    static let liveVoiceGuide = PanelMessage(
        title: "Live voice guiding isn't available right now",
        line: "Pip can still guide you in writing. You can also speak your request with voice typing.",
        tone: .caution, symbol: "mic.slash.fill",
        choices: [.init("Guide me in writing", .guideInWriting)])

    private static func dollars(_ amount: Decimal) -> String {
        var amount = amount, whole = Decimal()
        NSDecimalRound(&whole, &amount, 0, .plain)
        return amount.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US"))
            .precision(.fractionLength(whole == amount ? 0 : 2)))
    }

    /// "at 14:30" today, otherwise with the day.
    private static func moment(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? "at \(date.formatted(date: .omitted, time: .shortened))"
            : "on \(date.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute()))"
    }
}

/// The words around the field.
enum PanelCopy {
    /// One sentence for taking over. Session work that changes how a stop feels edits only this.
    static let takeover = "Click or type in the app to take over"
    static let typePasswordsYourself = "You type passwords yourself."

    /// "OpenAI", "OpenAI or Anthropic", "OpenAI, Anthropic or xAI".
    /// Callers pass a nonempty list. There is no stand-in company.
    static func companyList(_ names: [String]) -> String {
        var seen = Set<String>()
        var unique: [String] = []
        for name in names where seen.insert(name.lowercased()).inserted {
            unique.append(name)
        }
        switch unique.count {
        case 0: return ""
        case 1: return unique[0]
        case 2: return "\(unique[0]) or \(unique[1])"
        default: return unique.dropLast().joined(separator: ", ") + " or " + unique[unique.count - 1]
        }
    }

    /// "Nothing was sent." only when the host says the request was not sent.
    /// Otherwise an empty step list is "No steps were done."
    static func delivery(_ sent: RequestDelivery, stepsDone: Bool) -> String? {
        switch sent {
        case .no: "Nothing was sent."
        case .yes, .unknown: stepsDone ? nil : "No steps were done."
        }
    }

    /// Footer, names prompt and running correction all use this sentence.
    static func recipients(_ state: PanelState) -> String? { state.recipientLine.text }

    static func headline(_ mode: PipMode) -> String {
        switch mode {
        case .act: "What should I do?"
        case .guide: "What do you want to learn?"
        case .watch: "What should I watch?"
        }
    }

    static func placeholder(_ state: PanelState, mode: PipMode) -> String {
        if state.isListening { return "Listening…" }
        if state.task.isRunning { return state.canAsk ? "Actually, … or ask a question" : "Actually, …" }
        switch state.task.end {
        case .question: return "Type your answer"
        case .paused: return "Actually, …"
        case .needsWholeRequest: return "Type the whole request"
        default: break
        }
        switch mode {
        case .act: return state.model == nil ? "Try: open Safari" : "Type a task"
        case .guide: return "What do you want to learn?"
        case .watch: return "What should I watch?"
        }
    }

    static func looking(at app: String?) -> String { app.map { "Looking at \($0)…" } ?? "Looking…" }

    /// Direct commands that work today. Add a row only once it works.
    static let directCommands: [(name: String, examples: [String])] = [
        ("Open apps", ["open Safari", "सफारी खोलो", "open Notes then Calendar"]),
        ("Arrange windows", ["put Notes on the left", "maximize Safari"]),
        ("Type exact words", ["type Hello", "likho Namaste"]),
        ("Move around", ["scroll down", "go back", "next tab"]),
        ("Select and zoom", ["select all", "zoom in"])
    ]
}
