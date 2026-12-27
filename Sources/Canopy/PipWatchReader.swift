import ApplicationServices
import CanopyBrainClient
import CoreGraphics
import Foundation

enum PipWatchStop: Error, Equatable {
    case unavailable, windowClosed, windowMinimized, appQuit, ambiguousText
}

// Immutable AX identity only. Reads run serially off the UI actor; no AX writes or actions.
struct PipWatchHandle: @unchecked Sendable, Equatable {
    let element: AXUIElement
    let progress: AXUIElement?
    let lineage: [Control]
    let progressLineage: [Control]

    struct Control: @unchecked Sendable, Equatable {
        let element: AXUIElement
        let role: String
        let identifier: String?

        static func == (lhs: Self, rhs: Self) -> Bool {
            CFEqual(lhs.element, rhs.element) && lhs.role == rhs.role && lhs.identifier == rhs.identifier
        }
    }

    init(_ element: AXUIElement, progress: AXUIElement? = nil,
         lineage: [Control] = [], progressLineage: [Control] = []) {
        self.element = element
        self.progress = progress
        self.lineage = lineage
        self.progressLineage = progressLineage
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        CFEqual(lhs.element, rhs.element) && lhs.progress == rhs.progress &&
            lhs.lineage == rhs.lineage && lhs.progressLineage == rhs.progressLineage
    }
}

struct PipWatchReading: Sendable {
    let handle: PipWatchHandle
    let signal: PipWatchKind.Signal
    var percent: Int? = nil
    var fraction: Double?
    var reportsStart = false
    var windowID: CGWindowID?
    var document: String?
    var verb: PipWatchKind.Verb?
    var diskFull = false
    var namedMatch: PipWatchHandle?
    var windowTitle: String?

    // Share the card's whole-percent scale across title and numeric AX readings.
    var displayedPercent: Int? { percent ?? fraction.map { Int(($0 * 100).nextUp) } }

    func continues(_ previous: Self?) -> Bool {
        guard let previous else { return true }
        guard windowID == previous.windowID, document == previous.document,
              handle == previous.handle, !reportsStart || previous.reportsStart else { return false }
        if let fraction, let prior = previous.fraction, fraction < prior { return false }
        if let current = displayedPercent, let prior = previous.displayedPercent { return current >= prior }
        return true
    }
}

// AX calls are synchronous. A canceled read may still be returning when a new
// watch starts, so serialize production reads across watch generations.
actor PipWatchSampling {
    static let shared = PipWatchSampling()

    func sample(pid: pid_t, window: PipWatchHandle, kind: PipWatchKind, namedText: String?,
                until end: ContinuousClock.Instant) throws(PipWatchStop) -> PipWatchReading? {
        guard !Task.isCancelled, ContinuousClock.now < end else { return nil }
        return try PipWatchReader(pid: pid, window: window, kind: kind, namedText: namedText, until: end).sample()
    }
}

struct PipWatchReader: Sendable {
    let pid: pid_t
    let window: PipWatchHandle
    let kind: PipWatchKind
    let namedText: String?
    private let deadline: ContinuousClock.Instant

    init(pid: pid_t, window: PipWatchHandle, kind: PipWatchKind, namedText: String? = nil,
         until end: ContinuousClock.Instant = .now + .seconds(1)) {
        self.pid = pid
        self.window = window
        self.kind = kind
        self.namedText = namedText
        deadline = min(end, ContinuousClock.now + .seconds(1))
    }

    private typealias Failure = PipWatchStop

    func sample() throws(PipWatchStop) -> PipWatchReading? {
        do {
            let app = AXUIElementCreateApplication(pid)
            let identity = try validate(app)
            var match = try scan()
            guard try validate(app) == identity else { return nil }
            match?.windowID = identity.0
            match?.document = identity.1
            try check(window.element)
            return match
        } catch let reason as PipWatchStop { throw reason }
        catch { throw .unavailable }
    }

