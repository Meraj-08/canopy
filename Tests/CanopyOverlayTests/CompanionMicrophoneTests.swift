import AppKit
import SwiftUI
import Testing
@testable import CanopyOverlay

@MainActor
struct CompanionMicrophoneTests {
    @Test func levelIngressDrivesTheFloatingFaceAndKeepsTheListeningCaptionStable() throws {
        let panel = CompanionTestPanel()
        let frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        let controller = OverlayWindowController(
            target: { nil }, invalidateGuidance: {},
            displays: { [.init(id: 1, frame: frame, visibleFrame: frame, safeTop: 0)] },
            panel: panel, schedule: { _, _ in Task {} }
        )
        controller.show(on: nil)
        let state = try #require(panel.state)
        var model = CompanionModel()
        model.transition(to: .listening, text: "Local microphone")

        func publish(_ level: Double) {
            model.updateAudioLevel(level)
            controller.update(annotations: [], companion: model)
        }
        func faceInk(reduceMotion: Bool = false) throws -> Set<Int> {
            let renderer = ImageRenderer(content: OverlayRootView(state: state)
                .frame(width: frame.width, height: frame.height)
                .environment(\._accessibilityReduceMotion, reduceMotion))
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            // Track the dark eyes and mouth inside the central cloud, away from
            // the translucent shadow and material in the status capsule.
            var ink: Set<Int> = []
            for y in 56..<90 {
                for x in (bitmap.pixelsWide / 2 - 22)..<(bitmap.pixelsWide / 2 + 22) {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          color.alphaComponent > 0.9, color.redComponent < 0.4 else { continue }
                    ink.insert(y * bitmap.pixelsWide + x)
                }
            }
            return ink
        }

        publish(0)
        let quiet = try faceInk()
        #expect(!quiet.isEmpty)
        let caption = state.pipCaption
        #expect(caption.state == .listening)
        #expect(caption.accessibilityLabel.contains("Local microphone"))
        publish(0.08)
        #expect(try faceInk() == quiet)

        publish(0.24)
        let soft = try faceInk()
        #expect(soft != quiet)
        publish(0.9)
        let loud = try faceInk()
        #expect(loud != soft)
        #expect(state.pipCaption == caption && state.companion.badge == "Listening…")
        #expect(try faceInk(reduceMotion: true) == quiet)

        publish(0)
        #expect(try faceInk() == quiet)

        publish(0.9)
        controller.stopAndClear(autoHide: false)
        #expect(state.companion.audioLevel == 0 && state.pipCaption.state == .stopped)
        #expect(try faceInk() != loud)
        model.transition(to: .stopped)
        publish(0.95)
        #expect(state.companion.audioLevel == 0 && state.pipCaption.state == .stopped)
        model.transition(to: .listening)
        controller.update(annotations: [], companion: model)
        #expect(try faceInk() == quiet)
    }

    @Test func onlyTheLatestListeningLevelAffectsThePose() {
        var model = CompanionModel()
        model.transition(to: .listening)
        model.updateAudioLevel(0.9)
        model.updateAudioLevel(0.07)
        #expect(CompanionFacePose(model: model, reduceMotion: false).strength == 0.07)
        model.updateAudioLevel(0.04)
        #expect(CompanionFacePose(model: model, reduceMotion: false).expression == .listening)
        model.updateAudioLevel(0.07)
        #expect(CompanionFacePose(model: model, reduceMotion: false).strength == 0)

        for level in [Double.nan, .infinity, -.infinity, -1] {
            model.updateAudioLevel(0.9)
            model.updateAudioLevel(level)
            #expect(model.audioLevel == 0)
            #expect(CompanionFacePose(model: model, reduceMotion: false).expression == .listening)
        }
        model.updateAudioLevel(2)
        #expect(CompanionFacePose(model: model, reduceMotion: false).strength == 1)
        model.reduceMotion = true
        #expect(CompanionFacePose(model: model, reduceMotion: false).strength == 0)
        model.reduceMotion = false
        model.displayVoiceFeedback("Synthetic clarification")
        let feedback = CompanionFacePose(model: model, reduceMotion: false)
        #expect(feedback.expression == .reply && feedback.strength == 0)

        for state in CompanionState.allCases where state != .listening {
            model.transition(to: .listening)
            model.updateAudioLevel(0.9)
            model.state = state
            model.updateAudioLevel(0.9)
            #expect(model.audioLevel == 0)
            #expect(CompanionFacePose(model: model, reduceMotion: false).strength == 0)
            model.state = .listening
            #expect(CompanionFacePose(model: model, reduceMotion: false).strength == 0)
        }
    }
}

@MainActor
private final class CompanionTestPanel: OverlayPanel {
    var visible = false
    var state: OverlayRenderState?

    func present(frame: CGRect, orderFront: Bool, state: OverlayRenderState) {
        self.state = state
        visible = true
    }

    func hide() { visible = false }
    func close() { hide() }
}
