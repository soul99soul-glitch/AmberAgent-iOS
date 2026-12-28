import Shared
import SwiftUI

// MARK: - Secondary Workspace & Specialist Bots Drawer Sheet (Top-Left Menu Entry)

struct AmberDuetWorkspaceDrawerSheet: View {
    let conversationStore: IOSConversationStore
    let gateway: MacGatewayStore
    var sharedSettings: IOSSharedSettingsStore? = nil
    var specialistBotStore: SpecialistBotStore = .shared
    var notesStore: AgentNotesStore = .shared
    var runningConversationIds: Set<String> = []
    let onSelectConversation: (KotlinUuid) -> Void
    let onNewConversation: () -> Void
    let onOpenAllHistory: () -> Void
    let onNavigate: (Route) -> Void
    var onSelectMain: (() -> Void)? = nil
    var onSelectSpecialistBot: ((SpecialistBot) -> Void)? = nil
    var onCreateSpecialistBot: (() -> Void)? = nil
    var onOpenEmbodimentHome: (() -> Void)? = nil

    static var topBarTrailingSettingsTitle: String {
        IOSAppLocalization.string("设置", defaultValue: "设置")
    }
    static let topBarTrailingSettingsSystemImage = "gearshape"
    static let topBarTrailingSettingsAccessibilityId = "chat.duet.topBarSettings"
    static let topBarTrailingSettingsRoute: Route = .settings
    static let preferredPresentationDetents: Set<PresentationDetent> = [.large]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var collabAttention = false
    @State private var showingPersonaStudio = false
    @State private var showingMoreSpacesAndThemes = false

    private var currentIdString: String? {
        conversationStore.currentConversation?.id.toHexDashString().lowercased()
    }

    private var activeSpecialistBot: SpecialistBot? {
        specialistBotStore.findByConversationId(currentIdString)
    }

    private var isMainSelected: Bool {
        activeSpecialistBot == nil
    }

    private var isMainRunning: Bool {
        let id = isMainSelected ? currentIdString : specialistBotStore.mainConversationId
        guard let id else { return false }
        return runningConversationIds.contains(id.lowercased())
    }

    private var mainDisplayName: String {
        let trimmed = AgentSoulStore.shared.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AgentSoulStore.defaultDisplayName : trimmed
    }

