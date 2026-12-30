import CoreGraphics
import Foundation
import ImageIO

/// Everything one question shows. Fill it only with facts read on the Mac,
/// never with a model's words. Nil means "could not be read", and the card
/// says so instead of leaving it out.
struct ApprovalCard: Equatable, Sendable {
    var situation: Situation
    /// The app's display name, never a bundle identifier.
    var app: String?
    var window: String?
    var control: Control?
    /// Set for a link, or when the step sends something to an address.
    var address: Address?
    var press: CountedPress?
    /// The same step was sent before and its result is not known.
    var mayHaveWorked = false
    /// The Mac's own reasons for asking. All of them are shown.
    var reasons: [String] = []

    enum Situation: Equatable, Sendable {
        case send(Message)
        case delete(item: String?)
        case pay(amount: String?, seller: String?)
        /// Not a question about typing it. The user signs in without Pip.
        case password
        case replace(before: String?, after: String)
        case save(file: String?)
        case close(name: String?)
        case paste
        case type(String, isPrivate: Bool)
        case steps(StepList)
        case rename(from: String?, to: String)
        case everyday(step: String, text: String?)
        case mail(step: String, plan: String)
        case mailUpdate(plan: String)
        case unclear
        case position(Picture)
        case request(agent: String?, text: String, mode: String?)
        /// An earlier task was interrupted and may have changed `app`.
        case checkFirst
        case draftCorrection(String)
        case insertCorrection(String)
    }

    struct Message: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case email, message, post, invitation, other }
        var kind = Kind.other
        var to: String?
        /// Outer nil: there is no such field. Inner nil: it could not be read.
        var subject: String??
        var text: String?
    }

    struct Control: Equatable, Sendable {
        var name: String?
        /// The row or area it belongs to, when known.
        var row: String?
        /// Only true while the outline is really on screen.
        var isOutlined: Bool
    }

    enum Address: Equatable, Sendable { case known(String), unreadable }

    /// One press of several the user asked for. Impossible numbers give no
    /// place, and the card still asks.
    struct CountedPress: Equatable, Sendable {
        let index, total: Int?

        init(index: Int?, total: Int?) {
            guard let index, let total, (2...20).contains(total), (1...total).contains(index) else {
                self.index = nil
                self.total = nil
                return
            }
            self.index = index
            self.total = total
        }

        /// Only a press known to be the first is not a repeat.
        var isRepeat: Bool { index != 1 }
        var place: String? { index.flatMap { i in total.map { "\(i) of \($0)" } } }

        /// What to say after **Don't allow**.
        var stopped: String {
            guard let index, let total else { return "You stopped the rest." }
            return "Pressed \(index - 1) of \(total) times. You stopped the rest."
        }
    }

    struct Step: Equatable, Sendable {
        /// Sending, deleting, paying, passwords and other single questions have
        /// no case here on purpose.
        enum Action: Equatable, Sendable {
            case open
            case press(String?)
            case select(String?)
            /// - Parameter isFromRequest: false marks the text as written by Canopy.
            case type(String, into: String?, isFromRequest: Bool, isPrivate: Bool)
        }
        var action: Action
        var app: String?
        var window: String?
    }

    /// Two to five steps. Anything else can't be one question.
    struct StepList: Equatable, Sendable {
        let steps: [Step]
        init?(_ steps: [Step]) {
            guard (2...5).contains(steps.count) else { return nil }
            self.steps = steps
        }
    }

    /// The shared picture and the exact spot in it. Nil when it can't be drawn,
    /// because nobody can agree to a spot they can't see.
    struct Picture: Equatable, Sendable {
        let data: Data
        let point: CGPoint
        let size: CGSize

        init?(data: Data, point: CGPoint, size: CGSize) {
            guard size.width >= 1, size.height >= 1, size.width.isFinite, size.height.isFinite,
                  point.x >= 0, point.y >= 0, point.x < size.width, point.y < size.height,
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  // A picture of another shape would put the mark somewhere else.
                  abs(Double(image.width) * size.height - Double(image.height) * size.width)
                    <= max(size.width, size.height) else { return nil }
            self.data = data
            self.point = point
            self.size = size
        }
    }
}
