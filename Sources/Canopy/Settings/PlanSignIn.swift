import AppKit
import CanopyBrainClient
import SwiftUI

/// Where a plan's sign-in is. The plan's own tool signs in; Canopy only waits for it.
enum SignInStage: Equatable, Sendable {
    /// Asking the company about the account. Nothing else is sent.
    case checking
    case opening
    /// The page to open again. Nil when the tool opened the page itself.
    case browser(URL?)
    /// The code is in its own window.
    case code
    /// The user asks the code window to open the company's page. Never shown as a stage.
    case codePage

    func words(_ company: String) -> String {
        switch self {
        case .checking: "Checking your \(company) account…"
        case .opening: "Opening \(company)’s sign-in page…"
        case .browser: "Finish signing in to \(company) in your browser. This updates by itself."
        case .code, .codePage: "Enter the code from Canopy’s sign-in window on \(company)’s page."
        }
    }
}

enum PlanSignIn {
    /// Reports a stage. False means that nothing may open now, and the sign-in is being stopped.
    typealias Progress = @MainActor @Sendable (SignInStage) -> Bool

    static func codex(root: URL, withCode: Bool, open: @escaping @MainActor @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) },
                      progress: @escaping Progress) async throws {
        guard !withCode else {
            guard await progress(.code) else { throw CancellationError() }
            return try await CodexSignIn().run(root: root) { progress(.codePage) }
        }
        try await CodexDevice.run(root: root) { challenge in
            guard case .page(let url) = challenge else { return }
            // The page can arrive late. Ask before opening it over a task or live session.
            guard progress(.browser(url)) else { return }
            // If no browser opened, the row still offers the page and a code.
            _ = open(url)
        }
    }

    static func unavailable(_ plan: ModelAccountCheck) -> String? {
        plan == .grok ? KeyConnection.grok.detail : nil
    }
}

/// A provider whose plan Canopy can't use, so its one action connects an API key.
enum KeyConnection: String, CaseIterable, Identifiable {
    case grok = "Grok", claude = "Claude"

    var id: String { rawValue }
    var company: String { self == .grok ? APIKeyCandidate.xai : "Anthropic" }
    var detail: String {
        switch self {
        case .grok: "Pay per use with an xAI API key. Your Grok plan works only in Grok Build, below."
        case .claude:
            "Pay per use with an Anthropic API key. " + (ClientApp.offered.contains(.claudeCode)
                ? "Your Claude plan works only in Claude Code, below." : "Anthropic doesn’t let other apps sign in with a Claude plan.")
        }
    }

    /// Once a key is saved, its models have their own rows.
    static func missing(_ saved: (String) -> Bool) -> [Self] { allCases.filter { !saved($0.company) } }
}

/// Shown under a row while its sign-in waits, or after it did not finish.
struct SignInHelp: View {
    let plan: ModelAccountCheck
    let stage: SignInStage?
    let failed: Bool
    let openAgain: () -> Void
    let useCode: () -> Void

    private var canOpenAgain: Bool { if case .browser(.some) = stage { true } else { false } }
    private var offersCode: Bool { plan == .codex && (canOpenAgain || (failed && stage == nil)) }

    var body: some View {
        if canOpenAgain || offersCode {
            HStack(spacing: Theme.Space.s) {
                if canOpenAgain { Button("Open the page again", action: openAgain) }
                if offersCode { Button("Use a code instead", action: useCode) }
            }
            .buttonStyle(.canopyQuiet)
            .padding(.top, -6)
            .padding(.bottom, 6)
        }
    }
}
