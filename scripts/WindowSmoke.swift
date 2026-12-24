import AppKit
import ApplicationServices

/// Called only on the harness's fresh, temporary TextEdit draft. Re-read the
/// actual AX attributes independently from the production placement code.
@MainActor
enum WindowSmoke {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static func run(editor: NSRunningApplication, file: URL, authority: LiveExecutionAuthority) async throws {
        let bundle = "com.apple.TextEdit"
        guard AXIsProcessTrusted(), editor.bundleIdentifier == bundle,
              file.lastPathComponent.hasPrefix("Canopy-live-"),
              file.deletingLastPathComponent().resolvingSymlinksInPath().path ==
                FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path else {
            throw Failure("Window test requires the harness's temporary TextEdit draft")
        }
        let app = AXUIElementCreateApplication(editor.processIdentifier)
        func draftWindow() -> AXUIElement? {
            guard !editor.isTerminated, let candidate = attribute(app, kAXFocusedWindowAttribute),
                  CFGetTypeID(candidate) == AXUIElementGetTypeID() else { return nil }
            let window = candidate as! AXUIElement
            guard let raw = attribute(window, kAXDocumentAttribute) as? String,
                  let url = URL(string: raw), url.isFileURL,
                  url.resolvingSymlinksInPath().path == file.resolvingSymlinksInPath().path else { return nil }
            return window
        }
        guard let window = draftWindow(), let original = frame(window), !original.isEmpty,
              let top = NSScreen.screens.first?.frame.maxY,
              let screen = NSScreen.screens.first(where: {
                  $0.frame.contains(CGPoint(x: original.midX, y: top - original.midY))
              }) else { throw Failure("No validated temporary TextEdit window") }

        let layout = WindowDisplay.current()
        let destination = NSScreen.screens.first { $0 != screen } ?? screen
        let visible = destination.visibleFrame
        let area = CGRect(x: visible.minX, y: top - visible.maxY, width: visible.width, height: visible.height)
        guard area.width >= 740, area.height >= 520, screen.visibleFrame.contains(DisplayCoordinateTransform.axToCocoa(original, primaryTop: top)) else {
            throw Failure("Insufficient safe display area for window test")
        }
        let width = abs(original.width - 640) > 8 ? 640 : 680
        let height = abs(original.height - 440) > 8 ? 440 : 480
        let x = Int((abs(original.minX - area.minX) < 32 ? area.maxX - CGFloat(width) - 16 : area.minX + 16).rounded())
        let y = Int((area.minY + 16).rounded())
        let goal = CGRect(x: x, y: y, width: width, height: height)
        let history = WindowHistory()
        let draftID = UUID()
        func apply(_ request: String) async throws -> DesktopResult {
            guard WindowDisplay.current() == layout else {
                throw Failure("The display setup changed. Check the temporary draft.")
            }
            guard let current = draftWindow(), CFEqual(current, window) else {
                throw Failure("Temporary draft lost focus. No other window will be modified.")
            }
            var args = ["app": "TextEdit", "position": request]
            if request == "undo" { args["value"] = "smoke-move" }
            let command: [String: Any] = ["cmd_id": request == "undo" ? "smoke-undo" : "smoke-move",
                                          "kind": "move_window", "args": args]
            let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: command))
            return await WindowPlacement.applyToTemporaryDraft(action, window: current, history: history,
                                                               authority: authority, draftID: draftID)
        }

        let moved = try await apply("frame \(x) \(y) \(width) \(height)")
        guard moved.verified else { throw Failure("Placement failed: \(moved.message)") }
        let movedFrame = frame(window)
        let undo = try await apply("undo")
        guard undo.verified, frame(window) == original, !history.hasRecordedPlacement else {
            throw Failure("Original TextEdit geometry was not restored. \(undo.message)")
        }
        guard let movedFrame, close(movedFrame, goal), !close(movedFrame, original) else {
            throw Failure("Independent AX verification failed before undo")
        }
        print("PASS: TextEdit AX window placement and verified undo")
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        var point = CGPoint.zero
        var size = CGSize.zero
        guard let position = attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let dimensions = attribute(element, kAXSizeAttribute), CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    private static func close(_ left: CGRect, _ right: CGRect) -> Bool {
        abs(left.minX - right.minX) <= 2 && abs(left.minY - right.minY) <= 2 &&
        abs(left.width - right.width) <= 2 && abs(left.height - right.height) <= 2
    }
}
