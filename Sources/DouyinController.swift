import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Darwin
import Foundation
import Network
import SystemConfiguration
import os

// MARK: - Shared Helpers & Domain Models

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

enum ProcessRunner {
    static func makeNullProcess(_ path: String, _ args: [String]) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        return p
    }
    static func run(_ path: String, _ args: [String], timeout: TimeInterval,
                    captureOutput: Bool = false, beforeRun: (() throws -> Bool)? = nil) -> (exitCode: Int32, stdout: String) {
        let p = makeNullProcess(path, args), pipe = captureOutput ? Pipe() : nil, done = DispatchSemaphore(value: 0)
        if let pipe { p.standardOutput = pipe }
        p.terminationHandler = { _ in done.signal() }
        do { if let beforeRun, try !beforeRun() { return (-1, "") }; try p.run() } catch { return (-1, "") }
        let buf = OSAllocatedUnfairLock(initialState: Data()), readDone = pipe != nil ? DispatchSemaphore(value: 0) : nil
        if let pipe, let readDone {
            DispatchQueue.global(qos: .utility).async {
                let d = pipe.fileHandleForReading.readDataToEndOfFile(); buf.withLock { $0 = d }; readDone.signal()
            }
        }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return (-1, "") }
        _ = readDone?.wait(timeout: .now() + 0.5)
        return (p.terminationStatus, buf.withLock { String(data: $0, encoding: .utf8) ?? "" })
    }
}

private func null(_ v: Any?) -> Any { v ?? NSNull() }
private func poll(until d: DispatchTime, step: TimeInterval, _ ready: () -> Bool) -> Bool {
    while !ready() { let rem = d.secondsRemaining; guard rem > 0 else { return false }; Thread.sleep(forTimeInterval: min(step, rem)) }
    return true
}
private func stableID(prefix: String, parts: [String]) -> String {
    prefix + String(format: "_%016llx", parts.joined(separator: "\u{1f}").utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 })
}
private func isHTTPURL(_ raw: String?) -> Bool {
    guard let raw, let u = URL(string: raw), let s = u.scheme?.lowercased(), (s == "http" || s == "https"), u.host?.isEmpty == false else { return false }
    return true
}

enum DouyinFeedState: String { case notRunning = "not_running", recommend, discover, other, unknown }
struct DouyinFeedReading: Equatable { var state: DouyinFeedState; var seriesTitle: String? }
struct DryRunFeed { var pid: pid_t?; var probe: (pid_t?, Bool) -> DouyinFeedReading; var timing = FeedSettler.Timing() }
enum RecommendMediaCardKind: Equatable { case video, livePreview, unknown }
enum DouyinWindowError: String, Error { case exited = "抖音启动后意外退出，请重试", notReady = "抖音窗口尚未就绪，请重试" }
enum CommentAction: String { case open = "comments_open", close = "comments_close", more = "comments_more", expand = "comments_expand" }
enum SeriesAction: String { case open = "series_open", close = "series_close", next = "series_next", select = "series_select", more = "series_more" }

struct FeedSettler {
    struct Timing { var firstDelay: TimeInterval = 0.4; var recheckInterval: TimeInterval = 0.25; var maxReadings = 6 }
    enum Verdict: Equatable { case recheck(after: TimeInterval), settled(DouyinFeedReading), gaveUp(DouyinFeedReading) }
    let timing: Timing; private var previous: DouyinFeedReading?; private var readings = 0
    init(timing: Timing) { self.timing = timing }
    mutating func accept(_ reading: DouyinFeedReading) -> Verdict {
        readings += 1; defer { previous = reading }
        return previous == reading ? .settled(reading) : (readings >= timing.maxReadings ? .gaveUp(reading) : .recheck(after: timing.recheckInterval))
    }
}

struct DouyinFeedSnapshot {
    var state = DouyinFeedState.unknown; var opening = false; var error: String? = nil; var seriesTitle: String? = nil; var revision: UInt64? = nil
    var fields: [String: Any] { ["douyinFeedState": state.rawValue, "douyinOpening": opening, "douyinFeedError": null(error)] }
}

struct ActionOutcome {
    let ok: Bool; let error: String?
    var pendingFeed: DouyinFeedSnapshot? = nil; var commentsSnapshot: DouyinCommentsSnapshot? = nil; var seriesSnapshot: DouyinSeriesSnapshot? = nil
    var pending: Bool { pendingFeed != nil }
    static let success = ActionOutcome(ok: true, error: nil)
    static func fail(_ error: String) -> ActionOutcome { ActionOutcome(ok: false, error: error) }
}

enum DouyinCommentSegment: Equatable {
    case text(String), emoji(alt: String, url: String)
    var plainText: String { switch self { case .text(let v): v; case .emoji(let alt, _): alt } }
    func toDictionary() -> [String: Any] { switch self { case .text(let v): ["type": "text", "text": v]; case .emoji(let a, let u): ["type": "emoji", "alt": a, "url": u] } }
}

struct DouyinCommentImage: Equatable {
    let url: String; let alt: String; let width: Int?; let height: Int?
    func toDictionary() -> [String: Any] { ["url": url, "alt": alt, "width": null(width), "height": null(height)] }
}

struct CommentExpandButton {
    let element: AXUIElement?; let label: String; let frame: CGRect?; let textFrames: [CGRect]
    func clickPoint(in viewport: CGRect) -> CGPoint? {
        guard let vis = visibleIntersection(frame, in: viewport, minSide: 12) else { return nil }
        let words = textFrames.filter { !$0.isEmpty }.reduce(CGRect.null) { $0.union($1) }
        let target = words.isNull ? vis : words.intersection(vis)
        return target.isEmpty ? nil : CGPoint(x: target.midX, y: target.midY)
    }
}

struct DouyinCommentItem {
    let id: String; let author: String; let avatarUrl: String?; let segments: [DouyinCommentSegment]
    let images: [DouyinCommentImage]; let text: String; let meta: String; let likes: String
    let tags: [String]; let expandButton: CommentExpandButton?; let replies: [DouyinCommentItem]
    var expandLabel: String? { expandButton?.label }
    func toDictionary() -> [String: Any] {
        ["id": id, "author": author, "avatarUrl": null(avatarUrl), "segments": segments.map { $0.toDictionary() },
         "images": images.map { $0.toDictionary() }, "text": text, "meta": meta, "likes": likes, "tags": tags,
         "expandLabel": null(expandLabel), "replies": replies.map { $0.toDictionary() }]
    }
}

struct DouyinCommentsSnapshot {
    var open = false; var totalText: String? = nil; var comments: [DouyinCommentItem] = []; var error: String? = nil
    func expanded(_ target: DouyinCommentItem) -> Bool {
        let m = comments.filter { $0.id == target.id }; guard m.count == 1 else { return false }
        if let lbl = m[0].expandLabel, lbl != target.expandLabel { return true }
        if m[0].replies.count > target.replies.count { return true }
        let prev = Set(target.replies.map(\.id)); return m[0].replies.contains { !prev.contains($0.id) }
    }
    func toDictionary() -> [String: Any] { ["open": open, "totalText": null(totalText), "comments": comments.map { $0.toDictionary() }, "error": null(error)] }
}

struct DouyinSeriesEpisode {
    let index: Int; let title: String; let duration: String; let coverUrl: String?; let playing: Bool
    var id: String { stableID(prefix: "s", parts: [title, String(index)]) }
    func toDictionary() -> [String: Any] { ["id": id, "index": index, "title": title, "duration": duration, "coverUrl": null(coverUrl), "playing": playing] }
}

struct DouyinSeriesSnapshot {
    var open = false; var title: String? = nil; var totalText: String? = nil; var episodes: [DouyinSeriesEpisode] = []; var error: String? = nil
    var currentIndex: Int? { let m = episodes.filter(\.playing); return m.count == 1 ? m[0].index : nil }
    var totalCount: Int? { totalText?.firstMatch(of: #/\d+/#).flatMap { Int($0.output) } }
    var maxKnownIndex: Int { max(episodes.map(\.index).max() ?? 0, episodes.count, totalCount ?? 0) }
    var hasNext: Bool { currentIndex.map { $0 < maxKnownIndex } ?? false }
    func toDictionary() -> [String: Any] {
        ["open": open, "title": null(title), "totalText": null(totalText), "currentIndex": null(currentIndex),
         "hasNext": hasNext, "episodes": episodes.map { $0.toDictionary() }, "error": null(error)]
    }
}

struct RemoteActivity {
    let clientSeenAt: Date?; let actionLabel: String?; let actionAt: Date?; var holdingRequest = false
    static let connectionWindow: TimeInterval = 12
    func clientConnected(at now: Date = Date()) -> Bool { holdingRequest || (clientSeenAt.map { now.timeIntervalSince($0) < Self.connectionWindow } ?? false) }
}

// MARK: - Unified Batch AX Helpers & Network Cache

private extension DispatchTime {
    var secondsRemaining: TimeInterval { (Double(uptimeNanoseconds) - Double(DispatchTime.now().uptimeNanoseconds)) / 1e9 }
    func prepareAX(_ el: AXUIElement, cap: TimeInterval = 0.15) -> Bool {
        let rem = secondsRemaining; return rem > 0 && AXUIElementSetMessagingTimeout(el, Float(min(rem, cap))) == .success && DispatchTime.now() < self
    }
}
private func decodeAXRect(pos: Any?, size: Any?) -> CGRect? {
    var o = CGPoint.zero, d = CGSize.zero
    guard let p = pos, CFGetTypeID(p as CFTypeRef) == AXValueGetTypeID(), let s = size, CFGetTypeID(s as CFTypeRef) == AXValueGetTypeID(),
          AXValueGetValue(p as! AXValue, .cgPoint, &o), AXValueGetValue(s as! AXValue, .cgSize, &d) else { return nil }
    return CGRect(origin: o, size: d)
}
private func decodeAXURL(_ raw: Any?) -> String? { (raw as? URL)?.absoluteString ?? raw as? String }
private func decodeAXElement(_ raw: Any?) -> AXUIElement? { raw.flatMap { CFGetTypeID($0 as CFTypeRef) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil } }
private func visibleIntersection(_ rect: CGRect?, in bounds: CGRect, minSide: CGFloat) -> CGRect? {
    guard let r = rect?.intersection(bounds), !r.isNull, r.width >= minSide, r.height >= minSide else { return nil }
    return r
}

/// Caches LAN IPv4 and local mDNS hostname with `NWPathMonitor` invalidation and active IP-change callbacks.
private final class NetworkInfoCache {
    private static let ttlNs: UInt64 = 3_000_000_000
    private struct State {
        var ip = ""
        var host = ""
        var updatedAt: UInt64 = 0
        var onLANIPChanged: ((_ oldIP: String, _ newIP: String) -> Void)?
    }
    private let lock = OSAllocatedUnfairLock(initialState: State()), monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.melomei.couchswipe.net", qos: .utility)
    var onLANIPChanged: ((_ oldIP: String, _ newIP: String) -> Void)? {
        get { lock.withLock { $0.onLANIPChanged } }
        set { lock.withLock { $0.onLANIPChanged = newValue } }
    }

    init() {
        monitor.pathUpdateHandler = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { $0.updatedAt = 0 }
            _ = self.refresh(force: true)
        }
        monitor.start(queue: queue)
    }
    deinit { monitor.cancel() }

    func snapshot() -> (ip: String, host: String) { refresh(force: false) }

    @discardableResult
    private func refresh(force: Bool) -> (ip: String, host: String) {
        let now = DispatchTime.now().uptimeNanoseconds, cached = lock.withLock { $0 }
        if !force && cached.updatedAt > 0 && now &- cached.updatedAt < Self.ttlNs { return (cached.ip, cached.host) }
        let host = (SCDynamicStoreCopyLocalHostName(nil) as String?)?.nilIfEmpty.map { "\($0).local" } ?? ProcessInfo.processInfo.hostName.nilIfEmpty ?? "localhost"
        let fresh = (Self.readLANIPv4(), host)
        let (previousIP, callback) = lock.withLock { s -> (String, ((String, String) -> Void)?) in
            let prev = s.ip
            s.ip = fresh.0
            s.host = fresh.1
            s.updatedAt = DispatchTime.now().uptimeNanoseconds
            return (prev, s.onLANIPChanged)
        }
        if !previousIP.isEmpty && previousIP != fresh.0 { callback?(previousIP, fresh.0) }
        return fresh
    }

    private static func readLANIPv4() -> String {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?; guard getifaddrs(&ifaddr) == 0, var cursor = ifaddr else { return "127.0.0.1" }
        defer { freeifaddrs(ifaddr) }
        var best: (rank: Int, ip: String)?
        while true {
            let iface = cursor.pointee
            if let addr = iface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET), (Int32(iface.ifa_flags) & (IFF_UP | IFF_LOOPBACK)) == IFF_UP {
                let name = String(cString: iface.ifa_name); var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if !["utun", "awdl", "llw", "ap"].contains(where: name.hasPrefix),
                   getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: buf), p = ip.split(separator: ".").compactMap { Int($0) }
                    if !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") && p.count == 4 {
                        let priv = p[0] == 10 || (p[0] == 192 && p[1] == 168) || (p[0] == 172 && (16...31).contains(p[1]))
                        let rank: Int? = name == "en0" ? (priv ? 0 : 2) : (name.hasPrefix("en") || name.hasPrefix("bridge")) ? (priv ? 1 : 3) : (priv ? 3 : nil)
                        if let rank, best == nil || rank < best!.rank { best = (rank, ip) }
                    }
                }
            }
            guard let next = iface.ifa_next else { break }; cursor = next
        }
        return best?.ip ?? "127.0.0.1"
    }
}

// MARK: - DouyinController

final class DouyinController {
    static let douyinBundleID = "com.bytedance.douyin.desktop", douyinAppPath = "/Applications/抖音.app"
    static let verifiedDouyinVersions: Set<String> = ["8.8.1"], feedFreshness: TimeInterval = 1.5, hostWatchInterval: TimeInterval = 2
    static let currentAppVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?.trimmed ?? ""
    var appVersion: String { Self.currentAppVersion }

    private static let douyinVersionCache = OSAllocatedUnfairLock(initialState: (version: String?.none, updatedAt: UInt64(0)))
    static func douyinVersion() -> String? {
        let now = DispatchTime.now().uptimeNanoseconds, c = douyinVersionCache.withLock { $0 }
        if c.updatedAt > 0 && now &- c.updatedAt < 5_000_000_000 { return c.version }
        let v = (Bundle(path: douyinAppPath)?.infoDictionary?["CFBundleShortVersionString"] as? String)?.trimmed.nilIfEmpty
        douyinVersionCache.withLock { $0 = (v, now) }; return v
    }
    static func isVerifiedDouyinVersion(_ version: String?) -> Bool { version.map(verifiedDouyinVersions.contains) ?? false }

    private static let keyActionCodes: [String: CGKeyCode] = [
        "next": 125, "prev": 126, "play_pause": 49, "like": 6, "comment": 7, "favorite": 8,
        "clear_screen": 38, "web_fullscreen": 16, "seek_forward": 124, "seek_backward": 123
    ]
    static let textInputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    private static let inputSensitiveKeyCodes: Set<CGKeyCode> = [4, 6, 7, 8, 16, 38, 49]
    private static let notFrontmostError = "抖音未切到前台，请重试", sleepCancelled = ActionOutcome.fail("收工操作已取消")
    private static let hdmiSleepDuckSteps = 10, sleepWakeDriftThresholdSec: TimeInterval = 15.0
    typealias KeyEventSink = (_ keyCode: CGKeyCode, _ keyDown: Bool, _ flags: CGEventFlags) -> Bool
    private typealias WatchGeneration = (launch: UInt64, manual: UInt64)
    private struct HostSnapshot: Equatable { var accessibility: Bool; var pid: pid_t?; var frontmost: Bool }
    enum PlaybackProbeState: Equatable { case playing, paused, unknown }
    private enum SleepAudioHold: Equatable { case systemMuted(confirmedPaused: Bool), inAppDucked(steps: Int) }

    struct FocusInspector {
        var isTextInputFocused: () -> Bool
        var escapeFocus: () -> Void
    }

    struct DisplayDescriptor: Equatable {
        let id: CGDirectDisplayID; let builtin: Bool; let main: Bool
        var active = true, asleep = false, mirrored = false; let bounds: CGRect
        var isUsableExternal: Bool {
            !builtin && active && !asleep && !mirrored &&
                bounds.origin.x.isFinite && bounds.origin.y.isFinite && bounds.width >= 640 && bounds.height >= 480
        }
    }

    private struct SharedState {
        var sleepDeadline: Date? = nil, sleepStartedWall: Date? = nil
        var sleepStartedMonoNs: UInt64 = 0, sleepDeadlineMonoNs: UInt64 = 0
        var sleepTotalSec = 0, sleepTimer: DispatchSourceTimer? = nil, sleepGeneration: UInt64 = 0
        var systemResting = false, lastRestMonoNs: UInt64 = 0, lastWakeMonoNs: UInt64 = 0
        var sleepAudioHold: SleepAudioHold? = nil, speedHolding = false
        var lastClientSeenAt: Date? = nil, lastActionLabel: String? = nil, lastActionAt: Date? = nil
        var feed = DouyinFeedSnapshot(), feedPID: pid_t? = nil, feedUpdatedAt = Date.distantPast, feedRefreshPending = false
        var feedStableCount = 0, feedIncludesSeries = false, enhancedPID: pid_t? = nil
        var launchGeneration: UInt64 = 0, lastQuitLaunchGeneration: UInt64 = 0, manualNavigationGeneration: UInt64 = 0, feedSettleCount: UInt64 = 0
        var feedSettling: (launch: UInt64, manual: UInt64, token: UInt64, scheduled: Bool)? = nil
        var statusRevision = UInt64(Date().timeIntervalSince1970 * 1000), heldClientRequests = 0
        var hostWatchTimer: DispatchSourceTimer? = nil, observedHost: HostSnapshot? = nil
        var isFeedSettling: Bool { feedSettling.map { $0.launch == launchGeneration && $0.manual == manualNavigationGeneration } ?? false }
        var hasActiveSleepTimer: Bool { sleepTimer != nil || sleepDeadlineMonoNs > 0 || sleepDeadline != nil }
        mutating func clearSleep() {
            sleepTimer?.cancel(); sleepTimer = nil
            sleepDeadline = nil; sleepStartedWall = nil
            sleepStartedMonoNs = 0; sleepDeadlineMonoNs = 0; sleepTotalSec = 0
        }
    }

    private let configStore: ConfigStore, dryRunSeries: SeriesControls?, dryRunFeed: DryRunFeed?
    private let keyEventSink: KeyEventSink?, focusInspector: FocusInspector?
    let isDryRunSmokeTest: Bool
    private var usesMockKeys: Bool { isDryRunSmokeTest && keyEventSink != nil }
    private var feedProbingEnabled: Bool { !isDryRunSmokeTest || dryRunFeed != nil }

    private let actionQueue = DispatchQueue(label: "com.melomei.couchswipe.action")
    private let feedQueue = DispatchQueue(label: "com.melomei.couchswipe.feed", qos: .userInitiated)
    private let commentQueue = DispatchQueue(label: "com.melomei.couchswipe.comments", qos: .userInitiated)
    private let stateLock = OSAllocatedUnfairLock(uncheckedState: SharedState()), systemAudio: SystemAudio, networkCache = NetworkInfoCache()
    private var pendingKeyUp: (keyCode: CGKeyCode, flags: CGEventFlags, timer: DispatchSourceTimer)?
    private var speedHolding = false, actionTrace: RequestTrace?, speedWatchdogTimer: DispatchSourceTimer?, configSubscription: AnyCancellable?
    var onStateDidChange: (() -> Void)?, onStatusRevisionAdvance: (() -> Void)?, onNetworkAddressDidChange: (() -> Void)?

    init(configStore: ConfigStore, isDryRunSmokeTest: Bool = false, dryRunSeries: SeriesControls? = nil,
         dryRunFeed: DryRunFeed? = nil, systemAudio: SystemAudio = SystemAudio(),
         focusInspector: FocusInspector? = nil, keyEventSink: KeyEventSink? = nil) {
        self.configStore = configStore; self.isDryRunSmokeTest = isDryRunSmokeTest
        self.dryRunSeries = dryRunSeries; self.dryRunFeed = dryRunFeed; self.systemAudio = systemAudio
        self.focusInspector = focusInspector; self.keyEventSink = keyEventSink
        networkCache.onLANIPChanged = { [weak self] _, newIP in self?.handleLANAddressChange(to: newIP) }
        if !isDryRunSmokeTest { _ = networkCache.snapshot(); observeHostNotifications() }
        configSubscription = configStore.$config.dropFirst().sink { [weak self] _ in self?.notifyStateChanged() }
    }

