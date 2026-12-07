import SwiftUI

/// Consolidated settings page for proactive automation, scheduled wakeups, cloud silent watch,
/// heartbeat controls, quiet hours, and run history ("设置 → 主动任务与定时").
/// Keeps the Tab 3 "动态" sticky-note wall completely free of settings switches and forms.
@MainActor
struct ProactiveAutomationSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(RouterPath.self) private var router

    var gatewayStore: MacGatewayStore = .shared
    var wakeScheduler: IOSWakeScheduler = .shared

    private var cloudConnected: Bool {
        gatewayStore.slot(for: .cloud).connection != nil
    }

    var body: some View {
        ZStack {
            AmberTheme.background.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(spacing: 0) {
                        cloudProactiveSection
                        IOSWakeTasksSection(scheduler: wakeScheduler)
                    }
                    .padding(.bottom, 36)
                }
                .scrollIndicators(.hidden)
            }
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .tint(AmberTheme.accent)
    }

    private var header: some View {
        HStack {
            AmberGlassCircleButton(
                systemImage: "chevron.left",
                accessibilityLabel: "返回",
                size: 44,
                symbolSize: 20
            ) {
                dismiss()
            }

            Spacer()

            Text(IOSAppLocalization.string("主动任务与定时", defaultValue: "主动任务与定时"))
                .font(.title2.weight(.bold))
                .foregroundStyle(AmberTheme.foreground)

            Spacer()

            Color.clear.frame(width: 44, height: 44)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var cloudProactiveSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "云端主动巡检与提醒")
            AmberFormGroup {
                Button {
                    if cloudConnected {
                        router.navigate(to: .cloudProactiveCenter)
                    } else {
                        router.navigate(to: .macGateway)
                    }
                } label: {
                    let rowLayout = dynamicTypeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                        : AnyLayout(HStackLayout(spacing: 12))

                    rowLayout {
                        HStack(spacing: 12) {
                            Image(systemName: "bell.badge")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(AmberTheme.accent)
                                .frame(width: 28, height: 28)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(AmberTheme.accentTint)
                                )
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(IOSAppLocalization.string("云端主动提醒与心跳", defaultValue: "云端主动提醒与心跳"))
                                    .font(.body)
                                    .foregroundStyle(AmberTheme.foreground)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)

                                Text(
                                    cloudConnected
                                        ? IOSAppLocalization.string("巡检、定时提醒、心跳与防打扰", defaultValue: "巡检、定时提醒、心跳与防打扰")
                                        : IOSAppLocalization.string("配对后开启 24×7 主动巡检与提醒", defaultValue: "配对后开启 24×7 主动巡检与提醒")
                                )
                                .font(.caption)
                                .foregroundStyle(AmberTheme.muted)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        HStack(spacing: 8) {
                            if dynamicTypeSize.isAccessibilitySize {
                                Spacer(minLength: 0)
                            }
                            cloudStatusBadge
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AmberTheme.muted2)
                        }
                        .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
                    }
                    .frame(minHeight: 56)
                    .padding(.horizontal, 14)
                    .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 10 : 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.985, haptic: .selection))
                .accessibilityIdentifier("settings.proactive.openCloudCenter")
            }
        }
    }

    private var cloudStatusBadge: some View {
        let inkColor: Color = cloudConnected ? MacDelegationSemanticInk.success : AmberTheme.muted
        let dotColor: Color = cloudConnected ? MacDelegationSemanticInk.success : AmberTheme.muted.opacity(0.6)
        let fillColor: Color = cloudConnected
            ? MacDelegationSemanticInk.success.opacity(colorScheme == .dark ? 0.18 : 0.10)
            : AmberTheme.surface2

        return HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(
                cloudConnected
                    ? IOSAppLocalization.string("已配对", defaultValue: "已配对")
                    : IOSAppLocalization.string("未配对", defaultValue: "未配对")
            )
            .font(.caption.weight(.medium))
            .lineLimit(1)
        }
        .foregroundStyle(inkColor)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(fillColor, in: Capsule(style: .continuous))
        .fixedSize()
    }
}
