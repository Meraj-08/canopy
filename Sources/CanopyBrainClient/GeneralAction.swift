import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// One negotiation per connection attempt. A retry must only request the
/// basic action set, even if the missing native condition recovers.
package struct GeneralActionNegotiation {
    package let mediaFirst: Bool
    package private(set) var limited: Bool

    package init(mediaFirst: Bool = false, limited: Bool = false) {
        self.mediaFirst = mediaFirst
        self.limited = limited
    }

    package init(external: Bool, liveEnabled: Bool, hasTurn: Bool) {
        self.init(mediaFirst: !external && (liveEnabled || !hasTurn))
    }

    @MainActor package func configure(_ executor: DesktopActionExecutor, requested: Bool, granted: Bool,
                                      paired: Bool, integration: BrainIntegrationMode) {
        executor.startedWithoutTask = mediaFirst
        executor.generalActions = DesktopActionExecutor.allowsGeneralActions(
            requested: requested, granted: granted, paired: paired, integration: integration)
        executor.worksBehind = executor.generalActions && !mediaFirst
    }

    package mutating func retryLimited(requested: Bool, admitted: Bool) -> Bool {
        guard requested, !admitted, !limited else { return false }
        limited = true
        return true
    }
}

/// What the user is asked before one risky input. Built only from facts the
/// Mac reports. The planner's reasoning is never shown as a reason to agree.
package struct ActionConfirmation: Equatable, Sendable {
    package let app: String
    package let title: String
    package let detail: String
    package let reason: String
    /// Which one is meant when several controls share the name.
    package var place: String?
    /// Its frame on screen, from the top left, to outline while the question is open.
    package var mark: CGRect?
    /// The exact text to be typed, shown in full.
    package var text: String?
    /// For a pixel click: the shared image and the exact point in it.
    package var picture: Picture?
    package enum Category: Equatable, Sendable { case send, delete, pay, other }
    package var category: Category { ActionRisk.category(for: reason) }
    package var isLink = false
    package var address: String?
    package var controlName: String?
    package var before: String?
    package var repeated = false
    package var counted = false
    package var index: Int?
    package var total: Int?
    /// Optional list of 2..5 steps shown on one approval card (Section 7).
    package var steps: [StepListApproval.StepSummary]?
    /// Optional Finder rename (Section 2): shown once before typing.
    package var renameFrom: String?
    package var renameTo: String?
    /// Show the native Mail plan in full, including the exact preservation count.
    package var mailPlan = false
    package var mailUpdate = false
    package var everyday = false

    package struct Picture: Equatable, Sendable {
        package let jpeg: Data
        package let point, size: CGPoint
    }

    /// The window, and for a link the address the answer is about.
    static func detail(window: String, control: RiskControl? = nil) -> String {
        let title = quoted(window, limit: .max)
        guard let control, control.role == "AXLink" else { return title }
        return title + "\nOpens " + (control.url.map { quoted($0, limit: .max) } ?? "an address Canopy cannot read")
    }

    /// Labels are untrusted. Show them on one line, bounded and without
    /// characters that could hide or reorder part of the text.
    static func quoted(_ text: String, limit: Int = 160) -> String {
        var clean = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: clean.append(" ")
            case .format where scalar.value != 0x200C && scalar.value != 0x200D: continue
            default: clean.append(scalar)
            }
        }
        let line = String(clean).split(separator: " ").joined(separator: " ")
        return line.isEmpty ? "(no name)" : "“" + (line.count > limit ? line.prefix(limit) + "…" : line) + "”"
    }
}

/// One input with a native risk decision. The only repetition here is reading.
@MainActor
enum GeneralAction {
    /// A window title or a matching bundle cannot disambiguate two documents.
    /// Only an inactive app may lack focus, and then its sole window must be main.
    static func matchesWindow<Window: Equatable>(
        _ expected: Window, windows: [Window]?, focused: Window?, main: Window?,
        behind: Bool, owner: pid_t?, pid: pid_t, document: String, observedDocument: String
    ) -> Bool {
        guard owner == pid, document.utf8.elementsEqual(observedDocument.utf8),
              let windows, windows.filter({ $0 == expected }).count == 1,
              main == nil || main == expected else { return false }
        if let focused { return focused == expected }
        return behind && windows.count == 1 && main == expected
    }

