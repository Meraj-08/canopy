import CanopyBrainClient
import Foundation

/// The words of section 3.4. Other apps' names appear only inside quotes or
/// next to a label, never as a sentence of ours.
extension ApprovalCard {
    struct Fact: Equatable {
        let name: String
        /// Nil is shown as "Pip can’t read this".
        let value: String?
    }

    enum Detail: Equatable {
        case facts([Fact])
        case text(String, title: String?)
        case picture(Picture)
        case steps([Step])
    }

    var title: String {
        if case .request(let agent, _, _) = situation {
            return (ApprovalText.line(agent).map(ApprovalText.quoted) ?? "Another app") + " wants Canopy to do this"
        }
        switch situation {
        case .draftCorrection: return "Review the correction"
        case .mailUpdate: return "Mail changed. Previous approval canceled."
        case .password: return "Pip doesn’t type passwords"
        case .checkFirst: return "Check \(ApprovalText.line(app).map(ApprovalText.short) ?? "the app") first"
        default: break
        }
        if let press {
            return "Press " + (ApprovalText.line(control?.name).map(ApprovalText.quoted) ?? "this button")
                + (press.isRepeat ? " again?" : "?") + (press.place.map { " (\($0))" } ?? "")
        }
        if mayHaveWorked { return "Do this again?" }
        switch situation {
        case .unclear: return "Is this the right button?"
        default: return action + "?"
        }
    }

    /// False when a count or a repeat took the title. The facts then name the
    /// step and what it acts on.
    private var titleNamesStep: Bool { press == nil && !mayHaveWorked }

    /// The step as a phrase, so a repeat can still say what it repeats.
    private var action: String {
        func named(_ text: String?, _ otherwise: String) -> String {
            ApprovalText.line(text).map(ApprovalText.quoted) ?? otherwise
        }
        return switch situation {
        case .send(let message):
            switch message.kind {
            case .email: "Send this email"
            case .message: "Send this message"
            case .post: "Post this"
            case .invitation: "Send this invitation"
            case .other: "Send this"
            }
        case .delete: "Delete this"
        case .pay: "Allow this payment step"
        case .replace: "Replace this"
        case .save(let file): "Save changes to \(named(file, "this file"))"
        case .close(let name): "Close \(named(name, "this window"))"
        case .paste: "Paste here"
        case .type: "Type this here"
        case .steps(let list): "Do these \(list.steps.count) steps"
        case .rename(let old, let new): "Rename \(named(old, "this")) to \(named(new, "an empty name"))"
        case .everyday(MotionPointer.title, nil): MotionPointer.title
        case .everyday: "Allow this action"
        case .draftCorrection: "Review the correction"
        case .insertCorrection: "Insert this correction once"
        case .mailUpdate: "Review the updated Mail plan"
        case .mail: "Allow this Mail step"
        case .position: "Click here"
        case .unclear, .password, .request, .checkFirst: "Press " + named(control?.name, "this button")
        }
    }

    /// App and window, always in this order.
    var place: String? {
        let name = ApprovalText.line(app).map(ApprovalText.short)
        let title = ApprovalText.line(window).map(ApprovalText.short)
        switch situation {
        case .mail, .mailUpdate, .checkFirst: return nil
        case .steps, .request:
            let parts = [name, title].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        default: return (name ?? "Pip can’t read the app’s name") + " · " + (title ?? "window without a name")
        }
    }

    var cannotBeUndone: Bool {
        switch situation {
        case .send, .delete, .pay: true
        default: false
        }
    }

