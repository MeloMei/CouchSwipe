import SwiftUI
import UIKit

/// Turns the Mac's remaining seconds into a local deadline so the countdown ticks smoothly between 3s polls.
@MainActor
final class SleepClock: ObservableObject {
    @Published private(set) var deadline: Date?
    @Published private(set) var totalSeconds = 0

    func sync(_ status: RemoteStatus?) {
        guard let status else {
            deadline = nil
            totalSeconds = 0
            return
        }
        totalSeconds = status.sleepTimerTotalSec
        guard status.sleepTimerRemainingSec > 0 else {
            deadline = nil
            return
        }
        let target = Date().addingTimeInterval(TimeInterval(status.sleepTimerRemainingSec))
        // Ignore polling jitter so the display never steps backwards by a second.
        if let deadline, abs(target.timeIntervalSince(deadline)) < 1.5 { return }
        deadline = target
    }

    func start(minutes: Int) {
        totalSeconds = minutes * 60
        deadline = Date().addingTimeInterval(TimeInterval(totalSeconds))
    }

    func cancel() {
        deadline = nil
        totalSeconds = 0
    }

    func remaining(at date: Date) -> Int {
        guard let deadline else { return 0 }
        return max(0, Int(deadline.timeIntervalSince(date).rounded(.up)))
    }

    var activeMinutes: Int? {
        guard deadline != nil, totalSeconds > 0, totalSeconds % 60 == 0 else { return nil }
        return totalSeconds / 60
    }

    static func format(_ seconds: Int) -> String {
        let hours = seconds / 3600
        let minutes = seconds % 3600 / 60
        let rest = seconds % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%02d:%02d", minutes, rest)
    }
}

/// Finish up: a sleep timer, whether sleeping also quits Douyin, and a slide that sleeps the Mac now.
struct PowerSheetView: View {
    @EnvironmentObject private var store: CouchSwipeStore
    @ObservedObject var clock: SleepClock

    @Environment(\.palette) private var palette
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let presets = [15, 30, 45, 60]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("收工")
                    .font(.system(size: 28, weight: .semibold))
                Spacer()
                SheetIconButton(systemName: "xmark", label: "关闭") { dismiss() }
            }
            .padding(.top, 28)
            .padding(.bottom, 26)

            timerBlock

            quitToggle
                .padding(.top, 14)

            Spacer(minLength: 24)

            SlideToConfirm(title: "滑动 · 退出抖音并关屏") {
                dismiss()
                store.sleepNow(quitDouyin: true)
            }

            Button {
                Haptics.tick()
                dismiss()
                store.quitDouyinOnly()
            } label: {
                Text("仅退出抖音")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(palette.ink2)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle())
            .padding(.top, 8)
        }
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 22)
        .padding(.bottom, 12)
        .background(AirBackground())
        .presentationBackground(palette.canvas)
    }

    private var timerBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("定时息屏")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(palette.muted)
                Spacer()
                if clock.deadline != nil {
                    Button("取消") {
                        Haptics.tick()
                        clock.cancel()
                        store.cancelSleepTimer()
                    }
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .buttonStyle(PressableStyle())
                    .transition(.opacity)
                }
            }
            .frame(height: 28)

            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = clock.remaining(at: context.date)
                VStack(alignment: .leading, spacing: 6) {
                    Text(remaining > 0 ? SleepClock.format(remaining) : "未开启")
                        .font(.system(size: remaining > 0 ? 64 : 44, weight: .thin))
                        .monospacedDigit()
                        .contentTransition(.numericText(countsDown: true))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Text(remaining > 0 ? "预计 \(Self.clockTime(after: remaining)) 关屏" : "选个时长，到点停播并关屏")
                        .font(.system(size: 14))
                        .foregroundStyle(palette.muted)
                }
                .animation(reduceMotion ? nil : Motion.curve(0.3), value: remaining)
            }
            .padding(.top, 4)
            .padding(.bottom, 18)

            DurationChips(presets: Self.presets, active: clock.activeMinutes) { minutes in
                Haptics.confirm()
                clock.start(minutes: minutes)
                store.startSleepTimer(minutes: minutes)
            }
        }
        .animation(Motion.standard(reduceMotion), value: clock.deadline != nil)
    }

    private var quitToggle: some View {
        Toggle(isOn: Binding(
            get: { store.quitDouyinOnSleep },
            set: { value in
                Haptics.tick()
                store.quitDouyinOnSleep = value
            }
        )) {
            Text("息屏时退出抖音")
                .font(.system(size: 16, weight: .medium))
        }
        .tint(palette.switchOn)
        .padding(.horizontal, 18)
        .frame(minHeight: 56)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(palette.fill))
    }

    private static func clockTime(after seconds: Int) -> String {
        Date().addingTimeInterval(TimeInterval(seconds)).formatted(date: .omitted, time: .shortened)
    }
}

