import CoreGraphics
import Foundation

/// A bounded change to the undrawn remainder of the active drawing.
/// Ink that is already on the canvas is never redrawn or moved.
package enum StrokeEdit: Equatable, Sendable {
    package enum Direction: String, Sendable { case left, right, up, down }
    package enum Amount: Sendable { case small, normal, large }

    case shift(Direction, Amount)
    case scale(grow: Bool, Amount)
    /// Lift the pen now and draw nothing more.
    case stopHere
    /// Finish the current stroke, then draw nothing more.
    case skipRest
}

/// Strict phrase matcher for spoken or typed drawing changes. It only accepts edits whose
/// object is the drawing itself, so "move the window left" never reaches the pen.
package enum StrokeRevisionParser {
    package static func parse(_ raw: String) -> StrokeEdit? {
        guard raw.utf8.count <= 200 else { return nil }
        var text = raw.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .!?,।\n\t"))
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let prefix = #/^(?:(?:hey|ok|okay)\s+)?(?:canopy|pip)\b\s*[,:]?\s*/#
        if let match = text.prefixMatch(of: prefix) { text.removeSubrange(match.range) }
        let lead = #/^(?:actually|instead|now|please|and|oh)\b\s*[,:]?\s*/#
        while let match = text.prefixMatch(of: lead), !match.output.isEmpty { text.removeSubrange(match.range) }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
        guard !text.isEmpty else { return nil }

        if ["stop there", "stop here", "that's enough", "thats enough", "that is enough",
            "leave it there", "leave it there then", "pen up"].contains(text) {
            return .stopHere
        }
        if ["skip the rest", "leave the rest", "don't draw the rest", "dont draw the rest",
            "finish this stroke and stop", "finish this line and stop", "just finish this stroke"].contains(text) {
            return .skipRest
        }

        let object = #"(?:it|that|this|the rest|the drawing|the text|the writing|the line|the shape)"#
        let amount = #"(?:a (?:little|bit|touch)(?: more)?|slightly|a lot|much|way|more|further|a little further)"#
        let direction = #"(left|right|up|down|higher|lower)"#
        let shift = try! Regex(
            #"^(?:(?:move|shift|put|nudge|draw|write)\s+\#(object)\s+)?(?:(\#(amount))\s+)?(?:(?:to|towards)\s+the\s+)?\#(direction)(?:\s+(\#(amount)))?$"#)
        if let match = text.wholeMatch(of: shift) {
            guard let word = match.output[2].substring.map(String.init) else { return nil }
            let lead = match.output[1].substring.map(String.init)
            let tail = match.output[3].substring.map(String.init)
            // A bare direction ("left") is too ambiguous to steer the pen.
            if match.output[0].substring?.split(separator: " ").count == 1 { return nil }
            let dir: StrokeEdit.Direction = switch word {
            case "left": .left
            case "right": .right
            case "up", "higher": .up
            default: .down
            }
            return .shift(dir, amountFor(lead ?? tail))
        }

        let size = try! Regex(
            #"^(?:(?:make|draw|write)\s+\#(object)\s+)?(?:(\#(amount))\s+)?(bigger|larger|smaller|tinier)(?:\s+(\#(amount)))?$"#)
        if let match = text.wholeMatch(of: size), let word = match.output[2].substring {
            let lead = match.output[1].substring.map(String.init)
            let tail = match.output[3].substring.map(String.init)
            return .scale(grow: word == "bigger" || word == "larger", amountFor(lead ?? tail))
        }
        return nil
    }

    private static func amountFor(_ phrase: String?) -> StrokeEdit.Amount {
        guard let phrase else { return .normal }
        if phrase.hasPrefix("a little") || phrase.hasPrefix("a bit") || phrase.hasPrefix("a touch")
            || phrase == "slightly" { return .small }
        if ["a lot", "much", "way"].contains(phrase) { return .large }
        return .normal
    }
}

package enum StrokeRevisionRejection: Equatable {
    case finished, outOfBounds, nothingLeft, limitReached
}

package enum StrokeRevisionResult: Equatable {
    case applied
    case rejected(StrokeRevisionRejection)
}

enum StrokeStep: Equatable {
    case penDown(CGPoint)
    case drag(CGPoint)
    case penUp(CGPoint)
    case done
}

extension CanvasOperation {
    /// Preserve the approved freehand vertex sequence and the handwriting planner's pacing.
    var drawingStrokes: [[CGPoint]]? {
        switch self {
        case .drawStrokes(let paths, _, _): paths.map(CanvasStrokePlanner.streamingWaypoints)
        case .dragDraw(let points, _, _): [points]
        default: nil
        }
    }
}

/// A plan belongs to one execution authority and one approved command. The driver peeks
/// before validation and advances only at dispatch, never during an awaited cursor move.
@MainActor
package final class ActiveStrokePlan {
    static let maxRevisions = 8
    static let scaleRange: ClosedRange<CGFloat> = 0.5...1.6

    private let base: [[CGPoint]]
    private let safeRect: CGRect
    private var transform = CGAffineTransform.identity
    private var segmentTransform = CGAffineTransform.identity
    private let longestStroke: CGFloat
    private var stroke = 0
    private var index = 0
    private var penDown = false
    private var stopNow = false
    private var stopAfterStroke = false
    private var sequence: UInt32 = 0
    private var onsetRevision: Int?

    package let commandID: String?
    package private(set) var revision = 0
    package private(set) var isFinished = false

    init(strokes: [[CGPoint]], safeRect: CGRect, commandID: String?) {
        self.base = strokes
        self.longestStroke = strokes.map { path in
            zip(path, path.dropFirst()).reduce(CGFloat.zero) {
                $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y)
            }
        }.max() ?? 0
        self.safeRect = safeRect
        self.commandID = commandID
    }

    func finish() {
        isFinished = true
        onsetRevision = nil
    }

    /// VAD starts monotonically numbered utterances. A final cannot establish its own
    /// onset. A new utterance supersedes an incomplete one without retaining any text.
    package func beginSpeech(_ id: UInt32) {
        guard !isFinished, id > sequence else { return }
        sequence = id
        onsetRevision = revision
    }

    package func consumeSpeech(_ id: UInt32) -> Bool {
        guard !isFinished, id == sequence, let onsetRevision else { return false }
        self.onsetRevision = nil
        return onsetRevision == revision
    }

    var next: StrokeStep {
        guard !isFinished, stroke < base.count else { return .done }
        if !penDown {
            return stopNow ? .done : .penDown(base[stroke][index].applying(transform))
        }
        if stopNow || transform != segmentTransform || index + 1 == base[stroke].count {
            return .penUp(base[stroke][index].applying(segmentTransform))
        }
        return .drag(base[stroke][index + 1].applying(segmentTransform))
    }

    func advance(_ step: StrokeStep) {
        switch step {
        case .penDown:
            segmentTransform = transform
            penDown = true
        case .drag:
            index += 1
        case .penUp:
            penDown = false
            // A split restarts at the transformed endpoint. No ink connects the two
            // positions, and the next drag always consumes a new source segment.
            if index + 1 == base[stroke].count {
                stroke += 1
                index = 0
                if stopAfterStroke { stopNow = true }
            }
        case .done: finish()
        }
    }

    package func apply(_ edit: StrokeEdit) -> StrokeRevisionResult {
        guard !isFinished else { return .rejected(.finished) }
        guard !stopNow, stroke < base.count else { return .rejected(.nothingLeft) }
        switch edit {
        case .stopHere:
            stopNow = true
        case .skipRest:
            if stopAfterStroke { return .rejected(.nothingLeft) }
            stopAfterStroke = true
            if !penDown { stopNow = true }
        case .shift, .scale:
            guard revision < Self.maxRevisions else { return .rejected(.limitReached) }
            let remaining = remainingBase()
            guard !remaining.isEmpty else { return .rejected(.nothingLeft) }
            let box = boundingBox(remaining.map { $0.applying(transform) })
            let candidate: CGAffineTransform
            switch edit {
            case .shift(let direction, let amount):
                let step = max(4, max(box.width, box.height) * fraction(amount))
                let (dx, dy): (CGFloat, CGFloat) = switch direction {
                case .left: (-step, 0)
                case .right: (step, 0)
                case .up: (0, -step)
                case .down: (0, step)
                }
                candidate = transform.concatenating(CGAffineTransform(translationX: dx, y: dy))
            case .scale(let grow, let amount):
                let factor = grow ? 1 + fraction(amount) * 2 : 1 / (1 + fraction(amount) * 2)
                let scale = transform.a * factor
                guard Self.scaleRange.contains(scale),
                      longestStroke * scale <= DragAndDropRequest.maxDistancePt else {
                    return .rejected(.outOfBounds)
                }
                candidate = transform.concatenating(
                    CGAffineTransform(translationX: -box.midX, y: -box.midY)
                        .concatenating(CGAffineTransform(scaleX: factor, y: factor))
                        .concatenating(CGAffineTransform(translationX: box.midX, y: box.midY)))
            default: return .rejected(.nothingLeft)
            }
            guard remaining.allSatisfy({ safeRect.contains($0.applying(candidate)) }) else {
                return .rejected(.outOfBounds)
            }
            transform = candidate
        }
        revision += 1
        return .applied
    }

    private func remainingBase() -> [CGPoint] {
        var points: [CGPoint] = []
        if !penDown || index + 1 < base[stroke].count {
            points.append(contentsOf: base[stroke][index...])
        }
        if !stopAfterStroke {
            for later in base.dropFirst(stroke + 1) { points.append(contentsOf: later) }
        }
        return points
    }

    private func fraction(_ amount: StrokeEdit.Amount) -> CGFloat {
        switch amount {
        case .small: 0.05
        case .normal: 0.1
        case .large: 0.2
        }
    }

    private func boundingBox(_ points: [CGPoint]) -> CGRect {
        points.reduce(.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }
}
