import CanopyBrainClient
import Foundation

extension ApprovalCard {
    static func native(_ request: ActionConfirmation, notice: String? = nil) -> Self? {
        if request.everyday {
            return Self(situation: .everyday(step: request.title, text: request.text), app: request.app,
                        mayHaveWorked: request.repeated, reasons: [request.detail, request.reason])
        }
        if request.mailUpdate {
            return Self(situation: .mailUpdate(plan: request.detail), app: request.app)
        }
        if request.mailPlan {
            return Self(situation: .mail(step: request.title, plan: request.detail), app: request.app,
                        mayHaveWorked: request.repeated, reasons: [request.reason])
        }
        let situation: Situation
        if let from = request.renameFrom, let to = request.renameTo {
            situation = .rename(from: from, to: to)
        } else if let summaries = request.steps {
            let mapped = summaries.map { summary -> ApprovalCard.Step in
                let action: ApprovalCard.Step.Action = switch summary.action {
                case .open: .open
                case .press(let name): .press(name)
                case .select(let name): .select(name)
                case .type(let text, let into, let fromRequest, let isPrivate):
                    .type(text, into: into, isFromRequest: fromRequest, isPrivate: isPrivate)
                }
                return ApprovalCard.Step(action: action, app: summary.app, window: summary.window)
            }
            guard let list = ApprovalCard.StepList(mapped) else { return nil }
            situation = .steps(list)
        } else if let image = request.picture {
            guard let picture = Picture(data: image.jpeg, point: image.point,
                                        size: CGSize(width: image.size.x, height: image.size.y)) else { return nil }
            situation = .position(picture)
        } else if let text = request.text {
            situation = request.before.map { .replace(before: $0, after: text) } ?? .type(text, isPrivate: false)
        } else {
            switch request.category {
            case .send: situation = .send(.init())
            case .pay: situation = .pay(amount: nil, seller: nil)
            case .delete: situation = .delete(item: nil)
            case .other: situation = .unclear
            }
        }
        guard !request.counted || request.mark != nil else { return nil }
        var reasons = (request.text == nil ? [] : [Self.othersMaySee]) + [request.reason]
        if let notice { reasons.append(notice) }
        return Self(situation: situation, app: request.app, window: request.detail,
                    control: .init(name: request.controlName ?? request.title, row: request.place, isOutlined: request.mark != nil),
                    address: request.isLink ? (request.address.map(Address.known) ?? .unreadable) : nil,
                    press: request.counted ? .init(index: request.index, total: request.total) : nil,
                    mayHaveWorked: request.repeated, reasons: reasons)
    }
}
