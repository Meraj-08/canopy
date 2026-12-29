import AppKit
import CanopyBrainClient
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct CanopyHUDTests {
    @Test func hideIsReachableFromCompactPanelAndPreservesTranscriptReview() {
        let editor = HUDEditor()
        #expect(!editor.showsHideButton(expanded: false))
        editor.hoveringPanel = true
        #expect(editor.showsHideButton(expanded: false))
        #expect(!editor.showsHideButton(expanded: true))
        editor.hovering = true
        #expect(editor.showsHideButton(expanded: true))
        let draft = GoalDraft()
        draft.pendingTranscript = "Awaiting review"
        editor.voiceOpen = true
        editor.showsRunDetails = true
        editor.panelDidHide()
        #expect(!editor.showsHideButton(expanded: false))
        #expect(!editor.voiceOpen)
        #expect(!editor.showsRunDetails)
        #expect(draft.pendingTranscript == "Awaiting review")

        draft.reviewingVoice = true
        draft.resetVoiceReview()
        #expect(draft.pendingTranscript == nil && !draft.reviewingVoice && !editor.voiceOpen)
    }

    @Test func commandTimelineKeepsPendingAndUncertainDistinctFromVerification() {
        #expect(LiveCommandStatus.presentation(for: .pending).title == "Pending")
        #expect(LiveCommandStatus.presentation(for: .refused).title == "Refused")
        #expect(LiveCommandStatus.presentation(for: .verified).title == "Verified")
        #expect(LiveCommandStatus.presentation(for: .uncertain).title == "Uncertain")
    }

    @Test func durableBlockedAndUncertainOutcomesGiveDistinctFallbacks() {
        #expect(LiveCommandStatus.outcomePresentation(for: .blocked)?.title == "Blocked")
        #expect(LiveCommandStatus.outcomePresentation(for: .uncertain)?.title == "Uncertain outcome")
        #expect(LiveCommandStatus.outcomePresentation(for: .running) == nil)
    }

    @Test func settingsNeedsAnExplicitRequestAndCannotRestore() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appending(path: "Sources/Canopy/CanopyApp.swift"), encoding: .utf8)
        #expect(!app.contains("Settings {") && !app.contains("WindowGroup"))
        #expect(app.contains("CommandGroup(replacing: .appSettings)"))
        #expect(app.contains(#".keyboardShortcut(",", modifiers: .command)"#))

        let application = NSApplication.shared
        let existing = Set(application.windows.map(ObjectIdentifier.init))
        let delegate = CanopyAppDelegate()
        _ = delegate.assistant
        #expect(!application.windows.contains { !existing.contains(ObjectIdentifier($0)) && $0.title == "Canopy Settings" })
        let settings = delegate.settingsWindowForPresentation()
        defer { settings.close() }
        #expect(delegate.settingsWindowForPresentation() === settings)
        #expect(!settings.isVisible && !settings.isRestorable)
        #expect(settings.collectionBehavior.contains(.moveToActiveSpace))
        #expect(settings.contentView?.frame.size == Theme.Size.settings)
    }

    @Test func cloudIsTranslucentBehindOpaqueExpressions() throws {
        for activity in HUDActivity.allCases {
            let renderer = ImageRenderer(content: CanopyHUDCloud(activity: activity).frame(width: 72, height: 57))
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            let crown = try #require(bitmap.colorAt(x: 72, y: 33))
            #expect(abs(crown.alphaComponent - 0.9) < 0.01)
            // At 2× both Thinking eyes look right of center toward the bubbles.
            // Sample each dark capsule independently, clear of brows and accessories.
            let centers: [(Int, Int)]
            switch activity {
            case .thinking: centers = [(79, 58), (100, 56)]
            case .listening: centers = [(65, 66), (85, 65)]
            case .microphone: centers = [(65, 63), (85, 64)]
            default: centers = []
            }
            if !centers.isEmpty {
                for (x, y) in centers {
                    let pixel = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    #expect(pixel.alphaComponent > 0.99, "Missing opaque eye at \(x), \(y) in \(activity)")
                    #expect(max(pixel.redComponent, pixel.greenComponent, pixel.blueComponent) < 0.4)
                }
                continue
            }
            let hasOpaqueEye = (50...110).contains { x in
                (45...75).contains { y in
                    guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return c.alphaComponent > 0.99 && max(c.redComponent, c.greenComponent, c.blueComponent) < 0.4
                }
            }
            #expect(hasOpaqueEye, "Missing opaque eye in \(activity)")
        }
    }

    @Test func onlyCommandSurfaceLetsTheBackdropThrough() throws {
        for scheme in [ColorScheme.light, .dark] {
            for reduced in [false, true] {
                let surface = LiveCommandPanel<EmptyView, EmptyView>.surface(
                    for: scheme, reduceTransparency: reduced
                )
                let renderer = ImageRenderer(content: Color.blue.frame(width: 8, height: 8)
                    .frame(width: 32, height: 32)
                    .background(surface)
                    .environment(\.colorScheme, scheme))
                let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
                let fill = try #require(bitmap.colorAt(x: 5, y: 5))
                let control = try #require(bitmap.colorAt(x: 16, y: 16))
                #expect(abs(fill.alphaComponent - (reduced ? 1.0 : 0.70)) < 0.01)
                #expect(control.alphaComponent == 1)
            }
        }
    }

    @Test func fitsCompactExpandedAndLongStatusOffscreen() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let idle = try render(session, expanded: false, name: "compact")
        #expect(idle.width == 144)
        #expect(idle.height == 114)

        let composer = try render(session, expanded: true, name: "expanded")
        #expect(composer.width == 840, "expanded \(composer.width)x\(composer.height)")
        #expect(composer.height > idle.height)
        #expect(composer.height <= 1200)
        let light = try render(session, expanded: true, name: "expanded-light", scheme: .light)
        #expect(light.width == composer.width)

        session.isRunning = true
        let working = try render(session, expanded: false, name: "working")
        // A 29pt Stop bar starts 50pt down, under the cloud. Details stay below it.
        #expect(working.height == 158)
        session.statusLine = "Inspecting the current document."
        let running = try render(session, expanded: false, name: "running")
        #expect(running.height == working.height)
        #expect(running.width < composer.width)

        session.isRunning = false
        session.statusLine = String(repeating: "यह लिखित जवाब है। This is a written reply. ", count: 30)
        let reply = try render(session, expanded: false, name: "reply")
        #expect(reply.height > idle.height)
        #expect(reply.width < composer.width)
        let expandedReply = try render(session, expanded: true, name: "expanded-reply")
        #expect(expandedReply.height > composer.height)
        #expect(expandedReply.height <= 1200)

        let constrained = try render(session, expanded: true, name: "expanded-constrained",
                                     maximumSize: CGSize(width: 320, height: 240))
        #expect(constrained.width == 640, "constrained \(constrained.width)x\(constrained.height)")
        #expect(constrained.height <= 480, "constrained \(constrained.width)x\(constrained.height)")
    }

    @Test func voiceSetupDraftAndApprovalFitTheProductionPip() throws {
        let mac = TestMac()
        defer { mac.erase() }
        let voice = VoiceChoice(defaults: mac.defaults, environment: [:], helper: nil, listMicrophones: { [] })
        let session = mac.launch(voiceChoice: voice).session
        session.draft.load("Move this block down.")
        let setup = try render(session, expanded: true, name: "voice-setup-with-draft", hosted: true)
        #expect(setup.width <= 892 && setup.height <= 1200)
        #expect(!session.micEnabled && session.confirmedVoice == nil)
        #expect(session.draft.text == "Move this block down.")

        // Request-only fixture. Rendering never starts or confirms capture.
        session.micEnabled = true
        session.correctionPhase = .parked
        let warmup = try render(session, expanded: true, name: "voice-warmup-with-stop", hosted: true)
        #expect(warmup.width <= 892 && warmup.height <= 1200)
        #expect(session.hudPresentation().microphone == .requested)
        #expect(session.pipHideStopsWork)
        #expect(session.confirmedVoice == nil)

        session.correctionPhase = .idle
        session.isRunning = true
        session.taskView.state = .asking
        session.pendingApproval = "Review this step"
        let compact = try render(session, expanded: false, name: "voice-approval-compact")
        #expect(compact.width < setup.width)
        let expanded = try render(session, expanded: true, name: "voice-approval-expanded",
                                  maximumSize: CGSize(width: 320, height: 240), hosted: true)
        #expect(expanded.width <= 640 && expanded.height <= 480)
        #expect(session.hudPresentation().accessibilityValue == "Waiting for review · Mic requested")

        session.micEnabled = false
        let unconfigured = try render(session, expanded: true, name: "voice-approval-unconfigured",
                                      maximumSize: CGSize(width: 320, height: 240), hosted: true)
        #expect(unconfigured.width <= 640 && unconfigured.height <= 480)
        #expect(session.hudPresentation().accessibilityValue == "Waiting for review")

        session.micEnabled = true
        session.requestedVoice = VoiceRoute(selection: UUID(), language: "en")
        session.isLiveStreaming = true
        let listening = try render(session, expanded: true, name: "voice-approval-listening",
                                   maximumSize: CGSize(width: 320, height: 240), hosted: true)
        #expect(listening.width <= 640 && listening.height <= 480)
        #expect(session.hudPresentation().accessibilityValue == "Waiting for review · Mic on")
        #expect(session.pendingApproval != nil && session.draft.text == "Move this block down.")
    }

    @Test func compactCloudShowsAShortWrittenReply() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        let session = mac.launch().session
        session.setHUDVisible(true)
        let goal = "How can I make a checklist in Notes?"
        let reply = "Put each action on a separate line, then choose the checklist button in Notes."
        try #require(session.beginTurn(goal: goal, target: nil, mode: .dryRun))
        await session.handleServerEvent(.assistantText(reply))
        #expect(session.compactConversationBubble(dismissed: nil)?.text == reply)
        let image = try render(session, expanded: false, name: "compact-written-reply")
        #expect(image.width <= 656 && image.height <= 408)
    }

    private func render(_ session: LiveSessionController, expanded: Bool, name: String,
                        scheme: ColorScheme = .dark,
                        maximumSize: CGSize = CGSize(width: 446, height: 600),
                        hosted: Bool = false) throws -> CGImage {
        let content = CanopyHUD(liveSession: session, expanded: .constant(expanded),
                                openWorkspace: {}, openSettings: {}, editor: HUDEditor(), hideAssistant: {},
                                maximumExpandedSize: maximumSize)
        let view = content
            .environment(\.colorScheme, scheme)
            .transaction { $0.disablesAnimations = true }
        let image: CGImage
        if hosted {
            image = try #require(RenderSupport.image(of: view, look: .init(dark: scheme == .dark)).cgImage)
        } else {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            image = try #require(renderer.cgImage)
        }
        if let directory = ProcessInfo.processInfo.environment["CANOPY_HUD_RENDER_DIR"] {
            let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: directory).appending(path: name + ".png"))
        }
        return image
    }
}
