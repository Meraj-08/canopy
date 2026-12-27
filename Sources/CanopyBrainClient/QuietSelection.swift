import AppKit
import ApplicationServices
import Foundation

/// Selecting one row without asking, and binding the current selection to every
/// menu item, shortcut, Return or text step that follows it.
enum QuietRowSelection {
    enum Container: Equatable, Sendable {
        case listView
        case sidebar
        case thumbnails
        case other
    }

    struct Facts: Equatable, Sendable {
        var bundle: String
        var appleSigned = false
        var windowClear = false
        var container = Container.other
        var rowRole = "AXRow"
        var rowName = ""
        var rowEnabled = true
        var rowSecure = false
        var inWebArea = false
        /// Settable through Accessibility without a click or key.
        var canSetSelection = false
        /// How many rows in this list share the same name.
        var sameNameCount = 1
        var previouslySelectedCount = 0
        var isLockedNote = false
        var hasOpenNameEditor = false
    }

    /// Apps where selecting one row only shows it (never marks as read or opens).
    static let quietApps: Set<String> = [
        "com.apple.finder", "com.apple.Notes", "com.apple.reminders",
        "com.apple.Preview", "com.apple.systempreferences", "com.apple.systemsettings"
    ]

    /// Mail and Messages may mark a message as read when selected.
    static let readMarkingApps: Set<String> = ["com.apple.mail", "com.apple.MobileSMS"]

    static func risk(_ facts: Facts) -> ActionRisk {
        guard !ActionRisk.protected(facts.bundle), !facts.rowSecure, facts.rowEnabled else {
            return .refuse("Canopy cannot select this row.")
        }
        guard !facts.hasOpenNameEditor else {
            return .refuse("Finish editing the current name first.")
        }
        guard !facts.inWebArea else {
            return .ask("Check this selection inside a web page.")
        }
        if readMarkingApps.contains(facts.bundle) {
            return .ask("Selecting a row here may mark it as read.")
        }
        guard facts.appleSigned, facts.windowClear, quietApps.contains(facts.bundle) else {
            return .ask("Selecting a row can open or change it in this app.")
        }
        guard supportsContainer(bundle: facts.bundle, container: facts.container) else {
            return .ask("Canopy only selects rows in a supported list or sidebar.")
        }
        guard ["AXRow", "AXCell", "AXOutlineRow"].contains(facts.rowRole) else {
            return .ask("This control is not an ordinary list row.")
        }
        guard facts.canSetSelection else {
            return .ask("Canopy cannot select this row without clicking.")
        }
        guard !facts.rowName.isEmpty else {
            return .ask("This row has no readable name.")
        }
        guard facts.sameNameCount == 1 else {
            return .ask("More than one row has this name.")
        }
        guard facts.previouslySelectedCount <= 1 else {
            return .ask("This replaces the rows you have selected.")
        }
        guard !facts.isLockedNote else {
            return .ask("This note is locked.")
        }
        // Danger words are intentionally not run on row names: selecting "reset.txt" only highlights it.
        return .run
    }

    private static func supportsContainer(bundle: String, container: Container) -> Bool {
        switch bundle {
        case "com.apple.finder": container == .listView
        case "com.apple.Notes", "com.apple.reminders": container == .listView || container == .sidebar
        case "com.apple.Preview": container == .thumbnails
        case "com.apple.systempreferences", "com.apple.systemsettings": container == .sidebar
        default: false
        }
    }

    /// Preview's lists are not told apart here, so a selection there asks.
    static func container(bundle: String, label: String, identifier: String) -> Container {
        if bundle == "com.apple.Preview" { return .other }
        return (label + " " + identifier).lowercased().contains("sidebar") ? .sidebar : .listView
    }

    /// Readback twice: exactly one element is selected, with the exact expected name.
    static func matchesTwoReads<Handle: Equatable>(
        expectedHandle: Handle, expectedName: String,
        first: [(Handle, String)]?, second: [(Handle, String)]?
    ) -> Bool {
        func ok(_ read: [(Handle, String)]?) -> Bool {
            guard let read, read.count == 1 else { return false }
            return read[0].0 == expectedHandle && read[0].1 == expectedName
        }
        return ok(first) && ok(second)
    }
}

/// The selected rows bound to a subsequent menu, shortcut, Return or text step.
/// If the selection changes before input, the step is voided.
struct SelectionBinding<Handle: Hashable>: Equatable {
    struct Item: Equatable {
        let handle: Handle
        let name: String
    }

    let container: Handle
    let items: [Item]

    func matches(_ current: SelectionBinding<Handle>?) -> Bool {
        guard let current else { return false }
        return container == current.container && items == current.items
    }

    /// Shown in the approval question so the user knows which row is affected.
    var summary: String? {
        guard !items.isEmpty else { return nil }
        if items.count == 1 {
            return "Selected: " + shown(items[0].name, limit: 80)
        }
        let first = shown(items[0].name, limit: 40)
        return "Selected: \(first) and \(items.count - 1) more"
    }

