import AppKit
import ApplicationServices
import CryptoKit

/// The executor never needs to retain the window JPEG.
struct VisualFrameBinding: Sendable {
    let boundAt = ContinuousClock.now
    let seq: UInt32
    let scope: WindowCaptureScope
    let captureGeneration, layoutRevision: UInt64
    let timestamp: Double
    let imageSizePx: CGSize
    let sample: [UInt8]
    let hasScopedImage: Bool

    func isCurrent(generation: UInt64, layoutRevision: UInt64, sequence: UInt32, now: Double) -> Bool {
        hasScopedImage && sample.count == 256 && seq != 0 && seq == sequence &&
            generation != 0 && captureGeneration == generation && self.layoutRevision == layoutRevision &&
            imageSizePx.width.isFinite && imageSizePx.height.isFinite &&
            imageSizePx.width > 0 && imageSizePx.height > 0 &&
            (0...WindowFrameCache.maxAge).contains(now - timestamp)
    }

    /// Same window, source and layout, and strictly newer.
    func canAdvance(to frame: CapturedObservationFrame, layoutRevision: UInt64) -> Bool {
        self.layoutRevision == layoutRevision && frame.captureGeneration == captureGeneration
            && frame.scope == scope && frame.seq > seq && frame.timestamp > timestamp
            && frame.imageSizePx == imageSizePx && !frame.jpeg.isEmpty && frame.sample.count == 256
    }

