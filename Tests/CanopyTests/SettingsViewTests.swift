import CanopyBrainClient
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct SettingsViewTests {
    let local = ModelRow(id: "local", name: "Qwen 3 8B with Ollama", state: .working, recommended: "Works on this Mac")
    let plan = ModelRow(id: "plan", name: "ChatGPT plan (Codex)", company: "OpenAI", state: .signedIn)
    let key = ModelRow(id: "key", name: "Gemini", company: "Google", state: .keySaved)

    private var settings: SettingsContent {
        var data = SettingsContent(version: "Version 0.1", shortcuts: ["Control–Space", "Control–Option–Space"],
                                   shortcut: "Control–Space", language: .india, whisperSize: "148 MB",
                                   keyCompanies: ["OpenAI", "Anthropic", "Google", "OpenRouter"])
        data.permissions = [.accessibility: .allowed, .screenRecording: .missing]
        data.plans = ["plan", "gemini", "grok", "claude"]
        data.discovery = .results([local, plan,
            ModelRow(id: "gemini", name: "Gemini plan (Antigravity)", company: "Google", state: .found),
            ModelRow(id: "grok", name: "Grok plan", company: "xAI", state: .notInstalled)])
        data.eligible = ["local", "plan"]
        data.active = local
        data.creditNotices["plan"] = "This uses your OpenAI plan. If extra charges are turned on in your account, tasks can cost extra, and Canopy can’t check or limit that."
        return data
    }

    @Test func filtersConnectionsAndRejectsUnverifiedBilling() {
        var data = settings
        let blocked = ModelRow(id: "grok", name: "Grok", company: "xAI", state: .blocked(.chargesUnclear(canAccept: false)))
        let claude = ModelRow(id: "claude", name: "Claude", company: "Anthropic", state: .signedIn)
        var unclear = plan
        unclear.state = .blocked(.chargesUnclear(canAccept: true))
        data.discovery = .results([blocked, claude, unclear])
        data.creditNotices = [:]
        data.eligible.formUnion(["grok", "claude"])
        #expect(data.rows == [blocked, unclear])
        #expect(!data.canChoose(blocked))
        #expect(!data.canChoose(unclear))
        data.creditNotices["plan"] = "This plan could cost extra."
        #expect(data.canChoose(unclear))
        #expect(!data.canChoose(plan))
    }

    @Test func versionComesFromTheBundle() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bundle")
        defer { try? FileManager.default.removeItem(at: folder) }
        let contents = folder.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "0.7"], format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        #expect(SettingsContent.bundleVersion(try #require(Bundle(path: folder.path))) == "Version 0.7")
    }

    @Test func unverifiedToolsBlockUseAndFallback() {
        var data = settings
        data.toolsUnverified = ["plan"]
        data.creditNotices["plan"] = "This plan could cost extra."
        data.agreements = ["OpenAI"]
        data.localOnly = false
        data.connected = ["plan"]
        #expect(!data.canChoose(plan))
        #expect(data.status(plan) == "Canopy can’t yet confirm that Codex’s own tools are off.")
        #expect(data.alternatives.isEmpty)
        #expect(SettingsContent.toolName("Grok plan") == "Grok")
        #expect(SettingsContent.toolName("Gemini plan (Antigravity)") == "Antigravity")
    }

    @Test func planApprovalIsCompanySpecific() {
        var data = settings
        data.creditNotices = [:]
        data.agreements = ["Google"]
        #expect(!data.canChoose(plan))
        data.agreements.append("OpenAI")
        #expect(data.canChoose(plan))
        data.discovery = .looking
        #expect(!data.canChoose(plan))
    }

    @Test func signOutIsOfferedForUsedAndSignedInPlansOnly() {
        var data = settings
        func row(_ plan: ModelAccountCheck, _ state: ModelState) -> ModelRow {
            ModelRow(id: plan.rawValue, name: plan.toolName, company: plan.recipient, state: state)
        }
        data.plans = Set(ModelAccountCheck.all.map(\.rawValue))
        data.toolsUnverified = []
        data.agreements = []
        data.discovery = .results([row(.codex, .signedIn), row(.antigravity, .found), row(.grok, .signedOut), key])
        #expect(data.planCompanies == ["OpenAI"])
        data.agreements = ["Google"]
        #expect(data.planCompanies == ["Google", "OpenAI"])
        data.toolsUnverified = [ModelAccountCheck.codex.rawValue]
        #expect(data.planCompanies == ["Google"])
        data.unfinishedPlans = ["xAI"]
        #expect(data.planCompanies == ["Google", "xAI"])
        #expect(data.canDisconnect("Google") && !data.canDisconnect("xAI"))
        // An update that Canopy hasn't checked must not strand the sign-in it still keeps.
        data.keptSignIns = ["OpenAI"]
        #expect(data.planCompanies == ["Google", "OpenAI", "xAI"])
    }

    @Test func onlyAConfirmedSignOutSaysSignedOut() {
        for plan in [ModelAccountCheck.codex, .grok] {
            #expect(plan.signOutMessage(code: "signed_out", problem: nil, removed: 3) == plan.signedOutMessage)
            #expect(plan.signOutMessage(code: "local_only", problem: "Fixture reason.", removed: 0) == "Fixture reason.")
            for (code, problem) in [("busy", "Close the other check."), ("host_refused", nil), ("timeout", nil), ("local_only", nil), (nil, nil)] as [(String?, String?)] {
                let message = plan.signOutMessage(code: code, problem: problem, removed: 3)
                #expect(message != plan.signedOutMessage && !message.contains("Signed out"))
                #expect(message.contains("\(plan.recipient) didn’t confirm the sign-out"))
                #expect(message.contains("End the session in"))
            }
            #expect(plan.signOutMessage(code: nil, problem: nil, removed: 0).contains("no \(plan.toolName) sign-in"))
        }
    }

    @Test func aFailedAntigravitySignOutClaimsOnlyWhatIsKnown() {
        let plan = ModelAccountCheck.antigravity
        let busy = plan.signOutFailure(code: "busy", problem: "Fixture.")
        #expect(busy.contains("is busy") && busy.contains("You’re still signed in"))
        #expect(plan.signOutFailure(code: "not_installed", problem: "Fixture reason.") == "Fixture reason.")
        // The tool may have signed out before it stopped answering.
        for code in ["timeout", "unavailable", nil] {
            let message = plan.signOutFailure(code: code, problem: "Provider check timed out. Try again.")
            #expect(message.contains("couldn’t confirm") && message.contains("may still be signed in"))
            #expect(!message.contains("Provider"))
        }
    }

    @Test func onlyTheSharedSignInWarnsAboutOtherApps() {
        #expect(ModelAccountCheck.antigravity.signOutWarning.contains("also signs out the Antigravity app, IDE, and command line"))
        for plan in [ModelAccountCheck.codex, .grok] {
            #expect(plan.signOutWarning.contains("outside Canopy stays signed in"))
        }
    }

    @Test func plainLanguageOutsideAdvanced() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Canopy/Settings")
        let words = #"(?i)\b(brain|planner|provider|route|digest|chain|fallback|token|drive|background mode|dry run|preflight|AX|MCP|receipt|consent|permit|CLI)\b"#
        for file in ["SettingsScreen.swift", "SettingsPages.swift", "SettingsModels.swift", "PlanSignIn.swift", "PlanSignOut.swift", "ClientConnections.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            let ordinary = source.components(separatedBy: "var advanced: some View")[0]
            for line in ordinary.split(separator: "\n") {
                let pieces = line.components(separatedBy: "\"")
                for index in pieces.indices where index % 2 == 1 {
                    #expect(pieces[index].range(of: words, options: .regularExpression) == nil)
                }
            }
        }
    }

    @Test func localMainModelsOfferOnlyLocalBackups() {
        var data = settings
        let second = ModelRow(id: "key2", name: "GPT", company: "OpenAI", state: .keySaved)
        data.discovery = .results([local, key, second])
        data.eligible = ["local", "key", "key2"]
        data.connected = data.eligible
        data.localOnly = false
        data.active = key
        #expect(data.alternatives == [local, second])
        data.active = local
        #expect(data.alternatives.isEmpty)
        data.active = plan
        data.plans = ["plan"]
        #expect(data.alternatives == [local])
    }

    @Test func backupIdentityDoesNotDependOnDiscovery() {
        let second = ModelRow(id: "key2", name: "GPT", company: "OpenAI", state: .keySaved)
        let backups: [(String, SavedModel?)] = [
            ("none", nil),
            ("onThisMac", SavedModel(id: "local", name: local.name, recipient: .onThisMac)),
            ("company", SavedModel(id: "key2", name: second.name, recipient: .company("OpenAI"))),
            ("unknown", SavedModel(id: "key2", name: second.name, recipient: .unknown))]
        for (kind, backup) in backups {
            for mainOnline in [false, true] {
                if kind == "onThisMac" && !mainOnline { continue }
                for localOnly in [true, false] {
                    for discovery in ["looking", "failed", "with", "without"] {
                        var data = settings
                        data.plans = []
                        data.eligible = ["local", "key", "key2"]
                        data.connected = data.eligible
                        data.localOnly = localOnly
                        data.active = mainOnline ? key : local
                        data.alternative = backup
                        switch discovery {
                        case "looking": data.discovery = .looking
                        case "failed": data.discovery = .failed
                        case "with": data.discovery = .results([local, key, second])
                        default: data.discovery = .results([local, key])
                        }
                        let cell = "\(kind) main online \(mainOnline) local only \(localOnly) \(discovery)"
                        var expected: [String] = []
                        if !localOnly {
                            if mainOnline { expected.append("Google") }
                            if kind == "company" { expected.append("OpenAI") }
                        }
                        #expect(data.recipients == expected, Comment(rawValue: cell))
                        #expect(data.backupRecipientUnknown == (kind == "unknown" && !localOnly), Comment(rawValue: cell))
                        var label = "Stop and tell me"
                        if let backup {
                            let found = discovery == "with" || (discovery == "without" && kind == "onThisMac")
                            let listed = found && (kind == "onThisMac" || (!localOnly && mainOnline))
                            label = listed ? backup.name : "\(backup.name) – can’t be checked right now"
                        }
                        #expect(data.backupLabel == label, Comment(rawValue: cell))
                    }
                }
            }
        }
    }

    @Test func connectionFailureMakesNoDeliveryClaim() {
        var row = plan
        row.state = .blocked(.offline)
        let text = settings.status(row)
        #expect(text.contains("Couldn’t reach") && text.contains("try again"))
        for state in [ModelState.blocked(.modelRetired("Old")), .blocked(.priceUnknown), .blocked(.offline)] {
            row.state = state
            #expect(!settings.status(row).lowercased().contains("sent"))
        }
    }

    @Test func privacySwitchesSaveOnlyTheChangedChoiceAndReportFailedWrites() throws {
        let domain = "SettingsSharing." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        var page = settings
        page.localOnly = false
        page.active = plan
        page.alternative = SavedModel(id: key.id, name: key.name, recipient: .company("Google"))
        page.readSharing(session.sharingChoices)
        #expect(page.sharingSwitches && page.shareText.isEmpty && page.sharePictures.isEmpty)
        var edited = page
        edited.shareText.insert("OpenAI")
        edited.sharePictures.insert("Google")
        #expect(edited.saveSharing(changedFrom: page, session: session) == nil)
        let restarted = LiveSessionController(defaults: defaults, foreground: { nil })
        page.readSharing(restarted.sharingChoices)
        #expect(page.shareText == ["OpenAI"] && page.sharePictures == ["Google"])
        #expect(page.sharingDisclosure("OpenAI").contains("Screenshots stay on this Mac"))
        #expect(page.sharingDisclosure("Google").contains("plus screenshots"))
        edited.shareText.remove("OpenAI")
        #expect(edited.saveSharing(changedFrom: page, session: session) == nil)
        page.readSharing(session.sharingChoices)
        #expect(page.shareText.isEmpty && page.sharePictures == ["Google"])
        // A second writer makes the original session's settings stale.
        let writer = LiveSessionController(defaults: defaults, foreground: { nil })
        #expect(writer.setSharing(.notes, company: "Google", enabled: true))
        edited.sharePictures.remove("Google")
        let notice = edited.saveSharing(changedFrom: page, session: session)
        #expect(notice?.contains("off until you quit") == true)
        page.readSharing(session.sharingChoices)
        #expect(page.sharePictures.isEmpty)
        edited.shareText.insert("OpenAI")
        #expect(edited.saveSharing(changedFrom: page, session: session) != nil)
        #expect(!session.sharingChoices.allows(.text, company: "OpenAI"))
    }

    @Test func separateCheckerIsDisclosedAndRevocableBeforeAndDuringATask() throws {
        let domain = "CheckerSharing." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let routes = ["gemini:gemini-3.5-flash-lite"]
        #expect(session.preferences.update { $0.localOnly = false })
        #expect(session.discloseChecker(.openai, providers: routes))
        #expect(session.checkerRecipient == nil)
        #expect(session.setSharing(.text, company: "OpenAI", enabled: true))
        #expect(!session.discloseChecker(.openai, providers: routes))
        #expect(session.statusLine.contains("OpenAI") && session.connection == nil)
        #expect(session.taskView.state == .ended(.notPossible(session.statusLine)))
        #expect(session.checkerRecipient == .openai)
        var page = settings
        page.localOnly = false
        page.active = key
        page.readSharing(session.sharingChoices)
        #expect(page.savedOnly == ["OpenAI"])
        #expect(session.discloseChecker(.openai, providers: routes))
        session.recordConnectedProviders(routes)
        session.checkerCompany = .openai
        session.beginSharingForTask()
        session.isRunning = true
        page.readSharing(session.sharingChoices, planners: session.sharingPlannerCompanies, checker: session.checkerCompany)
        #expect(page.recipients == ["Google", "OpenAI"] && page.savedOnly.isEmpty)
        #expect(session.textAllowed && !session.picturesAllowed)
        var edited = page
        edited.shareText.remove("OpenAI")
        #expect(edited.saveSharing(changedFrom: page, session: session) == nil)
        #expect(!session.isRunning && !session.sharingChoices.allows(.text, company: "OpenAI"))
        #expect(session.checkerRecipient == nil)
        #expect(session.discloseChecker(.openai, providers: routes))
    }

    @Test func localCheckerAddsNoCompanyAndInactiveGrantsRemainRevocable() throws {
        let domain = "LocalChecker." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        for kind in SharingKind.allCases { #expect(session.setSharing(kind, company: "OpenAI", enabled: true)) }
        let routes = ["gemini:gemini-3.5-flash-lite"]
        session.recordConnectedProviders(routes)
        session.beginSharingForTask()
        #expect(session.discloseChecker(nil, providers: routes))
        #expect(!session.textAllowed && !session.picturesAllowed)
        var page = settings
        page.localOnly = false
        page.active = key
        page.readSharing(session.sharingChoices, planners: session.sharingPlannerCompanies, checker: session.checkerCompany)
        #expect(page.recipients == ["Google"] && page.savedOnly == ["OpenAI"])
        var edited = page
        edited.shareText = []
        edited.sharePictures = []
        edited.shareNotes = []
        #expect(edited.saveSharing(changedFrom: page, session: session) == nil)
        #expect(session.sharingChoices.companies.isEmpty)
        page.readSharing(session.sharingChoices, planners: ["Google", "Anthropic"], checker: .google)
        #expect(page.recipients == ["Google", "Anthropic"])
        page.localOnly = true
        #expect(page.recipients.isEmpty)
    }

    @Test func sharingIsSeparateAndOffByDefault() {
        var data = settings
        #expect(data.localOnly && data.shareText.isEmpty && data.sharePictures.isEmpty)
        data.shareText.insert("Google")
        data.sharePictures.insert("OpenAI")
        func message(_ company: String) -> String {
            OnlineSharing.disclosure(company: company, text: data.shareText.contains(company),
                                     pictures: data.sharePictures.contains(company))
        }
        #expect(message("Google").contains("Screenshots stay on this Mac"))
        #expect(message("Google").contains("plus names, file names and text on screen"))
        #expect(message("OpenAI").contains("plus screenshots"))
        #expect(!message("OpenAI").contains("plus names"))
        #expect(message("Anthropic").contains("By default, Canopy leaves out file and note names, page text and screenshots."))
        data.sharePictures.insert("Google")
        #expect(message("Google").contains("text on screen and screenshots"))
        #expect(!message("Google").contains("stay on this Mac"))
    }

    @Test func agreementAndPrivacyDescribeTheSameDefault() {
        let message = OnlineSharing.defaultDisclosure("OpenAI")
        #expect(message.contains("your request and the names of the buttons and fields in the app go to OpenAI"))
        #expect(message == OnlineSharing.disclosure(company: "OpenAI", text: false, pictures: false))
    }

    @Test func agreementPictures() throws {
        for look in RenderSupport.Look.both {
            let sheet = ModelAgreement(row: plan, notice: settings.creditNotices[plan.id]) { _, _ in
                Issue.record("Rendering cannot authorize a model")
            }
            let image = try RenderSupport.image(of: sheet, look: look)
            #expect(RenderSupport.colourCount(image, step: 15) > 10)
            try RenderSupport.save(image, "settings-agreement-\(look.name)")
        }
    }

    @Test func clearsSecretAndIgnoresBlankInput() {
        var input = UUID().uuidString
        var calls = 0
        SettingsKeyEntry.submit(&input, company: "Google") { _, _ in calls += 1 }
        #expect(input.isEmpty)
        input = "   "
        SettingsKeyEntry.submit(&input, company: "Google") { _, _ in calls += 1 }
        #expect(input.isEmpty && calls == 1)
    }

    @Test func settingsPictures() throws {
        for look in RenderSupport.Look.both {
            for page in SettingsScreen.Page.allCases {
                try render(settings, page, page.rawValue.lowercased(), look)
            }
            var data = settings
            data.active = nil
            data.discovery = .results([])
            try render(data, .model, "model-empty", look)
            var unverified = settings
            unverified.discovery = .results([local,
                ModelRow(id: "plan", name: "ChatGPT plan (Codex)", company: "OpenAI", state: .found),
                ModelRow(id: "grok", name: "Grok plan", company: "xAI", state: .signedOut),
                ModelRow(id: "gemini", name: "Gemini plan (Antigravity)", company: "Google", state: .signedIn)])
            unverified.toolsUnverified = ["plan", "grok", "gemini"]
            try render(unverified, .model, "model-tools-unverified", look)
            try render(unverified, .safety, "safety-takeover", look)
            data.active = plan
            data.localOnly = false
            try render(data, .privacy, "privacy-online", look)
        }
    }

    @Test func showAPIKeysScrollsToHeading() throws {
        var data = settings
        // Leave enough space after the heading for top alignment, even on a short page.
        data.keyCompanies += (1...8).map { "Provider \($0)" }
        data.agreements = (1...6).map { "Plan \($0)" }
        let screen = SettingsScreen(content: .constant(data), page: .model,
                                    send: { _ in Issue.record("Unexpected action") },
                                    saveKey: { _, _ in Issue.record("Unexpected save"); return nil })
        let jump = ScrollViewReader { proxy in
            screen.onAppear { SettingsScreen.showAPIKeys(proxy) }
        }
        for look in RenderSupport.Look.both {
            let before = try RenderSupport.image(of: screen, size: Theme.Size.settings, look: look)
            let after = try RenderSupport.image(of: jump, size: Theme.Size.settings, look: look, settle: 0.15)
            #expect(before.tiffRepresentation != after.tiffRepresentation)
            try RenderSupport.save(after, "settings-api-keys-jump-\(look.name)")
        }
    }

    @Test func modelPageScrolledToEnd() throws {
        var data = settings
        data.active = key
        data.localOnly = false
        data.savedKeys = ["Google"]
        data.discovery = .results(data.rows + [key])
        for look in RenderSupport.Look.both {
            let screen = SettingsScreen(content: .constant(data), page: .model,
                                        send: { _ in Issue.record("Unexpected action") },
                                        saveKey: { _, _ in Issue.record("Unexpected save"); return nil })
                .defaultScrollAnchor(.bottom)
            let image = try RenderSupport.image(of: screen, size: Theme.Size.settings, look: look)
            #expect(RenderSupport.colourCount(image, step: 15) > 10)
            try RenderSupport.save(image, "settings-model-bottom-\(look.name)")
        }
    }

    @Test func recoveryAndLongText() throws {
        var data = settings
        data.active = nil
        data.discovery = .looking
        for look in RenderSupport.Look.both { try render(data, .model, "looking", look) }
        data.discovery = .failed
        for look in RenderSupport.Look.both { try render(data, .model, "failed", look) }
        var signedOut = plan
        signedOut.state = .signedOut
        let exhausted = ModelRow(id: "gemini", name: "Gemini plan", company: "Google", state: .blocked(.planUsedUp(resets: nil)))
        data.discovery = .results([signedOut, exhausted])
        for look in RenderSupport.Look.both { try render(data, .model, "repair", look) }
        var hindi = settings
        hindi.localOnly = false
        hindi.active = plan
        hindi.discovery = .results([local, plan, key])
        hindi.eligible.insert(key.id)
        hindi.connected = hindi.eligible
        hindi.alternative = SavedModel(id: key.id, name: key.name, recipient: .company("Google"))
        hindi.notes = ["टेक्स्ट एडिटर", "मेल"]
        hindi.taskRunning = true
        for look in RenderSupport.Look.both {
            try render(hindi, .privacy, "privacy-two-companies-hindi-notes", look, tall: true)
            try render(hindi, .model, "model-backup-next-task", look)
            var checking = hindi
            checking.discovery = .looking
            try render(checking, .model, "model-backup-while-checking", look)
            try render(checking, .privacy, "privacy-while-checking", look)
            var unknown = hindi
            unknown.alternative = SavedModel(id: "old", name: "पुराना मॉडल", recipient: .unknown)
            try render(unknown, .privacy, "privacy-backup-unknown", look)
        }
        data.permissions[.accessibility] = .waiting("सिस्टम सेटिंग्स खोलें और कैनोपी को इस कंप्यूटर के ऐप्स इस्तेमाल करने की अनुमति दें।")
        for look in RenderSupport.Look.both { try render(data, .general, "waiting", look) }
        try render(data, .general, "waiting", .init(dark: true, highContrast: true, reduceTransparency: true))
    }

    private func render(_ data: SettingsContent, _ page: SettingsScreen.Page, _ name: String,
                        _ look: RenderSupport.Look, tall: Bool = false) throws {
        let screen = SettingsScreen(content: .constant(data), page: page, send: { _ in Issue.record("Unexpected action") },
                                    saveKey: { _, _ in Issue.record("Unexpected save"); return nil })
        let image = try RenderSupport.image(of: screen, size: tall ? CGSize(width: Theme.Size.settings.width, height: 1700) : Theme.Size.settings, look: look)
        #expect(RenderSupport.colourCount(image, step: 15) > 10)
        try RenderSupport.save(image, "settings-\(name)-\(look.name)")
    }

    @Test func actionPaceAndPairedObservationRenders() throws {
        var data = settings
        data.speed = .calm
        let first = SettingsContent.PairedAgentRow(id: UUID(), label: "Paired agent ABCD1234", allowed: false)
        let second = SettingsContent.PairedAgentRow(id: UUID(), label: "Paired agent EFGH5678", allowed: false)
        data.pairedAgents = [first, second]
        for look in RenderSupport.Look.both {
            try render(data, .safety, "safety-pace-calm", look)
            try render(data, .advanced, "advanced-observation-off", look)
        }
        var allowed = data
        allowed.pairedAgents = [
            SettingsContent.PairedAgentRow(id: first.id, label: first.label, allowed: true),
            second,
        ]
        for look in RenderSupport.Look.both {
            try render(allowed, .advanced, "advanced-observation-allowed", look)
        }
    }

    @Test func settingsHostMigratesPaceAndEnforcesSingleAgentObservation() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SettingsPaceAndObs-" + UUID().uuidString)
        let directory = folder.appendingPathComponent("Conversations")
        defer { try? FileManager.default.removeItem(at: folder) }
        let domain = "SettingsPaceAndObs." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set("Slow", forKey: "canopy.cursorSpeed")
        let conversations = ConversationStore(fileURL: directory.appendingPathComponent("history.json"))
        defer { conversations.close() }
        let preferences = Preferences(defaults: defaults, modelExists: RetiredModels.exists)
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: conversations, preferences: preferences)
        let authority = LiveExecutionAuthority(mode: .drive)
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: authority)
        session.executor = executor
        let permissions = PermissionWatcher(
            history: PermissionGrantHistory(defaults: defaults, signature: "one"),
            read: { PermissionSnapshot(screenRecording: true, accessibility: true, microphone: false, inputMonitoring: false) },
            request: { _ in },
            windowNames: { true }
        )
        let removal = DataRemovalService(
            store: DataRemovalStore(
                anchorDirectory: folder,
                conversationsDirectory: directory,
                runHistoryDirectory: folder.appendingPathComponent("RunHistory"),
                notesStore: InMemorySecretStore(),
                apiKeysStore: session.keychain
            ),
            notificationCenter: NotificationCenter()
        )
        let host = SettingsHost(
            session: session,
            shortcut: nil,
            connections: ModelConnections(session: session, checks: ScriptedChecks()),
            permissions: permissions,
            choices: AppChoices(defaults: defaults, conversations: conversations),
            login: OpenAtLoginService(controller: FakeLogin()),
            updates: UpdateCheckService(currentVersionString: "0.1", openURL: { _ in false }),
            removal: removal,
            hasActivity: { false }
        )
        #expect(host.content.speed == .calm)
        var edited = host.content
        edited.speed = .quick
        host.apply(edited)
        #expect(defaults.string(forKey: "canopy.cursorSpeed") == "Quick")
        #expect(executor.actionPace == .quick)

        // Register two paired agents; default is off, only one allowed at a time, revoke always works.
        let consent = session.pairedObservationConsent
        consent.registerPeer(.init(auditIdentity: Data([1])), caller: "abcd1234abcdef")
        consent.registerPeer(.init(auditIdentity: Data([2])), caller: "efgh5678abcdef")
        host.refresh()
        #expect(host.content.pairedAgents.count == 2)
        #expect(host.content.pairedAgents.allSatisfy { !$0.allowed })
        let first = host.content.pairedAgents[0]
        let second = host.content.pairedAgents[1]
        // Local-only blocks enabling observation.
        #expect(host.content.pairedObservationBlock != nil)
        host.send(.setObservation(first.id, true))
        #expect(consent.agents.allSatisfy { !$0.allowed })
        // Allow online so observation can be enabled in Settings.
        #expect(session.preferences.update { $0.localOnly = false })
        host.refresh()
        #expect(host.content.pairedObservationBlock == nil)
        host.send(.setObservation(first.id, true))
        #expect(host.content.pairedAgents.first { $0.id == first.id }?.allowed == true)
        #expect(host.content.pairedAgents.first { $0.id == second.id }?.allowed == false)
        // Second agent cannot be enabled while first is allowed.
        host.send(.setObservation(second.id, true))
        #expect(host.content.pairedAgents.first { $0.id == second.id }?.allowed == false)
        #expect(host.content.notice?.contains("Revoke") == true)
        // Revoke stops sharing immediately and frees the slot for the second agent.
        host.send(.revokeObservation(first.id))
        #expect(host.content.pairedAgents.allSatisfy { !$0.allowed })
        host.send(.setObservation(second.id, true))
        #expect(host.content.pairedAgents.first { $0.id == second.id }?.allowed == true)
    }
}
