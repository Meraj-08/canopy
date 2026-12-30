import ApplicationServices
import Foundation

/// Live consent is also reached indirectly through the session's current-state
/// checks. Scope the deadline to this synchronous request, including those calls.
package enum MotionComparison {
    @TaskLocal static var deadline: ContinuousClock.Instant?

    package static func bounded<T>(until expiry: ContinuousClock.Instant, _ body: () -> T) -> T {
        bounded(start: .now, until: expiry, body)
    }

    static func bounded<T>(start: ContinuousClock.Instant, until expiry: ContinuousClock.Instant, _ body: () -> T) -> T {
        let end = min(expiry, start + .milliseconds(700))
        return $deadline.withValue(min(deadline ?? end, end), operation: body)
    }

    static func privacyDeadline(at start: ContinuousClock.Instant) -> ContinuousClock.Instant {
        let local = start + .milliseconds(450)
        return min(deadline ?? local, local)
    }

    static func read<T>(_ node: AXUIElement, until limit: ContinuousClock.Instant? = nil,
                        _ body: () -> T) -> T? {
        guard let deadline else { return body() }
        return AXReadBudget(deadline: min(deadline, limit ?? deadline)).motionRead(of: node,
            configure: { AXUIElementSetMessagingTimeout($0, $1) == .success }, read: { _ in body() })
    }
}

/// One deadline and a latched failure for both scope checks and the intervening tree walk.
@MainActor
final class MotionAXReader {
    let budget: AXReadBudget
    private let now: () -> ContinuousClock.Instant
    private let configure: (AXUIElement, Float) -> Bool
    private let copy: (AXUIElement, String) -> (AXError, CFTypeRef?)
    private var failed = false
    var permitted: () -> Bool = { true }

    init(budget: AXReadBudget, now: @escaping () -> ContinuousClock.Instant = { .now },
         configure: @escaping (AXUIElement, Float) -> Bool = { AXUIElementSetMessagingTimeout($0, $1) == .success },
         copy: @escaping (AXUIElement, String) -> (AXError, CFTypeRef?) = { node, key in
             var value: CFTypeRef?
             let status = AXUIElementCopyAttributeValue(node, key as CFString, &value)
             return (status, value)
         }) {
        self.budget = budget
        self.now = now
        self.configure = configure
        self.copy = copy
    }

    var available: Bool { !failed && !Task.isCancelled && budget.deadline.map { now() < $0 } == true && permitted() }

    func call<T>(_ node: AXUIElement, _ body: (AXUIElement) -> T) -> T? {
        guard available, let result = budget.motionRead(of: node, now: now, configure: {
            configure($0, $1) && permitted()
        }, read: body), available
        else { failed = true; return nil }
        return result
    }

    func value(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        guard let (status, value) = call(node, { copy($0, key) }) else { return nil }
        switch status {
        case .success where value != nil: return value
        case .attributeUnsupported, .noValue: return nil
        default: failed = true; return nil
        }
    }

    func frame(_ node: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position = value(node, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              let dimensions = value(node, kAXSizeAttribute), CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size), available else { return nil }
        return CGRect(origin: origin, size: size)
    }

