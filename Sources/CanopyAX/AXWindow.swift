import AppKit
import ApplicationServices
import CanopyCore

private enum ScopeError: LocalizedError {
    case permission, focus, malformed, changed, uncertain

    var errorDescription: String? {
        switch self {
        case .permission: "Enable Accessibility for Canopy in System Settings."
        case .focus: "Keep the original Field Notes window in front and dismiss any dialogs."
        case .malformed: "Could not identify the Field Notes controls."
        case .changed: "The note or window changed. Select it again."
        case .uncertain: "The app did not confirm the press. Inspect the selected note."
        }
    }
}

/// A single foreground fixture binding. All AX calls after initialization run
/// under the same lock. Keep construction and use off the main thread.
public final class AXWindow: WindowDriver, @unchecked Sendable {
    private let lock = NSLock()
    private let process: NSRunningApplication
    private let app: AXUIElement
    private let window: AXUIElement
    private let token = UUID().uuidString

    public init(pid: Int32) throws {
        guard AXIsProcessTrusted() else { throw ScopeError.permission }
        guard let process = NSRunningApplication(processIdentifier: pid),
              process.bundleIdentifier == "dev.canopy.FieldNotes",
              process.isActive else { throw ScopeError.focus }
        self.process = process
        app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, 0.4) == .success else { throw ScopeError.focus }
        window = try app.focusedWindow()
        try validateFocus()
    }

    private func validateFocus() throws {
        guard !process.isTerminated, process.isActive,
              process == NSRunningApplication(processIdentifier: process.processIdentifier),
              try window.value(kAXModalAttribute) as? Bool == false,
              try window.value(kAXMinimizedAttribute) as? Bool == false,
              try window.value(kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              CFEqual(try app.focusedWindow(), window),
              try app.value(kAXFrontmostAttribute) as? Bool == true else { throw ScopeError.focus }
    }

    public func observe() throws -> Snapshot {
        try lock.withLock { try read().snapshot }
    }

    public func press(_ target: Target, in snapshot: Snapshot, permit: DispatchPermit) throws {
        try lock.withLock {
            guard !permit.isCancelled else { throw CancellationError() }
            let current = try read()
            guard current.snapshot == snapshot, snapshot.targets.contains(target),
                  ["note.atlas", "note.birch", "note.harbor"].contains(target.id),
                  target.id == "note." + target.title.lowercased(),
                  snapshot.targets.filter({ $0.title.lowercased() == target.title.lowercased() }).count == 1,
                  let control = current.buttons[target.id],
                  try control.value(kAXEnabledAttribute) as? Bool == true,
                  try control.frame() == target.frame else { throw ScopeError.changed }
            try validateFocus()
            try Task.checkCancellation()
            guard permit.consume() else { throw CancellationError() }
            guard AXUIElementPerformAction(control, kAXPressAction as CFString) == .success else {
                throw ScopeError.uncertain
            }
        }
    }

    private func read() throws -> (snapshot: Snapshot, buttons: [String: AXUIElement]) {
        try validateFocus()
        var stack = [window]
        var remaining = 300
        var buttons = [String: AXUIElement]()
        var targets = [Target]()
        var selection = [String: String]()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while let element = stack.popLast() {
            try Task.checkCancellation()
            guard remaining > 0, ContinuousClock.now < deadline else { throw ScopeError.malformed }
            remaining -= 1
            let role = try element.value(kAXRoleAttribute) as? String
            guard role != kAXSheetRole else { throw ScopeError.focus }
            if role == kAXButtonRole || role == kAXStaticTextRole {
                guard let id = try element.value(kAXIdentifierAttribute) as? String else { continue }
                if role == kAXButtonRole && id.hasPrefix("note.") {
                    guard buttons[id] == nil,
                          let title = try element.value(kAXTitleAttribute) as? String,
                          try element.value(kAXEnabledAttribute) as? Bool == true else { throw ScopeError.malformed }
                    buttons[id] = element
                    targets.append(Target(id: id, title: title, frame: try element.frame()))
                } else if role == kAXStaticTextRole && (id == "selected.id" || id == "selected.title") {
                    guard selection[id] == nil,
                          let text = try element.value(kAXValueAttribute) as? String else { throw ScopeError.malformed }
                    selection[id] = text
                }
            } else if let children = try element.value(kAXChildrenAttribute) as? [AXUIElement] {
                guard children.count + stack.count <= remaining else { throw ScopeError.malformed }
                stack.append(contentsOf: children)
            }
        }
        guard let id = selection["selected.id"], let title = selection["selected.title"],
              !targets.isEmpty else { throw ScopeError.malformed }
        try validateFocus()
        return (Snapshot(window: token, targets: targets.sorted { $0.id < $1.id },
                         selectedID: id, selectedTitle: title), buttons)
    }
}

private extension AXUIElement {
    func value(_ name: String) throws -> CFTypeRef? {
        var result: CFTypeRef?
        switch AXUIElementCopyAttributeValue(self, name as CFString, &result) {
        case .success: return result
        case .attributeUnsupported, .noValue: return nil
        case .apiDisabled: throw ScopeError.permission
        default: throw ScopeError.changed
        }
    }

    func focusedWindow() throws -> AXUIElement {
        guard let raw = try value(kAXFocusedWindowAttribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw ScopeError.focus }
        return raw as! AXUIElement
    }

    func frame() throws -> CGRect {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let p = try value(kAXPositionAttribute), let s = try value(kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { throw ScopeError.malformed }
        return CGRect(origin: origin, size: size)
    }
}
