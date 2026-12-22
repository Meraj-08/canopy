// Built with the production client by smoke-live.py. It opens no app, reads no window, sends no
// input and needs no macOS permission. Live checks go through Canopy.app itself.
import Foundation

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@main
private enum ProtocolSmoke {
    private static let bundle = "com.apple.TextEdit"
    private static let cases = [
        "protocol-en": ("type Canopy", "Canopy"),
        "protocol-hi": ("लिखो नमस्ते", "नमस्ते"),
    ]

    static func main() async {
        do {
            guard CommandLine.arguments.count == 3,
                  let port = UInt16(CommandLine.arguments[1]),
                  let url = URL(string: "ws://127.0.0.1:\(port)/v1/session"),
                  let (request, payload) = cases[CommandLine.arguments[2]],
                  let token = ProcessInfo.processInfo.environment["CANOPY_OWNER_TOKEN"], !token.isEmpty
            else { throw Failure("Start via scripts/smoke-live.py --protocol-only") }
            let gate = LiveExecutionAuthority(mode: .background)
            guard gate.admit(detector: nil) else { throw Failure("No authority") }
            let client = BrainConnection(url: url, ownerToken: token, authority: gate)
            try await client.connect(mode: .background, targetApp: bundle, driveConsent: false)
            try await run(client, token: token, request: request, payload: payload)
            await client.stopAndDisconnect()
        } catch {
            print("Protocol smoke failed: \(error)")
            exit(1)
        }
    }

    /// Checks the permit and withholds evidence: the brain must then report the task as unverified.
    private static func run(_ client: BrainConnection, token: String, request: String, payload: String) async throws {
        let stream = await client.eventStream()
        var events = stream.makeAsyncIterator()
        guard case .sessionCreated(let sessionID) = await events.next() else {
            throw Failure("Missing authenticated handshake")
        }
        let field = AXElementSnapshot(ref: 1, role: "AXTextArea", label: "Test", frame: [0, 0, 100, 100], focused: true)
        try await client.sendAXElements([field], activeApp: bundle)
        try await client.sendTextRequest(request)
        var dispatched = false
        while let event = await events.next() {
            switch event.lifecycleEvent {
            case .execute(let action):
                guard !dispatched, action.permit?.targetApp == bundle, action.kind == "type",
                      action.args.text == payload else { throw Failure("Unexpected dispatch") }
                dispatched = true
                var permits = LocalPermitGuard()
                guard permits.authorize(action, ownerToken: token, sessionID: sessionID,
                                        bundleID: bundle, now: Date().timeIntervalSince1970)
                else { throw Failure("Invalid dispatch permit") }
                try await client.sendActionResult(id: action.id, result: DesktopResult(
                    ok: true, verified: false, message: "No evidence", evidence: "", retryable: false))
            case .taskUpdated(let status, let summary):
                guard dispatched, status == "unverified" else {
                    throw Failure("Unexpected task outcome: \(status) \(summary)")
                }
                print("PASS: \(request) → \(status) (protocol only)")
                return
            case .error(let detail): throw Failure(detail)
            case .disconnected: throw Failure("Client disconnected")
            default: continue
            }
        }
        throw Failure("Stream ended early")
    }
}
