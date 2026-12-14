import SwiftUI
import UIKit

enum RemoteSheet: String, Identifiable {
    case comments, series, power, more, pairing
    var id: String { rawValue }
}

/// The whole phone is a blind touchpad; glass controls float at the top and bottom edges.
struct RemoteView: View {
    @EnvironmentObject private var store: CouchSwipeStore
    @StateObject private var pad = TouchpadModel()
    @StateObject private var sleepClock = SleepClock()
    @State private var localSheet: RemoteSheet?
    @State private var scrollsBigScreenComments = false
    @State private var offeredPairing = false

    var body: some View {
        RemoteSurface(
            pad: pad,
            sleepClock: sleepClock,
            scrollsBigScreenComments: $scrollsBigScreenComments,
            present: { localSheet = $0 }
        )
        .monochromeTheme(glass: store.glassOpacity)
        .sheet(item: activeSheet) { sheet in
            sheetContent(sheet)
                .environmentObject(store)
                .monochromeTheme(glass: store.glassOpacity)
        }
        .onChange(of: store.status, initial: true) { _, status in sleepClock.sync(status) }
        .onChange(of: store.commentsOpen) { _, open in
            if open { scrollsBigScreenComments = false }
        }
        .onAppear {
            guard !offeredPairing else { return }
            offeredPairing = true
            if !store.isPaired { localSheet = .pairing }
        }
    }

    /// Comment and series drawers follow the store; dismissing one by hand also closes it on the Mac.
    private var activeSheet: Binding<RemoteSheet?> {
        Binding(
            get: {
                if store.commentsOpen { return .comments }
                if store.seriesOpen { return .series }
                return localSheet
            },
            set: { sheet in
                if sheet == nil {
                    if store.commentsOpen { store.closeComments() }
                    if store.seriesOpen { store.closeSeries() }
                }
                localSheet = sheet
            }
        )
    }

    @ViewBuilder
    private func sheetContent(_ sheet: RemoteSheet) -> some View {
        switch sheet {
        case .comments:
            CommentSheetView(onUseBigScreen: { scrollsBigScreenComments = true })
                .presentationDetents([.large, .medium])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
                .modifier(MatteSheetBackground())
        case .series:
            SeriesSheetView()
                .presentationDetents([.large, .medium])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
                .modifier(MatteSheetBackground())
        case .power:
            PowerSheetView(clock: sleepClock)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
        case .more:
            MoreSheetView(onPair: { localSheet = .pairing })
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
                .modifier(MatteSheetBackground())
        case .pairing:
            PairingSheetView()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
                .modifier(MatteSheetBackground())
        }
    }
}

/// Long-reading drawers are opaque matte, never glass.
struct MatteSheetBackground: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.presentationBackground((colorScheme == .dark ? Palette.dark : Palette.light).sheet)
    }
}

// MARK: - Surface

