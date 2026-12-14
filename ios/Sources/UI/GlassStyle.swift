import SwiftUI
import UIKit

// MARK: - Achromatic palette

/// Every surface is black, white or grey; only user content (comment photos, series covers) keeps its colour.
struct Palette: Sendable {
    let canvas: Color
    let sheet: Color
    let card: Color
    let ink: Color
    let ink2: Color
    let muted: Color
    let fill: Color
    let fill2: Color
    let rule: Color
    let inverse: Color
    let knob: Color
    /// Switch track when on: the system thumb is always white, so dark mode needs a mid grey, not ink.
    let switchOn: Color
    let glassTint: Color
    let solidGlass: Color
    let rimTop: Color
    let rimBottom: Color
    let halo: Color
    let shadow: Color
    let lightLift: Color
    let lightMid: Color
    let lightPool: Color

    static let dark = Palette(
        canvas: Color(hex: 0x0B0B0D),
        sheet: Color(hex: 0x121214),
        card: Color(hex: 0x1C1C1F),
        ink: Color(hex: 0xF2F2F4),
        ink2: Color(hex: 0xF2F2F4, opacity: 0.72),
        muted: Color(hex: 0xF2F2F4, opacity: 0.56),
        fill: Color(hex: 0xFFFFFF, opacity: 0.08),
        fill2: Color(hex: 0xFFFFFF, opacity: 0.14),
        rule: Color(hex: 0xFFFFFF, opacity: 0.1),
        inverse: Color(hex: 0x111113),
        knob: Color(hex: 0xF5F5F7),
        switchOn: Color(hex: 0x6C6C72),
        glassTint: Color(hex: 0x343439),
        solidGlass: Color(hex: 0x232326),
        rimTop: Color(hex: 0xFFFFFF, opacity: 0.5),
        rimBottom: Color(hex: 0xFFFFFF, opacity: 0.1),
        halo: Color(hex: 0x050506, opacity: 0.32),
        shadow: Color(hex: 0x050506, opacity: 0.45),
        lightLift: Color(hex: 0xFFFFFF, opacity: 0.07),
        lightMid: Color(hex: 0xFFFFFF, opacity: 0.045),
        lightPool: Color(hex: 0xFFFFFF, opacity: 0.13)
    )

    static let light = Palette(
        canvas: Color(hex: 0xF3F3F5),
        sheet: Color(hex: 0xF7F7F9),
        card: Color(hex: 0xFFFFFF),
        ink: Color(hex: 0x111113),
        ink2: Color(hex: 0x111113, opacity: 0.7),
        muted: Color(hex: 0x111113, opacity: 0.58),
        fill: Color(hex: 0x000000, opacity: 0.05),
        fill2: Color(hex: 0x000000, opacity: 0.09),
        rule: Color(hex: 0x000000, opacity: 0.08),
        inverse: Color(hex: 0xFFFFFF),
        knob: Color(hex: 0xFFFFFF),
        switchOn: Color(hex: 0x111113),
        glassTint: Color(hex: 0xFFFFFF),
        solidGlass: Color(hex: 0xFFFFFF),
        rimTop: Color(hex: 0xFFFFFF, opacity: 0.95),
        rimBottom: Color(hex: 0x000000, opacity: 0.06),
        halo: Color(hex: 0xFFFFFF, opacity: 0.55),
        shadow: Color(hex: 0x14141C, opacity: 0.16),
        lightLift: Color(hex: 0xFFFFFF, opacity: 0.9),
        lightMid: Color(hex: 0xFFFFFF, opacity: 0.6),
        lightPool: Color(hex: 0x000000, opacity: 0.06)
    )
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}

extension ThemePreference {
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .dark: .dark
        case .light: .light
        }
    }
}

// MARK: - Glass level

struct GlassPreset: Identifiable, Sendable {
    let name: String
    let value: Int
    var id: Int { value }
}

/// The 15–95% user setting is the single input every glass optic derives from.
struct GlassLevel: Equatable, Sendable {
    static let range = 15...95
    static let presets = [GlassPreset(name: "清透", value: 25), GlassPreset(name: "标准", value: 50), GlassPreset(name: "磨砂", value: 80)]
    static let magnet = 2

