import Foundation

/// A company's own app that the user installed. Signing in to it never connects a Canopy model.
public enum ClientApp: String, CaseIterable, Identifiable, Sendable {
    case claudeCode = "claude-code", grokBuild = "grok-build"
    public var id: String { rawValue }
}

/// Asks the app itself about its sign-in, or starts the app's own sign-in.
/// The helper returns only these facts. Canopy never receives an address, a code or a token.
public enum ClientSignIn {
    public enum Action: String, Sendable { case status, login }

    public struct Report: Decodable, Equatable, Sendable {
        public enum Code: String, Sendable {
            case signedIn = "signed_in", signedOut = "signed_out", notInstalled = "not_installed"
            case loginFailed = "login_failed", timeout, cancelled, unknown
        }

        public let code: Code
        /// Claude Code's own name for the plan, such as "max".
        public let plan: String?

        private enum CodingKeys: String, CodingKey { case code, plan }

        public init(_ code: Code, plan: String? = nil) {
            self.code = code
            self.plan = plan
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            // An answer this version doesn't know must never count as signed in.
            code = Code(rawValue: try values.decode(String.self, forKey: .code)) ?? .unknown
            plan = try values.decodeIfPresent(String.self, forKey: .plan)
        }
    }

    /// A login asks the app first. Only if it is signed out, and `goAhead` then agrees, does the app's own login start.
    public static func run(_ action: Action, _ app: ClientApp, root: URL, goAhead: @escaping SignInGoAhead) async throws -> Report {
        let result = try await SignInHelper.run(["canopy_brain.client_sign_in", action.rawValue, app.rawValue], root: root, goAhead: goAhead)
        return (try? JSONDecoder().decode(Report.self, from: result.output)) ?? Report(.unknown)
    }
}
