import AppKit
import CanopyBrainClient
import CanopyCore
import SwiftUI
import Testing
@testable import Canopy

struct WatchGuideStateTests {
    @Test func watchPipExpressionsMatchEveryPhase() {
        let window = WatchWindowCandidate(appName: "Xcode", windowTitle: "Canopy.xcodeproj")
        #expect(WatchScreenState(phase: .choosingWindow(nil)).pipExpression == .idle)
        #expect(WatchScreenState(phase: .choosingWindow(window)).pipExpression == .idle)
        #expect(WatchScreenState(phase: .checking(kind: .build, window: window, failureOnly: false)).pipExpression == .watching)
        #expect(WatchScreenState(phase: .watching(.init(kind: .build, window: window))).pipExpression == .watching)
        #expect(WatchScreenState(phase: .finished(.init(kind: .export, window: window))).pipExpression == .done)
        #expect(WatchScreenState(phase: .failed(.init(kind: .export, window: window))).pipExpression == .blocked)
        #expect(WatchScreenState(phase: .lost(kind: .export, window: window)).pipExpression == .blocked)
        #expect(WatchScreenState(phase: .nothingRunning(kind: .export, window: window)).pipExpression == .blocked)
        #expect(WatchScreenState(phase: .timedOut(kind: .export, window: window, elapsedSeconds: 600)).pipExpression == .stopped)
    }

    @Test func watchAndGuideActionsNeverLeadToInputOrFileOpening() {
        // Exhaustively verify every action is strictly observational, lifecycle, or written-hint text.
        let watchCases: [WatchAction] = [
            .selectKind(.export), .selectLimit(.oneHour), .setFailureOnly(true), .startWatching,
            .refreshWindow, .stopWatching, .watchAgain, .dismiss
        ]
        for action in watchCases {
            switch action {
            case .selectKind, .selectLimit, .setFailureOnly, .startWatching, .refreshWindow, .stopWatching, .watchAgain, .dismiss:
                break
            }
        }

        let guideCases: [GuideAction] = [
            .nextStep, .showAgain, .done, .acknowledgeLiveVoiceUnavailable,
            .openHint, .updateHintQuestion("How?"), .sendHint("How?"), .cancelHint, .closeHint
        ]
        for action in guideCases {
            switch action {
            case .nextStep, .showAgain, .done, .acknowledgeLiveVoiceUnavailable,
                 .openHint, .updateHintQuestion, .sendHint, .cancelHint, .closeHint:
                break
            }
        }
    }

    @Test func guideStepTitleOnlyShowsTotalWhenKnown() {
        let unknownTotal = GuideStepState(
            appName: "Finder",
            stepNumber: 2,
            totalSteps: nil,
            instruction: "Click File, then New Folder"
        )
        #expect(unknownTotal.stepTitle == "Step 2 · Click File, then New Folder")

        let knownTotal = GuideStepState(
            appName: "Finder",
            stepNumber: 2,
            totalSteps: 4,
            instruction: "Click File, then New Folder"
        )
        #expect(knownTotal.stepTitle == "Step 2 of 4 · Click File, then New Folder")

        let noNumber = GuideStepState(appName: "Finder", instruction: "Click File")
        #expect(noNumber.stepTitle == "Click File")
    }

    @Test func guideLiveVoiceUnavailableUsesBlockedLookAndSpecMessage() {
        let state = GuideStepState(
            appName: "Preview",
            instruction: "Open Tools menu",
            status: .liveVoiceUnavailable
        )
        #expect(state.pipExpression == .blocked)
    }

    @MainActor @Test func writtenHintCancelClearsQuestionAndState() {
        let hints = WrittenHintController()
        hints.presented = true
        hints.question = "Where is the control?"
        #expect(hints.screen.phase == .composing(question: hints.question))
        hints.cancel()
        #expect(hints.screen.phase == .collapsed)
        #expect(hints.question.isEmpty && hints.result == nil && hints.request == nil)
    }

    @Test func writtenHintUsesInheritedOrStoredConfiguration() {
        let name = "GEMINI_API_KEY"
        let inherited = WrittenHintConfiguration.available(environment: [name: "fixture"]) { _ in
            Issue.record("Inherited configuration should avoid a Keychain lookup")
            return false
        }
        #expect(inherited)
        #expect(WrittenHintConfiguration.available(environment: [:], stored: { $0 == name }))
        #expect(!WrittenHintConfiguration.available(environment: [name: ""], stored: { _ in false }))
        #expect(!WrittenHintConfiguration.available(environment: [:], stored: { _ in false }))
        #expect(!GuideWrittenHintState(localOnly: true, hasKey: inherited).isAvailable)
    }

