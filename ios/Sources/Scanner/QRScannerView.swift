@preconcurrency import AVFoundation
import SwiftUI
import UIKit

struct QRScannerView: View {
    let onScan: (String) -> Void, onCancel: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var scanner = ScannerController()

    var body: some View {
        GeometryReader { geo in
            let safe = geo.frame(in: .local), side = max(0, min(340, safe.width * 0.76, safe.height * 0.53))
            let box = CGRect(x: safe.midX - side / 2, y: safe.midY - side / 2 - 12, width: side, height: side)
            ZStack(alignment: .topLeading) {
                Color.black.ignoresSafeArea()
                switch scanner.state {
                case .running:
                    CameraPreview(session: scanner.session).ignoresSafeArea()
                    reticle(box.offsetBy(dx: geo.safeAreaInsets.leading, dy: geo.safeAreaInsets.top)).ignoresSafeArea().allowsHitTesting(false)
                    Text(scanner.hint).font(.subheadline).foregroundStyle(.white).multilineTextAlignment(.center)
                        .padding(.horizontal, 20).frame(maxWidth: .infinity).position(x: safe.midX, y: min(safe.maxY - 24, box.maxY + 36))
                case .blocked(let reason, let settings):
                    VStack(spacing: 24) {
                        Text(reason).font(.headline).foregroundStyle(.white).multilineTextAlignment(.center)
                        if settings, let url = URL(string: UIApplication.openSettingsURLString) {
                            Button("前往系统设置") { UIApplication.shared.open(url) }
                                .font(.system(size: 17, weight: .semibold)).foregroundStyle(.black).padding(.horizontal, 24)
                                .frame(minHeight: 50).background(Capsule(style: .continuous).fill(.white))
                        }
                    }
                    .padding(.horizontal, 32).frame(maxWidth: .infinity, maxHeight: .infinity)
                case .idle, .requesting, .done: EmptyView()
                }
                Button { scanner.cancel(onCancel) } label: {
                    Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 44, height: 44).background(Circle().fill(Color(white: 0.15, opacity: 0.85)))
                }
                .accessibilityLabel("关闭扫码").padding(.leading, 16).padding(.top, 8)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { scanner.setActive(true, onScan: onScan) }
        .onDisappear { scanner.setActive(false) }
        .onChange(of: scenePhase) { _, phase in phase == .active ? scanner.resume() : scanner.pause() }
    }

    private func reticle(_ box: CGRect) -> some View {
        Canvas { ctx, size in
            var mask = Path(CGRect(origin: .zero, size: size)), corners = Path()
            mask.addRoundedRect(in: box, cornerSize: CGSize(width: 18, height: 18))
            ctx.fill(mask, with: .color(.black.opacity(0.58)), style: FillStyle(eoFill: true))
            for (dx, dy) in [(-1.0, -1.0), (1, -1), (-1, 1), (1, 1)] {
                let c = CGPoint(x: box.midX + dx * box.width / 2, y: box.midY + dy * box.height / 2)
                corners.move(to: CGPoint(x: c.x - dx * 40, y: c.y))
                corners.addLine(to: CGPoint(x: c.x - dx * 18, y: c.y))
                corners.addQuadCurve(to: CGPoint(x: c.x, y: c.y - dy * 18), control: c)
                corners.addLine(to: CGPoint(x: c.x, y: c.y - dy * 40))
            }
            ctx.stroke(corners, with: .color(.white), style: StrokeStyle(lineWidth: 4, lineCap: .round))
        }
    }
}

private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    final class VideoView: UIView { override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self } }
    func makeUIView(context: Context) -> VideoView {
        let view = VideoView()
        view.backgroundColor = .black
        (view.layer as? AVCaptureVideoPreviewLayer)?.session = session
        (view.layer as? AVCaptureVideoPreviewLayer)?.videoGravity = .resizeAspectFill
        return view
    }
    func updateUIView(_ uiView: VideoView, context: Context) {}
}

