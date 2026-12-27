import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

struct LocalPlannerTests {
    private let models = ["ollama:demo:1b", "lmstudio:backup", "vllm:other"]
    private let capability = "realtime.local.planner.v1"

    private func client(host: String = "127.0.0.1", token: String? = BrainProcessManager.generateOwnerToken()) throws -> BrainConnection {
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit(startMonitor: { { true } })
        try #require(admitted)
        return BrainConnection(url: try #require(URL(string: "ws://\(host):9/v1/session")), ownerToken: token, authority: gate)
    }

    @Test func actualSessionCreateKeepsGrantsSeparate() throws {
        let brain = try client()
        for enabled in [true, false] {
            let payload = try brain.sessionCreatePayload(
                mode: .drive, driveConsent: true, reportTaskStarts: true, refreshVoice: true,
                lessons: true, visualReview: true, generalActions: true, localOnly: false,
                integrationMode: .canopyUsesPlanner, expectedProviders: models, trackReservations: true,
                localPlanner: enabled)
            let bytes = try JSONSerialization.data(withJSONObject: payload)
            let data = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let capabilities = try #require(data["capabilities"] as? [String])
            #expect(capabilities.contains(capability) == enabled)
            #expect(data["local_planner_consent"] as? Bool == (enabled ? true : nil))
            #expect(!capabilities.contains("planner.model.switch"))
            #expect(capabilities.contains("planner.model.active") == !enabled)
            #expect(!capabilities.contains(LiveView.capability) && data["live_consent"] == nil)
            #expect(data["screen_authorized"] as? Bool == false && data["mic_authorized"] as? Bool == false)
            #expect(data["owner_proof"] != nil && data["owner_token"] == nil)
            for required in ["task.started", "capture.invalidation", "act.general.v1", "permits.hmac", "budget.reserve.v1"] {
                #expect(capabilities.contains(required))
            }
        }
        let hosted = try brain.sessionCreatePayload(
            mode: .drive, driveConsent: true, reportTaskStarts: true, generalActions: true,
            localOnly: false, integrationMode: .canopyUsesPlanner, expectedProviders: ["openai:example"],
            trackReservations: true, liveView: true)
        #expect(hosted["live_consent"] as? Bool == true && hosted["local_planner_consent"] == nil)
        #expect((hosted["capabilities"] as? [String])?.contains(capability) == false)
    }

    @Test func ineligibleRequestsFailBeforeOpeningASocket() throws {
        func rejected(_ brain: BrainConnection, mode: BrainExecutionMode = .drive, drive: Bool = true,
                      approvals: Bool = true, starts: Bool = true, general: Bool = true, external: Bool = false,
                      providers: [String] = ["ollama:demo"], hint: Bool = false, live: Bool = false) {
            #expect(throws: BrainProtocolError.self) {
                _ = try brain.sessionCreatePayload(
                    mode: mode, driveConsent: drive, confirmations: approvals, reportTaskStarts: starts,
                    generalActions: general, integrationMode: external ? .externalAgentUsesCanopy : .canopyUsesPlanner,
                    expectedProviders: providers, writtenHintOnly: hint, liveView: live, localPlanner: true)
            }
        }
        let brain = try client()
        for mode in BrainExecutionMode.allCases where mode != .drive { rejected(brain, mode: mode) }
        for specs in [[], ["openai:a"], ["ollama:a", "openai:b"], ["vllm:demo-Cloud"], ["lmstudio:"], ["fake:a"]] {
            rejected(brain, providers: specs)
        }
        rejected(brain, drive: false)
        rejected(brain, approvals: false)
        rejected(brain, starts: false)
        rejected(brain, general: false)
        rejected(brain, external: true)
        rejected(brain, hint: true)
        rejected(brain, live: true)
        rejected(try client(host: "remote.invalid"))
        rejected(try client(token: nil))
        rejected(try client(token: "short"))
        brain.authority?.revoke()
        rejected(brain)
    }

