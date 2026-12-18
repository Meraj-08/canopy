// Built alongside the production client by smoke-live.py. Interactive, opt in only.
import AppKit
import ApplicationServices

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private let bundle = "com.apple.TextEdit"

@MainActor
private struct Draft {
    let file: URL
    let editor: NSRunningApplication

    static func open() async throws -> Draft {
        guard AXIsProcessTrusted() else {
            throw Failure("Accessibility access required for this runner. No desktop input attempted.")
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Canopy-live-\(UUID().uuidString).txt")
        try Data().write(to: url, options: .withoutOverwriting)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.addsToRecentItems = false
        configuration.activates = true
        let app = try await NSWorkspace.shared.open(
            [url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
            configuration: configuration)
        let draft = Draft(file: url, editor: app)
        for _ in 0..<50 {
            if draft.text == "" { return draft }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure("Could not confirm the temporary TextEdit editor. No input attempted. \(url.path)")
    }

    private func attribute(_ ui: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ui, key as CFString, &value) == .success else { return nil }
        return value
    }

    private func child(_ ui: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(ui, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private var app: AXUIElement { AXUIElementCreateApplication(editor.processIdentifier) }

    private var window: AXUIElement? {
        guard editor.bundleIdentifier == bundle, !editor.isTerminated,
              let window = child(app, kAXFocusedWindowAttribute),
              let document = attribute(window, kAXDocumentAttribute) as? String,
              let actual = URL(string: document), actual.isFileURL,
              actual.resolvingSymlinksInPath().path == file.resolvingSymlinksInPath().path
        else { return nil }
        return window
    }

    // Independent readback, separate from the executor's own evidence.
    var text: String? {
        guard let window, let field = child(app, kAXFocusedUIElementAttribute),
              let owner = child(field, kAXWindowAttribute), CFEqual(window, owner),
              attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole
        else { return nil }
        return attribute(field, kAXValueAttribute) as? String
    }

    func close(expected: String) async {
        // Never close an unrelated window, send global shortcuts, or answer dialogs.
        if let window, text == expected, let close = child(window, kAXCloseButtonAttribute),
           AXUIElementPerformAction(close, kAXPressAction as CFString) == .success {
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(100))
                if let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement],
                   !windows.contains(where: { CFEqual($0, window) }),
                   let bytes = try? Data(contentsOf: file), bytes.isEmpty || bytes == Data(expected.utf8) {
                    do { try FileManager.default.removeItem(at: file); return }
                    catch { break }
                }
            }
        }
        print("Temporary draft retained for inspection: \(file.path)")
    }
}

@main @MainActor
private enum LiveBrainSmoke {
    static func main() async {
        do {
            guard CommandLine.arguments.count == 3,
                  let port = UInt16(CommandLine.arguments[1]),
                  let url = URL(string: "ws://127.0.0.1:\(port)/v1/session"),
                  let token = ProcessInfo.processInfo.environment["CANOPY_OWNER_TOKEN"], !token.isEmpty
            else { throw Failure("Start via scripts/smoke-live.py") }
            let scenario = CommandLine.arguments[2]
            let launch = ["launch", "voice", "loop", "local", "model"].contains(scenario)
            let client = BrainConnection(url: url, ownerToken: token)
            try await client.connect(mode: launch ? .drive : .background,
                                     targetApp: launch ? nil : bundle, driveConsent: launch)
            let draft = scenario == "textedit" ? try await Draft.open() : nil
            do {
                if scenario == "model" {
                    try await checkModel(client, token: token)
                } else if scenario == "loop" || scenario == "local" {
                    try await checkLoop(client, token: token, local: scenario == "local")
                } else {
                    try await exercise(client, token: token, draft: draft, launch: launch, voice: scenario == "voice")
                }
                await client.stopAndDisconnect()
                await draft?.close(expected: "Canopyनमस्ते")
            } catch {
                await client.stopAndDisconnect()
                if let draft { print("Inspect temporary document at \(draft.file.path)") }
                throw error
            }
        } catch {
            print("Live smoke failed: \(error)")
            exit(1)
        }
    }

