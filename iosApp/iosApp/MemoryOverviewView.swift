import SwiftUI
@preconcurrency import Shared

struct MemoryOverviewView: View {
    let sharedSettings: IOSSharedSettingsStore
    var healthSnapshot: MemoryHealthCheckSnapshot? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(RouterPath.self) private var router
    @Environment(IOSConversationStore.self) private var conversationStore

    @State private var persistence = IOSMemoryPersistence.shared
    @State private var selectedTab: MemorySettingsTab = .soul
    @Namespace private var tabSelection
    @State private var showSoulEditor = false
    @State private var soulDraft = ""
    @State private var showSoulRollbackConfirmation = false
    @State private var soulPreviousStore = IOSSoulPreviousStore()
    @State private var auditStore = IOSMemoryWriteAuditStore.shared
    @State private var extraction = IOSMemoryExtractionCoordinator.shared
    @State private var consolidation = IOSMemoryConsolidationCoordinator.shared
    @State private var operationError: String?
    @State private var showClearAuditConfirmation = false
    @State private var showAllAudit = false
    @State private var showAutomationSettings = false
    @AppStorage(IOSDisplayPreferenceKeys.injectCurrentTimePerTurn)
    private var injectCurrentTimePerTurn = true
    /// P2-a: 受外部内容影响（POLLUTED）的会话数；空态时整节不显示。
    @State private var pollutedConversations: [ConversationSummary] = []
    /// 派生的记忆文档列表（index.md + topics/）；随 persistence.revision 刷新。
    /// 初始值同步读取，避免首帧先渲染"光杆管理行"再闪现出文档。
    @State private var documents = IOSMemoryPersistence.shared.memoryDocuments()