/// 15 / 30 / 45 / 60 on one glass capsule; the active length carries a solid ink lens that slides between stops.
private struct DurationChips: View {
    let presets: [Int]
    let active: Int?
    let select: (Int) -> Void

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var lens

    var body: some View {
        HStack(spacing: 0) {
            ForEach(presets, id: \.self) { minutes in
                let selected = active == minutes
                Button { select(minutes) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text("\(minutes)").font(.system(size: 19, weight: .medium)).monospacedDigit()
                        Text("分").font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(selected ? palette.inverse : palette.ink)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background {
                        if selected {
                            Capsule(style: .continuous)
                                .fill(palette.ink)
                                .matchedGeometryEffect(id: "lens", in: lens)
                        }
                    }
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(PressableStyle())
                .accessibilityLabel("\(minutes) 分钟")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(5)
        .background(GlassSurface(shape: Capsule(style: .continuous)))
        .animation(Motion.standard(reduceMotion), value: active)
    }
}

/// Drag the knob to the end to confirm. Past 90%, or a forward flick once past half, confirms;
/// letting go earlier returns it on a critically damped spring that carries the release velocity.
struct SlideToConfirm: View {
    let title: String
    let onConfirm: () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offset: CGFloat = 0
    @State private var dragging = false
    @State private var confirmed = false

    private let knob: CGFloat = 56
    private let inset: CGFloat = 5
    private static let omega: Double = 17

    var body: some View {
        GeometryReader { geometry in
            let travel = max(1, geometry.size.width - knob - inset * 2)
            let progress = min(1, offset / travel)
            ZStack(alignment: .leading) {
                Capsule(style: .continuous).fill(palette.fill)

                Capsule(style: .continuous)
                    .fill(palette.ink.opacity(0.14))
                    .offset(x: offset - travel)
                    .clipShape(Capsule(style: .continuous))

                Text(title)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(palette.ink2)
                    .frame(maxWidth: .infinity)
                    .padding(.leading, knob)
                    .opacity(max(0, 1 - progress * 1.7))

                knobView
                    .offset(x: inset + offset)
                    .gesture(drag(travel: travel))
            }
        }
        .frame(height: knob + inset * 2)
        .accessibilityElement()
        .accessibilityLabel("滑动确认：退出抖音并关屏")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { confirm(travel: nil) }
    }

    private var knobView: some View {
        ZStack {
            Circle()
                .fill(palette.knob)
                .shadow(color: palette.shadow, radius: 4, y: 2)
                .opacity(dragging ? 0 : 1)
            GlassLens(shape: Circle())
                .opacity(dragging ? 1 : 0)
            Image(systemName: confirmed ? "checkmark" : "arrow.right")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(dragging ? palette.ink : Palette.light.ink)
        }
        .frame(width: knob, height: knob)
        .scaleEffect(dragging && !reduceMotion ? 1.12 : 1)
        .animation(Motion.quick(reduceMotion), value: dragging)
    }

    private func drag(travel: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !confirmed else { return }
                dragging = true
                offset = min(travel, max(0, value.translation.width))
                if offset >= travel { confirm(travel: travel) }
            }
            .onEnded { value in
                guard !confirmed else { return }
                dragging = false
                let progress = offset / travel
                if progress >= 0.9 || (progress >= 0.5 && value.velocity.width >= 600) {
                    confirm(travel: travel)
                } else {
                    springHome(velocity: value.velocity.width)
                }
            }
    }

    private func springHome(velocity: CGFloat) {
        guard offset > 0.5, !reduceMotion else {
            offset = 0
            return
        }
        // interpolatingSpring takes velocity relative to the distance left to travel.
        let relative = Double(-velocity / offset)
        withAnimation(.interpolatingSpring(
            mass: 1, stiffness: Self.omega * Self.omega, damping: 2 * Self.omega,
            initialVelocity: min(20, max(-20, relative))
        )) {
            offset = 0
        }
    }

    private func confirm(travel: CGFloat?) {
        guard !confirmed else { return }
        confirmed = true
        dragging = false
        if let travel {
            withAnimation(Motion.quick(reduceMotion)) { offset = travel }
        }
        Haptics.confirm()
        Task {
            // A brief hitstop on the end stop before the sheet leaves.
            try? await Task.sleep(for: .milliseconds(140))
            onConfirm()
        }
    }
}
