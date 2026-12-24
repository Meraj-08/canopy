import CoreAudio
import Foundation

public struct VoiceInputDevice: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    package let audioDeviceID: AudioDeviceID

    public init(id: String, name: String, audioDeviceID: AudioDeviceID = 0) {
        self.id = id
        self.name = name
        self.audioDeviceID = audioDeviceID
    }
}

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

    /// Lists alive audio input devices via CoreAudio metadata without requesting microphone access.
    public static func availableInputDevices() -> [VoiceInputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else { return [] }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs) == noErr
        else { return [] }

        var devices: [VoiceInputDevice] = []
        for deviceID in deviceIDs where isAlive(deviceID) && hasInputChannels(deviceID) {
            guard let uid = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID), !uid.isEmpty else { continue }
            let name = stringProperty(deviceID, selector: kAudioObjectPropertyName) ?? "Microphone"
            devices.append(VoiceInputDevice(id: uid, name: name, audioDeviceID: deviceID))
        }
        return devices
    }

    private static func isAlive(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive) == noErr && alive != 0
    }

    private static func hasInputChannels(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.contains { $0.mNumberChannels > 0 }
    }

    private static func stringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr,
              let cfString = value?.takeRetainedValue() else { return nil }
        return cfString as String
    }
}
