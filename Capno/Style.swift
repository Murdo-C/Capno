import SwiftUI
import UIKit

/// Single source of truth for Capno's typography, spacing, concentric radii, and WCAG AA semantic colors.
/// Calm instrument palette with native iOS 26+ Liquid Glass surfaces and floating trays.
enum Style {
    // MARK: - Spacing (4 pt scale)
    static let s4: CGFloat = 4
    static let s8: CGFloat = 8
    static let s12: CGFloat = 12
    static let s16: CGFloat = 16
    static let s24: CGFloat = 24
    static let s32: CGFloat = 32
    static let s48: CGFloat = 48

    // MARK: - Layout
    static let gutter: CGFloat = 16
    static let touchMin: CGFloat = 44
    static let ctaHeight: CGFloat = 50
    static let bandHeight: CGFloat = 52

    // MARK: - Concentric Radii (inner = outer − inset)
    static let rSmall: CGFloat = 10
    static let rMedium: CGFloat = 16
    static let rCard: CGFloat = 26
    static let rCardIn: CGFloat = 12
    static let rBento: CGFloat = 28
    static let rBentoIn: CGFloat = 14
    static let rTray: CGFloat = 34
    static let rTrayIn: CGFloat = 18

    // MARK: - Scalable Dynamic Type Hierarchy (SF Pro)
    static let metric = Font.system(.largeTitle, design: .default, weight: .semibold).monospacedDigit()
    static let subMetric = Font.system(.title2, design: .default, weight: .semibold).monospacedDigit()
    static let title = Font.system(.title3, design: .default, weight: .semibold)
    static let body = Font.system(.subheadline, design: .default, weight: .regular)
    static let bodySemibold = Font.system(.subheadline, design: .default, weight: .semibold)
    static let meta = Font.system(.footnote, design: .default, weight: .regular)
    static let metaSemibold = Font.system(.footnote, design: .default, weight: .semibold)

    // MARK: - Verified WCAG AA Semantic Colors (Light & Dark >= 5.2:1)
    static let bg = dynamic(light: 0xEEF1F6, dark: 0x05070B)
    static let bgTopGlow = dynamic(light: 0xDCE6F7, dark: 0x111E36)
    static let bgBottomGlow = dynamic(light: 0xE6EEF8, dark: 0x0B1322)
    static let card = dynamic(light: 0xFFFFFF, dark: 0x16181E)
    static let cardBackdrop = dynamicAlpha(light: 0xFFFFFF, lightAlpha: 0.72, dark: 0x16181E, darkAlpha: 0.68)
    static let trayBackdrop = dynamicAlpha(light: 0xFFFFFF, lightAlpha: 0.78, dark: 0x1A1C24, darkAlpha: 0.80)
    static let surface = dynamic(light: 0xE8EBF2, dark: 0x242731)
    static let surfaceTranslucent = dynamicAlpha(light: 0x111113, lightAlpha: 0.06, dark: 0xFFFFFF, darkAlpha: 0.08)
    static let ink = dynamic(light: 0x111113, dark: 0xF5F6FA)
    static let ink2 = dynamic(light: 0x454752, dark: 0xB4B7C4)
    static let ink3 = dynamic(light: 0x5B5E6B, dark: 0x9599A8)
    static let line = dynamicAlpha(light: 0x111113, lightAlpha: 0.10, dark: 0xFFFFFF, darkAlpha: 0.12)
    static let tint = dynamic(light: 0x0055CC, dark: 0x60AFFF)
    static let ctaGlassTint = dynamic(light: 0x0B4FBE, dark: 0x1D68E8)
    static let tintInk = Color.white
    static let ok = dynamic(light: 0x146C43, dark: 0x4ADE80)
    static let okBg = dynamicAlpha(light: 0x146C43, lightAlpha: 0.13, dark: 0x4ADE80, darkAlpha: 0.16)
    static let warn = dynamic(light: 0x9A4300, dark: 0xFFB340)
    static let warnBg = dynamicAlpha(light: 0x9A4300, lightAlpha: 0.14, dark: 0xFFB340, darkAlpha: 0.18)
    static let err = dynamic(light: 0xB42318, dark: 0xFF6B63)
    static let errBg = dynamicAlpha(light: 0xB42318, lightAlpha: 0.14, dark: 0xFF6B63, darkAlpha: 0.18)

    // MARK: - Spring Motion Tokens
    static let springSnappy = Animation.spring(response: 0.26, dampingFraction: 0.86)
    static let springTray = Animation.spring(response: 0.34, dampingFraction: 0.88)
    static let springMorph = Animation.spring(response: 0.30, dampingFraction: 0.88)

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        dynamicAlpha(light: light, lightAlpha: 1.0, dark: dark, darkAlpha: 1.0)
    }

    private static func dynamicAlpha(light: UInt32, lightAlpha: CGFloat, dark: UInt32, darkAlpha: CGFloat) -> Color {
        Color(UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let hex = isDark ? dark : light
            let a = isDark ? darkAlpha : lightAlpha
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255.0,
                green: CGFloat((hex >> 8) & 0xFF) / 255.0,
                blue: CGFloat(hex & 0xFF) / 255.0,
                alpha: a
            )
        })
    }
}

/// Quiet atmospheric canvas so Liquid Glass cards, trays, and controls refract authentic depth.
struct CapnoCanvasBackground: View {
    var body: some View {
        ZStack {
            Style.bg
            RadialGradient(
                colors: [Style.bgTopGlow, .clear],
                center: UnitPoint(x: 0.22, y: 0.04),
                startRadius: 10,
                endRadius: 420
            )
            RadialGradient(
                colors: [Style.bgBottomGlow, .clear],
                center: UnitPoint(x: 0.82, y: 0.92),
                startRadius: 20,
                endRadius: 380
            )
        }
        .ignoresSafeArea()
    }
}

/// Immediate tactile press scale that preserves 100% text opacity (never dims below WCAG AA).
struct TactileButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.97
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1.0)
            .animation(reduceMotion ? nil : Style.springSnappy, value: configuration.isPressed)
    }
}

/// Tiered UI haptic vocabulary — one haptic owner per interaction, zero double-firing.
@MainActor
enum CapnoUIHaptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let soft = UIImpactFeedbackGenerator(style: .soft)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let selection = UISelectionFeedbackGenerator()
    private static let notify = UINotificationFeedbackGenerator()

    static func tapLight() { light.impactOccurred(intensity: 0.65) }
    static func selectTick() { selection.selectionChanged() }
    static func trayOpen() { soft.impactOccurred(intensity: 0.75) }
    static func trayStep() { light.impactOccurred(intensity: 0.55) }
    static func trayClose() { soft.impactOccurred(intensity: 0.5) }
    static func primaryCommand() { medium.impactOccurred(intensity: 0.85) }
    static func success() { notify.notificationOccurred(.success) }
    static func warning() { notify.notificationOccurred(.warning) }
}
