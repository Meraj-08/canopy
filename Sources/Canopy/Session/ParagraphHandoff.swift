import AppKit
import CanopyBrainClient

enum ParagraphIntent: Equatable {
    case new, other, here, clarifyMoveThenBold, scrollThenBold, selectThenBold, move, bold

    init?(_ request: String) {
        guard let normalized = CommandIntentParser.normalizeText(request, maxUTF8Length: 200,
                                                                 rejectEdgeNewlines: true) else { return nil }
        let words = normalized.trimmingCharacters(in: CharacterSet(charactersIn: ".!।"))
        switch words {
        case "take this paragraph and put it in a new document", "put this paragraph in a new document",
             "put the selected text in a new document", "copy this paragraph to a new document",
             "इस पैराग्राफ को नए दस्तावेज़ में डालो", "इस पैराग्राफ को नए डॉक्यूमेंट में डालो",
             "इस पैराग्राफ को एक नए दस्तावेज़ में डाल दो", "इसे नए दस्तावेज़ में डालो",
             "is paragraph ko naye document mein daalo", "is paragraph ko new document mein daal do",
             "ye paragraph new document me daal do":
            self = .new
        case "wait, use the other document", "wait use the other document", "use the other document",
             "instead, use the other document", "रुको, दूसरे दस्तावेज़ में डालो", "दूसरे दस्तावेज़ में डालो",
             "रुको, दूसरा डॉक्यूमेंट इस्तेमाल करो", "रुको, दूसरा दस्तावेज़ इस्तेमाल करो",
             "ruko, doosra document use karo", "ruko, dusra document use karo", "dusra document use karo":
            self = .other
        case "use this document", "इस दस्तावेज़ में डालो", "is document mein daalo":
            self = .here
        case "move paragraph up", "move the paragraph up", "move the paragraph", "move paragraph",
             "पैराग्राफ ऊपर करो", "paragraph upar karo":
            self = .move
        case "textedit bold selection", "bold selection", "bold the selection", "इसे बोल्ड करो", "bold karo":
            self = .bold
        case "scroll up and bold the selection", "scroll up", "ऊपर स्क्रॉल करो", "upar scroll karo":
            self = .scrollThenBold
        case "select the previous paragraph and bold it", "previous paragraph", "पिछला पैराग्राफ", "pichla paragraph":
            self = .selectThenBold
        default:
            guard case .compound(let clauses) = CommandIntentParser.parse(request), clauses.count == 2,
                  clauses[0] == .stroke(.shift(.up, .small)), case .correction(let last) = clauses[1],
                  ["make the heading bold", "heading bold कर दो", "heading bold kar do",
                   "शीर्षक बोल्ड कर दो"].contains(last.lowercased()) else { return nil }
            self = .clarifyMoveThenBold
        }
    }
}

@MainActor
final class ParagraphHandoff {
    static func matchesCommand(_ id: String, editing: Bool, transferring: Bool) -> Bool {
        !(editing && transferring) && id.hasPrefix("paragraph-") == (editing || transferring)
    }

    let source: ParagraphSource
    var transfer: ParagraphTransfer
    var reference = ""
    var remaining: [String] = []
    var destination: ParagraphDocuments.Stamp?
    var before: ParagraphDocuments?
    var createdWindow: AXUIElement?
    var gateToken: ReadContentGate.TaskToken?
    var confirmed = false
    private var approvedRange: NSRange?
    var reviewCurrent: Bool {
        guard let destination, let approvedRange else { return false }
        return transfer.ready && destination.isCurrent(approvedRange)
    }
    var expiry: Task<Void, Never>?

    init(source: ParagraphSource, request: String) {
        self.source = source
        transfer = ParagraphTransfer(original: request)
    }

