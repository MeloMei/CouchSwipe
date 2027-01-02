import AudioToolbox
import CoreAudio
import Foundation
import os

struct AudioState: Equatable {
    var volume: Int?
    var muted: Bool
    var volumeAdjustable: Bool
    var audioDevice: String

    enum VolumeChange {
        case set(Int), step(Int)
        func target(from current: Int) -> Int {
            let raw = switch self { case .set(let v): v; case .step(let d): current + min(100, max(-100, d)) }
            return min(100, max(0, raw))
        }
        var fallbackDelta: Int { switch self { case .set: target(from: 50) - 50; case .step(let d): d } }
    }

    /// Raising volume while muted must also lift mute (macOS stays muted at 100% if only level is written).
    func applying(_ change: VolumeChange) -> (level: Int, unmutes: Bool) {
        let level = change.target(from: volume ?? 50); return (level, muted && level > 0)
    }
}

/// CoreAudio seam enabling deterministic unit tests for caching, device switching, and listener fallback.
struct AudioHAL {
    struct Output { let id: AudioDeviceID; let name: String; let volumeAdjustable: Bool; let hasMute: Bool }
    var defaultOutput: () -> Output
    var readState: (Output) -> (level: Float32?, muted: Bool)
    var writeVolume: (Float32, AudioDeviceID) -> Bool
    var writeMute: (Bool, AudioDeviceID) -> Bool
    var setListener: (AudioObjectID, AudioObjectPropertyAddress, DispatchQueue, @escaping AudioObjectPropertyListenerBlock, Bool) -> Bool
    var isProcessOutputRunning: (_ bundleIDPrefix: String, _ rootPID: pid_t?) -> Bool = { _, _ in false }

    static let live = AudioHAL(
        defaultOutput: {
            let id = prop(AudioDeviceID.self, of: AudioObjectID(kAudioObjectSystemObject), SystemAudio.Property.defaultOutputDevice) ?? AudioDeviceID(kAudioObjectUnknown)
            guard id != AudioDeviceID(kAudioObjectUnknown) else { return Output(id: id, name: "默认音频", volumeAdjustable: false, hasMute: false) }
            let name = prop(Unmanaged<CFString>.self, of: id, SystemAudio.Property.name)?.takeRetainedValue() as String?
            return Output(id: id, name: name ?? "默认音频", volumeAdjustable: settable(SystemAudio.Property.volume, of: id), hasMute: settable(SystemAudio.Property.mute, of: id))
        },
        readState: { out in
            let level = out.volumeAdjustable ? prop(Float32.self, of: out.id, SystemAudio.Property.volume) : nil
            let muted = out.hasMute ? (prop(UInt32.self, of: out.id, SystemAudio.Property.mute).map { $0 != 0 } ?? false) : (level == 0)
            return (level, muted)
        },
        writeVolume: { setProp($0, to: $1, SystemAudio.Property.volume) },
        writeMute: { setProp(UInt32($0 ? 1 : 0), to: $1, SystemAudio.Property.mute) },
        setListener: { obj, addr, q, cb, add in
            var a = addr
            return (add ? AudioObjectAddPropertyListenerBlock(obj, &a, q, cb) : AudioObjectRemovePropertyListenerBlock(obj, &a, q, cb)) == noErr
        },
        isProcessOutputRunning: { bundleIDPrefix, rootPID in
            var listAddr = SystemAudio.Property.processObjectList, byteSize: UInt32 = 0
            let sys = AudioObjectID(kAudioObjectSystemObject)
            guard AudioObjectGetPropertyDataSize(sys, &listAddr, 0, nil, &byteSize) == noErr,
                  byteSize >= UInt32(MemoryLayout<AudioObjectID>.size) else { return false }
            let count = Int(byteSize) / MemoryLayout<AudioObjectID>.size
            var procs = [AudioObjectID](repeating: 0, count: count)
            guard AudioObjectGetPropertyData(sys, &listAddr, 0, nil, &byteSize, &procs) == noErr else { return false }
            for proc in procs where proc != AudioObjectID(kAudioObjectUnknown) {
                guard (prop(UInt32.self, of: proc, SystemAudio.Property.processIsRunningOutput) ?? 0) != 0 else { continue }
                let procPID = prop(pid_t.self, of: proc, SystemAudio.Property.processPID)
                if let rootPID, let procPID, procPID == rootPID || parentPID(of: procPID) == rootPID { return true }
                if let bid = prop(Unmanaged<CFString>.self, of: proc, SystemAudio.Property.processBundleID)?.takeRetainedValue() as String?,
                   bid == bundleIDPrefix || bid.hasPrefix(bundleIDPrefix + ".") { return true }
            }
            return false
        }
    )

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    private static func settable(_ addr: AudioObjectPropertyAddress, of obj: AudioObjectID) -> Bool {
        var a = addr, ok = DarwinBoolean(false)
        return AudioObjectHasProperty(obj, &a) && AudioObjectIsPropertySettable(obj, &a, &ok) == noErr && ok.boolValue
    }
    private static func prop<T>(_ type: T.Type, of obj: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> T? {
        var a = addr, size = UInt32(MemoryLayout<T>.size)
        let ptr = UnsafeMutablePointer<T>.allocate(capacity: 1); defer { ptr.deallocate() }
        return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, ptr) == noErr ? ptr.move() : nil
    }
    private static func setProp<T>(_ value: T, to obj: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
        var a = addr
        return withUnsafePointer(to: value) { AudioObjectSetPropertyData(obj, &a, 0, nil, UInt32(MemoryLayout<T>.size), $0) == noErr }
    }
}

