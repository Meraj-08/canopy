import AppKit

/// A cue witness is local and short lived. No label or location is serialized from it.
package struct SpokenPoint: Sendable {
    package let point: CGPoint
    let pid: pid_t
    let window, display: UInt32
    let identity: Identity?
    package let expires: ContinuousClock.Instant

    package init(point: CGPoint, pid: pid_t, window: UInt32, display: UInt32,
                 identity: Identity?, expires: ContinuousClock.Instant) {
        self.point = point
        self.pid = pid
        self.window = window
        self.display = display
        self.identity = identity
        self.expires = expires
    }

    // Immutable handles for equality only. AX reads stay on the main actor.
    package enum Identity: @unchecked Sendable, Equatable {
        case control(AXUIElement, AXUIElement, CGRect, CGRect, Int, FinderRow?)

        // A Finder list hit is often a child of the row whose name was released
        // by the read gate. Keep both identities. A row alone is not a hit.
        package struct FinderRow: Equatable {
            let element: AXUIElement
            let rect: CGRect
            let item: Int

            @MainActor static func read(from leaf: AXUIElement) -> Self? {
                var node = leaf
                var address: URL?
                for _ in 0..<6 {
                    guard !node.sensitive else { return nil }
                    address = address ?? (node.read(kAXURLAttribute) as? URL)
                    let role = node.string(kAXRoleAttribute)
                    if role == kAXRowRole {
                        guard let address, address.isFileURL, let rect = AXTreeCrawler.frameAttribute(node) else { return nil }
                        return Self(element: node, rect: rect, item: address.hashValue)
                    }
                    guard role != kAXWindowRole, let parent = node.element(kAXParentAttribute) else { return nil }
                    node = parent
                }
                return nil
            }
        }

        @MainActor func leaf(in row: AXUIElement) -> AXUIElement? {
            guard case let .control(element, _, _, _, _, original?) = self,
                  original.element == row, FinderRow.read(from: element) == original else { return nil }
            return element
        }
        #if DEBUG
        case fixture(AXElementSnapshot)
        #endif

        @MainActor package static func capture(_ point: CGPoint, in target: DesktopTarget) -> Self? {
            guard AXIsProcessTrusted(), let window = target.window else { return nil }
            var control: AXUIElement?
            let system = AXUIElementCreateSystemWide()
            guard AXUIElementSetMessagingTimeout(system, 0.03) == .success,
                  AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &control) == .success,
                  let control, control.element(kAXWindowAttribute) == window,
                  let bounds = AXTreeCrawler.frameAttribute(window), bounds.contains(point),
                  let rect = AXTreeCrawler.frameAttribute(control), rect.contains(point),
                  !control.sensitive else { return nil }
            let row = target.bundle == "com.apple.finder" ? FinderRow.read(from: control) : nil
            return .control(control, window, bounds, rect, fingerprint(control), row)
        }

        @MainActor private static func fingerprint(_ control: AXUIElement) -> Int {
            var digest = Hasher()
            digest.combine(control.string(kAXRoleAttribute))
            digest.combine(control.string(kAXIdentifierAttribute))
            digest.combine(control.rawLabel)
            digest.combine(control.read(kAXURLAttribute) as? URL)
            return digest.finalize()
        }

        @MainActor func matches(_ item: AXElementSnapshot, scope: WindowCaptureScope,
                                handle: AXUIElement?, window: AXUIElement?) -> Bool {
            switch self {
            case let .control(element, original, bounds, rect, signature, row):
                let frame: CGRect
                if item.role == kAXRowRole {
                    guard let handle, let row, leaf(in: handle) == element else { return false }
                    frame = row.rect
                } else {
                    guard handle == element else { return false }
                    frame = rect
                }
                return original == window && bounds == scope.bounds &&
                    item.frame == [frame.minX, frame.minY, frame.width, frame.height] &&
                    AXTreeCrawler.frameAttribute(element) == rect && Self.fingerprint(element) == signature
            #if DEBUG
            case .fixture(let expected): return handle == nil && item == expected
            #endif
            }
        }
    }
}

package struct SpokenBinding: Sendable {
    let revision: ReferenceRevision
    let refs: [Int]
    let pixels: [Int]
    package let expires: ContinuousClock.Instant

    let targets: [ReferenceEvidence.Target]
    let hints: [SpokenPoint]

    func matches(_ action: DesktopAction, scan: DesktopObservation) -> Bool {
        let a = action.args
        guard !a.hasRepeat, !a.hasExtendedManipulation, a.app == nil, a.text == nil,
              a.keys == nil, a.value == nil, a.position == nil, a.ms == nil else { return false }
        if refs.count == 1 {
            return action.kind == "click" && action.element == refs[0] && a.review == "required" &&
                a.target == nil && a.expect == nil && a.button ?? "left" == "left" && a.count ?? 1 == 1 &&
                a.x == nil && a.y == nil && a.dx == nil && a.dy == nil
        }
        let labels = refs.compactMap { ref in scan.elements.first { $0.ref == ref }?.label }
        return action.kind == "reviewed_drag" && action.element == nil && a.review == nil &&
            a.button == nil && a.count == nil && labels.count == 2 && labels == [a.target, a.expect] &&
            pixels.count == 4 && pixels == [a.x, a.y, a.dx, a.dy]
    }
}

package struct SpokenCandidate: Equatable {
    package let name: String
    package let mark: CGRect
    package let canConfirm: Bool
}
