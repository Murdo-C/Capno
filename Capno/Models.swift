import Foundation

enum BreathTag: String, Codable, CaseIterable, Identifiable, Sendable {
    case fasted = "Fasted"
    case resting = "Resting"
    case postMeal = "Post-meal"
    case preWorkout = "Pre-workout"

    var id: String { rawValue }
    var isFasted: Bool { self == .fasted }
}

enum PairKind: String, Codable, Equatable, Sendable {
    case overnight
    case meal
    case repeatability
}

struct CapnogramPoint: Codable, Equatable, Sendable {
    let t: Double      // Seconds from exhale start
    let flow: Int      // Signed flow counts (+ exhale, - inhale)
    let co2: Double    // Percent CO2 (0.00 ... 9.99)
}

struct LumenRawFrame: Codable, Equatable, Sendable {
    let seq: Int
    let flow: Int
    let co2: Double
    let rawIR: Int
    let baseline: Int
}

struct HealthContext: Codable, Equatable, Sendable {
    var heartRate: Int?
    var restingHeartRate: Int?
    var stepsLast15m: Int?
    var sleepMinutes: Int?
    var lastWorkoutSummary: String?
    var minutesSinceWorkout: Int?
    /// Passively read from Apple Health dietaryEnergyConsumed.
    var minutesSinceLastMeal: Int?
    var lastMealKcal: Int?

    var formattedSleep: String {
        guard let m = sleepMinutes, m > 0 else { return "—" }
        let h = m / 60
        let rem = m % 60
        return "\(h)h \(rem)m"
    }

    var formattedLastMeal: String {
        guard let m = minutesSinceLastMeal, m >= 0 else { return "—" }
        let ago = m < 90 ? "\(m)m ago" : "\(m / 60)h \(m % 60)m ago"
        if let kcal = lastMealKcal, kcal > 0 {
            return "\(ago) · \(kcal) kcal"
        }
        return ago
    }

    var heartRateDelta: Int? {
        guard let hr = heartRate, let rhr = restingHeartRate else { return nil }
        return hr - rhr
    }

    var isRestVerified: Bool {
        heartRate != nil
    }

    /// Physiology-backed default tag from Apple Health last-meal timing, with 4 AM–11 AM fallback:
    /// - < 3h since last meal -> Post-meal
    /// - 3h–8h since last meal -> Resting
    /// - >= 8h since last meal -> Fasted
    /// - No meal logged in last 24h -> Fasted between 4:00 AM and 10:59 AM, else Resting
    func suggestedTag(at date: Date = .now, calendar: Calendar = .current) -> BreathTag {
        if let mins = minutesSinceLastMeal, mins >= 0 {
            if mins < 180 { return .postMeal }
            if mins < 480 { return .resting }
            return .fasted
        }
        let hour = calendar.component(.hour, from: date)
        return (4..<11).contains(hour) ? .fasted : .resting
    }

    var hasPhysicalExertion: Bool {
        if let mins = minutesSinceWorkout, mins < 30 { return true }
        if let steps = stepsLast15m, steps > 250 { return true }
        return false
    }

    var isRested: Bool {
        if hasPhysicalExertion { return false }
        if let hr = heartRate {
            if hr >= 100 { return false }
            if let rhr = restingHeartRate, hr >= 95 && (hr - rhr) >= 35 { return false }
        }
        return true
    }

    var restReason: String {
        if let mins = minutesSinceWorkout, mins < 30 {
            return "Workout ended \(mins)m ago"
        }
        if let steps = stepsLast15m, steps > 250 {
            return "\(steps) steps in last 15m"
        }
        if let hr = heartRate {
            if let rhr = restingHeartRate, (hr >= 100 || (hr >= 95 && (hr - rhr) >= 35)) {
                return "HR \(hr) bpm (+\(hr - rhr) vs resting)"
            }
            if hr >= 100 {
                return "HR \(hr) bpm"
            }
            return "At rest · \(hr) bpm"
        }
        return "At rest"
    }
}

struct BreathReading: Identifiable, Codable, Equatable, Sendable {
    static let currentAlgorithmVersion = "fixed-flow-45k-65k-v1"

