import AppKit
import CoreImage
import SwiftUI
import os

// MARK: - View Model
extension DouyinFeedSnapshot: Equatable {
    static func == (l: DouyinFeedSnapshot, r: DouyinFeedSnapshot) -> Bool {
        (l.state, l.opening, l.error) == (r.state, r.opening, r.error)
    }
}

struct ActionReceipt: Equatable {
    let label: String, at: Date
    static let lifetime: TimeInterval = 2.5
    func age(at now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(at)))
        return s < 5 ? "刚刚" : s < 60 ? "\(s) 秒前" : s < 3600 ? "\(s / 60) 分钟前" : "\(s / 3600) 小时前"
    }
}

enum PairingFeedback: Equatable { case copiedIP, copiedLocal, tokenReset }

/// One pixel per QR module; cached CGImage scaled by whole device pixels stays razor-sharp.
struct QRCodeBitmap: Equatable {
    private static let context = CIContext()
    let text: String, cgImage: CGImage

    init?(text: String) {
        guard let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": data, "inputCorrectionLevel": "M"]),
              let out = filter.outputImage, let cg = Self.context.createCGImage(out, from: out.extent) else { return nil }
        (self.text, self.cgImage) = (text, cg)
    }
    func side(fitting maxSide: CGFloat, backingScale: CGFloat) -> CGFloat {
        let m = CGFloat(cgImage.width)
        return max(1, floor(maxSide * backingScale / m)) * m / backingScale
    }
    static func == (lhs: QRCodeBitmap, rhs: QRCodeBitmap) -> Bool { lhs.text == rhs.text }
}

final class MainWindowViewModel: ObservableObject {
    struct State: Equatable {
        var port = AppConfig.defaultPort, glassOpacity = AppConfig.defaultGlassOpacity
        var token = "", lanIP = "127.0.0.1", localHost = "localhost"
        var sleepRemainingSec = 0, sleepTotalSec = 0
        var accessibilityTrusted = false, douyinRunning = false, serverRunning = false, phoneConnected = false
        var isAdhocSigned = false
        var quitDouyinOnSleep = true, confirmingSleepNow = false, pairingVisible = false, receiptFresh = false
        var customSleepMinutes: Int?, serverError: String?, pairingFeedback: PairingFeedback?
        var qrCode: QRCodeBitmap?, phoneHeartbeatAt: Date?, receipt: ActionReceipt?
        var audio = AudioState(volume: nil, muted: false, volumeAdjustable: true, audioDevice: "默认音频")
        var feed = DouyinFeedSnapshot(), updateState: UpdateState = .idle
        var hasUsableLAN: Bool { !lanIP.isEmpty && lanIP != "127.0.0.1" && !lanIP.hasPrefix("127.") }
        var canPairOverLAN: Bool { serverRunning && hasUsableLAN }
        var lanBaseURL: String { "http://\(lanIP):\(port)" }
        var localBaseURL: String { "http://\(localHost):\(port)" }
        var showsUpdateCard: Bool { switch updateState { case .idle, .checking, .upToDate: false; default: true } }
    }

    /// Single Equatable snapshot so unchanged 1 Hz polls emit zero `objectWillChange` notifications.
    @Published var state = State()
    let configStore: ConfigStore, controller: DouyinController, updateManager: UpdateManager
    var volumeDragging = false
    private let audioUIQueue = DispatchQueue(label: "com.melomei.couchswipe.ui-audio", qos: .userInteractive)
    private let pendingVolumeLock = OSAllocatedUnfairLock(initialState: (target: Int?.none, draining: false))
    private var pollTimer: Timer?, timers: [String: DispatchWorkItem] = [:], lastNetAt: Date?

    init(configStore: ConfigStore, controller: DouyinController, updateManager: UpdateManager? = nil,
         runningSignature: RunningSignature = RunningSignature.ofRunningApp(), loadsLiveState: Bool = true) {
        self.configStore = configStore
        self.controller = controller
        self.updateManager = updateManager ?? UpdateManager(isDryRunSmokeTest: controller.isDryRunSmokeTest)
        (self.state.glassOpacity, self.state.updateState, self.state.isAdhocSigned, self.state.token) =
            (configStore.glassOpacity, self.updateManager.state, runningSignature == .adhoc, configStore.token)
        self.updateManager.onStateDidChange = { [weak self] next in self?.commit { $0.updateState = next } }
        if loadsLiveState { refreshSnapshot() }
    }

