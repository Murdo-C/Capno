import Foundation
import Observation
import WidgetKit
import os

struct PairingSuggestion: Equatable, Sendable {
    let targetID: UUID
    let kind: PairKind
    /// Nil when readings are not comparable (e.g. incomplete exhale or algorithm mismatch).
    let deltaCO2: Double?
    let title: String
    let subtitle: String
    let label: String
    let highConfidence: Bool
}

struct OvernightSwitchSummary: Equatable, Sendable {
    let morning: BreathReading
    let evening: BreathReading
    let deltaCO2: Double

    var formattedDelta: String {
        if deltaCO2 < 0 { return String(format: "−%.2f pp", abs(deltaCO2)) }
        return String(format: "+%.2f pp", deltaCO2)
    }
}

struct RepeatabilityPair: Identifiable, Equatable, Sendable {
    let id: UUID
    let first: BreathReading
    let second: BreathReading
    /// Signed difference in percentage points (second − first) using fixed-window CO2.
    let signedDeltaPP: Double
    let absDeltaPP: Double
    let gapSeconds: TimeInterval

    var formattedSignedDelta: String {
        if signedDeltaPP < 0 { return String(format: "−%.2f pp", abs(signedDeltaPP)) }
        return String(format: "+%.2f pp", signedDeltaPP)
    }

    var formattedGap: String {
        let mins = Int(gapSeconds) / 60
        let secs = Int(gapSeconds) % 60
        return mins > 0 ? "\(mins)m \(secs)s" : "\(secs)s"
    }
}

struct ExcludedRepeatAttempt: Identifiable, Equatable, Sendable {
    let id: UUID
    let first: BreathReading
    let second: BreathReading
    let reason: String
    let gapSeconds: TimeInterval

    var formattedGap: String {
        let mins = Int(gapSeconds) / 60
        let secs = Int(gapSeconds) % 60
        return mins > 0 ? "\(mins)m \(secs)s" : "\(secs)s"
    }
}

struct RepeatabilitySummary: Equatable, Sendable {
    /// Eligible morning pairs ONLY (at most 1 per calendar morning, preserving all disagreements).
    let pairs: [RepeatabilityPair]
    /// All other repeat attempts preserved separately with exclusion reason.
    let excludedAttempts: [ExcludedRepeatAttempt]
    let medianAbsDiffPP: Double?
    let medianSignedBiasPP: Double?
    let morningCount: Int

    var hasEligiblePairs: Bool { !pairs.isEmpty }
    var pairCount: Int { pairs.count }

    var formattedMedianAbs: String {
        guard let v = medianAbsDiffPP else { return "—" }
        return String(format: "%.2f pp", v)
    }

    var formattedSignedBias: String {
        guard let v = medianSignedBiasPP else { return "—" }
        if v < 0 { return String(format: "−%.2f pp", abs(v)) }
        return String(format: "+%.2f pp", v)
    }

    var sampleCountLabel: String {
        guard morningCount > 0 else { return "0/7 mornings" }
        return morningCount == 1 ? "1 morning" : "\(morningCount) mornings"
    }
}

enum ICloudSyncStatus: Equatable, Sendable {
    case checking
    case synced(Date)
    case unavailable
    case failed(String)

    var label: String {
        switch self {
        case .checking:
            return "Checking…"
        case .synced(let date):
            return "Synced · \(date.formatted(date: .omitted, time: .shortened))"
        case .unavailable:
            return "Local only (iCloud Drive off)"
        case .failed(let reason):
            return reason
        }
    }
}

