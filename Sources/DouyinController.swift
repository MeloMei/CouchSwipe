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

    func applying(_ change: VolumeChange) -> (script: String, state: AudioState) {
        let target = change.target(from: volume ?? 50)
        var next = self
        next.volume = target
        var script = "set volume output volume \(target)"
        // At the ceiling, setting the same level alone can leave macOS muted.
        if target > 0 {
            script += " without output muted"
            next.muted = false
        }
        return (script, next)
    }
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

/// What one probe of Douyin's window saw: the feed on screen and the series of the playing video.
struct DouyinFeedReading: Equatable {
    var state: DouyinFeedState
    var seriesTitle: String?
}

/// Re-reads Douyin after a swipe until two consecutive readings agree, so the page's transition
/// animation is never mistaken for the new video.
struct FeedSettler {
    struct Timing {
        var firstDelay: TimeInterval = 0.4
        var recheckInterval: TimeInterval = 0.25
        var maxReadings = 6
    }

    enum Verdict: Equatable {
        case recheck(after: TimeInterval)
        case settled(DouyinFeedReading)
        case gaveUp(DouyinFeedReading)
    }

    let timing: Timing
    private var previous: DouyinFeedReading?
    private var readings = 0

    init(timing: Timing) { self.timing = timing }

    mutating func accept(_ reading: DouyinFeedReading) -> Verdict {
        readings += 1
        defer { previous = reading }
        if previous == reading { return .settled(reading) }
        return readings >= timing.maxReadings ? .gaveUp(reading) : .recheck(after: timing.recheckInterval)
    }
}

/// Test seam: stands in for the Douyin window so settling can be exercised without the app.
struct DryRunFeed {
    var pid: pid_t?
    var probe: (pid_t?, Bool) -> DouyinFeedReading
    var timing = FeedSettler.Timing()
}

enum RecommendMediaCardKind: Equatable { case video, livePreview, unknown }

private extension DispatchTime {
    var secondsRemaining: TimeInterval {
        (Double(uptimeNanoseconds) - Double(DispatchTime.now().uptimeNanoseconds)) / 1e9
    }

    // AX timeouts apply to a single element and a single message, not the whole traversal.
    func prepareAX(_ element: AXUIElement, cap: TimeInterval = 0.15) -> Bool {
        let remaining = secondsRemaining
        return remaining > 0 &&
            AXUIElementSetMessagingTimeout(element, Float(min(remaining, cap))) == .success &&
            DispatchTime.now() < self
    }
}

enum DouyinWindowError: String, Error {
    case exited = "抖音启动后意外退出，请重试"
    case notReady = "抖音窗口尚未就绪，请重试"
}

struct DouyinFeedSnapshot {
    var state: DouyinFeedState = .unknown
    var opening = false
    var error: String?
    var seriesTitle: String?
    // Set on a launch receipt: the status revision at the instant the request was accepted.
    var revision: UInt64?

    var fields: [String: Any] {
        ["douyinFeedState": state.rawValue, "douyinOpening": opening, "douyinFeedError": error as Any? ?? NSNull()]
    }
}

struct ActionOutcome {
    let ok: Bool
    let error: String?
    // The receipt describes the instant the request was accepted, even if the worker has since finished.
    var pendingFeed: DouyinFeedSnapshot? = nil
    var commentsSnapshot: DouyinCommentsSnapshot? = nil
    var seriesSnapshot: DouyinSeriesSnapshot? = nil
    var pending: Bool { pendingFeed != nil }
}

enum DouyinCommentSegment: Equatable {
    case text(String)
    case emoji(alt: String, url: String)

    var plainText: String {
        switch self {
        case .text(let value): return value
        case .emoji(let alt, _): return alt
        }
    }

    func toDictionary() -> [String: Any] {
        switch self {
        case .text(let value):
            return ["type": "text", "text": value]
        case .emoji(let alt, let url):
            return ["type": "emoji", "alt": alt, "url": url]
        }
    }
}

struct DouyinCommentImage: Equatable {
    let url: String
    let alt: String
    let width: Int?
    let height: Int?

    func toDictionary() -> [String: Any] {
        ["url": url, "alt": alt, "width": width as Any? ?? NSNull(), "height": height as Any? ?? NSNull()]
    }
}

struct CommentExpandButton {
    let element: AXUIElement?
    let label: String
    let frame: CGRect?
    let textFrames: [CGRect]

    func clickPoint(in viewport: CGRect) -> CGPoint? {
        guard let visible = frame?.intersection(viewport), visible.width >= 12, visible.height >= 12 else { return nil }
        let words = textFrames.filter { !$0.isEmpty }.reduce(CGRect.null) { $0.union($1) }
        let target = words.isNull ? visible : words.intersection(visible)
        guard !target.isEmpty else { return nil }
        return CGPoint(x: target.midX, y: target.midY)
    }
}

struct DouyinCommentItem {
    let id: String
    let author: String
    let avatarUrl: String?
    let segments: [DouyinCommentSegment]
    let images: [DouyinCommentImage]
    let text: String
    let meta: String
    let likes: String
    let tags: [String]
    let expandButton: CommentExpandButton?
    let replies: [DouyinCommentItem]
    var expandLabel: String? { expandButton?.label }

    func toDictionary() -> [String: Any] {
        [
            "id": id, "author": author, "avatarUrl": avatarUrl as Any? ?? NSNull(),
            "segments": segments.map { $0.toDictionary() }, "images": images.map { $0.toDictionary() }, "text": text,
            "meta": meta, "likes": likes, "tags": tags,
            "expandLabel": expandLabel as Any? ?? NSNull(), "replies": replies.map { $0.toDictionary() }
        ]
    }
}

struct DouyinCommentsSnapshot {
    var open = false
    var totalText: String?
    var comments: [DouyinCommentItem] = []
    var error: String?

    func expanded(_ target: DouyinCommentItem) -> Bool {
        let matches = comments.filter { $0.id == target.id }
        guard matches.count == 1, let match = matches.first else { return false }
        // Electron can remove the button before the first reply is in the accessibility tree.
        if let label = match.expandLabel, label != target.expandLabel { return true }
        if match.replies.count > target.replies.count { return true }
        let previous = Set(target.replies.map(\.id))
        return match.replies.contains { !previous.contains($0.id) }
    }

    func toDictionary() -> [String: Any] {
        ["open": open, "totalText": totalText as Any? ?? NSNull(),
         "comments": comments.map { $0.toDictionary() }, "error": error as Any? ?? NSNull()]
    }
}

enum CommentAction: String {
    case open = "comments_open", close = "comments_close", more = "comments_more", expand = "comments_expand"
}

private func stableID(prefix: String, parts: [String]) -> String {
    let key = parts.joined(separator: "\u{1f}")
    let hash = key.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
    return prefix + String(format: "_%016llx", hash)
}

enum SeriesAction: String {
    case open = "series_open", close = "series_close", next = "series_next", select = "series_select", more = "series_more"
}

struct DouyinSeriesEpisode {
    let index: Int
    let title: String
    let duration: String
    let coverUrl: String?
    let playing: Bool
    var id: String { stableID(prefix: "s", parts: [title, String(index)]) }

    func toDictionary() -> [String: Any] {
        ["id": id, "index": index, "title": title, "duration": duration,
         "coverUrl": coverUrl as Any? ?? NSNull(), "playing": playing]
    }
}

struct DouyinSeriesSnapshot {
    var open = false
    var title: String?
    var totalText: String?
    var episodes: [DouyinSeriesEpisode] = []
    var error: String?

    var currentIndex: Int? {
        let marked = episodes.filter(\.playing)
        return marked.count == 1 ? marked[0].index : nil
    }

    var totalCount: Int? {
        totalText?.firstMatch(of: #/\d+/#).flatMap { Int($0.output) }
    }

    var hasNext: Bool {
        guard let currentIndex else { return false }
        return currentIndex < max(episodes.count, totalCount ?? 0)
    }

    func toDictionary() -> [String: Any] {
        ["open": open, "title": title as Any? ?? NSNull(), "totalText": totalText as Any? ?? NSNull(),
         "currentIndex": currentIndex as Any? ?? NSNull(), "hasNext": hasNext,
         "episodes": episodes.map { $0.toDictionary() }, "error": error as Any? ?? NSNull()]
    }
}

/// What the phone last did, read by the Mac window for its connection light and action receipt.
struct RemoteActivity {
    let clientSeenAt: Date?
    let actionLabel: String?
    let actionAt: Date?
    // A held status request is a phone that is waiting right now, however old its last heartbeat is.
    var holdingRequest = false

    static let connectionWindow: TimeInterval = 12

    func clientConnected(at now: Date = Date()) -> Bool {
        if holdingRequest { return true }
        guard let clientSeenAt else { return false }
        return now.timeIntervalSince(clientSeenAt) < RemoteActivity.connectionWindow
    }
}

final class DouyinController {
    static let douyinBundleID = "com.bytedance.douyin.desktop"
    static let douyinAppPath = "/Applications/抖音.app"
    // Douyin builds whose accessibility tree the readers were written against.
    static let verifiedDouyinVersions: Set<String> = ["8.8.1"]
    static let fallbackAppVersion = "1.4.0"
    // How long a probed feed reading counts as current, and how often held phones trigger a re-probe.
    static let feedFreshness: TimeInterval = 1.5
    static let hostWatchInterval: TimeInterval = 2

    static var currentAppVersion: String {
        if let raw = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        return fallbackAppVersion
    }

    var appVersion: String { Self.currentAppVersion }

    static func douyinVersion() -> String? {
        let raw = Bundle(path: douyinAppPath)?.infoDictionary?["CFBundleShortVersionString"] as? String
        let version = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        return version?.isEmpty == false ? version : nil
    }

    static func isVerifiedDouyinVersion(_ version: String?) -> Bool {
        version.map(verifiedDouyinVersions.contains) ?? false
    }

    private static var douyinVersionFields: [String: Any] {
        let version = douyinVersion()
        return ["douyinVersion": version as Any? ?? NSNull(), "douyinVersionVerified": isVerifiedDouyinVersion(version)]
    }

    private let configStore: ConfigStore
    let isDryRunSmokeTest: Bool
    private let dryRunSeries: SeriesControls?
    private let dryRunFeed: DryRunFeed?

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
    private let commentQueue = DispatchQueue(label: "com.melomei.couchswipe.comments", qos: .userInitiated)
    private var enhancedPID: pid_t? // Only accessed on feedQueue.
    private var feed = DouyinFeedSnapshot()
    private var feedPID: pid_t?
    private var feedUpdatedAt = Date.distantPast
    private var feedRefreshPending = false
    private var launchGeneration: UInt64 = 0
    private var manualNavigationGeneration: UInt64 = 0
    private typealias WatchGeneration = (launch: UInt64, manual: UInt64)
    // While set and still current, Douyin is mid-transition and no probe result may be taken as fresh.
    private var feedSettling: FeedSettling?
    private var feedSettleCount: UInt64 = 0

    private struct FeedSettling {
        let launch: UInt64
        let manual: UInt64
        let token: UInt64
        var scheduled = false
    }

    // Seeded from the launch time so a restarted Mac never reports a revision older than one a phone holds.
    private var statusRevision = UInt64(Date().timeIntervalSince1970 * 1000)
    private var heldClientRequests = 0
    private var hostWatchTimer: DispatchSourceTimer?
    private var observedHost: HostSnapshot?

    private struct HostSnapshot: Equatable {
        var accessibility: Bool
        var pid: pid_t?
        var frontmost: Bool
    }

    var onStateDidChange: (() -> Void)?
    /// Called on every status revision advance, from whichever thread caused the change.
    var onStatusRevisionAdvance: (() -> Void)?

    init(configStore: ConfigStore, isDryRunSmokeTest: Bool = false, dryRunSeries: SeriesControls? = nil,
         dryRunFeed: DryRunFeed? = nil) {
        self.configStore = configStore
        self.isDryRunSmokeTest = isDryRunSmokeTest
        self.dryRunSeries = dryRunSeries
        self.dryRunFeed = dryRunFeed
        if !isDryRunSmokeTest { observeHostNotifications() }
    }