    private func shown(_ name: String, limit: Int) -> String {
        name.isEmpty ? "an item Pip can’t name" : ActionConfirmation.quoted(name, limit: limit)
    }

    /// Included in the broker's repeat identity so acting on a different selected row is distinct.
    var repeatKey: [String] {
        items.map(\.name)
    }
}

/// Everything selected in a window. Items that could not be named still count:
/// the step asks first, and the same items must be selected when it runs.
struct SelectionReading<Handle: Hashable>: Equatable {
    static var limit: Int { 16 }
    private(set) var bindings: [SelectionBinding<Handle>] = []
    /// All relevant containers must answer, even if both reads fail in the same way.
    private(set) var complete: Bool

    init(complete: Bool = true) { self.complete = complete; judged = complete }

    func matches(_ fresh: Self) -> Bool {
        complete && fresh.complete && self == fresh
    }

    /// No selected rows can still mean selected cells. Require an explicit
    /// empty array and no failed reads before reporting an empty selection.
    static func selectedItems(role: String, read: (String) -> (AXError, [Handle]?)) -> [Handle]? {
        var keys = AXSelection.attributes(for: role).map(\.name)
        // Some tables expose only selected children, and some lists only rows.
        if role == "AXTable" || role == "AXOutline" { keys.append(kAXSelectedChildrenAttribute) }
        if role == "AXList" { keys.append(kAXSelectedRowsAttribute) }
        var sawEmpty = false
        for key in keys {
            let (status, items) = read(key)
            switch status {
            case .success:
                guard let items else { return nil }
                if !items.isEmpty { return items }
                sawEmpty = true
            case .attributeUnsupported: continue
            default: return nil
            }
        }
        return sawEmpty ? [] : nil
    }

    /// Check the whole action surface, not just the controls sent to the planner.
    static func covers(_ scan: AXTraversal<Handle>, expected: [Handle], role: (Handle) -> String) -> Bool {
        guard scan.status == .complete else { return false }
        var remaining = Set(expected)
        for node in scan.nodes {
            let value = role(node)
            guard !value.isEmpty else { return false }
            if AXFormRank.collections.contains(value), remaining.remove(node) == nil { return false }
        }
        return remaining.isEmpty
    }

    /// False when a selected item is private, unnamed, unreadable or past the limit.
    private(set) var judged = true

    /// `selected` is nil when the list did not answer.
    mutating func add(_ container: Handle, selected: [Handle]?,
                      withinBudget: () -> Bool = { !Task.isCancelled }, name: (Handle) -> String?) {
        guard complete, let selected, withinBudget() else {
            self = .init(complete: false)
            return
        }
        var items: [SelectionBinding<Handle>.Item] = []
        for (index, item) in selected.enumerated() {
            guard withinBudget() else { self = .init(complete: false); return }
            let value = index < Self.limit ? name(item) ?? "" : ""
            guard withinBudget() else { self = .init(complete: false); return }
            let blank = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if blank { judged = false }
            items.append(.init(handle: item, name: blank ? "" : value))
        }
        bindings.append(.init(container: container, items: items))
    }

    func review(_ risk: ActionRisk) -> ActionRisk {
        complete && judged ? risk : risk.raised(to: .ask("Pip can’t tell exactly what is selected. Check the selection first."))
    }

    var summary: String? {
        let parts = bindings.compactMap(\.summary)
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    /// Nil when unsure, so a repeat is never mistaken for a new step.
    var repeatKey: [String]? { complete && judged ? bindings.flatMap(\.repeatKey) : nil }
}

/// Section 3: focusing an editable native text field without a name may also run
/// in the named Apple apps. Typing there is judged separately.
enum QuietFocus {
    static let namedApps: Set<String> = [
        "com.apple.finder", "com.apple.TextEdit", "com.apple.Notes", "com.apple.reminders",
        "com.apple.mail", "com.apple.Preview", "com.apple.Safari", "com.apple.iCal",
        "com.apple.systempreferences", "com.apple.systemsettings"
    ]

    static func risk(_ control: RiskControl, appleSigned: Bool, windowClear: Bool) -> ActionRisk {
        if ActionRisk.focus(control) == .run { return .run }
        guard appleSigned, windowClear, namedApps.contains(control.bundle),
              control.focusOnly, ["AXTextField", "AXTextArea", "AXComboBox"].contains(control.role),
              control.surface == .window, !control.web, control.page == nil,
              !control.secure, !control.sensitiveWord, !ActionRisk.protected(control.bundle),
              control.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ActionRisk.focus(control)
        }
        let names = [control.label] + control.hints
        guard !names.contains(where: AXControlPolicy.humanCheck),
              names.allSatisfy({ ActionRisk.danger(in: $0) == nil && !ActionRisk.disguised($0) }) else {
            return ActionRisk.focus(control)
        }
        return .run
    }
}
