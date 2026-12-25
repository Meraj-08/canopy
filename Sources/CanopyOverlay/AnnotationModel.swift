import CoreGraphics
import Foundation

public enum AnnotationKind: String, Codable, Sendable {
    case box, circle, ellipse, line, arrow, stroke, step, label, card, pen, marker, answer, spotlight
    case callout
    case fieldOutline = "field_outline"
}

/// Canonical Pip guidance & runtime states, each paired with an accessible written caption.
public enum PipState: String, CaseIterable, Codable, Sendable {
    case listening
    case thinking
    case pointing
    case working
    case waiting
    case stopped
    case finished

    public var shortLabel: String {
        switch self {
        case .listening: "Listening"
        case .thinking: "Thinking"
        case .pointing: "Pointing"
        case .working: "Working"
        case .waiting: "Waiting"
        case .stopped: "Stopped"
        case .finished: "Finished"
        }
    }

    public var defaultCaption: String {
        switch self {
        case .listening: "Listening for your voice"
        case .thinking: "Planning the next step"
        case .pointing: "Pointing to the target control"
        case .working: "Working on the current step"
        case .waiting: "Waiting for your confirmation"
        case .stopped: "Stopped and cleared overlay"
        case .finished: "Finished guiding"
        }
    }

    public var symbolName: String {
        switch self {
        case .listening: "waveform"
        case .thinking: "sparkles"
        case .pointing: "hand.point.up.left.fill"
        case .working: "gearshape.2.fill"
        case .waiting: "hourglass"
        case .stopped: "stop.circle.fill"
        case .finished: "checkmark.circle.fill"
        }
    }

    public var isTerminalOrCleared: Bool {
        self == .stopped || self == .finished
    }

    public init(
        companionState: CompanionState,
        hasActivePointerOrGuidance: Bool = false,
        isCompleted: Bool = false
    ) {
        switch companionState {
        case .listening: self = .listening
        case .thinking: self = .thinking
        case .guiding: self = .pointing
        case .acting, .speaking: self = .working
        case .confirming: self = .waiting
        case .stopped: self = .stopped
        case .idle:
            if isCompleted {
                self = .finished
            } else if hasActivePointerOrGuidance {
                self = .pointing
            } else {
                self = .waiting
            }
        }
    }
}

/// Written and accessibility-ready caption paired with a `PipState`.
public struct PipAccessibleCaption: Sendable, Codable, Equatable {
    public let state: PipState
    public let headline: String
    public let caption: String
    public let accessibilityLabel: String
    public let displayID: UInt32?
    public let targetRevision: UUID?

    public init(
        state: PipState,
        detail: String? = nil,
        displayID: UInt32? = nil,
        targetRevision: UUID? = nil
    ) {
        self.state = state
        self.headline = state.shortLabel
        let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.caption = trimmed.isEmpty ? state.defaultCaption : trimmed
        self.accessibilityLabel = "\(state.shortLabel): \(self.caption)"
        self.displayID = displayID
        self.targetRevision = targetRevision
    }

    public static func allStateCaptions() -> [PipState: PipAccessibleCaption] {
        Dictionary(uniqueKeysWithValues: PipState.allCases.map { ($0, PipAccessibleCaption(state: $0)) })
    }
}

/// Reason why active overlay guidance was cleared or hidden.
public enum GuidanceClearReason: String, Codable, Sendable, Equatable {
    case targetInvalidated = "target_invalidated"
    case userStopped = "user_stopped"
    case humanTakeover = "human_takeover"
    case displayChanged = "display_changed"
    case expired = "expired"
    case revisionMismatch = "revision_mismatch"
    case secureFieldBlocked = "secure_field_blocked"
}

public struct ScreenAnnotation: Identifiable, Sendable, Equatable {
    public let id: String
    public let kind: AnnotationKind
    public let rect: CGRect
    public let endPoint: CGPoint?
    public let label: String?
    public let stepNumber: Int?
    public let colorName: String
    public let keep: Bool
    public let elementRef: Int?
    public let createdAt: Double
    public let targetRevision: UUID?
    public let displayID: UInt32?
    public let displayScale: CGFloat?
    /// Pen-down polylines in display-local points. The overlay writes them in order.
    public let strokes: [[CGPoint]]

