import Foundation

/// Local equality witnesses only. No coordinates, labels, frame, or executable operation.
package struct MotionReference {
    private let path: [AnyHashable] // target first, authorized window last
    private let role: String

    init?(_ target: ManipulationBoundary.MotionIdentity) {
        let chain = [target.element] + target.parents
        guard (2...AXAncestry.limit).contains(chain.count), Set(chain).count == chain.count,
              !target.role.isEmpty, target.role != "AXUnknown", target.role.utf8.count <= 128 else { return nil }
        path = chain
        role = target.role
    }

    // Unlike a discovery traversal, duplicate edges are ambiguous, even to the same handle.
    // Without retaining content, conservatively reject every other node of the same role.
    func matches<Node: Hashable>(window: Node, limit: Int, current: () -> Bool,
                                 geometry: (Node, Node) -> Bool = { _, _ in true },
                                 readRole: (Node) -> String?, parent: (Node) -> Node?,
                                 children: (Node, Int) -> (nodes: [Node], status: AXScanStatus)) -> Bool {
        guard path.last == AnyHashable(window), limit >= path.count else { return false }
        let expectedParents = Dictionary(uniqueKeysWithValues: zip(path, path.dropFirst()))
        var queue = [window]
        var seen: Set<Node> = [window]
        var index = 0
        var found: Node?
        while index < queue.count {
            let node = queue[index]
            index += 1
            guard current(), let candidate = readRole(node), !candidate.isEmpty else { return false }
            if candidate == role {
                guard found == nil, AnyHashable(node) == path.first else { return false }
                found = node
            }
            let remaining = limit - queue.count
            let branch = children(node, remaining)
            guard branch.status == .complete, branch.nodes.count <= remaining else { return false }
            for child in branch.nodes {
                guard current(), seen.insert(child).inserted, parent(child) == node else { return false }
                if let expected = expectedParents[AnyHashable(child)], expected != AnyHashable(node) { return false }
                queue.append(child)
            }
        }
        guard let found, current(), readRole(found) == role else { return false }
        var cursor = found
        for ancestor in path.dropFirst() {
            guard current(), let next = parent(cursor), AnyHashable(next) == ancestor else { return false }
            cursor = next
        }
        return cursor == window && current() && geometry(found, window) && current()
    }
}
