import ApplicationServices
import CoreGraphics
import Foundation

public enum CursorSpeedPreset: String, CaseIterable, Codable, Sendable {
    case quick = "Quick"
    case standard = "Standard"
    case calm = "Calm"

    public var pointsPerSecond: Double {
        switch self {
        case .quick: 4800
        case .standard: 1800
        case .calm: 600
        }
    }

    /// Pause before sending an input (click, typing, scroll, shortcut, or menu choice).
    /// Runs after approvals and never shortens checks, readback, pointer rest, or Stop.
    public var preActionPause: Duration {
        switch self {
        case .quick: .zero
        case .standard: .milliseconds(250)
        case .calm: .milliseconds(1000)
        }
    }

    /// Minimum per-step delay for smooth pointer/scroll trajectories.
    public var scrollStepDelayMs: UInt64 {
        switch self {
        case .quick: 10
        case .standard: 25
        case .calm: 60
        }
    }

    public var summary: String {
        switch self {
        case .quick: "Minimal pause before each action."
        case .standard: "A short pause so you can follow along."
        case .calm: "A full-second pause before each action so you can step in."
        }
    }

    /// Parses current and legacy `canopy.cursorSpeed` values.
    public static func parse(_ raw: String?) -> CursorSpeedPreset? {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "quick", "fast", "brisk", "instant": .quick
        case "standard", "normal": .standard
        case "calm", "slow", "gentle": .calm
        default: nil
        }
    }

    /// Sleeps for `preActionPause` when non-zero. Returns `false` if cancelled.
    @MainActor
    public func pauseBeforeAction(
        using sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async -> Bool {
        guard preActionPause > .zero else { return !Task.isCancelled }
        guard !Task.isCancelled else { return false }
        do {
            try await sleep(preActionPause)
            return !Task.isCancelled
        } catch {
            return false
        }
    }
}

public struct KeyStrokeSpec: Sendable, Equatable {
    public let keyCode: CGKeyCode
    public let flags: CGEventFlags

    public init(keyCode: CGKeyCode, flags: CGEventFlags = []) {
        self.keyCode = keyCode
        self.flags = flags
    }
}

/// Translates portable Canopy key chords (`cmd+k`, `shift+tab`, `return`, `esc`) into macOS virtual keycodes.
public enum MacKeyMapper {
    public static let keyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
        "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
        "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
        "backspace": 51, "delete": 51, "esc": 53, "escape": 53,
        "f5": 96, "f6": 97, "f7": 98, "f3": 99, "f8": 100, "f9": 101, "f11": 103,
        "f10": 109, "f12": 111, "home": 115, "pageup": 116, "forwarddelete": 117,
        "f4": 118, "end": 119, "f2": 120, "pagedown": 121, "f1": 122,
        "left": 123, "right": 124, "down": 125, "up": 126,
    ]

    /// Modifier virtual keycodes on macOS (left-side modifier keys).
    public static let modifierKeyCodes: [String: CGKeyCode] = [
        "cmd": 55,
        "shift": 56,
        "alt": 58,
        "ctrl": 59,
    ]

    /// Canonicalizes and parses a list of modifier names (`cmd`, `shift`, `alt`/`opt`, `ctrl`)
    /// into combined `CGEventFlags` and ordered canonical names. Rejects unknown or duplicate modifiers.
    public static func parseModifiers(_ modifiers: [String]) -> (flags: CGEventFlags, canonical: [String])? {
        var flags: CGEventFlags = []
        var seen: Set<String> = []
        for raw in modifiers {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty else { return nil }
            let canonical: String
            switch trimmed {
            case "cmd", "command", "meta", "super":
                canonical = "cmd"
                flags.insert(.maskCommand)
            case "shift":
                canonical = "shift"
                flags.insert(.maskShift)
            case "alt", "opt", "option":
                canonical = "alt"
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                canonical = "ctrl"
                flags.insert(.maskControl)
            default:
                return nil
            }
            guard seen.insert(canonical).inserted else { return nil }
        }
        let ordered = ["ctrl", "alt", "shift", "cmd"].filter(seen.contains)
        return (flags, ordered)
    }

    public static func parseModifierString(_ raw: String?) -> (flags: CGEventFlags, canonical: [String])? {
        guard let raw else { return ([], []) }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return ([], []) }
        let parts = trimmed.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        return parseModifiers(parts)
    }

    public static func parseChord(_ chord: String) -> KeyStrokeSpec? {
        let parts = chord
            .lowercased()
            .split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty }),
              let last = parts.last, let code = keyCodes[last] else { return nil }
        var flags: CGEventFlags = []
        var seenMods: Set<String> = []
        for mod in parts.dropLast() {
            let canonical: String
            switch mod {
            case "cmd", "command", "meta", "super":
                canonical = "cmd"
                flags.insert(.maskCommand)
            case "shift":
                canonical = "shift"
                flags.insert(.maskShift)
            case "alt", "opt", "option":
                canonical = "alt"
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                canonical = "ctrl"
                flags.insert(.maskControl)
            default:
                return nil
            }
            guard seenMods.insert(canonical).inserted else { return nil }
        }
        return KeyStrokeSpec(keyCode: code, flags: flags)
    }

    public static func isConfirmableDestructiveChord(_ chord: String) -> Bool {
        let normalized = chord.lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = normalized.last else { return false }
        let mods = Set(normalized.dropLast().map { mod -> String in
            switch mod {
            case "cmd", "command", "meta", "super": return "cmd"
            case "alt", "opt", "option": return "alt"
            case "ctrl", "control": return "ctrl"
            default: return mod
            }
        })
        if mods == ["cmd"] && ["q", "w", "backspace", "delete"].contains(last) { return true }
        if mods == ["cmd", "shift"] && ["q", "w", "backspace", "delete"].contains(last) { return true }
        if mods == ["cmd", "alt"] && ["esc", "escape"].contains(last) { return true }
        if mods == ["alt"] && last == "f4" { return true }
        if mods == ["ctrl", "alt"] && ["delete", "backspace", "forwarddelete"].contains(last) { return true }
        return false
    }
}

