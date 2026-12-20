import SwiftUI
import UIKit

struct CommentSheetView: View {
    /// The tapped photo's index doubles as the identity `fullScreenCover(item:)` needs.
    private struct Preview: Identifiable { let images: [DouyinCommentImage], id: Int }
    let onUseBigScreen: () -> Void
    @EnvironmentObject private var store: CouchSwipeStore
    @StateObject private var emoji = InlineEmojiCache()
    @State private var preview: Preview?

    var body: some View {
        let p = store.commentsPanel, size = store.commentFontSize.points
        ReaderDrawer(panel: p, title: "评论", spacing: size * 1.25,
                     insets: EdgeInsets(top: 6, leading: 20, bottom: 32, trailing: 20), onUseBigScreen: onUseBigScreen) {
            CommentRow(item: $0, fontSize: size, isReply: false, emoji: emoji) { preview = Preview(images: $0, id: $1) }
        }
        .onChange(of: p.items, initial: true) { _, items in emoji.prefetch(items) }
        .fullScreenCover(item: $preview) { PhotoLightboxView(images: $0.images, index: $0.id) }
    }
}

private struct CommentRow: View {
    let item: DouyinCommentItem, fontSize: CGFloat, isReply: Bool
    @ObservedObject var emoji: InlineEmojiCache
    let openPhoto: ([DouyinCommentImage], Int) -> Void
    @EnvironmentObject private var store: CouchSwipeStore
    private static func isMark(_ tag: String) -> Bool { ["回复过", "赞过", "很赞", "喜欢"].contains { tag.contains($0) } }

