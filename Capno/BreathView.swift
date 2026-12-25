import SwiftUI

struct BreathView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var dockNS

    let lumen: LumenManager
    let store: CapnoStore
    let health: HealthContextManager
    let simulated: Bool
    var onSaved: (() -> Void)? = nil

    @State private var engine = BreathSessionEngine()
    @State private var selectedTag: BreathTag = .fasted
    @State private var userEditedTag: Bool = false
    @State private var reviewReading: BreathReading?
    @State private var pairingSuggestion: PairingSuggestion?
    @State private var pairEnabled: Bool = true
    @State private var haptics = HapticCoach()
    @State private var simTask: Task<Void, Never>?
    @State private var repeatTimerTask: Task<Void, Never>?
    @State private var repeatStartDate: Date?
    @State private var repeatEndDate: Date?
    @State private var repeatRestRemaining: Int?
    @State private var firstBreathSummary: String?
    @State private var activeRepeatSessionID: UUID?
    @State private var activeRepeatFirstReadingID: UUID?
    @State private var activeRepeatFirstRested: Bool = false
    @State private var lastCalmInhale: Bool = true
    @State private var isSaving: Bool = false

    private static let repeatRestDurationSeconds = Int(RepeatCountdownClock.durationSeconds)

    private var stageIdentity: String {
        if repeatRestRemaining != nil { return "repeatWait" }
        if reviewReading != nil { return "review" }
        if !simulated && lumen.state != .streaming { return "connecting" }
        return "phase-\(engine.phase)"
    }

    private var stageBadgeLabel: String {
        if repeatRestRemaining != nil { return "2m Rest" }
        if reviewReading != nil { return "Review" }
        if !simulated && lumen.state != .streaming { return "Wand" }
        switch engine.phase {
        case .warmup: return "Warm"
        case .inhale: return "Inhale"
        case .hold: return "Hold"
        case .exhale: return "Exhale"
        case .review: return "Review"
        }
    }

    var body: some View {
        ZStack {
            CapnoCanvasBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: Style.s16) {
                    // Eyes-high stable header
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Live Breath")
                                .font(Style.title)
                                .foregroundStyle(Style.ink)
                            Text(simulated ? "Simulated wand" : (lumen.wandName ?? lumen.state.label))
                                .font(Style.meta)
                                .foregroundStyle(Style.ink2)
                                .lineLimit(1)
                        }

                        Spacer()

                        if reviewReading != nil {
                            Button {
                                CapnoUIHaptics.trayClose()
                                cleanupAndDismiss()
                            } label: {
                                Text("Discard")
                                    .font(Style.metaSemibold)
                                    .foregroundStyle(Style.ink)
                                    .padding(.horizontal, Style.s16)
                                    .frame(minHeight: Style.touchMin)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: .capsule)
                        } else {
                            Text(stageBadgeLabel)
                                .font(Style.metaSemibold)
                                .foregroundStyle(Style.ink)
                                .padding(.horizontal, Style.s12)
                                .padding(.vertical, 6)
                                .glassEffect(.regular, in: .capsule)
                        }
                    }
                    .padding(.top, Style.s8)

                    if repeatRestRemaining == nil && reviewReading == nil {
                        phaseStepper
                            .transition(.opacity)
                    }

                    stageCard
                }
                .padding(.horizontal, Style.gutter)
                .padding(.bottom, 108)
            }
            .scrollIndicators(.hidden)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomDock
        }
        .onAppear {
            selectedTag = health.context.suggestedTag()
            haptics.prepare()
            if !simulated, let pending = PendingRepeatSession.loadValid() {
                activeRepeatSessionID = pending.sessionID
                activeRepeatFirstReadingID = pending.firstReadingID
                activeRepeatFirstRested = pending.firstBreathRested ?? true
                firstBreathSummary = pending.firstBreathSummary
                selectedTag = BreathTag(rawValue: pending.tagRawValue) ?? selectedTag
                if RepeatCountdownClock.remainingSeconds(until: pending.endDate) <= 0 {
                    beginRepeatBreathNow()
                } else {
                    startRepeatCountdown(start: pending.startDate, end: pending.endDate)
                }
            } else {
                startCapture()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && repeatEndDate != nil {
                syncRepeatCountdownFromClock()
            }
        }
        .onDisappear {
            stopCapture()
        }
    }

    // MARK: - 4-Step Progress Strip

    private var phaseStepper: some View {
        let steps: [(BreathPhase, String)] = [
            (.warmup, "Warm"),
            (.inhale, "Inhale"),
            (.hold, "Hold"),
            (.exhale, "Exhale")
        ]
        let order: [BreathPhase] = [.warmup, .inhale, .hold, .exhale, .review]
        let activeIdx = order.firstIndex(of: engine.phase) ?? 0

        return HStack(spacing: 6) {
            ForEach(Array(steps.enumerated()), id: \.offset) { idx, item in
                let pct: Double = idx < activeIdx ? 1.0 : (idx == activeIdx ? engine.phaseProgress : 0.0)
                VStack(alignment: .leading, spacing: Style.s4) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Style.line)
                            Capsule()
                                .fill(idx == activeIdx ? Style.ink : Style.ink3)
                                .frame(width: geo.size.width * pct)
                        }
                    }
                    .frame(height: Style.s4)

                    Text(item.1)
                        .font(idx == activeIdx ? Style.metaSemibold : Style.meta)
                        .foregroundStyle(idx == activeIdx ? Style.ink : Style.ink3)
                }
            }
        }
    }

    // MARK: - Clipped Liquid Glass Stage Card (Zero Ghosting Across Phases)

    private var stageCard: some View {
        let shape = RoundedRectangle(cornerRadius: Style.rCard, style: .continuous)

        return ZStack(alignment: .topLeading) {
            stageBody
                .id(stageIdentity)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .asymmetric(
                            insertion: .opacity.combined(with: .offset(y: 10)),
                            removal: .opacity
                        )
                )
        }
        .padding(Style.s16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Style.cardBackdrop, in: shape)
        .clipShape(shape)
        .glassEffect(.regular, in: shape)
        .animation(reduceMotion ? nil : Style.springMorph, value: stageIdentity)
    }

    @ViewBuilder
    private var stageBody: some View {
        VStack(alignment: .leading, spacing: Style.s16) {
            if let remaining = repeatRestRemaining {
                repeatWaitContent(remaining: remaining)
            } else if let reading = reviewReading {
                reviewContent(reading)
            } else {
                liveContent
            }
        }
    }

    // MARK: - Live Capture + Calm Warmup Pacer

    @ViewBuilder
    private var liveContent: some View {
        if !simulated && lumen.state != .streaming {
            VStack(alignment: .leading, spacing: Style.s12) {
                Text(lumen.state.label)
                    .font(Style.title)
                    .foregroundStyle(Style.ink)
                Text("Hold the Lumen button for 2 seconds until the light turns on.")
                    .font(Style.body)
                    .foregroundStyle(Style.ink2)
            }
            .padding(.vertical, Style.s8)
        } else if engine.phase == .warmup {
            calmWarmupContent
        } else if engine.phase == .hold {
            holdContent
        } else {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: Style.s4) {
                    Text(heroHeadline)
                        .font(Style.metric)
                        .foregroundStyle(Style.ink)
                        .contentTransition(.numericText())
                    Text(heroSubtitle)
                        .font(Style.meta.monospacedDigit())
                        .foregroundStyle(Style.ink2)
                }
                Spacer()
                Text("Flow \(formattedFlow)")
                    .font(Style.metaSemibold.monospacedDigit())
                    .foregroundStyle(Style.ink3)
            }

            if engine.phase == .exhale {
                CapnogramChart(
                    points: engine.exhalePoints,
                    mode: .co2,
                    showLabels: false,
                    height: 118
                )
            }

            BandGaugeView(feedback: engine.feedback, phase: engine.phase)

            VStack(spacing: Style.s8) {
                HStack {
                    Text(progressLabel)
                        .font(Style.meta)
                        .foregroundStyle(Style.ink2)
                    Spacer()
                    Text("\(Int((engine.phaseProgress * 100).rounded()))%")
                        .font(Style.metaSemibold.monospacedDigit())
                        .foregroundStyle(Style.ink2)
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Style.surfaceTranslucent)
                        Capsule()
                            .fill(engine.feedback.zone == .inZone || engine.feedback.zone == .still ? Style.ok : Style.ink)
                            .frame(width: geo.size.width * engine.phaseProgress)
                    }
                }
                .frame(height: Style.s8)
            }
        }
    }

    private var calmWarmupContent: some View {
        VStack(alignment: .leading, spacing: Style.s16) {
            HStack {
                Text(engine.isColdStart ? "Cold start · Warming sensor" : "Warming sensor · Calm nasal breath")
                    .font(Style.metaSemibold)
                    .foregroundStyle(Style.ink2)
                Spacer()
                Text("\(Int(engine.warmupTargetSeconds.rounded())) s")
                    .font(Style.metaSemibold.monospacedDigit())
                    .foregroundStyle(Style.ink3)
            }

            Text(String(format: "%.1f s", max(0, engine.warmupTargetSeconds - engine.elapsedInPhase)))
                .font(Style.metric)
                .foregroundStyle(Style.ink)
                .contentTransition(.numericText(countsDown: true))

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous)
                        .fill(Style.surfaceTranslucent)
                    RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous)
                        .fill(Style.line)
                        .frame(width: geo.size.width * engine.calmCycleProgress)
                        .animation(reduceMotion ? nil : .linear(duration: 0.12), value: engine.calmCycleProgress)
                    Text(engine.calmCycleCue)
                        .font(Style.bodySemibold)
                        .foregroundStyle(Style.ink)
                        .padding(.horizontal, Style.s16)
                }
            }
            .frame(height: Style.bandHeight)
            .clipShape(RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous))

            TrayGroup {
                TrayKVRow(
                    key: "Rest gate",
                    value: !health.context.isRested
                        ? "▲ \(health.context.restReason)"
                        : (health.context.isRestVerified ? "● \(health.context.restReason)" : "○ HR unverified"),
                    valueColor: !health.context.isRested ? Style.warn : (health.context.isRestVerified ? Style.ok : Style.ink2)
                )
                Divider().background(Style.line)
                TrayKVRow(key: "Inhale target", value: store.learnedBreathCount >= 3 ? "Auto (\(store.learnedBreathCount) breaths)" : "Default")
                Divider().background(Style.line)
                TrayKVRow(key: "Room baseline", value: engine.latestCO2 > 0 ? String(format: "%.2f%% CO₂", engine.latestCO2) : "Zeroing…")
            }
        }
    }

    /// Clean, calm 10-second hold countdown (wand rests out of mouth; no flow gauge or leak alarms).
    private var holdContent: some View {
        let remaining = max(0, BreathSessionEngine.holdDurationSeconds - engine.elapsedInPhase)
        let gettingReady = remaining <= 2.5

        return VStack(alignment: .leading, spacing: Style.s16) {
            HStack {
                Text(gettingReady ? "Bring wand to lips · Ready to exhale" : "Hold breath · Wand can rest out")
                    .font(Style.metaSemibold)
                    .foregroundStyle(gettingReady ? Style.warn : Style.ink2)
                Spacer()
            }

            Text(String(format: "%.1f s", remaining))
                .font(Style.metric)
                .foregroundStyle(Style.ink)
                .contentTransition(.numericText(countsDown: true))

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous)
                        .fill(Style.surfaceTranslucent)
                    RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous)
                        .fill(gettingReady ? Style.warnBg : Style.okBg)
                        .frame(width: geo.size.width * engine.phaseProgress)
                        .animation(reduceMotion ? nil : .linear(duration: 0.12), value: engine.phaseProgress)
                    HStack(spacing: Style.s8) {
                        Text("●")
                            .font(Style.bodySemibold)
                            .foregroundStyle(gettingReady ? Style.warn : Style.ok)
                        Text(gettingReady ? "Wand to lips · Exhale at 0" : "Holding · Relax shoulders")
                            .font(Style.bodySemibold)
                            .foregroundStyle(Style.ink)
                    }
                    .padding(.horizontal, Style.s16)
                }
            }
            .frame(height: Style.bandHeight)
            .clipShape(RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous))

            TrayGroup {
                TrayKVRow(key: "Inhale captured", value: String(format: "%.1f s", engine.inhaleDuration))
                Divider().background(Style.line)
                TrayKVRow(key: "Next", value: "Steady exhale until empty")
            }
        }
    }

    // MARK: - 2-Minute Seated Repeat Wait

    private func repeatWaitContent(remaining: Int) -> some View {
        let mins = remaining / 60
        let secs = remaining % 60
        let progress: Double = {
            if let s = repeatStartDate, let e = repeatEndDate {
                return RepeatCountdownClock.progress(start: s, end: e)
            }
            let elapsed = Double(Self.repeatRestDurationSeconds - remaining)
            return max(0, min(1, elapsed / Double(Self.repeatRestDurationSeconds)))
        }()

        return VStack(alignment: .leading, spacing: Style.s16) {
            HStack {
                Text("Seated rest · Live Activity active")
                    .font(Style.metaSemibold)
                    .foregroundStyle(Style.ink2)
                Spacer()
            }

            Text(String(format: "%d:%02d", mins, secs))
                .font(Style.metric)
                .foregroundStyle(Style.ink)
                .contentTransition(.numericText(countsDown: true))

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous)
                        .fill(Style.surfaceTranslucent)
                    RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous)
                        .fill(Style.line)
                        .frame(width: geo.size.width * progress)
                        .animation(reduceMotion ? nil : .linear(duration: 0.25), value: progress)
                    Text("Safe to switch apps")
                        .font(Style.bodySemibold)
                        .foregroundStyle(Style.ink)
                        .padding(.horizontal, Style.s16)
                }
            }
            .frame(height: Style.bandHeight)
            .clipShape(RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous))

            TrayGroup {
                if let b1 = firstBreathSummary {
                    TrayKVRow(key: "Breath 1 saved", value: b1)
                    Divider().background(Style.line)
                }
                TrayKVRow(key: "Wand", value: "Standby")
            }
        }
    }

    // MARK: - Review Screen (Provisional Fixed Flow Slice + Neutral Pairing + Slope)

    @ViewBuilder
    private func reviewContent(_ reading: BreathReading) -> some View {
        VStack(alignment: .leading, spacing: Style.s4) {
            HStack(alignment: .firstTextBaseline) {
                Text(reading.fixedFlowCO2.map { String(format: "%.2f%%", $0) } ?? "—")
                    .font(Style.metric)
                    .foregroundStyle(Style.ink)
                Spacer()
                Text(reading.fixedFlowCO2 != nil ? "45k–65k slice" : "Incomplete (<65k)")
                    .font(Style.metaSemibold)
                    .foregroundStyle(reading.fixedFlowCO2 != nil ? Style.ok : Style.warn)
            }
            let refStr = reading.relativeVolCO2.map { String(format: " · 70–90%% ref %.2f%%", $0) } ?? ""
            Text(String(format: "Peak %.2f%%%@", reading.peakCO2, refStr))
                .font(Style.meta.monospacedDigit())
                .foregroundStyle(Style.ink2)
        }

        // Incomplete exhale warning: Save & retry preserves the failed attempt and its raw telemetry
        if reading.isIncompleteExhale {
            let kStr = reading.exhaleFlowTicks.map { String(format: "%.1fk / 65k counts", $0 / 1000.0) } ?? "Below 65k counts"
            HStack(spacing: Style.s12) {
                VStack(alignment: .leading, spacing: Style.s4) {
                    Text("▲ Fixed window not reached")
                        .font(Style.bodySemibold)
                        .foregroundStyle(Style.warn)
                    Text("\(kStr) · Excluded from stats, attempt preserved")
                        .font(Style.meta)
                        .foregroundStyle(Style.ink2)
                }
                Spacer()
            }
            .padding(Style.s12)
            .background(Style.warnBg, in: RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous))
        }

        // Neutral Pair / Repeatability banner (always preserves disagreements)
        if let pair = pairingSuggestion {
            HStack(spacing: Style.s12) {
                VStack(alignment: .leading, spacing: Style.s4) {
                    Text(pair.title)
                        .font(Style.bodySemibold.monospacedDigit())
                        .foregroundStyle(Style.ink)
                    Text(pair.subtitle)
                        .font(Style.meta.monospacedDigit())
                        .foregroundStyle(Style.ink2)
                }
                Spacer()
                if pair.kind != .repeatability {
                    Toggle("Pair reading", isOn: $pairEnabled)
                        .labelsHidden()
                        .tint(Style.ok)
                }
            }
            .padding(Style.s12)
            .background(Style.surfaceTranslucent, in: RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous))
        }

        CapnogramChart(
            points: reading.curve,
            plateauCO2: reading.fixedFlowCO2,
            peakCO2: reading.peakCO2,
            vol70Time: reading.fixedFlowCO2 != nil ? reading.vol70Time : nil,
            vol90Time: reading.fixedFlowCO2 != nil ? reading.vol90Time : nil,
            mode: .co2,
            showLabels: true,
            height: 152
        )

        Picker("Reading context", selection: Binding(
            get: { selectedTag },
            set: { newValue in
                userEditedTag = true
                selectedTag = newValue
            }
        )) {
            ForEach(BreathTag.allCases) { tag in
                Text(tag.rawValue).tag(tag)
            }
        }
        .pickerStyle(.segmented)

        TrayGroup {
            TrayKVRow(key: "Maneuver", value: String(format: "%.1f s in · %.1f s hold · %.1f s out", reading.inhaleSeconds, reading.holdSeconds, reading.exhaleSeconds))
            Divider().background(Style.line)
            TrayKVRow(key: "Plateau slope", value: reading.formattedSlope)
            Divider().background(Style.line)
            TrayKVRow(key: "Quality", value: reading.qualityLabel)
            Divider().background(Style.line)
            TrayKVRow(
                key: "Rest status",
                value: reading.rested ? reading.health.restReason : "Non-rest · \(reading.health.restReason)",
                valueColor: reading.rested ? Style.ink : Style.warn
            )
            Divider().background(Style.line)
            TrayKVRow(key: "Room baseline", value: String(format: "%.2f%% CO₂", reading.ambientCO2))
        }
    }

    // MARK: - Fixed Single-Row Thumbs-Low Liquid Glass Dock (Zero Vertical Jump or Ghosting)

    private var bottomDock: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                if repeatRestRemaining != nil {
                    Button {
                        CapnoUIHaptics.trayClose()
                        cleanupAndDismiss()
                    } label: {
                        Text("Done")
                            .font(Style.bodySemibold)
                            .foregroundStyle(Style.ink)
                            .frame(maxWidth: .infinity)
                            .frame(height: Style.ctaHeight)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID("breathLeft", in: dockNS)

                    Button {
                        CapnoUIHaptics.primaryCommand()
                        beginRepeatBreathNow()
                    } label: {
                        Text("Start now")
                            .font(Style.bodySemibold)
                            .foregroundStyle(Style.tintInk)
                            .frame(maxWidth: .infinity)
                            .frame(height: Style.ctaHeight)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.tint(Style.ctaGlassTint).interactive(), in: .capsule)
                    .glassEffectID("breathRight", in: dockNS)

                } else if let reading = reviewReading {
                    if reading.isIncompleteExhale {
                        Button {
                            CapnoUIHaptics.tapLight()
                            saveReading(reading, startRepeatWait: false)
                        } label: {
                            Text("Save")
                                .font(Style.bodySemibold)
                                .foregroundStyle(Style.ink)
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .glassEffectID("breathLeft", in: dockNS)
                        .accessibilityIdentifier("saveReadingButton")

                        Button {
                            CapnoUIHaptics.primaryCommand()
                            saveAttemptAndRetry(reading)
                        } label: {
                            Text("Save & Retry")
                                .font(Style.bodySemibold)
                                .foregroundStyle(Style.tintInk)
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.tint(Style.ctaGlassTint).interactive(), in: .capsule)
                        .glassEffectID("breathRight", in: dockNS)
                    } else if activeRepeatSessionID != nil {
                        Button {
                            CapnoUIHaptics.success()
                            saveReading(reading, startRepeatWait: false)
                        } label: {
                            Text("Save")
                                .font(Style.bodySemibold)
                                .foregroundStyle(Style.tintInk)
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.tint(Style.ctaGlassTint).interactive(), in: .capsule)
                        .glassEffectID("breathRight", in: dockNS)
                        .accessibilityIdentifier("saveReadingButton")
                    } else {
                        Button {
                            CapnoUIHaptics.success()
                            saveReading(reading, startRepeatWait: false)
                        } label: {
                            Text("Save")
                                .font(Style.bodySemibold)
                                .foregroundStyle(Style.ink)
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .glassEffectID("breathLeft", in: dockNS)
                        .accessibilityIdentifier("saveReadingButton")

                        Button {
                            CapnoUIHaptics.primaryCommand()
                            saveReading(reading, startRepeatWait: true)
                        } label: {
                            Text("Save & Repeat")
                                .font(Style.bodySemibold)
                                .foregroundStyle(Style.tintInk)
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.tint(Style.ctaGlassTint).interactive(), in: .capsule)
                        .glassEffectID("breathRight", in: dockNS)
                    }

                } else {
                    // Stop button (circle interactive glass)
                    Button {
                        CapnoUIHaptics.trayClose()
                        cleanupAndDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Style.ink)
                            .frame(width: Style.ctaHeight, height: Style.ctaHeight)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassEffectID("breathLeft", in: dockNS)
                    .accessibilityLabel("Stop")

                    if !simulated && lumen.state != .streaming {
                        Button {
                            CapnoUIHaptics.primaryCommand()
                            lumen.ensureScanning(autoStartStream: true)
                        } label: {
                            Text("Scan Again")
                                .font(Style.bodySemibold)
                                .foregroundStyle(Style.tintInk)
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.tint(Style.ctaGlassTint).interactive(), in: .capsule)
                        .glassEffectID("breathRight", in: dockNS)
                    } else {
                        if engine.phase == .warmup {
                            Button {
                                CapnoUIHaptics.selectTick()
                                withAnimation(reduceMotion ? nil : Style.springSnappy) {
                                    engine.toggleExtendedWarmup()
                                }
                            } label: {
                                Text(engine.isWarmupExtended ? (engine.isColdStart ? "20 s" : "10 s") : "+10 s")
                                    .font(Style.bodySemibold.monospacedDigit())
                                    .foregroundStyle(engine.isWarmupExtended ? Style.tint : Style.ink)
                                    .padding(.horizontal, Style.s16)
                                    .frame(height: Style.ctaHeight)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: .capsule)
                            .glassEffectID("breathMid", in: dockNS)
                        }

                        Button {
                            advanceManually()
                        } label: {
                            Text(engine.phase == .exhale ? "Finish" : "Skip")
                                .font(Style.bodySemibold)
                                .foregroundStyle(Style.tintInk)
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.tint(Style.ctaGlassTint).interactive(), in: .capsule)
                        .glassEffectID("breathRight", in: dockNS)
                    }
                }
            }
            .animation(reduceMotion ? nil : Style.springMorph, value: stageIdentity)
        }
        .padding(.horizontal, Style.gutter)
        .padding(.vertical, Style.s12)
    }

    // MARK: - Formatting

    private var heroHeadline: String {
        switch engine.phase {
        case .warmup: return String(format: "%.1f s", max(0, engine.warmupTargetSeconds - engine.elapsedInPhase))
        case .inhale: return String(format: "%.1f s", engine.elapsedInPhase)
        case .hold:   return String(format: "%.1f s", max(0, BreathSessionEngine.holdDurationSeconds - engine.elapsedInPhase))
        case .exhale: return String(format: "%.2f%%", engine.latestCO2)
        case .review: return String(format: "%.2f%%", reviewReading?.plateauCO2 ?? engine.latestCO2)
        }
    }

    private var heroSubtitle: String {
        switch engine.phase {
        case .warmup: return "Warming sensor · Calm nasal breath"
        case .inhale: return "Inhale · Match target band"
        case .hold:   return "Hold breath · Wand can rest out"
        case .exhale: return String(format: "Exhale · %.1f / %.1f s", engine.elapsedInPhase, BreathSessionEngine.targetExhaleSeconds)
        case .review: return "Reading complete"
        }
    }

    private var formattedFlow: String {
        if engine.latestFlow < 0 { return "−\(abs(engine.latestFlow))" }
        if engine.latestFlow > 0 { return "+\(engine.latestFlow)" }
        return "0"
    }

    private var progressLabel: String {
        switch engine.phase {
        case .warmup: return "Sensor warmup"
        case .inhale: return "Lung fill"
        case .hold:   return "Hold timer"
        case .exhale: return "Exhale progress"
        case .review: return "Complete"
        }
    }

    // MARK: - Capture & Save (100% Preserved Production Engine & Lifecycle)

    private func startCapture() {
        simTask?.cancel()
        engine.reset(targetInhaleVolume: store.targetInhaleVolume)
        reviewReading = nil
        pairingSuggestion = nil
        pairEnabled = true
        userEditedTag = false
        lastCalmInhale = true
        isSaving = false

        if !simulated {
            Task { await health.refreshIfAuthorized() }
        }

        if simulated {
            let frames = RealBreathReplay.makeFrames()
            simTask = Task { @MainActor in
                for frame in frames {
                    if Task.isCancelled || reviewReading != nil { break }
                    ingestFrame(frame)
                    try? await Task.sleep(for: .milliseconds(60))
                }
                if !Task.isCancelled && reviewReading == nil {
                    finalizeReview()
                }
            }
        } else {
            lumen.onFrame = { frame in ingestFrame(frame) }
            lumen.ensureScanning(autoStartStream: true)
        }
    }

    private func ingestFrame(_ frame: LumenProtocol.Frame) {
        guard reviewReading == nil, engine.phase != .review else { return }
        let transitioned = engine.ingest(frame)
        if transitioned {
            haptics.handlePhaseTransition(to: engine.phase)
            if engine.phase == .inhale && !simulated {
                lumen.sendReadyCueIfNeeded()
            }
            if engine.phase == .review {
                finalizeReview()
                return
            }
        } else {
            if engine.phase == .warmup {
                let inNow = engine.calmCycleInhale
                if inNow != lastCalmInhale {
                    lastCalmInhale = inNow
                    haptics.handleCalmTurn()
                }
            } else if engine.phase == .hold {
                let rem = max(0, BreathSessionEngine.holdDurationSeconds - engine.elapsedInPhase)
                haptics.handleHoldCountdown(remainingSeconds: rem)
            }
            haptics.handleFlowZone(engine.feedback.zone)
        }
    }

    private func advanceManually() {
        if engine.phase == .exhale && simulated && engine.exhalePoints.count < 20 {
            for (i, s) in RealBreathReplay.exhaleSamples.enumerated() {
                if engine.phase == .review { break }
                let f = LumenProtocol.Frame(flow: s.flow, sub: 0, baseline: 2236, co2Percent: s.co2, sequence: 300 + i, rawIR: Int(s.co2 * 240))
                _ = engine.ingest(f)
            }
        }
        if engine.phase != .review {
            engine.forceAdvancePhase()
        }
        haptics.handlePhaseTransition(to: engine.phase)
        if engine.phase == .inhale && !simulated {
            lumen.sendReadyCueIfNeeded()
        } else if engine.phase == .review {
            finalizeReview()
        }
    }

    private func finalizeReview() {
        simTask?.cancel()
        if !simulated {
            lumen.onFrame = nil
            lumen.stopStream()
        }
        // Re-evaluate default tag using the freshly refreshed Apple Health meal window
        // (avoids stale last-night meal timing from suspended RAM on morning launch).
        if !userEditedTag && activeRepeatSessionID == nil {
            selectedTag = health.context.suggestedTag()
        }
        // For Breath 2 of an already-seated repeat session, do not let a single post-hold Watch HR tick
        // disqualify rested status unless Apple Health reports actual steps (>250) or a recent workout (<30m).
        let seatedRepeatRested: Bool? = (activeRepeatSessionID != nil && activeRepeatFirstRested && !health.context.hasPhysicalExertion) ? true : nil
        let candidate = engine.buildReading(
            tag: selectedTag,
            health: health.context,
            restedOverride: seatedRepeatRested,
            isSimulated: simulated,
            repeatSessionID: activeRepeatSessionID
        )
        reviewReading = candidate
        pairingSuggestion = store.detectPairingSuggestion(
            for: candidate,
            explicitRepeatTargetID: activeRepeatFirstReadingID
        )
        if pairingSuggestion?.kind == .meal && !userEditedTag {
            selectedTag = .postMeal
        }
    }

    private func buildPreparedReading(_ reading: BreathReading, assignRepeatSessionID: UUID? = nil) -> BreathReading {
        var toSave = reading
        toSave.tag = selectedTag
        toSave.isSimulated = simulated
        if let sid = assignRepeatSessionID ?? activeRepeatSessionID {
            toSave.repeatSessionID = sid
        }
        if let pair = pairingSuggestion, (pair.kind == .repeatability || pairEnabled) {
            toSave.pairedReadingID = pair.targetID
            toSave.pairKind = pair.kind
            toSave.pairDeltaCO2 = pair.deltaCO2
            toSave.pairLabel = pair.label
        }
        return toSave
    }

    private func saveAttemptAndRetry(_ reading: BreathReading) {
        guard !isSaving else { return }
        isSaving = true
        let toSave = buildPreparedReading(reading)
        store.recordRetryAttempt(toSave)
        onSaved?()
        startCapture()
    }

    private func saveReading(_ reading: BreathReading, startRepeatWait: Bool) {
        guard !isSaving else { return }
        isSaving = true
        let newSessionID: UUID? = startRepeatWait ? UUID() : nil
        let toSave = buildPreparedReading(reading, assignRepeatSessionID: newSessionID)
        store.add(toSave)
        onSaved?()

        if startRepeatWait, let sessionID = newSessionID {
            activeRepeatSessionID = sessionID
            activeRepeatFirstReadingID = toSave.id
            activeRepeatFirstRested = toSave.rested
            let valStr = toSave.fixedFlowCO2.map { String(format: "%.2f%%", $0) } ?? "—"
            let summary = "\(valStr) (\(toSave.tag.rawValue))"
            firstBreathSummary = summary
            reviewReading = nil
            pairingSuggestion = nil

            let start = Date()
            let end = start.addingTimeInterval(RepeatCountdownClock.durationSeconds)
            if !simulated {
                PendingRepeatSession.save(PendingRepeatSession(
                    sessionID: sessionID,
                    firstReadingID: toSave.id,
                    firstBreathSummary: summary,
                    tagRawValue: toSave.tag.rawValue,
                    startDate: start,
                    endDate: end,
                    firstBreathRested: toSave.rested
                ))
                RepeatActivityManager.start(firstBreathSummary: valStr, startDate: start, endDate: end)
                ReminderManager.scheduleRepeatDoneNotification(at: end)
            }
            startRepeatCountdown(start: start, end: end)
        } else {
            cleanupAndDismiss()
        }
    }

    private func startRepeatCountdown(start: Date, end: Date) {
        stopCapture()
        repeatTimerTask?.cancel()
        repeatStartDate = start
        repeatEndDate = end
        repeatRestRemaining = RepeatCountdownClock.remainingSeconds(until: end)

        repeatTimerTask = Task { @MainActor in
            while !Task.isCancelled && repeatEndDate != nil {
                syncRepeatCountdownFromClock()
                if repeatEndDate == nil { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func syncRepeatCountdownFromClock() {
        guard let end = repeatEndDate else { return }
        let rem = RepeatCountdownClock.remainingSeconds(until: end)
        repeatRestRemaining = rem
        if rem <= 0 {
            haptics.handlePhaseTransition(to: .inhale)
            beginRepeatBreathNow()
        }
    }

    private func beginRepeatBreathNow() {
        repeatTimerTask?.cancel()
        repeatTimerTask = nil
        repeatStartDate = nil
        repeatEndDate = nil
        repeatRestRemaining = nil
        PendingRepeatSession.clear()
        RepeatActivityManager.endAllDetached()
        ReminderManager.cancelRepeatDoneNotification()
        startCapture()
    }

    private func stopCapture() {
        simTask?.cancel()
        simTask = nil
        repeatTimerTask?.cancel()
        repeatTimerTask = nil
        if !simulated {
            lumen.onFrame = nil
            if lumen.state == .streaming { lumen.stopStream() }
        }
    }

    private func cleanupAndDismiss() {
        repeatStartDate = nil
        repeatEndDate = nil
        repeatRestRemaining = nil
        activeRepeatSessionID = nil
        activeRepeatFirstReadingID = nil
        activeRepeatFirstRested = false
        PendingRepeatSession.clear()
        RepeatActivityManager.endAllDetached()
        ReminderManager.cancelRepeatDoneNotification()
        stopCapture()
        dismiss()
    }
}
