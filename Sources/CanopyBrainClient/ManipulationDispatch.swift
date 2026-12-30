import AppKit

/// Historical evidence only. No grant, permit, image or input closures leave dispatch.
/// A later action would still need its own approval and a new frame and AX scan.
@MainActor
package struct MotionVeto {
    let target: ManipulationBoundary.MotionIdentity
    let goal: CGPoint
    let frame: VisualFrameBinding
    let appearance: GestureAppearance
    private(set) weak var stream: WindowFrameStream?
    fileprivate let consent: UInt64
    let sameHit: @MainActor () -> Bool

    var current: Bool {
        guard let stream, stream.isStreaming, stream.consentRevision == consent,
              stream.currentGeneration == frame.captureGeneration,
              stream.currentLayoutRevision == frame.layoutRevision,
              stream.currentScope == frame.scope, !stream.hasPendingLocalNotice else { return false }
        let reading = stream.localMotionReading(movement: (frame, goal, true), exactRevision: true)
        return reading.valid && !reading.targetMotion && reading.signal?.kind != .invalidated &&
            stream.consentRevision == consent && !stream.hasPendingLocalNotice
    }
}

/// OS observations and effects used by the signed desktop manipulation route.
@MainActor
struct ManipulationBoundary {
    struct MotionIdentity: Equatable {
        let element: AnyHashable
        let role: String
        let frame: CGRect
        var parents: [AnyHashable] = []
    }

    struct InkControls {
        let window, canvas, pen, zoom: AnyHashable
        let scale: Double
        let transform: CGAffineTransform
    }

    struct Hit {
        var canvasID: AnyHashable?
        var inkControls: @MainActor () -> InkControls? = { nil }
        // Local only. Never serialized or accepted from a command.
        var motionIdentity: MotionIdentity?
        var namedControl = false
        var canvas: CGRect?
        var scroll: () -> [Double]? = { [] }
    }

    struct Window {
        let identity: InputTargetIdentity
        let title: String
        let current: () -> Bool
        let hit: (CGPoint) -> Hit?
        let containsLabel: (String) -> Bool?
        let focus: () async -> Bool
        var motionScan: () -> Bool = { false }
    }

    struct Image {
        let binding: VisualFrameBinding
        let preview: CapturedObservationFrame
        let current: () -> Bool
        let matchingTimestamp: () -> Double?
        let refresh: () async -> Bool
        var motionStream: WindowFrameStream?
        var now: () -> Double = { Date().timeIntervalSince1970 }
        var captureCanvas: @MainActor (CGRect) async -> CanvasPixels? = { _ in nil }
        var cachedCanvas: @MainActor (CGRect, Double) async -> (CanvasPixels, CanvasPixels)? = { _, _ in nil }
    }

    /// Command-local, so a refresh retry cannot clear a veto.
    @MainActor
    final class MovementCheck {
        private let image: Image
        private let goal: CGPoint
        private var observed = false
        private enum Decision { case proceed, targetMotion, unavailable }
        private var decision = Decision.proceed
        var stopped: Bool { decision != .proceed }
        var targetMotion: Bool { decision == .targetMotion }

        init(image: Image, goal: CGPoint) {
            self.image = image
            self.goal = goal
        }

        func stop() {
            decision = .unavailable
        }

        func allowsRevalidation(requireAppearance: Bool = false) -> Bool {
            if !stopped { decision = check(image.binding, requireAppearance: requireAppearance) }
            return !stopped
        }

        enum Observation { case sameTarget(MotionVeto), unconfirmed, cancelled }