    var currentStatusRevision: UInt64 { stateLock.withLockUnchecked(\.statusRevision) }
    var isSpeedHolding: Bool { stateLock.withLockUnchecked(\.speedHolding) }
    func isAccessibilityTrusted() -> Bool { AXIsProcessTrusted() }
    func isDouyinInstalled() -> Bool { FileManager.default.fileExists(atPath: Self.douyinAppPath) }
    func currentLocalHost() -> String { networkCache.snapshot().host }
    func currentLANIPv4() -> String { networkCache.snapshot().ip }
    func currentAudioState() -> AudioState { systemAudio.state() }
    func startAudioMonitoring() { systemAudio.startMonitoring { [weak self] in self?.notifyStateChanged() } }
    func setVolumeFromUI(percent: Int) {
        clearSleepAudioHold()
        if !isDryRunSmokeTest || usesMockKeys { _ = systemAudio.apply(.set(percent)) }
    }
    func toggleMuteFromUI() {
        clearSleepAudioHold()
        if !isDryRunSmokeTest || usesMockKeys { _ = systemAudio.toggleMute() }
    }
    func douyinRunningApp() -> NSRunningApplication? { runningDouyinApps().first }
    func openAccessibilitySettings() {
        if !isDryRunSmokeTest {
            let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        }
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            DispatchQueue.main.async { NSWorkspace.shared.open(u) }
        }
    }
    func handleLANAddressChange(to _: String) {
        resetClientSession()
    }
    func resetClientSession() {
        releaseSpeedHoldAsync()
        stateLock.withLockUnchecked { $0.lastClientSeenAt = nil }
        onNetworkAddressDidChange?()
        notifyStateChanged()
    }
    private func runningDouyinApps() -> [NSRunningApplication] {
        isDryRunSmokeTest ? [] : NSRunningApplication.runningApplications(withBundleIdentifier: Self.douyinBundleID).filter { !$0.isTerminated }
    }
    private func activeDisplays() -> [DisplayDescriptor] {
        var count: UInt32 = 0; guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        let mainID = CGMainDisplayID()
        return ids.prefix(Int(count)).map { id in
            let mirrored = CGDisplayIsInMirrorSet(id) != 0 && CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay
            return DisplayDescriptor(id: id, builtin: CGDisplayIsBuiltin(id) != 0, main: id == mainID,
                                     active: CGDisplayIsActive(id) != 0 && CGDisplayIsOnline(id) != 0,
                                     asleep: CGDisplayIsAsleep(id) != 0, mirrored: mirrored, bounds: CGDisplayBounds(id))
        }
    }

    func recordClientHeartbeat() {
        let now = Date()
        if stateLock.withLockUnchecked({ s -> Bool in
            let was = RemoteActivity(clientSeenAt: s.lastClientSeenAt, actionLabel: nil, actionAt: nil).clientConnected(at: now)
            s.lastClientSeenAt = now; return !was
        }) { notifyDisplayChanged() }
    }
    func recordRemoteAction(_ label: String) {
        let now = Date()
        stateLock.withLockUnchecked { $0.lastClientSeenAt = now; $0.lastActionLabel = label; $0.lastActionAt = now; $0.feedStableCount = 0 }
        notifyDisplayChanged()
    }
    func remoteActivity() -> RemoteActivity {
        stateLock.withLockUnchecked { RemoteActivity(clientSeenAt: $0.lastClientSeenAt, actionLabel: $0.lastActionLabel, actionAt: $0.lastActionAt, holdingRequest: $0.heldClientRequests > 0) }
    }

    func beginHeldClientRequest() {
        guard stateLock.withLockUnchecked({ $0.heldClientRequests += 1; return $0.heldClientRequests == 1 }) else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + Self.hostWatchInterval, repeating: Self.hostWatchInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let app = self.douyinRunningApp(), trusted = self.isAccessibilityTrusted()
            self.observeHost(app: app, trusted: trusted); self.refreshFeedStateAsync(for: app?.processIdentifier, trusted: trusted)
        }
        stateLock.withLockUnchecked { s -> DispatchSourceTimer? in defer { s.hostWatchTimer = timer }; return s.hostWatchTimer }?.cancel()
        timer.resume()
    }
    func endHeldClientRequest(refreshSeenAt: Bool = true) {
        stateLock.withLockUnchecked { s -> DispatchSourceTimer? in
            s.heldClientRequests = max(0, s.heldClientRequests - 1)
            if refreshSeenAt { s.lastClientSeenAt = Date() }
            guard s.heldClientRequests == 0 else { return nil }
            defer { s.hostWatchTimer = nil }; return s.hostWatchTimer
        }?.cancel()
    }
    func handleAllClientsDisconnected() { releaseSpeedHoldAsync() }
    func shutdown() {
        cancelSleepTimer(notify: false)
        actionQueue.sync { flushPendingKeyUpLocked(); releaseSpeedHoldIfNeededLocked() }
    }

    private func observeHostNotifications() {
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification,
                     NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            ws.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                guard let self else { return }
                let bid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                let watchesOtherActivation = name == NSWorkspace.didActivateApplicationNotification &&
                    self.stateLock.withLockUnchecked { $0.observedHost?.frontmost == true || $0.speedHolding }
                guard bid == Self.douyinBundleID || watchesOtherActivation else { return }
                self.observeHost(app: self.douyinRunningApp(), trusted: self.isAccessibilityTrusted())
            }
        }
        for restName in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            ws.addObserver(forName: restName, object: nil, queue: nil) { [weak self] _ in self?.handleSystemRestEvent() }
        }
        for wakeName in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            ws.addObserver(forName: wakeName, object: nil, queue: nil) { [weak self] _ in self?.handleSystemWakeEvent(unlocked: false) }
        }
        let dist = DistributedNotificationCenter.default()
        dist.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: nil) { [weak self] _ in
            self?.handleSystemRestEvent()
        }
        dist.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: nil) { [weak self] _ in
            self?.handleSystemWakeEvent(unlocked: true)
        }
        dist.addObserver(forName: Notification.Name("com.apple.accessibility.api"), object: nil, queue: nil) { [weak self] _ in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                if let self { self.observeHost(app: self.douyinRunningApp(), trusted: self.isAccessibilityTrusted()) }
            }
        }
    }

    func observeHost(app: NSRunningApplication?, trusted: Bool) {
        let front = app?.isActive == true && app?.isHidden == false && app?.isTerminated == false
        if !(trusted && front) { releaseSpeedHoldAsync() }
        let host = HostSnapshot(accessibility: trusted, pid: app?.processIdentifier, frontmost: app?.isActive ?? false)
        if stateLock.withLockUnchecked({ s -> Bool in
            defer { s.observedHost = host }
            let changed = s.observedHost != host
            if changed { s.feedStableCount = 0 }
            return changed
        }) { notifyStateChanged() }
    }

    /// Unified rest guard invoked when macOS enters system sleep, turns off displays, or locks the screen:
    /// cancels any active countdown sleep timer and releases held 2.0× speed without disturbing an in-flight `executeSleepSequence`.
    @discardableResult
    func handleSystemRestEvent(uptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        releaseSpeedHoldAsync()
        let cancelled = stateLock.withLockUnchecked { s -> Bool in
            s.systemResting = true
            s.lastRestMonoNs = max(s.lastRestMonoNs, uptimeNs)
            guard s.hasActiveSleepTimer else { return false }
            s.sleepGeneration += 1
            s.clearSleep()
            return true
        }
        if cancelled { notifyStateChanged() }
        return cancelled
    }

    func handleSystemWakeEvent(unlocked: Bool, uptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        let cancelled = stateLock.withLockUnchecked { s -> Bool in
            s.systemResting = false
            s.lastWakeMonoNs = max(s.lastWakeMonoNs, uptimeNs)
            guard s.hasActiveSleepTimer else { return false }
            s.sleepGeneration += 1
            s.clearSleep()
            return true
        }
        if cancelled { notifyStateChanged() }
        if unlocked { restoreSleepAudioOnUnlockIfSafe() }
    }

    func sleepTimerSnapshot(uptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> (remainingSec: Int, totalSec: Int) {
        stateLock.withLockUnchecked { s in
            guard s.sleepDeadlineMonoNs > uptimeNs else { return (0, 0) }
            let rem = Int(ceil(Double(s.sleepDeadlineMonoNs - uptimeNs) / 1_000_000_000))
            return rem > 0 ? (rem, s.sleepTotalSec) : (0, 0)
        }
    }

    private func buildReport(port: Int, pendingFeed: DouyinFeedSnapshot?, forCheck: Bool) -> [String: Any] {
        let app = douyinRunningApp(), pid = app?.processIdentifier, trusted = isAccessibilityTrusted()
        let snap: DouyinFeedSnapshot
        if forCheck {
            snap = feedQueue.sync {
                var s = cachedFeedStateNonBlocking(for: pid, trusted: trusted)
                s.state = probeFeed(pid: pid, trusted: trusted, includeSeries: false).state; return s
            }
        } else {
            if !usesMockKeys { observeHost(app: app, trusted: trusted) }
            refreshFeedStateAsync(for: pid, trusted: trusted)
            snap = pendingFeed ?? cachedFeedStateNonBlocking(for: pid, trusted: trusted)
        }
        let audio = currentAudioState(), net = networkCache.snapshot(), ver = Self.douyinVersion()
        var d: [String: Any] = [
            "appVersion": appVersion, "accessibility": trusted, "douyinRunning": pid != nil,
            "audioDevice": audio.audioDevice, "muted": audio.muted, "volumeAdjustable": audio.volumeAdjustable, "volume": null(audio.volume),
            "host": net.host, "ip": net.ip, "port": port, "douyinVersion": null(ver), "douyinVersionVerified": Self.isVerifiedDouyinVersion(ver)
        ]
        d.merge(snap.fields) { _, n in n }
        if forCheck {
            let portInfo = Self.probeTCPPortStatus(port)
            let sig = RunningSignature.ofRunningApp()
            let (sigKind, designatedReq): (String, String?) = switch sig {
            case .signed(let req): ("signed", req)
            case .adhoc: ("adhoc", nil)
            case .unreadable: ("unreadable", nil)
            }
            let loopbackOnly = net.ip.isEmpty || net.ip == "127.0.0.1" || net.ip.hasPrefix("127.")
            let netWarning: String? = loopbackOnly ? "当前仅检测到 127.0.0.1 回环地址，未连入局域网，手机无法跨设备连接" : nil
            let assets = HttpServer.inspectWebAssets()
            var warnings: [String] = []
            if let netWarning { warnings.append(netWarning) }
            if !assets.complete { warnings.append("网页资源缺失: \(assets.missing.joined(separator: ", "))") }
            if !trusted { warnings.append("尚未授予辅助功能权限") }
            if portInfo.status == "unavailable" { warnings.append("端口 \(port) 绑定受阻或被非 HTTP 进程占用") }

            d["douyinInstalled"] = isDouyinInstalled()
            d["portListening"] = portInfo.listening
            d["portStatus"] = portInfo.status
            d["codeSignature"] = sigKind
            d["designatedRequirement"] = null(designatedReq)
            d["loopbackOnly"] = loopbackOnly
            d["networkWarning"] = null(netWarning)
            d["webAssetsComplete"] = assets.complete
            d["webAssets"] = [
                "complete": assets.complete,
                "root": null(assets.root),
                "files": assets.files,
                "missing": assets.missing
            ]
            d["warnings"] = warnings
            d["displays"] = activeDisplays().map {
                ["id": Int($0.id), "builtin": $0.builtin, "main": $0.main, "active": $0.active, "asleep": $0.asleep,
                 "mirrored": $0.mirrored, "x": Int($0.bounds.origin.x), "y": Int($0.bounds.origin.y),
                 "width": Int($0.bounds.width), "height": Int($0.bounds.height)]
            }
        } else {
            let sleep = sleepTimerSnapshot()
            d.merge(["ok": true, "rev": pendingFeed?.revision ?? currentStatusRevision, "douyinFrontmost": app?.isActive ?? false,
                     "hasSeries": snap.seriesTitle != nil, "seriesTitle": null(snap.seriesTitle),
                     "sleepTimerRemainingSec": sleep.remainingSec, "sleepTimerTotalSec": sleep.totalSec,
                     "customSleepMinutes": null(configStore.customSleepMinutes), "sleepAction": configStore.quitDouyinOnSleep ? "quit" : "mute"]) { _, n in n }
        }
        return d
    }
    func statusDictionary(boundPort: Int? = nil, pendingFeed: DouyinFeedSnapshot? = nil) -> [String: Any] { buildReport(port: boundPort ?? configStore.port, pendingFeed: pendingFeed, forCheck: false) }
    func checkReportDictionary(port: Int? = nil) -> [String: Any] { buildReport(port: port ?? configStore.port, pendingFeed: nil, forCheck: true) }

    static func probeTCPPortStatus(_ port: Int) -> (listening: Bool, status: String) {
        guard (1...65535).contains(port) else { return (false, "invalid_port") }
        let probeFD = socket(AF_INET, SOCK_STREAM, 0)
        if probeFD >= 0 {
            defer { Darwin.close(probeFD) }
            let flags = fcntl(probeFD, F_GETFL, 0)
            _ = fcntl(probeFD, F_SETFL, flags | O_NONBLOCK)
            var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                                   sin_port: in_port_t(UInt16(port).bigEndian), sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")),
                                   sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probeFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if rc == 0 { return (true, "listening") }
            if errno == EINPROGRESS {
                var pfd = pollfd(fd: probeFD, events: Int16(POLLOUT), revents: 0)
                if Darwin.poll(&pfd, 1, 120) > 0 && (pfd.revents & Int16(POLLOUT)) != 0 {
                    var soErr: Int32 = -1, len = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(probeFD, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0 {
                        return (true, "listening")
                    }
                }
            }
        }
        let bindFD = socket(AF_INET, SOCK_STREAM, 0)
        guard bindFD >= 0 else { return (false, "unavailable") }
        defer { Darwin.close(bindFD) }
        var one: Int32 = 1
        setsockopt(bindFD, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var anyAddr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                                  sin_port: in_port_t(UInt16(port).bigEndian), sin_addr: in_addr(s_addr: INADDR_ANY.bigEndian),
                                  sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let bindRC = withUnsafePointer(to: &anyAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(bindFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return (false, bindRC == 0 ? "available" : "unavailable")
    }

    // MARK: - Actions & Sleep

    func handleAction(payload: [String: Any], trace: RequestTrace? = nil) -> ActionOutcome {
        guard let action = payload["action"] as? String, !action.isEmpty else { return .fail("缺少 action 参数") }
        if action == "launch_douyin" || action == "start_watching" { restoreSleepAudioIfNeeded(onActionQueue: false); return startWatching() }
        if let cmd = CommentAction(rawValue: action) {
            if cmd != .close { restoreSleepAudioIfNeeded(onActionQueue: false) }
            let s = commentsSnapshot(cmd, payload: payload); return ActionOutcome(ok: s.error == nil, error: s.error, commentsSnapshot: s)
        }
        if let cmd = SeriesAction(rawValue: action) {
            if cmd != .close { restoreSleepAudioIfNeeded(onActionQueue: false) }
            let s = seriesSnapshot(cmd, payload: payload)
            if s.error == nil && (cmd == .next || cmd == .select) { beginFeedSettling(); scheduleFeedSettle() }
            return ActionOutcome(ok: s.error == nil, error: s.error, seriesSnapshot: s)
        }
        let isSwipe = action == "next" || action == "prev"
        if isSwipe {
            let cleared = stateLock.withLockUnchecked { s -> Bool in
                s.manualNavigationGeneration &+= 1; let had = s.feed.seriesTitle != nil
                s.feed.seriesTitle = nil; s.feedUpdatedAt = .distantPast; self.markFeedSettling(&s); return had
            }
            if cleared { notifyStateChanged() }
        }
        if let audioOutcome = handleAudioAction(action, payload: payload) { return audioOutcome }

        trace?.mark("queued")
        let outcome = actionQueue.sync { () -> ActionOutcome in
            trace?.mark("running"); actionTrace = trace; defer { actionTrace = nil }
            if action == "quit_douyin" { return quitDouyinLocked() }
            if action != "speed_up" { restoreSleepAudioIfNeeded(onActionQueue: true) }
            if isDryRunSmokeTest && keyEventSink == nil { return .success }
            if action == "speed_down" { return setSpeedHoldLocked(true) }
            if action == "speed_up" { return setSpeedHoldLocked(false) }
            releaseSpeedHoldIfNeededLocked()
            if let keyCode = Self.keyActionCodes[action] {
                if !usesMockKeys, let err = ensureDouyinFocusedLocked() { return .fail(err) }
                if Self.inputSensitiveKeyCodes.contains(keyCode) { escapeTextInputFocusIfNeededLocked() }
                return postKeyboardTap(keyCode: keyCode, flags: []) ? .success : .fail("发送按键事件失败")
            }
            if action == "fullscreen" { return handleFullscreenLocked() }
            if action == "scroll" { return handleScrollLocked(payload: payload) }
            return .fail("不支持的操作: \(action)")
        }
        if isSwipe { scheduleFeedSettle() }; return outcome
    }

    func handleSleep(payload: [String: Any]) -> ActionOutcome {
        guard let mode = payload["mode"] as? String, !mode.isEmpty else { return .fail("缺少 mode 参数") }
        let requestedQuit: Bool?
        if let raw = payload["quitDouyin"] { guard let q = raw as? Bool else { return .fail("无效的 quitDouyin 参数") }; requestedQuit = q }
        else if let raw = payload["sleepAction"] { guard let a = raw as? String, a == "quit" || a == "mute" else { return .fail("不支持的休眠操作") }; requestedQuit = a == "quit" }
        else { requestedQuit = nil }

        switch mode {
        case "cancel": cancelSleepTimer()
        case "now": return executeSleepSequence(quitDouyin: requestedQuit ?? configStore.quitDouyinOnSleep, generation: cancelSleepTimer())
        case "timer":
            func parse(_ raw: Any?, _ r: ClosedRange<Int>) -> Int? {
                if let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
                guard let v = (raw as? Double) ?? (raw as? String).flatMap(Double.init), v.isFinite, (Double(r.lowerBound)...Double(r.upperBound)).contains(v) else { return nil }
                return Int(v.rounded())
            }
            let limits = AppConfig.sleepMinutesRange, secRange = 1...(limits.upperBound * 60)
            let m = payload["minutes"].flatMap { parse($0, limits) }
            let s = payload["minutes"] == nil ? (parse(payload["seconds"], secRange) ?? parse(payload["durationSec"], secRange)) : nil
            guard m != nil || s != nil else { return .fail("定时时长需在 1 到 180 分钟之间") }
            if let q = requestedQuit { configStore.setQuitDouyinOnSleep(q) }
            if let m { startSleepTimer(minutes: m) } else if let s { startSleepTimer(seconds: s) }
        default: return .fail("不支持的休眠模式: \(mode)")
        }
        return .success
    }

    func startSleepTimer(minutes: Int) {
        let clamped = min(max(minutes, AppConfig.sleepMinutesRange.lowerBound), AppConfig.sleepMinutesRange.upperBound)
        if !AppConfig.presetSleepMinutes.contains(clamped) { configStore.setCustomSleepMinutes(clamped) }
        startSleepTimer(seconds: clamped * 60)
    }

    @discardableResult
    func startSleepTimer(seconds: Int, now: Date = Date(), uptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> UInt64 {
        let clampedSec = max(1, seconds)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        let gen = stateLock.withLockUnchecked { s -> UInt64 in
            s.sleepGeneration += 1; let g = s.sleepGeneration
            s.sleepTimer?.cancel()
            s.systemResting = false
            s.sleepStartedWall = now
            s.sleepDeadline = now.addingTimeInterval(TimeInterval(clampedSec))
            s.sleepStartedMonoNs = uptimeNs
            s.sleepDeadlineMonoNs = uptimeNs &+ UInt64(clampedSec) &* 1_000_000_000
            s.sleepTotalSec = clampedSec
            s.sleepTimer = timer
            timer.setEventHandler { [weak self] in
                self?.sleepTimerDidFire(generation: g, at: Date(), uptimeNs: DispatchTime.now().uptimeNanoseconds)
            }
            timer.resume(); return g
        }
        notifyStateChanged(); return gen
    }

    @discardableResult
    func sleepTimerDidFire(generation: UInt64, at now: Date = Date(), uptimeNs: UInt64? = nil) -> Bool {
        enum FireDecision { case ignore, staleCancelled, tick, fire }
        let decision: FireDecision = stateLock.withLockUnchecked { s in
            guard s.sleepGeneration == generation, let startedWall = s.sleepStartedWall, s.sleepDeadlineMonoNs > 0 else { return .ignore }
            let wallElapsed = now.timeIntervalSince(startedWall)
            let monoNow: UInt64
            if let uptimeNs {
                monoNow = uptimeNs
            } else {
                let deltaNs = wallElapsed > 0 ? UInt64(min(Double(UInt64.max / 2), wallElapsed * 1_000_000_000)) : 0
                monoNow = s.sleepStartedMonoNs &+ deltaNs
            }
            let monoElapsed = monoNow >= s.sleepStartedMonoNs ? Double(monoNow - s.sleepStartedMonoNs) / 1_000_000_000 : 0
            let restedSinceStart = s.systemResting || s.lastRestMonoNs > s.sleepStartedMonoNs || s.lastWakeMonoNs > s.sleepStartedMonoNs
            let driftLimitNs = UInt64(Self.sleepWakeDriftThresholdSec * 1_000_000_000)
            let suspendedOrOverdue = uptimeNs != nil &&
                (wallElapsed - monoElapsed > Self.sleepWakeDriftThresholdSec || monoNow > s.sleepDeadlineMonoNs &+ driftLimitNs)
            if restedSinceStart || suspendedOrOverdue {
                s.sleepGeneration += 1
                s.clearSleep()
                return .staleCancelled
            }
            if monoNow >= s.sleepDeadlineMonoNs {
                s.clearSleep()
                return .fire
            }
            return .tick
        }
        switch decision {
        case .ignore: return false
        case .staleCancelled: notifyStateChanged(); return false
        case .tick: notifyDisplayChanged(); return false
        case .fire:
            notifyStateChanged()
            executeSleepSequence(quitDouyin: configStore.quitDouyinOnSleep, generation: generation)
            return true
        }
    }

    @discardableResult
    func cancelSleepTimer(notify: Bool = true) -> UInt64 {
        let gen = stateLock.withLockUnchecked { s -> UInt64 in s.sleepGeneration += 1; s.clearSleep(); return s.sleepGeneration }
        if notify { notifyStateChanged() }; return gen
    }
    func triggerSleepNowFromUI() {
        let gen = cancelSleepTimer(), quit = configStore.quitDouyinOnSleep
        DispatchQueue.global(qos: .userInitiated).async { self.executeSleepSequence(quitDouyin: quit, generation: gen) }
    }
    @discardableResult
    private func whileSleepIsCurrent(_ gen: UInt64?, _ action: () throws -> Void) rethrows -> Bool {
        try stateLock.withLockUnchecked { s in guard gen == nil || s.sleepGeneration == gen else { return false }; try action(); return true }
    }
    private func isSleepCurrent(_ gen: UInt64?) -> Bool { whileSleepIsCurrent(gen, {}) }

    private func isLaunchCurrent(_ launchGen: UInt64) -> Bool {
        stateLock.withLockUnchecked { $0.launchGeneration == launchGen }
    }

    private func quitDouyinLocked(generation: UInt64? = nil) -> ActionOutcome {
        guard whileSleepIsCurrent(generation, {
            flushPendingKeyUpLocked()
            releaseSpeedHoldIfNeededLocked()
        }) else { return Self.sleepCancelled }
        // Preempt any in-flight cold launch or feed settle immediately instead of blocking up to 10s behind `feedQueue.sync`.
        stateLock.withLockUnchecked { s in
            s.launchGeneration &+= 1
            s.lastQuitLaunchGeneration = s.launchGeneration
            s.feed.opening = false
            s.feedSettling = nil
            s.enhancedPID = nil
        }
        var targets = Set<NSRunningApplication>()
        func exitPass(force: Bool, wait: TimeInterval) -> Bool {
            targets.formUnion(runningDouyinApps())
            guard whileSleepIsCurrent(generation, {
                for a in targets where !a.isTerminated { _ = force ? a.forceTerminate() : a.terminate() }
            }) else { return false }
            return poll(until: .now() + wait, step: 0.05) {
                !self.isSleepCurrent(generation) || (targets.allSatisfy(\.isTerminated) && self.douyinRunningApp() == nil)
            } && isSleepCurrent(generation) && targets.allSatisfy(\.isTerminated) && douyinRunningApp() == nil
        }
        guard exitPass(force: false, wait: 2.0) || exitPass(force: true, wait: 0.5) else {
            return isSleepCurrent(generation) ? .fail("未能确认抖音已退出，请重试") : Self.sleepCancelled
        }
        stateLock.withLockUnchecked { s in
            s.launchGeneration &+= 1
            s.lastQuitLaunchGeneration = s.launchGeneration
            s.enhancedPID = nil
            s.feed = DouyinFeedSnapshot(state: .notRunning)
            s.feedPID = nil
            s.feedStableCount = 0
            s.feedUpdatedAt = Date()
        }
        notifyStateChanged(); return .success
    }

    private static let lockScreenSymbol: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY).flatMap { dlsym($0, "SACLockScreenImmediate") }
    static func canResolveLockScreenSymbol() -> Bool { lockScreenSymbol != nil }

    @discardableResult
    private func executeSleepSequence(quitDouyin: Bool, generation: UInt64) -> ActionOutcome {
        actionQueue.sync {
            flushPendingKeyUpLocked()
            if quitDouyin {
                clearSleepAudioHold()
                let q = quitDouyinLocked(generation: generation); guard q.ok else { return q }
            } else if !isDryRunSmokeTest || usesMockKeys {
                guard silenceDouyinForSleepLocked(generation: generation) else { return Self.sleepCancelled }
            }
            if isDryRunSmokeTest { return .success }
            var locked = false
            guard whileSleepIsCurrent(generation, {
                locked = Self.lockScreenSymbol.map { unsafeBitCast($0, to: (@convention(c) () -> Int32).self)() == 0 }
                    ?? (isAccessibilityTrusted() && postKeyboardTap(keyCode: 12, flags: [.maskControl, .maskCommand], synchronous: true))
            }) else { return Self.sleepCancelled }
            guard locked else { return .fail("未能触发锁屏，请检查 Mac 辅助功能权限") }
            Thread.sleep(forTimeInterval: 0.45)
            let res = ProcessRunner.run("/usr/bin/pmset", ["displaysleepnow"], timeout: 3, beforeRun: { self.isSleepCurrent(generation) })
            return res.exitCode == 0 ? .success : (isSleepCurrent(generation) ? .fail("已触发锁屏，未能关闭显示器") : Self.sleepCancelled)
        }
    }

    private static func isRecommendMediaCard(_ node: CommentNode) -> Bool {
        node.domID == "slider-card" || node.domID == "sliderVideo" || node.classes.contains(where: recommendCardClasses.contains)
    }

    /// Detects player playback state without blind toggling: locks onto the largest visible active media card first
    /// (falling back to non-empty visible regions), then inspects visible `xgplayer` / live card DOM classes.
    static func classifyPlayerPlaybackState(in root: CommentNode, windowFrame: CGRect,
                                            reader: CommentReader = CommentReader(deadline: .now() + 0.2, limit: 160)) -> PlaybackProbeState {
        guard windowFrame.width >= 120, windowFrame.height >= 120, let top = try? reader.read(root) else { return .unknown }
        if let r = top.frame, r.isEmpty || visibleIntersection(r, in: windowFrame, minSide: 16) == nil { return .unknown }

        var activeCard: CommentNode?
        if isRecommendMediaCard(top) {
            if visibleIntersection(top.frame, in: windowFrame, minSide: 120) != nil { activeCard = top }
        } else {
            var wrappers = top.children, wIdx = 0, bestArea: CGFloat = 0
            while wIdx < wrappers.count && wIdx < 48 {
                guard let node = try? reader.read(wrappers[wIdx]) else { break }; wIdx += 1
                if node.domID == "fullscreen_capture_feedback" || node.matches("douyin-navigation") ||
                   skipCardSubtree.contains(where: node.matches) { continue }
                if isRecommendMediaCard(node) {
                    if let r = visibleIntersection(node.frame, in: windowFrame, minSide: 120), r.width * r.height > bestArea {
                        bestArea = r.width * r.height; activeCard = node
                    }
                    if node.frame != nil { continue }
                }
                if let r = node.frame, r.isEmpty || visibleIntersection(r, in: windowFrame, minSide: 16) == nil { continue }
                if (node.role == "AXGroup" || node.role == "AXList" || node.role == "AXWebArea"), wrappers.count < 48 {
                    wrappers.append(contentsOf: node.children.prefix(48 - wrappers.count))
                }
            }
        }

        let searchRoot = activeCard ?? top
        var queue = [searchRoot], idx = 0, sawPaused = false, sawPlaying = false
        while idx < queue.count && idx < 160 {
            let node = queue[idx]; idx += 1
            if skipCardSubtree.contains(where: node.matches) || node.matches("douyin-navigation") ||
               node.domID == "fullscreen_capture_feedback" { continue }
            if let r = node.frame, r.isEmpty || visibleIntersection(r, in: windowFrame, minSide: 16) == nil { continue }
            if let r = node.frame, !r.isEmpty, visibleIntersection(r, in: windowFrame, minSide: 16) != nil {
                if node.classes.contains("xgplayer-paused") { sawPaused = true; break }
                if node.classes.contains("xgplayer-playing") { sawPlaying = true }
                if visibleIntersection(r, in: windowFrame, minSide: 120) != nil && node.classes.contains("LivePlayer_Preview") {
                    sawPlaying = true
                }
            }
            guard !["AXStaticText", "AXImage", "AXLink"].contains(node.role) else { continue }
            for childRef in node.children {
                guard queue.count < 160, let child = try? reader.read(childRef) else { break }
                queue.append(child)
            }
        }
        return sawPaused ? .paused : (sawPlaying ? .playing : .unknown)
    }

    private func detectAXPlaybackStateLocked(app: NSRunningApplication?) -> PlaybackProbeState {
        guard !usesMockKeys, let app, isAccessibilityTrusted() else { return .unknown }
        let d = DispatchTime.now() + .milliseconds(180)
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard let win = focusedOrFirstWindow(axApp: axApp, until: d), let frame = axFrame(of: win, until: d),
              let page = businessWebArea(in: win, until: d) else { return .unknown }
        let rootEl = slideList(in: page, until: d) ?? page
        return Self.classifyPlayerPlaybackState(in: CommentNode(element: rootEl), windowFrame: frame, reader: CommentReader(deadline: d, limit: 160))
    }

    private func isDouyinCurrentlyPlayingLocked(app: NSRunningApplication?) -> Bool {
        switch detectAXPlaybackStateLocked(app: app) {
        case .paused: return false
        case .playing: return true
        case .unknown: return systemAudio.isProcessOutputRunning(bundleIDPrefix: Self.douyinBundleID, rootPID: app?.processIdentifier)
        }
    }

    private func silenceDouyinForSleepLocked(generation: UInt64) -> Bool {
        guard whileSleepIsCurrent(generation, { releaseSpeedHoldIfNeededLocked() }) else { return false }
        let app = douyinRunningApp(), hasTarget = usesMockKeys || app != nil
        let wasPlaying = hasTarget && isDouyinCurrentlyPlayingLocked(app: app)
        var confirmedPaused = !wasPlaying
        if wasPlaying, usesMockKeys || (isAccessibilityTrusted() && ensureDouyinFocusedLocked(app) == nil) {
            guard isSleepCurrent(generation) else { return false }
            escapeTextInputFocusIfNeededLocked(app: app)
            whileSleepIsCurrent(generation) {
                if postKeyboardTap(keyCode: 49, flags: [], synchronous: true) { confirmedPaused = true }
            }
        }
        guard isSleepCurrent(generation) else { return false }
        let beforeAudio = systemAudio.state()
        if beforeAudio.muted {
            return isSleepCurrent(generation)
        }
        if systemAudio.setMuted(true) {
            stateLock.withLockUnchecked { $0.sleepAudioHold = .systemMuted(confirmedPaused: confirmedPaused) }
            notifyStateChanged()
            return isSleepCurrent(generation)
        }
        if hasTarget, usesMockKeys || (isAccessibilityTrusted() && ensureDouyinFocusedLocked(app) == nil) {
            var completed = 0
            for i in 0..<Self.hdmiSleepDuckSteps {
                guard isSleepCurrent(generation), postShiftKey(27) else { break }
                completed += 1
                if i + 1 < Self.hdmiSleepDuckSteps { usleep(12_000) }
            }
            if completed > 0 { stateLock.withLockUnchecked { $0.sleepAudioHold = .inAppDucked(steps: completed) } }
        }
        return isSleepCurrent(generation)
    }

    private func clearSleepAudioHold() {
        stateLock.withLockUnchecked { $0.sleepAudioHold = nil }
    }

    private func restoreSleepAudioOnUnlockIfSafe() {
        let hold = stateLock.withLockUnchecked(\.sleepAudioHold)
        guard case .systemMuted(let confirmedPaused) = hold else { return }
        if !confirmedPaused {
            let playing = systemAudio.isProcessOutputRunning(bundleIDPrefix: Self.douyinBundleID, rootPID: douyinRunningApp()?.processIdentifier)
            if playing { return }
        }
        let consumed = stateLock.withLockUnchecked { s -> Bool in
            guard case .systemMuted = s.sleepAudioHold else { return false }
            s.sleepAudioHold = nil; return true
        }
        if consumed, !isDryRunSmokeTest || usesMockKeys {
            _ = systemAudio.setMuted(false)
            notifyStateChanged()
        }
    }

    private func restoreSleepAudioIfNeeded(onActionQueue: Bool) {
        let hold = stateLock.withLockUnchecked { s -> SleepAudioHold? in defer { s.sleepAudioHold = nil }; return s.sleepAudioHold }
        guard let hold else { return }
        switch hold {
        case .systemMuted:
            guard !isDryRunSmokeTest || usesMockKeys else { return }
            _ = systemAudio.setMuted(false)
            notifyStateChanged()
        case .inAppDucked(let steps) where steps > 0:
            guard !isDryRunSmokeTest || usesMockKeys else { return }
            let restore = {
                guard self.usesMockKeys || self.ensureDouyinFocusedLocked() == nil else { return }
                for i in 0..<steps {
                    guard self.postShiftKey(24) else { break }
                    if i + 1 < steps { usleep(12_000) }
                }
            }
            if onActionQueue { restore() } else { actionQueue.sync(execute: restore) }
        default: break
        }
    }

    // MARK: - Focus, Launch & Feed Settling

    /// The default budget covers three AX calls at their 0.15 s cap plus the activation wait. An unbounded call to a busy Douyin takes
    /// 1.5 s, holding `actionQueue` past the phone's 3 s timeout while later swipes pile up behind it.
    private func ensureDouyinFocusedLocked(_ target: NSRunningApplication? = nil, until deadline: DispatchTime = .now() + .milliseconds(800)) -> String? {
        guard isAccessibilityTrusted() else { return "未授予辅助功能权限，请在 Mac「躺刷」窗口中授权" }
        guard let app = target ?? douyinRunningApp(), !app.isTerminated else { return "抖音未运行，请先点「一键开刷」" }
        if app.isHidden { app.unhide() }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        if let win = focusedOrFirstWindow(axApp: axApp, until: deadline), deadline.prepareAX(win) {
            AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            if !app.isActive { AXUIElementPerformAction(win, kAXRaiseAction as CFString) }
        }
        if !app.isActive {
            guard DispatchTime.now() < deadline else { return Self.notFrontmostError }
            if deadline.prepareAX(axApp) { AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue) }
            guard DispatchTime.now() < deadline else { return app.isActive ? nil : Self.notFrontmostError }
            app.activate(options: [.activateAllWindows])
            guard poll(until: min(deadline, .now() + .milliseconds(320)), step: 0.015, { app.isActive }) else { return Self.notFrontmostError }
            actionTrace?.mark("activated"); Thread.sleep(forTimeInterval: max(0, min(0.03, deadline.secondsRemaining)))
        }
        actionTrace?.mark("focused"); return nil
    }

    /// Checks up to 3 ancestor levels so rich-text `contenteditable` comment inputs (whose caret lands on an inner `AXStaticText` / `AXGroup`)
    /// are detected identically to native `AXTextField` / `AXTextArea` / `AXComboBox` / `AXSearchField` controls.
    static func isTextInputFocusChain(_ chain: [(role: String, subrole: String?, editable: Bool)]) -> Bool {
        chain.prefix(3).contains { item in
            textInputRoles.contains(item.role) || (item.subrole.map(textInputRoles.contains) ?? false) || item.editable
        }
    }
    static func safeFocusEscapePoint(in windowBounds: CGRect) -> CGPoint {
        CGPoint(x: min(windowBounds.maxX - 16, windowBounds.minX + 16), y: min(windowBounds.maxY - 20, windowBounds.minY + 56))
    }

    private func focusedTextInputElement(axApp: AXUIElement, until d: DispatchTime) -> AXUIElement? {
        guard d.prepareAX(axApp, cap: 0.08) else { return nil }
        var rawFocused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &rawFocused) == .success,
              let start = decodeAXElement(rawFocused) else { return nil }
        var current: AXUIElement? = start, candidate: AXUIElement?
        var chain: [(role: String, subrole: String?, editable: Bool)] = []
        for _ in 0..<3 {
            guard let el = current, let vals = CommentReader.batchValues([kAXRoleAttribute, kAXSubroleAttribute, "AXEditable", kAXParentAttribute], of: el, until: d, cap: 0.08),
                  let role = vals[0] as? String else { break }
            let subrole = vals[1] as? String
            let editable = (vals[2] as? Bool == true) || ((vals[2] as? NSNumber)?.boolValue == true)
            chain.append((role: role, subrole: subrole, editable: editable))
            if Self.isTextInputFocusChain([chain.last!]) { candidate = el; break }
            current = decodeAXElement(vals[3])
        }
        return Self.isTextInputFocusChain(chain) ? (candidate ?? start) : nil
    }

    private func escapeTextInputFocusIfNeededLocked(app: NSRunningApplication? = nil) {
        if let focusInspector {
            if focusInspector.isTextInputFocused() { focusInspector.escapeFocus() }
            return
        }
        guard !usesMockKeys, isAccessibilityTrusted(), let targetApp = app ?? douyinRunningApp(), !targetApp.isTerminated else { return }
        let d = DispatchTime.now() + .milliseconds(120), axApp = AXUIElementCreateApplication(targetApp.processIdentifier)
        guard let inputEl = focusedTextInputElement(axApp: axApp, until: d) else { return }
        if d.prepareAX(inputEl, cap: 0.08) {
            AXUIElementSetAttributeValue(inputEl, kAXFocusedAttribute as CFString, kCFBooleanFalse)
        }
        usleep(15_000)
        guard focusedTextInputElement(axApp: axApp, until: .now() + .milliseconds(80)) != nil else { return }
        let checkDeadline = DispatchTime.now() + .milliseconds(80)
        let win = focusedOrFirstWindow(axApp: axApp, until: checkDeadline)
        let winVals = win.flatMap { CommentReader.batchValues(["AXFullScreen", kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute], of: $0, until: checkDeadline, cap: 0.08) }
        let isFS = (winVals?[0] as? Bool == true) || ((winVals?[0] as? NSNumber)?.boolValue == true) || (winVals?[1] as? String == "AXFullScreenWindow")
        let winFrame = winVals.flatMap { decodeAXRect(pos: $0[2], size: $0[3]) }
        let fullGeom = winFrame.map { wf in activeDisplays().contains { Self.isFullScreenGeometry(wf, on: $0.bounds) } } ?? false
        if !isFS && !fullGeom {
            _ = postKeyboardTap(keyCode: 53, flags: [], synchronous: true)
            usleep(20_000)
            if focusedTextInputElement(axApp: axApp, until: .now() + .milliseconds(80)) == nil { return }
        }
        if let onScreen = DouyinWindow.onScreen(pid: targetApp.processIdentifier, mainFrame: winFrame) {
            let pt = Self.safeFocusEscapePoint(in: onScreen.bounds)
            if onScreen.isVisible(at: pt) { _ = postMouseClick(at: pt, app: targetApp); usleep(15_000) }
        }
    }

    static func classifyFeedState(urlString: String?, hasSlideList: Bool = false) -> DouyinFeedState {
        if hasSlideList { return .recommend }
        guard let urlString, let url = URLComponents(string: urlString), ["http", "https"].contains(url.scheme?.lowercased()), url.host?.isEmpty == false else { return .unknown }
        if url.queryItems?.contains(where: { $0.name == "recommend" && $0.value == "1" }) == true { return .recommend }
        return url.path.contains("/jingxuan") ? .discover : .other
    }

    func cachedFeedStateNonBlocking(for pid: pid_t?, trusted: Bool) -> DouyinFeedSnapshot {
        stateLock.withLockUnchecked { s in
            var snap = s.feed
            if pid != s.feedPID { snap.error = nil }
            if pid == nil || pid != s.feedPID || !trusted { snap.seriesTitle = nil }
            if pid == nil { snap.state = .notRunning } else if pid != s.feedPID || !trusted { snap.state = .unknown }
            return snap
        }
    }

    private func markFeedSettling(_ s: inout SharedState) {
        guard feedProbingEnabled else { s.feedSettling = nil; return }
        s.feedStableCount = 0
        s.feedSettleCount &+= 1; s.feedSettling = (s.launchGeneration, s.manualNavigationGeneration, s.feedSettleCount, false)
    }
    private func beginFeedSettling() { stateLock.withLockUnchecked { markFeedSettling(&$0) } }

    func refreshFeedStateAsync(for pid: pid_t?, trusted: Bool) {
        guard feedProbingEnabled else { return }
        if dryRunFeed == nil && pid == nil {
            let changed = stateLock.withLockUnchecked { s -> Bool in
                guard !s.feed.opening else { return false }
                s.enhancedPID = nil
                let changed = s.feed.state != .notRunning || s.feed.seriesTitle != nil || s.feedPID != nil
                s.feed.state = .notRunning; s.feed.seriesTitle = nil; s.feedPID = nil; s.feedUpdatedAt = Date()
                return changed
            }
            if changed { notifyStateChanged() }
            return
        }
        let now = Date()
        let task: (gen: WatchGeneration, includeSeries: Bool)? = stateLock.withLockUnchecked { s in
            guard !s.feed.opening, !s.feedRefreshPending, !s.isFeedSettling else { return nil }
            let clientActive = dryRunFeed != nil ||
                RemoteActivity(clientSeenAt: s.lastClientSeenAt, actionLabel: nil, actionAt: nil, holdingRequest: s.heldClientRequests > 0).clientConnected(at: now)
            let freshness: TimeInterval
            if dryRunFeed != nil || s.feedPID != pid || (clientActive && !s.feedIncludesSeries) {
                freshness = s.feedPID != pid || (clientActive && !s.feedIncludesSeries) ? 0 : Self.feedFreshness
            } else if s.observedHost?.frontmost == false && s.feedStableCount >= 1 {
                freshness = 10.0
            } else {
                switch s.feedStableCount {
                case ..<2: freshness = Self.feedFreshness
                case 2: freshness = 3.0
                case 3: freshness = 6.0
                default: freshness = 10.0
                }
            }
            guard s.feedPID != pid || now.timeIntervalSince(s.feedUpdatedAt) >= freshness else { return nil }
            s.feedRefreshPending = true
            return ((s.launchGeneration, s.manualNavigationGeneration), clientActive)
        }
        guard let task else { return }
        feedQueue.async {
            defer { self.stateLock.withLockUnchecked { $0.feedRefreshPending = false } }
            guard self.stateLock.withLockUnchecked({ $0.launchGeneration == task.gen.launch }) else { return }
            let reading = self.readFeed(pid: pid, trusted: trusted, includeSeries: task.includeSeries)
            self.commitFeedReading(reading, pid: pid, generation: task.gen, fresh: true, includesSeries: task.includeSeries)
        }
    }

    private func readFeed(pid: pid_t?, trusted: Bool, includeSeries: Bool = true) -> DouyinFeedReading {
        if let dryRunFeed { return dryRunFeed.probe(pid, trusted) }
        let t0 = DispatchTime.now().uptimeNanoseconds, r = probeFeed(pid: pid, trusted: trusted, includeSeries: includeSeries)
        let msg = "feed read | total \(RequestTrace.milliseconds(DispatchTime.now().uptimeNanoseconds - t0))"
        RequestTrace.log.debug("\(msg, privacy: .public)"); return r
    }

    private func commitFeedReading(_ reading: DouyinFeedReading, pid: pid_t?, generation: WatchGeneration, fresh: Bool, includesSeries: Bool = true) {
        let changed = stateLock.withLockUnchecked { s -> Bool in
            guard s.launchGeneration == generation.launch, s.manualNavigationGeneration == generation.manual else { return false }
            let effectiveSeries = includesSeries ? reading.seriesTitle : (s.feedPID == pid ? s.feed.seriesTitle : nil)
            let changed = s.feed.state != reading.state || s.feed.seriesTitle != effectiveSeries || s.feedPID != pid
            if s.feedPID != pid || (reading.state == .recommend && s.feed.state != .recommend) { s.feed.error = nil }
            s.feed.state = reading.state; s.feed.seriesTitle = effectiveSeries; s.feedPID = pid
            s.feedIncludesSeries = includesSeries
            s.feedStableCount = (!changed && fresh) ? min(8, s.feedStableCount + 1) : (fresh ? 1 : 0)
            s.feedUpdatedAt = fresh ? Date() : .distantPast
            return changed
        }
        if changed { notifyStateChanged() }
    }

    private func scheduleFeedSettle() {
        let claimed: (launch: UInt64, manual: UInt64, token: UInt64)? = stateLock.withLockUnchecked { s in
            guard var cur = s.feedSettling, !cur.scheduled, s.isFeedSettling else { return nil }
            cur.scheduled = true; s.feedSettling = cur; return (cur.launch, cur.manual, cur.token)
        }
        guard let s = claimed else { return }
        let timing = dryRunFeed?.timing ?? FeedSettler.Timing()
        func step(_ settler: FeedSettler) {
            guard stateLock.withLockUnchecked({ st -> Bool in
                guard st.feedSettling?.token == s.token else { return false }
                guard st.isFeedSettling, !st.feed.opening else { st.feedSettling = nil; return false }; return true
            }) else { return }
            let pid = dryRunFeed != nil ? dryRunFeed?.pid : douyinRunningApp()?.processIdentifier
            var next = settler; let verdict = next.accept(readFeed(pid: pid, trusted: isAccessibilityTrusted()))
            switch verdict {
            case .recheck(let delay): feedQueue.asyncAfter(deadline: .now() + delay) { step(next) }
            case .settled(let r), .gaveUp(let r):
                commitFeedReading(r, pid: pid, generation: (s.launch, s.manual), fresh: verdict == .settled(r))
                stateLock.withLockUnchecked { if $0.feedSettling?.token == s.token { $0.feedSettling = nil } }
            }
        }
        feedQueue.asyncAfter(deadline: .now() + timing.firstDelay) { step(FeedSettler(timing: timing)) }
    }

    private func startWatching() -> ActionOutcome {
        var warmWork: DispatchWorkItem?, warmResult: ActionOutcome?
        let manual = stateLock.withLockUnchecked(\.manualNavigationGeneration)
        let receipt = actionQueue.sync {
            releaseSpeedHoldIfNeededLocked()
            let app = douyinRunningApp(), pid = app?.processIdentifier
            let (accepted, gen): (DouyinFeedSnapshot, WatchGeneration?) = stateLock.withLockUnchecked { s in
                var r = s.feed; r.revision = s.statusRevision; guard !s.feed.opening else { return (r, nil) }
                s.launchGeneration &+= 1
                if pid == nil { s.feed.state = .notRunning } else if pid != s.feedPID { s.feed.state = .unknown }
                s.feedPID = pid; s.feed.opening = true; s.feed.error = nil; s.feed.seriesTitle = nil
                r = s.feed; r.revision = s.statusRevision; return (r, (s.launchGeneration, manual))
            }
            let pending = ActionOutcome(ok: true, error: nil, pendingFeed: accepted); guard let gen else { return pending }
            notifyStateChanged()
            let hasWin = app.map { a -> Bool in
                if !isAccessibilityTrusted() { return DouyinWindow.onScreen(pid: a.processIdentifier)?.bounds != nil }
                let el = AXUIElementCreateApplication(a.processIdentifier); AXUIElementSetMessagingTimeout(el, 0.15)
                return focusedOrFirstWindow(axApp: el) != nil
            } ?? false
            if let app, hasWin {
                let w = DispatchWorkItem { warmResult = self.finishWatching(app: app, generation: gen, cold: false) }
                warmWork = w; feedQueue.async(execute: w)
            } else { feedQueue.async { self.finishWatching(app: app, generation: gen, cold: true) } }
            return pending
        }
        warmWork?.wait(); return warmResult ?? receipt
    }

    @discardableResult
    private func finishWatching(app: NSRunningApplication?, generation: WatchGeneration, cold: Bool) -> ActionOutcome {
        let deadline = Date().addingTimeInterval(10); var app = app, state = DouyinFeedState.unknown, error: String?
        if cold { (app, error) = openDouyin(until: deadline, launchGeneration: generation.launch) }
        guard isLaunchCurrent(generation.launch) else { return .fail("开刷已取消") }
        if error == nil, var target = app { (state, error) = enterRecommendation(app: &target, windowDeadline: deadline, cold: cold, generation: generation); app = target }
        guard isLaunchCurrent(generation.launch) else { return .fail("开刷已取消") }
        let pid = douyinRunningApp()?.processIdentifier
        if pid == nil { state = .notRunning } else if pid != app?.processIdentifier { state = .unknown }
        if state != .recommend && error == nil { error = "未能确认推荐流，请重试" }
        let committed = stateLock.withLockUnchecked { s -> Bool in
            guard generation.launch == s.launchGeneration else { return false }
            s.feed = DouyinFeedSnapshot(state: state, opening: false, error: error)
            s.feedPID = pid; s.feedStableCount = 0; s.feedUpdatedAt = .distantPast
            return true
        }
        guard committed else { return .fail("开刷已取消") }
        notifyStateChanged(); if state == .recommend { beginFeedSettling(); scheduleFeedSettle() }
        return ActionOutcome(ok: error == nil, error: error)
    }

    static func douyinLaunchConfiguration() -> NSWorkspace.OpenConfiguration {
        unsetenv("ELECTRON_RUN_AS_NODE")
        let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true; cfg.createsNewApplicationInstance = false; return cfg
    }

    private func openDouyin(until deadline: Date, launchGeneration: UInt64) -> (NSRunningApplication?, String?) {
        if isDryRunSmokeTest { return (nil, "自检模拟抖音未能启动") }
        guard isDouyinInstalled() else { return (nil, "未在 /Applications 找到抖音.app") }
        let done = DispatchSemaphore(value: 0)
        let box = OSAllocatedUnfairLock(initialState: (app: NSRunningApplication?.none, err: String?.none))
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: Self.douyinAppPath), configuration: Self.douyinLaunchConfiguration()) { [weak self] a, e in
            if let self, let a, self.stateLock.withLockUnchecked({ $0.lastQuitLaunchGeneration > launchGeneration }) {
                _ = a.terminate()
            }
            box.withLock { $0 = (a, e?.localizedDescription) }; done.signal()
        }
        while Date() < deadline {
            guard isLaunchCurrent(launchGeneration) else { return (nil, "开刷已取消") }
            if done.wait(timeout: .now() + min(0.05, max(0.005, deadline.timeIntervalSinceNow))) == .success {
                guard isLaunchCurrent(launchGeneration) else { return (nil, "开刷已取消") }
                return box.withLock { $0 }
            }
        }
        return done.wait(timeout: .now()) == .success ? box.withLock { $0 } : (nil, "未能及时打开抖音，请重试")
    }

    static func waitForWindow<App, Window>(of app: inout App, until deadline: Date?, isTerminated: (App) -> Bool,
                                           shouldContinue: () -> Bool = { true },
                                           runningApp: () -> App?, findWindow: (App) -> Window?) -> Result<Window, DouyinWindowError> {
        var win = findWindow(app)
        while shouldContinue() {
            if isTerminated(app) { guard let live = runningApp() else { return .failure(.exited) }; app = live; win = findWindow(app) }
            if let win { return .success(win) }
            guard let deadline, Date() < deadline else { return .failure(.notReady) }
            Thread.sleep(forTimeInterval: 0.06); guard shouldContinue() else { break }; win = findWindow(app)
        }
        return .failure(.notReady)
    }

    private func enterRecommendation(app: inout NSRunningApplication, windowDeadline: Date, cold: Bool, generation: WatchGeneration) -> (DouyinFeedState, String?) {
        let activate = { (t: NSRunningApplication) in if t.isHidden { t.unhide() }; t.activate(options: [.activateAllWindows]) }
        activate(app); guard isAccessibilityTrusted() else { return (.unknown, "请先在 Mac 授予辅助功能权限") }
        let findWin = { (a: NSRunningApplication) -> AXUIElement? in
            let el = AXUIElementCreateApplication(a.processIdentifier); AXUIElementSetMessagingTimeout(el, 0.2)
            return self.focusedOrFirstWindow(axApp: el)
        }
        var winRes = Self.waitForWindow(of: &app, until: cold ? windowDeadline : nil, isTerminated: \.isTerminated,
            shouldContinue: { self.isLaunchCurrent(generation.launch) },
            runningApp: { guard let n = self.douyinRunningApp() else { return nil }; activate(n); return n }, findWindow: findWin)
        if case .failure(.notReady) = winRes, !cold, isLaunchCurrent(generation.launch) {
            // Douyin was running in the Dock with its main window closed (`Cmd+W`): send reopen so Electron recreates it.
            let reopenDeadline = min(windowDeadline, Date().addingTimeInterval(4.5))
            let (reopened, reopenErr) = openDouyin(until: reopenDeadline, launchGeneration: generation.launch)
            if let reopened { app = reopened; activate(reopened) }
            if reopenErr == nil {
                winRes = Self.waitForWindow(of: &app, until: reopenDeadline, isTerminated: \.isTerminated,
                    shouldContinue: { self.isLaunchCurrent(generation.launch) },
                    runningApp: { guard let n = self.douyinRunningApp() else { return nil }; activate(n); return n }, findWindow: findWin)
            }
        }
        let window: AXUIElement
        switch winRes { case .success(let f): window = f; case .failure(let e): return (e == .exited ? .notRunning : .unknown, e.rawValue) }
        guard isLaunchCurrent(generation.launch) else { return (.unknown, "开刷已取消") }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.2); AXUIElementSetMessagingTimeout(window, 0.2)
        AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let targetBounds = moveDouyinWindowToExternalDisplayIfPresent(window: window)
        let res = switchToRecommendation(app: app, axApp: axApp, window: window, cold: cold, launchGeneration: generation.launch)
        guard res.0 == .recommend else { return res }
        let ready = poll(until: .now() + 0.4, step: 0.06) {
            !self.isLaunchCurrent(generation.launch) ||
                (app.isActive && (targetBounds.map { b in self.axFrame(of: window).map { b.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false } ?? true))
        }
        skipInitialLivePreviewsIfNeeded(app: app, window: window, generation: generation, until: .now() + .milliseconds(400))
        return (.recommend, ready && app.isActive ? nil : (app.isActive ? "推荐流已就绪，未能确认窗口在大屏" : "推荐流已就绪，未能唤起抖音到前台"))
    }

    private func switchToRecommendation(app: NSRunningApplication, axApp: AXUIElement, window: AXUIElement,
                                        cold: Bool, launchGeneration: UInt64) -> (DouyinFeedState, String?) {
        enableElectronAX(axApp, pid: app.processIdentifier)
        var retried = false, dismissedOverlay = false, state = DouyinFeedState.unknown
        func currentPage(_ d: DispatchTime) -> AXUIElement? {
            let p = businessWebArea(in: window, until: d)
            if p == nil && !retried && DispatchTime.now() < d { enableElectronAX(axApp, pid: app.processIdentifier, force: true); retried = true }
            return p
        }
        func stateOf(_ page: AXUIElement, until d: DispatchTime) -> DouyinFeedState {
            let url = CommentReader.batchValues([kAXURLAttribute], of: page, until: d).flatMap { decodeAXURL($0[0]) }, s = Self.classifyFeedState(urlString: url)
            return (s == .other || s == .discover) ? Self.classifyFeedState(urlString: url, hasSlideList: slideList(in: page, until: d) != nil) : s
        }
        func waitRecommend(until end: DispatchTime) -> Bool {
            poll(until: end, step: 0.08) {
                guard self.isLaunchCurrent(launchGeneration) else { return true }
                if app.isTerminated { state = .notRunning; return true }
                state = currentPage(end).map { stateOf($0, until: end) } ?? .unknown
                return state == .recommend
            } && state == .recommend && isLaunchCurrent(launchGeneration)
        }
        let deadline = DispatchTime.now() + (cold ? 8.0 : 1.8)
        repeat {
            guard isLaunchCurrent(launchGeneration) else { return (.unknown, "开刷已取消") }
            if app.isTerminated { return (.notRunning, "抖音已退出") }
            let page = currentPage(deadline); state = page.map { stateOf($0, until: deadline) } ?? .unknown
            if state == .recommend { return (state, nil) }
            if let page, state != .unknown {
                if !dismissedOverlay, hasBlockingModalOverlay(in: page, window: window, until: min(deadline, .now() + .milliseconds(160))) {
                    dismissedOverlay = true
                    dismissOverlayForRecommendation(app: app, window: window, page: page, until: min(deadline, .now() + .milliseconds(250)))
                    continue
                }
                if let link = recommendationLink(in: page, until: deadline) {
                    let pressOK = AXUIElementPerformAction(link, kAXPressAction as CFString) == .success
                    if pressOK && waitRecommend(until: .now() + .milliseconds(850)) { return (.recommend, nil) }
                    if state == .notRunning || !isLaunchCurrent(launchGeneration) {
                        return state == .notRunning ? (.notRunning, "抖音已退出") : (.unknown, "开刷已取消")
                    }
                    // Fallback: dismiss any popup/overlay intercepting the nav bar, then use hit-verified coordinate click if AXPress did not enter recommend.
                    if !dismissedOverlay {
                        dismissedOverlay = true
                        dismissOverlayForRecommendation(app: app, window: window, page: page, until: .now() + .milliseconds(250))
                    }
                    let refreshedPage = currentPage(.now() + .milliseconds(350)) ?? page
                    let targetLink = recommendationLink(in: refreshedPage, until: .now() + .milliseconds(350)) ?? link
                    let clicked = (pressOK ? false : AXUIElementPerformAction(targetLink, kAXPressAction as CFString) == .success) ||
                        safeClickRecommendationLink(targetLink, app: app, axApp: axApp, window: window, until: .now() + .milliseconds(450))
                    guard pressOK || clicked else { return (state, "未能点击「推荐」，请重试") }
                    let ok = waitRecommend(until: .now() + (cold ? 2.6 : 2.0))
                    if state == .notRunning { return (.notRunning, "抖音已退出") }
                    if !isLaunchCurrent(launchGeneration) { return (.unknown, "开刷已取消") }
                    return ok ? (.recommend, nil) : (state, "已点击「推荐」，但未能确认进入推荐流")
                } else if !dismissedOverlay {
                    dismissedOverlay = true
                    dismissOverlayForRecommendation(app: app, window: window, page: page, until: min(deadline, .now() + .milliseconds(250)))
                    continue
                }
            }
            Thread.sleep(forTimeInterval: 0.08)
        } while DispatchTime.now() < deadline
        return (state, state == .unknown ? "未能读取抖音页面，请重试" : "找不到「推荐」入口，请手动切换")
    }

    private static let modalCloseMarkers = ["dy-account-close", "island-close", "modal-close", "dialog-close", "popup-close", "close-btn"]
    private static let modalOverlayMarkers = ["AXDialog", "AXSystemDialog", "AXSheet"]

    private func hasBlockingModalOverlay(in page: AXUIElement, window: AXUIElement, until d: DispatchTime) -> Bool {
        axFind(in: window, attrs: [kAXRoleAttribute, kAXSubroleAttribute, "AXDOMIdentifier", "AXDOMClassList"], limit: 90, until: d) { v in
            if let sub = v[1] as? String, Self.modalOverlayMarkers.contains(sub) { return true }
            let domID = (v[2] as? String ?? "").lowercased(), classes = (v[3] as? [String] ?? []).map { $0.lowercased() }
            if domID == "douyin-navigation" || domID == "slidelist" || domID == "recommend-slidelist" { return false }
            if Self.modalCloseMarkers.contains(where: { m in domID.contains(m) || classes.contains(where: { $0.contains(m) }) }) { return true }
            return nil
        } != nil
    }

    private func dismissOverlayForRecommendation(app: NSRunningApplication, window: AXUIElement, page: AXUIElement, until d: DispatchTime) {
        if let closeBtn = axFind(in: window, attrs: [kAXRoleAttribute, "AXDOMIdentifier", "AXDOMClassList", kAXDescriptionAttribute], limit: 110, until: d, decide: { v in
            let role = v[0] as? String ?? "", domID = (v[1] as? String ?? "").lowercased()
            if domID == "douyin-navigation" || domID == "slidelist" { return false }
            let classes = (v[2] as? [String] ?? []).map { $0.lowercased() }, desc = (v[3] as? String ?? "").trimmed
            if (role == "AXButton" || role == "AXImage") &&
               (desc == "关闭" || Self.modalCloseMarkers.contains(where: { m in domID.contains(m) || classes.contains(where: { $0.contains(m) }) })) {
                return true
            }
            return nil
        }), AXUIElementPerformAction(closeBtn, kAXPressAction as CFString) == .success {
            Thread.sleep(forTimeInterval: 0.16); return
        }
        let winVals = CommentReader.batchValues(["AXFullScreen", kAXSubroleAttribute], of: window, until: d, cap: 0.08)
        let isNativeFS = (winVals?[0] as? Bool == true) || ((winVals?[0] as? NSNumber)?.boolValue == true) || (winVals?[1] as? String == "AXFullScreenWindow")
        guard !isNativeFS else { return }
        _ = actionQueue.sync { () -> Bool in
            guard app.isActive || ensureDouyinFocusedLocked(app, until: .now() + .milliseconds(250)) == nil else { return false }
            escapeTextInputFocusIfNeededLocked(app: app)
            return postKeyboardTap(keyCode: 53, flags: [], synchronous: true)
        }
        Thread.sleep(forTimeInterval: 0.16)
    }

    private func safeClickRecommendationLink(_ link: AXUIElement, app: NSRunningApplication, axApp: AXUIElement,
                                             window: AXUIElement, until d: DispatchTime) -> Bool {
        guard let winFrame = axFrame(of: window, until: d),
              let onScreen = DouyinWindow.onScreen(pid: app.processIdentifier, mainFrame: winFrame) else { return false }
        let linkFrame = axFrame(of: link, until: d) ??
            CommentReader.batchValues([kAXParentAttribute], of: link, until: d).flatMap { decodeAXElement($0[0]) }.flatMap { axFrame(of: $0, until: d) }
        guard let vis = visibleIntersection(linkFrame, in: onScreen.bounds, minSide: 10) else { return false }
        let pt = CGPoint(x: vis.midX, y: vis.midY)
        guard onScreen.isVisible(at: pt), d.prepareAX(axApp, cap: 0.10) else { return false }
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(axApp, Float(pt.x), Float(pt.y), &hitRef) == .success, var el = hitRef else { return false }
        var verifiedInNav = false
        for _ in 0..<12 {
            if CFEqual(el, link) { verifiedInNav = true; break }
            guard let vals = CommentReader.batchValues([kAXParentAttribute, "AXDOMIdentifier", "AXDOMClassList"], of: el, until: d, cap: 0.08) else { break }
            let domID = vals[1] as? String ?? "", cls = vals[2] as? [String] ?? []
            if domID == "douyin-navigation" || cls.contains("tab-recommend") { verifiedInNav = true; break }
            guard let parent = decodeAXElement(vals[0]) else { break }
            el = parent
        }
        guard verifiedInNav else { return false }
        return actionQueue.sync {
            guard app.isActive || ensureDouyinFocusedLocked(app, until: .now() + .milliseconds(250)) == nil else { return false }
            return postMouseClick(at: pt, app: app)
        }
    }

    private func enableElectronAX(_ app: AXUIElement, pid: pid_t? = nil, force: Bool = false, until d: DispatchTime? = nil) {
        let alreadyEnhanced = pid != nil && !force && stateLock.withLockUnchecked { $0.enhancedPID == pid }
        guard !alreadyEnhanced else { return }
        for name in ["AXManualAccessibility", "AXEnhancedUserInterface"] where d?.prepareAX(app) != false {
            AXUIElementSetAttributeValue(app, name as CFString, kCFBooleanTrue)
        }
        if let pid { stateLock.withLockUnchecked { $0.enhancedPID = pid } }
    }

    // MARK: - Unified Batch AX Traversal & Live-Preview Guard

    /// Single-pass feed & series probe using batch AX reads (`AXUIElementCopyMultipleAttributeValues`).
    private func probeFeed(pid: pid_t?, trusted: Bool, includeSeries: Bool) -> DouyinFeedReading {
        guard let pid else { stateLock.withLockUnchecked { $0.enhancedPID = nil }; return DouyinFeedReading(state: .notRunning, seriesTitle: nil) }
        guard trusted else { return DouyinFeedReading(state: .unknown, seriesTitle: nil) }
        let app = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(app, 0.2); enableElectronAX(app, pid: pid)
        let d = DispatchTime.now() + .milliseconds(350)
        guard let wv = CommentReader.batchValues([kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXWindowsAttribute], of: app, until: d),
              let window = decodeAXElement(wv[0]) ?? decodeAXElement(wv[1]) ?? (wv[2] as? [AXUIElement])?.first else {
            return DouyinFeedReading(state: .unknown, seriesTitle: nil)
        }
        let mainWin = decodeAXElement(wv[1]) ?? window, sameWin = CFEqual(mainWin, window), reader = CommentReader(deadline: d, limit: 220)
        if let winNode = try? reader.read(CommentNode(element: window)),
           let probed = try? reader.probeFeed(in: winNode, includeSeries: includeSeries && sameWin) {
            if !probed.foundWebArea { enableElectronAX(app, pid: pid, force: true) }
            var title = probed.seriesTitle
            if includeSeries && !sameWin {
                let r = CommentReader(deadline: .now() + .milliseconds(350), limit: 220)
                if let mNode = try? r.read(CommentNode(element: mainWin)) { title = try? r.visibleSeriesTitle(in: mNode) }
            }
            return DouyinFeedReading(state: probed.state, seriesTitle: title)
        }
        enableElectronAX(app, pid: pid, force: true); return DouyinFeedReading(state: .unknown, seriesTitle: nil)
    }

    private func axFind(in root: AXUIElement, attrs: [String], limit: Int, until d: DispatchTime, decide: ([Any?]) -> Bool?) -> AXUIElement? {
        let query = attrs + [kAXChildrenAttribute]; var queue = [root], i = 0
        while i < queue.count && DispatchTime.now() < d {
            let el = queue[i]; i += 1
            guard let v = CommentReader.batchValues(query, of: el, until: d) else { continue }
            switch decide(v) {
            case true?: return DispatchTime.now() < d ? el : nil
            case false?: continue
            case nil: if queue.count < limit, let kids = v[attrs.count] as? [AXUIElement] { queue.append(contentsOf: kids.prefix(limit - queue.count)) }
            }
        }
        return nil
    }
    private func businessWebArea(in win: AXUIElement, until d: DispatchTime) -> AXUIElement? {
        axFind(in: win, attrs: [kAXRoleAttribute, kAXURLAttribute], limit: 72, until: d) {
            $0[0] as? String == "AXWebArea" ? Self.classifyFeedState(urlString: decodeAXURL($0[1])) != .unknown : nil
        }
    }
    private func slideList(in page: AXUIElement, until d: DispatchTime) -> AXUIElement? {
        axFind(in: page, attrs: ["AXDOMIdentifier"], limit: 48, until: d) {
            switch $0[0] as? String { case "slidelist", "recommend-slidelist": true; case "douyin-navigation": false; default: nil }
        }
    }
    private func recommendationLink(in page: AXUIElement, until d: DispatchTime) -> AXUIElement? {
        guard let nav = axFind(in: page, attrs: ["AXDOMIdentifier"], limit: 100, until: d, decide: { $0[0] as? String == "douyin-navigation" ? true : nil }) else { return nil }
        return axFind(in: nav, attrs: [kAXRoleAttribute, kAXDescriptionAttribute, kAXURLAttribute, kAXParentAttribute], limit: 180, until: d) { v in
            guard v[0] as? String == "AXLink" else { return nil }
            if v[1] as? String == "推荐" || Self.classifyFeedState(urlString: decodeAXURL(v[2])) == .recommend { return true }
            return decodeAXElement(v[3]).flatMap { CommentReader.batchValues(["AXDOMClassList"], of: $0, until: d)?[0] as? [String] }?.contains("tab-recommend") == true
        }
    }
    private func focusedOrFirstWindow(axApp: AXUIElement, until d: DispatchTime? = nil) -> AXUIElement? {
        CommentReader.batchValues([kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXWindowsAttribute], of: axApp, until: d)
            .flatMap { decodeAXElement($0[0]) ?? decodeAXElement($0[1]) ?? ($0[2] as? [AXUIElement])?.first }
    }
    private func axFrame(of el: AXUIElement, until d: DispatchTime? = nil) -> CGRect? {
        CommentReader.batchValues([kAXPositionAttribute, kAXSizeAttribute], of: el, until: d).flatMap { decodeAXRect(pos: $0[0], size: $0[1]) }
    }
    static func isFullScreenGeometry(_ windowFrame: CGRect, on displayBounds: CGRect) -> Bool {
        displayBounds.width >= 640 && displayBounds.height >= 480 &&
            abs(windowFrame.minX - displayBounds.minX) <= 4 && abs(windowFrame.minY - displayBounds.minY) <= 4 &&
            windowFrame.width >= displayBounds.width - 8 && windowFrame.height >= displayBounds.height - 8
    }

    static func selectExternalDisplayPlacement(displays: [DisplayDescriptor], windowFrame: CGRect?,
                                               isAXFullScreen: Bool) -> (targetDisplay: CGRect?, resizeTo: CGRect?) {
        guard !isAXFullScreen else { return (nil, nil) }
        guard let ext = displays.filter(\.isUsableExternal)
            .max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })?.bounds else {
            return (nil, nil)
        }
        if let wf = windowFrame, displays.contains(where: { ($0.builtin || $0.isUsableExternal) && isFullScreenGeometry(wf, on: $0.bounds) }) {
            return (ext.contains(CGPoint(x: wf.midX, y: wf.midY)) ? ext : nil, nil)
        }
        let target = CGRect(x: ext.origin.x, y: ext.origin.y + 28, width: ext.width, height: max(300, ext.height - 28))
        return (ext, target)
    }

    private func moveDouyinWindowToExternalDisplayIfPresent(window: AXUIElement) -> CGRect? {
        let vals = CommentReader.batchValues(["AXFullScreen", kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute], of: window, until: .now() + .milliseconds(150))
        let isFS = (vals?[0] as? Bool == true) || ((vals?[0] as? NSNumber)?.boolValue == true) || (vals?[1] as? String == "AXFullScreenWindow")
        let winFrame = vals.flatMap { decodeAXRect(pos: $0[2], size: $0[3]) }
        let plan = Self.selectExternalDisplayPlacement(displays: activeDisplays(), windowFrame: winFrame, isAXFullScreen: isFS)
        if let rect = plan.resizeTo {
            var origin = rect.origin, size = rect.size
            if let p = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, p) }
            if let s = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, s) }
            if let p = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, p) }
        }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        return plan.targetDisplay
    }

    private static let recommendCardClasses: Set<String> = ["dySwiperSlide", "page-recommend-container", "sliderVideo", "MediaNotSupportStyleFullScreen", "LivePlayer_Preview"]
    private static let skipCardSubtree: Set<String> = ["videoSideBar", "videoSideCard", "relatedVideoCard", "merge-all-comment-container", "video-info-wrap"]

    static func recommendMediaCardKind(in slideList: CommentNode, windowFrame: CGRect,
                                       reader: CommentReader = CommentReader(deadline: .now() + 1, limit: 160)) -> RecommendMediaCardKind {
        classifyRecommendMediaCard(in: slideList, windowFrame: windowFrame, reader: reader).kind
    }

    private static func classifyRecommendMediaCard(in slideList: CommentNode, windowFrame: CGRect, reader: CommentReader) -> (kind: RecommendMediaCardKind, card: AXUIElement?) {
        guard windowFrame.width >= 120, windowFrame.height >= 120, let root = try? reader.read(slideList),
              root.matches("slidelist") || root.domID == "recommend-slidelist",
              root.frame == nil || visibleIntersection(root.frame, in: windowFrame, minSide: 120) != nil else { return (.unknown, nil) }
        var wrappers = root.children, wIdx = 0, activeCard: CommentNode?, bestArea: CGFloat = 0
        while wIdx < wrappers.count {
            guard wIdx < 40, let node = try? reader.read(wrappers[wIdx]) else { return (.unknown, nil) }; wIdx += 1
            if node.domID == "fullscreen_capture_feedback" || node.domID == "douyin-navigation" { continue }
            if node.domID == "slider-card" || node.domID == "sliderVideo" || node.classes.contains(where: recommendCardClasses.contains) {
                if let r = visibleIntersection(node.frame, in: windowFrame, minSide: 120), r.width * r.height > bestArea { bestArea = r.width * r.height; activeCard = node }
                continue
            }
            if let r = node.frame, !r.isEmpty, !r.intersects(windowFrame) { continue }
            if node.role == "AXGroup" || node.role == "AXList" { wrappers.append(contentsOf: node.children) }
        }
        guard let card = activeCard else { return (.unknown, nil) }
        var sawLive = false, sawVideo = false, queue = [(node: card, depth: 0, isRead: true)], qIdx = 0
        while qIdx < queue.count {
            let item = queue[qIdx]; qIdx += 1
            if item.depth > 2 && sawVideo && !sawLive { return (.video, card.element) }
            guard let node = item.isRead ? item.node : (try? reader.read(item.node)) else { return (.unknown, nil) }
            if visibleIntersection(node.frame, in: windowFrame, minSide: 8) != nil && node.classes.contains("xgplayer-fullscreen") { return (.video, card.element) }
            if visibleIntersection(node.frame, in: windowFrame, minSide: 120) != nil {
                if node.classes.contains("LivePlayer_Preview") || node.classes.contains("MediaNotSupportStyleFullScreen") { sawLive = true }
                if node.domID == "sliderVideo" || node.classes.contains("sliderVideo") { sawVideo = true }
            }
            if let r = node.frame, !r.isEmpty, !r.intersects(windowFrame) { continue }
            if ["AXStaticText", "AXImage", "AXLink"].contains(node.role) || skipCardSubtree.contains(where: node.matches) { continue }
            queue.append(contentsOf: node.children.map { ($0, item.depth + 1, false) })
        }
        return (sawLive ? .livePreview : (sawVideo ? .video : .unknown), card.element)
    }

    private func visibleRecommendCard(in page: AXUIElement, windowFrame: CGRect, until d: DispatchTime) -> (kind: RecommendMediaCardKind, card: AXUIElement?) {
        guard let list = slideList(in: page, until: d), DispatchTime.now() < d else { return (.unknown, nil) }
        let hit = Self.classifyRecommendMediaCard(in: CommentNode(element: list), windowFrame: windowFrame, reader: CommentReader(deadline: d, limit: 160))
        return DispatchTime.now() < d ? hit : (.unknown, nil)
    }
    static func needsDownArrowAfterNextPress(_ result: AXError?) -> Bool {
        switch result { case nil, .actionUnsupported, .attributeUnsupported, .invalidUIElement: true; default: false }
    }
    private func canSkipPreview(_ app: NSRunningApplication, generation: WatchGeneration) -> Bool {
        !app.isTerminated && app.isActive && stateLock.withLockUnchecked { $0.launchGeneration == generation.launch && $0.manualNavigationGeneration == generation.manual }
    }

    private func skipInitialLivePreviewsIfNeeded(app: NSRunningApplication, window: AXUIElement, generation: WatchGeneration,
                                                 previousCard: AXUIElement? = nil, until deadline: DispatchTime) {
        guard DispatchTime.now() < deadline, canSkipPreview(app, generation: generation) else { return }
        let probeEnd = min(deadline, .now() + .milliseconds(250))
        if let frame = axFrame(of: window, until: probeEnd), let page = businessWebArea(in: window, until: probeEnd) {
            let hit = visibleRecommendCard(in: page, windowFrame: frame, until: probeEnd)
            if hit.kind == .video { return }
            if hit.kind == .livePreview, let card = hit.card, previousCard.map({ !CFEqual($0, card) }) ?? true {
                let btn = axFind(in: page, attrs: ["AXDOMIdentifier", "AXDOMClassList", kAXPositionAttribute, kAXSizeAttribute], limit: 80, until: .now() + .milliseconds(200)) { v in
                    if let id = v[0] as? String, ["douyin-navigation", "slidelist", "recommend-slidelist"].contains(id) { return false }
                    let cls = v[1] as? [String] ?? []
                    return cls.contains("xgplayer-playswitch-next") && !cls.contains("disabled") && visibleIntersection(decodeAXRect(pos: v[2], size: v[3]), in: frame, minSide: 8) != nil ? true : nil
                }
                let freshUntil = DispatchTime.now() + .milliseconds(80), observeAfter = previousCard == nil ? card : nil
                actionQueue.async {
                    guard self.canSkipPreview(app, generation: generation), DispatchTime.now() < freshUntil else { return }
                    let res = btn.map { AXUIElementPerformAction($0, kAXPressAction as CFString) }
                    if Self.needsDownArrowAfterNextPress(res) { guard self.canSkipPreview(app, generation: generation), self.postKeyboardTap(keyCode: 125, flags: []) else { return } }
                    guard let firstCard = observeAfter else { return }
                    let nextEnd = DispatchTime.now() + .milliseconds(1200)
                    self.feedQueue.asyncAfter(deadline: .now() + .milliseconds(350)) { self.skipInitialLivePreviewsIfNeeded(app: app, window: window, generation: generation, previousCard: firstCard, until: nextEnd) }
                }
                return
            }
        }
        let retry = DispatchTime.now() + .milliseconds(80)
        if retry < deadline { feedQueue.asyncAfter(deadline: retry) { self.skipInitialLivePreviewsIfNeeded(app: app, window: window, generation: generation, previousCard: previousCard, until: deadline) } }
    }

    private func handleFullscreenLocked() -> ActionOutcome {
        if usesMockKeys {
            escapeTextInputFocusIfNeededLocked()
            return postKeyboardTap(keyCode: 4, flags: []) ? .success : .fail("发送按键事件失败")
        }
        guard let app = douyinRunningApp() else { return .fail("抖音未运行，请先点「一键开刷」") }
        let d = DispatchTime.now() + .milliseconds(250); if let err = ensureDouyinFocusedLocked(app, until: d) { return .fail(err) }
        escapeTextInputFocusIfNeededLocked(app: app)
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        if let win = focusedOrFirstWindow(axApp: axApp, until: d), let frame = axFrame(of: win, until: d) {
            var page = businessWebArea(in: win, until: d)
            if page == nil && DispatchTime.now() < d { enableElectronAX(axApp, until: d); page = businessWebArea(in: win, until: d) }
            if let page, visibleRecommendCard(in: page, windowFrame: frame, until: d).kind == .livePreview { return .fail("当前是直播预览，不支持视频全屏") }
        }
        return postKeyboardTap(keyCode: 4, flags: []) ? .success : .fail("发送按键事件失败")
    }

    // MARK: - Async Ordered KeyTap, Scroll, Mouse & Audio

    private func setSpeedHoldFlagLocked(_ holding: Bool) {
        speedHolding = holding
        stateLock.withLockUnchecked { $0.speedHolding = holding }
    }
    private func releaseSpeedHoldAsync() {
        guard stateLock.withLockUnchecked(\.speedHolding) else { return }
        actionQueue.async { self.releaseSpeedHoldIfNeededLocked() }
    }

    private func setSpeedHoldLocked(_ active: Bool) -> ActionOutcome {
        speedWatchdogTimer?.cancel(); speedWatchdogTimer = nil; flushPendingKeyUpLocked()
        if active {
            if !usesMockKeys, let err = ensureDouyinFocusedLocked() { return .fail(err) }
            guard postKeyboardEvent(keyCode: 124, keyDown: true, flags: []) else { return .fail("发送长按倍速事件失败") }
            setSpeedHoldFlagLocked(true)
            let timer = DispatchSource.makeTimerSource(queue: actionQueue); timer.schedule(deadline: .now() + .seconds(60))
            timer.setEventHandler { [weak self] in self?.releaseSpeedHoldIfNeededLocked() }
            speedWatchdogTimer = timer; timer.resume(); return .success
        }
        let wasHolding = speedHolding; setSpeedHoldFlagLocked(false)
        guard usesMockKeys || isAccessibilityTrusted() else { return .fail("未授予辅助功能权限") }
        if wasHolding || douyinRunningApp() != nil { _ = postKeyboardEvent(keyCode: 124, keyDown: false, flags: []) }
        return .success
    }
    private func releaseSpeedHoldIfNeededLocked() {
        speedWatchdogTimer?.cancel(); speedWatchdogTimer = nil
        if speedHolding { _ = postKeyboardEvent(keyCode: 124, keyDown: false, flags: []); setSpeedHoldFlagLocked(false) }
    }
    private func flushPendingKeyUpLocked() {
        guard let p = pendingKeyUp else { return }; pendingKeyUp = nil; p.timer.cancel()
        _ = postKeyboardEvent(keyCode: p.keyCode, keyDown: false, flags: p.flags)
    }

    /// Posts keyDown immediately and schedules keyUp 12 ms later on `actionQueue`; any newer input flushes the prior keyUp first.
    private func postKeyboardTap(keyCode: CGKeyCode, flags: CGEventFlags, synchronous: Bool = false) -> Bool {
        dispatchPrecondition(condition: .onQueue(actionQueue)); flushPendingKeyUpLocked()
        guard postKeyboardEvent(keyCode: keyCode, keyDown: true, flags: flags) else { return false }
        actionTrace?.mark("key_down")
        if synchronous { usleep(12_000); let ok = postKeyboardEvent(keyCode: keyCode, keyDown: false, flags: flags); actionTrace?.mark("key_up"); return ok }
        let timer = DispatchSource.makeTimerSource(queue: actionQueue); timer.schedule(deadline: .now() + .milliseconds(12), leeway: .milliseconds(1))
        pendingKeyUp = (keyCode, flags, timer)
        timer.setEventHandler { [weak self] in guard let self, let p = self.pendingKeyUp, p.timer === timer else { return }; self.flushPendingKeyUpLocked() }
        timer.resume(); actionTrace?.mark("key_up_scheduled"); return true
    }

    private func postKeyboardEvent(keyCode: CGKeyCode, keyDown: Bool, flags: CGEventFlags) -> Bool {
        if let sink = keyEventSink { return sink(keyCode, keyDown, flags) }
        guard let src = CGEventSource(stateID: .hidSystemState), let ev = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: keyDown) else { return false }
        if !flags.isEmpty { ev.flags = flags }; ev.post(tap: .cghidEventTap); return true
    }
    private func postShiftKey(_ keyCode: CGKeyCode) -> Bool {
        guard postKeyboardEvent(keyCode: 56, keyDown: true, flags: []) else { return false }; usleep(6_000)
        guard postKeyboardEvent(keyCode: keyCode, keyDown: true, flags: .maskShift) else { return false }; usleep(10_000)
        guard postKeyboardEvent(keyCode: keyCode, keyDown: false, flags: .maskShift) else { return false }; usleep(6_000)
        return postKeyboardEvent(keyCode: 56, keyDown: false, flags: [])
    }
    private func warpAndMove(to point: CGPoint, source: CGEventSource) -> Bool {
        guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left),
              CGWarpMouseCursorPosition(point) == .success else { return false }
        move.post(tap: .cghidEventTap); return true
    }
    private func handleScrollLocked(payload: [String: Any]) -> ActionOutcome {
        if let err = ensureDouyinFocusedLocked() { return .fail(err) }
        guard let app = douyinRunningApp(), let b = DouyinWindow.onScreen(pid: app.processIdentifier)?.bounds else { return .fail("未找到抖音窗口") }
        let pt = (payload["area"] as? String) == "center" ? CGPoint(x: b.midX, y: b.midY)
            : CGPoint(x: min(b.maxX - 40, max(b.minX + b.width * 0.85, b.maxX - 180)), y: b.minY + b.height * 0.55)
        var dy = parseNumericInt(payload["deltaY"]) ?? parseNumericInt(payload["dy"]) ?? parseNumericInt(payload["delta"]) ?? 0
        if dy == 0, let dir = payload["direction"] as? String { let s = max(1, abs(parseNumericInt(payload["step"]) ?? 120)); dy = dir == "up" ? -s : s }
        guard dy != 0 else { return .success }
        guard let src = CGEventSource(stateID: .hidSystemState), postPixelScroll(deltaY: Int32(max(-2000, min(2000, dy))), at: pt, source: src) else { return .fail("创建滚轮事件失败") }
        return .success
    }
    private func postPixelScroll(deltaY: Int32, at point: CGPoint, source: CGEventSource) -> Bool {
        flushPendingKeyUpLocked()
        guard let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(max(-2000, min(2000, -deltaY))), wheel2: 0, wheel3: 0) else { return false }
        let cursor = CGEvent(source: nil)?.location ?? .zero
        if hypot(cursor.x - point.x, cursor.y - point.y) > 24 && !warpAndMove(to: point, source: source) { return false }
        ev.location = point; ev.post(tap: .cghidEventTap); return true
    }
    private func postMouseClick(at point: CGPoint, app: NSRunningApplication) -> Bool {
        dispatchPrecondition(condition: .onQueue(actionQueue)); flushPendingKeyUpLocked()
        guard let src = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left),
              app.isActive, warpAndMove(to: point, source: src) else { return false }
        down.setIntegerValueField(.mouseEventClickState, value: 1); up.setIntegerValueField(.mouseEventClickState, value: 1)
        Thread.sleep(forTimeInterval: 0.025); guard app.isActive else { return false }
        down.post(tap: .cghidEventTap); Thread.sleep(forTimeInterval: 0.020); up.post(tap: .cghidEventTap); return true
    }

    struct DouyinWindow {
        let bounds: CGRect; let windowsAbove: [CGRect]
        func isVisible(at point: CGPoint) -> Bool { bounds.contains(point) && !windowsAbove.contains { $0.contains(point) } }
        static func onScreen(pid: pid_t, mainFrame: CGRect? = nil) -> Self? {
            (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]).flatMap { main(pid: pid, mainFrame: mainFrame, windows: $0) }
        }
        static func main(pid: pid_t, mainFrame: CGRect? = nil, windows: [[String: Any]]) -> Self? {
            var above: [CGRect] = [], best: Self?, bestScore: CGFloat = 0
            for e in windows {
                guard e[kCGWindowLayer as String] as? Int == 0, let raw = e[kCGWindowBounds as String] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: raw) else { continue }
                guard e[kCGWindowOwnerPID as String] as? pid_t == pid else { above.append(rect); continue }
                let vis = mainFrame?.intersection(rect) ?? rect; guard vis.width >= 120, vis.height >= 120 else { continue }
                let area = vis.width * vis.height, score = mainFrame.map { area / (rect.width * rect.height + $0.width * $0.height - area) } ?? area
                if score > bestScore { bestScore = score; best = Self(bounds: vis, windowsAbove: above) }
            }
            return best
        }
    }

    private func handleAudioAction(_ action: String, payload: [String: Any]) -> ActionOutcome? {
        let change: AudioState.VolumeChange
        switch action {
        case "volume_set":
            guard let level = parseNumericInt(payload["level"]) ?? parseNumericInt(payload["volume"]) else { return .fail("缺少音量 level 参数") }; change = .set(level)
        case "volume_step":
            var d = parseNumericInt(payload["delta"]) ?? parseNumericInt(payload["step"]) ?? 0
            if d == 0, let dir = payload["direction"] as? String { d = dir == "down" ? -6 : 6 }
            guard d != 0 else { return .success }; change = .step(d)
        case "volume_up": change = .step(6)
        case "volume_down": change = .step(-6)
        case "mute_toggle":
            if isDryRunSmokeTest && !usesMockKeys { return .success }
            clearSleepAudioHold()
            guard systemAudio.state().volumeAdjustable else { return .fail("当前 HDMI 输出不支持系统静音，请滑动右侧调节音量") }
            return systemAudio.toggleMute() ? .success : .fail("切换静音失败")
        default: return nil
        }
        if isDryRunSmokeTest && !usesMockKeys { return .success }
        clearSleepAudioHold()
        guard systemAudio.state().volumeAdjustable else {
            let delta = change.fallbackDelta; guard delta != 0 else { return .success }
            return actionQueue.sync {
                if !usesMockKeys, let err = ensureDouyinFocusedLocked() { return .fail(err) }
                flushPendingKeyUpLocked(); releaseSpeedHoldIfNeededLocked()
                let keyCode: CGKeyCode = delta >= 0 ? 24 : 27, steps = max(1, min(5, Int(round(Double(delta.magnitude) / 6.0))))
                for i in 0..<steps { guard postShiftKey(keyCode) else { return .fail("发送抖音音量快捷键失败") }; if i + 1 < steps { usleep(18_000) } }
                return .success
            }
        }
        return systemAudio.apply(change) ? .success : .fail("调节系统音量失败")
    }

    private func parseNumericInt(_ value: Any?) -> Int? {
        (value as? Int) ?? (value as? Double).map { Int(round($0)) } ?? (value as? String).flatMap { Int($0) ?? Double($0).map { Int(round($0)) } }
    }
    private func notifyStateChanged() { stateLock.withLockUnchecked { $0.statusRevision &+= 1 }; onStatusRevisionAdvance?(); notifyDisplayChanged() }
    private func notifyDisplayChanged() { let cb = onStateDidChange; DispatchQueue.main.async { cb?() } }
}