    /// Reads the window's tree only. `sample()` adds the visibility and identity checks around it.
    func scan() throws -> PipWatchReading? {
        var remaining = 256
        var match: PipWatchReading?
        try visit(window.element, depth: 0, clip: .infinite, remaining: &remaining, match: &match)
        if namedText != nil {
            // The user selected the window. A label may not exist at the start.
            let root = try control(window.element, role: kAXWindowRole)
            let (title, _) = try safeLabels(window.element, role: kAXWindowRole)
            return .init(handle: .init(window.element, lineage: [root]),
                         signal: match == nil ? .running : .completed,
                         namedMatch: match?.handle, windowTitle: Self.wholeLabel(title))
        }
        return match
    }

    private func check(_ node: AXUIElement) throws {
        var owner: pid_t = 0
        guard !Task.isCancelled, ContinuousClock.now < deadline,
              AXUIElementGetPid(node, &owner) == .success, owner == pid else { throw Failure.unavailable }
    }

    private func attribute(_ node: AXUIElement, _ key: String) throws -> CFTypeRef? {
        try check(node)
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(node, key as CFString, &value) {
        case .success: return value
        case .attributeUnsupported, .noValue: return nil
        default: throw Failure.unavailable
        }
    }

    private func sameWindow(_ node: AXUIElement, _ key: String) throws -> Bool {
        guard let raw = try attribute(node, key), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
        return CFEqual(raw, window.element)
    }

