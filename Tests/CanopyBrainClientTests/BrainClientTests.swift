import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

struct BrainClientTests {
    @Test func progressIsScopedAndNonterminal() throws {
        let wire = #"{"type":"task.progress","session":"a","data":{"id":"AABBCCDD-0000-1111-2222-123456789012","steps":[{"request":"Open Notes","condition":"Notes frontmost","state":"sent","done":false}]}}"#
        #expect(BrainServerEvent.parse(jsonString: wire, expectedSession: "b") == nil)
        #expect(BrainServerEvent.parse(jsonString: wire.replacingOccurrences(of: "AABBCCDD", with: "invalid")) == nil)
        guard case .taskProgress(_, let steps) = BrainServerEvent.parse(jsonString: wire, expectedSession: "a")
        else { Issue.record("Expected progress"); return }
        #expect(steps.first?.done == false)
        #expect(steps.first?.state == "sent")
        #expect(steps.first?.condition == "Notes frontmost")
    }

    @Test func binaryMediaFrameRoundtrip() throws {
        let payload = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02])
        let frame = BinaryMediaFrame(kind: .screenFrame, timestamp: 1700000000.25, seq: 99, payload: payload)
        let encoded = frame.encode()
        #expect(encoded.count == BinaryMediaFrame.headerByteCount + payload.count)
        let decoded = try BinaryMediaFrame.decode(encoded)
        #expect(decoded == frame)
    }

    @Test func ownerProofVerification() {
        let proof = OwnerProof.sign(token: "canopy-secret", nonce: "nonce-12345")
        #expect(proof.count == 64)
        #expect(OwnerProof.verify(token: "canopy-secret", nonce: "nonce-12345", proof: proof))
        #expect(!OwnerProof.verify(token: "wrong-secret", nonce: "nonce-12345", proof: proof))
    }

    @Test func secureFieldNeverRetainsValue() {
        let secure = AXElementSnapshot(ref: 1, role: "AXSecureTextField", label: "Password", frame: [0, 0, 120, 24], secure: true, value: "s3cr3t")
        #expect(secure.value == nil)
        let normal = AXElementSnapshot(ref: 2, role: "AXTextField", label: "Search", frame: [0, 0, 120, 24], secure: false, value: "Jev")
        #expect(normal.value == "Jev")
    }

    @Test func frameGateDropsStaticFramesAndAdvancesOnChange() {
        var gate = FrameGate(diffThreshold: 0.05, minIntervalSeconds: 0.2)
        let flat = Array(repeating: UInt8(100), count: 64)
        let s1 = gate.evaluate(sample: flat, timestamp: 1.0)
        let s2 = gate.evaluate(sample: Array(repeating: UInt8(250), count: 64), timestamp: 1.1)
        let s3 = gate.evaluate(sample: flat, timestamp: 1.5)
        let s4 = gate.evaluate(sample: Array(repeating: UInt8(220), count: 64), timestamp: 1.6)
        #expect(s1 == 1)
        #expect(s2 == nil)
        #expect(s3 == nil)
        #expect(s4 == 2)
    }

    @Test func killSwitchDoubleEscAndPermitReplayGuard() {
        var ks = KillSwitchMonitor(windowSeconds: 1.0)
        let e1 = ks.registerEscape(at: 10.0)
        let e2 = ks.registerEscape(at: 10.6)
        let e3 = ks.registerEscape(at: 12.5)
        #expect(!e1)
        #expect(e2)
        #expect(!e3)

        var guarder = LocalPermitGuard()
        let permit = DispatchPermitToken(
            permitID: "p1", sessionID: "s1", cmdID: "0001",
            targetApp: "Notes", frameSeq: 3, issuedAt: 100, expiresAt: 115, signature: "abc"
        )
        let first = guarder.verifyAndConsume(permit, expectedTarget: "Notes", now: 102)
        let second = guarder.verifyAndConsume(permit, expectedTarget: "Notes", now: 103)
        if case .success = first {} else { Issue.record("First permit consumption should succeed") }
        if case .failure(.replayed) = second {} else { Issue.record("Replayed permit must fail") }
    }

    @Test func windowUndoStack() {
        var stack = WindowUndoStack(maxDepth: 2)
        let r1 = CGRect(x: 0, y: 0, width: 600, height: 500)
        let r2 = CGRect(x: 100, y: 50, width: 700, height: 600)
        stack.push(WindowUndoSnapshot(appName: "Safari", previousFrame: r1, timestamp: 1))
        stack.push(WindowUndoSnapshot(appName: "Notes", previousFrame: r2, timestamp: 2))
        let firstPop = stack.pop()
        let secondPop = stack.pop()
        let thirdPop = stack.pop()
        #expect(firstPop?.appName == "Notes")
        #expect(secondPop?.previousFrame == r1)
        #expect(thirdPop == nil)
    }
}
