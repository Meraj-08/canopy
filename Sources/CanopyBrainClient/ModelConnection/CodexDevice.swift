import Foundation

public enum CodexDevice {
    public static let page = "https://auth.openai.com/codex/device"
    public static let unavailable = "Codex is unavailable. In local tests it offered no shell, file, web or MCP tools, but it could send extra requests before Canopy could stop it."
    public static let disclosure = "Local tests showed no shell, file, web or MCP tools. Codex could still ask for input and send extra requests. OpenAI receives a test sentence, then your requests and any context you allow Canopy to share. OpenAI may charge extra credits. Canopy can’t count or cap those charges or check which tools OpenAI runs on its servers."

    struct Event: Decodable {
        let page, code, status, message: String?

        var displayCode: String? {
            guard page == CodexDevice.page, let code, (4...32).contains(code.utf8.count),
                  code.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || $0 == 45 })
            else { return nil }
            return code
        }
    }

    public struct Failure: Error, Sendable {
        public let message: String
    }

    public static func run(root: URL, logout: Bool,
                           show: @escaping @MainActor @Sendable (String) -> Void) async throws {
        let plan = try ModelConnectionService.runtimePlan(root: root)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: plan.executablePath)
        process.currentDirectoryURL = root
        process.arguments = ["-m", "canopy_brain.codex_device"]
        process.environment = PlannerProviderUtility.helperEnvironment(for: plan)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let control = input.fileHandleForWriting
        guard fcntl(control.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw ModelConnectionError.helperUnavailable }
        try process.run()
        defer { try? control.close() }
        try control.write(contentsOf: Data((logout ? "logout\n" : "login\n").utf8))
        try await withTaskCancellationHandler {
            for try await line in output.fileHandleForReading.bytes.lines {
                try Task.checkCancellation()
                let event = try JSONDecoder().decode(Event.self, from: Data(line.utf8))
                if !logout, let code = event.displayCode {
                    await show(code)
                    continue
                }
                switch event.status {
                case "signed_in" where !logout, "already_signed_in" where !logout: return
                case "removed" where logout: return
                case "host_refused":
                    throw Failure(message: (event.message ?? "Canopy stopped an unexpected connection.") +
                                  (logout ? " End the session in ChatGPT settings." : ""))
                case "local_only":
                    throw Failure(message: "Removed the sign-in from this Mac. End the session in ChatGPT settings.")
                case "tools_unverified":
                    throw Failure(message: "This Codex or macOS version hasn’t passed Canopy’s safety checks.")
                case "busy":
                    throw Failure(message: "Another Codex check is running. Try again when it finishes.")
                default: throw ModelConnectionError.helperUnavailable
                }
            }
            throw ModelConnectionError.helperUnavailable
        } onCancel: {
            try? control.close()
        }
    }
}