    let id: UUID
    let timestamp: Date
    var tag: BreathTag
    var rested: Bool
    /// Display/legacy CO2 value (kept for backward-compatible decoding; never use as fixed-window CO2).
    let plateauCO2: Double
    /// Strict fixed 45k–65k flow-count CO2. ALWAYS nil for incomplete exhales (<65k) and legacy readings.
    var fixedFlowCO2: Double?
    let peakCO2: Double
    let weightedCO2: Double
    let ambientCO2: Double
    let inhaleSeconds: Double
    let holdSeconds: Double
    let exhaleSeconds: Double
    let inZonePercent: Int
    let qualityLabel: String
    let health: HealthContext
    let curve: [CapnogramPoint]

    // Algorithm versioning, provenance, comparison metrics, pairing & raw telemetry
    var algorithmVersion: String?
    var isSimulated: Bool?
    var repeatSessionID: UUID?
    var fixedWindowReached: Bool?
    var relativeVolCO2: Double?
    var plateauSlopePctPerSec: Double?
    var exhaleFlowTicks: Double?
    var exhaleVolumeRatioPct: Int?
    var vol70Time: Double?
    var vol90Time: Double?
    var inhaleVolumeTicks: Double?
    var pairedReadingID: UUID?
    var pairKind: PairKind?
    /// Signed CO2 difference in percentage points (second breath − first breath), only when comparable.
    var pairDeltaCO2: Double?
    var pairLabel: String?
    var rawFrames: [LumenRawFrame]?

    init(
        id: UUID,
        timestamp: Date,
        tag: BreathTag,
        rested: Bool,
        plateauCO2: Double,
        fixedFlowCO2: Double?,
        peakCO2: Double,
        weightedCO2: Double,
        ambientCO2: Double,
        inhaleSeconds: Double,
        holdSeconds: Double,
        exhaleSeconds: Double,
        inZonePercent: Int,
        qualityLabel: String,
        health: HealthContext,
        curve: [CapnogramPoint],
        algorithmVersion: String? = nil,
        isSimulated: Bool? = false,
        repeatSessionID: UUID? = nil,
        fixedWindowReached: Bool? = nil,
        relativeVolCO2: Double? = nil,
        plateauSlopePctPerSec: Double? = nil,
        exhaleFlowTicks: Double? = nil,
        exhaleVolumeRatioPct: Int? = nil,
        vol70Time: Double? = nil,
        vol90Time: Double? = nil,
        inhaleVolumeTicks: Double? = nil,
        pairedReadingID: UUID? = nil,
        pairKind: PairKind? = nil,
        pairDeltaCO2: Double? = nil,
        pairLabel: String? = nil,
        rawFrames: [LumenRawFrame]? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.tag = tag
        self.rested = rested
        self.plateauCO2 = plateauCO2
        self.fixedFlowCO2 = fixedFlowCO2
        self.peakCO2 = peakCO2
        self.weightedCO2 = weightedCO2
        self.ambientCO2 = ambientCO2
        self.inhaleSeconds = inhaleSeconds
        self.holdSeconds = holdSeconds
        self.exhaleSeconds = exhaleSeconds
        self.inZonePercent = inZonePercent
        self.qualityLabel = qualityLabel
        self.health = health
        self.curve = curve
        self.algorithmVersion = algorithmVersion
        self.isSimulated = isSimulated
        self.repeatSessionID = repeatSessionID
        self.fixedWindowReached = fixedWindowReached
        self.relativeVolCO2 = relativeVolCO2
        self.plateauSlopePctPerSec = plateauSlopePctPerSec
        self.exhaleFlowTicks = exhaleFlowTicks
        self.exhaleVolumeRatioPct = exhaleVolumeRatioPct
        self.vol70Time = vol70Time
        self.vol90Time = vol90Time
        self.inhaleVolumeTicks = inhaleVolumeTicks
        self.pairedReadingID = pairedReadingID
        self.pairKind = pairKind
        self.pairDeltaCO2 = pairDeltaCO2
        self.pairLabel = pairLabel
        self.rawFrames = rawFrames
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        tag = try c.decode(BreathTag.self, forKey: .tag)
        rested = try c.decode(Bool.self, forKey: .rested)
        plateauCO2 = try c.decode(Double.self, forKey: .plateauCO2)
        peakCO2 = try c.decode(Double.self, forKey: .peakCO2)
        weightedCO2 = try c.decode(Double.self, forKey: .weightedCO2)
        ambientCO2 = try c.decode(Double.self, forKey: .ambientCO2)
        inhaleSeconds = try c.decode(Double.self, forKey: .inhaleSeconds)
        holdSeconds = try c.decode(Double.self, forKey: .holdSeconds)
        exhaleSeconds = try c.decode(Double.self, forKey: .exhaleSeconds)
        inZonePercent = try c.decode(Int.self, forKey: .inZonePercent)
        qualityLabel = try c.decode(String.self, forKey: .qualityLabel)
        health = try c.decode(HealthContext.self, forKey: .health)
        curve = try c.decode([CapnogramPoint].self, forKey: .curve)

        algorithmVersion = try c.decodeIfPresent(String.self, forKey: .algorithmVersion)
        isSimulated = try c.decodeIfPresent(Bool.self, forKey: .isSimulated)
        repeatSessionID = try c.decodeIfPresent(UUID.self, forKey: .repeatSessionID)
        fixedWindowReached = try c.decodeIfPresent(Bool.self, forKey: .fixedWindowReached)
        let decodedFixed = try c.decodeIfPresent(Double.self, forKey: .fixedFlowCO2)
        let decodedRel = try c.decodeIfPresent(Double.self, forKey: .relativeVolCO2)

        // Never populate fixedFlowCO2 from legacy or incomplete readings
        if algorithmVersion == Self.currentAlgorithmVersion && fixedWindowReached == true {
            fixedFlowCO2 = decodedFixed ?? plateauCO2
            relativeVolCO2 = decodedRel
        } else {
            fixedFlowCO2 = nil
            // Preserve legacy 70–90% readings in their true relative column
            relativeVolCO2 = decodedRel ?? (algorithmVersion == nil ? plateauCO2 : nil)
        }

        plateauSlopePctPerSec = try c.decodeIfPresent(Double.self, forKey: .plateauSlopePctPerSec)
        exhaleFlowTicks = try c.decodeIfPresent(Double.self, forKey: .exhaleFlowTicks)
        exhaleVolumeRatioPct = try c.decodeIfPresent(Int.self, forKey: .exhaleVolumeRatioPct)
        vol70Time = try c.decodeIfPresent(Double.self, forKey: .vol70Time)
        vol90Time = try c.decodeIfPresent(Double.self, forKey: .vol90Time)
        inhaleVolumeTicks = try c.decodeIfPresent(Double.self, forKey: .inhaleVolumeTicks)
        pairedReadingID = try c.decodeIfPresent(UUID.self, forKey: .pairedReadingID)
        pairKind = try c.decodeIfPresent(PairKind.self, forKey: .pairKind)
        pairDeltaCO2 = try c.decodeIfPresent(Double.self, forKey: .pairDeltaCO2)
        pairLabel = try c.decodeIfPresent(String.self, forKey: .pairLabel)
        rawFrames = try c.decodeIfPresent([LumenRawFrame].self, forKey: .rawFrames)
    }

