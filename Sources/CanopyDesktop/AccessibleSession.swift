import AppKit
import ApplicationServices

/// An opaque reference scoped to a single observation. No UI text values or native handles leave the session.
public struct Control: Equatable, Sendable {
    public let id: String
    public let label: String
    public let role: String
    public let frame: CGRect
    public let enabled: Bool

    public init(id: String, label: String, role: String, frame: CGRect, enabled: Bool) {
        self.id = id
        self.label = label
        self.role = role
        self.frame = frame
        self.enabled = enabled
    }
}

public enum ControlOperation: Equatable, Sendable {
    case search(String), press, scrollDown, scrollUp
}

/// A one-use native action ticket. The originating session keeps the OS handles and document anchor.
public struct NativeActionApproval: Equatable, Sendable {
    fileprivate let token = UUID()
    fileprivate let operation: ControlOperation
    public let control: Control

    fileprivate init(operation: ControlOperation, control: Control) {
        self.operation = operation
        self.control = control
    }
}

public enum ControlError: LocalizedError {
    case missing, ambiguous, stale, blocked, incomplete, uncertain

    public var errorDescription: String? {
        switch self {
        case .missing: "No matching enabled native control in the selected window."
        case .ambiguous: "More than one control matched. Narrow the request."
        case .stale: "The selected control or its value changed. Review the window."
        case .blocked: "Unsupported control, direction or query. No input sent."
        case .incomplete: "Could not inspect all relevant controls within the observation budget."
        case .uncertain: "The app may have received input. Check the result before trying again."
        }
    }
}

struct ScrollRange: Equatable {
    let minimum: Double
    let maximum: Double
    let value: Double

    func destination(for operation: ControlOperation) throws -> Double {
        let span = maximum - minimum
        guard span.isFinite, span > 0, value.isFinite, (minimum...maximum).contains(value)
        else { throw ControlError.blocked }
        let next: Double
        switch operation {
        case .scrollUp: next = max(minimum, value - span * 0.2)
        case .scrollDown: next = min(maximum, value + span * 0.2)
        default: throw ControlError.blocked
        }
        guard next != value else { throw ControlError.blocked }
        return next
    }

    func moved(to result: ScrollRange, operation: ControlOperation) -> Bool {
        guard result.minimum == minimum, result.maximum == maximum, maximum > minimum,
              (minimum...maximum).contains(result.value) else { return false }
        switch operation {
        case .scrollUp: return result.value < value
        case .scrollDown: return result.value > value
        default: return false
        }
    }
}

/// A short-lived, foreground-only AX binding. Call off the main thread.
/// Attempting a dispatch consumes the ticket, even if a recheck or the OS call fails.
public final class AccessibleSession: @unchecked Sendable {
    private enum Evidence: Equatable {
        case search(Int)
        case scroll(ScrollRange)
        case document(String)
    }

    private struct Candidate {
        let item: AXUIElement
        let control: Control
        let before: Evidence
    }

    private struct Binding {
        let approval: NativeActionApproval
        let candidate: Candidate
        let document: String?
    }

    private let lock = NSLock()
    private let application: AXUIElement
    private let process: NSRunningApplication
    private let processLaunchDate: Date?
    private let app: MacApp
    private let window: AXUIElement
    private var observation: Binding?
    private var pending: Binding?
    private static let navigation = ["Back", "Forward", "Go Back", "Go Forward", "Previous Page", "Next Page"]

