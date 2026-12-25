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

public enum LessonWorkflow: String, Codable, Sendable, CaseIterable {
    case photoshop
    case showSidebar = "show_sidebar", hideSidebar = "hide_sidebar"
    case showToolbar = "show_toolbar", hideToolbar = "hide_toolbar"
    case showInspector = "show_inspector", hideInspector = "hide_inspector"
    case showPreview = "show_preview", hidePreview = "hide_preview"
    case showRuler = "show_ruler", hideRuler = "hide_ruler"
    case showWorkspace = "show_workspace"
    case slideTextBox = "slide_text_box", formField = "form_field"

    public func supports(_ bundle: String) -> Bool {
        switch self {
        case .slideTextBox: ["com.microsoft.Powerpoint", "com.apple.iWork.Keynote"].contains(bundle)
        case .formField: ["com.apple.Safari", "com.google.Chrome"].contains(bundle)
        case .photoshop: bundle == "com.adobe.Photoshop"
        case .showSidebar, .hideSidebar, .showWorkspace:
            ["com.apple.finder", "com.apple.Preview", "com.apple.Safari"].contains(bundle)
        case .showToolbar, .hideToolbar:
            ["com.apple.finder", "com.apple.Preview", "com.apple.Safari", "com.apple.TextEdit"].contains(bundle)
        case .showInspector, .hideInspector: bundle == "com.apple.Preview"
        case .showPreview, .hidePreview: bundle == "com.apple.finder"
        case .showRuler, .hideRuler: bundle == "com.apple.TextEdit"
        }
    }

    public var isManualPack: Bool { self == .slideTextBox || self == .formField }

    public var allowsReviewedPress: Bool { self != .showWorkspace && !isManualPack }

    public var buttons: [LessonStep] {
        if self == .showWorkspace { return [.showToolbar, .showSidebar] }
        return LessonStep(rawValue: rawValue).map { [$0] } ?? []
    }
}

public enum LessonStep: String, Sendable, CaseIterable {
    case properties, quickActions = "quick_actions", removeBackground = "remove_background", completed

    case showSidebar = "show_sidebar", hideSidebar = "hide_sidebar"
    case showToolbar = "show_toolbar", hideToolbar = "hide_toolbar"
    case showInspector = "show_inspector", hideInspector = "hide_inspector"

    case showPreview = "show_preview", hidePreview = "hide_preview"
    case showRuler = "show_ruler", hideRuler = "hide_ruler"
    case adaptive, slideInsert, slideTextBox, formField

    public var inverse: Self? {
        switch self {
        case .showSidebar: .hideSidebar
        case .hideSidebar: .showSidebar
        case .showToolbar: .hideToolbar
        case .hideToolbar: .showToolbar
        case .showInspector: .hideInspector
        case .hideInspector: .showInspector
        case .showPreview: .hidePreview
        case .hidePreview: .showPreview
        case .showRuler: .hideRuler
        case .hideRuler: .showRuler
        default: nil
        }
    }

    public var label: String {
        switch self {
        case .properties: "Properties"
        case .quickActions: "Quick Actions"
        case .removeBackground: "Remove Background"
        case .completed: "Background Removed"
        case .showSidebar: "Show Sidebar"
        case .hideSidebar: "Hide Sidebar"
        case .showToolbar: "Show Toolbar"
        case .hideToolbar: "Hide Toolbar"
        case .showInspector: "Show Inspector"
        case .hideInspector: "Hide Inspector"
        case .showPreview: "Show Preview"
        case .hidePreview: "Hide Preview"
        case .showRuler: "Show Ruler"
        case .hideRuler: "Hide Ruler"
        case .slideInsert: "Insert"
        case .slideTextBox: "Text Box"
        case .formField, .adaptive: ""
        }
    }

    public var next: Self? {
        switch self {
        case .properties: .quickActions
        case .quickActions: .removeBackground
        case .removeBackground: .completed
        default: nil
        }
    }
}

public enum LessonEvent: Equatable, Sendable {
    public enum Origin: String, Sendable { case typed, voice, check, resume }
    public struct Start: Decodable, Equatable, Sendable {
        public let lesson_id: UUID
        public let mode: BrainExecutionMode
        public let target_app: String
        public let workflow: LessonWorkflow?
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
        public let workflow: LessonWorkflow?
        public let reason: String?
    }

    case started(Start), query(Query), approval(Review), updated(Update)

    static func parse(_ type: String, data: [String: Any]) -> BrainServerEvent {
        let invalid = BrainServerEvent.error("Invalid lesson message")
        func token(_ id: String) -> Bool {
            id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        do {
            let bytes = try JSONSerialization.data(withJSONObject: data)
            let decoder = JSONDecoder()
            switch type {
            case "task.started":
                let start = try decoder.decode(Start.self, from: bytes)
                let workflow = start.workflow ?? .photoshop
                guard Origin(rawValue: start.origin) != nil, workflow.supports(start.target_app),
                      !start.handoff || workflow == .photoshop ||
                        (workflow.allowsReviewedPress && start.mode == .drive) else { return invalid }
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
                guard ["waiting_user", "blocked", "completed", "paused"].contains(update.status),
                      (update.workflow ?? .photoshop) == .photoshop
                        ? [.properties, .quickActions, .removeBackground, .completed].contains(update.step)
                        : update.step == .adaptive || update.step == .completed
                else { return invalid }
                return .lesson(.updated(update))
            default: return invalid
            }
        } catch { return invalid }
    }
}

extension LessonStep: Decodable {}