/// Tracks any held keys/mouse buttons so Esc×2 or human takeover ALWAYS releases them cleanly.
public struct HeldInputTracker: Sendable {
    public private(set) var heldKeyCodes: Set<CGKeyCode> = []
    public private(set) var heldMouseButtons: Set<String> = []

    public init() {}

    public mutating func keyDown(_ code: CGKeyCode) {
        heldKeyCodes.insert(code)
    }

    /// False when it was already released, for example by Stop.
    @discardableResult
    public mutating func keyUp(_ code: CGKeyCode) -> Bool {
        heldKeyCodes.remove(code) != nil
    }

    public mutating func mouseDown(_ button: String) {
        heldMouseButtons.insert(button)
    }

    /// False when it was already released, for example by Stop.
    @discardableResult
    public mutating func mouseUp(_ button: String) -> Bool {
        heldMouseButtons.remove(button) != nil
    }

    /// Returns all currently held inputs and clears the tracker for safe emergency release.
    public mutating func drainAll() -> (keys: [CGKeyCode], buttons: [String]) {
        let out = (Array(heldKeyCodes).sorted(), Array(heldMouseButtons).sorted())
        heldKeyCodes.removeAll()
        heldMouseButtons.removeAll()
        return out
    }
}

// MARK: - Strict Target Identity & Bounded Input Primitives

/// Strict window/document/profile identity bound to every native input request.
/// Process-only (`pid` or `bundleID` without `windowID > 0` or required document) is rejected.
public struct InputTargetIdentity: Codable, Sendable, Equatable {
    public let bundleID: String
    public let pid: pid_t
    public let windowID: UInt32
    public let windowBounds: CGRect
    public let documentPath: String?
    public let requireDocumentIdentity: Bool
    public let browserProfileID: String?
    public let displayID: UInt32?
    public let captureGeneration: UInt64

    public init(
        bundleID: String,
        pid: pid_t,
        windowID: UInt32,
        windowBounds: CGRect,
        documentPath: String? = nil,
        requireDocumentIdentity: Bool = false,
        browserProfileID: String? = nil,
        displayID: UInt32? = nil,
        captureGeneration: UInt64 = 0
    ) {
        self.bundleID = bundleID
        self.pid = pid
        self.windowID = windowID
        self.windowBounds = windowBounds
        self.documentPath = documentPath.map(Self.normalizeDocumentPath)
        self.requireDocumentIdentity = requireDocumentIdentity
        self.browserProfileID = browserProfileID
        self.displayID = displayID
        self.captureGeneration = captureGeneration
    }

