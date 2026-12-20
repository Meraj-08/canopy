import AppKit
import CanopyBrainClient
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct SetupWindowTests {
    private func makeModel(_ defaults: UserDefaults) -> FirstRunSetupModel {
        let model = FirstRunSetupModel(defaults: defaults, secretStore: InMemorySecretStore(),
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
        let delegate = CanopyAppDelegate()
        let model = makeModel(defaults)
        let first = try #require(delegate.startupWindow(defaults: defaults, hasPriorData: false) { model })
        #expect(!first.isVisible && !first.isRestorable)
        #expect(first === delegate.setupWindowForPresentation { model })
        model.advance()
        first.close()
        let resumed = makeModel(defaults)
        #expect(resumed.page == .share)
        let second = delegate.setupWindowForPresentation { resumed }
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
        session.isRunning = true
        #expect(!session.applySetup(model))
        #expect(session.usesDemoPlanner)
        session.isRunning = false
        #expect(session.applySetup(model))
        #expect(!session.usesDemoPlanner)
        #expect(session.preferredPlannerModel == nil)
        #expect(session.plannerModelTitle == model.legacyProviderChainString)
        #expect(session.requiresFreshSetupPlan)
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
        for page in SetupPage.allCases {
            #expect(page == model.page)
            for scheme in [ColorScheme.light, .dark] {
                let view = OnboardingView(model: model, session: session, close: {})
                    .environment(\.colorScheme, scheme)
                    .environment(\.accessibilityReduceMotion, true)
                    .frame(width: 540, height: 690)
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 690),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                defer { window.close() }
                host.layoutSubtreeIfNeeded()
                #expect(host.bounds.size == CGSize(width: 540, height: 690))
                if let dir = ProcessInfo.processInfo.environment["CANOPY_HUD_RENDER_DIR"] {
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: dir).appending(path: "\(page.rawValue)-\(scheme).png"))
                }
            }
            model.advance()
        }
    }
}
