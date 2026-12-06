import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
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

struct ActionOutcome {
    let ok: Bool
    let error: String?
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

    func douyinRunningApp() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: DouyinController.douyinBundleID).first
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

    func statusDictionary(boundPort: Int? = nil, forceAudioRefresh: Bool = false) -> [String: Any] {
        let app = douyinRunningApp()
        let audio = currentAudioState(forceRefresh: forceAudioRefresh)
        let quitOnSleep = configStore.quitDouyinOnSleep
        let effectivePort = boundPort ?? configStore.port
        let sleep = sleepTimerSnapshot()
        let customMinutes = configStore.customSleepMinutes

        var dict: [String: Any] = [
            "ok": true,
            "accessibility": isAccessibilityTrusted(),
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
        return dict
    }

    func checkReportDictionary() -> [String: Any] {
        let audio = currentAudioState(forceRefresh: true)
        var dict: [String: Any] = [
            "accessibility": isAccessibilityTrusted(),
            "douyinInstalled": isDouyinInstalled(),
            "douyinRunning": douyinRunningApp() != nil,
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
        return dict
    }

    // MARK: - Action Execution

    func handleAction(payload: [String: Any]) -> ActionOutcome {
        guard let action = payload["action"] as? String, !action.isEmpty else {
            return ActionOutcome(ok: false, error: "缺少 action 参数")
        }

        if isDryRunSmokeTest {
            return ActionOutcome(ok: true, error: nil)
        }

        return actionQueue.sync {
            if action != "speed_down" && action != "speed_up" {
                releaseSpeedHoldIfNeededLocked()
            }

            switch action {
            case "launch_douyin":
                return performLaunchDouyinLocked()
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

        if let raw = payload["quitDouyin"] {
            guard let quit = raw as? Bool else {
                return ActionOutcome(ok: false, error: "无效的 quitDouyin 参数")
            }
            configStore.setQuitDouyinOnSleep(quit)
        } else if let raw = payload["sleepAction"] {
            guard let action = raw as? String, action == "quit" || action == "mute" else {
                return ActionOutcome(ok: false, error: "不支持的休眠操作")
            }
            configStore.setQuitDouyinOnSleep(action == "quit")
        }

        switch request {
        case .cancel: cancelSleepTimer()
        case .minutes(let minutes): startSleepTimer(minutes: minutes)
        case .seconds(let seconds): startSleepTimer(seconds: seconds)
        case .now: scheduleSleepNow(after: .milliseconds(250))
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
        if expired && !isDryRunSmokeTest {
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
        scheduleSleepNow(after: .milliseconds(150))
    }

    private func scheduleSleepNow(after delay: DispatchTimeInterval) {
        let generation = cancelSleepTimer()
        if isDryRunSmokeTest { return }
        let quitDouyin = configStore.quitDouyinOnSleep
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.executeSleepSequence(quitDouyin: quitDouyin, generation: generation)
        }
    }

    @discardableResult
    private func whileSleepIsCurrent(_ generation: UInt64, _ action: () throws -> Void) rethrows -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard sleepGeneration == generation else { return false }
        try action()
        return true
    }

    private func executeSleepSequence(quitDouyin: Bool, generation: UInt64) {
        guard actionQueue.sync(execute: {
            whileSleepIsCurrent(generation) { releaseSpeedHoldIfNeededLocked() }
        }) else { return }

        if quitDouyin {
            let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: DouyinController.douyinBundleID)
            for app in runningApps {
                whileSleepIsCurrent(generation) { app.terminate() }
            }
        } else {
            let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: DouyinController.douyinBundleID)
            if let app = runningApps.first {
                let hasPlaybackAssertion = douyinHoldsPlaybackAssertion(pid: app.processIdentifier)
                if hasPlaybackAssertion && isAccessibilityTrusted() {
                    actionQueue.sync {
                        if stateLock.withLock({ sleepGeneration == generation }), ensureDouyinFocusedLocked() == nil {
                            whileSleepIsCurrent(generation) { _ = postKeyboardTap(keyCode: 49, flags: []) }
                        }
                    }
                }
            }
            _ = runProcess("/usr/bin/osascript", arguments: ["-e", "set volume output muted true"], timeoutSec: 2.0, sleepGeneration: generation)
            refreshAudioAsync()
        }

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(300)) {
            _ = self.runProcess("/usr/bin/pmset", arguments: ["displaysleepnow"], timeoutSec: 3.0, sleepGeneration: generation)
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
            return "抖音未运行，请先点「打开抖音」"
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

    private func performLaunchDouyinLocked() -> ActionOutcome {
        guard isDouyinInstalled() else {
            return ActionOutcome(ok: false, error: "未在 /Applications 找到抖音.app")
        }

        if let existing = douyinRunningApp() {
            if existing.isHidden { existing.unhide() }
            let axApp = AXUIElementCreateApplication(existing.processIdentifier)
            AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            raiseMainWindow(axApp: axApp)
            existing.activate(options: [.activateAllWindows])
            if isAccessibilityTrusted() {
                moveDouyinWindowToExternalDisplayIfPresent(pid: existing.processIdentifier)
            }
            notifyStateChanged()
            return ActionOutcome(ok: true, error: nil)
        }

        let appURL = URL(fileURLWithPath: DouyinController.douyinAppPath)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false

        let semaphore = DispatchSemaphore(value: 0)
        var launchedApp: NSRunningApplication?
        var openError: Error?
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, err in
            launchedApp = app
            openError = err
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 5.0)

        if let err = openError {
            return ActionOutcome(ok: false, error: "启动抖音失败: \(err.localizedDescription)")
        }

        let deadline = Date().addingTimeInterval(3.5)
        var targetPID = launchedApp?.processIdentifier ?? 0
        while Date() < deadline {
            if targetPID == 0, let running = douyinRunningApp() {
                targetPID = running.processIdentifier
            }
            if targetPID != 0, douyinWindowBounds(pid: targetPID) != nil {
                break
            }
            Thread.sleep(forTimeInterval: 0.12)
        }

        if targetPID != 0 && isAccessibilityTrusted() {
            moveDouyinWindowToExternalDisplayIfPresent(pid: targetPID)
        }
        notifyStateChanged()
        return ActionOutcome(ok: true, error: nil)
    }

    private func moveDouyinWindowToExternalDisplayIfPresent(pid: pid_t) {
        let displays = listDisplays()
        guard let external = displays.first(where: { !$0.builtin }) else {
            return
        }
        let targetRect = externalQuartzWorkArea(display: external)
        let axApp = AXUIElementCreateApplication(pid)
        guard let window = focusedOrFirstWindow(axApp: axApp) else {
            return
        }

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