    var body: some View {
        let size: CGFloat = isReply ? 28 : 38, author = item.author ?? "", tags = item.tags ?? []
        let images = item.images ?? [], replies = item.replies ?? [], marks = tags.filter(Self.isMark)
        HStack(alignment: .top, spacing: 12) {
            FillImage(url: item.avatarUrl) { _ in
                Text(String(author.prefix(1))).font(.system(size: size * 0.42, weight: .medium)).foregroundStyle(Theme.ink2)
            }
            .frame(width: size, height: size).background(Theme.fill2).clipShape(Circle()).accessibilityHidden(true)

            VStack(alignment: .leading, spacing: fontSize * 0.4) {
                HStack(alignment: .center, spacing: 6) {
                    Text(author.isEmpty ? "抖音用户" : author).font(.system(size: max(13, fontSize * 0.76), weight: .medium)).foregroundStyle(Theme.ink2).lineLimit(1)
                    ForEach(tags.filter { !Self.isMark($0) }, id: \.self) { pill($0, dark: $0 == "作者").font(.system(size: max(11, fontSize * 0.6), weight: .semibold)) }
                    Spacer(minLength: 8)
                    if let likes = item.likes, !likes.isEmpty {
                        Label(likes, systemImage: "heart").monospacedDigit().font(.system(size: max(12, fontSize * 0.68))).foregroundStyle(Theme.muted).accessibilityLabel("\(likes) 个赞")
                    }
                }
                if !item.bodyText.isEmpty || !(item.segments ?? []).isEmpty {
                    composedText.font(.system(size: fontSize)).lineSpacing(fontSize * 0.32).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if !images.isEmpty { photosGrid(images).padding(.top, 2) }
                if !(item.meta ?? "").isEmpty || !marks.isEmpty {
                    HStack(spacing: 8) {
                        if let meta = item.meta, !meta.isEmpty { Text(meta).lineLimit(1) }
                        ForEach(marks, id: \.self) { pill($0, subtle: true) }
                    }
                    .font(.system(size: max(12, fontSize * 0.68))).foregroundStyle(Theme.muted)
                }
                if !isReply, let label = item.expandLabel, !label.isEmpty {
                    let busy = store.commentsPanel.busy == .item(item.id)
                    Button(action: Haptics.ticking { store.comments(.expand(item)) }) {
                        HStack(spacing: 6) {
                            if busy { ProgressView().controlSize(.mini) } else { Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)) }
                            Text(busy ? "正在展开…" : label)
                        }
                        .font(.system(size: max(13, fontSize * 0.72), weight: .medium)).foregroundStyle(Theme.ink2).frame(minHeight: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(PressableStyle()).disabled(busy)
                }
                if !isReply && !replies.isEmpty {
                    VStack(alignment: .leading, spacing: fontSize) {
                        ForEach(replies) { CommentRow(item: $0, fontSize: fontSize * 0.92, isReply: true, emoji: emoji, openPhoto: openPhoto) }
                    }
                    .padding(.top, 6)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func pill(_ text: String, dark: Bool = false, subtle: Bool = false) -> some View {
        Text(text).padding(.horizontal, subtle ? 8 : 7).padding(.vertical, subtle ? 3 : 2)
            .foregroundStyle(dark ? Theme.inverse : subtle ? Theme.muted : Theme.ink2)
            .background(Capsule(style: .continuous).fill(dark ? Theme.ink : subtle ? Theme.fill : Theme.fill2))
    }

    private var composedText: Text {
        let segs = item.segments ?? [], parts = segs.isEmpty ? [DouyinCommentSegment.text(item.bodyText)] : segs, glyph = fontSize * 1.2
        return parts.reduce(Text(verbatim: "")) { acc, part in
            switch part {
            case .text(let s): Text("\(acc)\(Text(verbatim: s))")
            case .emoji(let alt, let url):
                Text("\(acc)\(emoji.image(for: url, height: glyph).map { Text(Image(uiImage: $0)).baselineOffset(-glyph * 0.2) } ?? Text(verbatim: alt))")
            }
        }
    }

    @ViewBuilder private func photosGrid(_ images: [DouyinCommentImage]) -> some View {
        if images.count == 1, let first = images.first {
            let w = CGFloat(first.width ?? 1), h = CGFloat(first.height ?? 1)
            photoThumb(images, 0).aspectRatio(w > 0 && h > 0 ? min(1.5, max(0.66, w / h)) : 1, contentMode: .fit).frame(maxWidth: 230, alignment: .leading)
        } else {
            let cols = images.count == 2 || images.count == 4 ? 2 : 3
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: cols), alignment: .leading, spacing: 6) {
                ForEach(images.indices, id: \.self) { photoThumb(images, $0).aspectRatio(1, contentMode: .fit) }
            }
            .frame(maxWidth: cols == 2 ? 240 : 300, alignment: .leading)
        }
    }

    private func photoThumb(_ images: [DouyinCommentImage], _ index: Int) -> some View {
        let image = images[index], alt = image.alt ?? "", shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button { openPhoto(images, index) } label: {
            Color.clear.overlay { FillImage(url: image.url) { if $0 { Image(systemName: "photo").foregroundStyle(Theme.muted) } } }
                .background(Theme.fill).clipShape(shape).contentShape(shape)
        }
        .buttonStyle(PressableStyle(pressedScale: 0.97)).accessibilityLabel(alt.isEmpty ? "评论图片 \(index + 1)" : alt)
    }
}

@MainActor
final class InlineEmojiCache: ObservableObject {
    @Published private var originals: [String: UIImage] = [:]
    private var requested: Set<String> = []
    func prefetch(_ comments: [DouyinCommentItem]) {
        for seg in comments.flatMap({ ($0.segments ?? []) + ($0.replies ?? []).flatMap { $0.segments ?? [] } }) {
            guard case .emoji(_, let url) = seg, !requested.contains(url),
                  let parsed = URL(string: url), ["http", "https"].contains(parsed.scheme?.lowercased() ?? "") else { continue }
            requested.insert(url)
            Task { [weak self] in
                if let (data, _) = try? await URLSession.shared.data(from: parsed), let img = UIImage(data: data) { self?.originals[url] = img }
            }
        }
    }
    func image(for url: String, height: CGFloat) -> UIImage? {
        guard let orig = originals[url], let cg = orig.cgImage, cg.height > 0, height > 0 else { return nil }
        return UIImage(cgImage: cg, scale: CGFloat(cg.height) / height, orientation: orig.imageOrientation)
    }
}

struct PhotoLightboxView: View {
    let images: [DouyinCommentImage]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State var index: Int
    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var pull: CGFloat = 0
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var pan: CGSize = .zero

    var body: some View {
        let fade = 1 - min(0.7, abs(pull) / 500)
        ZStack {
            Theme.lightbox.opacity(fade).ignoresSafeArea()
            TabView(selection: $index) { ForEach(images.indices, id: \.self) { p in page(images[p], active: p == index).tag(p) } }
                .tabViewStyle(.page(indexDisplayMode: .never)).ignoresSafeArea()
                .offset(y: pull).scaleEffect(reduceMotion ? 1 : 1 - min(0.12, abs(pull) / 2400))
                .simultaneousGesture(DragGesture(minimumDistance: 12)
                    .onChanged { if pull != 0 || abs($0.translation.height) > abs($0.translation.width) { pull = $0.translation.height } }
                    .onEnded { v in
                        guard pull != 0 else { return }
                        if abs(v.translation.height) > 120 || abs(v.predictedEndTranslation.height) > 260 { dismiss() }
                        else { withAnimation(Motion.standard(reduceMotion)) { pull = 0 } }
                    }, including: scale > 1 ? .subviews : .all)
        }
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white).frame(width: 44, height: 44).background(Circle().fill(.white.opacity(0.14)))
            }
            .buttonStyle(PressableStyle(pressedScale: 0.9)).padding(.trailing, 16).padding(.top, 8).opacity(fade).accessibilityLabel("关闭图片")
        }
        .overlay(alignment: .bottom) {
            if images.count > 1 {
                Text("\(index + 1) / \(images.count)").font(.system(size: 15, weight: .medium)).monospacedDigit().foregroundStyle(.white)
                    .padding(.horizontal, 14).frame(height: 32).background(Capsule(style: .continuous).fill(.white.opacity(0.14))).padding(.bottom, 16).opacity(fade)
            }
        }
        .statusBarHidden().onChange(of: index) { _, _ in (scale, offset) = (1, .zero) }
    }

