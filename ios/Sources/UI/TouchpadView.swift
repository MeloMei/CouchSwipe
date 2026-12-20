import SwiftUI

struct TouchpadView: View {
    @ObservedObject var pad: TouchpadModel
    let store: CouchSwipeStore
    var scrollsComments: Bool
    @GestureState private var touching = false

    var body: some View {
        GeometryReader { geo in
            Color.clear.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0)
                .updating($touching) { _, active, _ in active = true }
                .onChanged { pad.touchMoved($0, size: geo.size, scrollsComments: scrollsComments, store: store) }
                .onEnded { pad.finishGesture($0, store: store) })
        }
        .onChange(of: touching) { _, active in if !active { Task { @MainActor in pad.finishGesture(nil, store: store) } } }
        .onDisappear { pad.abortAll(store: store) }
    }
}

/// Single-finger touchpad state machine: 8pt slop disambiguates tap, double tap, 350ms hold, swipe, seek, right-edge volume and scroll.
@MainActor
final class TouchpadModel: ObservableObject {
    private enum Phase { case idle, pressing, holding, swiping, seeking, volume, scrolling }
    struct Cue: Equatable, Identifiable { let id = UUID(), text: String, symbol: String? }
    struct VolumeDrag: Equatable { var level: Int, stepped: Bool, steps: Int, fingerY: CGFloat }

    @Published private(set) var cue: Cue?
    @Published private(set) var swipeOffset: CGFloat = 0
    @Published private(set) var volumeDrag: VolumeDrag?

    private var phase = Phase.idle, origin = CGPoint.zero, lastTap = CGPoint.zero
    private var onEdge = false, isDoubleTap = false, swipeArmed = false, pausedGuess = false
    private var lastScrollY: CGFloat = 0, scrollRemainder: CGFloat = 0, volumeBase = 0.0
    private var volumeAnchorY: CGFloat = 0, volumeTravel: CGFloat = 1, stepAnchorY: CGFloat = 0
    private var holdTask, tapTask, cueTask, railTask: Task<Void, Never>?

