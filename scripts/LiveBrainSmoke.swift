// Built alongside the production client by smoke-live.py. Interactive, opt in only.
import AppKit
import ApplicationServices

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private let bundle = "com.apple.TextEdit"

@MainActor
struct Draft {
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
        for _ in 0..<100 {
            if draft.text == "" { return draft }
            try await Task.sleep(for: .milliseconds(100))
        }
        let detail: String
        if app.isTerminated || app.bundleIdentifier != bundle { detail = "TextEdit process changed" }
        else if draft.window == nil { detail = "focused window or document URL did not match" }
        else if draft.text == nil { detail = "focused text area or readable value unavailable" }
        else { detail = "draft is no longer blank" }
        throw Failure("Could not confirm the temporary editor (\(detail)). No input attempted. \(url.path)")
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
              AXEditorEvidence.matchesDocument(attribute(window, kAXDocumentAttribute), required: file)
        else { return nil }
        return window
    }

    struct Sample {
        let window, field: AXUIElement
        let text: String
        let selection: NSRange?
    }

    // Independently resolve and re-read the focused draft. Never combine one
    // editor's text with a second editor's selection during a focus transition.
    var sample: Sample? {
        guard let window, let field = child(app, kAXFocusedUIElementAttribute),
              child(field, kAXWindowAttribute) == window,
              attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole,
              let text = field.editorText else { return nil }
        let selection = field.selectedRange
        guard self.window == window, child(app, kAXFocusedUIElementAttribute) == field,
              child(field, kAXWindowAttribute) == window else { return nil }
        return Sample(window: window, field: field, text: text, selection: selection)
    }

    var text: String? { sample?.text }
    var selection: NSRange? { sample?.selection }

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
    // AppKit must own the main event loop when a real nonactivating panel is
    // present. Pumping NSEvents from an async main task re-enters libdispatch.
    static func main() {
        if CommandLine.arguments.last != "protocol" {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                if CommandLine.arguments.last == "panel-only" {
                    await ReviewSmoke.checkPanel()
                } else {
                    await run()
                }
                exit(0)
            }
            app.run()
        } else {
            Task { @MainActor in
                await run()
                exit(0)
            }
            dispatchMain()
        }
    }

    static func run() async {
        do {
            guard CommandLine.arguments.count == 3,
                  let port = UInt16(CommandLine.arguments[1]),
                  let url = URL(string: "ws://127.0.0.1:\(port)/v1/session"),
                  let token = ProcessInfo.processInfo.environment["CANOPY_OWNER_TOKEN"], !token.isEmpty
            else { throw Failure("Start via scripts/smoke-live.py") }
            let scenario = CommandLine.arguments[2]
            let launch = ["launch", "voice", "loop", "local", "model", "visual"].contains(scenario)
            let gate = LiveExecutionAuthority(mode: launch ? .drive : .background)
            let detector = launch ? HumanTakeoverDetector(revoking: gate) : nil
            detector?.arm(initialCursor: CGEvent(source: nil)?.location)
            guard gate.admit(detector: detector) else { throw Failure("Drive requires Input Monitoring") }
            defer { detector?.stopLiveMonitor() }
            let client = BrainConnection(url: url, ownerToken: token, authority: gate)
            let usesLiveRoute = scenario == "voice" || scenario == "visual"
            try await client.connect(mode: launch ? .drive : .background,
                                     targetApp: launch ? nil : bundle, driveConsent: launch,
                                     reportTaskStarts: usesLiveRoute || ["model", "review"].contains(scenario),
                                     refreshVoice: usesLiveRoute)
            let draft = ["textedit", "native", "review"].contains(scenario) ? try await Draft.open() : nil
            do {
                if scenario == "model" || scenario == "visual" {
                    try await checkModel(client, token: token, visual: scenario == "visual")
                } else if scenario == "review", let draft {
                    try await ReviewSmoke.run(client: client, token: token, draft: draft)
                } else if scenario == "native", let draft {
                    try await WindowSmoke.run(editor: draft.editor, file: draft.file, authority: gate)
                    try await background(client, token: token, draft: draft)
                } else if scenario == "loop" || scenario == "local" {
                    try await checkLoop(client, token: token, local: scenario == "local")
                } else {
                    try await exercise(client, token: token, draft: draft, launch: launch, voice: scenario == "voice")
                }
                await client.stopAndDisconnect()
                await draft?.close(expected: scenario == "review" ? "send email" : "Canopyनमस्ते")
            } catch {
                await client.stopAndDisconnect()
                if let draft {
                    if draft.text == "" { await draft.close(expected: "") }
                    else { print("Inspect temporary document at \(draft.file.path)") }
                }
                throw error
            }
        } catch {
            print("Live smoke failed: \(error)")
            exit(1)
        }
    }

    // The model chooses the actions. This independent oracle limits their effects
    // and checks real foreground processes, even if a provider claims completion.
    static func checkModel(_ client: BrainConnection, token: String, visual: Bool) async throws {
        let previous = NSWorkspace.shared.frontmostApplication
        let card = visual ? try VisualSmoke.card() : nil
        let allowed = card?.expected ?? ["com.apple.calculator", bundle]
        defer {
            if let active = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
               allowed.contains(active) { previous?.activate() }
        }
        let config = NSWorkspace.OpenConfiguration()
        config.addsToRecentItems = false
        let initial = try await NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: config)
        for _ in 0..<40 {
            if initial.isActive && NSWorkspace.shared.frontmostApplication == initial { break }
            try await Task.sleep(for: .milliseconds(75))
        }
        let executor = DesktopActionExecutor(ownerToken: token, authority: client.authority)
        let stream = await client.eventStream()
        var events = stream.makeAsyncIterator()
        guard case .sessionCreated(let sid) = await events.next(),
              executor.observe()?.bundleID == bundle else { throw Failure("Cannot prepare TextEdit") }
        if visual {
            let route = VoiceRoute(selection: UUID(), language: "en")
            try await client.setLive(true, route: route)
            guard case .voiceReady(let ready) = await events.next(), ready == route
            else { throw Failure("Live mode unavailable") }
        }
        try await client.sendAXElements([], activeApp: bundle)
        if let card { try await client.sendScreenFrame(jpeg: card.jpeg, seq: 1) }
        let start = Date()
        try await client.sendTextRequest(visual
            ? "Use the two app names in the test card image. Open each once from left to right, including the first even if already active. Finish after both activations."
            : "Bring Calculator to the foreground first, then switch back to TextEdit. Finish with TextEdit frontmost.")
        guard case .taskStarted(.drive, let app) = await events.next(), app == bundle else {
            throw Failure("Missing scoped task start")
        }
        var opened: [String] = []
        var current = bundle
        while let event = await events.next() {
            switch event.lifecycleEvent {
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
                try await client.sendAXElements([], activeApp: current, after: action.id)
                if let card { try await client.sendScreenFrame(jpeg: card.jpeg, seq: UInt32(opened.count + 1)) }
                try await client.sendActionResult(id: action.id, result: result)
                print("Verified \(action.kind) \(current)")
            case .taskUpdated(let status, let summary):
                guard status == "completed", opened == allowed,
                      NSWorkspace.shared.frontmostApplication?.bundleIdentifier == allowed.last
                else { throw Failure("Incomplete model task: \(status) \(summary)") }
                print("PASS: live planner, \(allowed), visual=\(visual), goal review (\(Int(Date().timeIntervalSince(start)*1000)) ms)")
                return
            case .error(let message): throw Failure(message)
            default: continue
            }
        }
        throw Failure("Connection ended before model completion")
    }

    static func background(_ client: BrainConnection, token: String, draft: Draft) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.addsToRecentItems = false
        let other = try await NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/Calculator.app"), configuration: config)
        for _ in 0..<40 {
            if other.isActive { break }
            try await Task.sleep(for: .milliseconds(75))
        }
        let executor = DesktopActionExecutor(ownerToken: token,
            requiredPID: draft.editor.processIdentifier, requiredDocument: draft.file, authority: client.authority)
        let stream = await client.eventStream()
        var events = stream.makeAsyncIterator()
        guard case .sessionCreated(let sid) = await events.next(), other.isActive else {
            throw Failure("No separate foreground app")
        }
        let expected = "Canopyनमस्ते"
        let length = expected.utf16.count
        let steps: [(String, String, String, NSRange?)] = [
            ("type Canopy", "type", "Canopy", nil), ("लिखो नमस्ते", "type", expected, nil),
            ("press cmd+a", "press", expected, NSRange(location: 0, length: length)),
            ("press right", "press", expected, NSRange(location: length, length: 0)),
            ("press cmd+up", "press", expected, NSRange(location: 0, length: 0)),
            ("press cmd+down", "press", expected, NSRange(location: length, length: 0))
        ]
        var prior = ""
        for (request, kind, value, range) in steps {
            guard other.isActive, draft.text == prior, let snapshot = executor.observe(bundleID: bundle)
            else { throw Failure("Background editor changed before \(request)") }
            try await client.sendAXElements(snapshot.elements, activeApp: bundle)
            try await client.sendTextRequest(request)
            var dispatched = false
            while true {
                guard let event = await events.next() else { throw Failure("Closed during background test") }
                if case .budgetUpdate = event { continue }
                if case .taskUpdated("completed", _) = event.lifecycleEvent, dispatched { break }
                guard case .execute(let action) = event, !dispatched, action.kind == kind,
                      action.permit?.targetApp == bundle, draft.text == prior, other.isActive,
                      kind == "press" ? action.args.keys == String(request.dropFirst(6)) :
                        action.args.text == String(value.dropFirst(prior.count)) else {
                    throw Failure("Rejected unexpected background action for \(request)")
                }
                dispatched = true
                let cursor = NSEvent.mouseLocation
                let result = await executor.execute(action, sessionID: sid, mode: .background)
                guard result.verified, other.isActive, draft.text == value,
                      range == nil || range == draft.selection, NSEvent.mouseLocation == cursor,
                      let after = executor.observe(bundleID: bundle)
                else { throw Failure("Background state check failed for \(request): \(result.message)") }
                try await client.sendAXElements(after.elements, activeApp: bundle)
                try await client.sendActionResult(id: action.id, result: result)
            }
            prior = value
        }
        print("PASS: background English and Hindi editing and selection with Calculator frontmost")
    }

    static func checkLoop(_ client: BrainConnection, token: String, local: Bool) async throws {
        let executor = DesktopActionExecutor(ownerToken: token, authority: client.authority)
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
        guard case .taskUpdated("completed", _) = await events.next()?.lifecycleEvent
        else { throw Failure("Task did not complete after verified results") }
        print(local ? "PASS: bilingual multi-app task" : "PASS: verified multi-step task (fixture planner, real desktop)")
    }

    static func exercise(_ client: BrainConnection, token: String, draft: Draft?, launch: Bool, voice: Bool) async throws {
        let executor = DesktopActionExecutor(ownerToken: token,
            requiredPID: draft?.editor.processIdentifier, requiredDocument: draft?.file, authority: client.authority)
        let stream = await client.eventStream()
        var events = stream.makeAsyncIterator()
        guard case .sessionCreated(let sessionID) = await events.next() else {
            throw Failure("Missing authenticated handshake")
        }
        var expected = ""
        let steps = voice ? [("offline voice", "Calculator")] : launch
            ? [("open Calculator", "Calculator"), ("TextEdit खोलो", "TextEdit")]
            : [("type Canopy", "Canopy"), ("लिखो नमस्ते", "नमस्ते")]
        for (index, step) in steps.enumerated() {
            let (request, payload) = step
            let protocolOnly = draft == nil && !launch
            let simulateUncertainty = protocolOnly && index == steps.count - 1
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
                let route = VoiceRoute(selection: UUID(), language: env["CANOPY_SMOKE_LANG"] ?? "auto")
                try await client.setLive(true, route: route)
                guard case .voiceReady(let ready) = await events.next(), ready == route else {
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
                switch event.lifecycleEvent {
                case .voiceObservation(let id):
                    guard voice, !dispatched, let fresh = executor.observe(), fresh.bundleID == target else {
                        throw Failure("Voice target changed")
                    }
                    // The launch scenario only shares app identity, never the foreground controls.
                    let identity = DesktopObservation(bundleID: target, elements: [], scopeID: fresh.scopeID,
                                                      scanStatus: fresh.scanStatus, layer: fresh.layer)
                    try await client.replyToVoiceQuery(id, observation: identity)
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
                        try await client.sendAXElements([], activeApp: after.bundleID, after: voice ? action.id : nil)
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
                        // Keep the first fixture provably unsent so the next
                        // independent request can still exercise its permit.
                        result = simulateUncertainty
                            ? DesktopResult(ok: true, verified: false, message: "No evidence", evidence: "",
                                            retryable: false, dispatchCertainty: .possiblySent)
                            : .refused("Protocol fixture did not send input")
                    }
                    try await client.sendActionResult(id: action.id, result: result)
                case .taskUpdated(let status, let summary):
                    let expectedStatus = protocolOnly ? (simulateUncertainty ? "unverified" : "failed") : "completed"
                    guard dispatched, status == expectedStatus else {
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
