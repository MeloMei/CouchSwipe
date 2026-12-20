import SwiftUI

enum RemoteSheet: String, Identifiable {
    case comments, series, power, more, pairing
    var id: String { rawValue }
}

private struct PadPrompt: Equatable {
    enum Action: Equatable { case pair, refresh, watch, none }
    let title, subtitle, button: String, action: Action

    @MainActor static func resolve(_ store: CouchSwipeStore) -> PadPrompt? {
        guard store.isPaired else { return .init(title: "尚未配对", subtitle: "扫描 Mac「躺刷」窗口里的二维码", button: "扫码配对", action: .pair) }
        switch store.linkState {
        case .unauthorized: return .init(title: "配对已失效", subtitle: "请重新扫描 Mac 上的二维码", button: "重新配对", action: .pair)
        case .offline: return .init(title: "正在寻找你的 Mac", subtitle: "请确认 Mac 已打开「躺刷」", button: "刷新连接", action: .refresh)
        case .connecting: return nil
        case .connected: break
        }
        guard let s = store.status else { return nil }
        if store.isStarting || s.douyinOpening == true { return .init(title: "正在打开抖音", subtitle: "进入推荐流后即可盲操", button: "开刷中…", action: .none) }
        if s.douyinRunning != true { return .init(title: "抖音未运行", subtitle: "一键打开并进入推荐流", button: "一键开刷", action: .watch) }
        if s.douyinFeedState == "discover" { return .init(title: "抖音在精选页", subtitle: "切到推荐流再刷", button: "切到推荐", action: .watch) }
        if s.douyinFeedState == "other" { return .init(title: "抖音不在推荐流", subtitle: "切回推荐流再刷", button: "切回推荐", action: .watch) }
        return s.douyinFrontmost == true ? nil : .init(title: "抖音不在前台", subtitle: "切回大屏继续刷", button: "切回大屏", action: .watch)
    }
}

struct RemoteView: View {
    @EnvironmentObject private var store: CouchSwipeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var pad = TouchpadModel()
    @State private var localSheet: RemoteSheet?
    @State private var scrollsBigScreenComments = false
    @State private var offeredPairing = false

    var body: some View {
        let prompt = scrollsBigScreenComments ? nil : PadPrompt.resolve(store)
        ZStack {
            AirBackground(drift: reduceMotion ? 0 : max(-18, min(18, pad.swipeOffset * 0.12)))
            TouchpadView(pad: pad, store: store, scrollsComments: scrollsBigScreenComments)
                .ignoresSafeArea().accessibilityElement().accessibilityLabel("触控板").accessibilityHint("上滑下一条，下滑上一条，轻点暂停，双击点赞，长按两倍速")
                .accessibilityAction(named: "下一条") { store.fire("next") }.accessibilityAction(named: "上一条") { store.fire("prev") }
                .accessibilityAction(named: "播放或暂停") { pad.tap(store: store) }.accessibilityAction(named: "点赞") { pad.like(store: store) }
            VolumeRail(idleLevel: store.volume, muted: store.status?.muted == true, adjustable: store.status?.volumeAdjustable != false, drag: pad.volumeDrag).ignoresSafeArea()
            centre(prompt: prompt)
            chrome(prompt: prompt)
        }
        .animation(Motion.standard(reduceMotion), value: prompt)
        .animation(Motion.standard(reduceMotion), value: scrollsBigScreenComments)
        .animation(Motion.standard(reduceMotion), value: store.toastMessage)
        .sheet(item: activeSheet) { sheetContent($0).environmentObject(store).monochromeTheme(glass: store.glassOpacity).preferredColorScheme(store.themePreference.colorScheme) }
        .onChange(of: store.commentsOpen) { _, open in if open { scrollsBigScreenComments = false } }
        .onAppear {
            guard !offeredPairing else { return }
            offeredPairing = true
            if !store.isPaired { localSheet = .pairing }
        }
    }