    var isRealBreath: Bool { isSimulated != true }

    var isLegacyReading: Bool { algorithmVersion == nil }

    var isIncompleteExhale: Bool {
        if let reached = fixedWindowReached { return !reached }
        if let r = exhaleVolumeRatioPct { return r < 85 }
        return false
    }

    /// True ONLY for real, complete, current fixed-window (45k–65k) readings.
    var isEligibleFixedWindowReading: Bool {
        isRealBreath
            && algorithmVersion == Self.currentAlgorithmVersion
            && fixedWindowReached == true
            && fixedFlowCO2 != nil
    }

    /// Relative 70–90% CO2 value (including legacy readings whose primary value was 70–90%).
    var effectiveRelativeCO2: Double? {
        relativeVolCO2 ?? (isLegacyReading ? plateauCO2 : nil)
    }

    var formattedDate: String {
        let cal = Calendar.current
        let time = timestamp.formatted(date: .omitted, time: .shortened)
        if cal.isDateInToday(timestamp) {
            return "Today, \(time)"
        } else if cal.isDateInYesterday(timestamp) {
            return "Yesterday, \(time)"
        } else {
            let day = timestamp.formatted(.dateTime.weekday(.abbreviated))
            return "\(day), \(time)"
        }
    }

    var shortWeekday: String {
        timestamp.formatted(.dateTime.weekday(.abbreviated))
    }

