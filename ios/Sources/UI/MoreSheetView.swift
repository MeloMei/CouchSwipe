import SwiftUI
import UIKit

/// Less frequent actions, gesture help, appearance and the glass level that drives every surface.
struct MoreSheetView: View {
    @EnvironmentObject private var store: CouchSwipeStore
    let onPair: () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsGestures = false

    private static let releases = URL(string: "https://github.com/MeloMei/CouchSwipe/releases")

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("更多")
                    .font(.system(size: 22, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.top, 26)

                MatteGroup {
                    MoreRow(systemName: "eye.slash", title: "清屏") {
                        remote("clear_screen", done: "已清屏")
                    }
                    MoreRow(systemName: "rectangle.inset.filled", title: "网页全屏") {
                        remote("web_fullscreen", done: "已切换网页全屏")
                    }
                }

                MatteGroup {
                    MoreRow(systemName: "arrow.clockwise", title: "刷新连接") {
                        dismiss()
                        Task { await store.refreshStatus() }
                    }
                    MoreRow(systemName: "link", title: "重新配对", action: onPair)
                }

                MatteGroup {
                    MoreRow(
                        systemName: "hand.point.up.left",
                        title: "手势说明",
                        accessory: showsGestures ? "chevron.up" : "chevron.down"
                    ) {
                        withAnimation(Motion.standard(reduceMotion)) { showsGestures.toggle() }
                    }
                    if showsGestures {
                        GestureGuide()
                            .transition(.opacity)
                    }
                }

                MatteGroup {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("外观")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(palette.muted)
                        Picker("外观", selection: Binding(
                            get: { store.themePreference },
                            set: { value in
                                Haptics.tick()
                                store.themePreference = value
                            }
                        )) {
                            Text("跟随系统").tag(ThemePreference.system)
                            Text("深色").tag(ThemePreference.dark)
                            Text("浅色").tag(ThemePreference.light)
                        }
                        .pickerStyle(.segmented)
                    }
                    .padding(18)
                }

                MatteGroup {
                    GlassLevelSlider(value: Binding(
                        get: { store.glassOpacity },
                        set: { store.glassOpacity = $0 }
                    ))
                    .padding(18)
                }

                versionRow
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .foregroundStyle(palette.ink)
    }

    private var versionRow: some View {
        HStack(spacing: 6) {
            Text("版本 \(Self.appVersion)")
            if let mac = store.status?.appVersion, !mac.isEmpty {
                Text("· Mac \(mac)")
            }
            Spacer()
            if let releases = Self.releases {
                Link(destination: releases) {
                    HStack(spacing: 4) {
                        Text("发布页")
                        Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .semibold))
                    }
                }
                .foregroundStyle(palette.ink)
            }
        }
        .font(.system(size: 13.5))
        .foregroundStyle(palette.muted)
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(version) (\($0))" } ?? version
    }

    private func remote(_ action: String, done: String) {
        Haptics.tick()
        dismiss()
        Task { await store.sendAction(action, showSuccessToast: done) }
    }
}

/// A borderless matte block: hierarchy comes from spacing and grey, not lines.
private struct MatteGroup<Content: View>: View {
    let content: Content
    @Environment(\.palette) private var palette

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(palette.card))
    }
}

private struct MoreRow: View {
    let systemName: String
    let title: String
    var accessory: String?
    let action: () -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: systemName)
                    .font(.system(size: 17, weight: .regular))
                    .frame(width: 26)
                Text(title)
                    .font(.system(size: 17))
                Spacer()
                if let accessory {
                    Image(systemName: accessory)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.muted)
                }
            }
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 18)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle(pressedScale: 0.98))
    }
}

private struct GestureGuide: View {
    @Environment(\.palette) private var palette

