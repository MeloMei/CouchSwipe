import AppKit
import CoreImage
import SwiftUI

// MARK: - View Model

struct ActionReceipt: Equatable {
    let label: String
    let at: Date

    /// How long the receipt reads as live before it settles into the last-action line.
    static let lifetime: TimeInterval = 2.5

    func age(at now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(at)))
        switch seconds {
        case ..<5: return "刚刚"
        case ..<60: return "\(seconds) 秒前"
        case ..<3600: return "\(seconds / 60) 分钟前"
        default: return "\(seconds / 3600) 小时前"
        }
    }
}

enum PairingFeedback: Equatable {
    case copiedIP, copiedLocal, tokenReset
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
    @Published var pairingFeedback: PairingFeedback?
    @Published var qrCode: QRCodeBitmap?
    @Published var confirmingSleepNow = false
    @Published var phoneConnected = false
    @Published var phoneHeartbeatAt: Date?
    @Published var receipt: ActionReceipt?
    @Published var receiptFresh = false
    @Published var glassOpacity: Int
    @Published var pairingVisible = false
    @Published var updateState: UpdateState = .idle

    let appVersion: String
    private let configStore: ConfigStore
    private let controller: DouyinController
    private let updateManager: UpdateManager
    private var pollTimer: Timer?
    private var feedbackResetWorkItem: DispatchWorkItem?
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
        self.glassOpacity = configStore.glassOpacity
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

    var localBaseURL: String {
        "http://\(localHost):\(port)"
    }

    var localPairingURL: String {
        "\(localBaseURL)/?t=\(token)"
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

    /// The shared presets plus the remembered custom duration, the same four choices the phone offers.
    var sleepChoices: [Int] {
        (AppConfig.presetSleepMinutes + [customSleepMinutes ?? MainWindowViewModel.defaultCustomSleepMinutes]).sorted()
    }

    static let defaultCustomSleepMinutes = 45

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
        receipt = ActionReceipt(label: label, at: at)
        receiptFresh = age < ActionReceipt.lifetime
        receiptResetWorkItem?.cancel()
        guard receiptFresh else { return }
        let item = DispatchWorkItem { [weak self] in
            if self?.receipt?.at == at {
                self?.receiptFresh = false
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
        copyToPasteboard(ipPairingURL, feedback: .copiedIP)
    }

    func copyLocalAddress() {
        copyToPasteboard(localPairingURL, feedback: .copiedLocal)
    }

    func resetPairingToken() {
        token = configStore.resetToken()
        updateQRCodeIfNeeded()
        showPairingFeedback(.tokenReset)
    }

    // MARK: Glass

    /// Follows the slider live; the value reaches disk once, in `commitGlassOpacity`.
    func previewGlassOpacity(_ percent: Int) {
        glassOpacity = AppConfig.clampGlassOpacity(percent)
    }

    func commitGlassOpacity() {
        configStore.setGlassOpacity(glassOpacity)
    }

    func setGlassOpacity(_ percent: Int) {
        previewGlassOpacity(percent)
        commitGlassOpacity()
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

    private func copyToPasteboard(_ text: String, feedback: PairingFeedback) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        showPairingFeedback(feedback)
    }

    private func showPairingFeedback(_ feedback: PairingFeedback) {
        pairingFeedback = feedback
        feedbackResetWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.pairingFeedback = nil
        }
        feedbackResetWorkItem = item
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
    static let width: CGFloat = 396
    /// Height of the `.unifiedCompact` toolbar strip on macOS 26+; the live window passes its measured value instead.
    static let titlebarHeight: CGFloat = 40
    static let groupInset: CGFloat = 12
    static let groupSpacing: CGFloat = 10
    static let groupRadius: CGFloat = 12
    static let rowLeading: CGFloat = 14
    static let rowTrailing: CGFloat = 12
    /// Text sitting straight on the glass shares the left and right axes of the text inside the cards.
    static let glassTextLeading = groupInset + rowLeading
    static let glassTextTrailing = groupInset + rowTrailing
    static let pillHeight: CGFloat = 26
    static let qrSide: CGFloat = 224
}

/// Zero-chroma ink on matte cards; light and dark are mirror images, so state is carried by shape and weight, never hue.
struct Palette {
    let ink: Color
    let ink2: Color
    let ink3: Color
    let rule: Color
    let card: Color
    let sheet: Color
    let fill: Color
    let fillHover: Color
    let inverse: Color
    let glassTint: Color
    let knob: Color
    let knobShadow: Color
    let knobEdge: Color
    let segmentLens: Color
    let switchOffTrack: Color
    let switchKnobOn: Color
    let halo: Color
    let cardShadow: Color
    /// Combined opacity of tint and scrim under text that sits straight on the glass, whatever the wallpaper.
    /// Light text needs a deeper floor than dark text: a bright wallpaper patch under a thin dark veil is the worst case.
    let textFloor: Double

    static let dark = Palette(
        ink: Color(hex: 0xF2F2F4),
        ink2: Color(hex: 0xF2F2F4).opacity(0.7),
        ink3: Color(hex: 0xF2F2F4).opacity(0.56),
        rule: Color.white.opacity(0.08),
        card: Color(hex: 0x1B1B1E),
        sheet: Color(hex: 0x19191C),
        fill: Color.white.opacity(0.09),
        fillHover: Color.white.opacity(0.14),
        inverse: Color(hex: 0x111113),
        glassTint: Color(hex: 0x222226),
        knob: Color(hex: 0xF5F5F7),
        knobShadow: Color(hex: 0x0C0C0E).opacity(0.45),
        knobEdge: Color(hex: 0x0C0C0E).opacity(0.4),
        segmentLens: Color(hex: 0x4A4A50),
        switchOffTrack: Color(hex: 0x7F7F7F).opacity(0.32),
        switchKnobOn: Color(hex: 0x111113),
        halo: Color(hex: 0x0C0C0E).opacity(0.32),
        cardShadow: Color(hex: 0x0C0C0E).opacity(0.18),
        textFloor: 0.86
    )

    static let light = Palette(
        ink: Color(hex: 0x111113),
        ink2: Color(hex: 0x111113).opacity(0.68),
        ink3: Color(hex: 0x111113).opacity(0.6),
        rule: Color(hex: 0x111113).opacity(0.075),
        card: Color.white,
        sheet: Color(hex: 0xF4F4F6),
        fill: Color(hex: 0x111113).opacity(0.05),
        fillHover: Color(hex: 0x111113).opacity(0.085),
        inverse: Color.white,
        glassTint: Color.white,
        knob: Color.white,
        knobShadow: Color(hex: 0x111113).opacity(0.18),
        knobEdge: Color(hex: 0x111113).opacity(0.14),
        segmentLens: Color.white,
        switchOffTrack: Color(hex: 0x7F7F7F).opacity(0.32),
        switchKnobOn: Color.white,
        halo: Color.white.opacity(0.6),
        cardShadow: Color(hex: 0x111113).opacity(0.06),
        textFloor: 0.78
    )
}

/// One percentage drives every optical parameter of the window glass, so the slider, the readout and the base never disagree.
struct GlassLevel: Equatable {
    struct Preset {
        let name: String
        let percent: Int
    }

    static let presets = [Preset(name: "清透", percent: 25), Preset(name: "标准", percent: 50), Preset(name: "磨砂", percent: 80)]
    static let snapDistance = 2

    let percent: Int

    init(percent: Int) {
        self.percent = AppConfig.clampGlassOpacity(percent)
    }

    /// Values within 2% of a preset land exactly on it, so the three named stops are easy to hit by hand.
    static func snapped(_ raw: Double) -> Int {
        let value = AppConfig.clampGlassOpacity(Int(raw.rounded()))
        return presets.first { abs($0.percent - value) <= snapDistance }?.percent ?? value
    }

    var fraction: Double {
        let range = AppConfig.glassOpacityRange
        return Double(percent - range.lowerBound) / Double(range.upperBound - range.lowerBound)
    }

    var name: String {
        percent < 38 ? "清透" : percent < 66 ? "标准" : "磨砂"
    }

    /// The clearest band uses `.clear` glass so the wallpaper reads through; the rest frost with `.regular`.
    var isClear: Bool {
        percent < 38
    }

    /// Tint laid over the glass: 8% at the clearest stop, 92% at the most frosted.
    var tintOpacity: Double {
        0.08 + 0.84 * fraction
    }

    /// Opacity of the scrim layer itself: stacked over the tint it lifts the combined cover to `floor`.
    func scrimOpacity(reaching floor: Double) -> Double {
        max(0, (floor - tintOpacity) / (1 - tintOpacity))
    }
}

/// Critically damped curve everywhere: quick, no overshoot, interruptible mid-flight.
enum Motion {
    static func standard(_ reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .timingCurve(0.22, 1, 0.36, 1, duration: 0.22)
    }

    static func lens(_ reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .timingCurve(0.22, 1, 0.36, 1, duration: 0.26)
    }

    static func press(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.12)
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

    /// The pairing sheet grows out of the toolbar button at the top right and folds back into it.
    static func sheet(_ reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.98, anchor: UnitPoint(x: 0.94, y: 0)).combined(with: .opacity)
    }
}

private struct PaletteKey: EnvironmentKey {
    static let defaultValue = Palette.dark
}

private struct GlassLevelKey: EnvironmentKey {
    static let defaultValue = GlassLevel(percent: AppConfig.defaultGlassOpacity)
}

private struct SnapshotKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var palette: Palette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }

    var glassLevel: GlassLevel {
        get { self[GlassLevelKey.self] }
        set { self[GlassLevelKey.self] = newValue }
    }

    /// Offscreen renders cannot host AppKit views or sample a backdrop, so window-only affordances step aside.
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

