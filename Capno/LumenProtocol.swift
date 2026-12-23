import Foundation
import CoreBluetooth

/// BLE GATT protocol for Lumen breath sensors (custom Nordic UART service).
enum LumenProtocol {
    static var serviceUUID: CBUUID { CBUUID(string: "6E400001-521D-4CC7-9E02-998F7C95E710") }
    static var rxWriteUUID: CBUUID { CBUUID(string: "6E400002-521D-4CC7-9E02-998F7C95E710") }
    static var txNotifyUUID: CBUUID { CBUUID(string: "6E400003-521D-4CC7-9E02-998F7C95E710") }

    enum Command: UInt8, Sendable {
        case startStream = 0x31   // '1' — starts 10 Hz sensor stream + 10 s warmup
        case factoryInfo = 0x30   // '0' — returns F000... factory config
        case serial      = 0x63   // 'c' — returns SN...
        case firmware    = 0x62   // 'b' — returns FW...
        case cueWarm     = 0x37   // '7' — LED / warmup cue (~3.6 s)
        case cueReady    = 0x67   // 'g' — LED ready-to-inhale cue
        case stop        = 0x61   // 'a' — stop stream / standby

        var data: Data { Data([rawValue]) }
    }

    struct Frame: Equatable, Sendable {
        let flow: Int
        let sub: Int
        let baseline: Int
        let co2Percent: Double
        let sequence: Int
        let rawIR: Int

        var asRawFrame: LumenRawFrame {
            LumenRawFrame(seq: sequence, flow: flow, co2: co2Percent, rawIR: rawIR, baseline: baseline)
        }
    }

    enum Packet: Equatable, Sendable {
        case telemetry(Frame)
        case firmware(String)
        case serial(String)
        case factoryConfig(String)
        case unknown(String)
    }

    static func parse(_ data: Data) -> Packet {
        let raw = String(decoding: data, as: UTF8.self)
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\0 \r\n"))

        if trimmed.hasPrefix("FW") { return .firmware(trimmed) }
        if trimmed.hasPrefix("SN") { return .serial(trimmed) }
        if trimmed.hasPrefix("F0") { return .factoryConfig(trimmed) }

        guard raw.count >= 20 else { return .unknown(trimmed) }
        let chars = Array(raw)
        guard
            let flowRaw = Int(String(chars[0..<5])),
            let sub = Int(String(chars[5..<6])),
            let baseline = Int(String(chars[6..<10])),
            let co2Int = Int(String(chars[10..<13])),
            let seq = Int(String(chars[13..<16])),
            let rawIR = Int(String(chars[16..<20]).trimmingCharacters(in: .whitespaces))
        else {
            return .unknown(trimmed)
        }

        return .telemetry(Frame(
            flow: flowRaw - 50_000,
            sub: sub,
            baseline: baseline,
            co2Percent: Double(co2Int) / 100.0,
            sequence: seq,
            rawIR: rawIR
        ))
    }
}

// MARK: - Real-Time Breath Maneuver, Calm Warmup & Volumetric Capnography Engine

enum BreathPhase: String, Equatable, Sendable {
    case warmup
    case inhale
    case hold
    case exhale
    case review
}

enum FlowZone: Equatable, Sendable {
    case idle
    case tooSoft
    case inZone
    case tooHard
    case still
    case leak
}

struct FlowFeedback: Equatable, Sendable {
    let zone: FlowZone
    /// Normalized gauge position 0.0...1.0 where 0.38...0.70 is the target sweet spot.
    let normalizedEffort: Double
    let shape: String
    let cue: String
}

/// Deterministic 10 Hz breath state machine calibrated to the real Lumen sensor envelope.
/// Computes volumetric capnography (70–90% exhaled volume slice) and exhale completeness ratio.
struct BreathSessionEngine: Sendable {
    static let defaultInhaleVolume: Double = 66_000
    static let holdDurationSeconds: Double = 10.0
    static let defaultWarmupSeconds: Double = 10.0
    static let coldWarmupSeconds: Double = 20.0
    static let warmupCycleSeconds: Double = 10.0
    static let maxWarmupSeconds: Double = 30.0
    static let coldBaselineThreshold: Int = 3300
    static let targetExhaleSeconds: Double = 6.8

    var targetInhaleVolume: Double = defaultInhaleVolume
    var warmupTargetSeconds: Double = defaultWarmupSeconds
    private(set) var isColdStart: Bool = false
    private(set) var manualWarmupExtended: Bool = false