    func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = value(node, key) else { return nil }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { failed = true; return nil }
        return (value as! AXUIElement)
    }

    func flag(_ node: AXUIElement, _ key: String) -> Bool? {
        guard let value = value(node, key) else { return nil }
        guard let number = value as? NSNumber else { failed = true; return nil }
        return number.boolValue
    }

    func text(_ node: AXUIElement, _ key: String) -> String {
        guard let value = value(node, key) else { return "" }
        guard let string = value as? String else { failed = true; return "" }
        return string
    }

    private func visibleRole(_ node: AXUIElement) -> (role: String, subrole: String)? {
        let role = text(node, kAXRoleAttribute)
        let subrole = text(node, kAXSubroleAttribute)
        guard !role.isEmpty, flag(node, "AXHidden") != true, available,
              DesktopActionExecutor.transientRole(read: { key in
                  if key == kAXRoleAttribute { return role as CFString }
                  if key == kAXSubroleAttribute { return subrole as CFString }
                  return flag(node, key).map { NSNumber(value: $0) }
              }) == false, available else { return nil }
        return (role, subrole)
    }

    func safeRole(_ node: AXUIElement, bundle: String) -> String? {
        guard let (role, subrole) = visibleRole(node) else { return nil }
        let title = text(node, kAXTitleAttribute), description = text(node, kAXDescriptionAttribute)
        // Treat potentially protected controls as editable without probing their capabilities.
        guard available, !AXControlPolicy.humanCheck(in: title.isEmpty ? description : title),
              AXSensitivity.of(role: role, subrole: subrole, title: title, description: description,
                               bundle: bundle, acceptsText: { true }) != .blocking else { return nil }
        return role
    }

    func children(_ node: AXUIElement, _ limit: Int) -> (nodes: [AXUIElement], status: AXScanStatus) {
        children(node, limit, count: { element, count in
            AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count)
        }, copy: { element, length, values in
            AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, length, &values)
        })
    }

    func children(_ node: AXUIElement, _ limit: Int,
                  count readCount: (AXUIElement, inout CFIndex) -> AXError,
                  copy: (AXUIElement, CFIndex, inout CFArray?) -> AXError)
        -> (nodes: [AXUIElement], status: AXScanStatus) {
        var count: CFIndex = 0
        let status = call(node) { readCount($0, &count) }
        if status == .noValue || status == .attributeUnsupported {
            let role = text(node, kAXRoleAttribute)
            // Missing enumeration is not a zero count. Only a known leaf
            // can be complete without positive evidence about its children.
            return ([], available && role == kAXStaticTextRole ? .complete : .unavailable)
        }
        guard status == .success, count >= 0 else { return ([], .unavailable) }
        guard count <= limit else { return ([], .truncated) }
        var nodes: [AXUIElement] = []
        if count > 0 {
            var values: CFArray?
            guard call(node, { copy($0, count, &values) }) == .success,
                  let page = values as? [AXUIElement], page.count == count else { return ([], .unavailable) }
            nodes = page
        }
        // Copying exactly count values can hide an appended twin. Check even
        // empty containers and those already at the remaining traversal limit.
        var after: CFIndex = 0
        guard call(node, { readCount($0, &after) }) == .success, after == count else { return ([], .unavailable) }
        return (nodes, .complete)
    }

    // Menus and sheets can be attached outside AXChildren without changing
    // the focused window. Never infer their absence from the original scan.
    func clearAttachments(root: AXUIElement, window: AXUIElement) -> Bool {
        guard value(root, "AXShownMenuUIElement") == nil,
              value(window, "AXShownMenuUIElement") == nil, available else { return false }
        guard let sheets = value(window, "AXSheets") else { return available }
        return (sheets as? [AXUIElement])?.isEmpty == true && available
    }

    func focusedArea(_ root: AXUIElement, window: AXUIElement) -> AXUIElement? {
        // Focus itself may be absent. A present control must prove its path
        // to this window, even when neither surface contains a web area.
        guard var node = element(root, kAXFocusedUIElementAttribute) else { return nil }
        var seen = Set<AXUIElement>()
        var area: AXUIElement?
        while true {
            guard seen.count < AXAncestry.limit, seen.insert(node).inserted else { failed = true; return nil }
            // A focused menu or dialog need not belong to the window's child tree.
            guard let (role, _) = visibleRole(node), value(node, "AXShownMenuUIElement") == nil,
                  available else { failed = true; return nil }
            if node == window { return area }
            guard node != root, role != kAXWindowRole, role != kAXApplicationRole,
                  let parent = element(node, kAXParentAttribute) else { failed = true; return nil }
            if area == nil && role == "AXWebArea" { area = node }
            node = parent
        }
    }

    func tabsMatch(_ tabs: [AXUIElement: Bool]) -> Bool {
        tabs.allSatisfy { node, expected in
            let role = text(node, kAXRoleAttribute)
            guard !role.isEmpty, role == "AXTab" || text(node, kAXSubroleAttribute) == "AXTabButton" else { return false }
            return (flag(node, kAXSelectedAttribute) ?? flag(node, kAXValueAttribute)) == expected && available
        } && available
    }
}

