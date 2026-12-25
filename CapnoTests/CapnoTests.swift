import Foundation
import Testing
@testable import Capno

@Suite("Capno v2 Core Tests")
struct CapnoTests {

    @Test("Parses real captured Lumen BLE packets")
    func parseRealPackets() {
        let warmup = LumenProtocol.parse(Data("5002023454000001-036".utf8))
        #expect(warmup == .telemetry(.init(flow: 20, sub: 2, baseline: 3454, co2Percent: 0.00, sequence: 1, rawIR: -36)))

        let inhale = LumenProtocol.parse(Data("48243122570191840131".utf8))
        #expect(inhale == .telemetry(.init(flow: -1757, sub: 1, baseline: 2257, co2Percent: 0.19, sequence: 184, rawIR: 131)))

        let exhale = LumenProtocol.parse(Data("51145222355413491446".utf8))
        #expect(exhale == .telemetry(.init(flow: 1145, sub: 2, baseline: 2235, co2Percent: 5.41, sequence: 349, rawIR: 1446)))

        let peak = LumenProtocol.parse(Data("50023022356974021665".utf8))
        #expect(peak == .telemetry(.init(flow: 23, sub: 0, baseline: 2235, co2Percent: 6.97, sequence: 402, rawIR: 1665)))

        #expect(LumenProtocol.parse(Data("FW00000000000001\0   ".utf8)) == .firmware("FW00000000000001"))
        #expect(LumenProtocol.parse(Data("SN00000001\0         ".utf8)) == .serial("SN00000001"))
        #expect(LumenProtocol.parse(Data("F0001040008004001\0  ".utf8)) == .factoryConfig("F0001040008004001"))
    }

    @Test("Flow zone classification catches too soft, in zone, too hard, and keeps hold calm")
    func flowZoneClassification() {
        #expect(BreathSessionEngine.evaluateFlow(phase: .inhale, flow: -600).zone == .tooSoft)
        #expect(BreathSessionEngine.evaluateFlow(phase: .inhale, flow: -1350).zone == .inZone)
        #expect(BreathSessionEngine.evaluateFlow(phase: .inhale, flow: -2500).zone == .tooHard)

        // Hold stays calm even if wand is moved out of mouth
        #expect(BreathSessionEngine.evaluateFlow(phase: .hold, flow: 15).zone == .still)
        #expect(BreathSessionEngine.evaluateFlow(phase: .hold, flow: -260).zone == .still)

        #expect(BreathSessionEngine.evaluateFlow(phase: .exhale, flow: 450).zone == .tooSoft)
        #expect(BreathSessionEngine.evaluateFlow(phase: .exhale, flow: 1200).zone == .inZone)
        #expect(BreathSessionEngine.evaluateFlow(phase: .exhale, flow: 1850).zone == .tooHard)
    }

    @Test("Auto-tare eliminates per-session zero-flow drift (e.g. -256 offset)")
    func autoTareEliminatesZeroFlowDrift() {
        let baseFrames = RealBreathReplay.makeFrames()
        let driftedFrames = baseFrames.map { f in
            LumenProtocol.Frame(
                flow: f.flow - 256,
                sub: f.sub,
                baseline: f.baseline,
                co2Percent: f.co2Percent,
                sequence: f.sequence,
                rawIR: f.rawIR
            )
        }

        var cleanEngine = BreathSessionEngine()
        for f in baseFrames { _ = cleanEngine.ingest(f) }
        let clean = cleanEngine.buildReading(tag: .resting, health: HealthContext(heartRate: 56, restingHeartRate: 54))

        var driftedEngine = BreathSessionEngine()
        var sawLeakDuringHold = false
        for f in driftedFrames {
            _ = driftedEngine.ingest(f)
            if driftedEngine.phase == .hold && driftedEngine.feedback.zone == .leak {
                sawLeakDuringHold = true
            }
        }
        let drifted = driftedEngine.buildReading(tag: .resting, health: HealthContext(heartRate: 56, restingHeartRate: 54))

        #expect(abs(driftedEngine.flowZeroOffset - (-256)) <= 20)
        #expect(sawLeakDuringHold == false)
        #expect(abs(drifted.plateauCO2 - clean.plateauCO2) < 0.05)
        #expect(abs(drifted.inZonePercent - clean.inZonePercent) <= 5)
    }