    public init(app: MacApp) throws {
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else { throw DesktopError.permission }
        let active = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundle).filter(\.isActive)
        guard active.count == 1, let process = active.first else { throw DesktopError.focus }
        self.process = process
        processLaunchDate = process.launchDate
        self.app = app
        application = AXUIElementCreateApplication(process.processIdentifier)
        guard AXUIElementSetMessagingTimeout(application, 0.35) == .success else { throw DesktopError.focus }
        window = try application.element(kAXFocusedWindowAttribute)
        try validate()
    }

    private func validate() throws {
        try Task.checkCancellation()
        let pid = process.processIdentifier
        guard pid > 0, !process.isTerminated, process.isActive, process.bundleIdentifier == app.bundle,
              let current = NSRunningApplication(processIdentifier: pid), current == process,
              current.launchDate == processLaunchDate,
              application.owned(by: pid), window.owned(by: pid),
              try application.attribute(kAXFrontmostAttribute) as? Bool == true,
              CFEqual(try application.element(kAXFocusedWindowAttribute), window),
              try window.attribute(kAXModalAttribute) as? Bool == false,
              try window.attribute(kAXMinimizedAttribute) as? Bool == false,
              try window.attribute(kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              (try window.attribute("AXSheets") as? [AXUIElement] ?? []).isEmpty
        else { throw DesktopError.focus }
        try Task.checkCancellation()
    }

    public static func resolve(_ operation: ControlOperation, label: String, in controls: [Control]) throws -> Control {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let role: String
        switch operation {
        case .search(let query):
            guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  query.utf8.count <= 512, query.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
            else { throw ControlError.blocked }
            role = kAXSearchFieldSubrole
        case .press:
            guard navigation.contains(where: { $0.lowercased() == name }) else { throw ControlError.blocked }
            role = kAXButtonRole
        case .scrollUp, .scrollDown:
            role = kAXScrollBarRole
        }
        let matches = controls.filter {
            $0.enabled && $0.role == role && (name.isEmpty || name == $0.label.lowercased()) &&
            $0.frame.minX.isFinite && $0.frame.minY.isFinite && $0.frame.maxX.isFinite && $0.frame.maxY.isFinite &&
            !$0.frame.isEmpty && !$0.frame.isInfinite
        }
        guard let result = matches.first else { throw ControlError.missing }
        guard matches.count == 1 else { throw ControlError.ambiguous }
        return result
    }

    public func approve(_ operation: ControlOperation, label: String) throws -> NativeActionApproval {
        try lock.withLock {
            observation = nil
            pending = nil
            try validate()
            let originalDocument = try documentIdentity()
            let candidates = try scan()
            let resolved = try Self.resolve(operation, label: label, in: candidates.map(\.control))
            guard let candidate = candidates.first(where: { $0.control.id == resolved.id }) else {
                throw ControlError.stale
            }
            try validate(candidate, document: originalDocument)
            let approval = NativeActionApproval(operation: operation, control: candidate.control)
            observation = Binding(approval: approval, candidate: candidate, document: originalDocument)
            return approval
        }
    }

    static func sameControl(_ approved: Control, _ current: Control, sameNativeElement: Bool) -> Bool {
        // A new scan generates new opaque IDs. Matching names/geometry alone is never identity.
        sameNativeElement && approved.label == current.label && approved.role == current.role &&
            approved.enabled && current.enabled && approved.frame == current.frame
    }

    private func validate(_ candidate: Candidate, document: String?) throws {
        guard try documentIdentity() == document,
              candidate.item.owned(by: process.processIdentifier),
              try candidate.item.belongs(to: window) else { throw ControlError.stale }
        try validate()
    }

    public func dispatch(_ approval: NativeActionApproval) throws {
        try lock.withLock {
            guard let bound = observation, bound.approval == approval else { throw ControlError.stale }
            observation = nil
            pending = nil
            let operation = approval.operation
            let old = bound.candidate
            let fresh = try scan()
            let resolved = try Self.resolve(operation, label: approval.control.label, in: fresh.map(\.control))
            guard let current = fresh.first(where: { $0.control.id == resolved.id }),
                  Self.sameControl(approval.control, current.control, sameNativeElement: CFEqual(old.item, current.item)),
                  current.before == old.before else { throw ControlError.stale }
            let write: CFTypeRef?
            switch (operation, old.before) {
            case (.search(let query), .search): write = query as CFString
            case (.scrollUp, .scroll(let range)), (.scrollDown, .scroll(let range)):
                write = NSNumber(value: try range.destination(for: operation))
            case (.press, .document): write = nil
            default: throw ControlError.blocked
            }
            try validate(current, document: bound.document)
            let result: AXError
            if let write {
                result = AXUIElementSetAttributeValue(current.item, kAXValueAttribute as CFString, write)
            } else {
                result = AXUIElementPerformAction(current.item, kAXPressAction as CFString)
            }
            guard result == .success else { throw ControlError.uncertain }
            pending = bound
        }
    }

    /// Verification proves a field value, scroll direction or changed document identity.
    /// It does not assert that search results loaded or navigation reached any particular URL.
    public func verified(_ approval: NativeActionApproval) throws -> Bool {
        try lock.withLock {
            guard let bound = pending, bound.approval == approval else { throw ControlError.stale }
            let operation = approval.operation
            let original = bound.candidate
            if case .press = operation {
                try validate()
            } else {
                try validate(original, document: bound.document)
            }
            let result: Bool
            switch (operation, original.before) {
            case (.press, .document(let previous)):
                result = try documentIdentity().map { $0 != previous } ?? false
            case (.search(let query), .search):
                guard try original.item.belongs(to: window),
                      try original.item.attribute(kAXSubroleAttribute) as? String == kAXSearchFieldSubrole
                else { throw ControlError.stale }
                result = try original.item.attribute(kAXValueAttribute) as? String == query
            case (.scrollUp, .scroll(let baseline)), (.scrollDown, .scroll(let baseline)):
                guard try original.item.belongs(to: window),
                      let current = try original.item.scrollRange() else { throw ControlError.stale }
                result = baseline.moved(to: current, operation: operation)
            default: throw ControlError.stale
            }
            if case .press = operation {
                try validate()
            } else {
                try validate(original, document: bound.document)
            }
            return result
        }
    }

    private func documentIdentity() throws -> String? {
        guard let raw = try window.attribute(kAXDocumentAttribute) else { return nil }
        guard let value = raw as? String else { throw ControlError.stale }
        return value.isEmpty ? nil : value
    }

    private func scan() throws -> [Candidate] {
        try validate()
        var stack = [(window, false)]
        var remaining = 600
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        var results = [Candidate]()
        while let (item, inToolbar) = stack.popLast() {
            try Task.checkCancellation()
            guard remaining > 0, ContinuousClock.now < deadline else { throw ControlError.incomplete }
            remaining -= 1
            guard let role = try item.attribute(kAXRoleAttribute) as? String else { throw ControlError.incomplete }
            guard role != kAXSheetRole, role != kAXWindowRole || CFEqual(item, window) else { throw DesktopError.focus }
            // Exclude web content and rich text. An arbitrary page cannot supply native command labels.
            if ["AXWebArea", kAXTextAreaRole, kAXStaticTextRole, kAXImageRole].contains(role) { continue }
            if [kAXButtonRole, kAXTextFieldRole, kAXScrollBarRole].contains(role) {
                if let candidate = try candidate(item, role: role, toolbar: inToolbar) { results.append(candidate) }
                continue
            }
            if let children = try item.attribute(kAXChildrenAttribute) as? [AXUIElement] {
                guard children.count + stack.count <= remaining else { throw ControlError.incomplete }
                stack += children.map { ($0, inToolbar || role == kAXToolbarRole) }
            }
        }
        try validate()
        return results
    }

    private func candidate(_ item: AXUIElement, role: String, toolbar: Bool) throws -> Candidate? {
        guard item.owned(by: process.processIdentifier) else { throw ControlError.stale }
        let label: String
        let kind: String
        let evidence: Evidence
        switch role {
        case kAXTextFieldRole:
            guard try item.attribute(kAXSubroleAttribute) as? String == kAXSearchFieldSubrole,
                  item.canSetValue, try item.belongs(to: window),
                  let value = try item.attribute(kAXValueAttribute) as? String else { return nil }
            label = "Search"
            kind = kAXSearchFieldSubrole
            evidence = .search(value.hashValue)
        case kAXScrollBarRole:
            guard item.canSetValue, try item.belongs(to: window), let range = try item.scrollRange() else { return nil }
            label = "Vertical scroll"
            kind = role
            evidence = .scroll(range)
        case kAXButtonRole where toolbar:
            let title = try item.attribute(kAXTitleAttribute) as? String
            let description = try item.attribute(kAXDescriptionAttribute) as? String
            guard let match = Self.navigation.first(where: { $0 == title || (title?.isEmpty != false && $0 == description) }),
                  try item.belongs(to: window), let document = try documentIdentity() else { return nil }
            label = match
            kind = role
            evidence = .document(document)
        default: return nil
        }
        guard let frame = try item.frame(), let bounds = try window.frame(), bounds.intersects(frame) else { return nil }
        let enabled = try item.attribute(kAXEnabledAttribute) as? Bool == true
        let control = Control(id: UUID().uuidString, label: label, role: kind, frame: frame, enabled: enabled)
        return Candidate(item: item, control: control, before: evidence)
    }
}

