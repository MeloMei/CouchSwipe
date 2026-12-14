import SwiftUI
import UIKit

/// Turns touchpad events into remote commands and the feedback drawn over the pad.
@MainActor
final class TouchpadModel: ObservableObject {
    struct Cue: Equatable, Identifiable {
        let id = UUID()
        let text: String
        let symbol: String?
    }

    struct VolumeDrag: Equatable {
        var level: Int
        var stepped: Bool
        var steps: Int
        var fingerY: CGFloat
    }

    private enum Tuning {
        static let volumeTravelShare: CGFloat = 0.72
        static let volumeStepDistance: CGFloat = 34
        /// One notch on HDMI output is about one macOS volume key press.
        static let volumeStepDelta = 6
        static let scrollGain: CGFloat = 2.2
        static let swipeArmDistance: CGFloat = 56
        static let cueDuration = Duration.milliseconds(1100)
        static let railLinger = Duration.milliseconds(650)
    }

    @Published private(set) var cue: Cue?
    @Published private(set) var swipeOffset: CGFloat = 0
    @Published private(set) var volumeDrag: VolumeDrag?

    private var volumeBase = 0.0
    private var volumeAnchorY: CGFloat = 0
    private var volumeTravel: CGFloat = 1
    private var stepAnchorY: CGFloat = 0
    private var swipeArmed = false
    // The Mac reports no play state, so the pause label follows the taps since the last swipe.
    private var pausedGuess = false
    private var scrollRemainder: CGFloat = 0
    private var cueTask: Task<Void, Never>?
    private var railTask: Task<Void, Never>?

    func handle(_ event: TouchpadEvent, store: CouchSwipeStore) {
        switch event {
        case .tap:
            Haptics.tick()
            pausedGuess.toggle()
            let paused = pausedGuess
            show(paused ? "已暂停" : "继续播放", symbol: paused ? "pause.fill" : "play.fill")
            Task {
                if await !store.sendAction("play_pause"), pausedGuess == paused { pausedGuess.toggle() }
            }
        case .doubleTap:
            like(store: store)
        case .holdBegan:
            Haptics.detent()
            cue = nil
            store.setSpeedHold(true)
        case .holdEnded:
            store.setSpeedHold(false)
            Haptics.tick()
            show("1.0×", symbol: nil)
        case .swipeTracking(let offset):
            swipeOffset = offset
            let armed = abs(offset) >= Tuning.swipeArmDistance
            if armed != swipeArmed {
                swipeArmed = armed
                if armed { Haptics.detent() }
            }
        case .swipeCommitted(let next):
            if !swipeArmed { Haptics.detent() }
            settleSwipe()
            pausedGuess = false
            show(next ? "下一条" : "上一条", symbol: next ? "chevron.up" : "chevron.down")
            if next { store.swipeNext() } else { store.swipePrev() }
        case .swipeCancelled:
            settleSwipe()
        case .seek(let forward):
            Haptics.tick()
            show(forward ? "快进" : "快退", symbol: forward ? "goforward" : "gobackward")
            Task { await store.sendAction(forward ? "seek_forward" : "seek_backward") }
        case .volumeBegan(let y, let height):
            beginVolume(at: y, height: height, store: store)
        case .volumeMoved(let y):
            moveVolume(to: y, store: store)
        case .volumeEnded:
            endVolume(store: store)
        case .scroll(let delta):
            scrollRemainder += -delta * Tuning.scrollGain
            let whole = Int(scrollRemainder)
            scrollRemainder -= CGFloat(whole)
            if whole != 0 { store.scrollBigScreenComments(deltaY: whole) }
        case .scrollEnded:
            scrollRemainder = 0
        }
    }

    func like(store: CouchSwipeStore) {
        Haptics.detent()
        show("已赞", symbol: "heart.fill")
        Task { await store.sendAction("like") }
    }

    func show(_ text: String, symbol: String?) {
        cue = Cue(text: text, symbol: symbol)
        cueTask?.cancel()
        cueTask = Task { [weak self] in
            try? await Task.sleep(for: Tuning.cueDuration)
            guard !Task.isCancelled else { return }
            self?.cue = nil
        }
    }

    private func settleSwipe() {
        swipeArmed = false
        withAnimation(Motion.curve(0.32)) { swipeOffset = 0 }
    }

    private func beginVolume(at y: CGFloat, height: CGFloat, store: CouchSwipeStore) {
        railTask?.cancel()
        let level = store.volume ?? 50
        let stepped = store.status?.volumeAdjustable == false
        volumeBase = Double(level)
        volumeAnchorY = y
        stepAnchorY = y
        volumeTravel = max(1, height * Tuning.volumeTravelShare)
        volumeDrag = VolumeDrag(level: level, stepped: stepped, steps: 0, fingerY: y)
        Haptics.detent()
        if stepped { show("按档调节音量", symbol: "speaker.wave.2") } else { cue = nil }
    }