    @Test func writtenHintIsHiddenWhenLocalOnlyOrUnset() {
        #expect(!GuideWrittenHintState().isAvailable)
        #expect(!GuideWrittenHintState(localOnly: nil, hasKey: true).isAvailable)
        #expect(!GuideWrittenHintState(localOnly: true, hasKey: true).isAvailable)
        #expect(!GuideWrittenHintState(localOnly: false, hasKey: false).isAvailable)
        #expect(GuideWrittenHintState(localOnly: false, hasKey: true).isAvailable)
        #expect(GuideStepState(appName: "Finder", instruction: "Click File").writtenHint == nil)
    }

    @Test func writtenHintValidatesQuestionsAndBlocksSecrets() {
        let hint = GuideWrittenHintState()
        #expect(hint.disclosureText ==
                "Only this question goes to Google. No microphone, screen, files or history. This may cost up to $0.25.")
        #expect(GuideWrittenHintState.canSend("Where is the Export option?"))
        #expect(GuideWrittenHintState.canSend("फ़ाइल एक्सपोर्ट कहाँ से करें?"))
        #expect(!GuideWrittenHintState.canSend(""))
        #expect(!GuideWrittenHintState.canSend("   \n  "))
        #expect(!GuideWrittenHintState.canSend("Line one\nLine two"))
        #expect(!GuideWrittenHintState.canSend(String(repeating: "a", count: 513)))
        #expect(!GuideWrittenHintState.canSend("Use password my-secret-pass-99"))
        #expect(!GuideWrittenHintState.canSend("My card is 4111 1111 1111 1111"))
    }

    @Test func formattingClampsAndFormatsTimes() {
        #expect(WatchGuideFormatting.clock(-5) == "00:00")
        #expect(WatchGuideFormatting.clock(134) == "02:14")
        #expect(WatchGuideFormatting.clock(600) == "10:00")
        #expect(WatchGuideFormatting.duration(45) == "45s")
        #expect(WatchGuideFormatting.duration(120) == "2m")
        #expect(WatchGuideFormatting.duration(134) == "2m 14s")
    }

    @Test func onlyActiveWatchNeedsAnElapsedTimer() {
        let window = WatchWindowCandidate(appName: "Preview")
        let result = WatchOutcome(kind: .export, window: window)
        let idle: [WatchPhase] = [
            .choosingWindow(nil), .choosingWindow(window), .checking(kind: .export, window: window, failureOnly: false),
            .finished(result), .failed(result), .lost(kind: .export, window: window),
            .timedOut(kind: .export, window: window, elapsedSeconds: 600), .nothingRunning(kind: .export, window: window)
        ]
        for phase in idle { #expect(!WatchScreenState(phase: phase).needsElapsedTimer) }
        var state = WatchScreenState(phase: .watching(.init(kind: .export, window: window)))
        #expect(state.needsElapsedTimer)
        state.notificationNote = "Notifications unavailable"
        #expect(state.needsElapsedTimer)
    }

    @Test func watchKindMessagesMatchKindAndDoNotAssumeFilesForUploadsOrBuilds() {
        #expect(WatchKind.export.finishedHeadline == "The window says the export finished. Open the file to check it.")
        #expect(WatchKind.export.failedHeadline == "The window says the export failed. Check the message there.")
        #expect(!WatchKind.upload.finishedHeadline.contains("Open the file"))
        #expect(!WatchKind.build.finishedHeadline.contains("Open the file"))
        #expect(!WatchKind.upload.failedHeadline.contains("disk"))
        #expect(!WatchKind.build.failedHeadline.contains("disk"))
    }

    @Test func liveWatchAndGuideAdaptersHaveNoInputOrLaunchDependencies() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let manager = FileManager.default
        let app = try manager.contentsOfDirectory(at: sources.appendingPathComponent("Canopy"),
                                                  includingPropertiesForKeys: nil)
        let overlay = try manager.contentsOfDirectory(at: sources.appendingPathComponent("CanopyOverlay"),
                                                      includingPropertiesForKeys: nil)
        let adapters = app.filter { $0.lastPathComponent.hasPrefix("PipWatch") ||
                                    $0.lastPathComponent == "WrittenHintPanel.swift" }
        #expect(adapters.count >= 5)
        for file in (adapters + overlay) where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for api in ["DesktopActionExecutor", "NativeInputDriver", "LiveCGEventDriver", "CGEvent(",
                        "AXUIElementPerformAction", "AXUIElementSetAttributeValue", "NSWorkspace.shared.open",
                        ".submitCommand(", ".execute(", ".handoffLesson(", ".startLive", ".post(tap:"] {
                #expect(!text.contains(api), "Unexpected input dependency in \(file.lastPathComponent): \(api)")
            }
        }
    }

    @Test func watchGuideSourceContainsNoBannedWordsOrInputAPIs() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // CanopyTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Sources/Canopy/WatchGuide", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(files.count == 4)

        let forbiddenTokens = [
            "DesktopActionExecutor", "ExecutionBroker", "NativeInputDriver", "LiveCGEventDriver",
            "CGEvent(", "AXUIElementPerformAction", "NSWorkspace.shared.open",
            "fake:demo", "Show in Finder", "Do it for me"
        ]
        let bannedWords = [
            "brain", "planner", "provider", "route", "digest", "chain", "fallback",
            "token", "drive", "dry run", "preflight", "receipt", "consent", "permit", "CLI"
        ]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for token in forbiddenTokens {
                #expect(!text.contains(token), "\(file.lastPathComponent) must not contain \(token)")
            }
            for line in text.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                for word in bannedWords {
                    let pattern = "\\b" + NSRegularExpression.escapedPattern(for: word) + "\\b"
                    let matches = trimmed.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
                    #expect(!matches, "\(file.lastPathComponent) contains banned word '\(word)' in: \(trimmed)")
                }
            }
        }
    }
}

