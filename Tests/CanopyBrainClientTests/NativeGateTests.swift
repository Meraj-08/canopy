import CryptoKit
import Foundation
import Testing
@testable import CanopyBrainClient

/// The checks a safety gate must not lose without a failing test.
@Suite("Native gate", .serialized)
@MainActor
struct NativeGateTests {
    // MARK: - The route check inside `execute`

    private static let refusal = "Unsupported action or protected target."

    private func signed(_ kind: String, args: [String: Any], bundle: String,
                        alterAfterSigning: [String: Any]? = nil,
                        now: Double = Date().timeIntervalSince1970.rounded(.down)) throws -> DesktopAction {
        func hmac(_ data: Data) -> String {
            HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: Data("token".utf8)))
                .map { String(format: "%02x", $0) }.joined()
        }
        let expires = now + 8
        let payload = ["permit", "ss", "c", bundle, "1", String(format: "%.3f", expires)].joined(separator: "|")
        let signature = hmac(Data(payload.utf8))
        func decode(_ proof: String, using fields: [String: Any]) throws -> DesktopAction {
            try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: [
                "kind": kind, "cmd_id": "c", "args": fields, "action_proof": proof,
                "permit": ["session_id": "ss", "permit_id": "permit", "cmd_id": "c", "target_app": bundle,
                           "issued_at": now, "expires_at": expires, "frame_seq": 1, "signature": signature],
            ]))
        }
        let proof = try hmac(decode("", using: args).signedContent(signature: signature))
        return try decode(proof, using: alterAfterSigning ?? args)
    }

    @Test func changedRepeatIndexFailsBeforePermitConsumption() throws {
        let bundle = "com.example.fixture"
        let now = Date().timeIntervalSince1970.rounded(.down)
        let original = ["repeat_index": 2, "repeat_total": 3]
        let altered = try signed("ax_press", args: original, bundle: bundle,
                                 alterAfterSigning: ["repeat_index": 3, "repeat_total": 3], now: now)
        let valid = try signed("ax_press", args: original, bundle: bundle, now: now)
        var guardState = LocalPermitGuard()
        func accepts(_ command: DesktopAction) -> Bool {
            guardState.authorize(command, ownerToken: "token", sessionID: "ss", bundleID: bundle,
                                 now: Date().timeIntervalSince1970)
        }
        #expect(!accepts(altered))
        #expect(accepts(valid))
        #expect(!accepts(valid))
    }

    /// The isolated broker uses a synthetic target and never connects to AX.
    private func execute(_ kind: String, args: [String: Any], general: Bool) async throws -> DesktopResult {
        let folder = FileManager.default.temporaryDirectory.appending(path: "canopy-gate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let broker = try ExecutionBroker(directory: folder)
        guard case .accepted(let grant) = try broker.admit(caller: "test", request: "r", body: "b") else {
            throw ExecutionBroker.Failure.unavailable
        }
        let authority = LiveExecutionAuthority(mode: .background)
        let admitted = authority.admit(startMonitor: { nil })
        try #require(admitted)
        let executor = DesktopActionExecutor(ownerToken: "token", authority: authority)
        executor.isolatedBroker = broker
        executor.generalActions = general
        let action = try signed(kind, args: args, bundle: "com.example.fixture")
        return await executor.execute(action, sessionID: "ss", mode: .background, grant: grant)
    }

    @Test func olderClientCannotTypeThroughExecute() async throws {
        let result = try await execute("type", args: ["text": "Hello"], general: false)
        #expect(!result.ok)
        #expect(result.message == Self.refusal)
        #expect(result.dispatchCertainty == .notSent)
    }

    @Test(arguments: [true, false]) func unknownCommandsStopAtTheRoute(general: Bool) async throws {
        #expect(try await execute("paste_everything", args: [:], general: general).message == Self.refusal)
    }

    /// Shows that the test above reaches the route check and not an earlier one.
    @Test func generalSessionGetsPastTheRouteToTheMissingWindow() async throws {
        let result = try await execute("type", args: ["text": "Hello"], general: true)
        #expect(!result.ok)
        #expect(result.message == "Window or Accessibility unavailable")
    }

    // MARK: - A dialog that appears after the observation

    /// Before the dialog appeared the layer was nil. The press is refused only
    /// if the recheck now returns something else or an incomplete result.
    private func notices(_ graph: [String: [String]], focus: [String] = ["window/Tab", "window"],
                         attached: [String] = []) -> Bool {
        let now = AXActiveLayer.recheck("window", focusPath: focus, attached: attached,
                                        children: { node, _ in (graph[node] ?? [], .complete) },
                                        isTransient: { $0.hasSuffix("dialog") }, visible: { _ in true },
                                        contains: { $1.hasPrefix($0 + "/") })
        return now.0 != nil || now.1 != .complete
    }

    @Test func unchangedWindowStaysUsable() {
        #expect(!notices(["window": ["window/Tab", "window/group"], "window/group": ["window/group/text"]]))
    }

    @Test func lateSheetIsNoticed() {
        #expect(notices(["window": ["window/Tab"]], attached: ["window/dialog"]))
    }

    @Test func lateDirectDialogIsNoticed() {
        #expect(notices(["window": ["window/Tab", "window/dialog"]]))
    }

    @Test func lateNestedDialogWithFocusIsNoticed() {
        #expect(notices(["window": ["window/Tab", "window/group"], "window/group": ["window/group/dialog"]],
                        focus: ["window/group/dialog/OK", "window/group/dialog", "window/group", "window"]))
    }

    /// `observe` finds this dialog by scanning the whole window. The recheck must too.
    @Test func lateNestedDialogWithoutFocusIsNoticed() {
        #expect(notices(["window": ["window/Tab", "window/group"], "window/group": ["window/group/dialog"]]))
    }

    @Test func partialLayerChecksBlock() {
        for status in [AXScanStatus.unavailable, .truncated] {
            let result = AXActiveLayer.recheck(0, focusPath: [], attached: [],
                children: { node, _ in node == 0 ? ([1], .complete) : ([], status) },
                isTransient: { _ in false }, visible: { _ in true }, contains: { _, _ in false })
            #expect(result.1 == status)
        }
        var budget = true
        let timed = AXActiveLayer.recheck(0, focusPath: [], attached: [], withinBudget: { budget },
            children: { _, _ in ([], .complete) }, isTransient: { _ in budget = false; return false },
            visible: { _ in true }, contains: { _, _ in false })
        #expect(timed.1 == .truncated)
    }

    @Test func largeWindowRecheckCost() {
        // Compare routing + final write on the same tree. No AX IPC in this fixture.
        var visits = 0
        func children(_ node: Int) -> [Int] {
            visits += 1
            return [2 * node + 1, 2 * node + 2].filter { $0 < 400 }
        }
        func measure(_ check: () -> Bool) -> Duration {
            let start = ContinuousClock.now
            for _ in 0..<100 {
                let allowed = check() && check()
                #expect(allowed)
            }
            return start.duration(to: .now) / 100
        }
        let old = measure {
            let direct = children(0).filter { $0 == 400 }
            return AXActiveLayer.select(direct, contains: { _, _ in false }).1 == .complete
        }
        #expect(visits == 200)
        visits = 0
        let new = measure {
            let result = AXActiveLayer.recheck(0, focusPath: [], attached: [], limit: 400,
                children: { node, _ in (children(node), .complete) },
                isTransient: { $0 == 400 }, visible: { _ in true }, contains: { _, _ in false })
            return result.1 == .complete && result.0 == nil
        }
        #expect(visits == 80_000)
        print("400-node fixture per action before", old, "after", new, "added", new - old)
    }
}
