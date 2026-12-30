import CanopyBrainClient
import CanopyCore
import Foundation

/// Why a model can't be used, in the words of section 3.9: what happened,
/// whether anything was sent, and what to do next.
struct OnboardingProblem: Equatable {
    struct Choice: Equatable { let title: String; let action: OnboardingAction }

    let title: String
    let text: String
    let choices: [Choice]

    init(_ blocker: Blocker, with choice: OnboardingChoice) {
        let id = choice.id, model = choice.modelName, company = choice.company
        let again = Choice(title: "Try again", action: .tryAgain(id))
        let another = Choice(title: "Choose another", action: .chooseAnother)
        switch blocker {
        case .signedOut:
            title = "You’re signed out of \(company)"
            text = "Sign in again to use \(model). Nothing was sent."
            choices = [Choice(title: "Sign in", action: .signIn(id)), another]
        case .planUsedUp(let resets):
            title = "You’ve used up your \(company) plan for now"
            text = resets.map { "It starts again \($0.formatted(date: .abbreviated, time: .shortened))." }
                ?? "\(company) didn’t say when it starts again."
            choices = [another, again]
        case .badKey:
            title = "\(company) didn’t accept your key"
            text = "Check it, or add a new one."
            choices = [Choice(title: "Replace key", action: .addKey(id)), another]
        case .chargesUnclear(canAccept: true):
            title = "This plan could cost extra"
            text = "\(company) doesn’t tell us whether extra charges are on. Canopy can’t check or limit them."
            choices = [Choice(title: "Use \(model)", action: .choose(id)), another]
        case .chargesUnclear(canAccept: false):
            title = "Canopy can’t use your \(choice.row.name) on this Mac"
            text = choice.note ?? "Canopy can’t confirm that only your plan would be used."
            choices = [another]
        case .modelRetired(let name):
            title = "\(name) is no longer available"
            text = "\(company) has retired it. Nothing was sent."
            choices = [Choice(title: "Choose a new model", action: .chooseAnother)]
        case .priceUnknown:
            title = "Canopy doesn’t know what \(model) costs"
            text = "It can’t keep to your limit, so nothing was sent."
            choices = [another]
        case .offline:
            title = "You’re offline"
            text = "\(model) needs the internet. Nothing was sent."
            choices = [again, another]
        case .slow:
            title = "\(model) is taking a while"
            text = "It hasn’t answered yet."
            choices = [Choice(title: "Keep waiting", action: .keepWaiting(id)), Choice(title: "Stop", action: .stopCheck(id))]
        case .localServerOff:
            title = "\(choice.row.name) isn’t running"
            text = "Open it, then try again. Nothing was changed."
            choices = [again, another]
        default:
            title = "\(model) didn’t answer"
            text = "Nothing on your Mac was changed."
            choices = [again, another]
        }
    }
}

/// How the first task ended, in the words of section 3.3. "Done" only for a
/// result that was read back.
struct OnboardingResult: Equatable {
    let title: String
    let text: String
    let look: MascotExpression
    let isDone: Bool

    init(_ task: TaskView, end: TaskEnd) {
        let app = task.app ?? "the app"
        let count = task.steps.count { $0.mark == .checked || $0.mark == .sent }
        let steps = count == 1 ? "1 step" : "\(count) steps"
        if case .checked(let line) = end {
            (title, text, look, isDone) = ("Done. That was real.", line, .done, true)
            return
        }
        isDone = false
        switch end {
        case .checked(let line): (title, text, look) = ("Done", line, .done)
        case .reply(let line): (title, text, look) = ("Canopy’s reply", line, .idle)
        case .sentNotChecked:
            (title, text, look) = ("Finished, please check", "Canopy did \(steps) but could not confirm the result in \(app).", .waitingApproval)
        case .partly:
            (title, text, look) = ("Stopped partway", "The marks below show what was done and what was not.", .blocked)
        case .mayHaveChanged:
            (title, text, look) = ("This may have changed something", "Look at \(app) before trying again. Canopy will not repeat it by itself.", .blocked)
        case .notPossible(let reason): (title, text, look) = ("I couldn’t do this", reason, .blocked)
        case .question(let question): (title, text, look) = (question, "Answer in Canopy’s panel to go on.", .waitingApproval)
        case .stopped:
            (title, text, look) = ("Stopped", count == 0 ? "Nothing was done before you stopped."
                                   : "\(steps) \(count == 1 ? "was" : "were") done before you stopped.", .stopped)
        case .takenOver: (title, text, look) = ("You took over", "Canopy stopped. You can go on from Canopy’s panel.", .stopped)
        case .paused(let until):
            (title, text, look) = ("Paused", "Canopy keeps your place until \(until.formatted(date: .omitted, time: .shortened)). Continue in Canopy’s panel.", .stopped)
        case .needsWholeRequest(let pending):
            (title, text, look) = ("This task still has: \(pending).", "Tell me the whole request again.", .waitingApproval)
        }
    }
}
