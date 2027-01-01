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

    func words(_ company: String) -> String {
        switch self {
        case .checking: "Checking your \(company) account…"
        case .opening: "Opening \(company)’s sign-in page…"
        case .browser: "Finish signing in to \(company) in your browser. This updates by itself."
        case .code: "Enter the code from Canopy’s sign-in window on \(company)’s page."
        }
    }
}

enum PlanSignIn {
    typealias Progress = @MainActor @Sendable (SignInStage) -> Void

    static func codex(root: URL, withCode: Bool, open: @escaping @MainActor @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) },
                      progress: @escaping Progress) async throws {
        guard !withCode else {
            await progress(.code)
            return try await CodexSignIn().run(root: root)
        }
        try await CodexDevice.run(root: root) { challenge in
            guard case .page(let url) = challenge else { return }
            // If no browser opened, the row still offers the page and a code.
            _ = open(url)
            progress(.browser(url))
        }
    }

    static func unavailable(_ plan: ModelAccountCheck) -> String? {
        plan == .grok ? "Canopy can’t use a Grok plan yet. Grok’s app has its own tools, and Canopy can’t confirm they stay off. Your Grok sign-in isn’t affected." : nil
    }

    static let claude = "Anthropic doesn’t let other apps sign in with a Claude plan. Use an Anthropic API key instead. You pay per use."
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
