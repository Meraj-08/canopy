import AppKit
import CanopyBrainClient

enum ParagraphIntent: Equatable {
    case new, selected, other, here, clarifyMoveThenBold, scrollThenBold, selectThenBold, move, bold

    static let documentPhrases: [(text: String, intent: ParagraphIntent)] = {
        let commands: [(String, String, ParagraphIntent)] = [
            ("wait", "use the other document", .other),
            ("wait", "instead, use the other document", .other),
            ("रुको", "दूसरे दस्तावेज़ में डालो", .other),
            ("रुको", "दूसरा डॉक्यूमेंट इस्तेमाल करो", .other),
            ("रुको", "दूसरा दस्तावेज़ इस्तेमाल करो", .other),
            ("रुको", "दूसरा डॉक्यूमेंट यूज़ करो", .other),
            ("ruko", "dusra document use karo", .other),
            ("ruko", "doosra document use karo", .other),
            ("wait", "use this document", .here),
            ("रुको", "इस दस्तावेज़ में डालो", .here),
            ("ruko", "is document mein daalo", .here)
        ]
        return commands.flatMap { prefix, text, intent in
            [text, prefix + " " + text, prefix + ", " + text].map { ($0, intent) }
        }
    }()

    private static let newDocumentPhrases: [(PipWatchLanguage, [String])] = [
        (.english, ["take this paragraph and put it in a new document", "put this paragraph in a new document",
                    "copy this paragraph to a new document"]),
        (.hindi, ["इस पैराग्राफ को नए दस्तावेज़ में डालो", "इस पैराग्राफ को नए डॉक्यूमेंट में डालो",
                  "इस पैराग्राफ को एक नए दस्तावेज़ में डाल दो", "इसे नए दस्तावेज़ में डालो"]),
        (.hinglish, ["is paragraph ko naye document mein daalo", "is paragraph ko new document mein daal do",
                     "ye paragraph new document me daal do"])
    ]

    private static func words(_ request: String) -> String? {
        CommandIntentParser.normalizeText(request, maxUTF8Length: 200, rejectEdgeNewlines: true)?
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!।"))
    }

    static func newDocumentLanguage(_ request: String) -> PipWatchLanguage? {
        guard let words = words(request) else { return nil }
        return newDocumentPhrases.first { $0.1.contains(words) }?.0
    }

