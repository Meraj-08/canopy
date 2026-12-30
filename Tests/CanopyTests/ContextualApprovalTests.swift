@testable import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct ContextualApprovalTests {
    @MainActor
    private final class Fixture {
        var now = ContinuousClock.now
        var question = UUID(), task = UUID(), object = UUID()
        var turn = UUID(), authority = UUID(), epoch: UInt64 = 1
        var command = "first", permit = "old-permit"
        var requested: UUID?
        var requests = 0, permits = 0, commits = 0
        var validations = 0
        var valid = true
        var duringValidation: (() -> Void)?
        func validate(_ action: ApprovalSession.Context, _ permit: DispatchPermitToken) -> Bool {
            validations += 1
            duringValidation?()
            return valid && action == context && permit.signature == "fixture"
        }
        var seconds: Double = 100
        var action = Data("replace-heading".utf8), contents = Data("Saturday".utf8)
        var classification: ApprovalSession.Classification? = .init(
            kind: .replace(before: Data("Friday".utf8)), privacy: .nonprivate, count: 1)
        var press: ApprovalCard.CountedPress?
        var repeated = false
        var situation = ApprovalCard.Situation.replace(before: "Friday", after: "Saturday")
        var revision: UInt64 = 1, generation: UInt64 = 2
        var window: UInt32 = 3
        var running = true, observationCurrent = true
        var lost = false, revoked = false, originalLive = true
        var answers: [ApprovalAnswer] = []
        var duringCheck: (() -> Void)?

        var targetOverride: InputTargetIdentity?

        var context: ApprovalSession.Context {
            .init(question: question, task: task, session: "session", command: command, permit: permit,
                  turn: turn, generation: epoch, authority: authority, revision: revision, action: action,
                  classification: classification,
                  card: .init(situation: situation, app: "Notes", press: press, mayHaveWorked: repeated),
                  target: targetOverride ?? .init(bundleID: "test.notes", pid: 5, windowID: window,
                                windowBounds: CGRect(x: 0, y: 0, width: 400, height: 300),
                                displayID: 9, captureGeneration: generation),
                  object: object, contents: contents,
                  scope: .init(captureGeneration: generation, windowID: window, displayID: 9, isRevoked: revoked))
        }

        func issue(command: String = "second", permit: String = "fresh", at: Double = 100) -> DispatchPermitToken {
            permits += 1
            return DispatchPermitToken(permitID: permit, sessionID: "session", cmdID: command,
                targetApp: "test.notes", frameSeq: 2, issuedAt: at, expiresAt: at + 5,
                signature: "fixture", captureGeneration: generation, windowID: window, displayID: 9)
        }

        func open(_ mode: ApprovalSession.Review = .timed) throws -> ApprovalSession {
            let original = context
            originalLive = false
            let retirement = ApprovalSession.Settlement(owner: original)
            retirement.accept(.deferred(.refused("unsent")))
            let session = ApprovalSession(reviewing: original, mode: mode, settlement: retirement, current: {
                self.duringCheck?()
                return self.lost || !self.running || !self.observationCurrent ? nil : self.context
            }, requestFresh: { binding, id in
                #expect(binding == original)
                self.requests += 1
                self.requested = id
            }, wallTime: { self.seconds }, now: { self.now }) { binding, answer in
                if answer == .allowed { self.commits += 1 }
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

    @Test(arguments: ["window", "document", "missing", "blank", "wildcard", "excluded",
                      "infinite", "origin", "width", "height"])
    func strictTargetAdmission(_ scenario: String) throws {
        let f = Fixture()
        var bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        var bundle = "test.notes"
        switch scenario {
        case "wildcard": bundle = "*"
        case "excluded": bundle = "com.1password.1password"
        case "infinite": bounds = .infinite
        case "origin": bounds.origin.x = .infinity
        case "width": bounds.size.width = .infinity
        case "height": bounds.size.height = .infinity
        default: break
        }
        f.targetOverride = .init(bundleID: bundle, pid: 5, windowID: f.window, windowBounds: bounds,
            documentPath: scenario == "document" ? "/tmp/example.txt" : (scenario == "blank" ? " " : nil),
            requireDocumentIdentity: ["document", "missing", "blank"].contains(scenario),
            displayID: 9, captureGeneration: f.generation)
        let expected = scenario == "window" || scenario == "document"
        let context = f.context
        #expect(context.isBound == expected)
        let settlement = ApprovalSession.Settlement(owner: context)
        try #require(settlement.accept(.deferred(.refused("Wait"))))
        let session = ApprovalSession(reviewing: context, mode: .timed, settlement: settlement,
            current: { context }, requestFresh: { _, _ in Issue.record("Unexpected request") },
            decision: { _, _ in Issue.record("Unexpected decision") })
        #expect((session != nil) == expected)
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
        f.seconds += 90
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
        #expect(f.requests == 0 && f.permits == 0 && f.commits == 0)
        let resumed = try #require(session.responseID)
        f.now += .milliseconds(5999)
        session.respond("Yes", for: resumed)
        session.respond("Yes", for: resumed)
        let request = try #require(f.requested)
        let permit = f.issue(at: f.seconds)
        session.complete(request, action: f.context, permit: permit, validate: f.validate)
        session.complete(request, action: f.context, permit: permit, validate: f.validate)
        session.withdraw()
        #expect(f.requests == 1 && f.permits == 1 && f.commits == 1)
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
                      "classification", "window", "scope", "revoked", "lost", "turn", "epoch", "command", "permit", "owner"], [false, true])
    func changed(_ field: String, afterContinue: Bool) throws {
        let f = Fixture(), s = try f.show()
        s.respond("wait", for: try #require(s.responseID))
        f.now += .seconds(20)
        if afterContinue { s.respond("continue", for: try #require(s.responseID)) }
        switch field {
        case "classification": f.classification?.privacy = .sensitive
        case "question": f.question = UUID()
        case "task": f.task = UUID()
        case "authority": f.revision += 1
        case "owner": f.authority = UUID()
        case "turn": f.turn = UUID()
        case "epoch": f.epoch += 1
        case "command": f.command = "replacement"
        case "permit": f.permit = "other"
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

    @Test func staleCleanupCannotWithdrawReplacement() throws {
        let f = Fixture()
        let original = f.context
        let old = try f.show()
        let token = try #require(old.responseID)
        f.question = UUID()
        let new = try f.show()
        new.withdraw(ifOwnedBy: original)
        new.respond("yes", for: token)
        old.respond("yes", for: token)
        #expect(new.answer == nil && f.answers == [.withdrawn])
    }

    @Test(arguments: ["approved", "evidence", "timing"])
    func contradictoryReceiptCannotDefer(_ field: String) {
        let f = Fixture()
        var result = DesktopResult(ok: false, verified: false, message: "unsent",
            evidence: field == "evidence" ? "posted" : "", retryable: false, dispatchCertainty: .notSent)
        if field == "approved" { result.approved = true }
        if field == "timing" { result.appResponseMs = 1 }
        let receipt = ApprovalSession.Settlement(owner: f.context)
        receipt.accept(.deferred(result))
        let session = ApprovalSession(reviewing: f.context, mode: .timed, settlement: receipt,
            current: { f.context }, requestFresh: nil, now: { f.now }) { _, _ in Issue.record("Unexpected decision") }
        #expect(session == nil)
    }

    @Test(arguments: ["current", "validate"], [false, true])
    func finalValidationCannotReenter(_ stage: String, allow: Bool) throws {
        let f = Fixture(), s = try f.show()
        s.respond("yes", for: try #require(s.responseID))
        let id = try #require(f.requested)
        let permit = f.issue()
        let nested = {
            f.duringCheck = nil
            f.duringValidation = nil
            s.complete(id, action: f.context, permit: permit, validate: f.validate)
        }
        if stage == "current" { f.duringCheck = nested } else { f.duringValidation = nested }
        var outer = 0
        s.complete(id, action: f.context, permit: permit) { context, token in
            outer += 1
            return f.validate(context, token) && allow
        }
        s.complete(id, action: f.context, permit: permit, validate: f.validate)
        #expect(outer == 1 && f.validations == 1)
        #expect(f.answers == [allow ? .allowed : .withdrawn])
        #expect(f.commits == (allow ? 1 : 0))
    }

    @Test func onlyMatchingDeferredUnsentReceiptCanOpenOnce() throws {
        let f = Fixture(), owner = f.context
        func open(_ receipt: ApprovalSession.Settlement) -> ApprovalSession? {
            ApprovalSession(reviewing: owner, mode: .timed, settlement: receipt,
                current: { f.context }, requestFresh: nil, now: { f.now }) { _, answer in
                    f.answers.append(answer)
                }
        }
        for outcome in [ApprovalSession.Settlement.Outcome.declined, .unavailable,
                        .deferred(.failure("unknown")), .deferred(.partialPlacement("partial")),
                        .deferred(.inspection("verified")), .deferred(.refused("retry", refresh: true))] {
            let rejected = ApprovalSession.Settlement(owner: owner)
            #expect(rejected.accept(outcome))
            #expect(!rejected.accept(.deferred(.refused("substituted"))))
            #expect(open(rejected) == nil)
            #expect(!rejected.accept(.deferred(.refused("replayed"))))
        }
        let unsent = ApprovalSession.Settlement.Outcome.deferred(.refused("unsent"))
        let mismatch = ApprovalSession.Settlement(owner: Fixture().context)
        mismatch.accept(unsent)
        #expect(open(mismatch) == nil)
        let receipt = ApprovalSession.Settlement(owner: owner)
        #expect(receipt.accept(unsent))
        #expect(!receipt.accept(unsent))
        let session = try #require(open(receipt))
        #expect(open(receipt) == nil)
        session.becameVisible()
        session.read(length: 100, seenTo: 100, visible: 100)
        session.respond("yes", for: try #require(session.responseID))
        #expect(f.answers == [.withdrawn] && f.commits == 0)
    }

    @Test(arguments: ["stop", "during", "oldCommand", "oldPermit", "missing", "expired",
                      "taskEnded", "staleObservation", "invalid", "revokedDuringValidation", "stopDuringValidation", "early", "label", "selection", "owner", "staleReply", "differentAction"])
    func vetoAfterYes(_ reason: String) throws {
        let f = Fixture(), s = try f.show()
        s.respond("yes", for: try #require(s.responseID))
        let id = try #require(f.requested)
        let original = f.context
        #expect(f.requests == 1 && f.answers.isEmpty)
        let permit = reason == "missing" ? nil : f.issue(
            command: reason == "oldCommand" ? original.command : "second",
            permit: reason == "oldPermit" ? original.permit : "fresh", at: reason == "early" ? 99 : 100)
        switch reason {
        case "stop": s.withdraw()
        case "taskEnded": f.duringValidation = { f.running = false }
        case "staleObservation": f.duringValidation = { f.observationCurrent = false }
        case "invalid": f.valid = false
        case "revokedDuringValidation": f.duringValidation = { f.lost = true }
        case "stopDuringValidation": f.duringValidation = { s.withdraw() }
        case "during": f.duringCheck = { s.withdraw() }
        case "expired": f.seconds += 5
        case "label": f.situation = .replace(before: "Renamed", after: "Saturday")
        case "selection": f.object = UUID()
        case "owner": f.authority = UUID()
        case "staleReply":
            s.complete(UUID(), action: original, permit: permit, validate: f.validate)
            #expect(f.answers.isEmpty)
            s.withdraw()
        default: break
        }
        s.complete(id, action: reason == "differentAction" ? Fixture().context : original, permit: permit, validate: f.validate)
        f.duringCheck = nil
        f.duringValidation = nil
        s.complete(id, action: original, permit: permit, validate: f.validate)
        #expect(f.commits == 0 && f.answers == [.withdrawn])
    }

    @Test(arguments: ["originalBytes", "newBytes", "selectionID", "commandBytes"])
    func replacementDriftDuringValidation(_ change: String) throws {
        let f = Fixture(), s = try f.show()
        s.respond("yes", for: try #require(s.responseID))
        let request = try #require(f.requested)
        let binding = f.context, token = f.issue()
        s.complete(request, action: binding, permit: token) { _, _ in
            f.validations += 1
            switch change {
            case "originalBytes": f.classification?.kind = .replace(before: Data("Thursday".utf8))
            case "newBytes": f.contents.append(0)
            case "selectionID": f.object = UUID()
            default: f.action.append(0)
            }
            return true
        }
        #expect(f.validations == 1 && f.commits == 0 && f.answers == [.withdrawn])
        s.complete(request, action: binding, permit: token, validate: f.validate)
        #expect(f.validations == 1 && f.commits == 0 && f.answers == [.withdrawn])
    }

    @Test func expirationDuringFinalValidationVetoesCommit() throws {
        let f = Fixture(), session = try f.show()
        session.respond("yes", for: try #require(session.responseID))
        f.duringValidation = { f.now += .seconds(10) }
        session.complete(try #require(f.requested), action: f.context, permit: f.issue(), validate: f.validate)
        f.duringValidation = nil
        #expect(f.answers == [.expired] && f.commits == 0)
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

    @Test func untimedWaitRequiresContinueAndAnotherYes() throws {
        let f = Fixture(), s = try f.show(.untimed)
        let first = try #require(s.responseID)
        s.respond("wait", for: first)
        s.respond("wait", for: try #require(s.responseID))
        f.now += .seconds(3600)
        s.respond("continue", for: first)
        let paused = try #require(s.responseID)
        s.respond("yes", for: paused)
        #expect(s.isWaiting && s.deadline == nil)
        #expect(f.requests == 0)
        let resume = try #require(s.responseID)
        s.respond("continue", for: resume)
        s.respond("yes", for: resume)
        s.respond("yes", for: paused)
        #expect(!s.isWaiting && s.deadline == nil && f.requests == 0 && f.answers.isEmpty)
        f.now += .seconds(3600)
        s.respond("yes", for: try #require(s.responseID))
        let request = try #require(f.requested)
        let fresh = f.issue()
        for _ in 0..<2 {
            s.complete(request, action: f.context, permit: fresh, validate: f.validate)
        }
        #expect(f.requests == 1 && f.permits == 1 && f.validations == 1)
        #expect(f.commits == 1 && f.answers == [.allowed])
    }

    @Test(arguments: ["stop", "changed"])
    func untimedWaitVeto(_ reason: String) throws {
        let f = Fixture(), s = try f.show(.untimed)
        s.respond("wait", for: try #require(s.responseID))
        #expect(s.isWaiting)
        if reason == "changed" { f.object = UUID() }
        s.respond(reason == "changed" ? "continue" : "stop", for: try #require(s.responseID))
        #expect(f.answers == [.withdrawn] && f.requests == 0)
    }

    @Test(arguments: ["missing", "unknownKind", "unknownPrivacy", "sensitive", "unknownBefore",
                      "missingBeforeOnCard", "mappedAsType", "mappedAsReplacement", "differentBefore",
                      "differentContents", "repeated", "counted", "multiple", "unknownCount", "explicit"])
    func ambiguousOrInconsistentActionsRequireHandoff(_ reason: String) throws {
        let f = Fixture()
        switch reason {
        case "missing": f.classification = nil
        case "unknownKind": f.classification?.kind = .unknown
        case "unknownPrivacy": f.classification?.privacy = .unknown
        case "sensitive": f.classification?.privacy = .sensitive
        case "unknownBefore": f.classification?.kind = .replace(before: nil)
        case "missingBeforeOnCard": f.situation = .replace(before: nil, after: "Saturday")
        case "mappedAsType":
            f.classification?.kind = .replace(before: nil)
            f.situation = .type("Saturday", isPrivate: false)
        case "mappedAsReplacement": f.classification?.kind = .type
        case "differentBefore": f.classification?.kind = .replace(before: Data("Sunday".utf8))
        case "differentContents": f.contents.append(0)
        case "repeated": f.repeated = true
        case "counted": f.press = .init(index: 1, total: 2)
        case "multiple": f.classification?.count = 2
        case "unknownCount": f.classification?.count = nil
        default: break
        }
        let session = try f.show(reason == "explicit" ? .handoff : .timed)
        session.respond("yes", for: try #require(session.responseID))
        #expect(session.requiresHandoff && session.deadline == nil)
        #expect(f.requests == 0 && f.answers.isEmpty)
    }

    @Test func untimedReviewAndHandoff() throws {
        let f = Fixture()
        f.classification?.kind = .type
        f.action = Data("type".utf8)
        f.situation = .type("Saturday", isPrivate: false)
        let s = try f.show(.untimed)
        f.now += .seconds(3600)
        #expect(s.deadline == nil && !f.originalLive)
        s.respond("yes", for: try #require(s.responseID))
        s.complete(try #require(f.requested), action: f.context, permit: f.issue(), validate: f.validate)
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
