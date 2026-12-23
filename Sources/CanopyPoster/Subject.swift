import AppKit
import Vision
import CoreImage

enum SubjectError: LocalizedError {
    case missing, capture, untrusted
    var errorDescription: String? {
        switch self {
        case .missing: "No clear foreground found. Try a closer crop or a different image."
        case .capture: "Capture cancelled or unavailable. Check Screen Recording permission."
        case .untrusted: "Screen capture is not available here. Choose an image file instead."
        }
    }
}

enum Subject {
    /// Only the OS picker sees the desktop. No fallback to automatic screen capture.
    static func capture() throws -> CGImage {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Region.png")
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        command.arguments = ["-i", "-x", "-s", "-t", "png", url.path]
        try Task.checkCancellation()
        try command.run()
        while command.isRunning {
            if Task.isCancelled { command.terminate(); break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        command.waitUntilExit()
        try Task.checkCancellation()
        guard command.terminationStatus == 0, manager.fileExists(atPath: url.path) else {
            throw SubjectError.capture
        }
        return try load(url)
    }

    static func load(_ url: URL) throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2800,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw PosterError.image }
        return image
    }

    static func cutout(_ image: CGImage) throws -> CGImage {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image)
        try handler.perform([request])
        try Task.checkCancellation()
        guard let mask = request.results?.first, !mask.allInstances.isEmpty else { throw SubjectError.missing }
        let pixels = try mask.generateMaskedImage(ofInstances: mask.allInstances, from: handler,
                                                   croppedToInstancesExtent: true)
        let isolated = CIImage(cvPixelBuffer: pixels)
        guard let result = CIContext().createCGImage(isolated, from: isolated.extent) else {
            throw SubjectError.missing
        }
        return result
    }
}
