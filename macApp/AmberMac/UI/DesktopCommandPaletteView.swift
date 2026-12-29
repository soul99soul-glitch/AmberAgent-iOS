import SwiftUI

// MARK: - Obsidian-style ⌘K Command Palette

struct DesktopCommandPaletteView: View {
    @Bindable var workspace: DesktopWorkspace
    var onDismiss: () -> Void
    var onFocusComposer: () -> Void = {}
    var onOpenPanel: (Panel) -> Void = { _ in }
    var pinnedViews: Binding<Set<String>> = .constant([])

    enum Panel: String {
        case agentSoul, newBot, files, taskHistory, knowledge, collaboration, recipes, imageGeneration
        case searchSettings, backup
    }

    struct PaletteItem: Identifiable {
        let id: String
        let category: String
        let title: String
        let subtitle: String
        let badge: String?
        let symbol: String
        var bot: DesktopSpecialistBot? = nil
        var pluginViewID: String? = nil
        let action: () -> Void
    }

    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var searchFocused: Bool

    private var items: [PaletteItem] {
        var all: [PaletteItem] = []

        func panel(_ panel: Panel, _ title: String, symbol: String, category: String) {
            all.append(PaletteItem(id: "panel.\(panel.rawValue)", category: category, title: title,
                                   subtitle: "", badge: nil, symbol: symbol) {
                onOpenPanel(panel)
                onDismiss()
            })
        }

        if workspace.selectedID != nil {
            panel(.files, "会话文件", symbol: "folder", category: "当前会话")
            if !workspace.selectedConversationUnavailable {
                if workspace.plugins.isCoreEnabled(.collaborations) {
                    panel(.collaboration, "多模型协作", symbol: "person.3", category: "当前会话")
                }
                if workspace.plugins.isCoreEnabled(.imageGeneration) {
                    panel(.imageGeneration, "图片生成", symbol: "photo.badge.plus", category: "当前会话")
                }
            }
        }
        if workspace.plugins.isCoreEnabled(.knowledge) {
            panel(.knowledge, "知识与偏好", symbol: "brain", category: "工作台")
        }
        if workspace.plugins.isCoreEnabled(.recipes) {
            panel(.recipes, "Recipe 自动流程", symbol: "list.number", category: "工作台")
        }
        panel(.taskHistory, "工具任务记录", symbol: "terminal", category: "工作台")

        for cmd in workspace.plugins.activeSlashCommands {
            all.append(PaletteItem(
                id: "cmd.\(cmd.id)",
                category: "插件指令",
                title: cmd.title,
                subtitle: cmd.pluginName,
                badge: cmd.slash,
                symbol: cmd.symbol
            ) {
                workspace.openChatSurface()
                workspace.draft = cmd.promptTemplate
                workspace.agentTasks.toolsEnabled = true
                onDismiss()
                onFocusComposer()
            })
        }

        for view in workspace.plugins.activeWorkspaceViews {
            all.append(PaletteItem(
                id: "view.\(view.id)",
                category: "工作区视图",
                title: "打开\(view.title)视图",
                subtitle: view.subtitle,
                badge: view.badgeCount > 0 ? "\(view.badgeCount) 项" : nil,
                symbol: view.symbol,
                pluginViewID: view.id
            ) {
                workspace.openPluginView(pluginID: view.pluginID, viewID: view.viewID)
                onDismiss()
            })
        }

        if workspace.activeSurface != .chat {
            all.append(PaletteItem(
                id: "nav.chat",
                category: "工作区视图",
                title: "返回当前对话",
                subtitle: workspace.selectedConversationTitle,
                badge: nil,
                symbol: "bubble.left.and.bubble.right"
            ) {
                workspace.openChatSurface()
                onDismiss()
            })
        }

        let attention = workspace.collabBadgeCount
        all.append(PaletteItem(
            id: "nav.external_inbox",
            category: "工作区视图",
            title: "跨端与来信",
            subtitle: "任务 · 跨端协作与外部来信",
            badge: attention > 0 ? "\(attention) 项" : nil,
            symbol: "tray"
        ) {
            workspace.openCollabCenter()
            onDismiss()
        })

        let taskBadge = workspace.tasksBadgeCount
        all.append(PaletteItem(
            id: "nav.personal_tasks",
            category: "工作区视图",
            title: "打开任务",
            subtitle: "待办、建议与回顾",
            badge: taskBadge > 0 ? "\(taskBadge) 项" : nil,
            symbol: "checklist"
        ) {
            workspace.openPersonalTasksSurface()
            onDismiss()
        })

        let notesBadge = workspace.notesWallUnreadCount
        all.append(PaletteItem(
            id: "nav.notes_wall",
            category: "工作区视图",
            title: "打开动态",
            subtitle: "便签、定时结果与主动发现",
            badge: notesBadge > 0 ? "\(notesBadge) 未读" : nil,
            symbol: "note.text"
        ) {
            workspace.openNotesWallSurface()
            onDismiss()
        })

        if workspace.scheduler != nil && workspace.plugins.isCoreEnabled(.taskBoard) {
            all.append(PaletteItem(
                id: "nav.task_board",
                category: "工作区视图",
                title: "打开任务看板",
                subtitle: "查看定时任务与 Claude Code / Codex 会话",
                badge: nil,
                symbol: "clock"
            ) {
                workspace.showsTaskBoard = true
                onDismiss()
            })
        }

        panel(.agentSoul, "形象人设", symbol: "person.crop.circle.badge.sparkles", category: "智能体设定")
        panel(.newBot, "新建专职 Bot", symbol: "sparkles.rectangle.stack", category: "智能体设定")
        panel(.searchSettings, "联网搜索设置", symbol: "globe", category: "设置")
        panel(.backup, "备份与恢复", symbol: "externaldrive", category: "设置")

        for bot in workspace.specialistBots.list() {
            all.append(PaletteItem(
                id: "bot.\(bot.id)",
                category: "专职 Bot",
                title: bot.name,
                subtitle: "切换到专职 Bot 独立会话",
                badge: bot.unreadCount > 0 ? "\(bot.unreadCount) 未读" : nil,
                symbol: "bubble.left.and.text.bubble.right",
                bot: bot
            ) {
                workspace.selectSpecialistBot(bot.id)
                onDismiss()
                onFocusComposer()
            })
        }

        all.append(PaletteItem(id: "nav.primary", category: "对话", title: "返回主助手",
                               subtitle: "Amber", badge: nil, symbol: "bubble.left") {
            workspace.selectMainConversation()
            onDismiss()
            onFocusComposer()
        })
        if workspace.canStartNewTopic {
            all.append(PaletteItem(id: "act.new_topic", category: "对话", title: "开启新话题",
                                   subtitle: "保留历史，从这里重新开始", badge: "⌘N", symbol: "plus.message") {
                workspace.startNewTopic()
                onDismiss()
                onFocusComposer()
            })
        }

        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter { item in
            (item.id == "nav.external_inbox" && "打开协作中心 外部收件箱".contains(q))
                || item.title.lowercased().contains(q)
                || item.subtitle.lowercased().contains(q)
                || (item.badge?.lowercased().contains(q) ?? false)
                || item.category.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "command")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DesktopTheme.accent)
                TextField("搜索操作、专职 Bot、插件或斜杠指令…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(DesktopTheme.ink)
                    .focused($searchFocused)
                    .onSubmit {
                        let list = items
                        if list.indices.contains(selectedIndex) {
                            list[selectedIndex].action()
                        }
                    }
                Button {
                    onDismiss()
                } label: {
                    Text("ESC")
                        .font(.system(size: 10.5, design: .monospaced).weight(.medium))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("关闭命令面板")
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            .background(DesktopTheme.card)

            Rectangle().fill(DesktopTheme.hairline).frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        let list = items
                        if list.isEmpty {
                            Text("没有匹配的操作")
                                .font(.system(size: 13))
                                .foregroundStyle(DesktopTheme.inkTertiary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 36)
                        } else {
                            ForEach(Array(list.enumerated()), id: \.element.id) { index, item in
                                paletteRow(item, selected: index == selectedIndex)
                                    .id(index)
                            }
                        }
                    }
                    .padding(10)
                }
                .onChange(of: selectedIndex) { _, index in proxy.scrollTo(index) }
                .onChange(of: query) { _, _ in proxy.scrollTo(0) }
            }
            Rectangle().fill(DesktopTheme.hairline).frame(height: 1)
            HStack(spacing: 14) {
                HStack(spacing: 4) {
                    Text("↑↓")
                        .font(.system(size: 10.5, design: .monospaced).weight(.semibold))
                        .padding(.horizontal, 4.5).padding(.vertical, 1)
                        .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DesktopTheme.hairline))
                    Text("选择")
                }
                HStack(spacing: 4) {
                    Text("↩")
                        .font(.system(size: 10.5, design: .monospaced).weight(.semibold))
                        .padding(.horizontal, 4.5).padding(.vertical, 1)
                        .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DesktopTheme.hairline))
                    Text("执行指令或切换视图")
                }
                Spacer()
                Text("⌘K")
            }
            .font(.system(size: 11.5))
            .foregroundStyle(DesktopTheme.inkTertiary)
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(DesktopTheme.paperSide)
        }
        .frame(width: 540, height: 520)
        .background(DesktopTheme.paper)
        .onAppear { searchFocused = true }
        .onChange(of: query) { _, _ in selectedIndex = 0 }
        .onKeyPress(.upArrow) {
            let count = items.count
            guard count > 0 else { return .ignored }
            selectedIndex = (selectedIndex - 1 + count) % count
            return .handled
        }
        .onKeyPress(.downArrow) {
            let count = items.count
            guard count > 0 else { return .ignored }
            selectedIndex = (selectedIndex + 1) % count
            return .handled
        }
        .onKeyPress(.return) {
            let list = items
            guard list.indices.contains(selectedIndex) else { return .ignored }
            list[selectedIndex].action()
            return .handled
        }
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
    }

    private func paletteRow(_ item: PaletteItem, selected: Bool) -> some View {
        HStack(spacing: 8) {
            Button(action: item.action) {
                HStack(spacing: 10) {
                    if let bot = item.bot {
                        DesktopBotAvatar(bot: bot, size: 22)
                    } else {
                        Image(systemName: item.symbol)
                            .font(.system(size: 13))
                            .foregroundStyle(selected ? DesktopTheme.accent : DesktopTheme.inkSecondary)
                            .frame(width: 22)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(DesktopTheme.ink)
                        if !item.subtitle.isEmpty {
                            Text(item.subtitle).font(.system(size: 11.5)).foregroundStyle(DesktopTheme.inkTertiary)
                        }
                    }
                    Spacer()
                    if let badge = item.badge {
                        Text(badge).font(.callout).foregroundStyle(DesktopTheme.accent)
                    }
                    Text(item.category).font(.caption).foregroundStyle(DesktopTheme.inkTertiary)
                }
                .lineLimit(1)
                .padding(.vertical, 8)
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let id = item.pluginViewID {
                let pinned = pinnedViews.wrappedValue.contains(id)
                let pinTitle = pinned ? "取消固定" : "固定到左侧栏"
                Button {
                    if pinned { pinnedViews.wrappedValue.remove(id) }
                    else { pinnedViews.wrappedValue.insert(id) }
                } label: {
                    Image(systemName: pinned ? "pin.fill" : "pin")
                        .foregroundStyle(pinned ? DesktopTheme.accent : DesktopTheme.inkTertiary)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(DesktopQuietButtonStyle())
                .help(pinTitle)
                .accessibilityLabel("\(item.title)，\(pinTitle)")
            }
        }
        .padding(.horizontal, 12)
        .background {
            if selected { DesktopTheme.glow(RoundedRectangle(cornerRadius: 8)) }
        }
    }
}
