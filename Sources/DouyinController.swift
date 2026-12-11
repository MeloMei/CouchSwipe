import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import SystemConfiguration
import os

struct AudioState {
    var volume: Int?
    var muted: Bool
    var volumeAdjustable: Bool
    var audioDevice: String
    var audioDeviceID: AudioDeviceID
    var updatedAt: Date
}

struct DisplaySummary {
    let id: CGDirectDisplayID
    let builtin: Bool
    let main: Bool
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    func toDictionary() -> [String: Any] {
        [
            "id": Int(id),
            "builtin": builtin,
            "main": main,
            "x": x,
            "y": y,
            "width": width,
            "height": height
        ]
    }
}

enum DouyinFeedState: String {
    case notRunning = "not_running"
    case recommend, discover, other, unknown
}

enum DouyinWindowError: String, Error {
    case exited = "抖音启动后意外退出，请重试"
    case notReady = "抖音窗口尚未就绪，请重试"
}

struct DouyinFeedSnapshot {
    var state: DouyinFeedState = .unknown
    var opening = false
    var error: String?

    var fields: [String: Any] {
        ["douyinFeedState": state.rawValue, "douyinOpening": opening, "douyinFeedError": error as Any? ?? NSNull()]
    }
}

struct ActionOutcome {
    let ok: Bool
    let error: String?
    // The receipt describes the instant the request was accepted, even if the worker has since finished.
    var pendingFeed: DouyinFeedSnapshot? = nil
    var pending: Bool { pendingFeed != nil }
}

/// What the phone last did, read by the Mac window for its connection light and action receipt.
struct RemoteActivity {
    let clientSeenAt: Date?
    let actionLabel: String?
    let actionAt: Date?

    static let connectionWindow: TimeInterval = 12

    func clientConnected(at now: Date = Date()) -> Bool {
        guard let clientSeenAt else { return false }
        return now.timeIntervalSince(clientSeenAt) < RemoteActivity.connectionWindow
    }
}

final class DouyinController {
    static let douyinBundleID = "com.bytedance.douyin.desktop"
    static let douyinAppPath = "/Applications/抖音.app"

    private let configStore: ConfigStore
    private let isDryRunSmokeTest: Bool

    // Serial queue for input synthesis, focus orchestration, and watchdog timing.
    private let actionQueue = DispatchQueue(label: "com.melomei.couchswipe.action")
    // Dedicated leaf lock for fast in-memory state reads without blocking main or actionQueue.
    private let stateLock = NSLock()

    private var speedHolding = false
    private var speedWatchdogTimer: DispatchSourceTimer?

    private var sleepDeadline: Date?
    private var sleepTotalSec = 0
    private var sleepTimer: DispatchSourceTimer?
    private var sleepGeneration: UInt64 = 0

    private var lastClientSeenAt: Date?
    private var lastActionLabel: String?
    private var lastActionAt: Date?

    // Slider drags push many targets; only the newest one is applied once the queue frees up.
    private var pendingUIVolume: Int?

    private var cachedAudio: AudioState?
    private var audioRefreshPending = false
    private let audioQueue = DispatchQueue(label: "com.melomei.couchswipe.audio")

    private let feedQueue = DispatchQueue(label: "com.melomei.couchswipe.feed", qos: .userInitiated)
    private var enhancedPID: pid_t? // Only accessed on feedQueue.
    private var feed = DouyinFeedSnapshot()
    private var feedPID: pid_t?
    private var feedUpdatedAt = Date.distantPast
    private var feedRefreshPending = false
    private var launchGeneration: UInt64 = 0

    var onStateDidChange: (() -> Void)?

    init(configStore: ConfigStore, isDryRunSmokeTest: Bool = false) {
        self.configStore = configStore
        self.isDryRunSmokeTest = isDryRunSmokeTest
    }

    // MARK: - Permissions & Host Info

