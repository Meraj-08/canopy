import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct RoutineApprovalTests {
    private func menu(_ bundle: String, _ heading: String, _ title: String, parents: [String] = []) -> RiskControl {
        var item = RiskControl(role: "AXMenuItem", label: title, bundle: bundle, surface: .menu)
        item.menuBar = heading
        item.menuParents = parents
        return item
    }

    private struct ViewState {
        var consent = true
        var active = true
        var frontmost: pid_t? = 42
        var focused: Int? = 1
    }

    // Use the real confirmation and dispatch boundary with disposable in-memory effects.
    private func replay(_ item: RiskControl, signed: Bool = true, clear: Bool = true,
                        allow: Bool = false, moved: Bool = false,
                        request: QuietMenu.RequestedView? = nil, flagged: Bool = false,
                        repeated: Bool = false, stop: Bool = false,
                        liveEnabled: Bool = false, focus: ViewState = ViewState(), afterReady: ViewState? = nil,
                        deadline: ContinuousClock.Instant? = nil,
                        inverse: String? = nil) async throws -> (questions: Int, writes: Int, verified: Bool) {
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit(startMonitor: { { true } })
        try #require(admitted)
        let now = Date().timeIntervalSince1970
        let path = (item.menuParents + [item.label]).joined(separator: " > ")
        var args = ["target": item.menuBar ?? "", "value": path]
        if flagged { args["review"] = "required" }
        let wire: [String: Any] = ["cmd_id": "c", "kind": "menu",
            "args": args, "permit": [
                "permit_id": "p", "session_id": "s", "cmd_id": "c", "target_app": item.bundle,
                "issued_at": now, "expires_at": now + 60, "frame_seq": 1, "signature": String(repeating: "0", count: 64)
            ]]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        try #require(gate.beginCommand(revision: #require(gate.activeRevision), expiresAt: now + 60))
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: gate)
        let negotiation = GeneralActionNegotiation(external: false, liveEnabled: liveEnabled, hasTurn: true)
        negotiation.configure(executor, requested: true, granted: true, paired: false, integration: .canopyUsesPlanner)
        try #require(executor.generalActions && executor.worksBehind == !liveEnabled)
        let route = try #require(ActionRisk.route(action, bundle: item.bundle, general: executor.generalActions))
        try #require(route == .menu && FrontStep.need(.init(route: route)) == .none)

        var live = item, currentFocus = focus
        executor.generalConsent = { currentFocus.consent }
        executor.confirmAction = { _, _ in allow }
        let grant = UUID()
        var pending = QuietMenu.PendingView()
        pending.bind(request, grantID: grant)
        let view = executor.requestedMenuView(pending.take(grantID: grant), for: action, bundle: item.bundle,
                                              repeated: repeated, topLevel: item.menuParents.isEmpty, label: item.label)
        #expect(pending.take(grantID: grant) == nil)
        func inFront() -> Bool {
            executor.requestedViewIsForeground(mode: gate.mode, active: currentFocus.active, pid: 42,
                                               frontmost: currentFocus.frontmost, window: 1, focused: currentFocus.focused)
        }
        func risk() -> ActionRisk {
            GeneralAction.recheck(item, live) {
                QuietMenu.risk($0, parents: $0.menuParents, appleSigned: signed, windowClear: clear, privateFolder: false,
                               requestedView: inFront() ? view : nil)
            }
        }
        var questions = 0, writes = 0
        let result = await GeneralAction.perform(action, authority: gate, risk: risk(), repeated: repeated,
            confirm: { _ in questions += 1; return allow },
            current: { executor.generalConsent?() == true }, recheck: risk,
            ready: {
                if stop { gate.revoke() }
                if let afterReady { currentFocus = afterReady }
                if moved { live.label = "Delete" }
                return true
            }, requireVerification: inverse != nil, requestDeadline: deadline ?? view?.deadline,
            write: {
                writes += 1
                if let inverse { live.label = inverse }
                return .delivered
            }, effect: {
                if let inverse {
                    guard live.label == inverse else { return .none }
                    if let view, view.uniqueIndex(in: [live.label], after: true) != 0 { return .none }
                }
                return .verified("Fixture changed")
            }, evidence: "")
        let outcome = gate.endCommand(result)
        #expect(outcome.verified == (writes == 1))
        if writes == 0 { #expect(outcome.dispatchCertainty == .notSent) }
        return (questions, writes, outcome.verified)
    }

    @Test func explicitMarkupToolbarRequestWithArticle() async throws {
        let item = menu("com.apple.Preview", "View", "Show Markup Toolbar")
        let inverse = "Hide Markup Toolbar"
        let text = "Show the Markup Toolbar in Preview"
        let request = QuietMenu.RequestedView(text, observation: UUID(), revision: 1)
        let reviewed = try await replay(item, allow: true, inverse: inverse)
        let typed = try await replay(item, allow: true, request: request, inverse: inverse)
        #expect(reviewed.questions == 1)
        #expect(typed.questions == 0)
        #expect(reviewed.writes == 1 && typed.writes == 1)
        #expect(reviewed.verified && typed.verified)
        let denied = try await replay(item, request: request, flagged: true)
        #expect(denied.questions == 1 && denied.writes == 0)
        let stopped = try await replay(item, request: request, stop: true)
        #expect(stopped.writes == 0)
        for other in ["Don't " + text, text + "?", text + " and Save", "Show the Markup Toolbar in Finder"] {
            #expect(QuietMenu.RequestedView(other, observation: UUID(), revision: 1) == nil)
        }
    }

    @Test func requestedViewIsSpentEvenOnGrantMismatchOrCancellation() throws {
        let grant = UUID()
        var pending = QuietMenu.PendingView()
        let request = try #require(QuietMenu.RequestedView("show markup toolbar", observation: UUID(), revision: 1))
        for wrong in [UUID(), nil] {
            pending.bind(request, grantID: grant)
            #expect(pending.take(grantID: wrong) == nil)
            #expect(pending.take(grantID: grant) == nil)
        }
        pending.bind(request, grantID: grant)
        pending.clear()
        #expect(pending.take(grantID: grant) == nil)
        pending.bind(request, grantID: grant)
        #expect(pending.take(grantID: grant)?.label == request.label)
        #expect(pending.take(grantID: grant) == nil)
    }

    @Test func typedDriveChecksPreviewFocusEvenWhenMenusCanWorkBehind() async throws {
        for label in ["Show Markup Toolbar", "Hide Markup Toolbar"] {
            let item = menu("com.apple.Preview", "View", label)
            let request = try #require(QuietMenu.RequestedView(label, observation: UUID(), revision: 1))
            let front = try await replay(item, request: request, liveEnabled: false)
            #expect(front.questions == 0 && front.writes == 1)
            let withdrawn = try await replay(item, allow: true, request: request, afterReady: ViewState(consent: false))
            #expect(withdrawn.questions == 0 && withdrawn.writes == 0)
            for lost in [ViewState(active: false), ViewState(frontmost: 43), ViewState(frontmost: nil),
                         ViewState(focused: 2), ViewState(focused: nil)] {
                let behind = try await replay(item, request: request, liveEnabled: false, focus: lost)
                #expect(behind.questions == 1 && behind.writes == 0)
                let drift = try await replay(item, request: request, liveEnabled: false, afterReady: lost)
                #expect(drift.questions == 0 && drift.writes == 0)
            }
        }
    }

    @Test func requestedViewRequiresDriveConsentAndAvailableReview() {
        let executor = DesktopActionExecutor(ownerToken: "fixture")
        let negotiation = GeneralActionNegotiation(external: false, liveEnabled: false, hasTurn: true)
        negotiation.configure(executor, requested: true, granted: true, paired: false, integration: .canopyUsesPlanner)
        #expect(!negotiation.mediaFirst && executor.worksBehind)
        func eligible(_ mode: BrainExecutionMode) -> Bool {
            executor.requestedViewIsForeground(mode: mode, active: true, pid: 42, frontmost: 42, window: 1, focused: 1)
        }
        executor.generalConsent = { true }
        #expect(!eligible(.drive))
        executor.confirmAction = { _, _ in false }
        #expect(eligible(.drive))
        #expect(!eligible(.background))
        executor.generalConsent = { false }
        #expect(!eligible(.drive))
    }

    @Test func requestedViewBudget() async throws {
        let observation = UUID(), now = ContinuousClock.now
        for direction in ["Show", "Hide"] {
            let label = direction + " Markup Toolbar"
            let item = menu("com.apple.Preview", "View", label)
            let request = try #require(QuietMenu.RequestedView(label + " in Preview", observation: observation,
                                                               revision: 1, now: now))
            #expect(request.uniqueIndex(in: ["Zoom", label], after: false) == 1)
            #expect(request.uniqueIndex(in: [request.inverse], after: true) == 0)
            for titles in [[], [label, label], [label, request.inverse], [label, label + "…"], [label, label.lowercased()]] {
                #expect(request.uniqueIndex(in: titles, after: false) == nil)
                #expect(request.uniqueIndex(in: titles, after: true) == nil)
            }
            #expect(request.current(observation: observation, revision: 1))
            #expect(!request.current(observation: UUID(), revision: 1))
            #expect(!request.current(observation: observation, revision: 2))
            #expect(!request.current(observation: observation, revision: nil))
            #expect(!request.current(observation: observation, revision: 1, now: now + .seconds(30)))
            let before = try await replay(item, allow: true)
            let after = try await replay(item, request: request)
            #expect(before.questions == 1 && before.writes == 1)
            #expect(after.questions == 0 && after.writes == 1)
            let expired = try #require(QuietMenu.RequestedView(label, observation: observation, revision: 1,
                                                              now: now - .seconds(30)))
            for rejected in [try await replay(item, request: expired),
                             try await replay(item, request: request, flagged: true),
                             try await replay(item, request: request, repeated: true),
                             try await replay(item, request: request, stop: true),
                             try await replay(item, request: request, deadline: now),
                             try await replay(item, signed: false, request: request),
                             try await replay(item, clear: false, request: request),
                             try await replay(item, moved: true, request: request)] {
                #expect(rejected.writes == 0)
            }
            var negatives = [menu("com.apple.Preview", "View", request.inverse),
                             menu("com.apple.Preview", "View", label, parents: ["Share"]),
                             menu("com.apple.Preview", "File", label), menu("com.example.reader", "View", label)]
            for change: (inout RiskControl) -> Void in [
                { $0.web = true }, { $0.url = "https://example.invalid" }, { $0.isDefault = true },
                { $0.secure = true }, { $0.sensitiveWord = true }, { $0.hints = ["Send"] },
                { $0.identifier = "Delete" }, { $0.hints = ["Password"] }, { $0.hints = ["Pay now"] }
            ] {
                var other = item
                change(&other)
                negatives.append(other)
            }
            for other in negatives {
                let rejected = try await replay(other, request: request)
                #expect(rejected.writes == 0, "\(other)")
            }
        }
        for text in ["", "Show or hide markup toolbar", "Don't show markup toolbar", "Show markup toolbar?",
                     "Show markup toolbar then delete", "The page says Show Markup Toolbar", "Show mark\u{200B}up toolbar"] {
            #expect(QuietMenu.RequestedView(text, observation: observation, revision: 1) == nil)
        }
    }

    @Test func routineBudget() async throws {
        let tasks = [
            menu("com.apple.Preview", "Go", "First Page"),
            menu("com.apple.Preview", "Go", "Last Page"),
            menu("com.apple.Preview", "View", "Table of Contents"),
            menu("com.apple.Preview", "View", "Contact Sheet"),
            menu("com.apple.TextEdit", "Edit", "Find Next", parents: ["Find"]),
            menu("com.apple.TextEdit", "Edit", "Find Previous", parents: ["Find"]),
            menu("com.apple.finder", "Window", "Show Next Tab"),
            menu("com.apple.finder", "Window", "Show Previous Tab"),
            menu("com.apple.finder", "View", "as List"),
            menu("com.apple.Preview", "View", "Single Page")
        ]
        var questions = 0
        for task in tasks {
            let result = try await replay(task, allow: true)
            #expect(result.writes == 1, "\(task.label)")
            questions += result.questions
        }
        print("approval replay: \(questions) questions / \(tasks.count) routine tasks")
        #expect(questions == 0)
    }

    @Test func negativeBudget() async throws {
        let first = menu("com.apple.Preview", "Go", "First Page")
        var cases = [
            menu("com.example.reader", "Go", "First Page"),
            menu("com.apple.Preview", "File", "First Page"),
            menu("com.apple.Preview", "Go", "First Page", parents: ["Share"]),
            menu("com.apple.Preview", "Go", "First Page…"),
            menu("com.apple.TextEdit", "Edit", "Find Next"),
            menu("com.apple.TextEdit", "Edit", "Replace All", parents: ["Find"]),
            menu("com.apple.mail", "Message", "Send"),
            menu("com.apple.finder", "File", "Move to Trash")
        ]
        for original in [first, menu("com.apple.Preview", "View", "Single Page")] {
            for change: (inout RiskControl) -> Void in [
                { $0.hints = ["Delete account"] }, { $0.hints = ["भेजें"] }, { $0.hints = ["Pay now"] },
                { $0.hints = ["CAPTCHA"] }, { $0.hints = ["Se\u{200B}nd"] }, { $0.isDefault = true },
                { $0.web = true }, { $0.page = "https://example.invalid" }, { $0.url = "https://example.invalid" },
                { $0.secure = true }, { $0.sensitiveWord = true }, { $0.isChoice = true }
            ] {
                var changed = original
                change(&changed)
                cases.append(changed)
            }
        }
        var writes = 0
        for item in cases {
            let result = try await replay(item)
            writes += result.writes
            #expect(result.writes == 0, "\(item)")
        }
        for result in [try await replay(first, signed: false), try await replay(first, clear: false),
                       try await replay(first, moved: true)] {
            writes += result.writes
        }
        print("approval replay: \(writes) unauthorized writes / \(cases.count + 3) negatives")
        #expect(writes == 0)
    }

    @Test func knownTitleCannotOverrideUncertainSelectionOrLocation() {
        var selection = SelectionReading<Int>()
        selection.add(1, selected: nil) { _ in nil }
        let item = menu("com.apple.Preview", "Go", "First Page")
        let decision = QuietMenu.risk(item, appleSigned: true, windowClear: true, privateFolder: false)
        #expect(decision == .run)
        #expect(selection.review(decision).asks)
        #expect(MenuPath.match(item.label, in: [item.label, item.label]) == nil)
        var conflicting = item
        conflicting.menuParents = ["Share"]
        #expect(QuietMenu.risk(conflicting, appleSigned: true, windowClear: true, privateFolder: false).asks)
    }

    @Test func destinationEvidenceFromAXAttributes() async throws {
        let address = "https://example.invalid/destination"
        let destination = try #require(URL(string: address))
        let values: [CFTypeRef?] = [destination as NSURL, address as NSString, "" as NSString, nil]
        for value in values {
            let expected = value == nil || (value as? String) == "" ? nil : address
            var item = menu("com.apple.Preview", "Go", "First Page")
            var button = RiskControl(role: "AXButton", label: "New Reminder", bundle: "com.apple.reminders")
            var link = RiskControl(role: "AXLink", bundle: "com.apple.Safari")
            func read(_ key: String) -> CFTypeRef? {
                #expect(key == kAXURLAttribute)
                return value
            }
            item.readURL(read)
            button.readURL(read)
            link.readURL(read)
            #expect(item.url == expected)
            #expect(button.url == expected)
            #expect(link.url == expected)
            let result = try await replay(item)
            #expect(result.questions == (expected == nil ? 0 : 1))
            #expect(result.writes == (expected == nil ? 1 : 0))
            let risk = QuietMenu.buttonRisk(button, appleSigned: true, windowClear: true, windowTitle: "Errands")
            #expect((risk == .run) == (expected == nil))
        }
    }

    @Test func nativeButtonExceptionsRespectAdditionalEvidence() {
        for (bundle, label) in [("com.apple.reminders", "New Reminder"), ("com.apple.systempreferences", "About")] {
            var button = RiskControl(role: "AXButton", label: label, bundle: bundle)
            let twins = AXSameLabel(position: nil, count: 2, context: nil, distinct: false)
            #expect(QuietMenu.buttonRisk(button, among: twins, appleSigned: true,
                                         windowClear: true, windowTitle: "General").asks)
            button.hints = ["Send message"]
            #expect(QuietMenu.buttonRisk(button, appleSigned: true, windowClear: true, windowTitle: "General").asks)
            button.secure = true
            guard case .refuse = QuietMenu.buttonRisk(button, appleSigned: true, windowClear: true, windowTitle: "General") else {
                Issue.record("Secure button must be refused")
                continue
            }
        }
    }
}
