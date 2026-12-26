import ApplicationServices
import Foundation

/// Reads the facts every node needs in one request instead of one each.
///
/// One cache serves one pass over a window, so each name is judged and sent
/// from the same read. It is never kept: the checks right before an input make
/// a new one or read live. Anything it could not read falls back to a live read,
/// so a failure is never mistaken for a missing attribute.
final class AXReadCache<Node: Hashable> {
    enum Fact {
        case value(CFTypeRef)
        /// The app says that this node has no such attribute.
        case absent
    }

    private let fetch: (Node) -> [String: Fact]
    private let live: (Node, String) -> CFTypeRef?
    private var facts: [Node: [String: Fact]] = [:]

    init(fetch: @escaping (Node) -> [String: Fact], live: @escaping (Node, String) -> CFTypeRef?) {
        self.fetch = fetch
        self.live = live
    }

    /// Nil if the batch did not settle this attribute.
    func fact(_ node: Node, _ key: String) -> Fact? {
        if let known = facts[node] { return known[key] }
        let read = fetch(node)
        facts[node] = read
        return read[key]
    }

    func read(_ node: Node, _ key: String) -> CFTypeRef? {
        switch fact(node, key) {
        case .value(let value): value
        case .absent: nil
        case nil: live(node, key)
        }
    }

    func string(_ node: Node, _ key: String) -> String { read(node, key) as? String ?? "" }
    func bool(_ node: Node, _ key: String) -> Bool? { (read(node, key) as? NSNumber)?.boolValue }

    func rawLabel(_ node: Node) -> String {
        let title = string(node, kAXTitleAttribute)
        return title.isEmpty ? string(node, kAXDescriptionAttribute) : title
    }

    func frame(_ node: Node) -> CGRect? {
        guard let position = read(node, kAXPositionAttribute), let size = read(node, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var frame = CGRect.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &frame.origin),
              AXValueGetValue(size as! AXValue, .cgSize, &frame.size) else { return nil }
        return frame
    }
}

extension AXReadCache where Node == AXUIElement {
    /// Values are left out. Only static text needs one, and a field's contents
    /// or a whole document should not be read just to list a window.
    private static var batch: [String] {
        [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXParentAttribute,
         kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXModalAttribute, "AXHidden"]
    }

    static func window() -> AXReadCache {
        AXReadCache(fetch: { element in
            AXUIElementSetMessagingTimeout(element, 0.04)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, batch as CFArray, [], &values) == .success,
                  let values = values as? [CFTypeRef] else { return [:] }
            return facts(batch, values)
        }, live: { $0.read($1) })
    }

    func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = read(node, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
}

extension AXReadCache {
    /// A batch reports a failed attribute as an error value in its place.
    static func facts(_ keys: [String], _ values: [CFTypeRef]) -> [String: Fact] {
        guard keys.count == values.count else { return [:] }
        var result: [String: Fact] = [:]
        for (key, value) in zip(keys, values) {
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError {
                var error = AXError.failure
                AXValueGetValue(value as! AXValue, .axError, &error)
                if error == .noValue || error == .attributeUnsupported { result[key] = .absent }
            } else if CFGetTypeID(value) != CFNullGetTypeID() {
                result[key] = .value(value)
            }
        }
        return result
    }
}
