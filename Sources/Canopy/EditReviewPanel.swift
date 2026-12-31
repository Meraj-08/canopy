import AppKit
#if canImport(CanopyBrainClient)
import CanopyBrainClient
#endif
import SwiftUI

@MainActor
protocol ApprovalWait: AnyObject {
    var waiting: Bool { get }
    func allow(deadline: ContinuousClock.Instant, reply: @escaping @MainActor (Bool) -> Void)
    func cancel()
}

/// Keep keyboard focus on the editor. A modal alert could change the very
/// selection the user is being asked to approve.
@MainActor
final class EditReviewPanel {
    private var panel: NSPanel?
    #if canImport(CanopyBrainClient)
    private var cardPanel: ApprovalPanel?
    private(set) var outlineID: UInt32?
    #if DEBUG
    var offscreenHost: ((ApprovalSession, MotionPlacement?) -> Int)?
    #endif
    var canPresentAction: Bool {
        guard panel == nil && cardPanel == nil else { return false }
        #if DEBUG
        if offscreenHost != nil { return true }
        #endif
        return !NSScreen.screens.isEmpty
    }
    #endif
    var windowNumber: Int? { panel?.windowNumber }
    private var pointer: (any ApprovalWait)?
    private var expiry: Task<Void, Never>?

    func reveal() {
        // Redisplay the same review without renewing its deadline or moving focus.
        if pointer?.waiting != true {
            panel?.orderFrontRegardless()
            #if canImport(CanopyBrainClient)
            cardPanel?.reveal()
            #endif
        }
    }

    func dismiss() {
        #if canImport(CanopyBrainClient)
        let old = cardPanel
        cardPanel = nil
        old?.withdraw()
        #endif
        pointer?.cancel()
        pointer = nil
        expiry?.cancel()
        expiry = nil
        panel?.orderOut(nil)
        panel = nil
    }

    func present(_ request: EditReview, document: String? = nil, deadline: ContinuousClock.Instant,
                 editCurrent: (() -> Bool)? = nil,
                 pointer: @MainActor (Int?) -> (any ApprovalWait)? = { _ in nil },
                 reply: @escaping @MainActor (Bool) -> Void) {
        #if canImport(CanopyBrainClient)
        let replacement = request.command.kind == "ax_set"
        let card = ApprovalCard(situation: replacement ? .replace(before: nil, after: request.text)
                                : .type(request.text, isPrivate: false),
            app: NSRunningApplication.runningApplications(withBundleIdentifier: request.targetApp).first?.localizedName,
            window: document, control: .init(name: request.editorLabel, row: nil, isOutlined: false),
            reasons: [replacement ? "This replaces the entire field." : "This inserts text at the selection.",
                      ApprovalCard.othersMaySee])
        show(card, deadline: deadline, editCurrent: editCurrent, pointer: pointer, requiresRest: request.mode == .drive, reply: reply)
        #else
        // The standalone smoke harness compiles without the app's UI module.
        present(title: "Canopy · Review an edit", deadline: deadline, pointer: pointer, reply: reply) { finish in
            EditReviewView(request: request, finish: finish)
        }
        #endif
    }

    #if canImport(CanopyBrainClient)
    private func show(_ card: ApprovalCard, near mark: CGRect? = nil, deadline: ContinuousClock.Instant? = nil,
                      motion: MotionPlacement? = nil, editCurrent: (() -> Bool)? = nil,
                      pointer makePointer: @MainActor (Int?) -> (any ApprovalWait)?, requiresRest: Bool,
                      onDecline: @escaping @MainActor () -> Void = {},
                      reply: @escaping @MainActor (Bool) -> Void) {
        guard canPresentAction else { return reply(false) }
        if let deadline, .now >= deadline { return reply(false) }
        let host = ApprovalPanel()
        #if DEBUG
        if let offscreenHost { host.syntheticHost = { offscreenHost($0, motion) } }
        #endif
        cardPanel = host
        let complete: @MainActor (Bool) -> Void = { [weak self, weak host] allowed in
            guard let self, let host, self.cardPanel === host else { return }
            self.dismiss()
            reply(allowed && host.deadline.map { .now < $0 } == true)
        }
        host.present(card, near: mark, deadline: deadline, motion: motion, editCurrent: editCurrent, beforeShowing: { number in
            self.pointer = makePointer(number)
            return !requiresRest || self.pointer != nil
        }) { [weak self, weak host] answer in
            guard let self, let host, self.cardPanel === host else { return }
            guard let deadline = host.deadline else { return complete(false) }
            Self.resolve(answer, pointer: self.pointer, requiresRest: requiresRest, deadline: deadline,
                         onDecline: onDecline, reply: complete)
        }
    }