/// Serialized off-MainActor coordinator for `iCloud Drive/Capno/`.
/// Keeps `store.json` (full 10 Hz backup) and `readings.csv` (Finder/Numbers-ready) in sync.
actor ICloudDriveSyncer {
    static var containerID: String {
        if let configured = Bundle.main.object(forInfoDictionaryKey: "CapnoICloudContainerID") as? String,
           !configured.isEmpty, !configured.contains("$(")
        {
            return configured
        }
        return "iCloud." + (Bundle.main.bundleIdentifier ?? "com.example.capno")
    }

    private let injectedDirectory: URL?
    private var resolvedDirectory: URL?
    private var hasCompletedInitialSync = false

    struct SyncOutcome: Sendable {
        let mergedDocument: CapnoStoreDocument?
        let status: ICloudSyncStatus
    }

    init(directory: URL? = nil) {
        self.injectedDirectory = directory
    }

    private func documentsDirectory() -> URL? {
        if let resolvedDirectory { return resolvedDirectory }
        let fm = FileManager.default
        let dir: URL?
        if let injectedDirectory {
            dir = injectedDirectory
        } else if let container = fm.url(forUbiquityContainerIdentifier: Self.containerID) {
            dir = container.appendingPathComponent("Documents", isDirectory: true)
        } else {
            dir = nil
        }
        guard let dir else { return nil }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        resolvedDirectory = dir
        return dir
    }

    func sync(local: CapnoStoreDocument) -> SyncOutcome {
        guard let dir = documentsDirectory() else {
            return SyncOutcome(mergedDocument: nil, status: .unavailable)
        }

        let fm = FileManager.default
        let storeURL = dir.appendingPathComponent("store.json")
        let stubURL = dir.appendingPathComponent(".store.json.icloud")
        let csvURL = dir.appendingPathComponent("readings.csv")
        let hasCloudStore = fm.fileExists(atPath: storeURL.path) || fm.fileExists(atPath: stubURL.path)

        var cloudDoc: CapnoStoreDocument?
        if hasCloudStore {
            try? fm.startDownloadingUbiquitousItem(at: storeURL)
            do {
                let data = try Self.coordinatedRead(at: storeURL)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                cloudDoc = try decoder.decode(CapnoStoreDocument.self, from: data)
            } catch {
                // Never overwrite an un-downloaded or unreadable cloud backup
                return SyncOutcome(mergedDocument: nil, status: .failed("Waiting for iCloud"))
            }
        }

        let merged: CapnoStoreDocument
        if let cloudDoc {
            merged = CapnoStoreDocument.merged(local: local, cloud: cloudDoc)
        } else {
            merged = local
        }

        hasCompletedInitialSync = true

        let needsCloudWrite = (cloudDoc == nil)
            || (merged != cloudDoc)
            || !fm.fileExists(atPath: csvURL.path)

        if needsCloudWrite {
            do {
                try Self.writeFiles(document: merged, storeURL: storeURL, csvURL: csvURL)
            } catch {
                return SyncOutcome(mergedDocument: merged != local ? merged : nil, status: .failed("Sync pending"))
            }
        }

        return SyncOutcome(mergedDocument: merged != local ? merged : nil, status: .synced(.now))
    }

    func push(document: CapnoStoreDocument) -> SyncOutcome {
        if !hasCompletedInitialSync {
            return sync(local: document)
        }
        guard let dir = documentsDirectory() else {
            return SyncOutcome(mergedDocument: nil, status: .unavailable)
        }
        let storeURL = dir.appendingPathComponent("store.json")
        let csvURL = dir.appendingPathComponent("readings.csv")
        do {
            try Self.writeFiles(document: document, storeURL: storeURL, csvURL: csvURL)
            return SyncOutcome(mergedDocument: nil, status: .synced(.now))
        } catch {
            return SyncOutcome(mergedDocument: nil, status: .failed("Sync pending"))
        }
    }

    private static func coordinatedRead(at url: URL) throws -> Data {
        var coordinatorError: NSError?
        var readResult: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { actualURL in
            readResult = Result { try Data(contentsOf: actualURL) }
        }
        if let coordinatorError { throw coordinatorError }
        return try readResult.get()
    }

    private static func writeFiles(document: CapnoStoreDocument, storeURL: URL, csvURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let jsonData = try encoder.encode(document)
        let csvData = Data(CapnoExporter.csv(readings: document.readings).utf8)

        try coordinatedWrite(data: jsonData, to: storeURL)
        try coordinatedWrite(data: csvData, to: csvURL)
    }

    private static func coordinatedWrite(data: Data, to url: URL) throws {
        var coordinatorError: NSError?
        var writeResult: Result<Void, Error> = .success(())
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinatorError) { actualURL in
            writeResult = Result { try data.write(to: actualURL, options: .atomic) }
        }
        if let coordinatorError { throw coordinatorError }
        try writeResult.get()
    }
}

/// Atomic versioned JSON persistence in Application Support with backup recovery,
/// automatic iCloud Drive sync (`iCloud Drive/Capno/`), pairing/repeatability detection,
/// lung-volume/anchor calibration, and WidgetKit sync.
@MainActor
@Observable
final class CapnoStore {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.example.capno", category: "Storage")

    private(set) var document: CapnoStoreDocument
    private(set) var lastLoadWarning: String?
    private(set) var recentlyDeleted: (reading: BreathReading, index: Int)?
    private(set) var iCloudStatus: ICloudSyncStatus = .checking

