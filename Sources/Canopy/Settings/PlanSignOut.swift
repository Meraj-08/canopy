import CanopyBrainClient

/// Why a plan action did not finish, in words made for the screen.
struct PlanProblem: Error, Equatable {
    let message: String
}

/// Disconnect stops Canopy using a plan. Sign out also ends the sign-in on this Mac.
extension ModelAccountCheck {
    static let all: [ModelAccountCheck] = [.codex, .antigravity, .grok]

    init?(company: String) {
        guard let plan = Self.all.first(where: { $0.recipient == company }) else { return nil }
        self = plan
    }

    var toolName: String {
        switch self {
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .grok: "Grok"
        }
    }

    /// The tool's own folder inside Canopy's Application Support folder.
    var folderName: String { toolName }

    /// Antigravity keeps one sign-in in the Mac's keychain for all its apps. The others
    /// sign in separately for Canopy, inside `folderName`.
    var sharesSignIn: Bool { self == .antigravity }

    /// What Disconnect removes. The sign-in itself always stays.
    var disconnectedItems: [String] {
        sharesSignIn ? ["gemini", "app-data", "work", "tmp", "home"] : []
    }

    var signOutWarning: String {
        sharesSignIn
            ? "Signing out of Antigravity also signs out the Antigravity app, IDE, and command line on this Mac. To stop only Canopy, use Disconnect."
            : "This removes Canopy’s own \(toolName) sign-in from this Mac. \(toolName) outside Canopy stays signed in."
    }

    var disconnectedMessage: String {
        sharesSignIn
            ? "Canopy no longer uses Antigravity. The Antigravity app, IDE, and command line stay signed in."
            : "Canopy no longer uses \(toolName). Its sign-in is kept until you sign out."
    }

    /// What to say once Canopy's own files are gone. Only `signed_out` means the company confirmed it.
    func signOutMessage(code: String?, problem: String?, removed: Int) -> String {
        if code == "signed_out" { return signedOutMessage }
        guard code == "local_only" || removed > 0 else { return "Canopy has no \(toolName) sign-in of its own to remove." }
        if code == "local_only", let problem { return problem }
        let settings = self == .codex ? "ChatGPT settings" : "your \(recipient) account settings"
        return "Removed Canopy’s \(toolName) sign-in from this Mac, but \(recipient) didn’t confirm the sign-out. End the session in \(settings)."
    }

    /// Why a shared sign-in may still be there. Canopy says "still signed in" only when the tool never ran.
    func signOutFailure(code: String?, problem: String?) -> String {
        switch code {
        case "busy":
            "\(toolName) is busy, so Canopy didn’t sign out. You’re still signed in on this Mac. Try again when it finishes."
        case "not_installed":
            problem ?? "\(toolName) is not installed, so Canopy can’t sign out of it."
        default:
            "Canopy couldn’t confirm the \(toolName) sign-out. You may still be signed in on this Mac. Try again."
        }
    }

    var signedOutMessage: String {
        "Signed out of \(toolName)\(sharesSignIn ? " on this Mac" : " in Canopy"). To end sessions on other devices, use your \(recipient) account settings."
    }
}