    @Test("Provisional 45k–65k fixed flow slice is prefix-invariant, never accepts partial window, and records slope + 70–90% ref")
    func fixedFlowSlicePrefixInvarianceAndComparison() {
        // Boundary checks matching independent verification script
        let exact = BreathSessionEngine.fixedFlowSlice(points: [
            CapnogramPoint(t: 0.1, flow: 45_000, co2: 5.0),
            CapnogramPoint(t: 0.2, flow: 20_000, co2: 5.0)
        ])
        #expect(exact.slice?.sampleMean == 5.0)

        let justShort = BreathSessionEngine.fixedFlowSlice(points: [
            CapnogramPoint(t: 0.1, flow: 45_000, co2: 5.0),
            CapnogramPoint(t: 0.2, flow: 19_999, co2: 5.0)
        ])
        #expect(justShort.slice == nil)

        // Complete breath from real Lumen replay
        var engine = BreathSessionEngine()
        for f in RealBreathReplay.makeFrames() { _ = engine.ingest(f) }
        let complete = engine.buildReading(
            tag: .resting,
            health: HealthContext(heartRate: 56, restingHeartRate: 54, stepsLast15m: 12, sleepMinutes: 444)
        )
        #expect(complete.algorithmVersion == "fixed-flow-45k-65k-v1")
        #expect(complete.fixedWindowReached == true)
        #expect(complete.fixedFlowCO2 != nil)
        #expect(complete.isIncompleteExhale == false)
        #expect(complete.relativeVolCO2 != nil)
        #expect(complete.plateauSlopePctPerSec != nil)
        #expect(abs(complete.peakCO2 - 6.97) < 0.02)

        // Prefix sweep on exhalePoints: EVERY prefix with totalCounts >= 65k produces identical sampleMean!
        let activeExhale = engine.exhalePoints.filter { $0.flow >= 200 }
        let fullSlice = BreathSessionEngine.fixedFlowSlice(points: activeExhale).slice
        #expect(fullSlice != nil)
        for end in 0...activeExhale.count {
            let prefix = Array(activeExhale.prefix(end))
            let (counts, slice) = BreathSessionEngine.fixedFlowSlice(points: prefix)
            if counts >= BreathSessionEngine.fixedFlowHigh {
                #expect(slice == fullSlice)
            } else {
                #expect(slice == nil)
            }
        }

        // Truncated incomplete exhale (~45% volume -> < 65k counts -> fixedFlowCO2 MUST be nil!)
        var shortEngine = BreathSessionEngine()
        for f in RealBreathReplay.makeFrames(exhaleFraction: 0.45) { _ = shortEngine.ingest(f) }
        let shortReading = shortEngine.buildReading(
            tag: .fasted,
            health: HealthContext(heartRate: 54, restingHeartRate: 54)
        )
        #expect(shortReading.fixedWindowReached == false)
        #expect(shortReading.fixedFlowCO2 == nil)
        #expect(shortReading.isIncompleteExhale == true)
        #expect(shortReading.isEligibleFixedWindowReading == false)
        #expect(shortReading.qualityLabel.contains("Incomplete"))
        #expect((shortReading.rawFrames?.count ?? 0) > 150)

        // CSV export MUST leave fixed_co2_45k_65k_pct empty for incomplete exhale while keeping rel_co2_70_90_pct
        let csvLines = CapnoExporter.csv(readings: [shortReading]).components(separatedBy: "\n")
        #expect(csvLines.count == 2)
        let cols = csvLines[0].components(separatedBy: ",")
        let vals = csvLines[1].components(separatedBy: ",")
        let fixedIdx = cols.firstIndex(of: "fixed_co2_45k_65k_pct")!
        let relIdx = cols.firstIndex(of: "rel_co2_70_90_pct")!
        #expect(vals[fixedIdx].isEmpty)
        #expect(!vals[relIdx].isEmpty)
    }

