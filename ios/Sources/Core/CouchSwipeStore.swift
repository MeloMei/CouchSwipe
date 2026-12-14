import Combine
import Foundation
import SwiftUI
import UIKit

@MainActor
final class CouchSwipeStore: ObservableObject {
    @Published var themePreference: ThemePreference {
        didSet { defaults.set(themePreference.rawValue, forKey: "themePreference") }
    }
    @Published var commentFontSize: CommentFontSize {
        didSet { defaults.set(commentFontSize.rawValue, forKey: "commentFontSize") }
    }
    @Published var quitDouyinOnSleep: Bool {
        didSet { defaults.set(quitDouyinOnSleep, forKey: "quitDouyinOnSleep") }
    }
    @Published private var opacity: Int
    var glassOpacity: Int {
        get { opacity }
        set {
            opacity = min(95, max(15, newValue))
            defaults.set(opacity, forKey: "glassOpacity")
        }
    }

    @Published private(set) var tonightSwipeCount: Int
    @Published private(set) var linkState: ConnectionLinkState = .offline
    @Published private(set) var status: RemoteStatus?
    @Published private(set) var discoveredEndpoint: (host: String, port: Int)?
    @Published private(set) var toastMessage: ToastNotice?
    @Published private(set) var isPairing = false
    @Published private(set) var isStarting = false
    @Published private(set) var speedHolding = false
    @Published private(set) var pendingVolume: Int?
    var volume: Int? { pendingVolume ?? status?.volume }

    @Published private var connection: RemoteConnection?
    var savedHost: String { connection?.host ?? "" }
    var savedPort: Int { connection?.port ?? PairingPayload.defaultPort }
    var token: String { connection?.token ?? "" }
    var isPaired: Bool { connection != nil }

    @Published private(set) var commentsOpen = false
    @Published private(set) var commentsLoading = false
    @Published private(set) var commentsLoadingMore = false
    @Published private(set) var commentsTotalText = ""
    @Published private(set) var comments: [DouyinCommentItem] = []
    @Published private(set) var commentsError: String?
    @Published private(set) var expandingCommentIDs: Set<String> = []

    @Published private(set) var seriesOpen = false
    @Published private(set) var seriesLoading = false
    @Published private(set) var seriesLoadingMore = false
    @Published private(set) var seriesNextBusy = false
    @Published private(set) var selectingEpisodeID: String?
    @Published private(set) var seriesTitle = ""
    @Published private(set) var seriesTotalText = ""
    @Published private(set) var seriesEpisodes: [DouyinSeriesEpisode] = []
    @Published private(set) var seriesError: String?

    private let defaults: UserDefaults
    private let client: RemoteClient
    private let bonjour = BonjourBrowser()
    private var connectionGeneration = 0
    private var pairingAttempt = 0
    private var requestSequence = 0
    private var lastStatusSequence = 0
    private var night: Date
    private var confirmedSwipes: Int
    private var pollTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var watchTask: Task<Void, Never>?
    private var speedWatchdog: Task<Void, Never>?
    private var volumeTask: Task<Void, Never>?
    private var scrollTask: Task<Void, Never>?
    private var pendingScroll = 0
    private var lastAction: (name: String, time: ContinuousClock.Instant)?
    private var panelGeneration = 0