    public static func normalizeDocumentPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let url = URL(string: trimmed), url.isFileURL {
            return url.resolvingSymlinksInPath().path
        }
        return URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().path
    }

    public var hasStrictIdentity: Bool {
        guard !bundleID.isEmpty, bundleID != "*", pid > 0, windowID > 0,
              !windowBounds.isEmpty, !windowBounds.isNull, !windowBounds.isInfinite,
              windowBounds.minX.isFinite, windowBounds.minY.isFinite,
              windowBounds.width > 0, windowBounds.height > 0,
              CapturePrivacyFilter().allowsWindow(bundleID: bundleID) else {
            return false
        }
        if requireDocumentIdentity {
            guard let documentPath, !documentPath.isEmpty else { return false }
        }
        return true
    }

    public func validateMatch(against current: InputTargetIdentity, tolerance: CGFloat = 2.0) -> NativeInputError? {
        guard hasStrictIdentity, current.hasStrictIdentity else {
            return .processOnlyFallbackForbidden("Strict window and document identity is required; process-only fallback is forbidden.")
        }
        guard bundleID == current.bundleID else {
            return .targetMismatch("Bundle mismatch: expected \(bundleID), got \(current.bundleID)")
        }
        guard pid == current.pid else {
            return .targetMismatch("Process mismatch: expected pid \(pid), got \(current.pid)")
        }
        guard windowID == current.windowID else {
            return .windowIdentityMismatch("Window ID changed from \(windowID) to \(current.windowID)")
        }
        if requireDocumentIdentity || documentPath != nil || current.documentPath != nil {
            guard let expectedDoc = documentPath, !expectedDoc.isEmpty,
                  let actualDoc = current.documentPath, expectedDoc == actualDoc else {
                return .documentIdentityMismatch("Document changed or missing from target window.")
            }
        }
        if let expectedProfile = browserProfileID {
            guard current.browserProfileID == expectedProfile else {
                return .profileMismatch("Browser profile changed from \(expectedProfile) to \(current.browserProfileID ?? "none")")
            }
        }
        if let expectedDisplay = displayID, let actualDisplay = current.displayID, expectedDisplay != actualDisplay {
            return .displayMismatch("Display ID changed from \(expectedDisplay) to \(actualDisplay)")
        }
        if captureGeneration > 0 && current.captureGeneration != captureGeneration {
            return .staleCaptureGeneration("Capture generation \(current.captureGeneration) != expected \(captureGeneration)")
        }
        let frameTolerance = FrameVerificationTolerance(positionPt: tolerance, sizePt: tolerance)
        guard WindowPlacement.matches(windowBounds, current.windowBounds, tolerance: frameTolerance) else {
            return .windowBoundsChanged("Window moved or resized from bound frame.")
        }
        return nil
    }
}

public enum NativeInputError: Error, LocalizedError, Sendable, Equatable {
    case invalidBounds(String)
    case processOnlyFallbackForbidden(String)
    case targetMismatch(String)
    case windowIdentityMismatch(String)
    case documentIdentityMismatch(String)
    case profileMismatch(String)
    case displayMismatch(String)
    case staleCaptureGeneration(String)
    case windowBoundsChanged(String)
    case requiresDriveMode(String)
    case authorityRevoked
    case modalOrSecureBlocked(String)
    case ambiguousControl(String)
    case unsafeOperation(String)
    case unsupportedControl(String)
    case readbackMismatch(String)
    case busy

    public var errorDescription: String? {
        switch self {
        case .invalidBounds(let s), .processOnlyFallbackForbidden(let s), .targetMismatch(let s),
             .windowIdentityMismatch(let s), .documentIdentityMismatch(let s), .profileMismatch(let s),
             .displayMismatch(let s), .staleCaptureGeneration(let s), .windowBoundsChanged(let s),
             .requiresDriveMode(let s), .modalOrSecureBlocked(let s), .ambiguousControl(let s),
             .unsafeOperation(let s), .unsupportedControl(let s), .readbackMismatch(let s):
            s
        case .authorityRevoked:
            "Execution authority was revoked or interrupted."
        case .busy:
            "Another native operation is already in flight."
        }
    }
}

public struct NativeInputOutcome: Sendable, Equatable {
    public let ok: Bool
    public let verified: Bool
    public let dispatchCertainty: DispatchCertainty
    public let error: NativeInputError?
    public let evidence: String
    public let stepsExecuted: Int
    public let releasedHeldInputs: Int

    public init(
        ok: Bool,
        verified: Bool,
        dispatchCertainty: DispatchCertainty,
        error: NativeInputError? = nil,
        evidence: String = "",
        stepsExecuted: Int = 0,
        releasedHeldInputs: Int = 0
    ) {
        self.ok = ok
        self.verified = verified
        self.dispatchCertainty = dispatchCertainty
        self.error = error
        self.evidence = evidence
        self.stepsExecuted = stepsExecuted
        self.releasedHeldInputs = releasedHeldInputs
    }

    /// Every step was sent and only the readback failed. The gesture did not stop partway.
    var finishedUnread: Bool {
        if case .readbackMismatch = error { true } else { false }
    }

    public static func refused(_ error: NativeInputError) -> Self {
        Self(ok: false, verified: false, dispatchCertainty: .notSent, error: error, evidence: "")
    }

    public static func verifiedSuccess(_ evidence: String, steps: Int = 1) -> Self {
        Self(ok: true, verified: true, dispatchCertainty: .observedEffect, error: nil, evidence: evidence, stepsExecuted: steps)
    }

    /// Events were posted. Nothing was read back, so the effect is not claimed.
    static func dispatched(_ evidence: String, steps: Int = 1) -> Self {
        Self(ok: true, verified: false, dispatchCertainty: .dispatched, error: nil, evidence: evidence, stepsExecuted: steps)
    }

