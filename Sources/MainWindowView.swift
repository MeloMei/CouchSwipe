import AppKit
import CoreImage
import SwiftUI

// MARK: - View Model

struct ActionReceipt: Equatable {
    let label: String
    let at: Date

    static let lifetime: TimeInterval = 2.5
}

final class MainWindowViewModel: ObservableObject {
    @Published var accessibilityTrusted = false
    @Published var douyinRunning = false
    @Published var douyinFeedState = DouyinFeedState.unknown
    @Published var douyinOpening = false
    @Published var douyinFeedError: String?
    @Published var audioDevice = "默认音频"
    @Published var volume: Int?
    @Published var muted = false
    @Published var volumeAdjustable = true
    @Published var lanIP = "127.0.0.1"
    @Published var localHost = "localhost"
    @Published var port = AppConfig.defaultPort
    @Published var token = ""
    @Published var quitDouyinOnSleep = true
    @Published var customSleepMinutes: Int?
    @Published var sleepRemainingSec = 0
    @Published var sleepTotalSec = 0
    @Published var serverRunning = false
    @Published var serverError: String?
    @Published var copiedNotice: String?
    @Published var qrCode: QRCodeBitmap?
    @Published var confirmingSleepNow = false
    @Published var phoneConnected = false
    @Published var phoneHeartbeatAt: Date?
    @Published var receipt: ActionReceipt?
    @Published var pairingVisible = false
    @Published var updateState: UpdateState = .idle

    let appVersion: String
    private let configStore: ConfigStore
    private let controller: DouyinController
    private let updateManager: UpdateManager
    private var pollTimer: Timer?
    private var copiedResetWorkItem: DispatchWorkItem?
    private var sleepNowResetWorkItem: DispatchWorkItem?
    private var receiptResetWorkItem: DispatchWorkItem?
    private var volumeDragging = false
    // System audio applies asynchronously; keep the optimistic value until the controller has caught up.
    private var audioSettleDeadline = Date.distantPast
    private var lastQRURL = ""

    init(
        configStore: ConfigStore,
        controller: DouyinController,
        updateManager: UpdateManager? = nil,
        loadsLiveState: Bool = true
    ) {
        self.configStore = configStore
        self.controller = controller
        self.updateManager = updateManager ?? UpdateManager(isDryRunSmokeTest: controller.isDryRunSmokeTest)
        self.appVersion = controller.appVersion
        self.updateState = self.updateManager.state
        self.updateManager.onStateDidChange = { [weak self] next in
            self?.updateState = next
        }
        if loadsLiveState {
            refreshSnapshot(refreshAudioInBackground: true)
        }
    }

    var lanBaseURL: String {
        "http://\(lanIP):\(port)"
    }

    var ipPairingURL: String {
        "\(lanBaseURL)/?t=\(token)"
    }

    var localPairingURL: String {
        "http://\(localHost):\(port)/?t=\(token)"
    }

    var sleepActive: Bool {
        sleepRemainingSec > 0
    }

    var sleepProgress: Double {
        guard sleepTotalSec > 0 else { return 0 }
        return min(1, Double(sleepRemainingSec) / Double(sleepTotalSec))
    }

    var activeSleepMinutes: Int? {
        guard sleepActive, sleepTotalSec % 60 == 0 else { return nil }
        return sleepTotalSec / 60
    }

    var formattedSleepRemaining: String {
        let clamped = max(0, sleepRemainingSec)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let seconds = clamped % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%02d:%02d", minutes, seconds)
    }

    func setServerState(running: Bool, port: Int, error: String?) {
        serverRunning = running
        if port > 0 {
            self.port = port
        }
        serverError = error
        updateQRCodeIfNeeded()
    }