/// Layer 1 is the window's glass base, layer 3 the matte cards with hairlines, layer 4 the few controls that turn to glass.
struct MainWindowView: View {
    @ObservedObject var viewModel: MainWindowViewModel
    var titlebarHeight: CGFloat = MainWindowLayout.titlebarHeight
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let palette = colorScheme == .dark ? Palette.dark : Palette.light
        let level = GlassLevel(percent: viewModel.glassOpacity)
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                WindowHeader(height: titlebarHeight)
                HeroSection(viewModel: viewModel)
            }
            .background { GlassTextScrim(edge: .top) }

            VStack(spacing: MainWindowLayout.groupSpacing) {
                if viewModel.showsUpdateCard {
                    UpdateGroup(viewModel: viewModel)
                }
                DouyinAudioGroup(viewModel: viewModel)
                SleepGroup(viewModel: viewModel)
                GlassGroup(viewModel: viewModel)
            }
            .padding(.horizontal, MainWindowLayout.groupInset)
            // The footer scrim overhangs upwards; the cards stay above it so their matte colour is never tinted.
            .zIndex(1)

            WindowFooter(viewModel: viewModel)
                .background { GlassTextScrim(edge: .bottom) }
        }
        .overlay(alignment: .top) {
            if viewModel.pairingVisible {
                PairingSheet(viewModel: viewModel)
                    .padding(.top, titlebarHeight)
                    .transition(Motion.sheet(reduceMotion))
            }
        }
        .animation(Motion.standard(reduceMotion), value: viewModel.pairingVisible)
        .frame(width: MainWindowLayout.width)
        .fixedSize(horizontal: false, vertical: true)
        .background { WindowGlassBase() }
        .ignoresSafeArea()
        .environment(\.palette, palette)
        .environment(\.glassLevel, level)
        // Keeps the glass lit while another app is frontmost; the window is mostly glanced at from the couch.
        .environment(\.appearsActive, true)
    }
}

/// Native glass behind everything, with a separately composited tint so dark mode never turns muddy.
private struct WindowGlassBase: View {
    @Environment(\.palette) private var palette
    @Environment(\.glassLevel) private var level
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        // The window itself rounds the corners, so the base fills the whole content rect.
        let shape = Rectangle()
        let tint = shape.fill(palette.glassTint.opacity(level.tintOpacity))
        if reduceTransparency {
            shape.fill(palette.glassTint)
        } else if isSnapshot {
            // The render harness paints a blurred wallpaper behind, standing in for what the glass samples.
            tint
        } else if #available(macOS 26.0, *) {
            Color.clear
                .background { tint }
                .glassEffect(level.isClear ? .clear : .regular, in: shape)
                .overlay {
                    if contrast == .increased {
                        shape.strokeBorder(palette.rule, lineWidth: 0.5)
                    }
                }
        } else {
            Color.clear
                .background { tint }
                .background(level.isClear ? .ultraThinMaterial : .regularMaterial, in: shape)
        }
    }
}