// MARK: - Douyin 8.8.1 Unified Panel Engine (Comments, Series & Feed Probe)

struct CommentNode {
    var role = "AXGroup"; var domID = ""; var classes: [String] = []; var text = ""
    var url: String?; var frame: CGRect?; var children: [CommentNode] = []
    var element: AXUIElement?; var selected: Bool?; var pressable = false
    func matches(_ name: String) -> Bool { domID == name || classes.contains { $0.contains(name) } }
    var isMenuContent: Bool { domID.hasPrefix("tooltip_") || text.trimmed == "..." }
    var isLeaf: Bool { role == "AXStaticText" || role == "AXImage" }
}
enum CommentPanel { case open(CommentNode, CGRect), closed, indeterminate }
enum CommentFailure: String, LocalizedError {
    case timeout = "读取抖音评论超时，请重试", unknown = "无法确认抖音评论区状态，请等页面加载后重试"
    case inactive = "请先把抖音主窗口切到前台", changed = "抖音窗口或评论位置已变化，请刷新后重试"
    case target = "未找到唯一匹配的展开按钮，请刷新评论", input = "未能发送评论操作", unconfirmed = "未能确认评论操作已生效，请刷新评论"
    var errorDescription: String? { rawValue }
    var seriesMessage: String {
        switch self {
        case .timeout: "读取抖音合集超时，请重试"; case .unknown: "无法确认抖音选集状态，请等页面加载后重试"
        case .target: "未找到唯一匹配的分集，请刷新选集"; default: rawValue.replacingOccurrences(of: "评论", with: "选集")
        }
    }
}

