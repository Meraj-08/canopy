import AppKit
import CanopyBrainClient
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct SetupWindowTests {
    private func makeModel(_ defaults: UserDefaults, secrets: InMemorySecretStore = InMemorySecretStore()) -> FirstRunSetupModel {
        let model = FirstRunSetupModel(defaults: defaults, secretStore: secrets, checkStoredKeys: false,
            dependencies: FirstRunDependencies(permissionProvider: {
                PermissionSnapshot(screenRecording: false, accessibility: false, microphone: false,
                                   inputMonitoring: false, camera: false)
            }))
        model.beginSetup()
        return model
    }

    @Test func startupAndManualReopen() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // The legacy setup fixture must start before any v2 migration.
        let launchDomain = UUID().uuidString
        let launchDefaults = try #require(UserDefaults(suiteName: launchDomain))
        defer { launchDefaults.removePersistentDomain(forName: launchDomain) }
        let delegate = CanopyAppDelegate(defaults: launchDefaults, hasPriorData: false)
        let model = makeModel(defaults)
        let first = try #require(delegate.startupWindow(defaults: defaults, hasPriorData: false) { model })
        #expect(!first.isVisible && !first.isRestorable)
        #expect(first === delegate.setupWindowForPresentation { model })
        model.advance()
        first.close()
        let resumed = makeModel(defaults)
        #expect(resumed.page == .share)
        var reopened: NSWindow?
        let hud = CanopyHUD(liveSession: delegate.liveSession, expanded: .constant(false),
                            openWorkspace: {}, openSettings: {}, editor: HUDEditor(), hideAssistant: {},
                            openSetup: { reopened = delegate.setupWindowForPresentation { resumed } })
        hud.openSetup()
        let second = try #require(reopened)
        #expect(!second.isVisible)
        #expect(second !== first)
        second.close()
        defaults.removePersistentDomain(forName: suite)
        defaults.set("fake:demo", forKey: "canopy.providerChain")
        #expect(delegate.startupWindow(defaults: defaults, hasPriorData: false) { model } == nil)
        let manual = delegate.setupWindowForPresentation { makeModel(defaults) }
        #expect(!manual.isVisible)
        manual.close()
        #expect(delegate.startupWindow(defaults: defaults, hasPriorData: false) { model } == nil)
    }

    @Test func applyingRoutesUpdatesIdleHUDOnly() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("fake:demo", forKey: "canopy.preferredPlannerModel")
        defaults.set("openai:previous", forKey: "canopy.plannerFallback")
        defaults.set("openai:previous", forKey: "canopy.providerManagedPlannerModel")
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let model = makeModel(defaults)
        model.applyPreset(.localOllama)
        model.maxSpendUSD = 3
        for _ in 0..<4 { model.advance() }
        let plan = try BrainProcessManager.makeLaunchPlan(
            repoRoot: FileManager.default.temporaryDirectory,
            providerChain: model.legacyProviderChainString, maxSpendUSD: 3, localOnly: true)
        #expect(!session.needsManagedLaunch(running: true, active: plan, requested: plan))
        session.isRunning = true
        #expect(!session.applySetup(model))
        #expect(session.plannerModelTitle == "No planner configured")
        session.isRunning = false
        #expect(session.applySetup(model))
        #expect(session.plannerModelTitle != "No planner configured")
        #expect(session.preferredPlannerModel == nil)
        #expect(session.plannerModelTitle == model.legacyProviderChainString)
        #expect(session.needsManagedLaunch(running: true, active: plan, requested: plan))
        #expect(session.plannerFallback == nil)
        #expect(defaults.object(forKey: "canopy.providerManagedPlannerModel") == nil)
        #expect(defaults.object(forKey: "canopy.plannerFallback") == nil)
        #expect(session.maxUSD == 3)
        #expect(session.connectionState == .disconnected)
    }

    @Test func renderSetupOffscreen() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let model = makeModel(defaults)
        func render(_ name: String, height: CGFloat = 690) throws {
            let routes = model.roleRoutes
            let before = model.practiceState
            for scheme in [ColorScheme.light, .dark] {
                let view = OnboardingView(model: model, session: session, voiceLocales: ["en-IN", "hi-IN"], close: {})
                    .environment(\.colorScheme, scheme)
                    .transaction { $0.disablesAnimations = true }
                    .frame(width: 540, height: height)
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: height),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                defer { window.close() }
                host.layoutSubtreeIfNeeded()
                #expect(host.bounds.size == CGSize(width: 540, height: height))
                if let dir = ProcessInfo.processInfo.environment["CANOPY_HUD_RENDER_DIR"] {
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: dir).appending(path: "\(name)-\(scheme).png"))
                }
            }
            #expect(before == model.practiceState)
            #expect(routes == model.roleRoutes)
        }
        try render("agent-short", height: 460)
        SetupModelChoice.choose(RouteCatalog.ollamaQwenVL(for: .planning), in: model)
        try render("agent-local")
        SetupModelChoice.choose(RouteCatalog.openRouterGPT41Mini(for: .planning), in: model)
        try render("agent-cloud")
        model.selectRoute(customPlanningRoute(), for: .planning)
        try render("agent-custom")
        try render("agent-custom-short", height: 460)
        model.applyPreset(.safeOfflineBaseline)
        for page in SetupPage.allCases {
            #expect(page == model.page)
            try render(page.rawValue)
            model.advance()
        }
        for name in ["guiding", "preview", "working", "stopped", "verified", "undone"] {
            PracticeStep(model.practiceState).perform(model)
            try render("practice-\(name)")
            if name == "preview" { try render("practice-short", height: 460) }
        }
        #expect(model.practiceState.allMilestonesCompleted)
        PracticeStep.complete.perform(model)
        PracticeStep.guide.perform(model)
        PracticeStep.consent.perform(model)
        model.triggerStopInterruptDuringPractice()
        try render("practice-interrupted")
    }

    private func customPlanningRoute() -> RoleRouteConfiguration {
        let local = RouteCatalog.ollamaQwenVL(for: .planning)
        return RoleRouteConfiguration(
            role: .planning, displayName: String(repeating: "Research workstation ", count: 5),
            providerSpec: "custom:research", endpoint: "http://localhost:1234", modelID: "research",
            ownership: local.ownership, expectedData: local.expectedData, costBasis: local.costBasis,
            isRemoteDestination: false, supportsText: true, supportsVision: true, readiness: local.readiness)
    }

    @Test func modelChoicesKeepCustomRoutesAndConsent() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = makeModel(defaults)
        #expect(SetupModelChoice.selected(for: customPlanningRoute()) == nil)
        #expect(SetupModelChoice.selected(for: RouteCatalog.unconfigured(for: .planning)) == .offline)
        let options = SetupModelChoice.allCases.flatMap { $0.options }
        #expect(Set(options.map(\.providerSpec)) == Set(RouteCatalog.options(for: .planning).map(\.providerSpec)))
        for choice in SetupModelChoice.allCases {
            for option in choice.options {
                #expect(SetupModelChoice.selected(for: option) == choice)
                #expect(option.isRemoteDestination == (choice == .cloud))
            }
        }
        let cloud = RouteCatalog.geminiFlash(for: .planning)
        SetupModelChoice.choose(cloud, in: model)
        #expect(model.noRemoteSharing)
        #expect(model.legacyProviderChainString == "")
        model.selectRoute(RouteCatalog.ollamaQwenVL(for: .verification), for: .verification)
        let routes = model.roleRoutes
        SetupModelChoice.choose(cloud, in: model)
        #expect(model.roleRoutes == routes)
        #expect(model.noRemoteSharing)
    }

    @Test func modelBrowserAndKeyDestination() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = InMemorySecretStore()
        let model = makeModel(defaults, secrets: secrets)
        var browser = SetupModelBrowser()
        func press(_ choice: SetupModelChoice) throws {
            let row = SetupChoiceButton(choice: choice, model: model,
                browser: Binding(get: { browser }, set: { browser = $0 }))
            let host = NSHostingView(rootView: row)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 476, height: 60),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            #expect(!window.isVisible)
            host.layoutSubtreeIfNeeded()
            _ = host.fittingSize
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            row.activate()
        }
        let original = model.roleRoutes
        try press(.local)
        #expect(browser.browsing == .local && model.roleRoutes == original)
        browser.select("ollama:llama3.2", from: .local, model: model)
        #expect(model.legacyProviderChainString == "ollama:llama3.2")
        try press(.cloud)
        #expect(model.roleRoutes[.planning]?.keyEnvVar == nil)
        let cloud = RouteCatalog.openRouterGPT41Mini(for: .planning)
        browser.select(cloud.providerSpec, from: .cloud, model: model)
        let account = try #require(model.roleRoutes[.planning]?.keyEnvVar)
        #expect(account == "OPENROUTER_API_KEY")
        #expect(SetupAgentKeyEditor.title(for: account) == "OpenRouter API key")
        #expect(SetupAgentKeyEditor.title(for: "CUSTOM_SECRET") == "CUSTOM_SECRET")
        #expect(secrets.configuredAccounts(BrainProcessManager.knownKeyEnvVars).isEmpty)
        let saved = SetupAgentKeyEditor.save("fixture", account: account, model: model)
        #expect(saved && model.apiKeyInput.isEmpty)
        #expect(try secrets.getSecret(for: account) == "fixture")
        #expect(try secrets.getSecret(for: "OPENAI_API_KEY") == nil)
        #expect(model.noRemoteSharing)
        try press(.offline)
        #expect(model.roleRoutes[.planning]?.providerSpec == "")
    }

    @Test func shortWindowInteraction() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = makeModel(defaults)
        SetupModelChoice.choose(RouteCatalog.ollamaQwenVL(for: .planning), in: model)
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let view = OnboardingView(model: model, session: session, close: {}).frame(width: 540, height: 460)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 460),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func scrollView(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let found = scrollView(child) { return found }
            }
            return nil
        }
        let scroll = try #require(scrollView(host))
        let document = try #require(scroll.documentView)
        let bottom = document.bounds.height - scroll.contentView.bounds.height
        #expect(bottom > 0)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(scroll.documentVisibleRect.minY > 0)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(scroll.documentVisibleRect.minY == 0)
        #expect(!window.isVisible)
    }
}
