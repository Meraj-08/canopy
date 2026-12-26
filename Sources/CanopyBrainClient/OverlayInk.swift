import CoreGraphics
import Foundation

/// Bounded ink for the click-through overlay. Points are fractions of the
/// anchor element, so the same drawing fits at any size or display scale.
public struct OverlayInk: Sendable, Equatable {
    public enum Content: Sendable, Equatable {
        case handwriting(String)
        case stroke([CGPoint])
    }

    static let kinds: Set<String> = ["text", "pen", "stroke", "marker"]
    static let maxPoints = 256
    static let maxCharacters = 200

    public let revision: UUID
    public let ref: Int
    public let id: String
    public let kind: String
    public let color: String
    public let content: Content

    init?(revision: UUID, ref: Int, kind: String, data: [String: Any]) {
        guard Self.kinds.contains(kind), let id = data["id"] as? String, (1...64).contains(id.utf8.count) else { return nil }
        if kind == "text" {
            guard let text = data["text"] as? String, text.count <= Self.maxCharacters,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            content = .handwriting(text)
        } else {
            guard let values = data["points"] as? [Double], values.count % 2 == 0,
                  (2...Self.maxPoints).contains(values.count / 2),
                  values.allSatisfy({ (0...1000).contains($0) }) else { return nil }
            let points = stride(from: 0, to: values.count, by: 2).map {
                CGPoint(x: values[$0] / 1000, y: values[$0 + 1] / 1000)
            }
            guard points.contains(where: { $0 != points[0] }) else { return nil }
            content = .stroke(points)
        }
        self.revision = revision
        self.ref = ref
        self.id = id
        self.kind = kind
        color = data["color"] as? String ?? "red"
    }

    /// Display-local polylines. Handwriting uses `textArea`, strokes use `anchor`.
    public func strokes(anchor: CGRect, textArea: CGRect) -> [[CGPoint]]? {
        switch content {
        case .handwriting(let text):
            return try? CanvasStrokePlanner.handwriting(text, in: textArea)
        case .stroke(let points):
            return try? CanvasStrokePlanner.freehand(points: points.map {
                CGPoint(x: anchor.minX + $0.x * anchor.width, y: anchor.minY + $0.y * anchor.height)
            }, in: anchor.insetBy(dx: -0.5, dy: -0.5))
        }
    }
}
