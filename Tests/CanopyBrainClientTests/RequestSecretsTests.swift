import CanopyBrainClient
import Foundation
import Testing

struct RequestSecretsTests {
    private struct Row: Decodable {
        let kind: String
        let recipient: String
        let text: String
        let expected: String
    }

    @Test func sharedRequests() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "protocol/secret-text-v1.json"))
        let requests = try JSONDecoder().decode([Row].self, from: data).filter { $0.kind == "request" }
        #expect(requests.count == 174)
        for recipient in ["online", "local"] {
            let rows = requests.filter { $0.recipient == recipient }
            #expect(rows.filter { $0.expected == "kept" }.count == 25)
            #expect(rows.filter { $0.expected == "withheld" }.count == 62)
        }
        for row in requests {
            #expect(RequestSecrets.blocks(row.text) == (row.expected == "withheld"), "\(row.recipient): \(row.text)")
        }
    }

    @Test func mentionsAndValues() {
        for text in ["", "PIN", "Verification code", "reset my password\nthen open Notes",
                     "Password\n\nSettings", "Barcode 8901234567891", "Pin Tab", "🔎 password settings"] {
            #expect(!RequestSecrets.blocks(text))
        }
        for text in ["Barcode 8901234567890", "0000 0000 0000 0000", "Password\r\nsample",
                     "🔎 pin this note and password is: demo", "PIN code 700001 and OTP 1234",
                     "123–456\ncode", "password “test” 123",
                     "sk-12345678901234567890", "ghp_12345678901234567890", "123-45-6789", "ABCDE1234F"] {
            #expect(RequestSecrets.blocks(text))
        }
    }
}
