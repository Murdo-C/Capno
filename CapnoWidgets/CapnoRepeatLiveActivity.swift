import ActivityKit
import SwiftUI
import WidgetKit

/// Matches `Capno/RepeatActivityManager.swift` identically for ActivityKit cross-target decoding.
struct CapnoRepeatActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var startDate: Date
        var endDate: Date
    }

    var firstBreathSummary: String
}

struct CapnoRepeatLiveActivity: Widget {
    private static let cobaltAccent = Color(red: 0.376, green: 0.686, blue: 1.0) // #60AFFF verified Dark AA

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CapnoRepeatActivityAttributes.self) { context in
            // Lock Screen / StandBy Liquid Glass Live Activity
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Image(systemName: "waveform.path.ecg")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Self.cobaltAccent)
                            Text("Capno · Breath 2")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        Text("Seated rest · B1 \(context.attributes.firstBreathSummary)")
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    countdownText(
                        start: context.state.startDate,
                        end: context.state.endDate,
                        font: .title.weight(.semibold).monospacedDigit()
                    )
                    .foregroundStyle(.primary)
                }

                ProgressView(
                    timerInterval: context.state.startDate...context.state.endDate,
                    countsDown: false,
                    label: { EmptyView() },
                    currentValueLabel: { EmptyView() }
                )
                .labelsHidden()
                .tint(Self.cobaltAccent)

                HStack {
                    Text("Stay seated · Normal nasal breath")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("Ready at 0:00")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .widgetURL(URL(string: "capno://breathe"))
            .activityBackgroundTint(Color.black.opacity(0.32))
            .activitySystemActionForegroundColor(.primary)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Image(systemName: "waveform.path.ecg")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Self.cobaltAccent)
                            Text("Capno")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        Text("Breath 2")
                            .font(.headline.weight(.semibold))
                    }
                    .padding(.leading, 8)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    countdownText(
                        start: context.state.startDate,
                        end: context.state.endDate,
                        font: .title2.weight(.semibold).monospacedDigit()
                    )
                    .frame(maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(.trailing, 8)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(
                            timerInterval: context.state.startDate...context.state.endDate,
                            countsDown: false,
                            label: { EmptyView() },
                            currentValueLabel: { EmptyView() }
                        )
                        .labelsHidden()
                        .tint(Self.cobaltAccent)

                        HStack {
                            Text("Stay seated · B1 \(context.attributes.firstBreathSummary)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text("2m rest")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Self.cobaltAccent)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 2)
                    .padding(.bottom, 6)
                }
            } compactLeading: {
                Image(systemName: "waveform.path.ecg")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Self.cobaltAccent)
                    .padding(.leading, 2)
            } compactTrailing: {
                countdownText(
                    start: context.state.startDate,
                    end: context.state.endDate,
                    font: .footnote.weight(.semibold).monospacedDigit()
                )
                .padding(.trailing, 2)
            } minimal: {
                Image(systemName: "waveform.path.ecg")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Self.cobaltAccent)
            }
            .widgetURL(URL(string: "capno://breathe"))
        }
    }

    /// Prevents ActivityKit's `Text(timerInterval:)` from expanding greedily across the Dynamic Island.
    private func countdownText(start: Date, end: Date, font: Font) -> some View {
        Text("2:00")
            .font(font)
            .padding(.horizontal, 1)
            .hidden()
            .overlay(alignment: .trailing) {
                Text(timerInterval: start...end, countsDown: true)
                    .font(font)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
            }
    }
}