    @Test func negotiationCannotDowngradeOrChangeRoutes() throws {
        let reply = [capability, "capture.invalidation"]
        let data = ["integration_mode": BrainIntegrationMode.canopyUsesPlanner.rawValue]
        try BrainConnection.validateLocalPlanner(requested: true, general: true, capabilities: reply, data: data)
        func refused(_ capabilities: [String], requested: Bool = true, general: Bool = true, extra: [String: String] = [:]) {
            #expect(throws: BrainProtocolError.self) {
                try BrainConnection.validateLocalPlanner(requested: requested, general: general, capabilities: capabilities,
                                                         data: data.merging(extra) { _, new in new })
            }
        }
        refused([])
        refused([capability])
        refused(reply, requested: false)
        refused(reply, general: false)
        refused(reply + ["planner.model.switch"])
        refused(reply + [LiveView.capability])
        refused(reply, extra: ["live_provider": LiveView.provider])
        refused(reply, extra: ["checker_company": "unknown"])
        refused(reply, extra: ["integration_mode": BrainIntegrationMode.externalAgentUsesCanopy.rawValue])
    }

    @MainActor @Test func openCanStartFromAppIdentityWithoutAWindow() throws {
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: LiveExecutionAuthority(mode: .drive))
        let target = try #require(DesktopTarget(pid: 42, bundle: "com.example.editor", window: nil))
        let identity = DesktopObservation(bundleID: target.bundle, elements: [], scanStatus: "unavailable")
        let sent = try #require(executor.localPlannerAXObservation(identity, target: target, windowShared: false))
        #expect(sent.bundleID == target.bundle && sent.elements.isEmpty && sent.scanStatus == "unavailable")
        #expect(executor.currentCaptureBinding.windowID == nil && executor.currentCaptureBinding.displayID == nil)
        #expect(executor.localPlannerAXObservation(identity, target: target, windowShared: true) == nil)
        executor.holdCapture()
        #expect(executor.localPlannerAXObservation(identity, target: target, windowShared: false) == nil)
        executor.revokeCaptureScope()
        executor.releaseCaptureHold()
        #expect(executor.localPlannerAXObservation(identity, target: target, windowShared: false) == nil)
    }

    #if DEBUG
    @MainActor @Test func minimizeLastWindowDropsPreviousBindingAndControlsOnlyWithProof() throws {
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: LiveExecutionAuthority(mode: .drive))
        let target = try #require(DesktopTarget(pid: 42, bundle: "com.example.editor",
                                                window: AXUIElementCreateApplication(42)))
        let scope = WindowCaptureScope(pid: target.pid, bundle: target.bundle, windowID: 12,
                                       bounds: CGRect(x: 0, y: 0, width: 300, height: 200),
                                       display: DisplayGeometry(id: 4, widthPt: 1000, heightPt: 800, scale: 2))
        let previous = executor.bindObservationScope(scope)
        let button = AXElementSnapshot(ref: 1, role: "AXButton", label: "Title", frame: [10, 10, 20, 20])
        executor.syntheticWindow = .init(target: target, scope: scope,
                                         observation: .init(bundleID: target.bundle, elements: [button], layer: "AXSheet"))
        let fresh = try #require(executor.observe(matching: target, allowWindowChange: true))
        func check(minimized: Bool?) -> DesktopObservation? {
            executor.localPlannerAXObservation(fresh, target: target, windowShared: false,
                                               resolving: { _ in nil }, minimized: { _ in minimized })
        }
        #expect(check(minimized: false) == nil)
        #expect(check(minimized: nil) == nil)
        let sent = try #require(check(minimized: true))
        #expect(sent.bundleID == target.bundle && sent.scopeID != fresh.scopeID)
        #expect(sent.elements.isEmpty && sent.scanStatus == "unavailable" && sent.layer == nil)
        let binding = executor.currentCaptureBinding
        #expect(binding.captureGeneration > previous && binding.windowID == nil)
        #expect(binding.displayID == nil && binding.windowBounds == nil && binding.mediaRequirement == .axSufficient)
    }
    #endif

    @MainActor @Test func freshAXBindingNeedsOneVerifiedWindowAndNeverClearsAHold() throws {
        let executor = DesktopActionExecutor(ownerToken: BrainProcessManager.generateOwnerToken(),
                                             authority: LiveExecutionAuthority(mode: .drive))
        let display = DisplayGeometry(id: 4, widthPt: 1000, heightPt: 800, scale: 2)
        let scope = WindowCaptureScope(pid: 42, bundle: "com.example.editor",
                                       bounds: CGRect(x: 0, y: 0, width: 300, height: 200), display: display)
        let resolved = WindowCaptureScope(pid: scope.pid, bundle: scope.bundle, windowID: 12,
                                          bounds: scope.bounds, display: display)
        let target = try #require(DesktopTarget(pid: scope.pid, bundle: scope.bundle,
                                                window: AXUIElementCreateApplication(scope.pid)))
        let observation = DesktopObservation(bundleID: target.bundle, elements: [])
        func check(_ match: WindowCaptureScope?) -> DesktopObservation? {
            executor.localPlannerAXObservation(observation, target: target, windowShared: false,
                                               resolving: { _ in match }, minimized: { _ in false })
        }
        executor.bindObservationScope(scope)
        #expect(check(nil) == nil)
        #expect(check(resolved)?.scopeID == observation.scopeID)
        let binding = executor.currentCaptureBinding
        #expect(binding.windowID == 12 && binding.displayID == 4 && binding.mediaRequirement == .axSufficient)
        executor.holdCapture()
        #expect(check(resolved) == nil)
        #expect(executor.currentCaptureBinding.isHeld)
        executor.revokeCaptureScope()
        #expect(check(resolved) == nil)
        #expect(executor.currentCaptureBinding.isRevoked)
    }
}