struct CommentSelector {
    let id: String?; let details: (author: String, prefix: String, label: String)?
    init?(_ payload: [String: Any]) {
        let f = { (k: String) in (payload[k] as? String)?.trimmed }
        id = f("id"); if payload["id"] != nil && (id ?? "").isEmpty { return nil }
        if id == nil || ["author", "textPrefix", "expandLabel"].contains(where: { payload[$0] != nil }) {
            guard let a = f("author"), !a.isEmpty, let p = f("textPrefix"), id != nil || !p.isEmpty, let l = f("expandLabel"), !l.isEmpty else { return nil }
            details = (a, p, l)
        } else { details = nil }
    }
    private func matchesDetails(_ i: DouyinCommentItem) -> Bool { details.map { i.author == $0.author && i.text.hasPrefix($0.prefix) && i.expandLabel == $0.label } ?? true }
    func matchesIdentity(_ i: DouyinCommentItem) -> Bool { id.map { i.id == $0 } ?? matchesDetails(i) }
    func unique(in items: [DouyinCommentItem]) -> DouyinCommentItem? {
        let m = items.filter(matchesIdentity); return m.count == 1 && m[0].expandLabel != nil && matchesDetails(m[0]) ? m[0] : nil
    }
}

struct SeriesSelector {
    let id: String?; let index: Int?; let title: String?
    init?(_ payload: [String: Any]) {
        id = (payload["id"] as? String)?.trimmed; title = (payload["title"] as? String)?.trimmed; index = payload["index"] as? Int
        if let raw = payload["index"] as? NSNumber, CFGetTypeID(raw) == CFBooleanGetTypeID() { return nil }
        guard payload["id"] == nil || id?.isEmpty == false, payload["title"] == nil || title?.isEmpty == false,
              payload["index"] == nil || (index ?? 0) > 0, id != nil || index != nil || title != nil else { return nil }
    }
    func unique(in eps: [DouyinSeriesEpisode]) -> DouyinSeriesEpisode? {
        let m = eps.filter { (id == nil || $0.id == id) && (index == nil || $0.index == index) && (title == nil || $0.title == title) }
        return m.count == 1 ? m[0] : nil
    }
}

