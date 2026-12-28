import AppKit
import ApplicationServices

/// Tolerance thresholds for independent post-move window frame verification.
public struct FrameVerificationTolerance: Equatable, Sendable {
    public let positionPt: CGFloat
    public let sizePt: CGFloat

    public static let standard = FrameVerificationTolerance(positionPt: 2.0, sizePt: 2.0)

    public init(positionPt: CGFloat = 2.0, sizePt: CGFloat = 2.0) {
        self.positionPt = max(0, positionPt)
        self.sizePt = max(0, sizePt)
    }

    public static func forDisplay(scale: CGFloat) -> Self {
        let s = scale > 0 ? scale : 1.0
        let pt = max(2.0, (2.0 / s).rounded(.up))
        return Self(positionPt: pt, sizePt: pt)
    }
}

/// Ordered atomic steps to migrate a window safely across mixed-size / mixed-DPI displays.
public enum WindowFrameStep: Equatable, Sendable {
    case resize(CGSize)
    case move(CGPoint)
}

/// Independent outcome from reading back a window's actual post-move AX frame.
public enum FrameVerificationResult: Equatable, Sendable {
    case verified(actual: CGRect, displayID: UInt32, positionError: CGSize, sizeError: CGSize)
    case partial(actual: CGRect, displayID: UInt32, reason: String)
    case mismatch(actual: CGRect?, reason: String)

    public var isVerified: Bool {
        if case .verified = self { return true }
        return false
    }

    public var isPartial: Bool {
        if case .partial = self { return true }
        return false
    }
}

/// Set and read back the exact observed AX window, without driving the system mouse.
public enum WindowPlacement {
    public static func destination(position: String, window: CGRect, workArea: CGRect) -> CGRect? {
        guard !workArea.isEmpty, !workArea.isNull, !workArea.isInfinite else { return nil }
        let half = workArea.width / 2
        let height = workArea.height / 2
        let normalized = position.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        switch normalized {
        case "left", "left half":
            return CGRect(x: workArea.minX, y: workArea.minY, width: half, height: workArea.height)
        case "right", "right half":
            return CGRect(x: workArea.midX, y: workArea.minY, width: half, height: workArea.height)
        case "top half":
            return CGRect(x: workArea.minX, y: workArea.minY, width: workArea.width, height: height)
        case "bottom half":
            return CGRect(x: workArea.minX, y: workArea.midY, width: workArea.width, height: height)
        case "top left":
            return CGRect(x: workArea.minX, y: workArea.minY, width: half, height: height)
        case "top right":
            return CGRect(x: workArea.midX, y: workArea.minY, width: half, height: height)
        case "bottom left":
            return CGRect(x: workArea.minX, y: workArea.midY, width: half, height: height)
        case "bottom right":
            return CGRect(x: workArea.midX, y: workArea.midY, width: half, height: height)
        case "center":
            let width = min(window.width, workArea.width)
            let h = min(window.height, workArea.height)
            return CGRect(x: workArea.midX - width / 2, y: workArea.midY - h / 2, width: width, height: h)
        case "maximize":
            return workArea
        default:
            return nil
        }
    }

    public static func matches(_ a: CGRect, _ b: CGRect, tolerance: FrameVerificationTolerance = .standard) -> Bool {
        abs(a.minX - b.minX) <= tolerance.positionPt &&
        abs(a.minY - b.minY) <= tolerance.positionPt &&
        abs(a.width - b.width) <= tolerance.sizePt &&
        abs(a.height - b.height) <= tolerance.sizePt
    }

    /// Shrink before moving, grow on the destination display, then re-anchor origin.
    public static func resizeMovePlan(from old: CGRect, to target: CGRect) -> [WindowFrameStep] {
        let intermediate = CGSize(width: min(old.width, target.width), height: min(old.height, target.height))
        var steps: [WindowFrameStep] = []
        if intermediate != old.size {
            steps.append(.resize(intermediate))
        }
        steps.append(.move(target.origin))
        if intermediate != target.size {
            steps.append(.resize(target.size))
            steps.append(.move(target.origin))
        }
        return steps
    }