    static func resolve(_ answer: ApprovalAnswer, pointer: (any ApprovalWait)?, requiresRest: Bool,
                        deadline: ContinuousClock.Instant, onDecline: @MainActor () -> Void = {},
                        reply: @escaping @MainActor (Bool) -> Void) {
        if answer == .declined, .now < deadline { onDecline() }
        guard answer == .allowed, .now < deadline else { return reply(false) }
        guard let pointer else { return reply(!requiresRest) }
        pointer.allow(deadline: deadline) { ready in reply(ready && .now < deadline) }
    }

    private func outlineControl(_ mark: CGRect) -> NSPanel? {
        guard let screen = NSScreen.screens.first, !mark.isEmpty else { return nil }
        let rect = CGRect(x: mark.minX, y: screen.frame.maxY - mark.maxY,
                          width: mark.width, height: mark.height).insetBy(dx: -3, dy: -3)
        guard NSScreen.screens.contains(where: { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }) else { return nil }
        let ring = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        ring.backgroundColor = .clear
        ring.isOpaque = false
        ring.hasShadow = false
        ring.ignoresMouseEvents = true
        ring.sharingType = .none
        ring.level = .floating
        ring.hidesOnDeactivate = false
        ring.contentView = NSHostingView(rootView: RoundedRectangle(cornerRadius: 4).strokeBorder(.orange, lineWidth: 3))
        ring.orderFrontRegardless()
        outlineID = UInt32(exactly: ring.windowNumber)
        return ring
    }

    func clarifyPoint(_ candidate: SpokenCandidate, pointer: @MainActor (Int?) -> any ApprovalWait,
                      current: @MainActor () -> Bool) async -> Bool {
        guard canPresentAction, current(), let ring = outlineControl(candidate.mark) else { return false }
        defer { ring.orderOut(nil); outlineID = nil }
        var answer: Bool?
        present(title: "Pip · Check the target", size: CGSize(width: 400, height: 210),
                pointer: pointer, reply: { answer = $0 }) { finish in
            VStack(alignment: .leading, spacing: 12) {
                Text("Did you mean the outlined item?").font(.headline)
                Text(verbatim: ApprovalText.exact(candidate.name)).lineLimit(3)
                Text(candidate.canConfirm ? "This only identifies the item. You’ll review the action separately."
                                          : "I couldn’t verify this item. Point again and repeat the request.")
                HStack {
                    Button("Point again") { finish(false) }
                    Spacer()
                    if candidate.canConfirm { allowButton("Yes, this item", finish: finish) }
                }
            }.padding()
        }
        let original = panel
        defer { if panel === original { dismiss() } }
        while panel === original && answer == nil && !Task.isCancelled && current() {
            try? await Task.sleep(for: .milliseconds(40))
        }
        return answer == true && current() && !Task.isCancelled
    }

    func reviewMailUpdate(_ request: ActionConfirmation, deadline: ContinuousClock.Instant,
                          pointer: @MainActor (Int?) -> any ApprovalWait,
                          current: @MainActor () -> Bool) async -> MailUpdateAnswer {
        guard .now < deadline else { return .expired }
        guard canPresentAction, current(), let card = ApprovalCard.native(request),
              case .mailUpdate = card.situation else { return .withdrawn }
        let host = ApprovalPanel()
        cardPanel = host
        defer { if cardPanel === host { dismiss() } }
        var answer: ApprovalAnswer?
        host.present(card, deadline: deadline, beforeShowing: { number in
            self.pointer = pointer(number)
            return true
        }) { answer = $0 }
        while cardPanel === host, answer == nil, !Task.isCancelled, .now < deadline, current() {
            try? await Task.sleep(for: .milliseconds(40))
        }
        guard .now < deadline else { return .expired }
        guard cardPanel === host, !Task.isCancelled, current() else { return .withdrawn }
        switch answer {
        case .checked: return .acknowledged
        case .declined: return .declined
        case .expired: return .expired
        default: return .withdrawn
        }
    }