    init?(_ request: String) {
        guard let words = Self.words(request) else { return nil }
        if let phrase = Self.documentPhrases.first(where: { $0.text == words }) {
            self = phrase.intent
            return
        }
        if Self.newDocumentPhrases.contains(where: { $0.1.contains(words) }) {
            self = .new
            return
        }
        switch words {
        case "put the selected text in a new document":
            self = .selected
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
    var excluded: Set<AXUIElement> = []
    var choices: [AXUIElement: ParagraphDocuments.Stamp]?
    var resumeStamp: ParagraphDocuments.Stamp?
    var resumeCaret: NSRange?
    var needsSourceCheck = false
    var sourceCurrent: Bool { !needsSourceCheck || source.isCurrent() }
    fileprivate var approvedRange: NSRange?
    var reviewCurrent: Bool {
        guard let destination, let approvedRange else { return false }
        return transfer.ready && sourceCurrent && destination.isCurrent(approvedRange)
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

    var formattingNotice: String? {
        guard source.reorder == nil else { return nil }
        let language = ParagraphIntent.newDocumentLanguage(transfer.original) ?? .english
        switch source.formatting {
        case .plain: return nil
        case .loss:
            return language.choose("Only plain text is copied. Formatting stays in the original.",
                                   "सिर्फ़ सादा टेक्स्ट कॉपी होगा। फ़ॉर्मैटिंग मूल दस्तावेज़ में रहेगी।",
                                   "Sirf plain text copy hoga. Formatting original document mein rahegi.")
        case .unreadable:
            return language.choose("Formatting may not be copied.", "फ़ॉर्मैटिंग शायद कॉपी न हो।",
                                   "Formatting shayad copy na ho.")
        }
    }

    var wireRequest: String {
        (remaining.first == "open" ? "New TextEdit document with " : "type ") + reference
    }

    func prepare(_ action: DesktopAction, executor: DesktopActionExecutor) -> Bool {
        guard transfer.ready, sourceCurrent, remaining.first == action.kind, executor.generalActions,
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
            guard let range = stamp.selection, resumeCaret == nil || resumeCaret == range,
                  range.length == 0 || source.reorder == range else { return false }
            destination = stamp
            approvedRange = range
            before = documents
            let ticket = transfer.ticket
            executor.paragraphWrite = ParagraphWrite(source: source, destination: stamp, reference: reference,
                current: { [weak self] in
                    guard let self else { return false }
                    return self.transfer.ticket == ticket && self.transfer.ready && self.sourceCurrent
                },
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
    func recordCreatedDocument(_ window: AXUIElement?, for move: ParagraphHandoff) {
        guard let window else { return }
        move.createdWindow = window
        // Creation may settle after the meter fenced the original task.
        if correctionPhase == .draining {
            heldParagraph?.excluded.insert(window)
        } else if paragraph === move, paragraphAllowed, let stamp = observeDocuments()?.inventory.values[window] {
            move.resumeStamp = stamp
            move.resumeCaret = paragraphCaret(stamp)
        }
    }

    func pauseParagraphIfNeeded(at now: ContinuousClock.Instant) {
        // Progress can still arrive during drain. Never resume a retired destination.
        pausedParagraph = paragraph != nil || paragraphEdit != nil || executor?.paragraphWrite != nil
            || executor?.paragraphBold != nil || executor?.paragraphSelection != nil
        guard pausedParagraph else { return }
        let move = paragraph
        let sent = move?.transfer.uncertain == true || move?.transfer.reachedDocument == true
        let original = move?.transfer
        clearParagraphAndPoints()
        pausedParagraph = true
        paragraphSent = sent
        executor?.paragraphWrite = nil
        executor?.paragraphBold = nil
        executor?.paragraphSelection = nil
        guard isLiveStreaming, !correctionFromText, let move, move.source.reorder == nil,
              var transfer = original, transfer.redirect() else { return }
        // Keep no executor, approval, command reference or plan. The old ticket
        // was cancelled above. A fingerprint permits only a fresh Resume review.
        transfer.hold(until: now + .seconds(45))
        let held = ParagraphHandoff(source: move.source, request: transfer.original)
        held.transfer = transfer
        held.gateToken = move.gateToken
        held.needsSourceCheck = true
        held.excluded = move.excluded
        held.resumeStamp = move.destination ?? move.resumeStamp
        held.resumeCaret = move.approvedRange ?? move.resumeCaret
        if let window = move.destination?.identity.window ?? move.createdWindow {
            held.excluded.insert(window)
        }
        heldParagraph = held
        scheduleExpiry(held)
    }

    func continueParagraph(_ intent: ParagraphIntent?, request: String) -> Bool {
        guard let held = heldParagraph, correctionPhase == .parked, !nativeActionPending else { return false }
        if let intent, micEnabled, isLiveStreaming {
            guard !reviewUnresolvedDriveIntent() else { return false }
            guard paragraphEnvironmentAllowed, !progressPrivate, held.transfer.ready,
                  held.gateToken == readGate.task, readGate.hasRead, canBeginTyped(),
                  acceptsFollowUp(request, target: foreground(), mode: .drive, ordinarySubmission: true),
                  held.sourceCurrent, let documents = observeDocuments() else {
                emergencyStop(reason: "Select the paragraph again.")
                return false
            }
            let options = candidates(for: held, in: documents)
            if options.isEmpty, held.choices != nil {
                emergencyStop(reason: "The documents changed. Select the paragraph again.")
                return false
            }
            if !options.isEmpty {
                held.choices = options
                held.resumeStamp = nil
                held.resumeCaret = nil
                let focused = foreground()?.window.flatMap { options[$0] }
                if focused == nil || (intent != .here && options.count > 1) {
                    // Keep only the already-parked recording. A reply must start after this prompt.
                    localVoicePause.park()
                    promptForDocument(options, listening: true)
                    return true
                }
            }
        }
        heldParagraph = nil
        held.expiry?.cancel()
        emergencyStop(reason: "Checking the document.", interrupted: true)
        guard held.transfer.ready, held.gateToken == readGate.task, readGate.hasRead,
              acceptsFollowUp(request, target: foreground(), mode: .drive, ordinarySubmission: true),
              paragraphAllowed, canBeginTyped(), held.sourceCurrent else {
            statusLine = "Select the paragraph again."
            return false
        }
        paragraph = held
        if let intent {
            held.resumeStamp = nil
            held.resumeCaret = nil
            return handleParagraph(intent, request: request)
        }
        guard !reviewUnresolvedDriveIntent(), let stamp = held.resumeStamp, let range = held.resumeCaret, range.length == 0,
              let target = foreground(), target.window == stamp.identity.window,
              observeDocuments()?.inventory.values[stamp.identity.window] == stamp,
              paragraphCaret(stamp) == range else {
            clearParagraphAndPoints()
            statusLine = "The document changed. Select the paragraph again."
            return false
        }
        held.destination = stamp
        held.resumeStamp = nil
        return startParagraph(held, target: target, new: false)
    }

    func clearParagraphAndPoints() {
        pendingSpokenPoints = nil
        draft.voiceHints.stage(nil, pendingReview: false)
        heldParagraph?.expiry?.cancel()
        heldParagraph?.transfer.cancel()
        heldParagraph = nil
        pausedParagraph = false
        paragraphSent = false
        paragraph?.expiry?.cancel()
        paragraph?.transfer.cancel()
        paragraph = nil
        clarifyingParagraph = false
        paragraphReceipt = nil
        paragraphEdit = nil
    }

    private func retainParagraph(_ handoff: ParagraphHandoff) {
        paragraph = handoff
        scheduleExpiry(handoff)
    }

    private func scheduleExpiry(_ handoff: ParagraphHandoff) {
        handoff.expiry?.cancel()
        handoff.expiry = Task { [weak self, weak handoff, deadline = handoff.transfer.deadline] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, let handoff, self.paragraph === handoff || self.heldParagraph === handoff else { return }
            self.emergencyStop(reason: "The selection expired. Select it again.")
        }
    }

    var paragraphAllowed: Bool {
        // Only a user-enabled local microphone joining an already admitted move.
        // Media-first connections still cannot start a paragraph task.
        let joined = taskStarted && isRunning && paragraph != nil && paragraph?.source.reorder == nil &&
            micEnabled && requestedVoice != nil && executor?.generalActions == true
        return paragraphEnvironmentAllowed && correctionPhase == .idle &&
            (joined || (!isLiveStreaming && !micEnabled))
    }

    private var paragraphEnvironmentAllowed: Bool {
        !external && !screenCaptureEnabled && !conversations.isPrivate && !reviewedVoice.isActive &&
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
        if intent == .new || intent == .selected {
            guard !isRunning, !nativeActionPending, grant == nil, currentTurn == nil,
                  canBeginTyped(), !reviewUnresolvedDriveIntent() else { return false }
            clearParagraphAndPoints()
            guard let target = foreground(), canStart(.drive, target: target),
                  let source = captureParagraph(target, cue, intent == .selected) else {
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
        if let previous { handoff.excluded.insert(previous) }
        handoff.needsSourceCheck = true
        handoff.resumeStamp = nil
        handoff.resumeCaret = nil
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
                _ = self.chooseDocument(handoff, explicit: intent == .here)
            }
            return true
        }
        return chooseDocument(handoff, explicit: intent == .here)
    }

    static let alreadyInserted = "The text reached TextEdit. Use Edit → Undo there if available. I didn’t paste again."

    private func candidates(for handoff: ParagraphHandoff, in documents: ParagraphDocuments)
        -> [AXUIElement: ParagraphDocuments.Stamp] {
        var excluded = handoff.excluded
        if let window = handoff.source.target.window { excluded.insert(window) }
        let inventory = documents.inventory
        let windows = inventory.candidates(excluding: excluded)
        return inventory.values.filter { window, stamp in
            windows.contains(window) && (handoff.choices == nil || handoff.choices?[window] == stamp)
        }
    }

    private func promptForDocument(_ options: [AXUIElement: ParagraphDocuments.Stamp], listening: Bool) {
        let names = options.values.compactMap { $0.identity.name }.sorted()
        let prompt = listening ? "Focus the document and say “Canopy, use this document”. "
            : "Focus the document and type “Use this document”. "
        statusLine = prompt + names.joined(separator: " • ")
        companion.displayReply(statusLine, listening: listening)
    }

    private func chooseDocument(_ handoff: ParagraphHandoff, explicit: Bool) -> Bool {
        if reviewUnresolvedDriveIntent() {
            clearParagraphAndPoints()
            return false
        }
        guard paragraphAllowed, handoff.transfer.ready, !isRunning, !nativeActionPending,
              canBeginTyped(), handoff.sourceCurrent, let documents = observeDocuments() else {
            clearParagraphAndPoints()
            statusLine = "I couldn’t check the documents. Select the paragraph again."
            return false
        }
        let options = candidates(for: handoff, in: documents)
        guard !options.isEmpty else {
            if handoff.choices != nil {
                clearParagraphAndPoints()
                statusLine = "The documents changed. Select the paragraph again."
                return false
            }
            statusLine = "Open the other TextEdit document, then type “Use this document”."
            return true
        }
        guard explicit || options.count == 1, let target = foreground(), let window = target.window,
              let stamp = options[window] else {
            promptForDocument(options, listening: false)
            return true
        }
        handoff.choices = nil
        handoff.destination = stamp
        handoff.resumeCaret = paragraphCaret(stamp)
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
