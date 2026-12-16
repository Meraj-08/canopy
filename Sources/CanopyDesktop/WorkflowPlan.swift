import Foundation

/// Compiles the text a user reviews into the entire list before any action starts.
/// Only the editor creates line boundaries. Evidence is passed as data at execution
/// time and is never sent through this parser.
public enum WorkflowPlan {
    public static let maximumGoals = 5

    public enum Failure: LocalizedError, Equatable, Sendable {
        case empty
        case tooLong
        case tooManyGoals(line: Int)
        case invalidCharacter(line: Int)
        case unsupported(line: Int)
        case missingApp(line: Int)
        case missingLookup(line: Int)

        public var errorDescription: String? {
            switch self {
            case .empty: "Enter a command on each line."
            case .tooLong: "Shorten this workflow before running."
            case .tooManyGoals(let line): "Line \(line) exceeds the five-step limit. Saving a result uses an extra step."
            case .invalidCharacter(let line): "Line \(line) contains an invisible control. Use Return between steps."
            case .unsupported(let line): "Check the command on line \(line). Try Open Calculator."
            case .missingApp(let line): "Name the app on line \(line). Try Move TextEdit left."
            case .missingLookup(let line): "Place a compatible result directly before the save on line \(line)."
            }
        }
    }

    public static func parse(_ input: String, previous: MacApp? = nil) throws -> [Intent] {
        // Preserve the existing short command grammar and its 64 KiB per-draft allowance.
        guard input.utf8.count <= maximumGoals * (65_536 + 256) else { throw Failure.tooLong }
        let normalized = input.replacingOccurrences(of: "\r\n", with: "\n")
        var steps = [Intent]()
        var app = previous
        for (index, raw) in normalized.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = index + 1
            // In particular, a lone CR or a Unicode paragraph separator must not
            // silently turn part of a search or a draft into a separate command.
            if raw.unicodeScalars.contains(where: {
                CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0)
            }) {
                throw Failure.invalidCharacter(line: line)
            }
            let text = raw.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            guard steps.count < maximumGoals else { throw Failure.tooManyGoals(line: line) }

            let additions: [Intent]
            if ["save result to textedit", "टेक्स्ट एडिट में सेव करो"].contains(text.lowercased()) {
                additions = [.saveResult]
            } else if ["save result as pdf", "पीडीएफ में सेव करो"].contains(text.lowercased()) {
                additions = [.savePDF]
            } else {
                do {
                    additions = try Commands.parse(text, previous: app)
                } catch CommandError.ambiguous {
                    throw Failure.missingApp(line: line)
                } catch {
                    throw Failure.unsupported(line: line)
                }
            }
            guard steps.count + additions.count <= maximumGoals else {
                throw Failure.tooManyGoals(line: line)
            }
            for step in additions {
                switch step {
                case .read(let target), .inspect(let target), .open(let target, _), .minimize(let target), .native(let target, _, _):
                    app = target
                case .draft:
                    app = .textEdit
                case .pdf:
                    app = .preview
                case .savePDF:
                    switch steps.last {
                    case .trains, .weather, .route, .video, .draft, .saveResult, .read:
                        app = .preview
                    default:
                        throw Failure.missingLookup(line: line)
                    }
                case .saveResult:
                    switch steps.last {
                    case .trains, .weather, .route, .video, .read:
                        app = .textEdit
                    default:
                        throw Failure.missingLookup(line: line)
                    }
                case .trains, .weather, .route, .video, .game, .poster, .browser:
                    app = nil
                }
                steps.append(step)
            }
        }
        guard !steps.isEmpty else { throw Failure.empty }
        return steps
    }
}
