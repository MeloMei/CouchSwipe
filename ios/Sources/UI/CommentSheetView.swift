import SwiftUI
import UIKit

/// The big-type comment reader. Long reading sits on an opaque matte drawer, never on glass.
struct CommentSheetView: View {
    let onUseBigScreen: () -> Void

    @EnvironmentObject private var store: CouchSwipeStore
    @Environment(\.palette) private var palette
    @StateObject private var emoji = InlineEmojiCache()
    @State private var lightbox: LightboxRequest?

    var body: some View {
        VStack(spacing: 0) {
            header
            content
        }
        .foregroundStyle(palette.ink)
        .onChange(of: store.comments, initial: true) { _, comments in emoji.prefetch(comments) }
        .fullScreenCover(item: $lightbox) { request in
            PhotoLightboxView(images: request.images, startIndex: request.index)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("评论")
                    .font(.system(size: 21, weight: .semibold))
                if !store.commentsTotalText.isEmpty {
                    Text(store.commentsTotalText)
                        .font(.system(size: 14))
                        .foregroundStyle(palette.muted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            FontSizeSwitch(size: Binding(
                get: { store.commentFontSize },
                set: { store.commentFontSize = $0 }
            ))
            SheetIconButton(systemName: "arrow.clockwise", label: "刷新评论", busy: store.commentsLoading) {
                Haptics.tick()
                store.refreshComments()
            }
            .disabled(store.commentsLoading)
            SheetIconButton(systemName: "xmark", label: "关闭评论") {
                Haptics.tick()
                store.closeComments()
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .padding(.bottom, 12)
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if store.comments.isEmpty {
            if store.commentsLoading {
                ReaderSkeleton(kind: .comments)
            } else if let error = store.commentsError {
                ReaderState(
                    systemName: "exclamationmark.bubble",
                    title: "没能读取评论",
                    message: error,
                    primary: ("重试", retryOpen),
                    secondary: ("改用大屏触控滚屏", useBigScreen)
                )
            } else {
                ReaderState(
                    systemName: "text.bubble",
                    title: "还没有评论",
                    message: "大屏评论区为空，或还在加载",
                    primary: ("刷新", { store.refreshComments() }),
                    secondary: nil
                )
            }
        } else {
            list
        }
    }

    private var list: some View {
        let size = store.commentFontSize.points
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: size * 1.25) {
                ForEach(store.comments) { item in
                    CommentRow(
                        item: item,
                        fontSize: size,
                        isReply: false,
                        emoji: emoji,
                        openPhoto: { images, index in lightbox = LightboxRequest(images: images, index: index) }
                    )
                }
                footer
            }
            .padding(.horizontal, 20)
            .padding(.top, 6)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.automatic)
    }

    @ViewBuilder private var footer: some View {
        if let error = store.commentsError {
            VStack(alignment: .leading, spacing: 12) {
                Text(error)
                    .font(.system(size: 14))
                    .foregroundStyle(palette.muted)
                HStack(spacing: 10) {
                    CapsuleButton(title: "重试", kind: .secondary) { store.loadMoreComments() }
                    CapsuleButton(title: "改用大屏触控滚屏", kind: .secondary, action: useBigScreen)
                }
            }
            .padding(.top, 8)
        } else {
            Button {
                store.loadMoreComments()
            } label: {
                HStack(spacing: 8) {
                    if store.commentsLoadingMore { ProgressView().controlSize(.small) }
                    Text(store.commentsLoadingMore ? "正在加载更多…" : "加载更多评论")
                }
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(palette.ink2)
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle())
            .disabled(store.commentsLoadingMore)
            .onAppear { store.loadMoreComments() }
        }
    }

    private func retryOpen() {
        Haptics.tick()
        // Reopening asks the Mac to open its comment drawer again rather than only re-reading it.
        store.closeComments(keepBigScreen: true)
        store.openComments()
    }

    private func useBigScreen() {
        Haptics.tick()
        store.closeComments(keepBigScreen: true)
        onUseBigScreen()
    }
}

struct LightboxRequest: Identifiable {
    let id = UUID()
    let images: [DouyinCommentImage]
    let index: Int
}

// MARK: - Comment row

private struct CommentRow: View {
    let item: DouyinCommentItem
    let fontSize: CGFloat
    let isReply: Bool
    @ObservedObject var emoji: InlineEmojiCache
    let openPhoto: ([DouyinCommentImage], Int) -> Void

    @EnvironmentObject private var store: CouchSwipeStore
    @Environment(\.palette) private var palette

    // Interaction marks (作者赞过, 作者回复过…) describe what happened to a comment and sit by the time;
    // identity tags (作者, 置顶, 热评) say who wrote it and sit by the name.
    private static func isInteraction(_ tag: String) -> Bool {
        ["回复过", "赞过", "很赞", "喜欢"].contains { tag.contains($0) }
    }

    var body: some View {
        let avatar: CGFloat = isReply ? 28 : 38
        HStack(alignment: .top, spacing: 12) {
            CommentAvatar(url: item.avatarUrl, name: item.author, size: avatar)
            VStack(alignment: .leading, spacing: fontSize * 0.4) {
                nameLine
                if !item.text.isEmpty || !item.segments.isEmpty {
                    InlineCommentText(segments: item.segments, fallback: item.text, fontSize: fontSize, emoji: emoji)
                        .textSelection(.enabled)
                }
                if !item.images.isEmpty {
                    CommentPhotos(images: item.images) { index in openPhoto(item.images, index) }
                        .padding(.top, 2)
                }
                metaLine
                if !isReply, let label = item.expandLabel, !label.isEmpty {
                    expandButton(label)
                }
                if !isReply && !item.replies.isEmpty {
                    VStack(alignment: .leading, spacing: fontSize) {
                        ForEach(item.replies) { reply in
                            CommentRow(item: reply, fontSize: fontSize * 0.92, isReply: true, emoji: emoji, openPhoto: openPhoto)
                        }
                    }
                    .padding(.top, 6)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var nameLine: some View {
        HStack(alignment: .center, spacing: 6) {
            Text(item.author.isEmpty ? "抖音用户" : item.author)
                .font(.system(size: max(13, fontSize * 0.76), weight: .medium))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
            ForEach(item.tags.filter { !Self.isInteraction($0) }, id: \.self) { tag in
                Text(tag)
                    .font(.system(size: max(11, fontSize * 0.6), weight: .semibold))
                    .foregroundStyle(tag == "作者" ? palette.inverse : palette.ink2)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule(style: .continuous).fill(tag == "作者" ? palette.ink : palette.fill2))
            }
            Spacer(minLength: 8)
            if !item.likes.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "heart")
                    Text(item.likes).monospacedDigit()
                }
                .font(.system(size: max(12, fontSize * 0.68)))
                .foregroundStyle(palette.muted)
                .accessibilityLabel("\(item.likes) 个赞")
            }
        }
    }

    @ViewBuilder private var metaLine: some View {
        let marks = item.tags.filter(Self.isInteraction)
        if !item.meta.isEmpty || !marks.isEmpty {
            HStack(spacing: 8) {
                if !item.meta.isEmpty {
                    Text(item.meta).lineLimit(1)
                }
                ForEach(marks, id: \.self) { mark in
                    Text(mark)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule(style: .continuous).fill(palette.fill))
                }
            }
            .font(.system(size: max(12, fontSize * 0.68)))
            .foregroundStyle(palette.muted)
        }
    }

    private func expandButton(_ label: String) -> some View {
        let busy = store.expandingCommentIDs.contains(item.id)
        return Button {
            Haptics.tick()
            store.expandReplies(for: item)
        } label: {
            HStack(spacing: 6) {
                if busy {
                    ProgressView().controlSize(.mini)
                    Text("正在展开…")
                } else {
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                    Text(label)
                }
            }
            .font(.system(size: max(13, fontSize * 0.72), weight: .medium))
            .foregroundStyle(palette.ink2)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .disabled(busy)
    }
}

private struct CommentAvatar: View {
    let url: String?
    let name: String
    let size: CGFloat
    @Environment(\.palette) private var palette

    var body: some View {
        AsyncImage(url: url.flatMap { URL(string: $0) }) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                ZStack {
                    palette.fill2
                    Text(String(name.prefix(1)))
                        .font(.system(size: size * 0.42, weight: .medium))
                        .foregroundStyle(palette.ink2)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

/// Text with Douyin's small emoji inline; an emoji that has not loaded yet reads as its alt text.
private struct InlineCommentText: View {
    let segments: [DouyinCommentSegment]
    let fallback: String
    let fontSize: CGFloat
    @ObservedObject var emoji: InlineEmojiCache
    @Environment(\.palette) private var palette

    var body: some View {
        composed
            .font(.system(size: fontSize))
            .lineSpacing(fontSize * 0.32)
            .foregroundStyle(palette.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var composed: Text {
        let parts = segments.isEmpty ? [DouyinCommentSegment.text(fallback)] : segments
        let glyph = fontSize * 1.2
        return parts.reduce(Text(verbatim: "")) { text, part in
            let piece: Text
            switch part {
            case .text(let value):
                piece = Text(verbatim: value)
            case .emoji(let alt, let url):
                if let image = emoji.image(for: url, height: glyph) {
                    piece = Text(Image(uiImage: image)).baselineOffset(-glyph * 0.2)
                } else {
                    piece = Text(verbatim: alt)
                }
            }
            return Text("\(text)\(piece)")
        }
    }
}

/// Loads emoji once per URL and keeps copies scaled to the current type size.
@MainActor
final class InlineEmojiCache: ObservableObject {
    @Published private var originals: [String: UIImage] = [:]
    private var scaled: [String: UIImage] = [:]
    private var requested: Set<String> = []

    func prefetch(_ comments: [DouyinCommentItem]) {
        for comment in comments {
            for segment in comment.segments + comment.replies.flatMap(\.segments) {
                if case .emoji(_, let url) = segment { load(url) }
            }
        }
    }

    func image(for url: String, height: CGFloat) -> UIImage? {
        guard let original = originals[url], original.size.height > 0 else { return nil }
        let key = "\(url)#\(Int(height.rounded()))"
        if let cached = scaled[key] { return cached }
        let size = CGSize(width: original.size.width * height / original.size.height, height: height)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            original.draw(in: CGRect(origin: .zero, size: size))
        }
        scaled[key] = image
        return image
    }

    private func load(_ raw: String) {
        guard !requested.contains(raw), let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return }
        requested.insert(raw)
        Task { [weak self] in
            guard let response = try? await URLSession.shared.data(from: url),
                  let image = UIImage(data: response.0) else { return }
            self?.originals[raw] = image
        }
    }
}

// MARK: - Photos

/// Photos sit under the text: one at a comfortable aspect ratio, several as a 2- or 3-column grid.
private struct CommentPhotos: View {
    let images: [DouyinCommentImage]
    let open: (Int) -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        if images.count == 1, let image = images.first {
            thumbnail(image, index: 0)
                .aspectRatio(Self.ratio(image), contentMode: .fit)
                .frame(maxWidth: 230, alignment: .leading)
        } else {
            let columns = images.count == 2 || images.count == 4 ? 2 : 3
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns),
                alignment: .leading,
                spacing: 6
            ) {
                ForEach(images.indices, id: \.self) { index in
                    thumbnail(images[index], index: index)
                        .aspectRatio(1, contentMode: .fit)
                }
            }
            .frame(maxWidth: columns == 2 ? 240 : 300, alignment: .leading)
        }
    }

    private func thumbnail(_ image: DouyinCommentImage, index: Int) -> some View {
        Button { open(index) } label: {
            Color.clear
                .overlay {
                    AsyncImage(url: URL(string: image.url)) { phase in
                        if let loaded = phase.image {
                            loaded.resizable().scaledToFill()
                        } else if phase.error != nil {
                            Image(systemName: "photo").foregroundStyle(palette.muted)
                        } else {
                            palette.fill
                        }
                    }
                }
                .background(palette.fill)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(PressableStyle(pressedScale: 0.97))
        .accessibilityLabel(image.alt.isEmpty ? "评论图片 \(index + 1)" : image.alt)
    }

    private static func ratio(_ image: DouyinCommentImage) -> CGFloat {
        guard let width = image.width, let height = image.height, width > 0, height > 0 else { return 1 }
        return min(1.5, max(0.66, CGFloat(width) / CGFloat(height)))
    }
}

// MARK: - Font size

/// Three reading sizes, stepped with a small and a large A.
private struct FontSizeSwitch: View {
    @Binding var size: CommentFontSize
    @Environment(\.palette) private var palette

    var body: some View {
        let all = CommentFontSize.allCases
        let index = all.firstIndex(of: size) ?? 1
        HStack(spacing: 0) {
            step("A", fontSize: 13, label: "缩小字号", enabled: index > 0) { size = all[index - 1] }
            Rectangle().fill(palette.rule).frame(width: 0.5, height: 16)
            step("A", fontSize: 19, label: "放大字号", enabled: index < all.count - 1) { size = all[index + 1] }
        }
        .background(Capsule(style: .continuous).fill(palette.fill))
    }

    private func step(_ title: String, fontSize: CGFloat, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tick()
            action()
        } label: {
            Text(title)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(palette.ink)
                .frame(width: 38, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle(pressedScale: 0.9))
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

// MARK: - Shared reader states

/// Static grey blocks shaped like the content, so the wait reads as progress rather than a spinner.
struct ReaderSkeleton: View {
    enum Kind { case comments, episodes }
    let kind: Kind
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            ForEach(0..<5, id: \.self) { row in
                HStack(alignment: .top, spacing: 12) {
                    if kind == .comments {
                        Circle().fill(palette.fill2).frame(width: 38, height: 38)
                    } else {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(palette.fill2)
                            .frame(width: 120, height: 75)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        bar(0.38)
                        bar(row.isMultiple(of: 2) ? 0.92 : 0.74)
                        if kind == .comments && row % 3 == 0 { bar(0.56) }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .accessibilityLabel("正在加载")
    }

    private func bar(_ share: CGFloat) -> some View {
        GeometryReader { geometry in
            Capsule(style: .continuous)
                .fill(palette.fill)
                .frame(width: geometry.size.width * share, height: 12)
        }
        .frame(height: 12)
    }
}

struct ReaderState: View {
    let systemName: String
    let title: String
    let message: String
    let primary: (String, () -> Void)
    let secondary: (String, () -> Void)?
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 24)
            ZStack {
                Circle().fill(palette.fill)
                Image(systemName: systemName).font(.system(size: 26, weight: .light))
            }
            .frame(width: 68, height: 68)
            Text(title)
                .font(.system(size: 19, weight: .semibold))
            Text(message)
                .font(.system(size: 15))
                .foregroundStyle(palette.muted)
                .multilineTextAlignment(.center)
            VStack(spacing: 10) {
                CapsuleButton(title: primary.0, action: primary.1)
                if let secondary {
                    CapsuleButton(title: secondary.0, kind: .secondary, action: secondary.1)
                }
            }
            .padding(.top, 8)
            Spacer(minLength: 24)
        }
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
