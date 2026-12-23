import AppIntents
import Foundation

/// Shortcuts action designed for Apple's "Sleep → Waking Up" personal automation.
/// Schedules a quiet Capno morning breath reminder after a short seated settle period (default 5 min).
struct ScheduleMorningBreathIntent: AppIntent {
    static let title: LocalizedStringResource = "Schedule Morning Breath"
    static let description = IntentDescription("Schedules a quiet Capno morning breath reminder after waking (default 5 minutes to settle seated).")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Settle delay (minutes)", default: 5)
    var delayMinutes: Int

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let clamped = max(0, min(60, delayMinutes))
        try await ReminderManager.scheduleShortcutReminder(
            id: ReminderManager.shortcutMorningNotificationID,
            title: "Morning breath",
            body: "Seated & settled — tap for 2 quick morning breaths (2 min apart).",
            delayMinutes: clamped
        )
        let msg = clamped == 0
            ? "Capno morning breath reminder sent."
            : "Scheduled Capno morning breath in \(clamped) min."
        return .result(dialog: IntentDialog(stringLiteral: msg))
    }
}

/// Shortcuts action for first-bite meal timing (e.g. Action Button, Control Center, or NFC sticker).
struct SchedulePostMealBreathIntent: AppIntent {
    static let title: LocalizedStringResource = "Schedule Post-Meal Breath"
    static let description = IntentDescription("Schedules a quiet Capno follow-up breath reminder after eating (default 60 minutes).")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Delay (minutes)", default: 60)
    var delayMinutes: Int

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let clamped = max(1, min(240, delayMinutes))
        try await ReminderManager.scheduleShortcutReminder(
            id: ReminderManager.shortcutPostMealNotificationID,
            title: "\(clamped) min post-meal",
            body: "Tap for a seated follow-up breath.",
            delayMinutes: clamped
        )
        return .result(dialog: IntentDialog(stringLiteral: "Scheduled Capno post-meal breath in \(clamped) min."))
    }
}

/// Opens Capno straight into live breath capture (great for Action Button, Siri, or NFC tag on Lumen case).
struct StartBreathIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Breath"
    static let description = IntentDescription("Opens Capno straight into live breath capture.")
    static let openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            NotificationCenter.default.post(name: .capnoOpenBreathe, object: nil)
        }
        return .result()
    }
}

struct CapnoAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartBreathIntent(),
            phrases: [
                "Start a breath in \(.applicationName)",
                "Measure breath in \(.applicationName)"
            ],
            shortTitle: "Start Breath",
            systemImageName: "waveform.path.ecg"
        )
        AppShortcut(
            intent: ScheduleMorningBreathIntent(),
            phrases: [
                "Schedule morning breath in \(.applicationName)"
            ],
            shortTitle: "Morning Breath Reminder",
            systemImageName: "sunrise"
        )
        AppShortcut(
            intent: SchedulePostMealBreathIntent(),
            phrases: [
                "Schedule post-meal breath in \(.applicationName)",
                "Log first bite in \(.applicationName)"
            ],
            shortTitle: "Post-Meal Reminder",
            systemImageName: "fork.knife"
        )
    }
}
