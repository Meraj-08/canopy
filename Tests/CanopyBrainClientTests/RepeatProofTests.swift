import CryptoKit
import Foundation
import Testing
@testable import CanopyBrainClient

struct RepeatProofTests {
    private func command(_ raw: [String: Any]) throws -> DesktopAction {
        var command = raw
        command["cmd_id"] = "fixture"
        return try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: command))
    }

    @Test func sharedProofVectors() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "protocol/repeat-proof-v1.json"))
        let fixture = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let secret = try #require(fixture["secret"] as? String)
        let signature = try #require(fixture["permit_signature"] as? String)
        let cases = try #require(fixture["cases"] as? [[String: Any]])
        #expect(cases.count == 4)
        for item in cases {
            let raw = try #require(item["command"] as? [String: Any])
            let action = try command(raw)
            let proof = HMAC<SHA256>.authenticationCode(for: action.signedContent(signature: signature),
                                                        using: SymmetricKey(data: Data(secret.utf8)))
                .map { String(format: "%02x", $0) }.joined()
            #expect(proof == (item["proof"] as? String))
            var old = raw
            var args = try #require(raw["args"] as? [String: Any])
            args.removeValue(forKey: "repeat_index")
            args.removeValue(forKey: "repeat_total")
            old["args"] = args
            let legacy = try command(old)
            #expect(action.signedContent(signature: signature, includeRepeat: false) == legacy.signedContent(signature: signature))
        }
    }

    @Test func malformedCountsOnlyRaiseRisk() throws {
        let samples: [[String: Any]] = [
            ["repeat_index": 1], ["repeat_total": 3], ["repeat_index": 1, "repeat_total": 21],
            ["repeat_index": "1", "repeat_total": 3], ["repeat_index": true, "repeat_total": 3],
            ["repeat_index": 1.5, "repeat_total": 3], ["repeat_total": "3"]
        ]
        for sample in samples {
            let args = try command(["kind": "ax_press", "args": sample]).args
            let prompt = PressContext(index: args.repeat_index?.number, total: args.repeat_total?.number,
                                      repeated: false, row: nil, frame: .zero, hasFields: args.hasRepeat)
            #expect(prompt.needsReview && prompt.place?.contains("Count unavailable") == true)
        }
    }

    @Test func countedPressAndRowAreIndependent() {
        let frame = CGRect(x: 20, y: 60, width: 70, height: 18)
        let row = AXSameLabel(position: 2, count: 4, context: "Draft\nPress 99 of 99", distinct: true)
        for index in 1...3 {
            let prompt = PressContext(index: index, total: 3, repeated: false, row: row, frame: frame)
            #expect(prompt.mark == frame)
            #expect(prompt.place?.hasPrefix("Press \(index) of 3\nNumber 2 of 4") == true)
            #expect(prompt.place?.contains("Draft Press 99 of 99") == true)
            #expect(prompt.needsReview == (index != 1))
            let danger = RiskControl(role: "AXButton", label: "Delete", bundle: "com.apple.mail")
            #expect(ActionRisk.press(danger, among: row).asks)
        }
    }

    @Test func invalidCountCannotHideARepeat() {
        let frame = CGRect(x: 20, y: 60, width: 70, height: 18)
        for (index, total) in [(nil, nil), (2, nil), (nil, 3), (4, 3), (0, 4), (1, 1), (-1, -1)] as [(Int?, Int?)] {
            let prompt = PressContext(index: index, total: total, repeated: true, row: nil, frame: frame)
            #expect(prompt.mark == frame)
            #expect(prompt.needsReview)
            #expect(prompt.place?.contains("Count unavailable") == true)
        }
        let forged = PressContext(index: 1, total: 3, repeated: true, row: nil, frame: frame)
        #expect(forged.needsReview)
    }
}
