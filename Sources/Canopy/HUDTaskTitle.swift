import Foundation

/// Display labels are fixed vocabulary. The matcher never returns part of the request.
enum HUDTaskTitle: String {
    case organizePRFailureMail = "Organize PR failure mail"
    case organizeMail = "Organize mail"
    case summarizeMail = "Summarize mail"
    case summarizeDocument = "Summarize document"
    case currentTask = "Current task"

    static func classify(_ request: String) -> Self {
        let command = request.trimmingCharacters(in: .whitespacesAndNewlines)
        for (pattern, title) in rules {
            if command.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                return title
            }
        }
        return .currentTask
    }

    private static let rules: [(String, Self)] = [
        (#"^(?:organize|sort)[ \t]+(?:github[ \t]+)?(?:pr|pull request)[ \t]+failure[ \t]+(?:e-?mails?|mail)\b"#,
         .organizePRFailureMail),
        (#"^(?:organize|sort)[ \t]+(?:my[ \t]+|the[ \t]+)?(?:inbox|e-?mails?|mail)\b"#, .organizeMail),
        (#"^summarize[ \t]+(?:(?:this|the|my)[ \t]+)?(?:inbox|e-?mails?|mail)\b"#, .summarizeMail),
        (#"^summarize[ \t]+(?:(?:this|the)[ \t]+)?document\b"#, .summarizeDocument),
    ]
}