    @Test("Morning repeatability enforces all 6 eligibility gates, 1 pair/morning, and preserves disagreements & retry attempts")
    @MainActor
    func strictMorningRepeatabilityNegativeAndPositiveCases() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("CapnoRepStrict-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = CapnoStore(directory: tmp, enableICloud: false, syncWidgets: false)

        let restedHealth = HealthContext(heartRate: 53, restingHeartRate: 54, stepsLast15m: 10, sleepMinutes: 460)
        let nonRestHealth = HealthContext(heartRate: 88, restingHeartRate: 54, stepsLast15m: 400)
        let cal = Calendar.current
        let day1Morning = cal.date(bySettingHour: 7, minute: 30, second: 0, of: Date().addingTimeInterval(-86400 * 2))!
        let day1Evening = cal.date(bySettingHour: 19, minute: 30, second: 0, of: Date().addingTimeInterval(-86400 * 2))!
        let day2Morning = day1Morning.addingTimeInterval(86400)

        func makeReading(
            scale: Double = 1.0,
            exhaleFraction: Double = 1.0,
            tag: BreathTag = .fasted,
            health: HealthContext? = nil,
            isSimulated: Bool = false,
            repeatSessionID: UUID? = nil,
            at date: Date
        ) -> BreathReading {
            var eng = BreathSessionEngine()
            for f in RealBreathReplay.makeFrames(scaleCO2: scale, exhaleFraction: exhaleFraction) { _ = eng.ingest(f) }
            return eng.buildReading(
                tag: tag,
                health: health ?? restedHealth,
                isSimulated: isSimulated,
                repeatSessionID: repeatSessionID,
                now: date
            )
        }

        // NEGATIVE 1: Two evening post-meal breaths (2 min apart, even inside explicit repeat session) -> NOT a morning repeat
        let pmSession = UUID()
        let pm1 = makeReading(scale: 1.0, tag: .postMeal, repeatSessionID: pmSession, at: day1Evening)
        store.add(pm1)
        var pm2 = makeReading(scale: 0.99, tag: .postMeal, repeatSessionID: pmSession, at: day1Evening.addingTimeInterval(125))
        let pmSug = store.detectPairingSuggestion(for: pm2, explicitRepeatTargetID: pm1.id)
        pm2.pairedReadingID = pmSug?.targetID
        pm2.pairKind = .repeatability
        pm2.pairDeltaCO2 = pmSug?.deltaCO2
        store.add(pm2)
        // Without explicitRepeatTargetID, 2-min spacing does NOT accidentally auto-pair into repeatability
        let adHocPostMeal = makeReading(scale: 0.98, tag: .postMeal, at: day1Evening.addingTimeInterval(240))
        #expect(store.detectPairingSuggestion(for: adHocPostMeal) == nil)
        #expect(store.repeatabilitySummary()?.hasEligiblePairs == false)
        #expect(store.repeatabilitySummary()?.morningCount == 0)

        // NEGATIVE 2: Simulated fasted repeat pair -> excluded from repeatability AND fasted average
        let simSession = UUID()
        let sim1 = makeReading(scale: 0.90, tag: .fasted, isSimulated: true, repeatSessionID: simSession, at: day1Morning.addingTimeInterval(-3600))
        store.add(sim1)
        var sim2 = makeReading(scale: 0.91, tag: .fasted, isSimulated: true, repeatSessionID: simSession, at: day1Morning.addingTimeInterval(-3470))
        sim2.pairedReadingID = sim1.id
        sim2.pairKind = .repeatability
        store.add(sim2)
        #expect(store.repeatabilitySummary()?.hasEligiblePairs == false)
        #expect(store.fastedAverage(inDays: 30) == nil)
        #expect(!store.fixedWindowReadings(inDays: 30).contains(where: { $0.id == sim1.id || $0.id == sim2.id }))

        // NEGATIVE 3 + RETRY PRESERVATION: Morning Day 1 Breath 1 -> incomplete Breath 2 saved via retry -> complete Breath 2 succeeds
        let m1Session = UUID()
        let d1b1 = makeReading(scale: 0.90, tag: .fasted, repeatSessionID: m1Session, at: day1Morning)
        store.add(d1b1)

        // Incomplete 2nd breath attempt (<65k) saved before retry
        var failedRetry = makeReading(scale: 0.90, exhaleFraction: 0.45, tag: .fasted, repeatSessionID: m1Session, at: day1Morning.addingTimeInterval(120))
        let failedSug = store.detectPairingSuggestion(for: failedRetry, explicitRepeatTargetID: d1b1.id)
        #expect(failedSug?.deltaCO2 == nil) // NEVER compute bogus delta from fallback
        failedRetry.pairedReadingID = failedSug?.targetID
        failedRetry.pairKind = .repeatability
        failedRetry.pairDeltaCO2 = failedSug?.deltaCO2
        failedRetry.pairLabel = failedSug?.label
        store.recordRetryAttempt(failedRetry)

        // Failed attempt is preserved with full raw telemetry, yet NOT counted in eligible repeatability!
        let preservedFailed = store.readings.first(where: { $0.id == failedRetry.id })
        #expect(preservedFailed != nil)
        #expect((preservedFailed?.rawFrames?.count ?? 0) > 150)
        #expect(preservedFailed?.fixedFlowCO2 == nil)
        #expect(store.repeatabilitySummary()?.hasEligiblePairs == false)
        #expect(store.repeatabilitySummary()?.excludedAttempts.contains(where: { $0.id == failedRetry.id && $0.reason.contains("Incomplete") }) == true)

        // Retry Breath 2 succeeds with a large disagreement (-0.60 pp) -> preserved & counted as Day 1 eligible pair
        var d1b2 = makeReading(scale: 0.80, tag: .fasted, repeatSessionID: m1Session, at: day1Morning.addingTimeInterval(210))
        let d1Sug = store.detectPairingSuggestion(for: d1b2, explicitRepeatTargetID: d1b1.id)
        #expect(d1Sug?.kind == .repeatability)
        #expect((d1Sug?.deltaCO2 ?? 0) < -0.3)
        d1b2.pairedReadingID = d1Sug?.targetID
        d1b2.pairKind = .repeatability
        d1b2.pairDeltaCO2 = d1Sug?.deltaCO2
        d1b2.pairLabel = d1Sug?.label
        store.add(d1b2)

        // NEGATIVE 4: Third consecutive breath / second repeat session on the SAME morning -> strictly 1 pair/morning!
        let m1ExtraSession = UUID()
        let d1Extra1 = makeReading(scale: 0.90, tag: .fasted, repeatSessionID: m1ExtraSession, at: day1Morning.addingTimeInterval(600))
        store.add(d1Extra1)
        var d1Extra2 = makeReading(scale: 0.90, tag: .fasted, repeatSessionID: m1ExtraSession, at: day1Morning.addingTimeInterval(730))
        d1Extra2.pairedReadingID = d1Extra1.id
        d1Extra2.pairKind = .repeatability
        store.add(d1Extra2)

        let afterDay1 = store.repeatabilitySummary()
        #expect(afterDay1?.morningCount == 1)
        #expect(afterDay1?.pairCount == 1)
        #expect(afterDay1?.pairs.first?.id == d1b2.id) // earliest eligible pair on Day 1 wins
        #expect(afterDay1?.excludedAttempts.contains(where: { $0.id == d1Extra2.id && $0.reason.contains("Extra same-morning") }) == true)

        // NEGATIVE 5: Non-rested repeat session -> excluded
        let nrSession = UUID()
        let nr1 = makeReading(scale: 0.90, tag: .fasted, health: nonRestHealth, repeatSessionID: nrSession, at: day2Morning.addingTimeInterval(-1800))
        store.add(nr1)
        var nr2 = makeReading(scale: 0.90, tag: .fasted, health: nonRestHealth, repeatSessionID: nrSession, at: day2Morning.addingTimeInterval(-1670))
        nr2.pairedReadingID = nr1.id
        nr2.pairKind = .repeatability
        store.add(nr2)
        #expect(store.repeatabilitySummary()?.morningCount == 1)

        // NEGATIVE 6: Algorithm version mismatch -> excluded
        let mismatchSession = UUID()
        var mm1 = makeReading(scale: 0.90, tag: .fasted, repeatSessionID: mismatchSession, at: day2Morning.addingTimeInterval(-900))
        mm1.algorithmVersion = "fixed-flow-legacy-test"
        store.add(mm1)
        var mm2 = makeReading(scale: 0.90, tag: .fasted, repeatSessionID: mismatchSession, at: day2Morning.addingTimeInterval(-770))
        mm2.pairedReadingID = mm1.id
        mm2.pairKind = .repeatability
        store.add(mm2)
        #expect(store.repeatabilitySummary()?.morningCount == 1)

        // POSITIVE Day 2 eligible morning pair (small +0.06 pp diff) -> both Day 1 disagreement and Day 2 preserved!
        let m2Session = UUID()
        let d2b1 = makeReading(scale: 0.90, tag: .fasted, repeatSessionID: m2Session, at: day2Morning)
        store.add(d2b1)
        var d2b2 = makeReading(scale: 0.91, tag: .fasted, repeatSessionID: m2Session, at: day2Morning.addingTimeInterval(130))
        let d2Sug = store.detectPairingSuggestion(for: d2b2, explicitRepeatTargetID: d2b1.id)
        d2b2.pairedReadingID = d2Sug?.targetID
        d2b2.pairKind = .repeatability
        d2b2.pairDeltaCO2 = d2Sug?.deltaCO2
        store.add(d2b2)

        let finalRep = store.repeatabilitySummary()
        #expect(finalRep?.morningCount == 2)
        #expect(finalRep?.pairCount == 2)
        #expect((finalRep?.medianAbsDiffPP ?? 0) > 0.25) // preserves Day 1 disagreement
        #expect((finalRep?.medianSignedBiasPP ?? 0) < 0)  // preserves signed direction
    }

