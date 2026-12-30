import Foundation
import Observation
import UIKit
import UserNotifications
import os

extension Notification.Name {
    static let capnoOpenBreathe = Notification.Name("capno.openBreathe")
}

struct MealEvent: Equatable, Sendable {
    let startDate: Date
    let endDate: Date
    let totalKcal: Int
}

/// Manages quiet, auto-suppressing local notifications for:
/// 1) Morning wake-up (Apple Health sleep finished + 5-min seated settle, plus optional fallback time)
/// 2) Post-meal (+60 min after Apple Health dietary energy write)
/// 3) Shortcuts App Intents (`ScheduleMorningBreathIntent`, `SchedulePostMealBreathIntent`)
@MainActor
@Observable
final class ReminderManager {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.example.capno", category: "Reminders")
    private let delegateBridge = NotificationDelegateBridge()

    private static let morningSleepKey = "capno.reminder.morningSleep"
    private static let morningFallbackKey = "capno.reminder.morningFallback"
    private static let morningHourKey = "capno.reminder.morningHour"
    private static let morningMinuteKey = "capno.reminder.morningMinute"
    private static let postMealKey = "capno.reminder.postMeal"
    private static let lastSleepNotifiedDayKey = "capno.reminder.lastSleepDay"
    private static let lastMealNotifiedStartKey = "capno.reminder.lastMealStart"

    static let morningSleepNotificationID = "capno.morning.sleep"
    static let morningFallbackNotificationID = "capno.morning.fallback"
    static let postMealNotificationID = "capno.postmeal.health"
    static let shortcutMorningNotificationID = "capno.shortcut.morning"
    static let shortcutPostMealNotificationID = "capno.shortcut.postmeal"
    static let repeatDoneNotificationID = "capno.repeat.done"

    static let allNotificationIDs: [String] = [
        morningSleepNotificationID,
        morningFallbackNotificationID,
        postMealNotificationID,
        shortcutMorningNotificationID,
        shortcutPostMealNotificationID,
        repeatDoneNotificationID
    ]

    static let morningNotificationIDs: [String] = [
        morningSleepNotificationID,
        morningFallbackNotificationID,
        shortcutMorningNotificationID
    ]

    static let postMealNotificationIDs: [String] = [
        postMealNotificationID,
        shortcutPostMealNotificationID
    ]

    nonisolated static let minPostMealKcal = 250
    nonisolated static let postMealCooldownSeconds: TimeInterval = 3 * 3600

    private(set) var notificationAuthorized = false
    var hasMorningBreathTodayProvider: (() -> Bool)?

    var morningSleepReminderEnabled: Bool {
        didSet {
            UserDefaults.standard.set(morningSleepReminderEnabled, forKey: Self.morningSleepKey)
            if !morningSleepReminderEnabled {
                let center = UNUserNotificationCenter.current()
                center.removePendingNotificationRequests(withIdentifiers: [Self.morningSleepNotificationID])
                center.removeDeliveredNotifications(withIdentifiers: [Self.morningSleepNotificationID])
            }
        }
    }

    var morningFallbackEnabled: Bool {
        didSet {
            UserDefaults.standard.set(morningFallbackEnabled, forKey: Self.morningFallbackKey)
            let breathed = hasMorningBreathTodayProvider?() ?? false
            Task { await refreshFallbackReminder(alreadyBreathedToday: breathed) }
        }
    }

    var morningFallbackTime: Date {
        didSet {
            let comps = Calendar.current.dateComponents([.hour, .minute], from: morningFallbackTime)
            UserDefaults.standard.set(comps.hour ?? 7, forKey: Self.morningHourKey)
            UserDefaults.standard.set(comps.minute ?? 30, forKey: Self.morningMinuteKey)
            if morningFallbackEnabled {
                let breathed = hasMorningBreathTodayProvider?() ?? false
                Task { await refreshFallbackReminder(alreadyBreathedToday: breathed) }
            }
        }
    }

    var postMealReminderEnabled: Bool {
        didSet {
            UserDefaults.standard.set(postMealReminderEnabled, forKey: Self.postMealKey)
            if !postMealReminderEnabled {
                let center = UNUserNotificationCenter.current()
                center.removePendingNotificationRequests(withIdentifiers: [Self.postMealNotificationID])
                center.removeDeliveredNotifications(withIdentifiers: [Self.postMealNotificationID])
            }
        }
    }

    init() {
        let ud = UserDefaults.standard
        self.morningSleepReminderEnabled = ud.bool(forKey: Self.morningSleepKey)
        self.morningFallbackEnabled = ud.bool(forKey: Self.morningFallbackKey)
        self.postMealReminderEnabled = ud.bool(forKey: Self.postMealKey)

        let h = ud.object(forKey: Self.morningHourKey) as? Int ?? 7
        let m = ud.object(forKey: Self.morningMinuteKey) as? Int ?? 30
        self.morningFallbackTime = Calendar.current.date(bySettingHour: h, minute: m, second: 0, of: .now) ?? .now

        UNUserNotificationCenter.current().delegate = delegateBridge
        Task { await refreshAuthorizationStatus() }
    }

