import AudioToolbox
import CoreAudio
import Foundation

struct AudioState {
    var volume: Int?
    var muted: Bool
    var volumeAdjustable: Bool
    var audioDevice: String

    enum VolumeChange {
        case set(Int), step(Int)

        func target(from current: Int) -> Int {
            let level: Int
            switch self {
            case .set(let value): level = value
            case .step(let delta): level = current + min(100, max(-100, delta))
            }
            return min(100, max(0, level))
        }

        var fallbackDelta: Int {
            switch self {
            case .set: return target(from: 50) - 50
            case .step(let delta): return delta
            }
        }
    }

    /// A raised level must also lift the mute flag: at the ceiling, writing the same level alone leaves macOS muted.
    func applying(_ change: VolumeChange) -> (level: Int, unmutes: Bool) {
        let level = change.target(from: volume ?? 50)
        return (level, muted && level > 0)
    }
}

/// System output volume and mute, read and written straight through CoreAudio.
///
/// Reads always hit the live device, so there is no cache to go stale. Property listeners only announce changes
/// (including ones made outside this app, such as the volume keys) through `startMonitoring`.
final class SystemAudio {
    private struct Output {
        let id: AudioDeviceID
        let name: String
        let volumeAdjustable: Bool
        let hasMute: Bool
    }

    private enum Property {
        static let defaultOutputDevice = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        static let name = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        static let volume = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        static let mute = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
    }

    /// Level restored when a device without a mute control is "unmuted" and nothing was remembered.
    private static let defaultUnmuteLevel: Float32 = 0.5

    // Serialises read-modify-write sequences such as a step or a toggle.
    private let writeLock = NSLock()
    // A device without a mute control is muted by dropping its level to 0; this remembers the level to restore.
    private var levelBeforeSoftMute: (device: AudioDeviceID, level: Float32)?

    private let listenerQueue = DispatchQueue(label: "com.melomei.couchswipe.audio")
    // Only touched on listenerQueue.
    private var onChange: (() -> Void)?
    private var observedDevice = AudioDeviceID(kAudioObjectUnknown)
    private lazy var deviceListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onChange?() }
    private lazy var defaultOutputListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.defaultOutputDidChange()
    }

    // MARK: State

    func state() -> AudioState {
        state(of: defaultOutput())
    }

    private func state(of output: Output) -> AudioState {
        let level = output.volumeAdjustable ? readVolume(of: output.id) : nil
        let muted: Bool
        if output.hasMute {
            muted = read(UInt32.self, of: output.id, Property.mute).map { $0 != 0 } ?? false
        } else {
            muted = level.map { $0 == 0 } ?? false
        }
        return AudioState(
            volume: level.map { Int(($0 * 100).rounded()) },
            muted: muted,
            volumeAdjustable: output.volumeAdjustable,
            audioDevice: output.name
        )
    }

    // MARK: Writes

    /// Returns false when the current output has no settable volume or the write is rejected.
    func apply(_ change: AudioState.VolumeChange) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        let output = defaultOutput()
        guard output.volumeAdjustable else { return false }
        let plan = state(of: output).applying(change)
        levelBeforeSoftMute = nil
        guard write(Float32(plan.level) / 100, to: output.id, Property.volume) else { return false }
        return !(plan.unmutes && output.hasMute) || write(UInt32(0), to: output.id, Property.mute)
    }

    func setMuted(_ muted: Bool) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        return setMutedLocked(muted, on: defaultOutput())
    }

    func toggleMute() -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        let output = defaultOutput()
        guard output.volumeAdjustable else { return false }
        return setMutedLocked(!state(of: output).muted, on: output)
    }

    private func setMutedLocked(_ muted: Bool, on output: Output) -> Bool {
        if output.hasMute {
            return write(UInt32(muted ? 1 : 0), to: output.id, Property.mute)
        }
        guard output.volumeAdjustable, let level = readVolume(of: output.id) else { return false }
        if muted {
            guard level > 0 else { return true }
            levelBeforeSoftMute = (output.id, level)
            return write(Float32(0), to: output.id, Property.volume)
        }
        guard level == 0 else { return true }
        let remembered = levelBeforeSoftMute.flatMap { $0.device == output.id ? $0.level : nil }
        levelBeforeSoftMute = nil
        return write(remembered ?? Self.defaultUnmuteLevel, to: output.id, Property.volume)
    }

    // MARK: Change notification

    /// `onChange` runs on a private queue whenever the default output, or its volume or mute, changes.
    func startMonitoring(onChange: @escaping () -> Void) {
        listenerQueue.async {
            self.onChange = onChange
            self.observeDefaultOutput()
            var address = Property.defaultOutputDevice
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                                self.listenerQueue, self.defaultOutputListener)
        }
    }

    private func defaultOutputDidChange() {
        observeDefaultOutput()
        onChange?()
    }

    private func observeDefaultOutput() {
        let device = defaultOutput().id
        guard device != observedDevice else { return }
        for var address in [Property.volume, Property.mute] {
            if observedDevice != AudioDeviceID(kAudioObjectUnknown) {
                AudioObjectRemovePropertyListenerBlock(observedDevice, &address, listenerQueue, deviceListener)
            }
            if device != AudioDeviceID(kAudioObjectUnknown) {
                AudioObjectAddPropertyListenerBlock(device, &address, listenerQueue, deviceListener)
            }
        }
        observedDevice = device
    }

    // MARK: CoreAudio access

    private func defaultOutput() -> Output {
        let unnamed = "默认音频"
        guard let id = read(AudioDeviceID.self, of: AudioObjectID(kAudioObjectSystemObject), Property.defaultOutputDevice),
              id != AudioDeviceID(kAudioObjectUnknown) else {
            return Output(id: AudioDeviceID(kAudioObjectUnknown), name: unnamed, volumeAdjustable: false, hasMute: false)
        }
        let name = read(Unmanaged<CFString>.self, of: id, Property.name)?.takeRetainedValue() as String?
        return Output(id: id, name: name ?? unnamed,
                      volumeAdjustable: isSettable(Property.volume, of: id),
                      hasMute: isSettable(Property.mute, of: id))
    }

    private func readVolume(of device: AudioDeviceID) -> Float32? {
        read(Float32.self, of: device, Property.volume)
    }

    private func isSettable(_ address: AudioObjectPropertyAddress, of object: AudioObjectID) -> Bool {
        var address = address
        var settable = DarwinBoolean(false)
        return AudioObjectHasProperty(object, &address)
            && AudioObjectIsPropertySettable(object, &address, &settable) == noErr
            && settable.boolValue
    }

    private func read<Value>(_ type: Value.Type, of object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Value? {
        var address = address
        var size = UInt32(MemoryLayout<Value>.size)
        let value = UnsafeMutablePointer<Value>.allocate(capacity: 1)
        defer { value.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, value) == noErr else { return nil }
        return value.move()
    }

    private func write<Value>(_ value: Value, to object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        return withUnsafePointer(to: value) {
            AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<Value>.size), $0) == noErr
        }
    }
}