    init(defaults: UserDefaults = .standard, client: RemoteClient = RemoteClient()) {
        self.defaults = defaults
        self.client = client
        themePreference = ThemePreference(rawValue: defaults.string(forKey: "themePreference") ?? "") ?? .system
        commentFontSize = CommentFontSize(rawValue: defaults.string(forKey: "commentFontSize") ?? "") ?? .medium
        quitDouyinOnSleep = defaults.object(forKey: "quitDouyinOnSleep") as? Bool ?? true
        opacity = min(95, max(15, defaults.object(forKey: "glassOpacity") as? Int ?? 50))
        night = defaults.object(forKey: "swipeNight") as? Date ?? .distantPast
        confirmedSwipes = max(0, defaults.integer(forKey: "tonightSwipeCount"))
        tonightSwipeCount = confirmedSwipes
        let host = defaults.string(forKey: "savedHost") ?? ""
        connection = RemoteConnection(
            scheme: defaults.string(forKey: "savedScheme") ?? "http", host: host,
            port: defaults.object(forKey: "savedPort") as? Int ?? PairingPayload.defaultPort,
            token: defaults.string(forKey: "token") ?? ""
        )
        if !host.isEmpty && connection == nil { defaults.removeObject(forKey: "savedHost") }
        rollNight()
        bonjour.onDiscovery = { [weak self] host, port in self?.discoveredEndpoint = (host, port) }
        bonjour.onLoss = { [weak self] in self?.discoveredEndpoint = nil }
    }

    // MARK: - Pairing

    func pair(with raw: String) async -> Result<Void, PairError> {
        guard let payload = PairingPayload.parse(raw) else { return .failure(.invalidPayload) }
        return await pair(payload: payload)
    }

    func pair(payload: PairingPayload) async -> Result<Void, PairError> {
        pairingAttempt += 1
        let attempt = pairingAttempt
        isPairing = true
        if !isPaired { linkState = .connecting }
        defer {
            if attempt == pairingAttempt {
                isPairing = false
                if !isPaired && linkState == .connecting { linkState = .offline }
            }
        }

        let candidate = await resolve(payload, attempt: attempt)
        guard attempt == pairingAttempt, !Task.isCancelled else { return .failure(.superseded) }
        guard let candidate else { return .failure(.noEndpoint) }
        do {
            // Candidate requests never participate in the existing session's 401 handling.
            let verified = try await client.status(candidate)
            guard attempt == pairingAttempt, !Task.isCancelled else { return .failure(.superseded) }
            resetControls()
            connectionGeneration += 1
            connection = candidate
            defaults.set(candidate.host, forKey: "savedHost")
            defaults.set(candidate.port, forKey: "savedPort")
            defaults.set(candidate.scheme, forKey: "savedScheme")
            defaults.set(candidate.token, forKey: "token")
            status = verified
            linkState = .connected
            return .success(())
        } catch {
            guard attempt == pairingAttempt, !Task.isCancelled else { return .failure(.superseded) }
            switch error {
            case RemoteError.unauthorized:
                if !isPaired { linkState = .unauthorized }
                return .failure(.unauthorized)
            case RemoteError.invalidResponse: return .failure(.invalidStatus)
            default: return .failure(.unreachable)
            }
        }
    }