    @Test("Rest gate flags recent workouts, high steps, and truly elevated HR without false-flagging normal seated morning HR")
    func restGateChecks() {
        #expect(HealthContext(heartRate: 56, restingHeartRate: 54, stepsLast15m: 20, minutesSinceWorkout: 180).isRested == true)
        #expect(HealthContext(heartRate: 80, restingHeartRate: 49, stepsLast15m: 0, minutesSinceWorkout: 180).isRested == true)
        #expect(HealthContext(heartRate: 89, restingHeartRate: 51, stepsLast15m: 0, minutesSinceWorkout: 180).isRested == true)
        #expect(HealthContext(heartRate: 58, restingHeartRate: 54, stepsLast15m: 15, minutesSinceWorkout: 12).isRested == false)
        #expect(HealthContext(heartRate: 64, restingHeartRate: 54, stepsLast15m: 420, minutesSinceWorkout: 180).isRested == false)
        #expect(HealthContext(heartRate: 96, restingHeartRate: 54, stepsLast15m: 10, minutesSinceWorkout: 180).isRested == false)
        #expect(HealthContext(heartRate: 102, restingHeartRate: nil, stepsLast15m: 0, minutesSinceWorkout: 180).isRested == false)
    }

    @Test("Adaptive cold-start warmup aligns to 20s (2 full 10s cycles) and warm wand stays at 10s")
    func adaptiveColdWarmupHoldsUntilChamberStabilizes() {
        var coldEngine = BreathSessionEngine()
        let coldFrames = RealBreathReplay.makeFrames(coldStart: true)
        for (idx, f) in coldFrames.enumerated() {
            _ = coldEngine.ingest(f)
            if idx == 120 { // 12.0s: cold wand must STILL be warming
                #expect(coldEngine.isColdStart == true)
                #expect(coldEngine.phase == .warmup)
            }
            if idx == 180 { // 18.0s: final settling exhale before 20.0s handoff
                #expect(coldEngine.phase == .warmup)
                #expect(coldEngine.calmCycleInhale == false)
            }
        }
        #expect(coldEngine.phase == .review)
        #expect(coldEngine.isColdStart == true)

        var warmEngine = BreathSessionEngine()
        let warmFrames = RealBreathReplay.makeFrames(coldStart: false)
        for (idx, f) in warmFrames.enumerated() {
            _ = warmEngine.ingest(f)
            if idx == 103 { // right after 10.0s warm start -> transitions cleanly to inhale
                #expect(warmEngine.isColdStart == false)
                #expect(warmEngine.phase == .inhale)
            }
        }
        #expect(warmEngine.phase == .review)
    }