    /// Polls only while the window is actually visible, so a hidden window costs nothing.
    func startLivePolling() {
        updateManager.checkForUpdates(manual: false)
        guard pollTimer == nil else { return }
        refreshSnapshot(refreshAudioInBackground: true)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshSnapshot()
        }
    }

    func stopLivePolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        confirmingSleepNow = false
        sleepNowResetWorkItem?.cancel()
    }

    func refreshSnapshot(refreshAudioInBackground: Bool = false) {
        let now = Date()
        let audio = controller.cachedAudioStateNonBlocking()

        accessibilityTrusted = controller.isAccessibilityTrusted()
        let pid = controller.douyinRunningApp()?.processIdentifier
        douyinRunning = pid != nil
        let feed = controller.cachedFeedStateNonBlocking(for: pid, trusted: accessibilityTrusted)
        douyinFeedState = feed.state
        douyinOpening = feed.opening
        douyinFeedError = feed.error
        controller.refreshFeedStateAsync(for: pid, trusted: accessibilityTrusted)
        lanIP = controller.currentLANIPv4()
        localHost = controller.currentLocalHost()
        audioDevice = audio.audioDevice
        volumeAdjustable = audio.volumeAdjustable
        if !volumeDragging && now >= audioSettleDeadline {
            volume = audio.volume
            muted = audio.muted
        }
        let sleep = controller.sleepTimerSnapshot()
        sleepRemainingSec = sleep.remainingSec
        sleepTotalSec = sleep.totalSec
        token = configStore.token
        quitDouyinOnSleep = configStore.quitDouyinOnSleep
        customSleepMinutes = configStore.customSleepMinutes

        updateRemoteActivity(now: now)
        updateQRCodeIfNeeded()

        if !volumeDragging, now >= audioSettleDeadline,
           refreshAudioInBackground || (pollTimer != nil && now.timeIntervalSince(audio.updatedAt) >= 3) {
            controller.refreshAudioAsync()
        }
    }

    private func updateRemoteActivity(now: Date) {
        let activity = controller.remoteActivity()
        phoneConnected = activity.clientConnected(at: now)
        if phoneHeartbeatAt != activity.clientSeenAt {
            phoneHeartbeatAt = activity.clientSeenAt
        }
        guard let label = activity.actionLabel, let at = activity.actionAt, receipt?.at != at else { return }
        let age = now.timeIntervalSince(at)
        guard age < ActionReceipt.lifetime else { return }
        receipt = ActionReceipt(label: label, at: at)
        receiptResetWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            if self?.receipt?.at == at {
                self?.receipt = nil
            }
        }
        receiptResetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (ActionReceipt.lifetime - age), execute: item)
    }

    func openAccessibilitySettings() {
        controller.openAccessibilitySettings()
    }

    func openDouyin() {
        guard !douyinOpening else { return }
        douyinOpening = true
        douyinFeedError = nil
        DispatchQueue.global(qos: .userInitiated).async { [controller] in
            _ = controller.handleAction(payload: ["action": "launch_douyin"])
        }
    }

    // MARK: Audio

    func beginVolumeDrag() {
        volumeDragging = true
    }

    func setVolume(_ percent: Int) {
        guard volumeAdjustable, percent != volume else { return }
        volume = percent
        if percent > 0 {
            muted = false
        }
        controller.setVolumeFromUI(percent: percent)
    }

    func endVolumeDrag() {
        volumeDragging = false
        audioSettleDeadline = Date().addingTimeInterval(0.8)
    }

    func toggleMute() {
        guard volumeAdjustable else { return }
        muted.toggle()
        audioSettleDeadline = Date().addingTimeInterval(0.8)
        controller.toggleMuteFromUI()
    }

    // MARK: Pairing

    func showPairing() {
        updateQRCodeIfNeeded()
        pairingVisible = true
    }

    func hidePairing() {
        pairingVisible = false
    }

    func copyIPAddress() {
        copyToPasteboard(ipPairingURL, notice: "已复制 IP 链接")
    }

    func copyLocalAddress() {
        copyToPasteboard(localPairingURL, notice: "已复制 .local 链接")
    }

    func resetPairingToken() {
        token = configStore.resetToken()
        updateQRCodeIfNeeded()
        showCopiedNotice("配对码已重置")
    }

    // MARK: Sleep

    func setQuitDouyinOnSleep(_ enabled: Bool) {
        configStore.setQuitDouyinOnSleep(enabled)
        quitDouyinOnSleep = enabled
    }

    func startSleepTimer(minutes: Int) {
        controller.startSleepTimer(minutes: minutes)
        refreshSnapshot(refreshAudioInBackground: false)
    }

    func cancelSleepTimer() {
        controller.cancelSleepTimer()
        refreshSnapshot(refreshAudioInBackground: false)
    }

    /// Requires a second click within 3 seconds so a stray click never blanks the screen.
    func triggerSleepNow() {
        if !confirmingSleepNow {
            confirmingSleepNow = true
            sleepNowResetWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.confirmingSleepNow = false
            }
            sleepNowResetWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: item)
            return
        }
        confirmingSleepNow = false
        sleepNowResetWorkItem?.cancel()
        controller.triggerSleepNowFromUI()
        refreshSnapshot(refreshAudioInBackground: false)
    }

    private func copyToPasteboard(_ text: String, notice: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        showCopiedNotice(notice)
    }

    private func showCopiedNotice(_ message: String) {
        copiedNotice = message
        copiedResetWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.copiedNotice = nil
        }
        copiedResetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    func updateQRCodeIfNeeded() {
        let urlString = ipPairingURL
        guard urlString != lastQRURL || qrCode == nil else { return }
        lastQRURL = urlString
        qrCode = QRCodeBitmap(text: urlString)
    }

    // MARK: Updates

    var showsUpdateCard: Bool {
        switch updateState {
        case .available, .downloading, .installing, .checkFailed, .installFailed:
            return true
        case .idle, .checking, .upToDate:
            return false
        }
    }

    func checkForUpdatesManually() {
        updateManager.checkForUpdates(manual: true)
    }

    func installUpdate() {
        updateManager.installUpdate()
    }

    func ignoreAvailableUpdate() {
        updateManager.ignoreCurrentUpdate()
    }

    func retryUpdate() {
        updateManager.retry()
    }

    func dismissUpdateError() {
        updateManager.dismissFailure()
    }

    func openReleasePage() {
        NSWorkspace.shared.open(updateManager.releasePageURL)
    }
}

/// One pixel per QR module; the view scales it by a whole number of device pixels so modules stay sharp.
struct QRCodeBitmap {
    let image: NSImage
    let moduleCount: Int

    init?(text: String) {
        guard let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage,
              let cgImage = CIContext().createCGImage(output, from: output.extent) else {
            return nil
        }
        self.moduleCount = cgImage.width
        self.image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    func side(fitting maxSide: CGFloat, backingScale: CGFloat) -> CGFloat {
        let pixelsPerModule = max(1, floor(maxSide * backingScale / CGFloat(moduleCount)))
        return pixelsPerModule * CGFloat(moduleCount) / backingScale
    }
}

// MARK: - Design Tokens

enum MainWindowLayout {
    static let width: CGFloat = 380
    static let titlebarHeight: CGFloat = 28
    static let pairingButtonHeight: CGFloat = 20
    static let pairingButtonTopInset: CGFloat = 4
    static let pairingButtonTrailingInset: CGFloat = 10
    static let padding: CGFloat = 14
    static let cardSpacing: CGFloat = 10
    static let cardPadding: CGFloat = 12
    static let cardRadius: CGFloat = 14
    static let controlHeight: CGFloat = 28
    static let qrSide: CGFloat = 172
}

/// Neutral charcoal and porcelain grounds; the coral from the icon only appears on interaction and active state.
struct Palette {
    let background: Color
    let card: Color
    let cardBorder: Color
    let cardHighlight: Color
    let cardShadow: Color
    let ink: Color
    let ink2: Color
    let ink3: Color
    let line: Color
    let control: Color
    let controlHover: Color
    let coralStart: Color
    let coralEnd: Color
    let coralText: Color
    let coralSoft: Color
    let amberText: Color
    let amberSoft: Color
    let online: Color
    let danger: Color
    let scrim: Color
    let qrTile: Color

    var coralGradient: LinearGradient {
        LinearGradient(colors: [coralStart, coralEnd], startPoint: .leading, endPoint: .trailing)
    }

    static let dark = Palette(
        background: Color(hex: 0x0F0F12),
        card: Color(hex: 0x18181C),
        cardBorder: Color.white.opacity(0.05),
        cardHighlight: Color.white.opacity(0.08),
        cardShadow: Color(hex: 0x050506).opacity(0.35),
        ink: Color(hex: 0xF2F1EE),
        ink2: Color(hex: 0xA3A19D),
        ink3: Color(hex: 0x6E6C69),
        line: Color.white.opacity(0.06),
        control: Color.white.opacity(0.055),
        controlHover: Color.white.opacity(0.09),
        coralStart: Color(hex: 0xFF6E59),
        coralEnd: Color(hex: 0xFF9A3E),
        coralText: Color(hex: 0xFF8A6E),
        coralSoft: Color(hex: 0xFF6E59).opacity(0.15),
        amberText: Color(hex: 0xF5B544),
        amberSoft: Color(hex: 0xF5B544).opacity(0.12),
        online: Color(hex: 0x9BCB6F),
        danger: Color(hex: 0xF2554A),
        scrim: Color(hex: 0x0F0F12).opacity(0.72),
        qrTile: Color.white
    )