/// Header, hero and footer text sit straight on the glass: a feathered band of tint keeps them readable at the clearest setting.
private struct GlassTextScrim: View {
    static let fadeOverhang: CGFloat = 28
    let edge: VerticalEdge
    @Environment(\.palette) private var palette
    @Environment(\.glassLevel) private var level

    var body: some View {
        let floor = palette.glassTint.opacity(level.scrimOpacity(reaching: palette.textFloor))
        LinearGradient(
            stops: [
                .init(color: floor, location: 0),
                .init(color: floor, location: 0.7),
                .init(color: floor.opacity(0), location: 1)
            ],
            startPoint: edge == .top ? .top : .bottom,
            endPoint: edge == .top ? .bottom : .top
        )
        // The fade runs out behind the neighbouring card, so every line of text sits on the full floor.
        .padding(edge == .top ? .bottom : .top, -Self.fadeOverhang)
        .allowsHitTesting(false)
    }
}

/// On clear glass, floating text also carries a faint halo so its edges hold against bright patches of wallpaper.
private struct GlassHalo: ViewModifier {
    @Environment(\.palette) private var palette
    @Environment(\.glassLevel) private var level

    func body(content: Content) -> some View {
        content.shadow(color: level.isClear ? palette.halo : .clear, radius: 2, y: 0.5)
    }
}

private extension View {
    func glassHalo() -> some View {
        modifier(GlassHalo())
    }
}

private struct WindowHeader: View {
    let height: CGFloat
    @Environment(\.palette) private var palette
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        ZStack {
            if !isSnapshot {
                WindowDragRegion()
            }
            Text("躺刷")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.ink)
                .glassHalo()
                .allowsHitTesting(false)
            if isSnapshot {
                // The live window shows the native toolbar button here; offscreen renders draw its silhouette.
                HStack {
                    Spacer(minLength: 0)
                    Image(systemName: "qrcode")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(palette.fill))
                        .overlay(Circle().strokeBorder(palette.rule, lineWidth: 0.5))
                }
                .padding(.trailing, 10)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
    }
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

// MARK: - Hero

private struct HeroSection: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let connected = viewModel.phoneConnected
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                // The mark's dot, not its faint halo, sits on the text axis.
                ConnectionMark(connected: connected, heartbeat: viewModel.phoneHeartbeatAt)
                    .padding(.leading, -3)
                Text(connected ? "手机遥控中" : "等待手机连接")
                    .foregroundStyle(palette.ink2)
                Spacer(minLength: 0)
            }
            .font(.system(size: 12.5))
            .frame(height: 18)

            ZStack(alignment: .leading) {
                Text(headline)
                    .font(.system(size: 26, weight: .medium))
                    .tracking(-0.4)
                    .foregroundStyle(headlineIsLive ? palette.ink : palette.ink2)
                    .lineLimit(1)
                    .id(headline)
                    .transition(Motion.swap(reduceMotion))
            }
            .frame(height: 32, alignment: .leading)
            .padding(.top, 8)
            .animation(Motion.standard(reduceMotion), value: headline)
            .animation(Motion.standard(reduceMotion), value: headlineIsLive)

            HStack(spacing: 8) {
                footnote
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(palette.ink2)
                Spacer(minLength: 8)
                if !connected {
                    Button(action: viewModel.showPairing) {
                        Label("扫码连接", systemImage: "qrcode")
                    }
                    .buttonStyle(PillButtonStyle(kind: .quiet))
                }
            }
            .frame(height: MainWindowLayout.pillHeight)
            .padding(.top, 2)
        }
        .glassHalo()
        .padding(.leading, MainWindowLayout.glassTextLeading)
        .padding(.trailing, MainWindowLayout.glassTextTrailing)
        .padding(.top, 2)
        .padding(.bottom, 12)
    }

    private var headline: String {
        guard viewModel.phoneConnected else { return "扫码连上手机" }
        return viewModel.receipt?.label ?? "等待手机操作"
    }

    private var headlineIsLive: Bool {
        !viewModel.phoneConnected || viewModel.receipt == nil || viewModel.receiptFresh
    }

    @ViewBuilder
    private var footnote: some View {
        if !viewModel.phoneConnected {
            Text("手机和 Mac 连同一个 Wi-Fi 即可")
        } else if let receipt = viewModel.receipt {
            TimelineView(.periodic(from: receipt.at, by: 1)) { context in
                Text(receipt.age(at: context.date))
            }
        }
    }
}

/// Connected is a filled dot, waiting is a hollow ring; each phone check-in sends one soft ring outward.
private struct ConnectionMark: View {
    let connected: Bool
    let heartbeat: Date?
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var rippleScale: CGFloat = 1
    @ViewState private var rippleOpacity: Double = 0

    var body: some View {
        ZStack {
            Circle()
                .fill(palette.ink)
                .frame(width: 7, height: 7)
                .scaleEffect(rippleScale)
                .opacity(rippleOpacity)
            Circle()
                .fill(connected ? palette.ink : Color.clear)
                .overlay(Circle().strokeBorder(palette.ink, lineWidth: connected ? 0 : 1.5))
                .frame(width: 7, height: 7)
                .background(Circle().fill(connected ? palette.ink.opacity(0.1) : Color.clear).frame(width: 13, height: 13))
        }
        .frame(width: 13, height: 13)
        .animation(Motion.standard(reduceMotion), value: connected)
        .onChange(of: heartbeat) { _, _ in
            guard connected, !reduceMotion else { return }
            rippleScale = 1
            rippleOpacity = 0.4
            withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 1.1)) {
                rippleScale = 2.6
                rippleOpacity = 0
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Groups

/// Layer 3: one opaque matte card per topic, rows split by 0.5pt hairlines instead of nested boxes.
private struct MatteGroup<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MainWindowLayout.groupRadius, style: .continuous)
        VStack(spacing: 0) {
            content
        }
        .background(shape.fill(palette.card).shadow(color: palette.cardShadow, radius: 1, y: 1))
        .overlay(shape.strokeBorder(palette.rule, lineWidth: 0.5))
    }
}