    private func page(_ image: DouyinCommentImage, active: Bool) -> some View {
        let alt = image.alt ?? ""
        return AsyncImage(url: image.url.flatMap(URL.init(string:))) { phase in
            if let loaded = phase.image { loaded.resizable().scaledToFit() }
            else if phase.error != nil { Text("图片加载失败").font(.system(size: 15)).foregroundStyle(.white.opacity(0.7)) }
            else { ProgressView().tint(.white) }
        }
        .scaleEffect(active ? min(4, max(1, scale * pinch)) : 1).offset(x: active ? offset.width + pan.width : 0, y: active ? offset.height + pan.height : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
        .gesture(MagnifyGesture().updating($pinch) { v, s, _ in s = v.magnification }.onEnded { v in
            let next = min(4, max(1, scale * v.magnification))
            if next <= 1.02 { withAnimation(Motion.standard(reduceMotion)) { (scale, offset) = (1, .zero) } } else { scale = next }
        })
        .simultaneousGesture(DragGesture().updating($pan) { v, s, _ in s = v.translation }.onEnded { v in
            offset = CGSize(width: offset.width + v.translation.width, height: offset.height + v.translation.height)
        }, including: active && scale > 1 ? .all : .subviews)
        .onTapGesture(count: 2) {
            Haptics.tick()
            withAnimation(Motion.standard(reduceMotion)) { (scale, offset) = scale > 1 ? (1, .zero) : (2.5, .zero) }
        }
        .accessibilityLabel(alt.isEmpty ? "评论图片" : alt).accessibilityAddTraits(.isImage)
    }
}

struct SeriesSheetView: View {
    @EnvironmentObject private var store: CouchSwipeStore

    var body: some View {
        let p = store.seriesPanel, live = store.status?.seriesTitle ?? ""
        ReaderDrawer(panel: p, title: !p.title.isEmpty ? p.title : (live.isEmpty ? "合集" : live), spacing: 8,
                     insets: EdgeInsets(top: 0, leading: 14, bottom: 32, trailing: 14), anchor: p.items.first(where: \.playing)?.id) {
            episodeRow($0, selecting: p.busy == .item($0.id))
        }
    }