extension DouyinCommentItem {
    func withID(_ newID: String) -> DouyinCommentItem {
        DouyinCommentItem(id: newID, author: author, avatarUrl: avatarUrl, segments: segments, images: images,
                          text: text, meta: meta, likes: likes, tags: tags, expandButton: expandButton, replies: replies)
    }
}

private struct SeriesView {
    var sideWidth: CGFloat = 0; var entry: CommentNode?; var tab: CommentNode?; var list: CommentNode?
    var closeButtons: [CommentNode] = []; var viewport = CGRect.null
    var rowGroupsByIndex: [Int: [CommentNode]] = [:]; var snapshot = DouyinSeriesSnapshot()
    var sideOpen: Bool { sideWidth >= 120 }; var collapsed: Bool { sideWidth <= 10 }; var loaded: Bool { snapshot.open && !snapshot.episodes.isEmpty }
}
protocol SeriesControls {
    func window() throws -> CommentNode
    func press(_ node: CommentNode) throws
    func scroll(_ node: CommentNode, in viewport: CGRect, delta: Int32) throws
}

final class CommentReader {
    let deadline: DispatchTime, deadlineFailure = OSAllocatedUnfairLock(initialState: CommentFailure.timeout)
    private var readDeadline: DispatchTime, remaining: Int; private let limit: Int
    private static let attributes = [kAXRoleAttribute, "AXDOMIdentifier", "AXDOMClassList", kAXPositionAttribute, kAXSizeAttribute,
                                     kAXChildrenAttribute, kAXValueAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXURLAttribute]
    private static let nonContainerRoles: Set<String> = ["AXStaticText", "AXImage", "AXButton", "AXLink", "AXSlider", "AXTextField", "AXTextArea",
                                                         "AXScrollBar", "AXCheckBox", "AXRadioButton", "AXMenu", "AXMenuItem", "AXToolbar"]
    private static let statusTags: Set<String> = ["作者回复过", "作者赞过", "作者觉得很赞", "朋友赞过", "置顶", "热评", "作者喜欢"]
    private static let tagPadding = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·•・‧∙"))
    private static let mediaMarkers = ["aweme_comment", "comment_image", "emoticon", "sticker", "gif"]