private struct GroupRow<Content: View>: View {
    /// A continuation row carries the control for the row above, so it drops the hairline and the top padding.
    var continuation = false
    var divided = true
    @ViewBuilder var content: Content
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            content
        }
        .padding(.leading, MainWindowLayout.rowLeading)
        .padding(.trailing, MainWindowLayout.rowTrailing)
        .padding(.top, continuation ? 0 : 7)
        .padding(.bottom, 7)
        .frame(minHeight: continuation ? 34 : 42)
        .overlay(alignment: .top) {
            if divided && !continuation {
                Rectangle().fill(palette.rule).frame(height: 0.5)
            }
        }
    }
}

private struct RowTitle: View {
    let title: String
    var subtitle: String?
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(title)
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                    .help(subtitle)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Douyin, Accessibility, Audio

private struct DouyinAudioGroup: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        MatteGroup {
            GroupRow(divided: false) {
                RowTitle(title: "抖音", subtitle: viewModel.douyinFeedError ?? douyin.status)
                Button(douyin.action, action: viewModel.openDouyin)
                    .buttonStyle(PillButtonStyle(kind: douyin.kind))
                    .disabled(viewModel.douyinOpening)
            }

            GroupRow {
                if viewModel.accessibilityTrusted {
                    RowTitle(title: "辅助功能")
                    Label("已授权", systemImage: "checkmark")
                        .labelStyle(CompactLabelStyle())
                        .font(.system(size: 12))
                        .foregroundStyle(palette.ink2)
                } else {
                    RowTitle(title: "辅助功能", subtitle: "未授权，手机暂时遥控不了抖音")
                    Button("前往授权", action: viewModel.openAccessibilitySettings)
                        .buttonStyle(PillButtonStyle(kind: .primary))
                }
            }

            GroupRow {
                RowTitle(title: viewModel.audioDevice)
                Text(volumeText)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(palette.ink2)
                    .contentTransition(.numericText())
                    .animation(Motion.standard(reduceMotion), value: volumeText)
            }

            GroupRow(continuation: true) {
                Button(action: viewModel.toggleMute) {
                    Image(systemName: muteSymbol)
                        .font(.system(size: 13, weight: .regular))
                        .frame(width: 16)
                }
                .buttonStyle(MiniButtonStyle())
                // The glyph, not its 26pt hit circle, sits on the same left axis as the row titles above.
                .padding(.leading, -5)
                .disabled(!viewModel.volumeAdjustable)
                .help(viewModel.muted ? "取消静音" : "静音")

                LiquidSlider(
                    value: viewModel.volume ?? 0,
                    range: 0...100,
                    step: 5,
                    accessibilityLabel: "音量",
                    accessibilityValue: volumeText,
                    dimmed: viewModel.muted,
                    enabled: viewModel.volumeAdjustable,
                    onBegin: viewModel.beginVolumeDrag,
                    onChange: viewModel.setVolume,
                    onEnd: viewModel.endVolumeDrag
                )
            }
            .help(viewModel.volumeAdjustable ? "" : "当前输出不支持系统音量，请用手机或抖音应用内调节")
        }
    }

    private var douyin: (status: String, action: String, kind: PillButtonStyle.Kind) {
        if viewModel.douyinOpening { return ("正在进入推荐流…", "开刷中…", .quiet) }
        if !viewModel.douyinRunning { return ("未运行", "一键开刷", .primary) }
        switch viewModel.douyinFeedState {
        case .recommend: return ("推荐流就绪", "回到大屏", .quiet)
        case .discover: return ("在精选页", "切回推荐", .primary)
        case .other: return ("不在推荐页", "切回推荐", .primary)
        case .unknown, .notRunning: return ("运行中", "切到推荐", .quiet)
        }
    }

    private var volumeText: String {
        if !viewModel.volumeAdjustable { return "应用内调节" }
        if viewModel.muted { return "静音" }
        if let volume = viewModel.volume { return "\(volume)" }
        return "—"
    }

    private var muteSymbol: String {
        if viewModel.muted { return "speaker.slash.fill" }
        guard let volume = viewModel.volume else { return "speaker.wave.2" }
        switch volume {
        case 0: return "speaker"
        case 1...33: return "speaker.wave.1"
        case 34...66: return "speaker.wave.2"
        default: return "speaker.wave.3"
        }
    }
}

// MARK: Sleep

private struct SleepGroup: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        MatteGroup {
            GroupRow(divided: false) {
                RowTitle(title: "定时息屏")
                if viewModel.sleepActive {
                    Button("取消", action: viewModel.cancelSleepTimer)
                        .buttonStyle(TextButtonStyle())
                    Text(viewModel.formattedSleepRemaining)
                        .font(.system(size: 19, weight: .medium).monospacedDigit())
                        .tracking(-0.2)
                        .foregroundStyle(palette.ink)
                        .contentTransition(.numericText(countsDown: true))
                        .animation(Motion.standard(reduceMotion), value: viewModel.sleepRemainingSec)
                } else {
                    Text("未开启")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.ink2)
                }
            }
            .frame(height: 42)

            GroupRow(continuation: true) {
                SegmentedChoice(
                    choices: viewModel.sleepChoices,
                    selected: viewModel.activeSleepMinutes,
                    title: { "\($0) 分" },
                    onSelect: viewModel.startSleepTimer
                )
            }

            GroupRow {
                Toggle(
                    "息屏时退出抖音",
                    isOn: Binding(
                        get: { viewModel.quitDouyinOnSleep },
                        set: { viewModel.setQuitDouyinOnSleep($0) }
                    )
                )
                .toggleStyle(MonoSwitchStyle())
            }

            GroupRow {
                RowTitle(
                    title: "锁屏关屏",
                    subtitle: viewModel.confirmingSleepNow
                        ? (viewModel.quitDouyinOnSleep ? "再点一次，退出抖音并关屏" : "再点一次，静音并关屏")
                        : nil
                )
                ConfirmKey(armed: viewModel.confirmingSleepNow, action: viewModel.triggerSleepNow)
            }
        }
    }
}