        // Observation only. Never clear the command veto or replace its signed binding.
        func observe(_ pinned: MotionIdentity, in source: Window, allowed: () -> Bool) async -> Observation {
            guard allowed(), let stream = image.motionStream, let cache = stream.activeMotionCache,
                  !stream.hasPendingLocalNotice else { return .cancelled }
            // Only wait on this source. The normal refresh can restart capture or request a still.
            let consent = stream.consentRevision
            let cutoff = image.now()
            let publication = await cache.awaitFreshFrame(since: cutoff, now: cutoff, timeout: .milliseconds(160))
            guard allowed(), stream.activeMotionCache === cache else { return .cancelled }
            let appearance = GestureAppearance(image.preview, revision: image.binding.layoutRevision)
            guard let frame = publication, frame.timestamp >= cutoff,
                  frame.seq > image.preview.seq, frame.timestamp > image.preview.timestamp,
                  image.binding.canAdvance(to: frame, layoutRevision: stream.currentLayoutRevision),
                  frame.sample == image.binding.sample,
                  appearance.matches(frame, revision: stream.currentLayoutRevision) else { return .unconfirmed }
            guard !stream.hasPendingLocalNotice, stream.isCurrent(frame), allowed() else { return .cancelled }
            let scanStart = image.now()
            guard source.motionScan(), allowed() else { return .cancelled }
            guard let hit = source.hit(goal), !hit.namedControl, hit.motionIdentity == pinned else { return .unconfirmed }
            guard allowed(), !stream.hasPendingLocalNotice, stream.isCurrent(frame) else { return .cancelled }
            let fresh = VisualFrameBinding(frame, layoutRevision: image.binding.layoutRevision)
            guard check(fresh, requireAppearance: true, exactRevision: true) == .proceed,
                  Self.fresh(now: image.now(), scanStart: scanStart, timestamp: frame.timestamp) else { return .unconfirmed }
            guard stream.consentRevision == consent, allowed() else { return .cancelled }
            return .sameTarget(MotionVeto(target: pinned, goal: goal, frame: fresh,
                appearance: appearance, stream: stream, consent: consent, sameHit: { [goal] in
                    guard source.current(), let hit = source.hit(goal) else { return false }
                    return !hit.namedControl && hit.motionIdentity == pinned
                }))
        }

        static func fresh(now: Double, scanStart: Double, timestamp: Double) -> Bool {
            (0...BoundedMotionPolicy.maxAllowedAXAgeSeconds).contains(now - scanStart) &&
                (0...BoundedMotionPolicy.maxAllowedFrameAgeSeconds).contains(now - timestamp) &&
                abs(scanStart - timestamp) <= BoundedMotionPolicy.maxAllowedCrossModalSkewSeconds
        }

        private func check(_ binding: VisualFrameBinding, requireAppearance: Bool, exactRevision: Bool = false) -> Decision {
            guard let stream = image.motionStream else { return .unavailable }
            let reading = stream.localMotionReading(movement: (binding, goal, requireAppearance),
                                                    exactRevision: exactRevision)
            guard stream.isStreaming,
                  stream.currentScope == binding.scope,
                  stream.currentGeneration == binding.captureGeneration,
                  stream.currentLayoutRevision == binding.layoutRevision else { return .unavailable }
            if reading.targetMotion { return .targetMotion }
            guard reading.valid else { return .unavailable }
            // A still can precede the first sample. Losing an existing reading
            // cannot restore that initial state.
            guard let signal = reading.signal else { return observed ? .unavailable : .proceed }
            observed = true
            switch signal.kind {
            case .invalidated, .largeSceneChange: return .unavailable
            case .baseline, .staticScene: return .proceed
            case .moving, .subtleChange:
                // Detector bounds already include the window origin in AX points.
                guard let area = signal.windowPointBounds, !area.isEmpty else { return .unavailable }
                return area.contains(goal) ? .targetMotion : .proceed
            }
        }
    }

    let source: Window?
    let image: Image?
    let displays: @MainActor () -> [WindowDisplay]
    let windowAt: (String, CGPoint) -> Window?
    let windowOn: (String, String) -> Window?
    let driver: LiveCGEventDriver
    let opener: SafeTargetOpener
    let canPost: () -> Bool
}

@MainActor
enum ManipulationDispatch {
    nonisolated static let kinds: Set<String> = ["visual_act", "canvas", "cross_drag", "display_focus", "open_url", "open_folder"]
    static let imageKinds: Set<String> = ["visual_act", "canvas"]
    /// The 16 ms pace of the driver plus its live window and hit tests.
    private static let secondsPerWaypoint = 0.035