    public init(
        id: String = UUID().uuidString,
        kind: AnnotationKind,
        rect: CGRect,
        endPoint: CGPoint? = nil,
        label: String? = nil,
        stepNumber: Int? = nil,
        colorName: String = "cyan",
        keep: Bool = false,
        elementRef: Int? = nil,
        createdAt: Double = Date().timeIntervalSince1970,
        targetRevision: UUID? = nil,
        displayID: UInt32? = nil,
        displayScale: CGFloat? = nil,
        strokes: [[CGPoint]] = []
    ) {
        self.id = id
        self.kind = kind
        self.rect = rect
        self.endPoint = endPoint
        self.label = label
        self.stepNumber = stepNumber
        self.colorName = colorName
        self.keep = keep
        self.elementRef = elementRef
        self.createdAt = createdAt
        self.targetRevision = targetRevision
        self.displayID = displayID
        self.displayScale = displayScale
        self.strokes = strokes
    }

    public var isReadOnlyGuideOverlay: Bool {
        true
    }

    public static func callout(
        id: String = UUID().uuidString,
        rect: CGRect,
        text: String,
        stepNumber: Int? = nil,
        colorName: String = "cyan",
        keep: Bool = false,
        elementRef: Int? = nil,
        createdAt: Double = Date().timeIntervalSince1970,
        targetRevision: UUID? = nil,
        displayID: UInt32? = nil,
        displayScale: CGFloat? = nil
    ) -> ScreenAnnotation {
        ScreenAnnotation(
            id: id,
            kind: .callout,
            rect: rect,
            label: text,
            stepNumber: stepNumber,
            colorName: colorName,
            keep: keep,
            elementRef: elementRef,
            createdAt: createdAt,
            targetRevision: targetRevision,
            displayID: displayID,
            displayScale: displayScale
        )
    }

    public static func fieldOutline(
        id: String = UUID().uuidString,
        rect: CGRect,
        label: String? = nil,
        stepNumber: Int? = nil,
        colorName: String = "cyan",
        keep: Bool = false,
        elementRef: Int? = nil,
        createdAt: Double = Date().timeIntervalSince1970,
        targetRevision: UUID? = nil,
        displayID: UInt32? = nil,
        displayScale: CGFloat? = nil
    ) -> ScreenAnnotation {
        ScreenAnnotation(
            id: id,
            kind: .fieldOutline,
            rect: rect,
            label: label,
            stepNumber: stepNumber,
            colorName: colorName,
            keep: keep,
            elementRef: elementRef,
            createdAt: createdAt,
            targetRevision: targetRevision,
            displayID: displayID,
            displayScale: displayScale
        )
    }

    public var accessibilityLabel: String {
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch kind {
        case .callout:
            if let stepNumber, !trimmed.isEmpty {
                return "Step \(stepNumber) note: \(trimmed)"
            }
            return trimmed.isEmpty ? "Guide note" : "Guide note: \(trimmed)"
        case .fieldOutline:
            if let stepNumber, !trimmed.isEmpty {
                return "Step \(stepNumber) field: \(trimmed)"
            }
            return trimmed.isEmpty ? "Highlighted form field" : "Field: \(trimmed)"
        case .stroke:
            return trimmed.isEmpty ? "Guide stroke" : "Guide stroke: \(trimmed)"
        case .pen where !strokes.isEmpty && !trimmed.isEmpty:
            return "Handwritten note: \(trimmed)"
        default:
            return trimmed.isEmpty ? "Guide \(kind.rawValue)" : "\(kind.rawValue): \(trimmed)"
        }
    }
}

/// Revision-bound Guide spotlight highlight in display-local coordinates.
public struct GuidanceSpotlight: Identifiable, Sendable, Equatable {
    public let id: String
    public let rect: CGRect
    public let label: String?
    public let stepNumber: Int?
    public let colorName: String
    public let targetRevision: UUID
    public let displayID: UInt32
    public let displayScale: CGFloat
    public let elementRef: Int?
    public let keep: Bool
    public let createdAt: Double

