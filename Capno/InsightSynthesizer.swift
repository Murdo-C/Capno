import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// On-device 1-line synthesis using Apple Intelligence (`FoundationModels`) when available,
/// strictly grounded in pre-computed deterministic stats (never performs arithmetic).
/// Falls back instantaneously to a clean deterministic 1-liner if unavailable.
enum InsightSynthesizer {

    struct SummaryFacts: Sendable {
        let latestCO2: Double
        let latestTag: String
        let fasted7dAvg: Double?
        let repeatMedianAbsDiffPP: Double?
        let repeatMorningCount: Int
        let sleepFormatted: String?
        let workoutSummary: String?
        let rested: Bool
        let readingCount: Int

        var cacheKey: String {
            let f7 = fasted7dAvg.map { String(format: "%.2f", $0) } ?? "nil"
            let rep = repeatMedianAbsDiffPP.map { String(format: "%.2f", $0) } ?? "nil"
            return "v3|\(readingCount)|\(String(format: "%.2f", latestCO2))|\(latestTag)|\(f7)|\(rep)|\(repeatMorningCount)|\(sleepFormatted ?? "")|\(rested)"
        }
    }

    static var isAppleIntelligenceAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    static func deterministicFallback(for facts: SummaryFacts) -> String {
        if !facts.rested {
            return "Elevated heart rate or movement. Excluded from resting baseline."
        }
        if let rep = facts.repeatMedianAbsDiffPP, facts.repeatMorningCount > 0 {
            let mWord = facts.repeatMorningCount == 1 ? "morning" : "mornings"
            return String(format: "Typical repeat difference is %.2f pp across %d %@.", rep, facts.repeatMorningCount, mWord)
        }
        if let avg = facts.fasted7dAvg {
            let diff = facts.latestCO2 - avg
            if abs(diff) >= 0.15 {
                let sign = diff < 0 ? "−" : "+"
                return String(format: "Latest CO₂ is %@%.2f pp vs your %.2f%% 7-day fasted mean.", sign, abs(diff), avg)
            }
            return String(format: "Latest CO₂ sits near your %.2f%% 7-day fasted mean.", avg)
        }
        return String(format: "CO₂ logged at %.2f%% (%@).", facts.latestCO2, facts.latestTag.lowercased())
    }

    static func synthesize(facts: SummaryFacts) async -> String {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *), SystemLanguageModel.default.isAvailable {
            do {
                let instructions = """
                Write exactly one concise, neutral, plain-English factual sentence (at most 14 words) summarizing breath CO2 measurements.
                Use ONLY the numbers provided. Never mention fat burn, carb burn, RER, or diet advice. No exclamation marks or em-dashes.
                """
                let session = LanguageModelSession(instructions: instructions)
                var parts: [String] = [
                    String(format: "Latest CO2: %.2f%% (%@).", facts.latestCO2, facts.latestTag)
                ]
                if let avg = facts.fasted7dAvg {
                    parts.append(String(format: "7-day fasted mean: %.2f%%.", avg))
                }
                if let rep = facts.repeatMedianAbsDiffPP, facts.repeatMorningCount > 0 {
                    parts.append(String(format: "Median repeat difference: %.2f pp across %d mornings.", rep, facts.repeatMorningCount))
                }
                if let sleep = facts.sleepFormatted, sleep != "—" {
                    parts.append("Sleep: \(sleep).")
                }
                if let w = facts.workoutSummary, !w.isEmpty {
                    parts.append("Recent workout: \(w).")
                }
                if !facts.rested {
                    parts.append("Status: not at rest.")
                }

                let response = try await session.respond(to: Prompt(parts.joined(separator: " ")))
                let cleaned = response.content
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"“”"))
                if !cleaned.isEmpty && cleaned.count <= 130 {
                    return cleaned
                }
            } catch {
                return deterministicFallback(for: facts)
            }
        }
        #endif
        return deterministicFallback(for: facts)
    }
}
