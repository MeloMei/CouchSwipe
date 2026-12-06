import AppKit
import CoreImage
import SwiftUI

final class MainWindowViewModel: ObservableObject {
    @Published var accessibilityTrusted = false
    @Published var douyinRunning = false
    @Published var launchingDouyin = false
    @Published var douyinLaunchError: String?
    @Published var audioDevice = "默认音频"
    @Published var volume: Int? = nil
    @Published var muted = false
    @Published var volumeAdjustable = true
    @Published var lanIP = "127.0.0.1"
    @Published var localHost = "localhost"
    @Published var port = AppConfig.defaultPort
    @Published var token = ""
    @Published var quitDouyinOnSleep = true
    @Published var sleepRemainingSec = 0
    @Published var serverRunning = false
    @Published var serverError: String?
    @Published var banner: String?
    @Published var qrCode: QRCodeBitmap?
    @Published var confirmingSleepNow = false

    private let configStore: ConfigStore
    private let controller: DouyinController
    private var pollTimer: Timer?
    private var bannerResetWorkItem: DispatchWorkItem?
    private var sleepNowResetWorkItem: DispatchWorkItem?
    private var lastQRURL = ""

    init(configStore: ConfigStore, controller: DouyinController) {
        self.configStore = configStore
        self.controller = controller
        refreshSnapshot(refreshAudioInBackground: true)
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

    var audioSummary: String {
        if !volumeAdjustable {
            return "\(audioDevice) · 应用内调节"
        }
        if muted {
            return "\(audioDevice) · 静音"
        }
        if let volume {
            return "\(audioDevice) · \(volume)%"
        }
        return audioDevice
    }

    var formattedSleepRemaining: String {
        let clamped = max(0, sleepRemainingSec)
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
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
        guard pollTimer == nil else { return }
        refreshSnapshot(refreshAudioInBackground: true)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshSnapshot(refreshAudioInBackground: false)
        }
    }

