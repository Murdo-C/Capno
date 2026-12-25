import SwiftUI
import UIKit

enum CapnoDestination: Hashable {
    case log
    case reading(UUID)
}

enum TrendRange: Int, CaseIterable, Identifiable {
    case week = 7
    case month = 30

    var id: Int { rawValue }
    var label: String { self == .week ? "7D" : "30D" }
}

enum LogFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case fasted = "Fasted"
    case pairs = "Pairs"

    var id: String { rawValue }
}

enum ExportFormat: String, CaseIterable, Identifiable {
    case csv = "Summary CSV"
    case json = "Raw 10 Hz JSON"

    var id: String { rawValue }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let store: CapnoStore
    let lumen: LumenManager
    let health: HealthContextManager
    let reminders: ReminderManager

    @State private var navPath: [CapnoDestination] = []
    @State private var trayStack: [CapnoTrayRoute] = []
    @State private var trendRange: TrendRange = .week
    @State private var logFilter: LogFilter = .all
    @State private var exportFormat: ExportFormat = .csv
    @State private var exportCopied = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var synthesisLine: String?

    @State private var showBreathLive = false
    @State private var showBreathSimulated = false

    @Namespace private var dockNS

    var body: some View {
        ZStack {
            NavigationStack(path: $navPath) {
                homeCanvas
                    .navigationDestination(for: CapnoDestination.self) { dest in
                        switch dest {
                        case .log:
                            logCanvas
                        case .reading(let id):
                            if let reading = store.readings.first(where: { $0.id == id }) {
                                ReadingDetailView(
                                    reading: reading,
                                    fastedBaseline: store.fastedBaseline(excluding: reading.id),
                                    wandName: lumen.wandName ?? store.document.lastWandName,
                                    synthesisLine: store.aiSummaryEnabled ? synthesisLine : nil,
                                    onTagChanged: { newTag in
                                        store.updateTag(for: reading.id, to: newTag)
                                        Task {
                                            await reminders.onBreathSaved(isMorningFastedToday: store.hasAnyRealMorningBreathToday())
                                            await refreshSynthesisAndWidgets()
                                        }
                                    }
                                )
                            }
                        }
                    }
            }
            .tint(Style.tint)

            // Liquid Glass floating trays (mounted above NavigationStack & docks)
            FloatingTrayHost(
                stack: $trayStack,
                titleProvider: trayTitle(for:),
                content: { route in trayContent(for: route) }
            )
            .zIndex(20)
        }
        .fullScreenCover(isPresented: $showBreathLive) {
            BreathView(lumen: lumen, store: store, health: health, simulated: false) {
                Task {
                    await reminders.onBreathSaved(isMorningFastedToday: store.hasAnyRealMorningBreathToday())
                    await refreshSynthesisAndWidgets()
                }
            }
        }
        .fullScreenCover(isPresented: $showBreathSimulated) {
            BreathView(lumen: lumen, store: store, health: health, simulated: true) {
                Task { await refreshSynthesisAndWidgets() }
            }
        }
        .onOpenURL { url in
            if url.scheme == "capno" && url.host == "breathe" {
                trayStack.removeAll()
                navPath.removeAll()
                showBreathLive = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .capnoOpenBreathe)) { _ in
            trayStack.removeAll()
            navPath.removeAll()
            showBreathLive = true
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                if !showBreathLive && PendingRepeatSession.loadValid() != nil {
                    trayStack.removeAll()
                    navPath.removeAll()
                    showBreathLive = true
                }
                if store.wakeToConnectEnabled {
                    lumen.startWakeToConnectIfAuthorized()
                }
                Task {
                    await store.syncWithICloud()
                    await reminders.onAppBecameActive(hasMorningBreathToday: store.hasAnyRealMorningBreathToday())
                    await health.refreshIfAuthorized()
                    await refreshSynthesisAndWidgets()
                }
            }
        }
        .task {
            reminders.hasMorningBreathTodayProvider = { [store] in
                store.hasAnyRealMorningBreathToday()
            }
            lumen.onMetadataUpdated = { name, serial, fw in
                store.updateWandMetadata(name: name, serial: serial, firmware: fw)
            }
            health.onSleepFinished = { sleepEnd in
                Task {
                    await reminders.handleSleepEnded(
                        sleepEnd,
                        hasRealMorningBreathToday: store.hasAnyRealMorningBreathToday()
                    )
                }
            }
            health.onMealLogged = { meal in
                Task {
                    await reminders.handleMealLogged(
                        meal,
                        lastRealBreathDate: store.latestRealBreathDate()
                    )
                }
            }
            if !showBreathLive && PendingRepeatSession.loadValid() != nil {
                trayStack.removeAll()
                navPath.removeAll()
                showBreathLive = true
            }
            if store.wakeToConnectEnabled {
                lumen.startWakeToConnectIfAuthorized()
            }
            await store.syncWithICloud()
            await reminders.onAppBecameActive(hasMorningBreathToday: store.hasAnyRealMorningBreathToday())
            await health.refreshIfAuthorized()
            await refreshSynthesisAndWidgets()
        }
    }

    // MARK: - Today Real Data Projections (Strict Invariants, One Slot One Meaning)

    private var todayRealFastedReadings: [BreathReading] {
        let cal = Calendar.current
        return store.readings
            .filter {
                $0.isRealBreath
                    && $0.tag.isFasted
                    && cal.isDateInToday($0.timestamp)
                    && cal.component(.hour, from: $0.timestamp) >= 4
            }
            .sorted { $0.timestamp < $1.timestamp }
    }

    private var todayBreath1: BreathReading? {
        todayRealFastedReadings.first
    }

    private var todayBreath2: BreathReading? {
        guard let b1 = todayBreath1 else { return nil }
        if let paired = todayRealFastedReadings.first(where: {
            $0.id != b1.id && ($0.pairedReadingID == b1.id || ($0.repeatSessionID != nil && $0.repeatSessionID == b1.repeatSessionID))
        }) {
            return paired
        }
        return todayRealFastedReadings.dropFirst().first
    }

    private var pairChipInfo: (text: String, isWarning: Bool) {
        if let b2 = todayBreath2 {
            if !b2.rested { return ("B2 excluded ▲", true) }
            if b2.isIncompleteExhale { return ("B2 incomplete ▲", true) }
            if let d = b2.formattedSignedDeltaPP { return ("\(d) pair ✓", false) }
            return ("2/2 today ✓", false)
        }
        if let b1 = todayBreath1 {
            if !b1.rested { return ("B1 non-rest ▲", true) }
            if b1.isIncompleteExhale { return ("B1 incomplete ▲", true) }
            return ("1/2 today", false)
        }
        let rep = store.repeatabilitySummary()
        return (rep?.sampleCountLabel ?? "0/7 mornings", false)
    }

    private var primaryCTALabel: String {
        if PendingRepeatSession.loadValid() != nil { return "Resume Repeat" }
        if todayBreath1 != nil && todayBreath2 == nil { return "Breath 2" }
        return "Breathe"
    }

    private var statusPillInfo: (shape: String, text: String, tone: Color, isAlert: Bool) {
        if !health.context.isRested {
            let hrPart = health.context.heartRate.map { "\($0) bpm" } ?? "Elevated"
            return ("▲", "Not at rest · \(hrPart)", Style.warn, true)
        }
        if !health.context.isRestVerified {
            let wandPart = lumen.state.isReady ? "Wand ready" : "HR unverified"
            return ("○", wandPart, Style.ink2, false)
        }
        let hr = health.context.heartRate ?? 0
        let prefix = lumen.state.isReady ? "Ready" : "At rest"
        return ("●", "\(prefix) · \(hr) bpm", Style.ok, false)
    }

    private struct SafetyAlertInfo: Equatable {
        let isError: Bool
        let message: String
        let actionLabel: String
        let destination: CapnoTrayRoute
    }

    private var activeSafetyAlert: SafetyAlertInfo? {
        if !health.context.isRested {
            return SafetyAlertInfo(
                isError: false,
                message: "▲ Not at rest · \(health.context.restReason)",
                actionLabel: "Details",
                destination: .restGate
            )
        }
        if health.hasRequestedAccess && !health.context.isRestVerified {
            return SafetyAlertInfo(
                isError: false,
                message: "○ Rest unverified · No recent Apple Watch HR",
                actionLabel: "Refresh",
                destination: .restGate
            )
        }
        switch lumen.state {
        case .failed(let msg):
            return SafetyAlertInfo(isError: true, message: "✕ \(msg)", actionLabel: "Wand", destination: .wand)
        case .bluetoothOff:
            return SafetyAlertInfo(isError: true, message: "✕ Bluetooth is off", actionLabel: "Wand", destination: .wand)
        case .unauthorized:
            return SafetyAlertInfo(isError: true, message: "✕ Bluetooth permission needed", actionLabel: "Wand", destination: .wand)
        default:
            break
        }
        return nil
    }

    // MARK: - Home Canvas (Eyes High, Thumbs Low, Liquid Glass Controls + Cards)

    private var homeCanvas: some View {
        ZStack {
            CapnoCanvasBackground()

            ScrollView {
                VStack(spacing: Style.s12) {
                    unifiedHeroBento
                    timelineCard
                }
                .padding(.horizontal, Style.gutter)
                .padding(.top, Style.s8)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Text("Capno")
                    .font(Style.title)
                    .foregroundStyle(Style.ink)
                    .fixedSize()
            }
            .sharedBackgroundVisibility(.hidden)

            ToolbarItem(placement: .topBarTrailing) {
                let pill = statusPillInfo
                Button {
                    openTray(.restGate)
                } label: {
                    Text("\(Text(pill.shape).foregroundStyle(pill.tone)) \(Text(pill.text).foregroundStyle(pill.isAlert ? pill.tone : Style.ink))")
                        .font(Style.metaSemibold.monospacedDigit())
                        .lineLimit(1)
                        .fixedSize()
                }
                .id(pill.text)
                .accessibilityIdentifier("statusPillButton")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: Style.s8) {
                // Pinned Safety Priority Banner (NEVER scrolls off-screen)
                if let alert = activeSafetyAlert {
                    HStack(spacing: Style.s12) {
                        Text(alert.message)
                            .font(Style.metaSemibold.monospacedDigit())
                            .foregroundStyle(alert.isError ? Style.err : Style.warn)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: Style.s4)
                        Button {
                            openTray(alert.destination)
                        } label: {
                            Text(alert.actionLabel)
                                .font(Style.metaSemibold)
                                .foregroundStyle(Style.ink)
                                .padding(.horizontal, Style.s12)
                                .frame(minHeight: Style.touchMin)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(alert.isError ? Style.errBg : Style.warnBg, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .glassEffect(
                        .regular.tint((alert.isError ? Style.err : Style.warn).opacity(0.18)),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                    )
                    .padding(.horizontal, Style.gutter)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }

                // Thumbs-Low Liquid Glass Floating Capsule Dock (gracefully hides when tray is open)
                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        Button {
                            CapnoUIHaptics.tapLight()
                            navPath.append(.log)
                        } label: {
                            Text("Log · \(store.readings.count)")
                                .font(Style.bodySemibold.monospacedDigit())
                                .foregroundStyle(Style.ink)
                                .padding(.horizontal, Style.s16)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .glassEffectID("dockLog", in: dockNS)
                        .accessibilityIdentifier("openLogButton")

                        Button {
                            handleBreatheTap()
                        } label: {
                            Text(primaryCTALabel)
                                .font(Style.bodySemibold)
                                .foregroundStyle(Style.tintInk)
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.tint(Style.ctaGlassTint).interactive(), in: .capsule)
                        .glassEffectID("dockBreathe", in: dockNS)
                        .accessibilityIdentifier("breathePrimaryButton")

                        Button {
                            openTray(.instrument)
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(Style.ink)
                                .frame(width: Style.ctaHeight, height: Style.ctaHeight)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .glassEffectID("dockMore", in: dockNS)
                        .accessibilityLabel("Instrument and settings")
                        .accessibilityIdentifier("instrumentMenuButton")
                    }
                }
                .padding(.horizontal, Style.gutter)
                .padding(.top, 4)
                .padding(.bottom, Style.s12)
            }
            .opacity(trayStack.isEmpty ? 1 : 0)
            .scaleEffect(trayStack.isEmpty || reduceMotion ? 1 : 0.95)
            .allowsHitTesting(trayStack.isEmpty)
            .animation(reduceMotion ? nil : Style.springMorph, value: trayStack.isEmpty)
            .animation(reduceMotion ? nil : Style.springMorph, value: activeSafetyAlert)
        }
    }

    // MARK: - Card 1: Unified Concentric Glass Bento (28 pt outer -> 14 pt inner wells)

    private var unifiedHeroBento: some View {
        let shape = RoundedRectangle(cornerRadius: Style.rBento, style: .continuous)
        let chip = pairChipInfo
        let avg = store.fastedAverage(inDays: trendRange.rawValue)
        let rep = store.repeatabilitySummary()

        return VStack(alignment: .leading, spacing: Style.s12) {
            HStack {
                Text("Today’s Morning Pair")
                    .font(Style.bodySemibold)
                    .foregroundStyle(Style.ink)
                Spacer()
                Text(chip.text)
                    .font(Style.metaSemibold.monospacedDigit())
                    .foregroundStyle(chip.isWarning ? Style.warn : Style.ink2)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(chip.isWarning ? Style.warnBg : Style.surfaceTranslucent, in: Capsule())
            }

            let pairLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: Style.s8))
                : AnyLayout(HStackLayout(spacing: Style.s8))

            pairLayout {
                pairWell(
                    label: "Breath 1",
                    reading: todayBreath1,
                    emptyTitle: "—",
                    emptySub: "Seated, fasted"
                )
                pairWell(
                    label: "Breath 2 (+2m)",
                    reading: todayBreath2,
                    emptyTitle: todayBreath1 != nil ? "Pending" : "—",
                    emptySub: todayBreath1 != nil ? "2m repeat ready" : "After 2m rest"
                )
            }

            Divider().background(Style.line)

            // Permanent non-swapping metric footer (One slot, one meaning!)
            let footerLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Style.s12))
                : AnyLayout(HStackLayout(alignment: .top, spacing: Style.s12))

            footerLayout {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Fasted \(trendRange.label) mean")
                        .font(Style.metaSemibold)
                        .foregroundStyle(Style.ink2)
                    Text(avg.map { String(format: "%.2f%%", $0) } ?? "—")
                        .font(Style.subMetric)
                        .foregroundStyle(Style.ink)
                        .contentTransition(.numericText())
                    Text(avg != nil ? "45k–65k rested" : "No eligible breaths")
                        .font(Style.meta)
                        .foregroundStyle(Style.ink3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)

                Button {
                    openTray(.repeatability)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Repeat diff")
                                .font(Style.metaSemibold)
                                .foregroundStyle(Style.ink2)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Style.ink3)
                        }
                        Text(rep?.hasEligiblePairs == true ? rep!.formattedMedianAbs : "—")
                            .font(Style.subMetric)
                            .foregroundStyle(Style.ink)
                            .contentTransition(.numericText())
                        Text(rep?.sampleCountLabel ?? "0/7 mornings")
                            .font(Style.meta.monospacedDigit())
                            .foregroundStyle(Style.ink3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactileButtonStyle(scale: 0.97))
            }
        }
        .padding(14)
        .background(Style.cardBackdrop, in: shape)
        .clipShape(shape)
        .glassEffect(.regular, in: shape)
    }

    private func pairWell(label: String, reading: BreathReading?, emptyTitle: String, emptySub: String) -> some View {
        let wellBg: Color = {
            guard let r = reading else { return Style.surfaceTranslucent }
            if !r.rested || r.isIncompleteExhale { return Style.warnBg }
            return Style.okBg
        }()
        let valText: String = {
            guard let r = reading else { return emptyTitle }
            return r.fixedFlowCO2.map { String(format: "%.2f%%", $0) } ?? "—"
        }()
        let subText: String = {
            guard let r = reading else { return emptySub }
            if r.isIncompleteExhale { return "Incomplete (<65k)" }
            if !r.rested {
                if let hr = r.health.heartRate { return "HR \(hr) (excl.)" }
                return "Non-rest (excl.)"
            }
            let t = r.timestamp.formatted(date: .omitted, time: .shortened)
            if let d = r.formattedSignedDeltaPP { return "\(t) · \(d)" }
            return "\(t) · Rested"
        }()

        return Button {
            if let r = reading {
                CapnoUIHaptics.tapLight()
                navPath.append(.reading(r.id))
            } else {
                handleBreatheTap()
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(Style.metaSemibold)
                    .foregroundStyle(Style.ink2)
                Text(valText)
                    .font(Style.subMetric)
                    .foregroundStyle(Style.ink)
                Text(subText)
                    .font(Style.meta.monospacedDigit())
                    .foregroundStyle(Style.ink2)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Style.s12)
            .frame(minHeight: 76)
            .background(
                RoundedRectangle(cornerRadius: Style.rBentoIn, style: .continuous)
                    .fill(wellBg)
            )
        }
        .buttonStyle(TactileButtonStyle())
    }

    // MARK: - Card 2: Real-Timestamp CO₂ Timeline + Native Liquid Glass 7D/30D Picker

    private var timelineCard: some View {
        let shape = RoundedRectangle(cornerRadius: Style.rCard, style: .continuous)
        let rangeReadings = store.fixedWindowReadings(inDays: trendRange.rawValue)

        return VStack(alignment: .leading, spacing: Style.s12) {
            HStack {
                Text("CO₂ Timeline")
                    .font(Style.bodySemibold)
                    .foregroundStyle(Style.ink)
                Spacer()
                Picker("Range", selection: $trendRange) {
                    ForEach(TrendRange.allCases) { r in
                        Text(r.label).tag(r)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 112)
            }

            TrendChart(readings: rangeReadings, rangeLabel: trendRange.label)

            if store.aiSummaryEnabled, let line = synthesisLine, !line.isEmpty {
                Text(line)
                    .font(Style.meta)
                    .foregroundStyle(Style.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            } else if store.readings.isEmpty {
                Text("Take 2 seated morning breaths, 2 min apart.")
                    .font(Style.meta)
                    .foregroundStyle(Style.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Style.s16)
        .background(Style.cardBackdrop, in: shape)
        .clipShape(shape)
        .glassEffect(.regular, in: shape)
    }

    // MARK: - Log View (Native NavigationStack Push + Edge Swipe Back + Native Liquid Glass Segmented Filter)

    private var logCanvas: some View {
        let filtered = store.readings.filter { r in
            switch logFilter {
            case .all: return true
            case .fasted: return r.tag.isFasted
            case .pairs: return r.pairLabel != nil
            }
        }

        return ZStack {
            CapnoCanvasBackground()

            VStack(spacing: 0) {
                // Native iOS 26/27 Liquid Glass segmented control (crystal-clear labels + sliding lens)
                Picker("Filter", selection: $logFilter) {
                    ForEach(LogFilter.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, Style.gutter)
                .padding(.top, Style.s8)
                .padding(.bottom, Style.s8)

                if let undo = store.recentlyDeleted {
                    HStack {
                        Text("Deleted \(undo.reading.tag.rawValue) reading")
                            .font(Style.metaSemibold)
                            .foregroundStyle(Style.ink)
                        Spacer()
                        Button("Undo") {
                            CapnoUIHaptics.tapLight()
                            withAnimation(reduceMotion ? nil : Style.springSnappy) {
                                store.undoDelete()
                            }
                            Task { await refreshSynthesisAndWidgets() }
                        }
                        .font(Style.metaSemibold)
                        .foregroundStyle(Style.tint)
                        .frame(minWidth: Style.touchMin, minHeight: 36)
                    }
                    .padding(.horizontal, Style.s16)
                    .padding(.vertical, 6)
                    .background(Style.cardBackdrop, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .padding(.horizontal, Style.gutter)
                    .padding(.bottom, Style.s8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if filtered.isEmpty {
                    VStack(spacing: Style.s8) {
                        Spacer()
                        Text(logFilter == .pairs
                             ? "No paired readings yet"
                             : (store.readings.isEmpty ? "No readings saved yet" : "No fasted readings yet"))
                            .font(Style.bodySemibold)
                            .foregroundStyle(Style.ink2)
                        if logFilter == .pairs {
                            Text("Take a 2-minute morning repeat or an evening + morning pair.")
                                .font(Style.meta)
                                .foregroundStyle(Style.ink3)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, Style.s32)
                        }
                        Spacer()
                    }
                } else {
                    List {
                        ForEach(filtered) { reading in
                            NavigationLink(value: CapnoDestination.reading(reading.id)) {
                                readingRow(reading)
                            }
                            .listRowBackground(Style.cardBackdrop)
                        }
                        .onDelete { offsets in
                            CapnoUIHaptics.warning()
                            withAnimation(reduceMotion ? nil : Style.springSnappy) {
                                for idx in offsets { store.delete(filtered[idx]) }
                            }
                            Task { await refreshSynthesisAndWidgets() }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .animation(reduceMotion ? nil : Style.springSnappy, value: logFilter)
                }
            }
        }
        .navigationTitle("Log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !store.readings.isEmpty {
                    Button("Export") {
                        openTray(.icloudExport)
                    }
                    .font(Style.bodySemibold)
                }
            }
        }
    }

    private func readingRow(_ r: BreathReading) -> some View {
        HStack(spacing: Style.s12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(r.tag.rawValue)
                        .font(Style.bodySemibold)
                        .foregroundStyle(Style.ink)
                    if r.isSimulated == true {
                        Text("Sim")
                            .font(Style.metaSemibold)
                            .foregroundStyle(Style.ink3)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Style.surfaceTranslucent, in: Capsule())
                    }
                    if !r.rested {
                        Text(r.health.heartRate.map { "▲ HR \($0)" } ?? "▲ Non-rest")
                            .font(Style.metaSemibold.monospacedDigit())
                            .foregroundStyle(Style.warn)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Style.warnBg, in: Capsule())
                    } else if let kind = r.pairKind {
                        let badge: String = {
                            switch kind {
                            case .repeatability: return "Repeat"
                            case .overnight: return "Overnight"
                            case .meal: return "Pair"
                            }
                        }()
                        Text(badge)
                            .font(Style.metaSemibold)
                            .foregroundStyle(Style.ink2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Style.surfaceTranslucent, in: Capsule())
                    }
                }
                Text(r.formattedDate)
                    .font(Style.meta)
                    .foregroundStyle(Style.ink2)
            }

            Spacer(minLength: Style.s4)

            SparklineChart(points: r.curve)

            VStack(alignment: .trailing, spacing: 2) {
                if let fixed = r.fixedFlowCO2 {
                    Text(String(format: "%.2f%%", fixed))
                        .font(Style.bodySemibold.monospacedDigit())
                        .foregroundStyle(Style.ink)
                    Text(r.formattedSignedDeltaPP ?? String(format: "Peak %.2f%%", r.peakCO2))
                        .font(Style.meta.monospacedDigit())
                        .foregroundStyle(Style.ink2)
                } else if r.isIncompleteExhale {
                    Text("—")
                        .font(Style.bodySemibold)
                        .foregroundStyle(Style.ink3)
                    Text("Incomplete")
                        .font(Style.metaSemibold)
                        .foregroundStyle(Style.warn)
                } else {
                    Text(String(format: "%.2f%%", r.effectiveRelativeCO2 ?? r.plateauCO2))
                        .font(Style.bodySemibold.monospacedDigit())
                        .foregroundStyle(Style.ink2)
                    Text("Legacy 70–90%")
                        .font(Style.meta)
                        .foregroundStyle(Style.ink3)
                }
            }
            .frame(minWidth: 74, alignment: .trailing)
        }
        .padding(.vertical, 4)
        .frame(minHeight: 52)
    }

    // MARK: - Multi-Step Floating Tray Router

    private func openTray(_ route: CapnoTrayRoute, haptic: Bool = true) {
        if haptic { CapnoUIHaptics.trayOpen() }
        exportCopied = false
        withAnimation(reduceMotion ? nil : Style.springTray) {
            trayStack = [route]
        }
    }

    private func pushTray(_ route: CapnoTrayRoute) {
        exportCopied = false
        withAnimation(reduceMotion ? nil : Style.springTray) {
            trayStack.append(route)
        }
    }

    private func handleBreatheTap() {
        if !health.context.isRested && PendingRepeatSession.loadValid() == nil {
            CapnoUIHaptics.warning()
            openTray(.nonRestGuard, haptic: false)
            return
        }
        CapnoUIHaptics.primaryCommand()
        showBreathLive = true
    }

    private func trayTitle(for route: CapnoTrayRoute) -> String {
        switch route {
        case .instrument: return "Instrument & Sync"
        case .wand: return "Lumen Wand"
        case .restGate: return "Rest Gate & Health"
        case .reminders: return "Reminders & Shortcuts"
        case .icloudExport: return "iCloud Drive & Export"
        case .measurement: return "Measurement & Guide"
        case .repeatability: return "Morning Repeatability"
        case .excludedAttempts: return "Excluded Attempts"
        case .nonRestGuard: return "Not at Rest"
        }
    }

    private var exportPayloadText: String {
        switch exportFormat {
        case .csv: return CapnoExporter.csv(readings: store.readings)
        case .json: return CapnoExporter.rawJSON(readings: store.readings, wandName: lumen.wandName ?? store.document.lastWandName)
        }
    }

    private func triggerBriefCopyConfirmation() {
        copyResetTask?.cancel()
        exportCopied = true
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            if !Task.isCancelled { exportCopied = false }
        }
    }

    @ViewBuilder
    private func trayContent(for route: CapnoTrayRoute) -> some View {
        switch route {
        case .instrument:
            let wandSub: String = {
                if let name = lumen.wandName ?? store.document.lastWandName {
                    return "\(name) · \(lumen.state.label)"
                }
                return lumen.state == .idle ? "Not paired" : lumen.state.label
            }()
            let activeReminders: [String] = [
                reminders.morningSleepReminderEnabled ? "After sleep" : nil,
                reminders.morningFallbackEnabled ? "Fallback" : nil,
                reminders.postMealReminderEnabled ? "After meals" : nil
            ].compactMap { $0 }
            let remSub = activeReminders.isEmpty ? "Off" : activeReminders.joined(separator: ", ")
            VStack(spacing: Style.s12) {
                TrayGroup {
                    TrayNavRow(title: "Lumen Wand", subtitle: wandSub, identifier: "trayRowWand") {
                        pushTray(.wand)
                    }
                    Divider().background(Style.line)
                    TrayNavRow(title: "Rest Gate & Apple Health", subtitle: statusPillInfo.text, identifier: "trayRowRestGate") {
                        pushTray(.restGate)
                    }
                    Divider().background(Style.line)
                    TrayNavRow(title: "Reminders & Shortcuts", subtitle: remSub, identifier: "trayRowReminders") {
                        pushTray(.reminders)
                    }
                    Divider().background(Style.line)
                    TrayNavRow(title: "iCloud Drive & Export", subtitle: store.iCloudStatus.label, identifier: "trayRowExport") {
                        pushTray(.icloudExport)
                    }
                    Divider().background(Style.line)
                    TrayNavRow(title: "Measurement & Guide", subtitle: "45k–65k flow slice", identifier: "trayRowMeasurement") {
                        pushTray(.measurement)
                    }
                }
            }

        case .wand:
            VStack(spacing: Style.s12) {
                TrayGroup {
                    TrayKVRow(key: "Status", value: lumen.state.label)
                    Divider().background(Style.line)
                    TrayKVRow(key: "Device", value: lumen.wandName ?? store.document.lastWandName ?? "Not paired yet")
                    Divider().background(Style.line)
                    TrayKVRow(key: "Serial", value: lumen.serialNumber ?? store.document.lastSerial ?? "—")
                    Divider().background(Style.line)
                    TrayKVRow(key: "Firmware", value: lumen.firmwareVersion ?? store.document.lastFirmware ?? "—")
                    Divider().background(Style.line)
                    Toggle("Wake-to-connect", isOn: Binding(
                        get: { store.wakeToConnectEnabled },
                        set: { enabled in
                            store.wakeToConnectEnabled = enabled
                            if enabled { lumen.startWakeToConnectIfAuthorized() }
                            else { lumen.stopWakeToConnect() }
                        }
                    ))
                    .font(Style.body)
                    .tint(Style.ok)
                    .padding(.horizontal, Style.s16)
                    .frame(minHeight: Style.touchMin)
                }

                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: Style.s8) {
                        Button {
                            CapnoUIHaptics.primaryCommand()
                            trayStack.removeAll()
                            showBreathSimulated = true
                        } label: {
                            Text("Test Replay")
                                .font(Style.bodySemibold)
                                .foregroundStyle(Style.ink)
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .accessibilityIdentifier("testReplayButton")

                        Button {
                            CapnoUIHaptics.primaryCommand()
                            if lumen.state.isReady { lumen.disconnect() }
                            else { lumen.ensureScanning(autoStartStream: false) }
                        } label: {
                            Text(lumen.state.isReady ? "Disconnect" : "Connect")
                                .font(Style.bodySemibold)
                                .foregroundStyle(Style.tintInk)
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.tint(Style.ctaGlassTint).interactive(), in: .capsule)
                    }
                }
            }

        case .restGate:
            let rested = health.context.isRested
            let verified = health.context.isRestVerified
            VStack(spacing: Style.s12) {
                TrayGroup {
                    TrayKVRow(
                        key: "Rest status",
                        value: !rested ? "▲ \(health.context.restReason)" : (verified ? "● Confirmed at rest" : "○ HR unverified"),
                        valueColor: !rested ? Style.warn : (verified ? Style.ok : Style.ink2)
                    )
                    Divider().background(Style.line)
                    TrayKVRow(key: "Heart rate", value: health.context.heartRate.map { "\($0) bpm" } ?? "No recent sample")
                    Divider().background(Style.line)
                    TrayKVRow(key: "Resting HR", value: health.context.restingHeartRate.map { "\($0) bpm" } ?? "—")
                    Divider().background(Style.line)
                    TrayKVRow(key: "Steps (15m)", value: health.context.stepsLast15m.map(String.init) ?? "—")
                    Divider().background(Style.line)
                    TrayKVRow(key: "Last sleep", value: health.context.formattedSleep)
                    Divider().background(Style.line)
                    TrayKVRow(key: "Last meal", value: health.context.formattedLastMeal)
                    Divider().background(Style.line)
                    TrayKVRow(key: "Last workout", value: health.context.lastWorkoutSummary ?? "—")
                }

                if health.isAvailable {
                    Button {
                        CapnoUIHaptics.tapLight()
                        Task {
                            if health.hasRequestedMealAccess { await health.refresh() }
                            else { await health.requestAccessAndRefresh() }
                            await refreshSynthesisAndWidgets()
                        }
                    } label: {
                        Text(health.hasRequestedMealAccess ? "Refresh" : "Connect Health")
                            .font(Style.bodySemibold)
                            .foregroundStyle(Style.ink)
                            .frame(maxWidth: .infinity)
                            .frame(height: Style.ctaHeight)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
            }

        case .reminders:
            VStack(alignment: .leading, spacing: Style.s12) {
                TrayGroup {
                    Toggle("After sleep (+5m)", isOn: Binding(
                        get: { reminders.morningSleepReminderEnabled },
                        set: { enabled in
                            reminders.morningSleepReminderEnabled = enabled
                            if enabled {
                                Task {
                                    let ok = await reminders.requestAuthorizationIfNeeded()
                                    if !ok { reminders.morningSleepReminderEnabled = false; return }
                                    if !health.hasRequestedMealAccess {
                                        await health.requestAccessAndRefresh()
                                    } else {
                                        health.startBackgroundObserversIfAuthorized()
                                    }
                                }
                            }
                        }
                    ))
                    .font(Style.body)
                    .tint(Style.ok)
                    .padding(.horizontal, Style.s16)
                    .frame(minHeight: Style.touchMin)

                    Divider().background(Style.line)

                    Toggle("Morning fallback", isOn: Binding(
                        get: { reminders.morningFallbackEnabled },
                        set: { enabled in
                            reminders.morningFallbackEnabled = enabled
                            if enabled {
                                Task {
                                    let ok = await reminders.requestAuthorizationIfNeeded()
                                    if !ok { reminders.morningFallbackEnabled = false; return }
                                    await reminders.refreshFallbackReminder(alreadyBreathedToday: store.hasAnyRealMorningBreathToday())
                                }
                            }
                        }
                    ))
                    .font(Style.body)
                    .tint(Style.ok)
                    .padding(.horizontal, Style.s16)
                    .frame(minHeight: Style.touchMin)

                    if reminders.morningFallbackEnabled {
                        Divider().background(Style.line)
                        DatePicker(
                            "Fallback time",
                            selection: Binding(
                                get: { reminders.morningFallbackTime },
                                set: { reminders.morningFallbackTime = $0 }
                            ),
                            displayedComponents: .hourAndMinute
                        )
                        .font(Style.body)
                        .padding(.horizontal, Style.s16)
                        .frame(minHeight: Style.touchMin)
                    }

                    Divider().background(Style.line)

                    Toggle("After meals (+60m)", isOn: Binding(
                        get: { reminders.postMealReminderEnabled },
                        set: { enabled in
                            reminders.postMealReminderEnabled = enabled
                            if enabled {
                                Task {
                                    let ok = await reminders.requestAuthorizationIfNeeded()
                                    if !ok { reminders.postMealReminderEnabled = false; return }
                                    if !health.hasRequestedMealAccess {
                                        await health.requestAccessAndRefresh()
                                    } else {
                                        health.startBackgroundObserversIfAuthorized()
                                    }
                                }
                            }
                        }
                    ))
                    .font(Style.body)
                    .tint(Style.ok)
                    .padding(.horizontal, Style.s16)
                    .frame(minHeight: Style.touchMin)
                }

                Text("For exact alarm timing, add “Schedule Morning Breath” in Shortcuts.")
                    .font(Style.meta)
                    .foregroundStyle(Style.ink3)
            }

        case .icloudExport:
            VStack(spacing: Style.s12) {
                TrayGroup {
                    TrayKVRow(
                        key: "iCloud Drive",
                        value: store.iCloudStatus.label,
                        valueColor: {
                            if case .synced = store.iCloudStatus { return Style.ok }
                            return Style.ink2
                        }()
                    )
                    Divider().background(Style.line)
                    TrayKVRow(key: "Folder", value: "iCloud Drive / Capno")
                    Divider().background(Style.line)
                    TrayKVRow(key: "Files", value: "store.json · readings.csv")
                }

                if !store.readings.isEmpty {
                    Picker("Export format", selection: $exportFormat) {
                        ForEach(ExportFormat.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: exportFormat) { _, _ in exportCopied = false }
                }

                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: Style.s8) {
                        Button {
                            CapnoUIHaptics.tapLight()
                            Task {
                                await store.syncWithICloud()
                                await refreshSynthesisAndWidgets()
                            }
                        } label: {
                            Text("Sync")
                                .font(Style.bodySemibold)
                                .foregroundStyle(Style.ink)
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)

                        if !store.readings.isEmpty {
                            Button {
                                CapnoUIHaptics.success()
                                UIPasteboard.general.string = exportPayloadText
                                triggerBriefCopyConfirmation()
                            } label: {
                                Group {
                                    if exportCopied {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundStyle(Style.ok)
                                    } else {
                                        Text("Copy")
                                            .font(Style.bodySemibold)
                                            .foregroundStyle(Style.ink)
                                    }
                                }
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: .capsule)
                            .accessibilityLabel("Copy export")

                            ShareLink(item: exportPayloadText) {
                                Text("Share")
                                    .font(Style.bodySemibold)
                                    .foregroundStyle(Style.tintInk)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: Style.ctaHeight)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.tint(Style.ctaGlassTint).interactive(), in: .capsule)
                        }
                    }
                }
            }

        case .measurement:
            let defaultK = Int((BreathSessionEngine.defaultInhaleVolume / 1000.0).rounded())
            let volLabel = store.learnedBreathCount >= 3
                ? String(format: "Auto · %.1fk (%d breaths)", store.targetInhaleVolume / 1000.0, store.learnedBreathCount)
                : "Default · \(defaultK)k (\(store.learnedBreathCount)/3)"
            VStack(alignment: .leading, spacing: Style.s12) {
                TrayGroup {
                    TrayKVRow(key: "Slice method", value: "Fixed 45k–65k (v1)")
                    Divider().background(Style.line)
                    TrayKVRow(key: "Exhale window", value: "45k–65k flow counts")
                    Divider().background(Style.line)
                    TrayKVRow(key: "70–90% ref", value: "Retained in exports")
                    Divider().background(Style.line)
                    TrayKVRow(key: "Inhale target", value: volLabel)
                    Divider().background(Style.line)
                    Toggle(
                        InsightSynthesizer.isAppleIntelligenceAvailable ? "Apple Intelligence summary" : "On-device summary",
                        isOn: Binding(
                            get: { store.aiSummaryEnabled },
                            set: { enabled in
                                store.aiSummaryEnabled = enabled
                                Task { await refreshSynthesisAndWidgets() }
                            }
                        )
                    )
                    .font(Style.body)
                    .tint(Style.ok)
                    .padding(.horizontal, Style.s16)
                    .frame(minHeight: Style.touchMin)
                }

                Text("Measures a fixed 45k–65k flow slice so stopping early won't shift CO₂.")
                    .font(Style.meta)
                    .foregroundStyle(Style.ink3)
            }

        case .repeatability:
            let summary = store.repeatabilitySummary()
            VStack(alignment: .leading, spacing: Style.s12) {
                if let summary, summary.hasEligiblePairs {
                    TrayGroup {
                        TrayKVRow(key: "Typical diff (median |Δ|)", value: summary.formattedMedianAbs)
                        Divider().background(Style.line)
                        TrayKVRow(key: "Signed bias (2nd − 1st)", value: summary.formattedSignedBias)
                        Divider().background(Style.line)
                        TrayKVRow(key: "Eligible mornings", value: summary.sampleCountLabel)
                    }

                    TrayGroup {
                        ForEach(Array(summary.pairs.prefix(5).enumerated()), id: \.element.id) { idx, p in
                            if idx > 0 { Divider().background(Style.line) }
                            let v1 = p.first.fixedFlowCO2.map { String(format: "%.2f%%", $0) } ?? "—"
                            let v2 = p.second.fixedFlowCO2.map { String(format: "%.2f%%", $0) } ?? "—"
                            HStack(spacing: Style.s8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(p.second.formattedDate)
                                        .font(Style.bodySemibold)
                                        .foregroundStyle(Style.ink)
                                    Text("\(v1) → \(v2) · \(p.formattedGap)")
                                        .font(Style.meta.monospacedDigit())
                                        .foregroundStyle(Style.ink2)
                                }
                                Spacer()
                                Text(p.formattedSignedDelta)
                                    .font(Style.bodySemibold.monospacedDigit())
                                    .foregroundStyle(Style.ink)
                            }
                            .padding(.horizontal, Style.s16)
                            .padding(.vertical, 10)
                        }
                    }
                } else {
                    Text("Use Save & Repeat after a rested, fasted morning breath to track 2-minute repeatability (1 pair per morning).")
                        .font(Style.body)
                        .foregroundStyle(Style.ink2)
                }

                if let summary, !summary.excludedAttempts.isEmpty {
                    TrayGroup {
                        TrayNavRow(
                            title: "Excluded attempts (\(summary.excludedAttempts.count))",
                            subtitle: "Saved in log, excluded from stats"
                        ) { pushTray(.excludedAttempts) }
                    }
                }
            }

        case .excludedAttempts:
            let excluded = store.repeatabilitySummary()?.excludedAttempts ?? []
            VStack(alignment: .leading, spacing: Style.s12) {
                TrayGroup {
                    ForEach(Array(excluded.prefix(8).enumerated()), id: \.element.id) { idx, ex in
                        if idx > 0 { Divider().background(Style.line) }
                        HStack(spacing: Style.s8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ex.second.formattedDate)
                                    .font(Style.bodySemibold)
                                    .foregroundStyle(Style.ink)
                                Text("\(ex.reason) · \(ex.formattedGap)")
                                    .font(Style.meta)
                                    .foregroundStyle(Style.warn)
                            }
                            Spacer()
                            Text(ex.second.fixedFlowCO2.map { String(format: "%.2f%%", $0) } ?? "—")
                                .font(Style.bodySemibold.monospacedDigit())
                                .foregroundStyle(Style.ink2)
                        }
                        .padding(.horizontal, Style.s16)
                        .padding(.vertical, 10)
                    }
                }
                Text("Saved in your log and exports, excluded from repeatability.")
                    .font(Style.meta)
                    .foregroundStyle(Style.ink3)
            }

        case .nonRestGuard:
            VStack(alignment: .leading, spacing: Style.s12) {
                TrayGroup {
                    TrayKVRow(key: "Rest gate", value: health.context.restReason, valueColor: Style.warn)
                }
                Text("Rest 3–5 min to count toward your morning pair.")
                    .font(Style.meta)
                    .foregroundStyle(Style.ink2)
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: Style.s8) {
                        Button {
                            CapnoUIHaptics.trayClose()
                            trayStack.removeAll()
                            Task {
                                await health.refreshIfAuthorized()
                                await refreshSynthesisAndWidgets()
                            }
                        } label: {
                            Text("Wait")
                                .font(Style.bodySemibold)
                                .foregroundStyle(Style.tintInk)
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.tint(Style.ctaGlassTint).interactive(), in: .capsule)

                        Button {
                            CapnoUIHaptics.primaryCommand()
                            trayStack.removeAll()
                            showBreathLive = true
                        } label: {
                            Text("Record Anyway")
                                .font(Style.bodySemibold)
                                .foregroundStyle(Style.ink)
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                }
            }
        }
    }

    // MARK: - Synthesis + Widget Sync

    private func refreshSynthesisAndWidgets() async {
        let fixedList = store.fixedWindowReadings(inDays: 365)
        guard let latest = fixedList.first, let latestFixed = latest.fixedFlowCO2 else {
            synthesisLine = nil
            store.pushWidgetSnapshot(health: health.context, synthesis: nil)
            return
        }
        let rep = store.repeatabilitySummary()
        let facts = InsightSynthesizer.SummaryFacts(
            latestCO2: latestFixed,
            latestTag: latest.tag.rawValue,
            fasted7dAvg: store.fastedAverage(inDays: 7),
            repeatMedianAbsDiffPP: rep?.medianAbsDiffPP,
            repeatMorningCount: rep?.morningCount ?? 0,
            sleepFormatted: latest.health.sleepMinutes != nil ? latest.health.formattedSleep : health.context.formattedSleep,
            workoutSummary: latest.health.lastWorkoutSummary ?? health.context.lastWorkoutSummary,
            rested: latest.rested,
            readingCount: fixedList.count
        )

        if store.aiSummaryEnabled {
            if store.document.cachedSynthesisKey == facts.cacheKey, let cached = store.document.cachedSynthesis {
                synthesisLine = cached
            } else {
                synthesisLine = InsightSynthesizer.deterministicFallback(for: facts)
                let generated = await InsightSynthesizer.synthesize(facts: facts)
                synthesisLine = generated
                store.setCachedSynthesis(generated, key: facts.cacheKey)
            }
        } else {
            synthesisLine = nil
        }

        store.pushWidgetSnapshot(health: health.context, synthesis: synthesisLine)
    }
}

