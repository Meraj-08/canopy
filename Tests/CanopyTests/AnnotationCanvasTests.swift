import AppKit
import Testing
@testable import Canopy

@MainActor
struct AnnotationCanvasTests {
    @Test func drawingMovingErasingAndUndoUseCanvasPointsAtEachScale() throws {
        let canvas = AnnotationCanvas()
        for size in [CGSize(width: 400, height: 500), CGSize(width: 1600, height: 1000)] {
            let mapping = AnnotationCanvas.Transform(size: size)
            let start = CGPoint(x: 120, y: 120)
            let end = CGPoint(x: 240, y: 120)
            let center = CGPoint(x: 180, y: 120)
            let moved = CGPoint(x: 200, y: 145)
            canvas.begin(at: mapping.canvasPoint(mapping.viewPoint(start)), tool: .pen)
            canvas.update(to: center)
            canvas.end(at: mapping.canvasPoint(mapping.viewPoint(end)))
            let item = try #require(canvas.items.first)
            #expect(item.strokes == [[start, center, end]])

            canvas.begin(at: center, tool: .move)
            canvas.update(to: moved)
            #expect(canvas.items == [item])
            canvas.end(at: moved)
            #expect(canvas.items.first?.offset == CGSize(width: 20, height: 25))

            canvas.begin(at: moved, tool: .erase)
            canvas.end(at: moved)
            #expect(canvas.items.isEmpty)
            canvas.undo()
            #expect(canvas.items.first?.id == item.id)
            canvas.undo()
            #expect(canvas.items == [item])
            canvas.undo()
            #expect(canvas.items.isEmpty && !canvas.canUndo)
        }
    }

    @Test func interruptedTextAndPointerGesturesDiscardOnlyThePreview() async throws {
        let canvas = AnnotationCanvas()
        let start = CGPoint(x: 120, y: 120)
        canvas.begin(at: start, tool: .pen)
        canvas.end(at: CGPoint(x: 200, y: 120))
        let committed = canvas.items

        canvas.write("Completed note", pause: {})
        try await waitUntil { !canvas.isWriting }
        #expect(canvas.items.count == 2)
        canvas.undo()
        #expect(canvas.items == committed)

        canvas.write("Interrupted note", pause: { try await Task.sleep(for: .seconds(60)) })
        try await waitUntil { canvas.preview != nil }
        #expect(canvas.items == committed && canvas.isWriting)
        canvas.cancelActiveDrawing()
        await Task.yield()
        #expect(canvas.items == committed && canvas.preview == nil && !canvas.isWriting)

        canvas.begin(at: start, tool: .move)
        canvas.update(to: CGPoint(x: 160, y: 130))
        #expect(canvas.preview?.offset == CGSize(width: 40, height: 10))
        canvas.cancelActiveDrawing()
        canvas.end(at: CGPoint(x: 190, y: 130))
        #expect(canvas.items == committed && canvas.preview == nil)

        canvas.begin(at: start, tool: .pen)
        canvas.update(to: CGPoint(x: 140, y: 140))
        canvas.cancelActiveDrawing()
        canvas.end(at: CGPoint(x: 190, y: 130))
        #expect(canvas.items == committed && canvas.preview == nil)
    }

    @Test func boardCoversTheScreenPassesClicksThroughAndKeepsInkWhenTheScreenChanges() throws {
        let board = AnnotationCanvasWindow()
        let screen = try #require(NSScreen.main)
        board.open(on: screen)
        defer { board.close() }
        let panel = try #require(board.panel)
        #expect(panel.frame == screen.visibleFrame && !panel.isOpaque && !panel.ignoresMouseEvents)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(board.canvas.bounds.size == screen.visibleFrame.size)

        board.canvas.color = .blue
        board.canvas.begin(at: CGPoint(x: 20, y: 20), tool: .pen)
        board.canvas.end(at: CGPoint(x: 90, y: 60))
        board.canvas.begin(at: CGPoint(x: 200, y: 200), tool: .pen)
        board.passThrough()
        #expect(board.isPassThrough && panel.ignoresMouseEvents && panel.isVisible)
        #expect(board.canvas.items.count == 1 && board.canvas.preview == nil)
        #expect(board.canvas.items.first?.color == .blue)

        let original = board.canvas.bounds
        board.canvas.fitBoard(to: CGSize(width: 640, height: 480))
        #expect(board.canvas.bounds == original)
        let small = AnnotationCanvas.Transform(size: CGSize(width: 640, height: 480), bounds: original)
        let corner = small.viewPoint(CGPoint(x: original.maxX, y: original.maxY))
        #expect(corner.x <= 640.001 && corner.y <= 480.001)

        board.open(on: screen)
        #expect(!board.isPassThrough && !panel.ignoresMouseEvents && board.canvas.items.count == 1)
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(ready())
    }
}