    func plan(new: Bool) {
        reference = "canopy-selection-" + String((0..<24).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement()! })
        remaining = new ? ["open", "new_document", "type"] : ["type"]
    }

    var wireRequest: String {
        (remaining.first == "open" ? "New TextEdit document with " : "type ") + reference
    }

    func prepare(_ action: DesktopAction, executor: DesktopActionExecutor) -> Bool {
        guard transfer.ready, remaining.first == action.kind, executor.generalActions,
              let target = executor.observedTarget, DesktopTarget.foreground() == target,
              !executor.hasSensitiveContent else { return false }
        remaining.removeFirst()
        switch action.kind {
        case "open": return source.target == target && action.args.target == "TextEdit"
        case "new_document": return target.bundle == "com.apple.TextEdit"
        case "type":
            guard target.bundle == "com.apple.TextEdit", action.args.text == reference, action.args.review == "required",
                  let window = target.window, (window == source.target.window) == (source.reorder != nil),
                  let documents = ParagraphDocuments.observe(), let stamp = documents.inventory.values[window],
                  stamp.identity == executor.editDestination,
                  destination.map({ $0 == stamp && action.args.expect == nil }) ??
                    (action.args.expect == "new_document" && createdWindow == window) else { return false }
            guard let range = stamp.selection, range.length == 0 || source.reorder == range else { return false }
            destination = stamp
            approvedRange = range
            before = documents
            let ticket = transfer.ticket
            executor.paragraphWrite = ParagraphWrite(source: source, destination: stamp, reference: reference,
                current: { [weak self] in self?.transfer.ticket == ticket && self?.transfer.ready == true },
                begin: { [weak self] in self?.transfer.begin(ticket) == true })
            return true
        default: return false
        }
    }

    func settle(_ result: DesktopResult) {
        transfer.settle(result.dispatchCertainty)
        guard result.ok, result.verified, transfer.reachedDocument, let destination, let before else { return }
        confirmed = before.verified(destination, text: source.text)
    }
}

extension LiveSessionController {
    func pauseParagraphIfNeeded() {
        // Progress can still arrive during drain. Never resume a retired destination.
        pausedParagraph = paragraph != nil || paragraphEdit != nil || executor?.paragraphWrite != nil
            || executor?.paragraphBold != nil || executor?.paragraphSelection != nil
        guard pausedParagraph else { return }
        clearParagraphAndPoints()
        executor?.paragraphWrite = nil
        executor?.paragraphBold = nil
        executor?.paragraphSelection = nil
    }

    func clearParagraphAndPoints() {
        pendingSpokenPoints = nil
        draft.voiceHints.stage(nil, pendingReview: false)
        paragraph?.expiry?.cancel()
        paragraph?.transfer.cancel()
        paragraph = nil
        clarifyingParagraph = false
        paragraphReceipt = nil
        paragraphEdit = nil
    }

    private func retainParagraph(_ handoff: ParagraphHandoff) {
        paragraph = handoff
        handoff.expiry?.cancel()
        handoff.expiry = Task { [weak self, weak handoff, deadline = handoff.transfer.deadline] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, let handoff, self.paragraph === handoff else { return }
            self.emergencyStop(reason: "The selection expired. Select it again.")
        }
    }

    var paragraphAllowed: Bool {
        !external && !liveEnabled && !screenCaptureEnabled && !conversations.isPrivate &&
            !reviewedVoice.isActive && !isLiveStreaming && !micEnabled && correctionPhase == .idle &&
            !preferences.unreadable && preferences.effective.driveConsent && preferences.effective.confirmations &&
            plannerLocalOnly && activeMode == .drive && !backgroundSchedule.running &&
            lesson == nil && lessonResume == nil && pausedTask == nil && hudVisible != false
    }