    private var activeSheet: Binding<RemoteSheet?> {
        Binding(get: { store.commentsOpen ? .comments : store.seriesOpen ? .series : localSheet }) { sheet in
            if sheet == nil && store.commentsOpen { store.closeComments() }
            if sheet == nil && store.seriesOpen { store.closeSeries() }
            localSheet = sheet
        }
    }

    @ViewBuilder private func sheetContent(_ sheet: RemoteSheet) -> some View {
        switch sheet {
        case .comments: CommentSheetView { scrollsBigScreenComments = true }.remoteSheet([.large, .medium])
        case .series: SeriesSheetView().remoteSheet([.large, .medium])
        case .power: PowerSheetView().remoteSheet([.large], background: Theme.canvas)
        case .more: MoreSheetView { localSheet = .pairing }.remoteSheet([.medium, .large])
        case .pairing: PairingSheetView().remoteSheet([.large])
        }
    }

    @ViewBuilder private func centre(prompt: PadPrompt?) -> some View {
        ZStack {
            if store.speedHolding {
                HStack(spacing: 10) {
                    Image(systemName: "forward.fill").font(.system(size: 22))
                    Text("2.0×").font(.system(size: 44, weight: .light)).monospacedDigit()
                }
                .foregroundStyle(Theme.ink).padding(.horizontal, 28).padding(.vertical, 18).glassCapsule()
                .accessibilityElement(children: .combine).accessibilityLabel("两倍速播放中").transition(Motion.pop(reduceMotion))
            } else if let cue = pad.cue {
                VStack(spacing: 12) {
                    if let symbol = cue.symbol { Image(systemName: symbol).font(.system(size: 34, weight: .light)) }
                    Text(cue.text).font(.system(size: 56, weight: .thin)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                }
                .foregroundStyle(Theme.ink).glassHalo().accessibilityElement(children: .combine)
                .accessibilityAddTraits(.updatesFrequently).id(cue.id).offset(y: prompt == nil ? 0 : -150).transition(Motion.pop(reduceMotion))
            }
        }
        .allowsHitTesting(false).animation(Motion.quick(reduceMotion), value: pad.cue).animation(Motion.quick(reduceMotion), value: store.speedHolding)

        if let prompt {
            let busy = prompt.action == .none || store.isStarting
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(prompt.title).font(.system(size: 16.5, weight: .semibold)).foregroundStyle(Theme.ink)
                    Text(prompt.subtitle).font(.system(size: 13.5)).foregroundStyle(Theme.muted)
                }
                .lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 6)
                Button {
                    Haptics.tick()
                    if prompt.action == .pair { localSheet = .pairing }
                    else if prompt.action == .refresh { Task { await store.refreshStatus() } }
                    else if prompt.action == .watch { store.startWatching() }
                } label: {
                    HStack(spacing: 6) {
                        if busy { ProgressView().controlSize(.mini).tint(Theme.inverse) }
                        Text(prompt.button)
                    }
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.inverse).padding(.horizontal, 16).frame(height: 40).background(Capsule(style: .continuous).fill(Theme.ink))
                }
                .buttonStyle(PressableStyle()).disabled(busy)
            }
            .padding(EdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 10)).frame(maxWidth: 380)
            .background(GlassSurface(shape: RoundedRectangle(cornerRadius: 26, style: .continuous))).accessibilityElement(children: .contain).padding(.horizontal, 28).transition(Motion.pop(reduceMotion))
        }
    }

    private func chrome(prompt: PadPrompt?) -> some View {
        let showsSeries = prompt == nil && !scrollsBigScreenComments && store.linkState == .connected && store.status?.hasSeries == true
        return VStack(spacing: 10) {
            topBar
            if store.linkState == .connected && store.status?.accessibility == false {
                Label("请在 Mac 辅助功能中勾选「躺刷」", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 13.5, weight: .medium)).foregroundStyle(Theme.ink2).padding(.horizontal, 14).frame(height: 32)
                    .background(Capsule(style: .continuous).fill(Theme.fill)).frame(maxWidth: .infinity, alignment: .leading).transition(Motion.rise(reduceMotion, from: -6))
            }
            if scrollsBigScreenComments {
                Button(action: exitBigScreenScroll) {
                    Label("评论滚屏 · 点击返回", systemImage: "arrow.up.and.down").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.ink).padding(.horizontal, 18).frame(height: 40).glassCapsule(interactive: true)
                }
                .buttonStyle(PressableStyle()).transition(Motion.rise(reduceMotion, from: -6))
            }
            if let notice = store.toastMessage {
                HStack(spacing: 8) {
                    if notice.kind == .warning { Image(systemName: "exclamationmark.circle").font(.system(size: 15, weight: .semibold)) }
                    Text(notice.message).font(.system(size: 15, weight: .medium)).lineLimit(3)
                }
                .foregroundStyle(Theme.ink).padding(.horizontal, 18).padding(.vertical, 11).glassCapsule().allowsHitTesting(false)
                .accessibilityElement(children: .combine).accessibilityAddTraits(.isStaticText).id(notice.id).transition(Motion.rise(reduceMotion, from: -10))
            }
            Spacer(minLength: 0)
            GlassCluster(spacing: 8) {
                VStack(spacing: 12) {
                    HStack(alignment: .center, spacing: 12) {
                        Text("\(store.tonightSwipeCount) 条 · 今晚").font(.system(size: 13)).monospacedDigit().contentTransition(.numericText())
                            .foregroundStyle(Theme.muted).glassHalo().padding(.leading, 8).animation(Motion.quick(reduceMotion), value: store.tonightSwipeCount)
                        Spacer(minLength: 8)
                        if showsSeries { seriesCapsule.padding(.trailing, 28).transition(Motion.rise(reduceMotion)) }
                    }
                    .frame(minHeight: 44).animation(Motion.standard(reduceMotion), value: showsSeries)
                    ActionDock(onComment: { scrollsBigScreenComments ? exitBigScreenScroll() : store.comments(.open) }, onLike: { pad.like(store: store) }, onMore: { localSheet = .more })
                }
            }
        }
        .padding(EdgeInsets(top: 6, leading: 16, bottom: 8, trailing: 16))
    }

    private var topBar: some View {
        let host = store.status?.host ?? "", raw = host.hasSuffix(".local") ? String(host.dropLast(6)) : host, mac = raw.isEmpty ? "Mac" : raw, dark = colorScheme == .dark
        let (title, a11y) = !store.isPaired ? ("尚未配对", "尚未配对，点按配对")
            : store.linkState == .connected ? (mac, "已连接 \(mac)，点按打开收工与定时息屏")
            : store.linkState == .unauthorized ? ("需要重新配对", "配对已失效，点按重新配对") : ("正在寻找 Mac", "正在寻找 Mac，点按刷新连接")
        return GlassCluster(spacing: 8) {
            HStack(spacing: 12) {
                Button {
                    Haptics.tick()
                    if !store.isPaired || store.linkState == .unauthorized { localSheet = .pairing }
                    else if store.linkState == .connected { localSheet = .power }
                    else { Task { await store.refreshStatus() } }
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: store.linkState == .connected ? "circle.fill" : "circle").font(.system(size: 9, weight: .bold))
                            .symbolEffect(.pulse, isActive: store.linkState == .connecting && !reduceMotion)
                        Text(title).font(.system(size: 15, weight: .medium)).lineLimit(1)
                        if store.sleepDeadline != nil {
                            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                                Label(CouchSwipeStore.formatCountdown(store.sleepRemaining(at: ctx.date)), systemImage: "moon.fill").font(.system(size: 13.5)).monospacedDigit().foregroundStyle(Theme.muted)
                            }
                        }
                    }
                    .foregroundStyle(Theme.ink).padding(.horizontal, 16).frame(height: 44).glassCapsule(interactive: true)
                }
                .buttonStyle(PressableStyle()).accessibilityLabel(a11y)
                Spacer(minLength: 8)
                splitCapsule(scale: 0.9) {
                    topIcon(dark ? "sun.max" : "moon", dark ? "切换到浅色" : "切换到深色") { store.themePreference = dark ? .light : .dark }
                } right: { topIcon("power", "收工与定时息屏") { localSheet = .power } }
            }
        }
    }

    private func topIcon(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: Haptics.ticking(action)) {
            Image(systemName: icon).font(.system(size: 17)).frame(width: 48, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }

    private var seriesCapsule: some View {
        let name = store.status?.seriesTitle ?? "", title = name.isEmpty ? "合集" : name, busy = store.seriesPanel.busy == .next
        return splitCapsule {
            Button(action: Haptics.ticking { store.series(.open) }) {
                Label(title, systemImage: "rectangle.stack").lineLimit(1).padding(.leading, 16).padding(.trailing, 12).frame(maxWidth: 170, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
            .accessibilityLabel("选集：\(title)")
        } right: {
            Button(action: Haptics.ticking { store.series(.next) }) {
                HStack(spacing: 4) {
                    Text("下一集")
                    if busy { ProgressView().controlSize(.mini) } else { Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)) }
                }
                .padding(.leading, 12).padding(.trailing, 16).frame(minHeight: 44).contentShape(Rectangle())
            }
            .disabled(busy).accessibilityLabel(busy ? "正在切换下一集" : "下一集")
        }
        .font(.system(size: 14.5, weight: .medium))
    }

    private func splitCapsule<L: View, R: View>(scale: CGFloat = 0.96, @ViewBuilder left: () -> L, @ViewBuilder right: () -> R) -> some View {
        HStack(spacing: 0) {
            left()
            Rectangle().fill(Theme.rule).frame(width: 0.5, height: 20)
            right()
        }
        .buttonStyle(PressableStyle(pressedScale: scale)).foregroundStyle(Theme.ink).glassCapsule(interactive: true)
    }

    private func exitBigScreenScroll() {
        Haptics.tick()
        scrollsBigScreenComments = false
        store.fire("comments_close")
    }
}