    var appVersion: String { controller.appVersion }
    var glassOpacity: Int { state.glassOpacity }
    var pairingVisible: Bool { state.pairingVisible }
    func checkForUpdatesManually() { updateManager.checkForUpdates(manual: true) }
    func hidePairing() { commit { $0.pairingVisible = false } }
    func setServerState(running: Bool, port: Int, error: String?) {
        commit { ($0.serverRunning, $0.port, $0.serverError) = (running, port > 0 ? port : $0.port, error) }
    }
    /// Polls only while the window is actually visible, so a hidden window costs nothing.
    func startLivePolling() {
        updateManager.checkForUpdates(manual: false)
        guard pollTimer == nil else { return }
        refreshSnapshot()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.refreshSnapshot() }
        pollTimer?.tolerance = 0.1
    }
    func stopLivePolling() {
        pollTimer?.invalidate(); pollTimer = nil
        timers.removeValue(forKey: "sleepNow")?.cancel()
        commit { $0.confirmingSleepNow = false }
    }

    func refreshSnapshot() {
        let now = Date(), trusted = controller.isAccessibilityTrusted(), pid = controller.douyinRunningApp()?.processIdentifier
        let feed = controller.cachedFeedStateNonBlocking(for: pid, trusted: trusted)
        let wasConnected = state.phoneConnected
        controller.refreshFeedStateAsync(for: pid, trusted: trusted)
        commit { next in
            var audio = controller.currentAudioState()
            if volumeDragging || pendingVolumeLock.withLock(\.draining) {
                audio.volume = next.audio.volume
                audio.muted = next.audio.muted
            }
            (next.accessibilityTrusted, next.douyinRunning, next.feed, next.audio) = (trusted, pid != nil, feed, audio)
            if next.pairingVisible || lastNetAt.map({ now.timeIntervalSince($0) >= 5 }) ?? true {
                lastNetAt = now
                (next.lanIP, next.localHost) = (controller.currentLANIPv4(), controller.currentLocalHost())
            }
            let sleep = controller.sleepTimerSnapshot(), activity = controller.remoteActivity()
            (next.sleepRemainingSec, next.sleepTotalSec) = (sleep.remainingSec, sleep.totalSec)
            next.token = configStore.token
            (next.quitDouyinOnSleep, next.customSleepMinutes) = (configStore.quitDouyinOnSleep, configStore.customSleepMinutes)
            (next.phoneConnected, next.phoneHeartbeatAt) = (activity.clientConnected(at: now), activity.clientSeenAt)
            if next.pairingVisible && !wasConnected && next.phoneConnected {
                next.pairingVisible = false
            }
            if let label = activity.actionLabel, let at = activity.actionAt, next.receipt?.at != at {
                let age = now.timeIntervalSince(at)
                (next.receipt, next.receiptFresh) = (ActionReceipt(label: label, at: at), age < ActionReceipt.lifetime)
                timers.removeValue(forKey: "receipt")?.cancel()
                if next.receiptFresh {
                    after("receipt", ActionReceipt.lifetime - age) { if $0.receipt?.at == at { $0.receiptFresh = false } }
                }
            }
        }
    }

    func showPairing() {
        lastNetAt = Date()
        commit { ($0.lanIP, $0.localHost, $0.pairingVisible) = (controller.currentLANIPv4(), controller.currentLocalHost(), true) }
    }
    func openDouyin() {
        guard !state.feed.opening else { return }
        commit { ($0.feed.opening, $0.feed.error) = (true, nil) }
        DispatchQueue.global(qos: .userInitiated).async { [controller] in
            _ = controller.handleAction(payload: ["action": "launch_douyin"])
        }
    }
    func setVolume(_ percent: Int) {
        guard state.audio.volumeAdjustable, percent != state.audio.volume else { return }
        let plan = state.audio.applying(.set(percent))
        commit {
            $0.audio.volume = plan.level
            if plan.unmutes { $0.audio.muted = false }
        }
        let shouldStartDrain = pendingVolumeLock.withLock { s -> Bool in
            s.target = plan.level
            guard !s.draining else { return false }
            s.draining = true; return true
        }
        if shouldStartDrain {
            audioUIQueue.async { [weak self] in self?.drainPendingVolumeWrites() }
        }
    }
    func toggleMute() {
        guard state.audio.volumeAdjustable else { return }
        commit { $0.audio.muted.toggle() }
        audioUIQueue.async { [weak self] in
            guard let self else { return }
            self.controller.toggleMuteFromUI()
            let fresh = self.controller.currentAudioState()
            DispatchQueue.main.async { self.commit { $0.audio = fresh } }
        }
    }
    private func drainPendingVolumeWrites() {
        while true {
            let nextTarget = pendingVolumeLock.withLock { s -> Int? in
                guard let v = s.target else { s.draining = false; return nil }
                s.target = nil; return v
            }
            guard let nextTarget else { break }
            controller.setVolumeFromUI(percent: nextTarget)
        }
        let fresh = controller.currentAudioState()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.commit {
                $0.audio.muted = fresh.muted
                if !self.volumeDragging { $0.audio.volume = fresh.volume }
            }
        }
    }
    func copyAddress(local: Bool) {
        guard state.serverRunning, local || state.hasUsableLAN else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(local ? state.localBaseURL : state.lanBaseURL)/?t=\(state.token)", forType: .string)
        commit { $0.pairingFeedback = local ? .copiedLocal : .copiedIP }
        after("feedback", 2.0) { $0.pairingFeedback = nil }
    }
    func resetPairingToken() {
        let token = configStore.resetToken()
        controller.resetClientSession()
        commit { ($0.token, $0.phoneConnected, $0.phoneHeartbeatAt, $0.pairingFeedback) = (token, false, nil, .tokenReset) }
        after("feedback", 2.0) { $0.pairingFeedback = nil }
    }
    func setGlassOpacity(_ percent: Int, persist: Bool = true) {
        let clamped = AppConfig.clampGlassOpacity(percent)
        commit { $0.glassOpacity = clamped }
        if persist { configStore.setGlassOpacity(clamped) }
    }
    /// Requires a second click within 3 seconds so a stray click never blanks the screen.
    func triggerSleepNow() {
        guard state.confirmingSleepNow else {
            commit { $0.confirmingSleepNow = true }
            return after("sleepNow", 3.0) { $0.confirmingSleepNow = false }
        }
        timers.removeValue(forKey: "sleepNow")?.cancel()
        commit { $0.confirmingSleepNow = false }
        controller.triggerSleepNowFromUI()
        refreshSnapshot()
    }

    func commit(_ mutate: (inout State) -> Void) {
        var next = state
        mutate(&next)
        if !next.canPairOverLAN {
            next.qrCode = nil
        } else if next.pairingVisible || next.qrCode != nil {
            let url = "\(next.lanBaseURL)/?t=\(next.token)"
            if next.qrCode?.text != url { next.qrCode = QRCodeBitmap(text: url) }
        }
        if next != state { state = next }
    }
    private func after(_ key: String, _ delay: TimeInterval, _ mutate: @escaping (inout State) -> Void) {
        timers[key]?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.commit(mutate) }
        timers[key] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

// MARK: - Design Tokens
enum MainWindowLayout {
    static let width: CGFloat = 396, titlebarHeight: CGFloat = 40, pillHeight: CGFloat = 26, qrSide: CGFloat = 224
}

/// Zero-chroma ink on matte cards; light and dark mirror each other so state relies on weight and shape.
struct Palette: Equatable {
    let isDark: Bool
    static let dark = Palette(isDark: true), light = Palette(isDark: false)
    var ink: Color { isDark ? Color(hex: 0xF2F2F4) : Color(hex: 0x111113) }
    var ink2: Color { ink.opacity(isDark ? 0.7 : 0.68) }
    var ink3: Color { ink.opacity(isDark ? 0.56 : 0.6) }
    var rule: Color { isDark ? .white.opacity(0.08) : ink.opacity(0.075) }
    var card: Color { isDark ? Color(hex: 0x1B1B1E) : .white }
    var fill: Color { isDark ? .white.opacity(0.09) : ink.opacity(0.05) }
    var fillHover: Color { isDark ? .white.opacity(0.14) : ink.opacity(0.085) }
    var inverse: Color { isDark ? Color(hex: 0x111113) : .white }
    var glassTint: Color { isDark ? Color(hex: 0x222226) : .white }
    var switchOffTrack: Color { Color(hex: 0x7F7F7F, opacity: 0.32) }
    var knobShadow: Color { isDark ? Color(hex: 0x0C0C0E, opacity: 0.45) : ink.opacity(0.18) }
    var cardShadow: Color { isDark ? Color(hex: 0x0C0C0E, opacity: 0.18) : ink.opacity(0.06) }
    var halo: Color { isDark ? Color(hex: 0x0C0C0E, opacity: 0.32) : .white.opacity(0.6) }
}