    private let fileURL: URL
    private let backupURL: URL
    private let syncWidgets: Bool
    private let iCloudSyncer: ICloudDriveSyncer?

    var readings: [BreathReading] { document.readings }

    var wakeToConnectEnabled: Bool {
        get { document.wakeToConnectEnabled }
        set { document.wakeToConnectEnabled = newValue; save() }
    }

    var aiSummaryEnabled: Bool {
        get { document.aiSummaryEnabled }
        set { document.aiSummaryEnabled = newValue; save() }
    }

    var targetInhaleVolume: Double {
        document.learnedInhaleVolume ?? BreathSessionEngine.defaultInhaleVolume
    }

    var learnedBreathCount: Int {
        document.readings.filter { $0.isEligibleFixedWindowReading && ($0.inhaleVolumeTicks ?? 0) > 10_000 }.count
    }

    init(
        directory: URL? = nil,
        cloudDirectory: URL? = nil,
        enableICloud: Bool = true,
        syncWidgets: Bool = true
    ) {
        let baseDir: URL
        if let directory {
            baseDir = directory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            baseDir = appSupport.appendingPathComponent("Capno", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        self.fileURL = baseDir.appendingPathComponent("store.json")
        self.backupURL = baseDir.appendingPathComponent("store.backup.json")
        self.syncWidgets = syncWidgets
        if enableICloud {
            self.iCloudSyncer = ICloudDriveSyncer(directory: cloudDirectory)
        } else {
            self.iCloudSyncer = nil
            self.iCloudStatus = .unavailable
        }
        self.document = CapnoStoreDocument()
        load()
    }

    func load() {
        let fm = FileManager.default
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if fm.fileExists(atPath: fileURL.path) {
            do {
                let data = try Data(contentsOf: fileURL)
                document = try decoder.decode(CapnoStoreDocument.self, from: data)
                document.version = 2
                lastLoadWarning = nil
                return
            } catch {
                logger.error("Primary store failed to decode: \(error.localizedDescription)")
                quarantineCorruptFile()
                if fm.fileExists(atPath: backupURL.path) {
                    do {
                        let backupData = try Data(contentsOf: backupURL)
                        document = try decoder.decode(CapnoStoreDocument.self, from: backupData)
                        lastLoadWarning = "Recovered data from previous backup."
                        return
                    } catch {
                        logger.error("Backup store also failed to decode: \(error.localizedDescription)")
                    }
                }
                lastLoadWarning = "Couldn't read saved log. Started fresh and kept the old file."
                document = CapnoStoreDocument()
            }
        }
    }

    func save() {
        document.updatedAt = .now
        writeLocalAtomically()
        scheduleICloudPush()
    }

    private func writeLocalAtomically() {
        let fm = FileManager.default
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        do {
            if fm.fileExists(atPath: fileURL.path) {
                let current = try Data(contentsOf: fileURL)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if (try? decoder.decode(CapnoStoreDocument.self, from: current)) != nil {
                    try current.write(to: backupURL, options: .atomic)
                }
            }
            let encoded = try encoder.encode(document)
            try encoded.write(to: fileURL, options: .atomic)
        } catch {
            logger.error("Failed to save Capno store: \(error.localizedDescription)")
        }
    }

    private func scheduleICloudPush() {
        guard let syncer = iCloudSyncer else { return }
        let snapshot = document
        Task { [weak self] in
            let outcome = await syncer.push(document: snapshot)
            guard let self else { return }
            self.applyCloudOutcome(outcome)
        }
    }

    func syncWithICloud() async {
        guard let syncer = iCloudSyncer else {
            iCloudStatus = .unavailable
            return
        }
        let snapshot = document
        let outcome = await syncer.sync(local: snapshot)
        applyCloudOutcome(outcome)
    }

    private func applyCloudOutcome(_ outcome: ICloudDriveSyncer.SyncOutcome) {
        if let mergedFromCloud = outcome.mergedDocument {
            let finalDoc = CapnoStoreDocument.merged(local: document, cloud: mergedFromCloud)
            if finalDoc != document {
                document = finalDoc
                recomputeLearnedInhaleVolume()
                writeLocalAtomically()
            }
        }
        iCloudStatus = outcome.status
    }

    /// Explicitly persists a failed/incomplete attempt (with its raw 10 Hz telemetry) before retrying.
    func recordRetryAttempt(_ attempt: BreathReading) {
        add(attempt)
    }

    func add(_ reading: BreathReading) {
        var r = reading
        // Auto-link Overnight pair ONLY when both breaths are real, complete, comparable fixed-window readings
        if r.pairedReadingID == nil, r.repeatSessionID == nil, r.tag.isFasted,
           r.isEligibleFixedWindowReading, let rFixed = r.fixedFlowCO2
        {
            if let night = findOvernightPartner(for: r), let nFixed = night.fixedFlowCO2 {
                let delta = ((rFixed - nFixed) * 100).rounded() / 100
                r.pairedReadingID = night.id
                r.pairKind = .overnight
                r.pairDeltaCO2 = delta
                let sign = delta < 0 ? "−" : "+"
                r.pairLabel = String(format: "%@%.2f pp overnight", sign, abs(delta))
            }
        }
        document.deletedReadingIDs.removeAll { $0 == r.id }
        document.readings.insert(r, at: 0)
        recentlyDeleted = nil
        recomputeLearnedInhaleVolume()
        save()
    }

    func delete(_ reading: BreathReading) {
        guard let idx = document.readings.firstIndex(where: { $0.id == reading.id }) else { return }
        document.readings.remove(at: idx)
        if !document.deletedReadingIDs.contains(reading.id) {
            document.deletedReadingIDs.append(reading.id)
        }
        recentlyDeleted = (reading, idx)
        recomputeLearnedInhaleVolume()
        save()
    }

    func undoDelete() {
        guard let item = recentlyDeleted else { return }
        let safeIdx = min(item.index, document.readings.count)
        document.deletedReadingIDs.removeAll { $0 == item.reading.id }
        document.readings.insert(item.reading, at: safeIdx)
        recentlyDeleted = nil
        recomputeLearnedInhaleVolume()
        save()
    }

    func updateTag(for id: UUID, to newTag: BreathTag) {
        guard let idx = document.readings.firstIndex(where: { $0.id == id }) else { return }
        guard document.readings[idx].tag != newTag else { return }
        document.readings[idx].tag = newTag
        save()
    }

    func updateWandMetadata(name: String?, serial: String?, firmware: String?) {
        var changed = false
        if let name, document.lastWandName != name { document.lastWandName = name; changed = true }
        if let serial, document.lastSerial != serial { document.lastSerial = serial; changed = true }
        if let firmware, document.lastFirmware != firmware { document.lastFirmware = firmware; changed = true }
        if changed { save() }
    }

    func setCachedSynthesis(_ line: String?, key: String) {
        document.cachedSynthesis = line
        document.cachedSynthesisKey = key
        save()
    }

    // MARK: - Pairing, Repeatability & Overnight Pairs

    /// Detects pairing context:
    /// - `.repeatability` ONLY when `explicitRepeatTargetID` is supplied (explicit `Save + 2m repeat` session).
    /// - Never computes a delta between non-comparable measurements (e.g. incomplete exhale vs fixed window).
    func detectPairingSuggestion(
        for candidate: BreathReading,
        explicitRepeatTargetID: UUID? = nil
    ) -> PairingSuggestion? {
        // 1. Explicit repeat session -> link directly to Breath 1
        if let targetID = explicitRepeatTargetID,
           let first = document.readings.first(where: { $0.id == targetID })
        {
            let dt = max(0, candidate.timestamp.timeIntervalSince(first.timestamp))
            let prevTime = first.timestamp.formatted(date: .omitted, time: .shortened)
            let mins = Int(dt) / 60
            let secs = Int(dt) % 60
            let gapStr = mins > 0 ? "\(mins)m \(secs)s apart" : "\(secs)s apart"

            if let f1 = first.fixedFlowCO2, let f2 = candidate.fixedFlowCO2,
               let a1 = first.algorithmVersion, a1 == candidate.algorithmVersion
            {
                let signedDelta = ((f2 - f1) * 100).rounded() / 100
                let sign = signedDelta < 0 ? "−" : "+"
                return PairingSuggestion(
                    targetID: first.id,
                    kind: .repeatability,
                    deltaCO2: signedDelta,
                    title: String(format: "Repeat pair · %@%.2f pp", sign, abs(signedDelta)),
                    subtitle: String(format: "vs %@ (%.2f%% → %.2f%%) · %@", prevTime, f1, f2, gapStr),
                    label: String(format: "%@%.2f pp repeat", sign, abs(signedDelta)),
                    highConfidence: true
                )
            } else {
                return PairingSuggestion(
                    targetID: first.id,
                    kind: .repeatability,
                    deltaCO2: nil,
                    title: "Repeat attempt · Not comparable",
                    subtitle: "vs \(prevTime) (\(gapStr)) · Excluded from repeatability stats",
                    label: "Incomplete repeat",
                    highConfidence: false
                )
            }
        }

        // Non-repeat pairings require real, complete, comparable fixed-window readings
        guard candidate.isEligibleFixedWindowReading, let candFixed = candidate.fixedFlowCO2 else {
            return nil
        }

        if let prev = document.readings.first(where: { $0.isEligibleFixedWindowReading && $0.algorithmVersion == candidate.algorithmVersion }),
           let prevFixed = prev.fixedFlowCO2
        {
            let dt = candidate.timestamp.timeIntervalSince(prev.timestamp)
            // 2. 10 min – 2.5 h -> Meal / Interval pair (never counted as morning repeatability)
            if dt >= 600 && dt <= 9000 {
                let delta = ((candFixed - prevFixed) * 100).rounded() / 100
                let mins = Int((dt / 60).rounded())
                let prevTime = prev.timestamp.formatted(date: .omitted, time: .shortened)
                let sign = delta < 0 ? "−" : "+"
                return PairingSuggestion(
                    targetID: prev.id,
                    kind: .meal,
                    deltaCO2: delta,
                    title: String(format: "Pair with %@ %@ (%@%.2f pp)", prevTime, prev.tag.rawValue, sign, abs(delta)),
                    subtitle: String(format: "%dm apart · %.2f%% → %.2f%%", mins, prevFixed, candFixed),
                    label: String(format: "%@%.2f pp vs %@", sign, abs(delta), prevTime),
                    highConfidence: true
                )
            }
        }

        // 3. Morning fasted with prior evening reading (5–16h earlier) -> Overnight pair (kept in Log -> Pairs)
        if let night = findOvernightPartner(for: candidate), let nightFixed = night.fixedFlowCO2 {
            let delta = ((candFixed - nightFixed) * 100).rounded() / 100
            let sign = delta < 0 ? "−" : "+"
            let hrs = Int((candidate.timestamp.timeIntervalSince(night.timestamp) / 3600).rounded())
            return PairingSuggestion(
                targetID: night.id,
                kind: .overnight,
                deltaCO2: delta,
                title: String(format: "Overnight pair (%@%.2f pp)", sign, abs(delta)),
                subtitle: String(format: "%dh gap · %.2f%% → %.2f%%", hrs, nightFixed, candFixed),
                label: String(format: "%@%.2f pp overnight", sign, abs(delta)),
                highConfidence: true
            )
        }

        return nil
    }

    func findOvernightPartner(for reading: BreathReading) -> BreathReading? {
        guard reading.isEligibleFixedWindowReading else { return nil }
        let hour = Calendar.current.component(.hour, from: reading.timestamp)
        guard hour >= 4 && hour <= 12 else { return nil }
        return document.readings.first { prior in
            guard prior.id != reading.id,
                  prior.isEligibleFixedWindowReading,
                  prior.algorithmVersion == reading.algorithmVersion
            else { return false }
            let hours = reading.timestamp.timeIntervalSince(prior.timestamp) / 3600.0
            return hours >= 5.0 && hours <= 16.0
        }
    }

    func latestOvernightSwitch() -> OvernightSwitchSummary? {
        for r in document.readings where r.pairKind == .overnight && r.isEligibleFixedWindowReading {
            if let pid = r.pairedReadingID,
               let night = document.readings.first(where: { $0.id == pid && $0.isEligibleFixedWindowReading }),
               let f1 = night.fixedFlowCO2, let f2 = r.fixedFlowCO2
            {
                return OvernightSwitchSummary(morning: r, evening: night, deltaCO2: f2 - f1)
            }
        }
        return nil
    }

    /// Strict morning repeatability summary:
    /// - Explicit repeat sessions only (`repeatSessionID` matching Breath 1 & Breath 2)
    /// - Both breaths must be: real (not simulated), complete (`fixedWindowReached == true` with `fixedFlowCO2`),
    ///   same non-empty `algorithmVersion`, `fasted`, `rested`, and on the same calendar day.
    /// - At most ONE eligible pair per calendar morning (earliest eligible pair on that morning).
    /// - Preserves ALL eligible disagreements AND records all excluded repeat attempts separately.
    func repeatabilitySummary() -> RepeatabilitySummary? {
        let byID = Dictionary(uniqueKeysWithValues: document.readings.map { ($0.id, $0) })
        let cal = Calendar.current

        var passingCandidates: [RepeatabilityPair] = []
        var excluded: [ExcludedRepeatAttempt] = []

        // Process chronologically ascending so earliest eligible pair per morning wins deterministically
        let repeatSeconds = document.readings
            .filter { $0.pairKind == .repeatability }
            .sorted { $0.timestamp < $1.timestamp }

        for second in repeatSeconds {
            guard let pid = second.pairedReadingID, let first = byID[pid] else { continue }
            let gap = max(0, second.timestamp.timeIntervalSince(first.timestamp))

            if let reason = Self.repeatabilityExclusionReason(first: first, second: second, calendar: cal) {
                excluded.append(ExcludedRepeatAttempt(
                    id: second.id,
                    first: first,
                    second: second,
                    reason: reason,
                    gapSeconds: gap
                ))
                continue
            }

            guard let f1 = first.fixedFlowCO2, let f2 = second.fixedFlowCO2 else { continue }
            let signed = ((f2 - f1) * 100).rounded() / 100
            passingCandidates.append(RepeatabilityPair(
                id: second.id,
                first: first,
                second: second,
                signedDeltaPP: signed,
                absDeltaPP: abs(signed),
                gapSeconds: gap
            ))
        }

        // Enforce at most ONE eligible pair per calendar morning (earliest pair on that day)
        var eligibleByDay: [Date: RepeatabilityPair] = [:]
        var eligible: [RepeatabilityPair] = []
        for candidate in passingCandidates {
            let day = cal.startOfDay(for: candidate.first.timestamp)
            if eligibleByDay[day] == nil {
                eligibleByDay[day] = candidate
                eligible.append(candidate)
            } else {
                excluded.append(ExcludedRepeatAttempt(
                    id: candidate.id,
                    first: candidate.first,
                    second: candidate.second,
                    reason: "Extra same-morning pair",
                    gapSeconds: candidate.gapSeconds
                ))
            }
        }

        guard !eligible.isEmpty || !excluded.isEmpty else { return nil }

        let newestFirstEligible = eligible.sorted { $0.second.timestamp > $1.second.timestamp }
        let newestFirstExcluded = excluded.sorted { $0.second.timestamp > $1.second.timestamp }

        let medAbs: Double? = newestFirstEligible.isEmpty
            ? nil
            : Self.median(of: newestFirstEligible.map(\.absDeltaPP).sorted())
        let medSigned: Double? = newestFirstEligible.isEmpty
            ? nil
            : Self.median(of: newestFirstEligible.map(\.signedDeltaPP).sorted())

        return RepeatabilitySummary(
            pairs: newestFirstEligible,
            excludedAttempts: newestFirstExcluded,
            medianAbsDiffPP: medAbs,
            medianSignedBiasPP: medSigned,
            morningCount: newestFirstEligible.count
        )
    }

    private static func repeatabilityExclusionReason(
        first: BreathReading,
        second: BreathReading,
        calendar: Calendar
    ) -> String? {
        guard let s1 = first.repeatSessionID, let s2 = second.repeatSessionID, s1 == s2 else {
            return "Not a repeat session"
        }
        guard first.isRealBreath && second.isRealBreath else {
            return "Simulated breath"
        }
        guard first.fixedWindowReached == true, second.fixedWindowReached == true,
              first.fixedFlowCO2 != nil, second.fixedFlowCO2 != nil
        else {
            return "Incomplete exhale (<65k)"
        }
        guard let a1 = first.algorithmVersion, let a2 = second.algorithmVersion,
              !a1.isEmpty, a1 == a2
        else {
            return "Different slice method"
        }
        guard first.tag == .fasted && second.tag == .fasted else {
            return "Not fasted"
        }
        guard first.rested && second.rested else {
            return "Not at rest"
        }
        guard calendar.isDate(first.timestamp, inSameDayAs: second.timestamp) else {
            return "Different calendar day"
        }
        return nil
    }

    private static func median(of sorted: [Double]) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        }
        return (sorted[mid - 1] + sorted[mid]) / 2.0
    }

