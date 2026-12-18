import ApplicationServices
import Foundation

/// Matched against a single ScreenCaptureKit window. AX references and labels
/// remain local and never cross into the capture actor.
public struct WindowCaptureScope: Sendable, Equatable {
    let pid: pid_t
    let bundle: String
    let bounds: CGRect

    struct Candidate {
        let pid: pid_t
        let bundle: String
        let bounds: CGRect
        let layer: Int
    }

    func match(_ candidates: [Candidate], filter: CapturePrivacyFilter) -> Int? {
        guard pid > 0, filter.allowsWindow(bundleID: bundle), !bounds.isEmpty,
              !bounds.isInfinite, !bounds.isNull else { return nil }
        let indices = candidates.indices.filter { index in
            let item = candidates[index]
            return item.layer == 0 && item.pid == pid && item.bundle == bundle &&
                WindowPlacement.matches(item.bounds, bounds)
        }
        return indices.count == 1 ? indices.first : nil
    }

    @MainActor static func focused(pid: pid_t, bundle: String, observedWindow: AXUIElement) -> Self? {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier,
              CapturePrivacyFilter().allowsWindow(bundleID: bundle), AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focused, CFEqual(focused, observedWindow),
              let bounds = AXTreeCrawler.frameAttribute(observedWindow), !bounds.isEmpty,
              safeTree(observedWindow) else { return nil }
        return Self(pid: pid, bundle: bundle, bounds: bounds)
    }

    static func allowsText(_ text: String) -> Bool {
        if text.isEmpty { return true }
        guard text.utf8.count <= 8192 else { return false }
        let filter = PromptInjectionFilter()
        let normalized = filter.normalize(text)
        return !AXTreeCrawler.sensitiveRoleHints.contains(where: normalized.contains) &&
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