/// Two-step key: the first click arms it for 3 seconds, and a darker tone fills the key from the left as the window closes.
private struct ConfirmKey: View {
    let armed: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            ZStack {
                Text(armed ? "再点确认" : "立即关屏")
                    .id(armed)
                    .transition(Motion.swap(reduceMotion))
            }
        }
        .buttonStyle(PillButtonStyle(kind: armed ? .primary : .quiet))
        .overlay {
            if armed && !reduceMotion {
                ConfirmCountdownFill()
                    .clipShape(Capsule(style: .continuous))
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(Motion.standard(reduceMotion), value: armed)
    }
}

/// A fresh instance per arming, so every countdown starts empty instead of continuing from the last one's end state.
private struct ConfirmCountdownFill: View {
    /// Mirrors the 3-second window `MainWindowViewModel.triggerSleepNow` keeps the key armed for.
    private static let window: TimeInterval = 3

    @Environment(\.palette) private var palette
    @ViewState private var elapsed: CGFloat = 0

    var body: some View {
        Rectangle()
            .fill(palette.inverse.opacity(0.14))
            .scaleEffect(x: elapsed, y: 1, anchor: .leading)
            .onAppear {
                withAnimation(.linear(duration: Self.window)) {
                    elapsed = 1
                }
            }
    }
}

/// Segmented picker whose selection is a solid lens sliding between stops; it fades out when nothing is selected.
private struct SegmentedChoice: View {
    let choices: [Int]
    let selected: Int?
    let title: (Int) -> String
    let onSelect: (Int) -> Void
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let index = selected.flatMap { choices.firstIndex(of: $0) }
        GeometryReader { proxy in
            let segment = (proxy.size.width - 4) / CGFloat(max(1, choices.count))
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(palette.segmentLens)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.12 : 0), lineWidth: 0.5)
                    )
                    .shadow(color: palette.knobShadow, radius: 1.5, y: 0.5)
                    .frame(width: segment, height: proxy.size.height - 4)
                    .offset(x: 2 + segment * CGFloat(index ?? 0))
                    .opacity(index == nil ? 0 : 1)

                HStack(spacing: 0) {
                    ForEach(choices, id: \.self) { minutes in
                        Button(title(minutes)) { onSelect(minutes) }
                            .buttonStyle(SegmentButtonStyle(selected: minutes == selected))
                    }
                }
                .padding(2)
            }
        }
        .frame(height: 28)
        .background(Capsule(style: .continuous).fill(palette.fill))
        .animation(Motion.lens(reduceMotion), value: index)
    }
}

// MARK: Glass

private struct GlassGroup: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette
    @Environment(\.glassLevel) private var level

    var body: some View {
        MatteGroup {
            GroupRow(divided: false) {
                RowTitle(title: "玻璃")
                Text("\(level.name) \(level.percent)%")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(palette.ink2)
            }

            GroupRow(continuation: true) {
                LiquidSlider(
                    value: viewModel.glassOpacity,
                    range: AppConfig.glassOpacityRange,
                    step: 5,
                    accessibilityLabel: "玻璃不透明度",
                    accessibilityValue: "\(level.name) \(level.percent)%",
                    marks: GlassLevel.presets.map { SliderMark(label: $0.name, value: $0.percent) },
                    selectedMark: level.name,
                    snap: GlassLevel.snapped,
                    onBegin: {},
                    onChange: viewModel.previewGlassOpacity,
                    onEnd: viewModel.commitGlassOpacity,
                    onMark: viewModel.setGlassOpacity
                )
            }
        }
    }
}

struct SliderMark {
    let label: String
    let value: Int
}

