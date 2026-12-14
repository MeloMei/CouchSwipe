import SwiftUI
import UIKit

/// The big-type episode picker, the same matte drawer as comments; opens scrolled to the playing episode.
struct SeriesSheetView: View {
    @EnvironmentObject private var store: CouchSwipeStore
    @Environment(\.palette) private var palette
    @State private var anchoredTitle: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            content
        }
        .foregroundStyle(palette.ink)
    }

    private var title: String {
        if !store.seriesTitle.isEmpty { return store.seriesTitle }
        let live = store.status?.seriesTitle ?? ""
        return live.isEmpty ? "合集" : live
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 20, weight: .semibold))
                    .lineLimit(1)
                if !store.seriesTotalText.isEmpty {
                    Text(store.seriesTotalText)
                        .font(.system(size: 14))
                        .foregroundStyle(palette.muted)
                }
            }
            Spacer(minLength: 8)
            SheetIconButton(systemName: "arrow.clockwise", label: "刷新分集", busy: store.seriesLoading) {
                Haptics.tick()
                store.refreshSeries()
            }
            .disabled(store.seriesLoading)
            SheetIconButton(systemName: "xmark", label: "关闭选集") {
                Haptics.tick()
                store.closeSeries()
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .padding(.bottom, 12)
    }

    @ViewBuilder private var content: some View {
        if store.seriesEpisodes.isEmpty {
            if store.seriesLoading {
                ReaderSkeleton(kind: .episodes)
            } else {
                ReaderState(
                    systemName: "rectangle.stack",
                    title: store.seriesError == nil ? "还没有分集" : "没能读取分集",
                    message: store.seriesError ?? "大屏选集还在加载",
                    primary: ("重试", { store.refreshSeries() }),
                    secondary: nil
                )
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(store.seriesEpisodes) { episode in
                            EpisodeRow(
                                episode: episode,
                                selecting: store.selectingEpisodeID == episode.id
                            ) {
                                Haptics.tick()
                                store.selectSeriesEpisode(episode)
                            }
                            .id(episode.id)
                        }
                        footer
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 32)
                }
                .onChange(of: store.seriesEpisodes, initial: true) { _, episodes in
                    anchor(proxy, episodes)
                }
            }
        }
    }

    /// Lands on the playing episode once per series, so later pages never yank the list back.
    private func anchor(_ proxy: ScrollViewProxy, _ episodes: [DouyinSeriesEpisode]) {
        guard anchoredTitle != store.seriesTitle, let playing = episodes.first(where: \.playing) else { return }
        anchoredTitle = store.seriesTitle
        Task { @MainActor in
            proxy.scrollTo(playing.id, anchor: .center)
        }
    }

    @ViewBuilder private var footer: some View {
        if let error = store.seriesError {
            VStack(spacing: 10) {
                Text(error)
                    .font(.system(size: 14))
                    .foregroundStyle(palette.muted)
                CapsuleButton(title: "重试加载", kind: .secondary) { store.loadMoreSeries() }
            }
            .padding(.top, 8)
        } else {
            Button {
                store.loadMoreSeries()
            } label: {
                HStack(spacing: 8) {
                    if store.seriesLoadingMore { ProgressView().controlSize(.small) }
                    Text(store.seriesLoadingMore ? "正在加载更多分集…" : "加载更多分集")
                }
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(palette.ink2)
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle())
            .disabled(store.seriesLoadingMore)
            .onAppear { store.loadMoreSeries() }
        }
    }
}

private struct EpisodeRow: View {
    let episode: DouyinSeriesEpisode
    let selecting: Bool
    let select: () -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: select) {
            HStack(alignment: .center, spacing: 14) {
                cover
                VStack(alignment: .leading, spacing: 7) {
                    Text(episode.title.isEmpty ? number : episode.title)
                        .font(.system(size: 17, weight: episode.playing ? .semibold : .regular))
                        .foregroundStyle(palette.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    meta
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(episode.playing ? palette.card : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(episode.playing ? palette.ink : Color.clear, lineWidth: 1.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        // The store ignores taps while a switch is in flight, so rows never dim mid-switch.
        .buttonStyle(PressableStyle(pressedScale: 0.98))
        .accessibilityLabel("\(number)，\(episode.title)")
        .accessibilityValue(episode.playing ? "播放中" : selecting ? "正在切换" : "")
    }

    private var number: String {
        episode.index > 0 ? "第 \(episode.index) 集" : "本集"
    }

    private var cover: some View {
        ZStack {
            palette.fill2
            Text(episode.index > 0 ? "\(episode.index)" : "—")
                .font(.system(size: 20, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(palette.muted)
            AsyncImage(url: episode.coverUrl.flatMap { URL(string: $0) }) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    Color.clear
                }
            }
        }
        .frame(width: 120, height: 75)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder private var meta: some View {
        HStack(spacing: 8) {
            if selecting {
                ProgressView().controlSize(.mini)
                Text("正在切换…").foregroundStyle(palette.ink)
            } else {
                if episode.playing {
                    Text("播放中")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.inverse)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background(Capsule(style: .continuous).fill(palette.ink))
                }
                Text(episode.duration.isEmpty ? number : "\(number) · \(episode.duration)")
                    .foregroundStyle(palette.muted)
            }
        }
        .font(.system(size: 14))
        .lineLimit(1)
    }
}
