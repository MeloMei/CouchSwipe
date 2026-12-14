import AVFoundation
import SwiftUI
import UIKit

@MainActor
struct QRScannerView: UIViewControllerRepresentable {
    let onScan: (String) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        ScannerController(onScan: onScan, onCancel: onCancel)
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {
        controller.onScan = onScan
        controller.onCancel = onCancel
    }

    static func dismantleUIViewController(_ controller: ScannerController, coordinator: ()) {
        controller.stop()
    }

    final class ScannerController: UIViewController {
        var onScan: (String) -> Void
        var onCancel: () -> Void

        private lazy var camera = Camera { [weak self] result in self?.receive(result) }
        private lazy var preview = AVCaptureVideoPreviewLayer(session: camera.session)
        private let mask = CAShapeLayer()
        private let corners = CAShapeLayer()
        private let hint = UILabel()
        private lazy var hintTop = hint.topAnchor.constraint(equalTo: view.topAnchor)
        private let instructions = "将 Mac 上的「躺刷」配对二维码放入框内"
        private let message = UILabel()
        private let settings = UIButton(type: .system)
        private let permission = UIStackView()
        private var visible = false
        private var requesting = false
        private var completed = false
        private var scanning = false
        private var resetHint: Task<Void, Never>?

        init(onScan: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
            self.onScan = onScan
            self.onCancel = onCancel
            super.init(nibName: nil, bundle: nil)
            modalPresentationStyle = .fullScreen
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            overrideUserInterfaceStyle = .dark
            preview.videoGravity = .resizeAspectFill
            view.layer.addSublayer(preview)
            mask.fillRule = .evenOdd
            mask.fillColor = UIColor.black.withAlphaComponent(0.58).cgColor
            corners.fillColor = UIColor.clear.cgColor
            corners.strokeColor = UIColor.white.cgColor
            corners.lineWidth = 4
            corners.lineCap = .round
            view.layer.addSublayer(mask)
            view.layer.addSublayer(corners)

            hint.text = instructions
            hint.font = .preferredFont(forTextStyle: .subheadline)
            message.font = .preferredFont(forTextStyle: .headline)
            for label in [hint, message] {
                label.numberOfLines = 0
                label.textAlignment = .center
                label.textColor = .white
                label.adjustsFontForContentSizeCategory = true
            }

            var button = UIButton.Configuration.filled()
            button.title = "前往系统设置"
            button.cornerStyle = .capsule
            button.baseForegroundColor = .black
            button.baseBackgroundColor = .white
            button.buttonSize = .large
            settings.configuration = button
            settings.addTarget(self, action: #selector(openSettings), for: .touchUpInside)
            permission.axis = .vertical
            permission.alignment = .center
            permission.spacing = 24
            permission.addArrangedSubview(message)
            permission.addArrangedSubview(settings)

            let close = UIButton(type: .system)
            close.accessibilityLabel = "关闭扫码"
            close.setImage(UIImage(systemName: "xmark"), for: .normal)
            close.tintColor = .white
            close.backgroundColor = UIColor(white: 0.15, alpha: 0.85)
            close.layer.cornerRadius = 22
            close.addTarget(self, action: #selector(cancel), for: .touchUpInside)

            for item in [hint, permission, close] {
                item.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(item)
            }
            let safe = view.safeAreaLayoutGuide
            hintTop.priority = .defaultHigh
            NSLayoutConstraint.activate([
                close.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
                close.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
                close.widthAnchor.constraint(equalToConstant: 44),
                close.heightAnchor.constraint(equalToConstant: 44),
                permission.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 32),
                permission.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -32),
                permission.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
                hintTop,
                hint.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 20),
                hint.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -20),
                hint.bottomAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor, constant: -12)
            ])
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(resume), name: UIApplication.didBecomeActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(pause), name: UIApplication.willResignActiveNotification, object: nil)
            showCamera(false)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview.frame = view.bounds
            let safe = view.safeAreaLayoutGuide.layoutFrame
            let side = max(0, min(340, safe.width * 0.76, safe.height * 0.53))
            let box = CGRect(x: safe.midX - side / 2, y: safe.midY - side / 2 - 12, width: side, height: side)
            let shade = UIBezierPath(rect: view.bounds)
            shade.append(UIBezierPath(roundedRect: box, cornerRadius: 18))
            mask.path = shade.cgPath
            let border = UIBezierPath()
            for dx: CGFloat in [-1, 1] {
                for dy: CGFloat in [-1, 1] {
                    let end = CGPoint(x: box.midX + dx * side / 2, y: box.midY + dy * side / 2)
                    border.move(to: CGPoint(x: end.x - dx * 40, y: end.y))
                    border.addLine(to: CGPoint(x: end.x - dx * 18, y: end.y))
                    border.addQuadCurve(to: CGPoint(x: end.x, y: end.y - dy * 18), controlPoint: end)
                    border.addLine(to: CGPoint(x: end.x, y: end.y - dy * 40))
                }
            }
            corners.path = border.cgPath
            hintTop.constant = box.maxY + 24
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            visible = true
            resume()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            stop()
        }

        func stop() {
            visible = false
            pause()
        }

        @objc private func pause() {
            resetHint?.cancel()
            hint.text = instructions
            scanning = false
            camera.stop()
        }

        @objc private func resume() {
            guard visible, !completed, !requesting, UIApplication.shared.applicationState == .active else { return }
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                showCamera(true)
                if !scanning {
                    scanning = true
                    camera.start()
                }
            case .notDetermined:
                requesting = true
                Task { [weak self] in
                    _ = await AVCaptureDevice.requestAccess(for: .video)
                    self?.requesting = false
                    self?.resume()
                }
            case .denied:
                showCamera(false, reason: "需要使用相机扫描配对二维码\n请在系统设置中允许「躺刷」访问相机", canOpenSettings: true)
            case .restricted:
                showCamera(false, reason: "此设备已限制相机访问，请检查系统使用限制")
            @unknown default:
                showCamera(false, reason: "相机暂时不可用，请稍后重试")
            }
        }

        private func showCamera(_ enabled: Bool, reason: String? = nil, canOpenSettings: Bool = false) {
            preview.isHidden = !enabled
            mask.isHidden = !enabled
            corners.isHidden = !enabled
            hint.isHidden = !enabled
            permission.isHidden = enabled || reason == nil
            message.text = reason
            settings.isHidden = !canOpenSettings
        }

        private func receive(_ result: Camera.Result) {
            guard visible, scanning, !completed else { return }
            switch result {
            case .unavailable:
                pause()
                showCamera(false, reason: "无法启动相机，请关闭后重试")
            case .codes(let codes):
                guard let raw = codes.first(where: { PairingPayload.parse($0) != nil }) else {
                    guard resetHint == nil || resetHint?.isCancelled == true else { return }
                    hint.text = "这不是「躺刷」配对二维码"
                    resetHint = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(2))
                        guard let self, !Task.isCancelled else { return }
                        self.hint.text = self.instructions
                        self.resetHint = nil
                    }
                    return
                }
                completed = true
                stop()
                Haptics.confirm()
                onScan(raw)
            }
        }

        @objc private func cancel() {
            guard !completed else { return }
            completed = true
            stop()
            onCancel()
        }

        @objc private func openSettings() {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        }
    }
}