/// RangeSlider feel: at rest a solid pill, while dragged it swells into a clear lens over the track.
private struct LiquidSlider: View {
    let value: Int
    let range: ClosedRange<Int>
    let step: Int
    let accessibilityLabel: String
    let accessibilityValue: String
    var marks: [SliderMark] = []
    var selectedMark: String?
    var snap: (Double) -> Int = { Int($0.rounded()) }
    var dimmed = false
    var enabled = true
    let onBegin: () -> Void
    let onChange: (Int) -> Void
    let onEnd: () -> Void
    var onMark: (Int) -> Void = { _ in }

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.isSnapshot) private var isSnapshot
    @ViewState private var dragging = false
    @ViewState private var snapCount = 0

    /// Half the knob width, so the knob's centre reaches both ends without overflowing the row.
    private let inset: CGFloat = 13
    private let trackHeight: CGFloat = 24

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                let usable = max(1, proxy.size.width - inset * 2)
                ZStack(alignment: .leading) {
                    track(usable: usable)
                    ForEach(marks, id: \.value) { mark in
                        Capsule()
                            .fill(palette.switchOffTrack)
                            .frame(width: 2, height: 6)
                            .offset(x: inset + usable * fraction(of: mark.value) - 1)
                    }
                    knob
                        .offset(x: inset + usable * fraction(of: value) - inset)
                        .animation(dragging ? nil : Motion.standard(reduceMotion), value: value)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(dragGesture(usable: usable))
            }
            .frame(height: trackHeight)

            if !marks.isEmpty {
                markLabels
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
        .accessibilityAdjustableAction { direction in
            guard enabled else { return }
            switch direction {
            case .increment: onMark(snap(Double(min(range.upperBound, value + step))))
            case .decrement: onMark(snap(Double(max(range.lowerBound, value - step))))
            @unknown default: break
            }
        }
    }

    private func fraction(of raw: Int) -> CGFloat {
        let clamped = min(max(raw, range.lowerBound), range.upperBound)
        return CGFloat(clamped - range.lowerBound) / CGFloat(max(1, range.upperBound - range.lowerBound))
    }

    private func track(usable: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Rectangle().fill(palette.switchOffTrack)
            Rectangle()
                .fill(palette.ink)
                .opacity(dimmed || !enabled ? 0.3 : 1)
                .scaleEffect(x: fraction(of: value), y: 1, anchor: .leading)
                .animation(dragging ? nil : Motion.standard(reduceMotion), value: value)
        }
        .frame(width: usable, height: 4)
        .clipShape(Capsule())
        .offset(x: inset)
    }

    private var knob: some View {
        let lens = dragging && !reduceTransparency
        return ZStack {
            Capsule(style: .continuous)
                .fill(palette.knob)
                .shadow(color: palette.knobShadow, radius: 2, y: 1)
                .overlay(Capsule(style: .continuous).strokeBorder(palette.knobEdge, lineWidth: 0.5))
                .opacity(lens ? 0 : 1)
            SliderLens()
                .opacity(lens ? 1 : 0)
        }
        .frame(width: inset * 2, height: 18)
        .scaleEffect(dragging && !reduceMotion ? CGSize(width: 1.5, height: 1.35) : CGSize(width: 1, height: 1))
        .phaseAnimator([false, true], trigger: snapCount) { view, pulsing in
            view.scaleEffect(pulsing && !reduceMotion ? CGSize(width: 1.08, height: 0.92) : CGSize(width: 1, height: 1))
        } animation: { _ in
            .easeOut(duration: 0.08)
        }
        .animation(Motion.standard(reduceMotion), value: dragging)
        .allowsHitTesting(false)
    }

    private var markLabels: some View {
        GeometryReader { proxy in
            let usable = max(1, proxy.size.width - inset * 2)
            ZStack(alignment: .topLeading) {
                ForEach(marks, id: \.value) { mark in
                    Button(mark.label) { onMark(mark.value) }
                        .buttonStyle(MarkButtonStyle(selected: mark.label == selectedMark))
                        .fixedSize()
                        .position(x: inset + usable * fraction(of: mark.value), y: 10)
                }
            }
        }
        .frame(height: 20)
    }

    private func dragGesture(usable: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { gesture in
                guard enabled else { return }
                if !dragging {
                    dragging = true
                    onBegin()
                }
                let ratio = min(1, max(0, (gesture.location.x - inset) / usable))
                let raw = Double(range.lowerBound) + Double(ratio) * Double(range.upperBound - range.lowerBound)
                let next = snap(raw)
                guard next != value else { return }
                if marks.contains(where: { $0.value == next }) {
                    // Hitstop: the knob dips and the trackpad clicks once as it lands on a named stop.
                    snapCount += 1
                    if !isSnapshot {
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    }
                }
                onChange(next)
            }
            .onEnded { _ in
                guard dragging else { return }
                dragging = false
                onEnd()
            }
    }
}

/// The dragged knob: native clear glass on macOS 26+, a hand-built lens with rim highlights before that.
private struct SliderLens: View {
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        let shape = Capsule(style: .continuous)
        if !isSnapshot, #available(macOS 26.0, *) {
            shape
                .fill(Color.white.opacity(0.06))
                .glassEffect(.clear, in: shape)
        } else {
            shape
                .fill(Color.white.opacity(0.1))
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.95), Color.white.opacity(0.25), Color.white.opacity(0.5)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                )
                .shadow(color: Color(hex: 0x0C0C0E).opacity(0.22), radius: 4, y: 2)
        }
    }
}

// MARK: Update

private struct UpdateGroup: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        MatteGroup {
            switch viewModel.updateState {
            case .available(let info):
                GroupRow(divided: false) {
                    RowTitle(title: "发现新版本 v\(info.version)", subtitle: "更新后需重新勾选辅助功能")
                    Button("立即更新", action: viewModel.installUpdate)
                        .buttonStyle(PillButtonStyle(kind: .primary))
                }
                GroupRow(continuation: true) {
                    Spacer(minLength: 0)
                    Button("发布页", action: viewModel.openReleasePage)
                        .buttonStyle(TextButtonStyle())
                    Button("忽略", action: viewModel.ignoreAvailableUpdate)
                        .buttonStyle(TextButtonStyle())
                }

            case .downloading(let progress):
                let clamped = min(1, max(0, progress))
                GroupRow(divided: false) {
                    RowTitle(title: "正在下载新版本…")
                    Text("\(Int((clamped * 100).rounded()))%")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(palette.ink2)
                }
                GroupRow(continuation: true) {
                    ZStack(alignment: .leading) {
                        Capsule().fill(palette.fill)
                        Capsule()
                            .fill(palette.ink)
                            .scaleEffect(x: clamped, y: 1, anchor: .leading)
                            .animation(Motion.standard(reduceMotion), value: clamped)
                    }
                    .frame(height: 3)
                    .clipShape(Capsule())
                }

            case .installing:
                GroupRow(divided: false) {
                    RowTitle(title: "正在校验并重启更新…", subtitle: "重启后如提示未授权，重新勾选辅助功能即可")
                }

            case .checkFailed(let message), .installFailed(_, let message):
                GroupRow(divided: false) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.ink)
                    RowTitle(title: message)
                    Button(action: viewModel.dismissUpdateError) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 16)
                    }
                    .buttonStyle(MiniButtonStyle())
                    .help("关闭")
                }
                GroupRow(continuation: true) {
                    Spacer(minLength: 0)
                    Button("打开发布页", action: viewModel.openReleasePage)
                        .buttonStyle(PillButtonStyle(kind: .quiet))
                    Button(viewModel.updateState.candidate == nil ? "重新检查" : "重试安装", action: viewModel.retryUpdate)
                        .buttonStyle(PillButtonStyle(kind: .primary))
                }

            case .idle, .checking, .upToDate:
                EmptyView()
            }
        }
    }
}

// MARK: - Footer