    init(deadline: DispatchTime, limit: Int = 4000) { self.deadline = deadline; self.readDeadline = deadline; self.limit = limit; self.remaining = limit }
    var secondsLeft: Double { readDeadline.secondsRemaining }
    func prepare(_ el: AXUIElement) throws { guard readDeadline.prepareAX(el, cap: 0.10) else { throw secondsLeft > 0 ? CommentFailure.unknown : CommentFailure.timeout } }

    func confirm(after initialDelay: TimeInterval, within interval: TimeInterval? = nil, until ready: () throws -> Bool) throws {
        deadlineFailure.withLock { $0 = .unconfirmed }
        if let interval { readDeadline = min(deadline, .now() + interval) }; defer { readDeadline = deadline }
        var delay = initialDelay
        while secondsLeft > 0 {
            Thread.sleep(forTimeInterval: max(0, min(delay, secondsLeft))); guard secondsLeft > 0 else { break }; delay = 0.18
            do { if try ready() { return } } catch CommentFailure.unknown, CommentFailure.timeout { continue }
        }
        throw CommentFailure.unconfirmed
    }

    /// Converts `.attributeUnsupported` / `.noValue` `AXValue(.axError)` slots to `nil`; throws on real AX errors.
    static func filterBatchValues(_ rawValues: [Any]) throws -> [Any?] {
        try rawValues.map { raw in
            guard CFGetTypeID(raw as CFTypeRef) == AXValueGetTypeID() else { return raw }
            let val = raw as! AXValue; guard AXValueGetType(val) == .axError else { return raw }
            var err = AXError.success
            if AXValueGetValue(val, .axError, &err), err != .attributeUnsupported && err != .noValue { throw CommentFailure.unknown }
            return nil
        }
    }
    private static func copyBatch(_ names: [String], of el: AXUIElement) throws -> [Any?] {
        var output: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(el, names as CFArray, .init(rawValue: 0), &output) == .success,
              let raw = output as? [Any], raw.count == names.count else { throw CommentFailure.unknown }
        return try filterBatchValues(raw)
    }
    static func batchValues(_ names: [String], of el: AXUIElement, until d: DispatchTime? = nil, cap: TimeInterval = 0.15) -> [Any?]? {
        guard d?.prepareAX(el, cap: cap) != false, let vals = try? copyBatch(names, of: el), DispatchTime.now() < (d ?? .distantFuture) else { return nil }
        return vals
    }
    func values(_ names: [String], of el: AXUIElement) throws -> [Any?] {
        try prepare(el); let vals = try Self.copyBatch(names, of: el); guard secondsLeft > 0 else { throw CommentFailure.timeout }; return vals
    }

    func allowsFeedbackHit(_ node: CommentNode, depth: Int, at point: CGPoint, target: CommentNode) throws -> Bool {
        guard depth <= 2, node.matches("fullscreen_capture_feedback") else { return false }
        return try read(target).frame?.contains(point) == true
    }
    func verifyHit(at point: CGPoint, inside target: AXUIElement, app: AXUIElement, window: DouyinController.DouyinWindow) throws {
        guard window.isVisible(at: point) else { throw CommentFailure.changed }
        try prepare(app); var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, var el = hit else { throw CommentFailure.changed }
        for depth in 0..<20 {
            if CFEqual(el, target) { return }
            let a = try values([kAXParentAttribute, "AXDOMIdentifier", "AXDOMClassList"], of: el)
            if try allowsFeedbackHit(CommentNode(domID: a[1] as? String ?? "", classes: a[2] as? [String] ?? []), depth: depth, at: point, target: CommentNode(element: target)) { return }
            guard let parent = decodeAXElement(a[0]) else { break }; el = parent
        }
        throw CommentFailure.changed
    }

    func read(_ ref: CommentNode) throws -> CommentNode {
        guard remaining > 0, secondsLeft > 0 else { throw CommentFailure.timeout }; remaining -= 1
        guard let el = ref.element else { return ref }
        let v = try values(Self.attributes, of: el); guard let role = v[0] as? String else { throw CommentFailure.unknown }
        let labels: [Any?] = switch role { case "AXButton", "AXRadioButton": [v[8], v[7], v[6]]; case "AXLink", "AXImage": [v[7], v[8], v[6]]; default: [v[6], v[7], v[8]] }
        let text = labels.compactMap { $0 as? String }.first { !$0.isEmpty } ?? ""
        let sel = role == "AXRadioButton" ? (v[6] as? NSNumber)?.intValue == 1 || v[6] as? String == "1" : nil
        return CommentNode(role: role, domID: v[1] as? String ?? "", classes: v[2] as? [String] ?? [], text: text, url: decodeAXURL(v[9]),
                           frame: decodeAXRect(pos: v[3], size: v[4]), children: (v[5] as? [AXUIElement] ?? []).map { CommentNode(element: $0) }, element: el, selected: sel)
    }
    func supportsPress(_ node: CommentNode) throws -> Bool {
        guard let el = node.element else { return node.pressable }; try prepare(el); var names: CFArray?
        return AXUIElementCopyActionNames(el, &names) == .success && (names as? [String])?.contains(kAXPressAction) == true
    }

    private enum WalkStep { case descend, prune, stop }
    private func walkWindow(_ window: CommentNode, skipInfoWrap: Bool = false, onNode: (CommentNode, Bool, CGRect) throws -> WalkStep) throws -> Bool {
        guard let bounds = window.frame, bounds.width >= 120, bounds.height >= 120 else { throw CommentFailure.unknown }
        var queue = window.children.map { ($0, false) }, i = 0, pageReady = false
        while i < queue.count {
            guard i < 600 else { throw CommentFailure.timeout }
            let (ref, wasInPage) = queue[i]; i += 1; let node = try read(ref)
            if node.matches("videoSideBar") || node.matches("douyin-navigation") || (skipInfoWrap && node.matches("video-info-wrap")) { continue }
            let vis = node.frame?.intersection(bounds) ?? .null; var inPage = wasInPage
            if node.role == "AXWebArea" {
                guard DouyinController.classifyFeedState(urlString: node.url) != .unknown, vis.width >= 120, vis.height >= 120, !node.children.isEmpty else { continue }
                pageReady = true; inPage = true
            }
            if let r = node.frame, !r.isEmpty, vis.isEmpty { continue }
            switch try onNode(node, inPage, vis) {
            case .stop: return true; case .prune: continue
            case .descend: if !Self.nonContainerRoles.contains(node.role) { queue.append(contentsOf: node.children.map { ($0, inPage) }) }
            }
        }
        return pageReady
    }

    /// Unified single-pass window scanner serving both `probeFeed` and `seriesView`.
    private func scanPlayersAndSide(in window: CommentNode, inspectSide: Bool, needPlayers: Bool) throws -> (url: String?, hasSlideList: Bool, foundPage: Bool, players: [CommentNode], side: CommentNode?) {
        var pageURL: String?, hasSlideList = false, players: [CommentNode] = [], side: CommentNode?, openSide: CommentNode?, largest: CGFloat = 0
        let found = try walkWindow(window, skipInfoWrap: true) { node, inPage, vis in
            if node.role == "AXWebArea" {
                if pageURL == nil { pageURL = node.url }
                return !inspectSide && !needPlayers && DouyinController.classifyFeedState(urlString: node.url) == .recommend ? .stop : .descend
            }
            guard inPage else { return .descend }
            if !inspectSide && (node.domID == "slidelist" || node.domID == "recommend-slidelist") { hasSlideList = true; return needPlayers ? .descend : .stop }
            if node.matches("videoSideCard") || node.matches("relatedVideoCard") {
                guard inspectSide else { return .prune }
                guard let r = node.frame else { throw CommentFailure.unknown }
                if vis.width >= 120 && vis.height >= 120 { var n = node; n.frame = vis; openSide = n; return .stop }
                if r.width > 10 && r.width < 120 && vis.height >= 120 { side = node }
                return .prune
            }
            if needPlayers && (node.domID == "sliderVideo" || node.classes.contains("sliderVideo")) {
                guard vis.width >= 120, vis.height >= 120 else { return .prune }
                let area = vis.width * vis.height
                if area >= largest { if area > largest { players.removeAll(); largest = area }; var n = node; n.frame = vis; players.append(n) }
                return inspectSide ? .descend : .prune
            }
            return .descend
        }
        return (pageURL, hasSlideList, found || openSide != nil, openSide != nil ? [] : players, openSide ?? side)
    }

    func probeFeed(in window: CommentNode, includeSeries: Bool) throws -> (state: DouyinFeedState, foundWebArea: Bool, seriesTitle: String?) {
        let s = try scanPlayersAndSide(in: window, inspectSide: false, needPlayers: includeSeries)
        return (DouyinController.classifyFeedState(urlString: s.url, hasSlideList: s.hasSlideList), s.foundPage, includeSeries ? (try? seriesEntry(in: s.players)?.0) : nil)
    }