    func touchMoved(_ v: DragGesture.Value, size: CGSize, scrollsComments: Bool, store: CouchSwipeStore) {
        if phase == .idle {
            (phase, origin, onEdge) = (.pressing, v.startLocation, v.startLocation.x > size.width * 0.86)
            if let pending = tapTask {
                pending.cancel()
                tapTask = nil
                isDoubleTap = hypot(origin.x - lastTap.x, origin.y - lastTap.y) < 64
                if !isDoubleTap { tap(store: store) }
            } else { isDoubleTap = false }
            holdTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, let self, self.phase == .pressing else { return }
                (self.phase, self.isDoubleTap) = (.holding, false)
                Haptics.detent()
                if self.cue != nil { self.cue = nil }
                store.setSpeedHold(true)
            }
        }
        let dx = v.translation.width, dy = v.translation.height
        switch phase {
        case .pressing where hypot(dx, dy) >= 8:
            holdTask?.cancel()
            isDoubleTap = false
            if abs(dy) < abs(dx) { phase = .seeking }
            else if onEdge {
                phase = .volume
                beginVolume(at: origin.y, height: size.height, store: store)
                moveVolume(to: v.location.y, store: store)
            } else if scrollsComments {
                (phase, lastScrollY) = (.scrolling, dy)
                scroll(dy, store: store)
            } else {
                phase = .swiping
                trackSwipe(dy)
            }
        case .swiping: trackSwipe(dy)
        case .volume: moveVolume(to: v.location.y, store: store)
        case .scrolling:
            let delta = dy - lastScrollY
            lastScrollY = dy
            if delta != 0 { scroll(delta, store: store) }
        default: break
        }
    }

    func finishGesture(_ v: DragGesture.Value?, store: CouchSwipeStore) {
        guard phase != .idle else { return }
        holdTask?.cancel()
        holdTask = nil
        let ended = phase
        phase = .idle
        switch ended {
        case .idle: break
        case .holding:
            store.setSpeedHold(false)
            Haptics.tick()
            show("1.0×", symbol: nil)
        case .volume: endVolume(store: store)
        case .scrolling: scrollRemainder = 0
        case .swiping:
            let dy = v?.translation.height ?? 0, vy = v?.velocity.height ?? 0
            finishSwipe(committed: v != nil && (abs(dy) >= 56 || (abs(dy) >= 24 && abs(vy) >= 450)), next: dy < 0, store: store)
        case .seeking:
            guard let v, abs(v.translation.width) >= 44 || (abs(v.translation.width) >= 24 && abs(v.velocity.width) >= 450) else { return }
            let fwd = v.translation.width > 0
            Haptics.tick()
            show(fwd ? "快进" : "快退", symbol: fwd ? "goforward" : "gobackward")
            store.fire(fwd ? "seek_forward" : "seek_backward")
        case .pressing:
            guard v != nil else { return }
            if isDoubleTap {
                isDoubleTap = false
                return like(store: store)
            }
            lastTap = origin
            tapTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(210))
                guard !Task.isCancelled, let self else { return }
                self.tapTask = nil
                self.tap(store: store)
            }
        }
    }

    func abortAll(store: CouchSwipeStore) {
        tapTask?.cancel()
        tapTask = nil
        finishGesture(nil, store: store)
    }
    func tap(store: CouchSwipeStore) {
        Haptics.tick()
        pausedGuess.toggle()
        let paused = pausedGuess
        show(paused ? "已暂停" : "继续播放", symbol: paused ? "pause.fill" : "play.fill")
        Task { if await !store.sendAction("play_pause"), pausedGuess == paused { pausedGuess.toggle() } }
    }
    func like(store: CouchSwipeStore) {
        Haptics.detent()
        show("已赞", symbol: "heart.fill")
        store.fire("like")
    }

    private func trackSwipe(_ offset: CGFloat) {
        if swipeOffset != offset { swipeOffset = offset }
        let armed = abs(offset) >= 56
        if armed != swipeArmed {
            swipeArmed = armed
            if armed { Haptics.detent() }
        }
    }
    private func finishSwipe(committed: Bool, next: Bool, store: CouchSwipeStore) {
        if committed && !swipeArmed { Haptics.detent() }
        swipeArmed = false
        if swipeOffset != 0 { withAnimation(Motion.curve(0.32)) { swipeOffset = 0 } }
        guard committed else { return }
        pausedGuess = false
        show(next ? "下一条" : "上一条", symbol: next ? "chevron.up" : "chevron.down")
        store.fire(next ? "next" : "prev")
    }
    private func scroll(_ delta: CGFloat, store: CouchSwipeStore) {
        scrollRemainder += -delta * 2.2
        let whole = Int(scrollRemainder)
        scrollRemainder -= CGFloat(whole)
        if whole != 0 { store.scrollBigScreenComments(deltaY: whole) }
    }
    private func show(_ text: String, symbol: String?) {
        cue = Cue(text: text, symbol: symbol)
        cueTask?.cancel()
        cueTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1100))
            if !Task.isCancelled { self?.cue = nil }
        }
    }

    private func beginVolume(at y: CGFloat, height: CGFloat, store: CouchSwipeStore) {
        railTask?.cancel()
        let level = store.volume ?? 50, stepped = store.status?.volumeAdjustable == false
        (volumeBase, volumeAnchorY, stepAnchorY, volumeTravel) = (Double(level), y, y, max(1, height * 0.72))
        volumeDrag = VolumeDrag(level: level, stepped: stepped, steps: 0, fingerY: y)
        Haptics.detent()
        if stepped { show("按档调节音量", symbol: "speaker.wave.2") } else if cue != nil { cue = nil }
    }
    private func moveVolume(to y: CGFloat, store: CouchSwipeStore) {
        guard var drag = volumeDrag else { return }
        drag.fingerY = y
        if !drag.stepped && store.status?.volumeAdjustable == false {
            (drag.stepped, drag.steps, stepAnchorY) = (true, 0, y)
            show("按档调节音量", symbol: "speaker.wave.2")
        }
        if drag.stepped {
            let steps = Int((stepAnchorY - y) / 34), change = steps - drag.steps
            if change != 0 {
                drag.steps = steps
                store.stepVolume(change * 6)
                Haptics.detent()
            }
        } else {
            let raw = volumeBase + Double((volumeAnchorY - y) / volumeTravel) * 100, clamped = min(100, max(0, raw))
            if clamped != raw { (volumeBase, volumeAnchorY) = (clamped, y) }
            let level = Int(clamped.rounded())
            if level != drag.level {
                if level == 0 || level == 100 { Haptics.boundary() }
                else if level / 10 != drag.level / 10 { Haptics.detent() }
                drag.level = level
                store.setVolume(level)
            }
        }
        if volumeDrag != drag { volumeDrag = drag }
    }
    private func endVolume(store: CouchSwipeStore) {
        railTask?.cancel()
        railTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            if !Task.isCancelled { self?.volumeDrag = nil }
        }
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            await store.refreshStatus()
        }
    }
}

struct VolumeRail: View {
    let idleLevel: Int?, muted: Bool, adjustable: Bool, drag: TouchpadModel.VolumeDrag?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height, railH = h * 0.46, railTop = (h - railH) / 2, x = geo.size.width - 12
            let active = drag != nil, fraction = max(0.001, adjustable && drag?.stepped != true ? CGFloat(drag?.level ?? idleLevel ?? 0) / 100 : 0)
            ZStack {
                bar(track: Theme.fill2, fill: muted ? Theme.muted : Theme.ink2, fraction: fraction).frame(width: 2, height: railH).opacity(active ? 0 : 1).position(x: x + 4, y: railTop + railH / 2)
                bar(track: Theme.fill, fill: Theme.ink, fraction: fraction).frame(width: 8, height: railH - 8).padding(4).glassCapsule()
                    .scaleEffect(x: active || reduceMotion ? 1 : 0.25, y: 1, anchor: .trailing).opacity(active ? 1 : 0).position(x: x, y: railTop + railH / 2)
                if let drag {
                    Group {
                        if drag.stepped { Text(drag.steps > 0 ? "+\(drag.steps)" : drag.steps < 0 ? "−\(-drag.steps)" : "±0") }
                        else { Text("\(drag.level)").contentTransition(.numericText()) }
                    }
                    .font(.system(size: 20, weight: .medium)).monospacedDigit().foregroundStyle(Theme.ink).frame(minWidth: 40).padding(.horizontal, 14).frame(height: 42).glassCapsule()
                    .position(x: x - 52, y: min(max(drag.fingerY, railTop), railTop + railH)).transition(.opacity)
                }
            }
            .animation(Motion.quick(reduceMotion), value: active)
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func bar(track: Color, fill: Color, fraction: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            Capsule(style: .continuous).fill(track)
            Capsule(style: .continuous).fill(fill).scaleEffect(x: 1, y: fraction, anchor: .bottom)
        }
    }
}