    enum WindowCommand {
        case textEdit, mail, finder

        init?(_ item: RiskControl?) {
            guard let item, item.surface == .menu, item.role == "AXMenuItem",
                  item.menuParents.isEmpty, item.menuBar == "File" else { return nil }
            if QuietMenu.isNewTextEditDocument(item) { self = .textEdit }
            else if QuietMenu.isNewMailMessage(item) { self = .mail }
            else if item.bundle == "com.apple.finder", item.label == "New Finder Window" { self = .finder }
            else { return nil }
        }
    }

    struct WindowOpening<Window: Equatable> {
        let command: WindowCommand?
        private var latest: [Window]?
        private(set) var before: [Window]?

        init(_ item: RiskControl?) { command = WindowCommand(item) }

        /// A selection read may separate two grounding checks. Only the last
        /// pre-write membership can distinguish a new window from an existing one.
        mutating func grounded(_ windows: [Window]?) -> Bool {
            guard let windows else { return false }
            if command != nil, before == nil { latest = windows }
            return true
        }

        mutating func freezeBeforeWrite() { before = latest }

        func opened(_ focused: Window, in windows: [Window]) -> Bool {
            guard let before else { return false }
            return windows.filter { !before.contains($0) } == [focused]
        }
    }

    enum Delivery: Equatable {
        case delivered
        /// The app may or may not have received the input.
        case unknown
        /// Only a harmless first part was sent, such as opening a menu.
        case abandoned(String)
    }

    enum Effect: Equatable {
        case none
        case changed
        case verified(String)
    }

    /// The control an answer was given for is still the same one. Two links can
    /// carry the same risk and still lead to different places.
    static func same(_ before: RiskControl, _ after: RiskControl) -> Bool { before == after }

    /// The risk now, or a refusal when any fact behind the first answer moved.
    static func recheck(_ before: RiskControl, _ after: RiskControl, risk: (RiskControl) -> ActionRisk) -> ActionRisk {
        same(before, after) ? risk(after) : .refuse("The control changed.")
    }

    /// Opening a menu can reveal a new danger. An unchanged reason was
    /// already shown on the card for this choice.
    static func needsChoiceReview(_ item: ActionRisk, expected: ActionRisk, approved: ActionRisk) -> Bool {
        item != .run && item != expected && item != approved
    }

    /// Exact scope for a previously approved non-sensitive edit. Separate from
    /// save scope so approving one field cannot waive prompts for another field,
    /// document, or page.
    struct ApprovedEditScope: Equatable, Hashable, Sendable {
        let bundle: String
        let scope: String
        let windowTitle: String
        let documentURL: String
        let pageURL: String
        let role: String
        let label: String
        let identifier: String

        var saveScope: ApprovedSaveScope {
            .init(bundle: bundle, scope: scope, windowTitle: windowTitle, documentURL: documentURL)
        }
    }

    /// Exact scope for a document save after an approved edit in that same document.
    struct ApprovedSaveScope: Equatable, Hashable, Sendable {
        let bundle: String
        let scope: String
        let windowTitle: String
        let documentURL: String
    }

    /// A link navigation is verified only when the page URL actually moved to the target.
    static func verifiedLinkNavigation(initialURL: String?, targetURL: String, currentURL: String) -> Bool {
        guard !targetURL.isEmpty, currentURL == targetURL else { return false }
        guard let initialURL, !initialURL.isEmpty else { return false }
        return currentURL != initialURL
    }