    @Test("Atomic persistence recovers corrupt store via backup, drops carb/RER from CSV, and preserves both metrics")
    @MainActor
    func persistenceBackupAndExports() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("CapnoStore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = CapnoStore(directory: tmp, enableICloud: false, syncWidgets: false)

        var e = BreathSessionEngine()
        for f in RealBreathReplay.makeFrames() { _ = e.ingest(f) }
        let r1 = e.buildReading(tag: .fasted, health: HealthContext(heartRate: 54, restingHeartRate: 54))
        let r2 = e.buildReading(tag: .postMeal, health: HealthContext(heartRate: 60, restingHeartRate: 54))
        store.add(r1)
        store.add(r2)

        try Data("{corrupt".utf8).write(to: tmp.appendingPathComponent("store.json"))
        let recovered = CapnoStore(directory: tmp, enableICloud: false, syncWidgets: false)
        #expect(recovered.readings.count == 1)
        #expect(recovered.lastLoadWarning != nil)

        let csv = CapnoExporter.csv(readings: [r1])
        #expect(csv.contains("fixed_co2_45k_65k_pct"))
        #expect(csv.contains("rel_co2_70_90_pct"))
        #expect(csv.contains("algorithm_version"))
        #expect(csv.contains("is_simulated"))
        #expect(csv.contains("repeat_session_id"))
        #expect(csv.contains("plateau_slope_pp_per_s"))
        #expect(!csv.contains("est_carb_pct"))
        #expect(!csv.contains("est_rer"))

        let json = CapnoExporter.rawJSON(readings: [r1], wandName: "LUMEN_00000001")
        #expect(json.contains("LUMEN_00000001"))
        #expect(json.contains("fixed-flow-45k-65k-v1"))
        #expect(json.contains("rawFrames"))

        let fallback = InsightSynthesizer.deterministicFallback(for: .init(
            latestCO2: 5.53, latestTag: "Fasted", fasted7dAvg: 5.50,
            repeatMedianAbsDiffPP: 0.08, repeatMorningCount: 7,
            sleepFormatted: "7h 48m", workoutSummary: "42m run", rested: true, readingCount: 14
        ))
        #expect(fallback.contains("0.08 pp"))
        #expect(fallback.contains("7 mornings"))
    }

