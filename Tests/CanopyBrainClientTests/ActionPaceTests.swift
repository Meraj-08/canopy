import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct ActionPaceTests {
    private func isolated(_ body: (UserDefaults) throws -> Void) throws {
        let domain = "ActionPaceTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        try body(defaults)
    }

    private func makeAction(kind: String, id: String = "act-1") throws -> DesktopAction {
        let now = Date().timeIntervalSince1970
        let args: [String: Any] = kind == "scroll" ? ["dx": 0, "dy": -200] : [:]
        var dict: [String: Any] = [
            "cmd_id": id,
            "kind": kind,
            "args": args,
            "permit": [
                "permit_id": "p-\(id)",
                "session_id": "sess-1",
                "cmd_id": id,
                "target_app": "com.apple.TextEdit",
                "frame_seq": 1,
                "issued_at": now,
                "expires_at": now + 15,
                "signature": "sig",
            ],
        ]
        if kind != "scroll" { dict["element"] = 1 }
        let data = try JSONSerialization.data(withJSONObject: dict)
        return try JSONDecoder().decode(DesktopAction.self, from: data)
    }

    @Test func presetsOrderConsistentlyAndLeaveVisibleTimeOnCalm() {
        #expect(CursorSpeedPreset.allCases == [.quick, .standard, .calm])
        #expect(CursorSpeedPreset.quick.pointsPerSecond > CursorSpeedPreset.standard.pointsPerSecond)
        #expect(CursorSpeedPreset.standard.pointsPerSecond > CursorSpeedPreset.calm.pointsPerSecond)
        #expect(CursorSpeedPreset.quick.preActionPause == .zero)
        #expect(CursorSpeedPreset.standard.preActionPause == .milliseconds(250))
        #expect(CursorSpeedPreset.calm.preActionPause >= .milliseconds(900))
        #expect(CursorSpeedPreset.calm.scrollStepDelayMs > CursorSpeedPreset.standard.scrollStepDelayMs)
        #expect(CursorSpeedPreset.standard.scrollStepDelayMs > CursorSpeedPreset.quick.scrollStepDelayMs)
    }

    @Test func migratesLegacyCursorSpeedValues() throws {
        let cases: [(String, CursorSpeedPreset)] = [
            ("Slow", .calm), ("slow", .calm), ("gentle", .calm), ("Calm", .calm),
            ("Normal", .standard), ("normal", .standard), ("Standard", .standard),
            ("Fast", .quick), ("fast", .quick), ("brisk", .quick), ("instant", .quick), ("Quick", .quick),
        ]
        for (raw, expected) in cases {
            #expect(CursorSpeedPreset.parse(raw) == expected, Comment(rawValue: raw))
        }
        #expect(CursorSpeedPreset.parse(nil) == nil)
        #expect(CursorSpeedPreset.parse("turbo") == nil)

        for (legacy, expected) in [("Slow", "Calm"), ("Normal", "Standard"), ("Fast", "Quick")] {
            try isolated { defaults in
                defaults.set(legacy, forKey: "canopy.cursorSpeed")
                let prefs = Preferences(defaults: defaults)
                #expect(prefs.value.cursorSpeed == expected)
                #expect(defaults.string(forKey: "canopy.cursorSpeed") == expected)
                #expect(prefs.value.actionPace.rawValue == expected)
            }
        }
    }

    @Test func generalActionAppliesSamePaceAcrossEveryInputKind() async throws {
        for kind in ["ax_press", "click", "type", "scroll", "menu", "select", "press"] {
            for pace in CursorSpeedPreset.allCases {
                let authority = LiveExecutionAuthority(mode: .drive)
                let admitted = authority.admit(startMonitor: { { true } }); try #require(admitted)
                let action = try makeAction(kind: kind)
                guard let rev = authority.activeRevision, let permit = action.permit else {
                    Issue.record("Missing revision or permit"); return
                }
                #expect(authority.beginCommand(revision: rev, expiresAt: permit.expiresAt))
                var events: [String] = []
                var pauses: [Duration] = []
                let result = await GeneralAction.perform(
                    action,
                    authority: authority,
                    risk: .ask("Review"),
                    pace: pace,
                    sleep: { duration in
                        events.append("pause")
                        pauses.append(duration)
                    },
                    confirm: { _ in
                        events.append("confirm")
                        return true
                    },
                    current: { true },
                    recheck: { .ask("Review") },
                    ready: {
                        events.append("ready")
                        return true
                    },
                    write: {
                        events.append("write")
                        return .delivered
                    },
                    effect: { .verified("ok") },
                    evidence: "done"
                )
                #expect(result.verified, Comment(rawValue: "\(kind) \(pace.rawValue)"))
                if pace.preActionPause == .zero {
                    #expect(pauses.isEmpty, Comment(rawValue: "\(kind) \(pace.rawValue)"))
                    #expect(events == ["confirm", "ready", "write"])
                } else {
                    #expect(pauses == [pace.preActionPause], Comment(rawValue: "\(kind) \(pace.rawValue)"))
                    #expect(events == ["confirm", "pause", "ready", "write"])
                }
            }
        }
    }

    @Test func stopOrWindowChangeDuringCalmPauseAbortsWithoutWriting() async throws {
        for mode in ["stop", "windowChanged"] {
            let authority = LiveExecutionAuthority(mode: .drive)
            let admitted = authority.admit(startMonitor: { { true } }); try #require(admitted)
            let action = try makeAction(kind: "click")
            guard let rev = authority.activeRevision, let permit = action.permit else {
                Issue.record("Missing revision or permit"); return
            }
            #expect(authority.beginCommand(revision: rev, expiresAt: permit.expiresAt))
            var windowCurrent = true
            var wrote = false
            let result = await GeneralAction.perform(
                action,
                authority: authority,
                risk: .run,
                pace: .calm,
                sleep: { duration in
                    #expect(duration == CursorSpeedPreset.calm.preActionPause)
                    if mode == "stop" {
                        authority.revoke()
                    } else {
                        windowCurrent = false
                    }
                },
                confirm: nil,
                current: { windowCurrent },
                recheck: { .run },
                write: {
                    wrote = true
                    return .delivered
                },
                effect: { .verified("ok") },
                evidence: "done"
            )
            #expect(!result.ok && !wrote && !authority.hasUnresolvedWrite, Comment(rawValue: mode))
        }
    }

    @Test func scrollEffectPacesAndNeverShortensVerification() async throws {
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } }); try #require(admitted)
        let action = try makeAction(kind: "scroll")
        guard let rev = authority.activeRevision, let permit = action.permit else {
            Issue.record("Missing revision or permit"); return
        }
        #expect(authority.beginCommand(revision: rev, expiresAt: permit.expiresAt))
        var pauses: [Duration] = []
        var value = 0.2
        let result = await AXDesktopEffect.scroll(
            action,
            authority: authority,
            pace: .calm,
            sleep: { pauses.append($0) },
            current: { true },
            read: { value },
            write: { value = $0; return true }
        )
        #expect(result.verified)
        #expect(pauses == [CursorSpeedPreset.calm.preActionPause])

        // Revoking during scroll pause sends nothing.
        let authority2 = LiveExecutionAuthority(mode: .drive)
        let admitted2 = authority2.admit(startMonitor: { { true } }); try #require(admitted2)
        let action2 = try makeAction(kind: "scroll", id: "act-2")
        guard let rev2 = authority2.activeRevision, let permit2 = action2.permit else {
            Issue.record("Missing revision or permit"); return
        }
        #expect(authority2.beginCommand(revision: rev2, expiresAt: permit2.expiresAt))
        var wrote = false
        let stopped = await AXDesktopEffect.scroll(
            action2,
            authority: authority2,
            pace: .calm,
            sleep: { _ in authority2.revoke() },
            current: { true },
            read: { 0.2 },
            write: { _ in wrote = true; return true }
        )
        #expect(!stopped.ok && !wrote)
    }

    @Test func smoothScrollRequestCarriesPaceAndDriverOrdersTrajectories() {
        let target = InputTargetIdentity(
            bundleID: "com.apple.TextEdit",
            pid: 123,
            windowID: 1,
            windowBounds: CGRect(x: 0, y: 0, width: 800, height: 600),
            documentPath: "/tmp/doc.txt"
        )
        let calmScroll = SmoothScrollRequest(target: target, dy: -200, speed: .calm)
        let quickScroll = SmoothScrollRequest(target: target, dy: -200, speed: .quick)
        #expect(calmScroll.speed == .calm)
        #expect(quickScroll.speed == .quick)
        let start = CGPoint(x: 100, y: 100)
        let end = CGPoint(x: 700, y: 400)
        let calmPts = LiveCGEventDriver.interpolatePoints(from: start, to: end, speed: .calm)
        let standardPts = LiveCGEventDriver.interpolatePoints(from: start, to: end, speed: .standard)
        let quickPts = LiveCGEventDriver.interpolatePoints(from: start, to: end, speed: .quick)
        #expect(calmPts.count > standardPts.count)
        #expect(standardPts.count > quickPts.count)
    }

    @Test func visualPostPauseGuardRejectsImageChangeOrRiskEscalation() {
        #expect(DesktopActionExecutor.visualPostPauseAllowed(
            imageMatches: true, expectedRisk: .run, currentRisk: .run, allowLessonAsk: false
        ))
        #expect(!DesktopActionExecutor.visualPostPauseAllowed(
            imageMatches: false, expectedRisk: .run, currentRisk: .run, allowLessonAsk: false
        ))
        #expect(!DesktopActionExecutor.visualPostPauseAllowed(
            imageMatches: true, expectedRisk: .run, currentRisk: .ask("Changed"), allowLessonAsk: true
        ))
        #expect(DesktopActionExecutor.visualPostPauseAllowed(
            imageMatches: true, expectedRisk: .ask("Lesson"), currentRisk: .ask("Lesson"), allowLessonAsk: true
        ))
        #expect(!DesktopActionExecutor.visualPostPauseAllowed(
            imageMatches: true, expectedRisk: .ask("Lesson"), currentRisk: .ask("Lesson"), allowLessonAsk: false
        ))
        #expect(!DesktopActionExecutor.visualPostPauseAllowed(
            imageMatches: true, expectedRisk: .run, currentRisk: .refuse("Blocked"), allowLessonAsk: true
        ))
    }
}
