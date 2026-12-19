import CoreGraphics
import Foundation
import ScreenCaptureKit

public struct CapturedObservationFrame: Sendable, Equatable {
    public let seq: UInt32
    public let jpeg: Data
    public let captureGeneration: UInt64
    public let scope: WindowCaptureScope
    public let display: DisplayGeometry?
    public let timestamp: Double

    public init(
        seq: UInt32,
        jpeg: Data,
        captureGeneration: UInt64,
        scope: WindowCaptureScope,
        display: DisplayGeometry? = nil,
        timestamp: Double = Date().timeIntervalSince1970
    ) {
        self.seq = seq
        self.jpeg = jpeg
        self.captureGeneration = captureGeneration
        self.scope = scope
        self.display = display ?? scope.display
        self.timestamp = timestamp
    }
}

public enum CaptureOutcome: Sendable, Equatable {
    case captured(CapturedObservationFrame)
    case blocked(CaptureInvalidationReason)
    case notRequested
}

/// On-demand, single-window capture. Never fall back to display capture.
public actor LiveScreenCapturer {
    private let pipeline: ScreenFramePipeline
    public private(set) var generation: UInt64 = 0
    public private(set) var isHeld: Bool = false
    public private(set) var holdReason: CaptureInvalidationReason?
    public private(set) var isRevoked: Bool = false
    public private(set) var activeScope: WindowCaptureScope?

    public init(pipeline: ScreenFramePipeline = ScreenFramePipeline()) {
        self.pipeline = pipeline
    }

    @discardableResult
    public func authorizeScope(_ scope: WindowCaptureScope) -> UInt64 {
        generation &+= 1
        activeScope = scope
        isHeld = false
        holdReason = nil
        isRevoked = false
        return generation
    }

    @discardableResult
    public func beginHold(reason: CaptureInvalidationReason = .captureHeld) -> UInt64 {
        generation &+= 1
        isHeld = true
        holdReason = reason
        return generation
    }

    @discardableResult
    public func releaseHold() -> UInt64 {
        generation &+= 1
        isHeld = false
        holdReason = nil
        return generation
    }

    @discardableResult
    public func invalidate(reason: CaptureInvalidationReason) -> UInt64 {
        generation &+= 1
        if reason == .scopeRevoked {
            isRevoked = true
            activeScope = nil
        } else if reason == .windowMoved || reason == .displayScaleChanged || reason == .secureControlDetected {
            activeScope = nil
        }
        return generation
    }

    public func currentBinding(
        mediaRequirement: MediaRequirement = .imageRequired,
        hasSecureControl: Bool = false
    ) -> CaptureGrantBinding {
        let omission: CaptureInvalidationReason?
        if isRevoked {
            omission = .scopeRevoked
        } else if isHeld {
            omission = holdReason ?? .captureHeld
        } else if hasSecureControl {
            omission = .secureControlDetected
        } else {
            omission = nil
        }
        let boundsArray = activeScope.map {
            [Double($0.bounds.minX), Double($0.bounds.minY), Double($0.bounds.width), Double($0.bounds.height)]
        }
        return CaptureGrantBinding(
            captureGeneration: generation,
            windowID: activeScope?.windowID == 0 ? nil : activeScope?.windowID,
            displayID: activeScope?.display?.id,
            displayScale: activeScope?.display?.scale,
            windowBounds: boundsArray,
            isHeld: isHeld,
            isRevoked: isRevoked,
            hasSecureControl: hasSecureControl,
            mediaRequirement: mediaRequirement,
            omissionReason: omission
        )
    }

    public func acceptFrame(
        seq: UInt32,
        jpeg: Data,
        captureGeneration: UInt64,
        scope: WindowCaptureScope,
        elements: [AXElementSnapshot] = [],
        hasScreenAccess: Bool = true
    ) -> CaptureOutcome {
        guard hasScreenAccess else { return .blocked(.permissionDenied) }
        guard !isRevoked else { return .blocked(.scopeRevoked) }
        guard !isHeld else { return .blocked(holdReason ?? .captureHeld) }
        guard captureGeneration == generation else { return .blocked(.staleGeneration) }
        if WindowCaptureScope.containsSecureControl(in: elements) {
            _ = invalidate(reason: .secureControlDetected)
            return .blocked(.secureControlDetected)
        }
        if let activeScope, let mismatch = activeScope.invalidationReason(comparedTo: scope) {
            _ = invalidate(reason: mismatch)
            return .blocked(mismatch)
        }
        guard !jpeg.isEmpty else { return .blocked(.windowAmbiguousOrMissing) }
        return .captured(CapturedObservationFrame(
            seq: seq,
            jpeg: jpeg,
            captureGeneration: captureGeneration,
            scope: scope,
            display: scope.display
        ))
    }

    public func captureOnce(scope: WindowCaptureScope) async throws -> (seq: UInt32, jpeg: Data)? {
        if case .captured(let frame) = try await captureIfAuthorized(scope: scope) {
            return (frame.seq, frame.jpeg)
        }
        return nil
    }

    public func captureIfAuthorized(
        scope: WindowCaptureScope,
        candidates: [WindowCaptureScope.Candidate]? = nil,
        elements: [AXElementSnapshot] = [],
        hasScreenAccess: Bool? = nil,
        imageProvider: (() async throws -> CGImage?)? = nil
    ) async throws -> CaptureOutcome {
        guard !Task.isCancelled else { return .blocked(.staleGeneration) }
        let authorized = hasScreenAccess ?? CGPreflightScreenCaptureAccess()
        guard authorized else { return .blocked(.permissionDenied) }
        guard !isRevoked else { return .blocked(.scopeRevoked) }
        guard !isHeld else { return .blocked(holdReason ?? .captureHeld) }

        if WindowCaptureScope.containsSecureControl(in: elements) {
            _ = invalidate(reason: .secureControlDetected)
            return .blocked(.secureControlDetected)
        }

        if let activeScope, let mismatch = activeScope.invalidationReason(comparedTo: scope) {
            _ = invalidate(reason: mismatch)
            return .blocked(mismatch)
        }

        let requestGeneration = generation
        let privacy = await pipeline.privacyFilter
        guard privacy.allowsWindow(bundleID: scope.bundle) else {
            _ = invalidate(reason: .scopeRevoked)
            return .blocked(.scopeRevoked)
        }

        let captured: (seq: UInt32, jpeg: Data, matchedWindowID: UInt32, matchedDisplay: DisplayGeometry?)?
        if let candidates {
            guard let index = scope.match(candidates, filter: privacy) else {
                let reason = scope.diagnoseMismatch(against: candidates, filter: privacy)
                _ = invalidate(reason: reason)
                return .blocked(reason)
            }
            let matched = candidates[index]
            guard let image = try await imageProvider?() else {
                return .blocked(.windowAmbiguousOrMissing)
            }
            guard !Task.isCancelled, !isRevoked, !isHeld, generation == requestGeneration else {
                return .blocked(isHeld ? (holdReason ?? .captureHeld) : (isRevoked ? .scopeRevoked : .staleGeneration))
            }
            guard let processed = await pipeline.process(image: image, force: true) else {
                return .blocked(.windowAmbiguousOrMissing)
            }
            captured = (processed.0, processed.1, matched.windowID, matched.display ?? scope.display)
        } else {
            guard let live = try await Self.capture(using: pipeline, scope: scope) else {
                return .blocked(.windowAmbiguousOrMissing)
            }
            captured = (live.0, live.1, live.2, scope.display)
        }

        guard let captured, !Task.isCancelled, !isRevoked, !isHeld, generation == requestGeneration else {
            return .blocked(isHeld ? (holdReason ?? .captureHeld) : (isRevoked ? .scopeRevoked : .staleGeneration))
        }
        let effectiveScope = WindowCaptureScope(
            pid: scope.pid,
            bundle: scope.bundle,
            windowID: scope.windowID != 0 ? scope.windowID : captured.matchedWindowID,
            bounds: scope.bounds,
            display: captured.matchedDisplay
        )
        return .captured(CapturedObservationFrame(
            seq: captured.seq,
            jpeg: captured.jpeg,
            captureGeneration: requestGeneration,
            scope: effectiveScope,
            display: captured.matchedDisplay
        ))
    }

    // Keep non-Sendable ScreenCaptureKit objects inside one operation on older SDKs.
    // Single-window filter only: never fall back to full-display capture.
    private static func capture(using pipeline: ScreenFramePipeline, scope: WindowCaptureScope) async throws -> (UInt32, Data, UInt32)? {
        let privacy = await pipeline.privacyFilter
        let displays = await MainActor.run { WindowDisplay.currentDisplayGeometries() }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let effectiveDisplays: [DisplayGeometry] = displays.isEmpty ? content.displays.map { disp in
            DisplayGeometry(
                id: disp.displayID,
                widthPt: Double(disp.width),
                heightPt: Double(disp.height),
                scale: 1.0,
                originX: Double(disp.frame.minX),
                originY: Double(disp.frame.minY)
            )
        } : displays
        let candidates = content.windows.map { window in
            WindowCaptureScope.Candidate(
                pid: window.owningApplication?.processID ?? 0,
                bundle: window.owningApplication?.bundleIdentifier ?? "",
                bounds: window.frame,
                layer: window.windowLayer,
                windowID: window.windowID,
                display: DisplayGeometry.containing(windowBounds: window.frame, in: effectiveDisplays),
                title: window.title ?? ""
            )
        }
        guard !Task.isCancelled, let index = scope.match(candidates, filter: privacy) else { return nil }
        let selected = content.windows[index]
        guard WindowCaptureScope.allowsText(selected.title ?? "") else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: selected)
        let config = SCStreamConfiguration()
        let size = selected.frame.size
        let scale = min(1, CGFloat(pipeline.config.maxDimensionPx) / max(size.width, size.height))
        config.width = max(1, Int(size.width * scale))
        config.height = max(1, Int(size.height * scale))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let processed = await pipeline.process(image: image, force: true) else { return nil }
        return (processed.0, processed.1, selected.windowID)
    }

    @discardableResult
    public func stop() -> UInt64 {
        generation &+= 1
        isHeld = false
        holdReason = nil
        isRevoked = true
        activeScope = nil
        return generation
    }
}