    /// Stays above the buttons, whatever the rest of the card holds.
    var warnings: [String] {
        var lines: [String] = []
        switch situation {
        case .send: lines.append("This leaves your Mac. Pip can’t undo it.")
        case .delete: lines.append("Pip can’t undo this.")
        case .pay: lines.append("Check the amount and the seller yourself. Pip can’t undo this.")
        case .password: lines.append("Sign in yourself, then choose Continue.")
        case .replace: lines.append("The new text takes the place of the old text.")
        case .save: lines.append("Saving replaces the previous version.")
        case .close: lines.append("Unsaved changes may be lost.")
        case .paste: lines.append("Pip can’t see what is on the clipboard.")
        case .type(_, let isPrivate): if !isPrivate { lines.append(Self.othersMaySee) }
        case .steps(let list): if list.steps.contains(where: \.mayBeSeen) { lines.append(Self.othersMaySee) }
        case .unclear: lines.append("Pip isn’t sure what it does.")
        case .mailUpdate: lines.append("Nothing was sent. Start a new request to review the selection and approve Archive separately.")
        case .insertCorrection: lines.append("Pip will type this text into the original blank document. It won’t save or send it.")
        case .draftCorrection: lines.append("Review only. Pip won’t type or send this text.")
        case .checkFirst: lines.append("An earlier task may have changed something there.")
        case .rename, .position, .request, .mail, .everyday: break
        }
        switch situation {
        case .rename(let old?, let new):
            if let way = ApprovalText.hiddenDifference(old, new) {
                lines.append("The names look alike but are not the same. They differ in \(way).")
            }
        case .replace(let before?, let after):
            if let way = ApprovalText.hiddenDifference(before, after) {
                lines.append("The old and new text look alike but are not the same. They differ in \(way).")
            }
        default: break
        }
        if mayHaveWorked { lines.append("It may already have worked.") }
        if press?.isRepeat == true { lines.append("The button may now belong to another item.") }
        if let control {
            if control.isOutlined {
                let isNamed = situation == .unclear || press?.isRepeat == true
                lines.append(isNamed ? "It is outlined on screen." : "The button is outlined on screen.")
            } else if press != nil || situation == .unclear {
                lines.append("Pip can’t outline it on screen.")
            }
        } else if press != nil || situation == .unclear {
            lines.append("Pip can’t outline it on screen.")
        }
        let own = reasons.compactMap(ApprovalText.line).map(ApprovalText.shortReason)
        for reason in own where !lines.contains(reason) { lines.append(reason) }
        // The rest is in the scrolling part, which has to be read to the end.
        return Array(lines.prefix(Self.warningLimit))
    }

    static let othersMaySee = "Others may see this as soon as it is typed."
    static let warningLimit = 5

    /// The scrolling part. A name that was shortened above is given in full.
    var details: [Detail] {
        var facts: [Fact] = []
        func add(_ name: String, _ value: String?) { facts.append(Fact(name: name, value: ApprovalText.line(value))) }
        func addIfLong(_ name: String, _ value: String?) {
            if let line = ApprovalText.line(value), ApprovalText.isLong(line) { facts.append(Fact(name: name, value: line)) }
        }
        func addTarget(_ name: String, _ value: String?) { titleNamesStep ? addIfLong(name, value) : add(name, value) }
        switch situation {
        case .unclear where press != nil, .password, .request, .checkFirst: break
        default: if !titleNamesStep { facts.append(Fact(name: "Step", value: action)) }
        }
        var rest: [Detail] = []
        switch situation {
        case .send(let message):
            add("To", message.to)
            if case .some(let subject) = message.subject { add("Subject", subject) }
            rest.append(.text(message.text.map(ApprovalText.exact) ?? "Pip can’t read the text.", title: nil))
        case .delete(let item): add("Item", item)
        case .pay(let amount, let seller):
            add("Amount", amount)
            add("Seller", seller)
        case .replace(let before, let after):
            rest = [.text(before.map(ApprovalText.exact) ?? "Pip can’t read what is there now.", title: "Before"),
                    .text(ApprovalText.exact(after), title: "After")]
        case .save(let file): addTarget("File", file)
        case .close(let name): addTarget("Window", name)
        case .type(let text, _): rest = [.text(ApprovalText.exact(text), title: nil)]
        case .steps(let list): rest = [.steps(list.steps)]
        case .rename(let old, let new):
            add("Name now", old)
            add("New name", new)
        case .everyday(let step, let text):
            rest = [.text(ApprovalText.exact(step), title: "Action")]
            if let text { rest.append(.text(ApprovalText.exact(text), title: "Text")) }
        case .draftCorrection(let text), .insertCorrection(let text):
            rest = [.text(text, title: "Proposed text")]
        case .mailUpdate(let plan):
            rest = [.text(ApprovalText.exact(plan), title: "Updated scope and plan")]
        case .mail(let step, let plan):
            add("Mail", step)
            rest = [.text(ApprovalText.exact(plan), title: "Scope and plan")]
        case .position(let picture): rest = [.picture(picture)]
        case .request(let agent, let text, let mode):
            addIfLong("From", agent)
            if let mode { add("Mode", mode) }
            rest = [.text(ApprovalText.exact(text), title: nil)]
        case .password, .paste, .unclear, .checkFirst: break
        }
        if let control {
            switch situation {
            case .type, .replace: add("Field", control.name)
            default:
                if ApprovalText.line(control.name) != nil || situation == .unclear || press != nil { add("Button", control.name) }
            }
            if control.row != nil { add("Row", control.row) }
        } else if situation == .unclear || press != nil {
            add("Button", nil)
        }
        switch address {
        case .known(let text): add("Address", text)
        case .unreadable: add("Address", nil)
        case nil: break
        }
        addIfLong("App", app)
        addIfLong("In window", window)
        for reason in reasons.compactMap(ApprovalText.line)
        where !warnings.contains(reason) { facts.append(Fact(name: "Reason", value: reason)) }
        return (facts.isEmpty ? [] : [.facts(facts)]) + rest
    }

