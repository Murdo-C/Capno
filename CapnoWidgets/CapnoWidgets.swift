import WidgetKit
import SwiftUI
import UIKit

/// Matches `Capno/Models.swift`'s `WidgetSnapshot` with backward-compatible optional fields.
struct CapnoWidgetSnapshot: Codable, Sendable {
    var updatedAt: Date
    var fastedCO2: Double?
    var latestCO2: Double?
    var repeatMedianAbsDiffPP: Double?
    var repeatPairCount: Int
    var repeatMorningCount: Int
    var isRested: Bool
    var isRestVerified: Bool?
    var restSummary: String
    var synthesisLine: String?
    var sparklinePoints: [Double]
    var todayBreath1CO2: Double?
    var todayBreath2CO2: Double?
    var todayBreath2DeltaPP: Double?
    var todayPairCount: Int?
    var todayPairStatus: String?

    static var appGroupID: String {
        if let configured = Bundle.main.object(forInfoDictionaryKey: "CapnoAppGroupID") as? String,
           !configured.isEmpty, !configured.contains("$(")
        {
            return configured
        }
        let base = (Bundle.main.bundleIdentifier ?? "com.example.capno.widgets")
            .replacingOccurrences(of: ".widgets", with: "")
        return "group." + base
    }
    static let filename = "widget_snapshot.json"

    static func load() -> CapnoWidgetSnapshot {
        if let url = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent(filename),
           let data = try? Data(contentsOf: url)
        {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let snap = try? decoder.decode(CapnoWidgetSnapshot.self, from: data) {
                return snap
            }
        }
        return CapnoWidgetSnapshot(
            updatedAt: .now,
            fastedCO2: nil,
            latestCO2: nil,
            repeatMedianAbsDiffPP: nil,
            repeatPairCount: 0,
            repeatMorningCount: 0,
            isRested: true,
            isRestVerified: false,
            restSummary: "HR unverified",
            synthesisLine: "Take two seated morning breaths (~2 min apart).",
            sparklinePoints: [],
            todayBreath1CO2: nil,
            todayBreath2CO2: nil,
            todayBreath2DeltaPP: nil,
            todayPairCount: 0,
            todayPairStatus: "0/2 today"
        )
    }
}

private enum WidgetPalette {
    static let bg = dynamic(light: 0xEEF1F6, dark: 0x05070B)
    static let topGlow = dynamic(light: 0xDCE6F7, dark: 0x111E36)
    static let well = dynamicAlpha(light: 0x111113, lightAlpha: 0.06, dark: 0xFFFFFF, darkAlpha: 0.08)
    static let ok = dynamic(light: 0x146C43, dark: 0x4ADE80)
    static let okBg = dynamicAlpha(light: 0x146C43, lightAlpha: 0.13, dark: 0x4ADE80, darkAlpha: 0.16)
    static let warn = dynamic(light: 0x9A4300, dark: 0xFFB340)
    static let warnBg = dynamicAlpha(light: 0x9A4300, lightAlpha: 0.14, dark: 0xFFB340, darkAlpha: 0.18)
    static let ctaTint = dynamic(light: 0x0B4FBE, dark: 0x1D68E8)
    static let ink = dynamic(light: 0x111113, dark: 0xF5F6FA)
    static let ink2 = dynamic(light: 0x454752, dark: 0xB4B7C4)
    static let ink3 = dynamic(light: 0x5B5E6B, dark: 0x9599A8)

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

struct CapnoEntry: TimelineEntry {
    let date: Date
    let snapshot: CapnoWidgetSnapshot
}

struct CapnoProvider: TimelineProvider {
    func placeholder(in context: Context) -> CapnoEntry {
        CapnoEntry(date: .now, snapshot: CapnoWidgetSnapshot(
            updatedAt: .now,
            fastedCO2: 5.78,
            latestCO2: 6.23,
            repeatMedianAbsDiffPP: 0.08,
            repeatPairCount: 5,
            repeatMorningCount: 5,
            isRested: true,
            isRestVerified: true,
            restSummary: "At rest · 54 bpm",
            synthesisLine: "Fasted 7D mean 5.78% · Repeat diff 0.08 pp.",
            sparklinePoints: [5.62, 5.54, 5.78, 6.23],
            todayBreath1CO2: 6.23,
            todayBreath2CO2: nil,
            todayBreath2DeltaPP: nil,
            todayPairCount: 1,
            todayPairStatus: "1/2 today"
        ))
    }

