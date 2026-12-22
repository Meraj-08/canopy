import AppKit
#if canImport(CanopyBrainClient)
import CanopyBrainClient
#endif
import SwiftUI

/// Keep keyboard focus on the editor. A modal alert could change the very
/// selection the user is being asked to approve.
@MainActor
final class EditReviewPanel {
    private var panel: NSPanel?
    var windowNumber: Int? { panel?.windowNumber }
    private var expiry: Task<Void, Never>?

    func reveal() {
        // Redisplay the same review without renewing its deadline or moving focus.
        panel?.orderFrontRegardless()
    }

    func dismiss() {
        expiry?.cancel()
        expiry = nil
        panel?.orderOut(nil)
        panel = nil
    }

    func present(_ request: EditReview, deadline: ContinuousClock.Instant,
                 reply: @escaping @MainActor (Bool) -> Void) {
        present(title: "Canopy · Review an edit", deadline: deadline, reply: reply) { finish in
            EditReviewView(request: request, finish: finish)
        }
    }

    func confirmGesture(_ preview: GesturePreview, detector: HumanTakeoverDetector,
                        current: @MainActor () -> Bool) async -> Bool {
        guard panel == nil, let image = NSImage(data: preview.frame.jpeg), current() else { return false }
        var answer: Bool?
        present(title: "Canopy · Review visual action", size: CGSize(width: 540, height: 510), reply: { answer = $0 }) { finish in
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: preview.frame.scope.bundle + " · window " + String(preview.frame.scope.windowID))
                    .font(.caption)
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    .overlay {
                        Canvas { context, size in
                            func map(_ p: CGPoint) -> CGPoint {
                                CGPoint(x: p.x * size.width / preview.frame.imageSizePx.width,
                                        y: p.y * size.height / preview.frame.imageSizePx.height)
                            }
                            var path = Path()
                            let start = map(preview.start)
                            path.addEllipse(in: CGRect(x: start.x - 6, y: start.y - 6, width: 12, height: 12))
                            if let end = preview.end {
                                let stop = map(end)
                                path.move(to: start)
                                path.addLine(to: stop)
                                path.addEllipse(in: CGRect(x: stop.x - 4, y: stop.y - 4, width: 8, height: 8))
                            }
                            context.stroke(path, with: .color(.black), lineWidth: 4)
                            context.stroke(path, with: .color(.yellow), lineWidth: 2)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack(spacing: 12) {
                    GestureDetail(image: image, preview: preview, point: preview.start)
                    if let end = preview.end { GestureDetail(image: image, preview: preview, point: end) }
                }
                ScrollView {
                    Text(verbatim: (preview.end == nil ? "Click “" : preview.target == "selection" ? "Select “" : "Adjust “") + preview.target +
                         "”\nExpected result “" + preview.effect + "”").font(.body.monospaced())
                }.frame(height: 55)
                HStack {
                    Text("Expires in 30 seconds").font(.caption)
                    Spacer()
                    Button("Decline") { finish(false) }
                    Button("Allow once") { finish(true) }.buttonStyle(.borderedProminent)
                }
            }.padding(14).frame(width: 540, height: 510)
        }
        let original = panel
        detector.setReviewWindow(windowNumber)
        defer {
            if panel === original { dismiss() }
            if panel == nil { detector.setReviewWindow(nil) }
        }
        while panel === original && answer == nil && !Task.isCancelled && current() {
            try? await Task.sleep(for: .milliseconds(40))
        }
        return answer == true && current() && !Task.isCancelled
    }

    /// Outlines the control in question. It takes no clicks or focus and is
    /// left out of screen capture, so it cannot change what the planner sees.
    static func outline(_ mark: CGRect) -> NSPanel? {
        guard let primary = NSScreen.screens.first?.frame, !mark.isEmpty, !mark.isInfinite, !mark.isNull else { return nil }
        // Accessibility counts from the top left, AppKit from the bottom left.
        let frame = CGRect(x: mark.minX, y: primary.maxY - mark.maxY, width: mark.width, height: mark.height)
            .insetBy(dx: -6, dy: -6)
        let ring = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        ring.isOpaque = false
        ring.backgroundColor = .clear
        ring.hasShadow = false
        ring.ignoresMouseEvents = true
        ring.hidesOnDeactivate = false
        ring.isReleasedWhenClosed = false
        ring.sharingType = .none
        ring.level = .floating
        ring.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        ring.contentView = NSHostingView(rootView: RoundedRectangle(cornerRadius: 6).strokeBorder(.yellow, lineWidth: 3)
            .overlay(RoundedRectangle(cornerRadius: 6).inset(by: 3).strokeBorder(.black, lineWidth: 1.5))
            .accessibilityHidden(true))
        ring.setFrame(frame, display: false)
        ring.orderFrontRegardless()
        return ring
    }

