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

    @Test func plainLanguageOutsideAdvanced() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Canopy/Settings")
        let words = #"(?i)\b(brain|planner|provider|route|digest|chain|fallback|token|drive|background mode|dry run|preflight|AX|MCP|receipt|consent|permit|CLI)\b"#
        for file in ["SettingsScreen.swift", "SettingsPages.swift", "SettingsModels.swift"] {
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

    @Test func planCannotMoveToPaidKey() {
        var data = settings
        data.discovery = .results([local, plan, key])
        data.active = plan
        data.eligible.insert(key.id)
        data.connected = data.eligible
        data.localOnly = false
        #expect(data.alternatives == [local])
        data.active = local
        #expect(data.alternatives.isEmpty)
        #expect(data.recipients.isEmpty)
        data.localOnly = true
        #expect(data.alternatives.isEmpty)
    }

    @Test func everyCompanyThatMayReceiveTasksIsListed() {
        var data = settings
        data.discovery = .results([local, plan, key])
        data.eligible.insert(key.id)
        data.connected = data.eligible
        data.localOnly = false
        data.active = plan
        data.alternative = key.id
        #expect(data.recipients == [plan.company, key.company].compactMap { $0 }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } })
        // Old saved settings: an on-device main model with an online backup still names the backup's company.
        data.active = local
        #expect(data.recipients == [key.company].compactMap { $0 })
        data.alternative = nil
        #expect(data.recipients.isEmpty)
        data.localOnly = true
        data.active = plan
        #expect(data.recipients.isEmpty)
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

    @Test func nextTaskNoteOnlyForChoicesNotAlreadyInForce() {
        var data = settings
        data.taskRunning = true
        for page in SettingsScreen.Page.allCases {
            #expect(data.showsNextTaskNote(on: page) == [.model, .privacy, .safety].contains(page))
        }
        #expect(!data.showsNextTaskNote(on: .history) && !data.showsNextTaskNote(on: .general))
        data.taskRunning = false
        #expect(!data.showsNextTaskNote(on: .model))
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
        #expect(message("Anthropic").contains("By default, Pip leaves out file and note names, page text and screenshots."))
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
                                    saveKey: { _, _ in Issue.record("Unexpected save") })
        let jump = ScrollViewReader { proxy in
            screen.onAppear { SettingsScreen.showAPIKeys(proxy) }
        }
        let before = try RenderSupport.image(of: screen, size: Theme.Size.settings)
        let after = try RenderSupport.image(of: jump, size: Theme.Size.settings, settle: 0.15)
        #expect(before.tiffRepresentation != after.tiffRepresentation)
        try RenderSupport.save(after, "settings-api-keys-jump")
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
                                        saveKey: { _, _ in Issue.record("Unexpected save") })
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
        try render(data, .model, "looking", .light)
        data.discovery = .failed
        try render(data, .model, "failed", .dark)
        var signedOut = plan
        signedOut.state = .signedOut
        let exhausted = ModelRow(id: "gemini", name: "Gemini plan", company: "Google", state: .blocked(.planUsedUp(resets: nil)))
        data.discovery = .results([signedOut, exhausted])
        try render(data, .model, "repair", .light)
        var hindi = settings
        hindi.localOnly = false
        hindi.active = plan
        hindi.discovery = .results([local, plan, key])
        hindi.eligible.insert(key.id)
        hindi.connected = hindi.eligible
        hindi.alternative = key.id
        hindi.notes = ["टेक्स्ट एडिटर", "मेल"]
        hindi.taskRunning = true
        for look in RenderSupport.Look.both {
            try render(hindi, .privacy, "privacy-two-companies-hindi-notes", look, tall: true)
            try render(hindi, .model, "model-backup-next-task", look)
        }
        data.permissions[.accessibility] = .waiting("सिस्टम सेटिंग्स खोलें और कैनोपी को इस कंप्यूटर के ऐप्स इस्तेमाल करने की अनुमति दें।")
        try render(data, .general, "waiting", .init(dark: true, highContrast: true, reduceTransparency: true))
    }

    private func render(_ data: SettingsContent, _ page: SettingsScreen.Page, _ name: String,
                        _ look: RenderSupport.Look, tall: Bool = false) throws {
        let screen = SettingsScreen(content: .constant(data), page: page, send: { _ in Issue.record("Unexpected action") },
                                    saveKey: { _, _ in Issue.record("Unexpected save") })
        let image = try RenderSupport.image(of: screen, size: tall ? CGSize(width: Theme.Size.settings.width, height: 1700) : Theme.Size.settings, look: look)
        #expect(RenderSupport.colourCount(image, step: 15) > 10)
        try RenderSupport.save(image, "settings-\(name)-\(look.name)")
    }
}