    func stopLivePolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        confirmingSleepNow = false
        sleepNowResetWorkItem?.cancel()
    }

    func refreshSnapshot(refreshAudioInBackground: Bool = false) {
        let audio = controller.cachedAudioStateNonBlocking()
        let cfg = configStore.config

        accessibilityTrusted = controller.isAccessibilityTrusted()
        douyinRunning = controller.douyinRunningApp() != nil
        if douyinRunning {
            douyinLaunchError = nil
        }
        lanIP = controller.currentLANIPv4()
        localHost = controller.currentLocalHost()
        audioDevice = audio.audioDevice
        volume = audio.volume
        muted = audio.muted
        volumeAdjustable = audio.volumeAdjustable
        sleepRemainingSec = controller.sleepTimerRemainingSec()
        token = cfg.token
        if port == 0 {
            port = cfg.port
        }
        quitDouyinOnSleep = cfg.quitDouyinOnSleep

        updateQRCodeIfNeeded()

        if refreshAudioInBackground {
            controller.refreshAudioAsync()
        }
    }

    func openAccessibilitySettings() {
        controller.openAccessibilitySettings()
    }

    func recheckPermissions() {
        refreshSnapshot(refreshAudioInBackground: true)
    }

    func openDouyin() {
        guard !launchingDouyin else { return }
        launchingDouyin = true
        douyinLaunchError = nil
        let controller = controller
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = controller.handleAction(payload: ["action": "launch_douyin"])
            DispatchQueue.main.async {
                guard let self else { return }
                self.launchingDouyin = false
                self.douyinLaunchError = outcome.error
                self.refreshSnapshot(refreshAudioInBackground: false)
            }
        }
    }

    func copyIPAddress() {
        copyToPasteboard(ipPairingURL, banner: "已复制 IP 链接")
    }

    func copyLocalAddress() {
        copyToPasteboard(localPairingURL, banner: "已复制 .local 链接")
    }

    func resetPairingToken() {
        _ = configStore.resetToken()
        // resetToken publishes on the next main-loop turn; read the fresh token directly.
        token = configStore.token
        updateQRCodeIfNeeded()
        showBanner("配对码已重置")
    }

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

    private func copyToPasteboard(_ text: String, banner: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        showBanner(banner)
    }

    private func showBanner(_ message: String) {
        banner = message
        bannerResetWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.banner = nil
        }
        bannerResetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    private func updateQRCodeIfNeeded() {
        let urlString = ipPairingURL
        guard urlString != lastQRURL || qrCode == nil else { return }
        lastQRURL = urlString
        qrCode = QRCodeBitmap(text: urlString)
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

// MARK: - Layout

enum MainWindowLayout {
    static let size = CGSize(width: 560, height: 410)
    static let padding: CGFloat = 14
    static let columnSpacing: CGFloat = 12
    static let pairingColumnWidth: CGFloat = 240
    static let statusColumnWidth: CGFloat = 280
    static let qrCardSide: CGFloat = 184
    static let qrInset: CGFloat = 10
    static let statusLabelWidth: CGFloat = 84
}

struct MainWindowView: View {
    @ObservedObject var viewModel: MainWindowViewModel
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        HStack(alignment: .top, spacing: MainWindowLayout.columnSpacing) {
            pairingCard
                .frame(width: MainWindowLayout.pairingColumnWidth)
                .frame(maxHeight: .infinity)

            VStack(spacing: MainWindowLayout.columnSpacing) {
                statusCard
                    .frame(maxHeight: .infinity, alignment: .top)
                sleepCard
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: MainWindowLayout.statusColumnWidth)
        }
        .padding(MainWindowLayout.padding)
        .frame(width: MainWindowLayout.size.width, height: MainWindowLayout.size.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(.easeOut(duration: 0.18), value: viewModel.banner)
        .animation(.easeOut(duration: 0.18), value: viewModel.accessibilityTrusted)
    }

    // MARK: Pairing

    private var pairingCard: some View {
        Card {
            VStack(spacing: 12) {
                CardHeader(title: "手机扫码连接", systemImage: "qrcode.viewfinder")

                qrCode

                VStack(spacing: 8) {
                    Text(viewModel.lanBaseURL)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)

                    HStack(spacing: 8) {
                        Button(action: viewModel.copyIPAddress) {
                            Label("复制 IP", systemImage: "doc.on.doc")
                                .frame(maxWidth: .infinity)
                        }
                        Button(action: viewModel.copyLocalAddress) {
                            Label("复制 .local", systemImage: "link")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .controlSize(.regular)
                }

                // Reserved slot so the banner never shifts the layout.
                ZStack {
                    if let banner = viewModel.banner {
                        BannerPill(text: banner)
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }
                }
                .frame(height: 22)

                Spacer(minLength: 0)

                Divider()

                Button(action: viewModel.resetPairingToken) {
                    Label("重置配对码", systemImage: "arrow.triangle.2.circlepath")
                }
                .controlSize(.small)
                .frame(height: 22)
            }
        }
    }

    private var qrCode: some View {
        let inner = MainWindowLayout.qrCardSide - MainWindowLayout.qrInset * 2
        return ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white)
                .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.black.opacity(0.06), lineWidth: 1)

            if let qr = viewModel.qrCode {
                let side = qr.side(fitting: inner, backingScale: max(1, displayScale))
                Image(nsImage: qr.image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: side, height: side)
                    .accessibilityLabel("配对二维码")
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .frame(width: MainWindowLayout.qrCardSide, height: MainWindowLayout.qrCardSide)
    }

    // MARK: Status

    private var statusCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 9) {
                CardHeader(title: "运行状态", systemImage: "waveform.path.ecg")

                StatusRow(title: "遥控服务", systemImage: "antenna.radiowaves.left.and.right") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(viewModel.serverRunning ? Color.green : Color.red)
                            .frame(width: 7, height: 7)
                        Text(viewModel.serverRunning ? "端口 \(String(viewModel.port))" : "未监听")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(viewModel.serverRunning ? Color.primary : Color.red)
                    }
                    .help(viewModel.serverError ?? "")
                }

                accessibilitySection

                StatusRow(title: "抖音", systemImage: "play.rectangle") {
                    HStack(spacing: 8) {
                        if !viewModel.douyinRunning {
                            Button(action: viewModel.openDouyin) {
                                Text(viewModel.launchingDouyin ? "正在打开…" : "打开抖音")
                            }
                            .controlSize(.small)
                            .disabled(viewModel.launchingDouyin)
                        }
                        if let error = viewModel.douyinLaunchError {
                            Text("打开失败")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color.red)
                                .help(error)
                        } else {
                            Text(viewModel.douyinRunning ? "运行中" : "未运行")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(viewModel.douyinRunning ? Color.primary : Color.secondary)
                        }
                    }
                }

                StatusRow(title: "音频", systemImage: audioSymbol) {
                    Text(viewModel.audioSummary)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(viewModel.audioSummary)
                }
            }
        }
    }

    @ViewBuilder
    private var accessibilitySection: some View {
        StatusRow(title: "辅助功能", systemImage: "hand.raised") {
            Label(
                viewModel.accessibilityTrusted ? "已授权" : "未授权",
                systemImage: viewModel.accessibilityTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(viewModel.accessibilityTrusted ? Color.green : Color.orange)
        }

        if !viewModel.accessibilityTrusted {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Button(action: viewModel.openAccessibilitySettings) {
                        Text("前往授权辅助功能")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)

                    Button("重新检测", action: viewModel.recheckPermissions)
                }
                .controlSize(.small)

                Text("重装后如未生效请重新勾选")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .transition(.opacity)
        }
    }

    private var audioSymbol: String {
        if viewModel.muted { return "speaker.slash" }
        guard let volume = viewModel.volume else { return "speaker.wave.2" }
        switch volume {
        case 0: return "speaker"
        case 1...33: return "speaker.wave.1"
        case 34...66: return "speaker.wave.2"
        default: return "speaker.wave.3"
        }
    }

    // MARK: Sleep

    private var sleepCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    CardHeader(title: "睡前休眠", systemImage: "moon.zzz.fill")
                    Spacer(minLength: 0)
                    if viewModel.sleepRemainingSec > 0 {
                        Text(viewModel.formattedSleepRemaining)
                            .font(.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(Color.amber)
                            .contentTransition(.numericText())
                        Button("取消", action: viewModel.cancelSleepTimer)
                            .controlSize(.small)
                    } else {
                        Text("未开启")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(height: 22)

                HStack(spacing: 8) {
                    ForEach([15, 30, 60], id: \.self) { minutes in
                        Button {
                            viewModel.startSleepTimer(minutes: minutes)
                        } label: {
                            Text("\(minutes)分")
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
                .controlSize(.regular)

                HStack {
                    Text("息屏时退出抖音")
                        .font(.system(size: 12))
                    Spacer(minLength: 0)
                    Toggle(
                        "息屏时退出抖音",
                        isOn: Binding(
                            get: { viewModel.quitDouyinOnSleep },
                            set: { viewModel.setQuitDouyinOnSleep($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                }

                if viewModel.confirmingSleepNow {
                    Button(action: viewModel.triggerSleepNow) {
                        Label("再点一次确认关屏", systemImage: "exclamationmark.circle.fill")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.regular)
                } else {
                    Button(action: viewModel.triggerSleepNow) {
                        Label("立即停播关屏", systemImage: "power")
                            .fontWeight(.medium)
                            .foregroundStyle(Color.red)
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.regular)
                }
            }
        }
    }
}

// MARK: - Building Blocks

private struct Card<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
    }
}

private struct CardHeader: View {
    let title: String
    let systemImage: String

    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.system(size: 13, weight: .semibold))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct StatusRow<Trailing: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 8) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: MainWindowLayout.statusLabelWidth, alignment: .leading)
            Spacer(minLength: 0)
            trailing
        }
        // Rows share any spare height so the card never looks half empty once permissions are granted.
        .frame(minHeight: 22, maxHeight: .infinity)
    }
}

private struct BannerPill: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "checkmark.circle.fill")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color.green)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.green.opacity(0.12), in: Capsule())
    }
}

private extension Color {
    /// White cards on the grey window in light mode; a faint lift over the window in dark mode.
    static let cardFill = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor.white.withAlphaComponent(0.06)
            : NSColor.white
    })

    static let amber = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 1.0, green: 0.76, blue: 0.28, alpha: 1)
            : NSColor(srgbRed: 0.85, green: 0.52, blue: 0.0, alpha: 1)
    })
}