private struct RemoteSurface: View {
    @EnvironmentObject private var store: CouchSwipeStore
    @ObservedObject var pad: TouchpadModel
    @ObservedObject var sleepClock: SleepClock
    @Binding var scrollsBigScreenComments: Bool
    let present: (RemoteSheet) -> Void

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let prompt = scrollsBigScreenComments ? nil : PadPrompt.resolve(store)
        ZStack {
            AirBackground(drift: reduceMotion ? 0 : max(-18, min(18, pad.swipeOffset * 0.12)))

            touchpad

            VolumeRail(
                idleLevel: store.volume,
                muted: store.status?.muted == true,
                adjustable: store.status?.volumeAdjustable != false,
                drag: pad.volumeDrag
            )
            .ignoresSafeArea()

            centre(prompt: prompt)

            chrome(prompt: prompt)
        }
        .animation(Motion.standard(reduceMotion), value: prompt)
        .animation(Motion.standard(reduceMotion), value: scrollsBigScreenComments)
    }

    private var touchpad: some View {
        TouchpadGestureView(scrollsComments: scrollsBigScreenComments) { event in
            pad.handle(event, store: store)
        }
        .ignoresSafeArea()
        .accessibilityElement()
        .accessibilityLabel("触控板")
        .accessibilityHint("上滑下一条，下滑上一条，轻点暂停，双击点赞，长按两倍速")
        .accessibilityAction(named: "下一条") { store.swipeNext() }
        .accessibilityAction(named: "上一条") { store.swipePrev() }
        .accessibilityAction(named: "播放或暂停") { pad.handle(.tap, store: store) }
        .accessibilityAction(named: "点赞") { pad.like(store: store) }
    }

    @ViewBuilder
    private func centre(prompt: PadPrompt?) -> some View {
        ZStack {
            if store.speedHolding {
                SpeedLens()
                    .transition(Motion.pop(reduceMotion))
            } else if let cue = pad.cue {
                PadCueView(cue: cue)
                    .id(cue.id)
                    .offset(y: prompt == nil ? 0 : -150)
                    .transition(Motion.pop(reduceMotion))
            }
        }
        .allowsHitTesting(false)
        .animation(Motion.quick(reduceMotion), value: pad.cue)
        .animation(Motion.quick(reduceMotion), value: store.speedHolding)

        if let prompt {
            PadPromptCard(prompt: prompt, busy: store.isStarting, action: { run(prompt) })
                .padding(.horizontal, 28)
                .transition(Motion.pop(reduceMotion))
        }
    }

    private func chrome(prompt: PadPrompt?) -> some View {
        VStack(spacing: 10) {
            TopBar(
                clock: sleepClock,
                onConnection: connectionTapped,
                onPower: { present(.power) }
            )

            if store.linkState == .connected && store.status?.accessibility == false {
                AccessibilityBanner()
                    .transition(Motion.rise(reduceMotion, from: -6))
            }

            if scrollsBigScreenComments {
                Button(action: exitBigScreenScroll) {
                    Label("评论滚屏 · 点击返回", systemImage: "arrow.up.and.down")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .padding(.horizontal, 18)
                        .frame(height: 40)
                        .background(GlassSurface(shape: Capsule(style: .continuous), interactive: true))
                }
                .buttonStyle(PressableStyle())
                .transition(Motion.rise(reduceMotion, from: -6))
            }

            ZStack {
                if let notice = store.toastMessage {
                    ToastBanner(notice: notice)
                        .id(notice.id)
                        .transition(Motion.rise(reduceMotion, from: -10))
                }
            }
            .allowsHitTesting(false)
            .animation(Motion.standard(reduceMotion), value: store.toastMessage)

            Spacer(minLength: 0)

            BottomControls(
                showsSeries: prompt == nil && !scrollsBigScreenComments && store.linkState == .connected
                    && store.status?.hasSeries == true,
                onComment: commentTapped,
                onLike: { pad.like(store: store) },
                onMore: { present(.more) }
            )
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    private func connectionTapped() {
        Haptics.tick()
        if !store.isPaired || store.linkState == .unauthorized {
            present(.pairing)
        } else if store.linkState == .connected {
            present(.power)
        } else {
            Task { await store.refreshStatus() }
        }
    }

    private func commentTapped() {
        if scrollsBigScreenComments {
            exitBigScreenScroll()
        } else {
            store.openComments()
        }
    }

    private func exitBigScreenScroll() {
        Haptics.tick()
        scrollsBigScreenComments = false
        Task { await store.sendAction("comments_close") }
    }

    private func run(_ prompt: PadPrompt) {
        Haptics.tick()
        switch prompt {
        case .unpaired, .unauthorized: present(.pairing)
        case .offline: Task { await store.refreshStatus() }
        case .opening: break
        case .idle, .discover, .other, .background: store.startWatching()
        }
    }
}

// MARK: - Top bar

private struct TopBar: View {
    @EnvironmentObject private var store: CouchSwipeStore
    @ObservedObject var clock: SleepClock
    let onConnection: () -> Void
    let onPower: () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GlassCluster(spacing: 8) {
            HStack(spacing: 12) {
                connectionCapsule
                Spacer(minLength: 8)
                actionCapsule
            }
        }
    }

    private var connectionCapsule: some View {
        Button(action: onConnection) {
            HStack(spacing: 9) {
                Image(systemName: store.linkState == .connected ? "circle.fill" : "circle")
                    .font(.system(size: 9, weight: .bold))
                    .symbolEffect(.pulse, isActive: store.linkState == .connecting && !reduceMotion)
                Text(connectionTitle)
                    .font(.system(size: 15, weight: .medium))
                    .lineLimit(1)
                if clock.deadline != nil {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        HStack(spacing: 5) {
                            Image(systemName: "moon.fill").font(.system(size: 11, weight: .semibold))
                            Text(SleepClock.format(clock.remaining(at: context.date))).monospacedDigit()
                        }
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(palette.muted)
                    }
                    .transition(.opacity)
                }
            }
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 16)
            .frame(height: 44)
            .background(GlassSurface(shape: Capsule(style: .continuous), interactive: true))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel(connectionAccessibility)
    }

    private var actionCapsule: some View {
        HStack(spacing: 0) {
            Button {
                Haptics.tick()
                store.themePreference = colorScheme == .dark ? .light : .dark
            } label: {
                Image(systemName: colorScheme == .dark ? "sun.max" : "moon")
                    .font(.system(size: 17, weight: .regular))
                    .frame(width: 48, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(colorScheme == .dark ? "切换到浅色" : "切换到深色")

            Rectangle()
                .fill(palette.rule)
                .frame(width: 0.5, height: 20)

            Button {
                Haptics.tick()
                onPower()
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 17, weight: .regular))
                    .frame(width: 48, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("收工与定时息屏")
        }
        .buttonStyle(PressableStyle(pressedScale: 0.9))
        .foregroundStyle(palette.ink)
        .background(GlassSurface(shape: Capsule(style: .continuous), interactive: true))
    }

    private var connectionTitle: String {
        guard store.isPaired else { return "尚未配对" }
        switch store.linkState {
        case .connected:
            let host = store.status?.host ?? ""
            let name = host.hasSuffix(".local") ? String(host.dropLast(6)) : host
            return name.isEmpty ? "Mac" : name
        case .unauthorized: return "需要重新配对"
        case .connecting, .offline: return "正在寻找 Mac"
        }
    }

    private var connectionAccessibility: String {
        guard store.isPaired else { return "尚未配对，点按配对" }
        switch store.linkState {
        case .connected: return "已连接 \(connectionTitle)，点按打开收工与定时息屏"
        case .unauthorized: return "配对已失效，点按重新配对"
        case .connecting, .offline: return "正在寻找 Mac，点按刷新连接"
        }
    }
}

private struct AccessibilityBanner: View {
    @Environment(\.palette) private var palette

    var body: some View {
        Label("请在 Mac 辅助功能中勾选「躺刷」", systemImage: "exclamationmark.triangle")
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(palette.ink2)
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(Capsule(style: .continuous).fill(palette.fill))
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ToastBanner: View {
    let notice: ToastNotice
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            if notice.kind == .warning {
                Image(systemName: "exclamationmark.circle").font(.system(size: 15, weight: .semibold))
            }
            Text(notice.message)
                .font(.system(size: 15, weight: .medium))
                .multilineTextAlignment(.leading)
                .lineLimit(3)
        }
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .background(GlassSurface(shape: Capsule(style: .continuous)))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isStaticText)
    }
}

