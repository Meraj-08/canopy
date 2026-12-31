import Foundation
import Testing
@testable import CanopyBrainClient

/// Fixture apps only. No Accessibility call or input event is made here.
@MainActor
struct GeneralActionTests {
    private final class App {
        var writes = 0
        var asked: [String] = []
        var answer = true
        var current = true
        var ready = true
        var windows = [1, 2]
        var focused: Int? = 1
        var main: Int? = 1
        var behind = false
        var owner: pid_t? = 42
        var document = "fixture"
        var opening = GeneralAction.WindowOpening<Int>(nil)
        var onEffect: () -> Void = {}
        @MainActor func grounded() -> Bool {
            let valid = GeneralAction.matchesWindow(1, windows: windows, focused: focused, main: main,
                                        behind: behind, owner: owner, pid: 42,
                                        document: document, observedDocument: "fixture")
            return opening.grounded(valid ? windows : nil)
        }
        var requireVerification = false
        var risk = ActionRisk.run
        var effect = GeneralAction.Effect.none
        var delivery = GeneralAction.Delivery.delivered
        var onReady: () -> Void = {}
        var onAsk: () -> Void = {}
        var onWrite: () -> Void = {}
    }

    private func action(kind: String = "ax_press", expect: String? = nil, review: String? = nil, expires: Double = 60) throws -> DesktopAction {
        var args: [String: Any] = [:]
        if let expect { args["expect"] = expect }
        if let review { args["review"] = review }
        let now = Date().timeIntervalSince1970
        let wire: [String: Any] = ["cmd_id": "c", "kind": kind, "element": 1, "args": args, "permit": [
            "permit_id": "p", "session_id": "s", "cmd_id": "c", "target_app": "com.example.app",
            "issued_at": now, "expires_at": now + expires, "frame_seq": 0, "signature": String(repeating: "0", count: 64)
        ]]
        return try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
    }

    private func gate() throws -> LiveExecutionAuthority {
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        return gate
    }

    private func run(_ app: App, kind: String = "ax_press", review: String? = nil, expires: Double = 60, approvals: Bool = true,
                     gate: LiveExecutionAuthority? = nil) async throws -> DesktopResult {
        let gate = try gate ?? self.gate()
        let action = try action(kind: kind, review: review, expires: expires)
        let revision = try #require(gate.activeRevision)
        try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
        let result = await GeneralAction.perform(action, authority: gate, risk: app.risk,
            confirm: approvals ? { app.asked.append($0); app.onAsk(); return app.answer } : nil,
            current: { app.current }, recheck: { app.risk },
            ready: { app.onReady(); return app.ready }, requireVerification: app.requireVerification,
            grounded: app.grounded, openedWindow: {
                guard let focused = app.focused else { return false }
                return app.opening.opened(focused, in: app.windows)
            },
            write: { app.opening.freezeBeforeWrite(); app.writes += 1; app.onWrite(); return app.delivery },
            effect: { app.onEffect(); return app.effect },
            evidence: "Pressed.", timing: .init(settle: .milliseconds(60), interval: .milliseconds(10)))
        return gate.endCommand(result)
    }

    @Test func createdEditorChangesDuringCoverCheck() async throws {
        let app = App()
        let gate = try gate()
        let edit = try action(kind: "type", expect: "new_document", review: "required")
        let revision = try #require(gate.activeRevision)
        try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
        let outcome = await GeneralAction.perform(edit, authority: gate, risk: .run,
            confirm: { app.asked.append($0); return true },
            current: { true }, recheck: { .run }, ready: { app.ready },
            precommit: { app.ready = false; return nil },
            write: { app.writes += 1; return .delivered }, effect: { .none }, evidence: "Fixture")
        let result = gate.endCommand(outcome)
        #expect(app.asked.count == 1)
        #expect(!app.ready)
        #expect(!result.ok)
        #expect(app.writes == 0)
    }

    enum PixelChange: CaseIterable { case expired, changed, unchanged }

