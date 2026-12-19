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
        #expect(wire["dispatch_certainty"] as? String == DispatchCertainty.possiblySent.rawValue)
    }

    @Test func crossModeCertaintySeparatesRefusalInspectionPartialAndVerifiedEffects() {
        let refused = DesktopResult.refused("Target changed", refresh: true).wire(id: "session-a-1")
        let inspected = DesktopResult.inspection("AX tree read").wire(id: "guide-1")
        let partial = DesktopResult.partialPlacement("Moved before resize failed").wire(id: "bg-1")
        let verified = DesktopResult.success("AX readback matched").wire(id: "drive-1")

        #expect(refused["dispatch_certainty"] as? String == DispatchCertainty.notSent.rawValue)
        #expect(refused["partial_change"] as? Bool == false)
        #expect(refused["retryable"] as? Bool == true)

        #expect(inspected["ok"] as? Bool == true)
        #expect(inspected["verified"] as? Bool == true)
        #expect(inspected["dispatch_certainty"] as? String == DispatchCertainty.notSent.rawValue)
        #expect(inspected["partial_change"] as? Bool == false)

        #expect(partial["ok"] as? Bool == false)
        #expect(partial["verified"] as? Bool == false)
        #expect(partial["retryable"] as? Bool == false)
        #expect(partial["partial_change"] as? Bool == true)
        #expect(partial["dispatch_certainty"] as? String == DispatchCertainty.possiblySent.rawValue)

        #expect(verified["ok"] as? Bool == true)
        #expect(verified["verified"] as? Bool == true)
        #expect(verified["partial_change"] as? Bool == false)
        #expect(verified["dispatch_certainty"] as? String == DispatchCertainty.observedEffect.rawValue)
    }
}
