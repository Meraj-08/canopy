import CanopyBrainClient
import SwiftUI

/// Where the sign-in of a company's own app is. None of these means that Canopy has a model.
enum ClientState: Equatable, Sendable {
    case notChecked, notInstalled, checking, waiting, signedOut
    case signedIn(plan: String?)
    case failed(String)

    var isBusy: Bool { self == .checking || self == .waiting }
}

enum ClientAction: Equatable, Sendable { case signIn, check, cancel, howToGet }

extension ClientApp {
    /// Claude Code stays behind the same switch as its handoff, until Anthropic's commercial terms are settled for releases.
    static var offered: [ClientApp] { allCases.filter { $0 != .claudeCode || ClaudeExternalAgentController.available } }

    var name: String { self == .claudeCode ? "Claude Code" : "Grok Build" }
    var company: String { self == .claudeCode ? "Anthropic" : "xAI" }
    var page: URL {
        URL(string: self == .claudeCode ? "https://code.claude.com/docs/en/setup" : "https://docs.grok.com/build/overview")!
    }

    func words(_ state: ClientState) -> String {
        switch state {
        case .notChecked: "\(company)’s own app on this Mac. Sign in there with your \(self == .claudeCode ? "Claude" : "Grok") account."
        case .notInstalled: "Not installed. Get it from \(company), then come back."
        case .checking: "Asking \(name) whether it is signed in…"
        case .waiting: "Waiting for you to approve \(name) in your browser. This updates by itself."
        case .signedOut: "\(name) is signed out."
        case .signedIn(let plan):
            (plan.map { "Signed in with your Claude \($0.capitalized) plan." } ?? "\(name) says it is signed in.")
                + " To change accounts or sign out, use \(name)."
        case .failed(let problem): problem
        }
    }
}

/// Signs in to the user's own Claude Code and Grok Build. Kept apart from the models:
/// nothing here can select a model, count as ready or send a task.
@MainActor
final class ClientConnections: ObservableObject {
    typealias Ask = @Sendable (ClientSignIn.Action, ClientApp, @escaping SignInGoAhead) async throws -> ClientSignIn.Report

    @Published private(set) var states: [ClientApp: ClientState] = [:]
    private let ask: Ask
    /// Why a browser sign-in can't start now. Nil when it can.
    private let blocked: @MainActor (ClientApp) -> String?
    private var running: [ClientApp: (id: UUID, task: Task<Void, Never>, before: ClientState)] = [:]
    /// Stopped work whose app may still be closing.
    private var stopping: [ClientApp: Task<Void, Never>] = [:]
    /// Ask once more when the user comes back, because the browser may have finished after the wait ended.
    private var recheckOnReturn: Set<ClientApp> = []

    init(ask: @escaping Ask, blocked: @escaping @MainActor (ClientApp) -> String? = { _ in nil }) {
        self.ask = ask
        self.blocked = blocked
    }

    func state(_ app: ClientApp) -> ClientState { states[app] ?? .notChecked }

    /// What a look at this Mac found. It knows nothing about the account.
    func found(_ app: ClientApp, installed: Bool) {
        guard running[app] == nil else { return }
        if !installed { states[app] = .notInstalled }
        else if state(app) == .notInstalled { states[app] = .notChecked }
    }

    /// Asks the app first, so a sign-in it already has is never replaced.
    @discardableResult
    func signIn(_ app: ClientApp) -> Task<Void, Never>? {
        guard running[app] == nil else { return nil }
        if let reason = blocked(app) {
            states[app] = .failed(reason)
            return nil
        }
        return start(app, signsIn: true)
    }

    @discardableResult
    func check(_ app: ClientApp) -> Task<Void, Never>? {
        running[app] == nil ? start(app, signsIn: false) : nil
    }

    private func start(_ app: ClientApp, signsIn: Bool) -> Task<Void, Never> {
        let before = state(app), token = UUID(), old = stopping[app]
        recheckOnReturn.remove(app)
        states[app] = .checking
        let task = Task { [weak self, ask] in
            await old?.value
            var report: ClientSignIn.Report?
            do {
                try Task.checkCancellation()
                report = try await ask(signsIn ? .login : .status, app) { [weak self] in self?.mayOpen(app, token) ?? false }
            } catch { report = nil }
            guard let self, self.running[app]?.id == token else { return }
            self.running[app] = nil
            self.finish(app, report, opened: self.state(app) == .waiting)
        }
        running[app] = (token, task, before)
        return task
    }