    private(set) var phase: BreathPhase = .warmup
    private(set) var elapsedInPhase: Double = 0
    private(set) var latestFlow: Int = 0
    private(set) var latestCO2: Double = 0
    private(set) var inhaleVolume: Double = 0
    private(set) var exhaleVolume: Double = 0
    private(set) var inhaleDuration: Double = 0
    private(set) var holdDuration: Double = 0
    private(set) var exhaleDuration: Double = 0
    private(set) var flowZeroOffset: Int = 0
    private(set) var ambientSamples: [Double] = []
    private(set) var exhalePoints: [CapnogramPoint] = []
    private(set) var rawFrames: [LumenRawFrame] = []
    private(set) var activeFlowTicks: Int = 0
    private(set) var inZoneFlowTicks: Int = 0
    private(set) var feedback: FlowFeedback = FlowFeedback(zone: .idle, normalizedEffort: 0, shape: "○", cue: "Slow nasal breath · Warming")

    private var warmupFlowSamples: [Int] = []
    private var recentWarmupBaselines: [Int] = []
    private var initialBaseline: Int?
    private var inhaleStarted = false
    private var inhaleQuietTicks = 0
    private var exhaleStarted = false
    private var postExhaleQuietTicks = 0
    private var lastSeq: Int?

    init(targetInhaleVolume: Double = defaultInhaleVolume) {
        self.targetInhaleVolume = max(45_000, min(105_000, targetInhaleVolume))
    }

    var isWarmupExtended: Bool { manualWarmupExtended }

    private var baseWarmupSeconds: Double {
        isColdStart ? Self.coldWarmupSeconds : Self.defaultWarmupSeconds
    }

    var isOpticalBaselineStable: Bool {
        guard recentWarmupBaselines.count >= 12,
              let lo = recentWarmupBaselines.min(),
              let hi = recentWarmupBaselines.max()
        else { return false }
        return (hi - lo) <= 25
    }

    /// 10-second calm breath cycles aligned cleanly to warmupTargetSeconds (10 s, 20 s, or 30 s)
    /// so lungs finish empty right at t = target and never start a cut-off inhale.
    var calmCycleInhale: Bool {
        guard elapsedInPhase < warmupTargetSeconds - 0.1 else { return false }
        return elapsedInPhase.truncatingRemainder(dividingBy: Self.warmupCycleSeconds) < 4.0
    }

    var calmCycleProgress: Double {
        guard elapsedInPhase < warmupTargetSeconds - 0.1 else { return 0.0 }
        let phaseTime = elapsedInPhase.truncatingRemainder(dividingBy: Self.warmupCycleSeconds)
        return phaseTime < 4.0 ? (phaseTime / 4.0) : max(0.0, 1.0 - (phaseTime - 4.0) / 6.0)
    }

    var calmCycleCue: String {
        if elapsedInPhase >= warmupTargetSeconds - 0.1 {
            return "Lungs empty · Wand to lips"
        }
        let phaseTime = elapsedInPhase.truncatingRemainder(dividingBy: Self.warmupCycleSeconds)
        let isFinalCycle = (warmupTargetSeconds - elapsedInPhase) <= Self.warmupCycleSeconds + 0.05
        if isColdStart && elapsedInPhase < Self.warmupCycleSeconds && !isFinalCycle {
            return phaseTime < 4.0 ? "Deep opening inhale · 4 s" : "Full slow exhale · 6 s"
        }
        if isFinalCycle {
            return phaseTime < 4.0 ? "Calm nasal inhale · 4 s" : "Exhale empty · Wand to lips"
        }
        return phaseTime < 4.0 ? "Slow nasal inhale · 4 s" : "Slow nasal exhale · 6 s"
    }

    var phaseProgress: Double {
        switch phase {
        case .warmup:
            return min(1.0, elapsedInPhase / warmupTargetSeconds)
        case .inhale:
            return min(1.0, inhaleVolume / targetInhaleVolume)
        case .hold:
            return min(1.0, elapsedInPhase / Self.holdDurationSeconds)
        case .exhale:
            return min(1.0, elapsedInPhase / Self.targetExhaleSeconds)
        case .review:
            return 1.0
        }
    }

    var inZonePercent: Int {
        guard activeFlowTicks > 0 else { return 0 }
        return Int((Double(inZoneFlowTicks) / Double(activeFlowTicks) * 100).rounded())
    }

