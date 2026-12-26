import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

/// Quitting and a busy port, seen from the app. Everything here is a stand-in this test started.
@MainActor @Suite(.serialized) struct BrainQuitTests {
    /// A folder that looks like Canopy's, with a "python3" that answers the version check and then runs `body`.
    private func standIn(port: Int, body: String) throws -> (plan: BrainLaunchPlan, folder: URL) {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: "canopy-quit-\(UUID().uuidString)")
        let package = folder.appending(path: "brain/src/canopy_brain")
        try files.createDirectory(at: package, withIntermediateDirectories: true)
        for name in ["__init__.py", "cli.py"] { try Data("#\n".utf8).write(to: package.appending(path: name)) }
        try Data("[project]\n".utf8).write(to: folder.appending(path: "brain/pyproject.toml"))
        let python = folder.appending(path: "python3")
        try Data("""
        #!/bin/sh
        case "$*" in -c*) echo 3.12.0; exit 0 ;; esac
        cd '\(folder.path)'
        \(body)
        """.utf8).write(to: python)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let plan = try BrainProcessManager.makeLaunchPlan(repoRoot: folder, port: port, pythonExecutable: python.path)
        return (BrainLaunchPlan(
            executablePath: plan.executablePath, arguments: plan.arguments, workingDirectory: plan.workingDirectory,
            host: plan.host, port: plan.port, providerChain: plan.providerChain, maxSpendUSD: plan.maxSpendUSD,
            localOnly: plan.localOnly, logFilePath: folder.appending(path: "brain.log").path
        ), folder)
    }

    /// Holds a loopback port the way another program would.
    private func holdPort() throws -> (descriptor: Int32, port: Int) {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let held = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 1) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        try #require(held)
        return (listener, Int(in_port_t(bigEndian: address.sin_port)))
    }

    @Test func quitStopsTheBrainBeforeTheAppCanExit() async throws {
        let (listener, port) = try holdPort()
        close(listener)
        let (plan, folder) = try standIn(port: port, body: "trap '' TERM\necho $$ > pid\nwhile :; do sleep 0.1; done")
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "canopy-quit-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = BrainProcessManager()
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, processManager: manager)
        try await manager.start(plan: plan, secrets: InMemorySecretStore())
        var pid: pid_t?
        for _ in 0..<100 where pid == nil {
            pid = (try? String(contentsOf: folder.appending(path: "pid"), encoding: .utf8)).flatMap { pid_t($0.dropLast()) }
            if pid == nil { try await Task.sleep(for: .milliseconds(50)) }
        }
        let brain = try #require(pid)
        defer { if kill(brain, 0) == 0 { kill(brain, SIGKILL) } }
        #expect(kill(brain, 0) == 0)

        // macOS ends the app when applicationWillTerminate returns, so nothing may be left for later.
        session.shutdownOnQuit()
        #expect(kill(brain, 0) != 0, "The brain is still running when the app exits")
    }

    @Test func aBusyPortIsLeftToItsOwner() async throws {
        let (listener, port) = try holdPort()
        defer { close(listener) }
        let (plan, folder) = try standIn(port: port, body: "exec sleep 30")
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = BrainProcessManager()
        try await manager.start(plan: plan, secrets: InMemorySecretStore())
        let active = try #require(await manager.activePlan)
        #expect(active.port != port, "The brain was sent to a port another program holds")
        #expect(active.websocketURL.port == active.port)
        await manager.stop()
        #expect(fcntl(listener, F_GETFD) != -1)
    }
}
