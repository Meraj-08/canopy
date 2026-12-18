import AppKit
import CoreGraphics
import Foundation

public struct CapturePrivacyFilter: Sendable, Equatable {
    public static let defaultExcludedBundleIDs: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
    ]

    public var targetAppBundleID: String?
    public var excludedBundleIDs: Set<String>

    public init(targetAppBundleID: String? = nil, excludedBundleIDs: Set<String> = Self.defaultExcludedBundleIDs) {
        self.targetAppBundleID = targetAppBundleID
        self.excludedBundleIDs = excludedBundleIDs
    }

    /// Returns true if a window belonging to `bundleID` is permitted to appear in captured frames.
    public func allowsWindow(bundleID: String) -> Bool {
        let normalized = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        if excludedBundleIDs.contains(where: { normalized.caseInsensitiveCompare($0) == .orderedSame }) { return false }
        if let target = targetAppBundleID, !target.isEmpty {
            return normalized.caseInsensitiveCompare(target) == .orderedSame
        }
        return true
    }
}

public struct CaptureEncodingConfig: Sendable, Equatable {
    public let maxDimensionPx: Int
    public let jpegQuality: Double
    public let diffThreshold: Double
    public let minIntervalSeconds: Double

    public init(
        maxDimensionPx: Int = 1440,
        jpegQuality: Double = 0.72,
        diffThreshold: Double = 0.015,
        minIntervalSeconds: Double = 0.35
    ) {
        self.maxDimensionPx = max(320, maxDimensionPx)
        self.jpegQuality = min(1.0, max(0.2, jpegQuality))
        self.diffThreshold = diffThreshold
        self.minIntervalSeconds = minIntervalSeconds
    }
}

/// Downscales, JPEG-encodes, and change-gates macOS screen frames before streaming to Canopy Brain.
public actor ScreenFramePipeline {
    public let config: CaptureEncodingConfig
    public var privacyFilter: CapturePrivacyFilter
    private var gate: FrameGate

    public init(config: CaptureEncodingConfig = CaptureEncodingConfig(), privacyFilter: CapturePrivacyFilter = CapturePrivacyFilter()) {
        self.config = config
        self.privacyFilter = privacyFilter
        self.gate = FrameGate(diffThreshold: config.diffThreshold, minIntervalSeconds: config.minIntervalSeconds)
    }

    public func updatePrivacyFilter(_ filter: CapturePrivacyFilter) {
        self.privacyFilter = filter
        self.gate.reset()
    }

    /// Accepts a CGImage, computes a lightweight 16x16 luma sample for FrameGate, and returns
    /// `(seq, jpegData)` only if the frame changed beyond `diffThreshold`.
    public func process(image: CGImage, timestamp: Double = Date().timeIntervalSince1970, force: Bool = false) -> (UInt32, Data)? {
        let sample = Self.lumaSample16x16(image)
        guard let seq = gate.evaluate(sample: sample, timestamp: timestamp, force: force) else {
            return nil
        }
        guard let jpeg = Self.encodeJPEG(image, maxDimension: config.maxDimensionPx, quality: config.jpegQuality) else {
            return nil
        }
        return (seq, jpeg)
    }

    public static func lumaSample16x16(_ image: CGImage) -> [UInt8] {
        let size = 16
        var pixels = [UInt8](repeating: 0, count: size * size)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        pixels.withUnsafeMutableBytes { ptr in
            if let ctx = CGContext(
                data: ptr.baseAddress,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: size,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) {
                ctx.interpolationQuality = .low
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            }
        }
        return pixels
    }

    public static func encodeJPEG(_ image: CGImage, maxDimension: Int, quality: Double) -> Data? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        let scale = min(1.0, Double(maxDimension) / Double(max(w, h)))
        let targetW = max(1, Int(Double(w) * scale))
        let targetH = max(1, Int(Double(h) * scale))

        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: targetW,
            pixelsHigh: targetH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .medium
        NSImage(cgImage: image, size: NSSize(width: targetW, height: targetH))
            .draw(in: NSRect(x: 0, y: 0, width: targetW, height: targetH))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
    }
}
