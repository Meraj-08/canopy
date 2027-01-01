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

    /// `goAhead` is asked right before Antigravity starts, because it opens the browser itself.
    public static func run(root: URL, goAhead: @escaping SignInGoAhead) async throws {
        let (status, data) = try await SignInHelper.run(["canopy_brain.agy_bridge", "login"], root: root, goAhead: goAhead)
        guard status != 0 else { return }
        if let reply = try? JSONDecoder().decode(Reply.self, from: data), let detail = reply.detail, !detail.isEmpty {
            throw Failure(message: detail)
        }
        throw Failure(message: "Google Antigravity sign-in did not finish. Try again.")
    }
}

/// Whether a company's sign-in may open the browser at this moment.
public typealias SignInGoAhead = @MainActor @Sendable () -> Bool

/// Runs a helper that starts a company's own tool. Cancelling stops the helper, and the helper stops the tool.
enum SignInHelper {
    private struct Line: Decodable { let code: String? }

    /// The helper writes `ready` once its own checks are done, then starts the login only after `go`.
    static func run(_ module: [String], root: URL, goAhead: @escaping SignInGoAhead) async throws -> (status: Int32, output: Data) {
        let plan = try ModelConnectionService.runtimePlan(root: root)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: plan.executablePath)
        process.currentDirectoryURL = root
        process.arguments = ["-m"] + module
        process.environment = PlannerProviderUtility.helperEnvironment(for: plan)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let control = input.fileHandleForWriting
        // A helper that already ended must not end Canopy too.
        guard fcntl(control.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw ModelConnectionError.helperUnavailable }
        // Set before launch: a refused sign-in can finish before the next line runs.
        let (ended, end) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in end.finish() }

        return try await withTaskCancellationHandler {
            try process.run()
            if Task.isCancelled { process.terminate() }
            // Detached, because a cancelled sign-in must still wait until the helper is gone.
            return await Task.detached {
                var last = Data()
                do {
                    for try await line in output.fileHandleForReading.bytes.lines {
                        let data = Data(line.utf8)
                        guard (try? JSONDecoder().decode(Line.self, from: data))?.code == "ready" else {
                            last = data
                            continue
                        }
                        if await goAhead() { try? control.write(contentsOf: Data("go\n".utf8)) }
                        // Without `go`, the closed input tells the helper to stop.
                        try? control.close()
                    }
                } catch { last = Data() }
                try? control.close()
                for await _ in ended {}
                return (process.terminationStatus, last)
            }.value
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