    mutating func reset(targetInhaleVolume: Double? = nil) {
        let vol = targetInhaleVolume ?? self.targetInhaleVolume
        self = BreathSessionEngine(targetInhaleVolume: vol)
    }

    mutating func toggleExtendedWarmup() {
        manualWarmupExtended.toggle()
        if manualWarmupExtended {
            warmupTargetSeconds = baseWarmupSeconds + Self.warmupCycleSeconds
        } else {
            warmupTargetSeconds = baseWarmupSeconds
        }
    }

    private mutating func lockFlowZeroFromWarmup() {
        guard !warmupFlowSamples.isEmpty else { return }
        let sorted = warmupFlowSamples.sorted()
        flowZeroOffset = sorted[sorted.count / 2]
    }

    mutating func forceAdvancePhase() {
        switch phase {
        case .warmup:
            lockFlowZeroFromWarmup()
            phase = .inhale
            elapsedInPhase = 0
        case .inhale:
            inhaleDuration = max(inhaleDuration, elapsedInPhase)
            phase = .hold
            elapsedInPhase = 0
        case .hold:
            holdDuration = max(holdDuration, elapsedInPhase)
            phase = .exhale
            elapsedInPhase = 0
        case .exhale:
            exhaleDuration = max(exhaleDuration, elapsedInPhase)
            phase = .review
        case .review:
            break
        }
        feedback = Self.evaluateFlow(phase: phase, flow: latestFlow)
    }

    @discardableResult
    mutating func ingest(_ frame: LumenProtocol.Frame) -> Bool {
        let dt: Double
        if let prev = lastSeq, frame.sequence > prev, frame.sequence - prev <= 10 {
            dt = Double(frame.sequence - prev) * 0.1
        } else {
            dt = 0.1
        }
        lastSeq = frame.sequence

        // Keep exact raw sensor telemetry for Raw 10 Hz JSON exports
        if phase != .review && rawFrames.count < 1200 {
            rawFrames.append(frame.asRawFrame)
        }

        // Auto-tare differential flow zero-point during warmup (wand drifts +/- 300 ticks across sessions)
        if phase == .warmup {
            warmupFlowSamples.append(frame.flow)
            if warmupFlowSamples.count >= 5 {
                lockFlowZeroFromWarmup()
            }
        }

        let netFlow = frame.flow - flowZeroOffset
        latestFlow = netFlow
        latestCO2 = frame.co2Percent

        let oldPhase = phase

        switch phase {
        case .warmup:
            elapsedInPhase += dt
            if initialBaseline == nil && frame.baseline > 0 {
                initialBaseline = frame.baseline
                if frame.baseline >= Self.coldBaselineThreshold {
                    isColdStart = true
                    if !manualWarmupExtended {
                        warmupTargetSeconds = max(warmupTargetSeconds, Self.coldWarmupSeconds)
                    }
                }
            }
            if elapsedInPhase >= 1.5 && frame.rawIR < 0 {
                isColdStart = true
                if !manualWarmupExtended {
                    warmupTargetSeconds = max(warmupTargetSeconds, Self.coldWarmupSeconds)
                }
            }
            if frame.baseline > 0 {
                recentWarmupBaselines.append(frame.baseline)
                if recentWarmupBaselines.count > 20 {
                    recentWarmupBaselines.removeFirst(recentWarmupBaselines.count - 20)
                }
            }
            if frame.co2Percent > 0.05 && frame.co2Percent < 1.0 {
                ambientSamples.append(frame.co2Percent)
            }
            let sensorReady = frame.co2Percent > 0 && frame.rawIR > 0 && isOpticalBaselineStable
            let reachedHardCap = elapsedInPhase >= max(warmupTargetSeconds + 5.0, Self.maxWarmupSeconds)
            if (elapsedInPhase >= warmupTargetSeconds && sensorReady) || reachedHardCap {
                lockFlowZeroFromWarmup()
                phase = .inhale
                elapsedInPhase = 0
            }

        case .inhale:
            if frame.co2Percent > 0.05 && frame.co2Percent < 1.0 {
                ambientSamples.append(frame.co2Percent)
            }
            let absInhale = max(0, -netFlow)
            if absInhale >= 220 {
                inhaleStarted = true
                inhaleQuietTicks = 0
                inhaleDuration += dt
                elapsedInPhase += dt
                inhaleVolume += Double(absInhale) * (dt / 0.1)
                activeFlowTicks += 1
                if Self.evaluateFlow(phase: .inhale, flow: netFlow).zone == .inZone {
                    inZoneFlowTicks += 1
                }
            } else if inhaleStarted {
                inhaleQuietTicks += 1
                if inhaleQuietTicks >= 2 && inhaleVolume >= targetInhaleVolume * 0.55 {
                    phase = .hold
                    elapsedInPhase = 0
                }
            }
            if inhaleVolume >= targetInhaleVolume {
                phase = .hold
                elapsedInPhase = 0
            }

        case .hold:
            elapsedInPhase += dt
            holdDuration = elapsedInPhase
            // Standard Lumen hold: wand rests out of mouth for 10s.
            // Auto-handoff slightly early (>= 8.5s) if user already starts exhaling into wand.
            if elapsedInPhase >= Self.holdDurationSeconds {
                phase = .exhale
                elapsedInPhase = 0
            } else if elapsedInPhase >= 8.5 && netFlow >= 350 {
                phase = .exhale
                elapsedInPhase = 0
                exhaleStarted = true
                postExhaleQuietTicks = 0
                elapsedInPhase += dt
                exhaleDuration = elapsedInPhase
                exhaleVolume += Double(netFlow) * (dt / 0.1)
                exhalePoints.append(CapnogramPoint(
                    t: (elapsedInPhase * 10).rounded() / 10,
                    flow: netFlow,
                    co2: frame.co2Percent
                ))
            }

        case .exhale:
            if netFlow >= 200 {
                exhaleStarted = true
                postExhaleQuietTicks = 0
            }
            if exhaleStarted {
                elapsedInPhase += dt
                exhalePoints.append(CapnogramPoint(
                    t: (elapsedInPhase * 10).rounded() / 10,
                    flow: netFlow,
                    co2: frame.co2Percent
                ))
                if netFlow >= 200 {
                    exhaleDuration = elapsedInPhase
                    exhaleVolume += Double(netFlow) * (dt / 0.1)
                    activeFlowTicks += 1
                    if Self.evaluateFlow(phase: .exhale, flow: netFlow).zone == .inZone {
                        inZoneFlowTicks += 1
                    }
                } else {
                    postExhaleQuietTicks += 1
                    if exhaleDuration >= 3.0 && postExhaleQuietTicks >= 10 {
                        phase = .review
                    }
                }
            }

        case .review:
            break
        }

        feedback = Self.evaluateFlow(phase: phase, flow: netFlow)
        return phase != oldPhase
    }

