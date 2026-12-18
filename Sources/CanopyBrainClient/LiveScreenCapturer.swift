import CoreGraphics
import Foundation
import ScreenCaptureKit

/// On-demand, single-window capture. Never fall back to display capture.
public actor LiveScreenCapturer {
    private let pipeline: ScreenFramePipeline
    private var generation: UInt64 = 0

    public init(pipeline: ScreenFramePipeline = ScreenFramePipeline()) {
        self.pipeline = pipeline
    }

    public func captureOnce(scope: WindowCaptureScope) async throws -> (seq: UInt32, jpeg: Data)? {
        let request = generation
        guard !Task.isCancelled, CGPreflightScreenCaptureAccess(),
              let image = try await Self.capture(using: pipeline, scope: scope),
              generation == request, !Task.isCancelled else { return nil }
        return image
    }

    // Keep non-Sendable ScreenCaptureKit objects inside one operation on older SDKs.
    private static func capture(using pipeline: ScreenFramePipeline, scope: WindowCaptureScope) async throws -> (UInt32, Data)? {
        let privacy = await pipeline.privacyFilter
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let candidates = content.windows.map { window in
            WindowCaptureScope.Candidate(pid: window.owningApplication?.processID ?? 0,
                                         bundle: window.owningApplication?.bundleIdentifier ?? "",
                                         bounds: window.frame, layer: window.windowLayer)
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
        return await pipeline.process(image: image, force: true)
    }

    public func stop() { generation &+= 1 }
}