    // The model chooses the actions. This independent oracle limits their effects
    // and checks real foreground processes, even if a provider claims completion.
    static func checkModel(_ client: BrainConnection, token: String) async throws {
        let previous = NSWorkspace.shared.frontmostApplication
        let allowed = ["com.apple.calculator", bundle]
        defer {
            if let active = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
               allowed.contains(active) { previous?.activate() }
        }
        let config = NSWorkspace.OpenConfiguration()
        config.addsToRecentItems = false
        let initial = try await NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: config)
        let executor = DesktopActionExecutor(ownerToken: token)
        let stream = await client.eventStream()
        var events = stream.makeAsyncIterator()
        guard case .sessionCreated(let sid) = await events.next(), initial.isActive,
              executor.observe()?.bundleID == bundle else { throw Failure("Cannot prepare TextEdit") }
        try await client.sendAXElements([], activeApp: bundle)
        let start = Date()
        try await client.sendTextRequest("Bring Calculator to the foreground first, then switch back to TextEdit. Finish with TextEdit frontmost.")
        var opened: [String] = []
        var current = bundle
        while let event = await events.next() {
            switch event {
            case .execute(let action):
                let next = action.args.target.flatMap { DesktopAppLauncher.applications[$0.lowercased()] }
                let activation = action.kind == "open" && opened.count < allowed.count && next == allowed[opened.count]
                guard action.permit?.targetApp == current,
                      activation || (action.kind == "verify" && action.args.expect == current)
                else { throw Failure("Unexpected model action or wrong target") }
                let result = await executor.execute(action, sessionID: sid, mode: .drive)
                if activation { current = allowed[opened.count]; opened.append(current) }
                guard result.verified, let observed = executor.observe(), observed.bundleID == current,
                      NSWorkspace.shared.frontmostApplication?.bundleIdentifier == current
                else { throw Failure("Foreground check failed: \(result.message)") }
                try await client.sendAXElements([], activeApp: current)
                try await client.sendActionResult(id: action.id, result: result)
                print("Verified \(action.kind) \(current)")
            case .taskUpdated(let status, let summary):
                guard status == "completed", opened == allowed,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == initial.processIdentifier
                else { throw Failure("Incomplete model task: \(status) \(summary)") }
                print("PASS: live planner, Calculator → TextEdit, goal review (\(Int(Date().timeIntervalSince(start)*1000)) ms)")
                return
            case .error(let message): throw Failure(message)
            default: continue
            }
        }
        throw Failure("Connection ended before model completion")
    }

    static func checkLoop(_ client: BrainConnection, token: String, local: Bool) async throws {
        let executor = DesktopActionExecutor(ownerToken: token)
        let stream = await client.eventStream()
        var events = stream.makeAsyncIterator()
        guard case .sessionCreated(let sid) = await events.next(), let first = executor.observe()
        else { throw Failure("Missing session or foreground app") }
        try await client.sendAXElements([], activeApp: first.bundleID)
        try await client.sendTextRequest(local ? "open Calculator फिर टेक्स्ट एडिट खोलो" : "Check Calculator and then verify TextEdit")
        for (name, id) in [("Calculator", "com.apple.calculator"), ("TextEdit", bundle)] {
            for kind in (local ? ["open"] : ["open", "verify"]) {
                guard case .execute(let action) = await events.next(), action.kind == kind,
                      kind == "open" ? action.args.target == name : action.args.expect == id
                else { throw Failure("Unexpected step before \(kind) \(name)") }
                let result = await executor.execute(action, sessionID: sid, mode: .drive)
                guard result.verified, let observed = executor.observe(), observed.bundleID == id
                else { throw Failure("Failed \(kind) \(name): \(result.message)") }
                try await client.sendAXElements([], activeApp: observed.bundleID)
                try await client.sendActionResult(id: action.id, result: result)
                print("PASS: \(kind) \(id)")
            }
        }
        guard case .taskUpdated("completed", _) = await events.next()
        else { throw Failure("Task did not complete after verified results") }
        print(local ? "PASS: bilingual multi-app task" : "PASS: verified multi-step task (fixture planner, real desktop)")
    }

