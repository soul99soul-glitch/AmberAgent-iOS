import SwiftUI

/// Consolidated settings page for proactive automation, scheduled wakeups, cloud silent watch,
/// heartbeat controls, quiet hours, and run history ("设置 → 主动任务与定时").
/// Keeps the Tab 3 "动态" sticky-note wall completely free of settings switches and forms.
@MainActor
struct ProactiveAutomationSettingsView: View {
    @Environment(\.dismiss) private var dismiss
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
                        introNote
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
        .padding(.bottom, 16)
    }

    private var introNote: some View {
        Text(IOSAppLocalization.string(
            "在这里集中管理本机定时续跑、云端静默巡检、防打扰时段与运行日志；产出的主动发现会自动贴到「动态」便签墙。",
            defaultValue: "在这里集中管理本机定时续跑、云端静默巡检、防打扰时段与运行日志；产出的主动发现会自动贴到「动态」便签墙。"
        ))
        .font(.footnote)
        .foregroundStyle(AmberTheme.muted)
        .lineSpacing(2)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    private var cloudProactiveSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "云端主动巡检与提醒")
            AmberFormGroup {
                AmberFormRow(
                    systemImage: "bell.badge",
                    iconColor: AmberTheme.accent,
                    iconUsesAccentPlate: true,
                    title: IOSAppLocalization.string("云端主动提醒与心跳", defaultValue: "云端主动提醒与心跳"),
                    subtitle: cloudConnected
                        ? IOSAppLocalization.string("网页监控、定时提醒、心跳节奏、防打扰与运行记录", defaultValue: "网页监控、定时提醒、心跳节奏、防打扰与运行记录")
                        : IOSAppLocalization.string("配对 Amber · 云端后可管理 24×7 主动巡检与提醒", defaultValue: "配对 Amber · 云端后可管理 24×7 主动巡检与提醒"),
                    trailing: cloudConnected ? IOSAppLocalization.string("已配对", defaultValue: "已配对") : IOSAppLocalization.string("未配对", defaultValue: "未配对"),
                    showsChevron: true
                ) {
                    if cloudConnected {
                        router.navigate(to: .cloudProactiveCenter)
                    } else {
                        router.navigate(to: .macGateway)
                    }
                }
                .accessibilityIdentifier("settings.proactive.openCloudCenter")
            }
        }
    }
}
