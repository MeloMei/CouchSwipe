import SwiftUI
import UIKit

enum Theme {
    private static func rgb(_ v: UInt32, _ alpha: CGFloat = 1) -> UIColor {
        UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: alpha)
    }
    private static func pair(_ dark: UInt32, _ da: CGFloat, _ light: UInt32, _ la: CGFloat) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? rgb(dark, da) : rgb(light, la) })
    }
    static let canvas = pair(0x0B0B0D, 1, 0xF3F3F5, 1), sheet = pair(0x121214, 1, 0xF7F7F9, 1), card = pair(0x1C1C1F, 1, 0xFFFFFF, 1)
    static let ink = pair(0xF2F2F4, 1, 0x111113, 1), ink2 = pair(0xF2F2F4, 0.72, 0x111113, 0.7), muted = pair(0xF2F2F4, 0.56, 0x111113, 0.58)
    static let inverse = pair(0x111113, 1, 0xFFFFFF, 1), fill = pair(0xFFFFFF, 0.08, 0x000000, 0.05), fill2 = pair(0xFFFFFF, 0.14, 0x000000, 0.09)
    static let rule = pair(0xFFFFFF, 0.1, 0x000000, 0.08), knob = pair(0xF5F5F7, 1, 0xFFFFFF, 1), switchOn = pair(0x6C6C72, 1, 0x111113, 1)
    static let glassTint = pair(0x343439, 1, 0xFFFFFF, 1), solidGlass = pair(0x232326, 1, 0xFFFFFF, 1)
    static let rimTop = pair(0xFFFFFF, 0.5, 0xFFFFFF, 0.95), rimBottom = pair(0xFFFFFF, 0.1, 0x000000, 0.06)
    static let halo = pair(0x050506, 0.32, 0xFFFFFF, 0.55), shadow = pair(0x050506, 0.45, 0x14141C, 0.16)
    static let lightLift = pair(0xFFFFFF, 0.07, 0xFFFFFF, 0.9), lightMid = pair(0xFFFFFF, 0.045, 0xFFFFFF, 0.6), lightPool = pair(0xFFFFFF, 0.13, 0x000000, 0.06)
    /// Appearance-independent: the slider arrow always sits on a light knob, and photos always open on black.
    static let knobArrow = Color(uiColor: rgb(0x111113)), lightbox = Color(uiColor: rgb(0x09090A))
}

struct GlassLevel: Equatable, Sendable {
    static let range = 15...95, magnet = 2, presets: [(name: String, value: Int)] = [("清透", 25), ("标准", 50), ("磨砂", 80)]
    let percent: Int
    init(percent: Int) { self.percent = min(Self.range.upperBound, max(Self.range.lowerBound, percent)) }
    var isClear: Bool { percent < 38 }
    var name: String { percent < 38 ? "清透" : percent < 66 ? "标准" : "磨砂" }
    var tintOpacity: Double { 0.08 + 0.84 * Double(percent - 15) / 80 }
}

private struct GlassLevelKey: EnvironmentKey { static let defaultValue = GlassLevel(percent: 50) }
extension EnvironmentValues {
    var glassLevel: GlassLevel {
        get { self[GlassLevelKey.self] }
        set { self[GlassLevelKey.self] = newValue }
    }
}

enum Motion {
    static func curve(_ d: Double) -> Animation { .timingCurve(0.22, 1, 0.36, 1, duration: d) }
    static func standard(_ rm: Bool) -> Animation { rm ? .easeInOut(duration: 0.15) : curve(0.26) }
    static func quick(_ rm: Bool) -> Animation { rm ? .easeInOut(duration: 0.12) : curve(0.16) }
    static func pop(_ rm: Bool) -> AnyTransition { rm ? .opacity : .opacity.combined(with: .scale(scale: 0.95)) }
    static func rise(_ rm: Bool, from y: CGFloat = 8) -> AnyTransition { rm ? .opacity : .opacity.combined(with: .offset(y: y)) }
}

