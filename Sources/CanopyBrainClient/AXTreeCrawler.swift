@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation

/// A single node extracted from the macOS Accessibility (`AXUIElement`) tree.
/// Sensitive values (password fields, secure text fields, or secret-looking
/// titles) are automatically scrubbed before leaving the local client.
public struct AXElementNode: Sendable, Codable, Equatable {
    public let id: String
    public let role: String
    public let subrole: String
    public let title: String
    public let descriptionText: String
    public let value: String
    public let frame: CGRect
    public let enabled: Bool
    public let focused: Bool
    public let isSecure: Bool
    public let depth: Int

    public init(
        id: String,
        role: String,
        subrole: String = "",
        title: String = "",
        descriptionText: String = "",
        value: String = "",
        frame: CGRect = .zero,
        enabled: Bool = true,
        focused: Bool = false,
        isSecure: Bool = false,
        depth: Int = 0
    ) {
        self.id = id
        self.role = role
        self.subrole = subrole
        self.title = title
        self.descriptionText = descriptionText
        self.value = value
        self.frame = frame
        self.enabled = enabled
        self.focused = focused
        self.isSecure = isSecure
        self.depth = depth
    }

    /// Compact one-line summary for LLM grounding (keeps token budget tight).
    public var compactLine: String {
        let label = title.isEmpty ? descriptionText : title
        let valPart = value.isEmpty ? "" : " val=\"\(value)\""
        let secPart = isSecure ? " [SECURE_REDACTED]" : ""
        let statePart = enabled ? "" : " [disabled]"
        let x = Int(frame.origin.x.rounded())
        let y = Int(frame.origin.y.rounded())
        let w = Int(frame.size.width.rounded())
        let h = Int(frame.size.height.rounded())
        return "[\(id)] \(role) \"\(label)\"\(valPart)\(secPart)\(statePart) @(\(x),\(y) \(w)x\(h))"
    }
}

/// Result of crawling an application's Accessibility hierarchy.
public struct AXTreeSnapshot: Sendable, Codable, Equatable {
    public let appName: String
    public let bundleId: String
    public let pid: Int32
    public let nodes: [AXElementNode]
    public let secureFieldsRedacted: Int
    public let truncatedByBudget: Bool
    public let elapsedMs: Double

    public init(
        appName: String,
        bundleId: String,
        pid: Int32,
        nodes: [AXElementNode],
        secureFieldsRedacted: Int,
        truncatedByBudget: Bool,
        elapsedMs: Double
    ) {
        self.appName = appName
        self.bundleId = bundleId
        self.pid = pid
        self.nodes = nodes
        self.secureFieldsRedacted = secureFieldsRedacted
        self.truncatedByBudget = truncatedByBudget
        self.elapsedMs = elapsedMs
    }

    /// Formats the snapshot into a compact, injection-quarantined text block.
    public func renderForModel(maxLines: Int = 120) -> String {
        var out: [String] = []
        out.append("APP: \(appName) (\(bundleId)) pid=\(pid) nodes=\(nodes.count) redacted=\(secureFieldsRedacted)")
        for node in nodes.prefix(maxLines) {
            out.append(node.compactLine)
        }
        if nodes.count > maxLines || truncatedByBudget {
            out.append("... [truncated]")
        }
        return out.joined(separator: "\n")
    }
}

/// Bounds and privacy rules for the macOS Accessibility tree crawler.
public struct AXCrawlConfig: Sendable, Equatable {
    public var maxDepth: Int
    public var maxNodes: Int
    public var maxValueChars: Int
    public var interactiveRolesOnly: Bool

    public init(
        maxDepth: Int = 8,
        maxNodes: Int = 180,
        maxValueChars: Int = 96,
        interactiveRolesOnly: Bool = false
    ) {
        self.maxDepth = maxDepth
        self.maxNodes = maxNodes
        self.maxValueChars = maxValueChars
        self.interactiveRolesOnly = interactiveRolesOnly
    }
}

/// Recursive macOS `AXUIElement` tree crawler with automatic secure-field
/// scrubbing, secret redaction, and strict node/depth budgets so crawling
/// never stalls the UI or leaks passwords into model prompts.
public final class AXTreeCrawler: Sendable {
    public let config: AXCrawlConfig
    private let filter: PromptInjectionFilter