    static let light = Palette(
        background: Color(hex: 0xF7F6F3),
        card: Color.white,
        cardBorder: Color(hex: 0x3C342D).opacity(0.08),
        cardHighlight: Color.white,
        cardShadow: Color(hex: 0x3C342D).opacity(0.06),
        ink: Color(hex: 0x1F1D1B),
        ink2: Color(hex: 0x6B6863),
        ink3: Color(hex: 0xA19D97),
        line: Color(hex: 0x3C342D).opacity(0.08),
        control: Color(hex: 0x3C342D).opacity(0.05),
        controlHover: Color(hex: 0x3C342D).opacity(0.085),
        coralStart: Color(hex: 0xFF6E59),
        coralEnd: Color(hex: 0xFF9A3E),
        coralText: Color(hex: 0xE8553F),
        coralSoft: Color(hex: 0xFF6E59).opacity(0.12),
        amberText: Color(hex: 0xB7791F),
        amberSoft: Color(hex: 0xE6A028).opacity(0.13),
        online: Color(hex: 0x5E9F43),
        danger: Color(hex: 0xE5483D),
        scrim: Color(hex: 0xF7F6F3).opacity(0.7),
        qrTile: Color.white
    )
}

/// Critically damped curve everywhere: quick, no overshoot, interruptible mid-flight.
enum Motion {
    static func standard(_ reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .timingCurve(0.22, 1, 0.36, 1, duration: 0.22)
    }

    /// Old content leaves within the first ~30%, new content starts after ~46%, so labels never overlap.
    static func swap(_ reduceMotion: Bool) -> AnyTransition {
        if reduceMotion {
            return .opacity.animation(.easeInOut(duration: 0.15))
        }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 3))
                .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.14).delay(0.12)),
            removal: .opacity.animation(.easeOut(duration: 0.08))
        )
    }

    static func overlay(_ reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.96).combined(with: .opacity)
    }
}

private struct PaletteKey: EnvironmentKey {
    static let defaultValue = Palette.dark
}

private struct SnapshotKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var palette: Palette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }

    /// Offscreen renders cannot host AppKit views, so window-only affordances step aside.
    var isSnapshot: Bool {
        get { self[SnapshotKey.self] }
        set { self[SnapshotKey.self] = newValue }
    }
}

/// The SDK spells `@State` as a macro whose plugin ships only with Xcode; the wrapper type itself builds with Command Line Tools.
typealias ViewState<Value> = State<Value>

private extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}

// MARK: - Window

struct MainWindowView: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let palette = colorScheme == .dark ? Palette.dark : Palette.light
        VStack(spacing: 0) {
            WindowHeader(viewModel: viewModel)

            VStack(spacing: MainWindowLayout.cardSpacing) {
                if viewModel.showsUpdateCard {
                    UpdateCard(viewModel: viewModel)
                        .transition(Motion.swap(reduceMotion))
                }
                StatusCard(viewModel: viewModel)
                AudioCard(viewModel: viewModel)
                SleepCard(viewModel: viewModel)
            }
            .animation(Motion.standard(reduceMotion), value: viewModel.showsUpdateCard)
            .padding(.horizontal, MainWindowLayout.padding)
            .padding(.top, 4)

            WindowFooter(viewModel: viewModel)
        }
        .overlay {
            if viewModel.pairingVisible {
                PairingOverlay(viewModel: viewModel)
                    .transition(Motion.overlay(reduceMotion))
            }
        }
        .animation(Motion.standard(reduceMotion), value: viewModel.pairingVisible)
        .frame(width: MainWindowLayout.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(palette.background)
        .ignoresSafeArea()
        .environment(\.palette, palette)
    }
}

private struct WindowHeader: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        ZStack {
            if !isSnapshot {
                WindowDragRegion()
            }

            HStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 18, height: 18)
                Text("躺刷")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.ink)
            }
            .allowsHitTesting(false)

            if isSnapshot {
                HStack {
                    Spacer(minLength: 0)
                    PairingTitlebarButton(viewModel: viewModel)
                }
            }
        }
        .frame(height: MainWindowLayout.titlebarHeight)
    }
}

struct PairingTitlebarButton: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        Button(action: viewModel.showPairing) {
            Label("配对", systemImage: "qrcode")
        }
        .buttonStyle(PillButtonStyle(kind: .quiet, height: MainWindowLayout.pairingButtonHeight, fontSize: 11.5))
        .help("手机扫码配对")
        .environment(\.palette, colorScheme == .dark ? .dark : .light)
        .padding(.trailing, MainWindowLayout.pairingButtonTrailingInset)
        .padding(.top, isSnapshot ? 0 : MainWindowLayout.pairingButtonTopInset)
        .frame(maxHeight: isSnapshot ? nil : .infinity, alignment: .top)
        .opacity(!isSnapshot && viewModel.pairingVisible ? 0.45 : 1)
        .allowsHitTesting(isSnapshot)
        .accessibilityHidden(!isSnapshot)
    }
}

final class PairingTitlebarHitTarget: NSButton {
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct WindowDragRegion: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}
}

private struct WindowFooter: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(viewModel.serverRunning ? palette.online : palette.danger)
                .frame(width: 5, height: 5)
            Text(viewModel.serverRunning ? "遥控服务 · 端口 \(String(viewModel.port))" : "遥控服务未启动")
                .help(viewModel.serverError ?? "")
            Spacer(minLength: 0)
            HStack(spacing: 5) {
                Text("v\(viewModel.appVersion)")
                Text("·")
                    .foregroundStyle(palette.ink3.opacity(0.6))
                footerUpdateControl
            }
        }
        .font(.system(size: 10.5).monospacedDigit())
        .foregroundStyle(palette.ink3)
        .padding(.horizontal, MainWindowLayout.padding + 4)
        .frame(height: 32)
    }

    @ViewBuilder
    private var footerUpdateControl: some View {
        switch viewModel.updateState {
        case .checking:
            Text("检查中…")
                .foregroundStyle(palette.ink3)
        case .upToDate:
            Text("已是最新")
                .foregroundStyle(palette.online)
        case .downloading, .installing:
            Text("更新中…")
                .foregroundStyle(palette.coralText)
        case .idle, .available, .checkFailed, .installFailed:
            Button("检查更新", action: viewModel.checkForUpdatesManually)
                .buttonStyle(FooterTextButtonStyle())
        }
    }
}