    static func run(
        _ action: DesktopAction, boundary os: ManipulationBoundary, authority: LiveExecutionAuthority, ink: PartialInkEvidence? = nil,
        current: @escaping @MainActor () -> Bool,
        approval: @MainActor (String, String, ActionConfirmation.Picture?) -> ((String) async -> Bool)?,
        forceReview: Bool, speed: CursorSpeedPreset,
        onMotionVeto: (MotionVeto) -> Void = { _ in },
        strokePoint: (@MainActor (CGPoint) -> Void)? = nil
    ) async -> DesktopResult {
        guard authority.mode == .drive, action.element == nil, !action.args.hasRepeat,
              !authority.hasUnresolvedWrite, current() else { return .refused("Manipulation requires current local Drive authority.") }

        let a = action.args
        if let ink {
            guard action.kind == "canvas", a.canvas_op == "draw", a.modifiers == nil,
                  ink.commandID != action.id, ink.valid else { return .refused("Check the interrupted drawing.") }
        }
        let mods = a.modifiers.map { $0.components(separatedBy: "+") } ?? []
        guard MacKeyMapper.parseModifiers(mods) != nil else { return .refused("Invalid modifiers.") }
        let outcome: NativeInputOutcome
        // Losing authority releases this driver directly, even while it waits between steps.
        authority.inputDriver = os.driver
        defer {
            os.driver.releaseAllHeldInputs()
            if authority.inputDriver === os.driver { authority.inputDriver = nil }
        }

        switch action.kind {
        case "open_url", "open_folder":
            guard let value = a.target else { return .refused("Missing open target.") }
            let prompt = approval(action.kind == "open_url" ? "Open this address?" : "Open this folder?", value, nil)
            let ask: (String) async -> Bool = { reason in
                guard current(), let prompt, await prompt(reason) else { return false }
                return current()
            }
            if action.kind == "open_url" {
                outcome = await os.opener.openURL(value, authority: authority, confirm: ask)
            } else {
                outcome = await os.opener.openFolder(value, authority: authority, confirm: ask)
            }

        case "display_focus":
            guard let selector = a.display, !selector.isEmpty, let name = a.app, let target = os.windowOn(name, selector),
                  current(), target.current() else { return .refused("No unique visible window on the requested display.") }
            if forceReview {
                guard let ask = approval("Focus this window?", target.title, nil),
                      await ask("This step needs your approval."), current(), target.current() else {
                    return .refused("Window focus declined or target changed.")
                }
            }
            let displays = os.displays()
            let topology = WindowDisplay.topologyRevision(for: displays)
            let request = DisplayTargetedFocusRequest(selector: selector, target: target.identity,
                                                       expectedTopologyRevision: topology)
            guard case .success = MultiDisplayCoordinateResolver.resolveTargetDisplay(
                selector: request.selector, target: request.target, displays: displays,
                expectedTopologyRevision: request.expectedTopologyRevision
            ), current(), target.current(), os.displays() == displays, authority.commitWrite() else {
                return .refused("The requested display or window changed.")
            }
            let focused = await target.focus()
            outcome = focused && authority.isActive && os.displays() == displays
                ? .verifiedSuccess("Focused the window on the requested display.")
                : .interrupted(.readbackMismatch("Window focus could not be verified."), stepsExecuted: 1, releasedInputs: 0)

        case "cross_drag":
            guard os.canPost(), let source = os.source, let start = point(a.x, a.y), let end = point(a.dx, a.dy),
                  let sourceName = a.app, let destName = a.dest_app,
                  let observed = os.windowAt(sourceName, start), observed.identity == source.identity,
                  let destination = os.windowAt(destName, end), source.identity.windowID != destination.identity.windowID,
                  source.identity.displayID != nil, destination.identity.displayID != nil,
                  let expected = a.expect, !expected.isEmpty, expected.count <= 96,
                  WindowCaptureScope.allowsText(expected), !AXControlPolicy.humanCheck(in: expected) else {
                return .refused("Cross-window drag needs two visible windows and an expected new destination label.")
            }
            let displays = os.displays()
            let request = CrossDisplayDragRequest(
                sourceSelector: a.display ?? "",
                destinationSelector: a.dest_display ?? "",
                sourceTarget: source.identity, destinationTarget: destination.identity,
                sourceCoordinate: .axPoint(start), destinationCoordinate: .axPoint(end),
                modifiers: mods, speed: speed, expectedTopologyRevision: WindowDisplay.topologyRevision(for: displays),
                allowCrossApplication: true, requireVerification: true)
            func endpoints() -> Bool {
                current() && os.canPost() && source.current() && destination.current() &&
                    source.hit(start) != nil && destination.hit(end) != nil
            }
            guard endpoints(), destination.containsLabel(expected) == false,
                  let ask = approval("Drag between these windows?",
                    "\(sourceName) · \(source.title) (\(Int(start.x)), \(Int(start.y))) → \(destName) · \(destination.title) (\(Int(end.x)), \(Int(end.y)))", nil),
                  await ask("The drop should add “\(expected)” to the destination."),
                  endpoints(), destination.containsLabel(expected) == false else {
                return .refused("Cross-window drag declined, obscured, or destination readback unavailable.")
            }
            outcome = await os.driver.crossDisplayDrag(request, displaysProvider: { os.displays() }, authority: authority,
                verifySourceTarget: { current() && os.canPost() && source.current() ? source.identity : nil },
                verifyDestinationTarget: { destination.current() ? destination.identity : nil },
                confirm: { _ in endpoints() },
                verifyUnobscured: { point, target in
                    (target == source.identity ? source : destination).hit(point) != nil
                }, verifyReadback: {
                    for attempt in 0..<8 {
                        guard !Task.isCancelled, authority.isActive, destination.current(), os.displays() == displays else {
                            return .mismatch("Destination changed after the drop.")
                        }
                        if destination.containsLabel(expected) == true {
                            return .verified("The expected new label appeared in the destination window.")
                        }
                        if attempt < 7 { try? await Task.sleep(for: .milliseconds(80)) }
                    }
                    return .unchanged
                })

        case "visual_act", "canvas":
            guard os.canPost(), let source = os.source, let image = os.image,
                  image.binding.hasScopedImage, image.binding.scope.windowID == source.identity.windowID,
                  image.binding.seq > 0, let permit = action.permit, permit.frameSeq == Int(image.binding.seq),
                  permit.windowID == source.identity.windowID,
                  permit.captureGeneration == source.identity.captureGeneration,
                  let point = point(a.x, a.y) else {
                return .refused("A matched image of the current window is required.")
            }
            let endPixel = Self.point(a.dx, a.dy)
            let end = endPixel.flatMap { map($0, image.binding) }
            let displays = os.displays()
            guard let id = source.identity.displayID,
                  case .resolved(let display, _) = WindowDisplay.resolveDisplay(id: id, in: displays) else {
                return .refused("The window display is unavailable.")
            }
            let startPixel: CGPoint
            if action.kind == "visual_act", let space = a.value {
                guard let selector = a.display, let button = a.button, MouseClickRequest.allowedButtons.contains(button),
                      case .success(let selected) = MultiDisplayCoordinateResolver.resolveTargetDisplay(
                        selector: selector, target: source.identity, displays: displays,
                        expectedTopologyRevision: WindowDisplay.topologyRevision(for: displays)),
                      let coordinate = displayCoordinate(point, space: space, display: selected),
                      case .success(let ax) = MultiDisplayCoordinateResolver.resolvePoint(
                        coordinate, on: selected, target: source.identity) else {
                    return .refused("The point is outside the requested display or window.")
                }
                let bounds = image.binding.scope.bounds
                startPixel = CGPoint(x: (ax.x - bounds.minX) / bounds.width * image.binding.imageSizePx.width,
                                     y: (ax.y - bounds.minY) / bounds.height * image.binding.imageSizePx.height)
            } else {
                startPixel = point
            }
            guard let start = map(startPixel, image.binding) else { return .refused("Point is outside the window image.") }
            let movement = action.kind == "visual_act" && a.operation == "move"
                ? ManipulationBoundary.MovementCheck(image: image, goal: start) : nil
            func refresh() async -> Bool {
                guard movement?.allowsRevalidation() != false else { return false }
                let refreshed = await image.refresh()
                // Check even on failure, before the driver can retry.
                return movement?.allowsRevalidation() != false && refreshed
            }
            func ready() -> Bool {
                current() && os.canPost() && source.current() && image.current() && os.displays() == displays &&
                    (authority.hasUnresolvedWrite || image.matchingTimestamp() != nil)
            }
            let revision = authority.activeRevision
            func active() -> Bool {
                !Task.isCancelled && revision != nil && authority.activeRevision == revision &&
                    authority.stopTimingSnapshot().stopRequestedAt == nil
            }
            let veto = "Motion at the target stopped the move."
            guard await refresh(), ready() else {
                if movement?.targetMotion == true && active() { return .refused(veto) }
                return .refused("Window image changed.", refresh: movement?.stopped != true)
            }
            let name = a.target ?? "Canvas \(a.canvas_op ?? "")"
            var description = [source.title, name, a.operation, a.value, a.modifiers].compactMap { $0 }
            if let count = a.count, count > 1 { description.append("\(count) clicks") }
            if let button = a.button { description.append("\(button) button") }
            if let x = a.dx, let y = a.dy {
                let coordinate = a.operation == "scroll" ? "Scroll by" : "End point"
                if action.kind == "canvas" || ["drag", "scroll"].contains(a.operation ?? "") {
                    description.append("\(coordinate) (\(x), \(y))")
                }
            }
            if a.canvas_op == "zoom", let delta = a.dy { description.append("Zoom delta \(delta)") }
            if let display = a.display { description.append(display) }
            let picture = ActionConfirmation.Picture(jpeg: image.preview.jpeg, point: startPixel,
                size: CGPoint(x: image.binding.imageSizePx.width, y: image.binding.imageSizePx.height))
            let prompt = approval(action.kind == "canvas" ? "Apply this canvas gesture?" : "Use the marked point?",
                                  description.joined(separator: " · "), picture)
            let ask: (String) async -> Bool = { reason in
                guard ready(), let prompt, await prompt(reason), current(), await refresh() else { return false }
                return ready()
            }
            if action.kind == "visual_act" {
                guard let operation = visual(a, end: endPixel, mods: mods, speed: speed),
                      a.display?.isEmpty != true else { return .refused("Invalid visual operation.") }
                if a.display != nil {
                    guard case .click = operation else { return .refused("A visual display selector requires a click.") }
                }
                let request = VisualCoordinateRequest(
                    scope: image.binding.scope, imageSizePx: image.binding.imageSizePx, frameSeq: image.binding.seq,
                    captureGeneration: source.identity.captureGeneration, layoutRevision: image.binding.layoutRevision,
                    frameTimestamp: image.preview.timestamp, pixelPoint: startPixel, operation: operation,
                    targetDescription: name)
                let moving = operation == .move
                var pinned: ManipulationBoundary.MotionIdentity?
                var cutoff = image.preview.timestamp
                outcome = await os.driver.performVisualCoordinate(request, authority: authority, displays: displays,
                    sampleSnapshot: {
                        guard ready() else { return nil }
                        let scanStart = image.now()
                        guard !moving || source.motionScan(), let hit = source.hit(start) else { return nil }
                        if moving {
                            guard let identity = hit.motionIdentity, identity.frame.contains(start),
                                  !identity.role.isEmpty, pinned == nil || pinned == identity,
                                  current(), image.current(), os.canPost(), os.displays() == displays else { return nil }
                            pinned = identity
                        }
                        var named = hit.namedControl
                        if case .drag = operation {
                            guard let end, let last = source.hit(end) else { return nil }
                            named = named || last.namedControl
                        }
                        let timestamp = authority.hasUnresolvedWrite && !moving ? nil : image.matchingTimestamp()
                        // The motion lookup can walk AX and list windows to check consent.
                        // Include that time in both evidence ages and the validator snapshot.
                        guard !moving || movement?.allowsRevalidation(requireAppearance: true) == true else { return nil }
                        let now = image.now()
                        if moving {
                            guard let timestamp, timestamp >= cutoff,
                                  ManipulationBoundary.MovementCheck.fresh(now: now, scanStart: scanStart, timestamp: timestamp)
                            else { return nil }
                        }
                        return VisualTargetVerificationSnapshot(currentScope: image.binding.scope,
                            currentGeneration: source.identity.captureGeneration, currentLayoutRevision: image.binding.layoutRevision,
                            nowTimestamp: now, hitAccessibleIsInteractiveNamedControl: named,
                            framePixelsUnchanged: timestamp != nil, matchingFrameTimestamp: timestamp)
                    }, confirm: ask, displaySelector: a.display, displaysProvider: { os.displays() },
                    allowAppearanceChangeAfterWrite: !moving, refreshMovement: {
                        guard let movement, !movement.stopped else { return false }
                        guard current(), os.canPost(), source.current(), image.current() else {
                            // A missing frame can be retried. Lost scope or authority
                            // ends this move even if the next lookup succeeds.
                            movement.stop()
                            return false
                        }
                        cutoff = image.now()
                        return await refresh()
                    })
                if let movement, movement.targetMotion, !outcome.ok, active() {
                    // A posted step remains unresolved through endCommand and broker settlement.
                    guard outcome.dispatchCertainty == .notSent, outcome.stepsExecuted == 0,
                          !authority.hasUnresolvedWrite else {
                        return .failure("\(veto) Pointer movement may have occurred. Check the window before continuing.")
                    }
                    guard let pinned else { return .refused(veto) }
                    let observed = await movement.observe(pinned, in: source) {
                        active() && current() && source.current() && image.current() &&
                            os.displays() == displays && !authority.hasUnresolvedWrite && active()
                    }
                    guard active() else { return .refused("Movement cancelled or scope lost.") }
                    switch observed {
                    case .cancelled:
                        return .refused("Movement cancelled or scope lost.")
                    case .unconfirmed:
                        return .refused("\(veto) The target could not be confirmed. Verify and authorize a new action.")
                    case .sameTarget(let pin):
                        onMotionVeto(pin)
                        return .refused("\(veto) A fresh check found the same accessible element at that point. Verify and authorize a new action.")
                    }
                }
            } else {
                guard let operation = canvas(a, start: start, end: end, image: image.binding, mods: mods, speed: speed),
                      let initial = source.hit(start), let bounds = initial.canvas, let scroll = initial.scroll() else {
                    return .refused("No accessible canvas surface at the marked point.")
                }
                let (gesture, points) = operation
                if let ink, points != ink.tail { return .refused("The remaining path changed.") }
                func surface() -> InkSurface? {
                    guard a.canvas_op == "draw", mods.isEmpty, source.identity.documentPath?.isEmpty == false,
                          let hit = source.hit(start), hit.canvas == bounds, !hit.namedControl,
                          let controls = hit.inkControls(), hit.canvasID == controls.canvas,
                          let offsets = hit.scroll(), offsets == scroll else { return nil }
                    return InkSurface(window: controls.window, canvas: controls.canvas, pen: controls.pen,
                                      zoom: controls.zoom, scale: controls.scale, transform: controls.transform,
                                      scroll: offsets,
                                      bounds: bounds, target: source.identity, displays: displays)
                }
                var baseline: InkBaseline?
                var original: InkSurface?
                let request = CanvasRequest(surface: CanvasSurface(target: source.identity, canvasBounds: bounds),
                                            operation: gesture, reviewRequired: forceReview || ink != nil)
                func onCanvas(_ point: CGPoint) -> Bool {
                    guard display.containsPointSafely(point), let hit = source.hit(point) else { return false }
                    guard hit.canvas == bounds && !hit.namedControl else { return false }
                    guard let ink else { return true }
                    return hit.canvasID == ink.surface.canvas && hit.scroll() == scroll
                }
                var writingTime = 0.0
                if let strokes = gesture.drawingStrokes {
                    writingTime = Double(strokes.reduce(0) { $0 + $1.count })
                        * secondsPerWaypoint
                }
                // The permit covers the whole drawing. Never start words it cannot finish.
                func timeAllows() -> Bool { Date().timeIntervalSince1970 + writingTime < permit.expiresAt }
                let tooLong = "This drawing needs more time than one approval allows. Try a shorter path or phrase."
                guard timeAllows() else { return .refused(tooLong) }
                for (index, point) in points.enumerated() {
                    // Hit tests are slow. Let Stop and takeover run between them.
                    if index % 16 == 15 { await Task.yield() }
                    guard current(), onCanvas(point) else { return .refused("Gesture leaves the unobscured canvas.") }
                }
                func inkCurrent() -> Bool {
                    guard let ink else { return true }
                    guard ink.valid, (authority.strokePlan?.revision ?? 0) == 0 else { return false }
                    guard let live = surface() else { return false }
                    return ink.surface.matches(live)
                }
                var expired = false
                let timedAsk: (String) async -> Bool = { reason in
                    guard await ask(reason) else { return false }
                    expired = !timeAllows()
                    return !expired
                }
                var before: CanvasPixels?
                var paths: [[CGPoint]] = []
                var firstMark: Double?
                let needsPixels = a.canvas_op != "zoom"
                let drawn = await os.driver.performCanvas(request, commandID: action.id, authority: authority, displays: displays,
                    verifyTarget: {
                        ready() && inkCurrent() &&
                            points.first.map(onCanvas) == true && points.last.map(onCanvas) == true
                            ? source.identity : nil
                    }, confirm: timedAsk, prepareCanvas: {
                        guard needsPixels else { return true }
                        let read = image.captureCanvas
                        @MainActor func capture() async -> CanvasPixels? {
                            await CanvasVerification.bounded(authority) { await read(bounds) }
                        }
                        if let ink {
                            guard await ink.verify(points: points, current: {
                                ready() && timeAllows() ? surface() : nil
                            }, capture: {
                                before = await capture()
                                return before
                            }) else { return false }
                        } else {
                            let candidate = points.count >= 3 ? surface() : nil
                            before = await capture()
                            if let candidate, let before {
                                let window = image.binding.scope.bounds
                                baseline = await Task.detached {
                                    InkBaseline(before, window: window, canvas: bounds, points: points)
                                }.value
                                if let live = surface(), candidate.matches(live) { original = candidate }
                            }
                        }
                        expired = !timeAllows()
                        return !expired && ready() && initial.scroll() == scroll
                    }, postedPoint: { point, down in
                        if let original, let baseline {
                            authority.strokePlan?.postedInk(point, surface: original, baseline: baseline)
                        }
                        if paths.isEmpty { firstMark = authority.lastWriteTimestamp }
                        if down { paths.append([point]) }
                        else { paths[paths.count - 1].append(point) }
                        strokePoint?(point)
                    }, verifyPoint: { onCanvas($0) })
                if expired { return .refused("The approval left too little time to finish writing. Ask again.") }
                let check = CanvasVerification(window: image.binding.scope.bounds, canvas: bounds,
                                               operation: gesture, paths: paths)
                func stable() -> Bool {
                    inkCurrent() && image.current() && os.displays() == displays && source.current() &&
                        onCanvas(start) && points.last.map(onCanvas) == true && initial.scroll() == scroll
                }
                if !drawn.ok || check.shortened, !drawn.finishedUnread, drawn.stepsExecuted > 0, !paths.isEmpty {
                    var progress = "I couldn’t check how much of the drawing is visible."
                    if let firstMark, stable(), let (first, last) = await image.cachedCanvas(bounds, firstMark),
                       let result = await Task.detached(operation: { check.compare(first, last) }).value,
                       stable(), result.percent > 0 {
                        progress = "I saw changes along \(result.percent)% of the requested path before stopping."
                    }
                    return .interruptedInput(progress, steps: drawn.stepsExecuted, released: drawn.releasedHeldInputs)
                }
                if drawn.ok && needsPixels {
                    let unknown = DesktopResult.failure("The gesture was sent, but I lost sight of the canvas. Check the window.")
                    guard let before else { return unknown }
                    let resumed = ink?.baseline
                    let result = await CanvasVerification.bounded(authority) { () -> CanvasVerification.Result? in
                        for attempt in 0..<3 {
                            if attempt > 0 { try? await Task.sleep(for: .milliseconds(65)) }
                            guard !Task.isCancelled, authority.isActive, current(), stable(),
                                  let after = await image.captureCanvas(bounds),
                                  !Task.isCancelled, authority.isActive, current(), stable(),
                                  let result = await Task.detached(operation: { check.compare(before, after) }).value
                            else { return nil }
                            if let resumed, result.verified {
                                guard await Task.detached(operation: {
                                    resumed.matches(after, through: resumed.points.count - 1, completedFrom: before)
                                }).value else { return nil }
                            }
                            if result.verified || attempt == 2 { return result }
                        }
                        return nil
                    }
                    guard let result, current(), stable() else { return unknown }
                    if result.verified {
                        return .success(paths.isEmpty ? "I saw the requested canvas change." : "I saw the drawing along the sent path.")
                    }
                    if !paths.isEmpty {
                        // Unverified drawing/handwriting must keep the native write fence
                        // (LiveExecutionAuthority.hasUnresolvedWrite + ExecutionBroker.unresolved)
                        // until explicit human reconciliation.
                        return .failure("I sent the gesture but couldn’t verify the change on the canvas.")
                    }
                    return .dispatched("I sent the gesture but couldn’t verify the change on the canvas.", changed: false)
                }
                outcome = drawn
            }
        default:
            return .refused("Unsupported manipulation.")
        }
        if outcome.ok, ["open_url", "open_folder"].contains(action.kind) {
            return .dispatched("macOS accepted the approved open request.", changed: false)
        }
        if outcome.verified { return .success(outcome.evidence) }
        if outcome.ok { return .dispatched(outcome.evidence, changed: false) }
        let message = outcome.error?.localizedDescription ?? "Desktop input failed."
        if outcome.stepsExecuted > 0, stopsPartway(action), !outcome.finishedUnread {
            return .interruptedInput(message, steps: outcome.stepsExecuted, released: outcome.releasedHeldInputs)
        }
        return outcome.dispatchCertainty == .notSent && !authority.hasUnresolvedWrite ? .refused(message) : .failure(message)
    }