/// One percentage drives every optical parameter of the window glass.
struct GlassLevel: Equatable {
    struct Preset { let name: String; let percent: Int }
    static let presets = [Preset(name: "清透", percent: 25), Preset(name: "标准", percent: 50), Preset(name: "磨砂", percent: 80)]
    static let snapDistance = 2
    let percent: Int
    init(percent: Int) { self.percent = AppConfig.clampGlassOpacity(percent) }
    static func snapped(_ raw: Double) -> Int {
        let v = AppConfig.clampGlassOpacity(Int(raw.rounded()))
        return presets.first { abs($0.percent - v) <= snapDistance }?.percent ?? v
    }
    var fraction: Double {
        let r = AppConfig.glassOpacityRange
        return Double(percent - r.lowerBound) / Double(r.upperBound - r.lowerBound)
    }
    var name: String { percent < 38 ? "清透" : percent < 66 ? "标准" : "磨砂" }
    var isClear: Bool { percent < 38 }
    var tintOpacity: Double { 0.08 + 0.84 * fraction }
    func scrimOpacity(reaching floor: Double) -> Double { max(0, (floor - tintOpacity) / (1 - tintOpacity)) }
}

private func motionCurve(_ d: Double = 0.22, reduce: Bool) -> Animation {
    reduce ? .easeInOut(duration: 0.15) : .timingCurve(0.22, 1, 0.36, 1, duration: d)
}

private struct PaletteKey: EnvironmentKey { static let defaultValue = Palette.dark }
private struct SnapshotKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var palette: Palette { get { self[PaletteKey.self] } set { self[PaletteKey.self] = newValue } }
    var isSnapshot: Bool { get { self[SnapshotKey.self] } set { self[SnapshotKey.self] = newValue } }
}
/// The SDK spells `@State` as a macro whose plugin ships only with Xcode; the wrapper builds with CLT.
typealias ViewState<Value> = State<Value>

private let pillShape = Capsule(style: .continuous)
private let cardShape = RoundedRectangle(cornerRadius: 12, style: .continuous)

private extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB, red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, opacity: opacity
        )
    }
}

private extension View {
    func chrome(_ kind: ChromeButtonStyle.Kind) -> some View { buttonStyle(ChromeButtonStyle(kind: kind)) }
    @ViewBuilder
    func nativeGlass<S: Shape, Fallback: View>(
        clear: Bool, in shape: S, disabled: Bool = false, @ViewBuilder fallback: () -> Fallback
    ) -> some View {
        #if compiler(>=6.2)
        if !disabled, #available(macOS 26.0, *) { self.glassEffect(clear ? .clear : .regular, in: shape) } else { fallback() }
        #else
        fallback()
        #endif
    }
}

// MARK: - Main Window
/// Layer 1: window glass base; Layer 3: matte cards with hairlines; Layer 4: interactive controls.
struct MainWindowView: View {
    @ObservedObject var viewModel: MainWindowViewModel
    var titlebarHeight: CGFloat = MainWindowLayout.titlebarHeight
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale
    @Environment(\.isSnapshot) private var isSnapshot
    @Namespace private var sleepSegmentNS

    private var s: MainWindowViewModel.State { viewModel.state }
    private var palette: Palette { colorScheme == .dark ? .dark : .light }
    private var level: GlassLevel { GlassLevel(percent: s.glassOpacity) }
    private var halo: Color { level.isClear ? palette.halo : .clear }
    private func anim(_ d: Double = 0.22) -> Animation { motionCurve(d, reduce: reduceMotion) }

    var body: some View {
        let sheetTransition: AnyTransition = reduceMotion
            ? .opacity : .scale(scale: 0.98, anchor: UnitPoint(x: 0.94, y: 0)).combined(with: .opacity)
        VStack(spacing: 0) {
            VStack(spacing: 0) { header; hero }.background { textScrim(.top) }
            VStack(spacing: 10) {
                if s.showsUpdateCard { updateCard }
                douyinAudioCard
                sleepCard
                glassCard
            }.padding(.horizontal, 12).zIndex(1)
            footer.background { textScrim(.bottom) }
        }
        .overlay(alignment: .top) { if s.pairingVisible { pairingSheet.padding(.top, titlebarHeight).transition(sheetTransition) } }
        .animation(anim(), value: s.pairingVisible)
        .frame(width: MainWindowLayout.width).fixedSize(horizontal: false, vertical: true)
        .background { glassBase }.ignoresSafeArea()
        .environment(\.palette, palette).environment(\.appearsActive, true)
    }

    @ViewBuilder
    private var glassBase: some View {
        let shape = Rectangle(), tint = shape.fill(palette.glassTint.opacity(level.tintOpacity))
        if reduceTransparency { shape.fill(palette.glassTint) }
        else if isSnapshot { tint }
        else {
            Color.clear.background { tint }.nativeGlass(clear: level.isClear, in: shape) {
                Color.clear.background { tint }.background(level.isClear ? .ultraThinMaterial : .regularMaterial, in: shape)
            }.overlay { if contrast == .increased { shape.strokeBorder(palette.rule, lineWidth: 0.5) } }
        }
    }

    private func textScrim(_ edge: VerticalEdge) -> some View {
        let floor = palette.glassTint.opacity(level.scrimOpacity(reaching: palette.isDark ? 0.86 : 0.78))
        return LinearGradient(
            stops: [.init(color: floor, location: 0), .init(color: floor, location: 0.7), .init(color: floor.opacity(0), location: 1)],
            startPoint: edge == .top ? .top : .bottom, endPoint: edge == .top ? .bottom : .top
        ).padding(edge == .top ? .bottom : .top, -28).allowsHitTesting(false)
    }