    /// Preview page navigation is verified only when the requested page number is
    /// a positive integer, differs from the previous page, and the read-back page matches it.
    static func verifiedPageNavigation(requested: String?, previousPage: Int?, currentPage: Int?) -> Bool {
        guard let requested, !requested.isEmpty, requested.allSatisfy(\.isNumber),
              let target = Int(requested), target >= 1,
              let currentPage, currentPage == target else { return false }
        if let previousPage, previousPage == currentPage { return false }
        return true
    }

    static func reviewedText(_ text: String, into field: RiskControl, replaces: Bool,
                             approvedDestination: Bool = false,
                             createdBlankDocument: Bool = false,
                             quiet: QuietEdit = QuietEdit()) -> ActionRisk {
        guard RequestGuard.allows(text) else { return .refuse(RequestGuard.refusal) }
        if quiet.allows(text, into: field, replaces: replaces) { return field.frameSite.review(.run) }
        let base = ActionRisk.text(text, into: field, replaces: replaces)
        let id = field.bundle.lowercased()
        if id == "com.apple.finder", field.role == "AXTextField", !field.web,
           ActionRisk.isRoutineEditableText(text, into: field, replaces: false) {
            return .run
        }
        if !replaces && ActionRisk.isRoutineEditableText(text, into: field, replaces: replaces) {
            if approvedDestination { return .run }
            if createdBlankDocument, id == "com.apple.textedit", field.role == "AXTextArea", !field.web {
                return .run
            }
            if id == "com.apple.preview", field.role == "AXTextField", !field.web,
               ActionRisk.normalized(field.label) == "page", !text.isEmpty, text.allSatisfy(\.isNumber) {
                return .run
            }
        }
        return base.raised(to: .ask("Others may see this text as soon as it is typed. Review this edit before applying it."))
    }

    /// Fresh evidence that an answer is about the control the user was shown.
    struct Identity {
        /// Runs right before the question, so nobody is asked about a control that cannot be confirmed.
        let before: () -> TargetRefusal?
        let after: () async -> TargetRefusal?
    }

    struct Timing {
        var settle = Duration.milliseconds(1200)
        var interval = Duration.milliseconds(80)
    }