    /// Strokes and drags. The brain accepts a partial change for exactly these.
    private static func stopsPartway(_ action: DesktopAction) -> Bool {
        ["canvas", "cross_drag"].contains(action.kind) || (action.kind == "visual_act" && action.args.operation == "drag")
    }

    private static func point(_ x: Int?, _ y: Int?) -> CGPoint? {
        guard let x, let y, (-100_000...100_000).contains(x), (-100_000...100_000).contains(y) else { return nil }
        return CGPoint(x: x, y: y)
    }

    private static func map(_ point: CGPoint, _ image: VisualFrameBinding) -> CGPoint? {
        image.scope.axPoint(fromImagePixel: point, imageSizePx: image.imageSizePx)
    }

    private static func displayCoordinate(_ point: CGPoint, space: String,
                                          display: WindowDisplay) -> DisplayCoordinate? {
        switch space {
        case "ax": return .axPoint(point)
        case "display_local": return .displayLocal(point)
        case "normalized": return .normalized(nx: point.x / 10_000, ny: point.y / 10_000, withinWorkArea: false)
        case "backing_pixel":
            guard point.x >= 0, point.y >= 0 else { return nil }
            return .axPoint(display.backingPixelToAXPoint(point))
        default: return nil
        }
    }

    private static func visual(_ args: DesktopAction.Arguments, end: CGPoint?, mods: [String],
                               speed: CursorSpeedPreset) -> VisualCoordinateOperation? {
        switch args.operation {
        case "click":
            return .click(button: args.button ?? "left", clickCount: args.count ?? 1, modifiers: mods)
        case "double", "triple":
            let count = args.operation == "double" ? 2 : 3
            guard args.button ?? "left" == "left", args.count ?? count == count else { return nil }
            return .click(clickCount: count, modifiers: mods)
        case "right", "middle":
            guard let button = args.operation, args.button ?? button == button, args.count ?? 1 == 1 else { return nil }
            return .click(button: button, modifiers: mods)
        case "move":
            return mods.isEmpty ? .move : nil
        case "drag":
            return end.map { .drag(endPixel: $0, modifiers: mods, speed: speed) }
        case "scroll":
            return end.map { .scroll(dx: $0.x, dy: $0.y, steps: 10, modifiers: mods) }
        default:
            return nil
        }
    }

