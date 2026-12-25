import AppKit
import Vision
import CryptoKit

/// Bind the signed observation without retaining its JPEG in the executor.
struct GestureAppearance {
    let revision: UInt64
    private let digest: SHA256.Digest

    init(_ frame: CapturedObservationFrame, revision: UInt64) {
        self.revision = revision
        digest = SHA256.hash(data: frame.jpeg)
    }

    func matches(_ frame: CapturedObservationFrame, revision: UInt64) -> Bool {
        self.revision == revision && !frame.jpeg.isEmpty && digest == SHA256.hash(data: frame.jpeg)
    }

    /// An idle stream can age out while planning. Refresh only a missing frame,
    /// never a changed one, and keep the original signed observation as anchor.
    @MainActor func reviewFrame(
        bound: VisualFrameBinding, cached: CapturedObservationFrame?,
        refresh: @MainActor (Double) async throws -> CapturedObservationFrame?
    ) async -> CapturedObservationFrame? {
        guard !Task.isCancelled, revision == bound.layoutRevision else { return nil }
        let frame: CapturedObservationFrame
        if let cached { frame = cached }
        else if let still = try? await refresh(bound.timestamp) { frame = still }
        else { return nil }
        guard !Task.isCancelled, frame.timestamp >= bound.timestamp, frame.scope == bound.scope,
              frame.captureGeneration == bound.captureGeneration, frame.imageSizePx == bound.imageSizePx,
              frame.sample == bound.sample, matches(frame, revision: bound.layoutRevision) else { return nil }
        return frame
    }
}

/// Image and coordinates travel only from the native frame cache to the local panel.
package struct GesturePreview: Sendable {
    package let frame: CapturedObservationFrame
    package let start: CGPoint
    package let end: CGPoint?
    package let target: String
    package let effect: String
    /// Native facts for the local review only, such as both file locations.
    package var detail: String?

    init?(_ command: DesktopAction, frame: CapturedObservationFrame) {
        let a = command.args
        guard command.element == nil, let x = a.x, let y = a.y,
              a.text == nil, a.keys == nil, a.value == nil, a.position == nil, a.app == nil,
              a.count == nil, a.button == nil, a.ms == nil,
              let target = a.target, let effect = a.expect,
              [target, effect].allSatisfy({ !$0.isEmpty && $0.count <= 96 &&
                  $0.rangeOfCharacter(from: .controlCharacters) == nil }),
              let display = frame.scope.display, display.bounds.contains(frame.scope.bounds),
              frame.scope.windowID > 0, frame.seq > 0 else { return nil }
        self.frame = frame
        self.target = target
        self.effect = effect
        start = CGPoint(x: x, y: y)
        switch command.kind {
        case "reviewed_click" where a.dx == nil && a.dy == nil:
            end = nil
        case "reviewed_drag":
            guard let dx = a.dx, let dy = a.dy, dx != x || dy != y else { return nil }
            end = CGPoint(x: dx, y: dy)
        default: return nil
        }
        guard points != nil else { return nil }
    }

    var points: [CGPoint]? {
        let pixels = [start] + (end.map { [$0] } ?? [])
        let mapped = pixels.compactMap { frame.scope.axPoint(fromImagePixel: $0, imageSizePx: frame.imageSizePx) }
        return mapped.count == pixels.count ? mapped : nil
    }

    func accepts(_ fresh: CapturedObservationFrame, since: Double) -> Bool {
        fresh.scope == frame.scope && fresh.captureGeneration == frame.captureGeneration &&
        fresh.imageSizePx == frame.imageSizePx && fresh.seq != frame.seq &&
        fresh.timestamp >= since && fresh.timestamp > frame.timestamp
    }

    /// Both observations must match the exact preview. A stop while the
    /// review panel is open or capture is suspended voids the decision.
    @MainActor func approvedFrame(
        current: @MainActor () -> Bool,
        refresh: @MainActor () async -> CapturedObservationFrame?,
        review: @MainActor (GesturePreview) async -> Bool,
        pause: @MainActor () async -> Bool = { true }
    ) async -> CapturedObservationFrame? {
        guard current(), let before = await refresh(), unchanged(before), current(),
              await review(self), current(), await pause(), current(),
              let after = await refresh(),
              after.seq != before.seq, after.timestamp > before.timestamp, unchanged(after), current()
        else { return nil }
        return after
    }

    /// Compare decoded content rather than JPEG metadata or a sparse luma sample.
    func unchanged(_ fresh: CapturedObservationFrame) -> Bool {
        guard let before = Self.pixels(frame), let after = Self.pixels(fresh) else { return false }
        return before == after
    }

    static func pixels(_ frame: CapturedObservationFrame) -> Data? {
        guard let source = CGImageSourceCreateWithData(frame.jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              frame.imageSizePx == CGSize(width: image.width, height: image.height),
              image.width <= 4096, image.height <= 4096 else { return nil }
        var bytes = Data(count: image.width * image.height * 4)
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(image, in: CGRect(origin: .zero, size: frame.imageSizePx))
            return true
        }
        return ok ? bytes : nil
    }
}

