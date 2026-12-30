import SwiftUI

// MARK: - Horizontal Flow Band Gauge (Liquid Glass surface + Reduce Motion parity)

struct BandGaugeView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let feedback: FlowFeedback
    let phase: BreathPhase

    private var accentColor: Color {
        switch feedback.zone {
        case .inZone, .still: return Style.ok
        case .tooSoft, .leak: return Style.warn
        case .tooHard: return Style.err
        case .idle: return Style.ink
        }
    }

    private var isInTarget: Bool {
        feedback.zone == .inZone || feedback.zone == .still
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Style.s8) {
            HStack(spacing: Style.s8) {
                Text(feedback.shape)
                    .font(Style.bodySemibold)
                    .foregroundStyle(accentColor)
                Text(feedback.cue)
                    .font(Style.bodySemibold)
                    .foregroundStyle(feedback.zone == .idle ? Style.ink : accentColor)
                Spacer(minLength: 0)
            }

            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let zoneStart: CGFloat = phase == .hold ? 0 : 0.38
                let zoneWidth: CGFloat = phase == .hold ? 0.18 : 0.32
                let clamped = max(0.04, min(0.96, feedback.normalizedEffort))

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous)
                        .fill(Style.surfaceTranslucent)

                    // Target sweet-spot bracket
                    Rectangle()
                        .fill(isInTarget ? Style.okBg : Style.surfaceTranslucent)
                        .frame(width: w * zoneWidth, height: h)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(isInTarget ? Style.ok : Style.ink3).frame(width: 2)
                        }
                        .overlay(alignment: .trailing) {
                            Rectangle().fill(isInTarget ? Style.ok : Style.ink3).frame(width: 2)
                        }
                        .offset(x: w * zoneStart)

                    // Live effort needle (inset >= 8 pt so it stays clear of the 16 pt outer corner curve)
                    RoundedRectangle(cornerRadius: Style.s4, style: .continuous)
                        .fill(accentColor)
                        .frame(width: Style.s8, height: h - Style.s8)
                        .offset(x: max(8, min(w - 16, (w * clamped) - Style.s4)))
                        .animation(reduceMotion ? nil : .interactiveSpring(response: 0.14, dampingFraction: 0.82), value: clamped)
                }
            }
            .frame(height: Style.bandHeight)
            .clipShape(RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous))
            .accessibilityLabel("Breath effort gauge: \(feedback.cue)")

            HStack {
                Text(phase == .hold ? "Still" : "Too soft")
                    .font(Style.meta)
                    .foregroundStyle(Style.ink3)
                Spacer()
                if phase != .hold {
                    Text("Target zone")
                        .font(Style.metaSemibold)
                        .foregroundStyle(isInTarget ? Style.ok : Style.ink2)
                    Spacer()
                }
                Text(phase == .hold ? "Leak" : "Too hard")
                    .font(Style.meta)
                    .foregroundStyle(Style.ink3)
            }
        }
    }
}

// MARK: - Capnogram Chart (Tufte: direct labels, zero gridlines, zero gradients)

enum CapnogramMode: String, CaseIterable, Identifiable {
    case co2 = "CO₂ %"
    case vsFasted = "vs Fasted"
    case flow = "Flow"

    var id: String { rawValue }
}

struct CapnogramChart: View {
    let points: [CapnogramPoint]
    var plateauCO2: Double? = nil
    var peakCO2: Double? = nil
    var vol70Time: Double? = nil
    var vol90Time: Double? = nil
    var comparePoints: [CapnogramPoint]? = nil
    var comparePeak: Double? = nil
    var mode: CapnogramMode = .co2
    var showLabels: Bool = true
    var height: CGFloat = 152

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let padT: CGFloat = showLabels ? 20 : 6
            let padB: CGFloat = showLabels ? 20 : 4
            let plotH = max(1, h - padT - padB)

            let maxT = max(8.2, (points.map(\.t).max() ?? 8.2))
            let maxCO2 = max(8.0, (peakCO2 ?? points.map(\.co2).max() ?? 7.0) > 8.0 ? 10.0 : 8.0)
            let maxFlow = max(1600.0, Double(points.map(\.flow).max() ?? 1400))

            let xOf: (Double) -> CGFloat = { t in
                CGFloat(max(0, min(1, t / maxT))) * w
            }
            let yOf: (Double) -> CGFloat = { val in
                let maxY = mode == .flow ? maxFlow : maxCO2
                return padT + CGFloat(1.0 - max(0, min(1, val / maxY))) * plotH
            }