    func locate(in loadWindow: @autoclosure () throws -> CommentNode) rethrows -> CommentPanel {
        remaining = limit; let window = try loadWindow(); var found: (CommentNode, CGRect)?, unresolved = false
        do {
            let ready = try walkWindow(window) { node, inPage, vis in
                let isPanel = node.matches("merge-all-comment-container")
                if inPage && (isPanel || node.matches("videoSideCard") || node.matches("relatedVideoCard")) {
                    guard node.frame != nil else { throw CommentFailure.unknown }
                    guard vis.width >= 120, vis.height >= 120 else { return .prune }
                    if isPanel { found = (node, vis); return .stop }; unresolved = true
                }
                return .descend
            }
            if let found { return .open(found.0, found.1) }
            return ready && !unresolved && remaining > 0 && secondsLeft > 0 ? .closed : .indeterminate
        } catch { return .indeterminate }
    }

    private func section(_ root: CommentNode, stopAt boundary: (CommentNode) -> Bool = { _ in false }) throws -> [CommentNode] {
        var result: [CommentNode] = [], stack = [root]
        while let n = stack.popLast() { if !n.isMenuContent { result.append(n); if !boundary(n) && !n.isLeaf { stack.append(contentsOf: try n.children.reversed().map(read)) } } }
        return result
    }
    private func staticText(_ nodes: [CommentNode]) -> String { nodes.filter { $0.role == "AXStaticText" }.map(\.text).joined().trimmed }
    private func tagText(_ node: CommentNode) throws -> String { (staticText(try section(node)).nilIfEmpty ?? node.text).trimmingCharacters(in: Self.tagPadding) }

    private func bodyLeaves(_ node: CommentNode, tags: inout [String]) throws -> [CommentNode] {
        if node.isMenuContent { return [] }
        if node.matches("comment-item-tag") { let t = try tagText(node); if !t.isEmpty { tags.append(t) }; return [] }
        let before = tags.count, leaves = node.isLeaf ? [node] : try node.children.flatMap { try bodyLeaves(read($0), tags: &tags) }
        guard !leaves.contains(where: { $0.role == "AXImage" }) else { return leaves }
        let tag = (node.children.isEmpty ? node.text : staticText(leaves)).trimmingCharacters(in: Self.tagPadding)
        if tags.count > before && tag.isEmpty { return [] }
        guard Self.statusTags.contains(tag) else { return leaves }
        tags.append(tag); return []
    }