struct VisualWord: Sendable, Equatable {
    let text: String
    let rect: CGRect

    static func read(_ frame: CapturedObservationFrame) async -> [Self] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        do { try VNImageRequestHandler(data: frame.jpeg, options: [:]).perform([request]) }
        catch { return [] }
        let size = frame.imageSizePx
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.8 else { return nil }
            let box = observation.boundingBox
            return Self(text: candidate.string, rect: CGRect(x: box.minX * size.width,
                y: (1 - box.maxY) * size.height, width: box.width * size.width, height: box.height * size.height))
        }
    }
}

extension GesturePreview {
    enum Operation: Equatable { case digit, toggle, selection, slider, file }

    var operation: Operation? {
        let app = frame.scope.bundle
        if end != nil {
            if target == "selection" && app == "com.apple.TextEdit" { return .selection }
            if ["Zoom", "Magnification", "Text Size", "Icon Size", "Font Size", "Thumbnail Size"].contains(target),
               let percent = Int(effect), String(percent) == effect, (0...100).contains(percent) { return .slider }
            if app == "com.apple.finder", ![target, effect].contains(where: { $0.contains("/") || $0.hasPrefix(".") }) {
                return .file
            }
        } else if app == "com.apple.calculator" {
            if target.utf8.count == 1, effect.utf8.count <= 9,
               (target + effect).utf8.allSatisfy({ (48...57).contains($0) }) { return .digit }
        } else if ["com.apple.finder", "com.apple.Preview", "com.apple.TextEdit"].contains(app),
                  AXPresentationPolicy.inverseTitle(target) == effect {
            return .toggle
        }
        return nil
    }

    func display(_ words: [VisualWord]) -> String? {
        let candidates = words.filter { $0.rect.maxY < frame.imageSizePx.height * 0.34 &&
            $0.rect.midX > frame.imageSizePx.width * 0.55 &&
            !$0.text.isEmpty && $0.text.utf8.allSatisfy { (48...57).contains($0) } }
        return candidates.count == 1 ? candidates[0].text : nil
    }

    func button(in words: [VisualWord], after: Bool = false) -> CGRect? {
        let size = frame.imageSizePx
        let label: String
        switch operation {
        case .digit:
            guard start.y > size.height * 0.4, let value = display(words) else { return nil }
            if after {
                guard value == effect else { return nil }
            } else {
                guard value != effect, (value == "0" ? target : value + target) == effect else { return nil }
            }
            label = target
        case .toggle:
            guard start.y > 16, start.y < size.height * 0.35,
                  !words.contains(where: { $0.text == (after ? target : effect) }) else { return nil }
            label = after ? effect : target
        default: return nil
        }
        let hits = words.filter { $0.text == label && (operation != .digit || $0.rect.minY > size.height * 0.4) }
        guard hits.count == 1, let rect = hits.first?.rect, rect.contains(start) else { return nil }
        return rect
    }

    func sliderMatches(_ slider: AXPresentationPolicy.Slider, rect: CGRect) -> Bool {
        guard let points, points.count == 2, rect.width >= 48, rect.width > 2 * rect.height,
              points.allSatisfy(rect.contains),
              let destination = slider.destination(label: target, percent: effect) else { return false }
        let tolerance = min(12, rect.width * 0.1)
        func matches(_ value: Double, _ point: CGPoint) -> Bool {
            let fraction = (value - slider.minimum) / (slider.maximum - slider.minimum)
            return abs(point.x - (rect.minX + fraction * rect.width)) <= tolerance
        }
        return matches(slider.value, points[0]) && matches(destination, points[1])
    }