            ZStack(alignment: .topLeading) {
                // Subtle shaded 45k–65k fixed flow-count alveolar slice
                if mode != .flow, showLabels, let t70 = vol70Time, let t90 = vol90Time, t90 > t70 {
                    let x1 = xOf(t70)
                    let x2 = xOf(t90)
                    Rectangle()
                        .fill(Style.surfaceTranslucent)
                        .frame(width: max(8, x2 - x1), height: plotH)
                        .offset(x: x1, y: padT)
                }

                // Baseline hairline
                Path { p in
                    p.move(to: CGPoint(x: 0, y: h - padB))
                    p.addLine(to: CGPoint(x: w, y: h - padB))
                }
                .stroke(Style.line, lineWidth: 1)

                // Optional fasted baseline dashed overlay
                if mode == .vsFasted, let cmp = comparePoints, cmp.count >= 2 {
                    Path { p in
                        for (i, pt) in cmp.enumerated() {
                            let c = CGPoint(x: xOf(pt.t), y: yOf(pt.co2))
                            if i == 0 { p.move(to: c) } else { p.addLine(to: c) }
                        }
                    }
                    .stroke(Style.ink3, style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))

                    if showLabels, let cPeak = comparePeak {
                        Text(String(format: "Fasted %.2f%%", cPeak))
                            .font(Style.meta.monospacedDigit())
                            .foregroundStyle(Style.ink2)
                            .position(x: w - 48, y: min(h - padB - 10, yOf(cPeak) + 16))
                    }
                }

                // Slice reference label
                if mode != .flow, showLabels, let plat = plateauCO2 {
                    if let t70 = vol70Time, let t90 = vol90Time, t90 > t70 {
                        let midX = min(w - 64, max(64, (xOf(t70) + xOf(t90)) / 2))
                        Text(String(format: "45k–65k: %.2f%%", plat))
                            .font(Style.meta.monospacedDigit())
                            .foregroundStyle(Style.ink2)
                            .position(x: midX, y: 10)
                    } else {
                        let py = yOf(plat)
                        Path { p in
                            p.move(to: CGPoint(x: xOf(1.6), y: py))
                            p.addLine(to: CGPoint(x: xOf(6.6), y: py))
                        }
                        .stroke(Style.ink3, style: StrokeStyle(lineWidth: 1, dash: [2, 3]))

                        Text(String(format: "%.2f%% plateau", plat))
                            .font(Style.meta.monospacedDigit())
                            .foregroundStyle(Style.ink2)
                            .position(x: xOf(1.6) + 46, y: max(10, py - 10))
                    }
                }

                // Primary curve
                if points.count >= 2 {
                    Path { p in
                        for (i, pt) in points.enumerated() {
                            let val = mode == .flow ? Double(max(0, pt.flow)) : pt.co2
                            let c = CGPoint(x: xOf(pt.t), y: yOf(val))
                            if i == 0 { p.move(to: c) } else { p.addLine(to: c) }
                        }
                    }
                    .stroke(Style.ink, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

                    // Peak / live endpoint dot + direct label
                    if let highlight = (showLabels
                        ? points.max(by: { (mode == .flow ? Double($0.flow) : $0.co2) < (mode == .flow ? Double($1.flow) : $1.co2) })
                        : points.last)
                    {
                        let hVal = mode == .flow ? Double(max(0, highlight.flow)) : highlight.co2
                        let hx = xOf(highlight.t)
                        let hy = yOf(hVal)
                        Circle()
                            .fill(Style.ink)
                            .frame(width: 7, height: 7)
                            .position(x: hx, y: hy)

                        if showLabels {
                            let label = mode == .flow
                                ? "\(highlight.flow) fl"
                                : String(format: "%.2f%%", peakCO2 ?? highlight.co2)
                            Text(label)
                                .font(Style.metaSemibold.monospacedDigit())
                                .foregroundStyle(Style.ink)
                                .position(x: min(w - 28, max(28, hx - 12)), y: max(10, hy - 12))
                        }
                    }
                }

                // Minimal X axis endpoints
                if showLabels {
                    HStack {
                        Text("0 s")
                        Spacer()
                        Text("\(Int(maxT / 2)) s")
                        Spacer()
                        Text("\(Int(maxT.rounded())) s")
                    }
                    .font(Style.meta.monospacedDigit())
                    .foregroundStyle(Style.ink3)
                    .frame(width: w)
                    .offset(y: h - 16)
                }
            }
        }
        .frame(height: height)
    }
}

// MARK: - Inline Row Sparkline

struct SparklineChart: View {
    let points: [CapnogramPoint]

    var body: some View {
        Canvas { ctx, size in
            guard points.count >= 2 else { return }
            let maxT = max(8.2, points.map(\.t).max() ?? 8.2)
            var path = Path()
            for (i, pt) in points.enumerated() {
                let x = CGFloat(pt.t / maxT) * size.width
                let y = size.height - 2 - CGFloat(min(pt.co2, 8.0) / 8.0) * (size.height - 4)
                if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
                else { path.addLine(to: CGPoint(x: x, y: y)) }
            }
            ctx.stroke(path, with: .color(Style.ink), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 52, height: 22)
        .accessibilityHidden(true)
    }
}

// MARK: - Real-Timestamp Multi-Day CO₂ Trend Chart (Solid = Fasted, Hollow = Fed, Amber = Non-Rest)

struct TrendChart: View {
    let readings: [BreathReading]
    let rangeLabel: String