    static func evaluateFlow(phase: BreathPhase, flow: Int) -> FlowFeedback {
        switch phase {
        case .warmup:
            return FlowFeedback(zone: .idle, normalizedEffort: 0, shape: "○", cue: "Slow nasal breath · Warming")

        case .inhale:
            let mag = max(0, -flow)
            if mag < 200 {
                return FlowFeedback(zone: .idle, normalizedEffort: 0.04, shape: "○", cue: "Inhale smoothly through wand")
            }
            let norm = mapToBand(value: Double(mag), low: 1150, high: 2050)
            if mag < 1150 {
                return FlowFeedback(zone: .tooSoft, normalizedEffort: norm, shape: "▼", cue: "Inhale harder")
            } else if mag <= 2050 {
                return FlowFeedback(zone: .inZone, normalizedEffort: norm, shape: "●", cue: "Steady · Right in zone")
            } else {
                return FlowFeedback(zone: .tooHard, normalizedEffort: norm, shape: "▲", cue: "Ease off · Too hard")
            }

        case .hold:
            // Wand rests out of mouth during hold; never show false air-leak alerts.
            return FlowFeedback(zone: .still, normalizedEffort: 0, shape: "●", cue: "Hold breath · Wand can rest out")

        case .exhale:
            let mag = max(0, flow)
            if mag < 180 {
                return FlowFeedback(zone: .idle, normalizedEffort: 0.04, shape: "○", cue: "Exhale steadily into wand")
            }
            let norm = mapToBand(value: Double(mag), low: 900, high: 1450)
            if mag < 900 {
                return FlowFeedback(zone: .tooSoft, normalizedEffort: norm, shape: "▼", cue: "Exhale harder")
            } else if mag <= 1450 {
                return FlowFeedback(zone: .inZone, normalizedEffort: norm, shape: "●", cue: "Steady · Right in zone")
            } else {
                return FlowFeedback(zone: .tooHard, normalizedEffort: norm, shape: "▲", cue: "Ease off · Too hard")
            }

        case .review:
            return FlowFeedback(zone: .inZone, normalizedEffort: 0.54, shape: "●", cue: "Reading complete")
        }
    }

