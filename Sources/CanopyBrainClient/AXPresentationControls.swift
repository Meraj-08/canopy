import ApplicationServices
import Foundation

extension AXElementSnapshot {
    var asTab: Self {
        var tab = Self(ref: ref, role: "AXTab", label: label, frame: frame, enabled: enabled,
                       focused: focused, secure: secure, ambiguous: ambiguous)
        tab.sameLabel = sameLabel
        return tab
    }
}

enum AXScanStatus: String, Sendable {
    case complete, truncated, unavailable, ambiguous
}

struct AXTraversal<Node: Equatable> {
    let nodes: [Node]
    let status: AXScanStatus

    static func scan(_ roots: [Node], limit: Int = 160, withinBudget: () -> Bool,
                     children: (Node, Int) -> (nodes: [Node], status: AXScanStatus)) -> Self {
        scan(roots, limit: limit, keepGoing: { _ in withinBudget() }, fresh: { queue, new in new.filter { !queue.contains($0) } },
             children: children)
    }

    /// `keepGoing` gets the number of nodes read so far. `fresh` drops nodes
    /// that are already in the queue.
    fileprivate static func scan(_ roots: [Node], limit: Int, keepGoing: (Int) -> Bool, fresh: ([Node], [Node]) -> [Node],
                                 children: (Node, Int) -> (nodes: [Node], status: AXScanStatus)) -> Self {
        guard roots.count <= limit else { return .init(nodes: [], status: .truncated) }
        var queue = roots
        var status = AXScanStatus.complete
        var offset = 0
        while offset < queue.count, keepGoing(offset) {
            let node = queue[offset]
            offset += 1
            let branch = children(node, limit - queue.count)
            queue.append(contentsOf: fresh(queue, branch.nodes))
            if branch.status == .unavailable || (status == .complete && branch.status == .truncated) {
                status = branch.status
            }
        }
        if offset < queue.count && status == .complete { status = .truncated }
        return .init(nodes: Array(queue.prefix(offset)), status: status)
    }
}

extension AXTraversal where Node: Hashable {
    /// The same scan without comparing each node against the whole queue.
    static func scan(_ roots: [Node], limit: Int = 160, withinBudget: () -> Bool,
                     children: (Node, Int) -> (nodes: [Node], status: AXScanStatus)) -> Self {
        scan(roots, limit: limit, keepGoing: { _ in withinBudget() }, children: children)
    }

    static func scan(_ roots: [Node], limit: Int, keepGoing: (Int) -> Bool,
                     children: (Node, Int) -> (nodes: [Node], status: AXScanStatus)) -> Self {
        var seen = Set(roots)
        return scan(roots, limit: limit, keepGoing: keepGoing, fresh: { _, new in new.filter { seen.insert($0).inserted } },
                    children: children)
    }
}

/// A selected transient owns the action surface. Multiple unrelated layers
/// require a fresh observation before any target can be bound.
enum AXActiveLayer {
    static func permitsCreation<Node: Equatable>(layer: Node?, window: Node?) -> Bool {
        layer == nil || layer == window
    }

    static func select<Node: Equatable>(_ candidates: [Node], contains: (Node, Node) -> Bool) -> (Node?, AXScanStatus) {
        var distinct: [Node] = []
        for node in candidates where !distinct.contains(node) { distinct.append(node) }
        let innermost = distinct.filter { candidate in
            !distinct.contains { $0 != candidate && contains(candidate, $0) }
        }
        if innermost.count > 1 { return (nil, .ambiguous) }
        return (innermost.first, .complete)
    }

    /// The dialog, menu or popover in front of `window` right now.
    static func recheck<Node: Equatable>(_ window: Node, focusPath: [Node], attached: [Node],
                                         observed: AXTraversal<Node>? = nil, limit: Int = 160, withinBudget: () -> Bool = { true },
                                         children: (Node, Int) -> (nodes: [Node], status: AXScanStatus),
                                         isTransient: (Node) -> Bool, visible: (Node) -> Bool,
                                         contains: (Node, Node) -> Bool) -> (Node?, AXScanStatus) {
        let scan = observed ?? AXTraversal.scan([window], limit: limit, withinBudget: withinBudget) { node, remaining in
            let branch = children(node, remaining)
            guard branch.nodes.count <= remaining else { return ([], .truncated) }
            return branch
        }
        guard scan.status == .complete else { return (nil, scan.status) }
        var candidates = ([window] + focusPath).filter(isTransient) + attached
        for node in scan.nodes {
            guard withinBudget() else { return (nil, .truncated) }
            if isTransient(node), visible(node) { candidates.append(node) }
        }
        let layer = select(candidates, contains: contains)
        return withinBudget() ? layer : (nil, .truncated)
    }
}