    @Test(arguments: PixelChange.allCases)
    func pixelFrameDuringFinalGrounding(_ change: PixelChange) async throws {
        let scope = WindowCaptureScope(pid: 42, bundle: "com.example.app", windowID: 15,
                                       bounds: CGRect(x: 0, y: 0, width: 640, height: 480), display: nil)
        let cache = WindowFrameCache(scope: scope, generation: 8)
        let frame = CapturedObservationFrame(seq: 1, jpeg: Data([12]), captureGeneration: 8,
            scope: scope, sample: Array(repeating: 12, count: 256), timestamp: 1)
        try #require(cache.publishStill(frame))
        let bound = VisualFrameBinding(frame, layoutRevision: 0)
        var now = 1.0
        func matches() -> Bool { cache.matches(bound, now: now) }
        let gate = try gate()
        let click = try action(kind: "pixel_click")
        try #require(gate.beginCommand(revision: #require(gate.activeRevision),
                                       expiresAt: Date().timeIntervalSince1970 + 60))
        var checkedCover = false
        var writes = 0
        let result = await GeneralAction.perform(click, authority: gate, risk: .ask("Click?"),
            confirm: { _ in true }, current: matches, recheck: { .ask("Click?") },
            grounded: {
                guard checkedCover, writes == 0 else { return true }
                switch change {
                case .expired: now = frame.timestamp + WindowFrameCache.maxAge + 0.1
                case .changed:
                    now = 2
                    #expect(cache.admit(timestamp: now, sample: Array(repeating: 160, count: 256), now: now))
                case .unchanged: break
                }
                return true
            }, precommit: {
                checkedCover = true
                return nil
            }, pixelImageMatches: matches, write: {
                writes += 1
                return .delivered
            }, effect: { .verified("Clicked") }, evidence: "Clicked")
        let outcome = gate.endCommand(result)
        #expect(checkedCover)
        #expect(writes == (change == .unchanged ? 1 : 0))
        if change == .unchanged {
            #expect(outcome.verified)
        } else {
            #expect(outcome.dispatchCertainty == .notSent)
            #expect(!outcome.retryable)
        }
        #expect(!gate.hasUnresolvedWrite)
    }

    @Test func staleOrAmbiguousWindowAfterApprovalNeverWrites() async throws {
        let changes: [(App) -> Void] = [
            { $0.windows = [2] }, { $0.windows = [1, 1] }, { $0.windows = [] },
            { $0.focused = 2 }, { $0.main = 2 }, { $0.focused = nil },
            { $0.behind = true; $0.focused = nil },
            { $0.owner = 99 }, { $0.owner = nil }, { $0.document = "replacement" }
        ]
        for change in changes {
            let app = App()
            app.risk = .ask("Review fixture")
            app.onReady = { [unowned app] in change(app) }
            let result = try await run(app)
            #expect(app.asked.count == 1 && app.writes == 0)
            #expect(result.dispatchCertainty == .notSent && !result.retryable)
        }
    }

    @Test func soleBackgroundMainWindowCanProveItsOwnEffect() async throws {
        let app = App()
        app.behind = true
        app.windows = [1]
        app.focused = nil
        app.effect = .verified("Fixture matched")
        let result = try await run(app)
        #expect(app.writes == 1 && result.verified)
    }

    @Test(arguments: [false, true])
    func matchingEffectAcrossWindowSwitchIsUncertain(duringRead: Bool) async throws {
        let app = App()
        app.effect = .verified("Fixture matched")
        var reads = 0
        app.onWrite = { [unowned app] in if !duringRead { app.focused = 2 } }
        app.onEffect = { [unowned app] in reads += 1; app.focused = 2 }
        let result = try await run(app)
        #expect(reads == (duringRead ? 1 : 0))
        #expect(app.writes == 1 && !result.ok && !result.verified && !result.retryable)
        #expect(result.dispatchCertainty == .possiblySent && result.evidence.isEmpty)
    }

    private func fileItem(_ bundle: String, _ label: String) -> RiskControl {
        var item = RiskControl(role: "AXMenuItem", label: label, bundle: bundle, surface: .menu)
        item.menuBar = "File"
        return item
    }

    @Test func onlyExactTopLevelWindowCommandsQualify() {
        #expect(GeneralAction.WindowCommand(fileItem("com.apple.TextEdit", "New")) == .textEdit)
        #expect(GeneralAction.WindowCommand(fileItem("com.apple.mail", "New Message")) == .mail)
        #expect(GeneralAction.WindowCommand(fileItem("com.apple.finder", "New Finder Window")) == .finder)
        #expect(GeneralAction.WindowCommand(fileItem("com.apple.finder", "New Tab")) == nil)
        #expect(GeneralAction.WindowCommand(fileItem("com.example", "New")) == nil)
        var nested = fileItem("com.apple.TextEdit", "New")
        nested.menuParents = ["Templates"]
        #expect(GeneralAction.WindowCommand(nested) == nil)
    }

    @Test(arguments: ["press", "menu"])
    func windowAddedWhileAskingIsAlreadyInBaseline(kind: String) async throws {
        let app = App()
        app.opening = .init(fileItem("com.apple.TextEdit", "New"))
        app.risk = .ask("Review fixture")
        app.onAsk = { [unowned app] in app.windows.append(3) }
        app.onReady = { [unowned app] in app.windows.append(4) }
        app.onWrite = { [unowned app] in app.focused = 3 }
        let result = try await run(app, kind: kind)
        #expect(app.opening.before == [1, 2, 3, 4])
        #expect(app.writes == 1 && result.dispatchCertainty == .possiblySent && !result.retryable)
    }

    @Test(arguments: ["press", "menu"])
    func composeWindowAppearingDuringSelectionIsAlreadyInBaseline(kind: String) async throws {
        let app = App()
        app.opening = .init(fileItem("com.apple.mail", "New Message"))
        let gate = try gate()
        try #require(gate.beginCommand(revision: #require(gate.activeRevision),
                                       expiresAt: Date().timeIntervalSince1970 + 60))
        var finalRead = false
        let result = await GeneralAction.perform(try action(kind: kind), authority: gate, risk: .run,
            confirm: nil, selectionMatches: {
                if finalRead { app.windows.append(3) }
                return true
            }, selectionReady: { finalRead = true; return true },
            current: { true }, recheck: { .run }, grounded: app.grounded,
            openedWindow: { app.opening.opened(3, in: app.windows) },
            write: { app.opening.freezeBeforeWrite(); app.writes += 1; app.focused = 3; return .delivered },
            effect: { .none }, evidence: "")
        #expect(app.opening.before == [1, 2, 3])
        #expect(!app.opening.opened(3, in: app.windows))
        #expect(result.dispatchCertainty == .possiblySent)
    }

    @Test func ambiguousAdditionsCannotEstablishANewWindow() {
        var opening = GeneralAction.WindowOpening<Int>(fileItem("com.apple.mail", "New Message"))
        let initial = opening.grounded([1])
        opening.freezeBeforeWrite()
        let readback = opening.grounded([1, 2])
        #expect(initial && readback)
        #expect(opening.before == [1])
        #expect(!opening.opened(2, in: [1, 2, 3]))
    }

    @Test(arguments: ["press", "menu"])
    func expectedNewWindowOnlyReportsDispatch(kind: String) async throws {
        let app = App()
        app.opening = .init(fileItem("com.apple.finder", "New Finder Window"))
        app.onWrite = { [unowned app] in app.windows.append(3); app.focused = 3 }
        app.effect = .verified("Unrelated editor")
        let result = try await run(app, kind: kind)
        #expect(app.writes == 1 && !result.verified && result.dispatchCertainty == .dispatched)
    }

    @Test(arguments: ["ax_press", "click", "ax_set", "type", "select"], [true, false])
    func stopDuringIdentityScanDoesNotAskOrRetry(kind: String, incomplete: Bool) async throws {
        let gate = try gate()
        let app = App()
        let risk = ActionRisk.ask("Review press")
        try #require(gate.beginCommand(revision: #require(gate.activeRevision),
                                       expiresAt: Date().timeIntervalSince1970 + 60))
        let result = await GeneralAction.perform(try action(kind: kind), authority: gate, risk: risk,
            confirm: { app.asked.append($0); return true },
            identity: .init(before: { gate.revoke(); return incomplete ? .incompleteScan : nil }, after: { nil }),
            current: { true }, recheck: { risk },
            write: { app.writes += 1; return .delivered }, effect: { .none }, evidence: "")
        let outcome = gate.endCommand(result)
        #expect(outcome.dispatchCertainty == .notSent && !outcome.retryable)
        #expect(app.asked.isEmpty && app.writes == 0)
    }

    @Test(arguments: ["focus", "text", "window", "stop"])
    func destinationChangesDuringFinalSelectionRead(change: String) async throws {
        let gate = try gate()
        try #require(gate.beginCommand(revision: #require(gate.activeRevision),
                                       expiresAt: Date().timeIntervalSince1970 + 60))
        let app = App()
        var finalRead = false
        var focus = 1, text = "original"
        let risk = ActionRisk.ask("Review")
        let result = await GeneralAction.perform(try action(kind: change == "text" ? "ax_set" : "press"),
            authority: gate, risk: risk, confirm: { _ in true },
            selectionMatches: {
                if finalRead {
                    switch change {
                    case "focus": focus = 2
                    case "text": text = "edited"
                    case "window": app.windows = []
                    default: gate.revoke()
                    }
                }
                return true
            }, selectionReady: { finalRead = true; return true },
            current: { focus == 1 && text == "original" }, recheck: { risk }, grounded: app.grounded,
            write: { app.writes += 1; return .delivered }, effect: { .verified("done") }, evidence: "")
        #expect(finalRead && app.writes == 0)
        #expect(result.dispatchCertainty == .notSent)
    }

    @Test func expiredPermitAfterIdentityScanDoesNotAskOrRetry() async throws {
        let gate = try gate()
        let app = App()
        try #require(gate.beginCommand(revision: #require(gate.activeRevision),
                                       expiresAt: Date().timeIntervalSince1970 + 60))
        let result = await GeneralAction.perform(try action(kind: "ax_set", expires: -1), authority: gate,
            risk: .ask("Review edit"), confirm: { app.asked.append($0); return true },
            identity: .init(before: { nil }, after: { nil }),
            current: { true }, recheck: { .ask("Review edit") },
            write: { app.writes += 1; return .delivered }, effect: { .none }, evidence: "")
        let outcome = gate.endCommand(result)
        #expect(outcome.dispatchCertainty == .notSent && !outcome.retryable)
        #expect(app.asked.isEmpty && app.writes == 0)
    }

    @Test(arguments: ["ax_press", "click", "ax_set", "type", "select"])
    func changeDuringIdentityScanOnlyAsksForFreshTarget(kind: String) async throws {
        let gate = try gate()
        let app = App()
        let risk = ActionRisk.ask("Review change")
        for moved in [true, false] {
            app.current = true
            let command = try action(kind: kind)
            try #require(gate.beginCommand(revision: #require(gate.activeRevision),
                                           expiresAt: Date().timeIntervalSince1970 + 60))
            let result = await GeneralAction.perform(command, authority: gate, risk: risk,
                confirm: { app.asked.append($0); return true },
                identity: .init(before: { app.current = !moved; return nil }, after: { nil }),
                current: { app.current }, recheck: { risk },
                write: { app.writes += 1; return .delivered },
                effect: { .verified("Change verified") }, evidence: "")
            let outcome = gate.endCommand(result)
            if moved {
                #expect(outcome.dispatchCertainty == .notSent && outcome.retryable)
                #expect(app.asked.isEmpty && app.writes == 0)
            } else {
                #expect(outcome.verified && app.writes == 1)
                #expect(app.asked.count == 1)
            }
        }
    }

    @Test func editsThroughMenusAndShortcutsRequireTheOriginalDocument() throws {
        func bound(_ kind: String, _ args: [String: String], role: String? = nil) throws -> Bool {
            let wire: [String: Any] = ["cmd_id": "edit", "kind": kind, "args": args]
            let data = try JSONSerialization.data(withJSONObject: wire)
            let command = try JSONDecoder().decode(DesktopAction.self, from: data)
            return DesktopActionExecutor.requiresEditDestination(command, focusedRole: role)
        }
        for keys in ["return", "enter", "shift+return", "option+return", "space", "ctrl+k", "ctrl+d", "ctrl+y", "delete", "backspace", "forwarddelete", "option+delete",
                     "cmd+v", "command+shift+v", "cmd+x", "cmd+z", "shift+cmd+z", "cmd+y",
                     "cmd+b", "cmd+i", "cmd+u", "command+shift+b"] {
            #expect(try bound("press", ["keys": keys]))
        }
        for item in ["Paste", "Paste and Match Style", "Undo Typing", "Delete", "Coller"] {
            #expect(try bound("menu", ["target": "Edit", "value": item]))
        }
        #expect(try bound("type", ["text": "hello"]))
        #expect(try bound("ax_set", ["value": "hello"]))
        #expect(try !bound("menu", ["target": "View", "value": "Show Toolbar"]))
        #expect(try !bound("press", ["keys": "ctrl+tab"], role: "AXTextArea"))
        for keys in ["tab", "shift+tab"] {
            #expect(try !bound("press", ["keys": keys], role: "AXButton"))
            for role in ["AXTextArea", "AXTextField", "AXComboBox", ""] {
                #expect(try bound("press", ["keys": keys], role: role))
            }
        }
    }

    @Test(arguments: ["com.apple.TextEdit", "com.apple.Notes"])
    func editorKeysAskBeforeReplacingSelectedText(bundle: String) async throws {
        let field = RiskControl(role: "AXTextArea", bundle: bundle)
        let text = "Draft"
        let caret = NSRange(location: 0, length: 0)
        let all = NSRange(location: 0, length: text.utf16.count)
        let selections: [(String, NSRange?)] = [
            ("Cmd+A", try #require(AXPresentationPolicy.selection(keys: "cmd+a", value: text, current: caret))),
            ("Edit > Select All", all), ("Select All button", all),
            ("Shift+Right", try #require(AXPresentationPolicy.selection(keys: "shift+right", value: text, current: caret))),
            ("manual", NSRange(location: 1, length: 2)), ("unreadable", nil)
        ]
        for keys in ["return", "enter", "tab", "shift+tab"] {
            let insertion = ActionRisk.shortcut(keys, bundle: bundle, field: field, selection: caret)
            if ["return", "enter"].contains(keys) {
                // Empty-caret Return in TextEdit/Notes inserts a newline verified by readback.
                #expect(insertion == .run)
            } else {
                #expect(insertion.asks)
            }
            for (source, selection) in selections {
                let app = App()
                app.answer = false
                app.risk = .shortcut(keys, bundle: bundle, field: field, selection: selection)
                _ = try await run(app)
                #expect(app.asked.count == 1)
                #expect(app.asked.first?.contains("replace the selected text") == true, "\(source) then \(keys)")
                #expect(app.writes == 0)
                #expect(insertion != app.risk)
            }
        }
    }

    @Test func shortcutBindsSelectionAndTextThroughFinalCheck() async throws {
        for key in ["return", "tab", "shift+tab"] {
            for change in ["selection", "text", "late selection", "late text", "silent focus"] {
                let silent = change == "silent focus"
                if silent && key == "return" { continue }
                let gate = try gate()
                let revision = try #require(gate.activeRevision)
                try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
                let scope = UUID(), bundle = "com.apple.TextEdit"
                var selection: NSRange? = silent ? nil : NSRange(location: 0, length: 2)
                var text = "Draft", writes = 0
                func identity() -> AXEditorIdentity<Int> {
                    AXEditorIdentity(pid: 1, scope: scope, window: 1, field: 2, focus: 2, selection: selection, text: text)
                }
                let original = identity()
                let field = silent ? nil : RiskControl(role: "AXTextArea", bundle: bundle)
                let risk = ActionRisk.shortcut(key, bundle: bundle, field: field, selection: selection,
                                               nativeFocusRole: silent ? "AXButton" : "AXTextArea")
                #expect(risk.asks == !silent)
                func changeEditor() {
                    if change.contains("text") { text = "Other" }
                    else { selection = NSRange(location: 1, length: 2) }
                }
                let result = await GeneralAction.perform(try action(kind: "press"), authority: gate, risk: risk,
                    confirm: { _ in if !change.hasPrefix("late") { changeEditor() }; return true },
                    current: { identity() == original }, recheck: { risk },
                    ready: { changeEditor(); return true },
                    write: { writes += 1; return .delivered }, effect: { .none }, evidence: "")
                #expect(gate.endCommand(result).dispatchCertainty == .notSent)
                #expect(writes == 0)
            }
        }
    }

    @Test(arguments: [false, true])
    func undoHistoryCannotBeProvenFromAPriorWrite(pipWrote: Bool) async throws {
        let gate = try gate()
        if pipWrote {
            let prior = App()
            prior.effect = .verified("Pip edited the document")
            #expect(try await run(prior, gate: gate).verified)
        }
        #expect((gate.lastWriteTimestamp != nil) == pipWrote)
        let bundle = "com.apple.TextEdit"
        let editor = RiskControl(role: "AXTextArea", bundle: bundle)
        for (key, title) in [("cmd+z", "Undo"), ("shift+cmd+z", "Redo"), ("cmd+y", "Redo")] {
            let item = RiskControl(role: "AXMenuItem", label: title, bundle: bundle, surface: .menu, menuBar: "Edit")
            let button = RiskControl(role: "AXButton", label: title, bundle: bundle)
            for risk in [ActionRisk.shortcut(key, bundle: bundle, field: editor, menuItem: item),
                         .drivePress(item), .drivePress(button)] {
                let app = App()
                app.answer = false
                app.risk = risk
                _ = try await run(app, gate: gate)
                #expect(app.asked.count == 1 && app.writes == 0)
            }
        }
    }

    @Test func incompleteHelperEchoNeverEnablesGeneralActions() {
        let features = ["act.general.v1", "act.repeat.v1", "task.progress", "task.started", "permits.hmac", "action.execute"]
        func accepts(_ list: [String], requested: Bool = true, synchronized: Bool = true) -> Bool {
            BrainConnection.negotiatedGeneralActions(requested: requested, capabilities: list, synchronized: synchronized)
        }
        #expect(accepts(features))
        #expect(!accepts(features, requested: false))
        #expect(!accepts(features, synchronized: false))
        for missing in features { #expect(!accepts(features.filter { $0 != missing })) }
    }

    @Test func executionScopeDetectsInPlaceFrameNavigation() {
        let before = BrowserPage.Frame(area: 3, url: "https://example.org/form")
        #expect(before == BrowserPage.Frame(area: 3, url: "https://example.org/form"))
        #expect(before != BrowserPage.Frame(area: 3, url: "https://example.org/submit"))
        #expect(before != BrowserPage.Frame(area: 4, url: "https://example.org/form"))
        #expect(before != BrowserPage.Frame<Int>(area: nil, url: ""))
    }

    @Test func browserPageIsIndependentOfAddressBarFocusAndRejectsAmbiguity() {
        // The toolbar (1) and outer page (2) share a window. The nested frame
        // (3) must never become the document, even when its field is focused.
        func page(_ visible: [Int], budget: Bool = true) -> Int? {
            BrowserPage.resolve(window: 0, withinBudget: { budget },
                role: { $0 >= 2 ? "AXWebArea" : "AXGroup" },
                hidden: { !visible.contains($0) },
                children: { node, _ in (node == 0 ? [1, 2, 4] : node == 2 ? [3] : [], .complete) })
        }
        #expect(page([0, 1, 2, 3]) == 2)
        #expect(page([0, 2, 3]) == 2)
        #expect(page([0, 1, 2, 4]) == nil)
        #expect(page([0, 1]) == nil)
        #expect(page([0, 1, 2], budget: false) == nil)
    }

    @Test func expiredScanMakesNoFurtherAccessibilityReads() {
        var calls = 0
        let source = AXNodeReader<Int>(text: { _, _ in calls += 1; return "name" },
            frame: { _ in calls += 1; return .zero }, parent: { _ in calls += 1; return 1 },
            children: { _, _ in calls += 1; return ([], .complete) },
            acceptsText: { _ in calls += 1; return false })
        let budget = AXReadBudget(deadline: .now - .seconds(1))
        let reader = budget.limiting(source)
        #expect(!budget.available)
        #expect(reader.role(1).isEmpty)
        #expect(reader.frame(1) == nil)
        #expect(reader.parent(1) == nil)
        #expect(reader.children(1, 2).status == .unavailable)
        #expect(reader.acceptsText(1))
        #expect(calls == 0)
    }

    @Test func targetChangesDuringLayerScan() async throws {
        let app = App()
        app.onReady = { [weak app] in app?.current = false }
        let result = try await run(app)
        #expect(result.retryable && result.message.contains("window changed"))
        #expect(result.dispatchCertainty == .notSent && app.writes == 0)
    }

    @Test func riskChangesDuringLayerScan() async throws {
        let app = App()
        app.onReady = { [weak app] in app?.risk = .ask("Delete?") }
        let result = try await run(app)
        #expect(result.retryable && result.message.contains("window changed"))
        #expect(result.dispatchCertainty == .notSent && app.writes == 0)
    }

    @Test func focusMovesDuringFinalMenuRead() async throws {
        let app = App(), gate = try gate()
        let revision = try #require(gate.activeRevision)
        try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
        var reads = 0
        let result = await GeneralAction.perform(try action(kind: "press"), authority: gate, risk: .run,
            confirm: nil, current: { app.current }, recheck: {
                reads += 1
                if reads == 2 { app.current = false }
                return .run
            }, write: { app.writes += 1; return .delivered }, effect: { .none }, evidence: "Pressed.")
        #expect(gate.endCommand(result).dispatchCertainty == .notSent)
        #expect(app.writes == 0)
    }

    /// The focus ring moves at once. The real result appears only after `delay`.
    @Test(arguments: [600, 1500])
    func aSlowAppIsReadOnlyAfterTheFullWaitAndNeverCalledVerified(delay: Int) async throws {
        let gate = try gate()
        let revision = try #require(gate.activeRevision)
        try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
        var pressed: ContinuousClock.Instant?, writes = 0
        func screen() -> Int { pressed.map { ContinuousClock.now - $0 >= .milliseconds(delay) ? 2 : 1 } ?? 0 }
        let result = gate.endCommand(await GeneralAction.perform(try action(), authority: gate, risk: .run,
            confirm: nil, current: { true }, recheck: { .run },
            write: { writes += 1; pressed = .now; return .delivered },
            effect: { screen() == 0 ? .none : .changed },
            evidence: "Pressed."))
        let waited = ContinuousClock.now - (try #require(pressed))
        // The next step is planned from what is on screen at this moment.
        if delay < 1200 { #expect(screen() == 2, "The next step would be planned from the old screen") }
        #expect(waited >= .milliseconds(1200))
        #expect(writes == 1)
        #expect(result.dispatchCertainty == .dispatched && !result.verified && result.changeObserved)
        #expect(result.message == "Sent, not verified")
    }

    @Test func appResponseIsSentOnlyWhenMeasured() async throws {
        let app = App()
        let silent = try await run(app)
        #expect(silent.appResponseMs == nil && silent.wire(id: "c")["app_response_ms"] == nil)
        app.effect = .verified("Matched")
        let seen = try await run(app)
        #expect(try #require(seen.wire(id: "c")["app_response_ms"] as? Double) >= 0)
    }

    @Test func expiredEditLeaseCannotWriteAfterApproval() async throws {
        let app = App()
        app.risk = .ask("Replace text?")
        app.onAsk = { [weak app] in app?.ready = false }
        let result = try await run(app)
        #expect(app.asked.count == 1 && app.writes == 0)
        #expect(!result.ok && result.dispatchCertainty == .notSent)
    }

    @Test func reviewedEditRequiresExactReadback() async throws {
        let app = App()
        app.requireVerification = true
        app.effect = .changed
        let result = try await run(app)
        #expect(app.writes == 1)
        #expect(!result.ok && !result.verified)
    }

    @Test func reversiblePressRunsWithoutAskingAndNeverClaimsProof() async throws {
        let app = App(), gate = try gate()
        app.effect = .changed
        let result = try await run(app, gate: gate)
        #expect(app.asked.isEmpty)
        #expect(app.writes == 1)
        #expect(result.ok && !result.verified && result.changeObserved)
        #expect(result.dispatchCertainty == .dispatched)
        #expect(!gate.hasUnresolvedWrite) // The planner may look again and continue.
        let wire = result.wire(id: "c")
        #expect(wire["dispatch_certainty"] as? String == "dispatched")
        #expect(wire["verified"] as? Bool == false)
        #expect(wire["change_observed"] as? Bool == true)
        #expect(DesktopResult.success("x").wire(id: "c")["change_observed"] == nil)
    }

    @Test func provenStateIsVerified() async throws {
        let app = App()
        app.effect = .verified("AX tab selected")
        let result = try await run(app)
        #expect(result.verified && result.evidence == "AX tab selected")
        #expect(result.dispatchCertainty == .observedEffect)
    }

    @Test func silentReversiblePressIsReportedAsNoChange() async throws {
        let app = App()
        let result = try await run(app)
        #expect(result.dispatchCertainty == .dispatched && !result.changeObserved && !result.verified)
        #expect(app.writes == 1)
    }

    @Test func riskyPressAsksOnceAndRunsOnlyWhenAllowed() async throws {
        let app = App()
        app.risk = .ask("This may send or publish something.")
        app.effect = .changed
        #expect(try await run(app).dispatchCertainty == .dispatched)
        #expect(app.asked == ["This may send or publish something."])
        #expect(app.writes == 1)

        app.answer = false
        let declined = try await run(app)
        #expect(declined.dispatchCertainty == .notSent && !declined.retryable)
        #expect(app.writes == 1)

        let silent = try await run(app, approvals: false)
        #expect(silent.dispatchCertainty == .notSent && app.writes == 1 && app.asked.count == 2)
    }

    @Test func approvedInputWithNoVisibleChangeStopsAsUncertain() async throws {
        let app = App(), gate = try gate()
        app.risk = .ask("This may send or publish something.")
        let result = try await run(app, gate: gate)
        #expect(!result.ok && result.dispatchCertainty == .possiblySent)
        #expect(gate.hasUnresolvedWrite)
        // Nothing can be written again until a person has looked.
        #expect(!gate.beginCommand(revision: try #require(gate.activeRevision),
                                   expiresAt: Date().timeIntervalSince1970 + 60))
    }

    @Test func timedOutDeliveryIsUncertainUnlessItsOwnEffectIsProven() async throws {
        let app = App()
        app.delivery = .unknown
        for effect in [GeneralAction.Effect.none, .changed] {
            app.effect = effect
            #expect(try await run(app).dispatchCertainty == .possiblySent)
        }
        app.effect = .verified("AX tab selected")
        #expect(try await run(app).verified)
        app.effect = .none
        app.delivery = .abandoned("Opened and closed the menu.")
        let closed = try await run(app)
        #expect(closed.dispatchCertainty == .dispatched && closed.evidence == "Opened and closed the menu.")
    }

    @Test func refusalNeverAsksAndTheBrainCanOnlyRaiseRisk() async throws {
        let app = App()
        app.risk = .refuse("Canopy does not operate secure fields.")
        for review in [nil, "required"] {
            #expect(try await run(app, review: review).dispatchCertainty == .notSent)
        }
        #expect(app.asked.isEmpty && app.writes == 0)

        app.risk = .run
        app.effect = .changed
        _ = try await run(app, review: "required")
        #expect(app.asked.count == 1 && app.writes == 1)

        app.risk = .ask("Unknown")
        for value in ["none", "safe", "run", "approved", ""] {
            #expect(try await run(app, review: value).dispatchCertainty == .notSent)
        }
        #expect(app.asked.count == 1 && app.writes == 1)
    }

    @Test func anythingThatChangesWhileAskingCancelsTheInput() async throws {
        for change in 0..<4 {
            let app = App(), gate = try gate()
            app.risk = .ask("Unknown")
            app.effect = .changed
            app.onAsk = {
                switch change {
                case 0: app.current = false
                case 1: app.risk = .ask("This may delete or discard something.")
                case 2: app.risk = .run // Different is different, even when it looks safer.
                default: gate.revoke()
                }
            }
            let result = try await run(app, gate: gate)
            #expect(app.writes == 0)
            #expect(result.dispatchCertainty == .notSent && !result.retryable)
        }
    }

    @Test func expiredPermitAndStopDuringTheInput() async throws {
        let app = App()
        app.effect = .changed
        #expect(try await run(app, expires: -1).dispatchCertainty == .notSent)
        #expect(app.writes == 0)
        let gate = try gate()
        app.onWrite = { gate.revoke() }
        let stopped = try await run(app, gate: gate)
        #expect(app.writes == 1 && !stopped.ok && stopped.dispatchCertainty == .possiblySent)
    }

    @Test func stopBeforeDispatchAndLateSuccessAfterStopCannotWriteAgain() async throws {
        for before in [true, false] {
            let app = App(), gate = try gate()
            let revision = try #require(gate.activeRevision)
            app.risk = .ask("Review the text.")
            app.effect = .verified("Late readback")
            if before { app.onAsk = { gate.revoke() } }
            else { app.onWrite = { gate.revoke() } }
            let result = try await run(app, gate: gate)
            #expect(!result.verified && !result.retryable)
            #expect(result.dispatchCertainty == (before ? .notSent : .possiblySent))
            #expect(!gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
            let late = await GeneralAction.perform(try action(kind: "type"), authority: gate, risk: .run,
                confirm: nil, current: { true }, recheck: { .run },
                write: { app.writes += 1; return .delivered }, effect: { app.effect }, evidence: "")
            #expect(late.dispatchCertainty == .notSent)
            #expect(app.writes == (before ? 0 : 1))
        }
    }

    @Test(arguments: ["write it there", "put that in the document", "इसे वहाँ लिख दो", "isko wahan likh do"])
    func looseWordingCannotSkipDocumentReview(_ text: String) {
        let editor = RiskControl(role: "AXTextArea", label: "Draft", bundle: "com.apple.TextEdit")
        #expect(GeneralAction.reviewedText(text, into: editor, replaces: false).asks)
    }

    @Test func approvedEditScopeDifferentiatesFieldsDocumentsAndPages() {
        let base = GeneralAction.ApprovedEditScope(
            bundle: "com.apple.Safari", scope: "s1", windowTitle: "Contact",
            documentURL: "file:///a.txt", pageURL: "https://shop.test/contact",
            role: "AXTextField", label: "Name", identifier: "name"
        )
        #expect(base != GeneralAction.ApprovedEditScope(
            bundle: "com.apple.Safari", scope: "s1", windowTitle: "Contact",
            documentURL: "file:///a.txt", pageURL: "https://shop.test/contact",
            role: "AXTextField", label: "Message", identifier: "name"
        ))
        #expect(base != GeneralAction.ApprovedEditScope(
            bundle: "com.apple.Safari", scope: "s1", windowTitle: "Contact",
            documentURL: "file:///a.txt", pageURL: "https://shop.test/contact",
            role: "AXTextField", label: "Name", identifier: "other"
        ))
        #expect(base != GeneralAction.ApprovedEditScope(
            bundle: "com.apple.Safari", scope: "s1", windowTitle: "Contact",
            documentURL: "file:///b.txt", pageURL: "https://shop.test/contact",
            role: "AXTextField", label: "Name", identifier: "name"
        ))
        #expect(base != GeneralAction.ApprovedEditScope(
            bundle: "com.apple.Safari", scope: "s1", windowTitle: "Contact",
            documentURL: "file:///a.txt", pageURL: "https://other.test/contact",
            role: "AXTextField", label: "Name", identifier: "name"
        ))
        let saveA = GeneralAction.ApprovedSaveScope(
            bundle: "com.apple.TextEdit", scope: "s1", windowTitle: "A.txt", documentURL: "file:///a.txt"
        )
        let saveB = GeneralAction.ApprovedSaveScope(
            bundle: "com.apple.TextEdit", scope: "s1", windowTitle: "A.txt", documentURL: "file:///b.txt"
        )
        #expect(saveA != saveB)
    }

    @Test func linkNavigationProofRequiresActualURLTransition() {
        #expect(GeneralAction.verifiedLinkNavigation(
            initialURL: "https://shop.test/", targetURL: "https://shop.test/contact", currentURL: "https://shop.test/contact"
        ))
        // Self-link or unchanged URL must never verify as a completed navigation.
        #expect(!GeneralAction.verifiedLinkNavigation(
            initialURL: "https://shop.test/contact", targetURL: "https://shop.test/contact", currentURL: "https://shop.test/contact"
        ))
        #expect(!GeneralAction.verifiedLinkNavigation(
            initialURL: "https://shop.test/", targetURL: "https://shop.test/contact", currentURL: "https://shop.test/"
        ))
        #expect(!GeneralAction.verifiedLinkNavigation(
            initialURL: nil, targetURL: "https://shop.test/contact", currentURL: "https://shop.test/contact"
        ))
    }

    @Test func previewPageNavigationRequiresValidChangedPage() {
        #expect(GeneralAction.verifiedPageNavigation(requested: "4", previousPage: 1, currentPage: 4))
        #expect(!GeneralAction.verifiedPageNavigation(requested: "1", previousPage: 1, currentPage: 1))
        #expect(!GeneralAction.verifiedPageNavigation(requested: "abc", previousPage: 1, currentPage: 4))
        #expect(!GeneralAction.verifiedPageNavigation(requested: "", previousPage: 1, currentPage: 4))
        #expect(!GeneralAction.verifiedPageNavigation(requested: "99", previousPage: 1, currentPage: 1))
        #expect(!GeneralAction.verifiedPageNavigation(requested: "4", previousPage: 1, currentPage: nil))
        var pageField = RiskControl(role: "AXTextField", bundle: "com.apple.Preview")
        pageField.label = "Page"
        #expect(GeneralAction.reviewedText("4", into: pageField, replaces: false) == .run)
        #expect(GeneralAction.reviewedText("", into: pageField, replaces: false) != .run)
    }

    @Test func openingAMenuOnlyAsksAgainForANewRisk() {
        let reviewed = ActionRisk.ask("Check this page")
        #expect(!GeneralAction.needsChoiceReview(reviewed, expected: .run, approved: reviewed))
        #expect(GeneralAction.needsChoiceReview(.ask("May send"), expected: .run, approved: reviewed))
        #expect(GeneralAction.needsChoiceReview(.refuse("Blocked"), expected: .run, approved: reviewed))
    }

    @Test func changedSelectionOrWindowCancelsApprovedTyping() async throws {
        for changeWindow in [false, true] {
            let gate = try gate()
            let revision = try #require(gate.activeRevision)
            try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
            var window = 1, selection = NSRange(location: 1, length: 2), writes = 0
            let original = selection
            let result = await GeneralAction.perform(try action(kind: "type"), authority: gate,
                risk: .ask("Review the text."), confirm: { _ in
                    if changeWindow { window += 1 } else { selection.location += 1 }
                    return true
                }, current: { window == 1 && selection == original }, recheck: { .ask("Review the text.") },
                write: { writes += 1; return .delivered }, effect: { .none }, evidence: "")
            #expect(gate.endCommand(result).dispatchCertainty == .notSent)
            #expect(writes == 0 && !result.retryable)
        }
    }

    @Test func samePressAgainNeedsAnObservedChange() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let broker = try ExecutionBroker(directory: directory)
        guard case .accepted(let grant) = try broker.admit(caller: "local", request: "1", body: "goal")
        else { Issue.record("Expected a fresh grant"); return }
        func command(_ id: String, kind: String = "ax_press", text: String? = nil) throws -> DesktopAction {
            let args = text.map { ["text": $0] } ?? [:]
            var wire: [String: Any] = ["cmd_id": id, "kind": kind, "args": args]
            if text == nil { wire["element"] = 5 }
            return try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        }
        func consume(_ action: DesktopAction) throws {
            try broker.consumeDesktopAction(grant, action: action, sessionID: "s", sourceBundle: "com.example.app")
        }
        func settle(_ action: DesktopAction, _ result: DesktopResult) {
            broker.returned(grant, result: result, opensStep: ExecutionBroker.opensStep(action, result))
        }
        let next = try command("1")
        try consume(next)
        settle(next, .dispatched("Pressed", changed: true))
        #expect(throws: ExecutionBroker.Failure.self) { try consume(next) } // The same permit never runs twice.
        let again = try command("2")
        try consume(again)
        settle(again, .dispatched("Pressed", changed: false))
        #expect(throws: ExecutionBroker.Failure.revoked) { try consume(command("3")) }

        let text = try command("4", kind: "type", text: "hello")
        try consume(text)
        settle(text, .dispatched("Typed", changed: true))
        #expect(throws: ExecutionBroker.Failure.revoked) { try consume(command("5", kind: "type", text: "hello")) }

        let other = try command("6", kind: "menu")
        try consume(other)
        settle(other, .failure("Unknown"))
        #expect(broker.status(caller: "local", id: grant.id)?.state == .unresolved)
        #expect(throws: ExecutionBroker.Failure.revoked) { try consume(command("7", kind: "focus")) }
    }

    @Test func reviewIsSignedAndAbsentReviewKeepsOldProofs() throws {
        let plain = try action(), raised = try action(review: "required"), other = try action(review: "none")
        let data = plain.signedContent(signature: "s")
        #expect(raised.signedContent(signature: "s") == data + Data("8:required".utf8))
        #expect(other.signedContent(signature: "s") != raised.signedContent(signature: "s"))
    }

    @Test func approvalTextCannotHideOrReorderALabel() {
        #expect(ActionConfirmation.quoted("Safe\u{202E}eteleD\nSend") == "“SafeeteleD Send”")
        #expect(ActionConfirmation.quoted("  ") == "(no name)")
        #expect(ActionConfirmation.quoted("क्\u{200D}ष भेजें").contains("भेजें"))
        #expect(ActionConfirmation.quoted(String(repeating: "a", count: 500)).count == 163)
    }

    @Test func keysMustMatchTheActiveLayout() {
        #expect(KeyDelivery.matchesLayout("cmd+a", produced: "a", ascii: "a"))
        #expect(!KeyDelivery.matchesLayout("cmd+a", produced: "q", ascii: "a")) // AZERTY would quit the app.
        #expect(KeyDelivery.matchesLayout("cmd+c", produced: "म", ascii: "c"))
        #expect(!KeyDelivery.matchesLayout("cmd+c", produced: "म", ascii: "j"))
        #expect(!KeyDelivery.matchesLayout("c", produced: "म", ascii: "c"))
        #expect(!KeyDelivery.matchesLayout("cmd+c", produced: nil, ascii: "c"))
        #expect(KeyDelivery.matchesLayout("return", produced: nil, ascii: nil))
    }
}

