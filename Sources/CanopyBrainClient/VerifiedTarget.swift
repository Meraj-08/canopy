import AppKit
import ApplicationServices
import CryptoKit

/// The executor never needs to retain the window JPEG.
struct VisualFrameBinding: Sendable {
    let seq: UInt32
    let scope: WindowCaptureScope
    let captureGeneration, layoutRevision: UInt64
    let timestamp: Double
    let imageSizePx: CGSize
    let sample: [UInt8]

    init(_ frame: CapturedObservationFrame, layoutRevision: UInt64) {
        seq = frame.seq
        scope = frame.scope
        captureGeneration = frame.captureGeneration
        self.layoutRevision = layoutRevision
        timestamp = frame.timestamp
        imageSizePx = frame.imageSizePx
        sample = frame.sample
    }
}

enum VerifiedTarget {
    static let photoshop = "com.adobe.Photoshop"
    private static let salt = SymmetricKey(size: .bits256)

    static func previousReference(for element: AXUIElement, role: String, label: String,
                                  sameContext: Bool, handles: [Int: AXUIElement],
                                  snapshots: [Int: AXElementSnapshot]) -> Int? {
        guard sameContext else { return nil }
        return handles.first { id, old in
            old == element && snapshots[id]?.role == role && snapshots[id]?.label == label
        }?.key
    }

    static func documentID(_ document: String, scope: WindowCaptureScope) -> String? {
        guard scope.bundle == photoshop, scope.windowID > 0, !document.isEmpty else { return nil }
        let identity = "\(scope.pid)|\(scope.windowID)|\(document)"
        return Data(HMAC<SHA256>.authenticationCode(for: Data(identity.utf8), using: salt)).base64EncodedString()
    }

    static func lessonIdentity(document: String?, scope: WindowCaptureScope) -> String? {
        if scope.bundle == photoshop {
            return document.flatMap { documentID($0, scope: scope) }
        }
        guard scope.windowID > 0, LessonWorkflow.allCases.contains(where: { $0.supports(scope.bundle) }),
              resolve(scope) == scope else { return nil }
        let identity = "\(scope.bundle)|\(scope.pid)|\(scope.windowID)"
        return Data(HMAC<SHA256>.authenticationCode(for: Data(identity.utf8), using: salt)).base64EncodedString()
    }

    static func adaptiveAXScope(_ scope: WindowCaptureScope, resolving: (WindowCaptureScope) -> WindowCaptureScope? = resolve)
        -> WindowCaptureScope? {
        guard scope.bundle != photoshop, LessonWorkflow.allCases.contains(where: { $0.supports(scope.bundle) }) else {
            return nil
        }
        return resolving(scope)
    }

    static func resolve(_ scope: WindowCaptureScope) -> WindowCaptureScope? {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        return resolve(scope, rows: rows)
    }

    static func resolve(_ scope: WindowCaptureScope, rows: [[String: Any]]) -> WindowCaptureScope? {
        let ids = rows.compactMap { row -> UInt32? in
            guard row[kCGWindowOwnerPID as String] as? pid_t == scope.pid,
                  row[kCGWindowLayer as String] as? Int == 0,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  CGRect(dictionaryRepresentation: bounds as CFDictionary) == scope.bounds else { return nil }
            return row[kCGWindowNumber as String] as? UInt32
        }
        guard ids.count == 1, let id = ids.first, id > 0, scope.windowID == 0 || scope.windowID == id else { return nil }
        return WindowCaptureScope(pid: scope.pid, bundle: scope.bundle, windowID: id,
                                  bounds: scope.bounds, display: scope.display)
    }

    static func button(_ title: String, in elements: [AXElementSnapshot]) -> AXElementSnapshot? {
        guard let ref = AXControlPolicy.uniqueRef(matching: title, in: elements),
              let button = elements.first(where: { $0.ref == ref }), button.enabled,
              button.ambiguous != true, button.role == "AXButton", button.frame.count == 4,
              button.frame[2] > 0, button.frame[3] > 0 else { return nil }
        return button
    }

    static func visual(_ action: DesktopAction, at point: CGPoint,
                       elements: [AXElementSnapshot]) -> AXElementSnapshot? {
        let a = action.args
        guard action.kind == "visual_click", action.element == nil, a.x != nil, a.y != nil,
              a.value == nil, a.onlyTargetFields, let title = a.target, let expected = a.expect,
              AXPresentationPolicy.inverseTitle(title) == expected,
              let control = button(title, in: elements) else { return nil }
        let f = control.frame
        return CGRect(x: f[0], y: f[1], width: f[2], height: f[3]).contains(point) ? control : nil
    }

    static func status(_ snapshot: AXElementSnapshot, value: String, roles: [String], frame: CGRect) -> Bool {
        snapshot.role == "AXStaticText" && !snapshot.enabled && !snapshot.secure &&
            snapshot.frame == [frame.minX, frame.minY, frame.width, frame.height] &&
            snapshot.label == "Background Removed" && value == snapshot.label && statusPath(roles)
    }

    static func statusPath(_ roles: [String]) -> Bool {
        guard roles.first == "AXStaticText", roles.last == "AXWindow",
              roles.contains("AXStatusBar") || roles.contains("AXStatusItem") else { return false }
        return roles.dropFirst().dropLast().allSatisfy { ["AXGroup", "AXStatusBar", "AXStatusItem"].contains($0) }
    }

    static func adaptiveLessonAncestry(_ roles: [String]) -> Bool {
        roles.first == "AXButton" && roles.last == "AXWindow" && !roles.contains("AXWebArea")
    }

    static func nativeLessonAncestry(_ roles: [String]) -> Bool {
        guard adaptiveLessonAncestry(roles) else { return false }
        let containers = roles.dropFirst().dropLast()
        return containers.contains("AXToolbar") &&
            containers.allSatisfy { $0 == "AXToolbar" || $0 == "AXGroup" }
    }

    static func lesson(target: String, expect: String, nonce: String,
                       workflow: LessonWorkflow = .photoshop, bundle: String = photoshop) -> Bool {
        guard workflow.supports(bundle), workflow.allowsReviewedPress,
              nonce.utf8.count == 32,
              nonce.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return false }
        if workflow == .photoshop {
            let steps = ["Properties": "Quick Actions", "Quick Actions": "Remove Background",
                         "Remove Background": "Background Removed"]
            return steps[target] == expect
        }
        guard let step = workflow.buttons.first else { return false }
        return step.label == target && step.inverse?.label == expect
    }

    static func matches(_ action: DesktopAction, ref: Int, target: String, expect: String, nonce: String,
                        workflow: LessonWorkflow = .photoshop, bundle: String = photoshop) -> Bool {
        let a = action.args
        return action.kind == "lesson_press" && action.id == "review-" + nonce && action.element == ref &&
            a.value == nonce && a.target == target && a.expect == expect && a.onlyTargetFields &&
            a.x == nil && a.y == nil && lesson(target: target, expect: expect, nonce: nonce, workflow: workflow, bundle: bundle)
    }
}

private extension DesktopAction.Arguments {
    var onlyTargetFields: Bool {
        text == nil && keys == nil && app == nil && position == nil && button == nil &&
        dx == nil && dy == nil && count == nil && ms == nil
    }
}