    var isPointerMove: Bool {
        if case .everyday(MotionPointer.title, nil) = situation { return true }
        return false
    }

    var isDraftInsertion: Bool {
        if case .insertCorrection = situation { return true }
        return false
    }

    var yes: String {
        switch situation {
        case .everyday(MotionPointer.title, nil): "Move once"
        case .draftCorrection: "Finish review"
        case .insertCorrection: "Insert once"
        case .mailUpdate: "Got it"
        case .password: "Continue"
        case .checkFirst: "I checked, continue"
        default: "Allow once"
        }
    }

    var no: String {
        if isPointerMove { return "Cancel" }
        if case .draftCorrection = situation { return "Cancel" }
        if isDraftInsertion { return "Cancel" }
        if case .mailUpdate = situation { return "Cancel" }
        return situation == .checkFirst ? "Not now" : "Don’t allow"
    }

    /// What the yes button means. Continuing after a sign-in or a look at an
    /// app allows no step.
    var yesAnswer: ApprovalAnswer {
        switch situation {
        case .password: .signedIn
        case .checkFirst, .mailUpdate, .draftCorrection: .checked
        default: .allowed
        }
    }
}

extension ApprovalCard {
    /// A card that can allow a step gives 30 seconds. The others allow nothing
    /// by themselves, so the user gets time to sign in or look at an app.
    var limit: Duration {
        if case .draftCorrection = situation { return .seconds(10) }
        return yesAnswer == .allowed ? .seconds(30) : .seconds(300)
    }

    /// "24 s", or "4:05" while there is more than a minute.
    static func timeLeft(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds).rounded(.up))
        return whole > 60 ? String(format: "%d:%02d", whole / 60, whole % 60) : "\(whole) s"
    }
}

extension ApprovalCard.Step {
    var mayBeSeen: Bool { if case .type(_, _, _, isPrivate: false) = action { true } else { false } }

    var title: String {
        func name(_ text: String?, _ otherwise: String) -> String {
            // Steps scroll, so names are never shortened here.
            ApprovalText.line(text).map { "“\($0)”" } ?? otherwise
        }
        return switch action {
        case .open: "Open " + (ApprovalText.line(app) ?? "an app without a name")
        case .press(let label): "Press " + name(label, "a button without a name")
        case .select(let row): "Select " + name(row, "a row without a name")
        case .type(_, let field, _, _): "Type in " + name(field, "a field without a name")
        }
    }

    var place: String {
        (ApprovalText.line(app) ?? "App without a name") + " · " + (ApprovalText.line(window) ?? "window without a name")
    }
}

extension ApprovalText {
    /// Reasons are the Mac's own sentences and normally short.
    static func shortReason(_ line: String) -> String {
        line.count > 140 ? line.prefix(139) + "…" : line
    }
}
