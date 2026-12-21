import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

public struct CapturedObservationFrame: Sendable, Equatable {
    public let seq: UInt32
    public let jpeg: Data
    public let captureGeneration: UInt64
    public let scope: WindowCaptureScope
    public let display: DisplayGeometry?
    public let sample: [UInt8]
    public let timestamp: Double
    public let imageSizePx: CGSize

    public init(
        seq: UInt32,
        jpeg: Data,
        captureGeneration: UInt64,
        scope: WindowCaptureScope,
        display: DisplayGeometry? = nil,
        sample: [UInt8] = [],
        timestamp: Double = Date().timeIntervalSince1970,
        imageSizePx: CGSize? = nil
    ) {
        self.seq = seq
        self.jpeg = jpeg
        self.captureGeneration = captureGeneration
        self.scope = scope
        self.display = display ?? scope.display
        self.sample = sample
        self.timestamp = timestamp
        self.imageSizePx = imageSizePx ?? LiveScreenCapturer.pixelSize(for: scope, maxDimension: 1440)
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

        let sample: [UInt8]
        let imageSize: CGSize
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
            sample = ScreenFramePipeline.lumaSample16x16(image)
            imageSize = ScreenFramePipeline.jpegPixelSize(image, maxDimension: pipeline.config.maxDimensionPx)
            captured = (processed.0, processed.1, matched.windowID, matched.display ?? scope.display)
        } else {
            guard let (image, id, resolvedDisplay) = try await Self.capture(scope: scope, pipeline: pipeline,
                                                                           maxDimension: pipeline.config.maxDimensionPx),
                  let processed = await pipeline.process(image: image, force: true) else {
                return .blocked(.windowAmbiguousOrMissing)
            }
            sample = ScreenFramePipeline.lumaSample16x16(image)
            imageSize = ScreenFramePipeline.jpegPixelSize(image, maxDimension: pipeline.config.maxDimensionPx)
            captured = (processed.0, processed.1, id, resolvedDisplay ?? scope.display)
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
            display: captured.matchedDisplay,
            sample: sample,
            imageSizePx: imageSize
        ))
    }

    /// Recovers from a same-window layout change (resize, move, mixed-DPI relocation) without broadening capture.
    /// Advances capture generation so pre-layout frames are rejected, and captures a fresh scoped frame if authorized.
    public func recoverLayoutIfSameWindow(
        candidateScope: WindowCaptureScope,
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
        guard let previous = activeScope, previous.canRecoverLayout(to: candidateScope) else {
            _ = invalidate(reason: .scopeRevoked)
            return .blocked(.scopeRevoked)
        }
        let request = generation
        let privacy = await pipeline.privacyFilter
        guard !Task.isCancelled, request == generation, activeScope == previous,
              !isHeld, !isRevoked else { return .blocked(.staleGeneration) }
        if let candidates {
            guard let index = candidateScope.match(candidates, filter: privacy),
                  previous.canRecoverLayout(against: candidates[index], filter: privacy) else {
                let reason = candidateScope.diagnoseMismatch(against: candidates, filter: privacy)
                _ = invalidate(reason: reason)
                return .blocked(reason)
            }
        }
        guard await pipeline.advanceLayoutIfActive() else { return .blocked(.scopeRevoked) }
        guard !Task.isCancelled, request == generation, activeScope == previous,
              !isHeld, !isRevoked else { return .blocked(.staleGeneration) }
        _ = authorizeScope(candidateScope)
        return try await captureIfAuthorized(
            scope: candidateScope,
            candidates: candidates,
            elements: elements,
            hasScreenAccess: authorized,
            imageProvider: imageProvider
        )
    }

    static func pixelSize(for scope: WindowCaptureScope, maxDimension: Int) -> CGSize {
        let size = scope.bounds.size
        guard size.width > 0, size.height > 0, maxDimension > 0 else { return .zero }
        let scale = min(scope.display?.scale ?? 1, CGFloat(maxDimension) / max(size.width, size.height))
        return CGSize(
            width: CGFloat(max(1, Int(size.width * scale))),
            height: CGFloat(max(1, Int(size.height * scale)))
        )
    }

    public func captureObservation(scope: WindowCaptureScope) async throws
        -> (seq: UInt32, jpeg: Data, sample: [UInt8])? {
        guard case .captured(let frame) = try await captureIfAuthorized(scope: scope) else { return nil }
        return (frame.seq, frame.jpeg, frame.sample)
    }

    public func sample(scope: WindowCaptureScope) async throws -> [UInt8]? {
        let request = generation
        guard !Task.isCancelled, !isHeld, !isRevoked, activeScope == scope, CGPreflightScreenCaptureAccess(),
              let (image, id, _) = try await Self.capture(scope: scope, pipeline: pipeline, maxDimension: 128),
              scope.windowID == 0 || id == scope.windowID,
              generation == request, !Task.isCancelled else { return nil }
        return ScreenFramePipeline.lumaSample16x16(image)
    }

    // Keep non-Sendable ScreenCaptureKit objects inside one operation on older SDKs.
    private static func capture(scope: WindowCaptureScope, pipeline: ScreenFramePipeline,
                                maxDimension: Int) async throws -> (CGImage, UInt32, DisplayGeometry?)? {
        let privacy = await pipeline.privacyFilter
        guard let resolved = try await resolveWithDisplay(scope: scope, privacy: privacy) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: resolved.window)
        let config = configuration(scope: scope, maxDimension: maxDimension)
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return (image, resolved.window.windowID, resolved.display)
    }

    static func resolve(scope: WindowCaptureScope, privacy: CapturePrivacyFilter) async throws -> SCWindow? {
        try await resolveWithDisplay(scope: scope, privacy: privacy)?.window
    }

    static func resolveWithDisplay(
        scope: WindowCaptureScope,
        privacy: CapturePrivacyFilter
    ) async throws -> (window: SCWindow, display: DisplayGeometry?)? {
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
        guard selected.isOnScreen, selected.windowID != 0, WindowCaptureScope.allowsText(selected.title ?? "") else { return nil }
        return (selected, candidates[index].display)
    }

    static func configuration(scope: WindowCaptureScope, maxDimension: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let size = scope.bounds.size
        let scale = min(scope.display?.scale ?? 1, CGFloat(maxDimension) / max(size.width, size.height))
        config.width = max(1, Int(size.width * scale))
        config.height = max(1, Int(size.height * scale))
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsSingleWindow = true
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        return config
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