    private var header: some View {
        ZStack {
            if !isSnapshot { WindowDragRegion() }
            Text("躺刷").font(.system(size: 13, weight: .semibold)).foregroundStyle(palette.ink)
                .shadow(color: halo, radius: 2, y: 0.5).allowsHitTesting(false)
            if isSnapshot {
                Image(systemName: "qrcode").font(.system(size: 14, weight: .medium)).foregroundStyle(palette.ink)
                    .frame(width: 30, height: 30).background(Circle().fill(palette.fill))
                    .overlay(Circle().strokeBorder(palette.rule, lineWidth: 0.5))
                    .frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 10)
            }
        }.frame(height: titlebarHeight).frame(maxWidth: .infinity)
    }

    private var hero: some View {
        let headline = s.phoneConnected ? (s.receipt?.label ?? "等待手机操作")
            : (!s.serverRunning ? "遥控服务未启动" : (!s.hasUsableLAN ? "等待接入局域网" : "扫码连上手机"))
        let idleHint = !s.serverRunning ? (s.serverError ?? "端口 \(s.port) 绑定失败")
            : (!s.hasUsableLAN ? "请先将 Mac 连入 Wi-Fi 局域网" : "手机和 Mac 连同一个 Wi-Fi 即可")
        let live = !s.phoneConnected || s.receipt == nil || s.receiptFresh
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ConnectionMark(connected: s.phoneConnected, heartbeat: s.phoneHeartbeatAt).padding(.leading, -3)
                Text(s.phoneConnected ? "手机遥控中" : "等待手机连接").foregroundStyle(palette.ink2)
            }.font(.system(size: 12.5)).frame(height: 18).frame(maxWidth: .infinity, alignment: .leading)
            swapText(headline, alignment: .leading).font(.system(size: 26, weight: .medium)).tracking(-0.4)
                .foregroundStyle(live ? palette.ink : palette.ink2).lineLimit(1)
                .frame(height: 32, alignment: .leading).padding(.top, 8).animation(anim(), value: live)
            HStack(spacing: 8) {
                Group {
                    if !s.phoneConnected { Text(idleHint).lineLimit(1) }
                    else if let r = s.receipt { TimelineView(.periodic(from: r.at, by: 1)) { Text(r.age(at: $0.date)) } }
                }.font(.system(size: 12).monospacedDigit()).foregroundStyle(palette.ink2)
                Spacer(minLength: 8)
                if !s.phoneConnected {
                    Button(action: viewModel.showPairing) { compactLabel("扫码连接", "qrcode") }.chrome(.pill(primary: false))
                }
            }.frame(height: MainWindowLayout.pillHeight).padding(.top, 2)
        }.shadow(color: halo, radius: 2, y: 0.5).padding(.leading, 26).padding(.trailing, 24).padding(.top, 2).padding(.bottom, 12)
    }

    // MARK: Cards
    private var douyinAudioCard: some View {
        let douyin: (status: String, action: String, primary: Bool) = s.feed.opening ? ("正在进入推荐流…", "开刷中…", false)
            : !s.douyinRunning ? ("未运行", "一键开刷", true) : s.feed.state == .recommend ? ("推荐流就绪", "回到大屏", false)
            : s.feed.state == .discover ? ("在精选页", "切回推荐", true)
            : s.feed.state == .other ? ("不在推荐页", "切回推荐", true) : ("运行中", "切到推荐", false)
        let audio = s.audio
        let volText = !audio.volumeAdjustable ? "应用内调节" : audio.muted ? "静音" : (audio.volume.map(String.init) ?? "—")
        let muteIcon = audio.muted ? "speaker.slash.fill" : (audio.volume.map {
            $0 == 0 ? "speaker" : $0 <= 33 ? "speaker.wave.1" : $0 <= 66 ? "speaker.wave.2" : "speaker.wave.3"
        } ?? "speaker.wave.2")
        return matteCard {
            row("抖音", subtitle: s.feed.error ?? douyin.status, divided: false) {
                Button(douyin.action, action: viewModel.openDouyin).chrome(.pill(primary: douyin.primary)).disabled(s.feed.opening)
            }
            row("辅助功能", subtitle: s.accessibilityTrusted ? nil : (s.isAdhocSigned ? "未授权，如已勾选请先关再开一次" : "未授权，手机暂时遥控不了抖音")) {
                if s.accessibilityTrusted { compactLabel("已授权", "checkmark").font(.system(size: 12)).foregroundStyle(palette.ink2) }
                else { Button("前往授权") { viewModel.controller.openAccessibilitySettings() }.chrome(.pill(primary: true)) }
            }
            row(audio.audioDevice) { metaText(volText).contentTransition(.numericText()).animation(anim(), value: volText) }
            rowBox(sub: true) {
                Button(action: viewModel.toggleMute) { Image(systemName: muteIcon).font(.system(size: 13)).frame(width: 16) }
                    .chrome(.mini()).padding(.leading, -5).disabled(!audio.volumeAdjustable).help(audio.muted ? "取消静音" : "静音")
                LiquidSlider(
                    value: audio.volume ?? 0, range: 0...100, dimmed: audio.muted, enabled: audio.volumeAdjustable,
                    onDrag: { viewModel.volumeDragging = $0 }, onChange: { v, _ in viewModel.setVolume(v) }
                ).accessibilityLabel("音量").accessibilityValue(volText)
            }.help(audio.volumeAdjustable ? "" : "当前输出不支持系统音量，请用手机或抖音应用内调节")
        }
    }

    private var sleepCard: some View {
        let armed = s.confirmingSleepNow, rem = max(0, s.sleepRemainingSec), quitOnSleep = s.quitDouyinOnSleep
        let activeMin = rem > 0 && s.sleepTotalSec % 60 == 0 ? s.sleepTotalSec / 60 : nil
        let choices = (AppConfig.presetSleepMinutes + [s.customSleepMinutes ?? 45]).sorted()
        return matteCard {
            row("定时息屏", divided: false) {
                if rem > 0 {
                    let text = rem >= 3600 ? String(format: "%d:%02d:%02d", rem / 3600, (rem % 3600) / 60, rem % 60)
                        : String(format: "%02d:%02d", rem / 60, rem % 60)
                    Button("取消") { viewModel.controller.cancelSleepTimer(); viewModel.refreshSnapshot() }.chrome(.label())
                    Text(text).font(.system(size: 19, weight: .medium).monospacedDigit()).tracking(-0.2)
                        .foregroundStyle(palette.ink).contentTransition(.numericText(countsDown: true))
                        .animation(anim(), value: s.sleepRemainingSec)
                } else { metaText("未开启") }
            }.frame(height: 42)
            rowBox(sub: true) {
                HStack(spacing: 0) {
                    ForEach(choices, id: \.self) { m in
                        Button("\(m) 分") { viewModel.controller.startSleepTimer(minutes: m); viewModel.refreshSnapshot() }
                            .chrome(.segment(selected: m == activeMin))
                            .background {
                                if m == activeMin {
                                    pillShape.fill(palette.isDark ? Color(hex: 0x4A4A50) : .white)
                                        .overlay(pillShape.strokeBorder(.white.opacity(palette.isDark ? 0.12 : 0), lineWidth: 0.5))
                                        .shadow(color: palette.knobShadow, radius: 1.5, y: 0.5)
                                        .matchedGeometryEffect(id: "sleepSeg", in: sleepSegmentNS)
                                }
                            }
                    }
                }.padding(2).frame(height: 28).background(pillShape.fill(palette.fill)).animation(anim(0.26), value: activeMin)
            }
            rowBox {
                Button {
                    viewModel.configStore.setQuitDouyinOnSleep(!quitOnSleep); viewModel.commit { $0.quitDouyinOnSleep = !quitOnSleep }
                } label: {
                    HStack(spacing: 8) {
                        rowTitle("息屏时退出抖音")
                        ZStack(alignment: .leading) {
                            pillShape.fill(quitOnSleep ? palette.ink : palette.switchOffTrack)
                            Circle().fill(quitOnSleep ? palette.inverse : .white)
                                .shadow(color: palette.knobShadow, radius: 1.5, y: 1)
                                .frame(width: 18, height: 18).offset(x: quitOnSleep ? 18 : 2)
                        }.frame(width: 38, height: 22)
                    }.contentShape(Rectangle()).animation(anim(), value: quitOnSleep)
                }.buttonStyle(.plain).accessibilityValue(quitOnSleep ? "开" : "关")
            }
            row("锁屏关屏", subtitle: armed ? (quitOnSleep ? "再点一次，退出抖音并关屏" : "再点一次，静音并关屏") : nil) {
                Button(action: viewModel.triggerSleepNow) { swapText(armed ? "再点确认" : "立即关屏") }
                    .chrome(.pill(primary: armed))
                    .overlay { if armed && !reduceMotion { ConfirmCountdownFill().transition(.opacity) } }
                    .animation(anim(), value: armed)
            }.frame(height: 45)
        }
    }

    private var glassCard: some View {
        matteCard {
            row("玻璃", divided: false) { metaText("\(level.name) \(level.percent)%") }
            rowBox(sub: true) {
                LiquidSlider(
                    value: s.glassOpacity, range: AppConfig.glassOpacityRange, marks: GlassLevel.presets,
                    snap: GlassLevel.snapped, onChange: { viewModel.setGlassOpacity($0, persist: $1) }
                ).accessibilityLabel("玻璃不透明度").accessibilityValue("\(level.name) \(level.percent)%")
            }
        }
    }

    private var updateCard: some View {
        let openRelease = { _ = NSWorkspace.shared.open(viewModel.updateManager.releasePageURL) }
        return matteCard {
            switch s.updateState {
            case .available(let info):
                row("发现新版本 v\(info.version)", subtitle: s.isAdhocSigned ? "更新后需重新勾选辅助功能" : nil, divided: false) {
                    Button("立即更新") { viewModel.updateManager.installUpdate() }.chrome(.pill(primary: true))
                }
                rowBox(sub: true) {
                    Spacer(minLength: 0)
                    Button("发布页", action: openRelease).chrome(.label())
                    Button("忽略") { viewModel.updateManager.ignoreCurrentUpdate() }.chrome(.label())
                }
            case .downloading(let progress):
                let p = min(1, max(0, progress))
                row("正在下载新版本…", divided: false) { metaText("\(Int((p * 100).rounded()))%") }
                rowBox(sub: true) {
                    Rectangle().fill(palette.fill).overlay(alignment: .leading) {
                        Rectangle().fill(palette.ink).scaleEffect(x: p, y: 1, anchor: .leading).animation(anim(), value: p)
                    }.frame(height: 3).clipShape(Capsule())
                }
            case .installing: row("正在校验并重启更新…", subtitle: s.isAdhocSigned ? "重启后如提示未授权，重新勾选辅助功能即可" : nil, divided: false)
            case .checkFailed(let message), .installFailed(_, let message):
                rowBox(divided: false) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(palette.ink)
                    rowTitle(message)
                    Button { viewModel.updateManager.dismissFailure() } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 16)
                    }.chrome(.mini()).help("关闭")
                }
                rowBox(sub: true) {
                    Spacer(minLength: 0)
                    Button("打开发布页", action: openRelease).chrome(.pill(primary: false))
                    Button(s.updateState.candidate == nil ? "重新检查" : "重试安装") { viewModel.updateManager.retry() }
                        .chrome(.pill(primary: true))
                }
            default: EmptyView()
            }
        }
    }

    // MARK: Footer & Pairing Sheet
    private var footer: some View {
        HStack(spacing: 8) {
            Text(s.serverRunning ? "躺刷 v\(viewModel.appVersion)" : "遥控服务未启动 · v\(viewModel.appVersion)").help(s.serverError ?? "")
            Spacer(minLength: 8)
            switch s.updateState {
            case .checking: Text("检查中…")
            case .upToDate: Text("已是最新")
            case .downloading, .installing: Text("更新中…")
            default: Button("检查更新", action: viewModel.checkForUpdatesManually).chrome(.label(size: 11.5, compact: true))
            }
        }
        .font(.system(size: 11.5).monospacedDigit()).foregroundStyle(palette.ink2).shadow(color: halo, radius: 2, y: 0.5)
        .padding(.leading, 26).padding(.trailing, 24).padding(.top, 10).padding(.bottom, 14)
    }

    private var pairingSheet: some View {
        let status = !s.serverRunning ? "遥控服务未启动"
            : (!s.hasUsableLAN ? "等待接入局域网…"
               : (s.pairingFeedback == .tokenReset ? "配对码已重置，请重新扫码" : (s.phoneConnected ? "手机已连接" : "等待扫码…")))
        let qrShape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let lanDisplay = s.hasUsableLAN ? s.lanBaseURL : "未获取局域网 IP"
        let rows: [(text: String, copied: Bool, isLocal: Bool, canCopy: Bool)] = [
            (lanDisplay, s.pairingFeedback == .copiedIP, false, s.canPairOverLAN),
            (s.localBaseURL, s.pairingFeedback == .copiedLocal, true, s.serverRunning)
        ]
        return VStack(spacing: 14) {
            HStack {
                Text("手机扫码配对").font(.system(size: 15, weight: .semibold)).foregroundStyle(palette.ink)
                Spacer(minLength: 0)
                Button(action: viewModel.hidePairing) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).frame(width: 16)
                }.chrome(.mini(size: 28, resting: true)).keyboardShortcut(.cancelAction).help("收起配对")
            }
            Spacer(minLength: 0)
            ZStack {
                if s.canPairOverLAN {
                    qrShape.fill(Color(hex: 0xFAFAFA)).shadow(color: palette.cardShadow, radius: 14, y: 6)
                        .overlay(qrShape.strokeBorder(Color(hex: 0x111113, opacity: 0.1), lineWidth: 0.5))
                    if let qr = s.qrCode {
                        let side = qr.side(fitting: MainWindowLayout.qrSide - 26, backingScale: max(1, displayScale))
                        Image(qr.cgImage, scale: 1, label: Text("配对二维码")).interpolation(.none).resizable().frame(width: side, height: side)
                    } else { ProgressView().controlSize(.small) }
                } else {
                    qrShape.fill(palette.card).shadow(color: palette.cardShadow, radius: 8, y: 4)
                        .overlay(qrShape.strokeBorder(palette.rule, lineWidth: 0.5))
                    VStack(spacing: 8) {
                        Image(systemName: s.serverRunning ? "wifi.slash" : "exclamationmark.triangle")
                            .font(.system(size: 22, weight: .medium)).foregroundStyle(palette.ink)
                        Text(s.serverRunning ? "未连接局域网" : "遥控端口不可用")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(palette.ink)
                        Text(s.serverRunning ? "连接 Wi-Fi 后自动生成配对二维码" : (s.serverError ?? "端口 \(s.port) 绑定失败，请检查端口占用"))
                            .font(.system(size: 11.5)).foregroundStyle(palette.ink2)
                            .multilineTextAlignment(.center).lineLimit(3).padding(.horizontal, 18)
                    }
                }
            }.frame(width: MainWindowLayout.qrSide, height: MainWindowLayout.qrSide)
            VStack(spacing: 8) {
                ForEach(rows, id: \.isLocal) { row in
                    HStack(spacing: 8) {
                        Text(row.text).font(.system(size: 12, design: .monospaced)).foregroundStyle(row.canCopy ? palette.ink2 : palette.ink3)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button { viewModel.copyAddress(local: row.isLocal) } label: { swapText(row.copied ? "已复制" : "复制") }
                            .chrome(.pill(primary: !row.copied && row.canCopy, height: 28)).disabled(!row.canCopy)
                            .animation(anim(), value: row.copied)
                    }
                    .padding(.leading, 14).padding(.trailing, 6).frame(height: 40)
                    .background(cardShape.fill(palette.card)).overlay(cardShape.strokeBorder(palette.rule, lineWidth: 0.5))
                }
            }
            HStack(spacing: 8) {
                ConnectionMark(connected: s.phoneConnected && s.canPairOverLAN, heartbeat: s.phoneHeartbeatAt)
                swapText(status, alignment: .leading)
                Spacer(minLength: 8)
                Button("重置配对码", action: viewModel.resetPairingToken).chrome(.label())
            }.font(.system(size: 12)).foregroundStyle(palette.ink2).frame(height: MainWindowLayout.pillHeight)
            Spacer(minLength: 0)
        }
        // Extra bottom space lifts the QR code to the optical centre.
        .padding(.horizontal, 18).padding(.top, 12).padding(.bottom, 42).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.isDark ? Color(hex: 0x19191C) : Color(hex: 0xF4F4F6)).contentShape(Rectangle())
    }

    // MARK: Card Helpers
    private func matteCard<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 0, content: content)
            .background(cardShape.fill(palette.card).shadow(color: palette.cardShadow, radius: 1, y: 1))
            .overlay(cardShape.strokeBorder(palette.rule, lineWidth: 0.5))
    }
    private func rowBox<C: View>(divided: Bool = true, sub: Bool = false, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 10, content: content).padding(.leading, 14).padding(.trailing, 12)
            .padding(.top, sub ? 0 : 7).padding(.bottom, 7).frame(minHeight: sub ? 34 : 42)
            .overlay(alignment: .top) { if divided && !sub { Rectangle().fill(palette.rule).frame(height: 0.5) } }
    }
    private func row<T: View>(
        _ title: String, subtitle: String? = nil, divided: Bool = true, @ViewBuilder trailing: () -> T = { EmptyView() }
    ) -> some View {
        rowBox(divided: divided) { rowTitle(title, subtitle: subtitle); trailing() }
    }
    private func rowTitle(_ title: String, subtitle: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 13)).foregroundStyle(palette.ink).lineLimit(1).truncationMode(.middle).help(title)
            if let subtitle { Text(subtitle).font(.system(size: 11.5)).foregroundStyle(palette.ink2).lineLimit(1).help(subtitle) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func metaText(_ text: String) -> some View {
        Text(text).font(.system(size: 12).monospacedDigit()).foregroundStyle(palette.ink2)
    }
    private func compactLabel(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 5) { Image(systemName: symbol).font(.system(size: 11, weight: .medium)); Text(title) }.padding(.leading, -2)
    }
    private func swapText(_ text: String, alignment: Alignment = .center) -> some View {
        let transition: AnyTransition = reduceMotion ? .opacity.animation(.easeInOut(duration: 0.15)) : .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 3)).animation(motionCurve(0.14, reduce: false).delay(0.12)),
            removal: .opacity.animation(.easeOut(duration: 0.08))
        )
        return ZStack(alignment: alignment) { Text(text).id(text).transition(transition) }.animation(anim(), value: text)
    }
}