    func handleTopBarSettingsTap(performNavigateImmediately: Bool = false) {
        dismiss()
        if performNavigateImmediately {
            onNavigate(Self.topBarTrailingSettingsRoute)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                onNavigate(Self.topBarTrailingSettingsRoute)
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    agentPrimaryCard
                    specialistBotsSection
                    primarySpacesListSection
                    moreSpacesDisclosureSection
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .amberSmoothSheetScrollDismiss()
            }
            .background(AmberTheme.background.ignoresSafeArea())
            .navigationTitle(IOSAppLocalization.string("工作台", defaultValue: "工作台"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            onNavigate(.search(initialQuery: ""))
                        }
                    } label: {
                        Label(IOSAppLocalization.string("搜索", defaultValue: "搜索"), systemImage: "magnifyingglass")
                            .font(.subheadline)
                    }
                    .foregroundStyle(AmberTheme.foreground)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        handleTopBarSettingsTap()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: Self.topBarTrailingSettingsSystemImage)
                            Text(Self.topBarTrailingSettingsTitle)
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(AmberTheme.accent)
                    .accessibilityLabel(Self.topBarTrailingSettingsTitle)
                    .accessibilityIdentifier(Self.topBarTrailingSettingsAccessibilityId)
                }
            }
            .sheet(isPresented: $showingPersonaStudio) {
                AmberPersonaStudioSheet(
                    sharedSettings: sharedSettings ?? IOSSharedSettingsStore()
                )
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
            }
        }
    }

    private func openEmbodimentEntry() {
        if let onOpenEmbodimentHome {
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                onOpenEmbodimentHome()
            }
        } else {
            showingPersonaStudio = true
        }
    }

    private var agentPrimaryCard: some View {
        HStack(spacing: 12) {
            Button {
                openEmbodimentEntry()
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    AmberAgentPersonaMedallionView(mood: .idle, diameter: 46)
                    Image(systemName: "sparkles")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 16, height: 16)
                        .background(isMainRunning ? AmberTheme.accentGreen : AmberTheme.accent, in: Circle())
                        .overlay { Circle().stroke(AmberTheme.surface, lineWidth: 1.5) }
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("chat.duet.openPersonaStudio")

            Text("\(mainDisplayName) · 主对话")
                .font(.system(size: 15.5, weight: .semibold))
                .foregroundStyle(AmberTheme.foreground)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                openEmbodimentEntry()
            } label: {
                Text(IOSAppLocalization.string("形象人设", defaultValue: "形象人设"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AmberTheme.accent)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(AmberTheme.accent.opacity(0.12), in: Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("chat.duet.embodimentButton")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    isMainSelected ? AmberTheme.accent.opacity(0.45) : AmberTheme.borderSoft,
                    lineWidth: isMainSelected ? 1.0 : 0.75
                )
        }
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture {
            dismiss()
            if !isMainSelected {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    onSelectMain?()
                }
            }
        }
        .accessibilityIdentifier("chat.duet.primaryCard")
    }

    // MARK: - Compact Specialist Bots Section (Single-line rows, zero preview/instructions clutter)

    private var specialistBotsSection: some View {
        let bots = specialistBotStore.list()
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(IOSAppLocalization.string("专职 Bot", defaultValue: "专职 Bot"))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AmberTheme.muted)
                Spacer()
                if let onCreateSpecialistBot {
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            onCreateSpecialistBot()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                            Text(IOSAppLocalization.string("新建 Bot", defaultValue: "新建 Bot"))
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(AmberTheme.accent)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("chat.duet.createSpecialistBot")
                }
            }
            .padding(.horizontal, 4)

            if bots.isEmpty {
                Button {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                        onCreateSpecialistBot?()
                    }
                } label: {
                    HStack(spacing: 10) {
                        Text("🤖")
                            .font(.system(size: 16))
                            .frame(width: 32, height: 32)
                            .background(AmberTheme.background, in: Circle())
                            .overlay { Circle().stroke(AmberTheme.borderSoft, lineWidth: 0.75) }
                        Text(IOSAppLocalization.string("添加专职 Bot，独立对话与异步协作", defaultValue: "添加专职 Bot，独立对话与异步协作"))
                            .font(.subheadline)
                            .foregroundStyle(AmberTheme.muted)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AmberTheme.muted2)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(AmberTheme.borderSoft, lineWidth: 0.7)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat.duet.emptySpecialistBotCard")
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(bots.enumerated()), id: \.element.id) { index, bot in
                        compactSpecialistBotRow(bot)
                        if index < bots.count - 1 {
                            Divider()
                                .padding(.leading, 56)
                        }
                    }
                }
                .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(AmberTheme.borderSoft, lineWidth: 0.7)
                }
            }
        }
    }

    private func compactSpecialistBotRow(_ bot: SpecialistBot) -> some View {
        let botConvKey = bot.conversationId.lowercased()
        let isCurrent = currentIdString == botConvKey
        let isRunning = runningConversationIds.contains(botConvKey)
            || BotCollaborationCoordinator.shared.isConversationRunning(botConvKey)

        return Button {
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                onSelectSpecialistBot?(bot)
            }
        } label: {
            HStack(spacing: 10) {
                ZStack(alignment: .bottomTrailing) {
                    SpecialistBotAvatarView(url: SpecialistBotStore.shared.avatarURL(bot.avatarFileName),
                                            emoji: bot.avatarEmoji, diameter: 32)
                        .background(AmberTheme.background, in: Circle())
                        .overlay {
                            Circle()
                                .stroke(
                                    isCurrent ? AmberTheme.accent.opacity(0.6) : AmberTheme.borderSoft,
                                    lineWidth: isCurrent ? 1.2 : 0.75
                                )
                        }

                    if isRunning {
                        Circle()
                            .fill(AmberTheme.accentGreen)
                            .frame(width: 9, height: 9)
                            .overlay {
                                Circle().stroke(AmberTheme.surface, lineWidth: 1.5)
                            }
                    }
                }

                HStack(spacing: 6) {
                    Text(bot.name)
                        .font(.system(size: 14.5, weight: isCurrent ? .semibold : .medium))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if isCurrent {
                        Text(IOSAppLocalization.string("当前", defaultValue: "当前"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(AmberTheme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(AmberTheme.accent.opacity(0.12), in: Capsule(style: .continuous))
                            .fixedSize()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !isCurrent, let badge = Self.unreadBadgeText(bot.unreadCount) {
                    unreadBadge(badge)
                } else if isRunning {
                    Text(IOSAppLocalization.string("运行中", defaultValue: "运行中"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AmberTheme.accentGreen)
                        .fixedSize()
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AmberTheme.muted2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chat.duet.specialistBot.\(bot.id)")
    }

    static func unreadBadgeText(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return count > 99 ? "99+" : String(count)
    }

    private func unreadBadge(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .frame(minWidth: 18, minHeight: 18)
            .background(AmberTheme.accentRed, in: Capsule(style: .continuous))
            .fixedSize()
    }

    private var connectionSubtitle: String {
        guard gateway.hasAnyPairedEndpoint else { return "未配对" }
        let cloud = gateway.hasCloudConnection && gateway.isReachable == true
        let mac = gateway.hasMacConnection && gateway.mac.isReachable == true
        if cloud && mac { return "已连接" }
        if cloud { return "已连云端" }
        if mac { return "已连 Mac" }
        if (gateway.hasCloudConnection && gateway.isReachable == nil)
            || (gateway.hasMacConnection && gateway.mac.isReachable == nil) { return "已配对" }
        return "暂时离线"
    }

    struct PrimarySpace {
        let title: String
        let subtitle: String
        let icon: String
        let destination: Route
        var attention = false
        var badge: String? = nil
    }

    var primarySpaces: [PrimarySpace] {
        let unread = AgentNotesWallBuilder.liveProjection(notesStore: notesStore, gateway: gateway).unreadCount
        return [
            PrimarySpace(title: "手机自动化", subtitle: "连续任务与运行记录", icon: "iphone.gen3", destination: .phoneAutomations),
            PrimarySpace(title: "任务看板", subtitle: "跨端动态与后台任务", icon: "checklist", destination: .macTasks,
                         attention: collabAttention || !gateway.activeBoardSlots.isEmpty),
            PrimarySpace(title: "主动任务", subtitle: gateway.hasCloudConnection ? "云端提醒与监控" : "未配对",
                         icon: "bell.badge", destination: .cloudProactiveCenter, badge: Self.unreadBadgeText(unread)),
            PrimarySpace(title: "多终端与连接", subtitle: connectionSubtitle, icon: "link", destination: .multiDevice)
        ]
    }

    private var primarySpacesListSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(IOSAppLocalization.string("常用功能与设置", defaultValue: "常用功能与设置"))
                .font(.footnote.weight(.medium))
                .foregroundStyle(AmberTheme.muted)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                ForEach(primarySpaces, id: \.destination) { space in
                    if space.destination != .phoneAutomations {
                        Divider().padding(.leading, 48)
                    }
                    spaceListRow(title: space.title, subtitle: space.subtitle, icon: space.icon,
                                 destination: space.destination, attention: space.attention, badge: space.badge)
                }
            }
            .task(id: "\(gateway.connection?.deviceId ?? ""):\(gateway.collabBoardRevision)") {
                collabAttention = false
                guard let actor = gateway.connection?.deviceId,
                      let items = try? await conversationStore.localCollabItems(actor: actor),
                      !Task.isCancelled, actor == gateway.connection?.deviceId else { return }
                collabAttention = items.contains { $0.needsAttention || $0.showsUnread(actor: actor) }
            }
            .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(AmberTheme.borderSoft, lineWidth: 0.7)
            }
        }
    }

    private var moreSpacesDisclosureSection: some View {
        let runtime = AmberThemeRuntime.shared
        return VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    showingMoreSpacesAndThemes.toggle()
                }
            } label: {
                HStack {
                    Text(IOSAppLocalization.string("更多工具与主题配色", defaultValue: "更多工具与主题配色"))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AmberTheme.muted)
                    Spacer()
                    Image(systemName: showingMoreSpacesAndThemes ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AmberTheme.muted)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showingMoreSpacesAndThemes {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(AmberArquielThemePresets.all, id: \.id) { preset in
                            let isSelected = preset.matches(runtime: runtime)
                            let swatchHex = preset.resolvedAccentHex(dark: colorScheme == .dark) ?? 0xC96442
                            Button {
                                if let session = runtime.tryOnSession {
                                    runtime.endTryOnWithoutRestore()
                                    NotificationCenter.default.post(name: .amberThemeTryOnTakenOver, object: session.approval)
                                }
                                try? runtime.apply(preset)
                            } label: {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(Color(hex: swatchHex))
                                        .frame(width: 9, height: 9)
                                    Text(preset.displayName)
                                        .font(.caption.weight(isSelected ? .semibold : .regular))
                                        .foregroundStyle(AmberTheme.foreground)
                                }
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(
                                    isSelected ? AmberTheme.accent.opacity(0.12) : AmberTheme.surface,
                                    in: Capsule(style: .continuous)
                                )
                                .overlay {
                                    Capsule(style: .continuous)
                                        .stroke(isSelected ? AmberTheme.accent : AmberTheme.borderSoft, lineWidth: 0.8)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                VStack(spacing: 0) {
                    spaceListRow(title: "议会讨论", subtitle: "多视角推演", icon: "person.2", destination: .council)
                    Divider().padding(.leading, 48)
                    spaceListRow(title: "小应用", subtitle: "生成式交互小工具", icon: "square.stack.3d.up", destination: .miniApps)
                    Divider().padding(.leading, 48)
                    spaceListRow(title: "网页浏览", subtitle: "网页自动化挂载", icon: "globe", destination: .webMount)
                    Divider().padding(.leading, 48)
                    spaceListRow(title: "账号", subtitle: "身份与额度", icon: "person.crop.circle", destination: .account)
                }
                .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(AmberTheme.borderSoft, lineWidth: 0.7)
                }
            }
        }
    }

    private func spaceListRow(
        title: String,
        subtitle: String,
        icon: String,
        destination: Route,
        attention: Bool = false,
        badge: String? = nil
    ) -> some View {
        Button {
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                onNavigate(destination)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(AmberTheme.foreground2)
                    .frame(width: 24)

                let heading = Text(IOSAppLocalization.string(title, defaultValue: title))
                    .font(.body)
                    .foregroundStyle(AmberTheme.foreground)
                let detail = Text(IOSAppLocalization.string(subtitle, defaultValue: subtitle))
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.muted)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        heading
                        Spacer(minLength: 0)
                        detail
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        heading
                        detail
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if attention {
                    Circle().fill(AmberTheme.accentRed).frame(width: 6, height: 6)
                        .accessibilityLabel("有待查看的任务")
                }
                if let badge {
                    unreadBadge(badge)
                        .accessibilityLabel("未读 \(badge)")
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AmberTheme.muted2)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chat.duet.capability.\(title)")
    }
}