    public static func interrupted(
        _ error: NativeInputError,
        stepsExecuted: Int,
        releasedInputs: Int
    ) -> Self {
        Self(
            ok: false,
            verified: false,
            dispatchCertainty: stepsExecuted > 0 ? .possiblySent : .notSent,
            error: error,
            evidence: "",
            stepsExecuted: stepsExecuted,
            releasedHeldInputs: releasedInputs
        )
    }
}

// MARK: - Bounded Request Models

public struct SmoothScrollRequest: Sendable, Equatable {
    public static let maxDeltaPt: Double = 4000
    public static let maxSteps: Int = 120
    public static let minDurationMs: Int = 16
    public static let maxDurationMs: Int = 2000

    public let target: InputTargetIdentity
    public let dx: Double
    public let dy: Double
    public let steps: Int
    public let durationMs: Int
    public let anchorPoint: CGPoint?
    public let speed: CursorSpeedPreset
    public let modifiers: [String]

    public init(
        target: InputTargetIdentity,
        dx: Double = 0,
        dy: Double,
        steps: Int = 12,
        durationMs: Int = 240,
        anchorPoint: CGPoint? = nil,
        speed: CursorSpeedPreset = .standard,
        modifiers: [String] = []
    ) {
        self.target = target
        self.dx = dx
        self.dy = dy
        self.steps = steps
        self.durationMs = durationMs
        self.anchorPoint = anchorPoint
        self.speed = speed
        self.modifiers = modifiers
    }

    public func validate() -> Result<Void, NativeInputError> {
        guard target.hasStrictIdentity else {
            return .failure(.processOnlyFallbackForbidden("Smooth scroll requires strict window/document identity."))
        }
        guard MacKeyMapper.parseModifiers(modifiers) != nil else {
            return .failure(.unsupportedControl("Unsupported or duplicate scroll modifier keys."))
        }
        guard dx.isFinite, dy.isFinite, (dx != 0 || dy != 0),
              abs(dx) <= Self.maxDeltaPt, abs(dy) <= Self.maxDeltaPt else {
            return .failure(.invalidBounds("Scroll delta must be finite, non-zero, and within ±\(Int(Self.maxDeltaPt))pt."))
        }
        guard (1...Self.maxSteps).contains(steps) else {
            return .failure(.invalidBounds("Scroll steps must be in 1...\(Self.maxSteps)."))
        }
        guard (Self.minDurationMs...Self.maxDurationMs).contains(durationMs) else {
            return .failure(.invalidBounds("Scroll duration must be in \(Self.minDurationMs)...\(Self.maxDurationMs) ms."))
        }
        if let anchorPoint {
            guard anchorPoint.x.isFinite, anchorPoint.y.isFinite,
                  target.windowBounds.contains(anchorPoint) else {
                return .failure(.invalidBounds("Scroll anchor point lies outside bound target window."))
            }
        }
        return .success(())
    }

    /// Computes eased per-step deltas whose exact sum equals `(dx, dy)`.
    public static func stepDeltas(
        dx: Double,
        dy: Double,
        steps: Int,
        roundToIntegers: Bool = true
    ) -> [(dx: Double, dy: Double)] {
        guard steps > 0 else { return [] }
        var out: [(Double, Double)] = []
        var prevX = 0.0
        var prevY = 0.0
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            // Cubic ease-in-out
            let eased = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
            let rawX = dx * eased
            let rawY = dy * eased
            let nextX = i == steps ? dx : (roundToIntegers ? rawX.rounded() : rawX)
            let nextY = i == steps ? dy : (roundToIntegers ? rawY.rounded() : rawY)
            out.append((nextX - prevX, nextY - prevY))
            prevX = nextX
            prevY = nextY
        }
        return out
    }
}

/// Independent post-drag readback result for cross-window, cross-app, and canvas drags.
public enum DragDropReadback: Sendable, Equatable {
    case verified(String)
    case unchanged
    case mismatch(String)
}

/// Bounded target-bound mouse click supporting left/right/middle buttons, single/double/triple clicks,
/// and keyboard modifier combinations (`cmd+click`, `shift+click`, `alt+click`, `ctrl+click`).
public struct MouseClickRequest: Sendable, Equatable {
    public static let allowedButtons: Set<String> = ["left", "right", "middle"]
    public static let maxClickCount: Int = 3

    public let target: InputTargetIdentity
    public let point: CGPoint
    public let button: String
    public let clickCount: Int
    public let modifiers: [String]
    public let speed: CursorSpeedPreset
    public let requireVerification: Bool

    public init(
        target: InputTargetIdentity,
        point: CGPoint,
        button: String = "left",
        clickCount: Int = 1,
        modifiers: [String] = [],
        speed: CursorSpeedPreset = .standard,
        requireVerification: Bool = false
    ) {
        self.target = target
        self.point = point
        self.button = button.lowercased()
        self.clickCount = clickCount
        self.modifiers = modifiers
        self.speed = speed
        self.requireVerification = requireVerification
    }