// MARK: - Update Card

private struct UpdateCard: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Card {
            switch viewModel.updateState {
            case .available(let info):
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.coralText)
                            .frame(width: 14)
                        Text("发现新版本 v\(info.version)")
                            .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(palette.ink)
                        Spacer(minLength: 8)
                        Button("立即更新", action: viewModel.installUpdate)
                            .buttonStyle(PillButtonStyle(kind: .primary, height: 24, fontSize: 11.5))
                    }
                    .frame(height: 24)

                    HStack(spacing: 4) {
                        Text("更新后需重新勾选辅助功能")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.ink3)
                            .lineLimit(1)
                            .padding(.leading, 22)
                        Spacer(minLength: 4)
                        HStack(spacing: 2) {
                            Button("发布页", action: viewModel.openReleasePage)
                            Button("忽略", action: viewModel.ignoreAvailableUpdate)
                        }
                        .buttonStyle(PillButtonStyle(kind: .text, height: 20, fontSize: 11))
                    }
                    .padding(.top, 5)
                }

            case .downloading(let progress):
                let clamped = min(1, max(0, progress))
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.coralText)
                            .frame(width: 14)
                        Text("正在下载新版本…")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.ink)
                        Spacer(minLength: 8)
                        Text("\(Int((clamped * 100).rounded()))%")
                            .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(palette.coralText)
                    }
                    .frame(height: 20)

                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(palette.control)
                            Capsule()
                                .fill(palette.coralGradient)
                                .frame(width: max(clamped > 0 ? 4 : 0, proxy.size.width * clamped))
                                .animation(Motion.standard(reduceMotion), value: clamped)
                        }
                    }
                    .frame(height: 4)
                    .padding(.top, 8)
                }

            case .installing:
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.coralText)
                            .frame(width: 14)
                        Text("正在校验并重启更新…")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.ink)
                    }
                    .frame(height: 22)
                    Text("重启后如提示未授权，重新勾选辅助功能即可")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.ink3)
                        .padding(.leading, 22)
                        .padding(.top, 4)
                }

            case .checkFailed(let message), .installFailed(_, let message):
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.danger)
                            .frame(width: 14)
                        Text(message)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .help(message)
                        Spacer(minLength: 8)
                        Button(action: viewModel.dismissUpdateError) {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .bold))
                                .frame(width: 16, height: 16)
                        }
                        .buttonStyle(FooterTextButtonStyle())
                        .help("关闭")
                    }
                    .frame(height: 20)

                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        Button("打开发布页", action: viewModel.openReleasePage)
                            .buttonStyle(PillButtonStyle(kind: .quiet, height: 22, fontSize: 11.5))
                        Button(viewModel.updateState.candidate == nil ? "重新检查" : "重试安装", action: viewModel.retryUpdate)
                            .buttonStyle(PillButtonStyle(kind: .primary, height: 22, fontSize: 11.5))
                    }
                    .padding(.top, 7)
                }

            case .idle, .checking, .upToDate:
                EmptyView()
            }
        }
    }
}

private struct FooterTextButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        FooterTextBody(configuration: configuration)
    }

    private struct FooterTextBody: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.palette) private var palette
        @ViewState private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(hovering ? palette.ink : palette.ink3)
                .contentShape(Rectangle())
                .opacity(configuration.isPressed ? 0.65 : 1)
                .onHover { hovering = $0 }
        }
    }
}

// MARK: - Status Card

private struct StatusCard: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    HeartbeatDot(active: viewModel.phoneConnected, heartbeat: viewModel.phoneHeartbeatAt)
                    Text(viewModel.phoneConnected ? "手机已连接" : "等待手机连接")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(viewModel.phoneConnected ? palette.ink : palette.ink2)
                        .id(viewModel.phoneConnected)
                        .transition(Motion.swap(reduceMotion))
                    Spacer(minLength: 8)
                    receiptSlot
                }
                .frame(height: 22)
                .animation(Motion.standard(reduceMotion), value: viewModel.phoneConnected)

                Rectangle()
                    .fill(palette.line)
                    .frame(height: 1)
                    .padding(.vertical, 9)

                HStack(spacing: 8) {
                    Circle()
                        .fill(douyinPresentation.dot)
                        .frame(width: 7, height: 7)
                        .frame(width: 14)
                    Text(douyinPresentation.status)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(viewModel.douyinRunning ? palette.ink : palette.ink2)
                    Spacer(minLength: 8)
                    Button(douyinPresentation.action, action: viewModel.openDouyin)
                        .buttonStyle(PillButtonStyle(kind: douyinPresentation.style, height: 24, fontSize: 11.5))
                        .disabled(viewModel.douyinOpening)
                }
                .frame(height: 24)

                if let error = viewModel.douyinFeedError {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.danger)
                        .lineLimit(1)
                        .help(error)
                        .padding(.leading, 22)
                        .padding(.top, 5)
                }

                if !viewModel.accessibilityTrusted {
                    accessibilityRow
                        .padding(.top, 8)
                        .transition(Motion.swap(reduceMotion))
                }
            }
            .animation(Motion.standard(reduceMotion), value: viewModel.accessibilityTrusted)
        }
    }

    private var receiptSlot: some View {
        ZStack(alignment: .trailing) {
            if let receipt = viewModel.receipt {
                HStack(spacing: 5) {
                    Text("刚刚")
                        .foregroundStyle(palette.ink3)
                    Text(receipt.label)
                        .foregroundStyle(palette.ink)
                }
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, 9)
                .frame(height: 20)
                .background(palette.control, in: Capsule())
                .id(receipt.label)
                .transition(Motion.swap(reduceMotion))
            } else if !viewModel.phoneConnected {
                Button(action: viewModel.showPairing) {
                    Label("扫码连接", systemImage: "qrcode")
                }
                .buttonStyle(PillButtonStyle(kind: .quiet, height: 22, fontSize: 11.5))
                .transition(Motion.swap(reduceMotion))
            }
        }
        .animation(Motion.standard(reduceMotion), value: viewModel.receipt?.label)
    }

    private var douyinPresentation: (status: String, dot: Color, action: String, style: PillButtonStyle.Kind) {
        if viewModel.douyinOpening { return ("正在进入推荐流…", palette.amberText, "开刷中…", .quiet) }
        if !viewModel.douyinRunning { return ("抖音未运行", palette.ink3, "一键开刷", .primary) }
        switch viewModel.douyinFeedState {
        case .recommend: return ("抖音 · 推荐流就绪", palette.online, "回到大屏", .quiet)
        case .discover: return ("抖音 · 在精选页", palette.amberText, "切回推荐", .primary)
        case .other: return ("抖音 · 非推荐页", palette.amberText, "切回推荐", .primary)
        case .unknown, .notRunning: return ("抖音 · 运行中", palette.online, "切到推荐", .quiet)
        }
    }

    private var accessibilityRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 14)
            Text("辅助功能未授权")
                .font(.system(size: 12, weight: .medium))
            Spacer(minLength: 6)
            Button("前往授权", action: viewModel.openAccessibilitySettings)
                .buttonStyle(PillButtonStyle(kind: .amber, height: 22, fontSize: 11.5))
        }
        .foregroundStyle(palette.amberText)
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(height: 30)
        .background(palette.amberSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

/// A soft ring leaves the dot each time the phone checks in, so the light reflects real traffic without a looping animation.
private struct HeartbeatDot: View {
    let active: Bool
    let heartbeat: Date?
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var rippleScale: CGFloat = 1
    @ViewState private var rippleOpacity: Double = 0

    var body: some View {
        ZStack {
            Circle()
                .fill(palette.online)
                .frame(width: 7, height: 7)
                .scaleEffect(rippleScale)
                .opacity(rippleOpacity)
            Circle()
                .fill(active ? palette.online : Color.clear)
                .overlay(Circle().strokeBorder(active ? Color.clear : palette.ink3, lineWidth: 1.2))
                .frame(width: 7, height: 7)
        }
        .frame(width: 14, height: 14)
        .onChange(of: heartbeat) { _, _ in
            guard active, !reduceMotion else { return }
            rippleScale = 1
            rippleOpacity = 0.55
            withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 1.1)) {
                rippleScale = 2.6
                rippleOpacity = 0
            }
        }
    }
}