private struct ActionDock: View {
    @EnvironmentObject private var store: CouchSwipeStore
    let onComment, onLike, onMore: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lit: Int?
    @Namespace private var highlight

    var body: some View {
        let muted = store.status?.muted == true
        let items: [(icon: String, label: String, run: () -> Void)] = [
            ("heart", "点赞", onLike), ("text.bubble", "评论", onComment), ("star", "收藏", { store.fire("favorite", toast: "已收藏") }),
            (muted ? "speaker.slash.fill" : "speaker.wave.2", muted ? "已静音，点按取消" : "静音", { store.fire("mute_toggle") }),
            ("arrow.up.left.and.arrow.down.right", "全屏", { store.fire("fullscreen", toast: "已切换全屏") }), ("ellipsis", "更多", onMore)
        ]
        HStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { i in
                Button {
                    if i > 0 { Haptics.tick() }
                    items[i].run()
                } label: {
                    Image(systemName: items[i].icon).font(.system(size: 21)).foregroundStyle(Theme.ink).frame(maxWidth: .infinity).frame(height: 52)
                        .background { if lit == i { Capsule(style: .continuous).fill(Theme.fill2).padding(.horizontal, 2).matchedGeometryEffect(id: "lit", in: highlight) } }
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle(pressedScale: 0.92, dims: false) { pressed in
                    if pressed { withAnimation(Motion.quick(reduceMotion)) { lit = i } }
                    else if lit == i { withAnimation(Motion.standard(reduceMotion).delay(0.1)) { lit = nil } }
                })
                .accessibilityLabel(items[i].label)
            }
        }
        .padding(6).glassCapsule()
    }
}