extension GeneralActionTests {
    private func userOnlyCases() -> [(String, String, ActionRisk)] {
        let safari = "com.apple.Safari", finder = "com.apple.finder"
        let checkout = "https://shop.example/checkout"
        var cases: [(String, String, ActionRisk)] = []
        for (bundle, warning) in [(safari, "Confirm purchase"), (finder, "Empty Trash")] {
            var other = RiskControl(role: "AXButton", label: "Proceed", bundle: bundle, surface: .dialog)
            other.readDialog(["AXTitle": "Store"], defaultButton: ["AXTitle": "Next", "AXHelp": warning]) {
                $0[$1] ?? ""
            }
            cases.append(("Default help " + warning, "ax_press", .drivePress(other)))
            for role in ["AXSheet", "AXDialog"] {
                let owner = ["AXTitle": "Store", "AXDescription": warning]
                var proceed = RiskControl(role: "AXButton", label: "Proceed", bundle: bundle,
                                          surface: .dialog, isDefault: true)
                proceed.readDialog(owner, defaultButton: ["AXTitle": "Proceed"]) { $0[$1] ?? "" }
                let layer = RiskControl(role: role, label: "Store", hints: [warning], bundle: bundle, surface: .dialog)
                cases.append((role + warning, "ax_press", .drivePress(proceed)))
                cases.append((role + warning, "press", .shortcut("return", bundle: bundle, field: nil,
                    inDialog: true, returnTarget: proceed, layer: layer, defaultButton: proceed)))
            }
        }
        for label in ["Checkout", "Place order", "Pay ₹500", "Buy now", "Complete order", "Next", "How to pay"] {
            let button = RiskControl(role: "AXButton", label: label, bundle: safari, web: true,
                                     page: checkout, form: .inside)
            cases.append((label, "ax_press", QuietMenu.buttonRisk(button, appleSigned: true,
                windowClear: true, windowTitle: "Checkout")))
        }
        for prompt in ["Click to ", "Click here to ", "Tap to ", "Tap here to "] {
            for action in ["buy tickets", "pay vendor", "purchase tickets"] {
                let link = RiskControl(role: "AXLink", label: prompt + action, bundle: safari, web: true,
                                       url: "https://shop.example/tickets")
                cases.append((link.label, "ax_press", .drivePress(link)))
            }
        }
        for date in numberedDeliveryDates {
            let link = RiskControl(role: "AXLink", label: "Order #42 delivered on " + date + " — Pay now",
                                   bundle: safari, web: true, url: "https://shop.example/account/orders/42")
            cases.append((link.label, "ax_press", .drivePress(link)))
        }
        for (title, path) in [("Order 2 tickets", "/tickets"),
                              ("Order #42 shipping details", "/account/order/42/shipping-details/order/2/tickets"),
                              ("Order #42 tracking number", "/account/order/42/tracking-number?action=payVendor"),
                              ("Order #42 tracking number — Pay now", "/account/orders/42"),
                              ("Order #42 shipping details and order 2 tracking devices", "/shop"),
                              ("Order 2 tracking devices", "/shop"), ("Order 2 history books", "/shop"),
                              ("Order #42 delivered today at 3:00 PM and order 2 tracking devices", "/shop"),
                              ("Order #42 delivered today at 3:00 PM", "/checkout"),
                              ("Order #42 shipped on Sept. 12 — Pay now", "/account/orders/42"),
                              ("Order #42 delivered on 2026/05/05 — Pay now", "/account/orders/42"),
                              ("Order 2 tickets today", "/tickets"), ("Order concert tickets now", "/tickets"),
                              ("Order now", "/tickets"), ("Order tickets now", "/tickets"),
                              ("Order your tickets today", "/tickets"), ("Read more", "/#/shop/order-tickets-now"),
                              ("Order 2 from Acme", "/tickets"),
                              ("Order #42 from Acme and order 2 tickets", "/tickets"),
                              ("Order #12-345 from North Star — Pay now", "/account/orders/12-345"),
                              ("Order #42 is complete and order 2 tickets", "/tickets"),
                              ("Track your order", "/account/order/42/track?action=payVendor"),
                              ("Read more", "/shop/order/2/track-tickets"),
                              ("Track order now — Order now", "/account/orders"),
                              ("Order #12-345", "/account/order/12-345/details/order/2/tickets"),
                              ("Track your order", "/account/order/42/track/?action=payVendor"),
                              ("Read more", "/shop/order/2/track/tickets/"),
                              ("Read more", "/shop/order/2/tickets"),
                              ("Read more", "/#/en/shop/order/2/tickets"),
                              ("Order #42 invoice — Pay now", "/account/orders/42/invoice"),
                              ("Read more", "/account/order/42/invoice-books"),
                              ("Read more", "/account/order/42/invoice.pdf?action=payVendor"),
                              ("Order #42 shipped yesterday via UPS and order 2 tickets", "/tickets"),
                              ("Order #42 invoice", "/checkout"),
                              ("Order #42 confirmed — View receipt", "/checkout"),
                              ("Order #42 placed and order 2 tickets", "/tickets"),
                              ("Pay attention to road signs and pay now", "/articles/42"),
                              ("Order #123-4567890-1234567 — Order 2 tickets", "/tickets"),
                              ("Order 2 confirmed tickets", "/tickets"),
                              ("Order 2 shipped tickets", "/tickets"),
                              ("Order #42 delivered yesterday and order 2 tickets", "/tickets"),
                              ("Order #42 shipped on May 5", "/checkout"),
                              ("Order #42 shipped — Order 2 tickets", "/tickets"),
                              ("Order #42 shipped — View receipt", "/order/2/tickets"),
                              ("Order #42 shipped and order 2 tickets", "/tickets"),
                              ("View records", "/account?action=purchase"),
                              ("View records", "/#/account?do=purchaseHistory&do=purchaseItem"),
                              ("Order #42 has shipped", "/checkout"),
                              ("Order #42 details and order 2 tickets", "/tickets"),
                              ("Read more", "/account/order/42/tracking/checkout"),
                              ("View payment history and order 2 tickets", "/tickets"),
                              ("Read more", "/item?action=payVendor"), ("Read more", "/#/item?do=payVendor")] {
            let link = RiskControl(role: "AXLink", label: title, bundle: safari, web: true,
                                   url: "https://shop.example" + path)
            cases.append((title + path, "ax_press", .drivePress(link)))
        }
        let orderLink = RiskControl(role: "AXLink", label: "Place an order at Best Buy", bundle: safari,
                                    web: true, url: "https://shop.example/help")
        cases.append(("Direct retailer order", "ax_press", .drivePress(orderLink)))
        let host = "https://checkout.shop.example/session/123"
        let nextLink = RiskControl(role: "AXLink", label: "Next", bundle: safari, web: true,
                                   url: host, page: "https://shop.example/")
        let nextButton = RiskControl(role: "AXButton", label: "Next", bundle: safari, web: true,
                                     page: host, form: .inside)
        cases.append(("Checkout host link", "ax_press", .drivePress(nextLink)))
        cases.append(("Checkout host form", "ax_press", .drivePress(nextButton)))
        let session = "https://shop.example/checkouts/cn/abc123"
        var sessionLink = nextLink
        sessionLink.url = session
        var sessionButton = nextButton
        sessionButton.page = session
        let sessionField = RiskControl(role: "AXSearchField", label: "Search", bundle: safari,
                                       web: true, page: session, focusOnly: true)
        cases.append(("Checkout session link", "ax_press", .drivePress(sessionLink)))
        cases.append(("Checkout session form", "ax_press", .drivePress(sessionButton)))
        cases.append(("Checkout session Return", "press", .shortcut("return", bundle: safari, field: sessionField)))
        let route = "https://shop.example/index.php?route=checkout/checkout"
        for page in [checkout, route] {
            let next = RiskControl(role: "AXButton", label: "Next", bundle: safari, web: true,
                                   page: page, form: .unknown)
            cases.append(("Unknown form on " + page, "ax_press", .drivePress(next)))
        }
        let routed = RiskControl(role: "AXLink", label: "Next", bundle: safari, web: true,
                                 url: route, page: "https://shop.example/cart")
        cases.append(("Checkout route", "ax_press", .drivePress(routed)))
        let buy = RiskControl(role: "AXLink", label: "Read more", bundle: safari, web: true,
                              url: "https://example.com/item?do=buy_now", page: "https://example.com/start")
        cases.append(("Purchase query", "ax_press", .drivePress(buy)))
        for title in ["Summer festival - Buy tickets now", "Summer festival • Pay remaining balance",
                      "Summer festival：Buy tickets now",
                      "Summer festival, buy tickets now", "Select seats and buy tickets now",
                      "Select seats then pay remaining balance", "Summer festival (Buy tickets now)",
                      "Pay Jordan", "Pay equity report — Pay Jordan"] {
            let tickets = RiskControl(role: "AXLink", label: title, bundle: safari, web: true,
                                      url: "https://example.com/tickets", page: "https://example.com/")
            cases.append((title, "ax_press", .drivePress(tickets)))
        }
        let bookmark = RiskControl(role: "AXMenuItem", label: "Best Buy", bundle: safari, surface: .menu,
                                   url: buy.url, menuBar: "Bookmarks")
        cases.append(("Purchase bookmark", "menu", QuietMenu.risk(bookmark, appleSigned: true,
            windowClear: true, privateFolder: false)))
        let orderNow = RiskControl(role: "AXButton", label: "Order now", bundle: safari, web: true,
                                   page: "https://shop.example/cart", form: .inside)
        cases.append(("Order now on cart", "ax_press", .drivePress(orderNow)))
        let order = RiskControl(role: "AXButton", label: "Complete order", bundle: safari, web: true,
                                page: "https://shop.example/cart", form: .unknown)
        cases.append(("Complete order outside checkout", "ax_press", .drivePress(order)))
        let complete = RiskControl(role: "AXLink", label: "Complete your order", bundle: safari, web: true,
                                   url: "https://shop.example/account/receipts", page: "https://shop.example/")
        cases.append(("Complete your order", "ax_press", .drivePress(complete)))
        let payment = RiskControl(role: "AXLink", label: "Make a payment", bundle: safari, web: true,
                                  url: "https://shop.example/help", page: "https://shop.example/")
        cases.append(("Make a payment", "ax_press", .drivePress(payment)))
        let link = RiskControl(role: "AXLink", label: "Checkout", bundle: safari, web: true,
                               url: checkout, page: "https://shop.example/cart")
        cases.append(("Checkout link", "ax_press", .drivePress(link)))
        let quantity = RiskControl(role: "AXTextField", label: "Quantity", bundle: safari, web: true, page: checkout)
        cases.append(("Checkout Return", "press", .shortcut("return", bundle: safari, field: quantity)))
        for label in ["Empty Trash…", "Delete Immediately…", "Delete Permanently", "Permanently Delete"] {
            let item = RiskControl(role: "AXMenuItem", label: label, bundle: finder, surface: .menu, menuBar: "File")
            cases.append((label, "menu", QuietMenu.risk(item, appleSigned: true, windowClear: true, privateFolder: false)))
        }
        for label in ["Delete", "OK", "Delete Permanently", "Empty Trash", "Permanently Delete"] {
            let button = RiskControl(role: "AXButton", label: label, hints: ["Permanently delete this item?"],
                                     bundle: finder, surface: .dialog, isDefault: true)
            cases.append((label, "ax_press", QuietMenu.buttonRisk(button, appleSigned: true,
                windowClear: false, windowTitle: "Delete Immediately")))
        }
        for key in ["cmd+shift+delete", "cmd+alt+delete", "cmd+shift+backspace"] {
            cases.append((key, "press", .shortcut(key, bundle: finder, field: nil)))
        }
        cases.append(("Delete Return", "press", .shortcut("return", bundle: finder, field: nil, inDialog: true)))
        return cases
    }