/// Per-dispatch handles for a single observed window. No global key events,
/// cursor movement, pasteboard writes or synthesized clicks.
@MainActor
struct AXPresentationControls {
    let window: AXUIElement
    let authority: LiveExecutionAuthority
    let stillCurrent: () -> Bool
    let readbackCurrent: () -> Bool
    let ownsMenu: (AXUIElement) -> Bool

    enum State: Equatable {
        case slider(AXPresentationPolicy.Slider)
        case choice(String)
        case section(AXPresentationPolicy.Section, Bool)

        /// Project only allowlisted presentation state onto the wire. Native
        /// checks keep the original role, including AXRadioButton/AXTabButton.
        func shortcutObservation(_ control: AXElementSnapshot) -> AXElementSnapshot {
            guard control.enabled, !control.secure, control.ambiguous != true else { return control }
            let role: String
            let value: String
            switch self {
            case .section(.tab, let selected) where ["AXTab", "AXRadioButton"].contains(control.role)
                    && AXPresentationPolicy.tabLabels.contains(control.label):
                role = "AXTab"
                value = String(selected)
            case .choice(let choice) where control.role == "AXPopUpButton" && control.label == "Zoom"
                    && AXPresentationPolicy.isZoomPercentage(choice):
                role = control.role
                value = choice
            default:
                return control
            }
            return AXElementSnapshot(ref: control.ref, role: role, label: control.label, frame: control.frame,
                                     enabled: control.enabled, focused: control.focused, value: value,
                                     ambiguous: control.ambiguous)
        }
    }

    static func state(_ control: AXUIElement, role: String) -> State? {
        switch role {
        case kAXDisclosureTriangleRole, "AXTab", kAXRadioButtonRole:
            guard let section = AXPresentationPolicy.Section(
                role: role, subrole: control.string(kAXSubroleAttribute)
            ) else { return nil }
            let attribute = section == .tab ? kAXSelectedAttribute : kAXExpandedAttribute
            guard let value = control.read(attribute) as? NSNumber,
                  value.doubleValue == 0 || value.doubleValue == 1 else { return nil }
            return .section(section, value.boolValue)
        case kAXSliderRole:
            guard let minimum = control.read(kAXMinValueAttribute) as? NSNumber,
                  let maximum = control.read(kAXMaxValueAttribute) as? NSNumber,
                  let value = control.read(kAXValueAttribute) as? NSNumber else { return nil }
            return .slider(.init(minimum: minimum.doubleValue, maximum: maximum.doubleValue,
                                 value: value.doubleValue))
        case kAXPopUpButtonRole:
            guard let value = control.read(kAXValueAttribute) as? String, value.count <= 96 else { return nil }
            return .choice(value)
        default: return nil
        }
    }

    private func verify(_ evidence: String, _ predicate: () -> Bool) async -> DesktopResult {
        let deadline = ContinuousClock.now + .milliseconds(600)
        while !Task.isCancelled, .now < deadline {
            guard readbackCurrent() else { return .failure("Window changed during readback") }
            if predicate(), .now < deadline { return .success(evidence) }
            try? await Task.sleep(until: min(deadline, .now + .milliseconds(50)), clock: .continuous)
        }
        return .failure("Presentation change unverified")
    }

