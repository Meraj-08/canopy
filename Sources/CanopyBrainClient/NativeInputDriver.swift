import ApplicationServices
import CoreGraphics
import Foundation

public enum CursorSpeedPreset: String, CaseIterable, Codable, Sendable {
    case slow = "Slow"
    case normal = "Normal"
    case fast = "Fast"

    public var pointsPerSecond: Double {
        switch self {
        case .slow: 600
        case .normal: 1800
        case .fast: 4800
        }
    }
}

public struct KeyStrokeSpec: Sendable, Equatable {
    public let keyCode: CGKeyCode
    public let flags: CGEventFlags

    public init(keyCode: CGKeyCode, flags: CGEventFlags = []) {
        self.keyCode = keyCode
        self.flags = flags
    }
}

/// Translates portable Canopy key chords (`cmd+k`, `shift+tab`, `return`, `esc`) into macOS virtual keycodes.
public enum MacKeyMapper {
    public static let keyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
        "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
        "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
        "backspace": 51, "delete": 51, "esc": 53, "escape": 53,
        "left": 123, "right": 124, "down": 125, "up": 126,
    ]

    public static func parseChord(_ chord: String) -> KeyStrokeSpec? {
        let parts = chord
            .lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = parts.last, let code = keyCodes[last] else { return nil }
        var flags: CGEventFlags = []
        for mod in parts.dropLast() {
            switch mod {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "opt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: return nil
            }
        }
        return KeyStrokeSpec(keyCode: code, flags: flags)
    }
}

/// Tracks any held keys/mouse buttons so Esc×2 or human takeover ALWAYS releases them cleanly.
public struct HeldInputTracker: Sendable {
    public private(set) var heldKeyCodes: Set<CGKeyCode> = []
    public private(set) var heldMouseButtons: Set<String> = []

    public init() {}

    public mutating func keyDown(_ code: CGKeyCode) {
        heldKeyCodes.insert(code)
    }

    public mutating func keyUp(_ code: CGKeyCode) {
        heldKeyCodes.remove(code)
    }

    public mutating func mouseDown(_ button: String) {
        heldMouseButtons.insert(button)
    }

    public mutating func mouseUp(_ button: String) {
        heldMouseButtons.remove(button)
    }

    /// Returns all currently held inputs and clears the tracker for safe emergency release.
    public mutating func drainAll() -> (keys: [CGKeyCode], buttons: [String]) {
        let out = (Array(heldKeyCodes).sorted(), Array(heldMouseButtons).sorted())
        heldKeyCodes.removeAll()
        heldMouseButtons.removeAll()
        return out
    }
}