    private static func mapToBand(value: Double, low: Double, high: Double) -> Double {
        if value <= low {
            return max(0.04, min(0.37, (value / low) * 0.38))
        } else if value <= high {
            return 0.38 + ((value - low) / (high - low)) * 0.32
        } else {
            let excess = (value - high) / (high * 0.55)
            return min(0.96, 0.70 + excess * 0.26)
        }
    }

    static let algorithmVersion = BreathReading.currentAlgorithmVersion
    static let fixedFlowLow: Double = 45_000
    static let fixedFlowHigh: Double = 65_000

    struct FixedFlowSliceResult: Equatable, Sendable {
        let sampleMean: Double
        let weightedMean: Double
        let firstTime: Double
        let lastTime: Double
        let sampleCount: Int
        let slopePPPerSec: Double?
    }

    /// Provisional fixed cumulative net flow-count slice (45k–65k).
    /// Prefix-invariant: never accepts a partial window below 65k counts.
    static func fixedFlowSlice(points: [CapnogramPoint]) -> (totalCounts: Double, slice: FixedFlowSliceResult?) {
        var counts = 0.0
        var chosen: [(t: Double, co2: Double)] = []
        var integral = 0.0
        var weight = 0.0

        for pt in points where pt.flow >= 200 {
            let prev = counts
            counts += Double(pt.flow)
            if counts >= fixedFlowLow && counts <= fixedFlowHigh {
                chosen.append((pt.t, pt.co2))
            }
            let overlap = max(0.0, min(fixedFlowHigh, counts) - max(fixedFlowLow, prev))
            integral += pt.co2 * overlap
            weight += overlap
        }

        guard counts >= fixedFlowHigh, chosen.count >= 2 else {
            return (counts, nil)
        }

        let n = Double(chosen.count)
        let tBar = chosen.reduce(0.0) { $0 + $1.t } / n
        let cBar = chosen.reduce(0.0) { $0 + $1.co2 } / n
        let denom = chosen.reduce(0.0) { $0 + pow($1.t - tBar, 2) }
        let slope: Double? = denom > 1e-9
            ? chosen.reduce(0.0) { $0 + ($1.t - tBar) * ($1.co2 - cBar) } / denom
            : nil
        let weighted = weight > 0 ? integral / weight : cBar

        return (counts, FixedFlowSliceResult(
            sampleMean: cBar,
            weightedMean: weighted,
            firstTime: chosen.first!.t,
            lastTime: chosen.last!.t,
            sampleCount: chosen.count,
            slopePPPerSec: slope
        ))
    }

    /// Previous relative 70–90% exhale slice retained for side-by-side export comparison.
    static func relativeVolumetricSlice(points: [CapnogramPoint]) -> (co2: Double, t70: Double, t90: Double)? {
        let active = points.filter { $0.flow >= 200 }
        let totalVol = active.reduce(0.0) { $0 + Double($1.flow) }
        guard totalVol > 5000 else { return nil }

        var cum = 0.0
        var sliceCO2: [Double] = []
        var t70: Double?
        var t90: Double?

        for pt in active {
            cum += Double(pt.flow)
            let frac = cum / totalVol
            if frac >= 0.70 && frac <= 0.90 {
                if t70 == nil { t70 = pt.t }
                t90 = pt.t
                sliceCO2.append(pt.co2)
            }
        }
        guard !sliceCO2.isEmpty, let startT = t70, let endT = t90 else { return nil }
        let mean = sliceCO2.reduce(0, +) / Double(sliceCO2.count)
        return (mean, startT, endT)
    }