    func getSnapshot(in context: Context, completion: @escaping (CapnoEntry) -> Void) {
        completion(CapnoEntry(date: .now, snapshot: CapnoWidgetSnapshot.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CapnoEntry>) -> Void) {
        let entry = CapnoEntry(date: .now, snapshot: CapnoWidgetSnapshot.load())
        let next = Calendar.current.date(byAdding: .minute, value: 30, to: .now) ?? .now.addingTimeInterval(1800)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

struct CapnoWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    let entry: CapnoEntry

    private var isFullColor: Bool { renderingMode == .fullColor }

    private var snap: CapnoWidgetSnapshot { entry.snapshot }

    /// Honest rest indicator: distinguishes elevated (▲), verified rested (●), and HR unverified (○).
    private var statusSymbol: String {
        if !snap.isRested { return "▲" }
        if snap.isRestVerified == false { return "○" }
        return "●"
    }

    private var statusColor: Color {
        if !snap.isRested { return WidgetPalette.warn }
        if snap.isRestVerified == false { return WidgetPalette.ink2 }
        return WidgetPalette.ok
    }

    /// Permanent non-swapping Fasted 7D mean slot (never silently falls back to Latest CO₂).
    private var fasted7DText: String {
        snap.fastedCO2.map { String(format: "%.2f%%", $0) } ?? "—"
    }

    private var repeatCompactText: String {
        guard let d = snap.repeatMedianAbsDiffPP, snap.repeatMorningCount > 0 else {
            return "0/7 mornings"
        }
        let unit = snap.repeatMorningCount == 1 ? "morning" : "mornings"
        return String(format: "%.2f pp · %d %@", d, snap.repeatMorningCount, unit)
    }

    private var ctaText: String {
        (snap.todayPairCount ?? 0) == 1 ? "Breath 2" : "Breathe"
    }

    private var pairStatusText: String {
        snap.todayPairStatus ?? ((snap.todayPairCount ?? 0) > 0 ? "\(snap.todayPairCount ?? 0)/2 today" : "0/2 today")
    }

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                smallView
            case .systemMedium:
                mediumView
            case .accessoryRectangular:
                lockScreenView
            default:
                smallView
            }
        }
        .widgetURL(URL(string: "capno://breathe"))
    }

    @ViewBuilder
    private var widgetCanvasBackground: some View {
        if isFullColor {
            ZStack {
                WidgetPalette.bg
                RadialGradient(
                    colors: [WidgetPalette.topGlow, .clear],
                    center: UnitPoint(x: 0.2, y: 0.05),
                    startRadius: 6,
                    endRadius: 200
                )
            }
        } else {
            Color.clear
        }
    }