    #if DEBUG
    var syntheticDecision: (@MainActor (ActionConfirmation, ContinuousClock.Instant?) async -> Bool)?
    #endif

    func confirmAction(_ request: ActionConfirmation, notice: String? = nil,
                       deadline: ContinuousClock.Instant? = nil,
                       motion: MotionPlacement? = nil, requiresRest: Bool = true, onDecline: @MainActor () -> Void = {},
                       pointer: @MainActor (Int?) -> (any ApprovalWait)?,
                       current: @MainActor () -> Bool) async -> Bool {
        if let deadline, .now >= deadline { return false }
        #if DEBUG
        if let syntheticDecision {
            guard current(), await syntheticDecision(request, deadline) else { return false }
            return current()
        }
        #endif
        guard canPresentAction, current(), let card = ApprovalCard.native(request, notice: notice) else { return false }
        let outline = request.mark.flatMap(outlineControl)
        guard request.mark == nil || outline != nil else { return false }
        defer { outline?.orderOut(nil); outlineID = nil }
        var answer: Bool?
        var declined = false
        show(card, near: request.mark, deadline: deadline, motion: motion, pointer: pointer, requiresRest: requiresRest,
             onDecline: { declined = true }) { answer = $0 }
        guard let original = cardPanel else { return false }
        defer { if cardPanel === original { dismiss() } }
        guard let deadline = original.deadline else { return false }
        while cardPanel === original, answer == nil, !Task.isCancelled, current(), .now < deadline {
            try? await Task.sleep(for: .milliseconds(40))
        }
        if declined, answer == false, current(), !Task.isCancelled, .now < deadline { onDecline() }
        return answer == true && current() && !Task.isCancelled && .now < deadline
    }

    #endif

    private func gestureText(_ preview: GesturePreview) -> String {
        if let detail = preview.detail {
            return "Move “" + preview.target + "” into “" + preview.effect + "”\n" + detail
        }
        return (preview.end == nil ? "Click “" : preview.target == "selection" ? "Select “" : "Adjust “")
            + preview.target + "”\nExpected result “" + preview.effect + "”"
    }

