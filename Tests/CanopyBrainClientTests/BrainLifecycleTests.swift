import Foundation
import Testing
@testable import CanopyBrainClient

/// Canopy stops its own brain and only that one, and never fights over a busy port.
@Suite(.serialized) struct BrainLifecycleTests {
    /// A Python stand-in that answers the version check and then runs `body` as the brain.
    private func makePlan(port: Int, body: String) throws -> (plan: BrainLaunchPlan, temp: URL) {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("canopy-lifecycle-\(UUID().uuidString)")
        let package = temp.appendingPathComponent("brain/src/canopy_brain")
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        for name in ["__init__.py", "cli.py"] { try Data("#\n".utf8).write(to: package.appendingPathComponent(name)) }
        try Data("[project]\n".utf8).write(to: temp.appendingPathComponent("brain/pyproject.toml"))
        let python = temp.appendingPathComponent("python3")
        let script = """
        #!/bin/sh
        case "$*" in -c*) echo 3.12.0; exit 0 ;; esac
        cd '\(temp.path)'
        echo "$*" > args
        \(body)
        """
        try Data(script.utf8).write(to: python)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let base = try BrainProcessManager.makeLaunchPlan(repoRoot: temp, port: port, localOnly: true,
                                                          pythonExecutable: python.path)
        return (BrainLaunchPlan(
            executablePath: base.executablePath, arguments: base.arguments, workingDirectory: base.workingDirectory,
            host: base.host, port: base.port, providerChain: base.providerChain, maxSpendUSD: base.maxSpendUSD,
            localOnly: base.localOnly, logFilePath: temp.appendingPathComponent("brain.log").path
        ), temp)
    }

    private func text(_ url: URL) async -> String? {
        for _ in 0..<100 {
            if let text = try? String(contentsOf: url, encoding: .utf8), text.hasSuffix("\n") { return text }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    private func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    @Test func quitKillsAStuckBrainBeforeReturningAndRefusesAnother() async throws {
        let port = try #require(LoopbackPort.unused())
        let (plan, temp) = try makePlan(port: port, body: "trap '' TERM\necho $$ > pid\nwhile :; do sleep 0.1; done")
        defer { try? FileManager.default.removeItem(at: temp) }
        let manager = BrainProcessManager()
        try await manager.start(plan: plan, secrets: InMemorySecretStore())
        let pid = try #require(await text(temp.appendingPathComponent("pid")).flatMap { pid_t($0.dropLast()) })
        #expect(alive(pid))

        // The app delegate calls this on the main thread, with no chance to await.
        #expect(await MainActor.run { manager.stopForQuit() })
        #expect(!alive(pid))
        #expect(await !manager.isRunning)
        await #expect(throws: BrainProcessError.shuttingDown) {
            try await manager.start(plan: plan, secrets: InMemorySecretStore())
        }
    }

    @Test func brainSeesTheAppsEndOfThePipeCloseEvenWithOtherChildrenRunning() async throws {
        let port = try #require(LoopbackPort.unused())
        let (plan, temp) = try makePlan(port: port, body: """
        trap '' TERM
        echo "$CANOPY_STOP_WITH_APP" > ready
        cat > /dev/null
        echo closed > gone
        """)
        defer { try? FileManager.default.removeItem(at: temp) }
        let manager = BrainProcessManager()
        try await manager.start(plan: plan, secrets: InMemorySecretStore())
        #expect(await text(temp.appendingPathComponent("ready")) == "1\n")
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["30"]
        try other.run()
        defer { other.terminate() }
        #expect(await manager.isRunning)

        await manager.stop()
        #expect(other.isRunning)
        #expect(FileManager.default.fileExists(atPath: temp.appendingPathComponent("gone").path))
    }

    @Test func busyPortIsLeftAloneAndNamed() async throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #expect(bind(listener, $0, length) == 0 && listen(listener, 1) == 0)
                #expect(getsockname(listener, $0, &length) == 0)
            }
        }
        let busy = Int(in_port_t(bigEndian: address.sin_port))
        #expect(!LoopbackPort.isFree(busy, host: "127.0.0.1"))

        let (plan, temp) = try makePlan(port: busy, body: "exec cat > /dev/null")
        defer { try? FileManager.default.removeItem(at: temp) }
        let manager = BrainProcessManager()
        try await manager.start(plan: plan, secrets: InMemorySecretStore())
        let active = try #require(await manager.activePlan)
        #expect(active.port != busy && active.host == "127.0.0.1")
        #expect(active.websocketURL.port == active.port)
        #expect(await text(temp.appendingPathComponent("args"))?.contains("--port \(active.port) ") == true)
        // The same request later must not look like a changed plan and restart the brain.
        #expect(await manager.requestedPlan == plan)
        let log = try String(contentsOfFile: plan.logFilePath, encoding: .utf8)
        #expect(log.contains("Port \(busy) is already in use") && log.contains("using port \(active.port)"))
        await manager.stop()
        #expect(!LoopbackPort.isFree(busy, host: "127.0.0.1"))
        #expect(await manager.requestedPlan == nil)
    }

    @Test func freePortIsKept() throws {
        let port = try #require(LoopbackPort.unused())
        let (plan, temp) = try makePlan(port: port, body: "")
        defer { try? FileManager.default.removeItem(at: temp) }
        #expect(try BrainProcessManager.planOnFreePort(plan) == plan)
    }
}
