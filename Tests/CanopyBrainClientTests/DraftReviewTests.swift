import Foundation
import Testing
@testable import CanopyBrainClient

struct DraftReviewTests {
    let task = "task_1234abcd"
    let prefix = "draft-task_1234abcd-0123456789abcdef0123456789abcdef-"
    var creation: String { prefix + "0001" }

    @Test func creationGrammar() throws {
        for suffix in ["0001", "9999", "10000", "0000", "00001", "001", "0001x", "000１"] {
            #expect(DraftReview.taskID(in: prefix + suffix) == (["0001", "9999", "10000"].contains(suffix) ? task : nil))
        }
        for id in [String(creation.dropFirst(20)), creation.uppercased(), "move-" + creation,
                   creation.replacingOccurrences(of: task, with: UUID().uuidString)] {
            #expect(DraftReview.taskID(in: id) == nil)
        }
    }

    func review(expired: Bool = false) -> DraftReview {
        let origin = DocumentBlankness.Origin(sessionID: "session", localTaskID: UUID(), revision: 4,
                                              creationID: creation, scopeID: UUID(), windowID: 33, draftTaskID: task)
        return DraftReview(id: UUID(), turn: UUID(), task: task, command: "declined", declinedHash: "amber".hashValue,
                           fresh: .init(origin: origin, binding: UUID(), generation: 5, fieldRef: 7), display: 1,
                           expires: .now + .seconds(expired ? -1 : 10), permitExpiry: Date().timeIntervalSince1970 + 20)
    }

    func terminal(_ review: DraftReview, receipt: [String: String] = [:], result: [String: Any] = [:]) throws -> String {
        let proof = ["session_id": "session", "task_id": task, "review_id": review.id.uuidString,
                     "creation_cmd_id": creation, "declined_cmd_id": "declined"].merging(receipt) { _, new in new }
        let created: [String: Any] = ["cmd_id": creation, "ok": true, "status": "verified",
                                      "dispatch_certainty": "observed_effect", "dispatched": true]
        let refused: [String: Any] = ["cmd_id": "declined", "ok": false, "reason": "Declined", "retryable": false,
                                      "status": "declined", "dispatch_certainty": "not_sent", "dispatched": true]
        let data: [String: Any] = ["route": "planner", "draft_decline": proof,
                                   "task": ["mode": "drive", "task_id": task, "status": "declined"],
                                   "results": [created, refused.merging(result) { _, new in new }]]
        let wire: [String: Any] = ["type": "task.updated", "session": "session", "data": data]
        return String(decoding: try JSONSerialization.data(withJSONObject: wire), as: UTF8.self)
    }

    @Test func freshBindingOnly() {
        let card = review()
        let editor = AXElementSnapshot(ref: 7, role: "AXTextArea", label: "Body", frame: [0, 0, 40, 40], focused: true)
        let scan = DesktopObservation(bundleID: "com.apple.TextEdit", elements: [editor], scopeID: card.fresh.origin.scopeID)
        let binding = CaptureGrantBinding(captureGeneration: 5, windowID: 33, displayID: 1)
        let fields = card.wire(scan, binding: binding)
        #expect(fields?.count == 3)
        #expect(fields?["field_ref"] as? Int == 7)
        #expect(fields?["creation_cmd_id"] as? String == creation)
        #expect(fields?["review_id"] as? String == card.id.uuidString)
        for drift in [CaptureGrantBinding(captureGeneration: 4, windowID: 33, displayID: 1),
                      .init(captureGeneration: 5, windowID: 34, displayID: 1),
                      .init(captureGeneration: 5, windowID: 33, displayID: 2),
                      .init(captureGeneration: 5, windowID: 33, displayID: 1, isRevoked: true)] {
            #expect(card.wire(scan, binding: drift) == nil)
        }
    }

    @Test func consumeOnlyFirstFrame() throws {
        let card = review()
        let valid = try terminal(card)
        for frame in [valid, "{}", "malformed", try terminal(card, result: ["retryable": 0]),
                      try terminal(card, result: ["approved": true]), try terminal(card, result: ["verified": true]),
                      try terminal(card, result: ["cmd_id": "other"]), try terminal(card, result: ["ok": true])] {
            var exchange = DraftExchange.refused(card)
            let taken = exchange.receive(frame, session: "session", revision: 4)
            #expect((taken != nil) == (frame == valid))
            let replay = exchange.receive(valid, session: "session", revision: 4)
            #expect(replay == nil)
        }
        for key in ["session_id", "creation_cmd_id", "task_id", "declined_cmd_id", "review_id", "extra"] {
            #expect(try !card.matches(terminal(card, receipt: [key: "wrong"])))
        }
        let late = review(expired: true)
        #expect(try !late.matches(terminal(late)))
        for (session, revision) in [("session", UInt64?.none), ("session", 5), ("replacement", 4)] {
            var exchange = DraftExchange.refused(card)
            let match = exchange.receive(valid, session: session, revision: revision)
            #expect(match == nil)
        }
    }

    @Test func interveningSendOrDuplicateResultBurnsReceipt() throws {
        let card = review()
        for type in ["task.dismiss", "action.result", "ax.elements", "input.text.append"] {
            var exchange = DraftExchange.refused(card)
            var data: [String: Any] = [:]
            exchange.outgoing(type: type, data: &data, observation: nil, binding: nil, declined: nil,
                              session: "session", revision: 4)
            let taken = exchange.receive(try terminal(card), session: "session", revision: 4)
            #expect(taken == nil)
        }
    }

    @MainActor
    @Test(arguments: ["same", "window", "field", "multiple", "missing", "changed", "expired"])
    func comparisonConsumesOriginalHandlesOnce(_ scenario: String) throws {
        let card = review()
        var exchange = DraftExchange.refused(card)
        let wire = try terminal(card)
        let received = exchange.receive(wire, session: "session", revision: 4)
        let receipt = try #require(received)
        var reads = 0
        let comparison = DraftComparison(review: scenario == "expired" ? review(expired: true) : receipt, window: 10, field: 20) {
            reads += 1
            switch scenario {
            case "window": return (11, [20])
            case "field": return (10, [21])
            case "multiple": return (10, [20, 21])
            case "missing": return (10, [])
            case "changed": return nil
            default: return (10, [20])
            }
        }
        let matched = comparison.consume("Blue")
        #expect(matched == (scenario == "same"))
        #expect((comparison.takeMatch() != nil) == matched)
        #expect(comparison.takeMatch() == nil)
        #expect(!comparison.consume("Blue"))
        #expect(reads == (scenario == "expired" ? 0 : 1))
    }
}
