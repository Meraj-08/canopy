import Foundation

public enum CodexDevice {
    public static let page = "https://auth.openai.com/codex/device"
    public static let unavailable = "Canopy couldn’t verify Codex on this Mac. Check the app and macOS versions."
    public static let disclosure = """
    OpenAI receives a test sentence, then your requests and any context you allow Canopy to share. \
    Canopy turns off Codex’s own tools on this Mac and stops Codex if it asks for one. \
    Canopy can’t see the signed-in tool list or which tools run on OpenAI’s servers. \
    An answer may occasionally use one extra request. OpenAI may charge extra credits. \
    Canopy can’t count or cap those charges. Stop can’t undo a request already sent.
    """
    public static let unsupportedAddress = """
    Canopy can’t use this ChatGPT account yet. OpenAI runs it from an address Canopy hasn’t checked, \
    so Canopy stopped the connection. Nothing from your task was sent there. Choose another model, or sign out of this plan.
    """

    static func refusedAddress(_ message: String?) -> String {
        guard let message, message.wholeMatch(of: /Canopy stopped Codex at [A-Za-z0-9.-]{1,253}\./) != nil
        else { return "Canopy stopped an unexpected connection." }
        return message
    }

    /// `browser` opens OpenAI's own sign-in page, which returns to Codex on this Mac.
    /// `code` is for when the browser can't return here.
    public enum Method: Sendable { case browser, code }

    public enum Challenge: Equatable, Sendable { case page(URL), code(String) }

    struct Event: Decodable {
        let page, code, status, message: String?

        /// Checked here as well as in the helper: only OpenAI's page, and only back to this Mac.
        var browserPage: URL? {
            guard code == nil, let page, page.utf8.count <= 4096, let parts = URLComponents(string: page),
                  parts.scheme == "https", parts.host == "auth.openai.com", parts.path == "/oauth/authorize",
                  parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
                  let back = parts.queryItems?.filter({ $0.name == "redirect_uri" }), back.count == 1,
                  let target = back[0].value.flatMap(URLComponents.init(string:)), target.scheme == "http",
                  ["127.0.0.1", "localhost"].contains(target.host), target.port != nil,
                  target.user == nil, target.path == "/auth/callback"
            else { return nil }
            return parts.url
        }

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

    public static func run(root: URL, method: Method = .browser,
                           show: @escaping @MainActor @Sendable (Challenge) -> Void) async throws {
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
        let (ended, end) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in end.finish() }
        try process.run()
        let result: Result<Void, Error>
        do { result = .success(try await follow(output, control, method, show)) } catch { result = .failure(error) }
        try? control.close()
        // The helper still holds the plan's lock while it closes Codex. Return once it is gone, so
        // that Try again is never told Codex is busy. Detached, because a Stop must wait here too.
        await Task.detached {
            let deadline = Task {
                try await Task.sleep(for: .seconds(8))
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            for await _ in ended {}
            deadline.cancel()
        }.value
        try result.get()
    }

    private static func follow(_ output: Pipe, _ control: FileHandle, _ method: Method,
                               _ show: @escaping @MainActor @Sendable (Challenge) -> Void) async throws {
        try await withTaskCancellationHandler {
            try control.write(contentsOf: Data((method == .browser ? "browser\n" : "login\n").utf8))
            for try await line in output.fileHandleForReading.bytes.lines {
                try Task.checkCancellation()
                let event = try JSONDecoder().decode(Event.self, from: Data(line.utf8))
                if method == .code, let code = event.displayCode {
                    await show(.code(code))
                    continue
                }
                if method == .browser, let page = event.browserPage {
                    await show(.page(page))
                    continue
                }
                switch event.status {
                case "signed_in", "already_signed_in": return
                case "account_address_unsupported":
                    throw Failure(message: unsupportedAddress)
                case "host_refused":
                    throw Failure(message: refusedAddress(event.message))
                case "tools_unverified":
                    throw Failure(message: "This Codex or macOS version hasn’t passed Canopy’s safety checks.")
                case "busy":
                    throw Failure(message: "Another Codex check is running. Try again when it finishes.")
                case "auth_timeout":
                    throw Failure(message: "Sign-in took too long. Try again.")
                case "auth_failed":
                    throw Failure(message: "ChatGPT didn’t finish the sign-in. Try again.")
                default: throw ModelConnectionError.helperUnavailable
                }
            }
            try Task.checkCancellation()
            throw ModelConnectionError.helperUnavailable
        } onCancel: {
            try? control.close()
        }
    }
}
