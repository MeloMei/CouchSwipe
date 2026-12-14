import SwiftUI
import UIKit

/// Scanning comes first; pasting a link is folded away. A failed attempt never replaces the saved pairing.
struct PairingSheetView: View {
    @EnvironmentObject private var store: CouchSwipeStore

    @Environment(\.palette) private var palette
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scanning = false
    @State private var showsManual = false
    @State private var input = ""
    @State private var failure: String?
    @State private var attempt: Task<Void, Never>?
    @FocusState private var inputFocused: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ZStack {
                    RoundedRectangle(cornerRadius: 30, style: .continuous)
                        .fill(palette.card)
                    Image(systemName: "qrcode")
                        .font(.system(size: 54, weight: .light))
                        .foregroundStyle(palette.ink)
                }
                .frame(width: 108, height: 108)
                .padding(.top, 44)

                Text(store.isPaired ? "重新配对" : "连接你的 Mac")
                    .font(.system(size: 26, weight: .semibold))
                    .padding(.top, 24)

                Text("在 Mac「躺刷」窗口点右上角「配对」，用手机扫描出现的二维码")
                    .font(.system(size: 15))
                    .foregroundStyle(palette.muted)
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)
                    .padding(.horizontal, 12)

                CapsuleButton(title: "扫码配对", systemImage: "qrcode.viewfinder", busy: store.isPairing) {
                    Haptics.tick()
                    failure = nil
                    inputFocused = false
                    scanning = true
                }
                .disabled(store.isPairing)
                .padding(.top, 30)

                statusLine
                    .padding(.top, 16)
                    .animation(Motion.standard(reduceMotion), value: failure)
                    .animation(Motion.standard(reduceMotion), value: store.isPairing)

                manualSection
                    .padding(.top, 18)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
        .foregroundStyle(palette.ink)
        .fullScreenCover(isPresented: $scanning) {
            QRScannerView(
                onScan: { raw in
                    scanning = false
                    submit(raw)
                },
                onCancel: { scanning = false }
            )
            .ignoresSafeArea()
        }
        .onDisappear { attempt?.cancel() }
    }

    @ViewBuilder private var statusLine: some View {
        if store.isPairing {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在连接 Mac…")
            }
            .font(.system(size: 15))
            .foregroundStyle(palette.ink2)
            .transition(.opacity)
        } else if let failure {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.circle")
                Text(failure).multilineTextAlignment(.leading)
            }
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(palette.fill))
            .transition(.opacity)
            .accessibilityElement(children: .combine)
        }
    }

    private var manualSection: some View {
        VStack(spacing: 12) {
            Button {
                Haptics.tick()
                withAnimation(Motion.standard(reduceMotion)) { showsManual.toggle() }
                if !showsManual { inputFocused = false }
            } label: {
                HStack(spacing: 6) {
                    Text("手动粘贴配对链接")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .rotationEffect(.degrees(showsManual ? 180 : 0))
                }
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(palette.ink2)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle())
            .accessibilityValue(showsManual ? "已展开" : "已收起")

            if showsManual {
                VStack(spacing: 12) {
                    TextField("粘贴配对链接或 32 位配对码", text: $input)
                        .font(.system(size: 16))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .focused($inputFocused)
                        .onSubmit { submit(input) }
                        .padding(.horizontal, 18)
                        .frame(minHeight: 52)
                        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(palette.card))

                    HStack(spacing: 12) {
                        PasteButton(payloadType: String.self) { strings in
                            guard let text = strings.first else { return }
                            input = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                        .buttonBorderShape(.capsule)
                        .labelStyle(.titleAndIcon)
                        // The system rejects a paste from a translucent or low-contrast button, so both colours stay opaque.
                        .tint(palette.ink)
                        .foregroundStyle(palette.inverse)

                        CapsuleButton(title: "连接", busy: store.isPairing) { submit(input) }
                            .disabled(store.isPairing || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .transition(.opacity)
            }
        }
    }

    private func submit(_ raw: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        inputFocused = false
        failure = nil
        attempt?.cancel()
        attempt = Task {
            switch await store.pair(with: value) {
            case .success:
                Haptics.confirm()
                dismiss()
            case .failure(.superseded):
                break
            case .failure(let error):
                Haptics.warn()
                failure = error.localizedDescription
            }
        }
    }
}