    /// The app said that it is signed out, and its login is next. A task or live session may have
    /// started while it answered, so check again at the last moment. Never open a browser over it.
    private func mayOpen(_ app: ClientApp, _ token: UUID) -> Bool {
        guard running[app]?.id == token else { return false }
        if let reason = blocked(app) {
            stop(app)
            states[app] = .failed(reason)
            return false
        }
        states[app] = .waiting
        return true
    }

    private func finish(_ app: ClientApp, _ report: ClientSignIn.Report?, opened: Bool) {
        switch report?.code {
        case .signedIn: states[app] = .signedIn(plan: report?.plan)
        case .notInstalled: states[app] = .notInstalled
        case .signedOut where !opened: states[app] = .signedOut
        case .timeout: states[app] = .failed("The sign-in took too long. Try again.")
        case .signedOut, .loginFailed, .cancelled: states[app] = .failed("The sign-in didn’t finish. Try again.")
        case .unknown, nil:
            states[app] = .failed("\(app.name) didn’t say whether it is signed in. Nothing was changed. Try again, or open \(app.name) to check.")
        }
        if opened, case .failed = state(app) { recheckOnReturn.insert(app) }
    }

    /// Stops the app's sign-in. A late answer is dropped.
    func cancel(_ app: ClientApp) {
        guard let before = running[app]?.before else { return }
        stop(app)
        // Once the browser page was open, the app had already said that it is signed out.
        states[app] = state(app) == .waiting ? .signedOut : before
    }

    private func stop(_ app: ClientApp) {
        guard let work = running.removeValue(forKey: app) else { return }
        work.task.cancel()
        stopping[app] = work.task
        Task { [weak self] in
            await work.task.value
            if self?.stopping[app] == work.task { self?.stopping[app] = nil }
        }
    }

    func userReturned() {
        let apps = recheckOnReturn
        recheckOnReturn = []
        for app in apps where running[app] == nil { _ = check(app) }
    }
}

/// The same rows in setup and Settings. Separate from the models, because this signs in another app.
struct ClientSignInSection: View {
    let states: [ClientApp: ClientState]
    /// Setup shows a picture beside each row.
    var pictured = false
    /// Opens the separate, opt-in way to give Claude Code a task. Nil in setup.
    var handOver: (() -> Void)?
    let send: (ClientApp, ClientAction) -> Void

    static let place = "client-sign-in"
    static let footer = "This signs in each company’s own app, with that company’s plan or billing. Canopy never sees your password. It doesn’t connect a model to Canopy, so you still choose one above."

    var body: some View {
        CardSection("Sign in to other AI apps", note: "Separate from Canopy", footer: Self.footer) {
            ForEach(ClientApp.offered) { app in
                if app != ClientApp.offered.first { RowDivider(inset: pictured ? 60 : 14) }
                row(app, states[app] ?? .notChecked)
            }
        }
        .id(Self.place)
    }

    private func row(_ app: ClientApp, _ state: ClientState) -> some View {
        VStack(alignment: .leading, spacing: 0) {
        SettingRow(app.name, detail: app.words(state), symbol: pictured ? "terminal" : nil) {
            HStack(spacing: Theme.Space.s) {
                switch state {
                case .checking, .waiting:
                    BusyRing()
                    button("Cancel", app, .cancel)
                case .notInstalled: button("How to get it", app, .howToGet)
                case .signedIn:
                    Tag("Signed in", tone: .success)
                    button("Check again", app, .check)
                case .failed: button("Try again", app, .signIn)
                case .notChecked, .signedOut: button("Sign in", app, .signIn)
                }
            }
            .fixedSize()
        }
        if let handOver, app == .claudeCode, case .signedIn = state {
            Button("Give Claude Code a task…", action: handOver).buttonStyle(.canopyQuiet)
                .padding(.leading, 6).padding(.top, -6).padding(.bottom, 6)
        }
        }
        .accessibilityElement(children: .contain)
        .announces(state == .notChecked ? nil : app.words(state))
    }

    private func button(_ title: String, _ app: ClientApp, _ action: ClientAction) -> some View {
        Button(title) { send(app, action) }.buttonStyle(.canopySecondary).accessibilityLabel("\(title), \(app.name)")
    }
}
