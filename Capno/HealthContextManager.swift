import Foundation
@preconcurrency import HealthKit
import Observation
import os

private struct SendableObserverCompletion: @unchecked Sendable {
    let call: HKObserverQueryCompletionHandler
}

/// Read-only Apple Health context for the Rest Gate (recent HR vs RHR, recent steps, workouts),
/// overnight sleep, passive Apple Health meal timestamps, and background wake/meal observers.
/// Requests access only when explicitly asked.
@MainActor
@Observable
final class HealthContextManager {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.example.capno", category: "HealthKit")
    private let healthStore: HKHealthStore? = HKHealthStore.isHealthDataAvailable() ? HKHealthStore() : nil

    private(set) var isAvailable: Bool = HKHealthStore.isHealthDataAvailable()
    private(set) var hasRequestedAccess: Bool
    private(set) var hasRequestedMealAccess: Bool
    private(set) var context = HealthContext()
    private(set) var isRefreshing = false
    private(set) var lastUpdated: Date?
    private(set) var lastSleepEndDate: Date?
    private(set) var lastMealEvent: MealEvent?

    var onSleepFinished: ((Date) -> Void)?
    var onMealLogged: ((MealEvent) -> Void)?

    private var observersInstalled = false
    private var sleepObserver: HKObserverQuery?
    private var mealObserver: HKObserverQuery?

    private static let requestedKey = "capno.healthkit.requested.v2"
    private static let legacyRequestedKey = "capno.healthkit.requested"

    init() {
        let v2 = UserDefaults.standard.bool(forKey: Self.requestedKey)
        self.hasRequestedMealAccess = v2
        self.hasRequestedAccess = v2 || UserDefaults.standard.bool(forKey: Self.legacyRequestedKey)
    }

