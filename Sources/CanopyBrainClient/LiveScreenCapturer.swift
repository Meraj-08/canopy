import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Live macOS ScreenCaptureKit capturer that filters out password managers & excluded apps
/// at the OS compositor level and streams change-gated JPEG frames via `ScreenFramePipeline`.
public actor LiveScreenCapturer {
    private let pipeline: ScreenFramePipeline
    private var captureTask: Task<Void, Never>?
    public private(set) var isRunning = false
    public private(set) var framesSent: Int = 0

    public init(pipeline: ScreenFramePipeline = ScreenFramePipeline()) {
        self.pipeline = pipeline
    }

    /// Captures a single privacy-filtered screenshot of the main display via ScreenCaptureKit.
    public func captureOnce(force: Bool = false) async throws -> (seq: UInt32, jpeg: Data)? {
        try await Self.capture(using: pipeline, force: force)
    }

    // Older SDKs do not declare SCShareableContent Sendable. Keep all
    // ScreenCaptureKit objects in this nonisolated operation. Only the
    // encoded frame and sequence number cross back to the capture actor.
    private static func capture(using pipeline: ScreenFramePipeline, force: Bool) async throws -> (seq: UInt32, jpeg: Data)? {
        let privacy = await pipeline.privacyFilter
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { return nil }

        let excludedApps = content.applications.filter { app in
            !privacy.allowsWindow(bundleID: app.bundleIdentifier)
        }
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

        let config = SCStreamConfiguration()
        config.width = min(display.width, pipeline.config.maxDimensionPx)
        config.height = min(display.height, Int(Double(display.height) * (Double(config.width) / Double(max(1, display.width)))))
        config.showsCursor = true

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return await pipeline.process(image: image, timestamp: Date().timeIntervalSince1970, force: force)
    }

    /// Starts a periodic ScreenCaptureKit loop that emits only frames passing the 16×16 luma FrameGate.
    public func start(
        intervalSeconds: Double = 0.5,
        onFrame: @escaping @Sendable (UInt32, Data) async -> Void
    ) {
        stop()
        isRunning = true
        let clampedInterval = max(0.2, intervalSeconds)
        captureTask = Task { [weak self] in
            var first = true
            while !Task.isCancelled {
                guard let self else { break }
                if let result = try? await self.captureOnce(force: first) {
                    first = false
                    await self.incrementSent()
                    await onFrame(result.seq, result.jpeg)
                }
                try? await Task.sleep(for: .milliseconds(Int(clampedInterval * 1000)))
            }
        }
    }

    private func incrementSent() {
        framesSent += 1
    }

    public func stop() {
        captureTask?.cancel()
        captureTask = nil
        isRunning = false
    }
}