    func buildReading(
        tag: BreathTag,
        health: HealthContext,
        restedOverride: Bool? = nil,
        isSimulated: Bool = false,
        repeatSessionID: UUID? = nil,
        now: Date = .now
    ) -> BreathReading {
        let ambient = ambientSamples.isEmpty ? 0.18 : (ambientSamples.reduce(0, +) / Double(ambientSamples.count))
        let peak = exhalePoints.map(\.co2).max() ?? latestCO2
        let activeExhale = exhalePoints.filter { $0.flow >= 200 }

        // Provisional endpoint-invariant fixed flow-count window (45k–65k)
        let fixedResult = Self.fixedFlowSlice(points: exhalePoints)
        // Previous 70–90% relative slice retained side-by-side for comparison
        let relSlice = Self.relativeVolumetricSlice(points: exhalePoints)

        let roundedFixedCO2: Double? = fixedResult.slice.map { ($0.sampleMean * 100).rounded() / 100 }
        let roundedRelCO2: Double? = relSlice.map { ($0.co2 * 100).rounded() / 100 }
        let fixedReached = roundedFixedCO2 != nil

        // Fallback display value ONLY for non-fixed display; NEVER stored in fixedFlowCO2!
        let fallbackDisplayCO2: Double
        if let fixed = roundedFixedCO2 {
            fallbackDisplayCO2 = fixed
        } else if let rel = roundedRelCO2 {
            fallbackDisplayCO2 = rel
        } else {
            let tail = activeExhale.filter { $0.t >= 1.6 }
            let src = tail.isEmpty ? activeExhale : tail
            let avg = src.isEmpty ? peak : src.map(\.co2).reduce(0, +) / Double(src.count)
            fallbackDisplayCO2 = (avg * 100).rounded() / 100
        }

        let flowSum = activeExhale.map { Double($0.flow) }.reduce(0, +)
        let weighted = flowSum > 0
            ? activeExhale.map { Double($0.flow) * $0.co2 }.reduce(0, +) / flowSum
            : fallbackDisplayCO2

        let volRatioPct: Int? = inhaleVolume > 10_000
            ? Int(((exhaleVolume / inhaleVolume) * 100).rounded())
            : nil

        let zonePct = inZonePercent
        let rested = restedOverride ?? health.isRested
        let exhaleK = fixedResult.totalCounts / 1000.0

        let quality: String
        if !fixedReached {
            quality = String(format: "Incomplete (%.1fk / 65k)", exhaleK)
        } else if !rested {
            quality = "Elevated HR · \(zonePct)% in zone"
        } else if holdDuration < 9.5 {
            quality = "Short hold · \(zonePct)% in zone"
        } else if zonePct >= 80 {
            quality = "Clean · \(zonePct)% in zone"
        } else {
            quality = "Uneven flow · \(zonePct)% in zone"
        }

        let compactCurve: [CapnogramPoint] = exhalePoints.enumerated().compactMap { idx, pt in
            (idx % 2 == 0 || idx == exhalePoints.count - 1) ? pt : nil
        }

        let roundedSlope = fixedResult.slice?.slopePPPerSec.map { ($0 * 1000).rounded() / 1000 }

        return BreathReading(
            id: UUID(),
            timestamp: now,
            tag: tag,
            rested: rested,
            plateauCO2: fallbackDisplayCO2,
            fixedFlowCO2: roundedFixedCO2,
            peakCO2: (peak * 100).rounded() / 100,
            weightedCO2: (weighted * 100).rounded() / 100,
            ambientCO2: (ambient * 100).rounded() / 100,
            inhaleSeconds: (inhaleDuration * 10).rounded() / 10,
            holdSeconds: (holdDuration * 10).rounded() / 10,
            exhaleSeconds: (exhaleDuration * 10).rounded() / 10,
            inZonePercent: zonePct,
            qualityLabel: quality,
            health: health,
            curve: compactCurve,
            algorithmVersion: Self.algorithmVersion,
            isSimulated: isSimulated,
            repeatSessionID: repeatSessionID,
            fixedWindowReached: fixedReached,
            relativeVolCO2: roundedRelCO2,
            plateauSlopePctPerSec: roundedSlope,
            exhaleFlowTicks: fixedResult.totalCounts,
            exhaleVolumeRatioPct: volRatioPct,
            vol70Time: fixedResult.slice?.firstTime,
            vol90Time: fixedResult.slice?.lastTime,
            inhaleVolumeTicks: inhaleVolume > 10_000 ? inhaleVolume : nil,
            pairedReadingID: nil,
            pairKind: nil,
            pairDeltaCO2: nil,
            pairLabel: nil,
            rawFrames: rawFrames.isEmpty ? nil : rawFrames
        )
    }
}