// MARK: - Interactive Primitives & Controls
private struct WindowDragRegion: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}
}

/// Filled dot when connected, hollow ring when waiting; each heartbeat sends one soft ring outward.
private struct ConnectionMark: View {
    let connected: Bool, heartbeat: Date?
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var rippleScale: CGFloat = 1
    @ViewState private var rippleOpacity: Double = 0
    var body: some View {
        ZStack {
            Circle().fill(palette.ink).frame(width: 7, height: 7).scaleEffect(rippleScale).opacity(rippleOpacity)
            Circle().fill(connected ? palette.ink : .clear)
                .overlay(Circle().strokeBorder(palette.ink, lineWidth: connected ? 0 : 1.5)).frame(width: 7, height: 7)
                .background(Circle().fill(connected ? palette.ink.opacity(0.1) : .clear).frame(width: 13, height: 13))
        }
        .frame(width: 13, height: 13).animation(motionCurve(reduce: reduceMotion), value: connected)
        .onChange(of: heartbeat) { _, _ in
            guard connected, !reduceMotion else { return }
            (rippleScale, rippleOpacity) = (1, 0.4)
            withAnimation(motionCurve(1.1, reduce: false)) { (rippleScale, rippleOpacity) = (2.6, 0) }
        }.accessibilityHidden(true)
    }
}

