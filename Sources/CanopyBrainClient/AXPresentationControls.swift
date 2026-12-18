import ApplicationServices
import Foundation

/// Per-dispatch handles for a single observed window. No global key events,
/// cursor movement, pasteboard writes or synthesized clicks.
@MainActor
struct AXPresentationControls {
    let window: AXUIElement
    let stillCurrent: () -> Bool

    enum State: Equatable {
        case slider(AXPresentationPolicy.Slider)
        case choice(String)
        case section(AXPresentationPolicy.Section, Bool)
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
        await Self.verify(evidence, stillCurrent: stillCurrent, predicate)
    }

    private static func verify(_ evidence: String, stillCurrent: () -> Bool,
                               _ predicate: () -> Bool) async -> DesktopResult {
        for _ in 0..<12 {
            guard !Task.isCancelled, stillCurrent() else { return .failure("Window changed or task cancelled") }
            if predicate() { return .success(evidence) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return .failure("Presentation change unverified")
    }

    func shortcut(_ keys: String, field: AXUIElement, root: AXUIElement) async -> DesktopResult {
        guard field.editable, field.element(kAXWindowAttribute) == window,
              root.element(kAXFocusedUIElementAttribute) == field,
              let value = field.read(kAXValueAttribute) as? String,
              let current = field.selectedRange,
              let selection = AXPresentationPolicy.selection(keys: keys, value: value, current: current)
        else { return .failure("No supported editor selection change") }
        var range = CFRange(location: selection.location, length: selection.length)
        guard let encoded = AXValueCreate(.cfRange, &range),
              stillCurrent(), field.selectedRange == current, field.editable,
              field.element(kAXWindowAttribute) == window,
              (field.read(kAXValueAttribute) as? String)?.utf16.elementsEqual(value.utf16) == true,
              root.element(kAXFocusedUIElementAttribute) == field,
              field.set(kAXSelectedTextRangeAttribute, encoded)
        else { return .failure("Editor rejected range or selection changed") }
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
              stillCurrent(), Self.perform(kAXPressAction, on: control)
        else { return .failure("Button must be a unique, reversible view toggle") }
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
              !Task.isCancelled, Self.perform(kAXPressAction, on: control)
        else { return .failure("Section must be a unique, unchanged, readable presentation control") }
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
              stillCurrent(), Self.perform(kAXPressAction, on: command)
        else { return .failure("View item unavailable, ambiguous or unsupported") }
        return await verify("AX menu changed to its inverse") {
            guard let current = Self.child(heading, role: kAXMenuRole),
                  Self.child(current, role: kAXMenuItemRole, title: inverse) != nil else { return false }
            return !Self.hasTitle(current, item)
        }
    }

    // A cached tree can omit a new duplicate or retain a detached handle. Require
    // one complete, bounded traversal of the current window before trusting either.
    static func uniqueTarget<Node: Equatable>(_ target: Node, in root: Node, label: String,
        inspect: (Node) -> (name: String?, children: [Node])?) -> Bool {
        var queue = [root]
        var index = 0
        var found = false
        let deadline = ContinuousClock.now + .milliseconds(450)
        while index < queue.count {
            let node = queue[index]
            guard !Task.isCancelled, let entry = inspect(node), ContinuousClock.now < deadline,
                  entry.children.count <= 160 - queue.count else { return false }
            // Reject case variants anywhere in the scan, but never accept a
            // renamed target as the exact slider authorized by the observation.
            if let name = entry.name, name.caseInsensitiveCompare(label) == .orderedSame {
                guard !found, node == target, name == label else { return false }
                found = true
            }
            queue.append(contentsOf: entry.children)
            index += 1
        }
        return found
    }

    private func uniqueSlider(_ target: AXUIElement, label: String) -> Bool {
        Self.uniqueTarget(target, in: window, label: label) { node in
            let role = node.string(kAXRoleAttribute)
            guard !role.isEmpty else { return nil }
            // Missing optional labels are normal. A messaging error could hide a duplicate.
            func text(_ key: String) -> String? {
                var value: CFTypeRef?
                switch AXUIElementCopyAttributeValue(node, key as CFString, &value) {
                case .attributeUnsupported, .noValue: return ""
                case .success: return value as? String
                default: return nil
                }
            }
            var candidate: String?
            if AXTreeCrawler.interactiveRoles.contains(role) || ["AXScrollArea", "AXScrollBar"].contains(role) {
                guard let title = text(kAXTitleAttribute),
                      let name = title.isEmpty ? text(kAXDescriptionAttribute) : title else { return nil }
                candidate = name
            }
            var children: CFTypeRef?
            switch AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &children) {
            case .attributeUnsupported, .noValue: return (candidate, [])
            case .success:
                guard let items = children as? [AXUIElement] else { return nil }
                return (candidate, items)
            default: return nil
            }
        }
    }

    func moveSlider(_ control: AXUIElement, snapshot: AXElementSnapshot, state: State,
                    percent: String) async -> DesktopResult {
        guard case .slider(let slider) = state else { return .failure("Expected a slider") }
        var writable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(control, kAXValueAttribute as CFString, &writable) == .success,
              writable.boolValue else { return .failure("Slider is not writable") }
        return await Self.adjustSlider(slider, label: snapshot.label, percent: percent,
                                       stillCurrent: stillCurrent,
                                       unique: { uniqueSlider(control, label: snapshot.label) }, read: {
            guard control.element(kAXWindowAttribute) == window, control.rawLabel == snapshot.label,
                  control.bool(kAXEnabledAttribute) == true, !control.sensitive,
                  case .slider(let current) = Self.state(control, role: control.string(kAXRoleAttribute))
            else { return nil }
            return current
        }, write: { control.set(kAXValueAttribute, NSNumber(value: $0)) })
    }

    // The only effect is one AX value write. Never acquire or release a mouse button.
    static func adjustSlider(_ slider: AXPresentationPolicy.Slider, label: String, percent: String,
                             stillCurrent: () -> Bool, unique: () -> Bool,
                             read: () -> AXPresentationPolicy.Slider?,
                             write: (Double) -> Bool) async -> DesktopResult {
        guard let destination = slider.destination(label: label, percent: percent),
              !Task.isCancelled, stillCurrent(), unique() else { return .failure("Slider target unavailable") }
        // Let queued stop/refresh events run after the synchronous AX traversal.
        await Task.yield()
        // A sibling can appear during the yield without changing the original handle or value.
        guard !Task.isCancelled, stillCurrent(), unique(),
              read() == slider, stillCurrent(), !Task.isCancelled
        else { return .failure("Slider changed before input") }

        // A failed AX call can also mean a timeout after delivery. No inverse
        // exists for a slider, so never set the window-only partialChange flag.
        let uncertain = DesktopResult.failure("Slider may have changed. Check its value before continuing.")
        guard write(destination) else { return uncertain }
        func matches() -> Bool {
            guard let current = read(), current.minimum == slider.minimum, current.maximum == slider.maximum,
                  (current.minimum...current.maximum).contains(current.value) else { return false }
            return abs(current.value - destination) <= slider.tolerance
        }
        let result = await verify("AX slider \(label) at \(percent)% of range", stillCurrent: stillCurrent, matches)
        guard result.verified, !Task.isCancelled, stillCurrent(), unique(), matches(),
              stillCurrent(), !Task.isCancelled else { return uncertain }
        return result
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
            guard control.set(kAXValueAttribute, choice as CFString) else { return .failure("AX dropdown rejected value") }
        } else {
            // A transient pop-up could steal focus. Only open one in Drive.
            guard mode == .drive, Self.perform(kAXPressAction, on: control) else {
                return .failure("This dropdown needs Drive mode")
            }
            var menu: AXUIElement?
            for _ in 0..<10 {
                menu = Self.child(control, role: kAXMenuRole)
                if menu != nil || Task.isCancelled { break }
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard let menu else {
                _ = Self.perform(kAXCancelAction, on: control)
                return .failure("Dropdown menu unavailable")
            }
            guard stillCurrent(), !Task.isCancelled, control.element(kAXWindowAttribute) == window,
                  control.rawLabel == snapshot.label, !control.sensitive,
                  let option = Self.child(menu, role: kAXMenuItemRole, title: choice),
                  option.bool(kAXEnabledAttribute) == true, !option.sensitive,
                  Self.perform(kAXPressAction, on: option) else {
                _ = Self.perform(kAXCancelAction, on: menu)
                return .failure("No unique, enabled dropdown choice")
            }
        }
        return await verify("AX dropdown selection matched") {
            control.element(kAXWindowAttribute) == window && control.rawLabel == snapshot.label &&
            Self.state(control, role: control.string(kAXRoleAttribute)) == .choice(choice)
        }
    }

    private static func perform(_ operation: String, on element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, operation as CFString) == .success
    }

    private static func child(_ parent: AXUIElement, role: String, title: String? = nil) -> AXUIElement? {
        guard let children = parent.read(kAXChildrenAttribute) as? [AXUIElement], children.count <= 128 else { return nil }
        let matches = children.filter {
            $0.string(kAXRoleAttribute) == role && (title == nil || $0.string(kAXTitleAttribute) == title)
        }
        return matches.count == 1 ? matches.first : nil
    }

    private static func hasTitle(_ menu: AXUIElement, _ title: String) -> Bool {
        guard let entries = menu.read(kAXChildrenAttribute) as? [AXUIElement], entries.count <= 128 else { return true }
        return entries.contains { $0.string(kAXTitleAttribute) == title }
    }
}