    public static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton",
        "AXPopUpButton", "AXComboBox", "AXMenuItem", "AXMenuButton", "AXLink",
        "AXTab", "AXSlider", "AXDisclosureTriangle", "AXIncrementor", "AXToolbar"
    ]

    public static let sensitiveRoleHints: [String] = [
        "password", "passcode", "secret", "cvv", "cvc", "pin code", "one-time", "otp", "token", "api key"
    ]

    public init(config: AXCrawlConfig = AXCrawlConfig(), filter: PromptInjectionFilter = PromptInjectionFilter()) {
        self.config = config
        self.filter = filter
    }

    /// Crawls the live macOS `AXUIElement` tree of the process identified by `pid`.
    public func crawlApplication(pid: Int32, appName: String, bundleId: String) -> AXTreeSnapshot {
        let started = DispatchTime.now().uptimeNanoseconds
        let appElement = AXUIElementCreateApplication(pid)
        var collected: [AXElementNode] = []
        var redactedCount = 0
        var truncated = false
        var nextId = 1

        var stack: [(AXUIElement, Int)] = [(appElement, 0)]
        while let (element, depth) = stack.popLast() {
            if collected.count >= config.maxNodes {
                truncated = true
                break
            }
            let role = Self.stringAttribute(element, kAXRoleAttribute) ?? ""
            let subrole = Self.stringAttribute(element, kAXSubroleAttribute) ?? ""
            let rawTitle = Self.stringAttribute(element, kAXTitleAttribute) ?? ""
            let rawDesc = Self.stringAttribute(element, kAXDescriptionAttribute) ?? ""
            let rawValue = Self.stringAttribute(element, kAXValueAttribute) ?? ""
            let enabled = Self.boolAttribute(element, kAXEnabledAttribute) ?? true
            let focused = Self.boolAttribute(element, kAXFocusedAttribute) ?? false
            let frame = Self.frameAttribute(element) ?? .zero

            let isSecure = Self.isSecureField(role: role, subrole: subrole, title: rawTitle, descriptionText: rawDesc)
            let includeNode = !config.interactiveRolesOnly || Self.interactiveRoles.contains(role) || isSecure

            if includeNode && !role.isEmpty {
                let sanitized = sanitizeNode(
                    id: "ax_\(nextId)",
                    role: role,
                    subrole: subrole,
                    rawTitle: rawTitle,
                    rawDesc: rawDesc,
                    rawValue: rawValue,
                    frame: frame,
                    enabled: enabled,
                    focused: focused,
                    isSecure: isSecure,
                    depth: depth
                )
                if sanitized.wasRedacted {
                    redactedCount += 1
                }
                collected.append(sanitized.node)
                nextId += 1
            }

            if depth < config.maxDepth {
                let children = Self.childrenAttribute(element)
                // Push in reverse so stack pops in visual/DOM order.
                for child in children.reversed() {
                    stack.append((child, depth + 1))
                }
            }
        }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000.0
        return AXTreeSnapshot(
            appName: appName,
            bundleId: bundleId,
            pid: pid,
            nodes: collected,
            secureFieldsRedacted: redactedCount,
            truncatedByBudget: truncated,
            elapsedMs: elapsedMs
        )
    }

    /// Pure sanitization helper used both by live `crawlApplication` and unit tests.
    public func sanitizeNode(
        id: String,
        role: String,
        subrole: String,
        rawTitle: String,
        rawDesc: String,
        rawValue: String,
        frame: CGRect,
        enabled: Bool,
        focused: Bool,
        isSecure: Bool,
        depth: Int
    ) -> (node: AXElementNode, wasRedacted: Bool) {
        let effectiveSecure = isSecure || Self.isSecureField(
            role: role, subrole: subrole, title: rawTitle, descriptionText: rawDesc
        )
        let cleanTitle = filter.redactSecrets(rawTitle).redactedText
        let cleanDesc = filter.redactSecrets(rawDesc).redactedText
        let cleanValue: String
        var redacted = false

        if effectiveSecure {
            cleanValue = "[REDACTED:SECURE_FIELD]"
            redacted = true
        } else {
            let truncatedVal = String(rawValue.prefix(config.maxValueChars))
            let scan = filter.redactSecrets(truncatedVal)
            cleanValue = scan.redactedText
            redacted = scan.redactionCount > 0
        }

        let node = AXElementNode(
            id: id,
            role: role,
            subrole: subrole,
            title: cleanTitle,
            descriptionText: cleanDesc,
            value: cleanValue,
            frame: frame,
            enabled: enabled,
            focused: focused,
            isSecure: effectiveSecure,
            depth: depth
        )
        return (node, redacted)
    }

    /// Returns `true` if a node represents a password/secret input field.
    public static func isSecureField(role: String, subrole: String, title: String, descriptionText: String) -> Bool {
        if subrole == (kAXSecureTextFieldSubrole as String) || subrole == "AXSecureTextField" {
            return true
        }
        let combined = (title + " " + descriptionText).lowercased()
        if role == "AXTextField" || role == "AXTextArea" || role == "AXComboBox" {
            for hint in sensitiveRoleHints where combined.contains(hint) {
                return true
            }
        }
        return false
    }

    // MARK: - Low-level AXUIElement Attribute Readers

    private static func stringAttribute(_ element: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
        guard err == .success, let value else { return nil }
        if let str = value as? String { return str }
        if let num = value as? NSNumber { return num.stringValue }
        return nil
    }

    private static func boolAttribute(_ element: AXUIElement, _ attr: String) -> Bool? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
        guard err == .success, let num = value as? NSNumber else { return nil }
        return num.boolValue
    }

    private static func childrenAttribute(_ element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
        guard err == .success, let array = value as? [AXUIElement] else { return [] }
        return array
    }

    private static func frameAttribute(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID()
        else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        let axPos = posVal as! AXValue
        let axSize = sizeVal as! AXValue
        guard AXValueGetValue(axPos, .cgPoint, &point),
              AXValueGetValue(axSize, .cgSize, &size)
        else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }
}