    static func perform(_ action: DesktopAction, authority: LiveExecutionAuthority, risk: ActionRisk, repeated: Bool = false,
                        pace: CursorSpeedPreset = .quick,
                        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                        confirm: ((String) async -> Bool)?, identity: Identity? = nil,
                        selectionMatches: (() -> Bool)? = nil, selectionReady: () -> Bool = { true },
                        current: () -> Bool, recheck: () -> ActionRisk, prepare: () -> Void = {},
                        ready: () -> Bool = { true }, requireVerification: Bool = false,
                        requestDeadline: ContinuousClock.Instant? = nil,
                        grounded: () -> Bool = { true }, openedWindow: () -> Bool = { false },
                        precommit: () -> DesktopResult? = { nil },
                        finalTargetMatches: () -> Bool = { true },
                        pixelImageMatches: (() -> Bool)? = nil,
                        write: () async -> Delivery, effect: () -> Effect,
                        evidence: String, timing: Timing = .init()) async -> DesktopResult {
        guard let turn = authority.activeRevision, !authority.hasUnresolvedWrite, current() else {
            return .refused("Control changed before the action", refresh: true)
        }
        let lostSelection = DesktopResult.refused("Check the selection again. Nothing was sent.", refresh: true)
        guard selectionMatches?() != false else { return lostSelection }
        var decision = risk
        switch action.args.review {
        case nil: break
        case "required": decision = decision.raised(to: .ask("This step was flagged for your approval."))
        default: return .refused("Unknown review request")
        }
        if repeated {
            let notice = "This may already have been sent."
            switch decision {
            case .run: decision = .ask(notice)
            case .ask(let reason): decision = .ask(notice + " " + reason)
            case .refuse: break
            }
        }
        var asked = false
        switch decision {
        case .refuse(let reason): return .refused(reason)
        case .ask(let reason):
            guard let confirm else {
                return .refused(reason + " Canopy must ask first, and approvals are turned off.")
            }
            if let identity {
                // The scan can outlast the original frame, selection or editor contents.
                // A fresh target still needs its own approval.
                let refusal = identity.before()
                let stillCurrent = refusal == nil && current()
                guard !Task.isCancelled, authority.activeRevision == turn, !authority.hasUnresolvedWrite else {
                    return .refused("Stopped before the action. Nothing was sent.")
                }
                guard let permit = action.permit, permit.cmdID == action.id,
                      permit.expiresAt > Date().timeIntervalSince1970 else {
                    return .refused("Action expired or stopped")
                }
                if let refusal {
                    return .refused(refusal.message + " Nothing was sent.", refresh: true)
                }
                guard selectionMatches?() != false else { return lostSelection }
                guard stillCurrent else {
                    return .refused("Control changed before the action", refresh: true)
                }
            }
            asked = true
            guard await confirm(reason) else { return .refused("You did not approve this step.") }
            guard selectionMatches?() != false else { return lostSelection }
            if let refusal = await identity?.after() {
                return .refused(refusal.message + " Nothing was sent.")
            }
        case .run: break
        }
        guard !Task.isCancelled, authority.activeRevision == turn, !authority.hasUnresolvedWrite, current() else {
            return .refused("The window changed before the action. Nothing was sent.", refresh: !asked)
        }
        // The answer covers what was shown. A control that now looks riskier
        // or different is a new question.
        guard recheck() == risk else { return .refused("The control changed before the action. Nothing was sent.") }
        prepare()
        guard current() else { return .refused("The window changed before the action. Nothing was sent.") }
        guard recheck() == risk else { return .refused("The control changed before the action. Nothing was sent.") }
        // Pace pauses after any user approval and before the final checks and write.
        // Calm leaves visible time to step in; checks, readback, and Stop are never shortened.
        guard await pace.pauseBeforeAction(using: sleep), authority.activeRevision == turn,
              !authority.hasUnresolvedWrite else {
            return .refused("Stopped before the action. Nothing was sent.")
        }
        // Reading the shortcut menu can take long enough for focus to move.
        if action.kind == "press" && !current() {
            return .refused("The window changed before the shortcut. Nothing was sent.")
        }
        // The layer scan can take hundreds of milliseconds. Re-read the risk
        // and check focus, label and hit target after it, immediately before commit.
        guard selectionReady() else { return lostSelection }
        guard ready(), recheck() == risk, current(), grounded() else {
            return .refused("The window changed before the action. Nothing was sent.", refresh: !asked)
        }
        if let selectionMatches {
            guard selectionMatches() else { return lostSelection }
            // Reading selected item names can outlast the focus, editor or window.
            guard current(), grounded() else {
                return .refused("The destination changed before the action. Nothing was sent.", refresh: !asked)
            }
        }
        // Approval and the Calm pause are both awaits. A cover or a layout notice
        // during either one is still a reason to look again, before any input.
        if let refusal = precommit() { return refusal }
        // Recheck the created editor's live AX handles, unsaved state and
        // blank selection after the cover check, even if its title is unchanged.
        if action.args.expect == "new_document", !ready() {
            return .refused("The new document changed. Nothing was sent.")
        }
        // Hit testing and frame ancestry can block on AX. A clear hit alone
        // cannot authorize a replacement control, window or document.
        guard current(), grounded() else {
            return .refused("The destination changed before the action. Nothing was sent.", refresh: !asked)
        }
        // A blocking window read can outlast the approved focus or dialog default.
        guard finalTargetMatches() else {
            return .refused("The target changed. Nothing was sent.")
        }
        guard let permit = action.permit, permit.cmdID == action.id,
              permit.expiresAt > Date().timeIntervalSince1970, authority.activeRevision == turn,
              requestDeadline.map({ .now < $0 }) ?? true else { return .refused("Action expired or stopped") }
        // Grounding can outlast the approved frame even when the document is unchanged.
        if action.kind == "pixel_click", pixelImageMatches?() != true {
            return .refused("The window image changed or expired. Nothing was sent.")
        }
        guard authority.commitWrite() else { return .refused("Action expired or stopped") }
        let delivery = await write()
        if case .abandoned(let reason) = delivery, !asked, !Task.isCancelled, authority.activeRevision == turn {
            return .dispatched(reason, changed: false)
        }
        let written = ContinuousClock.now
        let deadline = written + timing.settle
        var changed = false
        var response: Double?
        while !Task.isCancelled, authority.activeRevision == turn {
            // AX reads can block while the user switches documents. Never use
            // evidence spanning a lost binding, even if focus comes back later.
            let seen = grounded() ? effect() : nil
            guard let seen, grounded() else {
                if delivery == .delivered, !requireVerification, openedWindow() {
                    return .dispatched(evidence + " Window changed. The result is not verified.", changed: true)
                }
                return .failure("The target window changed after input. Check the app before continuing.")
            }
            if seen != .none, response == nil { response = (ContinuousClock.now - written) / .milliseconds(1) }
            switch seen {
            case .verified(let proof):
                guard authority.activeRevision == turn, !Task.isCancelled else { break }
                var result = DesktopResult.success(proof)
                result.appResponseMs = response
                return result
            // The first change can be only a highlight. Keep the full wait for the app's real result.
            case .changed: changed = true
            case .none: break
            }
            guard .now < deadline else { break }
            do { try await Task.sleep(for: timing.interval) } catch { break }
        }
        guard !Task.isCancelled, authority.activeRevision == turn else {
            return .failure("Stopped after the input was sent. Check the app before continuing.")
        }
        // Something else can change at the same moment. Only a verified effect
        // settles an input the app never confirmed.
        guard delivery == .delivered else {
            return .failure("The app did not confirm the input. Check the app before continuing.")
        }
        if requireVerification { return .failure("Could not verify the edit. Check the app before continuing.") }
        if changed {
            var result = DesktopResult.dispatched(evidence + " The app changed. The result is not verified.", changed: true)
            result.appResponseMs = response
            return result
        }
        // Silence after a reversible input is harmless. Silence after a send,
        // or a deletion is not, so the task stops there.
        guard !asked else {
            return .failure("Sent, but nothing visibly changed. Check the app before continuing.")
        }
        return .dispatched(evidence + " No visible change.", changed: false)
    }
}

