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
            #expect(event.browserPage == nil)
        }
    }

    static let signInPage = "https://auth.openai.com/oauth/authorize?response_type=code&redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback&state=fixture"

    @Test func browserOpensOnlyOpenAIsPageReturningToThisMac() throws {
        let good = Self.signInPage
        func page(_ text: String) throws -> URL? {
            try JSONDecoder().decode(CodexDevice.Event.self, from: JSONEncoder().encode(["page": text])).browserPage
        }
        #expect(try page(good)?.absoluteString == good)
        for bad in [good.replacingOccurrences(of: "https://", with: "http://"),
                    good.replacingOccurrences(of: "auth.openai.com", with: "auth.openai.com.example.invalid"),
                    good.replacingOccurrences(of: "auth.openai.com", with: "user@auth.openai.com"),
                    good.replacingOccurrences(of: "auth.openai.com", with: "auth.openai.com:8443"),
                    good.replacingOccurrences(of: "/oauth/authorize", with: "/other"),
                    good.replacingOccurrences(of: "127.0.0.1%3A", with: "example.invalid%3A"),
                    good + "&redirect_uri=http%3A%2F%2Fexample.invalid%3A1%2Fauth%2Fcallback",
                    "file:///etc/passwd", "", CodexDevice.page] {
            #expect(try page(bad) == nil, "\(bad)")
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
        [ "$action" = login ] || exit 5
        echo '{"page":"https://auth.openai.com/codex/device","code":"DEMO-ONLY"}'
        for i in 1 2 3 4 5 6 7 8 9 10; do
            [ -e shown ] && break
            /bin/sleep 0.2
        done
        [ -e shown ] || exit 4
        echo '{"status":"signed_in"}'
        """#
        try Data(script.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        var shown: [String] = []
        try await CodexDevice.run(root: root, method: .code) {
            if case .code(let code) = $0 { shown.append(code) }
            FileManager.default.createFile(atPath: root.appending(path: "shown").path, contents: nil)
        }
        #expect(shown == ["DEMO-ONLY"])
    }

    /// Cancel must wait for the helper, which still holds the plan's lock, so that Try again works.
    @Test @MainActor func cancellingTheBrowserSignInWaitsForTheHelperAndCanBeTriedAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appendingPathComponent(".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = #"""
        #!/bin/sh
        [ ! -e lock ] || { echo '{"status":"busy"}'; exit 0; }
        : > lock
        read action
        [ "$action" = browser ] || exit 5
        echo '{"page":"PAGE"}'
        if [ -e second ]; then /bin/rm lock; echo '{"status":"signed_in"}'; exit 0; fi
        read stop
        /bin/sleep 0.5
        : > second
        /bin/rm lock
        echo '{"status":"unavailable"}'
        """#.replacingOccurrences(of: "PAGE", with: Self.signInPage)
        try Data(script.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let lock = root.appending(path: "lock").path
        var pages = 0
        var running: Task<Void, Error>?
        running = Task { try await CodexDevice.run(root: root) { _ in pages += 1; running?.cancel() } }
        await #expect(throws: CancellationError.self) { try await running?.value }
        #expect(pages == 1 && !FileManager.default.fileExists(atPath: lock))
        try await CodexDevice.run(root: root) { _ in pages += 1 }
        #expect(pages == 2)
    }
}
