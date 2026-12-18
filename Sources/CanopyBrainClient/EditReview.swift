import Foundation

/// A review has no permit. Only a later, signed command can execute.
public struct EditReview: Decodable, Sendable, Equatable {
    public let reviewID, taskID, targetApp, editorLabel, editorRole: String
    public let mode: BrainExecutionMode
    public let editorRef: Int
    public let command: DesktopAction

    enum CodingKeys: String, CodingKey {
        case reviewID = "review_id", taskID = "task_id", targetApp = "target_app"
        case editorRef = "editor_ref", editorLabel = "editor_label", editorRole = "editor_role"
        case command, mode
    }

    public var text: String { command.args.text ?? command.args.value ?? "" }

    var valid: Bool {
        guard reviewID.utf8.count == 32, reviewID.allSatisfy(\.isHexDigit),
              !taskID.isEmpty, command.id == "review-" + reviewID, command.permit == nil,
              command.actionProof == nil, mode == .drive || mode == .background,
              !targetApp.isEmpty, targetApp != "*", editorRef > 0,
              ["AXTextField", "AXTextArea", "AXComboBox"].contains(editorRole),
              !text.isEmpty, text.unicodeScalars.count <= 2048,
              (editorLabel + text).rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        switch command.kind {
        case "type": return command.element == nil && command.args.value == nil
        case "ax_set": return command.element == editorRef && command.args.text == nil
        default: return false
        }
    }

    func matches(_ action: DesktopAction, mode: BrainExecutionMode, bundle: String) -> Bool {
        valid && self.mode == mode && targetApp == bundle && command.id == action.id &&
        command.signedContent(signature: "") == action.signedContent(signature: "")
    }
}