// MARK: - Audio Card

private struct AudioCard: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    Image(systemName: "hifispeaker.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.ink2)
                        .frame(width: 14)
                    Text(viewModel.audioDevice)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(viewModel.audioDevice)
                    Spacer(minLength: 8)
                    Text(volumeText)
                        .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(viewModel.muted && viewModel.volumeAdjustable ? palette.coralText : palette.ink2)
                        .contentTransition(.numericText())
                        .animation(Motion.standard(reduceMotion), value: volumeText)
                }
                .frame(height: 20)

                HStack(spacing: 10) {
                    Button(action: viewModel.toggleMute) {
                        Image(systemName: muteSymbol)
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(width: 16)
                    }
                    .buttonStyle(IconButtonStyle(active: viewModel.muted && viewModel.volumeAdjustable))
                    .disabled(!viewModel.volumeAdjustable)
                    .help(viewModel.muted ? "取消静音" : "静音")

                    VolumeSlider(
                        value: viewModel.volume ?? 0,
                        dimmed: viewModel.muted,
                        enabled: viewModel.volumeAdjustable,
                        onBegin: viewModel.beginVolumeDrag,
                        onChange: viewModel.setVolume,
                        onEnd: viewModel.endVolumeDrag
                    )
                }
                .frame(height: MainWindowLayout.controlHeight)
                .opacity(viewModel.volumeAdjustable ? 1 : 0.45)
                .animation(Motion.standard(reduceMotion), value: viewModel.volumeAdjustable)
                .help(viewModel.volumeAdjustable ? "" : "当前输出不支持系统音量，请用手机或抖音应用内调节")
            }
        }
    }

    private var volumeText: String {
        if !viewModel.volumeAdjustable { return "应用内调节" }
        if viewModel.muted { return "已静音" }
        if let volume = viewModel.volume { return "\(volume)%" }
        return "—"
    }

    private var muteSymbol: String {
        if viewModel.muted { return "speaker.slash.fill" }
        guard let volume = viewModel.volume else { return "speaker.wave.2.fill" }
        switch volume {
        case 0: return "speaker.fill"
        case 1...33: return "speaker.wave.1.fill"
        case 34...66: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }
}

private struct VolumeSlider: View {
    let value: Int
    let dimmed: Bool
    let enabled: Bool
    let onBegin: () -> Void
    let onChange: (Int) -> Void
    let onEnd: () -> Void

    @Environment(\.palette) private var palette
    @ViewState private var dragging = false
    @ViewState private var hovering = false

    private let knob: CGFloat = 14
    private let track: CGFloat = 4

    var body: some View {
        GeometryReader { proxy in
            let usable = max(1, proxy.size.width - knob)
            let fraction = CGFloat(min(100, max(0, value))) / 100
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(palette.control)
                    .frame(height: track)
                Capsule()
                    .fill(palette.coralGradient)
                    .frame(width: knob / 2 + usable * fraction, height: track)
                    .opacity(dimmed ? 0.35 : 1)
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().strokeBorder(palette.cardBorder, lineWidth: 0.5))
                    .shadow(color: palette.cardShadow.opacity(dragging ? 2.4 : 1.6), radius: dragging ? 3 : 2, y: 1)
                    .frame(width: knob, height: knob)
                    .scaleEffect(dragging ? 1.12 : (hovering ? 1.05 : 1))
                    .offset(x: usable * fraction)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { hovering = enabled && $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        guard enabled else { return }
                        if !dragging {
                            dragging = true
                            onBegin()
                        }
                        let raw = (gesture.location.x - knob / 2) / usable
                        onChange(Int((min(1, max(0, raw)) * 100).rounded()))
                    }
                    .onEnded { _ in
                        guard dragging else { return }
                        dragging = false
                        onEnd()
                    }
            )
            .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.15), value: dragging)
        }
        .accessibilityElement()
        .accessibilityLabel("音量")
        .accessibilityValue("\(value)%")
        .accessibilityAdjustableAction { direction in
            guard enabled else { return }
            switch direction {
            case .increment: onChange(min(100, value + 5))
            case .decrement: onChange(max(0, value - 5))
            @unknown default: break
            }
        }
    }
}

