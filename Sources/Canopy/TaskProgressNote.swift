import Foundation

/// The note is stored on the existing history steps. Their IDs, times and outcomes
/// remain authoritative through replacement, interruption recovery and deletion.
/// No second log, arbitrary text or approval capability is copied into memory.
struct TaskProgressNote: Equatable {
    enum Operation: String, Codable {
        case edit = "Text edit"
        case document = "New document"
        case window = "Window placement"
        case open = "Open"
        case selection = "Selection"
        case click = "Click"
        case lessonPress = "Lesson press"
        case drag = "Drag"
        case scroll = "Scroll"
        case focus = "Focus"
        case menu = "Menu action"
        case shortcut = "Keyboard shortcut"
        case check = "Inspection"
        case action = "Action"

        init(kind: String) {
            switch kind {
            case "type", "ax_set", "edit": self = .edit
            case "new_document": self = .document
            case "move_window", "maximize", "minimize": self = .window
            case "open", "open_url", "open_folder": self = .open
            case "select": self = .selection
            case "lesson_press": self = .lessonPress
            case "click", "ax_press", "reviewed_click", "pixel_click", "visual_click": self = .click
            case "drag", "reviewed_drag", "cross_drag": self = .drag
            case "scroll": self = .scroll
            case "focus", "display_focus": self = .focus
            case "menu": self = .menu
            case "press": self = .shortcut
            case "verify", "inspect", "mail_search", "mail_read": self = .check
            default: self = .action
            }
        }
    }

    /// Scope-checked Mail operations have distinct history labels even when
    /// they share the same verification category. Never copy action arguments.
    enum MailStep: String {
        case search = "Mail Search"
        case read = "Mail Read"
        case prepare = "Mail Prepare"
        case archive = "Mail Archive"

        init?(kind: String) {
            switch kind {
            case "mail_search": self = .search
            case "mail_read": self = .read
            case "mail_prepare": self = .prepare
            case "mail_archive": self = .archive
            default: return nil
            }
        }
    }

    struct Review: Codable, Equatable {
        enum Decision: String, Codable {
            case approved = "Review approved"
            case notApproved = "Review not approved"
            case expired = "Review expired"
            case invalidated = "Review no longer valid"
        }

        let decision: Decision
        let timestamp: Date
    }

    /// Persist only the facts missing from ConversationStep. Optional on old
    /// records, paired observation audits and private turns.
    struct Progress: Codable, Equatable {
        let operation: Operation
        var review: Review?
    }

    struct Item: Equatable {
        let timestamp: Date
        let verification: ConversationStep.Verification
        let progress: Progress
        let mailStep: MailStep?

        var summary: String {
            let outcome = switch verification {
            case .verified: "verified"
            case .pending: "pending"
            case .refused: "not sent"
            case .uncertain: "unconfirmed"
            }
            let result = "\(mailStep?.rawValue ?? progress.operation.rawValue) \(outcome)"
            guard let review = progress.review else { return result }
            return "\(review.decision.rawValue) · \(result)"
        }
    }

    let updatedAt: Date
    let status: ConversationEntry.Status
    let items: [Item]
    let unresolvedResultAt: Date?

    var verifiedCount: Int { items.count { $0.verification == .verified } }
    var unresolvedCount: Int { items.count { $0.verification == .uncertain || $0.verification == .pending } }

    /// Counts are of recorded steps, never inferred numbers of affected objects.
    /// A completed turn alone says nothing about what happened in the target.
    var summary: String {
        var parts = [String]()
        switch status {
        case .interrupted: parts.append("Interrupted")
        case .stopped: parts.append("Stopped")
        case .failed: parts.append("Failed")
        case .refused: parts.append("Refused")
        case .blocked: parts.append("Blocked")
        case .uncertain: parts.append("Outcome unconfirmed. Check the target.")
        case .preview: parts.append("Preview")
        case .completed, .running: break
        }
        if verifiedCount > 0 {
            parts.append(verifiedCount == 1 ? "1 verified step" : "\(verifiedCount) verified steps")
        }
        if unresolvedCount > 0 { parts.append("\(unresolvedCount) unresolved") }
        let refused = items.count { $0.verification == .refused }
        if refused > 0 { parts.append("\(refused) not sent") }
        // Keep earlier decisions and unresolved operations visible even when a
        // later step succeeds. Repeated identical labels add no new detail.
        var shown = Set<String>()
        for item in items where shown.insert(item.summary).inserted {
            parts.append(item.summary)
        }
        return parts.joined(separator: " · ")
    }
}

extension ConversationEntry {
    var taskNote: TaskProgressNote? {
        let items = steps.compactMap { step -> TaskProgressNote.Item? in
            guard let progress = step.taskProgress else { return nil }
            return .init(timestamp: step.timestamp, verification: step.verification, progress: progress,
                         mailStep: TaskProgressNote.MailStep(rawValue: step.summary))
        }
        guard !items.isEmpty || unresolvedResultAt != nil else { return nil }
        return TaskProgressNote(updatedAt: updatedAt, status: status, items: items,
                                unresolvedResultAt: unresolvedResultAt)
    }
}
