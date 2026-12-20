import Combine
import Foundation
import SwiftUI
import UIKit

enum PanelBusy: Equatable, Sendable { case loading, more, next, item(String) }

struct PanelState<Item: Equatable & Sendable>: Equatable, Sendable {
    var isOpen = false, title = "", totalText = "", items: [Item] = [], error: String?, busy: PanelBusy?
    func with(_ busy: PanelBusy) -> Self {
        var next = self
        (next.busy, next.error) = (busy, nil)
        return next
    }
}

@MainActor
final class CouchSwipeStore: ObservableObject {
    enum CommentCommand { case open, refresh, more, expand(DouyinCommentItem) }
    enum SeriesCommand { case open, refresh, more, next, select(DouyinSeriesEpisode) }

    @Published var themePreference: ThemePreference { didSet { save(oldValue, themePreference, themePreference.rawValue, "themePreference") } }
    @Published var commentFontSize: CommentFontSize { didSet { save(oldValue, commentFontSize, commentFontSize.rawValue, "commentFontSize") } }
    @Published var quitDouyinOnSleep: Bool { didSet { save(oldValue, quitDouyinOnSleep, quitDouyinOnSleep, "quitDouyinOnSleep") } }
    @Published var glassOpacity: Int {
        didSet {
            let c = GlassLevel(percent: glassOpacity).percent
            if glassOpacity != c { glassOpacity = c } else { save(oldValue, c, c, "glassOpacity") }
        }
    }
    @Published private(set) var tonightSwipeCount: Int
    @Published private(set) var linkState: ConnectionLinkState = .offline
    @Published private(set) var status: RemoteStatus? {
        didSet { syncSleep(remaining: status?.sleepTimerRemainingSec ?? 0, total: status?.sleepTimerTotalSec ?? 0) }
    }
    @Published private(set) var sleepDeadline: Date?
    @Published private(set) var toastMessage: ToastNotice?
    @Published private(set) var isPairing = false
    @Published private(set) var isStarting = false
    @Published private(set) var speedHolding = false
    @Published private(set) var pendingVolume: Int?
    @Published private var connection: RemoteConnection?
    @Published private(set) var commentsPanel = PanelState<DouyinCommentItem>()
    @Published private(set) var seriesPanel = PanelState<DouyinSeriesEpisode>()

    var volume: Int? { pendingVolume ?? status?.volume }
    var isPaired: Bool { connection != nil }
    var commentsOpen: Bool { commentsPanel.isOpen }
    var seriesOpen: Bool { seriesPanel.isOpen }
    var activeSleepMinutes: Int? { sleepDeadline != nil && sleepTotalSec > 0 && sleepTotalSec % 60 == 0 ? sleepTotalSec / 60 : nil }
    private var panelBusy: Bool { commentsPanel.busy != nil || seriesPanel.busy != nil }

    private let defaults = UserDefaults.standard, client = RemoteClient.shared, bonjour = BonjourBrowser()
    private var sleepTotalSec = 0, discovered: Endpoint?
    private var connectionGen = 0, pairingAttempt = 0, requestSeq = 0, lastStatusSeq = 0, panelGen = 0, pendingScroll = 0
    private var night: Date, confirmedSwipes: Int, lastAction: (name: String, time: ContinuousClock.Instant)?
    private var pollTask, toastTask, watchTask, speedWatchdog, volumeTask, scrollTask: Task<Void, Never>?

    init() {
        themePreference = ThemePreference(rawValue: defaults.string(forKey: "themePreference") ?? "") ?? .system
        commentFontSize = CommentFontSize(rawValue: defaults.string(forKey: "commentFontSize") ?? "") ?? .medium
        quitDouyinOnSleep = defaults.object(forKey: "quitDouyinOnSleep") as? Bool ?? true
        glassOpacity = GlassLevel(percent: defaults.object(forKey: "glassOpacity") as? Int ?? 50).percent
        night = defaults.object(forKey: "swipeNight") as? Date ?? .distantPast
        confirmedSwipes = max(0, defaults.integer(forKey: "tonightSwipeCount"))
        tonightSwipeCount = confirmedSwipes
        let host = defaults.string(forKey: "savedHost") ?? ""
        connection = RemoteConnection(
            scheme: defaults.string(forKey: "savedScheme") ?? "http", host: host,
            port: defaults.object(forKey: "savedPort") as? Int ?? PairingPayload.defaultPort, token: defaults.string(forKey: "token") ?? ""
        )
        if !host.isEmpty && connection == nil { defaults.removeObject(forKey: "savedHost") }
        rollNight()
        bonjour.onEndpoint = { [weak self] in self?.discovered = $0 }
    }