    func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return
        }
        DispatchQueue.main.async {
            NSWorkspace.shared.open(url)
        }
    }

    func isDouyinInstalled() -> Bool {
        FileManager.default.fileExists(atPath: DouyinController.douyinAppPath)
    }

    private func runningDouyinApps() -> [NSRunningApplication] {
        guard !isDryRunSmokeTest else { return [] }
        return NSRunningApplication.runningApplications(withBundleIdentifier: Self.douyinBundleID).filter { !$0.isTerminated }
    }

    func douyinRunningApp() -> NSRunningApplication? {
        runningDouyinApps().first
    }

    func currentLocalHost() -> String {
        if let localName = SCDynamicStoreCopyLocalHostName(nil) as String?, !localName.isEmpty {
            return "\(localName).local"
        }
        let host = ProcessInfo.processInfo.hostName
        return host.isEmpty ? "localhost" : host
    }

    func currentLANIPv4() -> String {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return "127.0.0.1"
        }
        defer { freeifaddrs(ifaddrPointer) }

        var en0Private: String?
        var physicalPrivate: String?
        var en0Any: String?
        var otherRoutable: String?

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            let interface = current.pointee
            cursor = interface.ifa_next

            guard let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp && !isLoopback else { continue }

            let name = String(cString: interface.ifa_name)
            // Skip VPN tunnels, AWDL, and Apple low-latency Wi-Fi virtual interfaces.
            if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("ap") {
                continue
            }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = String(cString: hostname)
            if ip.hasPrefix("169.254.") || ip.hasPrefix("127.") {
                continue
            }

            let privateIP = isPrivateRFC1918(ip)
            if name == "en0" {
                if privateIP {
                    en0Private = en0Private ?? ip
                } else {
                    en0Any = en0Any ?? ip
                }
            } else if name.hasPrefix("en") || name.hasPrefix("bridge") {
                if privateIP {
                    physicalPrivate = physicalPrivate ?? ip
                } else {
                    otherRoutable = otherRoutable ?? ip
                }
            } else if privateIP {
                otherRoutable = otherRoutable ?? ip
            }
        }

        return en0Private ?? physicalPrivate ?? en0Any ?? otherRoutable ?? "127.0.0.1"
    }

    private func isPrivateRFC1918(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        return false
    }

    func listDisplays() -> [DisplaySummary] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displayIDs, &count) == .success else {
            return []
        }
        let mainID = CGMainDisplayID()
        return displayIDs.prefix(Int(count)).map { id in
            let bounds = CGDisplayBounds(id)
            return DisplaySummary(
                id: id,
                builtin: CGDisplayIsBuiltin(id) != 0,
                main: id == mainID,
                x: Int(bounds.origin.x),
                y: Int(bounds.origin.y),
                width: Int(bounds.width),
                height: Int(bounds.height)
            )
        }
    }

    // MARK: - Remote Activity

    func recordClientHeartbeat() {
        let now = Date()
        stateLock.lock()
        let wasConnected = RemoteActivity(clientSeenAt: lastClientSeenAt, actionLabel: nil, actionAt: nil).clientConnected(at: now)
        lastClientSeenAt = now
        stateLock.unlock()
        if !wasConnected {
            notifyStateChanged()
        }
    }

    func recordRemoteAction(_ label: String) {
        let now = Date()
        stateLock.lock()
        lastClientSeenAt = now
        lastActionLabel = label
        lastActionAt = now
        stateLock.unlock()
        notifyStateChanged()
    }

    func remoteActivity() -> RemoteActivity {
        stateLock.lock()
        defer { stateLock.unlock() }
        return RemoteActivity(clientSeenAt: lastClientSeenAt, actionLabel: lastActionLabel, actionAt: lastActionAt)
    }

    // MARK: - Status & Diagnostics

    func currentAudioState(forceRefresh: Bool = false) -> AudioState {
        audioQueue.sync { readAudioState(forceRefresh: forceRefresh) }
    }

    private func readAudioState(forceRefresh: Bool = false) -> AudioState {
        let device = readDefaultOutputDevice()

        stateLock.lock()
        let cached = cachedAudio
        stateLock.unlock()

        if !forceRefresh,
           let cached = cached,
           cached.audioDeviceID == device.id,
           Date().timeIntervalSince(cached.updatedAt) < 2.0 {
            return cached
        }

        let queried = queryAppleScriptVolumeSettings(device: device)
        cacheAudio(queried)
        return queried
    }

    func cachedAudioStateNonBlocking() -> AudioState {
        let device = readDefaultOutputDevice()
        stateLock.lock()
        let cached = cachedAudio
        stateLock.unlock()

        if let cached = cached, cached.audioDeviceID == device.id {
            return cached
        }
        return AudioState(
            volume: nil,
            muted: false,
            volumeAdjustable: false,
            audioDevice: device.name,
            audioDeviceID: device.id,
            updatedAt: .distantPast
        )
    }

    func refreshAudioAsync() {
        stateLock.lock()
        let alreadyPending = audioRefreshPending
        audioRefreshPending = true
        stateLock.unlock()
        guard !alreadyPending else { return }

        audioQueue.async { [weak self] in
            guard let self else { return }
            _ = self.readAudioState(forceRefresh: true)
            self.stateLock.lock()
            self.audioRefreshPending = false
            self.stateLock.unlock()
            self.notifyStateChanged()
        }
    }

    func sleepTimerSnapshot() -> (remainingSec: Int, totalSec: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let deadline = sleepDeadline else { return (0, 0) }
        let remaining = Int(ceil(deadline.timeIntervalSinceNow))
        return remaining > 0 ? (remaining, sleepTotalSec) : (0, 0)
    }

    func statusDictionary(boundPort: Int? = nil, forceAudioRefresh: Bool = false, pendingFeed: DouyinFeedSnapshot? = nil) -> [String: Any] {
        let app = douyinRunningApp()
        let audio = pendingFeed == nil ? currentAudioState(forceRefresh: forceAudioRefresh) : cachedAudioStateNonBlocking()
        let trusted = isAccessibilityTrusted()
        let pid = app?.processIdentifier
        refreshFeedStateAsync(for: pid, trusted: trusted)
        let snapshot = pendingFeed ?? cachedFeedStateNonBlocking(for: pid, trusted: trusted)
        let quitOnSleep = configStore.quitDouyinOnSleep
        let effectivePort = boundPort ?? configStore.port
        let sleep = sleepTimerSnapshot()
        let customMinutes = configStore.customSleepMinutes

        var dict: [String: Any] = [
            "ok": true,
            "accessibility": trusted,
            "douyinRunning": app != nil,
            "douyinFrontmost": app?.isActive ?? false,
            "muted": audio.muted,
            "volumeAdjustable": audio.volumeAdjustable,
            "audioDevice": audio.audioDevice,
            "sleepTimerRemainingSec": sleep.remainingSec,
            "sleepTimerTotalSec": sleep.totalSec,
            "customSleepMinutes": customMinutes.map { $0 as Any } ?? NSNull(),
            "sleepAction": quitOnSleep ? "quit" : "mute",
            "host": currentLocalHost(),
            "ip": currentLANIPv4(),
            "port": effectivePort
        ]
        if let vol = audio.volume {
            dict["volume"] = vol
        } else {
            dict["volume"] = NSNull()
        }
        dict.merge(snapshot.fields) { _, new in new }
        return dict
    }

    func checkReportDictionary() -> [String: Any] {
        let audio = currentAudioState(forceRefresh: true)
        let pid = douyinRunningApp()?.processIdentifier
        let trusted = isAccessibilityTrusted()
        let snapshot = feedQueue.sync {
            var snapshot = cachedFeedStateNonBlocking(for: pid, trusted: trusted)
            snapshot.state = probeFeedState(pid: pid, trusted: trusted)
            return snapshot
        }
        var dict: [String: Any] = [
            "accessibility": trusted,
            "douyinInstalled": isDouyinInstalled(),
            "douyinRunning": pid != nil,
            "displays": listDisplays().map { $0.toDictionary() },
            "audioDevice": audio.audioDevice,
            "muted": audio.muted,
            "volumeAdjustable": audio.volumeAdjustable,
            "ip": currentLANIPv4(),
            "host": currentLocalHost(),
            "port": configStore.port
        ]
        if let vol = audio.volume {
            dict["volume"] = vol
        } else {
            dict["volume"] = NSNull()
        }
        dict.merge(snapshot.fields) { _, new in new }
        return dict
    }

    // MARK: - Action Execution

    func handleAction(payload: [String: Any]) -> ActionOutcome {
        guard let action = payload["action"] as? String, !action.isEmpty else {
            return ActionOutcome(ok: false, error: "缺少 action 参数")
        }

        if action == "launch_douyin" || action == "start_watching" { return startWatching() }
        return actionQueue.sync {
            if action == "quit_douyin" { return quitDouyinLocked() }
            if isDryRunSmokeTest { return ActionOutcome(ok: true, error: nil) }
            if action != "speed_down" && action != "speed_up" {
                releaseSpeedHoldIfNeededLocked()
            }

            switch action {
            case "next":
                return sendDouyinKeystrokeLocked(125)
            case "prev":
                return sendDouyinKeystrokeLocked(126)
            case "play_pause":
                return sendDouyinKeystrokeLocked(49)
            case "like":
                return sendDouyinKeystrokeLocked(6)
            case "comment":
                return sendDouyinKeystrokeLocked(7)
            case "favorite":
                return sendDouyinKeystrokeLocked(8)
            case "clear_screen":
                return sendDouyinKeystrokeLocked(38)
            case "fullscreen":
                return sendDouyinKeystrokeLocked(4)
            case "web_fullscreen":
                return sendDouyinKeystrokeLocked(16)
            case "seek_forward":
                return sendDouyinKeystrokeLocked(124)
            case "seek_backward":
                return sendDouyinKeystrokeLocked(123)
            case "speed_down":
                return handleSpeedDownLocked()
            case "speed_up":
                return handleSpeedUpLocked()
            case "scroll":
                return handleScrollLocked(payload: payload)
            case "volume_set":
                return handleVolumeSetLocked(payload: payload)
            case "volume_step":
                return handleVolumeStepLocked(payload: payload)
            case "volume_up":
                return handleVolumeStepLocked(payload: ["delta": 6])
            case "volume_down":
                return handleVolumeStepLocked(payload: ["delta": -6])
            case "mute_toggle":
                return handleMuteToggleLocked()
            default:
                return ActionOutcome(ok: false, error: "不支持的操作: \(action)")
            }
        }
    }

    // MARK: - Sleep Handling

    private enum SleepRequest {
        case cancel, minutes(Int), seconds(Int), now
    }

    func handleSleep(payload: [String: Any]) -> ActionOutcome {
        guard let mode = payload["mode"] as? String, !mode.isEmpty else {
            return ActionOutcome(ok: false, error: "缺少 mode 参数")
        }

        let request: SleepRequest
        switch mode {
        case "cancel":
            request = .cancel
        case "timer":
            let limits = AppConfig.sleepMinutesRange
            let error = ActionOutcome(ok: false, error: "定时时长需在 1 到 180 分钟之间")
            if let raw = payload["minutes"] {
                guard let minutes = parseSleepDuration(raw, within: limits) else { return error }
                request = .minutes(minutes)
            } else {
                let secondsRange = 1...(limits.upperBound * 60)
                guard let seconds = parseSleepDuration(payload["seconds"], within: secondsRange)
                    ?? parseSleepDuration(payload["durationSec"], within: secondsRange) else { return error }
                request = .seconds(seconds)
            }
        case "now":
            request = .now
        default:
            return ActionOutcome(ok: false, error: "不支持的休眠模式: \(mode)")
        }

        let requestedQuitDouyin: Bool?
        if let raw = payload["quitDouyin"] {
            guard let quit = raw as? Bool else {
                return ActionOutcome(ok: false, error: "无效的 quitDouyin 参数")
            }
            requestedQuitDouyin = quit
        } else if let raw = payload["sleepAction"] {
            guard let action = raw as? String, action == "quit" || action == "mute" else {
                return ActionOutcome(ok: false, error: "不支持的休眠操作")
            }
            requestedQuitDouyin = action == "quit"
        } else {
            requestedQuitDouyin = nil
        }

        if mode == "timer", let quit = requestedQuitDouyin {
            configStore.setQuitDouyinOnSleep(quit)
        }

        switch request {
        case .cancel: cancelSleepTimer()
        case .minutes(let minutes): startSleepTimer(minutes: minutes)
        case .seconds(let seconds): startSleepTimer(seconds: seconds)
        case .now:
            return executeSleepSequence(quitDouyin: requestedQuitDouyin ?? configStore.quitDouyinOnSleep,
                                        generation: cancelSleepTimer())
        }
        return ActionOutcome(ok: true, error: nil)
    }

    private func parseSleepDuration(_ raw: Any?, within range: ClosedRange<Int>) -> Int? {
        if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return nil
        }
        let value = (raw as? Double) ?? (raw as? String).flatMap { Double($0) }
        guard let value, value.isFinite,
              (Double(range.lowerBound)...Double(range.upperBound)).contains(value) else {
            return nil
        }
        return Int(value.rounded())
    }

    /// Starting a duration other than the fixed presets remembers it as the fourth preset on both clients.
    func startSleepTimer(minutes: Int) {
        let clamped = min(max(minutes, AppConfig.sleepMinutesRange.lowerBound), AppConfig.sleepMinutesRange.upperBound)
        if !AppConfig.presetSleepMinutes.contains(clamped) {
            configStore.setCustomSleepMinutes(clamped)
        }
        startSleepTimer(seconds: clamped * 60)
    }

    @discardableResult
    func startSleepTimer(seconds: Int) -> UInt64 {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)

        stateLock.lock()
        sleepGeneration += 1
        let generation = sleepGeneration
        sleepTimer?.cancel()
        sleepDeadline = Date().addingTimeInterval(TimeInterval(seconds))
        sleepTotalSec = seconds
        sleepTimer = timer
        timer.setEventHandler { [weak self] in
            self?.sleepTimerDidFire(generation: generation)
        }
        timer.resume()
        stateLock.unlock()

        notifyStateChanged()
        return generation
    }

    @discardableResult
    func sleepTimerDidFire(generation: UInt64, at now: Date = Date()) -> Bool {
        stateLock.lock()
        guard sleepGeneration == generation, let deadline = sleepDeadline else {
            stateLock.unlock()
            return false
        }
        let expired = deadline <= now
        if expired { clearSleepTimerLocked() }
        stateLock.unlock()

        notifyStateChanged()
        if expired {
            executeSleepSequence(quitDouyin: configStore.quitDouyinOnSleep, generation: generation)
        }
        return expired
    }

    private func clearSleepTimerLocked() {
        sleepTimer?.cancel()
        sleepTimer = nil
        sleepDeadline = nil
        sleepTotalSec = 0
    }

    @discardableResult
    func cancelSleepTimer(notify: Bool = true) -> UInt64 {
        stateLock.lock()
        sleepGeneration += 1
        let generation = sleepGeneration
        clearSleepTimerLocked()
        stateLock.unlock()
        if notify { notifyStateChanged() }
        return generation
    }

    func triggerSleepNowFromUI() {
        let generation = cancelSleepTimer()
        let quitDouyin = configStore.quitDouyinOnSleep
        DispatchQueue.global(qos: .userInitiated).async {
            self.executeSleepSequence(quitDouyin: quitDouyin, generation: generation)
        }
    }

    @discardableResult
    private func whileSleepIsCurrent(_ generation: UInt64?, _ action: () throws -> Void) rethrows -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard generation == nil || sleepGeneration == generation else { return false }
        try action()
        return true
    }

    private func isSleepCurrent(_ generation: UInt64?) -> Bool {
        whileSleepIsCurrent(generation, {})
    }

    private static let sleepCancelled = ActionOutcome(ok: false, error: "收工操作已取消")

    private func quitDouyinLocked(generation: UInt64? = nil) -> ActionOutcome {
        guard whileSleepIsCurrent(generation, { releaseSpeedHoldIfNeededLocked() }) else { return Self.sleepCancelled }

        // Finish any previously accepted launch before collecting instances, even on a cold start.
        return feedQueue.sync {
            var targets = Set<NSRunningApplication>()
            func requestExit(force: Bool, wait: Duration) -> Bool {
                targets.formUnion(runningDouyinApps())
                guard whileSleepIsCurrent(generation, {
                    for app in targets where !app.isTerminated {
                        if force { app.forceTerminate() } else { app.terminate() }
                    }
                }) else { return false }

                let deadline = ContinuousClock.now + wait
                while isSleepCurrent(generation) {
                    if targets.allSatisfy(\.isTerminated) && douyinRunningApp() == nil { return true }
                    if ContinuousClock.now >= deadline { break }
                    Thread.sleep(forTimeInterval: 0.05)
                }
                return false
            }

            guard requestExit(force: false, wait: .seconds(2)) || requestExit(force: true, wait: .milliseconds(500)) else {
                return isSleepCurrent(generation) ? ActionOutcome(ok: false, error: "未能确认抖音已退出，请重试") : Self.sleepCancelled
            }
            enhancedPID = nil
            stateLock.withLock {
                launchGeneration &+= 1
                feed = DouyinFeedSnapshot(state: .notRunning)
                feedPID = nil
                feedUpdatedAt = Date()
            }
            notifyStateChanged()
            return ActionOutcome(ok: true, error: nil)
        }
    }

    // Keep login.framework loaded for the lifetime of the resolved function pointer.
    private static let lockScreenSymbol: UnsafeMutableRawPointer? = {
        guard let login = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY) else { return nil }
        return dlsym(login, "SACLockScreenImmediate")
    }()

    static func canResolveLockScreenSymbol() -> Bool {
        lockScreenSymbol != nil
    }

    private func lockScreenImmediately() -> Bool {
        if let symbol = Self.lockScreenSymbol {
            let lock = unsafeBitCast(symbol, to: (@convention(c) () -> Int32).self)
            return lock() == 0
        }
        return isAccessibilityTrusted() && postKeyboardTap(keyCode: 12, flags: [.maskControl, .maskCommand])
    }

    @discardableResult
    private func executeSleepSequence(quitDouyin: Bool, generation: UInt64) -> ActionOutcome {
        actionQueue.sync {
            if quitDouyin {
                let quit = quitDouyinLocked(generation: generation)
                guard quit.ok else { return quit }
            } else if !isDryRunSmokeTest {
                guard whileSleepIsCurrent(generation, { releaseSpeedHoldIfNeededLocked() }) else { return Self.sleepCancelled }
                if let app = douyinRunningApp(), douyinHoldsPlaybackAssertion(pid: app.processIdentifier),
                   isAccessibilityTrusted(), isSleepCurrent(generation), ensureDouyinFocusedLocked() == nil {
                    whileSleepIsCurrent(generation) { _ = postKeyboardTap(keyCode: 49, flags: []) }
                }
                _ = runProcess("/usr/bin/osascript", arguments: ["-e", "set volume output muted true"], timeoutSec: 2.0, sleepGeneration: generation)
                refreshAudioAsync()
            }

            if isDryRunSmokeTest { return ActionOutcome(ok: true, error: nil) }
            var locked = false
            guard whileSleepIsCurrent(generation, { locked = lockScreenImmediately() }) else { return Self.sleepCancelled }
            guard locked else { return ActionOutcome(ok: false, error: "未能触发锁屏，请检查 Mac 辅助功能权限") }

            // The lock-screen transition can wake a display that was blanked too early.
            Thread.sleep(forTimeInterval: 0.45)
            let result = runProcess("/usr/bin/pmset", arguments: ["displaysleepnow"], timeoutSec: 3, sleepGeneration: generation)
            guard result.exitCode == 0 else {
                return isSleepCurrent(generation) ? ActionOutcome(ok: false, error: "已触发锁屏，未能关闭显示器") : Self.sleepCancelled
            }
            return ActionOutcome(ok: true, error: nil)
        }
    }

    private func douyinHoldsPlaybackAssertion(pid: pid_t) -> Bool {
        let result = runProcess("/usr/bin/pmset", arguments: ["-g", "assertions"], timeoutSec: 2.0)
        guard result.exitCode == 0 else { return true }
        let pidMarker = "pid \(pid)("
        for line in result.stdout.split(separator: "\n") {
            let text = String(line)
            if text.contains(pidMarker) &&
                (text.contains("PreventUserIdleDisplaySleep") ||
                 text.contains("PreventUserIdleSystemSleep") ||
                 text.contains("ExternalMedia") ||
                 text.contains("Audio")) {
                return true
            }
        }
        return false
    }

    // MARK: - Douyin Focus & Launch

    private func ensureDouyinFocusedLocked() -> String? {
        guard isAccessibilityTrusted() else {
            return "未授予辅助功能权限，请在 Mac「躺刷」窗口中授权"
        }
        guard let app = douyinRunningApp() else {
            return "抖音未运行，请先点「一键开刷」"
        }

        if app.isHidden {
            app.unhide()
        }
        if !app.isActive {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            raiseMainWindow(axApp: axApp)
            app.activate(options: [.activateAllWindows])

            let deadline = Date().addingTimeInterval(0.32)
            while Date() < deadline {
                if app.isActive { break }
                Thread.sleep(forTimeInterval: 0.015)
            }
            // Give Electron's renderer a brief beat to settle focus before posting keystrokes.
            Thread.sleep(forTimeInterval: 0.03)
        }
        return nil
    }

    static func classifyFeedState(urlString: String?, hasSlideList: Bool = false) -> DouyinFeedState {
        if hasSlideList { return .recommend }
        guard let urlString, let url = URLComponents(string: urlString),
              ["http", "https"].contains(url.scheme?.lowercased()), url.host?.isEmpty == false else {
            return .unknown
        }
        if url.queryItems?.contains(where: { $0.name == "recommend" && $0.value == "1" }) == true {
            return .recommend
        }
        return url.path.contains("/jingxuan") ? .discover : .other
    }

    func cachedFeedStateNonBlocking(for pid: pid_t?, trusted: Bool) -> DouyinFeedSnapshot {
        stateLock.withLock {
            var snapshot = feed
            if pid != feedPID { snapshot.error = nil }
            if pid == nil { snapshot.state = .notRunning }
            else if pid != feedPID || !trusted { snapshot.state = .unknown }
            return snapshot
        }
    }

    func refreshFeedStateAsync(for pid: pid_t?, trusted: Bool) {
        guard !isDryRunSmokeTest else { return }
        let generation: UInt64? = stateLock.withLock {
            guard !feed.opening, !feedRefreshPending,
                  feedPID != pid || Date().timeIntervalSince(feedUpdatedAt) >= 2 else { return nil }
            feedRefreshPending = true
            return launchGeneration
        }
        guard let generation else { return }
        feedQueue.async {
            defer { self.stateLock.withLock { self.feedRefreshPending = false } }
            guard self.stateLock.withLock({ self.launchGeneration == generation }) else { return }
            let state = self.probeFeedState(pid: pid, trusted: trusted)
            let changed = self.stateLock.withLock {
                guard self.launchGeneration == generation else { return false }
                let changed = self.feed.state != state || self.feedPID != pid
                if self.feedPID != pid || (state == .recommend && self.feed.state != .recommend) { self.feed.error = nil }
                self.feed.state = state
                self.feedPID = pid
                self.feedUpdatedAt = Date()
                return changed
            }
            if changed { self.notifyStateChanged() }
        }
    }

    private func startWatching() -> ActionOutcome {
        var warmWork: DispatchWorkItem?
        var warmResult: ActionOutcome?
        // Order launch and quit requests, but let other inputs through while the feed is opening.
        let receipt = actionQueue.sync {
            releaseSpeedHoldIfNeededLocked()
            let app = douyinRunningApp()
            let pid = app?.processIdentifier
            let (accepted, generation): (DouyinFeedSnapshot, UInt64?) = stateLock.withLock {
                guard !feed.opening else { return (feed, nil) }
                launchGeneration &+= 1
                if pid == nil { feed.state = .notRunning }
                else if pid != feedPID { feed.state = .unknown }
                feedPID = pid
                feed.opening = true
                feed.error = nil
                return (feed, launchGeneration)
            }
            let pending = ActionOutcome(ok: true, error: nil, pendingFeed: accepted)
            guard let generation else { return pending }
            notifyStateChanged()

            if let app, hasDouyinWindow(app) {
                let work = DispatchWorkItem { warmResult = self.finishWatching(app: app, generation: generation, cold: false) }
                warmWork = work
                feedQueue.async(execute: work)
            } else {
                feedQueue.async { self.finishWatching(app: app, generation: generation, cold: true) }
            }
            return pending
        }
        warmWork?.wait()
        return warmResult ?? receipt
    }

    private func hasDouyinWindow(_ app: NSRunningApplication) -> Bool {
        guard isAccessibilityTrusted() else { return douyinWindowBounds(pid: app.processIdentifier) != nil }
        return douyinWindow(for: app, timeout: 0.15) != nil
    }

    private func douyinWindow(for app: NSRunningApplication, timeout: Float) -> AXUIElement? {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, timeout)
        return focusedOrFirstWindow(axApp: element)
    }

    @discardableResult
    private func finishWatching(app: NSRunningApplication?, generation: UInt64, cold: Bool) -> ActionOutcome {
        let deadline = Date().addingTimeInterval(10)
        var app = app
        var state = DouyinFeedState.unknown
        var error: String?
        if cold {
            (app, error) = openDouyin(until: deadline)
        }
        if error == nil, var target = app {
            (state, error) = enterRecommendation(app: &target, windowDeadline: deadline, cold: cold)
            app = target
        }
        let pid = douyinRunningApp()?.processIdentifier
        if pid == nil { state = .notRunning }
        else if pid != app?.processIdentifier { state = .unknown }
        if state != .recommend && error == nil { error = "未能确认推荐流，请重试" }

        stateLock.withLock {
            guard generation == launchGeneration else { return }
            feed = DouyinFeedSnapshot(state: state, opening: false, error: error)
            feedPID = pid
            feedUpdatedAt = Date()
        }
        notifyStateChanged()
        return ActionOutcome(ok: error == nil, error: error)
    }

    static func douyinLaunchConfiguration() -> NSWorkspace.OpenConfiguration {
        // OpenConfiguration.environment adds overrides. Leave the GUI defaults to Launch Services.
        unsetenv("ELECTRON_RUN_AS_NODE")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        return config
    }

    private func openDouyin(until deadline: Date) -> (NSRunningApplication?, String?) {
        if isDryRunSmokeTest { return (nil, "自检模拟抖音未能启动") }
        guard isDouyinInstalled() else { return (nil, "未在 /Applications 找到抖音.app") }
        let config = Self.douyinLaunchConfiguration()
        let done = DispatchSemaphore(value: 0)
        var result: (NSRunningApplication?, String?) = (nil, nil)
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: Self.douyinAppPath), configuration: config) { app, err in
            result = (app, err?.localizedDescription)
            done.signal()
        }
        guard done.wait(timeout: .now() + max(0, deadline.timeIntervalSinceNow)) == .success else {
            return (nil, "未能及时打开抖音，请重试")
        }
        return result
    }

    static func waitForWindow<App, Window>(
        of app: inout App, until deadline: Date?, isTerminated: (App) -> Bool,
        runningApp: () -> App?, findWindow: (App) -> Window?
    ) -> Result<Window, DouyinWindowError> {
        var window = findWindow(app)
        while true {
            if isTerminated(app) {
                guard let liveApp = runningApp() else { return .failure(.exited) }
                app = liveApp
                window = findWindow(app)
            }
            if let window { return .success(window) }
            guard let deadline, Date() < deadline else { return .failure(.notReady) }
            Thread.sleep(forTimeInterval: 0.1)
            window = findWindow(app)
        }
    }

    private func enterRecommendation(app: inout NSRunningApplication, windowDeadline: Date, cold: Bool) -> (DouyinFeedState, String?) {
        func activate(_ target: NSRunningApplication) {
            if target.isHidden { target.unhide() }
            target.activate(options: [.activateAllWindows])
        }
        activate(app)
        guard isAccessibilityTrusted() else { return (.unknown, "请先在 Mac 授予辅助功能权限") }
        let windowResult = Self.waitForWindow(
            of: &app, until: cold ? windowDeadline : nil, isTerminated: \.isTerminated,
            runningApp: {
                guard let replacement = self.douyinRunningApp() else { return nil }
                activate(replacement)
                return replacement
            },
            findWindow: { self.douyinWindow(for: $0, timeout: 0.2) }
        )
        let window: AXUIElement
        switch windowResult {
        case .success(let found): window = found
        case .failure(let error): return (error == .exited ? .notRunning : .unknown, error.rawValue)
        }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.2)
        AXUIElementSetMessagingTimeout(window, 0.2)
        AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let target = moveDouyinWindowToExternalDisplayIfPresent(window: window)
        let result = switchToRecommendation(app: app, axApp: axApp, window: window, cold: cold)
        guard result.0 == .recommend else { return result }

        // A fullscreen window can reject a move even though its feed is ready.
        let deadline = Date().addingTimeInterval(0.4)
        repeat {
            if app.isActive && (target.map { windowIsOnDisplay(window, bounds: $0) } ?? true) {
                return (.recommend, nil)
            }
            Thread.sleep(forTimeInterval: 0.06)
        } while Date() < deadline
        return (.recommend, app.isActive ? "推荐流已就绪，未能确认窗口在大屏" : "推荐流已就绪，未能唤起抖音到前台")
    }

    private func switchToRecommendation(app: NSRunningApplication, axApp: AXUIElement, window: AXUIElement,
                                        cold: Bool) -> (DouyinFeedState, String?) {
        configureElectron(axApp, pid: app.processIdentifier)
        var retriedAccessibility = false
        func currentPage(until deadline: Date) -> AXUIElement? {
            let page = businessWebArea(in: window, until: deadline)
            if page == nil && !retriedAccessibility {
                configureElectron(axApp, pid: app.processIdentifier, force: true)
                retriedAccessibility = true
            }
            return page
        }

        var state = DouyinFeedState.unknown
        let deadline = Date().addingTimeInterval(cold ? 8 : 1.2)
        repeat {
            if app.isTerminated { return (.notRunning, "抖音已退出") }
            let page = currentPage(until: deadline)
            state = page.map { pageState($0, until: deadline) } ?? .unknown
            if state == .recommend { return (state, nil) }
            if let page, state != .unknown, let link = recommendationLink(in: page, until: deadline) {
                guard AXUIElementPerformAction(link, kAXPressAction as CFString) == .success else {
                    return (state, "未能点击「推荐」，请重试")
                }
                let confirmationDeadline = Date().addingTimeInterval(cold ? 3 : 2.5)
                repeat {
                    if app.isTerminated { return (.notRunning, "抖音已退出") }
                    state = currentPage(until: confirmationDeadline).map { pageState($0, until: confirmationDeadline) } ?? .unknown
                    if state == .recommend { return (state, nil) }
                    Thread.sleep(forTimeInterval: 0.1)
                } while Date() < confirmationDeadline
                return (state, "已点击「推荐」，但未能确认进入推荐流")
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        return (state, state == .unknown ? "未能读取抖音页面，请重试" : "找不到「推荐」入口，请手动切换")
    }

    private func configureElectron(_ app: AXUIElement, pid: pid_t, force: Bool = false) {
        guard force || enhancedPID != pid else { return }
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        // Douyin 8.8.1 exposes its Electron DOM even when this setter returns kAXErrorNotImplemented.
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        enhancedPID = pid
    }

    private func probeFeedState(pid: pid_t?, trusted: Bool) -> DouyinFeedState {
        guard let pid else {
            enhancedPID = nil
            return .notRunning
        }
        guard trusted else { return .unknown }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        configureElectron(app, pid: pid)
        guard let window = focusedOrFirstWindow(axApp: app) else { return .unknown }
        let deadline = Date().addingTimeInterval(0.35)
        guard let page = businessWebArea(in: window, until: deadline) else {
            configureElectron(app, pid: pid, force: true)
            return .unknown
        }
        return pageState(page, until: deadline)
    }

    private func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func urlString(of element: AXUIElement) -> String? {
        let value = attribute(kAXURLAttribute, of: element)
        return (value as? URL)?.absoluteString ?? value as? String
    }

    private enum AXVisit { case match, children, skip }

    // Limit both traversal and allocation even when the Electron document contains thousands of nodes.
    private func findElement(in root: AXUIElement, limit: Int, until deadline: Date,
                             visit: (AXUIElement) -> AXVisit) -> AXUIElement? {
        var queue = [root]
        var index = 0
        while index < queue.count && Date() < deadline {
            let element = queue[index]
            index += 1
            AXUIElementSetMessagingTimeout(element, 0.15)
            switch visit(element) {
            case .match: return element
            case .skip: continue
            case .children:
                var values: CFArray?
                if queue.count < limit,
                   AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, limit - queue.count, &values) == .success,
                   let children = values as? [AXUIElement] {
                    queue.append(contentsOf: children)
                }
            }
        }
        return nil
    }

    private func businessWebArea(in window: AXUIElement, until deadline: Date) -> AXUIElement? {
        findElement(in: window, limit: 72, until: deadline) { node in
            guard attribute(kAXRoleAttribute, of: node) as? String == "AXWebArea" else { return .children }
            return Self.classifyFeedState(urlString: urlString(of: node)) == .unknown ? .skip : .match
        }
    }

    private func pageState(_ page: AXUIElement, until deadline: Date) -> DouyinFeedState {
        let url = urlString(of: page)
        let state = Self.classifyFeedState(urlString: url)
        guard state == .other || state == .discover else { return state }
        let slideList = findElement(in: page, limit: 48, until: deadline) { node in
            switch attribute("AXDOMIdentifier", of: node) as? String {
            case "slidelist", "recommend-slidelist": return .match
            case "douyin-navigation": return .skip
            default: return .children
            }
        }
        return Self.classifyFeedState(urlString: url, hasSlideList: slideList != nil)
    }

    private func recommendationLink(in page: AXUIElement, until deadline: Date) -> AXUIElement? {
        guard let navigation = findElement(in: page, limit: 100, until: deadline, visit: { node in
            attribute("AXDOMIdentifier", of: node) as? String == "douyin-navigation" ? .match : .children
        }) else { return nil }

        return findElement(in: navigation, limit: 180, until: deadline) { node in
            guard attribute(kAXRoleAttribute, of: node) as? String == "AXLink" else { return .children }
            if attribute(kAXDescriptionAttribute, of: node) as? String == "推荐" ||
                Self.classifyFeedState(urlString: urlString(of: node)) == .recommend { return .match }
            if let parent = attribute(kAXParentAttribute, of: node), CFGetTypeID(parent) == AXUIElementGetTypeID() {
                let classes = attribute("AXDOMClassList", of: parent as! AXUIElement) as? [String]
                if classes?.contains("tab-recommend") == true { return .match }
            }
            return .skip
        }
    }

    private func moveDouyinWindowToExternalDisplayIfPresent(window: AXUIElement) -> CGRect? {
        let displays = listDisplays()
        guard let external = displays.first(where: { !$0.builtin }) else { return nil }
        let targetRect = externalQuartzWorkArea(display: external)
        var origin = CGPoint(x: targetRect.origin.x, y: targetRect.origin.y)
        var size = CGSize(width: targetRect.size.width, height: targetRect.size.height)

        if let posVal = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
        }
        if let sizeVal = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal)
        }
        if let posVal = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
        }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        return CGDisplayBounds(external.id)
    }

    private func windowIsOnDisplay(_ window: AXUIElement, bounds: CGRect) -> Bool {
        var position = CGPoint.zero
        var size = CGSize.zero
        guard let origin = attribute(kAXPositionAttribute, of: window), CFGetTypeID(origin) == AXValueGetTypeID(),
              let dimensions = attribute(kAXSizeAttribute, of: window), CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(origin as! AXValue, .cgPoint, &position),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size) else { return false }
        let frame = CGRect(origin: position, size: size)
        return bounds.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    private func externalQuartzWorkArea(display: DisplaySummary) -> CGRect {
        let bounds = CGDisplayBounds(display.id)
        let topInset: CGFloat = 28.0
        return CGRect(
            x: bounds.origin.x,
            y: bounds.origin.y + topInset,
            width: bounds.width,
            height: max(300.0, bounds.height - topInset)
        )
    }

    private func focusedOrFirstWindow(axApp: AXUIElement) -> AXUIElement? {
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let focusedRef = focusedRef {
            return (focusedRef as! AXUIElement)
        }
        var mainRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &mainRef) == .success,
           let mainRef = mainRef {
            return (mainRef as! AXUIElement)
        }
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let windows = windowsRef as? [AXUIElement],
           let first = windows.first {
            return first
        }
        return nil
    }

    private func raiseMainWindow(axApp: AXUIElement) {
        if let window = focusedOrFirstWindow(axApp: axApp) {
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
    }

    // MARK: - Keyboard & Speed Hold Watchdog

    private func sendDouyinKeystrokeLocked(_ keyCode: CGKeyCode, flags: CGEventFlags = []) -> ActionOutcome {
        if let err = ensureDouyinFocusedLocked() {
            return ActionOutcome(ok: false, error: err)
        }
        guard postKeyboardTap(keyCode: keyCode, flags: flags) else {
            return ActionOutcome(ok: false, error: "发送按键事件失败")
        }
        return ActionOutcome(ok: true, error: nil)
    }

    private func handleSpeedDownLocked() -> ActionOutcome {
        if let err = ensureDouyinFocusedLocked() {
            return ActionOutcome(ok: false, error: err)
        }
        guard postKeyboardEvent(keyCode: 124, keyDown: true, flags: []) else {
            return ActionOutcome(ok: false, error: "发送长按倍速事件失败")
        }
        speedHolding = true
        resetSpeedWatchdogLocked()
        return ActionOutcome(ok: true, error: nil)
    }

    private func handleSpeedUpLocked() -> ActionOutcome {
        cancelSpeedWatchdogLocked()
        let wasHolding = speedHolding
        speedHolding = false

        guard isAccessibilityTrusted() else {
            return ActionOutcome(ok: false, error: "未授予辅助功能权限")
        }
        if wasHolding || douyinRunningApp() != nil {
            _ = postKeyboardEvent(keyCode: 124, keyDown: false, flags: [])
        }
        return ActionOutcome(ok: true, error: nil)
    }

    private func releaseSpeedHoldIfNeededLocked() {
        cancelSpeedWatchdogLocked()
        guard speedHolding else { return }
        speedHolding = false
        _ = postKeyboardEvent(keyCode: 124, keyDown: false, flags: [])
    }

    private func resetSpeedWatchdogLocked() {
        cancelSpeedWatchdogLocked()
        let timer = DispatchSource.makeTimerSource(queue: actionQueue)
        timer.schedule(deadline: .now() + .seconds(60))
        timer.setEventHandler { [weak self] in
            self?.releaseSpeedHoldIfNeededLocked()
        }
        speedWatchdogTimer = timer
        timer.resume()
    }

    private func cancelSpeedWatchdogLocked() {
        speedWatchdogTimer?.cancel()
        speedWatchdogTimer = nil
    }

    private func postKeyboardTap(keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
        let downOK = postKeyboardEvent(keyCode: keyCode, keyDown: true, flags: flags)
        usleep(12_000)
        let upOK = postKeyboardEvent(keyCode: keyCode, keyDown: false, flags: flags)
        return downOK && upOK
    }

    private func postKeyboardEvent(keyCode: CGKeyCode, keyDown: Bool, flags: CGEventFlags) -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown) else {
            return false
        }
        if !flags.isEmpty {
            event.flags = flags
        }
        event.post(tap: .cghidEventTap)
        return true
    }

    private func postShiftModifiedKey(keyCode: CGKeyCode) -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let shiftDown = CGEvent(keyboardEventSource: source, virtualKey: 56, keyDown: true),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false),
              let shiftUp = CGEvent(keyboardEventSource: source, virtualKey: 56, keyDown: false) else {
            return false
        }
        keyDown.flags = .maskShift
        keyUp.flags = .maskShift
        shiftDown.post(tap: .cghidEventTap)
        usleep(6_000)
        keyDown.post(tap: .cghidEventTap)
        usleep(10_000)
        keyUp.post(tap: .cghidEventTap)
        usleep(6_000)
        shiftUp.post(tap: .cghidEventTap)
        return true
    }

    // MARK: - Comment & Center Scroll

    private func handleScrollLocked(payload: [String: Any]) -> ActionOutcome {
        if let err = ensureDouyinFocusedLocked() {
            return ActionOutcome(ok: false, error: err)
        }
        guard let app = douyinRunningApp(),
              let bounds = douyinWindowBounds(pid: app.processIdentifier) else {
            return ActionOutcome(ok: false, error: "未找到抖音窗口")
        }

        let area = (payload["area"] as? String) ?? "comment"
        let targetPoint: CGPoint
        if area == "center" {
            targetPoint = CGPoint(x: bounds.minX + bounds.width * 0.5, y: bounds.minY + bounds.height * 0.5)
        } else {
            // In wide 27-inch fullscreen (2560px), Douyin's right-side comment drawer is ~360-420px wide.
            let commentX = min(bounds.maxX - 40, max(bounds.minX + bounds.width * 0.85, bounds.maxX - 180))
            targetPoint = CGPoint(x: commentX, y: bounds.minY + bounds.height * 0.55)
        }

        var deltaY = parseNumericInt(payload["deltaY"])
            ?? parseNumericInt(payload["dy"])
            ?? parseNumericInt(payload["delta"])
            ?? 0
        if deltaY == 0, let direction = payload["direction"] as? String {
            let step = max(1, abs(parseNumericInt(payload["step"]) ?? 120))
            deltaY = direction == "up" ? -step : step
        }
        if deltaY == 0 {
            return ActionOutcome(ok: true, error: nil)
        }

        // Web frontend sends positive deltaY when finger swipes up to scroll comments downward.
        // CoreGraphics pixel scroll uses negative wheel1 to scroll downward.
        let clampedWheelY = Int32(max(-2000, min(2000, -deltaY)))
        guard let source = CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(
                  scrollWheelEvent2Source: source,
                  units: .pixel,
                  wheelCount: 2,
                  wheel1: clampedWheelY,
                  wheel2: 0,
                  wheel3: 0
              ) else {
            return ActionOutcome(ok: false, error: "创建滚轮事件失败")
        }

        // WindowServer routes .cghidEventTap scroll events by live cursor position.
        // Move cursor into the comment drawer when it rests elsewhere so Electron scrolls comments instead of switching videos.
        let currentPos = CGEvent(source: nil)?.location ?? .zero
        if hypot(currentPos.x - targetPoint.x, currentPos.y - targetPoint.y) > 24 {
            CGWarpMouseCursorPosition(targetPoint)
            if let moveEvent = CGEvent(
                mouseEventSource: source,
                mouseType: .mouseMoved,
                mouseCursorPosition: targetPoint,
                mouseButton: .left
            ) {
                moveEvent.post(tap: .cghidEventTap)
            }
        }
        event.location = targetPoint
        event.post(tap: .cghidEventTap)
        return ActionOutcome(ok: true, error: nil)
    }

    private func douyinWindowBounds(pid: pid_t) -> CGRect? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        var bestBounds: CGRect?
        var bestArea: CGFloat = 0

        for entry in windowList {
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == pid else {
                continue
            }
            let layer = entry[kCGWindowLayer as String] as? Int ?? 0
            guard layer == 0 else { continue }
            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 120 && rect.height >= 120 else {
                continue
            }
            let area = rect.width * rect.height
            if area > bestArea {
                bestArea = area
                bestBounds = rect
            }
        }
        return bestBounds
    }

    // MARK: - Volume & HDMI Fallback

    /// The Mac window only adjusts system output; HDMI falls back to Douyin hotkeys, which would steal focus.
    func setVolumeFromUI(percent: Int) {
        let target = max(0, min(100, percent))
        stateLock.lock()
        let alreadyScheduled = pendingUIVolume != nil
        pendingUIVolume = target
        stateLock.unlock()
        guard !alreadyScheduled else { return }

        audioQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let level = self.pendingUIVolume
            self.pendingUIVolume = nil
            self.stateLock.unlock()
            guard let level, !self.isDryRunSmokeTest else { return }
            _ = self.setSystemVolume(level, using: self.readAudioState())
        }
    }

    func toggleMuteFromUI() {
        audioQueue.async { [weak self] in
            guard let self, !self.isDryRunSmokeTest else { return }
            _ = self.toggleSystemMute()
        }
    }

    private func handleVolumeSetLocked(payload: [String: Any]) -> ActionOutcome {
        guard let rawLevel = parseNumericInt(payload["level"]) ?? parseNumericInt(payload["volume"]) else {
            return ActionOutcome(ok: false, error: "缺少音量 level 参数")
        }
        let target = max(0, min(100, rawLevel))
        let result: ActionOutcome? = audioQueue.sync {
            let audio = readAudioState()
            return audio.volumeAdjustable ? setSystemVolume(target, using: audio) : nil
        }
        if let result { return result }
        let diff = target - 50
        return diff == 0 ? ActionOutcome(ok: true, error: nil) : sendDouyinVolumeHotkeysLocked(delta: diff)
    }

    private func setSystemVolume(_ target: Int, using audio: AudioState) -> ActionOutcome {
        guard audio.volumeAdjustable else {
            return ActionOutcome(ok: false, error: "当前输出不支持系统音量")
        }
        let res = runProcess("/usr/bin/osascript", arguments: ["-e", "set volume output volume \(target)"], timeoutSec: 2.0)
        if res.exitCode != 0 {
            return ActionOutcome(ok: false, error: "调节系统音量失败")
        }
        var updated = audio
        updated.volume = target
        if target > 0 { updated.muted = false }
        updated.updatedAt = Date()
        cacheAudio(updated)
        notifyStateChanged()
        return ActionOutcome(ok: true, error: nil)
    }

    private func handleVolumeStepLocked(payload: [String: Any]) -> ActionOutcome {
        var delta = parseNumericInt(payload["delta"]) ?? parseNumericInt(payload["step"]) ?? 0
        if delta == 0, let direction = payload["direction"] as? String {
            delta = direction == "down" ? -6 : 6
        }
        if delta == 0 {
            return ActionOutcome(ok: true, error: nil)
        }

        let changed = audioQueue.sync {
            let audio = readAudioState()
            let current = audio.volume ?? 50
            let target = max(0, min(100, current + delta))
            return setSystemVolume(target, using: audio).ok
        }
        return changed ? ActionOutcome(ok: true, error: nil) : sendDouyinVolumeHotkeysLocked(delta: delta)
    }

    private func sendDouyinVolumeHotkeysLocked(delta: Int) -> ActionOutcome {
        if let err = ensureDouyinFocusedLocked() {
            return ActionOutcome(ok: false, error: err)
        }
        // Keycode 24 is '=' (Shift+= raises volume); 27 is '-' (Shift+- lowers volume).
        let keyCode: CGKeyCode = delta >= 0 ? 24 : 27
        let steps = max(1, min(5, Int(round(Double(abs(delta)) / 6.0))))
        for idx in 0..<steps {
            guard postShiftModifiedKey(keyCode: keyCode) else {
                return ActionOutcome(ok: false, error: "发送抖音音量快捷键失败")
            }
            if idx + 1 < steps {
                usleep(18_000)
            }
        }
        return ActionOutcome(ok: true, error: nil)
    }

    private func handleMuteToggleLocked() -> ActionOutcome {
        audioQueue.sync { toggleSystemMute() }
    }

    private func toggleSystemMute() -> ActionOutcome {
        var audio = readAudioState(forceRefresh: true)
        guard audio.volumeAdjustable else {
            return ActionOutcome(ok: false, error: "当前 HDMI 输出不支持系统静音，请滑动右侧调节音量")
        }
        let nextMuted = !audio.muted
        let flag = nextMuted ? "true" : "false"
        let res = runProcess("/usr/bin/osascript", arguments: ["-e", "set volume output muted \(flag)"], timeoutSec: 2.0)
        if res.exitCode != 0 {
            return ActionOutcome(ok: false, error: "切换静音失败")
        }
        audio.muted = nextMuted
        audio.updatedAt = Date()
        cacheAudio(audio)
        notifyStateChanged()
        return ActionOutcome(ok: true, error: nil)
    }

    private func cacheAudio(_ audio: AudioState) {
        stateLock.lock()
        cachedAudio = audio
        stateLock.unlock()
    }

    // MARK: - CoreAudio & osascript Helpers

    private func readDefaultOutputDevice() -> (id: AudioDeviceID, name: String) {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != 0 else {
            return (0, "默认音频")
        }

        var nameRef: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let nameStatus = AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, &nameRef)
        if nameStatus == noErr, let cfName = nameRef?.takeRetainedValue() {
            return (deviceID, cfName as String)
        }
        return (deviceID, "默认音频")
    }

    private func queryAppleScriptVolumeSettings(device: (id: AudioDeviceID, name: String)) -> AudioState {
        let res = runProcess("/usr/bin/osascript", arguments: ["-e", "get volume settings"], timeoutSec: 2.0)
        guard res.exitCode == 0 else {
            return AudioState(volume: nil, muted: false, volumeAdjustable: false, audioDevice: device.name, audioDeviceID: device.id, updatedAt: Date())
        }
        let text = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        var volume: Int?
        var adjustable = false
        var muted = false

        for segment in text.split(separator: ",") {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("output volume:") {
                let raw = trimmed.dropFirst("output volume:".count).trimmingCharacters(in: .whitespaces)
                if raw == "missing value" {
                    volume = nil
                    adjustable = false
                } else if let parsed = Int(raw) {
                    volume = parsed
                    adjustable = true
                }
            } else if trimmed.hasPrefix("output muted:") {
                let raw = trimmed.dropFirst("output muted:".count).trimmingCharacters(in: .whitespaces)
                muted = (raw == "true")
            }
        }

        return AudioState(
            volume: volume,
            muted: muted,
            volumeAdjustable: adjustable,
            audioDevice: device.name,
            audioDeviceID: device.id,
            updatedAt: Date()
        )
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
    }

    private func runProcess(_ path: String, arguments: [String], timeoutSec: TimeInterval, sleepGeneration: UInt64? = nil) -> ProcessResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in
            done.signal()
        }

        do {
            if let sleepGeneration {
                guard try whileSleepIsCurrent(sleepGeneration, { try proc.run() }) else {
                    return ProcessResult(exitCode: -1, stdout: "")
                }
            } else {
                try proc.run()
            }
        } catch {
            return ProcessResult(exitCode: -1, stdout: "")
        }

        let outputData = OSAllocatedUnfairLock(initialState: Data())
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            outputData.withLock { $0 = data }
            readGroup.leave()
        }

        if done.wait(timeout: .now() + timeoutSec) == .timedOut {
            proc.terminate()
            return ProcessResult(exitCode: -1, stdout: "")
        }

        _ = readGroup.wait(timeout: .now() + 0.5)
        let output = outputData.withLock { String(data: $0, encoding: .utf8) ?? "" }
        return ProcessResult(exitCode: proc.terminationStatus, stdout: output)
    }

    private func parseNumericInt(_ anyValue: Any?) -> Int? {
        if let intVal = anyValue as? Int {
            return intVal
        }
        if let doubleVal = anyValue as? Double {
            return Int(round(doubleVal))
        }
        if let strVal = anyValue as? String {
            if let intVal = Int(strVal) { return intVal }
            if let doubleVal = Double(strVal) { return Int(round(doubleVal)) }
        }
        return nil
    }

    private func notifyStateChanged() {
        let callback = onStateDidChange
        DispatchQueue.main.async {
            callback?()
        }
    }
}