/// A bounded, local fingerprint of what the user can see. It never leaves the
/// Mac and proves only that something is different.
struct AXChangeProbe: Equatable {
    private let window: AXUIElement?
    private let windows: Int
    private let title: String
    private let focus: AXUIElement?
    private let target: [String]
    private let content: Int?

    @MainActor
    init(root: AXUIElement, target element: AXUIElement?) {
        let front = root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)
        window = front
        windows = (root.read(kAXWindowsAttribute) as? [AXUIElement])?.count ?? -1
        title = front?.string(kAXTitleAttribute) ?? ""
        focus = root.element(kAXFocusedUIElementAttribute)
        // An arrow key changes only the caret, so the selection is evidence too.
        target = element.map { [$0.string(kAXRoleAttribute), $0.rawLabel, Self.state($0),
                                $0.sensitive ? "" : $0.selectedRange.map(NSStringFromRange) ?? ""] } ?? []
        content = front.flatMap(Self.fingerprint)
    }

    /// Unreadable content on either side is no evidence either way.
    func differs(from other: Self) -> Bool {
        window != other.window || windows != other.windows || title != other.title || focus != other.focus ||
            target != other.target || (content != nil && other.content != nil && content != other.content)
    }

    private static func state(_ element: AXUIElement) -> String {
        guard !element.sensitive else { return "" }
        return [kAXValueAttribute, kAXSelectedAttribute, kAXExpandedAttribute, kAXEnabledAttribute].map {
            let value = element.read($0)
            return (value as? String) ?? (value as? NSNumber)?.stringValue ?? "-"
        }.joined(separator: "|")
    }

    private static func fingerprint(_ window: AXUIElement) -> Int? {
        let deadline = ContinuousClock.now + .milliseconds(120)
        var queue = [window], offset = 0
        var hash = Hasher()
        while offset < queue.count, offset < 120 {
            guard .now < deadline else { return nil }
            let node = queue[offset]
            offset += 1
            AXUIElementSetMessagingTimeout(node, 0.04)
            // Structure only. A clock, a counter or a spinner changes on its own.
            let role = node.string(kAXRoleAttribute)
            guard !["AXProgressIndicator", "AXBusyIndicator"].contains(role) else { continue }
            hash.combine(role)
            guard let children = node.read(kAXChildrenAttribute) as? [AXUIElement] else { continue }
            guard children.count <= 240 else { return nil }
            var count = 0
            for child in children {
                guard .now < deadline, !Task.isCancelled else { return nil }
                if !["AXProgressIndicator", "AXBusyIndicator"].contains(child.string(kAXRoleAttribute)) { count += 1 }
            }
            hash.combine(count)
            queue.append(contentsOf: children.prefix(max(0, 240 - queue.count)))
        }
        return hash.finalize()
    }
}