    private static let rows: [(gesture: String, effect: String)] = [
        ("上滑", "下一条"),
        ("下滑", "上一条"),
        ("轻点", "播放 / 暂停"),
        ("双击", "点赞"),
        ("长按不放", "2.0× 倍速，松开恢复"),
        ("左滑 / 右滑", "快退 / 快进"),
        ("右侧边缘上下拖", "Mac 音量"),
        ("评论滚屏时上下拖", "滚动大屏评论")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Self.rows, id: \.gesture) { row in
                HStack(alignment: .firstTextBaseline) {
                    Text(row.gesture)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(palette.ink)
                    Spacer(minLength: 12)
                    Text(row.effect)
                        .font(.system(size: 15))
                        .foregroundStyle(palette.muted)
                }
            }
        }
        .padding(.leading, 58)
        .padding(.trailing, 18)
        .padding(.bottom, 18)
    }
}

/// 15–95% glass. Readout names the tier; 25 / 50 / 80 pull the knob within ±2% with a detent.
struct GlassLevelSlider: View {
    @Binding var value: Int

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragging = false

    private let knob: CGFloat = 28

    var body: some View {
        let level = GlassLevel(percent: value)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("玻璃透明度")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(palette.muted)
                Spacer()
                Text("\(level.name) \(level.percent)%")
                    .font(.system(size: 15, weight: .medium))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(palette.ink)
            }

            GeometryReader { geometry in
                let travel = max(1, geometry.size.width - knob)
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(palette.fill2)
                        .frame(height: 6)
                    Capsule(style: .continuous)
                        .fill(palette.ink)
                        .frame(width: knob / 2 + travel * level.fraction, height: 6)
                    ForEach(GlassLevel.presets) { preset in
                        Circle()
                            .fill(palette.muted)
                            .frame(width: 4, height: 4)
                            .offset(x: knob / 2 - 2 + travel * GlassLevel(percent: preset.value).fraction)
                    }
                    ZStack {
                        Circle()
                            .fill(palette.knob)
                            .shadow(color: palette.shadow, radius: 3, y: 1.5)
                            .opacity(dragging ? 0 : 1)
                        GlassLens(shape: Circle())
                            .opacity(dragging ? 1 : 0)
                    }
                    .frame(width: knob, height: knob)
                    .scaleEffect(dragging && !reduceMotion ? 1.3 : 1)
                    .offset(x: travel * level.fraction)
                    .animation(Motion.quick(reduceMotion), value: dragging)
                }
                .frame(height: 40)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            dragging = true
                            let fraction = min(1, max(0, (drag.location.x - knob / 2) / travel))
                            set(GlassLevel.range.lowerBound + Int((fraction * 80).rounded()))
                        }
                        .onEnded { _ in dragging = false }
                )
            }
            .frame(height: 40)

            GeometryReader { geometry in
                let travel = max(1, geometry.size.width - knob)
                ForEach(GlassLevel.presets) { preset in
                    Button(preset.name) {
                        withAnimation(Motion.standard(reduceMotion)) { set(preset.value, magnet: false) }
                    }
                    .font(.system(size: 13.5, weight: level.percent == preset.value ? .semibold : .regular))
                    .foregroundStyle(level.percent == preset.value ? palette.ink : palette.muted)
                    .buttonStyle(PressableStyle())
                    .position(x: knob / 2 + travel * GlassLevel(percent: preset.value).fraction, y: 12)
                }
            }
            .frame(height: 24)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("玻璃透明度")
        .accessibilityValue("\(level.name) \(level.percent)%")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: set(value + 5, magnet: false)
            case .decrement: set(value - 5, magnet: false)
            @unknown default: break
            }
        }
    }

    /// The only way the level changes: clamp, apply the magnet, give a detent on entering a named stop.
    private func set(_ raw: Int, magnet: Bool = true) {
        var next = GlassLevel(percent: raw).percent
        if magnet, let preset = GlassLevel.presets.first(where: { abs($0.value - next) <= GlassLevel.magnet }) {
            next = preset.value
        }
        guard next != value else { return }
        if GlassLevel.presets.contains(where: { $0.value == next }) {
            Haptics.detent()
        } else if next == GlassLevel.range.lowerBound || next == GlassLevel.range.upperBound {
            Haptics.boundary()
        }
        value = next
    }
}