    var currentStatusRevision: UInt64 { stateLock.withLock { statusRevision } }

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
            notifyDisplayChanged()
        }
    }

    func recordRemoteAction(_ label: String) {
        let now = Date()
        stateLock.lock()
        lastClientSeenAt = now
        lastActionLabel = label
        lastActionAt = now
        stateLock.unlock()
        notifyDisplayChanged()
    }

    func remoteActivity() -> RemoteActivity {
        stateLock.lock()
        defer { stateLock.unlock() }
        return RemoteActivity(clientSeenAt: lastClientSeenAt, actionLabel: lastActionLabel, actionAt: lastActionAt,
                              holdingRequest: heldClientRequests > 0)
    }

    /// A phone holding a status request open is connected for as long as the request lives, and while any
    /// phone is, Douyin's window is watched so changes made on the Mac reach it without waiting for a timeout.
    func beginHeldClientRequest() {
        let isFirst = stateLock.withLock { () -> Bool in
            heldClientRequests += 1
            return heldClientRequests == 1
        }
        if isFirst { startHostWatch() }
    }

    func endHeldClientRequest() {
        let isLast = stateLock.withLock { () -> Bool in
            heldClientRequests -= 1
            lastClientSeenAt = Date()
            return heldClientRequests == 0
        }
        if isLast { stopHostWatch() }
    }

    private func startHostWatch() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + Self.hostWatchInterval, repeating: Self.hostWatchInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let app = self.douyinRunningApp()
            let trusted = self.isAccessibilityTrusted()
            self.observeHost(app: app, trusted: trusted)
            self.refreshFeedStateAsync(for: app?.processIdentifier, trusted: trusted)
        }
        let replaced = stateLock.withLock { () -> DispatchSourceTimer? in
            defer { hostWatchTimer = timer }
            return hostWatchTimer
        }
        replaced?.cancel()
        timer.resume()
    }

    private func stopHostWatch() {
        stateLock.withLock { () -> DispatchSourceTimer? in
            defer { hostWatchTimer = nil }
            return hostWatchTimer
        }?.cancel()
    }

    // MARK: - Host Lifecycle

    /// Launch, quit, foreground and the accessibility grant are read on demand everywhere else,
    /// so they only reach a waiting phone if something announces them.
    private func observeHostNotifications() {
        let workspace = NSWorkspace.shared.notificationCenter
        let lifecycle: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification
        ]
        for name in lifecycle {
            workspace.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == Self.douyinBundleID else { return }
                self?.observeHost(app: self?.douyinRunningApp(), trusted: self?.isAccessibilityTrusted() ?? false)
            }
        }
        // System Settings posts this when any accessibility grant changes; the new trust value lands a moment later.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.accessibility.api"), object: nil, queue: nil
        ) { [weak self] _ in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                guard let self else { return }
                self.observeHost(app: self.douyinRunningApp(), trusted: self.isAccessibilityTrusted())
            }
        }
    }

    /// Advances the revision when what the phone shows about Douyin's process or the accessibility grant moved.
    func observeHost(app: NSRunningApplication?, trusted: Bool) {
        let host = HostSnapshot(accessibility: trusted, pid: app?.processIdentifier, frontmost: app?.isActive ?? false)
        let changed = stateLock.withLock { () -> Bool in
            defer { observedHost = host }
            return observedHost != host
        }
        if changed { notifyStateChanged() }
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

    func statusDictionary(
        boundPort: Int? = nil,
        forceAudioRefresh: Bool = false,
        pendingFeed: DouyinFeedSnapshot? = nil,
        preferCachedAudio: Bool = false
    ) -> [String: Any] {
        let app = douyinRunningApp()
        let trusted = isAccessibilityTrusted()
        observeHost(app: app, trusted: trusted)
        // Read before anything else: a change that lands while this status is built then makes the phone's
        // next held request return at once, never the other way round.
        let revision = pendingFeed?.revision ?? currentStatusRevision
        let audio: AudioState
        if pendingFeed != nil || preferCachedAudio {
            audio = cachedAudioStateNonBlocking()
            if preferCachedAudio && !isDryRunSmokeTest && Date().timeIntervalSince(audio.updatedAt) >= 2.0 {
                refreshAudioAsync()
            }
        } else {
            audio = currentAudioState(forceRefresh: forceAudioRefresh)
        }
        let pid = app?.processIdentifier
        refreshFeedStateAsync(for: pid, trusted: trusted)
        let snapshot = pendingFeed ?? cachedFeedStateNonBlocking(for: pid, trusted: trusted)
        let quitOnSleep = configStore.quitDouyinOnSleep
        let effectivePort = boundPort ?? configStore.port
        let sleep = sleepTimerSnapshot()
        let customMinutes = configStore.customSleepMinutes

        var dict: [String: Any] = [
            "ok": true,
            "rev": revision,
            "appVersion": appVersion,
            "accessibility": trusted,
            "douyinRunning": app != nil,
            "douyinFrontmost": app?.isActive ?? false,
            "hasSeries": snapshot.seriesTitle != nil,
            "seriesTitle": snapshot.seriesTitle as Any? ?? NSNull(),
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
        dict.merge(Self.douyinVersionFields) { _, new in new }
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
            "appVersion": appVersion,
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
        dict.merge(Self.douyinVersionFields) { _, new in new }
        dict.merge(snapshot.fields) { _, new in new }
        return dict
    }

    // MARK: - Action Execution

    func handleAction(payload: [String: Any]) -> ActionOutcome {
        guard let action = payload["action"] as? String, !action.isEmpty else {
            return ActionOutcome(ok: false, error: "缺少 action 参数")
        }

        if action == "launch_douyin" || action == "start_watching" { return startWatching() }
        if let command = CommentAction(rawValue: action) {
            let snapshot = commentsSnapshot(command, payload: payload)
            return ActionOutcome(ok: snapshot.error == nil, error: snapshot.error, commentsSnapshot: snapshot)
        }
        if let command = SeriesAction(rawValue: action) {
            let snapshot = seriesSnapshot(command, payload: payload)
            if snapshot.error == nil && (command == .next || command == .select) { settleFeedAfterNavigation() }
            return ActionOutcome(ok: snapshot.error == nil, error: snapshot.error, seriesSnapshot: snapshot)
        }
        // Cancel pending automatic input as soon as the request arrives, even if actionQueue is busy.
        let isSwipe = action == "next" || action == "prev"
        if isSwipe {
            let hadSeries = stateLock.withLock { () -> Bool in
                manualNavigationGeneration &+= 1
                let hadSeries = feed.seriesTitle != nil
                feed.seriesTitle = nil
                feedUpdatedAt = .distantPast
                beginFeedSettlingLocked()
                return hadSeries
            }
            if hadSeries { notifyStateChanged() }
        }
        let outcome = actionQueue.sync { () -> ActionOutcome in
            if action == "quit_douyin" { return quitDouyinLocked() }
            if isDryRunSmokeTest { return ActionOutcome(ok: true, error: nil) }
            switch action {
            case "speed_down":
                return handleSpeedDownLocked()
            case "speed_up":
                return handleSpeedUpLocked()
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
                return handleFullscreenLocked()
            case "web_fullscreen":
                return sendDouyinKeystrokeLocked(16)
            case "seek_forward":
                return sendDouyinKeystrokeLocked(124)
            case "seek_backward":
                return sendDouyinKeystrokeLocked(123)
            case "scroll":
                return handleScrollLocked(payload: payload)
            default:
                return ActionOutcome(ok: false, error: "不支持的操作: \(action)")
            }
        }
        if isSwipe { scheduleFeedSettle() }
        return outcome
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

        // The countdown ticking down is not a status change; its start, cancellation and expiry are.
        if expired { notifyStateChanged() } else { notifyDisplayChanged() }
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

    private func ensureDouyinFocusedLocked(_ target: NSRunningApplication? = nil, until deadline: DispatchTime? = nil) -> String? {
        guard isAccessibilityTrusted() else {
            return "未授予辅助功能权限，请在 Mac「躺刷」窗口中授权"
        }
        guard let app = target ?? douyinRunningApp() else {
            return "抖音未运行，请先点「一键开刷」"
        }

        if app.isHidden {
            app.unhide()
        }
        if !app.isActive {
            let end = deadline ?? .distantFuture
            guard DispatchTime.now() < end else { return "抖音未切到前台，请重试" }
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            if deadline?.prepareAX(axApp) != false {
                AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            }
            if let window = focusedOrFirstWindow(axApp: axApp, until: deadline), deadline?.prepareAX(window) != false {
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            }
            guard DispatchTime.now() < end else { return app.isActive ? nil : "抖音未切到前台，请重试" }
            app.activate(options: [.activateAllWindows])

            let focusDeadline = min(end, .now() + .milliseconds(320))
            while !app.isActive && DispatchTime.now() < focusDeadline {
                Thread.sleep(forTimeInterval: max(0, min(0.015, focusDeadline.secondsRemaining)))
            }
            // Give Electron's renderer a brief beat to settle focus before posting keystrokes.
            Thread.sleep(forTimeInterval: max(0, min(0.03, end.secondsRemaining)))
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
            if pid == nil || pid != feedPID || !trusted { snapshot.seriesTitle = nil }
            if pid == nil { snapshot.state = .notRunning }
            else if pid != feedPID || !trusted { snapshot.state = .unknown }
            return snapshot
        }
    }

    private var feedProbingEnabled: Bool { !isDryRunSmokeTest || dryRunFeed != nil }

    func refreshFeedStateAsync(for pid: pid_t?, trusted: Bool) {
        guard feedProbingEnabled else { return }
        let generation: WatchGeneration? = stateLock.withLock {
            guard !feed.opening, !feedRefreshPending, !isFeedSettlingLocked(),
                  feedPID != pid || Date().timeIntervalSince(feedUpdatedAt) >= Self.feedFreshness else { return nil }
            feedRefreshPending = true
            return (launchGeneration, manualNavigationGeneration)
        }
        guard let generation else { return }
        feedQueue.async {
            defer { self.stateLock.withLock { self.feedRefreshPending = false } }
            guard self.stateLock.withLock({ self.launchGeneration == generation.launch }) else { return }
            self.commitFeedReading(self.readFeed(pid: pid, trusted: trusted), pid: pid, generation: generation, fresh: true)
        }
    }

    // Runs only on feedQueue.
    private func readFeed(pid: pid_t?, trusted: Bool) -> DouyinFeedReading {
        if let dryRunFeed { return dryRunFeed.probe(pid, trusted) }
        let state = probeFeedState(pid: pid, trusted: trusted)
        let title = trusted ? pid.flatMap { probeSeriesTitle(pid: $0) } : nil
        return DouyinFeedReading(state: state, seriesTitle: title)
    }

    /// The only writer of probed feed state. A reading from before a newer launch or swipe is dropped,
    /// and only a reading that held still counts as fresh, so the next probe is never held back by a guess.
    private func commitFeedReading(_ reading: DouyinFeedReading, pid: pid_t?, generation: WatchGeneration, fresh: Bool) {
        let changed = stateLock.withLock { () -> Bool in
            guard launchGeneration == generation.launch, manualNavigationGeneration == generation.manual else { return false }
            let changed = feed.state != reading.state || feed.seriesTitle != reading.seriesTitle || feedPID != pid
            if feedPID != pid || (reading.state == .recommend && feed.state != .recommend) { feed.error = nil }
            feed.state = reading.state
            feed.seriesTitle = reading.seriesTitle
            feedPID = pid
            feedUpdatedAt = fresh ? Date() : .distantPast
            return changed
        }
        if changed { notifyStateChanged() }
    }

    // MARK: - Settling After Navigation

    // A launch or swipe makes the marker stale by itself, so nothing has to clear it on those paths.
    private func isFeedSettlingLocked() -> Bool {
        guard let settling = feedSettling else { return false }
        return settling.launch == launchGeneration && settling.manual == manualNavigationGeneration
    }

    private func beginFeedSettlingLocked() {
        guard feedProbingEnabled else { feedSettling = nil; return }
        feedSettleCount &+= 1
        feedSettling = FeedSettling(launch: launchGeneration, manual: manualNavigationGeneration, token: feedSettleCount)
    }

    /// Series and launch changes move the page without a swipe; they settle the same way.
    private func settleFeedAfterNavigation() {
        stateLock.withLock { beginFeedSettlingLocked() }
        scheduleFeedSettle()
    }

    /// Douyin animates between videos, so reading at once sees the old one or nothing. Wait out the
    /// animation, then read until two readings in a row agree. A newer swipe, launch or settle ends this run.
    private func scheduleFeedSettle() {
        let claimed: FeedSettling? = stateLock.withLock {
            guard var settling = feedSettling, !settling.scheduled, isFeedSettlingLocked() else { return nil }
            settling.scheduled = true
            feedSettling = settling
            return settling
        }
        guard let settling = claimed else { return }
        let timing = dryRunFeed?.timing ?? FeedSettler.Timing()
        feedQueue.asyncAfter(deadline: .now() + timing.firstDelay) {
            self.settleFeed(settling, settler: FeedSettler(timing: timing))
        }
    }

    // Runs only on feedQueue; each step re-arms the next one instead of sleeping, so launches are never blocked.
    private func settleFeed(_ settling: FeedSettling, settler: FeedSettler) {
        let proceed = stateLock.withLock { () -> Bool in
            // A newer settle owns the marker now; a launch in progress will start its own.
            guard feedSettling?.token == settling.token else { return false }
            guard isFeedSettlingLocked(), !feed.opening else { feedSettling = nil; return false }
            return true
        }
        guard proceed else { return }
        let generation: WatchGeneration = (settling.launch, settling.manual)
        let pid = dryRunFeed != nil ? dryRunFeed?.pid : douyinRunningApp()?.processIdentifier
        var settler = settler
        let verdict = settler.accept(readFeed(pid: pid, trusted: isAccessibilityTrusted()))
        switch verdict {
        case .recheck(let delay):
            feedQueue.asyncAfter(deadline: .now() + delay) { self.settleFeed(settling, settler: settler) }
        case .settled(let reading), .gaveUp(let reading):
            commitFeedReading(reading, pid: pid, generation: generation, fresh: verdict == .settled(reading))
            stateLock.withLock { if feedSettling?.token == settling.token { feedSettling = nil } }
        }
    }

    private func startWatching() -> ActionOutcome {
        var warmWork: DispatchWorkItem?
        var warmResult: ActionOutcome?
        let manual = stateLock.withLock { manualNavigationGeneration }
        // Order launch and quit requests, but let other inputs through while the feed is opening.
        let receipt = actionQueue.sync {
            releaseSpeedHoldIfNeededLocked()
            let app = douyinRunningApp()
            let pid = app?.processIdentifier
            let (accepted, generation): (DouyinFeedSnapshot, WatchGeneration?) = stateLock.withLock {
                var receipt = feed
                receipt.revision = statusRevision
                guard !feed.opening else { return (receipt, nil) }
                launchGeneration &+= 1
                if pid == nil { feed.state = .notRunning }
                else if pid != feedPID { feed.state = .unknown }
                feedPID = pid
                feed.opening = true
                feed.error = nil
                feed.seriesTitle = nil
                receipt = feed
                receipt.revision = statusRevision
                return (receipt, (launchGeneration, manual))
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
    private func finishWatching(app: NSRunningApplication?, generation: WatchGeneration, cold: Bool) -> ActionOutcome {
        let deadline = Date().addingTimeInterval(10)
        var app = app
        var state = DouyinFeedState.unknown
        var error: String?
        if cold {
            (app, error) = openDouyin(until: deadline)
        }
        if error == nil, var target = app {
            (state, error) = enterRecommendation(app: &target, windowDeadline: deadline, cold: cold, generation: generation)
            app = target
        }
        let pid = douyinRunningApp()?.processIdentifier
        if pid == nil { state = .notRunning }
        else if pid != app?.processIdentifier { state = .unknown }
        if state != .recommend && error == nil { error = "未能确认推荐流，请重试" }

        stateLock.withLock {
            guard generation.launch == launchGeneration else { return }
            feed = DouyinFeedSnapshot(state: state, opening: false, error: error)
            feedPID = pid
            // The series of the first video is unknown until it has been read after the page settled.
            feedUpdatedAt = .distantPast
        }
        notifyStateChanged()
        if state == .recommend { settleFeedAfterNavigation() }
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

    private func enterRecommendation(app: inout NSRunningApplication, windowDeadline: Date, cold: Bool,
                                     generation: WatchGeneration) -> (DouyinFeedState, String?) {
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
        var ready: Bool
        repeat {
            ready = app.isActive && (target.map { windowIsOnDisplay(window, bounds: $0) } ?? true)
            if ready { break }
            Thread.sleep(forTimeInterval: 0.06)
        } while Date() < deadline
        skipInitialLivePreviewsIfNeeded(app: app, window: window, generation: generation, until: .now() + .milliseconds(400))
        if ready && app.isActive { return (.recommend, nil) }
        return (.recommend, app.isActive ? "推荐流已就绪，未能确认窗口在大屏" : "推荐流已就绪，未能唤起抖音到前台")
    }

    private func switchToRecommendation(app: NSRunningApplication, axApp: AXUIElement, window: AXUIElement,
                                        cold: Bool) -> (DouyinFeedState, String?) {
        configureElectron(axApp, pid: app.processIdentifier)
        var retriedAccessibility = false
        func currentPage(until deadline: DispatchTime) -> AXUIElement? {
            let page = businessWebArea(in: window, until: deadline)
            if page == nil && !retriedAccessibility && DispatchTime.now() < deadline {
                configureElectron(axApp, pid: app.processIdentifier, force: true)
                retriedAccessibility = true
            }
            return page
        }

        var state = DouyinFeedState.unknown
        let deadline = DispatchTime.now() + (cold ? 8.0 : 1.2)
        repeat {
            if app.isTerminated { return (.notRunning, "抖音已退出") }
            let page = currentPage(until: deadline)
            state = page.map { pageState($0, until: deadline) } ?? .unknown
            if state == .recommend { return (state, nil) }
            if let page, state != .unknown, let link = recommendationLink(in: page, until: deadline) {
                guard AXUIElementPerformAction(link, kAXPressAction as CFString) == .success else {
                    return (state, "未能点击「推荐」，请重试")
                }
                let confirmationDeadline = DispatchTime.now() + (cold ? 3.0 : 2.5)
                repeat {
                    if app.isTerminated { return (.notRunning, "抖音已退出") }
                    state = currentPage(until: confirmationDeadline).map { pageState($0, until: confirmationDeadline) } ?? .unknown
                    if state == .recommend { return (state, nil) }
                    Thread.sleep(forTimeInterval: 0.1)
                } while DispatchTime.now() < confirmationDeadline
                return (state, "已点击「推荐」，但未能确认进入推荐流")
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while DispatchTime.now() < deadline
        return (state, state == .unknown ? "未能读取抖音页面，请重试" : "找不到「推荐」入口，请手动切换")
    }

    private func configureElectron(_ app: AXUIElement, pid: pid_t, force: Bool = false) {
        guard force || enhancedPID != pid else { return }
        enableElectronAccessibility(app)
        enhancedPID = pid
    }

    private func enableElectronAccessibility(_ app: AXUIElement, until deadline: DispatchTime? = nil) {
        // Douyin 8.8.1 exposes its Electron DOM even when this setter returns kAXErrorNotImplemented.
        for name in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            guard deadline?.prepareAX(app) != false else { return }
            AXUIElementSetAttributeValue(app, name as CFString, kCFBooleanTrue)
        }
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
        let deadline = DispatchTime.now() + .milliseconds(350)
        guard let page = businessWebArea(in: window, until: deadline) else {
            configureElectron(app, pid: pid, force: true)
            return .unknown
        }
        return pageState(page, until: deadline)
    }

    private func attribute(_ name: String, of element: AXUIElement, until deadline: DispatchTime? = nil) -> CFTypeRef? {
        var value: CFTypeRef?
        guard deadline?.prepareAX(element) != false,
              AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
              DispatchTime.now() < (deadline ?? .distantFuture) else { return nil }
        return value
    }

    private func urlString(of element: AXUIElement, until deadline: DispatchTime) -> String? {
        let value = attribute(kAXURLAttribute, of: element, until: deadline)
        return (value as? URL)?.absoluteString ?? value as? String
    }

    private enum AXVisit { case match, children, skip }

    // Limit both traversal and allocation even when the Electron document contains thousands of nodes.
    private func findElement(in root: AXUIElement, limit: Int, until deadline: DispatchTime,
                             visit: (AXUIElement) -> AXVisit) -> AXUIElement? {
        var queue = [root]
        var index = 0
        while index < queue.count && DispatchTime.now() < deadline {
            let element = queue[index]
            index += 1
            switch visit(element) {
            case .match: return DispatchTime.now() < deadline ? element : nil
            case .skip: continue
            case .children:
                var values: CFArray?
                if queue.count < limit, deadline.prepareAX(element),
                   AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, limit - queue.count, &values) == .success,
                   let children = values as? [AXUIElement] {
                    queue.append(contentsOf: children)
                }
            }
        }
        return nil
    }

    private func businessWebArea(in window: AXUIElement, until deadline: DispatchTime) -> AXUIElement? {
        findElement(in: window, limit: 72, until: deadline) { node in
            guard attribute(kAXRoleAttribute, of: node, until: deadline) as? String == "AXWebArea" else { return .children }
            return Self.classifyFeedState(urlString: urlString(of: node, until: deadline)) == .unknown ? .skip : .match
        }
    }

    private func slideList(in page: AXUIElement, until deadline: DispatchTime) -> AXUIElement? {
        findElement(in: page, limit: 48, until: deadline) { node in
            switch attribute("AXDOMIdentifier", of: node, until: deadline) as? String {
            case "slidelist", "recommend-slidelist": return .match
            case "douyin-navigation": return .skip
            default: return .children
            }
        }
    }

    private func pageState(_ page: AXUIElement, until deadline: DispatchTime) -> DouyinFeedState {
        let url = urlString(of: page, until: deadline), state = Self.classifyFeedState(urlString: url)
        guard state == .other || state == .discover else { return state }
        return Self.classifyFeedState(urlString: url, hasSlideList: slideList(in: page, until: deadline) != nil)
    }

    private func recommendationLink(in page: AXUIElement, until deadline: DispatchTime) -> AXUIElement? {
        guard let navigation = findElement(in: page, limit: 100, until: deadline, visit: { node in
            attribute("AXDOMIdentifier", of: node, until: deadline) as? String == "douyin-navigation" ? .match : .children
        }) else { return nil }

        return findElement(in: navigation, limit: 180, until: deadline) { node in
            guard attribute(kAXRoleAttribute, of: node, until: deadline) as? String == "AXLink" else { return .children }
            if attribute(kAXDescriptionAttribute, of: node, until: deadline) as? String == "推荐" ||
                Self.classifyFeedState(urlString: urlString(of: node, until: deadline)) == .recommend { return .match }
            if let parent = attribute(kAXParentAttribute, of: node, until: deadline), CFGetTypeID(parent) == AXUIElementGetTypeID() {
                let classes = attribute("AXDOMClassList", of: parent as! AXUIElement, until: deadline) as? [String]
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

    private func axFrame(of element: AXUIElement, until deadline: DispatchTime? = nil) -> CGRect? {
        var position = CGPoint.zero, size = CGSize.zero
        guard let origin = attribute(kAXPositionAttribute, of: element, until: deadline), CFGetTypeID(origin) == AXValueGetTypeID(),
              let dimensions = attribute(kAXSizeAttribute, of: element, until: deadline), CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(origin as! AXValue, .cgPoint, &position),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    private func windowIsOnDisplay(_ window: AXUIElement, bounds: CGRect) -> Bool {
        axFrame(of: window).map { bounds.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false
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

    private func focusedOrFirstWindow(axApp: AXUIElement, until deadline: DispatchTime? = nil) -> AXUIElement? {
        for name in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let window = attribute(name, of: axApp, until: deadline), CFGetTypeID(window) == AXUIElementGetTypeID() {
                return (window as! AXUIElement)
            }
        }
        return (attribute(kAXWindowsAttribute, of: axApp, until: deadline) as? [AXUIElement])?.first
    }

    // MARK: - Recommend Live-Preview Detection & Guard

    private static let recommendCardClasses: Set<String> = ["dySwiperSlide", "page-recommend-container", "sliderVideo", "MediaNotSupportStyleFullScreen", "LivePlayer_Preview"]
    private static let skipCardSubtree: Set<String> = ["videoSideBar", "videoSideCard", "relatedVideoCard", "merge-all-comment-container", "video-info-wrap"]

    static func recommendMediaCardKind(in slideList: CommentNode, windowFrame: CGRect, reader: CommentReader = CommentReader(deadline: .now() + 1, limit: 160)) -> RecommendMediaCardKind {
        classifyRecommendMediaCard(in: slideList, windowFrame: windowFrame, reader: reader).kind
    }

    private static func classifyRecommendMediaCard(in slideList: CommentNode, windowFrame: CGRect, reader: CommentReader) -> (kind: RecommendMediaCardKind, card: AXUIElement?) {
        func vis(_ node: CommentNode, _ minSide: CGFloat) -> CGRect? {
            guard let r = node.frame?.intersection(windowFrame), !r.isNull, r.width >= minSide, r.height >= minSide else { return nil }
            return r
        }
        guard windowFrame.width >= 120, windowFrame.height >= 120, let root = try? reader.read(slideList),
              root.matches("slidelist") || root.domID == "recommend-slidelist", root.frame == nil || vis(root, 120) != nil else { return (.unknown, nil) }
        var wrappers = root.children, wIndex = 0, activeCard: CommentNode?, bestArea: CGFloat = 0
        while wIndex < wrappers.count {
            guard wIndex < 40, let node = try? reader.read(wrappers[wIndex]) else { return (.unknown, nil) }
            wIndex += 1
            if node.domID == "fullscreen_capture_feedback" || node.domID == "douyin-navigation" { continue }
            if node.domID == "slider-card" || node.domID == "sliderVideo" || node.classes.contains(where: recommendCardClasses.contains) {
                if let r = vis(node, 120), r.width * r.height > bestArea {
                    bestArea = r.width * r.height
                    activeCard = node
                }
                continue
            }
            if let r = node.frame, !r.isEmpty, !r.intersects(windowFrame) { continue }
            if node.role == "AXGroup" || node.role == "AXList" { wrappers.append(contentsOf: node.children) }
        }
        guard let card = activeCard else { return (.unknown, nil) }
        var sawLive = false, sawVideo = false, queue = [(node: card, depth: 0, isRead: true)], qIndex = 0
        while qIndex < queue.count {
            let item = queue[qIndex]
            qIndex += 1
            if item.depth > 2 && sawVideo && !sawLive { return (.video, card.element) }
            guard let node = item.isRead ? item.node : (try? reader.read(item.node)) else { return (.unknown, nil) }
            if vis(node, 8) != nil && node.classes.contains("xgplayer-fullscreen") { return (.video, card.element) }
            if vis(node, 120) != nil {
                if node.classes.contains("LivePlayer_Preview") || node.classes.contains("MediaNotSupportStyleFullScreen") { sawLive = true }
                if node.domID == "sliderVideo" || node.classes.contains("sliderVideo") { sawVideo = true }
            }
            if let r = node.frame, !r.isEmpty, !r.intersects(windowFrame) { continue }
            if ["AXStaticText", "AXImage", "AXLink"].contains(node.role) || skipCardSubtree.contains(where: node.matches) { continue }
            queue.append(contentsOf: node.children.map { ($0, item.depth + 1, false) })
        }
        return (sawLive ? .livePreview : (sawVideo ? .video : .unknown), card.element)
    }

    private func visibleRecommendCard(in page: AXUIElement, windowFrame: CGRect, until deadline: DispatchTime) -> (kind: RecommendMediaCardKind, card: AXUIElement?) {
        guard let list = slideList(in: page, until: deadline), DispatchTime.now() < deadline else { return (.unknown, nil) }
        let reader = CommentReader(deadline: deadline, limit: 160)
        let hit = Self.classifyRecommendMediaCard(in: CommentNode(element: list), windowFrame: windowFrame, reader: reader)
        return DispatchTime.now() < deadline ? hit : (.unknown, nil)
    }

    private func playSwitchNextButton(in page: AXUIElement, windowFrame: CGRect, until deadline: DispatchTime) -> AXUIElement? {
        findElement(in: page, limit: 80, until: deadline) { node in
            let id = attribute("AXDOMIdentifier", of: node, until: deadline) as? String ?? ""
            if ["douyin-navigation", "slidelist", "recommend-slidelist"].contains(id) { return .skip }
            let classes = attribute("AXDOMClassList", of: node, until: deadline) as? [String] ?? []
            guard classes.contains("xgplayer-playswitch-next"), !classes.contains("disabled"),
                  let rect = axFrame(of: node, until: deadline)?.intersection(windowFrame),
                  !rect.isNull, rect.width >= 8, rect.height >= 8 else { return .children }
            return .match
        }
    }

    static func needsDownArrowAfterNextPress(_ result: AXError?) -> Bool {
        // A timed-out press may already have advanced the feed.
        switch result {
        case nil, .actionUnsupported, .attributeUnsupported, .invalidUIElement: return true
        default: return false
        }
    }

    private func canSkipPreview(_ app: NSRunningApplication, generation: WatchGeneration) -> Bool {
        !app.isTerminated && app.isActive && stateLock.withLock {
            launchGeneration == generation.launch && manualNavigationGeneration == generation.manual
        }
    }

    private func skipInitialLivePreviewsIfNeeded(app: NSRunningApplication, window: AXUIElement, generation: WatchGeneration,
                                                 previousCard: AXUIElement? = nil, until deadline: DispatchTime) {
        guard DispatchTime.now() < deadline, canSkipPreview(app, generation: generation) else { return }
        let probeDeadline = min(deadline, .now() + .milliseconds(250))
        if let frame = axFrame(of: window, until: probeDeadline),
           let page = businessWebArea(in: window, until: probeDeadline) {
            let hit = visibleRecommendCard(in: page, windowFrame: frame, until: probeDeadline)
            if hit.kind == .video { return }
            if hit.kind == .livePreview, let card = hit.card, previousCard.map({ !CFEqual($0, card) }) ?? true {
                let button = playSwitchNextButton(in: page, windowFrame: frame, until: .now() + .milliseconds(200))
                enqueuePreviewSkip(app: app, window: window, generation: generation, button: button,
                                   observeAfter: previousCard == nil ? card : nil)
                return
            }
        }
        let retry = DispatchTime.now() + .milliseconds(80)
        guard retry < deadline else { return }
        feedQueue.asyncAfter(deadline: retry) {
            self.skipInitialLivePreviewsIfNeeded(app: app, window: window, generation: generation,
                                                 previousCard: previousCard, until: deadline)
        }
    }

    private func enqueuePreviewSkip(app: NSRunningApplication, window: AXUIElement, generation: WatchGeneration,
                                    button: AXUIElement?, observeAfter firstCard: AXUIElement?) {
        // Quit waits for feedQueue on actionQueue. Never wait in the reverse direction.
        let freshUntil = DispatchTime.now() + .milliseconds(80)
        actionQueue.async {
            guard self.canSkipPreview(app, generation: generation), DispatchTime.now() < freshUntil else { return }
            let result = button.map { AXUIElementPerformAction($0, kAXPressAction as CFString) }
            if Self.needsDownArrowAfterNextPress(result) {
                guard self.canSkipPreview(app, generation: generation),
                      self.postKeyboardTap(keyCode: 125, flags: []) else { return }
            }
            // Allow one more skip only after the transition settles on a different live card.
            guard let firstCard else { return }
            let deadline = DispatchTime.now() + .milliseconds(1200)
            self.feedQueue.asyncAfter(deadline: .now() + .milliseconds(350)) {
                self.skipInitialLivePreviewsIfNeeded(app: app, window: window, generation: generation,
                                                     previousCard: firstCard, until: deadline)
            }
        }
    }

    private func fullscreenCardKind(app: NSRunningApplication, until deadline: DispatchTime) -> RecommendMediaCardKind {
        guard DispatchTime.now() < deadline else { return .unknown }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = focusedOrFirstWindow(axApp: axApp, until: deadline),
              let frame = axFrame(of: window, until: deadline) else { return .unknown }
        var page = businessWebArea(in: window, until: deadline)
        if page == nil && DispatchTime.now() < deadline {
            enableElectronAccessibility(axApp, until: deadline)
            guard DispatchTime.now() < deadline else { return .unknown }
            page = businessWebArea(in: window, until: deadline)
        }
        guard let page else { return .unknown }
        return visibleRecommendCard(in: page, windowFrame: frame, until: deadline).kind
    }

    private func handleFullscreenLocked() -> ActionOutcome {
        guard let app = douyinRunningApp() else { return ActionOutcome(ok: false, error: "抖音未运行，请先点「一键开刷」") }
        let deadline = DispatchTime.now() + .milliseconds(250)
        if let err = ensureDouyinFocusedLocked(app, until: deadline) { return ActionOutcome(ok: false, error: err) }
        if fullscreenCardKind(app: app, until: deadline) == .livePreview {
            return ActionOutcome(ok: false, error: "当前是直播预览，不支持视频全屏")
        }
        guard !app.isTerminated, app.isActive else {
            return ActionOutcome(ok: false, error: "抖音已退出或不在前台，未发送全屏快捷键")
        }
        return postKeyboardTap(keyCode: 4, flags: []) ? ActionOutcome(ok: true, error: nil) : ActionOutcome(ok: false, error: "发送按键事件失败")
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

        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return ActionOutcome(ok: false, error: "创建滚轮事件失败")
        }

        guard postPixelScroll(deltaY: Int32(max(-2000, min(2000, deltaY))), at: targetPoint, source: source) else {
            return ActionOutcome(ok: false, error: "创建滚轮事件失败")
        }
        return ActionOutcome(ok: true, error: nil)
    }

    private func postPixelScroll(deltaY: Int32, at point: CGPoint, source: CGEventSource) -> Bool {
        // CoreGraphics pixel scroll uses negative wheel1 to scroll downward.
        let clampedWheelY = Int32(max(-2000, min(2000, -deltaY)))
        guard let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: clampedWheelY,
            wheel2: 0,
            wheel3: 0
        ) else {
            return false
        }
        // WindowServer routes scrolling by the live cursor, even with an explicit event location.
        let cursor = CGEvent(source: nil)?.location ?? .zero
        if hypot(cursor.x - point.x, cursor.y - point.y) > 24 {
            guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                     mouseCursorPosition: point, mouseButton: .left),
                  CGWarpMouseCursorPosition(point) == .success else { return false }
            move.post(tap: .cghidEventTap)
        }
        event.location = point
        event.post(tap: .cghidEventTap)
        return true
    }

    private func postMouseClick(at point: CGPoint, app: NSRunningApplication) -> Bool {
        dispatchPrecondition(condition: .onQueue(actionQueue))
        guard let source = CGEventSource(stateID: .hidSystemState),
              let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left),
              app.isActive, CGWarpMouseCursorPosition(point) == .success else {
            return false
        }
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        up.setIntegerValueField(.mouseEventClickState, value: 1)
        move.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.025)
        guard app.isActive else { return false }
        down.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.020)
        up.post(tap: .cghidEventTap)
        return true
    }

    private func douyinWindowBounds(pid: pid_t) -> CGRect? {
        DouyinWindow.onScreen(pid: pid)?.bounds
    }

    struct DouyinWindow {
        let bounds: CGRect
        let windowsAbove: [CGRect]

        func isVisible(at point: CGPoint) -> Bool {
            bounds.contains(point) && !windowsAbove.contains { $0.contains(point) }
        }

        static func onScreen(pid: pid_t, mainFrame: CGRect? = nil) -> Self? {
            let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
            return main(pid: pid, mainFrame: mainFrame, windows: windows)
        }

        static func main(pid: pid_t, mainFrame: CGRect? = nil, windows: [[String: Any]]) -> Self? {
            // WindowServer lists windows front to back. Keep only the obstructions above the main window.
            var above: [CGRect] = []
            var best: Self?
            var bestScore: CGFloat = 0
            for entry in windows {
                guard entry[kCGWindowLayer as String] as? Int == 0,
                      let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: bounds) else { continue }
                guard entry[kCGWindowOwnerPID as String] as? pid_t == pid else {
                    above.append(rect)
                    continue
                }
                let visible = mainFrame?.intersection(rect) ?? rect
                guard visible.width >= 120, visible.height >= 120 else { continue }
                // Match the AX main window by overlap. Only AX-less callers use the largest window.
                let area = visible.width * visible.height
                let score = mainFrame.map { area / (rect.width * rect.height + $0.width * $0.height - area) } ?? area
                if score > bestScore {
                    bestScore = score
                    best = Self(bounds: visible, windowsAbove: above)
                }
            }
            return best
        }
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
            _ = self.setSystemVolume(.set(level), using: self.readAudioState())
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
        return handleVolumeChangeLocked(.set(rawLevel))
    }

    private func handleVolumeChangeLocked(_ change: AudioState.VolumeChange) -> ActionOutcome {
        let result: ActionOutcome? = audioQueue.sync {
            let audio = readAudioState()
            return audio.volumeAdjustable ? setSystemVolume(change, using: audio) : nil
        }
        if let result { return result }
        let delta = change.fallbackDelta
        return delta == 0 ? ActionOutcome(ok: true, error: nil) : sendDouyinVolumeHotkeysLocked(delta: delta)
    }

    private func setSystemVolume(_ change: AudioState.VolumeChange, using audio: AudioState) -> ActionOutcome {
        guard audio.volumeAdjustable else {
            return ActionOutcome(ok: false, error: "当前输出不支持系统音量")
        }
        let update = audio.applying(change)
        let res = runProcess("/usr/bin/osascript", arguments: ["-e", update.script], timeoutSec: 2.0)
        if res.exitCode != 0 {
            return ActionOutcome(ok: false, error: "调节系统音量失败")
        }
        var updated = update.state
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

        return handleVolumeChangeLocked(.step(delta))
    }

    private func sendDouyinVolumeHotkeysLocked(delta: Int) -> ActionOutcome {
        if let err = ensureDouyinFocusedLocked() {
            return ActionOutcome(ok: false, error: err)
        }
        releaseSpeedHoldIfNeededLocked()
        // Keycode 24 is '=' (Shift+= raises volume); 27 is '-' (Shift+- lowers volume).
        let keyCode: CGKeyCode = delta >= 0 ? 24 : 27
        let steps = max(1, min(5, Int(round(Double(delta.magnitude) / 6.0))))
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

    /// The one entry for every change a phone can see: advances the status revision, which wakes held
    /// status requests, and refreshes the Mac window. Changes only the Mac shows use `notifyDisplayChanged`.
    private func notifyStateChanged() {
        stateLock.withLock { statusRevision &+= 1 }
        onStatusRevisionAdvance?()
        notifyDisplayChanged()
    }

    private func notifyDisplayChanged() {
        let callback = onStateDidChange
        DispatchQueue.main.async {
            callback?()
        }
    }
}

// MARK: - Douyin 8.8.1 comment panel

struct CommentNode {
    var role = "AXGroup"
    var domID = ""
    var classes: [String] = []
    var text = ""
    var url: String?
    var frame: CGRect?
    var children: [CommentNode] = []
    var element: AXUIElement?
    var selected: Bool?
    var pressable = false

    func matches(_ name: String) -> Bool {
        domID == name || classes.contains { $0.contains(name) }
    }

    var isMenuContent: Bool {
        domID.hasPrefix("tooltip_") || text.trimmingCharacters(in: .whitespacesAndNewlines) == "..."
    }

    var isLeaf: Bool { role == "AXStaticText" || role == "AXImage" }
}

enum CommentPanel {
    case open(CommentNode, CGRect)
    case closed
    case indeterminate
}

enum CommentFailure: String, LocalizedError {
    case timeout = "读取抖音评论超时，请重试"
    case unknown = "无法确认抖音评论区状态，请等页面加载后重试"
    case inactive = "请先把抖音主窗口切到前台"
    case changed = "抖音窗口或评论位置已变化，请刷新后重试"
    case target = "未找到唯一匹配的展开按钮，请刷新评论"
    case input = "未能发送评论操作"
    case unconfirmed = "未能确认评论操作已生效，请刷新评论"

    var errorDescription: String? { rawValue }
}

struct CommentSelector {
    let id: String?
    let details: (author: String, prefix: String, label: String)?

    init?(_ payload: [String: Any]) {
        func field(_ name: String) -> String? {
            (payload[name] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        id = field("id")
        if payload["id"] != nil && (id ?? "").isEmpty { return nil }
        if id == nil || ["author", "textPrefix", "expandLabel"].contains(where: { payload[$0] != nil }) {
            guard let author = field("author"), !author.isEmpty, let prefix = field("textPrefix"), id != nil || !prefix.isEmpty,
                  let label = field("expandLabel"), !label.isEmpty else { return nil }
            details = (author, prefix, label)
        } else {
            details = nil
        }
    }

    private func matchesDetails(_ item: DouyinCommentItem) -> Bool {
        guard let details else { return true }
        return item.author == details.author && item.text.hasPrefix(details.prefix) && item.expandLabel == details.label
    }

    func matchesIdentity(_ item: DouyinCommentItem) -> Bool {
        id.map { item.id == $0 } ?? matchesDetails(item)
    }

    func unique(in items: [DouyinCommentItem]) -> DouyinCommentItem? {
        let matches = items.filter(matchesIdentity)
        guard matches.count == 1, let item = matches.first, item.expandLabel != nil, matchesDetails(item) else { return nil }
        return item
    }
}

final class CommentReader {
    let deadline: DispatchTime
    // The caller can hit the deadline while the worker is still inside an AX read.
    let deadlineFailure = OSAllocatedUnfairLock(initialState: CommentFailure.timeout)
    private var readDeadline: DispatchTime
    private let limit: Int
    private var remaining: Int

    init(deadline: DispatchTime, limit: Int = 4000) {
        self.deadline = deadline
        self.readDeadline = deadline
        self.limit = limit
        self.remaining = limit
    }

    var secondsLeft: Double {
        readDeadline.secondsRemaining
    }

    private func resetPassBudget() {
        remaining = limit
    }

    func prepare(_ element: AXUIElement) throws {
        guard readDeadline.prepareAX(element, cap: 0.10) else {
            throw secondsLeft > 0 ? CommentFailure.unknown : CommentFailure.timeout
        }
    }

    // Retry only reads. A shorter confirmation window never extends the request deadline.
    func confirm(after initialDelay: TimeInterval, within interval: TimeInterval? = nil,
                 until ready: () throws -> Bool) throws {
        deadlineFailure.withLock { $0 = .unconfirmed }
        if let interval { readDeadline = min(deadline, .now() + interval) }
        defer { readDeadline = deadline }
        var delay = initialDelay
        while secondsLeft > 0 {
            Thread.sleep(forTimeInterval: max(0, min(delay, secondsLeft)))
            guard secondsLeft > 0 else { break }
            delay = 0.18
            do {
                if try ready() { return }
            } catch CommentFailure.unknown {
                continue
            } catch CommentFailure.timeout {
                // A single over-large tree can exhaust its pass while the request still has time.
                continue
            }
        }
        throw CommentFailure.unconfirmed
    }

    func values(_ names: [String], of element: AXUIElement) throws -> [Any] {
        try prepare(element)
        var output: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, .init(rawValue: 0), &output) == .success,
              let values = output as? [Any], values.count == names.count else { throw CommentFailure.unknown }
        guard secondsLeft > 0 else { throw CommentFailure.timeout }
        for raw in values where CFGetTypeID(raw as CFTypeRef) == AXValueGetTypeID() {
            let value = raw as! AXValue
            guard AXValueGetType(value) == .axError else { continue }
            var error = AXError.success
            if AXValueGetValue(value, .axError, &error), error != .attributeUnsupported && error != .noValue {
                throw CommentFailure.unknown
            }
        }
        return values
    }

    // Electron's pointer-events:none feedback layer still wins AX hit testing.
    func allowsFeedbackHit(_ node: CommentNode, depth: Int, at point: CGPoint, target: CommentNode) throws -> Bool {
        guard depth <= 2, node.matches("fullscreen_capture_feedback") else { return false }
        return try read(target).frame?.contains(point) == true
    }

    func verifyHit(at point: CGPoint, inside target: AXUIElement, app: AXUIElement,
                   window: DouyinController.DouyinWindow) throws {
        guard window.isVisible(at: point) else { throw CommentFailure.changed }
        try prepare(app)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
              var element = hit else { throw CommentFailure.changed }
        for depth in 0..<20 {
            if CFEqual(element, target) { return }
            let attributes = try values([kAXParentAttribute, "AXDOMIdentifier", "AXDOMClassList"], of: element)
            let node = CommentNode(domID: attributes[1] as? String ?? "", classes: attributes[2] as? [String] ?? [])
            if try allowsFeedbackHit(node, depth: depth, at: point, target: CommentNode(element: target)) { return }
            let parent = attributes[0]
            guard CFGetTypeID(parent as CFTypeRef) == AXUIElementGetTypeID() else { break }
            element = parent as! AXUIElement
        }
        throw CommentFailure.changed
    }

    private static let attributes = [
        kAXRoleAttribute, "AXDOMIdentifier", "AXDOMClassList", kAXPositionAttribute, kAXSizeAttribute,
        kAXChildrenAttribute, kAXValueAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXURLAttribute
    ]

    // Fetch just one level per IPC. Child references stay unread until their row is selected.
    func read(_ reference: CommentNode) throws -> CommentNode {
        guard remaining > 0, secondsLeft > 0 else { throw CommentFailure.timeout }
        remaining -= 1
        guard let element = reference.element else { return reference }
        let v = try values(Self.attributes, of: element)
        guard let role = v[0] as? String else { throw CommentFailure.unknown }
        var origin = CGPoint.zero, size = CGSize.zero
        var frame: CGRect?
        if CFGetTypeID(v[3] as CFTypeRef) == AXValueGetTypeID(), CFGetTypeID(v[4] as CFTypeRef) == AXValueGetTypeID(),
           AXValueGetValue(v[3] as! AXValue, .cgPoint, &origin), AXValueGetValue(v[4] as! AXValue, .cgSize, &size) {
            frame = CGRect(origin: origin, size: size)
        }
        let children = (v[5] as? [AXUIElement] ?? []).map { CommentNode(element: $0) }
        let labels: [Any]
        switch role {
        case "AXButton", "AXRadioButton": labels = [v[8], v[7], v[6]]
        case "AXLink", "AXImage": labels = [v[7], v[8], v[6]]
        default: labels = [v[6], v[7], v[8]]
        }
        let text = labels.compactMap { $0 as? String }.first { !$0.isEmpty } ?? ""
        let selected = role == "AXRadioButton" ? (v[6] as? NSNumber)?.intValue == 1 || v[6] as? String == "1" : nil
        return CommentNode(role: role, domID: v[1] as? String ?? "", classes: v[2] as? [String] ?? [],
                           text: text, url: (v[9] as? URL)?.absoluteString ?? v[9] as? String,
                           frame: frame, children: children, element: element, selected: selected)
    }

    func supportsPress(_ node: CommentNode) throws -> Bool {
        guard let element = node.element else { return node.pressable }
        try prepare(element)
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return false }
        return (names as? [String])?.contains(kAXPressAction) == true
    }

    func locate(in loadWindow: @autoclosure () throws -> CommentNode) rethrows -> CommentPanel {
        // The window read belongs to this pass, even if the last snapshot spent its final node.
        resetPassBudget()
        let window = try loadWindow()
        guard let bounds = window.frame, bounds.width >= 120, bounds.height >= 120 else { return .indeterminate }
        var queue = window.children.map { (node: $0, inPage: false) }
        var index = 0
        var pageReady = false, unresolvedCard = false
        while index < queue.count {
            guard index < 600, let node = try? read(queue[index].node) else { return .indeterminate }
            var inPage = queue[index].inPage
            index += 1
            if node.matches("videoSideBar") || node.matches("douyin-navigation") { continue }
            if let rect = node.frame, !rect.isEmpty, !rect.intersects(bounds) { continue }
            if node.role == "AXWebArea" {
                guard DouyinController.classifyFeedState(urlString: node.url) != .unknown,
                      let frame = node.frame?.intersection(bounds), frame.width >= 120, frame.height >= 120,
                      !node.children.isEmpty else { continue }
                pageReady = true
                inPage = true
            }
            let panel = node.matches("merge-all-comment-container")
            if inPage && (panel || node.matches("videoSideCard") || node.matches("relatedVideoCard")) {
                guard let rect = node.frame else { return .indeterminate }
                let visible = rect.intersection(bounds)
                guard visible.width >= 120, visible.height >= 120 else { continue }
                if panel { return .open(node, visible) }
                unresolvedCard = true
            }
            switch node.role {
            case "AXStaticText", "AXImage", "AXButton", "AXLink", "AXSlider", "AXTextField", "AXTextArea",
                 "AXScrollBar", "AXCheckBox", "AXRadioButton", "AXMenu", "AXMenuItem", "AXToolbar": continue
            default: queue.append(contentsOf: node.children.map { ($0, inPage) })
            }
        }
        return pageReady && !unresolvedCard && remaining > 0 && secondsLeft > 0 ? .closed : .indeterminate
    }

    // A section owns its descendants up to the next structural boundary, e.g. a tag or the list.
    private func section(_ root: CommentNode, stopAt boundary: (CommentNode) -> Bool = { _ in false }) throws -> [CommentNode] {
        var result: [CommentNode] = []
        var stack = [root]
        while let node = stack.popLast() {
            if node.isMenuContent { continue }
            result.append(node)
            if boundary(node) || node.isLeaf { continue }
            stack.append(contentsOf: try node.children.reversed().map(read))
        }
        return result
    }

    private func staticText(_ nodes: [CommentNode]) -> String {
        nodes.filter { $0.role == "AXStaticText" }.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let statusTags: Set<String> = [
        "作者回复过", "作者赞过", "作者觉得很赞", "朋友赞过", "置顶", "热评", "作者喜欢"
    ]
    private static let tagPadding = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·•・‧∙"))
    private static let mediaMarkers = ["aweme_comment", "comment_image", "emoticon", "sticker", "gif"]

    private func tagText(_ node: CommentNode) throws -> String {
        let value = staticText(try section(node))
        return (value.isEmpty ? node.text : value).trimmingCharacters(in: Self.tagPadding)
    }

    // Keep group boundaries until split labels have been identified, without re-reading their AX children.
    private func bodyLeaves(_ node: CommentNode, tags: inout [String]) throws -> [CommentNode] {
        if node.isMenuContent { return [] }
        if node.matches("comment-item-tag") {
            let tag = try tagText(node)
            if !tag.isEmpty { tags.append(tag) }
            return []
        }
        let tagCount = tags.count
        let leaves = node.isLeaf ? [node] : try node.children.flatMap { try bodyLeaves(read($0), tags: &tags) }
        guard !leaves.contains(where: { $0.role == "AXImage" }) else { return leaves }
        let value = node.children.isEmpty ? node.text : staticText(leaves)
        let tag = value.trimmingCharacters(in: Self.tagPadding)
        if tags.count > tagCount && tag.isEmpty { return [] }
        guard Self.statusTags.contains(tag) else { return leaves }
        tags.append(tag)
        return []
    }

    private func body(in blocks: ArraySlice<CommentNode>) throws
        -> (segments: [DouyinCommentSegment], images: [DouyinCommentImage], extraTags: [String]) {
        func dimension(_ value: CGFloat?) -> Int? {
            guard let value, let size = Int(exactly: value.rounded()), size > 0 else { return nil }
            return size
        }

        var segments: [DouyinCommentSegment] = []
        var images: [DouyinCommentImage] = []
        var extraTags: [String] = []
        var imageURLs = Set<String>()
        for block in blocks {
            let leaves = try bodyLeaves(block, tags: &extraTags)
            let hasText = leaves.contains { $0.role == "AXStaticText" }
            for leaf in leaves {
                if leaf.role == "AXStaticText" {
                    segments.append(.text(leaf.text))
                    continue
                }
                guard leaf.role == "AXImage" else { continue }
                let label = leaf.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let lowerLabel = label.lowercased()
                let pathLabel = lowerLabel.hasPrefix("/") || lowerLabel.hasPrefix("http://") || lowerLabel.hasPrefix("https://")
                let alt = label.isEmpty || pathLabel ? "评论图片" : label
                guard let url = leaf.url?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
                      scheme == "http" || scheme == "https", parsed.host?.isEmpty == false else {
                    segments.append(.text(alt))
                    continue
                }
                let large = leaf.frame.map { $0.width >= 38 || $0.height >= 38 } ?? false
                let namedEmoji = alt != "[图片]" && alt.wholeMatch(of: #/\[[^\[\]]+\]/#) != nil
                let lowerURL = url.lowercased()
                let animated = parsed.pathExtension.lowercased() == "gif" || lowerURL.contains("animated")
                let mediaURL = Self.mediaMarkers.contains { lowerURL.contains($0) }
                if large || pathLabel || animated || (!namedEmoji && (!hasText || mediaURL)) {
                    guard imageURLs.insert(url).inserted else { continue }
                    let frame = large ? leaf.frame : nil
                    images.append(DouyinCommentImage(url: url, alt: alt, width: dimension(frame?.width),
                                                     height: dimension(frame?.height)))
                } else {
                    segments.append(.emoji(alt: alt, url: url))
                }
            }
        }
        return (segments, images, extraTags)
    }

    func expandButton(_ node: CommentNode) throws -> CommentExpandButton? {
        guard node.role == "AXButton", node.matches("comment-reply-expand-btn") else { return nil }
        let words = try section(node).filter { $0.role == "AXStaticText" }
        let title = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = title.isEmpty ? staticText(words) : title
        guard label.contains("展开"), !label.contains("收起") else { return nil }
        return CommentExpandButton(element: node.element, label: label, frame: node.frame, textFrames: words.compactMap(\.frame))
    }

    func snapshot(panel: CommentNode, viewport: CGRect, seeking selector: CommentSelector? = nil) throws -> DouyinCommentsSnapshot {
        let header = try section(panel, stopAt: { $0.matches("comment-mainContent") })
        let title = staticText(header).replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
        let count = title.firstMatch(of: #/全部评论[（(]?([\d.]+[万千wWkK]?\+?)|([\d.]+[万千wWkK]?\+?)条评论/#)
        let total = (count?.1 ?? count?.2).map(String.init)
        guard let list = header.first(where: { $0.matches("comment-mainContent") }) else {
            return DouyinCommentsSnapshot(open: true, totalText: total)
        }
        let comments = try rows(in: listEntries(list), viewport: viewport, parentID: nil, seeking: selector)
        return DouyinCommentsSnapshot(open: true, totalText: total, comments: comments)
    }

    private func listEntries(_ list: CommentNode) throws -> [CommentNode] {
        try list.children.flatMap { reference -> [CommentNode] in
            let entry = try read(reference)
            if entry.role == "AXList" || entry.classes.contains("comment-list") {
                return try entry.children.map(read)
            }
            return [entry]
        }
    }

    private func rows(in entries: [CommentNode], viewport: CGRect, parentID: String?,
                      seeking selector: CommentSelector? = nil) throws -> [DouyinCommentItem] {
        let ordered = entries.filter { $0.role == "AXGroup" || $0.role == "AXListItem" }
            .sorted { ($0.frame?.minY ?? .infinity) < ($1.frame?.minY ?? .infinity) }
        let visible = ordered.indices.filter { ordered[$0].frame?.intersection(viewport).isEmpty == false }
        var items = try visible.compactMap { try parseRow(ordered[$0], viewport: viewport, parentID: parentID) }

        // Spend only the remaining budget on the neighbours. Return them in document order.
        let before = ordered.lastIndex { ($0.frame?.maxY ?? .infinity) <= viewport.minY }
        let after = ordered.firstIndex { ($0.frame?.minY ?? .infinity) >= viewport.maxY }
        var scanned = Set(visible)
        if remaining > 64, secondsLeft > 0.12, let after,
           let item = try? parseRow(ordered[after], viewport: viewport, parentID: parentID) {
            items.append(item)
            scanned.insert(after)
        }
        if remaining > 64, secondsLeft > 0.12, let before,
           let item = try? parseRow(ordered[before], viewport: viewport, parentID: parentID) {
            items.insert(item, at: 0)
            scanned.insert(before)
        }

        // The phone keeps earlier comments even after the Mac scrolls past them.
        if let selector, !items.contains(where: selector.matchesIdentity) {
            for index in ordered.indices where !scanned.contains(index) {
                let row = ordered[index]
                guard let item = try parseRow(row, viewport: viewport, parentID: parentID, seeking: selector),
                      selector.matchesIdentity(item) else { continue }
                if let frame = row.frame, frame.maxY <= viewport.minY { items.insert(item, at: 0) }
                else { items.append(item) }
            }
        }
        return items
    }

    private func parseRow(_ row: CommentNode, viewport: CGRect, parentID: String?,
                          seeking selector: CommentSelector? = nil) throws -> DouyinCommentItem? {
        let parts = try row.children.map(read)
        guard parts.count >= 2 else { return nil }
        let avatar = try section(parts[0])
        let content = try parts[1].children.map(read)
        guard content.count >= 4 else { return nil }

        let name = try section(content[0], stopAt: { $0.matches("comment-item-tag") })
        guard let link = name.first(where: { $0.role == "AXLink" }) else { return nil }
        let nameTags = try name.filter { $0.matches("comment-item-tag") }.map(tagText).filter { !$0.isEmpty }
        let nickname = staticText(name.filter { !$0.matches("comment-item-tag") })
        let description = link.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let portrait = avatar.first { $0.role == "AXLink" }?.text
        let bareName = portrait.flatMap { $0.hasSuffix("头像") ? String($0.dropLast(2)) : nil }
        let author: String
        if !nickname.isEmpty { author = nickname }
        else if let bareName, description == bareName + nameTags.joined() { author = bareName }
        else { author = description }
        guard !author.isEmpty else { return nil }
        if let requested = selector?.details?.author, requested != author { return nil }

        let (segments, images, extraTags) = try body(in: content.dropFirst().dropLast(2))
        var seenTags = Set<String>()
        let tags = (nameTags + extraTags).filter { seenTags.insert($0).inserted }
        let text = segments.map(\.plainText).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !images.isEmpty else { return nil }
        var keyParts = [parentID, author, text].compactMap { $0 }
        if text.isEmpty { keyParts.append(contentsOf: images.map(\.url)) }
        let id = stableID(prefix: "c", parts: keyParts)
        if let requested = selector?.id, requested != id { return nil }

        let meta = staticText(try section(content[content.count - 2]))
        let footer = try section(content[content.count - 1])
        let likes = footer.map(\.text).first { $0.wholeMatch(of: #/[1-9]\d*(?:\.\d+)?[万千wWkK]?\+?/#) != nil } ?? ""
        var button: CommentExpandButton?
        var replies: [DouyinCommentItem] = []
        if parentID == nil {
            func controlsUnder(_ node: CommentNode) throws -> [CommentNode] {
                try section(node, stopAt: { $0.role == "AXButton" || $0.matches("replyContainer") })
            }
            var controls = try parts.dropFirst(2).flatMap(controlsUnder)
            if let container = controls.first(where: { $0.matches("replyContainer") }) {
                var replyRows: [CommentNode] = []
                for entry in try listEntries(container) {
                    // Reply rows have an avatar and a content group. A footer group can also contain several buttons.
                    if (entry.role == "AXGroup" || entry.role == "AXListItem"), entry.children.count >= 2,
                       try read(entry.children[1]).children.count >= 4 {
                        replyRows.append(entry)
                    } else {
                        controls += try controlsUnder(entry)
                    }
                }
                replies = try rows(in: replyRows, viewport: viewport, parentID: id)
            }
            let buttons = try controls.compactMap(expandButton)
            if buttons.count == 1 { button = buttons.first }
        }
        return DouyinCommentItem(id: id, author: author, avatarUrl: avatar.first { $0.role == "AXImage" }?.url,
                                 segments: segments, images: images, text: text, meta: meta, likes: likes, tags: tags,
                                 expandButton: button, replies: replies)
    }
}

protocol SeriesControls {
    func window() throws -> CommentNode
    func press(_ node: CommentNode) throws
    func scroll(_ node: CommentNode, in viewport: CGRect, delta: Int32) throws
}

extension DouyinController {
    func commentsSnapshot(_ action: CommentAction? = nil, payload: [String: Any] = [:]) -> DouyinCommentsSnapshot {
        let selector = action == .expand ? CommentSelector(payload) : nil
        if action == .expand && selector == nil {
            return DouyinCommentsSnapshot(error: "展开回复需要有效的 id，或完整的作者、正文开头和按钮文字")
        }
        if isDryRunSmokeTest { return DouyinCommentsSnapshot(open: action != nil && action != .close) }
        guard isAccessibilityTrusted() else { return DouyinCommentsSnapshot(error: "请先在 Mac 授予辅助功能权限") }
        guard let app = douyinRunningApp() else { return DouyinCommentsSnapshot(error: "抖音未运行，请先点「一键开刷」") }

        // Include queueing, AX calls and confirmation in one request deadline.
        let reader = CommentReader(deadline: .now() + (action == .expand ? 4.2 : 2.6))
        var result = DouyinCommentsSnapshot()
        let work = DispatchWorkItem {
            do { try self.performCommentAction(action, app: app, reader: reader, selector: selector, result: &result) }
            catch { result.error = error.localizedDescription }
        }
        commentQueue.async(execute: work)
        guard work.wait(timeout: reader.deadline) == .success else {
            return DouyinCommentsSnapshot(error: reader.deadlineFailure.withLock { $0.rawValue })
        }
        return result
    }

    // Both drawers belong to the same main window. Never send input after a focus or window change.
    private final class PanelSession: SeriesControls {
        let controller: DouyinController
        let reader: CommentReader
        let app: NSRunningApplication
        let axApp: AXUIElement
        let requiresFocus: Bool
        private var originalWindow: AXUIElement?

        init(_ controller: DouyinController, app: NSRunningApplication, reader: CommentReader, requiresFocus: Bool) throws {
            self.controller = controller
            self.reader = reader
            self.app = app
            self.requiresFocus = requiresFocus
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            self.axApp = axApp
            try controller.feedQueue.sync {
                try reader.prepare(axApp)
                controller.configureElectron(axApp, pid: pid)
            }
        }

        func window() throws -> CommentNode { try window(hit: nil) }

        private func window(hit: (CGPoint, AXUIElement)?) throws -> CommentNode {
            let refs = try reader.values([kAXMainWindowAttribute, kAXFocusedWindowAttribute], of: axApp)
            guard !app.isHidden, !app.isTerminated, CFGetTypeID(refs[0] as CFTypeRef) == AXUIElementGetTypeID() else {
                throw CommentFailure.unknown
            }
            let main = refs[0] as! AXUIElement
            if let originalWindow, !CFEqual(main, originalWindow) { throw CommentFailure.changed }
            if requiresFocus && (!app.isActive || !CFEqual(main, refs[1] as CFTypeRef)) {
                throw CommentFailure.inactive
            }
            originalWindow = main
            var node = try reader.read(CommentNode(element: main))
            guard let frame = node.frame, let screenWindow = DouyinWindow.onScreen(pid: app.processIdentifier, mainFrame: frame) else {
                throw CommentFailure.unknown
            }
            if let (point, target) = hit {
                try reader.verifyHit(at: point, inside: target, app: axApp, window: screenWindow)
            }
            node.frame = screenWindow.bounds
            return node
        }

        func send<T>(hit: (CGPoint, AXUIElement)? = nil, _ post: () throws -> T) throws -> T {
            _ = try window(hit: hit)
            // A busy queue must never turn a verified position into a delayed click.
            let freshUntil = min(reader.deadline, .now() + .milliseconds(60))
            return try controller.actionQueue.sync {
                guard DispatchTime.now() < freshUntil, app.isActive else { throw CommentFailure.changed }
                controller.releaseSpeedHoldIfNeededLocked()
                return try post()
            }
        }

        func press(_ node: CommentNode) throws {
            guard let element = node.element else { throw CommentFailure.changed }
            try send {
                try reader.prepare(element)
                guard AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else { throw CommentFailure.input }
            }
        }

        func scroll(_ node: CommentNode, in viewport: CGRect, delta: Int32) throws {
            let point = CGPoint(x: viewport.midX, y: viewport.midY)
            guard let element = node.element, viewport.width >= 12, viewport.height >= 12 else { throw CommentFailure.changed }
            try send(hit: (point, element)) {
                guard let source = CGEventSource(stateID: .hidSystemState),
                      controller.postPixelScroll(deltaY: delta, at: point, source: source) else { throw CommentFailure.input }
            }
        }
    }

    private func performCommentAction(_ action: CommentAction?, app: NSRunningApplication, reader: CommentReader,
                                      selector: CommentSelector?, result: inout DouyinCommentsSnapshot) throws {
        let session = try PanelSession(self, app: app, reader: reader, requiresFocus: action != nil)
        typealias Panel = (node: CommentNode, viewport: CGRect)
        func locate() throws -> Panel? {
            switch try reader.locate(in: session.window()) {
            case .open(let node, let rect): return (node, rect)
            case .closed: return nil
            case .indeterminate: throw CommentFailure.unknown
            }
        }

        let panel = try locate()
        if action == .open || action == .close {
            let wantOpen = action == .open
            let toggle = (panel != nil) != wantOpen
            if toggle {
                try session.send {
                    let down = postKeyboardEvent(keyCode: 7, keyDown: true, flags: [])
                    guard postKeyboardEvent(keyCode: 7, keyDown: false, flags: []) && down else { throw CommentFailure.input }
                }
            }
            if !wantOpen {
                if toggle { try reader.confirm(after: 0.10) { try locate() == nil } }
                return
            }
            func loaded(_ next: Panel?) throws -> Bool {
                guard let next else { return false }
                result = try reader.snapshot(panel: next.node, viewport: next.viewport)
                return !result.comments.isEmpty || result.totalText == "0"
            }
            if try !loaded(panel) {
                try reader.confirm(after: 0.10) { try loaded(locate()) }
            }
            return
        }
        guard var current = panel else {
            if action == .more || action == .expand { throw CommentFailure.changed }
            return
        }
        result.open = true
        func refresh(seeking target: CommentSelector? = nil) throws {
            guard let next = try locate() else { throw CommentFailure.changed }
            current = next
            result = try reader.snapshot(panel: next.node, viewport: next.viewport, seeking: target)
        }

        func scroll(_ delta: Int32) throws {
            try session.scroll(current.node, in: current.viewport, delta: delta)
        }
        if action == .more {
            try scroll(600)
            try reader.confirm(after: 0.30) {
                try refresh()
                return true
            }
            return
        }

        result = try reader.snapshot(panel: current.node, viewport: current.viewport, seeking: selector)
        guard action == .expand, let selector else { return }
        guard let selected = selector.unique(in: result.comments) else { throw CommentFailure.target }

        // Electron can replace the AX element while scrolling. Re-bind by comment and label before each input.
        typealias LiveButton = (item: DouyinCommentItem, element: AXUIElement, frame: CGRect?, point: CGPoint?)
        func liveButton() throws -> LiveButton {
            guard let item = selector.unique(in: result.comments), item.id == selected.id,
                  item.expandLabel == selected.expandLabel, let element = item.expandButton?.element else {
                throw CommentFailure.target
            }
            let freshPanel = try reader.read(current.node)
            guard let bounds = freshPanel.frame,
                  let button = try reader.expandButton(reader.read(CommentNode(element: element))),
                  button.label == item.expandLabel else {
                throw CommentFailure.changed
            }
            return (item, element, button.frame, button.clickPoint(in: bounds.intersection(current.viewport)))
        }
        func perform(_ action: String, on element: AXUIElement) throws -> AXError {
            try reader.prepare(element)
            return try session.send { AXUIElementPerformAction(element, action as CFString) }
        }

        var live = try liveButton()
        if live.point == nil, try perform("AXScrollToVisible", on: live.element) == .success {
            Thread.sleep(forTimeInterval: 0.12)
            try refresh(seeking: selector)
            live = try liveButton()
        }
        // Pixel scroll is capped at 2,000 per event. Continue only while closing a longer gap.
        while live.point == nil, let frame = live.frame, !frame.isEmpty {
            let delta = (frame.midY - current.viewport.midY).rounded()
            guard delta.isFinite, delta != 0 else { break }
            let step = max(-2000, min(2000, delta))
            try scroll(Int32(step))
            Thread.sleep(forTimeInterval: 0.20)
            try refresh(seeking: selector)
            live = try liveButton()
            guard step != delta, let next = live.frame, abs(next.midY - current.viewport.midY) < abs(delta) else { break }
        }

        // Scrolling can expose already-loaded replies. Compare against the row just before pressing.
        let target = live.item
        func expanded() throws -> Bool {
            try refresh(seeking: selector)
            return result.expanded(target)
        }
        if let point = live.point {
            try session.send(hit: (point, live.element)) {
                guard reader.secondsLeft > 0.045, postMouseClick(at: point, app: app) else { throw CommentFailure.input }
            }
            do {
                try reader.confirm(after: 0.20, within: 2.2, until: expanded)
                return
            } catch CommentFailure.unconfirmed {
                guard reader.secondsLeft > 0 else { throw CommentFailure.unconfirmed }
            }

            // A late click may already have replaced the button. Only press the original action again.
            do {
                if try expanded() { return }
                if reader.secondsLeft > 0.20, let fallback = try? liveButton() {
                    _ = try perform(kAXPressAction, on: fallback.element)
                }
            } catch CommentFailure.unknown {
                // A transient AX read failure is not evidence that the click missed.
            }
        } else if try perform(kAXPressAction, on: live.element) != .success {
            throw CommentFailure.input
        }
        try reader.confirm(after: 0.20, until: expanded)
    }
}

// MARK: - Douyin 8.8.1 series drawer

private func seriesName(_ text: String) -> String? {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let prefix = ["合集：", "合集:", "合集·"].first(where: value.hasPrefix) else { return nil }
    let name = value.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? nil : name
}

private struct SeriesView {
    var sideWidth: CGFloat = 0
    var entry: CommentNode?
    var tab: CommentNode?
    var closeButtons: [CommentNode] = []
    var list: CommentNode?
    var viewport = CGRect.null
    var rowGroups: [[CommentNode]] = []
    var snapshot = DouyinSeriesSnapshot()

    var sideOpen: Bool { sideWidth >= 120 }
    var collapsed: Bool { sideWidth <= 10 }
    var loaded: Bool { snapshot.open && !snapshot.episodes.isEmpty }
}

extension CommentReader {
    // Several preloaded players can share a frame. Only the active one's entry text survives clipping.
    private func seriesRoots(in window: CommentNode, entryOnly: Bool) throws -> (players: [CommentNode], side: CommentNode?) {
        guard let bounds = window.frame, bounds.width >= 120, bounds.height >= 120 else { throw CommentFailure.unknown }
        var queue = window.children.map { ($0, false) }
        var index = 0, pageReady = false
        var players = [CommentNode]()
        var side: CommentNode?
        var largest: CGFloat = 0
        while index < queue.count {
            guard index < 600 else { throw CommentFailure.timeout }
            let (reference, inPage) = queue[index]
            index += 1
            var node = try read(reference)
            if node.matches("douyin-navigation") || node.matches("videoSideBar") || node.matches("video-info-wrap") { continue }
            let visible = node.frame?.intersection(bounds) ?? .null
            if node.role == "AXWebArea" {
                guard DouyinController.classifyFeedState(urlString: node.url) != .unknown,
                      visible.width >= 120, visible.height >= 120, !node.children.isEmpty else { continue }
                pageReady = true
            }
            if inPage && (node.matches("videoSideCard") || node.matches("relatedVideoCard")) {
                guard !entryOnly else { continue }
                guard let rect = node.frame else { throw CommentFailure.unknown }
                if visible.width >= 120 && visible.height >= 120 {
                    node.frame = visible
                    return ([], node)
                }
                // Keep intermediate widths distinct from the 1pt remnant after the closing animation.
                if rect.width > 10 && rect.width < 120 && visible.height >= 120 { side = node }
                continue
            }
            if let rect = node.frame, !rect.isEmpty, visible.isEmpty { continue }
            if inPage && (node.domID == "sliderVideo" || node.classes.contains("sliderVideo")) {
                guard visible.width >= 120, visible.height >= 120 else { continue }
                let area = visible.width * visible.height
                if area >= largest {
                    if area > largest { players.removeAll() }
                    largest = area
                    node.frame = visible
                    players.append(node)
                }
                if entryOnly { continue }
            }
            if node.isLeaf || ["AXButton", "AXLink", "AXSlider", "AXTextField", "AXTextArea", "AXRadioButton",
                               "AXScrollBar", "AXToolbar", "AXMenu", "AXMenuItem"].contains(node.role) { continue }
            queue.append(contentsOf: node.children.map { ($0, inPage || node.role == "AXWebArea") })
        }
        guard pageReady else { throw CommentFailure.unknown }
        return (players, side)
    }

    private func seriesEntry(in players: [CommentNode]) throws -> (name: String, button: CommentNode)? {
        var queue = players.map { (node: $0, viewport: $0.frame ?? .null, inInfo: false) }
        var index = 0
        while index < queue.count {
            let (parent, viewport, inInfo) = queue[index]
            index += 1
            for reference in parent.children {
                let node = try read(reference)
                if inInfo && node.role == "AXStaticText", let name = seriesName(node.text),
                   let visible = node.frame?.intersection(viewport), visible.height >= 10, visible.width >= 10,
                   parent.role == "AXGroup", try supportsPress(parent) {
                    return (name, parent)
                }
                guard node.role == "AXGroup", !node.matches("videoSideCard"), !node.matches("videoSideBar"),
                      !node.matches("sliderVideo") else { continue }
                queue.append((node, viewport, inInfo || node.matches("video-info-wrap")))
            }
        }
        return nil
    }

    func visibleSeriesTitle(in window: CommentNode) throws -> String? {
        try seriesEntry(in: seriesRoots(in: window, entryOnly: true).players)?.name
    }

    fileprivate func seriesView(in loadWindow: @autoclosure () throws -> CommentNode, includeRows: Bool = true) throws -> SeriesView {
        resetPassBudget()
        let roots = try seriesRoots(in: loadWindow(), entryOnly: false)
        var view = SeriesView()
        guard let card = roots.side, let bounds = card.frame else {
            if includeRows, let entry = try seriesEntry(in: roots.players) {
                view.snapshot.title = entry.name
                view.entry = entry.button
            }
            return view
        }
        view.sideWidth = bounds.width
        guard view.sideOpen else { return view }
        let header = try section(card) { $0.role == "AXList" || $0.matches("merge-all-comment-container") }
        view.tab = header.first { $0.role == "AXRadioButton" && $0.text == "合集" }
        view.snapshot.title = header.lazy.filter { $0.role == "AXLink" || $0.role == "AXStaticText" }
            .compactMap { seriesName($0.text) }.first
        guard !header.contains(where: { $0.matches("merge-all-comment-container") }),
              view.tab?.selected ?? (view.snapshot.title != nil) else { return view }

        view.snapshot.open = true
        let corner = CGPoint(x: bounds.maxX, y: bounds.minY)
        view.closeButtons = header.compactMap { node -> (CommentNode, CGFloat)? in
            guard node.role == "AXImage" || node.role == "AXButton", let rect = node.frame,
                  (18...50).contains(rect.width), (18...50).contains(rect.height),
                  (0...56).contains(corner.x - rect.midX), (0...56).contains(rect.midY - corner.y) else { return nil }
            return (node, hypot(corner.x - rect.midX, rect.midY - corner.y))
        }.sorted { $0.1 < $1.1 }.map(\.0)

        let text = staticText(header).filter { !$0.isWhitespace }
        view.snapshot.totalText = text.firstMatch(of: #/(?:更新至第|共)\d+集/#).map { String($0.output) }
        guard includeRows, let list = header.first(where: { $0.role == "AXList" }) else { return view }
        view.list = list
        view.viewport = list.frame?.intersection(bounds) ?? .null
        let entries = try section(list) { $0.matches("related-list-item-in-small-card") }
        for row in entries where row.matches("related-list-item-in-small-card") {
            let parts = try section(row)
            let image = parts.first { $0.role == "AXImage" }
            let heading = parts.first { $0.role == "AXHeading" }
            let title = [heading?.text, image?.text].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            // A partial row must not shift later indices or make "next" skip an episode.
            guard let title else { throw CommentFailure.unknown }
            let labels = parts.filter { $0.role == "AXStaticText" }.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            let playing = parts.contains { $0.classes.contains("video-playing-item") } || labels.contains("播放中")
            let duration = labels.first { $0.wholeMatch(of: #/(?:\d+:)?\d{1,3}:[0-5]\d/#) != nil } ?? ""
            let cover = image?.url.flatMap { raw -> String? in
                guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased()),
                      url.host?.isEmpty == false else { return nil }
                return raw
            }
            view.snapshot.episodes.append(DouyinSeriesEpisode(index: view.snapshot.episodes.count + 1,
                title: title, duration: duration, coverUrl: cover, playing: playing))
            view.rowGroups.append(parts.dropFirst().filter { $0.role == "AXGroup" })
        }
        return view
    }
}

private struct SeriesSelector {
    let id: String?
    let index: Int?
    let title: String?

    init?(_ payload: [String: Any]) {
        id = (payload["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        title = (payload["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        index = payload["index"] as? Int
        if let raw = payload["index"] as? NSNumber, CFGetTypeID(raw) == CFBooleanGetTypeID() { return nil }
        guard payload["id"] == nil || id?.isEmpty == false,
              payload["title"] == nil || title?.isEmpty == false,
              payload["index"] == nil || (index ?? 0) > 0,
              id != nil || index != nil || title != nil else { return nil }
    }

    func unique(in episodes: [DouyinSeriesEpisode]) -> DouyinSeriesEpisode? {
        let matches = episodes.filter { item in
            (id == nil || item.id == id) && (index == nil || item.index == index) && (title == nil || item.title == title)
        }
        return matches.count == 1 ? matches.first : nil
    }
}

private extension CommentFailure {
    var seriesMessage: String {
        switch self {
        case .timeout: return "读取抖音合集超时，请重试"
        case .unknown: return "无法确认抖音选集状态，请等页面加载后重试"
        case .inactive: return rawValue
        case .changed: return "抖音窗口或选集位置已变化，请刷新后重试"
        case .target: return "未找到唯一匹配的分集，请刷新选集"
        case .input: return "未能发送选集操作"
        case .unconfirmed: return "未能确认选集操作已生效，请刷新选集"
        }
    }
}

extension DouyinController {
    // Runs only on feedQueue, after Electron accessibility has been configured for this PID.
    private func probeSeriesTitle(pid: pid_t) -> String? {
        let reader = CommentReader(deadline: .now() + .milliseconds(350), limit: 220)
        let app = AXUIElementCreateApplication(pid)
        guard let main = attribute(kAXMainWindowAttribute, of: app, until: reader.deadline),
              CFGetTypeID(main) == AXUIElementGetTypeID(),
              let window = try? reader.read(CommentNode(element: (main as! AXUIElement))) else { return nil }
        return try? reader.visibleSeriesTitle(in: window)
    }

    func seriesSnapshot(_ action: SeriesAction? = nil, payload: [String: Any] = [:]) -> DouyinSeriesSnapshot {
        let selector = action == .select ? SeriesSelector(payload) : nil
        if action == .select && selector == nil {
            return DouyinSeriesSnapshot(error: "选集需要有效的 id、正整数 index 或分集标题 title")
        }
        if !isDryRunSmokeTest && !isAccessibilityTrusted() {
            return DouyinSeriesSnapshot(error: "请先在 Mac 授予辅助功能权限")
        }
        let reader = CommentReader(deadline: .now() + (action == .next || action == .select ? 4.2 : 2.6))
        var result = DouyinSeriesSnapshot()
        let work = DispatchWorkItem {
            do {
                let controls: SeriesControls
                if self.isDryRunSmokeTest {
                    guard let dryRun = self.dryRunSeries else { throw CommentFailure.unknown }
                    controls = dryRun
                } else {
                    guard let app = self.douyinRunningApp() else {
                        result.error = "抖音未运行，请先点「一键开刷」"
                        return
                    }
                    controls = try PanelSession(self, app: app, reader: reader, requiresFocus: action != nil)
                }
                try reader.performSeriesAction(action, selector: selector, controls: controls, result: &result)
            } catch let failure as CommentFailure {
                result.error = failure.seriesMessage
            } catch {
                result.error = error.localizedDescription
            }
        }
        commentQueue.async(execute: work)
        guard work.wait(timeout: reader.deadline) == .success else {
            return DouyinSeriesSnapshot(error: reader.deadlineFailure.withLock { $0.seriesMessage })
        }
        return result
    }
}

private extension CommentReader {
    func performSeriesAction(_ action: SeriesAction?, selector: SeriesSelector?, controls: SeriesControls,
                             result: inout DouyinSeriesSnapshot) throws {
        var view = try seriesView(in: controls.window(), includeRows: action != .close)
        result = view.snapshot
        guard let action else { return }

        func refresh() throws {
            view = try seriesView(in: controls.window(), includeRows: action != .close)
            result = view.snapshot
        }
        if !view.sideOpen && !view.collapsed {
            try confirm(after: 0.08) {
                try refresh()
                return view.sideOpen || view.collapsed
            }
        }
        func close() throws {
            guard view.snapshot.open else { return }
            guard let button = try view.closeButtons.first(where: supportsPress) else {
                result.error = "未找到选集面板的关闭按钮"
                return
            }
            try controls.press(button)
            try confirm(after: 0.10) {
                try seriesView(in: controls.window(), includeRows: false).collapsed
            }
            result.open = false
        }
        if action == .close {
            try close()
            return
        }
        if action == .more && !view.snapshot.open {
            result.error = "请先打开选集"
            return
        }

        let autoClose = action == .next && !view.sideOpen
        if !view.snapshot.open {
            guard let button = view.sideOpen ? view.tab : view.entry else {
                result.error = "当前视频没有合集"
                return
            }
            guard try supportsPress(button) else { throw CommentFailure.input }
            try controls.press(button)
        }
        if !view.loaded || (action == .next && result.currentIndex == nil) {
            try confirm(after: 0.12) {
                try refresh()
                return view.loaded && (action != .next || result.currentIndex != nil)
            }
        }
        if action == .open { return }

        let title = result.title
        func refreshList() throws -> Bool {
            try refresh()
            if let title, let current = result.title, title != current { throw CommentFailure.changed }
            return view.loaded
        }
        func scroll(_ delta: Int32) throws {
            guard let list = view.list, !view.viewport.isEmpty else { throw CommentFailure.changed }
            try controls.scroll(list, in: view.viewport, delta: delta)
        }
        if action == .more {
            let previousCount = result.episodes.count
            let total = result.totalCount
            try scroll(600)
            let settled = DispatchTime.now() + .milliseconds(900)
            try confirm(after: 0.30) {
                guard try refreshList() else { return false }
                return result.episodes.count > previousCount || total == previousCount || DispatchTime.now() >= settled
            }
            return
        }

        let target: DouyinSeriesEpisode
        if action == .next {
            guard let current = result.currentIndex else { throw CommentFailure.unknown }
            if current == result.episodes.count {
                // One scroll can reveal another batch. Do not call a known incomplete list the last episode.
                let playingID = result.episodes[current - 1].id
                let total = result.totalCount
                try scroll(320)
                let settled = DispatchTime.now() + .milliseconds(850)
                try confirm(after: 0.30) {
                    guard try refreshList(), let marked = result.currentIndex else { return false }
                    guard marked == current, result.episodes[marked - 1].id == playingID else { throw CommentFailure.changed }
                    if result.episodes.count > current { return true }
                    if let count = result.totalCount ?? total { return count == current }
                    return DispatchTime.now() >= settled
                }
                if current == result.episodes.count {
                    if autoClose { try close() }
                    if result.error == nil { result.error = "已是合集最新一集" }
                    return
                }
            }
            target = result.episodes[current]
        } else {
            guard let match = selector?.unique(in: result.episodes) else { throw CommentFailure.target }
            target = match
        }
        if result.currentIndex != target.index {
            guard let group = try view.rowGroups[target.index - 1].first(where: supportsPress) else {
                throw CommentFailure.target
            }
            try controls.press(group)
            try confirm(after: 0.15) {
                try refreshList() && result.currentIndex == target.index && result.episodes[target.index - 1].id == target.id
            }
        }
        if autoClose { try close() }
    }
}