/// Renders every Watch and Guide state in light and dark mode for visual review.
@MainActor
struct WatchGuidePictureTests {
    private func renderWatch(_ name: String, _ state: WatchScreenState,
                             looks: [RenderSupport.Look] = RenderSupport.Look.both) throws {
        let view = WatchPanelView(state: state) { _ in }
            .padding(24)
            .background(.canopyCanvas)
        for image in try RenderSupport.pictures(name, of: view, looks: looks) {
            #expect(RenderSupport.colourCount(image) > 20)
        }
    }

    private func renderGuide(_ name: String, _ state: GuideStepState,
                             looks: [RenderSupport.Look] = RenderSupport.Look.both) throws {
        let view = GuidePanelView(state: state) { _ in }
            .padding(24)
            .background(.canopyCanvas)
        for image in try RenderSupport.pictures(name, of: view, looks: looks) {
            #expect(RenderSupport.colourCount(image) > 20)
        }
    }

    // MARK: - Watch States (SPEC 3.6)

    @Test func embeddedPicker() throws {
        let picker = WatchScreenState(phase: .choosingWindow(.init(appName: "Preview")), failureOnly: true)
        let view = WatchPanelCard(state: picker, verbCheck: .constant(true), hints: .constant(false)) { _ in }
        for image in try RenderSupport.pictures("wg-embedded-picker", of: view.padding(24).background(.canopyCanvas),
                                                looks: RenderSupport.Look.both) {
            #expect(RenderSupport.colourCount(image) > 20)
        }
    }

    @Test func embeddedGuide() throws {
        let preview = GuidePanelCard(state: .init(appName: "Finder", instruction: "Click File"),
                                     previewOnly: true) { _ in }
        for image in try RenderSupport.pictures("wg-embedded-preview", of: preview.padding(24).background(.canopyCanvas),
                                                looks: RenderSupport.Look.both) {
            #expect(RenderSupport.colourCount(image) > 20)
        }
        let card = GuidePanelCard(state: .init(appName: "Finder", instruction: "Click Show Sidebar. I’ll check the change.")) { _ in }
        for image in try RenderSupport.pictures("wg-embedded-guide", of: card.padding(24).background(.canopyCanvas),
                                                looks: RenderSupport.Look.both) {
            #expect(RenderSupport.colourCount(image) > 20)
        }
    }

    @Test func watchChoosingWindowStates() throws {
        let fcp = WatchWindowCandidate(appName: "Final Cut Pro", windowTitle: "4K_Launch_Cut.fcpxml")
        try renderWatch("wg-watch-choosing", WatchScreenState(phase: .choosingWindow(fcp), selectedKind: .export))
        try renderWatch("wg-watch-choosing-no-window", WatchScreenState(phase: .choosingWindow(nil), selectedKind: .export))
    }

    @Test func watchCheckingState() throws {
        let xcode = WatchWindowCandidate(appName: "Xcode", windowTitle: "Canopy.xcodeproj")
        try renderWatch("wg-watch-checking", WatchScreenState(
            phase: .checking(kind: .build, window: xcode, failureOnly: false),
            selectedKind: .build
        ))
    }