    func refreshAuthorizationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notificationAuthorized = settings.authorizationStatus == .authorized
            || settings.authorizationStatus == .provisional
    }

    @discardableResult
    func requestAuthorizationIfNeeded() async -> Bool {
        await refreshAuthorizationStatus()
        if notificationAuthorized { return true }
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            notificationAuthorized = granted
            return granted
        } catch {
            logger.error("Notification auth failed: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Pure Decision Helpers (Unit-Tested)

    /// Computes when to notify after Apple Watch/Health sleep ends (+5 min seated settle).
    /// Returns nil if user already took a morning breath today, already got a morning reminder today
    /// (from sleep, fallback, or Shortcuts), the app is currently active in the foreground past settle time,
    /// or the sleep end is stale (>45 min old) / outside morning hours (04:00–12:30).
    nonisolated static func computeMorningSleepNotificationDate(
        sleepEnd: Date,
        now: Date,
        alreadyBreathedToday: Bool,
        alreadyNotifiedToday: Bool,
        isAppActive: Bool = false,
        calendar: Calendar = .current
    ) -> Date? {
        guard !alreadyBreathedToday, !alreadyNotifiedToday else { return nil }
        guard calendar.isDate(sleepEnd, inSameDayAs: now) else { return nil }

        let age = now.timeIntervalSince(sleepEnd)
        guard age >= -300 && age <= 45 * 60 else { return nil }

        let comps = calendar.dateComponents([.hour, .minute], from: sleepEnd)
        let minsOfDay = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        guard minsOfDay >= 4 * 60 && minsOfDay <= 12 * 60 + 30 else { return nil }

        let settleTarget = sleepEnd.addingTimeInterval(5 * 60)
        if settleTarget > now.addingTimeInterval(3) {
            return settleTarget
        }
        // Never fire an immediate catch-up banner while the user is already inside Capno.
        return isAppActive ? nil : now.addingTimeInterval(3)
    }

    /// Computes when to notify 60 minutes after an Apple Health dietary energy meal write.
    /// Returns nil if meal is <250 kcal (ignores small snacks/coffee), within 3 hours of the last
    /// post-meal reminder, a breath was already recorded after the meal, or the 60-minute mark has passed.
    nonisolated static func computePostMealNotificationDate(
        meal: MealEvent,
        now: Date,
        lastBreathDate: Date?,
        lastNotifiedMealStart: Date? = nil
    ) -> Date? {
        guard meal.totalKcal >= minPostMealKcal else { return nil }
        if let lastNotifiedMealStart,
           abs(meal.startDate.timeIntervalSince(lastNotifiedMealStart)) < postMealCooldownSeconds
        {
            return nil
        }
        if let lastBreathDate, lastBreathDate >= meal.startDate.addingTimeInterval(15 * 60) {
            return nil
        }
        let target = meal.startDate.addingTimeInterval(60 * 60)
        guard target > now.addingTimeInterval(60) else { return nil }
        return target
    }

    // MARK: - Live Scheduling & Expiration

    /// Expires stale delivered banners as soon as the user opens Capno, and keeps pending
    /// morning reminders suppressed once a morning breath has been recorded.
    func onAppBecameActive(hasMorningBreathToday: Bool) async {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: Self.allNotificationIDs)
        if hasMorningBreathToday {
            center.removePendingNotificationRequests(withIdentifiers: [
                Self.morningSleepNotificationID,
                Self.shortcutMorningNotificationID
            ])
            UserDefaults.standard.set(Self.dayStamp(for: .now), forKey: Self.lastSleepNotifiedDayKey)
        }
        await refreshFallbackReminder(alreadyBreathedToday: hasMorningBreathToday)
    }

    private static func hasDeliveredMorningNotificationToday(
        center: UNUserNotificationCenter,
        now: Date = .now,
        calendar: Calendar = .current
    ) async -> Bool {
        let delivered = await center.deliveredNotifications()
        return delivered.contains { notif in
            morningNotificationIDs.contains(notif.request.identifier)
                && calendar.isDate(notif.date, inSameDayAs: now)
        }
    }

    private static func hasPendingMorningReminder(
        center: UNUserNotificationCenter,
        excluding excludedID: String? = nil
    ) async -> Bool {
        let pending = await center.pendingNotificationRequests()
        let activeIDs = [morningSleepNotificationID, shortcutMorningNotificationID]
        return pending.contains { req in
            req.identifier != excludedID && activeIDs.contains(req.identifier)
        }
    }

    func handleSleepEnded(_ sleepEnd: Date, hasRealMorningBreathToday: Bool) async {
        guard morningSleepReminderEnabled else { return }
        await refreshAuthorizationStatus()
        guard notificationAuthorized else { return }

        let center = UNUserNotificationCenter.current()
        let now = Date()
        let dayKey = Self.dayStamp(for: now)
        let alreadyMarked = UserDefaults.standard.string(forKey: Self.lastSleepNotifiedDayKey) == dayKey
        let alreadyDelivered = await Self.hasDeliveredMorningNotificationToday(center: center, now: now)
        let alreadyPending = await Self.hasPendingMorningReminder(center: center, excluding: Self.morningSleepNotificationID)
        let alreadyNotified = alreadyMarked || alreadyDelivered || alreadyPending
        if alreadyDelivered && !alreadyMarked {
            UserDefaults.standard.set(dayKey, forKey: Self.lastSleepNotifiedDayKey)
        }
        let isActive = UIApplication.shared.applicationState == .active

        guard let fireDate = Self.computeMorningSleepNotificationDate(
            sleepEnd: sleepEnd,
            now: now,
            alreadyBreathedToday: hasRealMorningBreathToday,
            alreadyNotifiedToday: alreadyNotified,
            isAppActive: isActive
        ) else { return }

        let delay = max(2, fireDate.timeIntervalSinceNow)
        let content = UNMutableNotificationContent()
        content.title = "Morning breath"
        content.body = "Sit quietly and tap for 2 morning breaths, 2 min apart."
        content.sound = .default
        content.userInfo = ["action": "breathe"]

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
        let req = UNNotificationRequest(identifier: Self.morningSleepNotificationID, content: content, trigger: trigger)
        do {
            try await center.add(req)
            UserDefaults.standard.set(dayKey, forKey: Self.lastSleepNotifiedDayKey)
            await refreshFallbackReminder(alreadyBreathedToday: hasRealMorningBreathToday)
        } catch {
            logger.error("Failed scheduling sleep-end reminder: \(error.localizedDescription)")
        }
    }

    func handleMealLogged(_ meal: MealEvent, lastRealBreathDate: Date?) async {
        guard postMealReminderEnabled else { return }
        await refreshAuthorizationStatus()
        guard notificationAuthorized else { return }

        let lastNotifiedTs = UserDefaults.standard.double(forKey: Self.lastMealNotifiedStartKey)
        let lastNotifiedDate = lastNotifiedTs > 0 ? Date(timeIntervalSince1970: lastNotifiedTs) : nil

        guard let fireDate = Self.computePostMealNotificationDate(
            meal: meal,
            now: .now,
            lastBreathDate: lastRealBreathDate,
            lastNotifiedMealStart: lastNotifiedDate
        ) else { return }

        let delay = max(5, fireDate.timeIntervalSinceNow)
        let content = UNMutableNotificationContent()
        content.title = "60 min post-meal"
        content.body = "Tap for a seated follow-up breath (\(meal.totalKcal) kcal logged)."
        content.sound = .default
        content.userInfo = ["action": "breathe"]

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
        let req = UNNotificationRequest(identifier: Self.postMealNotificationID, content: content, trigger: trigger)
        do {
            try await UNUserNotificationCenter.current().add(req)
            UserDefaults.standard.set(meal.startDate.timeIntervalSince1970, forKey: Self.lastMealNotifiedStartKey)
        } catch {
            logger.error("Failed scheduling post-meal reminder: \(error.localizedDescription)")
        }
    }

    func refreshFallbackReminder(alreadyBreathedToday: Bool) async {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.morningFallbackNotificationID])
        guard morningFallbackEnabled else { return }

        await refreshAuthorizationStatus()
        guard notificationAuthorized else { return }

        let now = Date()
        let cal = Calendar.current
        let hm = cal.dateComponents([.hour, .minute], from: morningFallbackTime)
        let content = UNMutableNotificationContent()
        content.title = "Morning breath"
        content.body = "Before food or coffee. Tap for 2 seated morning breaths."
        content.sound = .default
        content.userInfo = ["action": "breathe"]

        let alreadyNotifiedToday = UserDefaults.standard.string(forKey: Self.lastSleepNotifiedDayKey) == Self.dayStamp(for: now)
        let todayTarget = cal.date(bySettingHour: hm.hour ?? 7, minute: hm.minute ?? 30, second: 0, of: now)
        let shouldSkipToday = (alreadyBreathedToday || alreadyNotifiedToday) && (todayTarget.map { $0 > now } ?? false)

        let trigger: UNNotificationTrigger
        if shouldSkipToday,
           let tomorrow = cal.date(byAdding: .day, value: 1, to: now),
           let target = cal.date(bySettingHour: hm.hour ?? 7, minute: hm.minute ?? 30, second: 0, of: tomorrow)
        {
            // Skip today's fallback since the user already breathed or got a morning nudge today.
            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: target)
            trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        } else {
            trigger = UNCalendarNotificationTrigger(dateMatching: hm, repeats: true)
        }

        let req = UNNotificationRequest(identifier: Self.morningFallbackNotificationID, content: content, trigger: trigger)
        try? await center.add(req)
    }

    func onBreathSaved(isMorningFastedToday: Bool) async {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: Self.postMealNotificationIDs)
        center.removeDeliveredNotifications(withIdentifiers: Self.postMealNotificationIDs)
        if isMorningFastedToday {
            center.removePendingNotificationRequests(withIdentifiers: [
                Self.morningSleepNotificationID,
                Self.shortcutMorningNotificationID
            ])
            center.removeDeliveredNotifications(withIdentifiers: Self.morningNotificationIDs)
            UserDefaults.standard.set(Self.dayStamp(for: .now), forKey: Self.lastSleepNotifiedDayKey)
            await refreshFallbackReminder(alreadyBreathedToday: true)
        }
    }

    /// Schedules a quiet completion banner at the exact wall-clock end of the 2-minute repeat rest.
    static func scheduleRepeatDoneNotification(at endDate: Date) {
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
            }
            let updated = await center.notificationSettings()
            guard updated.authorizationStatus == .authorized || updated.authorizationStatus == .provisional else {
                return
            }

            let delay = max(2, endDate.timeIntervalSinceNow)
            let content = UNMutableNotificationContent()
            content.title = "Breath 2 ready"
            content.body = "2 minutes up. Tap to record Breath 2."
            content.sound = .default
            content.userInfo = ["action": "breathe"]

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
            let req = UNNotificationRequest(identifier: repeatDoneNotificationID, content: content, trigger: trigger)
            center.removePendingNotificationRequests(withIdentifiers: [repeatDoneNotificationID])
            try? await center.add(req)
        }
    }

    static func cancelRepeatDoneNotification() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [repeatDoneNotificationID])
        center.removeDeliveredNotifications(withIdentifiers: [repeatDoneNotificationID])
    }

    /// Used by Apple Shortcuts App Intents to schedule an exact wake-up or post-meal nudge.
    static func scheduleShortcutReminder(
        id: String,
        title: String,
        body: String,
        delayMinutes: Int
    ) async throws {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try await center.requestAuthorization(options: [.alert, .sound])
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["action": "breathe"]

        let seconds = max(2, TimeInterval(delayMinutes * 60))
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
        let req = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        if id == shortcutMorningNotificationID {
            // Coordinate with HealthKit sleep & fallback so Shortcuts never stacks a second morning reminder.
            let now = Date()
            let todayKey = dayStamp(for: now)
            let alreadyMarked = UserDefaults.standard.string(forKey: lastSleepNotifiedDayKey) == todayKey
            let alreadyDelivered = await hasDeliveredMorningNotificationToday(center: center, now: now)
            if alreadyMarked || alreadyDelivered {
                UserDefaults.standard.set(todayKey, forKey: lastSleepNotifiedDayKey)
                return
            }
            center.removePendingNotificationRequests(withIdentifiers: [
                morningSleepNotificationID,
                morningFallbackNotificationID
            ])
            UserDefaults.standard.set(todayKey, forKey: lastSleepNotifiedDayKey)
            if UserDefaults.standard.bool(forKey: morningFallbackKey) {
                let cal = Calendar.current
                let h = UserDefaults.standard.object(forKey: morningHourKey) as? Int ?? 7
                let m = UserDefaults.standard.object(forKey: morningMinuteKey) as? Int ?? 30
                if let tomorrow = cal.date(byAdding: .day, value: 1, to: now),
                   let target = cal.date(bySettingHour: h, minute: m, second: 0, of: tomorrow)
                {
                    let fbContent = UNMutableNotificationContent()
                    fbContent.title = "Morning breath"
                    fbContent.body = "Before food or coffee. Tap for 2 seated morning breaths."
                    fbContent.sound = .default
                    fbContent.userInfo = ["action": "breathe"]
                    let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: target)
                    let fbReq = UNNotificationRequest(
                        identifier: morningFallbackNotificationID,
                        content: fbContent,
                        trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                    )
                    try? await center.add(fbReq)
                }
            }
        }
        try await center.add(req)
    }

    private static func dayStamp(for date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }
}

/// Bridges UNUserNotificationCenterDelegate callbacks safely onto MainActor for Swift 6.
final class NotificationDelegateBridge: NSObject, UNUserNotificationCenterDelegate, Sendable {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        // Stay silent while Capno is already open in the foreground.
        []
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        await MainActor.run {
            NotificationCenter.default.post(name: .capnoOpenBreathe, object: nil)
        }
    }
}
