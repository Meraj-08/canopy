import AppKit
import ApplicationServices
import Foundation

/// Matched against a single ScreenCaptureKit window. AX references and labels
/// remain local and never cross into the capture actor.
public struct WindowCaptureScope: Sendable, Equatable {
    public let pid: pid_t
    public let bundle: String
    public let windowID: UInt32
    public let bounds: CGRect
    public let display: DisplayGeometry?

    public init(
        pid: pid_t,
        bundle: String,
        windowID: UInt32 = 0,
        bounds: CGRect,
        display: DisplayGeometry? = nil
    ) {
        self.pid = pid
        self.bundle = bundle
        self.windowID = windowID
        self.bounds = bounds
        self.display = display
    }

    public struct Candidate: Sendable, Equatable {
        public let pid: pid_t
        public let bundle: String
        public let bounds: CGRect
        public let layer: Int
        public let windowID: UInt32
        public let display: DisplayGeometry?
        public let hasSecureContent: Bool
        public let title: String

        public init(
            pid: pid_t,
            bundle: String,
            bounds: CGRect,
            layer: Int,
            windowID: UInt32 = 0,
            display: DisplayGeometry? = nil,
            hasSecureContent: Bool = false,
            title: String = ""
        ) {
            self.pid = pid
            self.bundle = bundle
            self.bounds = bounds
            self.layer = layer
            self.windowID = windowID
            self.display = display
            self.hasSecureContent = hasSecureContent
            self.title = title
        }
    }

    private var isExternalProcess: Bool {
        pid > 0 && pid != ProcessInfo.processInfo.processIdentifier
    }

    public func match(_ candidates: [Candidate], filter: CapturePrivacyFilter) -> Int? {
        guard isExternalProcess,
              filter.allowsWindow(bundleID: bundle), !bounds.isEmpty,
              !bounds.isInfinite, !bounds.isNull else { return nil }
        let indices = candidates.indices.filter { index in
            let item = candidates[index]
            guard item.layer == 0, item.pid == pid, item.bundle == bundle,
                  WindowPlacement.matches(item.bounds, bounds) else {
                return false
            }
            // Missing evidence cannot rule out a second candidate. Require
            // the bound facts only after establishing uniqueness.
            if windowID != 0, item.windowID != 0, item.windowID != windowID {
                return false
            }
            if let boundDisplay = display, let itemDisplay = item.display,
               !boundDisplay.matchesGeometry(itemDisplay) {
                return false
            }
            return true
        }
        guard indices.count == 1, let index = indices.first,
              windowID == 0 || candidates[index].windowID != 0,
              display == nil || candidates[index].display != nil,
              !candidates[index].hasSecureContent,
              Self.allowsText(candidates[index].title) else { return nil }
        return index
    }

    public func invalidationReason(comparedTo other: WindowCaptureScope) -> CaptureInvalidationReason? {
        if !isExternalProcess || pid != other.pid || bundle != other.bundle {
            return .scopeRevoked
        }
        if windowID != 0, other.windowID != 0, windowID != other.windowID {
            return .scopeRevoked
        }
        if let boundDisplay = display, let otherDisplay = other.display,
           boundDisplay.hasMixedScaleOrDisplayChange(comparedTo: otherDisplay) {
            return .displayScaleChanged
        }
        if (display == nil) != (other.display == nil) {
            return .displayScaleChanged
        }
        if !WindowPlacement.matches(bounds, other.bounds) {
            return .windowMoved
        }
        return nil
    }

    /// Returns true only when `candidate` represents the exact same consented single window
    /// (`pid`, `bundle`, non-zero `windowID`) with valid non-broadened bounds and display geometry.
    public func canRecoverLayout(to candidate: WindowCaptureScope) -> Bool {
        guard isExternalProcess, pid == candidate.pid,
              !bundle.isEmpty, bundle == candidate.bundle,
              windowID != 0, candidate.windowID == windowID,
              !bounds.isEmpty, !bounds.isNull, !bounds.isInfinite,
              !candidate.bounds.isEmpty, !candidate.bounds.isNull, !candidate.bounds.isInfinite,
              candidate.bounds.width.isFinite, candidate.bounds.height.isFinite,
              candidate.bounds.minX.isFinite, candidate.bounds.minY.isFinite,
              candidate.display != nil,
              CapturePrivacyFilter().allowsWindow(bundleID: candidate.bundle) else {
            return false
        }
        return true
    }