    var body: some View {
        let eligible = readings
            .filter { $0.isEligibleFixedWindowReading && $0.fixedFlowCO2 != nil }
            .sorted { $0.timestamp < $1.timestamp }

        if eligible.isEmpty {
            Text("No eligible 45k–65k readings in \(rangeLabel) yet")
                .font(Style.meta)
                .foregroundStyle(Style.ink3)
                .frame(maxWidth: .infinity)
                .frame(height: 88)
        } else {
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let padL: CGFloat = 12
                let padR: CGFloat = 12
                let padT: CGFloat = 22
                let padB: CGFloat = 22

                let minT = eligible.first!.timestamp
                let maxT = max(minT.addingTimeInterval(3600), eligible.last!.timestamp)
                let tSpan = max(3600, maxT.timeIntervalSince(minT))

                let vals = eligible.compactMap(\.fixedFlowCO2)
                let minV = min(4.5, floor((vals.min() ?? 5.0) * 2) / 2)
                let maxV = max(6.5, ceil((vals.max() ?? 6.2) * 2) / 2)
                let vSpan = max(1.0, maxV - minV)

                let xOf: (Date) -> CGFloat = { d in
                    if eligible.count == 1 { return w * 0.5 }
                    return padL + CGFloat(d.timeIntervalSince(minT) / tSpan) * (w - padL - padR)
                }
                let yOf: (Double) -> CGFloat = { v in
                    padT + CGFloat(1.0 - (v - minV) / vSpan) * (h - padT - padB)
                }

                let restedFasted = eligible.filter { $0.tag.isFasted && $0.rested }

                ZStack(alignment: .topLeading) {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: h - padB))
                        p.addLine(to: CGPoint(x: w, y: h - padB))
                    }
                    .stroke(Style.line, lineWidth: 1)

                    // Connecting line across rested fasted readings only
                    if restedFasted.count >= 2 {
                        Path { p in
                            for (i, r) in restedFasted.enumerated() {
                                let c = CGPoint(x: xOf(r.timestamp), y: yOf(r.fixedFlowCO2!))
                                if i == 0 { p.move(to: c) } else { p.addLine(to: c) }
                            }
                        }
                        .stroke(Style.ink, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    }

                    // Data points plotted at exact calendar timestamps
                    ForEach(eligible) { r in
                        if let v = r.fixedFlowCO2 {
                            Circle()
                                .fill(r.tag.isFasted && r.rested ? Style.ink : Style.card)
                                .frame(width: 9, height: 9)
                                .overlay(
                                    Circle().stroke(r.rested ? Style.ink : Style.warn, lineWidth: 2)
                                )
                                .position(x: xOf(r.timestamp), y: yOf(v))
                        }
                    }

                    // Direct latest rested fasted label
                    if let lastRested = restedFasted.last, let v = lastRested.fixedFlowCO2 {
                        Text(String(format: "%.2f%%", v))
                            .font(Style.metaSemibold.monospacedDigit())
                            .foregroundStyle(Style.ink)
                            .position(
                                x: min(w - 30, max(30, xOf(lastRested.timestamp) - 8)),
                                y: max(10, yOf(v) - 12)
                            )
                    }

                    // Direct callout if latest reading in range was non-rested
                    if let nonRest = eligible.last(where: { !$0.rested }), let v = nonRest.fixedFlowCO2 {
                        Text(String(format: "%.2f%% ▲", v))
                            .font(Style.metaSemibold.monospacedDigit())
                            .foregroundStyle(Style.warn)
                            .position(
                                x: min(w - 38, max(38, xOf(nonRest.timestamp) - 20)),
                                y: min(h - padB - 10, max(12, yOf(v) + 14))
                            )
                    }

                    // Honest calendar date axis
                    HStack {
                        if eligible.count == 1 {
                            Spacer()
                            Text(Calendar.current.isDateInToday(maxT) ? "Today" : (eligible.first?.shortWeekday ?? rangeLabel))
                            Spacer()
                        } else {
                            Text(eligible.first?.shortWeekday ?? rangeLabel)
                            Spacer()
                            Text(Calendar.current.isDateInToday(maxT) ? "Today" : (eligible.last?.shortWeekday ?? ""))
                        }
                    }
                    .font(Style.meta)
                    .foregroundStyle(Style.ink3)
                    .frame(width: w)
                    .offset(y: h - 16)
                }
            }
            .frame(height: 122)
        }
    }
}