// MARK: - Pad prompt

/// What the centre of the pad offers when the big screen is not ready to be swiped.
enum PadPrompt: Equatable {
    case unpaired, unauthorized, offline, opening, idle, discover, other, background

    @MainActor
    static func resolve(_ store: CouchSwipeStore) -> PadPrompt? {
        guard store.isPaired else { return .unpaired }
        switch store.linkState {
        case .unauthorized: return .unauthorized
        case .offline: return .offline
        case .connecting: return nil
        case .connected: break
        }
        guard let status = store.status else { return nil }
        if store.isStarting || status.douyinOpening { return .opening }
        if !status.douyinRunning { return .idle }
        if status.douyinFeedState == "discover" { return .discover }
        if status.douyinFeedState == "other" { return .other }
        if !status.douyinFrontmost { return .background }
        return nil
    }

    var title: String {
        switch self {
        case .unpaired: "尚未配对"
        case .unauthorized: "配对已失效"
        case .offline: "正在寻找你的 Mac"
        case .opening: "正在打开抖音"
        case .idle: "抖音未运行"
        case .discover: "抖音在精选页"
        case .other: "抖音不在推荐流"
        case .background: "抖音不在前台"
        }
    }

    var subtitle: String {
        switch self {
        case .unpaired: "扫描 Mac「躺刷」窗口里的二维码"
        case .unauthorized: "请重新扫描 Mac 上的二维码"
        case .offline: "请确认 Mac 已打开「躺刷」"
        case .opening: "进入推荐流后即可盲操"
        case .idle: "一键打开并进入推荐流"
        case .discover: "切到推荐流再刷"
        case .other: "切回推荐流再刷"
        case .background: "切回大屏继续刷"
        }
    }

