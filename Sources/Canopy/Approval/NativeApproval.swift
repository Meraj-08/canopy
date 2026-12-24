import CanopyBrainClient
import Foundation

extension ApprovalCard {
    static func native(_ request: ActionConfirmation) -> Self? {
        let situation: Situation
        if let image = request.picture {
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
        return Self(situation: situation, app: request.app, window: request.detail,
                    control: .init(name: request.controlName ?? request.title, row: request.place, isOutlined: request.mark != nil),
                    address: request.isLink ? (request.address.map(Address.known) ?? .unreadable) : nil,
                    press: request.counted ? .init(index: request.index, total: request.total) : nil,
                    mayHaveWorked: request.repeated, reasons: (request.text == nil ? [] : [Self.othersMaySee]) + [request.reason])
    }
}
