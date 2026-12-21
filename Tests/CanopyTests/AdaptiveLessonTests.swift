import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

struct AdaptiveLessonTests {
    private let id = UUID()
    private let scope = UUID()
    private let finder = "com.apple.finder"

    private func button(_ step: LessonStep, ref: Int, x: Double, enabled: Bool = true) -> AXElementSnapshot {
        AXElementSnapshot(ref: ref, role: "AXButton", label: step.label,
                          frame: [x, 30, 40, 25], enabled: enabled)
    }

    private func sample(_ controls: [AXElementSnapshot], generation: UInt64 = 1,
                        window: UInt32 = 8, bundle: String? = nil) -> LessonSample? {
        LessonSample(scope: scope, document: "opaque", binding: .init(captureGeneration: generation, windowID: window),
                     elements: controls, statusVerified: false, workflow: .showWorkspace, bundle: bundle ?? finder)
    }

    private func update(_ status: String, ref: Int? = nil, workflow: LessonWorkflow = .showWorkspace) throws -> LessonEvent.Update {
        let data = try JSONSerialization.data(withJSONObject: [
            "lesson_id": id.uuidString, "workflow": workflow.rawValue, "status": status,
            "step": status == "completed" ? "completed" : "adaptive", "ref": ref.map { $0 as Any } ?? NSNull()
        ])
        return try JSONDecoder().decode(LessonEvent.Update.self, from: data)
    }

    @Test func followsTwoControlsInEitherOrderWithoutGrantingHandoff() throws {
        let toolbar = button(.showToolbar, ref: 1, x: 20)
        let sidebar = button(.showSidebar, ref: 2, x: 100)
        let hideToolbar = button(.hideToolbar, ref: 3, x: 20)
        let hideSidebar = button(.hideSidebar, ref: 4, x: 100)
        let start = try #require(sample([toolbar, sidebar]))
        #expect(start.control == toolbar)

        var lesson = PhotoshopLesson(id: id, workflow: .showWorkspace)
        try #require(lesson.observe(start))
        #expect(try !lesson.accept(update("waiting_user", ref: 2)))
        #expect(try !lesson.accept(update("waiting_user", ref: 1, workflow: .showToolbar)))
        try #require(try lesson.accept(update("waiting_user", ref: 1)))
        #expect(!lesson.handoff())
        #expect(!lesson.click(window: 7, point: CGPoint(x: 110, y: 40)))
        try #require(lesson.click(window: 8, point: CGPoint(x: 110, y: 40)))

        let stale = try #require(sample([toolbar, hideSidebar]))
        let wrongWindow = try #require(sample([toolbar, hideSidebar], generation: 2, window: 9))
        let wrongEffect = try #require(sample([hideToolbar, sidebar], generation: 2))
        let next = try #require(sample([toolbar, hideSidebar], generation: 2))
        #expect(!lesson.observe(stale))
        #expect(!lesson.observe(wrongWindow))
        #expect(!lesson.observe(wrongEffect))
        try #require(lesson.observe(next))
        try #require(try lesson.accept(update("waiting_user", ref: 1)))
        try #require(lesson.click(window: 8, point: CGPoint(x: 25, y: 40)))
        let verified = try #require(sample([hideToolbar, hideSidebar], generation: 3))
        try #require(lesson.observe(verified))
        #expect(try lesson.accept(update("completed")))
    }

    @Test func pausesAndReanchorsWithoutClaimingCompletion() throws {
        let toolbar = button(.showToolbar, ref: 1, x: 20)
        let sidebar = button(.showSidebar, ref: 2, x: 100)
        let first = try #require(sample([toolbar, sidebar]))
        var lesson = PhotoshopLesson(id: id, workflow: .showWorkspace)
        try #require(lesson.observe(first))
        try #require(try lesson.accept(update("waiting_user", ref: 1)))
        try #require(try lesson.pause(update("paused")))
        #expect(!lesson.click(window: 8, point: CGPoint(x: 25, y: 40)))
        let hidden = button(.hideToolbar, ref: 3, x: 20)
        let complete = try #require(sample([hidden, button(.hideSidebar, ref: 4, x: 100)], generation: 2))
        #expect(!lesson.observe(complete))
        let partial = try #require(sample([hidden, sidebar], generation: 2))
        try #require(lesson.observe(partial))
        try #require(try lesson.accept(update("waiting_user", ref: 2)))
        let backward = try #require(sample([toolbar, sidebar], generation: 3))
        try #require(lesson.recheck(backward))
        try #require(lesson.observe(backward))
        #expect(try lesson.accept(update("waiting_user", ref: 1)))
    }

