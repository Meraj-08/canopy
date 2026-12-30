@preconcurrency import ApplicationServices
import CoreGraphics
import CryptoKit
import Foundation

public enum AXVisibility: String, Codable, Sendable {
    case unknown, visible, clipped, offscreen
}

public enum AXTruncation: String, Codable, Sendable {
    case nodes, depth, time, cancelled, inaccessible, text
}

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
    public let identifier: String
    public fileprivate(set) var stableKey: String
    public let visibility: AXVisibility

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
        depth: Int = 0,
        identifier: String = "",
        stableKey: String = "",
        visibility: AXVisibility = .unknown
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
        self.identifier = identifier
        self.stableKey = stableKey
        self.visibility = visibility
    }

    /// Compact one-line summary for LLM grounding (keeps token budget tight).
    public var compactLine: String {
        let label = title.isEmpty ? descriptionText : title
        let valPart = value.isEmpty ? "" : " val=\"\(value)\""
        let secPart = isSecure ? " [SECURE_REDACTED]" : ""
        let statePart = (enabled ? "" : " [disabled]") +
            (visibility == .unknown ? "" : " [\(visibility.rawValue)]")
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
    public let visitedCount: Int
    public let truncationReasons: Set<AXTruncation>

    public init(
        appName: String,
        bundleId: String,
        pid: Int32,
        nodes: [AXElementNode],
        secureFieldsRedacted: Int,
        truncatedByBudget: Bool,
        elapsedMs: Double,
        visitedCount: Int? = nil,
        truncationReasons: Set<AXTruncation> = []
    ) {
        self.appName = appName
        self.bundleId = bundleId
        self.pid = pid
        self.nodes = nodes
        self.secureFieldsRedacted = secureFieldsRedacted
        self.truncatedByBudget = truncatedByBudget
        self.elapsedMs = elapsedMs
        self.visitedCount = visitedCount ?? nodes.count
        self.truncationReasons = truncationReasons
    }

    /// Formats the snapshot into a compact, injection-quarantined text block.
    public func renderForModel(maxLines: Int = 120) -> String {
        var out: [String] = []
        out.append("APP: \(appName) (\(bundleId)) pid=\(pid) nodes=\(nodes.count) redacted=\(secureFieldsRedacted)")
        for node in nodes.prefix(max(0, maxLines)) {
            out.append(node.compactLine)
        }
        var reasons = truncationReasons.map(\.rawValue).sorted()
        if nodes.count > maxLines { reasons.append("lines") }
        if !reasons.isEmpty || truncatedByBudget {
            out.append("... [truncated] " + reasons.joined(separator: ","))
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
    public var pageSize: Int
    public var timeoutMs: Int

    public init(
        maxDepth: Int = 32,
        maxNodes: Int = 180,
        maxValueChars: Int = 96,
        interactiveRolesOnly: Bool = false,
        pageSize: Int = 16,
        timeoutMs: Int = 3000
    ) {
        self.maxDepth = maxDepth
        self.maxNodes = maxNodes
        self.maxValueChars = maxValueChars
        self.interactiveRolesOnly = interactiveRolesOnly
        self.pageSize = pageSize
        self.timeoutMs = timeoutMs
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

    struct Attributes {
        var role: String
        var subrole = ""
        var identifier = ""
        var title = ""
        var description = ""
        var placeholder = ""
        var frame = CGRect.zero
        var enabled = true
        var focused = false
        var hidden = false
        var protected = false
    }

    private struct Handle: Hashable {
        let element: AXUIElement
        static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }

    private enum ReadFailure: Error { case unavailable }

    public func crawlApplication(pid: Int32, appName: String, bundleId: String) -> AXTreeSnapshot {
        let app = AXUIElementCreateApplication(pid)
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        let status = CGGetActiveDisplayList(UInt32(ids.count), &ids, &count)
        let screens = status == .success ? ids.prefix(Int(count)).map(CGDisplayBounds) : []
        return crawl(root: Handle(element: app), pid: pid, appName: appName, bundleId: bundleId,
                     screens: screens, attributes: { handle in
            let element = handle.element
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
                  AXUIElementSetMessagingTimeout(element, 0.15) == .success else {
                throw ReadFailure.unavailable
            }
            func string(_ name: String) throws -> String {
                try Self.read(element, name) as? String ?? ""
            }
            func flag(_ name: String) throws -> Bool? {
                guard let raw = try Self.read(element, name) else { return nil }
                guard let flag = raw as? Bool else { throw ReadFailure.unavailable }
                return flag
            }
            var info = try Attributes(role: string(kAXRoleAttribute), subrole: string(kAXSubroleAttribute))
            guard !info.role.isEmpty else { throw ReadFailure.unavailable }
            info.protected = try flag("AXProtectedContent") == true || flag("AXPrivate") == true ||
                Self.isSecureField(role: info.role, subrole: info.subrole, title: "", descriptionText: "")
            if !info.protected {
                info.identifier = try string(kAXIdentifierAttribute)
                info.title = try string(kAXTitleAttribute)
                info.description = try string(kAXDescriptionAttribute)
                info.placeholder = try string(kAXPlaceholderValueAttribute)
            }
            info.frame = Self.frameAttribute(element) ?? .zero
            info.hidden = try flag("AXHidden") == true || flag("AXVisible") == false ||
                (info.role == "AXWindow" && flag(kAXMinimizedAttribute) == true)
            info.enabled = try flag(kAXEnabledAttribute) ?? true
            info.focused = try flag(kAXFocusedAttribute) ?? false
            return info
        }, value: { handle in
            let raw = try Self.read(handle.element, kAXValueAttribute)
            return raw as? String ?? (raw as? NSNumber)?.stringValue ?? ""
        }, children: { handle, attribute, offset, limit in
            let name = attribute as CFString
            var count = 0
            switch AXUIElementGetAttributeValueCount(handle.element, name, &count) {
            case .attributeUnsupported, .noValue: return []
            case .success: break
            default: throw ReadFailure.unavailable
            }
            guard count > offset else { return [] }
            let length = min(limit, count - offset)
            var raw: CFArray?
            guard AXUIElementCopyAttributeValues(handle.element, name, offset, length, &raw) == .success,
                  let page = raw as? [AXUIElement], page.count == length else { throw ReadFailure.unavailable }
            return page.map { Handle(element: $0) }
        })
    }

    private static func read(_ element: AXUIElement, _ name: String) throws -> CFTypeRef? {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, name as CFString, &value) {
        case .success: return value
        case .attributeUnsupported, .noValue: return nil
        default: throw ReadFailure.unavailable
        }
    }

    // Traverse a page at a time. Each edge consumes budget, including aliases,
    // cycles and containers excluded from the model's interactive view.
    func crawl<Element: Hashable>(
        root: Element, pid: Int32, appName: String, bundleId: String, screens: [CGRect],
        attributes: (Element) throws -> Attributes, value: (Element) throws -> String,
        children: (Element, String, Int, Int) throws -> [Element]
    ) -> AXTreeSnapshot {
        let start = DispatchTime.now().uptimeNanoseconds
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
        let depthLimit = min(64, max(0, config.maxDepth))
        let pageSize = min(64, max(1, config.pageSize))
        var remaining = max(0, config.maxNodes)
        var seen = Set<Element>()
        var nodes = [AXElementNode]()
        var reasons = Set<AXTruncation>()
        var redactions = 0
        var occurrences = [String: Int]()

        func expired() -> Bool {
            if Task.isCancelled { reasons.insert(.cancelled); return true }
            if elapsed() >= Double(config.timeoutMs) { reasons.insert(.time); return true }
            return false
        }

        func visit(_ element: Element, depth: Int, parent: String, clips: [CGRect]?) {
            guard remaining > 0 else { reasons.insert(.nodes); return }
            remaining -= 1
            guard !expired(), seen.insert(element).inserted else { return }
            guard let info = try? attributes(element) else { reasons.insert(.inaccessible); return }
            let secure = info.protected || Self.isSecureField(role: info.role, subrole: info.subrole,
                title: info.title, descriptionText: info.description, identifier: info.identifier,
                placeholder: info.placeholder)
            let include = secure || !config.interactiveRolesOnly || Self.interactiveRoles.contains(info.role)
            var raw = ""
            if include && !secure && !expired() {
                do { raw = try value(element) } catch { reasons.insert(.inaccessible) }
            }
            let frame = Self.validFrame(info.frame) ? info.frame : .zero
            let bounds = info.hidden ? [] : clips
            let visibility: AXVisibility
            if bounds?.isEmpty == true { visibility = .offscreen }
            else if frame.isEmpty || bounds == nil { visibility = .unknown }
            else if bounds?.contains(where: { $0.contains(frame) }) == true { visibility = .visible }
            else if bounds?.contains(where: { !$0.intersection(frame).isEmpty }) == true { visibility = .clipped }
            else { visibility = .offscreen }

            let result = sanitizeNode(id: "ax_\(nodes.count + 1)", role: info.role, subrole: info.subrole,
                rawTitle: info.title, rawDesc: info.description, rawValue: raw, frame: frame, enabled: info.enabled,
                focused: info.focused, isSecure: secure, depth: depth, identifier: info.identifier,
                visibility: visibility, parent: parent)
            var node = result.node
            let key = node.stableKey
            let occurrence = occurrences[key, default: 0] + 1
            occurrences[key] = occurrence
            node.stableKey += "-\(occurrence)"
            if include {
                nodes.append(node)
                if result.wasRedacted { redactions += 1 }
                if !secure && [info.title, info.description, info.identifier, raw].contains(where: {
                    $0.utf8.count > 8192 || $0.count > config.maxValueChars
                }) { reasons.insert(.text) }
            }
            guard !secure else { return }

            var childClips = bounds
            if ["AXWindow", "AXSheet", "AXDialog", "AXScrollArea", "AXWebArea", "AXSplitGroup",
                "AXTabGroup", "AXToolbar"].contains(info.role), !frame.isEmpty {
                childClips = bounds?.map { $0.intersection(frame) }.filter { !$0.isEmpty } ?? [frame]
            }
            var links = [kAXChildrenAttribute]
            switch info.role {
            case "AXApplication": links.insert(kAXWindowsAttribute, at: 0)
            case "AXWindow": links.insert("AXSheets", at: 0)
            case "AXTabGroup": links.append("AXTabs")
            case "AXScrollArea": links.append("AXContents")
            default: break
            }
            for link in links {
                var offset = 0
                while !expired() {
                    let limit = depth == depthLimit ? 1 : min(pageSize, max(1, remaining))
                    guard let page = try? children(element, link, offset, limit) else {
                        reasons.insert(.inaccessible)
                        break
                    }
                    guard !page.isEmpty else { break }
                    guard depth < depthLimit else { reasons.insert(.depth); return }
                    for child in page {
                        guard remaining > 0 else { reasons.insert(.nodes); return }
                        guard !expired() else { return }
                        visit(child, depth: depth + 1, parent: node.stableKey, clips: childClips)
                    }
                    if page.count < limit { break }
                    offset += page.count
                }
            }
        }

        visit(root, depth: 0, parent: bundleId, clips: screens.isEmpty ? nil : screens)
        return AXTreeSnapshot(appName: appName, bundleId: bundleId, pid: pid, nodes: nodes,
            secureFieldsRedacted: redactions, truncatedByBudget: !reasons.isDisjoint(with: [.depth, .nodes, .time, .text]),
            elapsedMs: elapsed(), visitedCount: seen.count, truncationReasons: reasons)
    }

    private static func validFrame(_ frame: CGRect) -> Bool {
        !frame.isEmpty && !frame.isInfinite &&
            [frame.minX, frame.minY, frame.maxX, frame.maxY, frame.width, frame.height].allSatisfy {
                Int(exactly: $0.rounded()) != nil
            }
    }

    public func sanitizeNode(
        id: String, role: String, subrole: String, rawTitle: String, rawDesc: String, rawValue: String,
        frame: CGRect, enabled: Bool, focused: Bool, isSecure: Bool, depth: Int,
        identifier: String = "", visibility: AXVisibility = .unknown, parent: String = ""
    ) -> (node: AXElementNode, wasRedacted: Bool) {
        let secure = isSecure || Self.isSecureField(role: role, subrole: subrole, title: rawTitle,
            descriptionText: rawDesc, identifier: identifier)
        var redacted = secure
        func clean(_ text: String) -> String {
            guard !secure, !text.isEmpty else { return "" }
            // Never leak a secret prefix by truncating before scanning.
            guard text.utf8.count <= 8192 else { redacted = true; return "[REDACTED:OVERSIZE]" }
            let scan = filter.redactSecrets(text)
            if scan.redactionCount > 0 { redacted = true }
            return String(scan.redactedText.prefix(max(0, config.maxValueChars)))
        }
        let title = clean(rawTitle), description = clean(rawDesc), identifier = clean(identifier)
        let value = secure ? "[REDACTED:SECURE_FIELD]" : clean(rawValue)
        let components = [parent, role, subrole, identifier, title].map { "\($0.utf8.count):\($0)" }.joined()
        let key = Data(SHA256.hash(data: Data(components.utf8))).base64EncodedString()
        let node = AXElementNode(id: id, role: role, subrole: subrole, title: title,
            descriptionText: description, value: value, frame: frame, enabled: enabled, focused: focused,
            isSecure: secure, depth: depth, identifier: identifier, stableKey: key, visibility: visibility)
        return (node, redacted)
    }

    public static func isSecureField(role: String, subrole: String, title: String, descriptionText: String,
                                     identifier: String = "", placeholder: String = "") -> Bool {
        let labels = [role, subrole, identifier, title, descriptionText, placeholder]
        guard labels.allSatisfy({ $0.utf8.count <= 8192 }) else { return true }
        let combined = labels.joined(separator: " ").lowercased()
        if ["secure", "password", "passcode", "private", "incognito", "protected"].contains(where: combined.contains) {
            return true
        }
        return ["AXTextField", "AXTextArea", "AXComboBox"].contains(role) &&
            sensitiveRoleHints.contains(where: combined.contains)
    }

    static func frameAttribute(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard MotionComparison.read(element, {
                  AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef)
              }) == .success,
              MotionComparison.read(element, {
                  AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef)
              }) == .success,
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