    private var readTypes: Set<HKObjectType> {
        var types = Set<HKObjectType>()
        if let hr = HKQuantityType.quantityType(forIdentifier: .heartRate) { types.insert(hr) }
        if let rhr = HKQuantityType.quantityType(forIdentifier: .restingHeartRate) { types.insert(rhr) }
        if let steps = HKQuantityType.quantityType(forIdentifier: .stepCount) { types.insert(steps) }
        if let sleep = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis) { types.insert(sleep) }
        if let energy = HKQuantityType.quantityType(forIdentifier: .dietaryEnergyConsumed) { types.insert(energy) }
        types.insert(HKObjectType.workoutType())
        return types
    }

    func requestAccessAndRefresh() async {
        guard let store = healthStore else { return }
        do {
            try await store.requestAuthorization(toShare: [], read: readTypes)
            hasRequestedAccess = true
            hasRequestedMealAccess = true
            UserDefaults.standard.set(true, forKey: Self.requestedKey)
            startBackgroundObserversIfAuthorized()
            await refresh()
        } catch {
            logger.error("HealthKit auth failed: \(error.localizedDescription)")
        }
    }

    func refreshIfAuthorized() async {
        guard hasRequestedAccess else { return }
        startBackgroundObserversIfAuthorized()
        await refresh()
    }

    /// Installs background HealthKit observers for Sleep Analysis (wake-up) and Dietary Energy (meals).
    func startBackgroundObserversIfAuthorized() {
        guard hasRequestedAccess, !observersInstalled, let store = healthStore else { return }
        observersInstalled = true

        if let sleepType = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis) {
            store.enableBackgroundDelivery(for: sleepType, frequency: .immediate) { _, _ in }
            let query = HKObserverQuery(sampleType: sleepType, predicate: nil) { [weak self] _, completion, error in
                let done = SendableObserverCompletion(call: completion)
                guard error == nil else { done.call(); return }
                Task { @MainActor [weak self] in
                    defer { done.call() }
                    guard let self else { return }
                    if let sleep = await self.fetchLastNightSleepSummary(store) {
                        self.lastSleepEndDate = sleep.endDate
                        self.onSleepFinished?(sleep.endDate)
                    }
                }
            }
            sleepObserver = query
            store.execute(query)
        }

        if let energyType = HKQuantityType.quantityType(forIdentifier: .dietaryEnergyConsumed) {
            store.enableBackgroundDelivery(for: energyType, frequency: .immediate) { _, _ in }
            let query = HKObserverQuery(sampleType: energyType, predicate: nil) { [weak self] _, completion, error in
                let done = SendableObserverCompletion(call: completion)
                guard error == nil else { done.call(); return }
                Task { @MainActor [weak self] in
                    defer { done.call() }
                    guard let self else { return }
                    if let meal = await self.fetchLatestMealEvent(store) {
                        self.lastMealEvent = meal
                        self.onMealLogged?(meal)
                    }
                }
            }
            mealObserver = query
            store.execute(query)
        }
    }

    func refresh() async {
        guard let store = healthStore else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        async let hr = fetchLatestQuantity(store, id: .heartRate, unit: HKUnit.count().unitDivided(by: .minute()), lookbackMinutes: 25)
        async let rhr = fetchLatestQuantity(store, id: .restingHeartRate, unit: HKUnit.count().unitDivided(by: .minute()), lookbackMinutes: 60 * 24 * 7)
        async let steps = fetchSumQuantity(store, id: .stepCount, unit: .count(), lookbackMinutes: 15)
        async let sleep = fetchLastNightSleepSummary(store)
        async let workout = fetchRecentWorkout(store)
        async let meal = fetchLatestMealEvent(store)

        let (hrVal, rhrVal, stepsVal, sleepVal, workoutVal, mealVal) = await (hr, rhr, steps, sleep, workout, meal)
        lastSleepEndDate = sleepVal?.endDate
        lastMealEvent = mealVal

        let minsSinceMeal: Int? = mealVal.map { max(0, Int(Date().timeIntervalSince($0.startDate) / 60.0)) }

        context = HealthContext(
            heartRate: hrVal.map { Int($0.rounded()) },
            restingHeartRate: rhrVal.map { Int($0.rounded()) },
            stepsLast15m: stepsVal.map { Int($0.rounded()) },
            sleepMinutes: sleepVal?.minutes,
            lastWorkoutSummary: workoutVal?.summary,
            minutesSinceWorkout: workoutVal?.minutesAgo,
            minutesSinceLastMeal: minsSinceMeal,
            lastMealKcal: mealVal?.totalKcal
        )
        lastUpdated = .now

        if let end = sleepVal?.endDate {
            onSleepFinished?(end)
        }
        if let mealVal {
            onMealLogged?(mealVal)
        }
    }

    /// Clusters multi-item Apple Health dietaryEnergy samples written within 25 minutes into a single meal event
    /// and returns the most recent meal totaling at least 80 kcal.
    nonisolated static func clusterLatestMeal(
        samples: [(start: Date, end: Date, kcal: Double)],
        gapSeconds: TimeInterval = 25 * 60,
        minMealKcal: Double = 80
    ) -> MealEvent? {
        let sorted = samples
            .filter { $0.kcal > 0 }
            .sorted { $0.start > $1.start } // newest first
        guard !sorted.isEmpty else { return nil }

        var clusters: [MealEvent] = []
        var curStart = sorted[0].start
        var curEnd = sorted[0].end
        var curKcal = sorted[0].kcal

        for s in sorted.dropFirst() {
            if curStart.timeIntervalSince(s.end) <= gapSeconds {
                curStart = min(curStart, s.start)
                curEnd = max(curEnd, s.end)
                curKcal += s.kcal
            } else {
                clusters.append(MealEvent(startDate: curStart, endDate: curEnd, totalKcal: Int(curKcal.rounded())))
                curStart = s.start
                curEnd = s.end
                curKcal = s.kcal
            }
        }
        clusters.append(MealEvent(startDate: curStart, endDate: curEnd, totalKcal: Int(curKcal.rounded())))

        return clusters.first { Double($0.totalKcal) >= minMealKcal }
    }

    private func fetchLatestMealEvent(_ store: HKHealthStore) async -> MealEvent? {
        guard let type = HKQuantityType.quantityType(forIdentifier: .dietaryEnergyConsumed) else { return nil }
        let start = Date().addingTimeInterval(-24 * 3600)
        let pred = HKQuery.predicateForSamples(withStart: start, end: .now, options: .strictStartDate)
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)

        return await withCheckedContinuation { cont in
            let q = HKSampleQuery(sampleType: type, predicate: pred, limit: 100, sortDescriptors: [sort]) { _, samples, _ in
                let tuples: [(start: Date, end: Date, kcal: Double)] = (samples as? [HKQuantitySample] ?? []).map {
                    ($0.startDate, $0.endDate, $0.quantity.doubleValue(for: .kilocalorie()))
                }
                cont.resume(returning: Self.clusterLatestMeal(samples: tuples))
            }
            store.execute(q)
        }
    }

    private func fetchLatestQuantity(_ store: HKHealthStore, id: HKQuantityTypeIdentifier, unit: HKUnit, lookbackMinutes: Int) async -> Double? {
        guard let type = HKQuantityType.quantityType(forIdentifier: id) else { return nil }
        let start = Date().addingTimeInterval(TimeInterval(-lookbackMinutes * 60))
        let pred = HKQuery.predicateForSamples(withStart: start, end: .now, options: .strictStartDate)
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)

        return await withCheckedContinuation { cont in
            let q = HKSampleQuery(sampleType: type, predicate: pred, limit: 1, sortDescriptors: [sort]) { _, samples, _ in
                let val = (samples?.first as? HKQuantitySample)?.quantity.doubleValue(for: unit)
                cont.resume(returning: val)
            }
            store.execute(q)
        }
    }

    private func fetchSumQuantity(_ store: HKHealthStore, id: HKQuantityTypeIdentifier, unit: HKUnit, lookbackMinutes: Int) async -> Double? {
        guard let type = HKQuantityType.quantityType(forIdentifier: id) else { return nil }
        let start = Date().addingTimeInterval(TimeInterval(-lookbackMinutes * 60))
        let pred = HKQuery.predicateForSamples(withStart: start, end: .now, options: .strictStartDate)

        return await withCheckedContinuation { cont in
            let q = HKStatisticsQuery(quantityType: type, quantitySamplePredicate: pred, options: .cumulativeSum) { _, stats, _ in
                cont.resume(returning: stats?.sumQuantity()?.doubleValue(for: unit))
            }
            store.execute(q)
        }
    }

    private func fetchLastNightSleepSummary(_ store: HKHealthStore) async -> (minutes: Int, endDate: Date)? {
        guard let type = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis) else { return nil }
        let start = Date().addingTimeInterval(-24 * 3600)
        let pred = HKQuery.predicateForSamples(withStart: start, end: .now, options: .strictStartDate)

        return await withCheckedContinuation { cont in
            let q = HKSampleQuery(sampleType: type, predicate: pred, limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, samples, _ in
                let asleepValues: Set<Int> = [
                    HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue,
                    HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                    HKCategoryValueSleepAnalysis.asleepDeep.rawValue,
                    HKCategoryValueSleepAnalysis.asleepREM.rawValue
                ]
                let asleepSamples = (samples as? [HKCategorySample] ?? [])
                    .filter { asleepValues.contains($0.value) }
                let seconds = asleepSamples.reduce(0.0) { $0 + $1.endDate.timeIntervalSince($1.startDate) }
                guard seconds > 600, let latestEnd = asleepSamples.map(\.endDate).max() else {
                    cont.resume(returning: nil)
                    return
                }
                cont.resume(returning: (Int((seconds / 60.0).rounded()), latestEnd))
            }
            store.execute(q)
        }
    }

    private func fetchRecentWorkout(_ store: HKHealthStore) async -> (summary: String, minutesAgo: Int)? {
        let start = Date().addingTimeInterval(-36 * 3600)
        let pred = HKQuery.predicateForSamples(withStart: start, end: .now, options: .strictStartDate)
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)

        return await withCheckedContinuation { cont in
            let q = HKSampleQuery(sampleType: .workoutType(), predicate: pred, limit: 1, sortDescriptors: [sort]) { _, samples, _ in
                guard let w = samples?.first as? HKWorkout else {
                    cont.resume(returning: nil)
                    return
                }
                let minsAgo = max(0, Int(Date().timeIntervalSince(w.endDate) / 60.0))
                let durMin = max(1, Int((w.duration / 60.0).rounded()))
                let agoStr = minsAgo < 60 ? "\(minsAgo)m ago" : "\(minsAgo / 60)h ago"
                let name = Self.workoutName(w.workoutActivityType)
                cont.resume(returning: ("\(agoStr) · \(durMin)m \(name)", minsAgo))
            }
            store.execute(q)
        }
    }

    nonisolated private static func workoutName(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .running: return "run"
        case .walking: return "walk"
        case .cycling: return "ride"
        case .traditionalStrengthTraining, .functionalStrengthTraining: return "strength"
        case .swimming: return "swim"
        case .highIntensityIntervalTraining: return "HIIT"
        case .rowing: return "row"
        default: return "workout"
        }
    }
}
