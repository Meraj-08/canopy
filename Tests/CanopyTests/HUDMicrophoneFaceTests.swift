import AppKit
import SwiftUI
import Testing
@testable import Canopy
@testable import CanopyOverlay

@MainActor
struct HUDMicrophoneFaceTests {
    @Test func visibleHUDRespondsToLiveLevelsWhileThePassiveFaceIsHidden() throws {
        let overlay = OverlayRenderState()
        overlay.showsCompanion = false
        overlay.companion.transition(to: .listening)

        func render(reduceMotion: Bool = false) throws -> Set<Int> {
            let activity = HUDActivity.resolve(companion: overlay.companion, liveMic: true,
                                               reduceMotion: reduceMotion)
            let renderer = ImageRenderer(content: ZStack {
                OverlayRootView(state: overlay)
                CanopyHUDCloud(activity: activity, animatesPoses: true,
                               liveMicrophoneLevel: overlay.companion.audioLevel)
            }
            .frame(width: 72, height: 57)
            .environment(\._accessibilityReduceMotion, reduceMotion))
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            var ink: Set<Int> = []
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          pixel.alphaComponent > 0.8, pixel.redComponent < 0.55,
                          pixel.greenComponent < 0.55, pixel.blueComponent < 0.55 else { continue }
                    ink.insert(y * bitmap.pixelsWide + x)
                }
            }
            return ink
        }

        let rest = try render()
        #expect(!rest.isEmpty)
        overlay.companion.updateAudioLevel(0.08)
        #expect(try render() == rest)
        overlay.companion.updateAudioLevel(0.24)
        let soft = try render()
        overlay.companion.updateAudioLevel(0.9)
        let loud = try render()
        #expect(soft != rest && loud != soft)
        #expect(try render(reduceMotion: true) == rest)
        #expect(HUDActivity.resolve(companion: overlay.companion, liveMic: false) == .idle)
        overlay.companion.transition(to: .stopped)
        overlay.companion.updateAudioLevel(1)
        #expect(overlay.companion.audioLevel == 0)
        overlay.companion.transition(to: .listening)
        #expect(try render() == rest)
    }
}