/// Sample 10 Hz breath stream for Simulator testing and unit-test replay.
enum RealBreathReplay {
    static let exhaleSamples: [(flow: Int, co2: Double)] = [
        (166, 0.21), (904, 0.21), (1062, 0.21), (1200, 0.21), (1238, 0.21),
        (1275, 0.85), (1287, 1.58), (1289, 1.58), (1260, 2.80), (1231, 3.95),
        (1220, 4.50), (1211, 4.95), (1206, 4.95), (1202, 4.95), (1190, 5.10),
        (1180, 5.24), (1168, 5.28), (1157, 5.32), (1150, 5.32), (1143, 5.32),
        (1144, 5.38), (1145, 5.41), (1148, 5.44), (1151, 5.46), (1147, 5.46),
        (1143, 5.46), (1126, 5.48), (1111, 5.50), (1108, 5.52), (1105, 5.54),
        (1103, 5.54), (1101, 5.54), (1105, 5.59), (1109, 5.63), (1096, 5.65),
        (1083, 5.67), (1074, 5.67), (1065, 5.67), (1057, 5.71), (1050, 5.74),
        (1071, 5.78), (1092, 5.81), (1083, 5.81), (1075, 5.81), (1067, 5.84),
        (1059, 5.87), (1071, 5.92), (1083, 5.96), (1089, 5.96), (1094, 5.96),
        (1085, 6.02), (1077, 6.08), (1099, 6.09), (1121, 6.10), (1108, 6.10),
        (1096, 6.10), (1098, 6.19), (1100, 6.28), (1082, 6.34), (1065, 6.40),
        (1088, 6.40), (1110, 6.40), (1115, 6.46), (1119, 6.51), (1095, 6.59),
        (1070, 6.66), (970, 6.66), (870, 6.66), (300, 6.80), (12, 6.80),
        (25, 6.95), (27, 6.95), (16, 6.95), (23, 6.97), (27, 6.97),
        (14, 6.97), (17, 6.80), (27, 6.80), (16, 6.80), (18, 6.29), (24, 6.29)
    ]

    static func makeFrames(scaleCO2: Double = 1.0, exhaleFraction: Double = 1.0, coldStart: Bool = false) -> [LumenProtocol.Frame] {
        var out: [LumenProtocol.Frame] = []
        var seq = 1
        let warmupCount = coldStart ? 210 : 102
        for i in 0..<warmupCount {
            let co2: Double
            let base: Int
            let rawIR: Int
            if coldStart {
                // Models real cold-start wand (base 3545 -> 2235, rawIR -99 for first 10s, settling cleanly by 20s)
                base = max(2235, 3545 - i * 32)
                co2 = i >= 110 ? 0.14 : 0.0
                rawIR = i >= 110 ? 95 : -99
            } else {
                // Models warm wand (Breath 2: base 3080 -> 2236, positive rawIR within 1s)
                base = max(2236, 3080 - i * 42)
                co2 = i >= 10 ? 0.15 : 0.04
                rawIR = i >= 10 ? 95 : 35
            }
            out.append(.init(flow: 20, sub: i % 4, baseline: base, co2Percent: co2, sequence: seq, rawIR: rawIR))
            seq += 1
        }
        for i in 0..<44 {
            let fl = i < 4 ? -400 * (i + 1) : (i > 40 ? -1000 : -1690)
            out.append(.init(flow: fl, sub: i % 4, baseline: 2238, co2Percent: 0.19, sequence: seq, rawIR: 132))
            seq += 1
        }
        for i in 0..<101 {
            out.append(.init(flow: 18, sub: i % 4, baseline: 2240, co2Percent: 0.21, sequence: seq, rawIR: 144))
            seq += 1
        }
        let activeCut = max(25, Int(Double(exhaleSamples.count) * exhaleFraction))
        for (i, s) in exhaleSamples.prefix(activeCut).enumerated() {
            let c = s.co2 <= 0.25 ? s.co2 : ((s.co2 * scaleCO2) * 100).rounded() / 100
            out.append(.init(flow: s.flow, sub: i % 4, baseline: 2236, co2Percent: c, sequence: seq, rawIR: Int(c * 240)))
            seq += 1
        }
        // If truncated early, append quiet tail so exhale cleanly finishes
        if exhaleFraction < 0.99 {
            let lastCO2 = out.last?.co2Percent ?? 4.8
            for i in 0..<12 {
                out.append(.init(flow: 15, sub: i % 4, baseline: 2235, co2Percent: lastCO2, sequence: seq, rawIR: Int(lastCO2 * 240)))
                seq += 1
            }
        }
        return out
    }
}