    let percent: Int

    init(percent: Int) {
        self.percent = min(Self.range.upperBound, max(Self.range.lowerBound, percent))
    }

    var fraction: Double {
        Double(percent - Self.range.lowerBound) / Double(Self.range.upperBound - Self.range.lowerBound)
    }

    /// Below 38% the glass reads as clear; above, as the standard or frosted material.
    var isClear: Bool { percent < 38 }

    var name: String { percent < 38 ? "清透" : percent < 66 ? "标准" : "磨砂" }

    /// The separately composited monochrome layer under the glass: 15–95% maps linearly onto 8–92% opacity.
    var tintOpacity: Double { 0.08 + 0.84 * fraction }
}

// MARK: - Environment

private struct PaletteKey: EnvironmentKey {
    static let defaultValue = Palette.dark
}

private struct GlassLevelKey: EnvironmentKey {
    static let defaultValue = GlassLevel(percent: 50)
}

extension EnvironmentValues {
    var palette: Palette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }

    var glassLevel: GlassLevel {
        get { self[GlassLevelKey.self] }
        set { self[GlassLevelKey.self] = newValue }
    }
}

/// Resolves the palette from the effective colour scheme; sheets apply it again because they are separate roots.
private struct MonochromeTheme: ViewModifier {
    let glassPercent: Int
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let palette = colorScheme == .dark ? Palette.dark : Palette.light
        content
            .environment(\.palette, palette)
            .environment(\.glassLevel, GlassLevel(percent: glassPercent))
            .tint(palette.ink)
    }
}

extension View {
    func monochromeTheme(glass: Int) -> some View {
        modifier(MonochromeTheme(glassPercent: glass))
    }

    /// Text floating straight on clear glass carries a faint halo so its edges hold over bright patches.
    func glassHalo(_ palette: Palette, active: Bool = true) -> some View {
        shadow(color: active ? palette.halo : .clear, radius: 2, y: 0.5)
    }
}

// MARK: - Motion

/// Critically damped, zero-overshoot curves for a high-frequency tool; Reduce Motion keeps only soft fades.
enum Motion {
    static func curve(_ duration: Double) -> Animation {
        .timingCurve(0.22, 1, 0.36, 1, duration: duration)
    }

    static func standard(_ reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : curve(0.26)
    }

    static func quick(_ reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.12) : curve(0.16)
    }

    /// Never from zero: overlays enter from 95% scale with opacity.
    static func pop(_ reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.95))
    }

    static func rise(_ reduceMotion: Bool, from offset: CGFloat = 8) -> AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .offset(y: offset))
    }
}

// MARK: - Glass surfaces

/// Layer behind a control: a monochrome separation tint composited over native glass on iOS 26,
/// a hand-built material with a directional rim before that, and a solid fill under Reduce Transparency.
struct GlassSurface<S: InsettableShape>: View {
    let shape: S
    var interactive = false

