import SwiftUI
import UIKit

/// Full-screen photo viewer: pinch or double tap to zoom, page sideways, drag down or tap × to close.
struct PhotoLightboxView: View {
    let images: [DouyinCommentImage]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var index: Int
    @State private var zoomed = false
    @State private var pull: CGFloat = 0
    @State private var pullAxisVertical: Bool?

    private static let canvas = Color(hex: 0x09090A)

    init(images: [DouyinCommentImage], startIndex: Int) {
        self.images = images
        _index = State(initialValue: min(max(0, startIndex), max(0, images.count - 1)))
    }

    var body: some View {
        let fade = 1 - min(0.7, abs(pull) / 500)
        ZStack {
            Self.canvas.opacity(fade).ignoresSafeArea()

            TabView(selection: $index) {
                ForEach(images.indices, id: \.self) { page in
                    ZoomablePhoto(image: images[page], active: page == index) { zoomed = $0 }
                        .tag(page)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
            .offset(y: pull)
            .scaleEffect(reduceMotion ? 1 : 1 - min(0.12, abs(pull) / 2400))
            .simultaneousGesture(pullToClose, including: zoomed ? .subviews : .all)
        }
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Color.white.opacity(0.14)))
            }
            .buttonStyle(PressableStyle(pressedScale: 0.9))
            .padding(.trailing, 16)
            .padding(.top, 8)
            .opacity(fade)
            .accessibilityLabel("关闭图片")
        }
        .overlay(alignment: .bottom) {
            if images.count > 1 {
                Text("\(index + 1) / \(images.count)")
                    .font(.system(size: 15, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(Capsule(style: .continuous).fill(Color.white.opacity(0.14)))
                    .padding(.bottom, 16)
                    .opacity(fade)
            }
        }
        .statusBarHidden()
        .onChange(of: index) { _, _ in zoomed = false }
    }

    private var pullToClose: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                if pullAxisVertical == nil {
                    pullAxisVertical = abs(value.translation.height) > abs(value.translation.width)
                }
                guard pullAxisVertical == true else { return }
                pull = value.translation.height
            }
            .onEnded { value in
                defer { pullAxisVertical = nil }
                guard pullAxisVertical == true else { return }
                if abs(value.translation.height) > 120 || abs(value.predictedEndTranslation.height) > 260 {
                    dismiss()
                } else {
                    withAnimation(Motion.standard(reduceMotion)) { pull = 0 }
                }
            }
    }
}

private struct ZoomablePhoto: View {
    let image: DouyinCommentImage
    let active: Bool
    let onZoom: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scale: CGFloat = 1
    @State private var settledScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var settledOffset: CGSize = .zero

    private static let maxScale: CGFloat = 4
    private static let doubleTapScale: CGFloat = 2.5

    var body: some View {
        AsyncImage(url: URL(string: image.url)) { phase in
            switch phase {
            case .success(let loaded):
                loaded.resizable().scaledToFit()
            case .failure:
                Text("图片加载失败")
                    .font(.system(size: 15))
                    .foregroundStyle(Color.white.opacity(0.7))
            case .empty:
                ProgressView().tint(Color.white)
            @unknown default:
                ProgressView().tint(Color.white)
            }
        }
        .scaleEffect(scale)
        .offset(offset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(pinch)
        .simultaneousGesture(pan, including: scale > 1 ? .all : .subviews)
        .onTapGesture(count: 2) { toggleZoom() }
        .onChange(of: active) { _, isActive in
            if !isActive { reset(animated: false) }
        }
        .accessibilityLabel(image.alt.isEmpty ? "评论图片" : image.alt)
        .accessibilityAddTraits(.isImage)
    }

    private var pinch: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                scale = min(Self.maxScale, max(1, settledScale * value.magnification))
            }
            .onEnded { _ in
                if scale <= 1.02 {
                    reset(animated: true)
                } else {
                    settledScale = scale
                    onZoom(true)
                }
            }
    }

    private var pan: some Gesture {
        DragGesture()
            .onChanged { value in
                offset = CGSize(
                    width: settledOffset.width + value.translation.width,
                    height: settledOffset.height + value.translation.height
                )
            }
            .onEnded { _ in settledOffset = offset }
    }

    private func toggleZoom() {
        Haptics.tick()
        if scale > 1 {
            reset(animated: true)
        } else {
            withAnimation(Motion.standard(reduceMotion)) {
                scale = Self.doubleTapScale
                settledScale = Self.doubleTapScale
            }
            onZoom(true)
        }
    }

    private func reset(animated: Bool) {
        let apply = {
            scale = 1
            settledScale = 1
            offset = .zero
            settledOffset = .zero
        }
        if animated {
            withAnimation(Motion.standard(reduceMotion), apply)
        } else {
            apply()
        }
        onZoom(false)
    }
}
