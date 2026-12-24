import CanopyBrainClient
import Foundation
import SwiftUI

/// MainActor coordinator for Canopy's local opt-in Claude Code external agent.
/// Keeps opt-in, official CLI sign-in, independent MCP pairing/policy checks,
/// live `claude-agent-acp` output/cancel, and explicit no-replay handoff separate
/// from Canopy's built-in planner routes.
@MainActor
final class ClaudeExternalAgentController: ObservableObject {
    static let optInDefaultsKey = "canopy.claudeExternalAgentEnabled"

    @Published var optInEnabled: Bool
    @Published var selectedAuthMethod: ClaudeExternalAuthMethod = .claudeai
    @Published var attachCanopyMCP: Bool = false
    @Published var workspacePath: String

    @Published private(set) var status: ClaudeExternalAgentStatus?
    @Published private(set) var liveMCPStatus: ClaudeExternalMCPReport?
    @Published private(set) var isRefreshing = false
    @Published private(set) var isLoggingIn = false
    @Published private(set) var isStarting = false
    @Published private(set) var isSessionActive = false
    @Published private(set) var isTurnRunning = false
    @Published private(set) var activeSessionID: String?
    @Published private(set) var outputLog: String = ""
    @Published private(set) var toolActivity: [String] = []
    @Published private(set) var pendingPermission: ClaudePermissionRequest?
    @Published private(set) var notice: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var deliveredHandoffIDs: Set<String> = []

    private let defaults: UserDefaults
    private var session: ClaudeExternalAgentSession?
    private var streamTask: Task<Void, Never>?
    private var activeScopedToken: String?
    private weak var scopedTokenOwner: LiveSessionController?

    init(defaults: UserDefaults = .standard, workspacePath: String? = nil) {
        self.defaults = defaults
        self.optInEnabled = defaults.bool(forKey: Self.optInDefaultsKey)
        self.workspacePath = workspacePath
            ?? LiveSessionController.locateRepoRoot()?.path
            ?? FileManager.default.currentDirectoryPath
    }

    var effectiveMCPStatus: ClaudeExternalMCPReport? {
        liveMCPStatus ?? status?.mcp
    }

    var canStartSession: Bool {
        optInEnabled && !isStarting && !isSessionActive && !isLoggingIn
    }

    func setOptIn(_ enabled: Bool, liveSession: LiveSessionController? = nil) {
        optInEnabled = enabled
        defaults.set(enabled, forKey: Self.optInDefaultsKey)
        errorMessage = nil
        if !enabled {
            notice = "Local Claude Code external agent disabled."
            revokeActiveToken()
            attachCanopyMCP = false
            if isSessionActive || isStarting {
                Task { await self.stopSession(liveSession: liveSession) }
            }
        } else {
            notice = "Local opt-in enabled. Canopy will use your unmodified local Claude Code CLI and claude-agent-acp."
        }
    }

    func refreshStatus(liveSession: LiveSessionController? = nil, repoRoot: URL? = nil) async {
        guard !isRefreshing else { return }
        guard let root = repoRoot ?? LiveSessionController.locateRepoRoot() else {
            errorMessage = "Canopy Brain source directory was not found."
            return
        }
        isRefreshing = true
        errorMessage = nil
        defer { isRefreshing = false }

        var probeToken = activeScopedToken
        var ephemeralToken: String?
        if optInEnabled && attachCanopyMCP && probeToken == nil, let liveSession {
            if let issued = try? liveSession.issueScopedMCPToken() {
                probeToken = issued
                ephemeralToken = issued
            }
        }
        defer {
            if let ephemeralToken {
                liveSession?.revokeScopedMCPToken(ephemeralToken)
            }
        }

        do {
            let report = try await ClaudeExternalAgentUtility.status(
                repoRoot: root,
                optInEnabled: optInEnabled,
                attachMCP: attachCanopyMCP,
                mcpToken: probeToken
            )
            status = report
            if !isSessionActive {
                liveMCPStatus = report.mcp
            }
        } catch {
            errorMessage = "Could not inspect external Claude Code status: \(error.localizedDescription)"
        }
    }

