import Foundation

/// What a tool call is doing, in words: "正在读取记忆", "已搜索网页 · swift concurrency". The raw tool name stays
/// available in the card's details; unknown tools fall back to it.
struct DesktopToolActivity: Equatable {
    let title: String
    let englishTitle: String
    let detail: String?

    private static let detailLimit = 48

    var summary: String { detail.map { "\(title) · \($0)" } ?? title }
    var englishSummary: String { detail.map { "\(englishTitle) · \($0)" } ?? englishTitle }

    init(_ tool: DesktopToolCall) {
        let arguments = Self.arguments(tool.input)
        func string(_ keys: String...) -> String? {
            keys.lazy.compactMap { (arguments[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
        }
        let action: (running: String, done: String)
        var englishAction: (running: String, done: String)?
        var detail: String?
        switch tool.name {
        case "memory_tool":
            action = Self.memoryAction(string("action"))
            detail = string("query")
        case "search_web", "exa_search":
            action = ("正在搜索网页", "已搜索网页"); detail = string("query")
        case "scrape_web":
            action = ("正在读取网页", "已读取网页"); detail = string("url").map(Self.host)
        case "exa_contents":
            action = ("正在提取网页全文", "已提取网页全文")
            detail = string("url").map(Self.host) ?? (arguments["urls"] as? [String])?.first.map(Self.host)
        case "exa_answer":
            action = ("正在检索问答", "已检索问答"); detail = string("query")
        case "exa_find_similar":
            action = ("正在查找相似网页", "已查找相似网页"); detail = string("url").map(Self.host)
        case "workspace_file_list":
            action = ("正在查看工作区文件", "已查看工作区文件")
        case "workspace_file_read":
            action = ("正在读取文件", "已读取文件"); detail = string("path").map(Self.fileName)
        case "workspace_file_write":
            action = ("正在写入文件", "已写入文件"); detail = string("path").map(Self.fileName)
        case "workspace_artifact_delete":
            action = ("正在删除文件", "已删除文件"); detail = string("path").map(Self.fileName)
        case "terminal_exec":
            action = ("正在运行命令", "已运行命令"); detail = string("command")
        case "tool_search", "tools_list":
            action = ("正在查找可用工具", "已查找可用工具"); detail = string("query")
        case "skills_list":
            action = ("正在查看技能", "已查看技能")
        case "use_skill":
            action = ("正在读取技能", "已读取技能"); detail = string("name")
        case "skill_enable":
            action = ("正在启用技能", "已启用技能"); detail = string("name")
        case "skill_disable":
            action = ("正在停用技能", "已停用技能"); detail = string("name")
        case "plugin_list":
            action = ("正在查看已安装插件", "已查看已安装插件")
            englishAction = ("Listing installed plugins", "Listed installed plugins")
        case "plugin_install":
            action = ("正在安装插件", "已安装插件"); detail = string("path").map(Self.fileName)
            englishAction = ("Installing plugin", "Installed plugin")
        case "mcp_list":
            action = ("正在查看 MCP 服务", "已查看 MCP 服务")
        case "mcp_describe_tool":
            action = ("正在读取 MCP 工具说明", "已读取 MCP 工具说明"); detail = string("name")
        case "mcp_call_tool":
            action = ("正在调用 MCP 工具", "已调用 MCP 工具"); detail = string("name")
        case "subagent_dispatch":
            action = ("正在派出子代理", "已派出子代理"); detail = string("role", "task")
        case "list_agents":
            action = ("正在查看协作任务", "已查看协作任务")
        case "interrupt_agent":
            action = ("正在取消协作任务", "已取消协作任务")
        case "model_council_run":
            action = ("正在召开议会", "已召开议会"); detail = string("objective")
        case "schedule_list":
            action = ("正在查看定时任务", "已查看定时任务")
        case "schedule_create":
            action = ("正在创建定时任务", "已创建定时任务"); detail = string("name")
        case "schedule_update":
            action = ("正在修改定时任务", "已修改定时任务"); detail = string("name")
        case "history_search":
            action = ("正在搜索历史对话", "已搜索历史对话"); detail = string("query")
        case "history_fetch":
            action = ("正在读取历史对话", "已读取历史对话"); detail = string("conversation_id", "title")
        case "agent_soul_get":
            action = ("正在读取形象人设", "已读取形象人设")
        case "agent_soul_update":
            action = ("正在更新形象人设", "已更新形象人设"); detail = string("display_name", "displayName")
        case "react_to_message":
            action = ("正在回应消息表情", "已回应消息表情"); detail = string("emoji")
        case VoiceCallTool.name:
            let title = VoiceCallTool.title(for: tool.input)
            action = ("正在" + title, title)
            englishAction = action
        case "bot_create":
            action = ("正在创建专职 Bot", "已创建专职 Bot"); detail = string("name")
        case "bot_list":
            action = ("正在查看专职 Bot 列表", "已查看专职 Bot 列表")
        case "bot_send_message":
            action = ("正在向专职 Bot 转发消息", "已向专职 Bot 转发消息"); detail = string("target")
        case "get_time_info":
            action = ("正在查询当前时间", "已查询当前时间")
            englishAction = ("Checking current time", "Checked current time")
        case "todo_add":
            action = ("正在记录任务待办", "已记录任务待办"); detail = string("title")
            englishAction = ("Adding task", "Added task")
        case "todo_complete":
            action = ("正在更新任务状态", "已更新任务状态"); detail = string("title", "id")
            englishAction = ("Updating task", "Updated task")
        case "todo_list":
            action = ("正在查看任务清单", "已查看任务清单")
            englishAction = ("Listing tasks", "Listed tasks")
        case "leave_note":
            action = ("正在留下便签", "已留下便签"); detail = string("title")
            englishAction = ("Leaving a note", "Left a note")
        case "plugin__apple_schedule__calendar_events":
            action = ("正在查询日历事项", "已查询日历事项"); detail = string("date", "query")
        case "plugin__apple_schedule__reminders":
            action = ("正在查询提醒事项", "已查询提醒事项"); detail = string("list_name", "query")
        case "plugin__watchtower__create_watch":
            action = ("正在创建守望任务", "已创建守望任务"); detail = string("title", "query")
        case "plugin__watchtower__list_watches":
            action = ("正在查看守望任务", "已查看守望任务")
        case "plugin__feishu_calendar__list_events":
            action = ("正在查询飞书日历", "已查询飞书日历"); detail = string("date", "query")
        case "plugin__feishu_calendar__freebusy":
            action = ("正在查询飞书忙闲时段", "已查询飞书忙闲时段"); detail = string("date")
        case "plugin__feishu_calendar__create_event":
            action = ("正在创建飞书日程", "已创建飞书日程"); detail = string("summary", "start_time")
        case "plugin__feishu_calendar__bot_send_message":
            action = ("正在通过飞书机器人发送通知", "已通过飞书机器人发送通知"); detail = string("title", "content")
        case "plugin__feishu_calendar__bot_fetch_chat_history":
            action = ("正在拉取飞书群聊记录", "已拉取飞书群聊记录"); detail = string("chat_id")
        case "plugin__feishu_calendar__bot_read_doc":
            action = ("正在读取飞书云文档", "已读取飞书云文档"); detail = string("document")
        case "plugin__feishu_calendar__bot_create_doc":
            action = ("正在创建飞书云文档", "已创建飞书云文档"); detail = string("title")
        default:
            if let parsed = DesktopPluginStore.parseQualifiedToolName(tool.name) {
                action = ("正在调用插件 \(parsed.pluginID) · \(parsed.toolName)", "已调用插件 \(parsed.pluginID) · \(parsed.toolName)")
                detail = string("summary", "query", "date", "name", "title")
            } else {
                action = ("正在使用 \(tool.name)", "已使用 \(tool.name)")
            }
        }
        let resolvedEnglish = englishAction ?? ("Running \(tool.name)", "Ran \(tool.name)")
        switch tool.status {
        case .running:
            title = action.running
            englishTitle = resolvedEnglish.running
        case .complete:
            title = action.done
            englishTitle = resolvedEnglish.done
        case .pending:
            title = "等待确认：" + Self.stripRunning(action.running)
            englishTitle = "Awaiting approval: " + resolvedEnglish.running
        case .denied:
            title = "已拒绝：" + Self.stripRunning(action.running)
            englishTitle = "Denied: " + resolvedEnglish.running
        }
        self.detail = detail.flatMap(Self.clipped)
    }

    private static func memoryAction(_ action: String?) -> (running: String, done: String) {
        switch action?.lowercased() {
        case "list", "read": ("正在读取记忆", "已读取记忆")
        case "search", "query": ("正在搜索记忆", "已搜索记忆")
        case "create": ("正在写入记忆", "已写入记忆")
        case "edit": ("正在更新记忆", "已更新记忆")
        case "delete": ("正在删除记忆", "已删除记忆")
        default: ("正在使用记忆", "已使用记忆")
        }
    }

    private static func stripRunning(_ value: String) -> String {
        value.hasPrefix("正在") ? String(value.dropFirst(2)) : value
    }

    private static func arguments(_ input: String) -> [String: Any] {
        guard input.utf8.count <= 16_384,
              let object = try? JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any] else { return [:] }
        return object
    }

    private static func host(_ value: String) -> String {
        guard let host = URL(string: value)?.host() else { return value }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private static func fileName(_ value: String) -> String { (value as NSString).lastPathComponent }

    private static func clipped(_ raw: String) -> String? {
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count > detailLimit ? String(collapsed.prefix(detailLimit - 1)) + "…" : collapsed
    }
}

/// Single-line in-place progress model for an assistant turn's tool execution.
/// Updates in-place across multiple tool calls instead of stacking one card per tool.
struct DesktopTurnToolProgress: Equatable {
    let tools: [DesktopToolCall]
    let isStreaming: Bool
    let hasReplyText: Bool
    let status: DesktopToolCall.Status
    let headline: String
    let englishHeadline: String
    let stepBadge: String?
    let stepCount: Int
    let completedCount: Int

    init?(tools: [DesktopToolCall], isStreaming: Bool, hasReplyText: Bool) {
        guard !tools.isEmpty else { return nil }
        self.tools = tools
        self.isStreaming = isStreaming
        self.hasReplyText = hasReplyText
        self.stepCount = tools.count
        self.completedCount = tools.filter { $0.status == .complete }.count

        let activeTool = tools.last(where: { $0.status == .running || $0.status == .pending })
        let deniedTool = tools.last(where: { $0.status == .denied })
        let latestTool = activeTool ?? deniedTool ?? tools[tools.count - 1]
        let latestActivity = DesktopToolActivity(latestTool)

        if let activeTool {
            self.status = activeTool.status
            self.headline = latestActivity.summary
            self.englishHeadline = latestActivity.englishSummary
            let currentStep = min(completedCount + 1, stepCount)
            self.stepBadge = stepCount > 1 ? "第 \(currentStep)/\(stepCount) 步" : nil
        } else if let deniedTool {
            self.status = deniedTool.status
            self.headline = DesktopToolActivity(deniedTool).summary
            self.englishHeadline = DesktopToolActivity(deniedTool).englishSummary
            self.stepBadge = stepCount > 1 ? "\(completedCount)/\(stepCount) 步" : nil
        } else if isStreaming && !hasReplyText {
            self.status = .running
            self.headline = "正在整理回复 · \(latestActivity.summary)"
            self.englishHeadline = "Synthesizing reply · \(latestActivity.englishSummary)"
            self.stepBadge = stepCount > 1 ? "已完成 \(stepCount) 步" : nil
        } else {
            self.status = .complete
            if stepCount == 1 {
                self.headline = latestActivity.summary
                self.englishHeadline = latestActivity.englishSummary
                self.stepBadge = nil
            } else {
                self.headline = "已完成 \(stepCount) 步操作 · \(latestActivity.summary)"
                self.englishHeadline = "Completed \(stepCount) steps · \(latestActivity.englishSummary)"
                self.stepBadge = "\(stepCount) 步"
            }
        }
    }
}

enum DesktopTranscriptTurnGrouping {
    /// Coalesces multi-round assistant messages within the same turn into a single display row
    /// anchored at the turn's first assistant message ID so tool progress updates in-place.
    static func projectRows(
        messages: [DesktopMessage],
        hidesToolCalls: Bool,
        activeOwnedGroups: [[UUID]] = [],
        activeVoiceCallID: String? = nil
    ) -> [(offset: Int, element: DesktopMessage)] {
        var groupByMessageID: [UUID: Int] = [:]
        for (groupIndex, group) in activeOwnedGroups.enumerated() {
            for id in group {
                groupByMessageID[id] = groupIndex
            }
        }

        let relayCards = messages.compactMap { message -> (id: UUID, card: CrossDeviceCard, relayID: String?)? in
            guard let card = message.crossDeviceCard else { return nil }
            let relayID = CrossDeviceScreenRelay.legacyCardRelayID(card)
            guard card.kind == .screen || relayID != nil else { return nil }
            return (message.id, card, relayID)
        }
        var redundantCards = Set<UUID>()
        if !relayCards.isEmpty {
            let visibleTools = hidesToolCalls ? [] : messages.flatMap(\.tools)
            let presentedShots = visibleTools.compactMap { tool -> CrossDeviceToolNames.ScreenshotPreview? in
                guard !tool.images.isEmpty, let shot = CrossDeviceToolNames.processScreenshot(tool.name, output: tool.output),
                      !shot.isDuplicate else { return nil }
                return shot
            }
            let toolRelayIDs = Set(presentedShots.compactMap(\.relayId))
            let toolCardIDs = Set(presentedShots.compactMap(\.legacyCardId))
            let fileIDs = Set(relayCards.filter { $0.card.kind == .file }.compactMap { $0.relayID })
            redundantCards = Set(relayCards.filter { entry in
                if entry.card.kind == .screen, toolCardIDs.contains(entry.card.cardId) { return true }
                guard let relayID = entry.relayID else { return false }
                return toolRelayIDs.contains(relayID) || (entry.card.kind == .screen && fileIDs.contains(relayID))
            }.map { $0.id })
        }

        var result: [(offset: Int, element: DesktopMessage)] = []
        var index = 0
        while index < messages.count {
            let current = messages[index]
            if current.isHiddenFromTimeline || current.isVoiceCallTranscript || redundantCards.contains(current.id) {
                index += 1
                continue
            }
            if isStandaloneMediaCard(current) {
                result.append((offset: index, element: current))
                index += 1
                continue
            }
            guard current.role == .assistant else {
                result.append((offset: index, element: current))
                index += 1
                continue
            }
            if let summary = current.voiceCallSummary {
                // A failed connection leaves a usable card. Hide that checkpoint while
                // this same call resumes, until hang-up updates it with both legs.
                if summary.callID != activeVoiceCallID {
                    result.append((offset: index, element: current))
                }
                index += 1
                continue
            }

            let startOffset = index
            let startGroup = groupByMessageID[current.id]
            var turnMessages: [DesktopMessage] = [current]
            var lookahead = index + 1
            while lookahead < messages.count {
                let candidate = messages[lookahead]
                if redundantCards.contains(candidate.id) {
                    lookahead += 1
                    continue
                }
                guard candidate.role == .assistant,
                      !candidate.isHiddenFromTimeline,
                      !isStandaloneMediaCard(candidate),
                      !candidate.isVoiceCallTranscript,
                      !candidate.isVoiceCallSummary else { break }
                let candidateGroup = groupByMessageID[candidate.id]
                if startGroup != candidateGroup {
                    break
                }
                let previousHasTools = !turnMessages.last!.tools.isEmpty
                let candidateHasTools = !candidate.tools.isEmpty
                let previousEmptyText = turnMessages.last!.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if startGroup != nil || previousHasTools || candidateHasTools || previousEmptyText {
                    turnMessages.append(candidate)
                    lookahead += 1
                } else {
                    break
                }
            }

            if let projected = mergeAssistantTurn(turnMessages, hidesToolCalls: hidesToolCalls) {
                result.append((offset: startOffset, element: projected))
            }
            index = lookahead
        }
        return result
    }

    private static func isStandaloneMediaCard(_ message: DesktopMessage) -> Bool {
        guard let kind = message.crossDeviceCard?.kind else { return false }
        return kind == .file || kind == .screen
    }

    private static func mergeAssistantTurn(
        _ messages: [DesktopMessage],
        hidesToolCalls: Bool
    ) -> DesktopMessage? {
        guard let first = messages.first, let last = messages.last else { return nil }
        if messages.count == 1 {
            guard hidesToolCalls else { return first }
            if !first.tools.isEmpty
                && first.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && first.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && first.images.isEmpty && first.videos.isEmpty && first.audios.isEmpty
                && first.unsupportedPartCount == 0
                && first.state != .streaming {
                return nil
            }
            var copy = first
            copy.tools = []
            copy.parts = first.parts.filter { $0.kind != .tool }
            return copy
        }

        var mergedTools: [DesktopToolCall] = []
        var mergedReasonings: [String] = []
        var mergedTexts: [String] = []
        var mergedImages: [DesktopMessageImage] = []
        var mergedVideos: [DesktopVideoMedia] = []
        var mergedAudios: [DesktopAudioMedia] = []
        var mergedParts: [DesktopMessageContentPart] = []

        for message in messages {
            let trimmedReasoning = message.reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedReasoning.isEmpty, mergedReasonings.last != trimmedReasoning {
                mergedReasonings.append(trimmedReasoning)
            }
            for tool in message.tools {
                if let existingIndex = mergedTools.firstIndex(where: { $0.id == tool.id }) {
                    mergedTools[existingIndex] = tool
                } else {
                    mergedTools.append(tool)
                }
            }
            let trimmedText = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedText.isEmpty {
                mergedTexts.append(message.text)
            }
            mergedImages.append(contentsOf: message.images)
            mergedVideos.append(contentsOf: message.videos)
            mergedAudios.append(contentsOf: message.audios)
            for part in message.parts {
                if part.kind == .tool && hidesToolCalls { continue }
                mergedParts.append(part)
            }
        }

        let combinedText = mergedTexts.joined(separator: "\n\n")
        let combinedReasoning = mergedReasonings.joined(separator: "\n\n")
        let isStreaming = messages.contains { $0.state == .streaming }
        if hidesToolCalls
            && combinedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && combinedReasoning.isEmpty
            && mergedImages.isEmpty && mergedVideos.isEmpty && mergedAudios.isEmpty
            && !isStreaming {
            return nil
        }

        let resolvedState: DesktopMessageState
        if isStreaming {
            resolvedState = .streaming
        } else if let failed = messages.last(where: { $0.state == .failed || $0.state == .cancelled }) {
            resolvedState = failed.state
        } else {
            resolvedState = last.state
        }

        var mergedReactions: [String: DesktopMessageReactionState] = [:]
        for message in messages {
            for (actor, reaction) in message.reactions {
                if let existing = mergedReactions[actor] {
                    if reaction.seq > existing.seq || (reaction.seq == existing.seq && reaction.updatedAtMs >= existing.updatedAtMs) {
                        mergedReactions[actor] = reaction
                    }
                } else {
                    mergedReactions[actor] = reaction
                }
            }
        }

        return DesktopMessage(
            id: first.id,
            role: .assistant,
            text: combinedText,
            reasoning: combinedReasoning,
            state: resolvedState,
            canonicalJSON: last.canonicalJSON ?? first.canonicalJSON,
            unsupportedPartCount: messages.reduce(0) { $0 + $1.unsupportedPartCount },
            variantIDs: first.variantIDs.isEmpty ? last.variantIDs : first.variantIDs,
            editableTextPartIndex: last.editableTextPartIndex,
            editableText: last.editableText,
            estimatedTokens: last.estimatedTokens ?? messages.compactMap(\.estimatedTokens).last,
            images: mergedImages,
            videos: mergedVideos,
            audios: mergedAudios,
            tools: hidesToolCalls ? [] : mergedTools,
            parts: mergedParts,
            originRef: first.originRef ?? last.originRef,
            replyTo: first.replyTo ?? last.replyTo,
            reactions: mergedReactions,
            botRelay: first.botRelay ?? last.botRelay
        )
    }
}