    func confirmGesture(_ preview: GesturePreview, pointer makePointer: @MainActor (Int?) -> any ApprovalWait,
                        current: @MainActor () -> Bool) async -> Bool {
        guard panel == nil, let image = NSImage(data: preview.frame.jpeg), current() else { return false }
        var answer: Bool?
        present(title: "Canopy · Review visual action", size: CGSize(width: 540, height: 510),
                pointer: makePointer, reply: { answer = $0 }) { finish in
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
                #if canImport(CanopyBrainClient)
                GestureDecision(text: gestureText(preview), finish: finish)
                #else
                ScrollView {
                    Text(verbatim: gestureText(preview)).font(.body.monospaced())
                }.frame(height: 55)
                HStack {
                    Text("Expires in 30 seconds").font(.caption)
                    Spacer()
                    Button("Decline") { finish(false) }
                    Button("Allow once") { finish(true) }.buttonStyle(.borderedProminent)
                }
                #endif
            }.padding(14).frame(width: 540, height: 510)
        }
        let original = panel
        defer {
            if panel === original { dismiss() }
        }
        while panel === original && answer == nil && !Task.isCancelled && current() {
            try? await Task.sleep(for: .milliseconds(40))
        }
        return answer == true && current() && !Task.isCancelled
    }

    @ViewBuilder
    private func allowButton(_ title: String, finish: @escaping @MainActor (Bool) -> Void) -> some View {
        #if canImport(CanopyBrainClient)
        Button(title) {}.buttonStyle(.borderedProminent)
            .accessibilityHint("Needs a mouse or trackpad click.")
            .overlay {
                ApprovalClickSurface(isEnabled: true, pressing: { _ in }) { finish(true) }
            }
        #else
        Button(title) {}.disabled(true)
        #endif
    }

    func presentLesson(document: String, step: String, effect: String, switchMode: Bool,
                       appName: String = "Photoshop", pointer: @MainActor (Int?) -> (any ApprovalWait)? = { _ in nil },
                       reply: @escaping @MainActor (Bool) -> Void) {
        present(title: "Canopy · " + appName, pointer: pointer, reply: reply) { finish in
            VStack(alignment: .leading, spacing: 14) {
                Text(switchMode ? "Let Pip do this step?" : "Press “\(step)” in \(appName)?")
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
                    allowButton(switchMode ? "Switch to Act" : "Allow once", finish: finish)
                }
            }.padding(20).frame(width: 460, height: 335)
        }
    }

    static let agentReadNotice = "This agent may have read your screen, so a page could have shaped this request."

    static func goalTitle(_ mode: BrainExecutionMode) -> String {
        switch mode {
        case .dryRun: "Let Pip plan this request?"
        case .guide: "Let Pip guide you through this request?"
        case .background, .drive: "Let Pip do this request?"
        }
    }

    func presentGoal(_ text: String, mode: BrainExecutionMode, agentMayHaveRead: Bool,
                     reply: @escaping @MainActor (Bool) -> Void) {
        present(title: "Canopy · Paired client request", reply: reply) { finish in
            VStack(alignment: .leading, spacing: 12) {
                Text(Self.goalTitle(mode)).font(.title3.bold())
                if mode == .dryRun {
                    Text("Pip will only plan it. Nothing on your Mac will change.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if agentMayHaveRead {
                    Text(Self.agentReadNotice).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                ScrollView {
                    Text(verbatim: text).font(.body.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Text("Expires in 30 seconds").font(.caption)
                    Spacer()
                    Button("Decline") { finish(false) }
                    allowButton(mode == .dryRun ? "Plan once" : "Run once", finish: finish)
                }
            }.padding(20).frame(width: 460, height: 335)
        }
    }

    private func present<Content: View>(title: String, size: CGSize = CGSize(width: 460, height: 335),
                                       deadline: ContinuousClock.Instant = .now + .seconds(30),
                                       pointer makePointer: @MainActor (Int?) -> (any ApprovalWait)? = { _ in nil },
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
        let complete: @MainActor (Bool) -> Void = { [weak self, weak panel] approved in
            guard let self, let panel, self.panel === panel else { return }
            self.dismiss()
            reply(approved && .now < deadline)
        }
        let finish: @MainActor (Bool) -> Void = { [weak self, weak panel] approved in
            guard let self, let panel, self.panel === panel else { return }
            guard approved, let pointer = self.pointer else { return complete(approved) }
            pointer.allow(deadline: deadline, reply: complete)
            panel.orderOut(nil)
        }
        panel.contentView = NSHostingView(rootView: content(finish))
        self.panel = panel
        panel.center()
        pointer = makePointer(windowNumber)
        panel.orderFrontRegardless()
        expiry = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            finish(false)
        }
    }
}

#if canImport(CanopyBrainClient)
struct GestureDecision: View {
    let text: String
    let finish: @MainActor (Bool) -> Void
    @KitState private var gate = ApprovalReadGate()

    var body: some View {
        ScrollView {
            Text(verbatim: ApprovalText.exact(text)).font(.body.monospaced())
                .onGeometryChange(for: ApprovalReach.self) { proxy in
                    let shown = proxy.bounds(of: .scrollView) ?? .zero
                    return ApprovalReach(length: proxy.size.height, seenTo: shown.maxY, visible: shown.height)
                } action: { reach in
                    gate.update(length: reach.length, seenTo: reach.seenTo, visible: reach.visible)
                }
        }.frame(height: 55)
        HStack {
            Text(gate.reachedEnd ? "Expires in 30 seconds" : "Scroll to see everything").font(.caption)
            Spacer()
            Button("Decline") { finish(false) }
            Button("Allow once") {}.buttonStyle(.borderedProminent)
                .disabled(!gate.reachedEnd)
                .accessibilityHint("Needs a mouse or trackpad click.")
                .overlay {
                    ApprovalClickSurface(isEnabled: gate.reachedEnd, pressing: { _ in }) {
                        if gate.reachedEnd { finish(true) }
                    }
                }
        }
    }
}
#endif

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

#if !canImport(CanopyBrainClient)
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
#endif
