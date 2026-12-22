import AppKit
import ApplicationServices
import Foundation

extension ReachWindow where ID == AXUIElement {
    static func inspect(_ window: ID, cancelled: () -> Bool) -> ReachScan<ID> {
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success, pid > 0,
              let process = NSRunningApplication(processIdentifier: pid), !process.isTerminated,
              let bundle = process.bundleIdentifier else { return .blocked }
        return scan(root: window, bundle: bundle, cancelled: cancelled, acceptsText: { $0.acceptsText }, read: ReachAX.read)
    }
}

enum ReachAX {
    private static let keys = ["AXRole", "AXChildren", "AXTitle", "AXDescription", "AXSubrole",
        "AXIdentifier", "AXPlaceholderValue", "AXPosition", "AXSize", "AXFocused", "AXHidden",
        "AXModal", "AXEditable", "AXEditableAncestor"]

    static func read(_ element: AXUIElement) -> ReachNode<AXUIElement>? {
        var result: CFArray?
        guard AXUIElementSetMessagingTimeout(element, 0.04) == .success,
              AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &result) == .success,
              let values = result as? [AnyObject], values.count == keys.count else { return nil }
        var fields = [String: AnyObject]()
        for (key, value) in zip(keys, values) {
            if value is NSNull { continue }
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError {
                var error = AXError.failure
                guard AXValueGetValue(value as! AXValue, .axError, &error),
                      error == .noValue || error == .attributeUnsupported else { return nil }
                continue
            }
            fields[key] = value
        }
        guard let role = fields["AXRole"] as? String else { return nil }
        var node = ReachNode<AXUIElement>(role: role)
        if let children = fields["AXChildren"] {
            guard let list = children as? [AnyObject], list.count < 5000,
                  list.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() }) else { return nil }
            node.children = list.map { $0 as! AXUIElement }
        } else if ["AXWindow", "AXSheet", "AXDialog", "AXMenu", "AXPopover", "AXWebArea", "AXGroup",
                   "AXScrollArea", "AXList", "AXTable", "AXOutline", "AXRow", "AXCell", "AXSplitGroup",
                   "AXToolbar", "AXTabGroup"].contains(role) { return nil }
        for key in ["AXTitle", "AXDescription", "AXSubrole", "AXIdentifier", "AXPlaceholderValue"] {
            if let value = fields[key], !(value is String) { return nil }
        }
        node.title = fields["AXTitle"] as? String ?? ""
        node.detail = fields["AXDescription"] as? String ?? ""
        node.subrole = fields["AXSubrole"] as? String ?? ""
        node.identifier = fields["AXIdentifier"] as? String ?? ""
        node.placeholder = fields["AXPlaceholderValue"] as? String ?? ""
        for key in ["AXFocused", "AXHidden", "AXModal", "AXEditable"] {
            if let value = fields[key], !(value is Bool) { return nil }
        }
        node.focused = fields["AXFocused"] as? Bool == true
        node.hidden = fields["AXHidden"] as? Bool == true
        node.modal = fields["AXModal"] as? Bool == true
        node.editable = fields["AXEditable"] as? Bool == true || fields["AXEditableAncestor"] != nil
        if let p = fields["AXPosition"], let s = fields["AXSize"],
           CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() {
            var origin = CGPoint.zero, size = CGSize.zero
            if AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) {
                node.frame = CGRect(origin: origin, size: size)
            }
        }
        if role == "AXStaticText", !node.editable {
            var value: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) {
            case .success:
                guard let text = value as? String else { return nil }
                node.staticText = text
            case .noValue, .attributeUnsupported: break
            default: return nil
            }
        }
        return node
    }
}