    var body: some View {
        ZStack {
            AmberTheme.background.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 0) {
                    chrome
                    switch selectedTab {
                    case .soul:
                        soulSection
                    case .memory:
                        intro
                        loadStatusSection
                        healthCheckSection
                        documentsSection
                        pollutionSection
                        automationSettingsGroup
                        auditSection
                    }
                }
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear(perform: refresh)
        .onChange(of: persistence.revision) { _, _ in
            documents = persistence.memoryDocuments()
        }
        .alert("无法保存", isPresented: Binding(
            get: { operationError != nil },
            set: { if !$0 { operationError = nil } }
        )) {
            Button("好") { operationError = nil }
        } message: {
            Text(operationError ?? "未知错误")
        }
        .confirmationDialog(
            "清除记忆变更记录？",
            isPresented: $showClearAuditConfirmation,
            titleVisibility: .visible
        ) {
            Button("清除记录", role: .destructive) {
                auditStore.clear()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只会清除变更历史，不会删除已保存的记忆。")
        }
    }

    private var chrome: some View {
        VStack(spacing: 10) {
            HStack {
                AmberGlassCircleButton(systemImage: "chevron.left", accessibilityLabel: "返回设置", size: 44, symbolSize: 20) {
                    dismiss()
                }

                Spacer()

                VStack(spacing: 2) {
                    Text("灵魂与记忆")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(AmberTheme.foreground)
                    Text(selectedTab == .soul ? "Amber 的核心指令" : "\(IOSMemoryLibrary.liveMemoryCount(persistence.records)) 条本地记忆")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(AmberTheme.muted)
                }

                Spacer()

                if selectedTab == .memory {
                    AmberGlassIconButton(
                        systemImage: "plus",
                        accessibilityLabel: "新增记忆",
                        size: 44,
                        symbolSize: 20,
                        tint: AmberTheme.accent,
                        prominent: true
                    ) {
                        router.navigate(to: .memoryEdit(recordId: nil, text: "", scope: "核心", pinned: false))
                    }
                    .disabled(persistence.loadState == .unreadable)
                } else {
                    Color.clear.frame(width: 44, height: 44)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)

            tabPicker
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
        }
    }

    private var tabPicker: some View {
        HStack(spacing: 4) {
            ForEach(MemorySettingsTab.allCases) { tab in
                Button {
                    withAnimation(.smooth(duration: 0.2)) {
                        selectedTab = tab
                    }
                } label: {
                    Text(tab.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(selectedTab == tab ? AmberTheme.foreground : AmberTheme.foreground2)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .background {
                            if selectedTab == tab {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(AmberTheme.background.opacity(0.92))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                                            .stroke(AmberTheme.borderSoft.opacity(0.9), lineWidth: 0.5)
                                    }
                                    .matchedGeometryEffect(id: "selection", in: tabSelection)
                            }
                        }
                        // 视觉胶囊保持 38pt，点击区向容器内边距延伸到 44pt。
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(
            AmberTheme.surface.opacity(0.72),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(AmberTheme.borderSoft, lineWidth: 0.5)
        }
    }

    private var soulSection: some View {
        VStack(spacing: 0) {
            Text("下次模型请求才会使用这里的正文，不会写入聊天历史。")
                .font(.callout)
                .foregroundStyle(AmberTheme.foreground2)
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 6)

            AmberSectionLabel(text: "灵魂")
            AmberFormGroup {
                let soul = sharedSettings.agentRuntime.agentSoulMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
                VStack(alignment: .leading, spacing: 10) {
                    ScrollView {
                        Text(soul.isEmpty ? "还没有核心指令。" : soul)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(soul.isEmpty ? AmberTheme.muted : AmberTheme.foreground)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .frame(maxHeight: 220)
                    Button("编辑核心指令") {
                        soulDraft = sharedSettings.agentRuntime.agentSoulMarkdown
                        showSoulEditor = true
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.accent)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    if canRollbackSoul {
                        Button("回退上一个核心指令") {
                            showSoulRollbackConfirmation = true
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AmberTheme.accentAmber)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }

            AmberSectionLabel(text: "行为习惯")
            AmberFormGroup {
                let activeRuleCount = IOSProceduralRuleStore.shared.activeCount
                let proposedRuleCount = IOSProceduralRuleStore.shared.proposedCount
                let trailingSummary: String? = {
                    if proposedRuleCount > 0 {
                        return "\(proposedRuleCount) 条待确认"
                    }
                    if activeRuleCount > 0 {
                        return "\(activeRuleCount) 条生效"
                    }
                    return nil
                }()
                AmberFormRow(
                    systemImage: "checklist",
                    iconColor: AmberTheme.accent,
                    iconUsesAccentPlate: true,
                    title: "行为习惯与规则",
                    subtitle: "你交代过 Amber 的固定做法",
                    trailing: trailingSummary,
                    showsChevron: true
                ) {
                    router.navigate(to: .proceduralRules)
                }
            }

            AmberSectionLabel(text: "对话时间")
            AmberFormGroup {
                MemoryPresetRow(
                    title: "每轮注入当前时间",
                    subtitle: "发消息时悄悄附上日期、星期与时区，问时间不再需要联网；关闭后仍可通过时间工具精准查询。",
                    isOn: $injectCurrentTimePerTurn
                )
                .accessibilityIdentifier("settings.chat.injectCurrentTimePerTurn")
            }
        }
        .sheet(isPresented: $showSoulEditor) {
            NavigationStack {
                TextEditor(text: $soulDraft)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(AmberTheme.foreground)
                    .scrollContentBackground(.hidden)
                    .background(AmberTheme.background)
                    .padding(.horizontal, 12)
                    .navigationTitle("编辑核心指令")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showSoulEditor = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") {
                                sharedSettings.setAgentSoulMarkdown(soulDraft)
                                showSoulEditor = false
                            }
                        }
                    }
            }
            .presentationDetents([.large])
        }
        .confirmationDialog(
            "回退上一个核心指令？",
            isPresented: $showSoulRollbackConfirmation,
            titleVisibility: .visible
        ) {
            Button("回退", role: .destructive) {
                rollbackSoul()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只有当前版本仍是上次应用版本时才会恢复。之后的手工修改不会被覆盖。")
        }
    }

    private var canRollbackSoul: Bool {
        _ = sharedSettings.revision
        return IOSSoulService(
            workspaceStore: .shared,
            sharedSettings: sharedSettings,
            previousStore: soulPreviousStore
        ).canRollback
    }

    private func rollbackSoul() {
        do {
            try IOSSoulService(
                workspaceStore: .shared,
                sharedSettings: sharedSettings,
                previousStore: soulPreviousStore
            ).rollbackPrevious()
        } catch {
            operationError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    @ViewBuilder
    private var loadStatusSection: some View {
        if persistence.loadState == .unreadable {
            AmberFormGroup {
                VStack(alignment: .leading, spacing: 8) {
                    Label("现有记忆无法读取", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AmberTheme.accentRed)
                    Text(persistence.lastErrorMessage ?? "已停止写入以保护原文件。")
                        .font(.caption)
                        .foregroundStyle(AmberTheme.foreground2)
                    Button("重新读取") {
                        persistence.load()
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.accent)
                    .frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .padding(.top, 14)
        }
    }

    private var intro: some View {
        Text("管理 Amber 会在聊天中参考的本地记忆。自动提炼只保存用户明确表达的偏好与项目事实；更正或否定时旧版本会归档保留，可随时查看或恢复。")
            .font(.callout)
            .foregroundStyle(AmberTheme.foreground2)
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
    }

    private var healthCheckSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "记忆体检")
            MemoryHealthCheckCard(
                snapshot: healthSnapshot ?? MemoryHealthCheckSnapshot(persistence.memoryHealthSnapshot(budget: sharedSettings.residentBudget.value)),
                budget: sharedSettings.residentBudget
            )
            .padding(.horizontal, 16)
        }
    }

    private var automationSettingsGroup: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "范围与自动维护")
            AmberFormGroup {
                Button {
                    withAnimation(.smooth(duration: 0.2)) {
                        showAutomationSettings.toggle()
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "slider.horizontal.3")
                            .accessibilityHidden(true)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(AmberTheme.accent)
                            .frame(width: 28, height: 28)

                        VStack(alignment: .leading, spacing: 3) {
                            Text("记忆范围、自动提炼与整理策略")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AmberTheme.foreground)
                            Text(consolidation.statusMessage)
                                .font(.caption)
                                .foregroundStyle(AmberTheme.muted)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Image(systemName: showAutomationSettings ? "chevron.up" : "chevron.down")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(AmberTheme.muted2)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if showAutomationSettings {
                runtimeSection
                extractionSection
                consolidationSection
            }
        }
    }

    private var extractionSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "自动积累")
            AmberFormGroup {
                MemoryPresetRow(
                    title: "聊天后提炼记忆",
                    subtitle: "默认使用压缩模型提炼用户发言，会产生额外模型调用。",
                    isOn: Binding(
                        get: { sharedSettings.agentRuntime.memoryWorker.enabled && sharedSettings.agentRuntime.memoryWorker.extractionEnabled },
                        set: { sharedSettings.setMemoryExtractionSettings(enabled: $0); extraction.retry() }
                    )
                )
                MemoryDivider()
                MemoryPresetRow(
                    title: "仅充电时提炼",
                    subtitle: "未充电时保留待处理记录，回到 App 后继续。",
                    isOn: Binding(
                        get: { sharedSettings.agentRuntime.memoryWorker.runOnlyOnCharging },
                        set: { sharedSettings.setMemoryExtractionSettings(runOnlyOnCharging: $0); extraction.retry() }
                    )
                )
                MemoryDivider()
                HStack(spacing: 12) {
                    Text(extraction.statusMessage)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if extraction.pendingCount > 0, !extraction.isRunning {
                        Button("重试") { extraction.retry() }
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private var consolidationSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "记忆整理")
            AmberFormGroup {
                MemoryPresetRow(
                    title: "自动整理记忆",
                    subtitle: "合并重复，归档已过期的记忆和 30 天未用的短期记忆，并把持续被用到的短期记忆升级为长期。",
                    isOn: Binding(
                        get: { sharedSettings.agentRuntime.memoryWorker.dreamMaintenanceEnabled },
                        set: {
                            sharedSettings.setMemoryDreamSettings(maintenanceEnabled: $0)
                            if $0 { consolidation.resume() }
                        }
                    )
                )
                MemoryDivider()
                MemoryPresetRow(
                    title: "主题聚合",
                    subtitle: "整理时让模型把相关记忆归入主题、合并同义重复并生成用户画像，同步生成 Markdown 文档。",
                    isOn: Binding(
                        get: { sharedSettings.agentRuntime.memoryWorker.dreamModelEnabled },
                        set: {
                            sharedSettings.setMemoryDreamSettings(modelEnabled: $0)
                            if $0 { consolidation.resume() }
                        }
                    )
                )
                MemoryDivider()
                HStack(spacing: 12) {
                    Text(consolidation.statusMessage)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("立即整理") { consolidation.runNow() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(consolidationCanRun ? AmberTheme.accent : AmberTheme.muted2)
                        .frame(minWidth: 44, minHeight: 44)
                        .disabled(!consolidationCanRun)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    /// 立即整理可用条件：不在运行中、持久化已就绪（.missing 也是可写的空库）、
    /// 且至少一个整理开关打开——与 coordinator 的 isAnyDreamEnabled 门禁一致。
    private var consolidationCanRun: Bool {
        let worker = sharedSettings.agentRuntime.memoryWorker
        return !consolidation.isRunning
            && (persistence.loadState == .loaded || persistence.loadState == .missing)
            && (worker.dreamMaintenanceEnabled || worker.dreamModelEnabled)
    }

    private var runtimeSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "记忆范围")
            AmberFormGroup {
                MemoryPresetRow(
                    title: "核心记忆",
                    subtitle: "长期偏好与重要事实。",
                    isOn: Binding(
                        get: { sharedSettings.agentRuntime.enableCoreMemory },
                        set: { sharedSettings.setMemoryRuntimeEnabled(core: $0) }
                    )
                )
                MemoryDivider()
                MemoryPresetRow(
                    title: "短期记忆",
                    subtitle: "近期项目上下文。",
                    isOn: Binding(
                        get: { sharedSettings.agentRuntime.enableShortTermMemory },
                        set: { sharedSettings.setMemoryRuntimeEnabled(shortTerm: $0) }
                    )
                )
                MemoryDivider()
                MemoryPresetRow(
                    title: "长期记忆",
                    subtitle: "跨会话保留的背景信息。",
                    isOn: Binding(
                        get: { sharedSettings.agentRuntime.enableLongTermMemory },
                        set: { sharedSettings.setMemoryRuntimeEnabled(longTerm: $0) }
                    )
                )
                MemoryDivider()
                MemoryPresetRow(
                    title: "云端记忆同步",
                    subtitle: "与已配对设备同步核心与长期记忆，可对单条标为仅本机。",
                    isOn: Binding(
                        get: { MacGatewayStore.shared.isCloudMemorySyncEnabled },
                        set: { MacGatewayStore.shared.setCloudMemorySyncEnabled($0) }
                    )
                )
            }
        }
    }

    /// P2-a：受外部内容影响的会话（memoryMode == POLLUTED）压缩为一行汇总，
    /// 点按进入列表页逐个或全部恢复。空态不显示本小节。
    @ViewBuilder
    private var pollutionSection: some View {
        if !pollutedConversations.isEmpty {
            VStack(spacing: 0) {
                AmberSectionLabel(text: "受外部内容影响的会话")
                AmberFormGroup {
                    Button {
                        router.navigate(to: .memoryPollutedConversations)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "globe")
                                .accessibilityHidden(true)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(AmberTheme.accentAmber)
                                .frame(width: 28, height: 28)

                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(pollutedConversations.count) 个会话已暂停记忆提炼")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AmberTheme.foreground)
                                Text("曾调用联网搜索、网页抓取或 MCP 工具")
                                    .font(.caption)
                                    .foregroundStyle(AmberTheme.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(AmberTheme.muted2)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查看 \(pollutedConversations.count) 个已暂停记忆提炼的会话")
                }
            }
        }
    }

    /// 记忆文档：index.md 与各主题文档的文件式列表，点按进入只读详情。
    /// 单条记录的搜索/编辑/删除收进「管理全部记忆」二级页。
    private var documentsSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "记忆文档")
            let liveCount = IOSMemoryLibrary.liveMemoryCount(persistence.records)
            // 只剩归档记忆时仍保留入口，否则"已归档"筛选与恢复不可达。
            let archivedCount = persistence.records.filter { $0.archived && $0.kind != .topic }.count
            if documents.isEmpty && liveCount == 0 && archivedCount == 0 {
                AmberFormGroup {
                    MemoryEmptyState(isSearching: false)
                }
            } else {
                AmberFormGroup {
                    ForEach(Array(documents.enumerated()), id: \.element.id) { index, doc in
                        Button {
                            router.navigate(to: .memoryDocument(relativePath: doc.relativePath, title: doc.title))
                        } label: {
                            MemoryDocumentRow(document: doc)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("打开 \(doc.title)")

                        if index < documents.count - 1 {
                            MemoryDivider(leading: 52)
                        }
                    }

                    if !documents.isEmpty {
                        MemoryDivider(leading: 52)
                    }

                    Button {
                        router.navigate(to: .memoryRecords)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "tray.full")
                                .accessibilityHidden(true)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(AmberTheme.muted)
                                .frame(width: 28, height: 28)
                            Text("管理全部记忆")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AmberTheme.foreground)
                            Spacer()
                            Text(liveCount == 0 ? "\(archivedCount) 条已归档" : "\(liveCount) 条")
                                .font(.caption)
                                .foregroundStyle(AmberTheme.muted)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(AmberTheme.muted2)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("管理全部记忆，共 \(liveCount) 条")
                }
            }
        }
    }

    /// 一次提炼可能同时产生新增、更新、作废多条记录，预览给足 8 条。
    private static let auditPreviewCount = 8

    private var auditSection: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: "记忆变更记录")
            AmberFormGroup {
                if auditStore.records.isEmpty {
                    Text("暂无记忆变更。模型写入、自动提炼、自动整理和你的手动修改都会记录在这里；需要确认时会在聊天中提示。")
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                } else {
                    ForEach(Array(auditStore.records.prefix(showAllAudit ? auditStore.records.count : Self.auditPreviewCount))) { record in
                        MemoryAuditRow(record: record)
                        MemoryDivider(leading: 52)
                    }

                    if auditStore.records.count > Self.auditPreviewCount {
                        Button {
                            withAnimation(.smooth(duration: 0.2)) { showAllAudit.toggle() }
                        } label: {
                            Group {
                                if showAllAudit {
                                    Text("收起")
                                } else {
                                    Text("显示全部（\(auditStore.records.count) 条）")
                                }
                            }
                                .font(.body.weight(.medium))
                                .foregroundStyle(AmberTheme.accent)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .frame(minHeight: 44)
                                .padding(.horizontal, 14)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        MemoryDivider(leading: 14)
                    }

                    Button(role: .destructive) {
                        showClearAuditConfirmation = true
                    } label: {
                        Text("清除变更记录")
                            .font(.body.weight(.medium))
                            .foregroundStyle(AmberTheme.accentRed)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(minHeight: 44)
                            .padding(.horizontal, 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func refresh() {
        persistence.refresh()
        documents = persistence.memoryDocuments()
        Task { @MainActor in
            pollutedConversations = await conversationStore.pollutedConversationSummaries()
        }
    }
}

private enum MemorySettingsTab: String, CaseIterable, Identifiable {
    case soul
    case memory

    var id: String { rawValue }

    var title: String {
        switch self {
        case .soul: "灵魂"
        case .memory: "记忆"
        }
    }
}

/// 记忆文档行：文件名式标题 + 预览行 + 右侧大小/日期，对齐文件列表观感。
private struct MemoryDocumentRow: View {
    let document: IOSMemoryMarkdownDocument

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: document.relativePath == "index.md" ? "list.bullet.rectangle" : "doc.text")
                .accessibilityHidden(true)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AmberTheme.accent)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 3) {
                Text(document.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                    .lineLimit(1)
                if !document.preview.isEmpty {
                    Text(document.preview)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 3) {
                Text(ByteCountFormatter.string(fromByteCount: Int64(document.sizeBytes), countStyle: .file))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(AmberTheme.muted)
                Text(Self.dateFormatter.string(from: document.modifiedAt))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(AmberTheme.muted2)
            }
            .fixedSize()

            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AmberTheme.muted2)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = IOSAppLanguagePreference.selected().resolvedLocale()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()
}

private struct MemoryAuditRow: View {
    let record: IOSMemoryWriteAuditRecord

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: statusIcon)
                .accessibilityHidden(true)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(statusColor)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(IOSMemoryLibrary.actionDisplay(record.action)) · \(statusTitle)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                    Spacer(minLength: 0)
                    Text(
                        Date(timeIntervalSince1970: TimeInterval(record.createdAt) / 1_000),
                        format: .relative(presentation: .named)
                    )
                    .font(.caption2)
                    .foregroundStyle(AmberTheme.muted)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                    .lineLimit(detailLineLimit)
                // 作废的依据是用户原文：单独成行、单独限行，不被被作废记忆的长预览挤掉。
                if isAutoInvalidation, !record.reason.isEmpty {
                    Text(record.reason)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.foreground2)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var isAutoInvalidation: Bool {
        record.action == "invalidate" && record.status == "auto_saved"
    }

    private var detail: String {
        // 不对用户展示内部 memoryId（如 #12）；范围/类型/预览足够定位。
        var parts: [String] = []
        if let scope = record.scope { parts.append(IOSMemoryLibrary.scopeDisplay(scope)) }
        if let kind = record.kind { parts.append(IOSMemoryLibrary.kindDisplay(kind)) }
        if let contentPreview = record.contentPreview { parts.append(contentPreview) }
        if parts.isEmpty, !record.reason.isEmpty, !isAutoInvalidation { return record.reason }
        return parts.joined(separator: " · ")
    }

    /// 整理/失败类记录没有预览，摘要可能较长，不截断。
    private var detailLineLimit: Int? {
        record.contentPreview == nil ? nil : 2
    }

    private var statusTitle: String {
        if isAutoInvalidation { return "自动归档" }
        if record.action == "restore", record.status == "user_saved" { return "用户恢复" }
        return switch record.status {
        case "approved": "已批准"
        case "user_saved": "用户保存"
        case "auto_saved": "自动保存"
        case "needs_user_action": "等待确认"
        case "denied", "denied_by_user": "已拒绝"
        case "user_deleted": "用户删除"
        default: "失败"
        }
    }

    private var statusIcon: String {
        if isAutoInvalidation { return "archivebox.fill" }
        return switch record.status {
        case "approved", "user_saved", "auto_saved": "checkmark.circle.fill"
        case "needs_user_action": "hand.raised.fill"
        case "denied", "denied_by_user": "xmark.circle.fill"
        case "user_deleted": "trash.fill"
        default: "exclamationmark.triangle.fill"
        }
    }

    private var statusColor: Color {
        if isAutoInvalidation { return AmberTheme.accentAmber }
        return switch record.status {
        case "approved", "user_saved", "auto_saved": AmberTheme.accentGreen
        case "needs_user_action": AmberTheme.accentAmber
        case "denied", "denied_by_user", "user_deleted": AmberTheme.accentRed
        default: AmberTheme.accentAmber
        }
    }
}

private struct MemoryPresetRow: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Toggle("", isOn: $isOn)
                .labelsHidden()
                .tint(AmberTheme.accent)
        }
        .frame(minHeight: 60)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .accessibilityLabel(title)
    }
}

/// 记忆体检紧凑卡片：展示「被取代比例」「被引用比例」「常驻注入字数」三项指标。
/// 支持纯空数据（`.empty`）占位展示，待核心线程传入真实统计快照后自动点亮数值。
struct MemoryHealthCheckCard: View {
    let snapshot: MemoryHealthCheckSnapshot
    let budget: ResidentMemoryBudget

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                MemoryHealthMetricCell(
                    title: "被取代比例",
                    value: snapshot.supersededRatioText,
                    subtitle: snapshot.hasData ? "旧版本已归档" : "待统计",
                    tint: AmberTheme.accentAmber
                )

                MemoryHealthMetricCell(
                    title: "被引用比例",
                    value: snapshot.citedRatioText,
                    subtitle: snapshot.hasData ? "曾参与对话" : "待统计",
                    tint: AmberTheme.accentGreen
                )

                MemoryHealthMetricCell(
                    title: "常驻注入字数",
                    value: snapshot.residentCharsText,
                    subtitle: snapshot.overBudget ? "超出预算" : snapshot.residentBudgetText ?? "待统计",
                    tint: snapshot.overBudget ? AmberTheme.accentAmber : AmberTheme.accent
                )
            }
            if snapshot.residentTruncated == true {
                Text("上次组装时，核心条目或导航有截短或省略。")
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
            }
            Divider()
            ResidentMemoryBudgetControls(budget: budget)
                .font(.subheadline)
        }
        .padding(12)
        .background(
            AmberTheme.surface,
            in: RoundedRectangle(cornerRadius: AmberTheme.radiusLarge, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: AmberTheme.radiusLarge, style: .continuous)
                .stroke(AmberTheme.borderSoft, lineWidth: 0.75)
        }
    }
}

private struct MemoryHealthMetricCell: View {
    let title: String
    let value: String
    let subtitle: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(AmberTheme.muted)
                .lineLimit(1)

            Text(value)
                .font(.system(.subheadline, design: .rounded).weight(.bold))
                .foregroundStyle(value == "—" ? AmberTheme.muted2 : AmberTheme.foreground)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            HStack(spacing: 4) {
                Circle()
                    .fill(value == "—" ? AmberTheme.muted2.opacity(0.45) : tint)
                    .frame(width: 5, height: 5)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(AmberTheme.muted)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            AmberTheme.background.opacity(0.65),
            in: RoundedRectangle(cornerRadius: AmberTheme.radiusMedium, style: .continuous)
        )
    }
}
