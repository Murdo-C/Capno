import SwiftUI

enum CapnoTrayRoute: Equatable, Hashable {
    case instrument
    case wand
    case restGate
    case reminders
    case icloudExport
    case measurement
    case repeatability
    case excludedAttempts
    case nonRestGuard
}

/// Liquid Glass inset floating tray:
/// - Natural content-hugging height (ViewThatFits) with zero ScrollView jump or header overlap
/// - Solid-tinted translucent backdrop inside Liquid Glass so underlying UI never bleeds through
/// - Directional step glides, interactive glass < Back / ✕ Close controls, drag-to-dismiss, VoiceOver modal focus
struct FloatingTrayHost<Content: View>: View {
    @Binding var stack: [CapnoTrayRoute]
    let titleProvider: (CapnoTrayRoute) -> String
    @ViewBuilder let content: (CapnoTrayRoute) -> Content

    @State private var dragOffset: CGFloat = 0
    @State private var isPopping: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var headerFocused: Bool

    private var currentRoute: CapnoTrayRoute? { stack.last }

    var body: some View {
        ZStack(alignment: .bottom) {
            if let route = currentRoute {
                Color.black.opacity(0.42)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { dismissAll() }
                    .transition(.opacity)
                    .accessibilityHidden(true)
                    .zIndex(9)

                trayCard(for: route)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                    .offset(y: dragOffset)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .asymmetric(
                                insertion: .move(edge: .bottom).combined(with: .opacity),
                                removal: .move(edge: .bottom).combined(with: .opacity)
                            )
                    )
                    .accessibilityAddTraits(.isModal)
                    .zIndex(10)
                    .onAppear {
                        dragOffset = 0
                        headerFocused = true
                    }
                    .onChange(of: stack) { oldVal, newVal in
                        isPopping = newVal.count < oldVal.count
                        dragOffset = 0
                        headerFocused = true
                    }
            }
        }
        .animation(reduceMotion ? nil : Style.springTray, value: stack)
    }

    private func trayCard(for route: CapnoTrayRoute) -> some View {
        let shape = RoundedRectangle(cornerRadius: Style.rTray, style: .continuous)

        return VStack(spacing: Style.s12) {
            // Grabber + Header (drag-to-dismiss handle)
            VStack(spacing: Style.s8) {
                Capsule()
                    .fill(Style.line)
                    .frame(width: 38, height: 4)
                    .padding(.top, Style.s8)

                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: Style.s8) {
                        if stack.count > 1 {
                            Button {
                                CapnoUIHaptics.trayStep()
                                isPopping = true
                                withAnimation(reduceMotion ? nil : Style.springTray) {
                                    _ = stack.popLast()
                                }
                            } label: {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Style.ink)
                                    .frame(width: Style.touchMin, height: Style.touchMin)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: .circle)
                            .accessibilityLabel("Back")
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.85).combined(with: .opacity))
                        } else {
                            Color.clear
                                .frame(width: Style.touchMin, height: Style.touchMin)
                        }

                        Spacer(minLength: Style.s4)

                        Text(titleProvider(route))
                            .font(Style.title)
                            .foregroundStyle(Style.ink)
                            .lineLimit(1)
                            .id(route)
                            .transition(.opacity)
                            .accessibilityFocused($headerFocused)

                        Spacer(minLength: Style.s4)

                        Button {
                            dismissAll()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Style.ink)
                                .frame(width: Style.touchMin, height: Style.touchMin)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .accessibilityLabel("Close")
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        if value.translation.height >= 0 {
                            dragOffset = value.translation.height
                        } else {
                            dragOffset = value.translation.height * 0.14
                        }
                    }
                    .onEnded { value in
                        if value.translation.height > 72 || value.predictedEndTranslation.height > 150 {
                            dismissAll()
                        } else {
                            withAnimation(reduceMotion ? nil : Style.springTray) {
                                dragOffset = 0
                            }
                        }
                    }
            )

            ViewThatFits(in: .vertical) {
                stepContent(for: route)

                ScrollView {
                    stepContent(for: route)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 490)
            }
            .clipped()
        }
        .padding(.horizontal, Style.s16)
        .padding(.bottom, Style.s16)
        .background(Style.trayBackdrop, in: shape)
        .clipShape(shape)
        .glassEffect(.regular, in: shape)
        .shadow(color: Color.black.opacity(0.24), radius: 28, x: 0, y: 12)
    }

    private func stepContent(for route: CapnoTrayRoute) -> some View {
        let slideOffset: CGFloat = isPopping ? -16 : 16
        return content(route)
            .id(route)
            .transition(
                reduceMotion
                    ? .opacity
                    : .asymmetric(
                        insertion: .opacity.combined(with: .offset(x: slideOffset)),
                        removal: .opacity.combined(with: .offset(x: -slideOffset * 0.5))
                    )
            )
    }

    private func dismissAll() {
        CapnoUIHaptics.trayClose()
        withAnimation(reduceMotion ? nil : Style.springTray) {
            dragOffset = 0
            stack.removeAll()
        }
    }
}

/// Concentric translucent container inside Liquid Glass trays and cards (18 pt inner radius).
struct TrayGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Style.rTrayIn, style: .continuous)
        VStack(spacing: 0) {
            content()
        }
        .background(Style.surfaceTranslucent, in: shape)
        .clipShape(shape)
    }
}

struct TrayNavRow: View {
    let title: String
    let subtitle: String
    var identifier: String? = nil
    let action: () -> Void

    var body: some View {
        Button {
            CapnoUIHaptics.trayStep()
            action()
        } label: {
            HStack(spacing: Style.s12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(Style.bodySemibold)
                        .foregroundStyle(Style.ink)
                    Text(subtitle)
                        .font(Style.meta.monospacedDigit())
                        .foregroundStyle(Style.ink2)
                        .lineLimit(1)
                }
                Spacer(minLength: Style.s8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Style.ink3)
            }
            .padding(.horizontal, Style.s16)
            .padding(.vertical, Style.s12)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileButtonStyle(scale: 0.985))
        .accessibilityIdentifier(identifier ?? title)
    }
}

struct TrayKVRow: View {
    let key: String
    let value: String
    var valueColor: Color = Style.ink
    var boldValue: Bool = true

    var body: some View {
        HStack(spacing: Style.s12) {
            Text(key)
                .font(Style.body)
                .foregroundStyle(Style.ink2)
            Spacer(minLength: Style.s8)
            Text(value)
                .font((boldValue ? Style.bodySemibold : Style.body).monospacedDigit())
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
        }
        .padding(.horizontal, Style.s16)
        .padding(.vertical, 6)
        .frame(minHeight: Style.touchMin)
    }
}
