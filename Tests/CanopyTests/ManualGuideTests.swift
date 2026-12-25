import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

struct ManualGuideTests {
    private let scope = UUID()
    private let id = UUID()
    private let powerpoint = "com.microsoft.Powerpoint"
    private let keynote = "com.apple.iWork.Keynote"
    private let safari = "com.apple.Safari"

    private func control(_ label: String, role: String = "AXButton", ref: Int = 1,
                         focused: Bool = false, secure: Bool = false) -> AXElementSnapshot {
        .init(ref: ref, role: role, label: label, frame: [5, 5, 80, 40], focused: focused, secure: secure)
    }

    private func sample(_ controls: [AXElementSnapshot], _ generation: UInt64,
                        workflow: LessonWorkflow = .slideTextBox, bundle: String? = nil,
                        window: UInt32 = 12) -> LessonSample? {
        LessonSample(scope: scope, document: "fixture", binding: .init(captureGeneration: generation, windowID: window),
                     elements: controls, statusVerified: false, workflow: workflow, bundle: bundle ?? powerpoint)
    }

    private func update(_ workflow: LessonWorkflow, ref: Int? = nil) throws -> LessonEvent.Update {
        let data = try JSONSerialization.data(withJSONObject: [
            "lesson_id": id.uuidString, "workflow": workflow.rawValue,
            "step": ref == nil ? "completed" : "adaptive",
            "status": ref == nil ? "completed" : "waiting_user", "ref": ref.map { $0 as Any } ?? NSNull()
        ])
        return try JSONDecoder().decode(LessonEvent.Update.self, from: data)
    }

    @Test func slideCuesRequireFreshInOrderReadback() throws {
        let editor = control("Text Box", role: "AXTextArea", focused: true)
        for (bundle, first, next) in [(powerpoint, "Insert", "Text Box"), (keynote, "Text", "")] {
            var lesson = PhotoshopLesson(id: id, workflow: .slideTextBox)
            let opening = try #require(sample([control(first)], 1, bundle: bundle))
            try #require(lesson.observe(opening) == true)
            try #require(lesson.accept(try update(.slideTextBox, ref: 1)) == true)
            #expect(lesson.handoff() == false)
            try #require(lesson.click(window: 12, point: CGPoint(x: 10, y: 10)) == true)
            if !next.isEmpty {
                let skipped = try #require(sample([editor], 2, bundle: bundle))
                let textBox = try #require(sample([control(next)], 2, bundle: bundle))
                #expect(lesson.observe(skipped) == false)
                try #require(lesson.observe(textBox) == true)
                try #require(lesson.accept(try update(.slideTextBox, ref: 1)) == true)
                try #require(lesson.click(window: 12, point: CGPoint(x: 10, y: 10)) == true)
            }
            let otherWindow = try #require(sample([editor], 3, bundle: bundle, window: 13))
            let finished = try #require(sample([editor], 3, bundle: bundle))
            #expect(lesson.observe(otherWindow) == false)
            try #require(lesson.observe(finished) == true)
            #expect(try lesson.accept(update(.slideTextBox)) == true)
        }
    }

    @Test func formChecksFocusOnSameLabeledField() throws {
        func field(_ name: String, focused: Bool = false, secure: Bool = false) -> AXElementSnapshot {
            control(name, role: "AXTextField", focused: focused, secure: secure)
        }
        func form(_ controls: [AXElementSnapshot], _ generation: UInt64) -> LessonSample? {
            sample(controls, generation, workflow: .formField, bundle: safari)
        }
        #expect(form([field("Project code"), field("Other")], 1) == nil)
        #expect(form([field("Project code", secure: true)], 1) == nil)
        var lesson = PhotoshopLesson(id: id, workflow: .formField)
        let alreadyFocused = try #require(form([field("Project code", focused: true)], 1))
        let opening = try #require(form([field("Project code")], 1))
        #expect(lesson.observe(alreadyFocused) == false)
        try #require(lesson.observe(opening) == true)
        try #require(lesson.accept(try update(.formField, ref: 1)) == true)
        #expect(lesson.handoff() == false)
        try #require(lesson.click(window: 12, point: CGPoint(x: 10, y: 10)) == true)
        let wrongField = try #require(form([field("Other", focused: true)], 2))
        let finished = try #require(form([field("Project code", focused: true)], 2))
        #expect(lesson.observe(wrongField) == false)
        #expect(lesson.observe(alreadyFocused) == false)
        try #require(lesson.observe(finished) == true)
        #expect(try lesson.accept(update(.formField)) == true)
    }

    @Test func manualPacksNeverAdmitDriveHandoff() {
        for (workflow, app) in [(LessonWorkflow.slideTextBox, powerpoint), (.formField, safari)] {
            #expect(!PhotoshopLesson.canOfferHandoff(workflow, mode: .drive, consent: true, granted: true))
            let wire = """
            {"type":"task.started","data":{"lesson_id":"\(id)","workflow":"\(workflow.rawValue)",
            "mode":"drive","target_app":"\(app)","origin":"typed","handoff":true}}
            """
            if case .lesson = BrainServerEvent.parse(jsonString: wire) {
                Issue.record("Accepted manual lesson handoff")
            }
        }
    }
}