    @Environment(\.palette) private var palette
    @Environment(\.glassLevel) private var level
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if reduceTransparency {
            shape.fill(palette.solidGlass)
                .overlay(shape.strokeBorder(contrast == .increased ? palette.ink2 : palette.rule, lineWidth: contrast == .increased ? 1 : 0.5))
                .shadow(color: palette.shadow, radius: 10, y: 5)
        } else {
            translucent
        }
    }

    @ViewBuilder private var translucent: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            shape.fill(palette.glassTint.opacity(level.tintOpacity))
                .glassEffect(Self.nativeGlass(clear: level.isClear, interactive: interactive), in: shape)
                .overlay(shape.strokeBorder(rim(strength: 0.6), lineWidth: contrast == .increased ? 1 : 0.5))
        } else {
            materialFallback
        }
        #else
        materialFallback
        #endif
    }

    private var materialFallback: some View {
        shape.fill(palette.glassTint.opacity(level.tintOpacity))
            .background(level.isClear ? .ultraThinMaterial : .regularMaterial, in: shape)
            .overlay(shape.strokeBorder(rim(strength: 1), lineWidth: contrast == .increased ? 1 : 0.75))
            .shadow(color: palette.shadow, radius: 14, y: 7)
    }

    private func rim(strength: Double) -> LinearGradient {
        if contrast == .increased {
            return LinearGradient(colors: [palette.ink2, palette.ink2], startPoint: .top, endPoint: .bottom)
        }
        return LinearGradient(
            stops: [
                .init(color: palette.rimTop.opacity(strength), location: 0),
                .init(color: palette.rimTop.opacity(0.06 * strength), location: 0.48),
                .init(color: palette.rimBottom.opacity(strength), location: 1)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private static func nativeGlass(clear: Bool, interactive: Bool) -> Glass {
        let base: Glass = clear ? .clear : .regular
        return base.interactive(interactive)
    }
    #endif
}

/// Groups neighbouring glass so iOS 26 samples and blends it as one; a plain passthrough before that.
struct GlassCluster<Content: View>: View {
    let spacing: CGFloat
    let content: Content

    init(spacing: CGFloat = 10, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// A clear lens for knobs mid-drag: transparent at rest of the glass level, so the track bends inside it.
struct GlassLens<S: InsettableShape>: View {
    let shape: S
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if reduceTransparency {
            shape.fill(palette.knob).overlay(shape.strokeBorder(palette.rule, lineWidth: 0.5))
        } else {
            lens
        }
    }

    @ViewBuilder private var lens: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            shape.fill(Color.white.opacity(0.06)).glassEffect(.clear, in: shape)
        } else {
            handBuiltLens
        }
        #else
        handBuiltLens
        #endif
    }

    private var handBuiltLens: some View {
        shape.fill(Color.white.opacity(0.1))
            .background(.ultraThinMaterial, in: shape)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.95), Color.white.opacity(0.25), Color.white.opacity(0.5)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
            )
            .shadow(color: palette.shadow, radius: 4, y: 2)
    }
}

// MARK: - Canvas

/// Night or day canvas with three achromatic bands of depth; the top band drifts slightly with a swipe.
struct AirBackground: View {
    var drift: CGFloat = 0
    @Environment(\.palette) private var palette

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            ZStack {
                palette.canvas
                glow(palette.lightLift, width: width * 1.7, height: height * 0.28)
                    .position(x: width / 2, y: height * 0.21 + drift)
                glow(palette.lightMid, width: width * 1.4, height: height * 0.44)
                    .position(x: width / 2, y: height * 0.48 + drift * 0.4)
                glow(palette.lightPool, width: width * 1.5, height: height * 0.2)
                    .position(x: width / 2, y: height * 0.92)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private func glow(_ color: Color, width: CGFloat, height: CGFloat) -> some View {
        EllipticalGradient(colors: [color, color.opacity(0)], center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5)
            .frame(width: width, height: height)
    }
}

// MARK: - Buttons

/// Every tappable surface answers a press with a slight squeeze; Reduce Motion keeps only the dim.
struct PressableStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        PressableBody(configuration: configuration, pressedScale: pressedScale)
    }
}

private struct PressableBody: View {
    let configuration: ButtonStyleConfiguration
    let pressedScale: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.4)
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1)
            .animation(Motion.quick(reduceMotion), value: configuration.isPressed)
    }
}

/// Matte round icon button used in drawer headers.
struct SheetIconButton: View {
    let systemName: String
    let label: String
    var busy = false
    let action: () -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(palette.fill)
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: systemName).font(.system(size: 15, weight: .semibold))
                }
            }
            .frame(width: 36, height: 36)
            .foregroundStyle(palette.ink)
        }
        .buttonStyle(PressableStyle(pressedScale: 0.92))
        .accessibilityLabel(label)
    }
}

/// High-contrast primary capsule and quiet secondary capsule shared by every sheet.
struct CapsuleButton: View {
    enum Kind { case primary, secondary }
    let title: String
    var systemImage: String?
    var kind = Kind.primary
    var busy = false
    let action: () -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy {
                    ProgressView().controlSize(.small).tint(kind == .primary ? palette.inverse : palette.ink)
                } else if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 16, weight: .semibold))
                }
                Text(title).font(.system(size: 17, weight: .semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 54)
            .foregroundStyle(kind == .primary ? palette.inverse : palette.ink)
            .background(Capsule(style: .continuous).fill(kind == .primary ? palette.ink : palette.fill))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(PressableStyle())
    }
}