    func selection(_ value: String, from first: NSRange, through last: NSRange) -> NSRange? {
        guard first.length > 0, last.length > 0,
              AXPresentationPolicy.editorRange(first, in: value) != nil,
              AXPresentationPolicy.editorRange(last, in: value) != nil else { return nil }
        let range = NSUnionRange(first, last)
        guard let indices = AXPresentationPolicy.editorRange(range, in: value),
              value[indices].utf16.elementsEqual(effect.utf16) else { return nil }
        return range
    }
}

extension AXUIElement {
    func character(at point: CGPoint) -> NSRange? {
        var position = point
        var result: CFTypeRef?
        var range = CFRange()
        guard let parameter = AXValueCreate(.cgPoint, &position),
              AXUIElementCopyParameterizedAttributeValue(self, kAXRangeForPositionParameterizedAttribute as CFString,
                                                        parameter, &result) == .success,
              let result, CFGetTypeID(result) == AXValueGetTypeID(),
              AXValueGetValue(result as! AXValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }
}

extension GesturePreview {
    func unobscured(at point: CGPoint, rows: [[String: Any]], passiveOverlayID: UInt32?) -> Bool {
        Self.unobscured(at: point, rows: rows, scope: frame.scope, passiveOverlayID: passiveOverlayID)
    }

    static func unobscured(at point: CGPoint, rows: [[String: Any]], scope: WindowCaptureScope,
                           passiveOverlayID: UInt32?) -> Bool {
        for row in rows {
            let id = row[kCGWindowNumber as String] as? UInt32
            let owner = row[kCGWindowOwnerPID as String] as? pid_t
            if let passiveOverlayID, passiveOverlayID > 0, id == passiveOverlayID,
               owner == ProcessInfo.processInfo.processIdentifier { continue }
            guard let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
            if rect.contains(point) { return id == scope.windowID && owner == scope.pid }
        }
        return false
    }

    /// The path is ordered from the hit up to (but excluding) the scoped window.
    /// An OCR label in a file row or document cannot establish a view control.
    struct ToggleNode {
        let role: String
        var label = ""
        var enabled = false
        var containsPoint = false
    }

    func matchesTogglePath(_ path: [ToggleNode]) -> Bool {
        guard operation == .toggle else { return false }
        var matched = false
        for node in path {
            switch node.role {
            case "AXStaticText" where !matched: continue
            case "AXGroup": continue
            case "AXToolbar" where matched: continue
            case "AXButton" where !matched && node.enabled && node.containsPoint && node.label == target:
                matched = true
            default: return false
            }
        }
        return matched
    }

    @MainActor private func toggleHit(_ hit: AXUIElement, at point: CGPoint, window: AXUIElement) -> Bool {
        var path: [ToggleNode] = []
        var node = hit
        while node != window {
            guard path.count < 10, node.element(kAXWindowAttribute) == window,
                  !node.sensitive, node.bool("AXHidden") != true,
                  let parent = node.element(kAXParentAttribute) else { return false }
            let role = node.string(kAXRoleAttribute)
            if role == kAXButtonRole {
                guard let bounds = AXTreeCrawler.frameAttribute(node), frame.scope.bounds.contains(bounds)
                else { return false }
                path.append(ToggleNode(role: role, label: node.rawLabel,
                                       enabled: node.bool(kAXEnabledAttribute) == true,
                                       containsPoint: bounds.contains(point)))
            } else {
                path.append(ToggleNode(role: role))
            }
            node = parent
        }
        return matchesTogglePath(path)
    }

    /// Require both WindowServer stacking and the system hit test to agree
    /// about ownership. Calculator digits can still use visual-only labels.
    @MainActor func frontmost(at point: CGPoint, window: AXUIElement, passiveOverlayID: UInt32?) -> Bool {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]],
              unobscured(at: point, rows: rows, passiveOverlayID: passiveOverlayID) else { return false }
        var hit: AXUIElement?
        var pid: pid_t = 0
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y),
                                                &hit) == .success, let hit,
              AXUIElementGetPid(hit, &pid) == .success, pid == frame.scope.pid,
              hit == window || hit.element(kAXWindowAttribute) == window,
              !hit.sensitive, hit.bool(kAXEnabledAttribute) != false else { return false }
        if operation == .toggle { return toggleHit(hit, at: point, window: window) }
        let role = hit.string(kAXRoleAttribute)
        if role == kAXButtonRole { return hit.rawLabel.isEmpty || hit.rawLabel == target }
        return ["AXWindow", "AXGroup", "AXToolbar", "AXStaticText", "AXUnknown"].contains(role)
    }
}
