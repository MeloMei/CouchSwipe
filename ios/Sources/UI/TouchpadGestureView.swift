import SwiftUI
import UIKit

enum TouchpadEvent {
    case tap
    case doubleTap
    case holdBegan
    case holdEnded
    case swipeTracking(CGFloat)
    case swipeCommitted(next: Bool)
    case swipeCancelled
    case seek(forward: Bool)
    case volumeBegan(y: CGFloat, height: CGFloat)
    case volumeMoved(y: CGFloat)
    case volumeEnded
    case scroll(CGFloat)
    case scrollEnded
}

/// One finger, one state machine: tap, double tap, hold, vertical swipe, horizontal seek,
/// right-edge volume and comment scrolling never compete, because the first 8pt of travel picks exactly one.
struct TouchpadGestureView: UIViewRepresentable {
    var scrollsComments: Bool
    var onEvent: (TouchpadEvent) -> Void

    func makeUIView(context: Context) -> TouchpadSurface {
        let surface = TouchpadSurface()
        surface.scrollsComments = scrollsComments
        surface.onEvent = onEvent
        return surface
    }

    func updateUIView(_ surface: TouchpadSurface, context: Context) {
        surface.scrollsComments = scrollsComments
        surface.onEvent = onEvent
    }

    static func dismantleUIView(_ surface: TouchpadSurface, coordinator: ()) {
        surface.abort()
    }
}

final class TouchpadSurface: UIView {
    private enum Tuning {
        static let slop: CGFloat = 8
        static let hold = Duration.milliseconds(350)
        static let doubleTapWindow = Duration.milliseconds(210)
        static let doubleTapRadius: CGFloat = 64
        static let swipeDistance: CGFloat = 56
        static let seekDistance: CGFloat = 44
        static let flickDistance: CGFloat = 24
        static let flickSpeed: CGFloat = 450
        static let velocityWindow: TimeInterval = 0.08
        /// Only the outermost 14% drives volume, so a thumb resting near the edge still swipes.
        static let edgeShare: CGFloat = 0.14
    }

    private enum Phase { case idle, pressing, holding, swiping, seeking, volume, scrolling }

    private struct Sample {
        let point: CGPoint
        let time: TimeInterval
    }

    var onEvent: (TouchpadEvent) -> Void = { _ in }
    var scrollsComments = false

    private var touch: UITouch?
    private var phase = Phase.idle
    private var origin = CGPoint.zero
    private var onEdge = false
    private var lastScrollY: CGFloat = 0
    private var samples: [Sample] = []
    private var holdTimer: Task<Void, Never>?
    private var tapTimer: Task<Void, Never>?
    private var lastTap = CGPoint.zero
    private var completesDoubleTap = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = false
        isExclusiveTouch = true
        backgroundColor = .clear
        isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { abort() }
    }

    /// Releases anything held (2x speed above all) when the view leaves mid-gesture.
    func abort() {
        tapTimer?.cancel()
        tapTimer = nil
        finish(at: touch?.location(in: self) ?? origin, cancelled: true)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard touch == nil, let first = touches.first else { return }
        let point = first.location(in: self)
        touch = first
        phase = .pressing
        origin = point
        onEdge = point.x > bounds.width * (1 - Tuning.edgeShare)
        samples = [Sample(point: point, time: first.timestamp)]

        if let pending = tapTimer {
            pending.cancel()
            tapTimer = nil
            completesDoubleTap = hypot(point.x - lastTap.x, point.y - lastTap.y) < Tuning.doubleTapRadius
            if !completesDoubleTap { onEvent(.tap) }
        } else {
            completesDoubleTap = false
        }

        holdTimer = Task { [weak self] in
            try? await Task.sleep(for: Tuning.hold)
            guard !Task.isCancelled else { return }
            self?.beginHold()
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch, touches.contains(touch) else { return }
        let point = touch.location(in: self)
        record(point, at: touch.timestamp)

        switch phase {
        case .pressing:
            let dx = point.x - origin.x
            let dy = point.y - origin.y
            guard hypot(dx, dy) >= Tuning.slop else { return }
            holdTimer?.cancel()
            completesDoubleTap = false
            guard abs(dy) >= abs(dx) else {
                phase = .seeking
                return
            }
            if onEdge {
                phase = .volume
                onEvent(.volumeBegan(y: origin.y, height: bounds.height))
                onEvent(.volumeMoved(y: point.y))
            } else if scrollsComments {
                phase = .scrolling
                lastScrollY = point.y
                onEvent(.scroll(dy))
            } else {
                phase = .swiping
                onEvent(.swipeTracking(dy))
            }
        case .swiping:
            onEvent(.swipeTracking(point.y - origin.y))
        case .volume:
            onEvent(.volumeMoved(y: point.y))
        case .scrolling:
            let delta = point.y - lastScrollY
            lastScrollY = point.y
            if delta != 0 { onEvent(.scroll(delta)) }
        case .idle, .holding, .seeking:
            break
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch, touches.contains(touch) else { return }
        let point = touch.location(in: self)
        record(point, at: touch.timestamp)
        finish(at: point, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch, touches.contains(touch) else { return }
        finish(at: touch.location(in: self), cancelled: true)
    }

    private func beginHold() {
        guard phase == .pressing else { return }
        phase = .holding
        completesDoubleTap = false
        onEvent(.holdBegan)
    }

    private func finish(at point: CGPoint, cancelled: Bool) {
        holdTimer?.cancel()
        holdTimer = nil
        let ended = phase
        phase = .idle
        touch = nil
        let dx = point.x - origin.x
        let dy = point.y - origin.y
        let speed = velocity()

        switch ended {
        case .idle:
            break
        case .holding:
            onEvent(.holdEnded)
        case .volume:
            onEvent(.volumeEnded)
        case .scrolling:
            onEvent(.scrollEnded)
        case .swiping:
            let committed = abs(dy) >= Tuning.swipeDistance
                || (abs(dy) >= Tuning.flickDistance && abs(speed.dy) >= Tuning.flickSpeed)
            onEvent(!cancelled && committed ? .swipeCommitted(next: dy < 0) : .swipeCancelled)
        case .seeking:
            let committed = abs(dx) >= Tuning.seekDistance
                || (abs(dx) >= Tuning.flickDistance && abs(speed.dx) >= Tuning.flickSpeed)
            if !cancelled && committed { onEvent(.seek(forward: dx > 0)) }
        case .pressing:
            guard !cancelled else { return }
            if completesDoubleTap {
                completesDoubleTap = false
                onEvent(.doubleTap)
                return
            }
            lastTap = origin
            tapTimer = Task { [weak self] in
                try? await Task.sleep(for: Tuning.doubleTapWindow)
                guard !Task.isCancelled, let self else { return }
                self.tapTimer = nil
                self.onEvent(.tap)
            }
        }
    }

    private func record(_ point: CGPoint, at time: TimeInterval) {
        samples.append(Sample(point: point, time: time))
        samples.removeAll { time - $0.time > Tuning.velocityWindow * 1.5 }
    }

    /// Points per second over the last 80ms, so a flick is judged by how the finger left, not how it started.
    private func velocity() -> CGVector {
        guard let last = samples.last,
              let first = samples.first(where: { last.time - $0.time <= Tuning.velocityWindow }),
              last.time > first.time else { return .zero }
        let elapsed = CGFloat(last.time - first.time)
        return CGVector(dx: (last.point.x - first.point.x) / elapsed, dy: (last.point.y - first.point.y) / elapsed)
    }
}
