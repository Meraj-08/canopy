import CanopyBrainClient
import CanopyOverlay
import SwiftUI
import Testing
@testable import Canopy

@MainActor
final class GuideReplyProbe {
    var trigger: (() -> Void)?
    var expansions = 0
    var expanded = false
    var lines: [String] = []

    var binding: Binding<Bool> {
        Binding(get: { self.expanded }, set: {
            self.expanded = $0
            if $0 { self.expansions += 1 }
        })
    }
}

struct GuideReplyStyle: PrimitiveButtonStyle {
    let probe: GuideReplyProbe

    func makeBody(configuration: Configuration) -> some View {
        probe.trigger = { configuration.trigger() }
        return Button(configuration).buttonStyle(.plain)
    }
}

@MainActor
struct PipGuideZoomTests {
    @Test(arguments: [false, true])
    func zoomedReplyNeedsOneLineWithinBothHeightLimits(full: Bool) throws {
        _ = NSApplication.shared
        let editor = HUDEditor()
        for _ in 0..<4 { editor.textZoom.apply(.larger) }
        let font = editor.textZoom.font(.callout, size: 12)
        let line = NSHostingView(rootView: Text("Ag").font(font).fixedSize()).fittingSize.height
        try #require(line > 16)
        // With a 72pt cap the 99pt row leaves 56pt after cloud and spacing.
        for (cap, row, fallback) in [(54, 0, true), (54, 32, true), (72, 99, true), (72, 32, false)] {
            let size = CGSize(width: 208, height: CGFloat(cap))
            let probe = GuideReplyProbe()
            defer { probe.trigger = nil }
            let content = VStack(spacing: 2) {
                Color.clear.frame(width: 72, height: 57)
                if row > 0 { Color.clear.frame(width: size.width, height: CGFloat(row)).fixedSize() }
                ConversationBubble(text: String(repeating: "Find the route. ", count: 30),
                                   maximumSize: size, previewLines: full ? nil : 3,
                                   readingFullAnswer: full, open: {}, dismiss: {})
                    .pipReadableReply(zoom: editor.textZoom)
            }
            .pipReplyBudget(size)
            .pipReplyFallback {
                PipOverflowReplyButton(expanded: probe.binding).buttonStyle(GuideReplyStyle(probe: probe))
            }
            .fixedSize()
            .pipInput(editor)
            let panel = AssistantPanel.makeHUDPanel()
            let host = AssistantHostingView(rootView: content)
            panel.editor = editor
            host.editor = editor
            panel.contentView = host
            defer { panel.contentView = nil }
            panel.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            try #require(editor.hitRegions.count == 1)
            let region = try #require(editor.hitRegions.first)
            #expect(host.bounds.contains(region) && !panel.isVisible && !panel.isKeyWindow)
            if fallback {
                #expect(region.size == CGSize(width: 36, height: 36), "cap \(cap), row \(row), region \(region)")
                #expect(region.minX >= host.bounds.midX + 36 && region.maxY <= 57)
                let center = CGPoint(x: region.midX, y: region.midY)
                #expect(host.hitTest(host.convert(center, to: host.superview)) != nil)
                probe.trigger?()
                #expect(probe.expanded && probe.expansions == 1)
            } else {
                let viewport = region.height - 38
                #expect(viewport >= line && region.height <= size.height)
                #expect(probe.trigger == nil)
            }
        }
    }