// The preview layer attaches before start. All session mutations and metadata delivery use one queue.
private final class Camera: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    enum Result: Sendable { case codes([String]), unavailable }
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.melomei.couchswipe.camera", qos: .userInitiated)
    private let receive: @MainActor @Sendable (Result) -> Void

    init(receive: @escaping @MainActor @Sendable (Result) -> Void) {
        self.receive = receive
    }

    func start() {
        queue.async { [self] in
            guard !session.isRunning else { return }
            guard !session.inputs.isEmpty || configure() else {
                Task { @MainActor in receive(.unavailable) }
                return
            }
            session.startRunning()
            if !session.isRunning { Task { @MainActor in receive(.unavailable) } }
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    private func configure() -> Bool {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else { return false }
        let output = AVCaptureMetadataOutput()
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { return false }
        session.addInput(input)
        guard session.canAddOutput(output) else {
            session.removeInput(input)
            return false
        }
        session.addOutput(output)
        guard output.availableMetadataObjectTypes.contains(.qr) else {
            session.removeOutput(output)
            session.removeInput(input)
            return false
        }
        output.setMetadataObjectsDelegate(self, queue: queue)
        output.metadataObjectTypes = [.qr]
        return true
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        let codes = metadataObjects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
        guard !codes.isEmpty else { return }
        Task { @MainActor in receive(.codes(codes)) }
    }
}
