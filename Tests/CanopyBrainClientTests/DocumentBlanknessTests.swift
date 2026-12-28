import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Native blank document evidence")
struct DocumentBlanknessTests {
    private let task = UUID()
    private let scope = UUID()

    private func scan(session: String = "session", taskID: UUID? = nil, revision: UInt64 = 3,
                      creation: String = "create", scopeID: UUID? = nil, window: UInt32 = 72,
                      binding: UUID = UUID(), generation: UInt64 = 5, ref: Int = 7) -> DocumentBlankness.Scan {
        .init(origin: .init(sessionID: session, localTaskID: taskID ?? task, revision: revision,
                            creationID: creation, scopeID: scopeID ?? scope, windowID: window),
              binding: binding, generation: generation, fieldRef: ref)
    }

    @Test func freshRefIsBoundToTheNativeEditor() throws {
        let before = scan(generation: 4, ref: 2)
        let refusal = try #require(DocumentBlankness.Refusal(before: before, commandID: "edit",
                                                            result: .pictureChanged))
        #expect(refusal.matches(sessionID: "session", commandID: "edit"))
        #expect(!refusal.matches(sessionID: "other", commandID: "edit"))
        #expect(!refusal.matches(sessionID: "session", commandID: "other"))
        #expect(!refusal.matches(sessionID: nil, commandID: nil))
        let after = scan()
        let evidence = try #require(refusal.checked(in: after, sameEditorIsBlank: { true }))
        #expect(evidence.refusal.commandID == "edit")
        #expect(evidence.fresh == after)
        #expect(refusal.checked(in: scan(ref: 2), sameEditorIsBlank: { false }) == nil)
    }

    @Test func rejectStaleOrDifferentTargetsBeforeReadingEditor() throws {
        let before = scan(generation: 4)
        let refusal = try #require(DocumentBlankness.Refusal(before: before, commandID: "edit",
                                                            result: .pictureChanged))
        var reads = 0
        for other in [scan(session: "other"), scan(taskID: UUID()), scan(revision: 4),
                      scan(creation: "second"), scan(scopeID: UUID()), scan(window: 73),
                      scan(binding: before.binding), scan(generation: 4), scan(generation: 3)] {
            let result = refusal.checked(in: other) {
                reads += 1
                return true
            }
            #expect(result == nil)
        }
        #expect(reads == 0)
    }

    @Test func onlyCleanRefreshRefusalCanRequestEvidence() {
        let invalid: [DesktopResult] = [
            .refused("cancelled"), .failure("unknown", retryable: true), .dispatched("sent"),
            .success("done"), .inspection("verified"),
            .init(ok: false, verified: true, message: "", evidence: "", retryable: true, dispatchCertainty: .notSent),
            .init(ok: false, verified: false, message: "", evidence: "changed", retryable: true, dispatchCertainty: .notSent),
            .init(ok: false, verified: false, message: "", evidence: "", retryable: true,
                  partialChange: true, dispatchCertainty: .notSent),
            .init(ok: false, verified: false, message: "", evidence: "", retryable: true,
                  dispatchCertainty: .notSent, changeObserved: true)
        ]
        for result in invalid {
            #expect(DocumentBlankness.Refusal(before: scan(), commandID: "edit", result: result) == nil)
        }
        for before in [scan(window: 0), scan(creation: ""), scan(session: ""), scan(creation: "edit")] {
            #expect(DocumentBlankness.Refusal(before: before, commandID: "edit", result: .pictureChanged) == nil)
        }
    }
}
