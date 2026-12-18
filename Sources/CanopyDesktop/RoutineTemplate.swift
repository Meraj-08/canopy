import Foundation

/// A single reusable value can occur in multiple data fields. Substitution is
/// accepted only when the recompiled plan equals direct typed replacement.
public enum RoutineTemplate {
    public static let token = "{{input}}"

    public enum Failure: LocalizedError, Equatable {
        case missing, invalid, changedPlan
        public var errorDescription: String? {
            switch self {
            case .missing: "Enter a value for {{input}} before using this workflow."
            case .invalid: "Use one line of text without control characters or nested placeholders."
            case .changedPlan: "This value changes the workflow structure. Edit the commands directly."
            }
        }
    }

    public static func expand(_ source: String, value: String) throws -> String {
        let original = try WorkflowPlan.parse(source)
        guard source.contains(token) else { return source }
        guard value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw Failure.invalid
        }
        let input = value.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty else { throw Failure.missing }
        guard input.utf8.count <= 4096, !input.contains(token) else {
            throw Failure.invalid
        }
        func fill(_ field: String) -> String {
            field.replacingOccurrences(of: token, with: input)
        }
        let expected: [Intent] = original.map { step in
            switch step {
            case .pdf(let text): .pdf(fill(text))
            case .draft(let text): .draft(fill(text))
            case .weather(let text): .weather(fill(text))
            case .route(let text): .route(fill(text))
            case .video(let text): .video(fill(text))
            case .native(let app, .search(let text), let label): .native(app, .search(fill(text)), label)
            default: step
            }
        }
        let expanded = fill(source)
        guard expected != original, try WorkflowPlan.parse(expanded) == expected else { throw Failure.changedPlan }
        return expanded
    }
}
