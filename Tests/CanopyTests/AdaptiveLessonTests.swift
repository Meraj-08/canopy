import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

struct AdaptiveLessonTests {
    private let id = UUID()
    private let scope = UUID()
    private let finder = "com.apple.finder"

    private func button(_ step: LessonStep, ref: Int, x: Double, enabled: Bool = true,
                        focused: Bool = false) -> AXElementSnapshot {
        AXElementSnapshot(ref: ref, role: "AXButton", label: step.label,
                          frame: [x, 30, 40, 25], enabled: enabled, focused: focused)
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
        try #require(lesson.observe(start) == true)
        #expect(try lesson.accept(update("waiting_user", ref: 2)) == false)
        #expect(try lesson.accept(update("waiting_user", ref: 1, workflow: .showToolbar)) == false)
        try #require(try lesson.accept(update("waiting_user", ref: 1)) == true)
        #expect(lesson.handoff() == false)
        #expect(lesson.click(window: 7, point: CGPoint(x: 110, y: 40)) == false)
        try #require(lesson.click(window: 8, point: CGPoint(x: 110, y: 40)) == true)

        let stale = try #require(sample([toolbar, hideSidebar]))
        let wrongWindow = try #require(sample([toolbar, hideSidebar], generation: 2, window: 9))
        let wrongEffect = try #require(sample([hideToolbar, sidebar], generation: 2))
        let next = try #require(sample([toolbar, hideSidebar], generation: 2))
        #expect(lesson.observe(stale) == false)
        #expect(lesson.observe(wrongWindow) == false)
        #expect(lesson.observe(wrongEffect) == false)
        try #require(lesson.observe(next) == true)
        try #require(try lesson.accept(update("waiting_user", ref: 1)) == true)
        try #require(lesson.click(window: 8, point: CGPoint(x: 25, y: 40)) == true)
        let verified = try #require(sample([hideToolbar, hideSidebar], generation: 3))
        try #require(lesson.observe(verified) == true)
        #expect(try lesson.accept(update("completed")) == true)
    }

    @Test func bothWorkspaceControlsMustRemainLiveEvenWhenOnlyOneIsHighlighted() throws {
        let toolbar = button(.hideToolbar, ref: 3, x: 20)
        let sidebar = button(.showSidebar, ref: 2, x: 100)
        let next = try #require(sample([toolbar, sidebar]))
        #expect(next.control == sidebar)
        #expect(next.evidenceControls == [toolbar, sidebar])
        let sidebarFrame = LessonSample.frame(of: sidebar)
        #expect(!next.liveControlsMatch { $0 == sidebar.ref ? sidebarFrame : nil })

        let hiddenSidebar = button(.hideSidebar, ref: 4, x: 100)
        let completed = try #require(sample([toolbar, hiddenSidebar], generation: 2))
        #expect(completed.step == .completed)
        let toolbarFrame = LessonSample.frame(of: toolbar)
        #expect(completed.liveControlsMatch { $0 == toolbar.ref ? toolbarFrame : sidebarFrame })
        #expect(!completed.liveControlsMatch { $0 == toolbar.ref ? toolbarFrame.offsetBy(dx: 1, dy: 0) : sidebarFrame })
        #expect(!completed.liveControlsMatch { $0 == hiddenSidebar.ref ? sidebarFrame : nil })
    }

    @Test func pausesAndReanchorsWithoutClaimingCompletion() throws {
        let toolbar = button(.showToolbar, ref: 1, x: 20)
        let sidebar = button(.showSidebar, ref: 2, x: 100)
        let first = try #require(sample([toolbar, sidebar]))
        var lesson = PhotoshopLesson(id: id, workflow: .showWorkspace)
        try #require(lesson.observe(first) == true)
        try #require(try lesson.accept(update("waiting_user", ref: 1)) == true)
        try #require(try lesson.pause(update("paused")) == true)
        #expect(lesson.click(window: 8, point: CGPoint(x: 25, y: 40)) == false)
        let hidden = button(.hideToolbar, ref: 3, x: 20)
        let complete = try #require(sample([hidden, button(.hideSidebar, ref: 4, x: 100)], generation: 2))
        #expect(lesson.observe(complete) == false)
        let partial = try #require(sample([hidden, sidebar], generation: 2))
        try #require(lesson.observe(partial) == true)
        try #require(try lesson.accept(update("waiting_user", ref: 2)) == true)
        let backward = try #require(sample([toolbar, sidebar], generation: 3))
        try #require(lesson.recheck(backward) == true)
        try #require(lesson.observe(backward) == true)
        #expect(try lesson.accept(update("waiting_user", ref: 1)) == true)
    }

    @Test func rejectsAmbiguousDisabledAndWrongAppControls() {
        let toolbar = button(.showToolbar, ref: 1, x: 20)
        let sidebar = button(.showSidebar, ref: 2, x: 100)
        #expect(sample([toolbar, sidebar, button(.hideSidebar, ref: 3, x: 140)]) == nil)
        #expect(sample([toolbar, sidebar, sidebar]) == nil)
        #expect(sample([toolbar, button(.showSidebar, ref: 2, x: 100, enabled: false)]) == nil)
        #expect(sample([toolbar, sidebar], bundle: "com.apple.TextEdit") == nil)
    }