    func handleParagraph(_ intent: ParagraphIntent, request: String, cue: SpokenPoint? = nil) -> Bool {
        guard paragraphAllowed else {
            if paragraph != nil { emergencyStop() }
            statusLine = "Use local Act with confirmations and stop sharing first."
            return false
        }
        if intent == .clarifyMoveThenBold {
            clarifyingParagraph = true
            statusLine = "Move the paragraph or scroll up? Select the heading for Bold."
            companion.displayReply(statusLine, listening: false)
            return true
        }
        if intent == .move {
            guard !isRunning, !nativeActionPending, grant == nil, currentTurn == nil,
                  canBeginTyped(), !reviewUnresolvedDriveIntent(), let target = foreground(),
                  let receipt = paragraphReceipt, let window = target.window, receipt.window == window,
                  let stamp = ParagraphDocuments.observe()?.inventory.values[window], stamp.identity == receipt,
                  let source = ParagraphSource.capture(target, reorder: true) else {
                statusLine = "Select the paragraph above and the one to move, then type “Move paragraph up”."
                return false
            }
            let handoff = ParagraphHandoff(source: source, request: request)
            handoff.destination = stamp
            return startParagraph(handoff, target: target, new: false)
        }
        if intent == .scrollThenBold || intent == .selectThenBold || intent == .bold {
            guard !isRunning, !nativeActionPending, grant == nil, currentTurn == nil,
                  canBeginTyped(), !reviewUnresolvedDriveIntent(), let target = foreground(),
                  let edit = ParagraphEdit(target: target, intent: intent),
                  (intent == .bold && !clarifyingParagraph) || edit.document.identity == paragraphReceipt else {
                statusLine = "Check the document and select the heading first."
                return false
            }
            return startParagraph(nil, target: target, new: false, edit: edit)
        }
        if intent == .new {
            guard !isRunning, !nativeActionPending, grant == nil, currentTurn == nil,
                  canBeginTyped(), !reviewUnresolvedDriveIntent() else { return false }
            clearParagraphAndPoints()
            guard let target = foreground(), canStart(.drive, target: target),
                  let source = ParagraphSource.capture(target, cue: cue) else {
                statusLine = cue == nil ? "Select a short paragraph in Notes or TextEdit." : Self.pointAgain
                return false
            }
            return startParagraph(ParagraphHandoff(source: source, request: request), target: target, new: true)
        }
        guard let handoff = paragraph else {
            statusLine = paragraphReceipt == nil ? "Select the paragraph again." : Self.alreadyInserted
            return true
        }
        let reached = handoff.transfer.reachedDocument
        let ready = handoff.source.reorder == nil && handoff.transfer.redirect()
        let previous = handoff.destination?.identity.window ?? handoff.createdWindow
        let ticket = handoff.transfer.ticket
        // Revoke all execution and approval state. Only the unspent selection
        // can cross this boundary. The previous task is never resumed.
        paragraph = nil
        handoff.expiry?.cancel()
        if isRunning { emergencyStop(reason: "Checking the other document.", interrupted: true) }
        guard ready else {
            handoff.transfer.cancel()
            statusLine = reached ? Self.alreadyInserted : "I couldn’t confirm the paste. Check TextEdit before trying again."
            return true
        }
        retainParagraph(handoff)
        if nativeActionPending {
            Task { [weak self, weak handoff] in
                while self?.nativeActionPending == true, let handoff, self?.paragraph === handoff {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                guard let self, let handoff, self.paragraph === handoff, handoff.transfer.ticket == ticket else { return }
                _ = self.chooseDocument(handoff, excluding: previous, explicit: intent == .here)
            }
            return true
        }
        return chooseDocument(handoff, excluding: previous, explicit: intent == .here)
    }

    static let alreadyInserted = "The text reached TextEdit. Use Edit → Undo there if available. I didn’t paste again."

    private func chooseDocument(_ handoff: ParagraphHandoff, excluding previous: AXUIElement?, explicit: Bool) -> Bool {
        if reviewUnresolvedDriveIntent() {
            clearParagraphAndPoints()
            return false
        }
        guard paragraphAllowed, handoff.transfer.ready, !isRunning, !nativeActionPending,
              canBeginTyped(), let documents = ParagraphDocuments.observe() else {
            clearParagraphAndPoints()
            statusLine = "I couldn’t check the documents. Select the paragraph again."
            return false
        }
        let inventory = documents.inventory
        let excluded = Set([previous, handoff.source.target.window].compactMap { $0 })
        let options = inventory.candidates(excluding: excluded)
        let names = options.compactMap { inventory.values[$0]?.identity.name }.sorted()
        guard !options.isEmpty else {
            statusLine = "Open the other TextEdit document, then type “Use this document”."
            return true
        }
        guard explicit || options.count == 1, let target = foreground(), let window = target.window,
              options.contains(window), let stamp = inventory.values[window] else {
            statusLine = "Focus the document and type “Use this document”. " + names.joined(separator: " • ")
            companion.displayReply(statusLine, listening: false)
            return true
        }
        handoff.destination = stamp
        return startParagraph(handoff, target: target, new: false)
    }

    func enterParagraphTask(_ handoff: ParagraphHandoff?) -> Bool {
        if let token = handoff?.gateToken {
            return readGate.task == token && readGate.hasRead
        }
        // The timed cue has already been resolved to the captured source.
        enterTask(resuming: false, alreadyRead: true)
        handoff?.gateToken = readGate.task
        return true
    }

    private func startParagraph(_ handoff: ParagraphHandoff?, target: DesktopTarget, new: Bool,
                                edit: ParagraphEdit? = nil) -> Bool {
        guard let goal = handoff?.transfer.original ?? edit?.wireRequest else { return false }
        paragraph = nil
        guard canStart(.drive, target: target), foreground() == target else { return false }
        invalidateGuidance()
        detachSession()
        guard beginTurn(goal: goal, target: target, mode: .drive) else { return false }
        guard reserve(goal, mode: .drive) else {
            finishTurn(.refused, summary: statusLine)
            return false
        }
        if let handoff {
            handoff.plan(new: new)
            retainParagraph(handoff)
        }
        paragraphEdit = edit
        beginHandoffProgress(goal: goal, mode: .drive)
        guard enterParagraphTask(handoff) else {
            emergencyStop(reason: "Select the paragraph again.")
            return false
        }
        pendingCorrection = nil
        resumeLiveMicrophone = false
        correctionScreenTarget = nil
        pauseExpiry?.cancel()
        progressID = nil
        taskSteps = []
        progressConversation = conversations.selectedID
        progressPrivate = conversations.isPrivate
        start(goal, mode: .drive, target: target, notes: nil, typed: !draft.reviewingVoice)
        return true
    }
}

/// A clarification carries no text from the completed handoff. Pin a fresh
/// editor and selection, and never infer a heading from document contents.
@MainActor
final class ParagraphEdit {
    let document: ParagraphDocuments.Stamp
    let scroll: Bool
    var selection: NSRange
    let boldOnly: Bool
    private enum Phase { case movement, moving, bold, finished }
    private var phase: Phase
    var wireRequest: String {
        boldOnly ? "TextEdit bold selection" : "TextEdit " + (scroll ? "scroll" : "select") + " then bold selection"
    }

