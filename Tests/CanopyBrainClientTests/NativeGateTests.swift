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

    private func signed(_ kind: String, args: [String: Any], bundle: String) throws -> DesktopAction {
        func hmac(_ data: Data) -> String {
            HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: Data("token".utf8)))
                .map { String(format: "%02x", $0) }.joined()
        }
        let now = Date().timeIntervalSince1970.rounded(.down), expires = now + 8
        let payload = ["permit", "ss", "c", bundle, "1", String(format: "%.3f", expires)].joined(separator: "|")
        let signature = hmac(Data(payload.utf8))
        func decode(_ proof: String) throws -> DesktopAction {
            try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: [
                "kind": kind, "cmd_id": "c", "args": args, "action_proof": proof,
                "permit": ["session_id": "ss", "permit_id": "permit", "cmd_id": "c", "target_app": bundle,
                           "issued_at": now, "expires_at": expires, "frame_seq": 1, "signature": signature],
            ]))
        }
        return try decode(hmac(decode("").signedContent(signature: signature)))
    }

    /// Runs the real `execute` with its own broker and journal. The Dock has no
    /// focused window, so nothing could be written even without the check.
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
        _ = executor.observe(bundleID: "com.apple.dock")
        let target = try #require(executor.observedTarget)
        try #require(target.window == nil)
        let action = try signed(kind, args: args, bundle: target.bundle)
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
                                        children: { (graph[$0] ?? [], .complete) },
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
}
