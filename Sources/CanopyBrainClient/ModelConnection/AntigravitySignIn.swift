import Foundation

/// Launches Antigravity's own sign-in, safe Canopy disconnect, or shared-keyring sign-out.
/// Canopy never reads, copies, stores, or forwards any Google tokens, and preserves real HOME.
public enum AntigravitySignIn {
    public enum Action: String, Sendable {
        case login
        case disconnect
        case signOut = "logout"
    }

    public static let sharedKeyringWarning =
        "This also signs you out of the Antigravity app, its code editor and its command-line tool on this Mac."

    public struct Failure: LocalizedError, Sendable {
        public let message: String
        public var errorDescription: String? { message }
    }

    private struct Reply: Decodable {
        let ok: Bool
        let code: String?
        let detail: String?
    }

    public static func run(root: URL, action: Action) async throws {
        let plan = try ModelConnectionService.runtimePlan(root: root)
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: plan.executablePath)
        process.currentDirectoryURL = root
        process.arguments = ["-m", "canopy_brain.agy_bridge", action.rawValue]
        process.environment = PlannerProviderUtility.helperEnvironment(for: plan)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Set before launch: Disconnect can finish before the next line runs.
                process.terminationHandler = { proc in
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    if proc.terminationStatus == 0 {
                        continuation.resume()
                        return
                    }
                    if let reply = try? JSONDecoder().decode(Reply.self, from: data),
                       let detail = reply.detail, !detail.isEmpty {
                        continuation.resume(throwing: Failure(message: detail))
                    } else {
                        let fallback: String = switch action {
                        case .login: "Google Antigravity sign-in did not finish. Try again."
                        case .disconnect: "Couldn’t disconnect Antigravity in Canopy. Try again."
                        case .signOut: "Couldn’t sign out of Antigravity. Try again."
                        }
                        continuation.resume(throwing: Failure(message: fallback))
                    }
                }
                do {
                    try process.run()
                    if Task.isCancelled { process.terminate() }
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
