import Foundation
import Testing
@testable import CanopyBrainClient

struct ScreenSecretsTests {
    @Test func sharedProtocolCases() throws {
        struct Case: Decodable { let text, kind, recipient, expected: String }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "protocol/secret-text-v1.json"))
        let cases = try JSONDecoder().decode([Case].self, from: data)
        var checked = Set<String>()
        #expect(cases.filter { $0.kind != "request" }.count == 338)
        for item in cases where item.kind != "request" {
            let kept = item.expected == "kept"
            let reason = Comment(rawValue: "\(item.kind) / \(item.recipient): \(item.text)")
            checked.insert(item.kind)
            switch item.kind {
            case "control_name":
                // A proven non-editor control can mention a credential by name.
                #expect(WindowCaptureScope.allowsText(item.text, words: false) == kept, reason)
            case "screen_area":
                let online = item.recipient == "online"
                for input in [item.text, "Public\n" + item.text + "\n\nEnd"] {
                    let result = ScreenSecrets.area(input, online: online)
                    if kept { #expect(result == input, reason) }
                    else if online { #expect(result == nil, reason) }
                    else { #expect(result?.contains("[REDACTED]") == true, reason) }
                }
            default: Issue.record("Unknown protocol case")
            }
        }
        #expect(checked == ["control_name", "screen_area"])
    }

    @Test func surroundingProseAndLaterOTP() {
        for (input, expected) in [
            ("Public\nPass\nword: secret123\n\nEnd", "Public\n[REDACTED]\n\nEnd"),
            ("123456 is your\nverification\ncode\n\nOTP: 9999", "[REDACTED]\n\n[REDACTED]"),
            ("Public\nPassword\nSign in", "Public\n[REDACTED]\nSign in"),
            ("Public\nPassword\nseveral private words\n\nEnd", "Public\n[REDACTED]\n\nEnd"),
            ("Forgot password?\nContinue", "[REDACTED]\nContinue")
        ] {
            #expect(ScreenSecrets.area(input, online: false) == expected)
            #expect(ScreenSecrets.area(input, online: true) == nil)
        }
    }
}
