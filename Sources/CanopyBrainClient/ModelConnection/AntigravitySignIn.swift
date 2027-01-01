import Foundation

/// Launches Antigravity's own sign-in.
/// Canopy never reads, copies, stores, or forwards any Google tokens, and preserves real HOME.
public enum AntigravitySignIn {
    public struct Failure: LocalizedError, Sendable {
        public let message: String
        public var errorDescription: String? { message }
    }

    private struct Reply: Decodable {
        let ok: Bool
        let code: String?
        let detail: String?
    }

    public static func run(root: URL) async throws {
        let (status, data) = try await SignInHelper.run(["canopy_brain.agy_bridge", "login"], root: root)
        guard status != 0 else { return }
        if let reply = try? JSONDecoder().decode(Reply.self, from: data), let detail = reply.detail, !detail.isEmpty {
            throw Failure(message: detail)
        }
        throw Failure(message: "Google Antigravity sign-in did not finish. Try again.")
    }
}

/// Runs a helper that starts a company's own tool. Cancelling stops the helper, and the helper stops the tool.
enum SignInHelper {
    static func run(_ module: [String], root: URL) async throws -> (status: Int32, output: Data) {
        let plan = try ModelConnectionService.runtimePlan(root: root)
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: plan.executablePath)
        process.currentDirectoryURL = root
        process.arguments = ["-m"] + module
        process.environment = PlannerProviderUtility.helperEnvironment(for: plan)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(status: Int32, output: Data), Error>) in
                // Set before launch: a refused sign-in can finish before the next line runs.
                process.terminationHandler = { proc in
                    continuation.resume(returning: (proc.terminationStatus, output.fileHandleForReading.readDataToEndOfFile()))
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
