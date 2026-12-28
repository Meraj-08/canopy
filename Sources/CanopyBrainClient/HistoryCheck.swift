import Foundation

/// Only a dedicated message on the authenticated socket can create a notice.
/// Never interpret assistant replies, AX labels or dictated text as a choice.
public enum HistoryCheck: Sendable, Equatable {
    case check(UUID, String, command: String? = nil)
    case withdrawn(UUID)
    case result(Bool, token: UUID? = nil)

    package init?(wire: String, session: String?) {
        guard wire.contains("history."), let session,
              let envelope = try? JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any],
              envelope["session"] as? String == session,
              let data = envelope["data"] as? [String: Any] else { return nil }
        switch envelope["type"] as? String {
        case "history.check":
            guard let raw = data["token"] as? String, let token = UUID(uuidString: raw),
                  let app = data["app"] as? String, let kind = data["kind"] as? String else { return nil }
            let target = app.wholeMatch(of: /[a-zA-Z0-9._-]{1,128}/) == nil ? "the original app" : app
            let action = switch kind {
            case "canvas": "drawn part of a stroke on the canvas"
            case "mail": "changed the selection or archived messages"
            case "type", "ax_set": "edited text"
            default: "made a change"
            }
            self = .check(token, "Pip may have \(action) in \(target). Please check the original window. Continuing only allows new requests.",
                          command: data["cmd_id"] as? String)
        case "history.withdrawn":
            guard let raw = data["token"] as? String, let token = UUID(uuidString: raw) else { return nil }
            self = .withdrawn(token)
        case "history.result":
            guard let released = data["released"] as? Bool else { return nil }
            self = .result(released, token: (data["token"] as? String).flatMap(UUID.init(uuidString:)))
        default: return nil
        }
    }
}