// MARK: - Sleep Card

private struct SleepCard: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var editingCustom = false

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "moon.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(viewModel.sleepActive ? palette.coralText : palette.ink2)
                        .frame(width: 14)
                    Text("睡前休眠")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.ink)
                    Spacer(minLength: 8)
                    ZStack(alignment: .trailing) {
                        if viewModel.sleepActive {
                            activeCluster
                                .transition(Motion.swap(reduceMotion))
                        } else {
                            Text("未开启")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.ink3)
                                .transition(Motion.swap(reduceMotion))
                        }
                    }
                }
                .frame(height: 24)
                .animation(Motion.standard(reduceMotion), value: viewModel.sleepActive)

                ZStack {
                    if editingCustom {
                        CustomMinutesEditor(
                            initialMinutes: viewModel.customSleepMinutes ?? 45,
                            onStart: { minutes in
                                editingCustom = false
                                viewModel.startSleepTimer(minutes: minutes)
                            },
                            onCancel: { editingCustom = false }
                        )
                        .transition(Motion.swap(reduceMotion))
                    } else {
                        presetRow
                            .transition(Motion.swap(reduceMotion))
                    }
                }
                .frame(height: MainWindowLayout.controlHeight)
                .animation(Motion.standard(reduceMotion), value: editingCustom)

                HStack {
                    Text("息屏时退出抖音")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.ink2)
                    Spacer(minLength: 0)
                    Toggle(
                        "息屏时退出抖音",
                        isOn: Binding(
                            get: { viewModel.quitDouyinOnSleep },
                            set: { viewModel.setQuitDouyinOnSleep($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(WarmSwitchStyle())
                }
                .frame(height: 20)

                Button(action: viewModel.triggerSleepNow) {
                    ZStack {
                        if viewModel.confirmingSleepNow {
                            Label(viewModel.quitDouyinOnSleep ? "再点一次 · 退出抖音并锁屏" : "再点一次 · 静音并锁屏", systemImage: "exclamationmark.circle.fill")
                                .transition(Motion.swap(reduceMotion))
                        } else {
                            Label("立即锁屏关屏", systemImage: "power")
                                .transition(Motion.swap(reduceMotion))
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: viewModel.confirmingSleepNow ? .danger : .ghost, height: MainWindowLayout.controlHeight, fontSize: 12))
                .animation(Motion.standard(reduceMotion), value: viewModel.confirmingSleepNow)
            }
        }
    }

    private var activeCluster: some View {
        HStack(spacing: 8) {
            ZStack {
                Circle()
                    .stroke(palette.control, lineWidth: 2.5)
                Circle()
                    .trim(from: 0, to: viewModel.sleepProgress)
                    .stroke(palette.coralGradient, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion ? nil : .linear(duration: 1), value: viewModel.sleepProgress)
            }
            .frame(width: 16, height: 16)

            Text(viewModel.formattedSleepRemaining)
                .font(.system(size: 13.5, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(palette.coralText)
                .contentTransition(.numericText(countsDown: true))
                .animation(Motion.standard(reduceMotion), value: viewModel.sleepRemainingSec)

            Button("取消", action: viewModel.cancelSleepTimer)
                .buttonStyle(PillButtonStyle(kind: .quiet, height: 22, fontSize: 11.5))
        }
        .fixedSize()
    }

    private var presetRow: some View {
        HStack(spacing: 6) {
            ForEach(AppConfig.presetSleepMinutes, id: \.self) { minutes in
                Button("\(minutes)分") {
                    viewModel.startSleepTimer(minutes: minutes)
                }
                .buttonStyle(ChipButtonStyle(selected: viewModel.activeSleepMinutes == minutes))
            }
            customChip
        }
    }

    @ViewBuilder
    private var customChip: some View {
        if let custom = viewModel.customSleepMinutes {
            Button("\(custom)分") {
                viewModel.startSleepTimer(minutes: custom)
            }
            .buttonStyle(ChipButtonStyle(selected: viewModel.activeSleepMinutes == custom))
            .overlay(alignment: .topTrailing) {
                Button {
                    editingCustom = true
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 7.5, weight: .bold))
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(BadgeButtonStyle())
                .offset(x: 3, y: -4)
                .help("修改自定义时长")
            }
            .contextMenu {
                Button("修改自定义时长…") { editingCustom = true }
            }
        } else {
            Button("自定义") {
                editingCustom = true
            }
            .buttonStyle(ChipButtonStyle(selected: false))
        }
    }
}

private struct CustomMinutesEditor: View {
    let onStart: (Int) -> Void
    let onCancel: () -> Void

    @Environment(\.palette) private var palette
    @ViewState private var minutes: Int
    @ViewState private var text: String
    @FocusState private var fieldFocused: Bool

    private static let range = AppConfig.sleepMinutesRange

    init(initialMinutes: Int, onStart: @escaping (Int) -> Void, onCancel: @escaping () -> Void) {
        self.onStart = onStart
        self.onCancel = onCancel
        let clamped = min(max(initialMinutes, Self.range.lowerBound), Self.range.upperBound)
        _minutes = State(initialValue: clamped)
        _text = State(initialValue: String(clamped))
    }

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 0) {
                stepButton("minus") { setMinutes(max(Self.range.lowerBound, (minutes - 1) / 5 * 5)) }
                HStack(spacing: 2) {
                    TextField("", text: $text)
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.trailing)
                        .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(palette.ink)
                        .frame(width: 30)
                        .focused($fieldFocused)
                        .onChange(of: text) { _, newValue in
                            let digits = String(newValue.filter(\.isNumber).prefix(3))
                            if digits != newValue { text = digits }
                            if let parsed = Int(digits) { minutes = parsed }
                        }
                        .onSubmit(start)
                        .onExitCommand(perform: onCancel)
                    Text("分")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.ink2)
                }
                .frame(maxWidth: .infinity)
                stepButton("plus") { setMinutes(min(Self.range.upperBound, (minutes / 5 + 1) * 5)) }
            }
            .frame(height: MainWindowLayout.controlHeight)
            .background(palette.control, in: Capsule())

            Button("开始", action: start)
                .buttonStyle(PillButtonStyle(kind: .primary, height: MainWindowLayout.controlHeight, fontSize: 12))
                .disabled(!Self.range.contains(minutes))
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 14)
            }
            .buttonStyle(IconButtonStyle(active: false))
            .help("取消")
        }
        .onAppear { fieldFocused = true }
    }

    private func stepButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .frame(width: 30, height: MainWindowLayout.controlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(StepButtonStyle())
    }

    private func setMinutes(_ value: Int) {
        minutes = value
        text = String(value)
    }

    private func start() {
        guard Self.range.contains(minutes) else { return }
        onStart(minutes)
    }
}

