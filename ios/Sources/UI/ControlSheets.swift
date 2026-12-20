import SwiftUI

struct PowerSheetView: View {
    @EnvironmentObject private var store: CouchSwipeStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var lens

    var body: some View {
        let active = store.activeSleepMinutes
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("收工").font(.system(size: 28, weight: .semibold))
                Spacer()
                SheetIconButton(systemName: "xmark", label: "关闭") { dismiss() }
            }
            .padding(.top, 28).padding(.bottom, 26)
            HStack {
                Text("定时息屏").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.muted)
                Spacer()
                if store.sleepDeadline != nil {
                    Button("取消", action: Haptics.ticking(store.cancelSleepTimer))
                        .font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.ink).buttonStyle(PressableStyle())
                }
            }
            .frame(height: 28)

            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let rem = store.sleepRemaining(at: ctx.date), end = Date().addingTimeInterval(TimeInterval(rem)).formatted(date: .omitted, time: .shortened)
                VStack(alignment: .leading, spacing: 6) {
                    Text(rem > 0 ? CouchSwipeStore.formatCountdown(rem) : "未开启")
                        .font(.system(size: rem > 0 ? 64 : 44, weight: .thin)).monospacedDigit().contentTransition(.numericText(countsDown: true)).lineLimit(1).minimumScaleFactor(0.6)
                    Text(rem > 0 ? "预计 \(end) 关屏" : "选个时长，到点停播并关屏").font(.system(size: 14)).foregroundStyle(Theme.muted)
                }
                .animation(reduceMotion ? nil : Motion.curve(0.3), value: rem)
            }
            .padding(.top, 4).padding(.bottom, 18)

            HStack(spacing: 0) {
                ForEach([15, 30, 45, 60], id: \.self) { m in
                    let sel = active == m
                    Button {
                        Haptics.confirm()
                        store.startSleepTimer(minutes: m)
                    } label: {
                        Text("\(Text("\(m)").font(.system(size: 19, weight: .medium)).monospacedDigit())\(Text("分").font(.system(size: 12, weight: .medium)))")
                            .foregroundStyle(sel ? Theme.inverse : Theme.ink).frame(maxWidth: .infinity, minHeight: 46)
                            .background { if sel { Capsule(style: .continuous).fill(Theme.ink).matchedGeometryEffect(id: "lens", in: lens) } }
                            .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(PressableStyle()).accessibilityLabel("\(m) 分钟").accessibilityAddTraits(sel ? .isSelected : [])
                }
            }
            .padding(5).glassCapsule().animation(Motion.standard(reduceMotion), value: active)

            Toggle("息屏时退出抖音", isOn: $store.quitDouyinOnSleep)
                .font(.system(size: 16, weight: .medium)).tint(Theme.switchOn).padding(.horizontal, 18).frame(minHeight: 56).matteCard(20, fill: Theme.fill).padding(.top, 14)
                .onChange(of: store.quitDouyinOnSleep) { _, _ in Haptics.tick() }
            Spacer(minLength: 24)
            SlideToConfirm(title: "滑动 · 退出抖音并关屏") {
                dismiss()
                store.sleepNow(quitDouyin: true)
            }
            Button {
                Haptics.tick()
                dismiss()
                store.fire("quit_douyin", toast: "已退出抖音")
            } label: { Text("仅退出抖音").font(.system(size: 16, weight: .medium)).foregroundStyle(Theme.ink2).frame(maxWidth: .infinity, minHeight: 52).contentShape(Rectangle()) }
            .buttonStyle(PressableStyle()).padding(.top, 8)
        }
        .animation(Motion.standard(reduceMotion), value: store.sleepDeadline != nil)
        .foregroundStyle(Theme.ink).padding(.horizontal, 22).padding(.bottom, 12).background(AirBackground())
    }
}

/// Slide past 90% (or flick past 50%) to confirm. Early release inherits only return-direction velocity (`0...omega`),
/// so the critically damped return spring never glides past the 90% threshold or bounces past zero.
struct SlideToConfirm: View {
    let title: String, onConfirm: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offset: CGFloat = 0
    @State private var dragging = false
    @State private var confirmed = false
    private let knob: CGFloat = 56, inset: CGFloat = 5
    private static let omega: Double = 17

