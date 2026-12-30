import SwiftUI

/// Local to the assistant. Changing text must not scale the cloud or its hit regions.
struct PipTextZoom: Equatable, Sendable {
    enum Action { case larger, smaller, reset }
    private(set) var extraPoints = 0

    mutating func apply(_ action: Action) {
        switch action {
        case .larger: extraPoints = min(8, extraPoints + 2)
        case .smaller: extraPoints = max(0, extraPoints - 2)
        case .reset: extraPoints = 0
        }
    }

    static func shortcut(_ key: String?, modifiers: NSEvent.ModifierFlags) -> Action? {
        let keys = modifiers.intersection([.command, .shift, .option, .control])
        guard keys == .command || keys == [.command, .shift] else { return nil }
        switch key {
        case "+", "=": return .larger
        case "-" where keys == .command: return .smaller
        case "0" where keys == .command: return .reset
        default: return nil
        }
    }

    func font(_ original: Font, size: CGFloat, weight: Font.Weight = .regular) -> Font {
        extraPoints == 0 ? original : .system(size: size + CGFloat(extraPoints), weight: weight)
    }
}

private enum PipTextZoomKey: EnvironmentKey {
    static let defaultValue = PipTextZoom()
}

extension EnvironmentValues {
    var pipTextZoom: PipTextZoom {
        get { self[PipTextZoomKey.self] }
        set { self[PipTextZoomKey.self] = newValue }
    }
}