    var formattedSignedDeltaPP: String? {
        guard let d = pairDeltaCO2 else { return nil }
        if d < 0 { return String(format: "−%.2f pp", abs(d)) }
        return String(format: "+%.2f pp", d)
    }

    var formattedSlope: String {
        guard let s = plateauSlopePctPerSec else { return "—" }
        return s < 0 ? String(format: "−%.2f pp/s", abs(s)) : String(format: "+%.2f pp/s", s)
    }
}

struct CapnoStoreDocument: Codable, Equatable, Sendable {
    var version: Int = 3
    var updatedAt: Date = .distantPast
    var readings: [BreathReading] = []
    var deletedReadingIDs: [UUID] = []
    var lastWandName: String?
    var lastSerial: String?
    var lastFirmware: String?
    var wakeToConnectEnabled: Bool = true
    var aiSummaryEnabled: Bool = true
    var cachedSynthesis: String?
    var cachedSynthesisKey: String?
    var learnedInhaleVolume: Double?

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
        readings = try c.decodeIfPresent([BreathReading].self, forKey: .readings) ?? []
        deletedReadingIDs = try c.decodeIfPresent([UUID].self, forKey: .deletedReadingIDs) ?? []
        lastWandName = try c.decodeIfPresent(String.self, forKey: .lastWandName)
        lastSerial = try c.decodeIfPresent(String.self, forKey: .lastSerial)
        lastFirmware = try c.decodeIfPresent(String.self, forKey: .lastFirmware)
        wakeToConnectEnabled = try c.decodeIfPresent(Bool.self, forKey: .wakeToConnectEnabled) ?? true
        aiSummaryEnabled = try c.decodeIfPresent(Bool.self, forKey: .aiSummaryEnabled) ?? true
        cachedSynthesis = try c.decodeIfPresent(String.self, forKey: .cachedSynthesis)
        cachedSynthesisKey = try c.decodeIfPresent(String.self, forKey: .cachedSynthesisKey)
        learnedInhaleVolume = try c.decodeIfPresent(Double.self, forKey: .learnedInhaleVolume)
    }

    /// Deterministic lossless merge of local and iCloud Drive documents.
    /// - Unions all readings by ID minus tombstoned deletes, sorted newest first.
    /// - Restores settings cleanly on fresh installs or when cloud is newer.
    static func merged(local: CapnoStoreDocument, cloud: CapnoStoreDocument) -> CapnoStoreDocument {
        let tombstones = Set(local.deletedReadingIDs).union(cloud.deletedReadingIDs)
        let preferCloudScalars = (local.readings.isEmpty && !cloud.readings.isEmpty)
            || cloud.updatedAt > local.updatedAt

        var byID: [UUID: BreathReading] = [:]
        if preferCloudScalars {
            for r in local.readings where !tombstones.contains(r.id) { byID[r.id] = r }
            for r in cloud.readings where !tombstones.contains(r.id) { byID[r.id] = r }
        } else {
            for r in cloud.readings where !tombstones.contains(r.id) { byID[r.id] = r }
            for r in local.readings where !tombstones.contains(r.id) { byID[r.id] = r }
        }

        var result = preferCloudScalars ? cloud : local
        result.version = max(local.version, cloud.version, 3)
        result.updatedAt = max(local.updatedAt, cloud.updatedAt)
        result.readings = byID.values.sorted { $0.timestamp > $1.timestamp }
        result.deletedReadingIDs = Array(tombstones).sorted { $0.uuidString < $1.uuidString }
        result.lastWandName = result.lastWandName ?? (preferCloudScalars ? local.lastWandName : cloud.lastWandName)
        result.lastSerial = result.lastSerial ?? (preferCloudScalars ? local.lastSerial : cloud.lastSerial)
        result.lastFirmware = result.lastFirmware ?? (preferCloudScalars ? local.lastFirmware : cloud.lastFirmware)
        result.learnedInhaleVolume = result.learnedInhaleVolume ?? (preferCloudScalars ? local.learnedInhaleVolume : cloud.learnedInhaleVolume)
        return result
    }
}

/// Shared lightweight payload read by CapnoWidgets via App Group container.
struct WidgetSnapshot: Codable, Equatable, Sendable {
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
        return "group." + (Bundle.main.bundleIdentifier ?? "com.example.capno")
    }
    static let filename = "widget_snapshot.json"
}