    private static func canvas(_ a: DesktopAction.Arguments, start: CGPoint, end: CGPoint?, image: VisualFrameBinding,
                               mods: [String], speed: CursorSpeedPreset) -> (CanvasOperation, [CGPoint])? {
        if a.canvas_op == "zoom", let delta = a.dy, mods.count == 1 {
            return (.zoom(anchor: start, delta: Double(delta), modifier: mods[0]), [start])
        }
        guard let end else { return nil }
        switch a.canvas_op {
        case "draw":
            guard let raw = a.points, raw.utf8.count <= 4096 else { return nil }
            let pairs = raw.split(separator: ";", omittingEmptySubsequences: false)
            guard (2...CanvasRequest.maxDrawPoints).contains(pairs.count) else { return nil }
            let points = pairs.compactMap { pair -> CGPoint? in
                let xy = pair.split(separator: ",", omittingEmptySubsequences: false)
                guard xy.count == 2, let pixel = point(Int(xy[0]), Int(xy[1])) else { return nil }
                return map(pixel, image)
            }
            guard points.count == pairs.count, points.first == start, points.last == end else { return nil }
            return (.dragDraw(points: points, modifiers: mods, speed: speed), points)
        case "handwriting":
            guard mods.isEmpty, let text = a.value, text.count <= OverlayInk.maxCharacters else { return nil }
            let area = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                              width: abs(end.x - start.x), height: abs(end.y - start.y)).insetBy(dx: 1, dy: 1)
            guard !area.isNull, let strokes = try? CanvasStrokePlanner.handwriting(text, in: area) else { return nil }
            return (.drawStrokes(strokes: strokes, speed: speed), strokes.flatMap { $0 })
        case "pan":
            guard mods.isEmpty else { return nil }
            let mode: CanvasPanMode
            switch a.value {
            case "space": mode = .spaceDrag
            case "middle": mode = .middleDrag
            case "scroll": mode = .scrollWheel()
            default: return nil
            }
            return (.pan(start: start, end: end, mode: mode, speed: speed), [start, end])
        case "resize": return (.resize(handleStart: start, handleEnd: end, modifiers: mods, speed: speed), [start, end])
        case "marquee": return (.marqueeSelect(origin: start, end: end, modifiers: mods, speed: speed), [start, end])
        default: return nil
        }
    }
}
