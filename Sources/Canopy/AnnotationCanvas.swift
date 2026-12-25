import AppKit
import CanopyBrainClient
import SwiftUI

@MainActor
final class AnnotationCanvas: ObservableObject {
    enum Tool: String, CaseIterable {
        case pen = "Pen"
        case move = "Move"
        case erase = "Erase"
    }

    enum InkColor: String, CaseIterable {
        case red = "Red", yellow = "Yellow", green = "Green", blue = "Blue", black = "Black", white = "White"

        var color: Color {
            switch self {
            case .red: .red
            case .yellow: .yellow
            case .green: .green
            case .blue: .blue
            case .black: .black
            case .white: .white
            }
        }
    }

    struct Ink: Identifiable, Equatable {
        let id: UUID
        let strokes: [[CGPoint]]
        var offset: CGSize = .zero
        var color: InkColor = .red

        func contains(_ point: CGPoint) -> Bool {
            let local = CGPoint(x: point.x - offset.width, y: point.y - offset.height)
            return strokes.contains { stroke in
                if let first = stroke.first, hypot(first.x - local.x, first.y - local.y) <= 10 { return true }
                return zip(stroke, stroke.dropFirst()).contains { a, b in
                    let dx = b.x - a.x
                    let dy = b.y - a.y
                    let lengthSquared = dx * dx + dy * dy
                    guard lengthSquared > 0 else { return false }
                    let projection = min(1, max(0, ((local.x - a.x) * dx + (local.y - a.y) * dy) / lengthSquared))
                    return hypot(a.x + projection * dx - local.x, a.y + projection * dy - local.y) <= 10
                }
            }
        }
    }

    /// The board in points. The window sizes an empty board to its screen.
    @Published private(set) var bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
    private static let maxItems = 64

    @Published private(set) var items: [Ink] = []
    @Published private(set) var preview: Ink?
    @Published var color: InkColor = .red
    @Published private(set) var editingID: UUID?
    @Published private(set) var canUndo = false
    @Published private(set) var isWriting = false
    @Published private(set) var textError: String?

    private enum Edit {
        case insert(UUID)
        case move(UUID, CGSize)
        case erase(Ink, Int)
    }

    private var history: [Edit] = []
    private var gesture: (id: UUID, origin: CGPoint, tool: Tool)?
    private var writing: Task<Void, Never>?

    deinit { writing?.cancel() }

    struct Transform {
        let scale: CGFloat
        let origin: CGPoint

        init(size: CGSize, bounds: CGRect = CGRect(x: 0, y: 0, width: 800, height: 500)) {
            scale = max(0.001, min(size.width / bounds.width, size.height / bounds.height))
            origin = CGPoint(x: (size.width - bounds.width * scale) / 2,
                             y: (size.height - bounds.height * scale) / 2)
        }

        func canvasPoint(_ viewPoint: CGPoint) -> CGPoint {
            CGPoint(x: (viewPoint.x - origin.x) / scale, y: (viewPoint.y - origin.y) / scale)
        }

        func viewPoint(_ canvasPoint: CGPoint, offset: CGSize = .zero) -> CGPoint {
            CGPoint(x: origin.x + (canvasPoint.x + offset.width) * scale,
                    y: origin.y + (canvasPoint.y + offset.height) * scale)
        }
    }

    /// Existing ink keeps its board and scales to the new screen instead.
    func fitBoard(to size: CGSize) {
        guard items.isEmpty, history.isEmpty, size.width >= 100, size.height >= 100 else { return }
        cancelActiveDrawing()
        bounds = CGRect(origin: .zero, size: size)
    }