    public func validate() -> Result<(flags: CGEventFlags, canonicalModifiers: [String]), NativeInputError> {
        guard target.hasStrictIdentity else {
            return .failure(.processOnlyFallbackForbidden("Mouse click requires strict window/document identity."))
        }
        guard !ActionRisk.protected(target.bundleID) else {
            return .failure(.unsafeOperation("Canopy does not operate protected app '\(target.bundleID)'."))
        }
        guard Self.allowedButtons.contains(button) else {
            return .failure(.unsupportedControl("Unsupported mouse button '\(button)'."))
        }
        guard (1...Self.maxClickCount).contains(clickCount) else {
            return .failure(.invalidBounds("Click count must be in 1...\(Self.maxClickCount)."))
        }
        guard point.x.isFinite, point.y.isFinite, target.windowBounds.contains(point) else {
            return .failure(.invalidBounds("Click point lies outside bound target window."))
        }
        guard let parsed = MacKeyMapper.parseModifiers(modifiers) else {
            return .failure(.unsupportedControl("Unsupported or duplicate click modifier keys."))
        }
        return .success((flags: parsed.flags, canonicalModifiers: parsed.canonical))
    }
}

public struct DragAndDropRequest: Sendable, Equatable {
    public static let maxDistancePt: Double = 6000
    public static let maxSteps: Int = 180
    public static let maxHoldMs: Int = 500

    public let sourceTarget: InputTargetIdentity
    public let destinationTarget: InputTargetIdentity
    public let startPoint: CGPoint
    public let endPoint: CGPoint
    public let button: String
    public let modifiers: [String]
    public let speed: CursorSpeedPreset
    public let holdBeforeDragMs: Int
    public let holdBeforeDropMs: Int
    public let maxSteps: Int
    public let allowCrossApplication: Bool
    public let requireVerification: Bool

    public var isCrossWindow: Bool {
        sourceTarget.windowID != destinationTarget.windowID || sourceTarget.pid != destinationTarget.pid
    }

    public var isCrossApplication: Bool {
        sourceTarget.bundleID.caseInsensitiveCompare(destinationTarget.bundleID) != .orderedSame ||
            sourceTarget.pid != destinationTarget.pid
    }

    public var isCrossDisplay: Bool {
        if let srcDisplay = sourceTarget.displayID, let dstDisplay = destinationTarget.displayID {
            return srcDisplay != dstDisplay
        }
        return false
    }

    public init(
        sourceTarget: InputTargetIdentity,
        destinationTarget: InputTargetIdentity? = nil,
        startPoint: CGPoint,
        endPoint: CGPoint,
        button: String = "left",
        modifiers: [String] = [],
        speed: CursorSpeedPreset = .standard,
        holdBeforeDragMs: Int = 40,
        holdBeforeDropMs: Int = 40,
        maxSteps: Int = 60,
        allowCrossApplication: Bool = false,
        requireVerification: Bool = false
    ) {
        self.sourceTarget = sourceTarget
        self.destinationTarget = destinationTarget ?? sourceTarget
        self.startPoint = startPoint
        self.endPoint = endPoint
        self.button = button
        self.modifiers = modifiers
        self.speed = speed
        self.holdBeforeDragMs = holdBeforeDragMs
        self.holdBeforeDropMs = holdBeforeDropMs
        self.maxSteps = maxSteps
        self.allowCrossApplication = allowCrossApplication
        self.requireVerification = requireVerification
    }

    public func validate() -> Result<Void, NativeInputError> {
        guard sourceTarget.hasStrictIdentity, destinationTarget.hasStrictIdentity else {
            return .failure(.processOnlyFallbackForbidden("Drag-and-drop requires strict source and destination window identities."))
        }
        guard !ActionRisk.protected(sourceTarget.bundleID), !ActionRisk.protected(destinationTarget.bundleID) else {
            return .failure(.unsafeOperation("Drag-and-drop involving a protected application is forbidden."))
        }
        if isCrossApplication && !allowCrossApplication {
            return .failure(.unsafeOperation("Cross-application drag-and-drop requires explicit cross-application authorization."))
        }
        guard button == "left" else {
            return .failure(.unsafeOperation("Only left-button drag-and-drop is permitted."))
        }
        guard MacKeyMapper.parseModifiers(modifiers) != nil else {
            return .failure(.unsupportedControl("Unsupported or duplicate drag modifier keys."))
        }
        guard startPoint.x.isFinite, startPoint.y.isFinite,
              endPoint.x.isFinite, endPoint.y.isFinite else {
            return .failure(.invalidBounds("Drag endpoints must be finite coordinates."))
        }
        guard sourceTarget.windowBounds.contains(startPoint) else {
            return .failure(.invalidBounds("Drag start point lies outside source window bounds."))
        }
        guard destinationTarget.windowBounds.contains(endPoint) else {
            return .failure(.invalidBounds("Drag end point lies outside destination window bounds."))
        }
        let dist = hypot(Double(endPoint.x - startPoint.x), Double(endPoint.y - startPoint.y))
        guard dist >= 2.0, dist <= Self.maxDistancePt else {
            return .failure(.invalidBounds("Drag distance \(Int(dist))pt is outside bounded 2...\(Int(Self.maxDistancePt))pt range."))
        }
        guard (0...Self.maxHoldMs).contains(holdBeforeDragMs), (0...Self.maxHoldMs).contains(holdBeforeDropMs) else {
            return .failure(.invalidBounds("Drag hold duration must be in 0...\(Self.maxHoldMs) ms."))
        }
        guard (2...Self.maxSteps).contains(maxSteps) else {
            return .failure(.invalidBounds("Drag step limit must be in 2...\(Self.maxSteps)."))
        }
        return .success(())
    }

