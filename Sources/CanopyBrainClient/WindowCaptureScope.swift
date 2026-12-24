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

    public func match(_ candidates: [Candidate], filter: CapturePrivacyFilter) -> Int? {
        guard pid > 0, filter.allowsWindow(bundleID: bundle), !bounds.isEmpty,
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
        if pid != other.pid || bundle != other.bundle {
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
        guard pid > 0, pid == candidate.pid,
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
              pid > 0, candidate.pid == pid,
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
        guard pid > 0, filter.allowsWindow(bundleID: bundle) else {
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
                !allowsText(element.label) ||
                (element.value.map { !allowsText($0) } ?? false)
        }
    }

    @MainActor public static func focused(
        pid: pid_t,
        bundle: String,
        observedWindow: AXUIElement,
        displays: [DisplayGeometry]? = nil
    ) -> Self? {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier,
              let owner = NSRunningApplication(processIdentifier: pid),
              !owner.isTerminated, !owner.isHidden, owner.bundleIdentifier == bundle,
              observedWindow.bool(kAXMinimizedAttribute) == false,
              CapturePrivacyFilter().allowsWindow(bundleID: bundle), AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focused, CFEqual(focused, observedWindow),
              let bounds = AXTreeCrawler.frameAttribute(observedWindow), !bounds.isEmpty,
              safeTree(observedWindow) else { return nil }
        let availableDisplays = displays ?? WindowDisplay.currentDisplayGeometries()
        let display = DisplayGeometry.containing(windowBounds: bounds, in: availableDisplays)
        return Self(pid: pid, bundle: bundle, bounds: bounds, display: display)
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
    private static func safeTree(_ window: AXUIElement) -> Bool {
        var remaining = [window]
        var visited = 0
        let deadline = ContinuousClock.now + .milliseconds(450)
        while let element = remaining.popLast() {
            visited += 1
            guard !Task.isCancelled, visited <= 192, ContinuousClock.now < deadline else { return false }
            func read(_ key: String) throws -> CFTypeRef? {
                var value: CFTypeRef?
                switch AXUIElementCopyAttributeValue(element, key as CFString, &value) {
                case .success: return value
                case .attributeUnsupported, .noValue: return nil
                default: throw BrainProtocolError.invalidEnvelope("Unable to review AX content")
                }
            }
            do {
                guard let role = try read(kAXRoleAttribute) as? String, !role.isEmpty,
                      role != kAXSheetRole, role != kAXSecureTextFieldSubrole,
                      try read(kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole else { return false }
                for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                    if let text = try read(key) as? String, !allowsText(text) { return false }
                }
                let children = try read(kAXChildrenAttribute)
                if let children {
                    guard let list = children as? [AXUIElement],
                          visited + remaining.count + list.count <= 192 else { return false }
                    if (role == kAXWindowRole || role == "AXWebArea") && list.isEmpty { return false }
                    remaining.append(contentsOf: list)
                } else if role == kAXWindowRole || role == "AXWebArea" {
                    return false
                }
            } catch { return false }
        }
        return ContinuousClock.now < deadline
    }
}