    public init(
        id: String = UUID().uuidString,
        rect: CGRect,
        label: String? = nil,
        stepNumber: Int? = nil,
        colorName: String = "cyan",
        targetRevision: UUID,
        displayID: UInt32,
        displayScale: CGFloat = 1.0,
        elementRef: Int? = nil,
        keep: Bool = false,
        createdAt: Double = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.rect = rect
        self.label = label
        self.stepNumber = stepNumber
        self.colorName = colorName
        self.targetRevision = targetRevision
        self.displayID = displayID
        self.displayScale = displayScale > 0 ? displayScale : 1.0
        self.elementRef = elementRef
        self.keep = keep
        self.createdAt = createdAt
    }

    public var center: CGPoint {
        CGPoint(x: rect.midX, y: rect.midY)
    }
}

/// Numbered step badge anchored cleanly to a target element within safe display bounds.
public struct GuidanceStepBadge: Identifiable, Sendable, Equatable {
    public let id: String
    public let stepNumber: Int
    public let anchorRect: CGRect
    public let badgeOrigin: CGPoint
    public let label: String
    public let isActive: Bool
    public let isCompleted: Bool
    public let colorName: String
    public let targetRevision: UUID
    public let displayID: UInt32
    public let displayScale: CGFloat

    public init(
        id: String = UUID().uuidString,
        stepNumber: Int,
        anchorRect: CGRect,
        badgeOrigin: CGPoint? = nil,
        displaySize: CGSize? = nil,
        topInset: CGFloat = 0,
        label: String,
        isActive: Bool = true,
        isCompleted: Bool = false,
        colorName: String = "cyan",
        targetRevision: UUID,
        displayID: UInt32,
        displayScale: CGFloat = 1.0
    ) {
        self.id = id
        self.stepNumber = max(1, stepNumber)
        self.anchorRect = anchorRect
        self.badgeOrigin = badgeOrigin ?? Self.resolvedOrigin(
            for: anchorRect,
            in: displaySize,
            topInset: topInset
        )
        self.label = label
        self.isActive = isActive
        self.isCompleted = isCompleted
        self.colorName = colorName
        self.targetRevision = targetRevision
        self.displayID = displayID
        self.displayScale = displayScale > 0 ? displayScale : 1.0
    }

    public static func resolvedOrigin(
        for anchorRect: CGRect,
        in displaySize: CGSize? = nil,
        topInset: CGFloat = 0
    ) -> CGPoint {
        let rawX = anchorRect.minX - 6
        let rawY = anchorRect.minY - 14
        guard let displaySize, displaySize.width > 24, displaySize.height > 24 else {
            return CGPoint(x: max(12, rawX), y: max(topInset + 12, rawY))
        }
        let minX: CGFloat = 12
        let maxX = max(minX, displaySize.width - 140)
        let minY = max(12, topInset + 12)
        let maxY = max(minY, displaySize.height - 28)
        return CGPoint(
            x: min(max(rawX, minX), maxX),
            y: min(max(rawY, minY), maxY)
        )
    }

    public var accessibilityLabel: String {
        let status = isCompleted ? "Completed step" : (isActive ? "Active step" : "Step")
        return "\(status) \(stepNumber): \(label)"
    }
}

/// Visually distinct click-through pointer that guides the user's eye without driving human input.
public struct ClickThroughPointer: Identifiable, Sendable, Equatable {
    public enum Style: String, Codable, Sendable, Equatable {
        case beacon
        case chevron
        case ring
    }

    public let id: String
    public let targetPoint: CGPoint
    public let targetRect: CGRect?
    public let caption: String?
    public let stepNumber: Int?
    public let style: Style
    public let colorName: String
    public let targetRevision: UUID
    public let displayID: UInt32
    public let displayScale: CGFloat
    public let updatedAt: Double

    public init(
        id: String = "guide-pointer",
        targetPoint: CGPoint,
        targetRect: CGRect? = nil,
        caption: String? = nil,
        stepNumber: Int? = nil,
        style: Style = .beacon,
        colorName: String = "cyan",
        targetRevision: UUID,
        displayID: UInt32,
        displayScale: CGFloat = 1.0,
        updatedAt: Double = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.targetPoint = targetPoint
        self.targetRect = targetRect
        self.caption = caption
        self.stepNumber = stepNumber
        self.style = style
        self.colorName = colorName
        self.targetRevision = targetRevision
        self.displayID = displayID
        self.displayScale = displayScale > 0 ? displayScale : 1.0
        self.updatedAt = updatedAt
    }