    @Test("Legacy v2 6.27% reading never populates fixed-window CO2, exports in rel_co2_70_90_pct only, and stays out of fixed-window trends")
    @MainActor
    func legacyV2StoreMigration() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("CapnoLegacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let legacyJSON = """
        {
          "version": 2,
          "calibration": { "fastedCO2": 4.5, "fastedCarbPct": 20, "carbCO2": 5.9, "carbAnchorPct": 55 },
          "readings": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "timestamp": "2026-12-20T17:09:45Z",
              "tag": "Fasted",
              "rested": true,
              "plateauCO2": 6.27,
              "peakCO2": 7.46,
              "weightedCO2": 5.65,
              "ambientCO2": 0.15,
              "estimatedCarbPct": 64,
              "estimatedRER": 0.89,
              "inhaleSeconds": 4.7,
              "holdSeconds": 10.1,
              "exhaleSeconds": 8.4,
              "inZonePercent": 73,
              "qualityLabel": "Uneven flow · 73% in zone",
              "health": {},
              "curve": []
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: tmp.appendingPathComponent("store.json"))
        let store = CapnoStore(directory: tmp, enableICloud: false, syncWidgets: false)
        #expect(store.readings.count == 1)
        #expect(store.lastLoadWarning == nil)

        let legacy = try #require(store.readings.first)
        #expect(legacy.fixedFlowCO2 == nil)
        #expect(legacy.effectiveRelativeCO2 == 6.27)
        #expect(legacy.isEligibleFixedWindowReading == false)

        // Excluded from fixed-window trends and fasted average
        #expect(store.fixedWindowReadings(inDays: 365).isEmpty)
        #expect(store.fastedAverage(inDays: 365) == nil)

        // CSV puts EMPTY in fixed_co2_45k_65k_pct and "6.27" in rel_co2_70_90_pct
        let lines = CapnoExporter.csv(readings: [legacy]).components(separatedBy: "\n")
        #expect(lines.count == 2)
        let header = lines[0].components(separatedBy: ",")
        let row = lines[1].components(separatedBy: ",")
        let fixedIdx = header.firstIndex(of: "fixed_co2_45k_65k_pct")!
        let relIdx = header.firstIndex(of: "rel_co2_70_90_pct")!
        let algoIdx = header.firstIndex(of: "algorithm_version")!
        #expect(row[fixedIdx] == "")
        #expect(row[relIdx] == "6.27")
        #expect(row[algoIdx] == "legacy-rel-70-90")
    }

    @Test("iCloud Drive sync writes store.json + readings.csv, restores after reinstall, merges cleanly, and respects deletes")
    @MainActor
    func iCloudDriveSyncMergeAndRestore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CapnoICloud-\(UUID().uuidString)")
        let localA = root.appendingPathComponent("localA", isDirectory: true)
        let localB = root.appendingPathComponent("localB", isDirectory: true)
        let cloud = root.appendingPathComponent("iCloudCapno", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var e = BreathSessionEngine()
        for f in RealBreathReplay.makeFrames() { _ = e.ingest(f) }
        let t1 = Date().addingTimeInterval(-3600)
        let t2 = Date().addingTimeInterval(-1800)
        let r1 = e.buildReading(tag: .fasted, health: HealthContext(heartRate: 54, restingHeartRate: 54), now: t1)
        let r2 = e.buildReading(tag: .postMeal, health: HealthContext(heartRate: 60, restingHeartRate: 54), now: t2)

        // 1. Device A adds r1 and syncs -> both store.json and readings.csv appear in iCloud Drive/Capno
        let storeA = CapnoStore(directory: localA, cloudDirectory: cloud, enableICloud: true, syncWidgets: false)
        storeA.wakeToConnectEnabled = false
        storeA.add(r1)
        await storeA.syncWithICloud()

        let cloudJSON = cloud.appendingPathComponent("store.json")
        let cloudCSV = cloud.appendingPathComponent("readings.csv")
        #expect(FileManager.default.fileExists(atPath: cloudJSON.path))
        #expect(FileManager.default.fileExists(atPath: cloudCSV.path))
        let csvText = try String(contentsOf: cloudCSV, encoding: .utf8)
        #expect(csvText.contains("fixed-flow-45k-65k-v1"))
        #expect(!csvText.contains("est_carb_pct"))

        // 2. Fresh reinstall (Device B, empty local folder) restores r1 + settings from iCloud automatically
        let storeB = CapnoStore(directory: localB, cloudDirectory: cloud, enableICloud: true, syncWidgets: false)
        #expect(storeB.readings.isEmpty)
        await storeB.syncWithICloud()
        #expect(storeB.readings.count == 1)
        #expect(storeB.readings.first?.id == r1.id)
        #expect(storeB.wakeToConnectEnabled == false)

        // 3. Device B adds r2 -> Device A syncs and merges both readings newest-first
        storeB.add(r2)
        await storeB.syncWithICloud()
        await storeA.syncWithICloud()
        #expect(storeA.readings.count == 2)
        #expect(storeA.readings.first?.id == r2.id)

        // 4. Device A deletes r1 -> Device B syncs and respects deletion tombstone (does not resurrect r1)
        storeA.delete(r1)
        await storeA.syncWithICloud()
        await storeB.syncWithICloud()
        #expect(storeB.readings.count == 1)
        #expect(storeB.readings.first?.id == r2.id)
    }

