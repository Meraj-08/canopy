extension ConversationEntry {
    var hasUncertainEffect: Bool { status == .uncertain || steps.contains { $0.verification == .uncertain } }

    var workspaceStatus: String {
        switch status {
        case .running: "In progress"
        case .completed: "Completed"
        case .preview: "Preview complete"
        case .refused: "Refused"
        case .blocked: "Blocked"
        case .uncertain: "Uncertain"
        case .stopped: "Stopped"
        case .failed: "Failed"
        case .interrupted: "Interrupted"
        }
    }

    var workspaceIcon: String {
        switch status {
        case .running: "circle.dotted"
        case .completed: "checkmark.circle"
        case .preview: "eye"
        case .refused: "hand.raised"
        case .blocked: "nosign"
        case .uncertain: "exclamationmark.triangle"
        case .stopped: "stop.circle"
        case .failed: "exclamationmark.circle"
        case .interrupted: "stop.circle"
        }
    }

    var workspaceMode: String { mode == "dry-run" ? "Dry run" : mode.capitalized }
}

extension ConversationStep.Verification {
    var workspaceLabel: String {
        switch self {
        case .pending: "Pending"
        case .refused: "Refused"
        case .verified: "Verified"
        case .uncertain: "Uncertain"
        }
    }

    var workspaceIcon: String {
        switch self {
        case .pending: "clock"
        case .refused: "hand.raised"
        case .verified: "checkmark.circle"
        case .uncertain: "exclamationmark.triangle"
        }
    }
}