    func shortcut(_ keys: String, field: AXUIElement, root: AXUIElement,
                  pace: CursorSpeedPreset = .quick,
                  sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                  hold: () -> DesktopResult? = { nil }) async -> DesktopResult {
        guard field.editable, field.element(kAXWindowAttribute) == window,
              root.element(kAXFocusedUIElementAttribute) == field,
              let value = field.read(kAXValueAttribute) as? String,
              let current = field.selectedRange,
              let selection = AXPresentationPolicy.selection(keys: keys, value: value, current: current)
        else { return .failure("No supported editor selection change") }
        guard await pace.pauseBeforeAction(using: sleep) else {
            return .refused("Stopped before the selection change. Nothing was sent.")
        }
        var range = CFRange(location: selection.location, length: selection.length)
        guard let encoded = AXValueCreate(.cfRange, &range),
              stillCurrent(), field.selectedRange == current, field.editable,
              field.element(kAXWindowAttribute) == window,
              (field.read(kAXValueAttribute) as? String)?.utf16.elementsEqual(value.utf16) == true,
              root.element(kAXFocusedUIElementAttribute) == field
        else { return .refused("Editor selection changed") }
        if let refusal = hold() { return refusal }
        guard field.set(kAXSelectedTextRangeAttribute, encoded, authority: authority) else {
            return .failure("Editor selection change unverified")
        }
        return await verify("AX selection range matched without changing text") {
            field.editable && root.element(kAXFocusedUIElementAttribute) == field &&
            field.element(kAXWindowAttribute) == window && field.selectedRange == selection &&
            (field.read(kAXValueAttribute) as? String)?.utf16.elementsEqual(value.utf16) == true
        }
    }

    func button(_ action: DesktopAction, control: AXUIElement, snapshot: AXElementSnapshot,
                elements: [AXElementSnapshot]) async -> DesktopResult {
        guard AXPresentationPolicy.acceptsPress(action, snapshot: snapshot, elements: elements),
              let inverse = AXPresentationPolicy.inverseTitle(snapshot.label),
              control.rawLabel == snapshot.label, control.bool(kAXEnabledAttribute) == true,
              stillCurrent()
        else { return .refused("Button must be a unique, reversible view toggle") }
        guard perform(kAXPressAction, on: control) else { return .failure("Button change unverified") }
        return await verify("AX button title changed to its inverse") {
            control.element(kAXWindowAttribute) == window && control.string(kAXRoleAttribute) == snapshot.role &&
            control.rawLabel == inverse
        }
    }

    func section(_ action: DesktopAction, control: AXUIElement, observed: State?,
                 snapshot: AXElementSnapshot, elements: [AXElementSnapshot]) async -> DesktopResult {
        func matches() -> Bool {
            control.element(kAXWindowAttribute) == window && control.rawLabel == snapshot.label &&
            control.string(kAXRoleAttribute) == snapshot.role && control.bool(kAXEnabledAttribute) == true &&
            !control.sensitive
        }
        guard case .section(let section, let before) = observed,
              stillCurrent(), matches(),
              case .section(let now, let current) = Self.state(control, role: snapshot.role), now == section,
              let expected = section.target(for: action, snapshot: snapshot, elements: elements,
                                            observed: before, current: current),
              stillCurrent()
        else { return .refused("Section must be a unique, unchanged, readable presentation control") }
        guard perform(kAXPressAction, on: control) else { return .failure("Section change unverified") }
        let evidence = section == .tab ? "AX tab selected" : (expected ? "AX section expanded" : "AX section collapsed")
        return await verify(evidence) {
            matches() && Self.state(control, role: snapshot.role) == .section(section, expected)
        }
    }

    func menu(root: AXUIElement, section: String, item: String) async -> DesktopResult {
        guard let inverse = AXPresentationPolicy.inverseMenu(section: section, item: item),
              let bar = root.element(kAXMenuBarAttribute),
              let heading = Self.child(bar, role: kAXMenuBarItemRole, title: section),
              let menu = Self.child(heading, role: kAXMenuRole),
              let command = Self.child(menu, role: kAXMenuItemRole, title: item),
              !Self.hasTitle(menu, inverse),
              command.bool(kAXEnabledAttribute) == true, !command.sensitive,
              stillCurrent()
        else { return .refused("View item unavailable, ambiguous or unsupported") }
        guard perform(kAXPressAction, on: command) else { return .failure("View item effect unverified") }
        return await verify("AX menu changed to its inverse") {
            guard let current = Self.child(heading, role: kAXMenuRole),
                  Self.child(current, role: kAXMenuItemRole, title: inverse) != nil else { return false }
            return !Self.hasTitle(current, item)
        }
    }