    func write(_ text: String, pause: @escaping @Sendable () async throws -> Void = {
        try await Task.sleep(for: .milliseconds(16))
    }) {
        cancelActiveDrawing()
        textError = nil
        let strokes: [[CGPoint]]
        do {
            guard items.count < Self.maxItems else {
                textError = "Erase an annotation to make room for writing."
                return
            }
            // Size to the text with an upper bound so short notes stay readable beside freehand marks.
            let width = min(720, bounds.width - 80, max(48, CGFloat(min(text.count, 40)) * 23))
            let area = CGRect(x: (bounds.width - width) / 2, y: bounds.height * 0.2, width: width,
                              height: min(160, bounds.height * 0.6))
            strokes = try CanvasStrokePlanner.handwriting(text, in: area)
        } catch {
            textError = error.localizedDescription
            return
        }
        isWriting = true
        let id = UUID()
        let color = color
        writing = Task { @MainActor [weak self] in
            var revealed: [[CGPoint]] = []
            var index = 0
            var count = 0
            while index < strokes.count {
                // Reveal a bounded number of waypoints per frame, preserving pen lifts.
                var budget = 12
                while index < strokes.count && budget > 0 {
                    let end = min(strokes[index].count, count + budget)
                    if count == 0 { revealed.append([]) }
                    revealed[revealed.count - 1].append(contentsOf: strokes[index][count..<end])
                    budget -= end - count
                    count = end
                    if count == strokes[index].count {
                        index += 1
                        count = 0
                    }
                }
                guard !Task.isCancelled else { return }
                self?.preview = Ink(id: id, strokes: revealed, color: color)
                do { try await pause() } catch {
                    if !Task.isCancelled { self?.cancelActiveDrawing() }
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            insert(Ink(id: id, strokes: strokes, color: color))
            preview = nil
            isWriting = false
            writing = nil
        }
    }

    func cancelActiveDrawing() {
        writing?.cancel()
        writing = nil
        isWriting = false
        gesture = nil
        preview = nil
        editingID = nil
    }

    func begin(at point: CGPoint, tool: Tool) {
        cancelActiveDrawing()
        guard bounds.contains(point) else { return }
        switch tool {
        case .pen:
            guard items.count < Self.maxItems else { return }
            let id = UUID()
            preview = Ink(id: id, strokes: [[point]], color: color)
            gesture = (id, point, tool)
        case .move, .erase:
            guard let item = items.last(where: { $0.contains(point) }) else { return }
            preview = item
            editingID = item.id
            gesture = (item.id, point, tool)
        }
    }

    func update(to point: CGPoint) {
        guard let gesture, let preview, point.x.isFinite, point.y.isFinite else { return }
        switch gesture.tool {
        case .pen:
            guard bounds.contains(point), var stroke = preview.strokes.first,
                  stroke.count < CanvasStrokePlanner.maxPoints, stroke.last != point else { return }
            stroke.append(point)
            self.preview = Ink(id: gesture.id, strokes: [stroke], color: preview.color)
        case .move:
            guard let item = items.first(where: { $0.id == gesture.id }) else { return }
            let geometry = item.strokes.joined().reduce(CGRect.null) {
                $0.union(CGRect(origin: $1, size: .zero))
            }
            let x = item.offset.width + point.x - gesture.origin.x
            let y = item.offset.height + point.y - gesture.origin.y
            var moved = item
            moved.offset = CGSize(
                width: min(max(x, -geometry.minX), bounds.maxX - geometry.maxX),
                height: min(max(y, -geometry.minY), bounds.maxY - geometry.maxY)
            )
            self.preview = moved
        case .erase:
            break
        }
    }

    func end(at point: CGPoint) {
        update(to: point)
        guard let gesture, let preview else { return }
        defer { cancelActiveDrawing() }
        switch gesture.tool {
        case .pen:
            insert(preview)
        case .move:
            guard let index = items.firstIndex(where: { $0.id == gesture.id }),
                  items[index].offset != preview.offset else { return }
            record(.move(gesture.id, items[index].offset))
            items[index] = preview
        case .erase:
            guard bounds.contains(point), preview.contains(point),
                  let index = items.firstIndex(where: { $0.id == gesture.id }) else { return }
            record(.erase(items.remove(at: index), index))
        }
    }

    func undo() {
        cancelActiveDrawing()
        guard let edit = history.popLast() else { return }
        switch edit {
        case .insert(let id):
            items.removeAll { $0.id == id }
        case .move(let id, let offset):
            if let index = items.firstIndex(where: { $0.id == id }) { items[index].offset = offset }
        case .erase(let item, let index):
            items.insert(item, at: index)
        }
        canUndo = !history.isEmpty
    }

    private func insert(_ item: Ink) {
        items.append(item)
        record(.insert(item.id))
    }

    private func record(_ edit: Edit) {
        history.append(edit)
        if history.count > Self.maxItems { history.removeFirst() }
        canUndo = true
    }
}

struct AnnotationCanvasView: View {
    @ObservedObject var canvas: AnnotationCanvas
    @ObservedObject var board: AnnotationCanvasWindow
    // Command Line Tools have no plugin for the @State macro.
    private typealias ToolState = SwiftUI.State<AnnotationCanvas.Tool>
    private typealias TextState = SwiftUI.State<String>
    private typealias Flag = SwiftUI.State<Bool>
    @ToolState private var tool = .pen
    @TextState private var text = ""
    @Flag private var dragging = false
    @GestureState private var gestureActive = false

    var body: some View {
        ZStack(alignment: .top) {
            drawing
            if !board.isPassThrough { toolbar }
        }
        .onChange(of: tool) { canvas.cancelActiveDrawing() }
        .onChange(of: gestureActive) { _, active in
            if !active, dragging {
                dragging = false
                canvas.cancelActiveDrawing()
            }
        }
        // Escape stops the drawing first. With nothing in progress it closes the board.
        .onExitCommand {
            if canvas.isWriting || canvas.preview != nil { canvas.cancelActiveDrawing() } else { board.close() }
        }
    }

    private var toolbar: some View {
        VStack(spacing: 6) {
            HStack {
                Picker("Tool", selection: $tool) {
                    ForEach(AnnotationCanvas.Tool.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Picker("Ink color", selection: $canvas.color) {
                    ForEach(AnnotationCanvas.InkColor.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                Button("Undo", action: canvas.undo)
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!canvas.canUndo)
                Divider().frame(height: 20)
                TextField("Text to write", text: $text).onSubmit(write).frame(width: 180)
                Button("Write", action: write)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Stop Drawing", action: canvas.cancelActiveDrawing)
                    .disabled(!canvas.isWriting && canvas.preview == nil)
                Divider().frame(height: 20)
                Button("Use Apps", action: board.passThrough)
                    .help("Keep the ink on screen and work underneath. Open Annotations to edit again.")
                Button("Done", action: board.close)
            }
            if let error = canvas.textError {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .fixedSize()
        .padding(.top, 12)
    }

    private var drawing: some View {
        GeometryReader { geometry in
            let transform = AnnotationCanvas.Transform(size: geometry.size, bounds: canvas.bounds)
            Canvas { context, _ in
                for item in canvas.items where item.id != canvas.editingID {
                    render(item, in: context, transform: transform)
                }
                if let preview = canvas.preview { render(preview, in: context, transform: transform) }
            }
            // macOS sends clicks on fully clear pixels to the app below.
            .background(Color.black.opacity(board.isPassThrough ? 0 : 0.02))
            .contentShape(Rectangle())
            .accessibilityLabel("Annotation canvas")
            .gesture(DragGesture(minimumDistance: 0)
                .updating($gestureActive) { _, active, _ in active = true }
                .onChanged { value in
                    if !dragging {
                        dragging = true
                        canvas.begin(at: transform.canvasPoint(value.startLocation), tool: tool)
                    }
                    canvas.update(to: transform.canvasPoint(value.location))
                }
                .onEnded { value in
                    canvas.end(at: transform.canvasPoint(value.location))
                    dragging = false
                })
            .onChange(of: geometry.size) { canvas.cancelActiveDrawing() }
        }
    }

    private func write() {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        canvas.write(text)
    }

    private func render(_ ink: AnnotationCanvas.Ink, in context: GraphicsContext, transform: AnnotationCanvas.Transform) {
        var path = Path()
        for stroke in ink.strokes {
            guard let first = stroke.first else { continue }
            let origin = transform.viewPoint(first, offset: ink.offset)
            path.move(to: origin)
            // A zero-length line with round caps draws a dot.
            if stroke.count == 1 { path.addLine(to: origin) }
            for point in stroke.dropFirst() { path.addLine(to: transform.viewPoint(point, offset: ink.offset)) }
        }
        func style(_ width: CGFloat) -> StrokeStyle {
            StrokeStyle(lineWidth: width * transform.scale, lineCap: .round, lineJoin: .round)
        }
        // A contrasting edge keeps ink readable over light and dark apps.
        let edge: Color = ink.color == .white ? .black : .white
        context.stroke(path, with: .color(edge.opacity(0.8)), style: style(5))
        context.stroke(path, with: .color(ink.color.color), style: style(canvas.editingID == ink.id ? 3.4 : 2.6))
    }
}

/// A transparent board over the user's apps, on the screen that holds the pointer.
@MainActor
final class AnnotationCanvasWindow: NSObject, ObservableObject, NSWindowDelegate {
    private final class BoardPanel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    let canvas = AnnotationCanvas()
    @Published private(set) var isPassThrough = false
    private(set) var panel: NSPanel?

    func open(on screen: NSScreen? = nil) {
        guard let screen = screen ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                ?? NSScreen.main else { return }
        let panel = panel ?? makePanel()
        self.panel = panel
        canvas.fitBoard(to: screen.visibleFrame.size)
        panel.setFrame(screen.visibleFrame, display: true)
        panel.ignoresMouseEvents = false
        isPassThrough = false
        panel.makeKeyAndOrderFront(nil)
    }

    /// Leaves finished ink visible while clicks and keys go to the app below.
    func passThrough() {
        canvas.cancelActiveDrawing()
        isPassThrough = true
        panel?.ignoresMouseEvents = true
        // Ordering out and back returns key focus to the app the user was in.
        panel?.orderOut(nil)
        panel?.orderFrontRegardless()
    }

    func close() {
        canvas.cancelActiveDrawing()
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = BoardPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        panel.title = "Annotations"
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.sharingType = .none
        panel.contentViewController = NSHostingController(rootView: AnnotationCanvasView(canvas: canvas, board: self))
        panel.delegate = self
        return panel
    }

    func windowDidResignKey(_ notification: Notification) { canvas.cancelActiveDrawing() }
}
