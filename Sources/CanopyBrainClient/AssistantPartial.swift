import Foundation

/// A replacement snapshot for one request. Never an action, receipt or final answer.
public struct AssistantPartial: Equatable, Sendable {
    static let capability = "assistant.partial.v1"

    public let id: UUID
    public let sequence: Int
    public let text: String

    init?(wire: [String: Any]) {
        guard wire.count == 3, let rawID = wire["id"] as? String,
              let id = UUID(uuidString: rawID), rawID == id.uuidString.lowercased(),
              let raw = wire["seq"] as? NSNumber, CFGetTypeID(raw) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(raw), let sequence = Int(exactly: raw), (1...128).contains(sequence),
              let text = wire["text"] as? String, text.unicodeScalars.count <= 4000 else { return nil }
        if !text.isEmpty {
            guard text == text.trimmingCharacters(in: .whitespacesAndNewlines),
                  text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                  !text.contains(where: { $0.isNumber || "<>{}".contains($0) }),
                  !RequestSecrets.blocks(text), ScreenSecrets.area(text, online: true) != nil else { return nil }
        }
        self.id = id
        self.sequence = sequence
        self.text = text
    }
}