    private func validate(_ app: AXUIElement) throws -> (CGWindowID, String?) {
        let root = window.element
        guard AXIsProcessTrusted(), AXUIElementSetMessagingTimeout(app, 0.12) == .success,
              AXUIElementSetMessagingTimeout(root, 0.12) == .success,
              let windows = try attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { throw Failure.unavailable }
        let count = windows.filter { CFEqual($0, root) }.count
        guard count != 0 else { throw Failure.windowClosed }
        guard count == 1,
              try attribute(root, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              let minimized = try attribute(root, kAXMinimizedAttribute) as? Bool else { throw Failure.unavailable }
        guard !minimized else { throw Failure.windowMinimized }
        guard try attribute(root, kAXModalAttribute) as? Bool == false else { throw Failure.unavailable }
        _ = try safeLabels(root, role: kAXWindowRole)
        if let sheets = try attribute(root, "AXSheets"), (sheets as? [AXUIElement])?.isEmpty != true {
            throw Failure.unavailable
        }
        let frame = try bounds(root)
        try check(root)
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]],
              let id = Self.uniqueWindow(pid: pid, frame: frame, rows: rows) else { throw Failure.unavailable }
        return (id, try attribute(root, kAXDocumentAttribute) as? String)
    }

    static func uniqueWindow(pid: pid_t, frame: CGRect, rows: [[String: Any]]) -> CGWindowID? {
        let matches = rows.filter { row in
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  row[kCGWindowLayer as String] as? Int == 0,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary else { return false }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary) == frame
        }
        guard matches.count == 1, let id = matches.first?[kCGWindowNumber as String] as? CGWindowID,
              id != 0 else { return nil }
        return id
    }

    private static func text(_ value: Any?) throws -> String {
        guard let value else { return "" }
        if let text = value as? String { return text }
        if let text = value as? NSAttributedString { return text.string }
        throw Failure.unavailable
    }

    static func wholeLabel(_ text: String) -> String? {
        guard text.utf8.count <= 96, text.rangeOfCharacter(from: .controlCharacters) == nil,
              text.rangeOfCharacter(from: .newlines) == nil else { return nil }
        let label = text.trimmingCharacters(in: .whitespaces)
        return label.isEmpty ? nil : label
    }

    static func matchesNamedText(_ expected: String, labels: [String], alreadyMatched: Bool) throws -> Bool {
        let fields = labels.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard fields.contains(where: { wholeLabel($0) == expected }) else { return false }
        guard !alreadyMatched, fields.allSatisfy({ wholeLabel($0) == expected }) else { throw Failure.ambiguousText }
        return true
    }

    private func safeLabels(_ node: AXUIElement, role: String) throws -> (String, String) {
        for key in ["AXPrivate", "AXProtectedContent", "AXHidden"] {
            if let flag = try attribute(node, key), flag as? Bool != false { throw Failure.unavailable }
        }

        func string(_ key: String) throws -> String { try Self.text(attribute(node, key)) }
        let subrole = try string(kAXSubroleAttribute)
        guard subrole != kAXSecureTextFieldSubrole else { throw Failure.unavailable }
        let title = try string(kAXTitleAttribute)
        let description = try string(kAXDescriptionAttribute)
        guard try !AXTreeCrawler.isSecureField(role: role, subrole: subrole,
            title: title, descriptionText: description, identifier: string(kAXIdentifierAttribute),
            placeholder: string(kAXPlaceholderValueAttribute)) else { throw Failure.unavailable }
        return (title, description)
    }

    private func bounds(_ node: AXUIElement) throws -> CGRect {
        var point = CGPoint.zero
        var size = CGSize.zero
        guard let pos = try attribute(node, kAXPositionAttribute), let dim = try attribute(node, kAXSizeAttribute),
              CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(dim) == AXValueGetTypeID(),
              AXValueGetValue(pos as! AXValue, .cgPoint, &point), AXValueGetValue(dim as! AXValue, .cgSize, &size),
              point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { throw Failure.unavailable }
        return CGRect(origin: point, size: size)
    }

    // Keep the actual AX type until both the status text and any progress
    // reading have been checked. CFBoolean also bridges to NSNumber.
    static func status(kind: PipWatchKind, labels: [String], value: Any?, progress: Bool,
                       maximum: Any?, alreadyMatched: Bool) throws -> (PipWatchKind.Signal?, [String], Double?) {
        var fields = labels
        var fraction: Double?
        let belowMaximum: Bool
        if progress, let number = value as? NSNumber {
            guard let limit = maximum as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(), CFGetTypeID(limit) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, limit.doubleValue.isFinite,
                  number.doubleValue >= 0, limit.doubleValue > 0,
                  number.compare(limit) != .orderedDescending else { throw Failure.unavailable }
            fraction = number.doubleValue / limit.doubleValue
            belowMaximum = number.compare(limit) == .orderedAscending
        } else {
            fields.append(try text(value))
            belowMaximum = false
        }
        let signal = try candidate(kind: kind, labels: fields, alreadyMatched: alreadyMatched)
        guard !belowMaximum || signal != .completed else { throw Failure.unavailable }
        return (signal, fields, fraction)
    }

    private func readStatus(_ node: AXUIElement, labels: [String], progress: Bool,
                        alreadyMatched: Bool) throws -> (PipWatchKind.Signal?, [String], Double?) {
        let value = try attribute(node, kAXValueAttribute)
        let maximum = try progress && value is NSNumber ? attribute(node, kAXMaxValueAttribute) : nil
        return try Self.status(kind: kind, labels: labels, value: value, progress: progress,
                               maximum: maximum, alreadyMatched: alreadyMatched)
    }

    static func candidate(kind: PipWatchKind, labels: [String], alreadyMatched: Bool) throws -> PipWatchKind.Signal? {
        // Title, description and value can update independently. An unknown status
        // (including cancellation) must not disappear beside an old success label.
        let fields = labels.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let canonical = fields.compactMap(kind.signal)
        let extended = fields.compactMap(kind.extendedVerb)
        guard !canonical.isEmpty || !extended.isEmpty else { return nil }
        guard !alreadyMatched else { throw Failure.unavailable }
        if !extended.isEmpty {
            guard extended.count == fields.count, Set(extended).count == 1 else { throw Failure.unavailable }
            return extended.first?.expected
        }
        guard canonical.count == fields.count, Set(canonical).count == 1 else { throw Failure.unavailable }
        return canonical.first
    }

    static func clippedRegion(_ frame: CGRect, within clip: CGRect) throws -> CGRect? {
        guard !frame.isInfinite, !frame.isNull, frame.origin.x.isFinite, frame.origin.y.isFinite,
              frame.width.isFinite, frame.height.isFinite, frame.width > 0, frame.height > 0
        else { throw Failure.unavailable }
        let region = clip.intersection(frame)
        return region.isEmpty ? nil : region
    }

    // A table or log entry can imitate a progress message. Only a status container's
    // immediate label or a title explicitly linked to a progress control qualifies.
    static func acceptsStatus(role: String, statusParent: Bool, titlesProgress: Bool) -> Bool {
        role == kAXProgressIndicatorRole || (role == kAXStaticTextRole && (statusParent || titlesProgress))
    }

    private func linkedProgress(_ node: AXUIElement) throws -> AXUIElement? {
        guard let links = try attribute(node, kAXServesAsTitleForUIElementsAttribute) as? [AXUIElement],
              links.count == 1, let progress = links.first,
              try sameWindow(progress, kAXWindowAttribute),
              try attribute(progress, kAXRoleAttribute) as? String == kAXProgressIndicatorRole else { return nil }
        _ = try safeLabels(progress, role: kAXProgressIndicatorRole)
        return progress
    }

    static func isContainer(_ role: String) -> Bool {
        ["AXWindow", "AXGroup", "AXToolbar", "AXSplitGroup", "AXTabGroup", "AXScrollArea",
         "AXGrid", "AXList", "AXRow", "AXCell", "AXTable", "AXOutline", "AXLayoutArea", "AXStatusBar"]
            .contains(role)
    }

    // These controls can reuse the same AX objects for different jobs.
    static func isRecyclable(_ role: String) -> Bool {
        ["AXGrid", "AXList", "AXRow", "AXCell", "AXTable", "AXOutline", "AXLayoutArea"].contains(role)
    }

    private func control(_ node: AXUIElement, role: String) throws -> PipWatchHandle.Control {
        let identifier = try attribute(node, kAXIdentifierAttribute) as? String
        guard (identifier?.utf8.count ?? 0) <= 256 else { throw Failure.unavailable }
        return .init(element: node, role: role, identifier: identifier)
    }

    private func progressLineage(_ progress: AXUIElement) throws -> [PipWatchHandle.Control] {
        var node = progress
        var controls: [PipWatchHandle.Control] = []
        while !CFEqual(node, window.element) {
            guard controls.count < 20, try sameWindow(node, kAXWindowAttribute),
                  let role = try attribute(node, kAXRoleAttribute) as? String,
                  !Self.isRecyclable(role), role == kAXProgressIndicatorRole || Self.isContainer(role),
                  let rawParent = try attribute(node, kAXParentAttribute),
                  CFGetTypeID(rawParent) == AXUIElementGetTypeID() else { throw Failure.unavailable }
            _ = try safeLabels(node, role: role)
            controls.append(try control(node, role: role))
            node = rawParent as! AXUIElement
        }
        return controls
    }

    // A visible subtree we cannot inspect makes any apparent single match ambiguous.
    static func validateUnknownChildren(frame: CGRect, clip: CGRect) throws {
        if try clippedRegion(frame, within: clip) != nil {
            throw Failure.unavailable
        }
    }

    /// macOS 27 puts one empty, unlabelled group inside the green title-bar button. The
    /// button's subrole depends on whether the window can go full screen. Accept only that
    /// child, in the window's own button. Any other child still ends the read.
    static func isZoomButtonDecoration(role: String, subrole: String?, childRoles: [String?],
                                       childIsEmpty: Bool) -> Bool {
        role == kAXButtonRole && (subrole == kAXZoomButtonSubrole || subrole == kAXFullScreenButtonSubrole)
            && childRoles == [kAXGroupRole] && childIsEmpty
    }

    private func hasOnlyZoomDecoration(_ node: AXUIElement, role: String, count: Int) throws -> Bool {
        guard count == 1, role == kAXButtonRole else { return false }
        let subrole = try attribute(node, kAXSubroleAttribute) as? String
        let owner = subrole == kAXZoomButtonSubrole ? kAXZoomButtonAttribute : kAXFullScreenButtonAttribute
        guard let own = try attribute(window.element, owner), CFEqual(own, node),
              let children = try attribute(node, kAXChildrenAttribute) as? [AXUIElement],
              children.count == 1, let child = children.first,
              AXUIElementSetMessagingTimeout(child, 0.12) == .success,
              try sameWindow(child, kAXWindowAttribute) else { return false }
        let childRole = try attribute(child, kAXRoleAttribute) as? String
        let (title, description) = try safeLabels(child, role: childRole ?? "")
        let nested = try attribute(child, kAXChildrenAttribute) as? [AXUIElement] ?? []
        let empty = try nested.isEmpty && title.isEmpty && description.isEmpty
            && attribute(child, kAXValueAttribute) == nil
        return Self.isZoomButtonDecoration(role: role, subrole: subrole, childRoles: [childRole], childIsEmpty: empty)
    }

    private func validateVisibleLabel(_ frame: CGRect, clip: CGRect,
                                      lineage: [PipWatchHandle.Control]) throws {
        var display = CGDirectDisplayID()
        var count: UInt32 = 0
        guard clip.contains(frame),
              CGGetDisplaysWithPoint(CGPoint(x: frame.midX, y: frame.midY), 1, &display, &count) == .success,
              count == 1, CGDisplayBounds(display).contains(frame),
              !lineage.contains(where: { Self.isRecyclable($0.role) }) else { throw Failure.unavailable }
    }

    private func visit(_ node: AXUIElement, depth: Int, clip: CGRect, statusParent: Bool = false,
                       ancestors: [PipWatchHandle.Control] = [],
                       remaining: inout Int,
                       match: inout PipWatchReading?) throws {
        try check(node)
        guard remaining > 0, depth <= 20, AXUIElementSetMessagingTimeout(node, 0.12) == .success,
              let role = try attribute(node, kAXRoleAttribute) as? String,
              depth == 0 ? role == kAXWindowRole : role != kAXWindowRole,
              !["AXSheet", "AXDialog", "AXWebArea", "AXApplication"].contains(role),
              try depth == 0 || sameWindow(node, kAXWindowAttribute) else { throw Failure.unavailable }
        remaining -= 1
        let container = Self.isContainer(role)
        // AXChildren can expose both rows and direct status leaves outside the viewport.
        // Establish visibility before checking any label for duplicate matches.
        let leaf = role == kAXStaticTextRole || role == kAXProgressIndicatorRole
        let frame = try (container || leaf) ? bounds(node) : nil
        let region: CGRect
        if let frame {
            guard let visible = try Self.clippedRegion(frame, within: clip) else { return }
            region = visible
        } else {
            region = clip
        }
        let (title, description) = try safeLabels(node, role: role)
        guard try attribute(node, "AXVisible") as? Bool != false else { throw Failure.unavailable }
        let lineage = try ancestors + [control(node, role: role)]
        if leaf, let frame {
            if let namedText {
                guard role == kAXStaticTextRole else { return }
                let labels = try [title, description, Self.text(attribute(node, kAXValueAttribute))]
                if try Self.matchesNamedText(namedText, labels: labels, alreadyMatched: match != nil) {
                    try validateVisibleLabel(frame, clip: clip, lineage: lineage)
                    match = .init(handle: .init(node, lineage: lineage), signal: .completed)
                }
                return
            }
            let linked = try role == kAXStaticTextRole ? linkedProgress(node) : nil
            guard Self.acceptsStatus(role: role, statusParent: statusParent, titlesProgress: linked != nil) else { return }
            let (candidate, labels, fraction) = try readStatus(node, labels: [title, description],
                                                 progress: role == kAXProgressIndicatorRole, alreadyMatched: match != nil)
            if let signal = candidate {
                try validateVisibleLabel(frame, clip: clip, lineage: lineage)
                var measured = fraction
                let linkedLineage: [PipWatchHandle.Control]
                if let linked {
                    linkedLineage = try progressLineage(linked)
                    let (linkedTitle, linkedDescription) = try safeLabels(linked, role: kAXProgressIndicatorRole)
                    measured = try readStatus(linked, labels: labels + [linkedTitle, linkedDescription],
                                   progress: true, alreadyMatched: false).2
                } else { linkedLineage = [] }
                let percents = Set(labels.compactMap(kind.runningPercent))
                guard percents.count <= 1 else { throw Failure.unavailable }
                match = PipWatchReading(
                    handle: .init(node, progress: linked, lineage: lineage, progressLineage: linkedLineage),
                    signal: signal, percent: percents.first, fraction: measured,
                    reportsStart: labels.contains(where: kind.reportsStart),
                    verb: labels.compactMap(kind.extendedVerb).first,
                    diskFull: labels.contains(where: kind.reportsFullDisk)
                )
            }
            return
        }

        let status = try role == "AXStatusBar" ||
            (role == kAXGroupRole && attribute(node, kAXSubroleAttribute) as? String == "AXStatusBar")
        let key = kAXChildrenAttribute as CFString
        var count = 0
        try check(node)
        switch AXUIElementGetAttributeValueCount(node, key, &count) {
        case .success: break
        case .attributeUnsupported, .noValue: return
        default: throw Failure.unavailable
        }
        guard count > 0 else { return }
        guard container else {
            if try hasOnlyZoomDecoration(node, role: role, count: count) { return }
            try Self.validateUnknownChildren(frame: bounds(node), clip: clip)
            return
        }
        var raw: CFArray?
        guard count <= remaining,
              AXUIElementCopyAttributeValues(node, key, 0, count, &raw) == .success,
              let children = raw as? [AXUIElement], children.count == count else { throw Failure.unavailable }
        for child in children {
            try visit(child, depth: depth + 1, clip: region, statusParent: status,
                      ancestors: lineage, remaining: &remaining, match: &match)
        }
    }
}