    public func trajectoryPoints() -> [CGPoint] {
        let dx = Double(endPoint.x - startPoint.x)
        let dy = Double(endPoint.y - startPoint.y)
        let dist = hypot(dx, dy)
        guard dist > 2.0 else { return [endPoint] }
        let duration = max(0.04, min(0.65, dist / speed.pointsPerSecond))
        let count = min(maxSteps, max(2, Int((duration * 60.0).rounded())))
        return (1...count).map { i in
            let t = Double(i) / Double(count)
            let eased = 1.0 - pow(1.0 - t, 3.0)
            return i == count ? endPoint : CGPoint(x: startPoint.x + dx * eased, y: startPoint.y + dy * eased)
        }
    }
}

public struct KeyChordRequest: Sendable, Equatable {
    public static let maxRepeatCount: Int = 20

    public let target: InputTargetIdentity
    public let chord: String
    public let repeatCount: Int
    public let allowConfirmableCombo: Bool

    public init(
        target: InputTargetIdentity,
        chord: String,
        repeatCount: Int = 1,
        allowConfirmableCombo: Bool = false
    ) {
        self.target = target
        self.chord = chord
        self.repeatCount = repeatCount
        self.allowConfirmableCombo = allowConfirmableCombo
    }

    public func validate() -> Result<KeyStrokeSpec, NativeInputError> {
        guard target.hasStrictIdentity else {
            return .failure(.processOnlyFallbackForbidden("Key-chord dispatch requires strict window/document identity."))
        }
        guard (1...Self.maxRepeatCount).contains(repeatCount) else {
            return .failure(.invalidBounds("Repeat count must be in 1...\(Self.maxRepeatCount)."))
        }
        let trimmed = chord.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              let spec = MacKeyMapper.parseChord(trimmed) else {
            return .failure(.unsupportedControl("Invalid or unsupported key chord '\(chord)'."))
        }
        if !allowConfirmableCombo && MacKeyMapper.isConfirmableDestructiveChord(trimmed) {
            return .failure(.unsafeOperation("Destructive shortcut '\(trimmed)' blocked without explicit confirmation."))
        }
        return .success(spec)
    }

    public var selectionShortcutString: String {
        let base = chord.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return repeatCount > 1 ? "\(base) x\(repeatCount)" : base
    }
}

public struct MenuPathRequest: Sendable, Equatable {
    public static let minDepth = 2
    public static let maxDepth = 5
    public static let destructiveLeafTitles: Set<String> = [
        "quit", "delete", "erase", "empty trash", "shut down", "restart", "log out", "close all"
    ]

    public let target: InputTargetIdentity
    public let path: [String]
    public let requireEnabled: Bool
    public let allowDestructiveLeaf: Bool
    public let expectedReadbackTitle: String?

    public init(
        target: InputTargetIdentity,
        path: [String],
        requireEnabled: Bool = true,
        allowDestructiveLeaf: Bool = false,
        expectedReadbackTitle: String? = nil
    ) {
        self.target = target
        self.path = path
        self.requireEnabled = requireEnabled
        self.allowDestructiveLeaf = allowDestructiveLeaf
        self.expectedReadbackTitle = expectedReadbackTitle
    }

    public func validate() -> Result<[String], NativeInputError> {
        guard target.hasStrictIdentity else {
            return .failure(.processOnlyFallbackForbidden("Menu-path traversal requires strict window/document identity."))
        }
        guard (Self.minDepth...Self.maxDepth).contains(path.count) else {
            return .failure(.invalidBounds("Menu path depth must be in \(Self.minDepth)...\(Self.maxDepth)."))
        }
        let cleaned = path.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for segment in cleaned {
            guard !segment.isEmpty, segment.count <= 96, segment != "*",
                  segment.rangeOfCharacter(from: .controlCharacters) == nil else {
                return .failure(.invalidBounds("Invalid menu path segment '\(segment)'."))
            }
        }
        if !allowDestructiveLeaf, let leaf = cleaned.last?.lowercased() {
            if Self.destructiveLeafTitles.contains(where: { leaf == $0 || leaf.hasPrefix($0 + " ") }) {
                return .failure(.unsafeOperation("Destructive menu item '\(cleaned.last ?? "")' requires explicit confirmation."))
            }
        }
        return .success(cleaned)
    }
}