    public var accessibilityDescription: String {
        let trimmed = caption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let stepNumber, !trimmed.isEmpty {
            return "Step \(stepNumber) pointer: \(trimmed)"
        }
        if !trimmed.isEmpty {
            return "Guidance pointer: \(trimmed)"
        }
        return "Guidance pointer at (\(Int(targetPoint.x.rounded())), \(Int(targetPoint.y.rounded())))"
    }
}

public enum AnnotationRejectReason: Error, Sendable, Equatable {
    case paused
    case secureFieldBlocked
    case keptLimitReached
    case staleRevision
    case invalidGeometry
}

/// Manages on-screen visual guidance annotations, spotlights, step badges, and click-through pointer.
/// Enforces Canopy client caps (max 24 total, max 8 kept, 6s auto-fade, revision binding, and strict secure-field exclusion).
public struct AnnotationStore: Sendable {
    public let maxTotal: Int
    public let maxKept: Int
    public let defaultFadeSeconds: Double
    public var isPaused: Bool = false
    public private(set) var activeRevision: UUID?
    public private(set) var items: [ScreenAnnotation] = []
    public private(set) var spotlights: [GuidanceSpotlight] = []
    public private(set) var stepBadges: [GuidanceStepBadge] = []
    public private(set) var pointer: ClickThroughPointer?
    public private(set) var lastClearReason: GuidanceClearReason?

    public init(maxTotal: Int = 24, maxKept: Int = 8, defaultFadeSeconds: Double = 6.0) {
        self.maxTotal = maxTotal
        self.maxKept = maxKept
        self.defaultFadeSeconds = defaultFadeSeconds
    }

    public mutating func beginSession(revision: UUID) {
        if activeRevision != revision {
            items.removeAll()
            spotlights.removeAll()
            stepBadges.removeAll()
            pointer = nil
        }
        activeRevision = revision
        isPaused = false
        lastClearReason = nil
    }

    @discardableResult
    public mutating func add(
        _ annotation: ScreenAnnotation,
        secureFieldFrames: [CGRect] = []
    ) -> Result<Void, AnnotationRejectReason> {
        guard !isPaused else { return .failure(.paused) }
        guard Self.isValidRect(annotation.rect) else { return .failure(.invalidGeometry) }
        if let rev = annotation.targetRevision, let active = activeRevision, rev != active {
            return .failure(.staleRevision)
        }
        for secureRect in secureFieldFrames where secureRect.intersects(annotation.rect) {
            return .failure(.secureFieldBlocked)
        }
        // Replace existing annotation with the same @id
        if let idx = items.firstIndex(where: { $0.id == annotation.id }) {
            items[idx] = annotation
            return .success(())
        }
        if annotation.keep {
            let keptCount = items.filter(\.keep).count
            if keptCount >= maxKept {
                return .failure(.keptLimitReached)
            }
        }
        if items.count >= maxTotal {
            if let oldestEphemeral = items.firstIndex(where: { !$0.keep }) {
                items.remove(at: oldestEphemeral)
            } else {
                items.removeFirst()
            }
        }
        items.append(annotation)
        return .success(())
    }

    @discardableResult
    public mutating func addSpotlight(
        _ spotlight: GuidanceSpotlight,
        secureFieldFrames: [CGRect] = []
    ) -> Result<Void, AnnotationRejectReason> {
        guard !isPaused else { return .failure(.paused) }
        guard Self.isValidRect(spotlight.rect) else { return .failure(.invalidGeometry) }
        if let active = activeRevision, spotlight.targetRevision != active {
            return .failure(.staleRevision)
        }
        if activeRevision == nil {
            activeRevision = spotlight.targetRevision
        }
        for secureRect in secureFieldFrames where secureRect.intersects(spotlight.rect) {
            return .failure(.secureFieldBlocked)
        }
        if let idx = spotlights.firstIndex(where: { $0.id == spotlight.id }) {
            spotlights[idx] = spotlight
            return .success(())
        }
        if spotlight.keep && spotlights.filter(\.keep).count >= maxKept {
            return .failure(.keptLimitReached)
        }
        if spotlights.count >= maxTotal {
            if let oldestEphemeral = spotlights.firstIndex(where: { !$0.keep }) {
                spotlights.remove(at: oldestEphemeral)
            } else {
                spotlights.removeFirst()
            }
        }
        spotlights.append(spotlight)
        return .success(())
    }

