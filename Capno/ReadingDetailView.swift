import SwiftUI

struct ReadingDetailView: View {
    let reading: BreathReading
    let fastedBaseline: BreathReading?
    let wandName: String?
    let synthesisLine: String?
    var onTagChanged: ((BreathTag) -> Void)? = nil

    @State private var chartMode: CapnogramMode = .co2
    @State private var showExport = false

    var body: some View {
        let heroShape = RoundedRectangle(cornerRadius: Style.rCard, style: .continuous)

        ZStack {
            CapnoCanvasBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: Style.s16) {
                    // Hero + Capnogram Card
                    VStack(alignment: .leading, spacing: Style.s12) {
                        VStack(alignment: .leading, spacing: Style.s4) {
                            let pairPart = reading.pairLabel.map { " · \($0)" } ?? ""
                            Text("\(reading.formattedDate) · \(reading.tag.rawValue)\(pairPart)")
                                .font(Style.meta)
                                .foregroundStyle(Style.ink2)

                            HStack(alignment: .firstTextBaseline) {
                                if let fixed = reading.fixedFlowCO2 {
                                    Text(String(format: "%.2f%%", fixed))
                                        .font(Style.metric)
                                        .foregroundStyle(Style.ink)
                                    Spacer()
                                    Text("45k–65k slice")
                                        .font(Style.metaSemibold)
                                        .foregroundStyle(Style.ok)
                                } else if reading.isIncompleteExhale {
                                    Text("—")
                                        .font(Style.metric)
                                        .foregroundStyle(Style.ink2)
                                    Spacer()
                                    Text("Incomplete (<65k)")
                                        .font(Style.metaSemibold)
                                        .foregroundStyle(Style.warn)
                                } else {
                                    Text(String(format: "%.2f%%", reading.effectiveRelativeCO2 ?? reading.plateauCO2))
                                        .font(Style.metric)
                                        .foregroundStyle(Style.ink)
                                    Spacer()
                                    Text("Legacy (70–90%)")
                                        .font(Style.metaSemibold)
                                        .foregroundStyle(Style.ink2)
                                }
                            }

                            let refPart = reading.effectiveRelativeCO2.map { String(format: " · 70–90%% ref %.2f%%", $0) } ?? ""
                            Text(String(format: "Peak %.2f%%%@", reading.peakCO2, refPart))
                                .font(Style.meta.monospacedDigit())
                                .foregroundStyle(Style.ink2)
                        }

                        Picker("Chart mode", selection: $chartMode) {
                            ForEach(availableModes) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)

                        CapnogramChart(
                            points: reading.curve,
                            plateauCO2: reading.fixedFlowCO2,
                            peakCO2: reading.peakCO2,
                            vol70Time: reading.fixedFlowCO2 != nil ? reading.vol70Time : nil,
                            vol90Time: reading.fixedFlowCO2 != nil ? reading.vol90Time : nil,
                            comparePoints: fastedBaseline?.curve,
                            comparePeak: fastedBaseline?.peakCO2,
                            mode: chartMode,
                            showLabels: true,
                            height: 168
                        )

                        if let synthesisLine, !synthesisLine.isEmpty {
                            Text(synthesisLine)
                                .font(Style.meta)
                                .foregroundStyle(Style.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(Style.s16)
                    .background(Style.cardBackdrop, in: heroShape)
                    .clipShape(heroShape)
                    .glassEffect(.regular, in: heroShape)

                    // Provenance & Health Context Card
                    VStack(spacing: 0) {
                        TrayGroup {
                            if let onTagChanged {
                                HStack(spacing: Style.s12) {
                                    Text("Tag")
                                        .font(Style.body)
                                        .foregroundStyle(Style.ink2)
                                    Spacer(minLength: Style.s8)
                                    Picker("Tag", selection: Binding(
                                        get: { reading.tag },
                                        set: { newTag in
                                            CapnoUIHaptics.selectTick()
                                            onTagChanged(newTag)
                                        }
                                    )) {
                                        ForEach(BreathTag.allCases) { tag in
                                            Text(tag.rawValue).tag(tag)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .tint(Style.tint)
                                }
                                .padding(.horizontal, Style.s16)
                                .frame(minHeight: Style.touchMin)
                                Divider().background(Style.line)
                            }
                            TrayKVRow(
                                key: "Slice method",
                                value: reading.algorithmVersion == BreathReading.currentAlgorithmVersion
                                    ? "Fixed 45k–65k (v1)"
                                    : (reading.algorithmVersion ?? "Legacy 70–90%")
                            )
                            if reading.isSimulated == true {
                                Divider().background(Style.line)
                                TrayKVRow(key: "Source", value: "Simulated wand")
                            }
                            if let rel = reading.effectiveRelativeCO2 {
                                Divider().background(Style.line)
                                TrayKVRow(key: "70–90% ref CO₂", value: String(format: "%.2f%%", rel))
                            }
                            Divider().background(Style.line)
                            TrayKVRow(key: "Plateau slope", value: reading.formattedSlope)
                            if let ticks = reading.exhaleFlowTicks {
                                Divider().background(Style.line)
                                let kStr = String(format: "%.1fk", ticks / 1000.0)
                                TrayKVRow(
                                    key: "Exhale flow",
                                    value: reading.isIncompleteExhale ? "Incomplete · \(kStr) / 65k" : "\(kStr) counts",
                                    valueColor: reading.isIncompleteExhale ? Style.warn : Style.ink
                                )
                            }
                            Divider().background(Style.line)
                            TrayKVRow(key: "Maneuver", value: String(format: "%.1f s in · %.1f s hold · %.1f s out", reading.inhaleSeconds, reading.holdSeconds, reading.exhaleSeconds))
                            Divider().background(Style.line)
                            TrayKVRow(key: "Quality", value: reading.qualityLabel)
                            Divider().background(Style.line)
                            TrayKVRow(key: "Room baseline", value: String(format: "%.2f%% CO₂", reading.ambientCO2))
                            Divider().background(Style.line)
                            if let hr = reading.health.heartRate {
                                let rhrStr = reading.health.restingHeartRate.map { " (\($0) resting)" } ?? ""
                                TrayKVRow(key: "Heart rate", value: "\(hr) bpm\(rhrStr)", valueColor: reading.rested ? Style.ink : Style.warn)
                            } else {
                                TrayKVRow(key: "Heart rate", value: "—")
                            }
                            Divider().background(Style.line)
                            TrayKVRow(key: "Sleep", value: reading.health.formattedSleep)
                            Divider().background(Style.line)
                            TrayKVRow(key: "Last meal", value: reading.health.formattedLastMeal)
                            Divider().background(Style.line)
                            TrayKVRow(key: "Last workout", value: reading.health.lastWorkoutSummary ?? "—")
                        }
                    }
                    .padding(10)
                    .background(Style.cardBackdrop, in: heroShape)
                    .clipShape(heroShape)
                    .glassEffect(.regular, in: heroShape)
                }
                .padding(.horizontal, Style.gutter)
                .padding(.vertical, Style.s12)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Reading")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Export") { showExport = true }
                    .font(Style.bodySemibold)
            }
        }
        .sheet(isPresented: $showExport) {
            ExportSheet(readings: [reading], wandName: wandName)
        }
    }

    private var availableModes: [CapnogramMode] {
        fastedBaseline != nil ? [.co2, .vsFasted, .flow] : [.co2, .flow]
    }
}