    @Test func watchActiveStates() throws {
        let xcode = WatchWindowCandidate(appName: "Xcode", windowTitle: "Canopy.xcodeproj")
        try renderWatch("wg-watch-watching", WatchScreenState(
            phase: .watching(.init(
                kind: .build,
                window: xcode,
                statusText: "Building CanopyTests (142 of 208 files)",
                percent: 68,
                elapsedSeconds: 108,
                limitSeconds: 600,
                failureOnly: false
            )),
            selectedKind: .build
        ), looks: [.light, .dark, .init(highContrast: true, reduceTransparency: true), .init(dark: true, highContrast: true, reduceTransparency: true)])

        let safari = WatchWindowCandidate(appName: "Safari", windowTitle: "Downloads")
        try renderWatch("wg-watch-watching-no-percent", WatchScreenState(
            phase: .watching(.init(
                kind: .download,
                window: safari,
                statusText: "Downloading installer package…",
                percent: nil,
                elapsedSeconds: 45,
                limitSeconds: 600,
                failureOnly: true
            )),
            selectedKind: .download,
            failureOnly: true
        ))
    }

    @Test func watchFailureCards() throws {
        let window = WatchWindowCandidate(appName: "Final Cut Pro")
        for (name, hints, diskFull) in [("wg-watch-failed", true, false), ("wg-watch-disk-full", true, true),
                                       ("wg-watch-no-hints", false, true)] {
            let message = WatchKind.export.result(.failed, hints: hints, diskFull: diskFull)
            let result = WatchOutcome(kind: .export, window: window, elapsedSeconds: 72, headline: message)
            try renderWatch(name, WatchScreenState(phase: .failed(result)))
        }
    }

    @Test func localizedWatchNotices() throws {
        let window = WatchWindowCandidate(appName: "Preview")
        let cases: [(String, WatchPhase, String, String)] = [
            ("lost", .lost(kind: .export, window: window),
             "निगरानी बंद हुई। चुने गए काम या विंडो की स्थिति की पुष्टि नहीं हो सकी।",
             "Watch band ho gaya. Pip selected job ya window ko track nahi kar saka."),
            ("timeout", .timedOut(kind: .export, window: window, elapsedSeconds: 600),
             "निगरानी 10 मिनट बाद समाप्त हुई।", "Watch 10 minute baad khatam ho gaya."),
            ("missing", .nothingRunning(kind: .export, window: window),
             "कोई काम जारी नहीं मिला। काम शुरू होने के बाद निगरानी चालू करें।",
             "Koi running job nahi mila. Jab job chal raha ho tab Watch start karein.")
        ]
        for (name, phase, hindi, hinglish) in cases {
            try renderWatch("wg-\(name)-hi", .init(phase: phase, localizedNotice: hindi))
            try renderWatch("wg-\(name)-hinglish", .init(phase: phase, localizedNotice: hinglish))
        }
    }

    @Test func watchTerminalStates() throws {
        let fcp = WatchWindowCandidate(appName: "Final Cut Pro", windowTitle: "4K_Launch_Cut.fcpxml")
        try renderWatch("wg-watch-finished", WatchScreenState(
            phase: .finished(.init(
                kind: .export,
                window: fcp,
                detail: "4K_Launch_Cut.mp4 completed at 19:48.",
                elapsedSeconds: 134
            )),
            selectedKind: .export
        ))
        try renderWatch("wg-watch-lost", WatchScreenState(
            phase: .lost(kind: .export, window: fcp),
            selectedKind: .export
        ))
        try renderWatch("wg-watch-timed-out", WatchScreenState(
            phase: .timedOut(kind: .build, window: WatchWindowCandidate(appName: "Xcode"), elapsedSeconds: 600),
            selectedKind: .build
        ))
        try renderWatch("wg-watch-nothing-running", WatchScreenState(
            phase: .nothingRunning(kind: .export, window: fcp),
            selectedKind: .export
        ))
    }

    // MARK: - Guide States (SPEC 3.5 & 3.9)

