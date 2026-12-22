import Foundation
import Testing
@testable import CanopyBrainClient

struct ClaudeExternalAgentTests {
    @Test func statusReportDecodesIndependentMCPAndValidatesSchema() throws {
        let json = Data(#"""
        {
          "schema_version": 1,
          "agent": "claude-code",
          "opt_in_enabled": false,
          "code": "opt_in_required",
          "detail": "Local opt-in is disabled by default.",
          "deployment_terms": "Requires applicable Anthropic commercial agreement for distribution.",
          "docs": ["https://code.claude.com/docs/en/legal-and-compliance"],
          "claude_binary": {"installed": true, "path": "/usr/local/bin/claude"},
          "acp_adapter": {"installed": true, "path": "/usr/local/bin/claude-agent-acp"},
          "auth": {
            "authenticated": false,
            "auth_method": null,
            "subscription_type": null,
            "code": "auth_required",
            "detail": "Sign in via CLI.",
            "supported_methods": ["claudeai", "console", "sso", "native"]
          },
          "mcp": {
            "native": "available",
            "external_agent_mcp": "blocked_by_managed_policy",
            "managed_policy": "blocked",
            "managed_settings_path": "/Library/Application Support/ClaudeCode/managed-settings.json",
            "detail": "Managed settings block client-provided MCP servers."
          }
        }
        """#.utf8)
        let report = try ClaudeExternalAgentStatus.decode(json)
        #expect(!report.optInEnabled)
        #expect(report.code == "opt_in_required")
        #expect(report.claudeBinary.installed)
        #expect(report.acpAdapter.installed)
        #expect(report.auth.authenticated == false)
        #expect(report.mcp.native == "available")
        #expect(report.mcp.managedPolicy == "blocked")
        #expect(report.mcp.externalAgentMCP == "blocked_by_managed_policy")

        let wrongSchema = Data(String(decoding: json, as: UTF8.self).replacingOccurrences(of: "\"schema_version\": 1", with: "\"schema_version\": 2").utf8)
        #expect(throws: BrainProtocolError.self) {
            try ClaudeExternalAgentStatus.decode(wrongSchema)
        }
        let wrongAgent = Data(String(decoding: json, as: UTF8.self).replacingOccurrences(of: "\"claude-code\"", with: "\"other-agent\"").utf8)
        #expect(throws: BrainProtocolError.self) {
            try ClaudeExternalAgentStatus.decode(wrongAgent)
        }
    }

    @Test func ndjsonEventsParseAllExternalAgentFrames() throws {
        #expect(ClaudeExternalAgentEvent.parse(line: #"{"type":"output.chunk","text":"hi"}"#) == .outputChunk("hi"))
        #expect(ClaudeExternalAgentEvent.parse(line: #"{"type":"thought.chunk","text":"hmm"}"#) == .thoughtChunk("hmm"))
        #expect(ClaudeExternalAgentEvent.parse(line: #"{"type":"tool.call","tool_call_id":"t1","title":"Check","tool_name":"mcp__canopy__canopy_task_status","status":"completed"}"#)
                == .toolCall(id: "t1", title: "Check", toolName: "mcp__canopy__canopy_task_status", status: "completed"))
        #expect(ClaudeExternalAgentEvent.parse(line: #"{"type":"turn.done","stop_reason":"end_turn","output":"ok"}"#)
                == .turnDone(stopReason: "end_turn", output: "ok"))
        #expect(ClaudeExternalAgentEvent.parse(line: #"{"type":"turn.cancelled","stop_reason":"cancelled","output":""}"#)
                == .turnCancelled(stopReason: "cancelled", output: ""))
        #expect(ClaudeExternalAgentEvent.parse(line: #"{"type":"error","code":"auth_required","detail":"Sign in"}"#)
                == .error(code: "auth_required", detail: "Sign in"))
        #expect(ClaudeExternalAgentEvent.parse(line: #"{"type":"closed"}"#) == .closed)
        #expect(ClaudeExternalAgentEvent.parse(line: "not json") == nil)
        let permLine = #"{"type":"permission.request","request_id":"r1","title":"Allow MCP","tool_name":"mcp__canopy__canopy_run_task","options":[{"option_id":"allow","name":"Allow once","kind":"allow_once"}]}"#
        let parsed = ClaudeExternalAgentEvent.parse(line: permLine)
        #expect(parsed == .permissionRequest(ClaudePermissionRequest(
            requestID: "r1",
            title: "Allow MCP",
            toolName: "mcp__canopy__canopy_run_task",
            options: [ClaudePermissionOption(optionID: "allow", name: "Allow once", kind: "allow_once")]
        )))
    }

    @Test func utilityStatusAndLoginNeverLeakCanopySecrets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appendingPathComponent(".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fixture = #"""
        #!/bin/sh
        [ -z "$CANOPY_OWNER_TOKEN$OPENAI_API_KEY$ANTHROPIC_API_KEY$CANOPY_MCP_PAIRS" ] || exit 3
        [ "$PATH" = "/usr/bin:/bin" ] && [ "$PYTHONNOUSERSITE" = 1 ] || exit 4
        [ -z "$CLAUDE_CODE_EXECUTABLE$CANOPY_CLAUDE_ACP_COMMAND$CLAUDE_CONFIG_DIR" ] || exit 5
        case "$*" in
          *"external-agent status --enable-external-agent --attach-mcp"*)
            printf '%s' '{"schema_version":1,"agent":"claude-code","opt_in_enabled":true,"code":"ready","detail":"Ready","deployment_terms":"Terms","docs":[],"claude_binary":{"installed":true,"path":"/bin/claude"},"acp_adapter":{"installed":true,"path":"/bin/acp"},"auth":{"authenticated":true,"auth_method":"claudeai","subscription_type":"max","code":"authenticated","detail":"ok","supported_methods":["claudeai","console","sso","native"]},"mcp":{"native":"available","external_agent_mcp":"unknown","managed_policy":"none","detail":"Check tools separately"}}'
            ;;
          *"external-agent login --method sso --enable-external-agent"*)
            printf '%s' '{"schema_version":1,"agent":"claude-code","code":"signed_in","method":"sso","detail":"Signed in"}'
            ;;
          *)
            exit 2
            ;;
        esac
        """#
        try Data(fixture.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)

        let status = try await ClaudeExternalAgentUtility.status(
            repoRoot: root,
            optInEnabled: true,
            attachMCP: true,
            mcpToken: String(repeating: "t", count: 32),
            extraEnv: ["PATH": root.path, "CLAUDE_CODE_EXECUTABLE": "other", "CLAUDE_CONFIG_DIR": root.path]
        )
        #expect(status.code == "ready")
        #expect(status.auth.authenticated == true)
        #expect(status.mcp.native == "available")
        #expect(status.mcp.externalAgentMCP == "unknown")

        let login = try await ClaudeExternalAgentUtility.login(
            method: .sso,
            repoRoot: root,
            optInEnabled: true
        )
        #expect(login.code == "signed_in")
        #expect(login.method == "sso")
    }

    @Test func closedBridgeInputReturnsAnErrorInsteadOfSignallingTheApp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let launcher = root.appendingPathComponent("bridge")
        let fixture = #"""
        #!/bin/sh
        exec 0<&-
        echo '{"type":"session.ready","session_id":"closed-input","mcp_attached":false}'
        exec /bin/sleep 2
        """#
        try Data(fixture.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let session = ClaudeExternalAgentSession()
        let stream = try await session.start(repoRoot: root, cwd: root, optInEnabled: true,
                                             pythonExecutable: launcher.path)
        var events = stream.makeAsyncIterator()
        guard case .sessionReady = await events.next() else {
            Issue.record("The fake bridge did not announce readiness")
            await session.stop()
            return
        }
        await #expect(throws: BrainProtocolError.invalidEnvelope("Could not send to Claude Code. Reconnect and try again.")) {
            try await session.sendPrompt("test")
        }
        await session.stop()
    }

    @Test func streamingSessionEnforcesOptInPermissionHandoffNoReplayAndCancel() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appendingPathComponent(".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)

        let session = ClaudeExternalAgentSession()
        // Opt-in disabled fails closed before spawning anything.
        await #expect(throws: BrainProtocolError.self) {
            _ = try await session.start(repoRoot: root, cwd: root, optInEnabled: false)
        }

        let fixture = #"""
        #!/usr/bin/env python3
        import json, sys

        def emit(obj):
            sys.stdout.write(json.dumps(obj) + "\n")
            sys.stdout.flush()

        emit({"type": "mcp.status", "mcp": {"native": "available", "external_agent_mcp": "attached_unverified", "managed_policy": "none", "detail": "Passed scoped MCP"}})
        emit({"type": "session.ready", "session_id": "sess-swift-1", "mcp_attached": True})

        for line in sys.stdin:
            cmd = json.loads(line)
            kind = cmd.get("type")
            if kind == "handoff":
                pkg = cmd["handoff"]
                emit({"type": "permission.request", "request_id": "perm-1", "title": "Approve Canopy MCP", "tool_name": "mcp__canopy__canopy_run_task", "options": [{"option_id": "allow-once", "name": "Allow once", "kind": "allow_once"}]})
                reply = json.loads(sys.stdin.readline())
                emit({"type": "output.chunk", "text": f"handoff:{pkg['handoff_id']}:verified={len(pkg['verified_actions'])}:perm={reply.get('option_id')}"})
                emit({"type": "turn.done", "stop_reason": "end_turn", "output": "done"})
            elif kind == "prompt":
                emit({"type": "output.chunk", "text": "working..."})
                nxt = json.loads(sys.stdin.readline())
                if nxt.get("type") == "cancel":
                    emit({"type": "turn.cancelled", "stop_reason": "cancelled", "output": "working..."})
            elif kind == "close":
                emit({"type": "closed"})
                break
        """#
        try Data(fixture.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)

        let stream = try await session.start(
            repoRoot: root,
            cwd: root,
            optInEnabled: true,
            attachMCP: true,
            mcpToken: String(repeating: "s", count: 40)
        )

        let pkg = ClaudeHandoffPackage(
            handoffID: "handoff-swift-1",
            goal: "Complete summary",
            mode: "guide",
            targetApp: "com.apple.TextEdit",
            progressSummary: "Focused editor",
            verifiedActions: [ClaudeHandoffActionRecord(actionID: "a1", action: "focus", target: "Editor", status: "verified", evidence: "ok")],
            mcpAttached: true
        )

        var seenReady = false
        var seenChunk = ""
        var seenCancelled = false

        for await event in stream {
            switch event {
            case .sessionReady(let sid, let attached, _):
                #expect(sid == "sess-swift-1")
                #expect(attached)
                seenReady = true
                try await session.sendHandoff(pkg)
                // Re-sending the same handoffID must fail without replay!
                await #expect(throws: BrainProtocolError.self) {
                    try await session.sendHandoff(pkg)
                }
            case .permissionRequest(let req):
                #expect(req.requestID == "perm-1")
                try await session.replyPermission(requestID: req.requestID, optionID: "allow-once")
            case .outputChunk(let text):
                seenChunk += text
                if text == "working..." {
                    await session.cancel()
                }
            case .turnDone:
                try await session.sendPrompt("Long prompt to cancel")
            case .turnCancelled(let reason, _):
                #expect(reason == "cancelled")
                seenCancelled = true
                await session.stop()
            default:
                break
            }
        }

        #expect(seenReady)
        #expect(seenChunk.contains("handoff:handoff-swift-1:verified=1:perm=allow-once"))
        #expect(seenCancelled)
    }
}

extension ClaudeExternalAgentTests {
    @Test func hostileSearchAndConfigOverridesCannotReachPython() throws {
        let hostile = [
            "PATH": ".:/tmp/untrusted", "HOME": "/tmp/untrusted", "SHELL": "/tmp/untrusted/sh",
            "CLAUDE_CODE_EXECUTABLE": "/tmp/untrusted/claude", "CANOPY_CLAUDE_EXECUTABLE": "claude",
            "CANOPY_CLAUDE_ACP_COMMAND": "acp", "CLAUDE_CONFIG_DIR": "/tmp/config",
            "CLAUDE_MODEL_CONFIG": "other", "XDG_CONFIG_HOME": "/tmp/xdg",
            "PYTHONPATH": "/tmp/modules", "PYTHONHOME": "/tmp/python", "PYTHONNOUSERSITE": "0",
            "CANOPY_MCP_TOKEN": "untrusted", "CANOPY_OWNER_TOKEN": "fixture",
            "CANOPY_MCP_PAIRS": "fixture", "ANTHROPIC_API_KEY": "fixture", "TMPDIR": "relative",
        ]
        for extra in [[:], hostile] {
            let env = try ClaudeExternalAgentUtility.sanitizedEnvironment(
                executablePath: "/test/.venv/bin/python3", brainSourcePath: "/test/brain/src",
                extraEnv: extra, ambient: { hostile[$0] }
            )
            #expect(Set(env.keys) == ["HOME", "PATH", "PYTHONPATH", "PYTHONNOUSERSITE", "PYTHONDONTWRITEBYTECODE"])
            #expect(env["HOME"]?.hasPrefix("/") == true)
            #expect(env["HOME"] != hostile["HOME"])
            #expect(env["PATH"] == "/usr/bin:/bin")
            #expect(env["PYTHONPATH"] == "/test/brain/src")
            #expect(env["PYTHONNOUSERSITE"] == "1")
            #expect(env["PYTHONDONTWRITEBYTECODE"] == "1")
        }
        let scoped = try ClaudeExternalAgentUtility.sanitizedEnvironment(
            executablePath: "/test/bridge", brainSourcePath: "/test/brain/src", mcpToken: "scoped",
            extraEnv: hostile, ambient: { ["LANG": "C", "TMPDIR": "/tmp"][$0] }
        )
        #expect(scoped["CANOPY_MCP_TOKEN"] == "scoped")
        #expect(scoped["LANG"] == "C")
        #expect(scoped["TMPDIR"] == "/tmp")
    }

    @Test func missingRuntimeCannotUseSearchPathForAnyOperation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let decoy = root.appendingPathComponent("python3")
        try Data("#!/bin/sh\n: > launched\nexit 1\n".utf8).write(to: decoy)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: decoy.path)
        let env = ["PATH": root.path, "HOME": root.path, "CANOPY_CLAUDE_EXECUTABLE": decoy.path]
        let missing = BrainProcessError.executableNotFound("python/bin/python3 or .venv/bin/python3")
        await #expect(throws: missing) {
            _ = try await ClaudeExternalAgentUtility.status(repoRoot: root, optInEnabled: true, extraEnv: env)
        }
        await #expect(throws: missing) {
            _ = try await ClaudeExternalAgentUtility.login(repoRoot: root, optInEnabled: true, extraEnv: env)
        }
        let session = ClaudeExternalAgentSession()
        await #expect(throws: missing) {
            _ = try await session.start(repoRoot: root, cwd: root, optInEnabled: true, extraEnv: env)
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("launched").path))
        let link = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/usr/bin/env")
        for path in ["python3", "/usr/bin/env", "/bin/sh", link.path] {
            #expect(throws: BrainProcessError.self) {
                _ = try ClaudeExternalAgentUtility.launchPlan(repoRoot: root, pythonExecutable: path)
            }
        }
        let explicit = try ClaudeExternalAgentUtility.launchPlan(repoRoot: root, pythonExecutable: decoy.path)
        #expect(explicit.executablePath == decoy.path)
    }
}
