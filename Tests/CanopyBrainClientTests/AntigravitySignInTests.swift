import Foundation
import Testing
@testable import CanopyBrainClient

struct AntigravitySignInTests {
    @Test func signInRunsOnlyItsOwnCommandAndReportsFailures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appendingPathComponent(".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = #"""
        #!/bin/sh
        [ "$1 $2" = "-m canopy_brain.agy_bridge" ] || exit 2
        [ -z "$CANOPY_OWNER_TOKEN$GEMINI_API_KEY$GOOGLE_API_KEY" ] || exit 3
        echo "$3" >> calls
        [ ! -e fail ] || { echo '{"ok":false,"code":"busy","detail":"Busy now."}'; exit 1; }
        [ ! -e silent ] || exit 1
        """#
        try Data(script.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)

        // Exits at once. Repeated, because a late exit handler would wait forever.
        for _ in 0..<20 { try await AntigravitySignIn.run(root: root) { true } }
        let calls = try String(contentsOf: root.appending(path: "calls"), encoding: .utf8).split(separator: "\n")
        #expect(calls == Array(repeating: "login", count: 20))

        FileManager.default.createFile(atPath: root.appending(path: "silent").path, contents: nil)
        let quiet = await #expect(throws: AntigravitySignIn.Failure.self) {
            try await AntigravitySignIn.run(root: root) { true }
        }
        #expect(quiet?.message.contains("did not finish") == true)
        FileManager.default.createFile(atPath: root.appending(path: "fail").path, contents: nil)
        let busy = await #expect(throws: AntigravitySignIn.Failure.self) {
            try await AntigravitySignIn.run(root: root) { true }
        }
        #expect(busy?.message == "Busy now.")
    }

    /// `ready`, then a login only after `go`. Without it, the closed input ends the helper.
    @Test(arguments: [true, false]) @MainActor func aLoginStartsOnlyAfterTheGoAhead(_ allowed: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appendingPathComponent(".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = #"""
        #!/bin/sh
        /bin/sleep 0.2
        echo '{"code":"ready"}'
        read answer
        [ "$answer" = go ] || { echo '{"ok":false,"code":"cancelled"}'; exit 1; }
        echo login >> logins
        echo '{"ok":true,"code":"signed_in","plan":"pro"}'
        """#
        try Data(script.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        var asked = 0
        let report = try await ClientSignIn.run(.login, .grokBuild, root: root) { asked += 1; return allowed }
        #expect(asked == 1 && report == (allowed ? .init(.signedIn, plan: "pro") : .init(.cancelled)))
        if allowed { try await AntigravitySignIn.run(root: root) { asked += 1; return true } }
        else { await #expect(throws: AntigravitySignIn.Failure.self) { try await AntigravitySignIn.run(root: root) { asked += 1; return false } } }
        #expect(asked == 2)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "logins").path) == allowed)
    }
}