    /// Verifies a live candidate window matches the exact same consented window ID without broadening.
    public func canRecoverLayout(against candidate: Candidate, filter: CapturePrivacyFilter) -> Bool {
        guard candidate.layer == 0,
              isExternalProcess, candidate.pid == pid,
              !bundle.isEmpty, candidate.bundle == bundle,
              windowID != 0, candidate.windowID == windowID,
              !candidate.hasSecureContent,
              Self.allowsText(candidate.title),
              !candidate.bounds.isEmpty, !candidate.bounds.isNull, !candidate.bounds.isInfinite,
              candidate.display != nil,
              filter.allowsWindow(bundleID: bundle) else {
            return false
        }
        return true
    }

    /// Maps the JPEG content to global AX points. Crops are in window-local points
    /// and the usable image rectangle excludes padding in encoded pixels.
    /// The caller must first verify that this capture's scope is still current.
    public func axPoint(fromImagePixel pixelPoint: CGPoint, imageSizePx: CGSize,
                        windowCrop: CGRect? = nil, imageContent: CGRect? = nil) -> CGPoint? {
        let window = CGRect(origin: .zero, size: bounds.size)
        let image = CGRect(origin: .zero, size: imageSizePx)
        let crop = windowCrop ?? window
        let content = imageContent ?? image
        guard [bounds, crop, content, image].allSatisfy({ rect in
            !rect.isInfinite && rect.origin.x.isFinite && rect.origin.y.isFinite &&
                rect.size.width > 0 && rect.size.height > 0 &&
                rect.maxX.isFinite && rect.maxY.isFinite
        }), window.contains(crop), image.contains(content),
              pixelPoint.x.isFinite, pixelPoint.y.isFinite,
              pixelPoint.x >= content.minX, pixelPoint.y >= content.minY,
              pixelPoint.x < content.maxX, pixelPoint.y < content.maxY else {
            return nil
        }
        return CGPoint(
            x: bounds.minX + crop.minX + (pixelPoint.x - content.minX) / content.width * crop.width,
            y: bounds.minY + crop.minY + (pixelPoint.y - content.minY) / content.height * crop.height
        )
    }

    public func diagnoseMismatch(against candidates: [Candidate], filter: CapturePrivacyFilter) -> CaptureInvalidationReason {
        guard isExternalProcess, filter.allowsWindow(bundleID: bundle) else {
            return .scopeRevoked
        }
        let ownerCandidates = candidates.filter { item in
            item.layer == 0 && item.pid == pid && item.bundle == bundle &&
                (windowID == 0 || item.windowID == windowID)
        }
        guard !ownerCandidates.isEmpty else {
            return .windowAmbiguousOrMissing
        }
        if ownerCandidates.contains(where: { $0.hasSecureContent || !Self.allowsText($0.title) }) {
            return .secureControlDetected
        }
        if let boundDisplay = display {
            let matchingBounds = ownerCandidates.filter { WindowPlacement.matches($0.bounds, bounds) }
            if let sameBounds = matchingBounds.first, let candDisplay = sameBounds.display,
               boundDisplay.hasMixedScaleOrDisplayChange(comparedTo: candDisplay) {
                return .displayScaleChanged
            }
            if ownerCandidates.contains(where: { cand in
                cand.display.map { boundDisplay.hasMixedScaleOrDisplayChange(comparedTo: $0) } ?? true
            }) {
                return .displayScaleChanged
            }
        }
        if ownerCandidates.contains(where: { !WindowPlacement.matches($0.bounds, bounds) }) {
            return .windowMoved
        }
        return .windowAmbiguousOrMissing
    }

    public static func containsSecureControl(in elements: [AXElementSnapshot]) -> Bool {
        elements.contains { element in
            element.secure ||
                element.role == (kAXSecureTextFieldSubrole as String) ||
                element.role == "AXSecureTextField" ||
                !allowsText(element.label) || !allowsText(element.detail ?? "") ||
                (element.value.map { !allowsText($0) } ?? false)
        }
    }

    @MainActor public static func focused(
        pid: pid_t,
        bundle: String,
        observedWindow: AXUIElement,
        displays: [DisplayGeometry]? = nil
    ) -> Self? {
        focused(pid: pid, bundle: bundle, observedWindow: observedWindow, displays: displays,
                inspect: { safeTree($0) })
    }

