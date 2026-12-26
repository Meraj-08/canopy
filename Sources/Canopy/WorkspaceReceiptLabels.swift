import AppKit

extension ConversationEntry {
    var hasUncertainEffect: Bool { status == .uncertain || steps.contains { $0.verification == .uncertain } }

    var messageOutcome: String? {
        if hasUncertainEffect { return "Possible changes · inspect the target" }
        switch status {
        case .preview, .refused, .blocked, .failed, .stopped, .interrupted:
            return workspaceStatus
        case .running, .completed, .uncertain:
            return nil
        }
    }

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

    var workspaceMode: String {
        switch mode.lowercased() {
        case "dry-run": "Preview only, nothing was changed"
        // Older entries keep the names those modes had.
        case "drive", "background": "Act"
        default: mode.capitalized
        }
    }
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

extension ConversationEntry {
    @MainActor static func targetName(_ bundle: String) -> String {
        if bundle == "com.apple.TextEdit" { return "TextEdit" }
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first,
           let name = app.localizedName, !name.isEmpty { return name }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return bundle }
        return url.deletingPathExtension().lastPathComponent
    }
}

extension ConversationStep {
    var displaySummary: String {
        let prefix = verification.workspaceLabel + " "
        guard summary.hasPrefix(prefix), summary.count > prefix.count else { return summary }
        let detail = summary.dropFirst(prefix.count)
        return detail.prefix(1).uppercased() + detail.dropFirst()
    }
}

enum WorkspaceMessageGrouping {
    static func startsNewGroup(at date: Date, after previous: Date, calendar: Calendar = .current) -> Bool {
        date > previous && (!calendar.isDate(date, inSameDayAs: previous) || date.timeIntervalSince(previous) >= 30 * 60)
    }
}