    @Test func safariNavigationNeedsApprovalAndCheckoutCannotUseIt() async throws {
        let base = "https://shop.example"
        let history = RiskControl(role: "AXLink", label: "View complete order history", bundle: "com.apple.Safari",
                                  web: true, url: base + "/account/orders", page: base)
        var completeHistory = history
        completeHistory.url = base + "/account/complete-order-history"
        let search = RiskControl(role: "AXButton", label: "Search", hints: ["Search Best Buy"],
                                 bundle: "com.apple.Safari", web: true, page: base + "/search", form: .search)
        let guide = RiskControl(role: "AXLink", label: "Check out our MacBook guide", bundle: "com.apple.Safari",
                                web: true, url: base + "/blog", page: base)
        let report = RiskControl(role: "AXLink", label: "Pay transparency report", bundle: "com.apple.Safari",
                                 web: true, url: base + "/reports/2026", page: base)
        let article = RiskControl(role: "AXLink", label: "Read more", bundle: "com.apple.Safari",
                                  web: true, url: base + "/articles/pay-transparency-report", page: base)
        let stores = RiskControl(role: "AXLink", label: "Where to buy 4K TVs", bundle: "com.apple.Safari",
                                 web: true, url: base + "/stores", page: base)
        let help = RiskControl(role: "AXLink", label: "How to pay with a gift card", bundle: "com.apple.Safari",
                               web: true, url: base + "/help", page: base)
        let filters = RiskControl(role: "AXButton", label: "Apply filters", bundle: "com.apple.Safari",
                                  web: true, url: base + "/account/purchase-history",
                                  page: base + "/account/purchase-history", form: .inside)
        let blog = RiskControl(role: "AXLink", label: "Check out our blog", bundle: "com.apple.Safari",
                               web: true, url: base + "/check-out-our-blog", page: base)
        let billing = RiskControl(role: "AXLink", label: "How to pay your bill", bundle: "com.apple.Safari",
                                  web: true, url: base + "/help", page: base)
        let billingSlug = RiskControl(role: "AXLink", label: "Read more", bundle: "com.apple.Safari",
                                      web: true, url: base + "/help/how-to-pay-your-bill", page: base)
        let field = RiskControl(role: "AXSearchField", label: "Search", bundle: "com.apple.Safari",
                                web: true, page: completeHistory.url, focusOnly: true)
        let gitDocs = RiskControl(role: "AXLink", label: "git checkout", bundle: "com.apple.Safari",
                                  web: true, url: "https://git-scm.com/docs/git-checkout", page: base)
        var brandedSearch = field
        brandedSearch.page = base + "/search"
        brandedSearch.identifier = "payScaleSearch"
        let deliveries = numberedDeliveryDates.map { ("Order #42 delivered on " + $0, "/account/orders/42") }
        let navigationLinks = (deliveries + [
            ("Order #42 delivered today at 3:00 PM", "/account/orders/42"),
            ("Order #42 shipped on Dec. 31 at 14:20", "/account/orders/42"),
            ("Order #42 delivered on 2026/5/5 at 3:00 PM", "/account/orders/42"),
            ("Order #42 shipped on Sept. 12", "/account/orders/42"),
            ("Order #42 delivered on 2026/05/05", "/account/orders/42"),
            ("Order #42 shipping details", "/account/order/42/shipping-details"),
            ("Order #42 tracking number", "/account/order/42/tracking-number"),
            ("Order #42 tracking number", "/account/orders/42"),
            ("Order #42 shipping details", "/account/orders/42"),
            ("Order #42 tracking", "/account/orders/42"),
            ("Order history now", "/account/orders"), ("Where to order tickets today", "/help"),
            ("Order #42 from Acme", "/account/orders/42"),
            ("Order #12-345 from North Star", "/account/order/12-345/details"),
            ("Where to buy tickets", "/tickets"), ("Click here to see where to buy tickets", "/tickets"),
            ("Order #12-345", "/account/order/12-345/details"), ("Track order now", "/account/orders"),
            ("Track your order", "/account/order/42/track/"), ("Read more", "/#/account/order/42/invoice.pdf/"),
            ("Track your order", "/account/order/42/track"), ("Read more", "/#/account/order/42/track"),
            ("Order #123-4567890-1234567", "/account/orders/123-4567890-1234567"),
            ("Pay attention to road signs", "/articles/42"), ("Read more", "/articles/pay-attention-to-road-signs"),
            ("Read more", "/account/order/42/invoice.pdf"),
            ("Order #42 shipped yesterday via UPS", "/account/orders/42"),
            ("Order #42 shipped via UPS yesterday", "/account/orders/42"),
            ("Order #42 shipped via UPS", "/account/orders/42"),
            ("Order #42 delivered on 2026-05-05", "/account/orders/42"),
            ("Order #42 invoice", "/account/orders/42/invoice"), ("Read more", "/#/en/shop/order/42/receipt"),
            ("Order #42 delivered yesterday", "/account/orders/42"),
            ("Order #42 shipped on May 5 — View receipt", "/account/orders/42"),
            ("Read more", "/account/order-42-shipped-on-may-5"),
            ("Order #42 confirmed — View receipt", "/account/orders/42"),
            ("Order #42 placed • Track package", "/account/orders/42"),
            ("Order #42 shipped — View receipt", "/account/orders/42"),
            ("Order #42 shipped", "/account/orders/42"), ("Read more", "/account/order-42-delivered"),
            ("View records", "/account?action=purchaseHistory"), ("View records", "/#/account?do=purchaseHistory"),
            ("Order #42 is complete", "/account/orders/42"), ("Order #42 has shipped", "/account/orders/42"),
            ("Read more", "/account/order-42-is-now-complete"), ("Read more", "/account/order-42-has-shipped"),
            ("Order #42 details", "/account"), ("Read more", "/account/order/42/tracking"),
            ("View payment history and order details", "/account"),
            ("How do I make a payment for my Best Buy order?", "/help"),
            ("Read more", "/help/how-to-make-a-payment-for-my-best-buy-order"),
            ("How do I make a payment for my order?", "/help"),
            ("Read more", "/help/how-to-make-a-payment-for-my-order"),
            ("How to change your payment method", "/help"),
            ("Read more", "/help/how-to-make-an-online-payment"),
            ("How do I place an order at Best Buy?", "/help"),
            ("Read more", "/help/how-do-i-place-an-order-at-best-buy"),
            ("Please check out our blog", "/blog"),
            ("How do I check out?", "/help/how-do-i-check-out"),
            ("Pay scales", "/hr"),
            ("Read more", "/hr/pay-scales"),
            ("Pay stubs", "/employee/pay-stubs"),
            ("How to check payment status", "/help"),
            ("Read more", "/help/how-to-check-payment-status"),
            ("PayScale Salary Calculator", "/salary-calculator"),
            ("PayPal Help Center", "/help"),
            ("View order details and payment history", "/account/orders"),
            ("View records", "/account/view-order-details-and-payment-history"),
            ("Download payment receipt", "/receipts/42"),
            ("Download payment receipt for order #42", "/receipts/42"),
            ("Download receipt for purchase AB-42", "/receipts/42"),
            ("Read more", "/account/receipt-for-purchase-ab-42"),
            ("Read more", "/account/payment-receipt-for-order-42"),
            ("View receipt", "/account/payment-receipt"),
            ("How do I make a payment?", "/help"),
            ("Read more", "/help/how-to-make-a-payment"),
            ("Where can I purchase tickets?", "/help"),
            ("Read more", "/help/how-to-purchase-tickets"),
            ("A complete guide to order tracking", "/help"),
            ("Read more", "/help/complete-guide-to-order-tracking"),
            ("Order history — A complete guide", "/help"),
            ("Read more", "/order-history/complete-guide"),
            ("How do I pay my bill?", "/help"),
            ("Read more", "/help/how-do-i-pay-my-bill"),
            ("Your order is complete — View receipt", "/account/receipts"),
            ("How to pay for your order", "/help"),
            ("Read more", "/help/how-to-pay-for-your-order"),
            ("How to place an order", "/help/how-to-place-an-order"),
            ("Read more", "/help/how-to-place-an-order"),
            ("Where to pay", "/help"),
            ("Read more", "/help/where-to-pay"),
            ("How to buy 4K TVs", "/help"),
            ("How to buy with a gift card", "/help"),
            ("Read more", "/help/how-to-buy-4k-tvs"),
            ("Read more", "/help/how-to-buy-with-a-gift-card"),
            ("Purchase history", "/account/purchase/history"),
            ("Payment history", "/account/payment/history"),
            ("View complete purchase history", "/account/purchase-history"),
            ("View complete payment history", "/account/payment-history"),
            ("Order tracking", "/account/order-tracking"),
            ("Best Buy Order Lookup", "/account/orders")
        ]).map { title, path in
            RiskControl(role: "AXLink", label: title, bundle: "com.apple.Safari",
                        web: true, url: base + path, page: base)
        }
        for control in navigationLinks + [brandedSearch, gitDocs, history, completeHistory, field, search, guide, report, article,
                                       stores, help, filters, blog, billing, billingSlug] {
            let returning = control.role == "AXSearchField"
            for checkout in [false, true] {
                var target = control
                if checkout {
                    if returning { target.page = base + "/account/complete-order-history/checkout" }
                    else { target.url = base + "/checkout" }
                }
                for answer in [true, false] {
                    let app = App()
                    app.risk = returning ? .shortcut("return", bundle: target.bundle, field: target) : .drivePress(target)
                    app.answer = answer
                    app.effect = .changed
                    var effects = 0
                    app.onEffect = { effects += 1 }
                    let result = try await run(app, kind: returning ? "press" : "ax_press")
                    #expect(app.asked.count == (checkout ? 0 : 1))
                    if answer && !checkout {
                        #expect(result.ok && app.writes == 1 && effects > 0)
                    } else {
                        #expect(result.dispatchCertainty == .notSent && app.writes == 0 && effects == 0)
                    }
                }
            }
        }
    }