    private func moveVolume(to y: CGFloat, store: CouchSwipeStore) {
        guard var drag = volumeDrag else { return }
        drag.fingerY = y
        if !drag.stepped && store.status?.volumeAdjustable == false {
            drag.stepped = true
            drag.steps = 0
            stepAnchorY = y
            show("按档调节音量", symbol: "speaker.wave.2")
        }
        if drag.stepped {
            let steps = Int((stepAnchorY - y) / Tuning.volumeStepDistance)
            let change = steps - drag.steps
            if change != 0 {
                drag.steps = steps
                store.stepVolume(change * Tuning.volumeStepDelta)
                Haptics.detent()
            }
            volumeDrag = drag
            return
        }
        var raw = volumeBase + Double((volumeAnchorY - y) / volumeTravel) * 100
        // Re-anchor at the limits so reversing direction responds at once instead of after the overshoot.
        if raw > 100 {
            volumeBase = 100
            volumeAnchorY = y
            raw = 100
        } else if raw < 0 {
            volumeBase = 0
            volumeAnchorY = y
            raw = 0
        }
        let level = Int(raw.rounded())
        if level != drag.level {
            if level == 0 || level == 100 {
                Haptics.boundary()
            } else if level / 10 != drag.level / 10 {
                Haptics.detent()
            }
            drag.level = level
            store.setVolume(level)
        }
        volumeDrag = drag
    }

    private func endVolume(store: CouchSwipeStore) {
        railTask?.cancel()
        railTask = Task { [weak self] in
            try? await Task.sleep(for: Tuning.railLinger)
            guard !Task.isCancelled else { return }
            self?.volumeDrag = nil
        }
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            await store.refreshStatus()
        }
    }
}

// MARK: - Pad overlays

/// The big centre cue: a thin 56pt word with an optional symbol, never intercepting touches.
struct PadCueView: View {
    let cue: TouchpadModel.Cue
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 12) {
            if let symbol = cue.symbol {
                Image(systemName: symbol)
                    .font(.system(size: 34, weight: .light))
            }
            Text(cue.text)
                .font(.system(size: 56, weight: .thin))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .foregroundStyle(palette.ink)
        .glassHalo(palette)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

/// A glass lens that stays while 2x playback is held.
struct SpeedLens: View {
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "forward.fill")
                .font(.system(size: 22, weight: .regular))
            Text("2.0×")
                .font(.system(size: 44, weight: .light))
                .monospacedDigit()
        }
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 28)
        .padding(.vertical, 18)
        .background(GlassSurface(shape: Capsule(style: .continuous)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("两倍速播放中")
    }
}

/// Right-edge volume: a hairline mirroring the Mac level at rest, a glass well with a finger-following readout while dragged.
struct VolumeRail: View {
    let idleLevel: Int?
    let muted: Bool
    let adjustable: Bool
    let drag: TouchpadModel.VolumeDrag?

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let railHeight = height * 0.46
            let railTop = (height - railHeight) / 2
            let active = drag != nil
            let shownLevel = drag?.level ?? idleLevel ?? 0
            // A tiny floor keeps the scale matrix invertible at zero volume.
            let fraction = max(0.001, adjustable && drag?.stepped != true ? CGFloat(shownLevel) / 100 : 0)
            let x = geometry.size.width - 12

            ZStack {
                Capsule(style: .continuous)
                    .fill(palette.fill2)
                    .frame(width: 2, height: railHeight)
                    .overlay(alignment: .bottom) {
                        Capsule(style: .continuous)
                            .fill(muted ? palette.muted : palette.ink2)
                            .frame(width: 2, height: railHeight)
                            .scaleEffect(x: 1, y: fraction, anchor: .bottom)
                    }
                    .opacity(active ? 0 : 1)
                    .position(x: x + 4, y: railTop + railHeight / 2)

                ZStack(alignment: .bottom) {
                    Capsule(style: .continuous).fill(palette.fill)
                    Capsule(style: .continuous)
                        .fill(palette.ink)
                        .scaleEffect(x: 1, y: fraction, anchor: .bottom)
                }
                .frame(width: 8, height: railHeight - 8)
                .padding(4)
                .background(GlassSurface(shape: Capsule(style: .continuous)))
                .scaleEffect(x: active || reduceMotion ? 1 : 0.25, y: 1, anchor: .trailing)
                .opacity(active ? 1 : 0)
                .position(x: x, y: railTop + railHeight / 2)

                if let drag {
                    readout(drag)
                        .position(x: x - 52, y: min(max(drag.fingerY, railTop), railTop + railHeight))
                        .transition(.opacity)
                }
            }
            .animation(Motion.quick(reduceMotion), value: active)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func readout(_ drag: TouchpadModel.VolumeDrag) -> some View {
        Group {
            if drag.stepped {
                Text(drag.steps > 0 ? "+\(drag.steps)" : drag.steps < 0 ? "−\(-drag.steps)" : "±0")
            } else {
                Text("\(drag.level)")
                    .contentTransition(.numericText())
            }
        }
        .font(.system(size: 20, weight: .medium))
        .monospacedDigit()
        .foregroundStyle(palette.ink)
        .frame(minWidth: 40)
        .padding(.horizontal, 14)
        .frame(height: 42)
        .background(GlassSurface(shape: Capsule(style: .continuous)))
    }
}