    var body: some View {
        GeometryReader { geo in
            let travel = max(1, geo.size.width - knob - inset * 2)
            ZStack(alignment: .leading) {
                Capsule(style: .continuous).fill(Theme.fill)
                Capsule(style: .continuous).fill(Theme.ink.opacity(0.14)).offset(x: offset - travel).clipShape(Capsule(style: .continuous))
                Text(title).font(.system(size: 16, weight: .medium)).foregroundStyle(Theme.ink2).frame(maxWidth: .infinity).padding(.leading, knob).opacity(max(0, 1 - min(1, offset / travel) * 1.7))
                ZStack {
                    Circle().fill(Theme.knob).shadow(color: Theme.shadow, radius: 4, y: 2).opacity(dragging ? 0 : 1)
                    GlassSurface(shape: Circle(), lens: true).opacity(dragging ? 1 : 0)
                    Image(systemName: confirmed ? "checkmark" : "arrow.right").font(.system(size: 19, weight: .semibold)).foregroundStyle(dragging ? Theme.ink : Theme.knobArrow)
                }
                .frame(width: knob, height: knob).scaleEffect(dragging && !reduceMotion ? 1.12 : 1).animation(Motion.quick(reduceMotion), value: dragging).offset(x: inset + offset)
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard !confirmed else { return }
                        (dragging, offset) = (true, min(travel, max(0, v.translation.width)))
                        if offset >= travel { confirm(travel: travel) }
                    }
                    .onEnded { v in
                        guard !confirmed else { return }
                        dragging = false
                        let p = offset / travel
                        if p >= 0.9 || (p >= 0.5 && v.velocity.width >= 600) { confirm(travel: travel) }
                        else if offset > 0.5 && !reduceMotion {
                            let v0 = min(Self.omega, max(0, Double(-v.velocity.width / offset)))
                            withAnimation(.interpolatingSpring(mass: 1, stiffness: Self.omega * Self.omega, damping: 2 * Self.omega, initialVelocity: v0)) { offset = 0 }
                        } else { offset = 0 }
                    })
            }
        }
        .frame(height: knob + inset * 2).accessibilityElement().accessibilityLabel("滑动确认：退出抖音并关屏").accessibilityAddTraits(.isButton).accessibilityAction { confirm(travel: nil) }
    }

    private func confirm(travel: CGFloat?) {
        guard !confirmed else { return }
        (confirmed, dragging) = (true, false)
        if let travel { withAnimation(Motion.quick(reduceMotion)) { offset = travel } }
        Haptics.confirm()
        Task {
            try? await Task.sleep(for: .milliseconds(140))
            onConfirm()
        }
    }
}

struct MoreSheetView: View {
    @EnvironmentObject private var store: CouchSwipeStore
    let onPair: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let releases = URL(string: "https://github.com/MeloMei/CouchSwipe/releases")
    private static let gestures = [
        ("上滑", "下一条"), ("下滑", "上一条"), ("轻点", "播放 / 暂停"), ("双击", "点赞"),
        ("长按不放", "2.0× 倍速，松开恢复"), ("左滑 / 右滑", "快退 / 快进"),
        ("右侧边缘上下拖", "Mac 音量"), ("评论滚屏时上下拖", "滚动大屏评论")
    ]

    var body: some View {
        let info = Bundle.main.infoDictionary, base = info?["CFBundleShortVersionString"] as? String ?? "—"
        let appVer = (info?["CFBundleVersion"] as? String).map { "\(base) (\($0))" } ?? base, level = GlassLevel(percent: store.glassOpacity)
        List {
            cardSection {
                actionRow("清屏", icon: "eye.slash") { remote("clear_screen", done: "已清屏") }
                actionRow("网页全屏", icon: "rectangle.inset.filled") { remote("web_fullscreen", done: "已切换网页全屏") }
            }
            cardSection {
                actionRow("刷新连接", icon: "arrow.clockwise") {
                    dismiss()
                    Task { await store.refreshStatus() }
                }
                actionRow("重新配对", icon: "link", action: onPair)
            }
            cardSection {
                DisclosureGroup { ForEach(Self.gestures, id: \.0) { LabeledContent($0, value: $1).font(.system(size: 15)) } }
                label: { Label("手势说明", systemImage: "hand.point.up.left").font(.system(size: 17)) }
            }
            cardSection {
                VStack(alignment: .leading, spacing: 10) {
                    Text("外观").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.muted)
                    Picker("外观", selection: $store.themePreference) {
                        ForEach([(ThemePreference.system, "跟随系统"), (.dark, "深色"), (.light, "浅色")], id: \.0) { Text($1).tag($0) }
                    }
                    .pickerStyle(.segmented).onChange(of: store.themePreference) { _, _ in Haptics.tick() }
                }
                .padding(.vertical, 4)
            }
            cardSection {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("玻璃透明度").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.muted)
                        Spacer()
                        Text("\(level.name) \(level.percent)%").font(.system(size: 15, weight: .medium)).monospacedDigit().contentTransition(.numericText())
                    }
                    Slider(value: Binding(get: { Double(store.glassOpacity) }, set: { setGlass(Int($0.rounded())) }), in: 15...95, step: 1)
                    HStack {
                        ForEach(GlassLevel.presets, id: \.value) { p in
                            Button(p.name) { withAnimation(Motion.standard(reduceMotion)) { setGlass(p.value, magnet: false) } }
                                .font(.system(size: 13.5, weight: level.percent == p.value ? .semibold : .regular))
                                .foregroundStyle(level.percent == p.value ? Theme.ink : Theme.muted).frame(maxWidth: .infinity).buttonStyle(.borderless)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            Section {
                HStack(spacing: 6) {
                    Text("版本 \(appVer)" + ((store.status?.appVersion).flatMap { $0.isEmpty ? nil : " · Mac \($0)" } ?? ""))
                    Spacer()
                    if let releases = Self.releases { Link(destination: releases) { Label("发布页", systemImage: "arrow.up.right") }.foregroundStyle(Theme.ink) }
                }
                .font(.system(size: 13.5)).foregroundStyle(Theme.muted)
            }
            .listRowBackground(Color.clear)
        }
        .listStyle(.insetGrouped).scrollContentBackground(.hidden).foregroundStyle(Theme.ink)
    }

