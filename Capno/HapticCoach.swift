import UIKit

/// Tactile feedback during live breath capture:
/// - Light tick when locking into the target flow band
/// - Rate-limited gentle nudge when drifting too soft, too hard, or leaking during hold
/// - Distinct pulse at each phase handoff (ready to inhale, hold, exhale now, complete)
@MainActor
final class HapticCoach {
    private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private let rigidImpact = UIImpactFeedbackGenerator(style: .rigid)
    private let notification = UINotificationFeedbackGenerator()

    private var lastZone: FlowZone = .idle
    private var lastWarningTime: Date = .distantPast
    private var lastCountdownSecond: Int = -1

    func prepare() {
        lightImpact.prepare()
        mediumImpact.prepare()
        rigidImpact.prepare()
        notification.prepare()
        lastZone = .idle
        lastWarningTime = .distantPast
        lastCountdownSecond = -1
    }

    func handlePhaseTransition(to phase: BreathPhase) {
        lastCountdownSecond = -1
        switch phase {
        case .warmup:
            break
        case .inhale:
            mediumImpact.impactOccurred(intensity: 0.85)
        case .hold:
            notification.notificationOccurred(.success)
        case .exhale:
            notification.notificationOccurred(.success)
            rigidImpact.impactOccurred(intensity: 1.0)
        case .review:
            notification.notificationOccurred(.success)
        }
    }

    func handleCalmTurn() {
        lightImpact.impactOccurred(intensity: 0.45)
    }

    func handleHoldCountdown(remainingSeconds: Double) {
        let sec = Int(ceil(remainingSeconds))
        if sec >= 1 && sec <= 3 && sec != lastCountdownSecond {
            lastCountdownSecond = sec
            lightImpact.impactOccurred(intensity: 0.6)
        }
    }

    func handleFlowZone(_ zone: FlowZone, now: Date = .now) {
        defer { lastZone = zone }

        switch zone {
        case .inZone:
            if lastZone != .inZone {
                lightImpact.impactOccurred(intensity: 0.7)
            }
        case .tooSoft, .tooHard, .leak:
            let interval = zone == .tooHard ? 0.75 : 0.95
            if lastZone != zone || now.timeIntervalSince(lastWarningTime) >= interval {
                lastWarningTime = now
                let intensity: CGFloat = zone == .tooHard ? 0.9 : 0.65
                rigidImpact.impactOccurred(intensity: intensity)
            }
        case .idle, .still:
            break
        }
    }
}