    @MainActor private static func focused(
        pid: pid_t, bundle: String, observedWindow: AXUIElement, displays: [DisplayGeometry]? = nil,
        inspect: (AXUIElement) -> Bool
    ) -> Self? {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier,
              let owner = NSRunningApplication(processIdentifier: pid),
              !owner.isTerminated, !owner.isHidden, owner.bundleIdentifier == bundle,
              MotionComparison.read(observedWindow, { observedWindow.bool(kAXMinimizedAttribute) == false }) == true,
              CapturePrivacyFilter().allowsWindow(bundleID: bundle), AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        if MotionComparison.deadline == nil { AXUIElementSetMessagingTimeout(app, 0.15) }
        var focused: CFTypeRef?
        guard MotionComparison.read(app, {
            AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused)
        }) == .success,
              let focused, CFEqual(focused, observedWindow),
              let bounds = AXTreeCrawler.frameAttribute(observedWindow), !bounds.isEmpty,
              inspect(observedWindow) else { return nil }
        let availableDisplays = displays ?? WindowDisplay.currentDisplayGeometries()
        let display = DisplayGeometry.containing(windowBounds: bounds, in: availableDisplays)
        return Self(pid: pid, bundle: bundle, bounds: bounds, display: display)
    }

    package struct PairedSnapshot: Equatable, Sendable {
        package let scope: WindowCaptureScope
        package let name: String
        package let description: String
    }

    /// Retain the exact AX object while the worker makes read-only calls on it.
    /// No actor transfers AppKit objects or a mutable AX tree.
    private struct PairedAXWindow: @unchecked Sendable {
        let element: AXUIElement
        let pid: pid_t
        let bundle: String
        let displays: [DisplayGeometry]

        func inspect(includeDescription: Bool) throws -> PairedSnapshot? {
            let app = AXUIElementCreateApplication(pid)
            guard AXUIElementSetMessagingTimeout(app, 0.15) == .success,
                  AXUIElementSetMessagingTimeout(element, 0.15) == .success,
                  stillFocused(in: app) else { throw PairedObservationRefusal.windowNotShared }
            let bounds = includeDescription ? AXTreeCrawler.frameAttribute(element) : nil
            var fragments = [String]()
            var controls = [(AXUIElement, String, String)]()
            var title = ""
            var refusal = PairedObservationRefusal.privateWindow
            let complete = safeTree(element, withheld: { refusal = $0 }) { node, role, fields in
                fragments.append(contentsOf: fields.compactMap { $0 })
                guard includeDescription else { return }
                if CFEqual(node, element) { title = fields[0] ?? "" }
                if AXTreeCrawler.interactiveRoles.contains(role), controls.count < 12,
                   let label = fields.prefix(2).compactMap({ $0 }).first(where: { !$0.isEmpty }),
                   label.utf8.count <= 120 {
                    controls.append((node, role, label))
                }
            }
            guard complete else { throw refusal }
            guard allowsObservationText(fragments) else { throw PairedObservationRefusal.secretOnScreen }
            guard stillFocused(in: app) else { throw PairedObservationRefusal.windowNotShared }
            guard includeDescription else { return nil }
            guard let bounds, !bounds.isEmpty, !title.isEmpty, title.utf8.count <= 160 else {
                throw PairedObservationRefusal.windowNotShared
            }
            let display = DisplayGeometry.containing(windowBounds: bounds, in: displays)
            let scope = WindowCaptureScope(pid: pid, bundle: bundle, bounds: bounds, display: display)
            guard let resolved = VerifiedTarget.resolve(scope) else { throw PairedObservationRefusal.windowNotShared }
            let lines = controls.compactMap { element, role, label -> String? in
                guard let frame = AXTreeCrawler.frameAttribute(element), !frame.isEmpty, resolved.bounds.contains(frame)
                else { return nil }
                switch role {
                case "AXButton": return "Button " + label
                case "AXCheckBox": return "Checkbox " + label
                case "AXTextField": return "Field " + label
                case "AXPopUpButton", "AXComboBox": return "Menu " + label
                default: return "Control " + label
                }
            }
            let description = lines.isEmpty ? "No named controls are visible." : lines.joined(separator: "\n")
            guard stillFocused(in: app), AXTreeCrawler.frameAttribute(element) == bounds else {
                throw PairedObservationRefusal.windowNotShared
            }
            guard allowsObservationText([description]) else { throw PairedObservationRefusal.secretOnScreen }
            return PairedSnapshot(scope: resolved, name: title, description: description)
        }

        private func stillFocused(in app: AXUIElement) -> Bool {
            var focused: CFTypeRef?
            return !Task.isCancelled && element.bool(kAXMinimizedAttribute) == false &&
                AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success &&
                focused.map { CFEqual($0, element) } == true
        }
    }

    @MainActor private static func pairedAXWindow(_ target: DesktopTarget, includeDescription: Bool) throws -> PairedAXWindow {
        guard target.pid != ProcessInfo.processInfo.processIdentifier, let window = target.window,
              let app = NSRunningApplication(processIdentifier: target.pid),
              !app.isTerminated, !app.isHidden, app.bundleIdentifier == target.bundle,
              CapturePrivacyFilter().allowsWindow(bundleID: target.bundle) else {
            throw PairedObservationRefusal.privateWindow
        }
        guard AXIsProcessTrusted(), !includeDescription || CGPreflightScreenCaptureAccess() else {
            throw PairedObservationRefusal.notAllowed
        }
        return PairedAXWindow(element: window, pid: target.pid, bundle: target.bundle,
                              displays: includeDescription ? WindowDisplay.currentDisplayGeometries() : [])
    }

    @MainActor package static func checkPairedTaskWindow(_ target: DesktopTarget) async throws {
        let window = try pairedAXWindow(target, includeDescription: false)
        _ = try await PairedObservationRead.run { try window.inspect(includeDescription: false) }
    }

    @MainActor package static func pairedSnapshot(_ target: DesktopTarget) async throws -> PairedSnapshot {
        let window = try pairedAXWindow(target, includeDescription: true)
        guard let snapshot = try await PairedObservationRead.run({ try window.inspect(includeDescription: true) }) else {
            throw PairedObservationRefusal.windowNotShared
        }
        return snapshot
    }

    static func allowsText(_ text: String, words: Bool = true) -> Bool {
        if text.isEmpty { return true }
        guard text.utf8.count <= 8192 else { return false }
        let filter = PromptInjectionFilter()
        return !ScreenSecrets.blocksLabel(text, words: words) &&
            filter.redactSecrets(text).redactionCount == 0 && !filter.scanAndQuarantine(text).detected
    }

    /// A partial, unresponsive or oversized tree cannot establish that the
    /// target window is safe to share. Proceed with text/AX only in that case.
    private static func safeTree(_ window: AXUIElement, withheld: ((PairedObservationRefusal) -> Void)? = nil,
                                 observe: ((AXUIElement, String, [String?]) -> Void)? = nil) -> Bool {
        var remaining = [window]
        var visited = 0
        // Paired descriptions have a separate, smaller observation contract.
        let nodeLimit = withheld == nil ? 2_048 : 192
        let deadline = MotionComparison.privacyDeadline(at: .now)
        while let element = remaining.popLast() {
            visited += 1
            guard !Task.isCancelled, visited <= nodeLimit, ContinuousClock.now < deadline else { return false }
            func read(_ key: String) throws -> CFTypeRef? {
                var value: CFTypeRef?
                switch MotionComparison.read(element, until: deadline, {
                    AXUIElementCopyAttributeValue(element, key as CFString, &value)
                }) {
                case .success: return value
                case .attributeUnsupported, .noValue: return nil
                default: throw BrainProtocolError.invalidEnvelope("Unable to review AX content")
                }
            }
            do {
                guard let role = try read(kAXRoleAttribute) as? String, !role.isEmpty, role != kAXSheetRole else {
                    return false
                }
                let subrole = try read(kAXSubroleAttribute) as? String ?? ""
                guard role != kAXSecureTextFieldSubrole, subrole != kAXSecureTextFieldSubrole else {
                    withheld?(.secretOnScreen)
                    return false
                }
                for key in ["AXPrivate", "AXProtectedContent"] {
                    if let flag = try read(key), flag as? Bool != false { return false }
                }
                let fields = try [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].map { try read($0) as? String }
                if let refusal = pairedWindowRestriction(
                    role: role, subrole: subrole, title: fields[0] ?? "", description: fields[1] ?? ""
                ) {
                    withheld?(refusal)
                    return false
                }
                guard fields.compactMap({ $0 }).allSatisfy({ allowsText($0) }) else {
                    withheld?(.secretOnScreen)
                    return false
                }
                observe?(element, role, fields)
                var count = 0
                switch MotionComparison.read(element, until: deadline, {
                    AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count)
                }) {
                case .success: break
                case .attributeUnsupported, .noValue: break
                default: return false
                }
                guard count >= 0, count <= nodeLimit - visited - remaining.count,
                      count > 0 || (role != kAXWindowRole && role != "AXWebArea") else { return false }
                for offset in stride(from: 0, to: count, by: 16) {
                    guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
                    let length = min(16, count - offset)
                    var children: CFArray?
                    guard MotionComparison.read(element, until: deadline, {
                        AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, offset, length, &children)
                    }) == .success,
                          let page = children as? [AXUIElement], page.count == length else { return false }
                    remaining.append(contentsOf: page)
                }
            } catch { return false }
        }
        return ContinuousClock.now < deadline
    }

    static func pairedWindowRestriction(role: String, subrole: String, title: String,
                                        description: String) -> PairedObservationRefusal? {
        let filter = PromptInjectionFilter()
        let name = filter.normalize(title)
        let detail = filter.normalize(description)
        guard AXTreeCrawler.isSecureField(role: role, subrole: subrole, title: title, descriptionText: description) ||
              AXTreeCrawler.isSecureField(role: role, subrole: subrole, title: name, descriptionText: detail)
        else { return nil }
        let words = (name + " " + detail).lowercased()
        return words.contains("private") || words.contains("incognito") ? .privateWindow : .secretOnScreen
    }
}