    var actionTitle: String {
        switch self {
        case .unpaired: "扫码配对"
        case .unauthorized: "重新配对"
        case .offline: "刷新连接"
        case .opening: "开刷中…"
        case .idle: "一键开刷"
        case .discover: "切到推荐"
        case .other: "切回推荐"
        case .background: "切回大屏"
        }
    }
}

private struct PadPromptCard: View {
    let prompt: PadPrompt
    let busy: Bool
    let action: () -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        let opening = prompt == .opening
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(prompt.title)
                    .font(.system(size: 16.5, weight: .semibold))
                    .foregroundStyle(palette.ink)
                Text(prompt.subtitle)
                    .font(.system(size: 13.5))
                    .foregroundStyle(palette.muted)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            Spacer(minLength: 6)
            Button(action: action) {
                HStack(spacing: 6) {
                    if opening || busy {
                        ProgressView().controlSize(.mini).tint(palette.inverse)
                    }
                    Text(prompt.actionTitle)
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.inverse)
                .padding(.horizontal, 16)
                .frame(height: 40)
                .background(Capsule(style: .continuous).fill(palette.ink))
            }
            .buttonStyle(PressableStyle())
            .disabled(opening || busy)
        }
        .padding(.leading, 20)
        .padding(.trailing, 10)
        .padding(.vertical, 12)
        .frame(maxWidth: 380)
        .background(GlassSurface(shape: RoundedRectangle(cornerRadius: 26, style: .continuous)))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Bottom controls

private struct BottomControls: View {
    @EnvironmentObject private var store: CouchSwipeStore
    let showsSeries: Bool
    let onComment: () -> Void
    let onLike: () -> Void
    let onMore: () -> Void
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GlassCluster(spacing: 8) {
            VStack(spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    Text("\(store.tonightSwipeCount) 条 · 今晚")
                        .font(.system(size: 13, weight: .regular))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(palette.muted)
                        .glassHalo(palette)
                        .padding(.leading, 8)
                        .animation(Motion.quick(reduceMotion), value: store.tonightSwipeCount)
                    Spacer(minLength: 8)
                    if showsSeries {
                        SeriesCapsule()
                            .padding(.trailing, 28)
                            .transition(Motion.rise(reduceMotion))
                    }
                }
                .frame(minHeight: 44)
                .animation(Motion.standard(reduceMotion), value: showsSeries)

                ActionDock(onComment: onComment, onLike: onLike, onMore: onMore)
            }
        }
    }
}