    private func episodeRow(_ ep: DouyinSeriesEpisode, selecting: Bool) -> some View {
        let num = ep.index > 0 ? "第 \(ep.index) 集" : "本集", title = ep.title ?? "", dur = ep.duration ?? ""
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return Button(action: Haptics.ticking { store.series(.select(ep)) }) {
            HStack(alignment: .center, spacing: 14) {
                FillImage(url: ep.coverUrl) { _ in Text(ep.index > 0 ? "\(ep.index)" : "—").font(.system(size: 20, weight: .medium)).monospacedDigit().foregroundStyle(Theme.muted) }
                    .frame(width: 120, height: 75).background(Theme.fill2).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 7) {
                    Text(title.isEmpty ? num : title).font(.system(size: 17, weight: ep.playing ? .semibold : .regular)).foregroundStyle(Theme.ink).lineLimit(2).multilineTextAlignment(.leading)
                    HStack(spacing: 8) {
                        if selecting {
                            ProgressView().controlSize(.mini)
                            Text("正在切换…").foregroundStyle(Theme.ink)
                        } else {
                            if ep.playing {
                                Text("播放中").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.inverse).padding(.horizontal, 9).frame(height: 22).background(Capsule(style: .continuous).fill(Theme.ink))
                            }
                            Text(dur.isEmpty ? num : "\(num) · \(dur)").foregroundStyle(Theme.muted)
                        }
                    }
                    .font(.system(size: 14)).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(8).background(shape.fill(ep.playing ? Theme.card : .clear)).overlay(shape.strokeBorder(ep.playing ? Theme.ink : .clear, lineWidth: 1.5)).contentShape(shape)
        }
        .buttonStyle(PressableStyle(pressedScale: 0.98)).accessibilityLabel("\(num)，\(title)").accessibilityValue(ep.playing ? "播放中" : selecting ? "正在切换" : "")
    }
}

private struct FillImage<Placeholder: View>: View {
    let url: String?
    @ViewBuilder let placeholder: (Bool) -> Placeholder
    var body: some View {
        AsyncImage(url: url.flatMap(URL.init(string:))) { if let img = $0.image { img.resizable().scaledToFill() } else { placeholder($0.error != nil) } }
    }
}

private struct ReaderDrawer<Item: Equatable & Sendable & Identifiable<String>, Row: View>: View {
    let panel: PanelState<Item>, title: String, spacing: CGFloat, insets: EdgeInsets
    var onUseBigScreen: (() -> Void)?
    /// Scrolled to once per title, so a reopened series lands on the playing episode.
    var anchor: String?
    @ViewBuilder let row: (Item) -> Row
    @EnvironmentObject private var store: CouchSwipeStore
    @State private var anchoredTitle: String?

    private var isComments: Bool { onUseBigScreen != nil }
    private func refresh() { isComments ? store.comments(.refresh) : store.series(.refresh) }
    private func loadMore() { isComments ? store.comments(.more) : store.series(.more) }

