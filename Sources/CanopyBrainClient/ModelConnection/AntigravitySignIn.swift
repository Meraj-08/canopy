import Foundation

/// Launches Antigravity's own sign-in (or sign-out) inside Canopy's isolated Antigravity profile.
/// Canopy never reads, copies, stores, or forwards any Google tokens.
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

    public static func run(root: URL, logout: Bool = false) async throws {
        let plan = try ModelConnectionService.runtimePlan(root: root)
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: plan.executablePath)
        process.currentDirectoryURL = root
        process.arguments = ["-m", "canopy_brain.agy_bridge", logout ? "logout" : "login"]
        process.environment = PlannerProviderUtility.helperEnvironment(for: plan)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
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
                        continuation.resume(throwing: Failure(
                            message: "Google Antigravity sign-in did not finish. Try again."
                        ))
                    }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