    /// One risky input, described only with facts read on this Mac.
    func confirmAction(_ request: ActionConfirmation, detector: HumanTakeoverDetector?,
                       current: @MainActor () -> Bool) async -> Bool {
        guard panel == nil, current(), request.picture.map({ NSImage(data: $0.jpeg) != nil }) != false else { return false }
        var answer: Bool?
        let size = request.picture == nil ? CGSize(width: 460, height: 335) : CGSize(width: 560, height: 540)
        present(title: "Canopy · Allow this step?", size: size, reply: { answer = $0 }) { finish in
            VStack(alignment: .leading, spacing: 12) {
                let details = VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: request.title).font(.title3.bold())
                    Text(verbatim: request.reason)
                    Text(verbatim: request.app + (request.detail.isEmpty ? "" : " · " + request.detail))
                        .font(.headline).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if let place = request.place { Text(verbatim: place + (request.mark == nil ? "" : ". It is outlined on screen.")) }
                    if let picture = request.picture, let image = NSImage(data: picture.jpeg) {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                            .overlay {
                                Canvas { context, size in
                                    let x = picture.point.x * size.width / picture.size.x
                                    let y = picture.point.y * size.height / picture.size.y
                                    let ring = Path(ellipseIn: CGRect(x: x - 8, y: y - 8, width: 16, height: 16))
                                    context.stroke(ring, with: .color(.black), lineWidth: 5)
                                    context.stroke(ring, with: .color(.yellow), lineWidth: 2.5)
                                }
                            }
                            .accessibilityLabel("Shared window. Target at pixel \(Int(picture.point.x)), \(Int(picture.point.y))")
                    }
                    if let text = request.text {
                        Text(verbatim: text).font(.body.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .vertical) {
                    details.fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 4) {
                        ScrollView { details }.scrollIndicatorsFlash(onAppear: true)
                        Label("Scroll to review all details", systemImage: "arrow.up.arrow.down")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text("Canopy cannot undo this for you.").foregroundStyle(.secondary).fixedSize()
                HStack {
                    Text("Expires in 30 seconds").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Decline") { finish(false) }
                    Button("Allow once") { finish(true) }.buttonStyle(.borderedProminent)
                }
            }.padding(20).frame(width: size.width, height: size.height)
        }
        let original = panel
        let outline = request.mark.flatMap(Self.outline)
        detector?.setReviewWindow(windowNumber)
        defer {
            outline?.orderOut(nil)
            if panel === original { dismiss() }
            if panel == nil { detector?.setReviewWindow(nil) }
        }
        while panel === original && answer == nil && !Task.isCancelled && current() {
            try? await Task.sleep(for: .milliseconds(40))
        }
        return answer == true && current() && !Task.isCancelled
    }

    func presentLesson(document: String, step: String, effect: String, switchMode: Bool,
                       appName: String = "Photoshop", reply: @escaping @MainActor (Bool) -> Void) {
        present(title: "Canopy · " + appName, reply: reply) { finish in
            VStack(alignment: .leading, spacing: 14) {
                Text(switchMode ? "Switch from Guide to Drive?" : "Press “\(step)” in \(appName)?")
                    .font(.title3.bold())
                Text(verbatim: document).lineLimit(3).truncationMode(.middle)
                Text(switchMode
                     ? "Live sharing will stop. I’ll check this document again and ask before each press, starting with \(step)."
                     : "Expected result: \(effect). This allows one press only.")
                Spacer()
                HStack {
                    Text("Expires in 30 seconds").font(.caption)
                    Spacer()
                    Button("Decline") { finish(false) }
                    Button(switchMode ? "Switch to Drive" : "Allow once") { finish(true) }
                        .buttonStyle(.borderedProminent)
                }
            }.padding(20).frame(width: 460, height: 335)
        }
    }

    func presentGoal(_ text: String, mode: BrainExecutionMode, reply: @escaping @MainActor (Bool) -> Void) {
        present(title: "Canopy · Paired client request", reply: reply) { finish in
            VStack(alignment: .leading, spacing: 12) {
                Text("Run this request in \(mode.rawValue) mode?").font(.title3.bold())
                ScrollView {
                    Text(verbatim: text).font(.body.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Text("Expires in 30 seconds").font(.caption)
                    Spacer()
                    Button("Decline") { finish(false) }
                    Button("Run once") { finish(true) }.buttonStyle(.borderedProminent)
                }
            }.padding(20).frame(width: 460, height: 335)
        }
    }

    private func present<Content: View>(title: String, size: CGSize = CGSize(width: 460, height: 335),
                                       deadline: ContinuousClock.Instant = .now + .seconds(30),
                                       reply: @escaping @MainActor (Bool) -> Void,
                                       content: (@escaping @MainActor (Bool) -> Void) -> Content) {
        dismiss()
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.title = title
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let finish: @MainActor (Bool) -> Void = { [weak self, weak panel] approved in
            guard let self, let panel, self.panel === panel else { return }
            self.dismiss()
            reply(approved && .now < deadline)
        }
        panel.contentView = NSHostingView(rootView: content(finish))
        self.panel = panel
        panel.center()
        panel.orderFrontRegardless()
        expiry = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            finish(false)
        }
    }
}

/// Local full-resolution crop centered at the approved JPEG pixel.
private struct GestureDetail: View {
    let image: NSImage
    let preview: GesturePreview
    let point: CGPoint

    var body: some View {
        let size = preview.frame.imageSizePx
        Image(nsImage: image).resizable()
            .frame(width: size.width, height: size.height)
            .offset(x: size.width / 2 - point.x, y: size.height / 2 - point.y)
            .frame(width: 230, height: 68)
            .clipped()
            .overlay(Circle().stroke(.yellow, lineWidth: 2).frame(width: 18, height: 18))
            .accessibilityLabel("Target at pixel \(Int(point.x)), \(Int(point.y))")
    }
}

private struct EditReviewView: View {
    let request: EditReview
    let finish: @MainActor (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.command.kind == "type" ? "Insert text at the selection?" : "Replace the entire field?")
                .font(.title3.bold())
            Text(verbatim: request.targetApp + " · " + request.mode.rawValue)
                .font(.headline)
            Text(verbatim: "Field #\(request.editorRef) · \(request.editorRole) · \(request.editorLabel)")
                .lineLimit(2)
            ScrollView {
                Text(verbatim: request.text)
                    .font(.body.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(maxHeight: .infinity)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Text("Expires in 30 seconds").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Decline") { finish(false) }
                Button("Approve once") { finish(true) }.buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460, height: 335)
    }
}