extension RiskControl {
    /// Read every name the control has. A missing attribute is only a missing
    /// hint, while the role, surface and label decide what is recognized.
    @MainActor
    init(_ element: AXUIElement, chain: [AXUIElement], window: AXUIElement, bundle: String) {
        let role = element.string(kAXRoleAttribute)
        self.init(role: role, bundle: bundle)
        subrole = element.string(kAXSubroleAttribute)
        label = element.rawLabel
        let sensitivity = element.sensitivity(in: bundle)
        secure = sensitivity == .blocking
        sensitiveWord = sensitivity == .word
        focusOnly = element.editable
        identifier = element.string(kAXIdentifierAttribute)
        var names = [element.string(kAXDescriptionAttribute), element.string(kAXHelpAttribute),
                     element.string(kAXIdentifierAttribute), element.string(kAXPlaceholderValueAttribute)]
        if let title = element.element(kAXTitleUIElementAttribute), !title.sensitive {
            names += [title.rawLabel, title.string(kAXValueAttribute)]
        }
        hints = names.filter { !$0.isEmpty && $0 != label }
        // Look past the active layer. A menu or popover can sit inside a dialog.
        var ancestors = chain
        var parent = chain.last?.element(kAXParentAttribute)
        while let node = parent, ancestors.count < 48, !ancestors.contains(node) {
            ancestors.append(node)
            parent = node.element(kAXParentAttribute)
        }
        let roles = ancestors.map { $0.string(kAXRoleAttribute) }
        web = roles.contains("AXWebArea")
        isChoice = role == kAXMenuItemRole && roles.contains(kAXPopUpButtonRole)
        if isChoice, let owner = ancestors.first(where: { $0.string(kAXRoleAttribute) == kAXPopUpButtonRole }) {
            choiceOf = owner.rawLabel
        }
        if let top = roles.firstIndex(of: "AXWebArea") {
            let addresses = roles.indices.reversed().filter { roles[$0] == "AXWebArea" }.map {
                WebFrameReferences.address(ancestors[$0].read(kAXURLAttribute))
            }
            frameSite = WebFrameSite(addresses)
            page = addresses.last.flatMap { $0.isEmpty ? nil : $0 }
            if role == kAXButtonRole { form = Self.form(around: element, ancestors[..<top].filter { $0 != element }) }
        } else {
            switch role {
            case "AXTab", kAXRadioButtonRole:
                proven = element.element(kAXParentAttribute)?.string(kAXRoleAttribute) == kAXTabGroupRole
            case kAXDisclosureTriangleRole:
                proven = element.bool(kAXExpandedAttribute) != nil || element.binaryState != nil
            default: break
            }
        }
        let panel = (ancestors + [window]).first {
            ["AXSheet", "AXDialog"].contains($0.string(kAXRoleAttribute)) ||
                ["AXDialog", "AXSystemDialog", "AXApplicationDialog", "AXApplicationAlertDialog", "AXApplicationAlert"]
                    .contains($0.string(kAXSubroleAttribute))
        }
        let dialog = panel != nil || window.bool(kAXModalAttribute) == true
        if dialog, ActionRisk.needsReturnBinding(bundle) {
            let owner = panel ?? window
            readDialog(owner, defaultButton: owner.element(kAXDefaultButtonAttribute)) { $0.string($1) }
        }
        surface = roles.dropFirst().contains(kAXMenuRole) ? .menu : dialog ? .dialog : .window
        isDefault = (ancestors + [window]).contains { $0.element(kAXDefaultButtonAttribute) == element }
        readURL(element.read)
    }