    init?(target: DesktopTarget, intent: ParagraphIntent) {
        guard target.bundle == "com.apple.TextEdit", let window = target.window,
              let stamp = ParagraphDocuments.observe()?.inventory.values[window],
              let range = stamp.selection, intent == .selectThenBold ? range.length == 0 : range.length > 0 else { return nil }
        self.document = stamp
        self.scroll = intent == .scrollThenBold
        self.boldOnly = intent == .bold
        self.phase = intent == .bold ? .bold : .movement
        self.selection = range
    }

    private var movement: ReviewedParagraphSelection?
    var current: Bool { document.isCurrent(movement?.current ?? selection) }

    func accepts(_ action: DesktopAction, executor: DesktopActionExecutor) -> Bool {
        guard executor.generalActions, !executor.hasSensitiveContent, action.args.review == "required",
              document.identity == executor.editDestination, document.isCurrent(selection) else { return false }
        switch phase {
        case .bold:
            guard selection.length > 0, action.kind == "menu", action.args.target == "Format",
                  action.args.value == "Font > Bold" else { return false }
            phase = .finished
            executor.paragraphBold = ParagraphBold(document: document, range: selection)
        case .movement:
            guard scroll ? action.kind == "scroll" && action.args.dy == 210 && action.args.dx == 0 :
                action.kind == "press" && action.args.keys == "option+shift+up" else { return false }
            if !scroll {
                guard let step = document.previousParagraph(from: selection) else { return false }
                movement = step
                executor.paragraphSelection = step
            }
            phase = .moving
        case .moving, .finished:
            return false
        }
        return true
    }

    func advance(_ result: DesktopResult) {
        guard phase == .moving, result.verified, result.ok, result.dispatchCertainty == .observedEffect,
              let range = document.selection, range.length > 0,
              document.isCurrent(range),
              scroll ? range == selection : movement?.verified(range) == true else { return }
        movement = nil
        selection = range
        phase = .bold
    }
}