/// Two glass segments while the video belongs to a 合集: open the episode drawer, or go to the next episode.
private struct SeriesCapsule: View {
    @EnvironmentObject private var store: CouchSwipeStore
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 0) {
            Button {
                Haptics.tick()
                store.openSeries()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "rectangle.stack")
                        .font(.system(size: 14, weight: .semibold))
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.leading, 16)
                .padding(.trailing, 12)
                .frame(maxWidth: 170, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("选集：\(title)")

            Rectangle()
                .fill(palette.rule)
                .frame(width: 0.5, height: 20)

            Button {
                Haptics.tick()
                store.triggerSeriesNext()
            } label: {
                HStack(spacing: 4) {
                    Text("下一集")
                    if store.seriesNextBusy {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 16)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .disabled(store.seriesNextBusy)
            .accessibilityLabel(store.seriesNextBusy ? "正在切换下一集" : "下一集")
        }
        .buttonStyle(PressableStyle())
        .font(.system(size: 14.5, weight: .medium))
        .foregroundStyle(palette.ink)
        .background(GlassSurface(shape: Capsule(style: .continuous), interactive: true))
    }

    private var title: String {
        let name = store.status?.seriesTitle ?? ""
        return name.isEmpty ? "合集" : name
    }
}

private enum DockKey: String, CaseIterable, Identifiable {
    case like, comment, favorite, mute, fullscreen, more
    var id: String { rawValue }
}

/// Six frequent actions on one glass panel; a soft highlight slides under whichever key is pressed.
private struct ActionDock: View {
    @EnvironmentObject private var store: CouchSwipeStore
    let onComment: () -> Void
    let onLike: () -> Void
    let onMore: () -> Void

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lit: DockKey?
    @Namespace private var highlight

    var body: some View {
        HStack(spacing: 0) {
            ForEach(DockKey.allCases) { key in
                Button { trigger(key) } label: {
                    Image(systemName: symbol(for: key))
                        .font(.system(size: 21, weight: .regular))
                        .foregroundStyle(palette.ink)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background {
                            if lit == key {
                                Capsule(style: .continuous)
                                    .fill(palette.fill2)
                                    .padding(.horizontal, 2)
                                    .matchedGeometryEffect(id: "lit", in: highlight)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(DockKeyStyle { pressed in press(key, pressed) })
                .accessibilityLabel(label(for: key))
            }
        }
        .padding(6)
        .background(GlassSurface(shape: Capsule(style: .continuous)))
    }

    private func press(_ key: DockKey, _ pressed: Bool) {
        if pressed {
            withAnimation(Motion.quick(reduceMotion)) { lit = key }
        } else if lit == key {
            withAnimation(Motion.standard(reduceMotion).delay(0.1)) { lit = nil }
        }
    }

    private func trigger(_ key: DockKey) {
        // Like brings its own firmer detent with the heart cue.
        if key != .like { Haptics.tick() }
        switch key {
        case .like: onLike()
        case .comment: onComment()
        case .favorite: Task { await store.sendAction("favorite", showSuccessToast: "已收藏") }
        case .mute: store.toggleMute()
        case .fullscreen: Task { await store.sendAction("fullscreen", showSuccessToast: "已切换全屏") }
        case .more: onMore()
        }
    }

    private func symbol(for key: DockKey) -> String {
        switch key {
        case .like: "heart"
        case .comment: "text.bubble"
        case .favorite: "star"
        case .mute: store.status?.muted == true ? "speaker.slash.fill" : "speaker.wave.2"
        case .fullscreen: "arrow.up.left.and.arrow.down.right"
        case .more: "ellipsis"
        }
    }

    private func label(for key: DockKey) -> String {
        switch key {
        case .like: "点赞"
        case .comment: "评论"
        case .favorite: "收藏"
        case .mute: store.status?.muted == true ? "已静音，点按取消" : "静音"
        case .fullscreen: "全屏"
        case .more: "更多"
        }
    }
}

private struct DockKeyStyle: ButtonStyle {
    let onPress: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        DockKeyBody(configuration: configuration, onPress: onPress)
    }
}

private struct DockKeyBody: View {
    let configuration: ButtonStyleConfiguration
    let onPress: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1)
            .animation(Motion.quick(reduceMotion), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, pressed in onPress(pressed) }
    }
}