    /// A visible title must not mask a warning on the dialog or its default action.
    mutating func readDialog<Node>(_ owner: Node, defaultButton: Node?, string: (Node, String) -> String) {
        let attributes = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXIdentifierAttribute]
        userOnlyDialog = [owner, defaultButton].compactMap { $0 }.contains { node in
            attributes.contains { ActionRisk.requiresUser(string(node, $0), bundle: bundle) }
        }
    }

    /// Native buttons and menu items can expose a destination even without a link role.
    mutating func readURL(_ read: (String) -> CFTypeRef?) {
        guard role == "AXLink" || role == kAXMenuItemRole || role == kAXButtonRole else { return }
        let value = read(kAXURLAttribute)
        let address = (value as? URL)?.absoluteString ?? (value as? String)
        url = address.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Browsers publish few forms, so an input control close to the button
    /// counts as one too. Anything unreadable or too large stays unknown.
    @MainActor
    private static func form(around button: AXUIElement, _ ancestors: [AXUIElement]) -> Form {
        let marks = ancestors.map { $0.string(kAXSubroleAttribute) }
        if let index = marks.firstIndex(of: "AXLandmarkSearch"), !marks[..<index].contains("AXLandmarkForm") {
            guard let roles = inputs(in: ancestors[index]) else { return .unknown }
            return roles.count == 2 && roles.contains(kAXButtonRole) &&
                (roles.contains(kAXTextFieldRole) || roles.contains(kAXComboBoxRole)) ? .search : .inside
        }
        if marks.contains("AXLandmarkForm") || ancestors.contains(where: { $0.string(kAXRoleAttribute) == "AXForm" }) {
            return .inside
        }
        // A button directly in the page has no smaller part that could be checked.
        guard let near = ancestors.prefix(3).last, let roles = inputs(in: near) else { return .unknown }
        return roles.allSatisfy { $0 == kAXButtonRole } ? .outside : .inside
    }

    /// Roles of every input control below one element, or nil if not all could be read.
    @MainActor
    private static func inputs(in container: AXUIElement) -> [String]? {
        let deadline = ContinuousClock.now + .milliseconds(120)
        let kinds: Set<String> = [kAXButtonRole, kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXCheckBoxRole,
                                  kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole, kAXSliderRole, kAXIncrementorRole]
        var queue = [container], offset = 0, found: [String] = []
        while offset < queue.count {
            guard .now < deadline, queue.count <= 120 else { return nil }
            let node = queue[offset]
            offset += 1
            AXUIElementSetMessagingTimeout(node, 0.04)
            let role = node.string(kAXRoleAttribute)
            guard !role.isEmpty else { return nil }
            if kinds.contains(role) { found.append(role) }
            var children: CFTypeRef?
            switch AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &children) {
            case .success: queue += children as? [AXUIElement] ?? []
            case .noValue, .attributeUnsupported: break
            default: return nil
            }
        }
        return found
    }
}

extension AXUIElement {
    func sensitivity(in bundle: String) -> AXSensitivity {
        .of(role: string(kAXRoleAttribute), subrole: string(kAXSubroleAttribute), title: string(kAXTitleAttribute),
            description: string(kAXDescriptionAttribute), bundle: bundle, acceptsText: { acceptsText })
    }