/// Mounted fresh per arming so every 3-second countdown starts empty.
private struct ConfirmCountdownFill: View {
    @Environment(\.palette) private var palette
    @ViewState private var elapsed: CGFloat = 0
    var body: some View {
        Rectangle().fill(palette.inverse.opacity(0.14)).scaleEffect(x: elapsed, y: 1, anchor: .leading)
            .clipShape(pillShape).allowsHitTesting(false).onAppear { withAnimation(.linear(duration: 3)) { elapsed = 1 } }
    }
}

/// Solid pill at rest; swells into a clear glass lens while dragged, with alignment haptics on stops.
private struct LiquidSlider: View {
    let value: Int, range: ClosedRange<Int>
    var marks: [GlassLevel.Preset] = [], snap: (Double) -> Int = { Int($0.rounded()) }
    var dimmed = false, enabled = true, onDrag: (Bool) -> Void = { _ in }
    let onChange: (Int, Bool) -> Void
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.isSnapshot) private var isSnapshot
    @ViewState private var dragging = false
    @ViewState private var snapCount = 0
    private let inset: CGFloat = 13

    var body: some View {
        let selectedMark = marks.isEmpty ? nil : GlassLevel(percent: value).name
        let span = Double(max(1, range.upperBound - range.lowerBound))
        let frac = { (v: Int) in CGFloat(min(max(v, range.lowerBound), range.upperBound) - range.lowerBound) / CGFloat(span) }
        GeometryReader { proxy in
            let usable = max(1, proxy.size.width - inset * 2), x = { (v: Int) in inset + usable * frac(v) }
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .leading) {
                    Rectangle().fill(palette.switchOffTrack).overlay(alignment: .leading) {
                        Rectangle().fill(palette.ink).opacity(dimmed || !enabled ? 0.3 : 1)
                            .scaleEffect(x: frac(value), y: 1, anchor: .leading)
                            .animation(dragging ? nil : motionCurve(reduce: reduceMotion), value: value)
                    }.frame(width: usable, height: 4).clipShape(Capsule()).offset(x: inset)
                    ForEach(marks, id: \.percent) {
                        Capsule().fill(palette.switchOffTrack).frame(width: 2, height: 6).offset(x: x($0.percent) - 1)
                    }
                    knob.offset(x: usable * frac(value)).animation(dragging ? nil : motionCurve(reduce: reduceMotion), value: value)
                }
                .frame(width: proxy.size.width, height: 24, alignment: .leading).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                    guard enabled else { return }
                    if !dragging { dragging = true; onDrag(true) }
                    let next = snap(Double(range.lowerBound) + Double(min(1, max(0, (g.location.x - inset) / usable))) * span)
                    guard next != value else { return }
                    if marks.contains(where: { $0.percent == next }) {
                        snapCount += 1
                        if !isSnapshot { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
                    }
                    onChange(next, false)
                }.onEnded { _ in if dragging { dragging = false; onDrag(false); onChange(value, true) } })
                if !marks.isEmpty {
                    ZStack(alignment: .topLeading) {
                        ForEach(marks, id: \.percent) { m in
                            Button(m.name) { onChange(m.percent, true) }
                                .chrome(.label(size: 11, selected: m.name == selectedMark, dim: true))
                                .fixedSize().position(x: x(m.percent), y: 10)
                        }
                    }.frame(width: proxy.size.width, height: 20)
                }
            }
        }
        .frame(height: marks.isEmpty ? 24 : 44).accessibilityElement(children: .ignore)
        .accessibilityAdjustableAction { dir in
            guard enabled, dir == .increment || dir == .decrement else { return }
            onChange(snap(Double(min(range.upperBound, max(range.lowerBound, value + (dir == .increment ? 5 : -5))))), true)
        }
    }

    private var knob: some View {
        let lens = dragging && !reduceTransparency
        let edge = palette.isDark ? Color(hex: 0x0C0C0E, opacity: 0.4) : palette.ink.opacity(0.14)
        let rim = LinearGradient(
            colors: [.white.opacity(0.95), .white.opacity(0.25), .white.opacity(0.5)], startPoint: .top, endPoint: .bottom
        )
        return ZStack {
            pillShape.fill(palette.isDark ? Color(hex: 0xF5F5F7) : .white).shadow(color: palette.knobShadow, radius: 2, y: 1)
                .overlay(pillShape.strokeBorder(edge, lineWidth: 0.5)).opacity(lens ? 0 : 1)
            pillShape.fill(.white.opacity(0.06)).nativeGlass(clear: true, in: pillShape, disabled: isSnapshot) {
                pillShape.fill(.white.opacity(0.1)).overlay(pillShape.strokeBorder(rim, lineWidth: 0.75))
                    .shadow(color: Color(hex: 0x0C0C0E, opacity: 0.22), radius: 4, y: 2)
            }.opacity(lens ? 1 : 0)
        }
        .frame(width: inset * 2, height: 18)
        .scaleEffect(dragging && !reduceMotion ? CGSize(width: 1.5, height: 1.35) : .init(width: 1, height: 1))
        .phaseAnimator([false, true], trigger: snapCount) { v, p in
            v.scaleEffect(p && !reduceMotion ? CGSize(width: 1.08, height: 0.92) : .init(width: 1, height: 1))
        } animation: { _ in .easeOut(duration: 0.08) }
        .animation(motionCurve(reduce: reduceMotion), value: dragging).allowsHitTesting(false)
    }
}