    private func body(in blocks: ArraySlice<CommentNode>) throws -> ([DouyinCommentSegment], [DouyinCommentImage], [String]) {
        let dim = { (v: CGFloat?) in v.flatMap { Int(exactly: $0.rounded()) }.flatMap { $0 > 0 ? $0 : nil } }
        var segs: [DouyinCommentSegment] = [], imgs: [DouyinCommentImage] = [], tags: [String] = [], seen = Set<String>()
        for block in blocks {
            let leaves = try bodyLeaves(block, tags: &tags), hasText = leaves.contains { $0.role == "AXStaticText" }
            for leaf in leaves {
                if leaf.role == "AXStaticText" { segs.append(.text(leaf.text)); continue }
                guard leaf.role == "AXImage" else { continue }
                let label = leaf.text.trimmed, lower = label.lowercased()
                let pathLabel = lower.hasPrefix("/") || lower.hasPrefix("http://") || lower.hasPrefix("https://"), alt = label.isEmpty || pathLabel ? "评论图片" : label
                guard let url = leaf.url?.trimmed, isHTTPURL(url), let parsed = URL(string: url) else { segs.append(.text(alt)); continue }
                let large = leaf.frame.map { $0.width >= 38 || $0.height >= 38 } ?? false, lowerURL = url.lowercased()
                let namedEmoji = alt != "[图片]" && alt.wholeMatch(of: #/\[[^\[\]]+\]/#) != nil
                if large || pathLabel || parsed.pathExtension.lowercased() == "gif" || lowerURL.contains("animated") || (!namedEmoji && (!hasText || Self.mediaMarkers.contains { lowerURL.contains($0) })) {
                    guard seen.insert(url).inserted else { continue }
                    let f = large ? leaf.frame : nil; imgs.append(DouyinCommentImage(url: url, alt: alt, width: dim(f?.width), height: dim(f?.height)))
                } else { segs.append(.emoji(alt: alt, url: url)) }
            }
        }
        return (segs, imgs, tags)
    }

    func expandButton(_ node: CommentNode) throws -> CommentExpandButton? {
        guard node.role == "AXButton", node.matches("comment-reply-expand-btn") else { return nil }
        let words = try section(node).filter { $0.role == "AXStaticText" }, label = node.text.trimmed.nilIfEmpty ?? staticText(words)
        guard label.contains("展开"), !label.contains("收起") else { return nil }
        return CommentExpandButton(element: node.element, label: label, frame: node.frame, textFrames: words.compactMap(\.frame))
    }

    func snapshot(panel: CommentNode, viewport: CGRect, seeking selector: CommentSelector? = nil) throws -> DouyinCommentsSnapshot {
        let header = try section(panel) { $0.matches("comment-mainContent") }
        let match = staticText(header).replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression).firstMatch(of: #/全部评论[（(]?([\d.]+[万千wWkK]?\+?)|([\d.]+[万千wWkK]?\+?)条评论/#)
        let total = (match?.1 ?? match?.2).map(String.init)
        guard let list = header.first(where: { $0.matches("comment-mainContent") }) else { return DouyinCommentsSnapshot(open: true, totalText: total) }
        return DouyinCommentsSnapshot(open: true, totalText: total, comments: try rows(in: listEntries(list), viewport: viewport, parentID: nil, seeking: selector))
    }
    private func listEntries(_ list: CommentNode) throws -> [CommentNode] {
        try list.children.flatMap { let e = try read($0); return (e.role == "AXList" || e.classes.contains("comment-list")) ? try e.children.map(read) : [e] }
    }

    /// Strips rotating CDN hosts, query tokens, and `~tplv-...` resize templates from an avatar URL so two same-name users
    /// (e.g. `momo`) with distinct avatars hash differently while one user's ID stays stable across refreshes.
    static func stableAvatarKey(_ rawURL: String?) -> String? {
        guard let raw = rawURL?.trimmed.nilIfEmpty else { return nil }
        let path = (URLComponents(string: raw)?.path.nilIfEmpty ?? URL(string: raw)?.path.nilIfEmpty ?? raw).trimmed
        guard !path.isEmpty else { return nil }
        if let tilde = path.range(of: "~tplv-") { return String(path[..<tilde.lowerBound]) }
        return path
    }

    private static func disambiguateDuplicateCommentIDs(_ items: [DouyinCommentItem]) -> [DouyinCommentItem] {
        var counts: [String: Int] = [:]
        return items.map { item in
            let next = (counts[item.id] ?? 0) + 1
            counts[item.id] = next
            return next == 1 ? item : item.withID("\(item.id)_\(next)")
        }
    }

    private func rows(in entries: [CommentNode], viewport: CGRect, parentID: String?, seeking selector: CommentSelector? = nil) throws -> [DouyinCommentItem] {
        let ordered = entries.filter { $0.role == "AXGroup" || $0.role == "AXListItem" }.sorted { ($0.frame?.minY ?? .infinity) < ($1.frame?.minY ?? .infinity) }
        let visible = ordered.indices.filter { ordered[$0].frame?.intersection(viewport).isEmpty == false }
        var byIndex: [Int: DouyinCommentItem] = [:], scanned = Set(visible)
        for idx in visible {
            if let item = try parseRow(ordered[idx], viewport: viewport, parentID: parentID) { byIndex[idx] = item }
        }
        if remaining > 64, secondsLeft > 0.12, let after = ordered.firstIndex(where: { ($0.frame?.minY ?? .infinity) >= viewport.maxY }), !scanned.contains(after) {
            if let item = try? parseRow(ordered[after], viewport: viewport, parentID: parentID) { byIndex[after] = item; scanned.insert(after) }
        }
        if remaining > 64, secondsLeft > 0.12, let before = ordered.lastIndex(where: { ($0.frame?.maxY ?? .infinity) <= viewport.minY }), !scanned.contains(before) {
            if let item = try? parseRow(ordered[before], viewport: viewport, parentID: parentID) { byIndex[before] = item; scanned.insert(before) }
        }
        func orderedItems() -> [DouyinCommentItem] {
            Self.disambiguateDuplicateCommentIDs(byIndex.keys.sorted().compactMap { byIndex[$0] })
        }
        var resolved = orderedItems()
        if let selector, !resolved.contains(where: selector.matchesIdentity) {
            for idx in ordered.indices where !scanned.contains(idx) {
                scanned.insert(idx)
                guard let item = try parseRow(ordered[idx], viewport: viewport, parentID: parentID, seeking: selector) else { continue }
                byIndex[idx] = item
                let candidate = orderedItems()
                if candidate.contains(where: selector.matchesIdentity) { resolved = candidate; break }
            }
        }
        return resolved
    }

    private func parseRow(_ row: CommentNode, viewport: CGRect, parentID: String?, seeking selector: CommentSelector? = nil) throws -> DouyinCommentItem? {
        let parts = try row.children.map(read); guard parts.count >= 2 else { return nil }
        let avatar = try section(parts[0]), content = try parts[1].children.map(read); guard content.count >= 4 else { return nil }
        let name = try section(content[0]) { $0.matches("comment-item-tag") }; guard let link = name.first(where: { $0.role == "AXLink" }) else { return nil }
        let nameTags = try name.filter { $0.matches("comment-item-tag") }.map(tagText).filter { !$0.isEmpty }
        let nick = staticText(name.filter { !$0.matches("comment-item-tag") }), desc = link.text.trimmed
        let bare = (avatar.first { $0.role == "AXLink" }?.text).flatMap { $0.hasSuffix("头像") ? String($0.dropLast(2)) : nil }
        let author = nick.nilIfEmpty ?? ((bare != nil && desc == bare! + nameTags.joined()) ? bare! : desc)
        guard !author.isEmpty, selector?.details?.author == nil || selector?.details?.author == author else { return nil }

        let (segs, imgs, extraTags) = try body(in: content.dropFirst().dropLast(2))
        var seenTags = Set<String>(); let tags = (nameTags + extraTags).filter { seenTags.insert($0).inserted }
        let text = segs.map(\.plainText).joined().trimmed; guard !text.isEmpty || !imgs.isEmpty else { return nil }
        let avatarUrl = avatar.first { $0.role == "AXImage" }?.url
        let idParts = [parentID, author, Self.stableAvatarKey(avatarUrl), text].compactMap { $0 } + (text.isEmpty ? imgs.map(\.url) : [])
        let baseID = stableID(prefix: "c", parts: idParts)
        if let wantedID = selector?.id {
            guard wantedID == baseID || wantedID.hasPrefix(baseID + "_") else { return nil }
        }

        let meta = staticText(try section(content[content.count - 2]))
        let likes = try section(content[content.count - 1]).map(\.text).first { $0.wholeMatch(of: #/[1-9]\d*(?:\.\d+)?[万千wWkK]?\+?/#) != nil } ?? ""
        var button: CommentExpandButton?, replies: [DouyinCommentItem] = []
        if parentID == nil {
            let controlsUnder = { (n: CommentNode) throws in try self.section(n) { $0.role == "AXButton" || $0.matches("replyContainer") } }
            var controls = try parts.dropFirst(2).flatMap(controlsUnder)
            if let box = controls.first(where: { $0.matches("replyContainer") }) {
                var replyRows: [CommentNode] = []
                for e in try listEntries(box) {
                    if (e.role == "AXGroup" || e.role == "AXListItem"), e.children.count >= 2, try read(e.children[1]).children.count >= 4 { replyRows.append(e) }
                    else { controls += try controlsUnder(e) }
                }
                replies = try rows(in: replyRows, viewport: viewport, parentID: baseID)
            }
            let buttons = try controls.compactMap(expandButton); if buttons.count == 1 { button = buttons[0] }
        }
        return DouyinCommentItem(id: baseID, author: author, avatarUrl: avatarUrl,
                                 segments: segs, images: imgs, text: text, meta: meta, likes: likes, tags: tags, expandButton: button, replies: replies)
    }

    // MARK: Series Parsing & Actions

    private static let chineseDigits: [Character: Int] = [
        "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
    ]
    private static let chineseUnits: [Character: Int] = ["十": 10, "百": 100, "千": 1000]

    static func parseChineseNumber(_ raw: String) -> Int? {
        if let n = Int(raw), n > 0 { return n }
        var total = 0, current = 0, sawAny = false
        for ch in raw {
            if let digit = chineseDigits[ch] {
                current = digit; sawAny = true
            } else if let unit = chineseUnits[ch] {
                total += (current == 0 ? 1 : current) * unit
                current = 0; sawAny = true
            } else { return nil }
        }
        let value = total + current
        return sawAny && value > 0 ? value : nil
    }

    static func parseExplicitEpisodeNumber(_ rawTitle: String, maxAllowed: Int = 5000) -> Int? {
        let title = rawTitle.trimmed
        guard !title.isEmpty else { return nil }
        let check: (Int?) -> Int? = { n in
            guard let n, (1...maxAllowed).contains(n) else { return nil }
            return n
        }
        if let m = title.firstMatch(of: #/第\s*([0-9]{1,4}|[零〇一二两三四五六七八九十百千]{1,8})\s*[集话期回章讲]/#) {
            return check(parseChineseNumber(String(m.1)))
        }
        if let m = title.firstMatch(of: #/^(?:EP|Ep|ep)\.?\s*0*([1-9][0-9]{0,3})(?:\b|\s|$|[:：·_-])/#) {
            return check(Int(m.1))
        }
        if let m = title.wholeMatch(of: #/0*([1-9][0-9]{0,3})\s*集?/#) {
            return check(Int(m.1))
        }
        return nil
    }

    private static func seriesName(_ text: String) -> String? {
        let v = text.trimmed; return ["合集：", "合集:", "合集·"].first(where: v.hasPrefix).flatMap { String(v.dropFirst($0.count)).trimmed.nilIfEmpty }
    }
    private func seriesEntry(in players: [CommentNode]) throws -> (String, CommentNode)? {
        var queue = players.map { ($0, $0.frame ?? .null, false) }, i = 0
        while i < queue.count {
            let (parent, vp, inInfo) = queue[i]; i += 1
            for ref in parent.children {
                let n = try read(ref)
                if inInfo && n.role == "AXStaticText", let name = Self.seriesName(n.text),
                   visibleIntersection(n.frame, in: vp, minSide: 10) != nil, parent.role == "AXGroup", try supportsPress(parent) { return (name, parent) }
                if n.role == "AXGroup" && !n.matches("videoSideCard") && !n.matches("videoSideBar") && !n.matches("sliderVideo") {
                    queue.append((n, vp, inInfo || n.matches("video-info-wrap")))
                }
            }
        }
        return nil
    }
    func visibleSeriesTitle(in window: CommentNode) throws -> String? { try probeFeed(in: window, includeSeries: true).seriesTitle }

    private struct RawSeriesRow {
        let slot: Int; let title: String; let duration: String; let coverUrl: String?; let playing: Bool; let groups: [CommentNode]
    }

    private func parseSeriesRow(_ row: CommentNode, slot: Int) throws -> RawSeriesRow {
        let parts = try section(row), img = parts.first { $0.role == "AXImage" }, hdg = parts.first { $0.role == "AXHeading" }
        guard let title = [hdg?.text, img?.text].compactMap({ $0?.trimmed.nilIfEmpty }).first else { throw CommentFailure.unknown }
        let labels = parts.filter { $0.role == "AXStaticText" }.map { $0.text.trimmed }
        let playing = parts.contains { $0.classes.contains("video-playing-item") } || labels.contains("播放中")
        let dur = labels.first { $0.wholeMatch(of: #/(?:\d+:)?\d{1,3}:[0-5]\d/#) != nil } ?? ""
        return RawSeriesRow(slot: slot, title: title, duration: dur, coverUrl: img?.url.flatMap { isHTTPURL($0) ? $0 : nil },
                            playing: playing, groups: parts.dropFirst().filter { $0.role == "AXGroup" })
    }

    /// Reads only the visible + buffer window of episodes on long (100+ episode) series lists using `O(log N)` frame probing,
    /// and anchors episode numbers from explicit titles + DOM slot offsets so virtualized lists never shift episode indices.
    private func collectWindowedSeriesRows(in list: CommentNode, viewport: CGRect, totalCap: Int,
                                           needPlaying: Bool, seeking: SeriesSelector?) throws -> ([DouyinSeriesEpisode], [Int: [CommentNode]]) {
        let directKids = list.children
        var candidateSlots: [(slot: Int, node: CommentNode)] = []
        var totalSlots = directKids.count
        var cachedOuter: [Int: CommentNode] = [:]

        func outerKid(_ idx: Int) throws -> CommentNode {
            if let hit = cachedOuter[idx] { return hit }
            let n = try read(directKids[idx]); cachedOuter[idx] = n; return n
        }

        var usedBinaryWindow = false
        if directKids.count > 28 && !viewport.isEmpty {
            let first = try outerKid(0), mid = try outerKid(directKids.count / 2)
            if first.matches("related-list-item-in-small-card"), mid.matches("related-list-item-in-small-card"),
               let f0 = first.frame, let fm = mid.frame, f0.minY <= fm.minY {
                usedBinaryWindow = true
                let topCut = viewport.minY - max(160, viewport.height * 0.35)
                let botCut = viewport.maxY + max(240, viewport.height * 0.50)
                var lo = 0, hi = directKids.count - 1
                while lo < hi {
                    let m = (lo + hi) / 2
                    if let rf = try outerKid(m).frame, rf.maxY < topCut { lo = m + 1 } else { hi = m }
                }
                let start = max(0, lo - 4)
                var idx = start
                while idx < directKids.count && candidateSlots.count < 28 {
                    let node = try outerKid(idx)
                    if node.matches("related-list-item-in-small-card") {
                        candidateSlots.append((idx, node))
                        if let rf = node.frame, rf.minY > botCut && candidateSlots.count >= 8 { break }
                    }
                    idx += 1
                }
            }
        }

        var allRows: [CommentNode] = []
        if !usedBinaryWindow {
            allRows = try section(list, stopAt: { $0.matches("related-list-item-in-small-card") }).filter { $0.matches("related-list-item-in-small-card") }
            totalSlots = allRows.count
            if allRows.count > 28 && !viewport.isEmpty, allRows.first?.frame != nil {
                let expanded = viewport.insetBy(dx: 0, dy: -max(200, viewport.height * 0.45))
                let visIndices = allRows.indices.filter { allRows[$0].frame?.intersects(expanded) == true }
                if !visIndices.isEmpty {
                    let lo = max(0, visIndices.first! - 3), hi = min(allRows.count - 1, visIndices.last! + 3)
                    candidateSlots = (lo...hi).map { ($0, allRows[$0]) }
                }
            }
            if candidateSlots.isEmpty {
                candidateSlots = allRows.enumerated().map { ($0.offset, $0.element) }
            }
        }

        var parsedBySlot: [Int: RawSeriesRow] = [:]
        for (slot, node) in candidateSlots {
            parsedBySlot[slot] = try parseSeriesRow(node, slot: slot)
        }

        func fetchSlot(_ slot: Int) throws -> RawSeriesRow? {
            guard (0..<totalSlots).contains(slot) else { return nil }
            if let existing = parsedBySlot[slot] { return existing }
            let node: CommentNode
            if usedBinaryWindow {
                node = try outerKid(slot)
                guard node.matches("related-list-item-in-small-card") else { return nil }
            } else {
                node = allRows[slot]
            }
            let row = try parseSeriesRow(node, slot: slot)
            parsedBySlot[slot] = row; return row
        }

        let allowedMax = max(totalCap, totalSlots, 2000)
        func currentAnchorOffset() -> Int {
            var offsetVotes: [Int: Int] = [:]
            for r in parsedBySlot.values {
                if let exp = Self.parseExplicitEpisodeNumber(r.title, maxAllowed: allowedMax) {
                    offsetVotes[exp - (r.slot + 1), default: 0] += 1
                }
            }
            return offsetVotes.max(by: { $0.value == $1.value ? abs($0.key) > abs($1.key) : $0.value < $1.value })?.key ?? 0
        }

        if let wantedIdx = seeking?.index {
            let approxSlot = wantedIdx - 1 - currentAnchorOffset()
            for s in max(0, approxSlot - 2)...min(max(0, totalSlots - 1), approxSlot + 2) where totalSlots > 0 && remaining > 48 {
                _ = try? fetchSlot(s)
            }
        }
        if needPlaying && !parsedBySlot.values.contains(where: \.playing) && parsedBySlot.count < totalSlots {
            let center = candidateSlots.first?.slot ?? 0
            for radius in 1...totalSlots where remaining > 56 && secondsLeft > 0.12 {
                var hit = false
                for s in [center - radius, center + radius] where (0..<totalSlots).contains(s) && parsedBySlot[s] == nil {
                    if let r = try? fetchSlot(s), r.playing {
                        if s + 1 < totalSlots { _ = try? fetchSlot(s + 1) }
                        hit = true
                        break
                    }
                }
                if hit { break }
            }
        }
        if needPlaying, let playingSlot = parsedBySlot.values.first(where: \.playing)?.slot,
           playingSlot + 1 < totalSlots, parsedBySlot[playingSlot + 1] == nil, remaining > 16 {
            _ = try? fetchSlot(playingSlot + 1)
        }
        if let seeking, seeking.index == nil, parsedBySlot.count < totalSlots {
            for s in 0..<totalSlots where parsedBySlot[s] == nil && remaining > 56 && secondsLeft > 0.12 {
                if let r = try? fetchSlot(s), let t = seeking.title, r.title == t { break }
            }
        }

        let sortedRaw = parsedBySlot.keys.sorted().compactMap { parsedBySlot[$0] }
        let anchorOffset = currentAnchorOffset()
        var episodes: [DouyinSeriesEpisode] = []
        var groupsByIndex: [Int: [CommentNode]] = [:]
        var usedIndices = Set<Int>()
        for raw in sortedRaw {
            let fallbackIdx = max(1, (raw.slot + 1) + anchorOffset)
            let explicit = Self.parseExplicitEpisodeNumber(raw.title, maxAllowed: allowedMax)
            let chosen: Int
            if let explicit, !usedIndices.contains(explicit), abs(explicit - fallbackIdx) <= max(4, totalSlots) {
                chosen = explicit
            } else if !usedIndices.contains(fallbackIdx) {
                chosen = fallbackIdx
            } else {
                chosen = (episodes.last?.index ?? 0) + 1
            }
            usedIndices.insert(chosen)
            episodes.append(DouyinSeriesEpisode(index: chosen, title: raw.title, duration: raw.duration,
                                                coverUrl: raw.coverUrl, playing: raw.playing))
            groupsByIndex[chosen] = raw.groups
        }
        return (episodes, groupsByIndex)
    }

    fileprivate func seriesView(in loadWindow: @autoclosure () throws -> CommentNode, includeRows: Bool = true,
                                needPlaying: Bool = false, seeking: SeriesSelector? = nil) throws -> SeriesView {
        remaining = limit; let scan = try scanPlayersAndSide(in: loadWindow(), inspectSide: true, needPlayers: true)
        guard scan.foundPage else { throw CommentFailure.unknown }
        var view = SeriesView()
        guard let card = scan.side, let bounds = card.frame else {
            if includeRows, let (name, btn) = try seriesEntry(in: scan.players) { view.snapshot.title = name; view.entry = btn }
            return view
        }
        view.sideWidth = bounds.width; guard view.sideOpen else { return view }
        let header = try section(card) { $0.role == "AXList" || $0.matches("merge-all-comment-container") }
        view.tab = header.first { $0.role == "AXRadioButton" && $0.text == "合集" }
        view.snapshot.title = header.lazy.filter { $0.role == "AXLink" || $0.role == "AXStaticText" }.compactMap { Self.seriesName($0.text) }.first
        guard !header.contains(where: { $0.matches("merge-all-comment-container") }), view.tab?.selected ?? (view.snapshot.title != nil) else { return view }
        view.snapshot.open = true; let corner = CGPoint(x: bounds.maxX, y: bounds.minY)
        view.closeButtons = header.compactMap { n -> (CommentNode, CGFloat)? in
            guard (n.role == "AXImage" || n.role == "AXButton"), let r = n.frame, (18...50).contains(r.width), (18...50).contains(r.height),
                  (0...56).contains(corner.x - r.midX), (0...56).contains(r.midY - corner.y) else { return nil }
            return (n, hypot(corner.x - r.midX, r.midY - corner.y))
        }.sorted { $0.1 < $1.1 }.map(\.0)
        view.snapshot.totalText = staticText(header).filter { !$0.isWhitespace }.firstMatch(of: #/(?:更新至第|共)\d+集/#).map { String($0.output) }
        guard includeRows, let list = header.first(where: { $0.role == "AXList" }) else { return view }
        view.list = list; view.viewport = list.frame?.intersection(bounds) ?? .null
        let (episodes, groupsByIndex) = try collectWindowedSeriesRows(
            in: list, viewport: view.viewport, totalCap: view.snapshot.totalCount ?? 0,
            needPlaying: needPlaying, seeking: seeking
        )
        view.snapshot.episodes = episodes
        view.rowGroupsByIndex = groupsByIndex
        return view
    }

    func performSeriesAction(_ action: SeriesAction?, selector: SeriesSelector?, controls: SeriesControls, result: inout DouyinSeriesSnapshot) throws {
        let wantsPlaying = action == .next
        var view = try seriesView(in: controls.window(), includeRows: action != .close, needPlaying: wantsPlaying, seeking: selector)
        result = view.snapshot
        guard let action else { return }
        func refresh() throws {
            view = try seriesView(in: controls.window(), includeRows: action != .close, needPlaying: wantsPlaying, seeking: selector)
            result = view.snapshot
        }
        if !view.sideOpen && !view.collapsed { try confirm(after: 0.08) { try refresh(); return view.sideOpen || view.collapsed } }
        func close() throws {
            guard view.snapshot.open else { return }
            guard let btn = try view.closeButtons.first(where: supportsPress) else { result.error = "未找到选集面板的关闭按钮"; return }
            try controls.press(btn); try confirm(after: 0.10) { try self.seriesView(in: controls.window(), includeRows: false).collapsed }; result.open = false
        }
        if action == .close { try close(); return }
        if action == .more && !view.snapshot.open { result.error = "请先打开选集"; return }
        let autoClose = action == .next && !view.sideOpen
        if !view.snapshot.open {
            guard let btn = view.sideOpen ? view.tab : view.entry else { result.error = "当前视频没有合集"; return }
            guard try supportsPress(btn) else { throw CommentFailure.input }; try controls.press(btn)
        }
        if !view.loaded || (action == .next && result.currentIndex == nil) {
            try confirm(after: 0.12) { try refresh(); return view.loaded && (action != .next || result.currentIndex != nil) }
        }
        if action == .open { return }
        let title = result.title
        func refreshList() throws -> Bool { try refresh(); if let title, let cur = result.title, title != cur { throw CommentFailure.changed }; return view.loaded }
        func scrollList(_ delta: Int32, settleMs: Int, verify: () throws -> Bool) throws {
            guard let list = view.list, !view.viewport.isEmpty else { throw CommentFailure.changed }
            try controls.scroll(list, in: view.viewport, delta: delta); let settled = DispatchTime.now() + .milliseconds(settleMs)
            try confirm(after: 0.30) { guard try refreshList() else { return false }; return try verify() || DispatchTime.now() >= settled }
        }
        if action == .more {
            let prevCount = result.episodes.count, prevMax = result.episodes.map(\.index).max() ?? 0, total = result.totalCount
            try scrollList(600, settleMs: 900) {
                let curMax = result.episodes.map(\.index).max() ?? 0
                return curMax > prevMax || result.episodes.count > prevCount || total == curMax
            }
            return
        }
        let target: DouyinSeriesEpisode
        if action == .next {
            guard let cur = result.currentIndex, let playingEp = result.episodes.first(where: { $0.index == cur }) else { throw CommentFailure.unknown }
            if result.episodes.first(where: { $0.index == cur + 1 }) == nil {
                let playingID = playingEp.id, total = result.totalCount
                try scrollList(320, settleMs: 850) {
                    if let marked = result.currentIndex {
                        guard marked == cur, result.episodes.first(where: { $0.index == marked })?.id == playingID else { throw CommentFailure.changed }
                    }
                    return result.episodes.contains(where: { $0.index == cur + 1 }) || (result.totalCount ?? total) == cur
                }
                guard let loadedNext = result.episodes.first(where: { $0.index == cur + 1 }) else {
                    if autoClose { try close() }
                    if result.error == nil { result.error = "已是合集最新一集" }
                    return
                }
                target = loadedNext
            } else {
                target = result.episodes.first(where: { $0.index == cur + 1 })!
            }
        } else {
            if selector?.unique(in: result.episodes) == nil, let wantedIdx = selector?.index {
                for _ in 0..<4 where selector?.unique(in: result.episodes) == nil && secondsLeft > 0.45 {
                    let minIdx = result.episodes.map(\.index).min() ?? 1, maxIdx = result.episodes.map(\.index).max() ?? 1
                    guard wantedIdx < minIdx || wantedIdx > maxIdx else { break }
                    if let total = result.totalCount, wantedIdx > total { break }
                    let delta: Int32 = wantedIdx > maxIdx ? 720 : -720
                    try scrollList(delta, settleMs: 650) {
                        selector?.unique(in: result.episodes) != nil ||
                            (delta > 0 ? (result.episodes.map(\.index).max() ?? 0) > maxIdx : (result.episodes.map(\.index).min() ?? Int.max) < minIdx)
                    }
                }
            }
            guard let match = selector?.unique(in: result.episodes) else { throw CommentFailure.target }
            target = match
        }
        if result.currentIndex != target.index {
            guard let group = try (view.rowGroupsByIndex[target.index] ?? []).first(where: supportsPress) else { throw CommentFailure.target }
            try controls.press(group)
            try confirm(after: 0.15) {
                try refreshList() && result.currentIndex == target.index &&
                    result.episodes.first(where: { $0.index == target.index })?.id == target.id
            }
        }
        if autoClose { try close() }
    }
}

// MARK: - DouyinController Panel Endpoints

extension DouyinController {
    private final class PanelSession: SeriesControls {
        let controller: DouyinController; let reader: CommentReader; let app: NSRunningApplication; let axApp: AXUIElement; let requiresFocus: Bool
        private var originalWindow: AXUIElement?
        init(_ c: DouyinController, app: NSRunningApplication, reader: CommentReader, requiresFocus: Bool) throws {
            self.controller = c; self.reader = reader; self.app = app; self.requiresFocus = requiresFocus
            self.axApp = AXUIElementCreateApplication(app.processIdentifier)
            try reader.prepare(axApp)
            c.enableElectronAX(axApp, pid: app.processIdentifier)
        }
        private func ensureFocusedIfNeeded(raising window: AXUIElement? = nil) throws {
            guard requiresFocus else { return }
            guard !app.isTerminated else { throw CommentFailure.unknown }
            if let window, reader.deadline.prepareAX(window, cap: 0.08) {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            }
            if app.isHidden || !app.isActive {
                let focusDeadline = min(reader.deadline, .now() + .milliseconds(800))
                let focusErr = controller.actionQueue.sync { controller.ensureDouyinFocusedLocked(app, until: focusDeadline) }
                if focusErr != nil || !app.isActive || app.isHidden { throw CommentFailure.inactive }
            }
        }
        func window() throws -> CommentNode { try window(hit: nil) }
        private func window(hit: (CGPoint, AXUIElement)?) throws -> CommentNode {
            guard !app.isTerminated else { throw CommentFailure.unknown }
            if requiresFocus && (app.isHidden || !app.isActive) { try ensureFocusedIfNeeded() }
            var refs = try reader.values([kAXMainWindowAttribute, kAXFocusedWindowAttribute, kAXWindowsAttribute], of: axApp)
            var main = decodeAXElement(refs[0]) ?? decodeAXElement(refs[1]) ?? (refs[2] as? [AXUIElement])?.first
            if requiresFocus, let candidate = main, (!app.isActive || (decodeAXElement(refs[1]).map { !CFEqual(candidate, $0) } ?? true)) {
                try ensureFocusedIfNeeded(raising: candidate)
                refs = try reader.values([kAXMainWindowAttribute, kAXFocusedWindowAttribute, kAXWindowsAttribute], of: axApp)
                main = decodeAXElement(refs[0]) ?? decodeAXElement(refs[1]) ?? (refs[2] as? [AXUIElement])?.first
            }
            guard !app.isHidden, !app.isTerminated, let main else { throw requiresFocus ? CommentFailure.inactive : CommentFailure.unknown }
            if let originalWindow, !CFEqual(main, originalWindow) { throw CommentFailure.changed }
            if requiresFocus {
                guard app.isActive else { throw CommentFailure.inactive }
                if let focused = decodeAXElement(refs[1]), !CFEqual(main, focused) { throw CommentFailure.inactive }
            }
            originalWindow = main; var node = try reader.read(CommentNode(element: main))
            guard let frame = node.frame, let win = DouyinWindow.onScreen(pid: app.processIdentifier, mainFrame: frame) else { throw CommentFailure.unknown }
            if let (pt, target) = hit { try reader.verifyHit(at: pt, inside: target, app: axApp, window: win) }
            node.frame = win.bounds; return node
        }
        func send<T>(hit: (CGPoint, AXUIElement)? = nil, _ post: () throws -> T) throws -> T {
            _ = try window(hit: hit); let freshUntil = min(reader.deadline, .now() + .milliseconds(60))
            return try controller.actionQueue.sync {
                guard DispatchTime.now() < freshUntil, app.isActive else { throw CommentFailure.changed }
                controller.flushPendingKeyUpLocked(); controller.releaseSpeedHoldIfNeededLocked(); return try post()
            }
        }
        func press(_ node: CommentNode) throws {
            guard let el = node.element else { throw CommentFailure.changed }
            try send { try reader.prepare(el); guard AXUIElementPerformAction(el, kAXPressAction as CFString) == .success else { throw CommentFailure.input } }
        }
        func scroll(_ node: CommentNode, in vp: CGRect, delta: Int32) throws {
            let pt = CGPoint(x: vp.midX, y: vp.midY)
            guard let el = node.element, vp.width >= 12, vp.height >= 12 else { throw CommentFailure.changed }
            try send(hit: (pt, el)) { guard let src = CGEventSource(stateID: .hidSystemState), controller.postPixelScroll(deltaY: delta, at: pt, source: src) else { throw CommentFailure.input } }
        }
    }

    private func runPanelTask<S>(timeout: TimeInterval, onTimeout: (CommentFailure) -> S, work: @escaping (CommentReader) -> S) -> S {
        let reader = CommentReader(deadline: .now() + timeout); var result: S?
        let item = DispatchWorkItem { result = work(reader) }; commentQueue.async(execute: item)
        return item.wait(timeout: reader.deadline) == .success ? (result ?? onTimeout(reader.deadlineFailure.withLock { $0 })) : onTimeout(reader.deadlineFailure.withLock { $0 })
    }

    func commentsSnapshot(_ action: CommentAction? = nil, payload: [String: Any] = [:]) -> DouyinCommentsSnapshot {
        let sel = action == .expand ? CommentSelector(payload) : nil
        if action == .expand && sel == nil { return DouyinCommentsSnapshot(error: "展开回复需要有效的 id，或完整的作者、正文开头和按钮文字") }
        if isDryRunSmokeTest { return DouyinCommentsSnapshot(open: action != nil && action != .close) }
        guard isAccessibilityTrusted() else { return DouyinCommentsSnapshot(error: "请先在 Mac 授予辅助功能权限") }
        guard let app = douyinRunningApp() else { return DouyinCommentsSnapshot(error: "抖音未运行，请先点「一键开刷」") }
        return runPanelTask(timeout: action == .expand ? 4.2 : 2.6, onTimeout: { DouyinCommentsSnapshot(error: $0.rawValue) }) { reader in
            var result = DouyinCommentsSnapshot()
            do { try self.performCommentAction(action, app: app, reader: reader, selector: sel, result: &result) } catch { result.error = error.localizedDescription }
            return result
        }
    }

    func seriesSnapshot(_ action: SeriesAction? = nil, payload: [String: Any] = [:]) -> DouyinSeriesSnapshot {
        let sel = action == .select ? SeriesSelector(payload) : nil
        if action == .select && sel == nil { return DouyinSeriesSnapshot(error: "选集需要有效的 id、正整数 index 或分集标题 title") }
        if !isDryRunSmokeTest && !isAccessibilityTrusted() { return DouyinSeriesSnapshot(error: "请先在 Mac 授予辅助功能权限") }
        return runPanelTask(timeout: (action == .next || action == .select) ? 4.2 : 2.6, onTimeout: { DouyinSeriesSnapshot(error: $0.seriesMessage) }) { reader in
            var result = DouyinSeriesSnapshot()
            do {
                let controls: SeriesControls
                if self.isDryRunSmokeTest { guard let d = self.dryRunSeries else { throw CommentFailure.unknown }; controls = d }
                else {
                    guard let app = self.douyinRunningApp() else { return DouyinSeriesSnapshot(error: "抖音未运行，请先点「一键开刷」") }
                    controls = try PanelSession(self, app: app, reader: reader, requiresFocus: action != nil)
                }
                try reader.performSeriesAction(action, selector: sel, controls: controls, result: &result)
            } catch let f as CommentFailure { result.error = f.seriesMessage } catch { result.error = error.localizedDescription }
            return result
        }
    }

    private func performCommentAction(_ action: CommentAction?, app: NSRunningApplication, reader: CommentReader,
                                      selector: CommentSelector?, result: inout DouyinCommentsSnapshot) throws {
        let session = try PanelSession(self, app: app, reader: reader, requiresFocus: action != nil)
        func locate() throws -> (node: CommentNode, viewport: CGRect)? {
            switch try reader.locate(in: session.window()) { case .open(let n, let r): (n, r); case .closed: nil; case .indeterminate: throw CommentFailure.unknown }
        }
        let panel = try locate()
        if action == .open || action == .close {
            let wantOpen = action == .open, toggle = (panel != nil) != wantOpen
            if toggle {
                try session.send {
                    escapeTextInputFocusIfNeededLocked(app: app)
                    guard postKeyboardTap(keyCode: 7, flags: [], synchronous: true) else { throw CommentFailure.input }
                }
            }
            if !wantOpen { if toggle { try reader.confirm(after: 0.10) { try locate() == nil } }; return }
            func loaded(_ p: (node: CommentNode, viewport: CGRect)?) throws -> Bool {
                guard let p else { return false }; result = try reader.snapshot(panel: p.node, viewport: p.viewport)
                return !result.comments.isEmpty || result.totalText == "0"
            }
            if try !loaded(panel) { try reader.confirm(after: 0.10) { try loaded(locate()) } }; return
        }
        guard var current = panel else { if action == .more || action == .expand { throw CommentFailure.changed }; return }
        result.open = true
        func refresh(seeking target: CommentSelector? = nil) throws {
            guard let next = try locate() else { throw CommentFailure.changed }
            current = next; result = try reader.snapshot(panel: next.node, viewport: next.viewport, seeking: target)
        }
        if action == .more { try session.scroll(current.node, in: current.viewport, delta: 600); try reader.confirm(after: 0.30) { try refresh(); return true }; return }
        result = try reader.snapshot(panel: current.node, viewport: current.viewport, seeking: selector)
        guard action == .expand, let selector else { return }
        guard let selected = selector.unique(in: result.comments) else { throw CommentFailure.target }

        func liveButton() throws -> (item: DouyinCommentItem, element: AXUIElement, frame: CGRect?, point: CGPoint?) {
            guard let item = selector.unique(in: result.comments), item.id == selected.id, item.expandLabel == selected.expandLabel, let el = item.expandButton?.element else { throw CommentFailure.target }
            guard let bounds = try reader.read(current.node).frame, let btn = try reader.expandButton(reader.read(CommentNode(element: el))), btn.label == item.expandLabel else { throw CommentFailure.changed }
            return (item, el, btn.frame, btn.clickPoint(in: bounds.intersection(current.viewport)))
        }
        func perform(_ axAction: String, on el: AXUIElement) throws -> AXError { try reader.prepare(el); return try session.send { AXUIElementPerformAction(el, axAction as CFString) } }
        var live = try liveButton()
        if live.point == nil, try perform("AXScrollToVisible", on: live.element) == .success { Thread.sleep(forTimeInterval: 0.12); try refresh(seeking: selector); live = try liveButton() }
        while live.point == nil, let frame = live.frame, !frame.isEmpty {
            let delta = (frame.midY - current.viewport.midY).rounded(); guard delta.isFinite, delta != 0 else { break }
            let step = max(-2000, min(2000, delta))
            try session.scroll(current.node, in: current.viewport, delta: Int32(step))
            Thread.sleep(forTimeInterval: 0.20); try refresh(seeking: selector); live = try liveButton()
            guard step != delta, let next = live.frame, abs(next.midY - current.viewport.midY) < abs(delta) else { break }
        }
        let target = live.item
        func expanded() throws -> Bool { try refresh(seeking: selector); return result.expanded(target) }
        if let pt = live.point {
            try session.send(hit: (pt, live.element)) { guard reader.secondsLeft > 0.045, postMouseClick(at: pt, app: app) else { throw CommentFailure.input } }
            do { try reader.confirm(after: 0.20, within: 2.2, until: expanded); return }
            catch CommentFailure.unconfirmed { guard reader.secondsLeft > 0 else { throw CommentFailure.unconfirmed } }
            do { if try expanded() { return }; if reader.secondsLeft > 0.20, let fb = try? liveButton() { _ = try perform(kAXPressAction, on: fb.element) } } catch CommentFailure.unknown {}
        } else if try perform(kAXPressAction, on: live.element) != .success { throw CommentFailure.input }
        try reader.confirm(after: 0.20, until: expanded)
    }
}