/// Separation-tinted Liquid Glass on iOS 26 (`.glassEffect`), material fallback on iOS 17–18, and solid fill under Reduce Transparency.
struct GlassSurface<S: InsettableShape>: View {
    let shape: S
    var interactive = false, lens = false
    @Environment(\.glassLevel) private var level
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let hi = contrast == .increased
        if reduceTransparency {
            shape.fill(lens ? Theme.knob : Theme.solidGlass)
                .overlay(shape.strokeBorder(!lens && hi ? Theme.ink2 : Theme.rule, lineWidth: !lens && hi ? 1 : 0.5))
                .shadow(color: lens ? .clear : Theme.shadow, radius: 10, y: 5)
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                if lens { shape.fill(.white.opacity(0.06)).glassEffect(.clear, in: shape) }
                else {
                    shape.fill(Theme.glassTint.opacity(level.tintOpacity))
                        .glassEffect((level.isClear ? Glass.clear : .regular).interactive(interactive), in: shape)
                        .overlay(shape.strokeBorder(rim(0.6), lineWidth: hi ? 1 : 0.5))
                }
            } else { fallback(hi) }
            #else
            fallback(hi)
            #endif
        }
    }

    @ViewBuilder private func fallback(_ hi: Bool) -> some View {
        if lens {
            shape.fill(.white.opacity(0.1)).background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.95), .white.opacity(0.25), .white.opacity(0.5)], startPoint: .top, endPoint: .bottom), lineWidth: 0.75))
                .shadow(color: Theme.shadow, radius: 4, y: 2)
        } else {
            shape.fill(Theme.glassTint.opacity(level.tintOpacity)).background(level.isClear ? .ultraThinMaterial : .regularMaterial, in: shape)
                .overlay(shape.strokeBorder(rim(1), lineWidth: hi ? 1 : 0.75)).shadow(color: Theme.shadow, radius: 14, y: 7)
        }
    }

    private func rim(_ s: Double) -> LinearGradient {
        contrast == .increased
            ? LinearGradient(colors: [Theme.ink2, Theme.ink2], startPoint: .top, endPoint: .bottom)
            : LinearGradient(stops: [.init(color: Theme.rimTop.opacity(s), location: 0), .init(color: Theme.rimTop.opacity(0.06 * s), location: 0.48),
                                     .init(color: Theme.rimBottom.opacity(s), location: 1)], startPoint: .top, endPoint: .bottom)
    }
}

struct GlassCluster<Content: View>: View {
    var spacing: CGFloat = 10
    @ViewBuilder let content: Content
    var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) { GlassEffectContainer(spacing: spacing) { content } } else { content }
        #else
        content
        #endif
    }
}

struct AirBackground: View {
    var drift: CGFloat = 0
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                Theme.canvas
                glow(Theme.lightLift, w * 1.7, h * 0.28).position(x: w / 2, y: h * 0.21 + drift)
                glow(Theme.lightMid, w * 1.4, h * 0.44).position(x: w / 2, y: h * 0.48 + drift * 0.4)
                glow(Theme.lightPool, w * 1.5, h * 0.2).position(x: w / 2, y: h * 0.92)
            }
        }
        .ignoresSafeArea().allowsHitTesting(false)
    }
    private func glow(_ c: Color, _ w: CGFloat, _ h: CGFloat) -> some View {
        EllipticalGradient(colors: [c, c.opacity(0)], center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5).frame(width: w, height: h)
    }
}

struct PressableStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.96, dims = true, onPress: ((Bool) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? (dims && configuration.isPressed ? 0.82 : 1) : 0.4)
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1)
            .animation(Motion.quick(reduceMotion), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, pressed in onPress?(pressed) }
    }
}

struct SheetIconButton: View {
    let systemName, label: String
    var busy = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Group { if busy { ProgressView().controlSize(.small) } else { Image(systemName: systemName).font(.system(size: 15, weight: .semibold)) } }
                .frame(width: 36, height: 36).foregroundStyle(Theme.ink).background(Circle().fill(Theme.fill))
        }
        .buttonStyle(PressableStyle(pressedScale: 0.92)).accessibilityLabel(label)
    }
}

struct CapsuleButton: View {
    enum Kind { case primary, secondary }
    let title: String
    var systemImage: String?, kind = Kind.primary, busy = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.small).tint(kind == .primary ? Theme.inverse : Theme.ink) }
                else if let systemImage { Image(systemName: systemImage).font(.system(size: 16, weight: .semibold)) }
                Text(title).font(.system(size: 17, weight: .semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 54).foregroundStyle(kind == .primary ? Theme.inverse : Theme.ink)
            .background(Capsule(style: .continuous).fill(kind == .primary ? Theme.ink : Theme.fill)).contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(PressableStyle())
    }
}

extension View {
    func monochromeTheme(glass: Int) -> some View { environment(\.glassLevel, GlassLevel(percent: glass)).tint(Theme.ink) }
    func glassHalo() -> some View { shadow(color: Theme.halo, radius: 2, y: 0.5) }
    func glassCapsule(interactive: Bool = false) -> some View {
        background(GlassSurface(shape: Capsule(style: .continuous), interactive: interactive)).contentShape(Capsule(style: .continuous))
    }
    func matteCard(_ radius: CGFloat = 22, fill: Color = Theme.card) -> some View { background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(fill)) }
    func remoteSheet(_ detents: Set<PresentationDetent>, background: Color = Theme.sheet) -> some View {
        presentationDetents(detents).presentationDragIndicator(.visible).presentationCornerRadius(28).presentationBackground(background)
    }
}