/// Foreground-only observer for voice review and Guide. Background Watch uses PipWatchEvents.
@MainActor
enum PipWatchFocus {
    typealias Callback = @MainActor @Sendable () -> Void
    typealias Install = @MainActor (pid_t, @escaping Callback) -> Callback?
    private static var callbacks: [ObjectIdentifier: Callback] = [:]

    static func install(pid: pid_t, changed: @escaping Callback) -> Callback? {
        install(pid: pid, observeElement: false, changed: changed)
    }

    static func install(pid: pid_t, observeElement: Bool, guidance: Bool = false, changed: @escaping Callback) -> Callback? {
        var result: AXObserver?
        guard AXObserverCreate(pid, { observer, _, _, _ in
            let key = ObjectIdentifier(observer)
            MainActor.assumeIsolated { PipWatchFocus.callbacks[key]?() }
        }, &result) == .success, let observer = result else { return nil }
        let app = AXUIElementCreateApplication(pid)
        let window = kAXFocusedWindowChangedNotification as CFString
        let element = kAXFocusedUIElementChangedNotification as CFString
        guard AXObserverAddNotification(observer, app, window, nil) == .success else { return nil }
        if observeElement && AXObserverAddNotification(observer, app, element, nil) != .success {
            AXObserverRemoveNotification(observer, app, window)
            return nil
        }
        var watched: [String] = []
        if guidance {
            // Apps can omit any of these. The overlay also polls the exact AX reference.
            for event in [kAXMovedNotification, kAXResizedNotification, kAXTitleChangedNotification,
                          kAXValueChangedNotification, kAXUIElementDestroyedNotification,
                          kAXWindowMiniaturizedNotification, kAXLayoutChangedNotification] {
                if AXObserverAddNotification(observer, app, event as CFString, nil) == .success {
                    watched.append(event)
                }
            }
        }
        let registered = watched
        let key = ObjectIdentifier(observer)
        callbacks[key] = changed
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        return {
            callbacks[key] = nil
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            AXObserverRemoveNotification(observer, app, window)
            for event in registered { AXObserverRemoveNotification(observer, app, event as CFString) }
            if observeElement { AXObserverRemoveNotification(observer, app, element) }
        }
    }
}