private struct WindowFooter: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            Text(viewModel.serverRunning ? "躺刷 v\(viewModel.appVersion)" : "遥控服务未启动 · v\(viewModel.appVersion)")
                .help(viewModel.serverError ?? "")
            Spacer(minLength: 8)
            updateControl
        }
        .font(.system(size: 11.5).monospacedDigit())
        .foregroundStyle(palette.ink2)
        .glassHalo()
        .padding(.leading, MainWindowLayout.glassTextLeading)
        .padding(.trailing, MainWindowLayout.glassTextTrailing)
        .padding(.top, 10)
        .padding(.bottom, 14)
    }

    @ViewBuilder
    private var updateControl: some View {
        switch viewModel.updateState {
        case .checking:
            Text("检查中…")
        case .upToDate:
            Text("已是最新")
        case .downloading, .installing:
            Text("更新中…")
        case .idle, .available, .checkFailed, .installFailed:
            Button("检查更新", action: viewModel.checkForUpdatesManually)
                .buttonStyle(TextButtonStyle(compact: true))
        }
    }
}

// MARK: - Pairing Sheet

private struct PairingSheet: View {
    /// The sheet is taller than its content; extra bottom room lifts the code to the optical centre, above the geometric one.
    private static let opticalLift: CGFloat = 24

    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("手机扫码配对")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.ink)
                Spacer(minLength: 0)
                Button(action: viewModel.hidePairing) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 16)
                }
                .buttonStyle(MiniButtonStyle(size: 28, resting: palette.fill))
                .keyboardShortcut(.cancelAction)
                .help("收起配对")
            }

            Spacer(minLength: 0)
            qrTile

            VStack(spacing: 8) {
                AddressRow(text: viewModel.lanBaseURL, copied: viewModel.pairingFeedback == .copiedIP, action: viewModel.copyIPAddress)
                AddressRow(text: viewModel.localBaseURL, copied: viewModel.pairingFeedback == .copiedLocal, action: viewModel.copyLocalAddress)
            }

            HStack(spacing: 8) {
                ConnectionMark(connected: viewModel.phoneConnected, heartbeat: viewModel.phoneHeartbeatAt)
                ZStack(alignment: .leading) {
                    Text(statusText)
                        .id(statusText)
                        .transition(Motion.swap(reduceMotion))
                }
                .animation(Motion.standard(reduceMotion), value: statusText)
                Spacer(minLength: 8)
                Button("重置配对码", action: viewModel.resetPairingToken)
                    .buttonStyle(TextButtonStyle())
            }
            .font(.system(size: 12))
            .foregroundStyle(palette.ink2)
            .frame(height: MainWindowLayout.pillHeight)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 18 + Self.opticalLift)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.sheet)
        .contentShape(Rectangle())
    }

    private var statusText: String {
        if viewModel.pairingFeedback == .tokenReset { return "配对码已重置，请重新扫码" }
        return viewModel.phoneConnected ? "手机已连接" : "等待扫码…"
    }

    private var qrTile: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return ZStack {
            shape
                .fill(Color(hex: 0xFAFAFA))
                .shadow(color: palette.cardShadow, radius: 14, y: 6)
                .overlay(shape.strokeBorder(Color(hex: 0x111113).opacity(0.1), lineWidth: 0.5))
            if let qr = viewModel.qrCode {
                let side = qr.side(fitting: MainWindowLayout.qrSide - 26, backingScale: max(1, displayScale))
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

private struct AddressRow: View {
    let text: String
    let copied: Bool
    let action: () -> Void
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        HStack(spacing: 8) {
            Text(text)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: action) {
                ZStack {
                    Text(copied ? "已复制" : "复制")
                        .id(copied)
                        .transition(Motion.swap(reduceMotion))
                }
            }
            .buttonStyle(PillButtonStyle(kind: copied ? .quiet : .primary, height: 28))
            .animation(Motion.standard(reduceMotion), value: copied)
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(height: 40)
        .background(shape.fill(palette.card))
        .overlay(shape.strokeBorder(palette.rule, lineWidth: 0.5))
    }
}

// MARK: - Controls

struct PillButtonStyle: ButtonStyle {
    enum Kind {
        case primary, quiet
    }

    let kind: Kind
    var height: CGFloat = MainWindowLayout.pillHeight

    func makeBody(configuration: Configuration) -> some View {
        PillButtonBody(configuration: configuration, kind: kind, height: height)
    }
}

private struct PillButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let kind: PillButtonStyle.Kind
    let height: CGFloat

    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hovering = false

    var body: some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .labelStyle(CompactLabelStyle())
            .foregroundStyle(kind == .primary ? palette.inverse : palette.ink)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: height)
            .background(Capsule(style: .continuous).fill(background))
            .contentShape(Capsule(style: .continuous))
            .opacity(isEnabled ? 1 : 0.5)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(Motion.press(reduceMotion), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }

    private var background: Color {
        switch kind {
        case .primary: return palette.ink.opacity(hovering && isEnabled ? 0.88 : 1)
        case .quiet: return hovering && isEnabled ? palette.fillHover : palette.fill
        }
    }
}

/// Icon-side padding sits 2pt tighter than the text side so the pair reads optically centred.
private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 11, weight: .medium))
            configuration.title
        }
        .padding(.leading, -2)
    }
}

private struct MiniButtonStyle: ButtonStyle {
    var size: CGFloat = MainWindowLayout.pillHeight
    var resting: Color?

    func makeBody(configuration: Configuration) -> some View {
        MiniBody(configuration: configuration, size: size, resting: resting)
    }

    private struct MiniBody: View {
        let configuration: ButtonStyle.Configuration
        let size: CGFloat
        let resting: Color?
        @Environment(\.palette) private var palette
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @ViewState private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(palette.ink)
                .frame(width: size, height: size)
                .background(Circle().fill(hovering && isEnabled ? palette.fillHover : (resting ?? Color.clear)))
                .contentShape(Circle())
                .opacity(isEnabled ? 1 : 0.4)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.95 : 1)
                .animation(Motion.press(reduceMotion), value: configuration.isPressed)
                .onHover { hovering = $0 }
        }
    }
}

private struct TextButtonStyle: ButtonStyle {
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        TextBody(configuration: configuration, compact: compact)
    }

    private struct TextBody: View {
        let configuration: ButtonStyle.Configuration
        let compact: Bool
        @Environment(\.palette) private var palette
        @ViewState private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: compact ? 11.5 : 12))
                .foregroundStyle(hovering ? palette.ink : palette.ink2)
                .padding(.horizontal, compact ? 0 : 4)
                .frame(minHeight: compact ? nil : MainWindowLayout.pillHeight)
                .contentShape(Rectangle())
                .opacity(configuration.isPressed ? 0.6 : 1)
                .onHover { hovering = $0 }
        }
    }
}