    init(_ frame: CapturedObservationFrame, layoutRevision: UInt64) {
        seq = frame.seq
        scope = frame.scope
        captureGeneration = frame.captureGeneration
        self.layoutRevision = layoutRevision
        timestamp = frame.timestamp
        imageSizePx = frame.imageSizePx
        sample = frame.sample
        hasScopedImage = !frame.jpeg.isEmpty && frame.display == frame.scope.display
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

    /// Two windows can share a frame. macOS lists them front to back, and the
    /// caller already knows this one has the focus.
    static func frontWindowID(pid: pid_t, bounds: CGRect, rows: [[String: Any]]? = nil) -> UInt32? {
        let rows = rows ?? CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                      kCGNullWindowID) as? [[String: Any]] ?? []
        return rows.lazy.compactMap { row -> UInt32? in
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid, row[kCGWindowLayer as String] as? Int == 0,
                  let frame = row[kCGWindowBounds as String] as? NSDictionary,
                  CGRect(dictionaryRepresentation: frame as CFDictionary) == bounds else { return nil }
            return row[kCGWindowNumber as String] as? UInt32
        }.first { $0 > 0 }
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

    static func lessonGuidanceAncestry(_ roles: [String], workflow: LessonWorkflow?, bundle: String) -> Bool {
        guard let workflow else { return adaptiveLessonAncestry(roles) }
        guard workflow.supports(bundle), roles.last == "AXWindow" else { return false }
        switch workflow {
        case .formField: return roles.first == "AXTextField" && roles.contains("AXWebArea")
        case .slideTextBox:
            return ["AXButton", "AXTextArea", "AXTab", "AXRadioButton"].contains(roles.first ?? "") &&
                !roles.contains("AXWebArea")
        default: return false
        }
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

package enum TargetRefusal: Error, Equatable {
    case staleFrame, windowChanged, windowMoved, displayChanged, incompleteScan
    case missing, replaced, ambiguous, lookAlike, roleChanged, labelChanged, incompleteLabel
    case neighboursChanged, unavailable, protectedContent, outsideWindow, covered

    package var message: String {
        switch self {
        case .staleFrame: "I need a new picture of this window."
        case .windowChanged: "I can’t confirm this is the same window."
        case .windowMoved: "The window moved or changed size. I need to check it again."
        case .displayChanged: "The screen or its scale changed. I need to check it again."
        case .incompleteScan: "I couldn’t check the whole window."
        case .missing: "I can’t find that control anymore."
        case .replaced: "A different control has the same name."
        case .ambiguous: "I found more than one possible control."
        case .lookAlike: "The names look too similar to tell apart."
        case .roleChanged: "The kind of control changed."
        case .incompleteLabel: "I can’t confirm the full name of this control or a nearby one."
        case .labelChanged: "The control’s name changed."
        case .neighboursChanged: "The nearby controls changed. I can’t confirm the right one."
        case .unavailable: "I can’t confirm that control is available."
        case .protectedContent: "I can’t use this window while protected information is visible."
        case .outsideWindow: "I can’t see the whole control in this window."
        case .covered: "Something is covering that control."
        }
    }
}

extension VerifiedTarget {
    // Keep in sync with pointer/grounding.py. These keys can veto a choice,
    // never supply a match. Both suites use target-lookalikes.json.
    private static let lookAlikes: [Unicode.Scalar: Unicode.Scalar] = {
        var map = [Unicode.Scalar: Unicode.Scalar]()
        for group in ["aаАαΑ", "bвВβΒ", "cсС", "dԁ", "eеЕεΕ", "hнНηΗ", "iіІιΙ",
                      "jјЈ", "kкКκΚ", "mмМμΜ", "nΝ", "oоОοΟՕօ", "pрРρΡ", "qԛ",
                      "sѕЅ", "tтТτΤ", "uυ", "vν", "wԝ", "xхХχΧ", "yуУΥ", "zζΖ"] {
            for scalar in group.unicodeScalars.dropFirst() { map[scalar] = group.unicodeScalars.first }
        }
        return map
    }()

    private static func comparisonKey(_ text: String) -> String {
        // Decompose first so accented letters expose their base for mapping.
        // Recompose after mapping so equivalent accents compare alike.
        var visible = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0xAD, 0x34F, 0x180E, 0x200B...0x200F, 0x202A...0x202E,
                 0x2060...0x206F, 0xFE00...0xFE0F, 0xFEFF, 0xE0000...0xE007F, 0xE0100...0xE01EF:
                continue
            default:
                visible.unicodeScalars.append(scalar)
            }
        }
        var mapped = ""
        for scalar in visible.decomposedStringWithCompatibilityMapping.unicodeScalars {
            mapped.unicodeScalars.append(lookAlikes[scalar] ?? scalar)
        }
        return mapped.lowercased().precomposedStringWithCompatibilityMapping
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func conflict(for label: String, in controls: [AXElementSnapshot]) -> TargetRefusal? {
        let key = comparisonKey(label)
        guard !key.isEmpty else { return .unavailable }
        var refs = Set<Int>()
        var matched = false
        for item in controls {
            guard !item.secure, item.role != "AXSecureTextField" else { return .protectedContent }
            guard refs.insert(item.ref).inserted else { return .ambiguous }
            if item.label == label {
                guard !matched, item.ambiguous != true, item.sameLabel == nil else { return .ambiguous }
                matched = true
            } else if comparisonKey(item.label) == key {
                return .lookAlike
            }
        }
        return nil
    }

    /// For controls that share one exact name, where the caller compares the whole
    /// group: another name that only looks the same still stops the step.
    static func hasLookAlike(_ label: String, in controls: [AXElementSnapshot]) -> Bool {
        let key = comparisonKey(label)
        return controls.contains { $0.label != label && comparisonKey($0.label) == key }
    }

    /// Both observations must come from the same executor in AX traversal order.
    /// Only previousReference can carry a handle's identity across scans.
    /// This returns evidence only. The caller still checks authority, policy and hit.
    /// `fullNames` means labels are complete and were already checked for secrets.
    /// `surface` is the frame of a menu or popover that reaches past the window.
    static func reidentify(ref: Int, from original: DesktopObservation, in current: DesktopObservation,
                           originalScope: WindowCaptureScope, currentScope: WindowCaptureScope,
                           fullNames: Bool = false, surface: CGRect? = nil)
        -> Result<AXElementSnapshot, TargetRefusal> {
        guard originalScope.pid > 0, originalScope.windowID != 0, !originalScope.bundle.isEmpty,
              originalScope.pid == currentScope.pid, originalScope.windowID == currentScope.windowID,
              original.bundleID == originalScope.bundle, current.bundleID == original.bundleID,
              currentScope.bundle == original.bundleID, original.scopeID == current.scopeID,
              original.layer == current.layer else { return .failure(.windowChanged) }
        guard originalScope.bounds == currentScope.bounds else { return .failure(.windowMoved) }
        guard originalScope.display == currentScope.display else { return .failure(.displayChanged) }
        guard original.scanStatus == AXScanStatus.complete.rawValue,
              current.scanStatus == AXScanStatus.complete.rawValue else { return .failure(.incompleteScan) }
        let before = original.elements, after = current.elements
        guard let index = before.firstIndex(where: { $0.ref == ref }) else { return .failure(.missing) }
        let target = before[index]
        // DesktopActionExecutor.label clips to 96 characters without a flag.
        guard fullNames || target.label.count < 96 else { return .failure(.incompleteLabel) }
        guard ref > 0, !target.role.isEmpty,
              !target.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !target.label.uppercased().contains("[REDACTED") else { return .failure(.unavailable) }
        guard WindowCaptureScope.allowsText(target.label, words: !fullNames) else { return .failure(.protectedContent) }
        for controls in [before, after] {
            if let reason = conflict(for: target.label, in: controls) { return .failure(reason) }
        }
        guard let next = after.firstIndex(where: { $0.ref == ref }) else {
            return .failure(after.contains { $0.label == target.label } ? .replaced : .missing)
        }
        let found = after[next]
        guard fullNames || found.label.count < 96 else { return .failure(.incompleteLabel) }
        guard found.role == target.role else { return .failure(.roleChanged) }
        guard found.label == target.label else { return .failure(.labelChanged) }
        guard target.enabled, found.enabled else { return .failure(.unavailable) }
        for offset in [-1, 1] {
            let i = index + offset, j = next + offset
            guard before.indices.contains(i) == after.indices.contains(j) else { return .failure(.neighboursChanged) }
            if before.indices.contains(i) {
                guard fullNames || (before[i].label.count < 96 && after[j].label.count < 96) else {
                    return .failure(.incompleteLabel)
                }
                guard before[i].ref == after[j].ref, before[i].role == after[j].role,
                      before[i].label == after[j].label else { return .failure(.neighboursChanged) }
            }
        }
        let f = found.frame
        guard f.count == 4, f.allSatisfy(\.isFinite), f[2] > 0, f[3] > 0,
              !currentScope.bounds.isInfinite, !currentScope.bounds.isEmpty,
              (surface ?? currentScope.bounds).contains(CGRect(x: f[0], y: f[1], width: f[2], height: f[3])) else {
            return .failure(.outsideWindow)
        }
        return .success(found)
    }

    /// Supply the current stream generation, revision and sequence independently.
    static func reidentify(ref: Int, from original: DesktopObservation, in current: DesktopObservation,
                           originalScope: WindowCaptureScope, currentScope: WindowCaptureScope,
                           frame: VisualFrameBinding, generation: UInt64, layoutRevision: UInt64,
                           sequence: UInt32, now: Double, fullNames: Bool = false,
                           surface: CGRect? = nil) -> Result<AXElementSnapshot, TargetRefusal> {
        guard frame.scope == currentScope else { return .failure(.windowChanged) }
        guard let display = currentScope.display, display.bounds.contains(currentScope.bounds),
              display.scale.isFinite, display.scale > 0 else { return .failure(.displayChanged) }
        guard frame.isCurrent(generation: generation, layoutRevision: layoutRevision,
                              sequence: sequence, now: now) else { return .failure(.staleFrame) }
        return reidentify(ref: ref, from: original, in: current,
                          originalScope: originalScope, currentScope: currentScope,
                          fullNames: fullNames, surface: surface)
    }
}

extension DesktopActionExecutor {
    package func localPlannerAXObservation(_ observation: DesktopObservation, target: DesktopTarget,
                                           windowShared: Bool) -> DesktopObservation? {
        localPlannerAXObservation(observation, target: target, windowShared: windowShared,
                                  resolving: VerifiedTarget.resolve, minimized: { $0.bool(kAXMinimizedAttribute) })
    }

    func localPlannerAXObservation(_ observation: DesktopObservation, target: DesktopTarget, windowShared: Bool,
                                   resolving: (WindowCaptureScope) -> WindowCaptureScope?,
                                   minimized: (AXUIElement) -> Bool?) -> DesktopObservation? {
        guard observation.bundleID == target.bundle, mediaRequirement == .axSufficient,
              currentCaptureBinding.isActionable, !hasSensitiveContent else { return nil }
        guard let scope = boundScope else {
            // Open can start without a window, and a verified minimize can leave none.
            // Never carry controls or screen text over from a minimized window.
            guard !windowShared else { return nil }
            if let window = target.window, minimized(window) != true { return nil }
            return DesktopObservation(bundleID: target.bundle, elements: [], scanStatus: AXScanStatus.unavailable.rawValue)
        }

        // AX gives us bounds but no window number. Resolve only a unique match
        // for this fresh observation, without taking a picture or reviving a held grant.
        guard target.window != nil, scope.pid == target.pid, scope.bundle == target.bundle,
              let display = scope.display, display.id > 0, let resolved = resolving(scope), resolved.windowID > 0,
              resolved.pid == scope.pid, resolved.bundle == scope.bundle, resolved.bounds == scope.bounds,
              resolved.display == display, scope.windowID == 0 || resolved.windowID == scope.windowID else { return nil }
        if scope != resolved { bindObservationScope(resolved) }
        return observation
    }
}