@MainActor
private final class ScannerController: NSObject, ObservableObject, AVCaptureMetadataOutputObjectsDelegate {
    enum State: Equatable { case idle, requesting, running, blocked(String, settings: Bool), done }
    private static let instructions = "将 Mac 上的「躺刷」配对二维码放入框内"
    @Published var state = State.idle
    @Published var hint = ScannerController.instructions
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.melomei.couchswipe.camera", qos: .userInitiated)
    private var onScan: ((String) -> Void)?, active = false, resetHint: Task<Void, Never>?

    func setActive(_ active: Bool, onScan: ((String) -> Void)? = nil) {
        if let onScan { self.onScan = onScan }
        self.active = active
        active ? resume() : pause()
    }

    func pause() {
        resetHint?.cancel()
        (resetHint, hint) = (nil, Self.instructions)
        if state == .running { state = .idle }
        let session = self.session
        queue.async { if session.isRunning { session.stopRunning() } }
    }

    func resume() {
        guard active, state != .done, state != .requesting, UIApplication.shared.applicationState == .active else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized where state != .running:
            state = .running
            let session = self.session, queue = self.queue
            queue.async { [weak self] in
                guard let self, !session.isRunning else { return }
                let ready = !session.inputs.isEmpty || Self.configure(session, delegate: self, queue: queue)
                if ready { session.startRunning() }
                guard !ready || !session.isRunning else { return }
                Task { @MainActor in
                    guard self.active, self.state == .running else { return }
                    self.pause()
                    self.state = .blocked("无法启动相机，请关闭后重试", settings: false)
                }
            }
        case .authorized: break
        case .notDetermined:
            state = .requesting
            Task { [weak self] in
                _ = await AVCaptureDevice.requestAccess(for: .video)
                if self?.state == .requesting { self?.state = .idle }
                self?.resume()
            }
        case .denied: state = .blocked("需要使用相机扫描配对二维码\n请在系统设置中允许「躺刷」访问相机", settings: true)
        case .restricted: state = .blocked("此设备已限制相机访问，请检查系统使用限制", settings: false)
        @unknown default: state = .blocked("相机暂时不可用，请稍后重试", settings: false)
        }
    }

    func cancel(_ onCancel: () -> Void) {
        guard state != .done else { return }
        state = .done
        setActive(false)
        onCancel()
    }

    private nonisolated static func configure(_ s: AVCaptureSession, delegate: AVCaptureMetadataOutputObjectsDelegate, queue: DispatchQueue) -> Bool {
        let out = AVCaptureMetadataOutput()
        guard let dev = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: dev),
              s.canAddInput(input), s.canAddOutput(out) else { return false }
        s.beginConfiguration()
        defer { s.commitConfiguration() }
        s.addInput(input)
        s.addOutput(out)
        // Leave the session empty on failure, so the next resume configures it again instead of running without QR output.
        guard out.availableMetadataObjectTypes.contains(.qr) else {
            s.removeOutput(out)
            s.removeInput(input)
            return false
        }
        out.setMetadataObjectsDelegate(delegate, queue: queue)
        out.metadataObjectTypes = [.qr]
        return true
    }

    private func handleCodes(_ codes: [String]) {
        guard active, state == .running else { return }
        guard let raw = codes.first(where: { PairingPayload.parse($0) != nil }) else {
            guard resetHint == nil || resetHint?.isCancelled == true else { return }
            hint = "这不是「躺刷」配对二维码"
            resetHint = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                if let self, !Task.isCancelled { (self.hint, self.resetHint) = (Self.instructions, nil) }
            }
            return
        }
        state = .done
        setActive(false)
        Haptics.confirm()
        onScan?(raw)
    }

    nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        let codes = objects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
        if !codes.isEmpty { Task { @MainActor [weak self] in self?.handleCodes(codes) } }
    }
}