// MARK: - Event Transport Abstraction (Live CGEvent vs Offline Recording)

public enum NativeEventRecord: Sendable, Equatable {
    case mouseMoved(point: CGPoint, tag: Int64)
    case mouseDown(button: String, point: CGPoint, clickState: Int64, tag: Int64)
    case mouseDragged(button: String, point: CGPoint, tag: Int64)
    case mouseUp(button: String, point: CGPoint, clickState: Int64, tag: Int64)
    case scrollWheel(dx: Int32, dy: Int32, point: CGPoint?, tag: Int64)
    case mouseDownModified(button: String, point: CGPoint, clickState: Int64, flagsRaw: UInt64, tag: Int64)
    case mouseDraggedModified(button: String, point: CGPoint, flagsRaw: UInt64, tag: Int64)
    case mouseUpModified(button: String, point: CGPoint, clickState: Int64, flagsRaw: UInt64, tag: Int64)
    case scrollWheelModified(dx: Int32, dy: Int32, point: CGPoint?, flagsRaw: UInt64, tag: Int64)
    case keyDown(keyCode: CGKeyCode, flagsRaw: UInt64, tag: Int64)
    case keyUp(keyCode: CGKeyCode, flagsRaw: UInt64, tag: Int64)
    case unicodeScalar(utf16: UInt16, keyDown: Bool, tag: Int64)

    public var flagsRaw: UInt64 {
        switch self {
        case .mouseDownModified(_, _, _, let f, _),
             .mouseDraggedModified(_, _, let f, _),
             .mouseUpModified(_, _, _, let f, _),
             .scrollWheelModified(_, _, _, let f, _),
             .keyDown(_, let f, _),
             .keyUp(_, let f, _):
            f
        default:
            0
        }
    }

    public var magicTag: Int64 {
        switch self {
        case .mouseMoved(_, let tag),
             .mouseDown(_, _, _, let tag),
             .mouseDragged(_, _, let tag),
             .mouseUp(_, _, _, let tag),
             .scrollWheel(_, _, _, let tag),
             .mouseDownModified(_, _, _, _, let tag),
             .mouseDraggedModified(_, _, _, let tag),
             .mouseUpModified(_, _, _, _, let tag),
             .scrollWheelModified(_, _, _, _, let tag),
             .keyDown(_, _, let tag),
             .keyUp(_, _, let tag),
             .unicodeScalar(_, _, let tag):
            tag
        }
    }
}

@MainActor
public protocol NativeEventTransport: AnyObject {
    func currentCursorLocation() -> CGPoint?
    func post(_ record: NativeEventRecord)
}

@MainActor
public final class LiveCGEventTransport: NativeEventTransport {
    public init() {}

    public func currentCursorLocation() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    private static func mouseTypes(for button: String) -> (down: CGEventType, dragged: CGEventType, up: CGEventType, cgButton: CGMouseButton) {
        switch button {
        case "right":
            return (.rightMouseDown, .rightMouseDragged, .rightMouseUp, .right)
        case "middle":
            return (.otherMouseDown, .otherMouseDragged, .otherMouseUp, .center)
        default:
            return (.leftMouseDown, .leftMouseDragged, .leftMouseUp, .left)
        }
    }