// MARK: - Pairing Overlay

private struct PairingOverlay: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var displayScale
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            scrim
                .contentShape(Rectangle())
                .onTapGesture(perform: viewModel.hidePairing)

            VStack(spacing: 12) {
                HStack {
                    Text("手机扫码配对")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.ink)
                    Spacer(minLength: 0)
                    Button(action: viewModel.hidePairing) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 14)
                    }
                    .buttonStyle(IconButtonStyle(active: false))
                    .keyboardShortcut(.cancelAction)
                    .help("关闭")
                }

                qrTile

                Text(viewModel.lanBaseURL)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                HStack(spacing: 8) {
                    Button(action: viewModel.copyIPAddress) {
                        Label("复制 IP", systemImage: "doc.on.doc").frame(maxWidth: .infinity)
                    }
                    Button(action: viewModel.copyLocalAddress) {
                        Label("复制 .local", systemImage: "link").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(PillButtonStyle(kind: .quiet, height: MainWindowLayout.controlHeight, fontSize: 12))

                HStack(spacing: 8) {
                    ZStack(alignment: .leading) {
                        if let notice = viewModel.copiedNotice {
                            NoticePill(text: notice, systemImage: "checkmark.circle.fill")
                                .id(notice)
                                .transition(Motion.swap(reduceMotion))
                        } else if viewModel.phoneConnected {
                            NoticePill(text: "手机已连接", systemImage: "iphone.gen3")
                                .transition(Motion.swap(reduceMotion))
                        }
                    }
                    Spacer(minLength: 0)
                    Button(action: viewModel.resetPairingToken) {
                        Label("重置配对码", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(PillButtonStyle(kind: .text, height: 22, fontSize: 11.5))
                }
                .frame(height: 22)
                .animation(Motion.standard(reduceMotion), value: viewModel.copiedNotice)
                .animation(Motion.standard(reduceMotion), value: viewModel.phoneConnected)
            }
            .padding(16)
            .frame(width: 280)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(palette.card)
                    .shadow(color: palette.cardShadow.opacity(2), radius: 24, y: 10)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(palette.cardBorder, lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private var scrim: some View {
        if isSnapshot {
            palette.scrim
        } else {
            palette.scrim.background(.ultraThinMaterial)
        }
    }

    private var qrTile: some View {
        let inner = MainWindowLayout.qrSide - 20
        return ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.qrTile)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color(hex: 0x3C342D).opacity(0.08), lineWidth: 1)
                )
            if let qr = viewModel.qrCode {
                let side = qr.side(fitting: inner, backingScale: max(1, displayScale))
                Image(nsImage: qr.image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: side, height: side)
                    .accessibilityLabel("配对二维码")
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: MainWindowLayout.qrSide, height: MainWindowLayout.qrSide)
    }
}

private struct NoticePill: View {
    let text: String
    let systemImage: String
    @Environment(\.palette) private var palette

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(palette.online)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(height: 22)
            .background(palette.online.opacity(0.13), in: Capsule())
    }
}

// MARK: - Building Blocks

private struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.palette) private var palette

    var body: some View {
        content
            .padding(MainWindowLayout.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: MainWindowLayout.cardRadius, style: .continuous)
                    .fill(palette.card)
                    .shadow(color: palette.cardShadow, radius: 6, y: 2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: MainWindowLayout.cardRadius, style: .continuous)
                    .strokeBorder(palette.cardBorder, lineWidth: 1)
            )
            // Porcelain edge: a 1px highlight along the top rim only.
            .overlay(alignment: .top) {
                RoundedRectangle(cornerRadius: MainWindowLayout.cardRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(colors: [palette.cardHighlight, .clear], startPoint: .top, endPoint: .init(x: 0.5, y: 0.18)),
                        lineWidth: 1
                    )
            }
    }
}

struct PillButtonStyle: ButtonStyle {
    enum Kind {
        case primary, quiet, ghost, text, amber, danger
    }

    let kind: Kind
    var height: CGFloat = MainWindowLayout.controlHeight
    var fontSize: CGFloat = 12

    func makeBody(configuration: Configuration) -> some View {
        PillButtonBody(configuration: configuration, kind: kind, height: height, fontSize: fontSize)
    }
}

private struct PillButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let kind: PillButtonStyle.Kind
    let height: CGFloat
    let fontSize: CGFloat

    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var hovering = false

    var body: some View {
        configuration.label
            .font(.system(size: fontSize, weight: kind == .text ? .medium : .semibold))
            .labelStyle(CompactLabelStyle())
            .foregroundStyle(foreground)
            .lineLimit(1)
            .padding(.horizontal, kind == .text ? 6 : 11)
            .frame(height: height)
            .background(background)
            .overlay {
                if kind == .ghost {
                    Capsule().strokeBorder(palette.line, lineWidth: 1)
                }
            }
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.78 : 1) : 0.55)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.15), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }

    private var foreground: Color {
        switch kind {
        case .primary, .danger: return .white
        case .quiet: return palette.ink
        case .ghost: return hovering ? palette.ink : palette.ink2
        case .text: return hovering ? palette.ink : palette.ink2
        case .amber: return palette.amberText
        }
    }

    @ViewBuilder
    private var background: some View {
        switch kind {
        case .primary:
            Capsule().fill(palette.coralGradient).brightness(hovering ? 0.03 : 0)
        case .danger:
            Capsule().fill(palette.danger).brightness(hovering ? 0.03 : 0)
        case .quiet:
            Capsule().fill(hovering ? palette.controlHover : palette.control)
        case .ghost, .text:
            Capsule().fill(hovering ? palette.control : Color.clear)
        case .amber:
            Capsule().fill(palette.amberSoft.opacity(hovering ? 1.6 : 1.2))
        }
    }
}

private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 10.5, weight: .semibold))
            configuration.title
        }
    }
}

