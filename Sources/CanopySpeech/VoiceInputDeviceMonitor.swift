import AVFoundation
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
    package static let selectedUnavailableMessage = "Saved microphone is unavailable. Connect it or choose another in Settings."
    package static let bindingFailedMessage = "Could not confirm the selected microphone. Choose another in Settings."

    package enum Resolution: Equatable, Sendable {
        case systemDefault
        case selected(VoiceInputDevice)
        case unavailable(String)
    }

    /// Pure resolution helper: returns the exact selected device or fails closed (never falls back).
    package static func resolve(selectedUID: String?, available: [VoiceInputDevice]) -> Resolution {
        guard let selectedUID else { return .systemDefault }
        guard !selectedUID.isEmpty, let match = available.first(where: { $0.id == selectedUID }) else {
            return .unavailable(selectedUnavailableMessage)
        }
        return .selected(match)
    }

    /// Verifies that the device bound to the capture engine matches what the UI shows.
    package static func confirmBinding(expected: AudioDeviceID?, actual: AudioDeviceID?) -> String? {
        guard let expected else { return nil }
        guard actual == expected else { return bindingFailedMessage }
        return nil
    }

    private let defaultInputProvider: () -> AudioDeviceID?
    private var activeResolver: (() -> AudioDeviceID?)?
    private var initialInput: AudioDeviceID?
    private var watch: Task<Void, Never>?

    package convenience init() { self.init(currentInput: Self.defaultInput) }

    init(currentInput: @escaping () -> AudioDeviceID?) {
        self.defaultInputProvider = currentInput
    }

    package var isCurrent: Bool {
        guard let initialInput, let activeResolver else { return false }
        return activeResolver() == initialInput
    }

    @discardableResult
    package func start(onInterruption: @escaping @MainActor () -> Void) -> Bool {
        start(targetDevice: defaultInputProvider, onInterruption: onInterruption)
    }

    /// Watches the exact input device selected for this capture. Never falls back to another input.
    @discardableResult
    package func start(
        targetDevice: @escaping () -> AudioDeviceID?,
        onInterruption: @escaping @MainActor () -> Void
    ) -> Bool {
        stop()
        guard let input = targetDevice() else { return false }
        initialInput = input
        activeResolver = targetDevice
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
        activeResolver = nil
    }

    /// Resolves a saved CoreAudio device UID to a live input device ID, or nil when unplugged/missing.
    package static func inputDevice(forUID uid: String) -> AudioDeviceID? {
        guard !uid.isEmpty else { return nil }
        return availableInputDevices().first(where: { $0.id == uid })?.audioDeviceID
    }

    /// Binds an AVAudioEngine's input node to a specific CoreAudio device and verifies the binding.
    package static func bindInputDevice(_ deviceID: AudioDeviceID, to engine: AVAudioEngine) -> Bool {
        guard deviceID != kAudioObjectUnknown, isAlive(deviceID), hasInputChannels(deviceID),
              let audioUnit = engine.inputNode.audioUnit else { return false }
        var target = deviceID
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &target,
            size
        ) == noErr else { return false }
        return boundInput(of: engine) == deviceID
    }

    package static func boundInput(of engine: AVAudioEngine) -> AudioDeviceID? {
        guard let audioUnit = engine.inputNode.audioUnit else { return nil }
        var actual = AudioDeviceID(kAudioObjectUnknown)
        var actualSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &actual,
            &actualSize
        ) == noErr, actual != kAudioObjectUnknown else { return nil }
        return actual
    }

    package static func defaultInput() -> AudioDeviceID? {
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