/// Event-driven CoreAudio output controller with sub-microsecond cached reads and live-read fallback.
final class SystemAudio {
    enum Property {
        private static func addr(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        }
        static let defaultOutputDevice = addr(kAudioHardwarePropertyDefaultOutputDevice), name = addr(kAudioObjectPropertyName)
        static let volume = addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        static let mute = addr(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        static let streams = addr(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput)
        static let processObjectList = addr(kAudioHardwarePropertyProcessObjectList)
        static let processPID = addr(kAudioProcessPropertyPID), processBundleID = addr(kAudioProcessPropertyBundleID)
        static let processIsRunningOutput = addr(kAudioProcessPropertyIsRunningOutput)
    }

    private static let unknownDevice = AudioDeviceID(kAudioObjectUnknown)
    private static let defaultReprobeDelays: [TimeInterval] = [0.15, 0.45, 1.2, 2.5]
    private let hal: AudioHAL, reprobeDelays: [TimeInterval], writeLock = NSLock()
    private let cacheLock = OSAllocatedUnfairLock(initialState: (state: AudioState?.none, ready: false))
    private let listenerQueue = DispatchQueue(label: "com.melomei.couchswipe.audio")
    private var levelBeforeSoftMute: (device: AudioDeviceID, level: Float32)?, onChange: (() -> Void)?, defaultInstalled = false
    private var observedDevice = SystemAudio.unknownDevice, observedProps: [AudioObjectPropertyAddress] = []
    private var boundCapabilities = (volume: false, mute: false), reprobeGeneration: UInt64 = 0, pendingReprobes: [DispatchWorkItem] = []
    private lazy var deviceListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onHardwareChange(rebind: false) }
    private lazy var defaultListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onHardwareChange(rebind: true) }

    init(hal: AudioHAL = .live, reprobeDelays: [TimeInterval] = SystemAudio.defaultReprobeDelays) {
        self.hal = hal; self.reprobeDelays = reprobeDelays
        listenerQueue.sync { self.installListenersLocked() }
    }
    deinit {
        pendingReprobes.forEach { $0.cancel() }
        if defaultInstalled { _ = hal.setListener(AudioObjectID(kAudioObjectSystemObject), Property.defaultOutputDevice, listenerQueue, defaultListener, false) }
        for addr in observedProps where observedDevice != Self.unknownDevice { _ = hal.setListener(observedDevice, addr, listenerQueue, deviceListener, false) }
    }

    func state() -> AudioState { cacheLock.withLock { $0.ready ? $0.state : nil } ?? liveSnapshot().state }
    func isProcessOutputRunning(bundleIDPrefix: String, rootPID: pid_t?) -> Bool { hal.isProcessOutputRunning(bundleIDPrefix, rootPID) }
    func setMuted(_ muted: Bool) -> Bool { mutateOutput { out, _ in setMutedLocked(muted, on: out) } }
    func toggleMute() -> Bool { mutateOutput { out, cur in (out.hasMute || out.volumeAdjustable) && setMutedLocked(!cur.muted, on: out) } }
    func startMonitoring(onChange: @escaping () -> Void) {
        listenerQueue.async { self.onChange = onChange; if !self.defaultInstalled { self.installListenersLocked() } }
    }

    func apply(_ change: AudioState.VolumeChange) -> Bool {
        mutateOutput { out, current in
            guard out.volumeAdjustable else { return false }
            let plan = current.applying(change); levelBeforeSoftMute = nil
            guard hal.writeVolume(Float32(plan.level) / 100, out.id) else { return false }
            return !(plan.unmutes && out.hasMute) || hal.writeMute(false, out.id)
        }
    }

    private func mutateOutput(_ body: (AudioHAL.Output, AudioState) -> Bool) -> Bool {
        writeLock.withLock {
            let live = liveSnapshot(), ok = body(live.output, live.state), fresh = makeState(for: live.output)
            cacheLock.withLock { $0.state = fresh }; return ok
        }
    }

    private func setMutedLocked(_ muted: Bool, on out: AudioHAL.Output) -> Bool {
        if out.hasMute { return hal.writeMute(muted, out.id) }
        guard out.volumeAdjustable, let level = hal.readState(out).level else { return false }
        if muted { guard level > 0 else { return true }; levelBeforeSoftMute = (out.id, level); return hal.writeVolume(0, out.id) }
        guard level == 0 else { return true }
        let remembered = levelBeforeSoftMute.flatMap { $0.device == out.id ? $0.level : nil }; levelBeforeSoftMute = nil
        return hal.writeVolume(remembered ?? 0.5, out.id)
    }

    private func installListenersLocked() {
        if !defaultInstalled { defaultInstalled = hal.setListener(AudioObjectID(kAudioObjectSystemObject), Property.defaultOutputDevice, listenerQueue, defaultListener, true) }
        rebindDeviceLocked()
    }

    private func onHardwareChange(rebind: Bool) {
        if rebind { rebindDeviceLocked() }
        else {
            let live = liveSnapshot()
            if live.output.id != observedDevice || (live.output.volumeAdjustable, live.output.hasMute) != boundCapabilities {
                rebindDeviceLocked()
            } else {
                cacheLock.withLock { $0.state = live.state }
            }
        }
        onChange?()
    }

    /// Bluetooth outputs often become the default device before AVRCP finishes exposing `VirtualMainVolume`;
    /// watching stream changes and running bounded delayed re-probes avoids permanently caching `volumeAdjustable == false`.
    private func rebindDeviceLocked(scheduleReprobe: Bool = true) {
        pendingReprobes.forEach { $0.cancel() }; pendingReprobes.removeAll(); reprobeGeneration &+= 1
        for addr in observedProps where observedDevice != Self.unknownDevice { _ = hal.setListener(observedDevice, addr, listenerQueue, deviceListener, false) }
        observedProps.removeAll()
        let out = hal.defaultOutput(); observedDevice = out.id; boundCapabilities = (out.volumeAdjustable, out.hasMute)
        var wanted: [AudioObjectPropertyAddress] = []
        if out.id != Self.unknownDevice {
            if out.volumeAdjustable { wanted.append(Property.volume) }
            if out.hasMute { wanted.append(Property.mute) }
        }
        var deviceOK = true
        for addr in wanted { if hal.setListener(out.id, addr, listenerQueue, deviceListener, true) { observedProps.append(addr) } else { deviceOK = false } }
        if out.id != Self.unknownDevice, (!out.volumeAdjustable || !out.hasMute),
           hal.setListener(out.id, Property.streams, listenerQueue, deviceListener, true) {
            observedProps.append(Property.streams)
        }
        let fresh = liveSnapshot().state, ready = defaultInstalled && deviceOK
        cacheLock.withLock { $0 = (fresh, ready) }
        guard scheduleReprobe, out.id != Self.unknownDevice, !out.volumeAdjustable, !reprobeDelays.isEmpty else { return }
        let gen = reprobeGeneration, targetID = out.id
        for (idx, delay) in reprobeDelays.enumerated() {
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.reprobeGeneration == gen, self.observedDevice == targetID else { return }
                let current = self.hal.defaultOutput()
                if current.id != targetID || (current.volumeAdjustable, current.hasMute) != self.boundCapabilities {
                    self.rebindDeviceLocked(scheduleReprobe: current.id != targetID)
                    self.onChange?()
                } else if idx + 1 == self.reprobeDelays.count {
                    self.pendingReprobes.removeAll()
                }
            }
            pendingReprobes.append(item)
            listenerQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func liveSnapshot() -> (output: AudioHAL.Output, state: AudioState) { let o = hal.defaultOutput(); return (o, makeState(for: o)) }
    private func makeState(for out: AudioHAL.Output) -> AudioState {
        let r = hal.readState(out)
        return AudioState(volume: r.level.map { Int(($0 * 100).rounded()) }, muted: r.muted, volumeAdjustable: out.volumeAdjustable, audioDevice: out.name)
    }
}