    // MARK: - Small Home Screen Widget (Quiet Instrument)

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text("Capno")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(isFullColor ? WidgetPalette.ink2 : .secondary)
                Spacer()
                HStack(spacing: 3) {
                    Text(statusSymbol)
                        .foregroundStyle(isFullColor ? statusColor : .primary)
                    Text(pairStatusText)
                        .foregroundStyle(isFullColor ? WidgetPalette.ink2 : .secondary)
                }
                .font(.caption2.weight(.semibold).monospacedDigit())
                .lineLimit(1)
            }

            Spacer(minLength: 0)

            VStack(alignment: .leading, spacing: 2) {
                Text("Fasted 7D")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isFullColor ? WidgetPalette.ink3 : .secondary)
                Text(fasted7DText)
                    .font(.title.weight(.semibold).monospacedDigit())
                    .foregroundStyle(isFullColor ? WidgetPalette.ink : .primary)
                    .minimumScaleFactor(0.75)
                    .lineLimit(1)
                    .widgetAccentable()
                Text(repeatCompactText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(isFullColor ? WidgetPalette.ink2 : .secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            HStack {
                Text(ctaText)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(isFullColor ? Color.white : .primary)
                Spacer(minLength: 0)
                Image(systemName: "arrow.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isFullColor ? Color.white.opacity(0.9) : .primary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(isFullColor ? WidgetPalette.ctaTint : Color.primary.opacity(0.14))
            )
            .widgetAccentable()
        }
        .containerBackground(for: .widget) {
            widgetCanvasBackground
        }
    }

    // MARK: - Medium Home Screen Widget (Concentric Bento)

    private var mediumView: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Top Eyes-High header
            HStack(spacing: 6) {
                Text("Capno")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isFullColor ? WidgetPalette.ink : .primary)

                HStack(spacing: 4) {
                    Text(statusSymbol)
                        .foregroundStyle(isFullColor ? statusColor : .primary)
                    Text(snap.restSummary)
                        .foregroundStyle(isFullColor ? (snap.isRested ? WidgetPalette.ink2 : WidgetPalette.warn) : .secondary)
                        .lineLimit(1)
                }
                .font(.caption2.weight(.semibold).monospacedDigit())

                Spacer(minLength: 4)

                Text(pairStatusText)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(isFullColor ? WidgetPalette.ink2 : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule().fill(isFullColor ? WidgetPalette.well : Color.primary.opacity(0.10))
                    )
            }

            // Concentric two-well bento: Left = Today's Morning Pair, Right = Fasted 7D & Repeat diff
            HStack(spacing: 8) {
                // Well 1: Today's Morning Pair
                VStack(alignment: .leading, spacing: 4) {
                    Text("Morning Pair")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isFullColor ? WidgetPalette.ink2 : .secondary)

                    if let b1 = snap.todayBreath1CO2 {
                        if let b2 = snap.todayBreath2CO2 {
                            Text(String(format: "%.2f → %.2f%%", b1, b2))
                                .font(.headline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(isFullColor ? WidgetPalette.ink : .primary)
                                .minimumScaleFactor(0.75)
                                .lineLimit(1)
                                .widgetAccentable()
                        } else {
                            Text(String(format: "%.2f%%", b1))
                                .font(.title3.weight(.semibold).monospacedDigit())
                                .foregroundStyle(isFullColor ? WidgetPalette.ink : .primary)
                                .lineLimit(1)
                                .widgetAccentable()
                        }
                        Text(snap.todayBreath2CO2 != nil ? "Pair saved today" : "B2 (+2m) pending")
                            .font(.caption2)
                            .foregroundStyle(isFullColor ? WidgetPalette.ink2 : .secondary)
                            .lineLimit(1)
                    } else {
                        Text("—")
                            .font(.title3.weight(.semibold).monospacedDigit())
                            .foregroundStyle(isFullColor ? WidgetPalette.ink : .primary)
                        Text("Seated, fasted")
                            .font(.caption2)
                            .foregroundStyle(isFullColor ? WidgetPalette.ink3 : .secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            isFullColor
                                ? (snap.todayBreath1CO2 != nil ? WidgetPalette.okBg : WidgetPalette.well)
                                : Color.primary.opacity(0.08)
                        )
                )

                // Well 2: Permanent Fasted 7D + Repeat diff
                VStack(alignment: .leading, spacing: 4) {
                    Text("Fasted 7D")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isFullColor ? WidgetPalette.ink2 : .secondary)
                    Text(fasted7DText)
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .foregroundStyle(isFullColor ? WidgetPalette.ink : .primary)
                        .lineLimit(1)
                        .widgetAccentable()
                    Text(repeatCompactText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(isFullColor ? WidgetPalette.ink2 : .secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(isFullColor ? WidgetPalette.well : Color.primary.opacity(0.08))
                )
            }

            // Bottom action strip
            HStack(spacing: 8) {
                Text(snap.synthesisLine ?? "2 seated morning breaths (~2m apart).")
                    .font(.caption2)
                    .foregroundStyle(isFullColor ? WidgetPalette.ink2 : .secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Text(ctaText)
                    Image(systemName: "arrow.right")
                        .font(.caption2.weight(.bold))
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(isFullColor ? Color.white : .primary)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(isFullColor ? WidgetPalette.ctaTint : Color.primary.opacity(0.14))
                )
                .widgetAccentable()
            }
        }
        .containerBackground(for: .widget) {
            widgetCanvasBackground
        }
    }

    // MARK: - Lock Screen Rectangular Widget

    private var lockScreenView: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text("Capno")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(statusSymbol)
                    .font(.caption2.weight(.bold))
                Spacer(minLength: 2)
                Text(pairStatusText)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(fasted7DText)
                    .font(.headline.weight(.semibold).monospacedDigit())
                    .widgetAccentable()
                Text("Fasted 7D")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text(repeatCompactText)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .containerBackground(.clear, for: .widget)
    }
}

struct CapnoWidget: Widget {
    let kind = "CapnoWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CapnoProvider()) { entry in
            CapnoWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Capno")
        .description("Morning pair progress, Fasted 7D CO₂, typical repeat difference, and one-tap Breathe.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}

@main
struct CapnoWidgetsBundle: WidgetBundle {
    var body: some Widget {
        CapnoWidget()
        CapnoRepeatLiveActivity()
    }
}