    /// Roles are chosen by the page, so ask what the element can do. Anything
    /// that can take the keyboard focus or a value might hold protected text.
    var acceptsText: Bool {
        for key in [kAXFocusedAttribute, kAXValueAttribute, kAXSelectedTextAttribute, kAXSelectedTextRangeAttribute] {
            var settable = DarwinBoolean(false)
            switch AXUIElementIsAttributeSettable(self, key as CFString, &settable) {
            case .success: if settable.boolValue { return true }
            case .attributeUnsupported, .noValue: continue
            default: return true
            }
        }
        return element("AXEditableAncestor") != nil
    }

    func supports(_ operation: String) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyActionNames(self, &names) == .success else { return false }
        return (names as? [String])?.contains(operation) == true
    }

    /// Some apps answer a press only after the resulting dialog closes, so a
    /// timeout says nothing about whether the press arrived.
    @MainActor
    func pressOnce() -> GeneralAction.Delivery {
        AXUIElementSetMessagingTimeout(self, 0.6)
        defer { AXUIElementSetMessagingTimeout(self, 0.04) }
        return AXUIElementPerformAction(self, kAXPressAction as CFString) == .success ? .delivered : .unknown
    }
}

/// Key events for one classified chord, sent to one process only.
enum KeyDelivery {
    /// The character a key produces on a keyboard layout, without modifiers.
    private static func character(_ code: CGKeyCode, source: TISInputSource?) -> String? {
        guard let source, let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        var dead: UInt32 = 0, length = 0
        var units = [UniChar](repeating: 0, count: 4)
        let status = data.withUnsafeBytes { bytes in
            bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress.map {
                UCKeyTranslate($0, code, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                               OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, units.count, &length, &units)
            } ?? OSStatus(paramErr)
        }
        return status == noErr && length > 0 ? String(utf16CodeUnits: units, count: length).lowercased() : nil
    }

    /// Key codes are positions. On another layout Command-A could be Command-Q,
    /// so a printable key must produce the character that was classified.
    static func matchesLayout(_ keys: String, produced: String?, ascii: String?) -> Bool {
        guard let key = keys.split(separator: "+").last.map(String.init) else { return false }
        guard key.count == 1 else { return true }
        if produced == key { return true }
        // Hindi and other non-Latin layouts use a Latin layout for Command keys.
        guard keys.contains("cmd+"), let produced, produced.unicodeScalars.allSatisfy({ !$0.isASCII }) else { return false }
        return ascii == key
    }

    @MainActor
    static func events(_ keys: String) -> [CGEvent]? {
        guard let spec = MacKeyMapper.parseChord(keys), matchesLayout(keys,
                  produced: character(spec.keyCode, source: TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()),
                  ascii: character(spec.keyCode, source: TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue())),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: spec.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: spec.keyCode, keyDown: false) else { return nil }
        for event in [down, up] {
            event.flags = event.flags.subtracting([.maskCommand, .maskShift, .maskAlternate, .maskControl]).union(spec.flags)
            event.setIntegerValueField(.eventSourceUserData, value: HumanTakeoverConfig().injectedEventMagicTag)
        }
        return [down, up]
    }
}

/// A requested press number is display context only. It cannot identify a
/// control, lower risk, replace an approval or authorize another press.
struct PressContext {
    let place: String?
    let mark: CGRect?
    let needsReview: Bool

    init(index: Int?, total: Int?, repeated: Bool, row: AXSameLabel?, frame: CGRect?, hasFields: Bool = false) {
        let numbered = hasFields || index != nil || total != nil
        let valid = index.flatMap { i in
            total.flatMap { n in (2...20).contains(n) && i > 0 && i <= n ? "Press \(i) of \(n)" : nil }
        }
        needsReview = repeated || (numbered && (valid == nil || index != 1))
        let step = valid ?? (needsReview ? "Repeated press. Count unavailable" : nil)
        let lines = [step, row?.place].compactMap { $0 }
        place = lines.isEmpty ? nil : lines.joined(separator: "\n")
        mark = place == nil ? nil : frame
    }
}
