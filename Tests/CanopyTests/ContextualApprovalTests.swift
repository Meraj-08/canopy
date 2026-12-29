import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct ContextualApprovalTests {
    @MainActor
    private final class Fixture {
        var now = ContinuousClock.now
        var question = UUID(), task = UUID(), object = UUID()
        var action = Data("replace-heading".utf8), contents = Data("Saturday".utf8)
        var situation = ApprovalCard.Situation.replace(before: "Friday", after: "Saturday")
        var revision: UInt64 = 1, generation: UInt64 = 2
        var window: UInt32 = 3
        var lost = false, revoked = false, originalLive = true
        var answers: [ApprovalAnswer] = []
        var duringCheck: (() -> Void)?

        var context: ApprovalSession.Context {
            .init(question: question, task: task, revision: revision, action: action,
                  card: .init(situation: situation, app: "Notes"),
                  target: .init(bundleID: "test.notes", pid: 5, windowID: window,
                                windowBounds: CGRect(x: 0, y: 0, width: 400, height: 300),
                                displayID: 9, captureGeneration: generation),
                  object: object, contents: contents,
                  scope: .init(captureGeneration: generation, windowID: window, displayID: 9, isRevoked: revoked))
        }

        func open(_ mode: ApprovalSession.Review = .timed) throws -> ApprovalSession {
            let original = context
            let session = ApprovalSession(reviewing: original, mode: mode, retireExecution: {
                self.originalLive = false
                return true
            }, current: {
                self.duringCheck?()
                return self.lost ? nil : self.context
            }, now: { self.now }) { binding, answer in
                #expect(binding == original)
                #expect(!self.originalLive)
                self.answers.append(answer)
            }
            return try #require(session)
        }

        func show(_ mode: ApprovalSession.Review = .timed) throws -> ApprovalSession {
            let session = try open(mode)
            session.becameVisible()
            session.read(length: 200, seenTo: 200, visible: 200)
            return session
        }
    }

    @Test func visibilityAndFreshYes() throws {
        let f = Fixture(), session = try f.open()
        f.now += .seconds(60)
        #expect(session.responseID == nil && session.deadline == nil)
        session.becameVisible()
        let unread = try #require(session.responseID)
        session.respond("Yes", for: unread)
        #expect(f.answers.isEmpty) // unread
        session.read(length: 200, seenTo: 200, visible: 200)
        session.respond("Yes", for: unread)
        let first = try #require(session.responseID)
        f.now += .seconds(4)
        session.becameVisible()
        session.respond("Wait", for: first)
        let waiting = try #require(session.responseID)
        #expect(session.secondsLeft == 6 && session.isWaiting && !f.originalLive)
        f.now += .seconds(90)
        session.respond("Yes", for: waiting)
        session.respond("Continue", for: first)
        session.respond("Wait", for: try #require(session.responseID))
        #expect(session.isWaiting && session.secondsLeft == 6 && f.answers.isEmpty)
        session.respond("Continue", for: try #require(session.responseID))
        #expect(session.deadline == f.now + .seconds(6))
        session.respond("Yes", for: first)
        session.respond("Yes", for: waiting)
        session.sayYes(.realClick)
        for words in ["yeah", "yes no", "yes, wait", "Continue", "not yes", ""] {
            session.respond(words, for: try #require(session.responseID))
        }
        #expect(f.answers.isEmpty)
        let resumed = try #require(session.responseID)
        f.now += .milliseconds(5999)
        session.respond("Yes", for: resumed)
        session.respond("Yes", for: resumed)
        session.withdraw()
        #expect(f.answers == [.allowed])
    }

    @Test(arguments: [false, true])
    func equalityIsTooLate(afterWait: Bool) throws {
        let f = Fixture(), s = try f.show()
        if afterWait {
            f.now += .seconds(4)
            s.respond("wait", for: try #require(s.responseID))
            f.now += .seconds(60)
            s.respond("continue", for: try #require(s.responseID))
        }
        let id = try #require(s.responseID)
        f.now += .seconds(afterWait ? 6 : 10)
        s.respond("yes", for: id)
        s.respond("wait", for: id)
        #expect(f.answers == [.expired])
    }

    @Test(arguments: ["question", "task", "authority", "action", "object", "content", "card",
                      "window", "scope", "revoked", "lost"], [false, true])
    func changed(_ field: String, afterContinue: Bool) throws {
        let f = Fixture(), s = try f.show()
        s.respond("wait", for: try #require(s.responseID))
        f.now += .seconds(20)
        if afterContinue { s.respond("continue", for: try #require(s.responseID)) }
        switch field {
        case "question": f.question = UUID()
        case "task": f.task = UUID()
        case "authority": f.revision += 1
        case "action": f.action.append(0)
        case "object": f.object = UUID()
        case "content": f.contents.append(0)
        case "card": f.situation = .replace(before: "Thursday", after: "Saturday")
        case "window": f.window += 1
        case "scope": f.generation += 1
        case "revoked": f.revoked = true
        default: f.lost = true
        }
        s.respond(afterContinue ? "yes" : "continue", for: try #require(s.responseID))
        #expect(f.answers == [.withdrawn])
    }

    @Test(arguments: ["no", "cancel", "stop", "withdraw"], [false, true])
    func veto(_ input: String, waiting: Bool) throws {
        let f = Fixture(), s = try f.show()
        if waiting { s.respond("wait", for: try #require(s.responseID)) }
        let id = try #require(s.responseID)
        if input == "withdraw" {
            f.duringCheck = { s.withdraw() }
            s.respond(waiting ? "continue" : "yes", for: id)
            f.duringCheck = nil
        } else { s.respond(input, for: id) }
        s.respond("yes", for: id)
        #expect(f.answers == [input == "no" ? .declined : .withdrawn])
    }

    @Test func repeatedWaitPreservesFractionalBudget() throws {
        let f = Fixture(), s = try f.show()
        for _ in 0..<2 {
            f.now += .milliseconds(1750)
            s.respond("wait", for: try #require(s.responseID))
            f.now += .seconds(20)
            s.respond("continue", for: try #require(s.responseID))
        }
        #expect(s.deadline == f.now + .milliseconds(6500))
        f.now += .milliseconds(6500)
        s.tick()
        #expect(f.answers == [.expired])
    }

    @Test func failedRetirementAndReplacement() throws {
        let f = Fixture()
        let refused = ApprovalSession(reviewing: f.context, mode: .timed, retireExecution: { false },
            current: { f.context }, decision: { _, _ in Issue.record("Retirement failed") })
        #expect(refused == nil)
        let old = try f.show()
        let token = try #require(old.responseID)
        f.question = UUID()
        let new = try f.show()
        new.respond("yes", for: token)
        old.respond("yes", for: token)
        #expect(new.answer == nil && f.answers == [.withdrawn])
    }

    @Test func cancellationAndLateRevalidation() async throws {
        let f = Fixture(), s = try f.show()
        let token = try #require(s.responseID)
        await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            s.respond("yes", for: token)
        }.value
        #expect(f.answers == [.withdrawn])
        let delayed = Fixture(), other = try delayed.show()
        delayed.duringCheck = { delayed.now += .seconds(10) }
        other.respond("yes", for: try #require(other.responseID))
        delayed.duringCheck = nil
        #expect(delayed.answers == [.expired])
    }

    @Test func untimedReviewAndHandoff() throws {
        let f = Fixture(), s = try f.show(.untimed)
        f.now += .seconds(3600)
        #expect(s.deadline == nil && !f.originalLive)
        s.respond("yes", for: try #require(s.responseID))
        #expect(f.answers == [.allowed])
        for situation in [ApprovalCard.Situation.password, .pay(amount: "10", seller: "A"),
                          .type("Saturday", isPrivate: true), .delete(item: "Map"), .unclear] {
            let owner = Fixture()
            owner.situation = situation
            let handoff = try owner.show()
            let token = try #require(handoff.responseID)
            owner.now += .seconds(3600)
            handoff.sayYes(.realClick)
            handoff.respond("yes", for: token)
            #expect(handoff.requiresHandoff && handoff.deadline == nil && owner.answers.isEmpty)
            owner.object = UUID()
            handoff.tick()
            #expect(owner.answers == [.withdrawn])
        }
    }
}