    // MARK: - Inhale Target Learning

    private func recomputeLearnedInhaleVolume() {
        let vols = document.readings
            .filter { $0.isEligibleFixedWindowReading && $0.holdSeconds >= 9.0 }
            .compactMap(\.inhaleVolumeTicks)
            .prefix(6)
            .sorted()
        guard vols.count >= 3 else { return }
        let median = vols[vols.count / 2]
        document.learnedInhaleVolume = max(45_000, min(105_000, median.rounded()))
    }

    // MARK: - Queries & Widget Sync

    func readings(inDays days: Int, referenceDate: Date = .now) -> [BreathReading] {
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: referenceDate) else {
            return document.readings
        }
        return document.readings.filter { $0.timestamp >= cutoff }
    }

    /// Strict real, complete fixed-window readings only (excludes legacy, incomplete, and simulated readings).
    func fixedWindowReadings(inDays days: Int, referenceDate: Date = .now) -> [BreathReading] {
        readings(inDays: days, referenceDate: referenceDate).filter(\.isEligibleFixedWindowReading)
    }

    func fastedAverage(inDays days: Int, referenceDate: Date = .now) -> Double? {
        let vals = fixedWindowReadings(inDays: days, referenceDate: referenceDate)
            .filter { $0.tag.isFasted && $0.rested }
            .compactMap(\.fixedFlowCO2)
        guard !vals.isEmpty else { return nil }
        return vals.reduce(0, +) / Double(vals.count)
    }

    func fastedBaseline(excluding id: UUID? = nil) -> BreathReading? {
        document.readings.first { $0.isEligibleFixedWindowReading && $0.tag.isFasted && $0.rested && $0.id != id }
    }

    func hasRealMorningBreathToday(now: Date = .now) -> Bool {
        let cal = Calendar.current
        return document.readings.contains { r in
            let hour = cal.component(.hour, from: r.timestamp)
            return r.isRealBreath
                && r.tag.isFasted
                && cal.isDate(r.timestamp, inSameDayAs: now)
                && (4..<13).contains(hour)
        }
    }

    func hasAnyRealMorningBreathToday(now: Date = .now) -> Bool {
        let cal = Calendar.current
        return document.readings.contains { r in
            let hour = cal.component(.hour, from: r.timestamp)
            return r.isRealBreath
                && cal.isDate(r.timestamp, inSameDayAs: now)
                && (4..<13).contains(hour)
        }
    }

    func latestRealBreathDate() -> Date? {
        document.readings.first(where: \.isRealBreath)?.timestamp
    }

    func pushWidgetSnapshot(health: HealthContext, synthesis: String?) {
        guard syncWidgets else { return }
        let rep = repeatabilitySummary()
        let eligibleFixed = fixedWindowReadings(inDays: 365)

        let cal = Calendar.current
        let todayFasted = document.readings
            .filter {
                $0.isRealBreath
                    && $0.tag.isFasted
                    && cal.isDateInToday($0.timestamp)
                    && cal.component(.hour, from: $0.timestamp) >= 4
            }
            .sorted { $0.timestamp < $1.timestamp }
        let b1 = todayFasted.first
        let b2: BreathReading? = {
            guard let b1 else { return nil }
            if let paired = todayFasted.first(where: {
                $0.id != b1.id && ($0.pairedReadingID == b1.id || ($0.repeatSessionID != nil && $0.repeatSessionID == b1.repeatSessionID))
            }) {
                return paired
            }
            return todayFasted.dropFirst().first
        }()

        let pairCount = (b1 != nil ? 1 : 0) + (b2 != nil ? 1 : 0)
        let pairStatus: String = {
            if let b2 {
                if !b2.rested { return "B2 excl. ▲" }
                if b2.isIncompleteExhale { return "B2 short ▲" }
                if let d = b2.formattedSignedDeltaPP { return "\(d) ✓" }
                return "2/2 today ✓"
            }
            if let b1 {
                if !b1.rested { return "B1 excl. ▲" }
                if b1.isIncompleteExhale { return "B1 short ▲" }
                return "1/2 today"
            }
            return "0/2 today"
        }()

        let honestRestSummary: String = {
            if !health.isRested { return health.restReason }
            if !health.isRestVerified { return "HR unverified" }
            return health.restReason
        }()

        let snapshot = WidgetSnapshot(
            updatedAt: .now,
            fastedCO2: fastedAverage(inDays: 7),
            latestCO2: eligibleFixed.first?.fixedFlowCO2,
            repeatMedianAbsDiffPP: rep?.medianAbsDiffPP,
            repeatPairCount: rep?.pairCount ?? 0,
            repeatMorningCount: rep?.morningCount ?? 0,
            isRested: health.isRested,
            isRestVerified: health.isRestVerified,
            restSummary: honestRestSummary,
            synthesisLine: document.aiSummaryEnabled ? synthesis : nil,
            sparklinePoints: Array(eligibleFixed.prefix(7).reversed().compactMap(\.fixedFlowCO2)),
            todayBreath1CO2: b1?.fixedFlowCO2,
            todayBreath2CO2: b2?.fixedFlowCO2,
            todayBreath2DeltaPP: b2?.pairDeltaCO2,
            todayPairCount: pairCount,
            todayPairStatus: pairStatus
        )
        WidgetSnapshotStore.write(snapshot)
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func quarantineCorruptFile() {
        let ts = Int(Date().timeIntervalSince1970)
        let quarantine = fileURL.deletingLastPathComponent()
            .appendingPathComponent("store.corrupt-\(ts).json")
        try? FileManager.default.moveItem(at: fileURL, to: quarantine)
    }
}

