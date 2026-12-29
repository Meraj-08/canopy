#if DEBUG
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct NativeTaskReferenceTests {
    @Test(arguments: ["current", "stop", "pause", "hold", "owner", "uuid", "consent", "task", "scope", "secure"])
    func executorLifecycle(_ change: String) throws {
        let window = SuppliedWindow()
        let scope = WindowCaptureScope(pid: 42, bundle: window.target.bundle, windowID: window.id,
                                       bounds: window.bounds, display: SuppliedWindow.display)
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit(startMonitor: { { true } })
        try #require(admitted)
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: gate)
        executor.generalActions = true
        executor.generalConsent = { window.permitted }
        let scan = DesktopObservation(bundleID: window.target.bundle, elements: [], scanStatus: "complete")
        executor.syntheticWindow = .init(target: window.target, scope: scope, observation: scan, readScope: { scope })
        _ = executor.observe(mediaRequirement: .axSufficient)
        let owner = UUID()
        let wire = """
        {"session":"s","type":"action.execute","data":{"cmd_id":"c","kind":"open","args":{},
        "reference_owner":{"owner":"\(owner)","task_id":"task","provider":"fixture"}}}
        """
        guard case .execute(let action) = BrainServerEvent.parse(jsonString: wire, expectedSession: "s")
        else { Issue.record("Action did not decode"); return }
        let failed = executor.issueReference(action, result: .failure("failed"), sharingCurrent: { true })
        #expect(failed == nil)
        let issued = executor.issueReference(action, result: .success("verified"), sharingCurrent: { true })
        let created = try #require(issued)
        executor.generalConsent = nil
        let request = """
        {"session":"s","type":"reference.resolve","data":{"cmd_id":"c","task_id":"task","provider":"fixture",
        "owner":"\(change == "owner" ? UUID() : owner)","challenge":"\(UUID())",
        "handle":"\(change == "uuid" ? UUID() : created.handle)"}}
        """
        #expect(BrainServerEvent.parse(jsonString: request, expectedSession: "reconnected") == nil)
        guard case .referenceRequest(let check) = BrainServerEvent.parse(jsonString: request, expectedSession: "s")
        else { Issue.record("Request did not decode"); return }
        switch change {
        case "stop": gate.revoke()
        case "pause": gate.pauseForCorrection()
        case "hold": _ = executor.holdCapture()
        case "consent": window.permitted = false
        case "task": executor.clearNewDocumentBinding()
        case "secure": executor.syntheticWindow?.sensitive = true
        case "scope": executor.syntheticWindow?.observation = .init(bundleID: window.target.bundle,
                                                                    elements: [], scanStatus: "complete")
        default: break
        }
        #expect(executor.consumeReference(check) == (change == "current"))
        #expect(!executor.consumeReference(check))
    }

    @Test func pythonWireContract() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("brain/tests/fixtures/native-reference.json")
        let fixture = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: NSDictionary])
        let data = try JSONSerialization.data(withJSONObject: fixture["resolve"]!)
        let request = try JSONDecoder().decode(ReferenceRequest.self, from: data)
        let scope = VolatileLiveScope(appID: "com.example.app", windowID: 15, taskID: request.task_id,
                                      scopeID: UUID(uuidString: "CCCCCCCC-CCCC-4CCC-CCCC-CCCCCCCCCCCC"),
                                      displayID: 1, provider: request.provider)
        let created = ReferenceCreation(owner: request.owner, command: request.cmd_id, scope: scope,
                                        handle: request.handle)
        let wire = try created.wire()
        #expect(wire as NSDictionary == fixture["created"])
        #expect(request.reply(valid: true) as NSDictionary == fixture["checked"])
    }

    @Test func expiresDuringRead() throws {
        let registry = NativeTaskReference()
        let start = ContinuousClock.now
        var now = start
        let owner = ReferenceOwner(owner: UUID(), task_id: "task", provider: "fixture")
        let scope = VolatileLiveScope(appID: "app", windowID: 1, taskID: "task", scopeID: UUID(),
                                      displayID: 2, provider: "fixture")
        let issued = registry.issue(owner, command: "c", scope: scope, now: start) {
            now += .seconds(60)
            return true
        }
        let created = try #require(issued)
        let request = ReferenceRequest(owner: owner.owner, task_id: "task", provider: "fixture",
                                       cmd_id: "c", challenge: UUID(), handle: created.handle)
        #expect(!registry.consume(request, now: { now }))
    }
}
#endif