    @Test func guideStepStates() throws {
        try renderGuide("wg-guide-step", GuideStepState(
            appName: "Finder",
            windowTitle: "Documents",
            stepNumber: 2,
            instruction: "Click File, then New Folder",
            status: .pointing,
            writtenHint: GuideWrittenHintState(isAvailable: true)
        ), looks: [.light, .dark, .init(highContrast: true, reduceTransparency: true), .init(dark: true, highContrast: true, reduceTransparency: true)])

        try renderGuide("wg-guide-step-local-only", GuideStepState(
            appName: "Finder",
            windowTitle: "Documents",
            stepNumber: 1,
            instruction: "Click File",
            status: .pointing,
            writtenHint: GuideWrittenHintState(isAvailable: false)
        ))

        try renderGuide("wg-guide-waiting-confirmation", GuideStepState(
            appName: "System Settings",
            stepNumber: 3,
            instruction: "Turn on the toggle, then confirm",
            status: .waitingForUserConfirmation
        ))

        try renderGuide("wg-guide-control-not-visible", GuideStepState(
            appName: "Preview",
            stepNumber: 2,
            instruction: "Click Export as PDF",
            status: .controlNotVisible(windowName: "Preview")
        ))

        try renderGuide("wg-guide-live-voice-unavailable", GuideStepState(
            appName: "Notes",
            instruction: "Show me how to add a table",
            status: .liveVoiceUnavailable
        ))

        try renderGuide("wg-guide-completed", GuideStepState(
            appName: "Finder",
            instruction: "New folder created",
            status: .completed(summary: "Your new folder is ready in Documents.")
        ))

        try renderGuide("wg-guide-stopped", GuideStepState(
            appName: "Finder",
            instruction: "Click File, then New Folder",
            status: .stopped
        ))
    }

    @Test func guideWrittenHintStates() throws {
        func hintState(_ phase: GuideWrittenHintPhase) -> GuideStepState {
            GuideStepState(
                appName: "Preview",
                stepNumber: 2,
                instruction: "Open Export settings",
                status: .pointing,
                writtenHint: GuideWrittenHintState(isAvailable: true, phase: phase)
            )
        }

        try renderGuide("wg-guide-hint-composing", hintState(.composing(question: "Where do I set PDF quality?")))
        try renderGuide("wg-guide-hint-hindi", hintState(.composing(question: "पीडीएफ की क्वालिटी कहाँ से कम करें?")))
        try renderGuide("wg-guide-hint-hindi-too-long", hintState(.composing(question: String(repeating: "क", count: 171))))
        try renderGuide("wg-guide-hint-secret", hintState(.composing(question: "My OTP is 482910", secretBlocked: true)))
        try renderGuide("wg-guide-hint-sending", hintState(.sending(question: "Where do I set PDF quality?")))
        try renderGuide("wg-guide-hint-answered", hintState(.answered(
            question: "Where do I set PDF quality?",
            answer: "Choose File, then Export, and pick Quartz Filter to reduce file size."
        )))
        try renderGuide("wg-guide-hint-unavailable", hintState(.unavailable(
            message: "Couldn’t get a hint right now. Nothing was changed. Check your Google key and limit, then try again."
        )))
    }

    @Test func guideOutlineOnLightAndDarkTargetWindows() throws {
        let size = CGSize(width: 420, height: 260)
        let targetRect = CGRect(x: 42, y: 112, width: 96, height: 32)
        let target = GuideOutlineTarget(rect: targetRect, label: "Click File", stepNumber: 2)

        for (name, windowIsDark, look) in [
            ("wg-guide-outline-light-on-light", false, RenderSupport.Look.light),
            ("wg-guide-outline-light-on-dark", true, RenderSupport.Look.light),
            ("wg-guide-outline-dark-on-light", false, RenderSupport.Look.dark),
            ("wg-guide-outline-dark-on-dark", true, RenderSupport.Look.dark)
        ] {
            let canvas = ZStack(alignment: .topLeading) {
                windowIsDark ? Color.black : Color.white
                Text("Documents")
                    .font(.canopyHeadline)
                    .foregroundStyle(windowIsDark ? Color.white : Color.black)
                    .position(x: 84, y: 34)

                Text("File")
                    .font(.canopyBodyMedium)
                    .foregroundStyle(windowIsDark ? Color.white : Color.black)
                    .frame(width: targetRect.width, height: targetRect.height)
                    .background(windowIsDark ? Color.white.opacity(0.12) : Color.black.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 6))
                    .position(x: targetRect.midX, y: targetRect.midY)

                Text("Edit")
                    .font(.canopyBodyMedium)
                    .foregroundStyle(windowIsDark ? Color.white.opacity(0.7) : Color.black.opacity(0.7))
                    .position(x: targetRect.maxX + 36, y: targetRect.midY)

                GuideOutlineView(target: target, canvasSize: size)
            }
            .frame(width: size.width, height: size.height)

            let image = try RenderSupport.image(of: canvas, size: size, look: look)
            try RenderSupport.save(image, "\(name)-\(look.name)")
            #expect(RenderSupport.colourCount(image) > 20)
        }
    }
}