    private func resolve(_ payload: PairingPayload, attempt: Int) async -> RemoteConnection? {
        if !payload.host.isEmpty && !payload.isLocal {
            return RemoteConnection(scheme: payload.scheme, host: payload.host, port: payload.port, token: payload.token)
        }
        if let connection, payload.host.isEmpty || PairingPayload.isLANIPv4(connection.host) {
            let scheme = payload.scheme == "https" ? "https" : connection.scheme
            return RemoteConnection(scheme: scheme, host: connection.host, port: connection.port, token: payload.token)
        }
        if discoveredEndpoint == nil {
            bonjour.restart()
            let deadline = ContinuousClock.now + .milliseconds(2500)
            while discoveredEndpoint == nil && ContinuousClock.now < deadline {
                guard attempt == pairingAttempt, !Task.isCancelled else { return nil }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        guard let endpoint = discoveredEndpoint else { return nil }
        return RemoteConnection(scheme: payload.scheme, host: endpoint.host, port: endpoint.port, token: payload.token)
    }

    func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "couchswipe" else { return }
        Task {
            switch await pair(with: url.absoluteString) {
            case .success: notify("已连接 Mac")
            case .failure(.superseded): break
            case .failure(let error): notify(error.localizedDescription, .warning)
            }
        }
    }

    func handleScenePhase(_ phase: ScenePhase) {
        let foreground = phase == .active
        UIApplication.shared.isIdleTimerDisabled = foreground
        pollTask?.cancel()
        pollTask = nil
        if foreground {
            bonjour.restart()
            if isPaired && linkState == .offline { linkState = .connecting }
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard self != nil else { return }
                    self?.rollNight()
                    if self?.isStarting == false { await self?.refreshStatus() }
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        } else {
            setSpeedHold(false)
            if phase == .background {
                bonjour.stop()
                resetStreams()
                watchTask?.cancel()
                pairingAttempt += 1
                isPairing = false
                if !isPaired { linkState = .offline }
            }
        }
    }

    // MARK: - Requests

    private func notify(_ message: String, _ kind: ToastNotice.Kind = .normal) {
        toastTask?.cancel()
        toastMessage = ToastNotice(message: message, kind: kind)
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(kind == .warning ? 3 : 2))
            if !Task.isCancelled { self?.toastMessage = nil }
        }
    }

    private func exchange<T: Sendable>(
        _ operation: (RemoteConnection) async throws -> (T, RemoteStatus?)
    ) async throws -> T {
        guard let connection else { throw RemoteError.notPaired }
        let generation = connectionGeneration
        requestSequence += 1
        let sequence = requestSequence
        do {
            let (value, snapshot) = try await operation(connection)
            try Task.checkCancellation()
            guard generation == connectionGeneration else { throw CancellationError() }
            if let snapshot, snapshot.isValid, sequence >= lastStatusSequence {
                lastStatusSequence = sequence
                status = snapshot
                linkState = .connected
            }
            return value
        } catch {
            guard !Task.isCancelled, generation == connectionGeneration else { throw CancellationError() }
            if sequence >= lastStatusSequence, let failure = error as? RemoteError {
                lastStatusSequence = sequence
                switch failure {
                case .unauthorized: linkState = .unauthorized
                case .offline, .timeout, .invalidResponse: linkState = .offline
                default: break
                }
            }
            throw error
        }
    }

    private func fetchStatus() async throws -> RemoteStatus {
        try await exchange { connection in
            let snapshot = try await client.status(connection)
            return (snapshot, snapshot)
        }
    }

    func refreshStatus() async {
        guard isPaired else { return }
        _ = try? await fetchStatus()
    }

    @discardableResult
    private func post(_ action: String, extra: [String: Any] = [:], timeout: TimeInterval = 6,
                      sleep: Bool = false) async throws -> ActionReceipt {
        var payload = extra
        payload[sleep ? "mode" : "action"] = action
        guard JSONSerialization.isValidJSONObject(payload) else { throw RemoteError.rejected("操作参数无效") }
        let data = try JSONSerialization.data(withJSONObject: payload)
        let path = sleep ? "/api/sleep" : "/api/action"
        let receipt: ActionReceipt = try await exchange { connection in
            let response: ActionReceipt = try await client.request(connection, path: path, body: data, timeout: timeout)
            return (response, response.status)
        }
        guard receipt.ok else {
            throw RemoteError.rejected(receipt.error ?? receipt.comments?.error ?? receipt.series?.error ?? "Mac 未确认操作")
        }
        return receipt
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        let generation = connectionGeneration
        Task {
            guard generation == connectionGeneration else { return }
            do { try await work() }
            catch is CancellationError { }
            catch { notify(error.localizedDescription, .warning) }
        }
    }

    // MARK: - Remote controls

    private static func currentNight() -> Date {
        let calendar = Calendar.current
        let now = Date()
        let today = calendar.startOfDay(for: now)
        if calendar.component(.hour, from: now) >= 5 { return today }
        return calendar.date(byAdding: .day, value: -1, to: today) ?? today
    }

    private func rollNight() {
        let today = Self.currentNight()
        guard today != night else { return }
        night = today
        tonightSwipeCount = 0
        confirmedSwipes = 0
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
            if swipe && swipeNight == night { tonightSwipeCount = max(0, tonightSwipeCount - 1) }
            if !(error is CancellationError) { notify(error.localizedDescription, .warning) }
            return false
        }
    }

    func swipeNext() { run { await self.sendAction("next") } }
    func swipePrev() { run { await self.sendAction("prev") } }
    func toggleMute() { run { await self.sendAction("mute_toggle") } }

    func startWatching() {
        guard !isStarting else { return }
        isStarting = true
        let generation = connectionGeneration
        watchTask = Task {
            defer { if generation == connectionGeneration { isStarting = false } }
            do {
                try Task.checkCancellation()
                let receipt = try await post("start_watching", timeout: 9)
                var result = receipt.status
                if receipt.pending == true || result?.douyinOpening == true {
                    notify("正在打开抖音并切到推荐流…")
                    result = nil
                    let deadline = ContinuousClock.now + .seconds(23)
                    repeat {
                        try await Task.sleep(for: .milliseconds(700))
                        guard generation == connectionGeneration else { return }
                        do { result = try await fetchStatus() }
                        catch RemoteError.timeout, RemoteError.offline { continue }
                        if let result, !result.douyinOpening,
                           result.douyinFeedState == "recommend" || result.douyinFeedError != nil { break }
                    } while ContinuousClock.now < deadline
                }
                guard result?.isValid == true, result?.douyinOpening == false, result?.douyinFeedState == "recommend",
                      result?.douyinFeedError == nil else {
                    throw RemoteError.rejected(result?.douyinFeedError ?? "尚未确认进入推荐流，请查看 Mac")
                }
                clearPanels()
                notify("已进入推荐流")
            } catch is CancellationError { }
            catch { notify(error.localizedDescription, .warning) }
        }
    }

    func setVolume(_ level: Int) {
        pendingVolume = min(100, max(0, level))
        guard volumeTask == nil else { return }
        volumeTask = Task {
            while !Task.isCancelled, let target = pendingVolume {
                let next = ContinuousClock.now + .milliseconds(65)
                await sendAction("volume_set", extra: ["level": target])
                guard !Task.isCancelled else { return }
                if pendingVolume == target { pendingVolume = nil }
                try? await Task.sleep(until: next, clock: .continuous)
            }
            if !Task.isCancelled { volumeTask = nil }
        }
    }

    func stepVolume(_ delta: Int) {
        guard delta != 0 else { return }
        let step = min(100, max(-100, delta))
        if let pendingVolume {
            setVolume(pendingVolume + step)
        } else {
            run { await self.sendAction("volume_step", extra: ["delta": step]) }
        }
    }

    func setSpeedHold(_ active: Bool) {
        guard active != speedHolding else { return }
        guard let connection else {
            notify(RemoteError.notPaired.localizedDescription, .warning)
            return
        }
        let generation = connectionGeneration
        speedHolding = active
        speedWatchdog?.cancel()
        if !active {
            releaseSpeed(on: connection, generation: generation)
            return
        }
        speedWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(55))
            if !Task.isCancelled { self?.setSpeedHold(false) }
        }
        Task {
            guard speedHolding, generation == connectionGeneration else { return }
            let accepted = await sendAction("speed_down")
            // A quick release may have reached the Mac before the outstanding key-down.
            if !speedHolding || generation != connectionGeneration {
                releaseSpeed(on: connection, generation: generation)
            } else if !accepted {
                setSpeedHold(false)
            }
        }
    }

    private func releaseSpeed(on original: RemoteConnection, generation: Int) {
        let application = UIApplication.shared
        let task = application.beginBackgroundTask(withName: "Restore playback speed", expirationHandler: nil)
        Task {
            defer { if task != .invalid { application.endBackgroundTask(task) } }
            do {
                let data = try JSONEncoder().encode(["action": "speed_up"])
                let reply: ActionReceipt = try await client.request(original, path: "/api/action", body: data, timeout: 3)
                if !reply.ok { throw RemoteError.rejected(reply.error ?? "未确认恢复正常播放速度") }
            } catch {
                if generation == connectionGeneration { notify(error.localizedDescription, .warning) }
            }
        }
    }

    func startSleepTimer(minutes: Int) {
        guard (1...180).contains(minutes) else {
            notify("定时时长需在 1 到 180 分钟之间", .warning)
            return
        }
        run {
            try await self.post("timer", extra: ["minutes": minutes, "quitDouyin": self.quitDouyinOnSleep], sleep: true)
            self.notify("已定时 \(minutes) 分钟")
        }
    }

    func cancelSleepTimer() {
        run {
            try await self.post("cancel", sleep: true)
            self.notify("已取消定时")
        }
    }

    func sleepNow(quitDouyin: Bool) {
        run {
            try await self.post("now", extra: ["quitDouyin": quitDouyin], timeout: 10, sleep: true)
            self.notify("Mac 已执行锁屏关屏操作")
        }
    }

    func quitDouyinOnly() {
        run { await self.sendAction("quit_douyin", showSuccessToast: "已退出抖音") }
    }

    private func resetStreams() {
        volumeTask?.cancel()
        volumeTask = nil
        pendingVolume = nil
        scrollTask?.cancel()
        scrollTask = nil
        pendingScroll = 0
    }

    private func resetControls() {
        setSpeedHold(false)
        toastTask?.cancel()
        toastMessage = nil
        resetStreams()
        watchTask?.cancel()
        isStarting = false
        lastAction = nil
        clearPanels()
    }

    // MARK: - Comments and series

    private var panelBusy: Bool {
        commentsLoading || commentsLoadingMore || !expandingCommentIDs.isEmpty ||
            seriesLoading || seriesLoadingMore || selectingEpisodeID != nil || seriesNextBusy
    }

    private func finishPanelRequest() {
        commentsLoading = false
        commentsLoadingMore = false
        expandingCommentIDs.removeAll()
        seriesLoading = false
        seriesLoadingMore = false
        selectingEpisodeID = nil
        seriesNextBusy = false
    }

    private func clearPanels() {
        panelGeneration += 1
        finishPanelRequest()
        commentsOpen = false
        comments = []
        commentsTotalText = ""
        commentsError = nil
        seriesOpen = false
        seriesTitle = ""
        seriesTotalText = ""
        seriesEpisodes = []
        seriesError = nil
    }

    private func loadPanel<Snapshot: Decodable & Sendable>(
        path: String, action: String?, extra: [String: Any] = [:],
        snapshot: KeyPath<ActionReceipt, Snapshot?>,
        apply: @escaping @MainActor (Snapshot) throws -> Void
    ) {
        let panel = panelGeneration
        let forComments = commentsOpen
        if forComments { commentsError = nil } else { seriesError = nil }
        Task {
            guard panel == panelGeneration else { return }
            defer { if panel == panelGeneration { finishPanelRequest() } }
            do {
                let result: Snapshot
                if let action {
                    let receipt = try await post(action, extra: extra)
                    guard let nested = receipt[keyPath: snapshot] else { throw RemoteError.invalidResponse }
                    result = nested
                } else {
                    result = try await exchange { connection in
                        let value: Snapshot = try await client.request(connection, path: path, timeout: 6)
                        return (value, nil)
                    }
                }
                guard panel == panelGeneration else { return }
                try apply(result)
            } catch {
                guard panel == panelGeneration, !(error is CancellationError) else { return }
                if forComments { commentsError = error.localizedDescription }
                else { seriesError = error.localizedDescription }
                notify(error.localizedDescription, .warning)
            }
        }
    }

    func openComments() {
        guard !commentsOpen else { return }
        clearPanels()
        commentsOpen = true
        commentsLoading = true
        requestComments("comments_open")
    }

    func refreshComments() {
        guard commentsOpen, !panelBusy else { return }
        commentsLoading = true
        requestComments(nil)
    }

    func loadMoreComments() {
        guard commentsOpen, !panelBusy else { return }
        commentsLoadingMore = true
        requestComments("comments_more")
    }

    func expandReplies(for comment: DouyinCommentItem) {
        guard commentsOpen, !panelBusy, let label = comment.expandLabel, !label.isEmpty else { return }
        expandingCommentIDs.insert(comment.id)
        requestComments("comments_expand", extra: [
            "id": comment.id, "author": comment.author,
            "textPrefix": String(comment.text.prefix(24)), "expandLabel": label
        ])
    }

    private func requestComments(_ action: String?, extra: [String: Any] = [:]) {
        loadPanel(path: "/api/comments", action: action, extra: extra, snapshot: \.comments) { page in
            if let error = page.error { throw RemoteError.rejected(error) }
            guard page.ok != false, page.open else { throw RemoteError.rejected("大屏没有打开评论区") }
            self.commentsTotalText = page.totalText ?? self.commentsTotalText
            self.comments = self.comments.mergingByID(page.comments, combine: DouyinCommentItem.merge)
        }
    }

    func closeComments(keepBigScreen: Bool = false) {
        guard commentsOpen else { return }
        clearPanels()
        if !keepBigScreen { run { await self.sendAction("comments_close") } }
    }

    func scrollBigScreenComments(deltaY: Int) {
        guard deltaY != 0 else { return }
        pendingScroll = min(2000, max(-2000, pendingScroll + min(2000, max(-2000, deltaY))))
        guard scrollTask == nil else { return }
        scrollTask = Task {
            while !Task.isCancelled, pendingScroll != 0 {
                let delta = pendingScroll
                pendingScroll = 0
                await sendAction("scroll", extra: ["area": "comment", "deltaY": delta])
                try? await Task.sleep(for: .milliseconds(50))
            }
            if !Task.isCancelled { scrollTask = nil }
        }
    }

    func triggerSeriesNext() {
        guard !panelBusy else { return }
        if !seriesOpen { clearPanels() }
        seriesNextBusy = true
        requestSeries("series_next")
    }

    func openSeries() {
        guard !seriesOpen, !seriesNextBusy else { return }
        clearPanels()
        seriesOpen = true
        seriesTitle = status?.seriesTitle ?? ""
        seriesLoading = true
        requestSeries("series_open")
    }

    func refreshSeries() {
        guard seriesOpen, !panelBusy else { return }
        seriesLoading = true
        requestSeries(nil)
    }

    func selectSeriesEpisode(_ ep: DouyinSeriesEpisode) {
        guard seriesOpen, !panelBusy, !ep.playing else { return }
        selectingEpisodeID = ep.id
        requestSeries("series_select", extra: ["id": ep.id, "index": ep.index, "title": ep.title])
    }

    func loadMoreSeries() {
        guard seriesOpen, !panelBusy else { return }
        seriesLoadingMore = true
        requestSeries("series_more")
    }

    private func requestSeries(_ action: String?, extra: [String: Any] = [:]) {
        loadPanel(path: "/api/series", action: action, extra: extra, snapshot: \.series) { page in
            if let error = page.error { throw RemoteError.rejected(error) }
            // series_next can open and close the Mac drawer within one request.
            guard page.ok != false, page.open || action == "series_next" else {
                throw RemoteError.rejected("大屏没有打开选集")
            }
            if let title = page.title, title != self.seriesTitle {
                self.seriesTitle = title
                self.seriesTotalText = ""
                self.seriesEpisodes = []
            }
            self.seriesTotalText = page.totalText ?? self.seriesTotalText
            var merged = self.seriesEpisodes.mergingByID(page.episodes)
            if let current = page.currentIndex ?? page.episodes.first(where: \.playing)?.index {
                for index in merged.indices { merged[index].playing = merged[index].index == current }
            }
            self.seriesEpisodes = merged.sorted { $0.index < $1.index }
            if action == "series_next" { self.notify("已切到下一集") }
        }
    }

    func closeSeries() {
        guard seriesOpen else { return }
        clearPanels()
        run { await self.sendAction("series_close") }
    }
}