    func moveSlider(_ control: AXUIElement, snapshot: AXElementSnapshot, state: State,
                    percent: String) async -> DesktopResult {
        guard case .slider(let slider) = state,
              let destination = slider.destination(label: snapshot.label, percent: percent),
              stillCurrent()
        else { return .refused("Expected a writable presentation slider and a new percentage from 0 to 100") }
        guard control.set(kAXValueAttribute, NSNumber(value: destination), authority: authority) else {
            return .failure("Slider value change unverified")
        }
        return await verify("AX slider value matched requested percentage") {
            guard control.element(kAXWindowAttribute) == window, control.rawLabel == snapshot.label,
                  case .slider(let current) = Self.state(control, role: control.string(kAXRoleAttribute)),
                  current.minimum == slider.minimum, current.maximum == slider.maximum else { return false }
            return abs(current.value - destination) <= slider.tolerance
        }
    }

    func select(_ control: AXUIElement, snapshot: AXElementSnapshot, state: State,
                choice: String, mode: BrainExecutionMode) async -> DesktopResult {
        guard case .choice(let current) = state,
              AXPresentationPolicy.acceptsSelection(label: snapshot.label, current: current, requested: choice),
              stillCurrent() else { return .failure("Unsupported or unchanged presentation setting") }
        var writable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(control, kAXValueAttribute as CFString, &writable) == .success else {
            return .failure("Unknown dropdown capabilities")
        }
        if writable.boolValue {
            guard stillCurrent() else { return .refused("Dropdown target changed") }
            guard control.set(kAXValueAttribute, choice as CFString, authority: authority) else { return .failure("AX dropdown rejected value") }
        } else {
            // A transient pop-up could steal focus. Only open one in Drive.
            guard mode == .drive, stillCurrent() else { return .refused(pointerNeededMessage) }
            guard perform(kAXPressAction, on: control) else { return .failure("Dropdown open unverified") }
            var menu: AXUIElement?
            let deadline = ContinuousClock.now + .milliseconds(300)
            while !Task.isCancelled, .now < deadline, readbackCurrent() {
                menu = Self.child(control, role: kAXMenuRole)
                if menu != nil { break }
                try? await Task.sleep(until: min(deadline, .now + .milliseconds(30)), clock: .continuous)
            }
            guard let menu, .now < deadline else {
                return .failure("Dropdown menu unavailable")
            }
            guard readbackCurrent(), menu.element(kAXParentAttribute) == control,
                  control.element(kAXWindowAttribute) == window,
                  control.rawLabel == snapshot.label, !control.sensitive,
                  let option = Self.child(menu, role: kAXMenuItemRole, title: choice),
                  option.bool(kAXEnabledAttribute) == true, !option.sensitive, ownsMenu(menu),
                  perform(kAXPressAction, on: option) else {
                return .failure("No unique, enabled dropdown choice")
            }
        }
        return await verify("AX dropdown selection matched") {
            control.element(kAXWindowAttribute) == window && control.rawLabel == snapshot.label &&
            Self.state(control, role: control.string(kAXRoleAttribute)) == .choice(choice)
        }
    }

    private func perform(_ operation: String, on element: AXUIElement) -> Bool {
        authority.commitWrite() && AXUIElementPerformAction(element, operation as CFString) == .success
    }

    static func child(_ parent: AXUIElement, role: String, title: String? = nil) -> AXUIElement? {
        guard let children = parent.read(kAXChildrenAttribute) as? [AXUIElement], children.count <= 128 else { return nil }
        let matches = children.filter {
            $0.string(kAXRoleAttribute) == role && (title == nil || $0.string(kAXTitleAttribute) == title)
        }
        return matches.count == 1 ? matches.first : nil
    }

    static func hasTitle(_ menu: AXUIElement, _ title: String) -> Bool {
        guard let entries = menu.read(kAXChildrenAttribute) as? [AXUIElement], entries.count <= 128 else { return true }
        return entries.contains { $0.string(kAXTitleAttribute) == title }
    }
}