    private func publish<T: Equatable>(_ path: ReferenceWritableKeyPath<CouchSwipeStore, T>, _ value: T) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }
    private func mutate<T: Equatable>(_ path: ReferenceWritableKeyPath<CouchSwipeStore, T>, _ body: (inout T) -> Void) {
        var copy = self[keyPath: path]
        body(&copy)
        publish(path, copy)
    }
    private func save<T: Equatable>(_ old: T, _ current: T, _ raw: Any, _ key: String) {
        if old != current { defaults.set(raw, forKey: key) }
    }

    /// Polling jitter under 1.5s never moves the deadline, so the countdown never steps backwards.
    private func syncSleep(remaining: Int, total: Int) {
        sleepTotalSec = total
        guard remaining > 0 else { return publish(\.sleepDeadline, nil) }
        let target = Date().addingTimeInterval(TimeInterval(remaining))
        if sleepDeadline.map({ abs(target.timeIntervalSince($0)) >= 1.5 }) ?? true { publish(\.sleepDeadline, target) }
    }
    func sleepRemaining(at date: Date) -> Int { sleepDeadline.map { max(0, Int($0.timeIntervalSince(date).rounded(.up))) } ?? 0 }
    static func formatCountdown(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond(padMinuteToLength: 2)))
    }
    private func checkAttempt(_ attempt: Int) throws {
        guard attempt == pairingAttempt, !Task.isCancelled else { throw RemoteError.superseded }
    }

    func pair(with raw: String) async throws {
        guard let payload = PairingPayload.parse(raw) else { throw RemoteError.invalidPayload }
        pairingAttempt += 1
        let attempt = pairingAttempt
        publish(\.isPairing, true)
        if !isPaired { publish(\.linkState, .connecting) }
        defer {
            if attempt == pairingAttempt {
                publish(\.isPairing, false)
                if !isPaired && linkState == .connecting { publish(\.linkState, .offline) }
            }
        }
        do {
            guard let candidate = await resolve(payload, attempt: attempt) else { throw RemoteError.noEndpoint }
            try checkAttempt(attempt)
            let verified = try await client.status(candidate)
            try checkAttempt(attempt)
            resetControls()
            connectionGen += 1
            publish(\.connection, candidate)
            for (k, v) in [("savedHost", candidate.host as Any), ("savedPort", candidate.port), ("savedScheme", candidate.scheme), ("token", candidate.token)] {
                defaults.set(v, forKey: k)
            }
            publish(\.status, verified)
            publish(\.linkState, .connected)
        } catch {
            try checkAttempt(attempt)
            let err = error as? RemoteError
            if err == .unauthorized && !isPaired { publish(\.linkState, .unauthorized) }
            throw err == .noEndpoint || err == .unauthorized ? err! : err == .invalidResponse ? .invalidStatus : .offline
        }
    }

    private func resolve(_ p: PairingPayload, attempt: Int) async -> RemoteConnection? {
        if !p.host.isEmpty && !p.isLocal { return RemoteConnection(scheme: p.scheme, host: p.host, port: p.port, token: p.token) }
        if let c = connection, p.host.isEmpty || PairingPayload.isLANIPv4(c.host) {
            return RemoteConnection(scheme: p.scheme == "https" ? "https" : c.scheme, host: c.host, port: c.port, token: p.token)
        }
        if discovered == nil {
            bonjour.restart()
            let deadline = ContinuousClock.now + .milliseconds(2500)
            while discovered == nil && ContinuousClock.now < deadline {
                guard attempt == pairingAttempt, !Task.isCancelled else { return nil }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        return discovered.flatMap { RemoteConnection(scheme: p.scheme, host: $0.host, port: $0.port, token: p.token) }
    }

    func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "couchswipe" else { return }
        Task {
            do {
                try await pair(with: url.absoluteString)
                notify("已连接 Mac")
            } catch RemoteError.superseded {} catch { notify(error.localizedDescription, .warning) }
        }
    }

    func handleScenePhase(_ phase: ScenePhase) {
        let active = phase == .active
        UIApplication.shared.isIdleTimerDisabled = active
        pollTask?.cancel()
        pollTask = nil
        if active {
            bonjour.restart()
            if isPaired && linkState == .offline { publish(\.linkState, .connecting) }
            pollTask = Task { [weak self] in
                while !Task.isCancelled, let self {
                    self.rollNight()
                    if !self.isStarting { await self.refreshStatus() }
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        } else {
            setSpeedHold(false)
            guard phase == .background else { return }
            bonjour.stop()
            resetStreams()
            watchTask?.cancel()
            pairingAttempt += 1
            publish(\.isPairing, false)
            if !isPaired { publish(\.linkState, .offline) }
        }
    }

    private func notify(_ message: String, _ kind: ToastNotice.Kind = .normal) {
        toastTask?.cancel()
        toastMessage = ToastNotice(message: message, kind: kind)
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(kind == .warning ? 3 : 2))
            if !Task.isCancelled { self?.publish(\.toastMessage, nil) }
        }
    }

    private func request<R: Decodable & Sendable>(
        _ path: String, body: Data? = nil, timeout: TimeInterval = 6, extractStatus: (R) -> RemoteStatus? = { _ in nil }
    ) async throws -> R {
        guard let connection else { throw RemoteError.notPaired }
        requestSeq += 1
        let gen = connectionGen, seq = requestSeq
        do {
            let value: R = try await client.request(connection, path: path, body: body, timeout: timeout)
            try Task.checkCancellation()
            guard gen == connectionGen else { throw CancellationError() }
            if let snapshot = extractStatus(value), snapshot.isValid, seq >= lastStatusSeq {
                lastStatusSeq = seq
                publish(\.status, snapshot)
                publish(\.linkState, .connected)
            }
            return value
        } catch {
            guard !Task.isCancelled, gen == connectionGen else { throw CancellationError() }
            if seq >= lastStatusSeq, let failure = error as? RemoteError {
                lastStatusSeq = seq
                if failure == .unauthorized { publish(\.linkState, .unauthorized) }
                else if [.offline, .timeout, .invalidResponse].contains(failure) { publish(\.linkState, .offline) }
            }
            throw error
        }
    }

    private func fetchStatus() async throws -> RemoteStatus {
        let s: RemoteStatus = try await request("/api/status", timeout: 3) { $0 }
        guard s.isValid else { throw RemoteError.invalidResponse }
        return s
    }
    func refreshStatus() async { if isPaired { _ = try? await fetchStatus() } }

    @discardableResult
    private func post(_ action: String, extra: [String: Any] = [:], timeout: TimeInterval = 6, sleep: Bool = false) async throws -> ActionReceipt {
        var payload = extra
        payload[sleep ? "mode" : "action"] = action
        guard JSONSerialization.isValidJSONObject(payload) else { throw RemoteError.rejected("操作参数无效") }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let receipt: ActionReceipt = try await request(sleep ? "/api/sleep" : "/api/action", body: body, timeout: timeout, extractStatus: \.status)
        guard receipt.ok else { throw RemoteError.rejected(receipt.error ?? receipt.comments?.error ?? receipt.series?.error ?? "Mac 未确认操作") }
        return receipt
    }

    @discardableResult
    private func run(_ work: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        let gen = connectionGen
        return Task {
            guard gen == connectionGen else { return }
            do { try await work() } catch is CancellationError {} catch { notify(error.localizedDescription, .warning) }
        }
    }

    private func rollNight() {
        let cal = Calendar.current, now = Date(), day = cal.startOfDay(for: now)
        let today = cal.component(.hour, from: now) >= 5 ? day : (cal.date(byAdding: .day, value: -1, to: day) ?? day)
        guard today != night else { return }
        (night, confirmedSwipes) = (today, 0)
        publish(\.tonightSwipeCount, 0)
        defaults.set(0, forKey: "tonightSwipeCount")
        defaults.set(today, forKey: "swipeNight")
    }

    @discardableResult
    func sendAction(_ action: String, extra: [String: Any] = [:], showSuccessToast: String? = nil) async -> Bool {
        let swipe = action == "next" || action == "prev"
        if swipe || ["play_pause", "mute_toggle", "favorite", "like", "fullscreen", "clear_screen"].contains(action) {
            let now = ContinuousClock.now
            if let lastAction, lastAction.name == action, now - lastAction.time < .milliseconds(120) { return false }
            lastAction = (action, now)
        }
        rollNight()
        let swipeNight = night
        if swipe { tonightSwipeCount += 1 }
        do {
            try await post(action, extra: extra)
            if swipe {
                clearPanels()
                rollNight()
                if swipeNight == night {
                    confirmedSwipes += 1
                    defaults.set(night, forKey: "swipeNight")
                    defaults.set(confirmedSwipes, forKey: "tonightSwipeCount")
                }
            }
            if let showSuccessToast { notify(showSuccessToast) }
            return true
        } catch {
            if swipe && swipeNight == night { publish(\.tonightSwipeCount, max(0, tonightSwipeCount - 1)) }
            if !(error is CancellationError) { notify(error.localizedDescription, .warning) }
            return false
        }
    }

    func fire(_ action: String, toast: String? = nil) { run { await self.sendAction(action, showSuccessToast: toast) } }

    func startWatching() {
        guard !isStarting else { return }
        publish(\.isStarting, true)
        let gen = connectionGen
        watchTask = run {
            defer { if gen == self.connectionGen { self.publish(\.isStarting, false) } }
            try Task.checkCancellation()
            let receipt = try await self.post("start_watching", timeout: 9)
            var result = receipt.status
            if receipt.pending == true || result?.douyinOpening == true {
                self.notify("正在打开抖音并切到推荐流…")
                result = nil
                let deadline = ContinuousClock.now + .seconds(23)
                repeat {
                    try await Task.sleep(for: .milliseconds(700))
                    guard gen == self.connectionGen else { return }
                    do { result = try await self.fetchStatus() } catch RemoteError.timeout, RemoteError.offline { continue }
                    if let result, result.douyinOpening != true, result.douyinFeedState == "recommend" || result.douyinFeedError != nil { break }
                } while ContinuousClock.now < deadline
            }
            guard result?.isValid == true, result?.douyinOpening != true, result?.douyinFeedState == "recommend", result?.douyinFeedError == nil else {
                throw RemoteError.rejected(result?.douyinFeedError ?? "尚未确认进入推荐流，请查看 Mac")
            }
            self.clearPanels()
            self.notify("已进入推荐流")
        }
    }

    func setVolume(_ level: Int) {
        publish(\.pendingVolume, min(100, max(0, level)))
        guard volumeTask == nil else { return }
        volumeTask = Task {
            defer { if !Task.isCancelled { volumeTask = nil } }
            while !Task.isCancelled, let target = pendingVolume {
                let next = ContinuousClock.now + .milliseconds(65)
                await sendAction("volume_set", extra: ["level": target])
                if !Task.isCancelled, pendingVolume == target { publish(\.pendingVolume, nil) }
                try? await Task.sleep(until: next, clock: .continuous)
            }
        }
    }

    func stepVolume(_ delta: Int) {
        guard delta != 0 else { return }
        let step = min(100, max(-100, delta))
        if let pendingVolume { setVolume(pendingVolume + step) } else { run { await self.sendAction("volume_step", extra: ["delta": step]) } }
    }

    func setSpeedHold(_ active: Bool) {
        guard active != speedHolding else { return }
        guard let connection else { return notify(RemoteError.notPaired.localizedDescription, .warning) }
        let gen = connectionGen
        publish(\.speedHolding, active)
        speedWatchdog?.cancel()
        guard active else { return releaseSpeed(on: connection, gen: gen) }
        speedWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(55))
            if !Task.isCancelled { self?.setSpeedHold(false) }
        }
        Task {
            guard speedHolding, gen == connectionGen else { return }
            let accepted = await sendAction("speed_down")
            if !speedHolding || gen != connectionGen { releaseSpeed(on: connection, gen: gen) }
            else if !accepted { setSpeedHold(false) }
        }
    }

    private func releaseSpeed(on conn: RemoteConnection, gen: Int) {
        let app = UIApplication.shared, bg = app.beginBackgroundTask(withName: "Restore playback speed")
        Task {
            defer { if bg != .invalid { app.endBackgroundTask(bg) } }
            do {
                let reply: ActionReceipt = try await client.request(conn, path: "/api/action", body: Data(#"{"action":"speed_up"}"#.utf8), timeout: 3)
                if !reply.ok { throw RemoteError.rejected(reply.error ?? "未确认恢复正常播放速度") }
            } catch { if gen == connectionGen { notify(error.localizedDescription, .warning) } }
        }
    }

    private func sendSleep(_ mode: String, extra: [String: Any] = [:], timeout: TimeInterval = 6, toast: String) {
        run {
            try await self.post(mode, extra: extra, timeout: timeout, sleep: true)
            self.notify(toast)
        }
    }
    func startSleepTimer(minutes: Int) {
        guard (1...180).contains(minutes) else { return notify("定时时长需在 1 到 180 分钟之间", .warning) }
        syncSleep(remaining: minutes * 60, total: minutes * 60)
        sendSleep("timer", extra: ["minutes": minutes, "quitDouyin": quitDouyinOnSleep], toast: "已定时 \(minutes) 分钟")
    }
    func cancelSleepTimer() {
        syncSleep(remaining: 0, total: 0)
        sendSleep("cancel", toast: "已取消定时")
    }
    func sleepNow(quitDouyin: Bool) { sendSleep("now", extra: ["quitDouyin": quitDouyin], timeout: 10, toast: "Mac 已执行锁屏关屏操作") }

    private func resetStreams() {
        volumeTask?.cancel()
        scrollTask?.cancel()
        (volumeTask, scrollTask, pendingScroll) = (nil, nil, 0)
        publish(\.pendingVolume, nil)
    }
    private func resetControls() {
        setSpeedHold(false)
        toastTask?.cancel()
        watchTask?.cancel()
        resetStreams()
        publish(\.toastMessage, nil)
        publish(\.isStarting, false)
        lastAction = nil
        clearPanels()
    }
    private func clearPanels() {
        panelGen += 1
        publish(\.commentsPanel, PanelState())
        publish(\.seriesPanel, PanelState())
    }

    private func runPanel<Item: Equatable & Sendable, Snapshot: Decodable & Sendable>(
        _ path: ReferenceWritableKeyPath<CouchSwipeStore, PanelState<Item>>, initial: PanelState<Item>,
        apiPath: String, action: String?, extra: [String: Any] = [:], receiptKey: KeyPath<ActionReceipt, Snapshot?>,
        apply: @escaping @MainActor (inout PanelState<Item>, Snapshot) throws -> Void
    ) {
        let token = panelGen
        publish(path, initial)
        Task {
            guard token == panelGen else { return }
            defer { if token == panelGen { mutate(path) { $0.busy = nil } } }
            do {
                let result: Snapshot
                if let action {
                    guard let nested = try await post(action, extra: extra)[keyPath: receiptKey] else { throw RemoteError.invalidResponse }
                    result = nested
                } else { result = try await request(apiPath) }
                guard token == panelGen else { return }
                var next = self[keyPath: path]
                try apply(&next, result)
                publish(path, next)
            } catch {
                guard token == panelGen, !(error is CancellationError) else { return }
                mutate(path) { $0.error = error.localizedDescription }
                notify(error.localizedDescription, .warning)
            }
        }
    }

    func comments(_ command: CommentCommand) {
        let state: PanelState<DouyinCommentItem>, action: String?
        var extra: [String: Any] = [:]
        switch command {
        case .open where !commentsOpen:
            clearPanels()
            (state, action) = (PanelState(isOpen: true, busy: .loading), "comments_open")
        case .refresh where commentsOpen && !panelBusy: (state, action) = (commentsPanel.with(.loading), nil)
        case .more where commentsOpen && !panelBusy: (state, action) = (commentsPanel.with(.more), "comments_more")
        case .expand(let c) where commentsOpen && !panelBusy && !(c.expandLabel ?? "").isEmpty:
            (state, action) = (commentsPanel.with(.item(c.id)), "comments_expand")
            extra = ["id": c.id, "author": c.author ?? "", "textPrefix": String(c.bodyText.prefix(24)), "expandLabel": c.expandLabel ?? ""]
        default: return
        }
        runPanel(\.commentsPanel, initial: state, apiPath: "/api/comments", action: action, extra: extra, receiptKey: \.comments) { panel, page in
            if let error = page.error { throw RemoteError.rejected(error) }
            guard page.ok != false, page.open else { throw RemoteError.rejected("大屏没有打开评论区") }
            panel.totalText = page.totalText ?? panel.totalText
            panel.items = panel.items.mergingByID(page.comments, combine: DouyinCommentItem.merge)
        }
    }

    func closeComments(keepBigScreen: Bool = false) {
        guard commentsOpen else { return }
        clearPanels()
        if !keepBigScreen { fire("comments_close") }
    }

    func scrollBigScreenComments(deltaY: Int) {
        guard deltaY != 0 else { return }
        pendingScroll = min(2000, max(-2000, pendingScroll + min(2000, max(-2000, deltaY))))
        guard scrollTask == nil else { return }
        scrollTask = Task {
            defer { if !Task.isCancelled { scrollTask = nil } }
            while !Task.isCancelled, pendingScroll != 0 {
                let delta = pendingScroll
                pendingScroll = 0
                await sendAction("scroll", extra: ["area": "comment", "deltaY": delta])
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    func series(_ command: SeriesCommand) {
        let state: PanelState<DouyinSeriesEpisode>, action: String?
        var extra: [String: Any] = [:]
        switch command {
        case .open where !seriesOpen && seriesPanel.busy != .next:
            clearPanels()
            (state, action) = (PanelState(isOpen: true, title: status?.seriesTitle ?? "", busy: .loading), "series_open")
        case .refresh where seriesOpen && !panelBusy: (state, action) = (seriesPanel.with(.loading), nil)
        case .more where seriesOpen && !panelBusy: (state, action) = (seriesPanel.with(.more), "series_more")
        case .next where !panelBusy:
            if !seriesOpen { clearPanels() }
            (state, action) = ((seriesOpen ? seriesPanel : PanelState()).with(.next), "series_next")
        case .select(let ep) where seriesOpen && !panelBusy && !ep.playing:
            (state, action) = (seriesPanel.with(.item(ep.id)), "series_select")
            extra = ["id": ep.id, "index": ep.index, "title": ep.title ?? ""]
        default: return
        }
        runPanel(\.seriesPanel, initial: state, apiPath: "/api/series", action: action, extra: extra, receiptKey: \.series) { [weak self] panel, page in
            if let error = page.error { throw RemoteError.rejected(error) }
            guard page.ok != false, page.open || action == "series_next" else { throw RemoteError.rejected("大屏没有打开选集") }
            if let title = page.title, title != panel.title { (panel.title, panel.totalText, panel.items) = (title, "", []) }
            panel.totalText = page.totalText ?? panel.totalText
            var merged = panel.items.mergingByID(page.episodes)
            if let current = page.currentIndex ?? page.episodes.first(where: \.playing)?.index {
                for i in merged.indices { merged[i].playing = merged[i].index == current }
            }
            panel.items = merged.sorted { $0.index < $1.index }
            if action == "series_next" { self?.notify("已切到下一集") }
        }
    }

    func closeSeries() {
        guard seriesOpen else { return }
        clearPanels()
        fire("series_close")
    }
}