// MARK: - Standalone Export Sheet (used from ReadingDetailView)

struct ExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let readings: [BreathReading]
    let wandName: String?

    @State private var format: ExportFormat = .csv
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var sheetHeight: CGFloat = 390

    private var payloadText: String {
        switch format {
        case .csv: return CapnoExporter.csv(readings: readings)
        case .json: return CapnoExporter.rawJSON(readings: readings, wandName: wandName)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                CapnoCanvasBackground()

                VStack(alignment: .leading, spacing: Style.s12) {
                    Picker("Export format", selection: $format) {
                        ForEach(ExportFormat.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: format) { _, _ in
                        copyResetTask?.cancel()
                        copied = false
                    }

                    ScrollView([.horizontal, .vertical]) {
                        Text(payloadText)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(Style.ink)
                            .padding(Style.s12)
                    }
                    .frame(height: 190)
                    .background(Style.cardBackdrop, in: RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous))
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: Style.rMedium, style: .continuous))

                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: Style.s8) {
                            Button {
                                CapnoUIHaptics.success()
                                UIPasteboard.general.string = payloadText
                                copyResetTask?.cancel()
                                copied = true
                                copyResetTask = Task { @MainActor in
                                    try? await Task.sleep(for: .milliseconds(1200))
                                    if !Task.isCancelled { copied = false }
                                }
                            } label: {
                                Group {
                                    if copied {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundStyle(Style.tintInk)
                                    } else {
                                        Text("Copy")
                                            .font(Style.bodySemibold)
                                            .foregroundStyle(Style.tintInk)
                                    }
                                }
                                .frame(maxWidth: .infinity)
                                .frame(height: Style.ctaHeight)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.tint(Style.ctaGlassTint).interactive(), in: .capsule)
                            .accessibilityLabel("Copy export")

                            ShareLink(item: payloadText) {
                                Text("Share")
                                    .font(Style.bodySemibold)
                                    .foregroundStyle(Style.ink)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: Style.ctaHeight)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: .capsule)
                        }
                    }
                }
                .padding(.horizontal, Style.gutter)
                .padding(.top, Style.s8)
                .padding(.bottom, Style.s16)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { h in
                    sheetHeight = max(320, h + 64)
                }
            }
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }.font(Style.bodySemibold)
                }
            }
        }
        .presentationDetents([.height(sheetHeight), .large])
        .presentationDragIndicator(.visible)
    }
}