private struct SegmentButtonStyle: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        SegmentBody(configuration: configuration, selected: selected)
    }

    private struct SegmentBody: View {
        let configuration: ButtonStyle.Configuration
        let selected: Bool
        @Environment(\.palette) private var palette
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: selected ? .medium : .regular).monospacedDigit())
                .foregroundStyle(selected ? palette.ink : palette.ink2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
                .animation(Motion.press(reduceMotion), value: configuration.isPressed)
        }
    }
}

private struct MarkButtonStyle: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        MarkBody(configuration: configuration, selected: selected)
    }

    private struct MarkBody: View {
        let configuration: ButtonStyle.Configuration
        let selected: Bool
        @Environment(\.palette) private var palette
        @ViewState private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 11, weight: selected ? .medium : .regular))
                .foregroundStyle(selected || hovering ? palette.ink : palette.ink3)
                .padding(.horizontal, 4)
                .frame(height: 20)
                .contentShape(Rectangle())
                .opacity(configuration.isPressed ? 0.6 : 1)
                .onHover { hovering = $0 }
        }
    }
}

/// Monochrome switch: ink track when on, knob flips to the opposite tone so it never needs a colour to read as on.
private struct MonoSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        MonoSwitch(configuration: configuration)
    }

    private struct MonoSwitch: View {
        let configuration: ToggleStyle.Configuration
        @Environment(\.palette) private var palette
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            Button {
                configuration.isOn.toggle()
            } label: {
                HStack {
                    configuration.label
                        .font(.system(size: 13))
                        .foregroundStyle(palette.ink)
                    Spacer(minLength: 8)
                    ZStack(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(configuration.isOn ? palette.ink : palette.switchOffTrack)
                        Circle()
                            .fill(configuration.isOn ? palette.switchKnobOn : Color.white)
                            .shadow(color: palette.knobShadow, radius: 1.5, y: 1)
                            .frame(width: 18, height: 18)
                            .offset(x: configuration.isOn ? 18 : 2)
                    }
                    .frame(width: 38, height: 22)
                }
                .contentShape(Rectangle())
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
    case dark15, dark25, dark50, dark95, light15, light50, light80, light95
    case disconnected, sleepArmed, pairing, pairingLight, updateAvailable, updateDownloading, updateFailed, feedError

    var fileName: String {
        switch self {
        case .dark15: return "mac-dark-15.png"
        case .dark25: return "mac-dark-25.png"
        case .dark50: return "mac-dark-50.png"
        case .dark95: return "mac-dark-95.png"
        case .light15: return "mac-light-15.png"
        case .light50: return "mac-light-50.png"
        case .light80: return "mac-light-80.png"
        case .light95: return "mac-light-95.png"
        case .disconnected: return "mac-light-disconnected.png"
        case .sleepArmed: return "mac-dark-sleep-armed.png"
        case .pairing: return "mac-dark-pairing.png"
        case .pairingLight: return "mac-light-pairing.png"
        case .updateAvailable: return "mac-dark-update.png"
        case .updateDownloading: return "mac-dark-update-downloading.png"
        case .updateFailed: return "mac-light-update-failed.png"
        case .feedError: return "mac-light-feed-error.png"
        }
    }

    var colorScheme: ColorScheme {
        switch self {
        case .dark15, .dark25, .dark50, .dark95, .sleepArmed, .pairing, .updateAvailable, .updateDownloading: return .dark
        case .light15, .light50, .light80, .light95, .disconnected, .pairingLight, .updateFailed, .feedError: return .light
        }
    }

    var glassOpacity: Int {
        switch self {
        case .dark15, .light15, .disconnected: return 15
        case .dark25: return 25
        case .light80: return 80
        case .dark95, .light95: return 95
        case .dark50, .light50, .sleepArmed, .pairing, .pairingLight, .updateAvailable, .updateDownloading, .updateFailed, .feedError: return 50
        }
    }

    private static let previewRelease = ReleaseUpdateInfo(
        version: "1.3.1",
        downloadURL: URL(string: "https://github.com/MeloMei/CouchSwipe/releases/download/v1.3.1/CouchSwipe-macOS-arm64.zip")!,
        htmlURL: URL(string: "https://github.com/MeloMei/CouchSwipe/releases/tag/v1.3.1")!
    )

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
        viewModel.receiptFresh = true
        viewModel.previewGlassOpacity(glassOpacity)

        switch self {
        case .dark15, .dark25, .dark50, .dark95, .light15, .light50, .light80, .light95:
            break
        case .disconnected:
            viewModel.douyinFeedState = .notRunning
            viewModel.douyinRunning = false
            viewModel.accessibilityTrusted = false
            viewModel.phoneConnected = false
            viewModel.receipt = nil
        case .sleepArmed:
            viewModel.sleepTotalSec = 45 * 60
            viewModel.sleepRemainingSec = 29 * 60 + 48
            viewModel.confirmingSleepNow = true
            viewModel.muted = true
            viewModel.receipt = ActionReceipt(label: "定时 45 分", at: Date().addingTimeInterval(-42))
            viewModel.receiptFresh = false
        case .pairing, .pairingLight:
            viewModel.pairingVisible = true
            viewModel.phoneConnected = self == .pairing
        case .updateAvailable:
            viewModel.updateState = .available(Self.previewRelease)
            viewModel.receipt = nil
        case .updateDownloading:
            viewModel.updateState = .downloading(0.42)
            viewModel.receipt = nil
        case .updateFailed:
            viewModel.updateState = .installFailed(Self.previewRelease, "更新失败：校验未通过")
            viewModel.receipt = nil
        case .feedError:
            viewModel.douyinFeedState = .other
            viewModel.douyinFeedError = "找不到「推荐」入口，请手动切换"
            viewModel.volumeAdjustable = false
        }
        viewModel.updateQRCodeIfNeeded()
    }
}