    func signIn(liveSession: LiveSessionController? = nil, repoRoot: URL? = nil) async {
        guard optInEnabled else {
            errorMessage = "Enable the local Claude Code external agent opt-in first."
            return
        }
        guard !isLoggingIn, !isStarting, !isSessionActive else { return }
        guard let root = repoRoot ?? LiveSessionController.locateRepoRoot() else {
            errorMessage = "Canopy Brain source directory was not found."
            return
        }
        isLoggingIn = true
        errorMessage = nil
        notice = "Launching unmodified official `\(selectedAuthMethod.cliDisplay)`…"
        defer { isLoggingIn = false }

        do {
            let report = try await ClaudeExternalAgentUtility.login(
                method: selectedAuthMethod,
                repoRoot: root,
                optInEnabled: optInEnabled
            )
            if report.code == "signed_in" {
                notice = report.detail
                await refreshStatus(liveSession: liveSession, repoRoot: root)
            } else {
                errorMessage = report.detail
                notice = nil
            }
        } catch {
            errorMessage = "Official Claude sign-in failed: \(error.localizedDescription)"
            notice = nil
        }
    }

    func startSession(liveSession: LiveSessionController, repoRoot: URL? = nil) async {
        guard optInEnabled else {
            errorMessage = "Enable the local Claude Code external agent opt-in before launching."
            return
        }
        guard canStartSession else { return }
        isStarting = true
        defer { isStarting = false }
        guard let root = repoRoot ?? LiveSessionController.locateRepoRoot() else {
            errorMessage = "Canopy Brain source directory was not found."
            return
        }
        errorMessage = nil
        notice = "Starting local claude-agent-acp session…"
        pendingPermission = nil

        var token: String?
        if attachCanopyMCP {
            do {
                let issued = try liveSession.issueScopedMCPToken()
                token = issued
                activeScopedToken = issued
                scopedTokenOwner = liveSession
            } catch {
                errorMessage = "Could not create a scoped Canopy MCP pairing token: \(error.localizedDescription)"
                notice = nil
                return
            }
        }

        let agentSession = ClaudeExternalAgentSession()
        session = agentSession
        do {
            let stream = try await agentSession.start(
                repoRoot: root,
                cwd: URL(fileURLWithPath: workspacePath),
                optInEnabled: optInEnabled,
                attachMCP: attachCanopyMCP,
                mcpToken: token
            )
            // Starting Python does not mean ACP accepted session/new. Leave the
            // handoff unspent until the adapter is ready to receive it.
            for await event in stream {
                guard optInEnabled, session === agentSession else { break }
                handleEvent(event)
                if case .sessionReady = event { break }
                if case .closed = event { break }
            }
            guard optInEnabled, session === agentSession, activeSessionID != nil else {
                if session === agentSession {
                    session = nil
                    revokeActiveToken()
                }
                if optInEnabled && errorMessage == nil {
                    errorMessage = "Claude Code closed before the session was ready."
                }
                await agentSession.stop()
                return
            }
            isSessionActive = true
            streamTask?.cancel()
            streamTask = Task { @MainActor [weak self] in
                for await event in stream {
                    guard let self, self.session === agentSession else { break }
                    self.handleEvent(event)
                }
            }
        } catch {
            session = nil
            revokeActiveToken()
            errorMessage = "Could not launch claude-agent-acp: \(error.localizedDescription)"
            notice = nil
        }
    }

    func acceptsPrompt(_ text: String) -> Bool {
        guard RequestGuard.allows(text) else {
            errorMessage = RequestGuard.refusal
            return false
        }
        return true
    }

    func sendPrompt(_ text: String) async {
        guard acceptsPrompt(text) else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard optInEnabled, let session, isSessionActive else {
            errorMessage = "Start the Claude Code ACP session first."
            return
        }
        guard !isTurnRunning else {
            errorMessage = "Wait for the current turn to finish or cancel it first."
            return
        }
        errorMessage = nil
        isTurnRunning = true
        appendLog("\n> \(trimmed)\n")
        do {
            try await session.sendPrompt(trimmed)
        } catch {
            isTurnRunning = false
            errorMessage = error.localizedDescription
        }
    }

