import CoreAudio
import Foundation

/// Watches the input selected at capture start. A replacement input needs a new explicit start.
@MainActor
package final class VoiceInputDeviceMonitor {
    package static let interruptionMessage = "Microphone disconnected or changed. Start listening again or type your request."

    private let currentInput: () -> AudioDeviceID?
    private var initialInput: AudioDeviceID?
    private var watch: Task<Void, Never>?

    package convenience init() { self.init(currentInput: Self.defaultInput) }

    init(currentInput: @escaping () -> AudioDeviceID?) {
        self.currentInput = currentInput
    }

    package var isCurrent: Bool {
        guard let initialInput else { return false }
        return currentInput() == initialInput
    }

    @discardableResult
    package func start(onInterruption: @escaping @MainActor () -> Void) -> Bool {
        stop()
        guard let input = currentInput() else { return false }
        initialInput = input
        watch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self else { return }
                if !self.isCurrent {
                    self.stop()
                    onInterruption()
                    return
                }
            }
        }
        return true
    }

    package func stop() {
        watch?.cancel()
        watch = nil
        initialInput = nil
    }

    private static func defaultInput() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var input = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &input) == noErr,
              input != kAudioObjectUnknown else { return nil }
        address.mSelector = kAudioDevicePropertyDeviceIsAlive
        var alive: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(input, &address, 0, nil, &size, &alive) == noErr,
              alive != 0 else { return nil }
        return input
    }
}
