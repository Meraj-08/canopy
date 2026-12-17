import CoreGraphics
import Foundation

/// Local metadata only. No titles, document paths, control values or pixels.
struct NativeObservationFreshness: Equatable, Sendable {
    struct Process: Equatable, Sendable {
        let pid: pid_t
        let bundle: String
        let launchDate: Date?
    }

    struct Display: Equatable, Sendable {
        let id: CGDirectDisplayID
        let bounds: CGRect
        let pixelWidth: Int
        let pixelHeight: Int
        let rotation: Double
        let isMain: Bool
    }

    let process: Process
    let windowID: CGWindowID
    let bounds: CGRect
    let focusVerified: Bool
    let layout: [Display]

    init?(process: Process, windowID: CGWindowID, bounds: CGRect, focusVerified: Bool,
          displays: [Display]) {
        guard process.pid > 0, !process.bundle.isEmpty, windowID != kCGNullWindowID,
              WindowInspection.valid(bounds),
              !displays.isEmpty, Set(displays.map(\.id)).count == displays.count,
              displays.filter(\.isMain).count == 1, displays.allSatisfy({
                  $0.id != kCGNullDirectDisplay && WindowInspection.valid($0.bounds) &&
                  $0.pixelWidth > 0 && $0.pixelHeight > 0 && $0.rotation.isFinite
              }) else { return nil }
        self.process = process
        self.windowID = windowID
        self.bounds = bounds
        self.focusVerified = focusVerified
        layout = displays.sorted { $0.id < $1.id }
    }

    func matches(_ current: Self?) -> Bool { current == self }

    static func currentDisplays() -> [Display]? {
        // A changed count between these calls makes the sample unusable.
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, (1...128).contains(count) else { return nil }
        var ids = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: Int(count))
        var actual = count
        guard CGGetActiveDisplayList(count, &ids, &actual) == .success, actual == count else { return nil }
        return ids.map { id in
            Display(id: id, bounds: CGDisplayBounds(id), pixelWidth: CGDisplayPixelsWide(id),
                    pixelHeight: CGDisplayPixelsHigh(id), rotation: CGDisplayRotation(id), isMain: CGDisplayIsMain(id) != 0)
        }
    }

    /// Core Graphics and Accessibility can differ by fractional points.
    /// Larger disagreements mean the focused window cannot be tied to the visible one.
    static func sameWindowGeometry(_ a: CGRect, _ b: CGRect) -> Bool {
        zip([a.minX, a.minY, a.maxX, a.maxY], [b.minX, b.minY, b.maxX, b.maxY])
            .allSatisfy { abs($0.0 - $0.1) <= 1 }
    }
}