    @Test(arguments: ["same", "checkout", "missing", "replacement", "owner", "form", "duringFacts"])
    func pressAfterFinalWindowRead(scenario: String) async throws {
        let chain = [1, 2, 3]
        var live: [Int]? = chain
        var moved = false, covered = false
        func facts(_ path: [Int]) -> RiskControl {
            RiskControl(role: "AXButton", label: "Next", bundle: "com.apple.Safari", web: true,
                        page: "https://shop.example/checkout", form: path.contains(4) || moved ? .inside : .outside)
        }
        let seen = facts(chain)
        let risk = ActionRisk.drivePress(seen)
        guard case .ask = risk, case .refuse = ActionRisk.drivePress(facts([1, 4, 3])) else {
            Issue.record("Expected review outside the form and handoff inside it")
            return
        }
        let authority = try gate()
        let revision = try #require(authority.activeRevision)
        try #require(authority.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
        var approvals = 0, writes = 0, effects = 0
        let result = await GeneralAction.perform(try action(), authority: authority, risk: risk,
            confirm: { _ in approvals += 1; return true },
            current: { live == chain }, recheck: { risk },
            grounded: {
                if covered {
                    switch scenario {
                    case "checkout": live = [1, 4, 3]
                    case "missing": live = nil
                    case "replacement": live = [1, 5, 3]
                    case "owner": live = [1, 2, 6]
                    case "form": moved = true
                    default: break
                    }
                }
                return true
            }, precommit: { covered = true; return nil },
            finalTargetMatches: {
                DesktopActionExecutor.pressTargetMatches(seen, chain: chain, readPath: { live }) { path in
                    let current = facts(path)
                    if scenario == "duringFacts" { live = [1, 4, 3] }
                    return current
                }
            },
            write: { writes += 1; return .delivered },
            effect: { effects += 1; return .changed },
            evidence: "Synthetic Next", timing: .init(settle: .zero))
        let ended = authority.endCommand(result)
        #expect(covered && approvals == 1)
        if scenario == "same" {
            #expect(ended.ok && writes == 1 && effects > 0)
        } else {
            #expect(ended.dispatchCertainty == .notSent && writes == 0 && effects == 0)
        }
    }