private struct ChromeButtonStyle: ButtonStyle {
    enum Kind {
        case pill(primary: Bool, height: CGFloat = MainWindowLayout.pillHeight)
        case mini(size: CGFloat = MainWindowLayout.pillHeight, resting: Bool = false)
        case segment(selected: Bool)
        case label(size: CGFloat = 12, selected: Bool = false, dim: Bool = false, compact: Bool = false)
    }
    let kind: Kind
    func makeBody(configuration: Configuration) -> some View { StyleView(c: configuration, kind: kind) }

    private struct StyleView: View {
        let c: ButtonStyle.Configuration, kind: Kind
        @Environment(\.palette) private var palette
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @ViewState private var hover = false
        var body: some View {
            let active = hover && enabled, pressed = c.isPressed
            let scale: CGFloat = switch kind { case .mini: 0.95; case .pill, .segment: 0.97; case .label: 1 }
            Group {
                switch kind {
                case .pill(let primary, let h):
                    let bg = primary ? palette.ink.opacity(active ? 0.88 : 1) : (active ? palette.fillHover : palette.fill)
                    c.label.font(.system(size: 12, weight: .medium)).foregroundStyle(primary ? palette.inverse : palette.ink)
                        .lineLimit(1).padding(.horizontal, 12).frame(height: h).background(pillShape.fill(bg))
                        .contentShape(pillShape).opacity(enabled ? 1 : 0.5)
                case .mini(let s, let rest):
                    c.label.foregroundStyle(palette.ink).frame(width: s, height: s)
                        .background(Circle().fill(active ? palette.fillHover : (rest ? palette.fill : .clear)))
                        .contentShape(Circle()).opacity(enabled ? 1 : 0.4)
                case .segment(let sel):
                    c.label.font(.system(size: 12, weight: sel ? .medium : .regular).monospacedDigit())
                        .foregroundStyle(sel ? palette.ink : palette.ink2).frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                case .label(let sz, let sel, let dim, let compact):
                    c.label.font(.system(size: sz, weight: sel ? .medium : .regular))
                        .foregroundStyle(sel || hover ? palette.ink : (dim ? palette.ink3 : palette.ink2))
                        .padding(.horizontal, compact ? 0 : 4)
                        .frame(minHeight: compact ? nil : (dim ? 20 : MainWindowLayout.pillHeight))
                        .contentShape(Rectangle()).opacity(pressed ? 0.6 : 1)
                }
            }
            .scaleEffect(pressed && !reduceMotion ? scale : 1)
            .animation(reduceMotion ? nil : motionCurve(0.12, reduce: false), value: pressed)
            .onHover { if case .segment = kind { return } else { hover = $0 } }
        }
    }
}