    /// Independently verifies a read-back AX frame against the requested destination, display containment,
    /// menu-bar/notch work-area bounds, tolerance thresholds, and optional app minimum window sizes.
    public static func verifyMove(
        requested: CGRect,
        actual: CGRect,
        original: CGRect,
        targetDisplay: WindowDisplay,
        displays: [WindowDisplay],
        minimumSize: CGSize? = nil,
        tolerance: FrameVerificationTolerance = .standard
    ) -> FrameVerificationResult {
        guard !actual.isEmpty, !actual.isNull, !actual.isInfinite,
              actual.minX.isFinite, actual.minY.isFinite, actual.width.isFinite, actual.height.isFinite,
              actual.width > 0, actual.height > 0 else {
            return .mismatch(actual: nil, reason: "Invalid or empty post-move AX frame.")
        }

        if targetDisplay.activeSpace?.isFullScreenSpace == true {
            return .mismatch(actual: actual, reason: "Destination display hosts a full-screen Space.")
        }

        guard case .resolved(let actualDisplay, _) = WindowDisplay.resolveDisplay(containing: actual, in: displays) else {
            return .mismatch(actual: actual, reason: "Post-move frame does not resolve to an unambiguous display.")
        }

        if actualDisplay != targetDisplay {
            if actualDisplay.id == targetDisplay.id {
                return .mismatch(actual: actual, reason: "The display setup changed during the move.")
            }
            if matches(actual, original, tolerance: tolerance) {
                return .mismatch(actual: actual, reason: "Window stayed at original frame instead of moving to target display.")
            }
            return .mismatch(actual: actual, reason: "Window landed on display \(actualDisplay.id) instead of target display \(targetDisplay.id).")
        }

        let work = targetDisplay.workArea
        if actual.minY < work.minY - tolerance.positionPt {
            return .mismatch(actual: actual, reason: "Window overlaps menu bar or notch above safe workArea.")
        }
        if actual.minX < work.minX - tolerance.positionPt ||
           actual.maxX > work.maxX + tolerance.positionPt ||
           actual.maxY > work.maxY + tolerance.positionPt {
            if !matches(actual, original, tolerance: tolerance) {
                return .partial(actual: actual, displayID: targetDisplay.id,
                                reason: "Window moved onto target display but extends past workArea edge.")
            }
            return .mismatch(actual: actual, reason: "Window frame lies outside destination workArea.")
        }

        let posErr = CGSize(width: abs(actual.minX - requested.minX), height: abs(actual.minY - requested.minY))
        let sizeErr = CGSize(width: abs(actual.width - requested.width), height: abs(actual.height - requested.height))
        if posErr.width <= tolerance.positionPt && posErr.height <= tolerance.positionPt &&
           sizeErr.width <= tolerance.sizePt && sizeErr.height <= tolerance.sizePt {
            return .verified(actual: actual, displayID: targetDisplay.id, positionError: posErr, sizeError: sizeErr)
        }

        if !matches(actual, original, tolerance: tolerance) {
            if let minimumSize,
               actual.width >= minimumSize.width - tolerance.sizePt,
               actual.height >= minimumSize.height - tolerance.sizePt {
                return .partial(actual: actual, displayID: targetDisplay.id,
                                reason: "App minimum size constraints clamped final dimensions.")
            }
            return .partial(actual: actual, displayID: targetDisplay.id,
                            reason: "Window moved partially on target display; exact frame tolerance missed.")
        }

        return .mismatch(actual: actual, reason: "Window constraints prevented placement; frame unchanged.")
    }

    @MainActor static func matchesTarget(_ action: DesktopAction, bundle: String) -> Bool {
        guard ["move_window", "minimize", "maximize"].contains(action.kind),
              let name = action.kind == "move_window" ? action.args.app : action.args.target else { return false }
        return DesktopAppLauncher.applications[name.lowercased()] == bundle
    }

    private static let displayFailure = DesktopResult.failure(
        "The display setup changed. Check your screens and the window before trying again."
    )

    // Recording the inverse can take another AX round trip. Check active
    // displays again before reporting either a complete or partial move.
    @MainActor static func recordedPlacement(_ result: DesktopResult, history: WindowHistory) -> DesktopResult {
        guard history.displaysUnchanged() else { return displayFailure }
        return result
    }

    @MainActor static func apply(
        _ action: DesktopAction, to window: AXUIElement, bundle: String, history: WindowHistory,
        authority: LiveExecutionAuthority, restoreAuthorized: @MainActor () -> Bool = { false }
    ) async -> DesktopResult {
        guard let sessionID = action.permit?.sessionID, !sessionID.isEmpty else {
            return .refused("Window placement requires an active session.")
        }
        return await apply(action, to: window, bundle: bundle, history: history, authority: authority,
                           sessionID: sessionID, restoreAuthorized: restoreAuthorized)
    }