    @Test("HealthKit meal clustering and wake/post-meal reminder decision logic")
    func mealClusteringAndReminderLogic() {
        let cal = Calendar.current
        let baseMorning = cal.date(bySettingHour: 7, minute: 0, second: 0, of: .now)!

        // Multi-item breakfast (eggs + toast + berries within 3 min) -> clusters into 1 meal starting at 8:00 AM
        let bStart = baseMorning.addingTimeInterval(3600) // 8:00 AM
        let samples: [(start: Date, end: Date, kcal: Double)] = [
            (bStart, bStart.addingTimeInterval(60), 180),
            (bStart.addingTimeInterval(120), bStart.addingTimeInterval(180), 210),
            (bStart.addingTimeInterval(180), bStart.addingTimeInterval(240), 90),
            // Tiny coffee splash 45 min later (<80 kcal) should NOT override the real breakfast
            (bStart.addingTimeInterval(45 * 60), bStart.addingTimeInterval(46 * 60), 25)
        ]
        let meal = HealthContextManager.clusterLatestMeal(samples: samples)
        #expect(meal != nil)
        #expect(meal?.startDate == bStart)
        #expect(meal?.totalKcal == 480)

        // Post-meal reminder schedules at exact mealStart + 60 min (9:00 AM)
        let now820 = bStart.addingTimeInterval(20 * 60)
        let mealFire = ReminderManager.computePostMealNotificationDate(meal: meal!, now: now820, lastBreathDate: nil)
        #expect(mealFire == bStart.addingTimeInterval(60 * 60))

        // Suppresses post-meal reminder for snacks (<250 kcal), within 3h cooldown, after breathing, or past 60m
        #expect(ReminderManager.computePostMealNotificationDate(meal: meal!, now: now820, lastBreathDate: bStart.addingTimeInterval(30 * 60)) == nil)
        #expect(ReminderManager.computePostMealNotificationDate(meal: meal!, now: bStart.addingTimeInterval(65 * 60), lastBreathDate: nil) == nil)
        #expect(ReminderManager.computePostMealNotificationDate(meal: MealEvent(startDate: bStart, endDate: bStart, totalKcal: 180), now: now820, lastBreathDate: nil) == nil)
        #expect(ReminderManager.computePostMealNotificationDate(meal: meal!, now: now820, lastBreathDate: nil, lastNotifiedMealStart: bStart.addingTimeInterval(-90 * 60)) == nil)
        #expect(ReminderManager.computePostMealNotificationDate(meal: meal!, now: now820, lastBreathDate: nil, lastNotifiedMealStart: bStart.addingTimeInterval(-4 * 3600)) == bStart.addingTimeInterval(60 * 60))

        // Morning sleep-end reminder schedules +5 min after waking
        let wake = baseMorning // 7:00 AM
        let now701 = wake.addingTimeInterval(60)
        let sleepFire = ReminderManager.computeMorningSleepNotificationDate(
            sleepEnd: wake, now: now701, alreadyBreathedToday: false, alreadyNotifiedToday: false
        )
        #expect(sleepFire == wake.addingTimeInterval(5 * 60))

        // Suppresses if already breathed today, already notified today, stale (>45m), or app is open past settle time
        #expect(ReminderManager.computeMorningSleepNotificationDate(sleepEnd: wake, now: now701, alreadyBreathedToday: true, alreadyNotifiedToday: false) == nil)
        #expect(ReminderManager.computeMorningSleepNotificationDate(sleepEnd: wake, now: now701, alreadyBreathedToday: false, alreadyNotifiedToday: true) == nil)
        #expect(ReminderManager.computeMorningSleepNotificationDate(sleepEnd: wake, now: wake.addingTimeInterval(50 * 60), alreadyBreathedToday: false, alreadyNotifiedToday: false) == nil)
        #expect(ReminderManager.computeMorningSleepNotificationDate(sleepEnd: wake, now: wake.addingTimeInterval(10 * 60), alreadyBreathedToday: false, alreadyNotifiedToday: false, isAppActive: true) == nil)
        #expect(ReminderManager.computeMorningSleepNotificationDate(sleepEnd: wake, now: wake.addingTimeInterval(10 * 60), alreadyBreathedToday: false, alreadyNotifiedToday: false, isAppActive: false) != nil)
    }

