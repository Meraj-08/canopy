import CoreGraphics
import Foundation

public enum AnnotationKind: String, Codable, Sendable {
    case box, circle, ellipse, line, arrow, stroke, step, label, card, pen, marker, answer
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
        createdAt: Double = Date().timeIntervalSince1970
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
    }
}

public enum AnnotationRejectReason: Error, Sendable, Equatable {
    case paused
    case secureFieldBlocked
    case keptLimitReached
}

/// Manages on-screen visual guidance annotations (boxes, circles, curved arrows, step badges, answer cards).
/// Enforces Canopy client caps (max 24 total, max 8 kept, 6s auto-fade, and strict secure-field exclusion).
public struct AnnotationStore: Sendable {
    public let maxTotal: Int
    public let maxKept: Int
    public let defaultFadeSeconds: Double
    public var isPaused: Bool = false
    public private(set) var items: [ScreenAnnotation] = []

    public init(maxTotal: Int = 24, maxKept: Int = 8, defaultFadeSeconds: Double = 6.0) {
        self.maxTotal = maxTotal
        self.maxKept = maxKept
        self.defaultFadeSeconds = defaultFadeSeconds
    }

    @discardableResult
    public mutating func add(
        _ annotation: ScreenAnnotation,
        secureFieldFrames: [CGRect] = []
    ) -> Result<Void, AnnotationRejectReason> {
        guard !isPaused else { return .failure(.paused) }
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

    public mutating func erase(id: String) {
        items.removeAll { $0.id == id }
    }

    public mutating func clearAll() {
        items.removeAll()
    }

    public mutating func pruneExpired(now: Double) {
        items.removeAll { item in
            !item.keep && (now - item.createdAt) >= defaultFadeSeconds
        }
    }
}