// MARK: - Offscreen Preview Scenes
/// Fixed states rendered by `--render-preview` so the window can be reviewed without opening it.
enum MainWindowPreviewScene: String, CaseIterable {
    case dark15 = "mac-dark-15.png", dark25 = "mac-dark-25.png", dark50 = "mac-dark-50.png", dark95 = "mac-dark-95.png"
    case light15 = "mac-light-15.png", light50 = "mac-light-50.png", light80 = "mac-light-80.png", light95 = "mac-light-95.png"
    case disconnected = "mac-light-disconnected.png", sleepArmed = "mac-dark-sleep-armed.png"
    case pairing = "mac-dark-pairing.png", pairingLight = "mac-light-pairing.png"
    case updateAvailable = "mac-dark-update.png", updateDownloading = "mac-dark-update-downloading.png"
    case updateFailed = "mac-light-update-failed.png", feedError = "mac-light-feed-error.png"

    private static let previewRelease = ReleaseUpdateInfo(
        version: "1.3.1",
        downloadURL: URL(string: "https://github.com/MeloMei/CouchSwipe/releases/download/v1.3.1/CouchSwipe-macOS-arm64.zip")!,
        htmlURL: URL(string: "https://github.com/MeloMei/CouchSwipe/releases/tag/v1.3.1")!
    )
    var fileName: String { rawValue }
    var colorScheme: ColorScheme { rawValue.contains("-light-") ? .light : .dark }
    var glassOpacity: Int {
        switch self {
        case .dark15, .light15, .disconnected: 15
        case .dark25: 25
        case .light80: 80
        case .dark95, .light95: 95
        default: 50
        }
    }
    func configure(_ viewModel: MainWindowViewModel) {
        var next = MainWindowViewModel.State(
            glassOpacity: glassOpacity, token: viewModel.configStore.token, lanIP: "192.168.1.8", localHost: "Living-Room-Mac.local",
            accessibilityTrusted: true, douyinRunning: true, serverRunning: true, phoneConnected: true,
            isAdhocSigned: viewModel.state.isAdhocSigned, receiptFresh: true,
            receipt: ActionReceipt(label: "上滑 · 下一条", at: Date()),
            audio: AudioState(volume: 45, muted: false, volumeAdjustable: true, audioDevice: "MacBook Pro 扬声器"),
            feed: DouyinFeedSnapshot(state: .recommend)
        )
        switch self {
        case .disconnected:
            (next.feed.state, next.douyinRunning, next.accessibilityTrusted) = (DouyinFeedState.notRunning, false, false)
            (next.phoneConnected, next.receipt) = (false, nil)
        case .sleepArmed:
            (next.sleepTotalSec, next.sleepRemainingSec) = (45 * 60, 29 * 60 + 48)
            (next.confirmingSleepNow, next.audio.muted) = (true, true)
            (next.receipt, next.receiptFresh) = (ActionReceipt(label: "定时 45 分", at: Date().addingTimeInterval(-42)), false)
        case .pairing, .pairingLight: (next.pairingVisible, next.phoneConnected) = (true, self == .pairing)
        case .updateAvailable: (next.receipt, next.updateState) = (nil, UpdateState.available(Self.previewRelease))
        case .updateDownloading: (next.receipt, next.updateState) = (nil, UpdateState.downloading(0.42))
        case .updateFailed: (next.receipt, next.updateState) = (nil, UpdateState.installFailed(Self.previewRelease, "更新失败：校验未通过"))
        case .feedError:
            next.feed = DouyinFeedSnapshot(state: .other, error: "找不到「推荐」入口，请手动切换")
            next.audio.volumeAdjustable = false
        default: break
        }
        viewModel.commit { $0 = next }
    }
}
