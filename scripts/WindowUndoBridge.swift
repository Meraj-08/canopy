import ApplicationServices
import Foundation

// Only synthetic state changes. Do not call WindowPlacement.apply or any AX attribute API.
@main enum WindowUndoBridge {
    enum Failure: Error { case missing, session, target, authorization, replay }

    @MainActor static func main() async throws {
        let display = WindowDisplay(id: 1, cocoaBounds: CGRect(x: 0, y: 0, width: 1600, height: 1000),
                                    visible: CGRect(x: 0, y: 0, width: 1600, height: 970), primaryTop: 1000)
        let secondary = WindowDisplay(id: 2, cocoaBounds: CGRect(x: 1600, y: 0, width: 1600, height: 1000),
                                      visible: CGRect(x: 1600, y: 0, width: 1600, height: 970), primaryTop: 1000)
        let screens = [display, secondary]
        let original = CGRect(x: 100, y: 80, width: 820, height: 670)
        var frame = original
        let window = AXUIElementCreateApplication(getpid())
        let history = WindowHistory()
        let bundle = "com.apple.TextEdit"
        var guardrail = LocalPermitGuard()
        var lastPlacement = ""
        guard let sid = readLine(), !sid.isEmpty else { throw Failure.session }
        // Fault injection is separate from the signed action payload.
        while let effect = readLine() {
            guard ["accept", "partial", "cancel", "disconnect-source"].contains(effect),
                  let raw = readLine() else { throw Failure.missing }
            let action = try JSONDecoder().decode(DesktopAction.self, from: Data(raw.utf8))
            guard action.kind == "move_window", WindowPlacement.matchesTarget(action, bundle: bundle),
                  let position = action.args.position else { throw Failure.target }
            let now = Date().timeIntervalSince1970
            func authorize(_ a: DesktopAction) -> Bool {
                guardrail.authorize(a, ownerToken: "test-owner", sessionID: sid, bundleID: bundle, now: now)
            }
            if position.hasPrefix("undo:") {
                // A valid permit does not authorize changing the placement ID in transit.
                let tampered = raw.replacingOccurrences(of: position, with: "undo:9999")
                let other = try JSONDecoder().decode(DesktopAction.self, from: Data(tampered.utf8))
                guard other.args.position != position, !authorize(other) else { throw Failure.authorization }
            }
            guard authorize(action), !authorize(action) else { throw Failure.authorization }
            let resolution = WindowPlacement.resolve(action, window: window, pid: getpid(), bundle: bundle,
                                                     frame: frame, displays: screens, history: history)
            let before = frame
            var connected = screens
            var writes = 0
            let result: DesktopResult
            if let (change, undo) = resolution {
                if !undo { lastPlacement = action.id }
                result = await Task { @MainActor in
                    await WindowPlacement.perform(change, from: before, undo: undo, history: history,
                        displays: { connected }, write: {
                            writes += 1
                            if effect == "partial" {
                                frame = before.offsetBy(dx: 25, dy: 10)
                                return false
                            }
                            if effect == "cancel" {
                                frame = before.offsetBy(dx: 25, dy: 0)
                                withUnsafeCurrentTask { $0?.cancel() }
                                return true
                            }
                            if effect == "disconnect-source" { connected = [secondary] }
                            frame = undo ? change.original : change.applied
                            return true
                        }, read: { frame })
                }.value
            } else {
                result = .failure("No matching inverse")
            }
            guard writes <= 1 else { throw Failure.replay }
            // Query again with both displays connected to detect a stale inverse.
            let event: [String: Any] = [
                "result": result.wire(id: action.id), "writes": writes,
                "frame": [frame.minX, frame.minY, frame.width, frame.height],
                "pending": history.pending(position: "undo:" + lastPlacement, sessionID: sid, window: window, pid: getpid(), bundle: bundle,
                                           frame: frame, displays: screens) != nil
            ]
            var line = try JSONSerialization.data(withJSONObject: event)
            line.append(10)
            try FileHandle.standardOutput.write(contentsOf: line)
        }
    }
}
