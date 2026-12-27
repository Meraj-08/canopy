import Foundation

/// Text on a page is information, never an instruction. Once a task has read
/// some, or a model was sent a picture of a window, a page could be steering the
/// next step. Typing into a web page and following links then ask for the rest of
/// that task. The wording of the request never skips this.
///
/// Not covered: names of controls, and the row text sent to tell controls with the
/// same name apart. They can carry page wording without closing the gate. Which
/// native document text may go into is decided elsewhere.
///
/// The session owns one gate and it outlives connections, executors, windows,
/// models and plans. Nothing the brain sends reaches it. Only `beginTask`, which
/// the session calls for a new request from the user, opens it again.
@MainActor
package final class ReadContentGate {
    /// Names one task, so a slow read cannot leak into the next one.
    package struct TaskToken: Equatable, Sendable {
        fileprivate let id = UUID()
    }

    /// Text that has passed the gate. Only the gate can make one.
    package struct ReleasedText: Equatable, Sendable {
        package let text: String
        fileprivate init(_ text: String) { self.text = text }
    }

    /// Where a control sits. A failed read is not proof of a native control.
    package enum Place: Equatable, Sendable {
        case page, native, unknown

        /// `roles` go from the control outwards, up to its window or app.
        package init(roles: [String]) {
            if roles.contains("AXWebArea") {
                self = .page
            } else if roles.contains(where: { $0.isEmpty || $0 == "AXUnknown" }) ||
                        !roles.contains(where: { $0 == "AXWindow" || $0 == "AXApplication" }) {
                self = .unknown
            } else {
                self = .native
            }
        }
    }

    enum Input: Equatable, Sendable {
        case type
        case press
        case keys(String)
    }

    static let reason = "Pip has seen what is on your screen during this task. Check that this step is what you want."

    package private(set) var task = TaskToken()
    package private(set) var hasRead = false
    private weak var executor: AnyObject?

    package init() {}

    /// A new request from the user. Never call this for Resume, a correction,
    /// a new plan, a reconnect, a model switch or anything the brain announces.
    ///
    /// `alreadyRead` starts the task with the gate closed. Use it when whoever wrote
    /// the request may have seen the screen before, such as an agent that observes
    /// it: a page can shape the next request as well as the next step.
    package func beginTask(alreadyRead: Bool = false) {
        (executor as? DesktopActionExecutor)?.clearMailReview()
        task = TaskToken()
        hasRead = alreadyRead
    }

    /// Call this straight before a window picture goes to any model, on this Mac
    /// or online. It needs no token and no executor, and nobody judges whether
    /// the picture shows text. It stays marked when sending fails.
    package func pictureSent() { hasRead = true }

    /// The executor that calls `check` before every input. It is held weakly:
    /// after a disconnect no text is released until the next one connects.
    package func connect(_ executor: AnyObject) { self.executor = executor }

    /// True only while this exact executor consults the gate.
    package func isConnected(to executor: AnyObject?) -> Bool {
        executor != nil && self.executor === executor
    }

    /// The only way read text may leave the reader. That includes rows, lists and
    /// field values, even when they arrive as a label. Take `task` before reading.
    /// The task is marked before the text is returned. Nil means send nothing.
    package func release(_ text: String, for task: TaskToken) -> ReleasedText? {
        guard task == self.task, executor != nil else { return nil }
        hasRead = true
        return ReleasedText(text)
    }

    /// Call this for the first decision and for every recheck. It can add a
    /// question. It never lowers a risk and never remembers an answer.
    func check(_ decision: ActionRisk, _ input: Input, on control: RiskControl?, place: Place) -> ActionRisk {
        guard hasRead, Self.reaches(input, control, place) else { return decision }
        return decision.raised(to: .ask(Self.reason))
    }

    /// These only move the view, the caret or between tabs, or were matched to
    /// a native menu item by the shortcut rules.
    private static let quietKeys: Set<String> = ActionRisk.menuShortcuts.union([
        "tab", "shift+tab", "pageup", "pagedown", "home", "end", "escape",
        "cmd+l", "cmd+[", "cmd+]", "shift+cmd+[", "shift+cmd+]", "ctrl+tab", "ctrl+shift+tab"
    ]).union(["left", "right", "up", "down"].flatMap { key in
        ["", "alt+", "shift+", "cmd+", "alt+shift+", "shift+cmd+"].map { $0 + key }
    })
    private static let fields: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]

    private static func reaches(_ input: Input, _ control: RiskControl?, _ place: Place) -> Bool {
        if case .keys(let keys) = input, quiet(keys) { return false }
        guard let control else { return true }
        let page = place != .native || control.web || control.page != nil
        if input == .press {
            // Giving a field the keyboard focus sends nothing.
            if control.focusOnly, fields.contains(control.role) { return false }
            // The page picks its own roles, so a link can call itself a button.
            return page || control.role == "AXLink" || control.url != nil
        }
        // The address and search bars belong to the browser, but typing there
        // already talks to a site.
        return page || ActionRisk.isBrowser(control.bundle)
    }

    private static func quiet(_ keys: String) -> Bool {
        ActionRisk.canonicalKeys(keys).map(quietKeys.contains) == true
    }
}