    @Test func manualWorkspaceRetainsCueAcrossKeyboardFocusChangesOnly() throws {
        let toolbar = button(.showToolbar, ref: 1, x: 20)
        let sidebar = button(.showSidebar, ref: 2, x: 100)
        let first = try #require(sample([toolbar, sidebar]))
        var lesson = PhotoshopLesson(id: id, workflow: .showWorkspace)
        try #require(lesson.observe(first) == true)
        try #require(try lesson.accept(update("waiting_user", ref: 1)) == true)
        let focused = try #require(sample([button(.showToolbar, ref: 1, x: 20, focused: true), sidebar], generation: 2))
        try #require(lesson.refresh(focused) == true)
        let switched = try #require(sample([toolbar, button(.showSidebar, ref: 2, x: 100, focused: true)], generation: 3))
        try #require(lesson.refresh(switched) == true)
        #expect(lesson.handoff() == false)
        for changed in [button(.showSidebar, ref: 2, x: 101), button(.showSidebar, ref: 3, x: 100),
                        button(.hideSidebar, ref: 2, x: 100)] {
            let fresh = try #require(sample([toolbar, changed], generation: 4))
            #expect(lesson.refresh(fresh) == false)
        }
        #expect(sample([toolbar], generation: 4) == nil)
    }

    @Test func movedControlRequiresBrainRecheckBeforeHandoff() throws {
        func sidebar(_ ref: Int, x: Double, generation: UInt64, focused: Bool = false) throws -> LessonSample {
            try #require(LessonSample(scope: scope, document: "opaque",
                binding: .init(captureGeneration: generation, windowID: 8),
                elements: [button(.showSidebar, ref: ref, x: x, focused: focused)], statusVerified: false,
                workflow: .showSidebar, bundle: finder))
        }
        for (ref, x) in [(7, 120.0), (9, 100.0)] {
            var lesson = PhotoshopLesson(id: id, workflow: .showSidebar)
            let first = try sidebar(7, x: 100, generation: 1)
            let same = try sidebar(7, x: 100, generation: 2)
            let moved = try sidebar(ref, x: x, generation: 3)
            let checked = try sidebar(ref, x: x, generation: 4)
            try #require(lesson.observe(first) == true)
            try #require(try lesson.accept(update("waiting_user", ref: 7, workflow: .showSidebar)) == true)
            let focused = try sidebar(7, x: 100, generation: 2, focused: true)
            #expect(lesson.refresh(focused) == false)
            #expect(lesson.recheck(same) == false)
            try #require(lesson.refresh(same) == true)
            #expect(lesson.refresh(moved) == false)
            try #require(lesson.recheck(moved) == true)
            #expect(lesson.handoff() == false)
            try #require(lesson.observe(checked) == true)
            #expect(lesson.handoff() == false)
            try #require(try lesson.accept(update("waiting_user", ref: ref, workflow: .showSidebar)) == true)
            try #require(lesson.handoff() == true)
            #expect(try lesson.observe(sidebar(ref, x: x + 1, generation: 5)) == false)
            #expect(try lesson.observe(sidebar(ref, x: x, generation: 6)) == true)
        }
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
        try #require(try lesson.observe(sidebar([opening], generation: 1)) == true)
        try #require(try lesson.accept(update("waiting_user", ref: 7, workflow: .showSidebar)) == true)
        #expect(lesson.offer(review) == false)
        try #require(lesson.handoff() == true)
        try #require(try lesson.observe(sidebar([opening], generation: 2)) == true)
        let switchRequest = try update("blocked", workflow: .showSidebar)
        #expect(lesson.canSwitchToDrive(switchRequest, mode: .guide) == false)
        let now = ContinuousClock.now
        try #require(lesson.offer(review, now: now) == true)
        #expect(lesson.approve(review, now: now + .seconds(31)) == false)
        try #require(lesson.approve(review, now: now) == true)
        #expect(lesson.consume(signed, now: now) == false)
        #expect(try lesson.observe(sidebar([opening], generation: 2), revalidate: true) == false)
        #expect(try lesson.observe(sidebar([opening], generation: 3, window: 9), revalidate: true) == false)
        try #require(try lesson.observe(sidebar([opening], generation: 3), revalidate: true) == true)
        #expect(lesson.consume(review.command, now: now) == false)
        try #require(lesson.consume(signed, now: now) == true)
        #expect(lesson.consume(signed, now: now) == false)
        #expect(try lesson.observe(sidebar([opening], generation: 4)) == false)
        try #require(try lesson.observe(sidebar([closing], generation: 4)) == true)
        #expect(try lesson.accept(update("completed", workflow: .showSidebar)) == true)
    }

    @Test func nativeParserBindsWorkflowToSupportedApp() {
        func start(_ bundle: String, mode: String = "guide", handoff: Bool = false) -> BrainServerEvent? {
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
