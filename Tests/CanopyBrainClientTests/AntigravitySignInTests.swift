import Foundation
import Testing
@testable import CanopyBrainClient

struct AntigravitySignInTests {
    @Test func eachActionRunsOnlyItsOwnCommandAndReportsFailures() async throws {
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

        try await AntigravitySignIn.run(root: root, action: .login)
        // Exits at once. Repeated, because a late exit handler would wait forever.
        for _ in 0..<20 { try await AntigravitySignIn.run(root: root, action: .disconnect) }
        try await AntigravitySignIn.run(root: root, action: .signOut)
        let calls = try String(contentsOf: root.appending(path: "calls"), encoding: .utf8).split(separator: "\n")
        #expect(calls == ["login"] + Array(repeating: "disconnect", count: 20) + ["logout"])

        FileManager.default.createFile(atPath: root.appending(path: "silent").path, contents: nil)
        let quiet = await #expect(throws: AntigravitySignIn.Failure.self) {
            try await AntigravitySignIn.run(root: root, action: .signOut)
        }
        #expect(quiet?.message.contains("sign out") == true)
        FileManager.default.createFile(atPath: root.appending(path: "fail").path, contents: nil)
        let busy = await #expect(throws: AntigravitySignIn.Failure.self) {
            try await AntigravitySignIn.run(root: root, action: .disconnect)
        }
        #expect(busy?.message == "Busy now.")
    }
}