    private func cardSection<C: View>(@ViewBuilder _ content: () -> C) -> some View { Section { content() }.listRowBackground(Theme.card) }
    private func actionRow(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: icon).font(.system(size: 17)).foregroundStyle(Theme.ink).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }
    }
    private func setGlass(_ raw: Int, magnet: Bool = true) {
        var next = GlassLevel(percent: raw).percent
        if magnet, let preset = GlassLevel.presets.first(where: { abs($0.value - next) <= GlassLevel.magnet }) { next = preset.value }
        guard next != store.glassOpacity else { return }
        if GlassLevel.presets.contains(where: { $0.value == next }) { Haptics.detent() }
        else if next == GlassLevel.range.lowerBound || next == GlassLevel.range.upperBound { Haptics.boundary() }
        store.glassOpacity = next
    }
    private func remote(_ action: String, done: String) {
        Haptics.tick()
        dismiss()
        store.fire(action, toast: done)
    }
}

struct PairingSheetView: View {
    private struct Form { var scanning = false, manual = false, input = "", failure: String? }
    @EnvironmentObject private var store: CouchSwipeStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var form = Form()
    @State private var attempt: Task<Void, Never>?
    @FocusState private var inputFocused: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Image(systemName: "qrcode").font(.system(size: 54, weight: .light)).frame(width: 108, height: 108).matteCard(30).padding(.top, 44)
                Text(store.isPaired ? "重新配对" : "连接你的 Mac").font(.system(size: 26, weight: .semibold)).padding(.top, 24)
                Text("在 Mac「躺刷」窗口点右上角「配对」，用手机扫描出现的二维码").font(.system(size: 15)).foregroundStyle(Theme.muted).multilineTextAlignment(.center).padding(.top, 10).padding(.horizontal, 12)
                CapsuleButton(title: "扫码配对", systemImage: "qrcode.viewfinder", busy: store.isPairing) {
                    Haptics.tick()
                    (form.failure, inputFocused, form.scanning) = (nil, false, true)
                }
                .disabled(store.isPairing).padding(.top, 30)

                if store.isPairing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在连接 Mac…")
                    }
                    .font(.system(size: 15)).foregroundStyle(Theme.ink2).padding(.top, 16)
                } else if let failure = form.failure {
                    Label(failure, systemImage: "exclamationmark.circle").font(.system(size: 15, weight: .medium))
                        .padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading).matteCard(16, fill: Theme.fill).padding(.top, 16)
                }

                DisclosureGroup("手动粘贴配对链接", isExpanded: $form.manual) {
                    VStack(spacing: 12) {
                        TextField("粘贴配对链接或 32 位配对码", text: $form.input)
                            .font(.system(size: 16)).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).submitLabel(.go)
                            .focused($inputFocused).onSubmit { submit(form.input) }.padding(.horizontal, 18).frame(minHeight: 52).matteCard(18)
                        HStack(spacing: 12) {
                            PasteButton(payloadType: String.self) { if let s = $0.first { form.input = s.trimmingCharacters(in: .whitespacesAndNewlines) } }
                                .buttonBorderShape(.capsule).labelStyle(.titleAndIcon).tint(Theme.ink).foregroundStyle(Theme.inverse)
                            CapsuleButton(title: "连接", busy: store.isPairing) { submit(form.input) }
                                .disabled(store.isPairing || form.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.top, 12)
                }
                .font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.ink2).padding(.top, 18)
                .onChange(of: form.manual) { _, open in if !open { inputFocused = false } }
            }
            .padding(.horizontal, 24).padding(.bottom, 32).animation(Motion.standard(reduceMotion), value: form.failure).animation(Motion.standard(reduceMotion), value: store.isPairing)
        }
        .scrollDismissesKeyboard(.interactively).foregroundStyle(Theme.ink)
        .fullScreenCover(isPresented: $form.scanning) {
            QRScannerView(onScan: { raw in
                form.scanning = false
                submit(raw)
            }, onCancel: { form.scanning = false })
        }
        .onDisappear { attempt?.cancel() }
    }

    private func submit(_ raw: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        (inputFocused, form.failure) = (false, nil)
        attempt?.cancel()
        attempt = Task {
            do {
                try await store.pair(with: value)
                Haptics.confirm()
                dismiss()
            } catch RemoteError.superseded {} catch {
                Haptics.warn()
                form.failure = error.localizedDescription
            }
        }
    }
}