enum WidgetSnapshotStore {
    static func containerURL() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: WidgetSnapshot.appGroupID)?
            .appendingPathComponent(WidgetSnapshot.filename)
    }

    static func write(_ snapshot: WidgetSnapshot) {
        guard let url = containerURL() else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }

    static func read() -> WidgetSnapshot? {
        guard let url = containerURL(), let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WidgetSnapshot.self, from: data)
    }
}

enum CapnoExporter {
    static func csv(readings: [BreathReading]) -> String {
        let iso = ISO8601DateFormatter()
        var lines = [
            "timestamp,algorithm_version,is_simulated,repeat_session_id,tag,rested,fixed_window_reached,fixed_co2_45k_65k_pct,rel_co2_70_90_pct,peak_co2_pct,weighted_co2_pct,plateau_slope_pp_per_s,exhale_flow_counts,inhale_flow_counts,vol_ratio_pct,pair_kind,pair_delta_pp,inhale_s,hold_s,exhale_s,in_zone_pct,ambient_co2_pct,hr_bpm,rhr_bpm,sleep_min,last_workout,minutes_since_last_meal"
        ]
        for r in readings {
            let algo = r.algorithmVersion ?? "legacy-rel-70-90"
            let sim = r.isSimulated == true ? "true" : "false"
            let sessionID = r.repeatSessionID?.uuidString ?? ""
            let reached = r.fixedWindowReached.map(String.init) ?? ""
            // STRICT: NEVER populate fixed_co2_45k_65k_pct with fallback or legacy readings
            let fixedCO2 = r.fixedFlowCO2.map { String(format: "%.2f", $0) } ?? ""
            let relCO2 = r.effectiveRelativeCO2.map { String(format: "%.2f", $0) } ?? ""
            let slope = r.plateauSlopePctPerSec.map { String(format: "%.3f", $0) } ?? ""
            let exhTicks = r.exhaleFlowTicks.map { String(format: "%.0f", $0) } ?? ""
            let inhTicks = r.inhaleVolumeTicks.map { String(format: "%.0f", $0) } ?? ""
            let volRatio = r.exhaleVolumeRatioPct.map(String.init) ?? ""
            let pKind = r.pairKind?.rawValue ?? ""
            let pDelta = r.pairDeltaCO2.map { String(format: "%.2f", $0) } ?? ""
            let hr = r.health.heartRate.map(String.init) ?? ""
            let rhr = r.health.restingHeartRate.map(String.init) ?? ""
            let sleep = r.health.sleepMinutes.map(String.init) ?? ""
            let workout = (r.health.lastWorkoutSummary ?? "").replacingOccurrences(of: ",", with: ";")
            let mealMins = r.health.minutesSinceLastMeal.map(String.init) ?? ""
            lines.append(
                "\(iso.string(from: r.timestamp)),\(algo),\(sim),\(sessionID),\(r.tag.rawValue),\(r.rested),\(reached),\(fixedCO2),\(relCO2),\(String(format: "%.2f", r.peakCO2)),\(String(format: "%.2f", r.weightedCO2)),\(slope),\(exhTicks),\(inhTicks),\(volRatio),\(pKind),\(pDelta),\(String(format: "%.1f", r.inhaleSeconds)),\(String(format: "%.1f", r.holdSeconds)),\(String(format: "%.1f", r.exhaleSeconds)),\(r.inZonePercent),\(String(format: "%.2f", r.ambientCO2)),\(hr),\(rhr),\(sleep),\"\(workout)\",\(mealMins)"
            )
        }
        return lines.joined(separator: "\n")
    }

    struct RawExportEnvelope: Encodable {
        let version: Int
        let algorithmVersion: String
        let exportedAt: Date
        let wandName: String?
        let readings: [BreathReading]
    }

    static func rawJSON(readings: [BreathReading], wandName: String?) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let envelope = RawExportEnvelope(
            version: 3,
            algorithmVersion: BreathReading.currentAlgorithmVersion,
            exportedAt: .now,
            wandName: wandName,
            readings: readings
        )
        guard let data = try? encoder.encode(envelope), let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}