    @Test func userOnlyActionsNeverAskOrWrite() async throws {
        let cases = userOnlyCases()
        #expect(cases.count == 121 + numberedDeliveryDates.count)
        for (name, kind, risk) in cases {
            for answer in [true, false] {
                let app = App()
                app.answer = answer
                app.risk = risk
                var effects = 0
                app.onEffect = { effects += 1 }
                let result = try await run(app, kind: kind, review: "required")
                #expect(app.asked.isEmpty && app.writes == 0 && effects == 0, "\(name), answer \(answer)")
                #expect(!result.ok && result.dispatchCertainty == .notSent)
            }
            guard case .refuse = risk else { Issue.record("Expected handoff for \(name)"); continue }
        }
    }

    @Test(arguments: ["AXSearchField", "AXTextField", "AXComboBox"],
          ["search", "autocomplete", "text", "selection", "destination", "missingEditor", "missingDestination",
           "focusDuringDestination", "focusDuringIdentity", "missingFinalFocus", "stopDuringFocus"])
    func searchReturnAfterApproval(role: String, scenario: String) async throws {
        try await exerciseReturn(role: role, scenario: scenario, search: true)
    }

    @Test(arguments: ["lost", "focus", "owner", "default", "facts", "stop", "expired", "uncertain",
                      "rename", "defaultDuringDestination", "defaultDuringIdentity", "factsDuringIdentity",
                      "focusDuringDestination", "focusDuringIdentity", "missingFinalFocus", "stopDuringFocus"])
    func returnAfterFinalWindowRead(scenario: String) async throws {
        try await exerciseReturn(role: "AXTextField", scenario: scenario, search: false)
    }

