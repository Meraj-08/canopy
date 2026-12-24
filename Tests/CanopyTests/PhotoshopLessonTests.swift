import Foundation
import Testing
@testable import Canopy
import CanopyBrainClient

struct PhotoshopLessonTests {
    private let id = UUID()
    private let scope = UUID()

    private func sample(_ step: LessonStep, _ generation: UInt64, document: String = "doc",
                        window: UInt32 = 5, x: Double = 10, scopeID: UUID? = nil) throws -> LessonSample {
        let button = AXElementSnapshot(ref: 3, role: step == .completed ? "AXStaticText" : "AXButton",
                                       label: step.label, frame: [x, 20, 80, 35], enabled: step != .completed)
        return try #require(LessonSample(scope: scopeID ?? scope, document: document,
            binding: .init(captureGeneration: generation, windowID: window),
            elements: [button], statusVerified: step == .completed))
    }

    private func update(_ step: LessonStep) throws -> LessonEvent.Update {
        let status = step == .completed ? "completed" : "waiting_user"
        return try JSONDecoder().decode(LessonEvent.Update.self, from: Data("""
        {"lesson_id":"\(id)","step":"\(step.rawValue)","status":"\(status)","ref":3}
        """.utf8))
    }

    @MainActor @Test func lessonAndDriveResumeBlockPlannerSwitches() throws {
        let lesson = PhotoshopLesson(id: id)
        let resume = try sample(.quickActions, 1)
        for idle in [false, true] {
            #expect(!LiveSessionController.plannerSelectionAllowed(idle: idle, switchAvailable: true,
                                                                  lesson: lesson, resuming: nil))
            #expect(!LiveSessionController.plannerSelectionAllowed(idle: idle, switchAvailable: true,
                                                                  lesson: nil, resuming: resume))
            #expect(LiveSessionController.plannerSelectionAllowed(idle: idle, switchAvailable: true,
                                                                 lesson: nil, resuming: nil))
            #expect(LiveSessionController.plannerSelectionAllowed(idle: idle, switchAvailable: false,
                                                                 lesson: nil, resuming: nil) == idle)
        }
    }

    @Test func typedHandoffOnlyAcceptsTheRequestWhileWaiting() {
        for request in ["Actually, you do it.", "  Pip, actually you do it! "] {
            #expect(PhotoshopLesson.acceptsTypedHandoff(request, waitingForClick: true))
            #expect(!PhotoshopLesson.acceptsTypedHandoff(request, waitingForClick: false))
        }
        for unrelated in ["", "Remove Background", "Actually, you do it and save", "Don't actually, you do it."] {
            #expect(!PhotoshopLesson.acceptsTypedHandoff(unrelated, waitingForClick: true))
        }
    }

    @Test func typedHandoffRespectsAdaptiveEligibility() {
        func accepts(_ workflow: LessonWorkflow, _ mode: BrainExecutionMode = .drive,
                     consent: Bool = true, granted: Bool = true) -> Bool {
            let eligible = PhotoshopLesson.canOfferHandoff(workflow, mode: mode, consent: consent, granted: granted)
            return PhotoshopLesson.acceptsTypedHandoff("Actually, you do it", waitingForClick: eligible)
        }
        #expect(accepts(.photoshop, .guide))
        #expect(accepts(.showSidebar))
        #expect(!accepts(.showWorkspace))
        #expect(!accepts(.showSidebar, .guide))
        #expect(!accepts(.showSidebar, consent: false))
        #expect(!accepts(.showSidebar, granted: false))
    }

    @Test func onlyVerifiedCompletionCanProceedWithoutAnOverlayCue() throws {
        for step in [LessonStep.properties, .quickActions, .removeBackground, .completed] {
            let current = try sample(step, 1)
            #expect(current.canContinue(cueShown: true))
            #expect(current.canContinue(cueShown: false) == (step == .completed))
        }
    }

    @Test func onlyAFreshlyCheckedGuideHandoffCanOfferSwitch() throws {
        var lesson = PhotoshopLesson(id: id)
        let first = try sample(.quickActions, 1)
        let fresh = try sample(.quickActions, 2)
        let waiting = try update(.quickActions)
        let permission = try JSONDecoder().decode(LessonEvent.Update.self, from: Data("""
        {"lesson_id":"\(id)","step":"quick_actions","status":"blocked","switch_required":true}
        """.utf8))
        let began = lesson.observe(first) && lesson.accept(waiting) && lesson.handoff()
        try #require(began)
        #expect(!lesson.canSwitchToDrive(permission, mode: .guide))
        let observed = lesson.observe(fresh)
        try #require(observed)
        #expect(lesson.canSwitchToDrive(permission, mode: .guide))
        #expect(!lesson.canSwitchToDrive(waiting, mode: .guide))
        #expect(!lesson.canSwitchToDrive(permission, mode: .drive))
        #expect(!lesson.canSwitchToDrive(permission, mode: .background))
    }

    @Test func clickThenNewEvidenceForEachStep() throws {
        var lesson = PhotoshopLesson(id: id)
        #expect(try lesson.observe(sample(.completed, 1)) == false)
        for (index, step) in [LessonStep.properties, .quickActions, .removeBackground, .completed].enumerated() {
            let current = try sample(step, UInt64(index + 1))
            try #require(lesson.observe(current) == true)
            let event = try update(step)
            try #require(lesson.accept(event) == true)
            if step == .completed { break }
            #expect(lesson.click(window: 5, point: .zero) == false)
            #expect(lesson.click(window: 6, point: current.frame.origin) == false)
            #expect(try lesson.observe(sample(step.next!, 20)) == false)
            try #require(lesson.click(window: 5, point: current.frame.origin) == true)
            #expect(lesson.click(window: 5, point: current.frame.origin) == false)
            #expect(try lesson.observe(sample(step.next!, current.generation)) == false)
            #expect(try lesson.observe(sample(step.next!, 30, document: "other")) == false)
            #expect(try lesson.observe(sample(step.next!, 30, window: 8)) == false)
            #expect(try lesson.observe(sample(step.next!, 30, scopeID: UUID())) == false)
            #expect(try lesson.observe(sample(step, 30)) == false)
            #expect(lesson.handoff() == false)
        }
        #expect(lesson.sample?.step == .completed)
    }

    @Test func staleOrUnverifiedStatusAndAmbiguousTargetsCannotComplete() throws {
        let status = AXElementSnapshot(ref: 3, role: "AXStaticText", label: "Background Removed",
                                       frame: [10,20,80,35], enabled: false)
        let button = try sample(.removeBackground, 1).control
        for elements in [[status], [status, button], [button, button], [status, status]] {
            let value = LessonSample(scope: scope, document: "a", binding: .init(captureGeneration: 2, windowID: 5),
                                     elements: elements, statusVerified: elements.count > 1)
            #expect(value == nil)
        }
        let old = try sample(.quickActions, 1)
        #expect(try sample(.quickActions, 1, scopeID: UUID()).matchesAfterSwitch(old))
        #expect(try !sample(.quickActions, 2).matchesAfterSwitch(old))
        #expect(try !sample(.properties, 1, scopeID: UUID()).matchesAfterSwitch(old))
        #expect(try !sample(.quickActions, 1, document: "other", scopeID: UUID()).matchesAfterSwitch(old))
        #expect(try !sample(.quickActions, 1, x: 50, scopeID: UUID()).matchesAfterSwitch(old))
    }

    @Test func handoffRequiresExactReviewAndNewScanThenConsumesOnce() throws {
        var lesson = PhotoshopLesson(id: id)
        let quick = try sample(.quickActions, 1)
        let waiting = try update(.quickActions)
        try #require(lesson.observe(quick) == true)
        try #require(lesson.accept(waiting) == true)
        try #require(lesson.handoff() == true)
        #expect(try lesson.observe(sample(.removeBackground, 2)) == false)
        try #require(try lesson.observe(sample(.quickActions, 2)) == true)
        let nonce = String(repeating: "a", count: 32)
        let fields = """
        "cmd_id":"review-\(nonce)","kind":"lesson_press","element":3,
        "args":{"value":"\(nonce)","target":"Quick Actions","expect":"Remove Background"}
        """
        let json = """
        {"type":"lesson.approval","data":{"lesson_id":"\(id)","review_id":"\(nonce)",
        "scope_id":"\(scope)","lesson_document_id":"doc","window_id":5,"target_app":"com.adobe.Photoshop",
        "label":"Quick Actions","command":{\(fields)}}}
        """
        guard case .lesson(.approval(let review)) = BrainServerEvent.parse(jsonString: json) else {
            Issue.record("Expected a lesson review")
            return
        }
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data("""
        {\(fields),"action_proof":"fixture","permit":{"permit_id":"test","session_id":"abc","cmd_id":"review-\(nonce)",
        "target_app":"com.adobe.Photoshop","frame_seq":0,"issued_at":1,"expires_at":2,"signature":"fixture"}}
        """.utf8))
        let now = ContinuousClock.now
        #expect(lesson.consume(action) == false)
        try #require(lesson.offer(review, now: now) == true)
        #expect(lesson.approve(review, now: now + .seconds(31)) == false)
        try #require(lesson.approve(review) == true)
        #expect(lesson.consume(action) == false)
        #expect(try lesson.observe(sample(.quickActions, 2), revalidate: true) == false)
        #expect(try lesson.observe(sample(.quickActions, 3, x: 30), revalidate: true) == false)
        try #require(try lesson.observe(sample(.quickActions, 3), revalidate: true) == true)
        #expect(lesson.consume(review.command) == false)
        try #require(lesson.consume(action) == true)
        #expect(lesson.consume(action) == false)
        #expect(try lesson.observe(sample(.quickActions, 4)) == false)
        try #require(try lesson.observe(sample(.removeBackground, 4)) == true)
        #expect(lesson.phase == .verified)
    }
}

extension PhotoshopLessonTests {
    @Test func changedControlCannotRenewOrCrossGuideHandoff() throws {
        let original = try sample(.quickActions, 1)
        let update = try update(.quickActions)
        #expect(!original.liveControlsMatch { _ in nil })
        #expect(!original.liveControlsMatch { _ in original.frame.offsetBy(dx: 1, dy: 0) })
        for changed in try [sample(.quickActions, 2, x: 11), sample(.properties, 2),
                            sample(.quickActions, 2, window: 6), sample(.quickActions, 2, document: "other")] {
            var lesson = PhotoshopLesson(id: id)
            try #require(lesson.observe(original) == true)
            try #require(lesson.accept(update) == true)
            #expect(lesson.refresh(changed) == false)
            try #require(lesson.handoff() == true)
            #expect(lesson.observe(changed) == false)
            #expect(lesson.phase == .requested)
        }
    }
}