    var body: some View {
        let loading = panel.busy == .loading, noun = isComments ? "评论" : "分集"
        let sizes = CommentFontSize.allCases, idx = sizes.firstIndex(of: store.commentFontSize) ?? 1
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 20, weight: .semibold)).lineLimit(1)
                    if !panel.totalText.isEmpty { Text(panel.totalText).font(.system(size: 13.5)).foregroundStyle(Theme.muted).lineLimit(1) }
                }
                Spacer(minLength: 8)
                if isComments {
                    HStack(spacing: 0) {
                        fontStep(13, "缩小字号", enabled: idx > 0) { store.commentFontSize = sizes[idx - 1] }
                        Rectangle().fill(Theme.rule).frame(width: 0.5, height: 16)
                        fontStep(19, "放大字号", enabled: idx < sizes.count - 1) { store.commentFontSize = sizes[idx + 1] }
                    }
                    .background(Capsule(style: .continuous).fill(Theme.fill))
                }
                SheetIconButton(systemName: "arrow.clockwise", label: "刷新\(noun)", busy: loading, action: Haptics.ticking(refresh))
                    .disabled(loading)
                SheetIconButton(systemName: "xmark", label: isComments ? "关闭评论" : "关闭选集",
                                action: Haptics.ticking { isComments ? store.closeComments() : store.closeSeries() })
            }
            .padding(EdgeInsets(top: 22, leading: 20, bottom: 12, trailing: 20))

            if !panel.items.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: spacing) {
                            ForEach(panel.items) { row($0).id($0.id) }
                            footer(noun)
                        }
                        .padding(insets)
                    }
                    .onChange(of: anchor, initial: true) { _, id in
                        guard let id, anchoredTitle != panel.title else { return }
                        anchoredTitle = panel.title
                        Task { @MainActor in proxy.scrollTo(id, anchor: .center) }
                    }
                }
            } else if loading {
                VStack(alignment: .leading, spacing: 26) {
                    ForEach(0..<5, id: \.self) { row in
                        HStack(alignment: .top, spacing: 12) {
                            RoundedRectangle(cornerRadius: isComments ? 19 : 12, style: .continuous).fill(Theme.fill2).frame(width: isComments ? 38 : 120, height: isComments ? 38 : 75)
                            VStack(alignment: .leading, spacing: 10) {
                                Capsule(style: .continuous).fill(Theme.fill).frame(width: 110, height: 12)
                                Capsule(style: .continuous).fill(Theme.fill).frame(maxWidth: row.isMultiple(of: 2) ? 260 : 200).frame(height: 12)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 20).padding(.top, 10).accessibilityLabel("正在加载")
            } else {
                VStack(spacing: 14) {
                    Image(systemName: isComments ? (panel.error == nil ? "text.bubble" : "exclamationmark.bubble") : "rectangle.stack")
                        .font(.system(size: 26, weight: .light)).frame(width: 68, height: 68).background(Circle().fill(Theme.fill))
                    Text(panel.error == nil ? "还没有\(noun)" : "没能读取\(noun)").font(.system(size: 19, weight: .semibold))
                    Text(panel.error ?? (isComments ? "大屏评论区为空，或还在加载" : "大屏选集还在加载")).font(.system(size: 15)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                    VStack(spacing: 10) {
                        CapsuleButton(title: isComments && panel.error == nil ? "刷新" : "重试") {
                            if isComments && panel.error != nil { reopenKeepingBigScreen { store.comments(.open) } } else { refresh() }
                        }
                        if panel.error != nil, let onUseBigScreen { CapsuleButton(title: "改用大屏触控滚屏", kind: .secondary) { reopenKeepingBigScreen(onUseBigScreen) } }
                    }
                    .padding(.top, 8)
                }
                .padding(.horizontal, 32).padding(.vertical, 24).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(Theme.ink)
    }

    @ViewBuilder private func footer(_ noun: String) -> some View {
        let more = panel.busy == .more
        if let error = panel.error {
            VStack(alignment: isComments ? .leading : .center, spacing: 10) {
                Text(error).font(.system(size: 14)).foregroundStyle(Theme.muted)
                HStack(spacing: 10) {
                    CapsuleButton(title: isComments ? "重试" : "重试加载", kind: .secondary, action: loadMore)
                    if let onUseBigScreen { CapsuleButton(title: "改用大屏触控滚屏", kind: .secondary) { reopenKeepingBigScreen(onUseBigScreen) } }
                }
            }
            .frame(maxWidth: .infinity, alignment: isComments ? .leading : .center).padding(.top, 8)
        } else {
            Button(action: loadMore) {
                HStack(spacing: 8) {
                    if more { ProgressView().controlSize(.small) }
                    Text(more ? (isComments ? "正在加载更多…" : "正在加载更多分集…") : "加载更多\(noun)")
                }
                .font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.ink2).frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle()).disabled(more).onAppear(perform: loadMore)
        }
    }

    private func fontStep(_ pts: CGFloat, _ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: Haptics.ticking(action)) {
            Text("A").font(.system(size: pts, weight: .semibold)).foregroundStyle(Theme.ink).frame(width: 38, height: 36).contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle(pressedScale: 0.9)).disabled(!enabled).accessibilityLabel(label)
    }

    private func reopenKeepingBigScreen(_ next: () -> Void) {
        Haptics.tick()
        store.closeComments(keepBigScreen: true)
        next()
    }
}