private extension AXUIElement {
    func owned(by process: pid_t) -> Bool {
        var owner: pid_t = 0
        return AXUIElementGetPid(self, &owner) == .success && owner == process
    }

    func attribute(_ key: String) throws -> CFTypeRef? {
        try Task.checkCancellation()
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(self, key as CFString, &value) {
        case .success: return value
        case .attributeUnsupported, .noValue: return nil
        case .apiDisabled: throw DesktopError.permission
        default: throw ControlError.stale
        }
    }

    func element(_ key: String) throws -> AXUIElement {
        guard let raw = try attribute(key), CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw ControlError.stale }
        return raw as! AXUIElement
    }

    var canSetValue: Bool {
        var result = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(self, kAXValueAttribute as CFString, &result) == .success && result.boolValue
    }

    func belongs(to window: AXUIElement) throws -> Bool {
        guard let raw = try attribute(kAXWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
        return CFEqual(raw, window)
    }

    func scrollRange() throws -> ScrollRange? {
        guard try attribute(kAXRoleAttribute) as? String == kAXScrollBarRole,
              try attribute(kAXOrientationAttribute) as? String == kAXVerticalOrientationValue,
              let minimum = try attribute(kAXMinValueAttribute) as? NSNumber,
              let maximum = try attribute(kAXMaxValueAttribute) as? NSNumber,
              let value = try attribute(kAXValueAttribute) as? NSNumber else { return nil }
        return ScrollRange(minimum: minimum.doubleValue, maximum: maximum.doubleValue, value: value.doubleValue)
    }

    func frame() throws -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let p = try attribute(kAXPositionAttribute), let s = try attribute(kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
