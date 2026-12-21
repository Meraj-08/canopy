import Foundation

/// Local AX evidence only. The file name and AXDocument never leave the Mac.
public struct LessonEvidence: Sendable {
    public let documentID: String
    public let statusVerified: Bool

    public init(documentID: String, statusVerified: Bool) {
        self.documentID = documentID
        self.statusVerified = statusVerified
    }

    func add(to data: inout [String: Any]) {
        data["lesson_document_id"] = documentID
        data["lesson_status_verified"] = statusVerified
    }
}

public enum LessonStep: String, Sendable, CaseIterable {
    case properties, quickActions = "quick_actions", removeBackground = "remove_background", completed

    public var label: String {
        switch self {
        case .properties: "Properties"
        case .quickActions: "Quick Actions"
        case .removeBackground: "Remove Background"
        case .completed: "Background Removed"
        }
    }

    public var next: Self? {
        switch self {
        case .properties: .quickActions
        case .quickActions: .removeBackground
        case .removeBackground: .completed
        case .completed: nil
        }
    }
}

public enum LessonEvent: Equatable, Sendable {
    public enum Origin: String, Sendable { case typed, voice, check, resume }
    public struct Start: Decodable, Equatable, Sendable {
        public let lesson_id: UUID
        public let mode: BrainExecutionMode
        public let target_app: String
        public let origin: String
        public let handoff: Bool
    }
    public struct Query: Decodable, Equatable, Sendable {
        public let request_id: String
        public let origin: String
        public let handoff: Bool
        public let revalidate: Bool
    }
    public struct Review: Decodable, Equatable, Sendable {
        public let lesson_id: UUID
        public let review_id: String
        public let target_app: String
        public let window_id: UInt32
        public let scope_id: UUID
        public let lesson_document_id: String
        public let label: String
        public let command: DesktopAction
    }
    public struct Update: Decodable, Equatable, Sendable {
        public let lesson_id: UUID
        public let step: LessonStep
        public let status: String
        public let ref: Int?
        public let switch_required: Bool?
    }

    case started(Start), query(Query), approval(Review), updated(Update)

    static func parse(_ type: String, data: [String: Any]) -> BrainServerEvent {
        let invalid = BrainServerEvent.error("Invalid Photoshop lesson message")
        func token(_ id: String) -> Bool {
            id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        do {
            let bytes = try JSONSerialization.data(withJSONObject: data)
            let decoder = JSONDecoder()
            switch type {
            case "task.started":
                let start = try decoder.decode(Start.self, from: bytes)
                guard Origin(rawValue: start.origin) != nil else { return invalid }
                return .lesson(.started(start))
            case "ax.query":
                let query = try decoder.decode(Query.self, from: bytes)
                guard token(query.request_id), Origin(rawValue: query.origin) != nil else { return invalid }
                return .lesson(.query(query))
            case "lesson.approval":
                let review = try decoder.decode(Review.self, from: bytes)
                guard token(review.review_id), review.window_id > 0,
                      review.command.kind == "lesson_press",
                      review.command.id == "review-" + review.review_id,
                      review.command.args.value == review.review_id,
                      review.command.args.target == review.label,
                      review.command.permit == nil, review.command.actionProof == nil else { return invalid }
                return .lesson(.approval(review))
            case "task.updated":
                let update = try decoder.decode(Update.self, from: bytes)
                guard ["waiting_user", "blocked", "completed"].contains(update.status) else { return invalid }
                return .lesson(.updated(update))
            default: return invalid
            }
        } catch { return invalid }
    }
}

extension LessonStep: Decodable {}