    public func post(_ record: NativeEventRecord) {
        switch record {
        case .mouseMoved(let pt, let tag):
            if let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                ev.setIntegerValueField(.eventSourceUserData, value: tag)
                ev.post(tap: .cghidEventTap)
            }
        case .mouseDown(let button, let pt, let clickState, let tag):
            postMouseDown(button: button, pt: pt, clickState: clickState, flagsRaw: 0, tag: tag)
        case .mouseDownModified(let button, let pt, let clickState, let flagsRaw, let tag):
            postMouseDown(button: button, pt: pt, clickState: clickState, flagsRaw: flagsRaw, tag: tag)
        case .mouseDragged(let button, let pt, let tag):
            postMouseDragged(button: button, pt: pt, flagsRaw: 0, tag: tag)
        case .mouseDraggedModified(let button, let pt, let flagsRaw, let tag):
            postMouseDragged(button: button, pt: pt, flagsRaw: flagsRaw, tag: tag)
        case .mouseUp(let button, let pt, let clickState, let tag):
            postMouseUp(button: button, pt: pt, clickState: clickState, flagsRaw: 0, tag: tag)
        case .mouseUpModified(let button, let pt, let clickState, let flagsRaw, let tag):
            postMouseUp(button: button, pt: pt, clickState: clickState, flagsRaw: flagsRaw, tag: tag)
        case .scrollWheel(let dx, let dy, let pt, let tag):
            postScroll(dx: dx, dy: dy, pt: pt, flagsRaw: 0, tag: tag)
        case .scrollWheelModified(let dx, let dy, let pt, let flagsRaw, let tag):
            postScroll(dx: dx, dy: dy, pt: pt, flagsRaw: flagsRaw, tag: tag)
        case .keyDown(let code, let flagsRaw, let tag):
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
                ev.flags = CGEventFlags(rawValue: flagsRaw)
                ev.setIntegerValueField(.eventSourceUserData, value: tag)
                ev.post(tap: .cghidEventTap)
            }
        case .keyUp(let code, let flagsRaw, let tag):
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
                ev.flags = CGEventFlags(rawValue: flagsRaw)
                ev.setIntegerValueField(.eventSourceUserData, value: tag)
                ev.post(tap: .cghidEventTap)
            }
        case .unicodeScalar(var unit, let keyDown, let tag):
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: keyDown) {
                ev.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
                ev.setIntegerValueField(.eventSourceUserData, value: tag)
                ev.post(tap: .cghidEventTap)
            }
        }
    }

    private func postMouseDown(button: String, pt: CGPoint, clickState: Int64, flagsRaw: UInt64, tag: Int64) {
        let spec = Self.mouseTypes(for: button)
        if let ev = CGEvent(mouseEventSource: nil, mouseType: spec.down, mouseCursorPosition: pt, mouseButton: spec.cgButton) {
            if flagsRaw != 0 { ev.flags = CGEventFlags(rawValue: flagsRaw) }
            ev.setIntegerValueField(.mouseEventClickState, value: clickState)
            ev.setIntegerValueField(.eventSourceUserData, value: tag)
            ev.post(tap: .cghidEventTap)
        }
    }

    private func postMouseDragged(button: String, pt: CGPoint, flagsRaw: UInt64, tag: Int64) {
        let spec = Self.mouseTypes(for: button)
        if let ev = CGEvent(mouseEventSource: nil, mouseType: spec.dragged, mouseCursorPosition: pt, mouseButton: spec.cgButton) {
            if flagsRaw != 0 { ev.flags = CGEventFlags(rawValue: flagsRaw) }
            ev.setIntegerValueField(.eventSourceUserData, value: tag)
            ev.post(tap: .cghidEventTap)
        }
    }

    private func postMouseUp(button: String, pt: CGPoint, clickState: Int64, flagsRaw: UInt64, tag: Int64) {
        let spec = Self.mouseTypes(for: button)
        if let ev = CGEvent(mouseEventSource: nil, mouseType: spec.up, mouseCursorPosition: pt, mouseButton: spec.cgButton) {
            if flagsRaw != 0 { ev.flags = CGEventFlags(rawValue: flagsRaw) }
            ev.setIntegerValueField(.mouseEventClickState, value: clickState)
            ev.setIntegerValueField(.eventSourceUserData, value: tag)
            ev.post(tap: .cghidEventTap)
        }
    }

    private func postScroll(dx: Int32, dy: Int32, pt: CGPoint?, flagsRaw: UInt64, tag: Int64) {
        if let pt,
           let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
            move.setIntegerValueField(.eventSourceUserData, value: tag)
            move.post(tap: .cghidEventTap)
        }
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
            if flagsRaw != 0 { ev.flags = CGEventFlags(rawValue: flagsRaw) }
            ev.setIntegerValueField(.eventSourceUserData, value: tag)
            ev.post(tap: .cghidEventTap)
        }
    }
}

@MainActor
public final class RecordingEventTransport: NativeEventTransport {
    public var cursorLocation: CGPoint
    public private(set) var events: [NativeEventRecord] = []
    public var onPost: ((NativeEventRecord, Int) -> Void)?

    public init(initialCursor: CGPoint = .zero) {
        self.cursorLocation = initialCursor
    }

    public func currentCursorLocation() -> CGPoint? { cursorLocation }

    public func post(_ record: NativeEventRecord) {
        events.append(record)
        switch record {
        case .mouseMoved(let pt, _),
             .mouseDown(_, let pt, _, _),
             .mouseDragged(_, let pt, _),
             .mouseUp(_, let pt, _, _),
             .mouseDownModified(_, let pt, _, _, _),
             .mouseDraggedModified(_, let pt, _, _),
             .mouseUpModified(_, let pt, _, _, _):
            cursorLocation = pt
        case .scrollWheel(_, _, let pt, _),
             .scrollWheelModified(_, _, let pt, _, _):
            if let pt { cursorLocation = pt }
        default:
            break
        }
        onPost?(record, events.count)
    }

    public func clear() {
        events.removeAll()
    }
}