private struct ChipButtonStyle: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        ChipBody(configuration: configuration, selected: selected)
    }

    private struct ChipBody: View {
        let configuration: ButtonStyle.Configuration
        let selected: Bool
        @Environment(\.palette) private var palette
        @ViewState private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(selected ? palette.coralText : palette.ink)
                .frame(maxWidth: .infinity)
                .frame(height: MainWindowLayout.controlHeight)
                .background(
                    Capsule().fill(selected ? palette.coralSoft : (hovering ? palette.controlHover : palette.control))
                )
                .overlay {
                    if selected {
                        Capsule().strokeBorder(palette.coralStart.opacity(0.45), lineWidth: 1)
                    }
                }
                .contentShape(Capsule())
                .opacity(configuration.isPressed ? 0.78 : 1)
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.15), value: configuration.isPressed)
                .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.2), value: selected)
                .onHover { hovering = $0 }
        }
    }
}

private struct BadgeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        BadgeBody(configuration: configuration)
    }

    private struct BadgeBody: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.palette) private var palette

        var body: some View {
            configuration.label
                .foregroundStyle(Color.white)
                .background(Circle().fill(palette.coralGradient))
                .overlay(Circle().strokeBorder(palette.card, lineWidth: 1.5))
                .contentShape(Circle())
                .opacity(configuration.isPressed ? 0.78 : 1)
        }
    }
}

private struct IconButtonStyle: ButtonStyle {
    let active: Bool

    func makeBody(configuration: Configuration) -> some View {
        IconBody(configuration: configuration, active: active)
    }

    private struct IconBody: View {
        let configuration: ButtonStyle.Configuration
        let active: Bool
        @Environment(\.palette) private var palette
        @Environment(\.isEnabled) private var isEnabled
        @ViewState private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(active ? palette.coralText : palette.ink2)
                .frame(width: MainWindowLayout.controlHeight, height: MainWindowLayout.controlHeight)
                .background(Circle().fill(active ? palette.coralSoft : (hovering && isEnabled ? palette.controlHover : palette.control)))
                .contentShape(Circle())
                .opacity(configuration.isPressed ? 0.78 : 1)
                .scaleEffect(configuration.isPressed ? 0.95 : 1)
                .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.15), value: configuration.isPressed)
                .onHover { hovering = $0 }
        }
    }
}

private struct StepButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StepBody(configuration: configuration)
    }

    private struct StepBody: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.palette) private var palette
        @ViewState private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(hovering ? palette.ink : palette.ink2)
                .opacity(configuration.isPressed ? 0.6 : 1)
                .onHover { hovering = $0 }
        }
    }
}

private struct WarmSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        WarmSwitch(configuration: configuration)
    }

    private struct WarmSwitch: View {
        let configuration: ToggleStyle.Configuration
        @Environment(\.palette) private var palette
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            Button {
                configuration.isOn.toggle()
            } label: {
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(palette.control)
                    Capsule()
                        .fill(palette.coralGradient)
                        .opacity(configuration.isOn ? 1 : 0)
                    Circle()
                        .fill(Color.white)
                        .shadow(color: palette.cardShadow.opacity(2.5), radius: 1.5, y: 0.5)
                        .padding(2)
                }
                .frame(width: 32, height: 18)
                .animation(Motion.standard(reduceMotion), value: configuration.isOn)
            }
            .buttonStyle(.plain)
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }
            }
        }
    }
}

// MARK: - Offscreen Preview Scenes

/// Fixed states rendered by `--render-preview` so the window can be reviewed without opening it.
enum MainWindowPreviewScene: CaseIterable {
    case dark, light, discover, opening, feedError, sleepActive, pairing, updateAvailable

    var fileName: String {
        switch self {
        case .dark: return "mac-dark.png"
        case .light: return "mac-light.png"
        case .discover: return "mac-discover.png"
        case .opening: return "mac-opening.png"
        case .feedError: return "mac-feed-error.png"
        case .sleepActive: return "mac-sleep-active.png"
        case .pairing: return "mac-pairing.png"
        case .updateAvailable: return "mac-update-available.png"
        }
    }

    var colorScheme: ColorScheme {
        self == .light ? .light : .dark
    }

    func configure(_ viewModel: MainWindowViewModel) {
        viewModel.setServerState(running: true, port: AppConfig.defaultPort, error: nil)
        viewModel.lanIP = "192.168.1.8"
        viewModel.localHost = "Living-Room-Mac.local"
        viewModel.accessibilityTrusted = true
        viewModel.douyinRunning = true
        viewModel.douyinFeedState = .recommend
        viewModel.audioDevice = "MacBook Pro 扬声器"
        viewModel.volume = 45
        viewModel.volumeAdjustable = true
        viewModel.phoneConnected = true
        viewModel.receipt = ActionReceipt(label: "上滑 · 下一条", at: Date())

        switch self {
        case .dark:
            break
        case .discover:
            viewModel.douyinFeedState = .discover
            viewModel.receipt = nil
        case .opening:
            viewModel.douyinOpening = true
            viewModel.douyinFeedState = .unknown
            viewModel.receipt = ActionReceipt(label: "一键开刷", at: Date())
        case .feedError:
            viewModel.douyinFeedState = .other
            viewModel.douyinFeedError = "找不到「推荐」入口，请手动切换"
            viewModel.receipt = nil
        case .light:
            viewModel.douyinFeedState = .notRunning
            viewModel.douyinRunning = false
            viewModel.accessibilityTrusted = false
            viewModel.phoneConnected = false
            viewModel.receipt = nil
        case .sleepActive:
            viewModel.customSleepMinutes = 45
            viewModel.sleepTotalSec = 45 * 60
            viewModel.sleepRemainingSec = 29 * 60 + 48
            viewModel.receipt = ActionReceipt(label: "定时 45 分", at: Date())
        case .pairing:
            viewModel.pairingVisible = true
            viewModel.receipt = nil
        case .updateAvailable:
            viewModel.updateState = .available(ReleaseUpdateInfo(
                version: "1.3.0",
                downloadURL: URL(string: "https://github.com/MeloMei/CouchSwipe/releases/download/v1.3.0/CouchSwipe-macOS-arm64.zip")!,
                htmlURL: URL(string: "https://github.com/MeloMei/CouchSwipe/releases/tag/v1.3.0")!
            ))
            viewModel.receipt = nil
        }
        viewModel.updateQRCodeIfNeeded()
    }
}