@MainActor
package struct MotionVisibility {
    package let passiveOverlayID: @MainActor () -> UInt32?
    var windows: () -> [[String: Any]]? = {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                   kCGNullWindowID) as? [[String: Any]]
    }

    package init(passiveOverlayID: @escaping @MainActor () -> UInt32?) {
        self.passiveOverlayID = passiveOverlayID
    }

    func unobscured(at goal: CGPoint, scope: WindowCaptureScope) -> Bool {
        guard scope.bounds.contains(goal), let rows = windows() else { return false }
        // A moved window can still contain the old goal. Check geometry and stacking in one snapshot.
        let targets = rows.filter { $0[kCGWindowNumber as String] as? UInt32 == scope.windowID }
        guard targets.count == 1, let target = targets.first,
              target[kCGWindowOwnerPID as String] as? pid_t == scope.pid,
              let bounds = target[kCGWindowBounds as String] as? NSDictionary,
              CGRect(dictionaryRepresentation: bounds as CFDictionary) == scope.bounds else { return false }
        return GesturePreview.unobscured(at: goal, rows: rows, scope: scope, passiveOverlayID: passiveOverlayID())
    }
}

extension MotionAXReader {
    /// Never reuse the ordinary manipulation hit callback here. It may walk AX
    /// without a deadline. Only the already pinned path is eligible.
    func sameHit(_ target: ManipulationBoundary.MotionIdentity, goal: CGPoint,
                 scope: WindowCaptureScope) -> Bool {
        guard available, scope.bounds.contains(goal) else { return false }
        let system = AXUIElementCreateSystemWide()
        // The system-wide handle changes the process default. Do not leave the
        // shortened timeout in force for unrelated AX clients after this check.
        defer { AXUIElementSetMessagingTimeout(system, 0) }
        return matchesHit(target, goal: goal, scope: scope, system: system) { system in
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(system, Float(goal.x), Float(goal.y), &hit) == .success
            else { return nil }
            return hit
        }
    }

    func matchesHit(_ target: ManipulationBoundary.MotionIdentity, goal: CGPoint, scope: WindowCaptureScope,
                    system: AXUIElement, lookup: (AXUIElement) -> AXUIElement?) -> Bool {
        guard target.frame.contains(goal), scope.bounds.contains(target.frame),
              !target.parents.isEmpty, target.parents.count < AXAncestry.limit,
              let result = call(system, lookup), var node = result,
              AnyHashable(node) == target.element, frame(node) == target.frame else { return false }
        for (index, expected) in target.parents.enumerated() {
            guard let role = safeRole(node, bundle: scope.bundle),
                  index != 0 || role == target.role else { return false }
            let title = text(node, kAXTitleAttribute)
            let label = title.isEmpty ? text(node, kAXDescriptionAttribute) : title
            if !label.isEmpty && !["AXCanvas", "AXDrawingArea"].contains(role) {
                guard !["AXLink", "AXSlider", "AXScrollBar", "AXMenuItem", "AXButton", "AXCheckBox",
                        "AXRadioButton", "AXTextField", "AXTextArea", "AXComboBox", "AXPopUpButton",
                        "AXTab"].contains(role),
                      call(node, { handle in
                          var names: CFArray?
                          let status = AXUIElementCopyActionNames(handle, &names)
                          return status == .success && (names as? [String])?.contains(kAXPressAction) == false
                      }) == true else { return false }
            }
            guard let parent = element(node, kAXParentAttribute), AnyHashable(parent) == expected else { return false }
            node = parent
        }
        return safeRole(node, bundle: scope.bundle) == kAXWindowRole && frame(node) == scope.bounds && available
    }
}