    #if !SWIFT_PACKAGE
    // Only the standalone native smoke executable uses a local history scope.
    @MainActor static func applyToTemporaryDraft(
        _ action: DesktopAction, window: AXUIElement, history: WindowHistory,
        authority: LiveExecutionAuthority, draftID: UUID
    ) async -> DesktopResult {
        await apply(action, to: window, bundle: "com.apple.TextEdit", history: history,
                    authority: authority, sessionID: draftID.uuidString, restoreAuthorized: { true })
    }
    #endif

    @MainActor private static func apply(
        _ action: DesktopAction, to window: AXUIElement, bundle: String, history: WindowHistory,
        authority: LiveExecutionAuthority, sessionID: String, restoreAuthorized: @MainActor () -> Bool
    ) async -> DesktopResult {
        guard matchesTarget(action, bundle: bundle), !Task.isCancelled, authority.isActive, history.begin() else {
            return .refused("Invalid or busy window target")
        }
        defer { history.finish() }
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success, pid > 0,
              let application = NSRunningApplication(processIdentifier: pid),
              application.bundleIdentifier == bundle,
              attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
              attribute(window, kAXModalAttribute) as? Bool != true,
              attribute(window, "AXFullScreen") as? Bool != true,
              attribute(window, kAXMinimizedAttribute) as? Bool != true else {
            return .failure("A visible non-modal application window is required")
        }
        if action.kind == "minimize" {
            guard settable(window, kAXMinimizedAttribute), !Task.isCancelled,
                  window.set(kAXMinimizedAttribute, kCFBooleanTrue, authority: authority)
            else { return .failure("Cannot minimize window") }
            for _ in 0..<15 {
                if Task.isCancelled { break }
                if attribute(window, kAXMinimizedAttribute) as? Bool == true {
                    return .success("AX minimized state matched")
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return .failure("Minimize effect unverified")
        }
        guard let frame = AXTreeCrawler.frameAttribute(window), !frame.isEmpty else {
            return .failure("Missing AX window geometry")
        }
        let displays = history.initialDisplays
        guard history.displaysUnchanged() else { return displayFailure }
        let position = action.kind == "maximize" ? "maximize" : action.args.position ?? ""
        let undo = position == "undo"
        let launchedAt = application.launchDate
        func windowServerID(for bounds: CGRect, requiring id: UInt32?) -> UInt32? {
            VerifiedTarget.resolve(.init(pid: pid, bundle: bundle, windowID: id ?? 0, bounds: bounds))?.windowID
        }
        let windowID = windowServerID(for: frame, requiring: action.permit?.windowID)
        let destination: CGRect
        let targetDisplay: WindowDisplay
        if undo {
            guard let launchedAt, let windowID,
                  let change = history.pending(originID: action.args.value, sessionID: sessionID, window: window, pid: pid,
                                               bundle: bundle, frame: frame, launchedAt: launchedAt, windowID: windowID),
                  WindowDisplay.canRestore(change.original, displays: displays),
                  case .resolved(let restoreDisplay, _) = WindowDisplay.resolveDisplay(containing: change.original, in: displays) else {
                return .refused("Cannot undo this move. Check that the original window and displays are still available.")
            }
            destination = change.original
            targetDisplay = restoreDisplay
        } else {
            guard let resolved = WindowDisplay.resolveDestination(
                position, window: frame, displays: displays, pixelAligned: true
            ) else {
                return .failure("Unsupported, ambiguous or off-screen display placement")
            }
            destination = resolved.frame
            targetDisplay = resolved.display
        }
        guard history.displaysUnchanged() else { return displayFailure }
        if !undo && matches(frame, destination) { return .inspection("AX placement already matched") }
        let resizing = frame.size != destination.size
        guard settable(window, kAXPositionAttribute), !resizing || settable(window, kAXSizeAttribute),
              AXTreeCrawler.frameAttribute(window) == frame,
              !application.isTerminated, !Task.isCancelled, authority.isActive else {
            return .refused("Window changed or does not support the requested placement")
        }

        func recordInverse(_ actual: CGRect) -> Bool {
            guard let launchedAt, let windowID, !Task.isCancelled, authority.isActive,
                  windowServerID(for: actual, requiring: windowID) == windowID else { return false }
            return history.record(.init(originID: action.id, sessionID: sessionID, window: window, pid: pid, bundle: bundle,
                                        original: frame, applied: actual, launchedAt: launchedAt,
                                        windowID: windowID)) && !Task.isCancelled && authority.isActive
        }

        func unverified(_ message: String, actual: CGRect?) -> DesktopResult {
            guard history.displaysUnchanged() else { return displayFailure }
            if !undo, let actual, recordInverse(actual) {
                return recordedPlacement(.partialPlacement(message), history: history)
            }
            history.invalidate()
            return history.displayChanged ? displayFailure : .failure(message)
        }

        // Shrink before moving, grow on the destination display. A single large
        // resize on a smaller source monitor may be silently clamped by AppKit.
        guard setFrame(window, from: frame, to: destination, history: history, authority: authority,
                       allowed: { !undo || restoreAuthorized() }) else {
            let actual = !Task.isCancelled && authority.isActive ? AXTreeCrawler.frameAttribute(window) : nil
            return unverified("Window placement was interrupted or rejected.", actual: actual)
        }

        let tolerance = FrameVerificationTolerance.forDisplay(scale: targetDisplay.scale)
        for _ in 0..<16 {
            guard history.displaysUnchanged() else { return displayFailure }
            guard !Task.isCancelled, authority.isActive else {
                return unverified("Window placement was interrupted.", actual: nil)
            }
            if let actual = AXTreeCrawler.frameAttribute(window) {
                let verification = verifyMove(
                    requested: destination, actual: actual, original: frame, targetDisplay: targetDisplay,
                    displays: displays, tolerance: tolerance
                )
                if verification.isVerified, !undo || actual == destination {
                    guard history.displaysUnchanged(), !Task.isCancelled, authority.isActive else {
                        return unverified("Window placement could not be verified in the current scope.", actual: nil)
                    }
                    if undo {
                        guard let windowID, windowServerID(for: actual, requiring: windowID) == windowID,
                              !Task.isCancelled, authority.isActive else {
                            return unverified("Restored window identity could not be verified.", actual: nil)
                        }
                        guard history.displaysUnchanged() else { return displayFailure }
                        #if !SWIFT_PACKAGE
                        if action.permit == nil {
                            history.restored()
                            return .success("AX original window position and size restored")
                        }
                        #endif
                        return history.verifyRestore(action, sessionID: sessionID, actual: actual,
                                                     windowID: windowID, authority: authority)
                    }
                    if recordInverse(actual) {
                        return recordedPlacement(.success("AX position and size matched"), history: history)
                    }
                    guard history.displaysUnchanged() else { return displayFailure }
                    history.invalidate()
                    return .success("AX position and size matched; Undo unavailable")
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let actual = !Task.isCancelled && authority.isActive ? AXTreeCrawler.frameAttribute(window) : nil
        return unverified("Window constraints prevented exact placement. Check its frame.", actual: actual)
    }

    private static func attribute(_ window: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func settable(_ window: AXUIElement, _ name: String) -> Bool {
        var canSet = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(window, name as CFString, &canSet) == .success && canSet.boolValue
    }

    @MainActor static func applySteps(from old: CGRect, to target: CGRect, history: WindowHistory,
                                      write: (WindowFrameStep) -> Bool) -> Bool {
        for step in resizeMovePlan(from: old, to: target) {
            guard !Task.isCancelled, history.displaysUnchanged(), write(step) else { return false }
        }
        return history.displaysUnchanged()
    }

    @MainActor private static func setFrame(_ window: AXUIElement, from old: CGRect, to target: CGRect,
                                            history: WindowHistory, authority: LiveExecutionAuthority,
                                            allowed: () -> Bool) -> Bool {
        applySteps(from: old, to: target, history: history) { step in
            guard allowed() else { return false }
            switch step {
            case .resize(var size):
                guard let sizeValue = AXValueCreate(.cgSize, &size),
                      window.set(kAXSizeAttribute, sizeValue, authority: authority) else { return false }
            case .move(var origin):
                guard let point = AXValueCreate(.cgPoint, &origin),
                      window.set(kAXPositionAttribute, point, authority: authority) else { return false }
            }
            return true
        }
    }
}