    static func exercise(_ client: BrainConnection, token: String, draft: Draft?, launch: Bool, voice: Bool) async throws {
        let executor = DesktopActionExecutor(ownerToken: token,
            requiredPID: draft?.editor.processIdentifier, requiredDocument: draft?.file)
        let stream = await client.eventStream()
        var events = stream.makeAsyncIterator()
        guard case .sessionCreated(let sessionID) = await events.next() else {
            throw Failure("Missing authenticated handshake")
        }
        var expected = ""
        let steps = voice ? [("offline voice", "Calculator")] : launch
            ? [("open Calculator", "Calculator"), ("TextEdit खोलो", "TextEdit")]
            : [("type Canopy", "Canopy"), ("लिखो नमस्ते", "नमस्ते")]
        for (request, payload) in steps {
            var target = bundle
            let destination = payload == "Calculator" ? "com.apple.calculator" : bundle
            if launch {
                guard let before = executor.observe() else { throw Failure("No permitted foreground app") }
                target = before.bundleID
                // Launch only requires app identity. Do not send arbitrary UI content.
                try await client.sendAXElements([], activeApp: target)
            } else if let draft {
                guard draft.text == expected, let snapshot = executor.observe(bundleID: bundle),
                      snapshot.bundleID == bundle else { throw Failure("Temporary document lost focus") }
                try await client.sendAXElements(snapshot.elements, activeApp: bundle)
            } else {
                let field = AXElementSnapshot(ref: 1, role: "AXTextArea", label: "Test", frame: [0, 0, 100, 100], focused: true)
                try await client.sendAXElements([field], activeApp: bundle)
            }
            if voice {
                let env = ProcessInfo.processInfo.environment
                guard let path = env["CANOPY_SMOKE_PCM"] else { throw Failure("Missing audio") }
                try await client.setLive(true, languageHint: env["CANOPY_SMOKE_LANG"] ?? "auto")
                guard case .liveState("listening") = await events.next() else {
                    throw Failure("Local transcription unavailable")
                }
                let samples = try Data(contentsOf: URL(fileURLWithPath: path)) + Data(count: 32000)
                for offset in stride(from: 0, to: samples.count, by: 2048) {
                    let bytes = samples.subdata(in: offset..<min(offset + 2048, samples.count))
                    try await client.sendAudioPCM16(bytes, seq: UInt32(offset / 2048))
                }
            } else {
                try await client.sendTextRequest(request)
            }
            var dispatched = false
            var finished = false
            while !finished {
                guard let event = await events.next() else { throw Failure("Stream ended early") }
                switch event {
                case .execute(let action):
                    guard !dispatched, action.permit?.targetApp == target,
                          action.kind == (launch ? "open" : "type"),
                          (launch ? action.args.target : action.args.text) == payload
                    else { throw Failure("Unexpected dispatch") }
                    dispatched = true
                    let result: DesktopResult
                    if launch {
                        result = await executor.execute(action, sessionID: sessionID, mode: .drive)
                        guard result.ok, result.verified, !result.evidence.isEmpty,
                              let after = executor.observe(), after.bundleID == destination,
                              NSWorkspace.shared.frontmostApplication?.bundleIdentifier == destination
                        else { throw Failure("Foreground verification failed. \(result.message)") }
                        try await client.sendAXElements([], activeApp: after.bundleID)
                    } else if let draft {
                        guard draft.text == expected else { throw Failure("Document changed before typing") }
                        result = await executor.execute(action, sessionID: sessionID, mode: .background)
                        expected += payload
                        guard result.ok, result.verified, !result.evidence.isEmpty, draft.text == expected
                        else { throw Failure("AX readback failed. \(result.message)") }
                    } else {
                        var permits = LocalPermitGuard()
                        guard permits.authorize(action, ownerToken: token, sessionID: sessionID,
                                                bundleID: bundle, now: Date().timeIntervalSince1970)
                        else { throw Failure("Invalid dispatch permit") }
                        result = DesktopResult(ok: true, verified: false, message: "No evidence", evidence: "", retryable: false)
                    }
                    try await client.sendActionResult(id: action.id, result: result)
                case .taskUpdated(let status, let summary):
                    guard dispatched, status == (draft == nil && !launch ? "unverified" : "completed") else {
                        throw Failure("Unexpected task outcome: \(status) \(summary)")
                    }
                    if let draft, draft.text != expected { throw Failure("Wrong final text") }
                    let check = launch ? destination : draft == nil ? "protocol only" : "TextEdit AX"
                    print("PASS: \(request) → \(status) (\(check))")
                    finished = true
                case .error(let detail): throw Failure(detail)
                case .disconnected: throw Failure("Client disconnected")
                default: continue
                }
            }
        }
    }
}