    @Test("Wall-clock 2-minute repeat countdown survives background suspension and PendingRepeatSession expires cleanly")
    func wallClockRepeatCountdownAndPersistence() {
        let start = Date()
        let end = start.addingTimeInterval(RepeatCountdownClock.durationSeconds)

        // Immediately at start
        #expect(RepeatCountdownClock.remainingSeconds(until: end, now: start) == 120)
        #expect(abs(RepeatCountdownClock.progress(start: start, end: end, now: start) - 0.0) < 0.001)

        // App suspended in background for 95 seconds -> jumps cleanly to 25 seconds left
        let after95s = start.addingTimeInterval(95)
        #expect(RepeatCountdownClock.remainingSeconds(until: end, now: after95s) == 25)
        #expect(abs(RepeatCountdownClock.progress(start: start, end: end, now: after95s) - (95.0 / 120.0)) < 0.001)

        // Returned after deadline -> clamps cleanly to 0 and 1.0
        let after140s = start.addingTimeInterval(140)
        #expect(RepeatCountdownClock.remainingSeconds(until: end, now: after140s) == 0)
        #expect(RepeatCountdownClock.progress(start: start, end: end, now: after140s) == 1.0)

        // PendingRepeatSession round-trip and staleness check (>6 min invalid)
        PendingRepeatSession.clear()
        defer { PendingRepeatSession.clear() }
        let session = PendingRepeatSession(
            sessionID: UUID(),
            firstReadingID: UUID(),
            firstBreathSummary: "5.53% (Fasted)",
            tagRawValue: BreathTag.fasted.rawValue,
            startDate: start,
            endDate: end
        )
        PendingRepeatSession.save(session)
        #expect(PendingRepeatSession.loadValid(now: start.addingTimeInterval(60)) == session)
        #expect(PendingRepeatSession.loadValid(now: start.addingTimeInterval(400)) == nil)
    }

    @Test("Default breath tag uses HealthKit last-meal window (<3h post-meal, 3–8h resting, >=8h fasted) with 4 AM–11 AM fallback")
    func defaultBreathTagFromMealWindowAndFallback() {
        let cal = Calendar.current
        let midnight = cal.date(bySettingHour: 0, minute: 15, second: 0, of: .now)!
        let morning7am = cal.date(bySettingHour: 7, minute: 30, second: 0, of: .now)!
        let afternoon2pm = cal.date(bySettingHour: 14, minute: 0, second: 0, of: .now)!

        // Meal-backed timing overrides clock hour
        #expect(HealthContext(minutesSinceLastMeal: 75).suggestedTag(at: morning7am, calendar: cal) == .postMeal)
        #expect(HealthContext(minutesSinceLastMeal: 300).suggestedTag(at: midnight, calendar: cal) == .resting)
        #expect(HealthContext(minutesSinceLastMeal: 510).suggestedTag(at: afternoon2pm, calendar: cal) == .fasted)

        // Fallback when no meal logged in last 24h: Fasted only in 4 AM–11 AM
        #expect(HealthContext(minutesSinceLastMeal: nil).suggestedTag(at: midnight, calendar: cal) == .resting)
        #expect(HealthContext(minutesSinceLastMeal: nil).suggestedTag(at: morning7am, calendar: cal) == .fasted)
        #expect(HealthContext(minutesSinceLastMeal: nil).suggestedTag(at: afternoon2pm, calendar: cal) == .resting)
    }

    @Test("Editing a saved reading's tag updates repeatability and fasted stats cleanly")
    @MainActor
    func updateTagRecomputesRepeatability() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("CapnoTagEdit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = CapnoStore(directory: tmp, enableICloud: false, syncWidgets: false)
        let rested = HealthContext(heartRate: 52, restingHeartRate: 48, stepsLast15m: 0)
        let session = UUID()
        let t1 = Calendar.current.date(bySettingHour: 8, minute: 30, second: 0, of: .now)!

        var e1 = BreathSessionEngine()
        for f in RealBreathReplay.makeFrames(scaleCO2: 1.0) { _ = e1.ingest(f) }
        let b1 = e1.buildReading(tag: .resting, health: rested, repeatSessionID: session, now: t1)
        store.add(b1)

        var e2 = BreathSessionEngine()
        for f in RealBreathReplay.makeFrames(scaleCO2: 0.98) { _ = e2.ingest(f) }
        var b2 = e2.buildReading(tag: .resting, health: rested, repeatSessionID: session, now: t1.addingTimeInterval(150))
        b2.pairedReadingID = b1.id
        b2.pairKind = .repeatability
        store.add(b2)

        #expect(store.repeatabilitySummary()?.hasEligiblePairs == false)

        store.updateTag(for: b1.id, to: .fasted)
        store.updateTag(for: b2.id, to: .fasted)

        #expect(store.repeatabilitySummary()?.morningCount == 1)
        #expect(store.fastedAverage(inDays: 7) != nil)
    }
}