    @Test func rejectsAmbiguousDisabledAndWrongAppControls() {
        let toolbar = button(.showToolbar, ref: 1, x: 20)
        let sidebar = button(.showSidebar, ref: 2, x: 100)
        #expect(sample([toolbar, sidebar, button(.hideSidebar, ref: 3, x: 140)]) == nil)
        #expect(sample([toolbar, sidebar, sidebar]) == nil)
        #expect(sample([toolbar, button(.showSidebar, ref: 2, x: 100, enabled: false)]) == nil)
        #expect(sample([toolbar, sidebar], bundle: "com.apple.TextEdit") == nil)
    }

    @Test func existingDriveHandoffRequiresOneFreshReviewedPressAndInverse() throws {
        let opening = button(.showSidebar, ref: 7, x: 100)
        let closing = button(.hideSidebar, ref: 8, x: 100)
        let nonce = String(repeating: "c", count: 32)
        func sidebar(_ controls: [AXElementSnapshot], generation: UInt64, window: UInt32 = 8) throws -> LessonSample {
            try #require(LessonSample(scope: scope, document: "opaque",
                binding: .init(captureGeneration: generation, windowID: window),
                elements: controls, statusVerified: false, workflow: .showSidebar, bundle: finder))
        }
        let fields = """
        "cmd_id":"review-\(nonce)","kind":"lesson_press","element":7,
        "args":{"target":"Show Sidebar","expect":"Hide Sidebar","value":"\(nonce)"}
        """
        let json = """
        {"type":"lesson.approval","data":{"lesson_id":"\(id)","review_id":"\(nonce)",
        "target_app":"\(finder)","window_id":8,"scope_id":"\(scope)","lesson_document_id":"opaque",
        "label":"Show Sidebar","command":{\(fields)}}}
        """
        guard case .lesson(.approval(let review)) = BrainServerEvent.parse(jsonString: json) else {
            Issue.record("Expected a review for the exact control")
            return
        }
        let signed = try JSONDecoder().decode(DesktopAction.self, from: Data("""
        {\(fields),"action_proof":"fixture","permit":{"permit_id":"p","session_id":"fixture",
        "cmd_id":"review-\(nonce)","target_app":"\(finder)","frame_seq":0,"issued_at":1,"expires_at":2,"signature":"fixture"}}
        """.utf8))
        var lesson = PhotoshopLesson(id: id, workflow: .showSidebar)
        try #require(try lesson.observe(sidebar([opening], generation: 1)))
        try #require(try lesson.accept(update("waiting_user", ref: 7, workflow: .showSidebar)))
        #expect(!lesson.offer(review))
        try #require(lesson.handoff())
        try #require(try lesson.observe(sidebar([opening], generation: 2)))
        let switchRequest = try update("blocked", workflow: .showSidebar)
        #expect(!lesson.canSwitchToDrive(switchRequest, mode: .guide))
        let now = ContinuousClock.now
        try #require(lesson.offer(review, now: now))
        #expect(!lesson.approve(review, now: now + .seconds(31)))
        try #require(lesson.approve(review, now: now))
        #expect(!lesson.consume(signed, now: now))
        #expect(try !lesson.observe(sidebar([opening], generation: 2), revalidate: true))
        #expect(try !lesson.observe(sidebar([opening], generation: 3, window: 9), revalidate: true))
        try #require(try lesson.observe(sidebar([opening], generation: 3), revalidate: true))
        #expect(!lesson.consume(review.command, now: now))
        try #require(lesson.consume(signed, now: now))
        #expect(!lesson.consume(signed, now: now))
        #expect(try !lesson.observe(sidebar([opening], generation: 4)))
        try #require(try lesson.observe(sidebar([closing], generation: 4)))
        #expect(try lesson.accept(update("completed", workflow: .showSidebar)))
    }

    @Test func nativeParserBindsWorkflowToSupportedApp() {
        func start(_ bundle: String, mode: String = "guide", handoff: Bool = false) -> BrainServerEvent {
            BrainServerEvent.parse(jsonString: """
            {"type":"task.started","data":{"lesson_id":"\(id)","workflow":"show_sidebar","mode":"\(mode)",
            "target_app":"\(bundle)","origin":"typed","handoff":\(handoff)}}
            """)
        }
        guard case .lesson(.started(let event)) = start("com.apple.Safari") else {
            Issue.record("Expected adaptive Safari start")
            return
        }
        #expect(event.workflow == .showSidebar)
        if case .lesson = start("com.apple.TextEdit") { Issue.record("Accepted unsupported app") }
        if case .lesson = start("com.apple.Safari", handoff: true) { Issue.record("Accepted Guide handoff") }
        if case .lesson = start("com.apple.Safari", mode: "background", handoff: true) {
            Issue.record("Accepted Background handoff")
        }
        guard case .lesson(.started) = start("com.apple.Safari", mode: "drive", handoff: true) else {
            Issue.record("Expected Drive's reviewed handoff start")
            return
        }
    }
}