    func sendHandoff(_ package: ClaudeHandoffPackage, liveSession: LiveSessionController, repoRoot: URL? = nil) async {
        guard optInEnabled else {
            errorMessage = "Enable the local Claude Code external agent opt-in before handing off."
            return
        }
        guard !isLoggingIn, !isStarting,
              let current = liveSession.buildHandoffPackage(draftGoal: package.goal,
                  mcpAttached: attachCanopyMCP, mcpStatus: package.mcpStatus),
              current == package else {
            errorMessage = "Canopy progress changed or a session is starting. Review the handoff again."
            return
        }
        guard !deliveredHandoffIDs.contains(package.handoffID) else {
            errorMessage = "This handoff was already delivered; refusing to replay."
            return
        }
        if !isSessionActive {
            await startSession(liveSession: liveSession, repoRoot: repoRoot)
        }
        guard optInEnabled, let session, isSessionActive else { return }
        guard liveSession.buildHandoffPackage(draftGoal: package.goal,
            mcpAttached: attachCanopyMCP, mcpStatus: package.mcpStatus) == package else {
            errorMessage = "Review the latest Canopy progress before sending."
            return
        }
        guard !isTurnRunning else {
            errorMessage = "Cancel or finish the active Claude Code turn before handing off."
            return
        }
        errorMessage = nil
        isTurnRunning = true
        deliveredHandoffIDs.insert(package.handoffID)
        appendLog(
            "\n--- Explicit Canopy Handoff (\(package.handoffID.prefix(8))) · "
                + "\(package.verifiedActions.count) verified action(s) marked DO NOT REPLAY ---\n"
        )
        // Progress can quote a page, and this agent can submit the next request.
        if package.carriesProgress, let activeScopedToken {
            scopedTokenOwner?.goalPort?.screenTextShown(toToken: activeScopedToken)
        }
        do {
            try await session.sendHandoff(package)
        } catch {
            isTurnRunning = false
            errorMessage = error.localizedDescription
        }
    }

    func respondToPermission(optionID: String?) async {
        guard let pending = pendingPermission, let session else { return }
        pendingPermission = nil
        do {
            try await session.replyPermission(requestID: pending.requestID, optionID: optionID)
        } catch {
            errorMessage = "Could not send permission decision: \(error.localizedDescription)"
        }
    }

    func cancelTurn() async {
        guard let session, isSessionActive else { return }
        notice = "Cancelling Claude Code turn…"
        pendingPermission = nil
        await session.cancel()
    }

    func stopSession(liveSession: LiveSessionController? = nil) async {
        let active = session
        session = nil
        streamTask?.cancel()
        streamTask = nil
        revokeActiveToken()
        liveMCPStatus = nil
        if let active {
            await active.stop()
        }
        isSessionActive = false
        isTurnRunning = false
        activeSessionID = nil
        pendingPermission = nil
        notice = "External Claude Code session stopped."
    }

    func clearOutput() {
        outputLog = ""
        toolActivity = []
    }

    private func revokeActiveToken() {
        if let token = activeScopedToken {
            scopedTokenOwner?.revokeScopedMCPToken(token)
            activeScopedToken = nil
            scopedTokenOwner = nil
        }
    }

    private func appendLog(_ text: String) {
        outputLog += text
        if outputLog.count > 48_000 {
            outputLog = String(outputLog.suffix(40_000))
        }
    }

    private func handleEvent(_ event: ClaudeExternalAgentEvent) {
        switch event {
        case .sessionReady(let sid, let mcpAttached, let mcp):
            if !mcpAttached { revokeActiveToken() }
            activeSessionID = sid
            if let mcp { liveMCPStatus = mcp }
            notice = mcpAttached
                ? "Claude Code ACP session ready (scoped Canopy MCP passed; verify tool registration)."
                : "Claude Code ACP session ready (Canopy MCP not attached)."
        case .mcpStatus(let mcp):
            liveMCPStatus = mcp
        case .outputChunk(let text):
            appendLog(text)
        case .thoughtChunk(let text):
            appendLog("[thinking] \(text)")
        case .toolCall(_, let title, let toolName, let status):
            let label = [toolName.isEmpty ? title : toolName, status]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            if !label.isEmpty {
                toolActivity.append(label)
                if toolActivity.count > 40 { toolActivity.removeFirst(toolActivity.count - 40) }
            }
        case .permissionRequest(let req):
            pendingPermission = req
            notice = "Claude Code requested permission: \(req.title)"
        case .turnDone(let stopReason, _):
            isTurnRunning = false
            pendingPermission = nil
            appendLog("\n")
            notice = "Turn completed (\(stopReason))."
        case .turnCancelled(let stopReason, _):
            isTurnRunning = false
            pendingPermission = nil
            appendLog("\n[cancelled]\n")
            notice = "Turn cancelled (\(stopReason))."
        case .error(let code, let detail):
            isTurnRunning = false
            pendingPermission = nil
            errorMessage = "[\(code)] \(detail)"
        case .closed:
            liveMCPStatus = nil
            isSessionActive = false
            isTurnRunning = false
            activeSessionID = nil
            pendingPermission = nil
            session = nil
            revokeActiveToken()
        }
    }
}
