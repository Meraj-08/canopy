import Foundation
import Testing
@testable import CanopyBrainClient

struct PartialChangeTests {
    @Test func onlyExplicitPartialReadbackCarriesAnInverse() throws {
        let note = "Partial placement recorded for undo."
        for result in [DesktopResult.failure(note), .failure(note, retryable: true), .success(note)] {
            #expect(result.wire(id: "a")["partial_change"] as? Bool == false)
        }
        let wire = DesktopResult.partialPlacement(note).wire(id: "p")
        #expect(JSONSerialization.isValidJSONObject(wire))
        #expect(wire["cmd_id"] as? String == "p")
        #expect(wire["partial_change"] as? Bool == true)
        for flag in ["ok", "verified", "retryable"] {
            #expect(wire[flag] as? Bool == false)
        }
    }
}