    @Test(arguments: [false, true])
    func reconnectingGuideKeepsDisclosureAndAnswerInPassivePanel(minimumRegion: Bool) throws {
        _ = NSApplication.shared
        let display = CGRect(x: 0, y: 0, width: minimumRegion ? 224 : 500, height: 560)
        let marker = minimumRegion ? CGRect(x: 90, y: 218, width: 44, height: 132)
                                   : CGRect(x: 180, y: 280, width: 56, height: 44)
        let placement = try #require(ConversationBubblePlacement.reply(display: display, visible: display,
            safeTopInset: 0, window: display, reference: marker))
        if minimumRegion { #expect(placement.bubbleSize == CGSize(width: 208, height: 54)) }
        let status = HUDPresentation.resolve(companion: CompanionModel(), running: true,
            liveMic: true, reconnectingMic: true, sharingRequested: true, mode: .guide)
        let title = try #require(status.startupAwareTitle)
        #expect(title == "Guiding · Mic on · Reconnecting · Window capture requested")
        let editor = HUDEditor()
        let id = UUID()
        let text = String(repeating: "Find the marked route. दूसरी पंक्ति ", count: 75)
        let panel = AssistantPanel.makeHUDPanel()
        panel.editor = editor
        let reply = try #require(HUDConversationBubble(id: id, text: text))
        #expect(reply.fullText == text.trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(reply.text.count < reply.fullText.count)

        func measure() throws -> (height: CGFloat, disclosure: CGFloat) {
            let full = editor.expandedReply == id
            let size = placement.bubbleSize(readingFullAnswer: full)
            let probe = GuideReplyProbe()
            defer { probe.trigger = nil }
            let content = VStack(spacing: 2) {
                Color.clear.frame(width: 72, height: 57)
                VStack(spacing: 2) {
                    PipCapturePill(title: title, zoom: editor.textZoom, stopLabel: "Stop task",
                                   stop: {}, endVoice: {})
                        .buttonStyle(.plain).pipRegion()
                        .padding(.top, -11)
                }
                .pipStatusFrame(size)
                ConversationBubble(text: full ? reply.fullText : reply.text,
                                   maximumSize: size, previewLines: full ? nil : 3,
                                   readingFullAnswer: full, open: { editor.toggleReply(id) }, dismiss: {})
                    .pipReadableReply(zoom: editor.textZoom).id(reply.id)
            }
            .pipReplyBudget(size)
            .pipReplyFallback {
                PipOverflowReplyButton(expanded: probe.binding).buttonStyle(GuideReplyStyle(probe: probe))
            }
            .fixedSize()
            .pipInput(editor)
            let host = AssistantHostingView(rootView: content)
            host.editor = editor
            panel.contentView = host
            defer { panel.contentView = nil }
            panel.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let frame = try #require(placement.panelFrame(size: host.fittingSize))
            let regions = editor.hitRegions
            try #require(regions.count == 4)
            let statusFrame = try #require(regions.filter { $0.width == size.width }.min { $0.midY < $1.midY })
            let controls = regions.filter { $0.width < size.width && statusFrame.contains($0) }
            try #require(controls.count == 2)
            #expect(controls.allSatisfy { $0.width >= 26 && $0.height >= 27 })
            let answer = try #require(regions.first { $0 != statusFrame && !controls.contains($0) })
            if minimumRegion && editor.textZoom.extraPoints == 8 {
                #expect(answer.width >= 36 && answer.height >= 36)
                #expect(answer.maxY <= statusFrame.minY)
                #expect(answer.minX >= host.bounds.midX + 36)
                let center = CGPoint(x: answer.midX, y: answer.midY)
                #expect(host.hitTest(host.convert(center, to: host.superview)) != nil)
                let trigger = try #require(probe.trigger)
                trigger()
                #expect(probe.expanded && probe.expansions == 1)
            } else {
                #expect(statusFrame.maxY <= answer.minY)
                #expect(answer.height >= 54)
            }
            #expect(!panel.canBecomeKey)
            #expect(frame.size == host.fittingSize)
            #expect(!frame.intersects(marker))
            #expect(!panel.isKeyWindow && !panel.isVisible)
            #expect(editor.hitRegions.allSatisfy { host.bounds.contains($0) })
            return (frame.height, statusFrame.height)
        }
        let normal = try measure()
        for _ in 0..<4 { editor.textZoom.apply(.larger) }
        let preview = try measure()
        #expect(preview.disclosure > normal.disclosure)
        #expect(preview.height > normal.height)
        editor.toggleReply(id)
        let full = try measure()
        #expect(full.disclosure == preview.disclosure)
        if minimumRegion { #expect(full.height == preview.height) }
        else { #expect(full.height > preview.height) }
        editor.toggleReply(id)
        let collapsed = try measure()
        #expect(collapsed.height == preview.height)
        #expect(collapsed.disclosure == preview.disclosure)
    }
}
