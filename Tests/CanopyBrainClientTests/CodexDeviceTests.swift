import Foundation
import Testing
@testable import CanopyBrainClient

struct CodexDeviceTests {
    @Test func codeOnlyForExactPage() throws {
        for (page, code, allowed) in [(CodexDevice.page, "FAKE-ONLY", true),
                                      (CodexDevice.page + "?x", "FAKE-ONLY", false),
                                      ("https://example.invalid/", "FAKE-ONLY", false),
                                      (CodexDevice.page, "FAKE\nONLY", false)] {
            let data = try JSONEncoder().encode(["page": page, "code": code])
            let event = try JSONDecoder().decode(CodexDevice.Event.self, from: data)
            #expect(event.displayCode == (allowed ? code : nil))
        }
    }
}

extension CodexDeviceTests {
    @Test @MainActor func privateHelperDisplaysOnlyTheChallenge() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appendingPathComponent(".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = #"""
        #!/bin/sh
        [ "$*" = "-m canopy_brain.codex_device" ] || exit 2
        [ -z "$CANOPY_OWNER_TOKEN$OPENAI_API_KEY$CODEX_HOME" ] || exit 3
        read action
        case "$action" in
        login)
          echo '{"page":"https://auth.openai.com/codex/device","code":"DEMO-ONLY"}'
          for i in 1 2 3 4 5 6 7 8 9 10; do
              [ -e shown ] && break
              /bin/sleep 0.2
          done
          [ -e shown ] || exit 4
          echo '{"status":"signed_in"}' ;;
        logout)
          echo '{"status":"removed"}' ;;
        esac
        """#
        try Data(script.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        var shown: [String] = []
        try await CodexDevice.run(root: root, logout: false) {
            shown.append($0)
            FileManager.default.createFile(atPath: root.appending(path: "shown").path, contents: nil)
        }
        try await CodexDevice.run(root: root, logout: true) { shown.append($0) }
        #expect(shown == ["DEMO-ONLY"])
    }
}
