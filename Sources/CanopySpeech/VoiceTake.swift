import AppKit

package struct VoiceSegment: Equatable, Sendable {
    package let text: String
    package let start, end: TimeInterval

    package init(text: String, start: TimeInterval, end: TimeInterval) {
        self.text = text
        self.start = start
        self.end = end
    }

    package static func whisper(_ data: Data) -> [Self] {
        struct Output: Decodable {
            struct Row: Decodable {
                struct Offsets: Decodable { let from, to: Int }
                let text: String
                let offsets: Offsets
            }
            let transcription: [Row]
        }
        guard let output = try? JSONDecoder().decode(Output.self, from: data) else { return [] }
        return output.transcription.map {
            Self(text: $0.text, start: Double($0.offsets.from) / 1000, end: Double($0.offsets.to) / 1000)
        }
    }
}

/// Opaque to the speech recognizer. The app compares identities locally.
package protocol VoicePointerWitness: Sendable {
    func matches(_ other: any VoicePointerWitness) -> Bool
}

package struct VoicePointer: Equatable, Sendable {
    package let point: CGPoint
    package let display: CGDirectDisplayID
    package let window: CGWindowID
    package let pid: pid_t
    package var witness: (any VoicePointerWitness)?

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.point == rhs.point && lhs.sameTarget(rhs)
    }

    fileprivate func sameTarget(_ other: Self) -> Bool {
        guard pid == other.pid, window == other.window, display == other.display else { return false }
        switch (witness, other.witness) {
        case (nil, nil): return true
        case let (a?, b?): return a.matches(b)
        default: return false
        }
    }

    package init(point: CGPoint, display: CGDirectDisplayID, window: CGWindowID, pid: pid_t) {
        self.point = point
        self.display = display
        self.window = window
        self.pid = pid
    }

    @MainActor static func current() -> Self? {
        let mouse = NSEvent.mouseLocation
        let point = CGPoint(x: mouse.x, y: CGDisplayBounds(CGMainDisplayID()).height - mouse.y)
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count == 1,
              let window = CGWindowID(exactly: NSWindow.windowNumber(at: mouse, belowWindowWithWindowNumber: 0)),
              window != kCGNullWindowID,
              let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, window) as? [[String: Any]],
              let row = rows.first, row[kCGWindowNumber as String] as? CGWindowID == window,
              let pid = row[kCGWindowOwnerPID as String] as? pid_t, pid > 0, pid != getpid(),
              row[kCGWindowLayer as String] as? Int == 0 else { return nil }
        return Self(point: point, display: display, window: window, pid: pid)
    }
}

/// Host seconds share the audio tap's mach_absolute_time epoch. No wall or delivery time.
package struct VoiceTake {
    package let id: UUID
    package private(set) var text = ""
    package private(set) var revision = UUID()
    package private(set) var origin: TimeInterval?
    package private(set) var segments: [VoiceSegment] = []
    private var history: [(time: TimeInterval, pointer: VoicePointer?)] = []

    package init(id: UUID, baseline: VoicePointer?, at time: TimeInterval) {
        self.id = id
        sample(baseline, at: time)
    }

    package mutating func revise(_ text: String, origin: TimeInterval?, segments: [VoiceSegment]) {
        self.text = text
        revision = UUID()
        self.origin = origin
        self.segments = segments
    }

    package mutating func sample(_ pointer: VoicePointer?, at time: TimeInterval) {
        if history.count == 640 { history.removeFirst() }
        // A gap invalidates the prior point even when the cursor returns later.
        history.append((time, pointer?.pid == getpid() ? nil : pointer))
    }

    /// Require a stable pointer throughout a segment. A phrase timestamp cannot
    /// locate individual words if the user moved between them.
    package func pointer(during segment: VoiceSegment) -> VoicePointer? {
        guard let origin else { return nil }
        let start = origin + segment.start, end = origin + segment.end
        guard let index = history.lastIndex(where: { $0.time <= start }),
              let anchor = history[index].pointer else { return nil }
        var previous = history[index].time
        for sample in history[index...].prefix(while: { $0.time <= end }) {
            guard sample.time - previous <= 0.12, let p = sample.pointer,
                  p.sameTarget(anchor),
                  hypot(p.point.x - anchor.point.x, p.point.y - anchor.point.y) <= 4 else { return nil }
            previous = sample.time
        }
        // Tail tolerance cannot substitute for an observation inside the cue.
        return previous >= start && end - previous <= 0.12 ? anchor : nil
    }
}