    private func exerciseReturn(role: String, scenario: String, search: Bool) async throws {
        typealias Binding = ActionRisk.ReturnBinding<Int>
        let editsText = ActionRisk.bindsShortcutEditor(role: role, bindReturn: true)
        if role == "AXSearchField" { #expect(!ActionRisk.bindsShortcutEditor(role: role, bindReturn: false)) }
        let scope = UUID()
        func editor(_ text: String, caret: Int) -> AXEditorIdentity<Int> {
            .init(pid: 1, scope: scope, window: 2, field: 1, focus: 1,
                  selection: NSRange(location: caret, length: 0), text: text)
        }
        let reviewedEditor = editor("cats", caret: 4)
        let destination = EditDestination(pid: 1, window: 2, title: "Search", document: "")
        var liveEditor: AXEditorIdentity<Int>? = reviewedEditor
        var liveDestination: EditDestination<Int>? = destination
        func editorMatches() -> Bool {
            !editsText || (liveDestination == destination && liveEditor == reviewedEditor)
        }
        let bundle = search ? "com.apple.Safari" : "com.apple.finder"
        let layer = RiskControl(role: search ? "AXWindow" : "AXSheet", bundle: bundle,
                                surface: search ? .window : .dialog)
        let field = RiskControl(role: role, subrole: search && role != "AXSearchField" ? "AXSearchField" : "",
                                bundle: bundle, surface: layer.surface, web: search,
                                page: search ? "https://search.example/" : nil, focusOnly: true)
        let button = RiskControl(role: "AXButton", label: "Rename", bundle: bundle, surface: .dialog, isDefault: true)
        func binding(_ change: String) -> Binding? {
            if change == "lost" { return nil }
            var facts = button
            if change == "facts" { facts.label = "Delete Immediately" }
            return Binding(focus: change == "focus" ? 4 : 1, target: field, owner: change == "owner" ? 5 : 2,
                           layer: layer, button: search ? nil : (change == "default" ? 6 : 3),
                           buttonFacts: search ? nil : facts)
        }
        let original = binding("")
        var live = original
        let gate = ReadContentGate()
        gate.beginTask(alreadyRead: true)
        func risk() -> ActionRisk {
            guard original?.matches(live) == true else { return .unknownReturn }
            let decision = ActionRisk.shortcut("return", bundle: bundle, field: field,
                inDialog: !search, layer: layer, defaultButton: live?.buttonFacts)
            return gate.check(decision, .keys("return"), on: field, place: search ? .page : .unknown)
        }
        let now = Date().timeIntervalSince1970
        let wire: [String: Any] = ["cmd_id": "c", "kind": "press", "args": ["keys": "return"], "permit": [
            "permit_id": "p", "session_id": "s", "cmd_id": "c", "target_app": bundle,
            "issued_at": now - 2, "expires_at": now + (scenario == "expired" ? -1 : 60),
            "frame_seq": 0, "signature": String(repeating: "0", count: 64)
        ]]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        try #require(ActionRisk.route(action, bundle: bundle, general: true) == .shortcut)
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        let revision = try #require(authority.activeRevision)
        try #require(authority.beginCommand(revision: revision, expiresAt: now + 60))
        var approvals = 0, writes = 0, effects = 0
        var covered = false
        func stillCurrent() -> Bool {
            if scenario == "text" { liveEditor = editor("cars", caret: 4) }
            if scenario == "missingDestination" { liveDestination = nil }
            return true
        }
        var liveFocus: Int? = 1
        var finalReads: [String] = []
        func finalEditorMatches() -> Bool {
            // The old field still reports the reviewed destination, text and selection.
            finalReads.append("destination")
            if scenario == "defaultDuringDestination" { live = binding("default") }
            if scenario == "focusDuringDestination" { liveFocus = 4 }
            guard liveDestination == destination else { return false }
            finalReads.append("identity")
            if scenario == "defaultDuringIdentity" { live = binding("default") }
            if scenario == "factsDuringIdentity" { live = binding("facts") }
            if scenario == "focusDuringIdentity" { liveFocus = 4 }
            if scenario == "missingFinalFocus" { liveFocus = nil }
            return liveEditor == reviewedEditor
        }
        func readFocus() -> Int? {
            finalReads.append("focus")
            if scenario == "stopDuringFocus" { authority.revoke() }
            return liveFocus
        }
        func returnBinding() -> Binding? {
            finalReads.append("binding")
            if scenario == "selection" { liveEditor = editor("cats", caret: 2) }
            if scenario == "missingEditor" { liveEditor = nil }
            if scenario == "destination" {
                liveDestination = EditDestination(pid: 1, window: 2, title: "Search", document: "different")
            }
            guard liveFocus == 1 else { return nil }
            return live
        }
        let result = await GeneralAction.perform(action, authority: authority, risk: risk(),
            confirm: { _ in
                approvals += 1
                if scenario == "autocomplete" { liveEditor = editor("cars", caret: 4) }
                return true
            }, current: editorMatches, recheck: risk,
            grounded: {
                if covered && live == original { live = binding(scenario) }
                return true
            }, precommit: { covered = true; return nil },
            finalTargetMatches: {
                if scenario == "stop" { authority.revoke() }
                return original?.matchesForDispatch(stillCurrent: stillCurrent, readBinding: returnBinding,
                                                    editorMatches: finalEditorMatches, readFocus: readFocus) == true
            },
            write: { writes += 1; return .delivered },
            effect: { effects += 1; return search || scenario == "rename" ? .changed : .none },
            evidence: "Synthetic Return", timing: .init(settle: .zero))
        let ended = authority.endCommand(result)
        #expect(approvals == 1)
        if scenario != "autocomplete" { #expect(covered) }
        if ["defaultDuringDestination", "defaultDuringIdentity", "factsDuringIdentity"].contains(scenario) {
            #expect(liveFocus == original?.focus && editorMatches())
            #expect(live != original)
        }
        if ["focusDuringDestination", "focusDuringIdentity", "missingFinalFocus"].contains(scenario) {
            #expect(liveFocus != original?.focus)
        }
        if ["search", "rename", "focusDuringDestination", "focusDuringIdentity", "missingFinalFocus",
            "stopDuringFocus", "defaultDuringDestination", "defaultDuringIdentity", "factsDuringIdentity"].contains(scenario) {
            #expect(finalReads == ["binding", "destination", "identity", "binding", "focus"])
        }
        if scenario == "search" || scenario == "rename" {
            #expect(ended.ok && writes == 1 && effects > 0)
        } else if scenario == "uncertain" {
            #expect(ended.dispatchCertainty == .possiblySent && writes == 1)
            #expect(!authority.beginCommand(revision: revision, expiresAt: now + 60))
        } else {
            #expect(ended.dispatchCertainty == .notSent && writes == 0 && effects == 0)
        }
    }
}