    @discardableResult
    public mutating func addStepBadge(
        _ badge: GuidanceStepBadge,
        secureFieldFrames: [CGRect] = []
    ) -> Result<Void, AnnotationRejectReason> {
        guard !isPaused else { return .failure(.paused) }
        guard Self.isValidRect(badge.anchorRect) else { return .failure(.invalidGeometry) }
        if let active = activeRevision, badge.targetRevision != active {
            return .failure(.staleRevision)
        }
        if activeRevision == nil {
            activeRevision = badge.targetRevision
        }
        for secureRect in secureFieldFrames where secureRect.intersects(badge.anchorRect) {
            return .failure(.secureFieldBlocked)
        }
        if let idx = stepBadges.firstIndex(where: { $0.id == badge.id }) {
            stepBadges[idx] = badge
            return .success(())
        }
        if stepBadges.count >= maxTotal {
            stepBadges.removeFirst()
        }
        stepBadges.append(badge)
        return .success(())
    }

    @discardableResult
    public mutating func setPointer(
        _ newPointer: ClickThroughPointer,
        secureFieldFrames: [CGRect] = []
    ) -> Result<Void, AnnotationRejectReason> {
        guard !isPaused else { return .failure(.paused) }
        guard newPointer.targetPoint.x.isFinite, newPointer.targetPoint.y.isFinite else {
            return .failure(.invalidGeometry)
        }
        if let rect = newPointer.targetRect, !Self.isValidRect(rect) {
            return .failure(.invalidGeometry)
        }
        if let active = activeRevision, newPointer.targetRevision != active {
            return .failure(.staleRevision)
        }
        if activeRevision == nil {
            activeRevision = newPointer.targetRevision
        }
        for secureRect in secureFieldFrames {
            if secureRect.contains(newPointer.targetPoint) {
                return .failure(.secureFieldBlocked)
            }
            if let rect = newPointer.targetRect, secureRect.intersects(rect) {
                return .failure(.secureFieldBlocked)
            }
        }
        pointer = newPointer
        return .success(())
    }

    public mutating func erase(id: String) {
        items.removeAll { $0.id == id }
        spotlights.removeAll { $0.id == id }
        stepBadges.removeAll { $0.id == id }
        if pointer?.id == id {
            pointer = nil
        }
    }

    public mutating func clearAll() {
        clearAll(reason: .targetInvalidated)
    }

    public mutating func clearAll(reason: GuidanceClearReason) {
        items.removeAll()
        spotlights.removeAll()
        stepBadges.removeAll()
        pointer = nil
        activeRevision = nil
        lastClearReason = reason
    }

    public mutating func stopOrTakeover(reason: GuidanceClearReason = .userStopped) {
        isPaused = true
        clearAll(reason: reason)
    }

    @discardableResult
    public mutating func invalidate(revision: UUID? = nil, reason: GuidanceClearReason = .targetInvalidated) -> Bool {
        if let revision, let activeRevision, revision != activeRevision {
            return false
        }
        clearAll(reason: reason)
        return true
    }

    public mutating func pruneExpired(now: Double) {
        let fade = defaultFadeSeconds
        items.removeAll { item in
            !item.keep && (now - item.createdAt) >= fade
        }
        spotlights.removeAll { spotlight in
            !spotlight.keep && (now - spotlight.createdAt) >= fade
        }
        if let current = pointer, (now - current.updatedAt) >= fade {
            pointer = nil
        }
    }

    public var isEmpty: Bool {
        items.isEmpty && spotlights.isEmpty && stepBadges.isEmpty && pointer == nil
    }

    private static func isValidRect(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite &&
        rect.origin.x.isFinite && rect.origin.y.isFinite &&
        rect.size.width.isFinite && rect.size.height.isFinite &&
        rect.size.width >= 0 && rect.size.height >= 0
    }
}
