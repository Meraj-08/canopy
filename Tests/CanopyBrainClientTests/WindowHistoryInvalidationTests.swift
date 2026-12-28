import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct WindowHistoryInvalidationTests {
    // Seed the executor's own private history without adding a production setter or
    // executing a live placement. No begin() here: its default capture reads AX.
    private func seededMail() throws -> SyntheticMail {
        let app = try SyntheticMail()
        let history = try #require(Mirror(reflecting: app.executor)
            .descendant("windowHistory") as? WindowHistory)
        let window = AXUIElementCreateApplication(100)
        var frame = CGRect(x: 10, y: 10, width: 400, height: 300)
        for id in ["move-A", "move-B"] {
            let moved = frame.offsetBy(dx: 100, dy: 0)
            try #require(history.record(.init(originID: id, sessionID: "ss", window: window,
                pid: 100, bundle: "com.apple.mail", original: frame, applied: moved)))
            frame = moved
        }
        try #require(app.executor.hasRecordedWindowPlacement)
        return app
    }

    @Test func verifiedUnrelatedWriteClearsEntireOffer() async throws {
        let app = try seededMail()
        let result = try await app.execute("prepare", keep: 5)
        try #require(result.verified && result.dispatchCertainty == .observedEffect)
        #expect(!app.writes.isEmpty && !app.authority.hasUnresolvedWrite)
        #expect(!app.executor.hasRecordedWindowPlacement)
    }

    @Test(arguments: [false, true])
    func uncertainOrStoppedWriteClearsOffer(stop: Bool) async throws {
        let app = try seededMail()
        app.onWrite = { [unowned app] in
            if stop { app.authority.revoke() }
            else { app.selected = [] }
        }
        let result = try await app.execute("prepare", keep: 5)
        try #require(!app.writes.isEmpty && result.dispatchCertainty == .possiblySent)
        #expect(app.authority.hasUnresolvedWrite)
        #expect(!app.executor.hasRecordedWindowPlacement)
    }

    @Test func readOnlyAndDeclinedCommandsKeepOffer() async throws {
        let app = try seededMail()
        let search = try await app.execute("search", live: ("", ""))
        try #require(search.verified && search.dispatchCertainty == .notSent)
        #expect(app.executor.hasRecordedWindowPlacement)
        app.onReview = { _ in false }
        let declined = try await app.execute("prepare", keep: 5, live: ("", ""))
        #expect(!declined.ok && declined.dispatchCertainty == .notSent)
        #expect(app.writes.isEmpty && app.executor.hasRecordedWindowPlacement)
    }
}
