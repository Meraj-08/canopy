import Foundation

public enum CodexDevice {
    public static let page = "https://auth.openai.com/codex/device"
    public static let unavailable = "Canopy couldn’t verify Codex on this Mac. Check the app and macOS versions."
    public static let disclosure = """
    OpenAI receives a test sentence, then your requests and any context you allow Canopy to share. \
    In local tests with a simulated account, Codex offered no tools. Canopy can’t see the signed-in tool list or which tools run on OpenAI’s servers. \
    Canopy stops Codex when it detects a tool call. In testing, extra requests sometimes went through before it stopped. OpenAI may charge extra credits. Canopy can’t count or cap those charges.
    """

    static func refusedAddress(_ message: String?) -> String {
        guard let message, message.wholeMatch(of: /Canopy stopped Codex at [A-Za-z0-9.-]{1,253}\./) != nil
        else { return "Canopy stopped an unexpected connection." }
        return message + " If your ChatGPT account requires a different address, Canopy can’t use it yet."
    }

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
                    throw Failure(message: refusedAddress(event.message) +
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
