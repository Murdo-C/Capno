import ActivityKit
import Foundation
import os

/// Shared ActivityKit attributes for the 2-minute seated repeat countdown.
/// Must match the identical struct definition in `CapnoWidgets/CapnoRepeatLiveActivity.swift`.
struct CapnoRepeatActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var startDate: Date
        var endDate: Date
    }

    var firstBreathSummary: String
}

/// Pure wall-clock math for the 2-minute repeat countdown (never freezes when iOS suspends the app).
enum RepeatCountdownClock {
    static let durationSeconds: TimeInterval = 120

    static func remainingSeconds(until endDate: Date, now: Date = .now) -> Int {
        let delta = endDate.timeIntervalSince(now)
        if delta <= 0 { return 0 }
        return Int(ceil(delta))
    }

    static func progress(start: Date, end: Date, now: Date = .now) -> Double {
        let total = max(1, end.timeIntervalSince(start))
        let elapsed = now.timeIntervalSince(start)
        return max(0, min(1, elapsed / total))
    }
}

/// Persists an active 2-minute repeat wait so even if iOS terminates Capno in the background,
/// tapping the Dynamic Island Live Activity or completion notification resumes Breath 2 linked to Breath 1.
struct PendingRepeatSession: Codable, Equatable, Sendable {
    let sessionID: UUID
    let firstReadingID: UUID
    let firstBreathSummary: String
    let tagRawValue: String
    let startDate: Date
    let endDate: Date
    var firstBreathRested: Bool? = true

    private static let storageKey = "capno.pendingRepeatSession.v1"

    /// Valid for up to 6 minutes after `startDate` so abandoned sessions never hijack later launches.
    func isStillValid(now: Date = .now) -> Bool {
        now.timeIntervalSince(startDate) >= -10 && now.timeIntervalSince(startDate) <= 360
    }

    static func save(_ session: PendingRepeatSession) {
        if let data = try? JSONEncoder().encode(session) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    static func loadValid(now: Date = .now) -> PendingRepeatSession? {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return nil }
        guard let session = try? JSONDecoder().decode(PendingRepeatSession.self, from: data) else {
            clear()
            return nil
        }
        guard session.isStillValid(now: now) else {
            clear()
            return nil
        }
        return session
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: storageKey)
    }
}

/// Manages the Dynamic Island / Lock Screen Live Activity during the 2-minute repeat wait.
@MainActor
enum RepeatActivityManager {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.example.capno", category: "LiveActivity")

    static func start(firstBreathSummary: String, startDate: Date, endDate: Date) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        Task {
            await endAll()
            let attributes = CapnoRepeatActivityAttributes(firstBreathSummary: firstBreathSummary)
            let state = CapnoRepeatActivityAttributes.ContentState(startDate: startDate, endDate: endDate)
            let content = ActivityContent(state: state, staleDate: endDate.addingTimeInterval(60))
            do {
                _ = try Activity.request(attributes: attributes, content: content, pushType: nil)
            } catch {
                logger.error("Could not start repeat Live Activity: \(error.localizedDescription)")
            }
        }
    }

    static func endAll() async {
        for activity in Activity<CapnoRepeatActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    static func endAllDetached() {
        Task { await endAll() }
    }
}
