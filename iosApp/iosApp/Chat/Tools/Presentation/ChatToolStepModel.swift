import SwiftUI
import UIKit
import Shared

struct ChatToolStepModel: Identifiable {
    let id: String
    /// 顶栏活动岛 / Live Activity 用的 SF Symbol（胶囊 leading 用 `koboyoMark`）。
    let systemImage: String
    let visualKind: ChatToolVisualKind
    let title: String
    let detail: String?
    let state: ChatToolStepState
    let isSubAgent: Bool
    /// Bounded identity/status projection used only by the subagent capsule.
    let subAgentPresentation: ChatSubAgentCapsulePresentation?
    /// Carried for subagent steps so the detail sheet can read the live prompt + streaming output.
    let tool: UIMessagePart.Tool?
    let phonePresentation: ChatPhoneToolPresentation?
    let personaMotionSlot: AmberPersonaMotionSlot?

    var koboyoMark: ChatKoboyoMark { visualKind.koboyoMark }
    var statusTitle: String { phonePresentation?.statusTitle ?? state.accessibilityTitle }

    /// Runtime child status may refine an accepted orchestration receipt only
    /// after the tool step itself has completed successfully. A target id on a
    /// failed/cancelled request can point at an older child run and must never
    /// repaint that request as the older run's outcome.
    var canApplySubAgentRunStatus: Bool {
        guard state == .done,
              subAgentPresentation?.hasAcceptedReceipt == true,
              let toolName = tool?.toolName else {
            return false
        }
        return toolName == "spawn_agent" || toolName == "followup_task"
    }

    init(
        id: String = UUID().uuidString,
        visualKind: ChatToolVisualKind,
        title: String,
        detail: String? = nil,
        state: ChatToolStepState,
        isSubAgent: Bool = false,
        subAgentPresentation: ChatSubAgentCapsulePresentation? = nil,
        tool: UIMessagePart.Tool? = nil,
        phonePresentation: ChatPhoneToolPresentation? = nil,
        personaMotionSlot: AmberPersonaMotionSlot? = nil
    ) {
        self.id = id
        self.visualKind = visualKind
        self.systemImage = visualKind.systemImage
        self.title = title
        self.detail = detail
        self.state = state
        self.isSubAgent = isSubAgent
        self.subAgentPresentation = subAgentPresentation
        self.tool = tool
        self.phonePresentation = phonePresentation
        self.personaMotionSlot = personaMotionSlot
    }

    init(tool: UIMessagePart.Tool) {
        let stableID = Self.stableID(for: tool)
        let kind = ChatToolVisualKind.resolve(toolName: tool.toolName)
        let outputAnalysis = ChatToolOutputFormatter.analysis(for: tool)
        if IOSPhoneControlToolCatalog.isPhoneTool(name: tool.toolName) {
            let presentation = ChatPhoneToolPresentation.cached(toolName: tool.toolName,
                                                              executed: !tool.output.isEmpty,
                                                              analysis: outputAnalysis)
            let title = Self.friendlyToolTitle(tool.toolName, executed: !tool.output.isEmpty)
            self.init(id: stableID, visualKind: .apple,
                      title: presentation.titleSuffix.map { title + " · " + $0 } ?? title,
                      detail: presentation.summary, state: presentation.state, tool: tool,
                      phonePresentation: presentation)
            return
        }
        // `.contains` (不是 `==`):流式合并偶发把工具名拼成 "subagent_dispatchsubagent_dispatch",
        // 用包含匹配才不会漏判、掉进裸名回退。
        if tool.toolName.contains("subagent_dispatch") {
            let executed = !tool.output.isEmpty
            let failureReason = outputAnalysis.failureReason
            let state = Self.state(executed: executed, failureReason: failureReason)
            self.init(
                id: stableID,
                visualKind: .subagent,
                title: Self.localized("启动子智能体"),
                detail: failureReason ?? Self.subAgentDetail(from: tool.input),
                state: state,
                isSubAgent: true,
                subAgentPresentation: Self.subAgentPresentation(
                    input: tool.input,
                    outputAnalysis: outputAnalysis,
                    toolCallId: tool.toolCallId,
                    state: state
                ),
                tool: tool
            )
            return
        }

        if tool.toolName == "spawn_agent" || tool.toolName == "followup_task" {
            let failureReason = outputAnalysis.failureReason
            let state = Self.subAgentOrchestrationState(for: tool, outputAnalysis: outputAnalysis, failureReason: failureReason)
            self.init(
                id: stableID,
                visualKind: .subagent,
                title: Self.friendlyToolTitle(tool.toolName, executed: !tool.output.isEmpty),
                detail: failureReason ?? Self.subAgentDetail(from: tool.input),
                state: state,
                isSubAgent: true,
                subAgentPresentation: Self.subAgentPresentation(
                    input: tool.input,
                    outputAnalysis: outputAnalysis,
                    toolCallId: tool.toolCallId,
                    toolName: tool.toolName,
                    state: state
                ),
                tool: tool
            )
            return
        }

        if tool.toolName == "search_web" {
            let query = Self.searchQuery(from: tool.input)
            let executed = !tool.output.isEmpty
            let failureReason = outputAnalysis.failureReason
            self.init(
                id: stableID,
                visualKind: .search,
                title: Self.localized("搜索网页"),
                detail: executed ? (failureReason ?? Self.searchResultSummary(from: outputAnalysis)) : query.map {
                    IOSAppLocalization.formatted(
                        "关键词：%@",
                        defaultValue: "关键词：%@",
                        arguments: [$0]
                    )
                },
                state: Self.state(executed: executed, failureReason: failureReason)
            )
            return
        }

        if tool.toolName == "scrape_web" {
            let url = Self.scrapeURL(from: tool.input)
            let executed = !tool.output.isEmpty
            let failureReason = outputAnalysis.failureReason
            self.init(
                id: stableID,
                visualKind: .web,
                title: Self.localized("读取网页"),
                detail: executed ? (failureReason ?? Self.searchResultSummary(from: outputAnalysis)) : url.map {
                    IOSAppLocalization.formatted(
                        "链接：%@",
                        defaultValue: "链接：%@",
                        arguments: [$0]
                    )
                },
                state: Self.state(executed: executed, failureReason: failureReason)
            )
            return
        }

        if tool.toolName == "memory_tool" {
            let executed = !tool.output.isEmpty
            let failureReason = outputAnalysis.failureReason
            self.init(
                id: stableID,
                visualKind: .memory,
                title: Self.localized("更新核心记忆"),
                detail: failureReason,
                state: Self.state(executed: executed, failureReason: failureReason),
                personaMotionSlot: AmberPersonaMotionSlot.classifyTool(name: tool.toolName, input: tool.input)
            )
            return
        }

        if tool.toolName == "mcp_call" {
            let executed = !tool.output.isEmpty
            let failureReason = outputAnalysis.failureReason
            self.init(
                id: stableID,
                visualKind: .mcp,
                title: Self.localized("调用 MCP"),
                detail: failureReason ?? Self.mcpName(from: tool.input),
                state: Self.state(executed: executed, failureReason: failureReason)
            )
            return
        }

        if tool.toolName == "model_council_run" {
            let executed = !tool.output.isEmpty
            let failureReason = outputAnalysis.failureReason
            self.init(
                id: stableID,
                visualKind: .council,
                title: Self.localized("模型议会"),
                detail: failureReason,
                state: Self.state(executed: executed, failureReason: failureReason)
            )
            return
        }

        if tool.toolName == "generate_image" {
            let prompt = Self.imagePrompt(from: tool.input)
            let imageCount = tool.output.compactMap { $0 as? UIMessagePart.Image }.count
            let executed = !tool.output.isEmpty
            if executed && imageCount == 0 {
                self.init(
                    id: stableID,
                    visualKind: .image,
                    title: Self.localized("生成图片"),
                    detail: outputAnalysis.imageFailureReason
                        ?? Self.localized("没有返回图片"),
                    state: .failed
                )
                return
            }
            self.init(
                id: stableID,
                visualKind: .image,
                title: Self.localized("生成图片"),
                detail: executed
                    ? IOSAppLocalization.formatted(
                        "%ld 张图片",
                        defaultValue: "%ld 张图片",
                        arguments: [imageCount]
                    )
                    : prompt.map {
                        IOSAppLocalization.formatted(
                            "提示词：%@",
                            defaultValue: "提示词：%@",
                            arguments: [$0]
                        )
                    },
                state: executed ? .done : .active
            )
            return
        }

        if tool.toolName == "ish_handoff" {
            let executed = !tool.output.isEmpty
            let failed = executed && outputAnalysis.indicatesFailure
            self.init(
                id: stableID,
                visualKind: .terminal,
                title: Self.localized("iSH 交接"),
                detail: executed ? Self.ishHandoffResultSummary(from: outputAnalysis) : Self.ishHandoffInputSummary(from: tool.input),
                state: failed ? .failed : (executed ? .done : .active)
            )
            return
        }

        if tool.toolName == "ios_ish_execute" {
            let executed = !tool.output.isEmpty
            let object = outputAnalysis.firstJSONObject
            let status = object?["status"] as? String
            let failed = executed && outputAnalysis.indicatesFailure
            self.init(
                id: stableID,
                visualKind: .terminal,
                title: Self.localized("内置 iSH 执行"),
                detail: executed ? Self.ishExecuteResultSummary(from: outputAnalysis) : Self.ishHandoffInputSummary(from: tool.input),
                state: Self.terminalState(status: status, executed: executed, failed: failed)
            )
            return
        }

        if tool.toolName == "terminal_execute" {
            let executed = !tool.output.isEmpty
            let failed = executed && outputAnalysis.indicatesFailure
            let status = outputAnalysis.firstJSONObject?["status"] as? String
            self.init(
                id: stableID,
                visualKind: .terminal,
                title: Self.localized("Remote SSH 执行"),
                detail: executed ? Self.ishExecuteResultSummary(from: outputAnalysis) : Self.ishHandoffInputSummary(from: tool.input),
                state: Self.terminalState(status: status, executed: executed, failed: failed)
            )
            return
        }

        if tool.toolName == IOSAmberShellToolCatalog.executeToolName {
            let executed = !tool.output.isEmpty
            let failed = executed && outputAnalysis.indicatesFailure
            let status = outputAnalysis.firstJSONObject?["status"] as? String
            self.init(
                id: stableID,
                visualKind: .terminal,
                title: Self.localized("AmberShell 执行"),
                detail: executed ? Self.ishExecuteResultSummary(from: outputAnalysis) : Self.ishHandoffInputSummary(from: tool.input),
                state: Self.terminalState(status: status, executed: executed, failed: failed)
            )
            return
        }

        if IOSRemoteTerminalToolCatalog.jobToolNames.contains(tool.toolName) {
            let executed = !tool.output.isEmpty
            let object = outputAnalysis.firstJSONObject
            let status = object?["status"] as? String
            let failed = executed && outputAnalysis.indicatesFailure
            let action: String
            switch tool.toolName {
            case IOSRemoteTerminalToolCatalog.jobStartToolName:
                action = Self.localized("启动终端作业")
            case IOSRemoteTerminalToolCatalog.jobStopToolName:
                action = Self.localized("停止终端作业")
            case IOSRemoteTerminalToolCatalog.jobWaitToolName:
                action = Self.localized("等待终端作业")
            default:
                action = Self.localized("读取终端作业")
            }
            self.init(
                id: stableID,
                visualKind: .terminal,
                title: action,
                detail: executed ? Self.ishExecuteResultSummary(from: outputAnalysis) : Self.ishHandoffInputSummary(from: tool.input),
                state: Self.terminalState(status: status, executed: executed, failed: failed)
            )
            return
        }

        if tool.toolName.hasPrefix("wm_") {
            let executed = !tool.output.isEmpty
            let failureReason = outputAnalysis.failureReason
                .map(IOSWebMountRedactor.redactedText)
            let uncertainReason = Self.webMountUncertainReason(from: outputAnalysis)
            self.init(
                id: stableID,
                visualKind: kind,
                // 浏览器胶囊只承载稳定动作名，执行状态由尾部图标表达。参数和目标
                // 已在可点击详情面板中完整展示；不再用透明长标题换取生命周期稳定，
                // 从而同时做到短标题自适应和 toolCallStarted → result 零宽度抖动。
                title: Self.webMountActionTitle(for: tool.toolName),
                detail: executed
                    ? (failureReason ?? uncertainReason ?? Self.webMountResultSummary(from: outputAnalysis))
                    : Self.webMountInputSummary(for: tool.toolName, from: tool.input),
                state: Self.state(executed: executed, failureReason: failureReason)
            )
            return
        }

        if IOSWorkspaceToolCatalog.supportedToolNames.contains(tool.toolName) {
            let executed = !tool.output.isEmpty
            let failureReason = outputAnalysis.failureReason
            self.init(
                id: stableID,
                visualKind: kind,
                title: Self.workspaceActionTitle(for: tool.toolName),
                detail: executed ? (failureReason ?? Self.workspaceResultSummary(from: outputAnalysis)) : Self.workspaceInputSummary(from: tool.input),
                state: Self.state(executed: executed, failureReason: failureReason)
            )
            return
        }

        let executed = !tool.output.isEmpty
        let failureReason = outputAnalysis.failureReason
        if tool.toolName == VoiceSendToChatRequest.name {
            let sent = ChatVoiceCallMetadata.sentMessageID(for: tool) != nil
            self.init(id: stableID, visualKind: kind,
                      title: Self.localized(!executed ? "发送内容到对话" : sent ? "已发到对话" : "未能发到对话"),
                      detail: failureReason, state: !executed ? .active : sent ? .done : .failed)
            return
        }
        let detailInput: String?
        if IOSProviderConfigToolCatalog.toolNames.contains(tool.toolName) {
            // Never surface raw api_key material on the tool capsule.
            detailInput = tool.input.isEmpty
                ? nil
                : IOSProviderConfigToolCatalog.redactedApprovalPreview(argumentsJSON: tool.input)
        } else if IOSSSHProfileToolCatalog.contains(tool.toolName) {
            // Never surface a password or private key on the tool capsule.
            detailInput = tool.input.isEmpty
                ? nil
                : ChatToolCallParsing.truncatedMcpArguments(
                    ChatToolCallParsing.jsonObject(
                        IOSSSHProfileToolCatalog.redactedArgumentsJSON(tool.input)
                    ) ?? [:]
                )
        } else if IOSSSHKeyToolCatalog.contains(tool.toolName) {
            // Never surface a private key or passphrase on the tool capsule.
            detailInput = tool.input.isEmpty
                ? nil
                : ChatToolCallParsing.truncatedMcpArguments(
                    ChatToolCallParsing.jsonObject(
                        IOSSSHKeyToolCatalog.redactedArgumentsJSON(tool.input)
                    ) ?? [:]
                )
        } else {
            detailInput = tool.input.isEmpty ? nil : tool.input
        }
        let hidesVoiceToolDetail = tool.toolName == VoiceCallTool.name
            || tool.toolName == VoiceCompanionRequest.name
            || tool.toolName == VoiceCompanionRequest.statusToolName
        self.init(
            id: stableID,
            visualKind: kind,
            title: tool.toolName == VoiceCallTool.name
                ? Self.localized(VoiceCallTool.title(for: tool.input))
                : Self.friendlyToolTitle(tool.toolName, executed: executed),
            detail: failureReason ?? (hidesVoiceToolDetail ? nil : detailInput),
            state: Self.state(executed: executed, failureReason: failureReason)
        )
    }

    private static func localized(_ key: String) -> String {
        IOSAppLocalization.string(key, defaultValue: key)
    }

    private static func state(executed: Bool, failureReason: String?) -> ChatToolStepState {
        guard executed else { return .active }
        return failureReason == nil ? .done : .failed
    }

    private static func subAgentOrchestrationState(
        for tool: UIMessagePart.Tool,
        outputAnalysis: ChatToolOutputAnalysis,
        failureReason: String?
    ) -> ChatToolStepState {
        guard !tool.output.isEmpty else { return .active }
        if failureReason != nil { return .failed }
        switch (outputAnalysis.firstJSONObject?["status"] as? String)?.lowercased() {
        case "started", "queued", "waiting", "pending":
            return .done
        case "cancelled", "canceled", "interrupted":
            return .cancelled
        default:
            return .done
        }
    }

    private static func stableID(for tool: UIMessagePart.Tool) -> String {
        let callID = tool.toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !callID.isEmpty { return callID }
        let fallbackInput = tool.input.replacingOccurrences(of: "\n", with: " ")
        return "\(tool.toolName):\(String(fallbackInput.prefix(80)))"
    }

    private static let knownToolTitleKeys: [String: String] = [
        "phone_return_to_amber": "返回任务对话",
        "phone_clipboard": "读取剪贴板",
        "wake_schedule": "安排任务续跑",
        "wake_list": "查看续跑任务",
        "wake_cancel": "取消续跑任务",
        "shortcut_compose": "编写快捷指令流程",
        "phone_system": "查看系统界面",
        "phone_status": "查看手机状态",
        "phone_control_preflight": "检查手机控制就绪度",
        "phone_apps": "查看手机应用",
        "phone_add_app": "添加控制应用",
        "phone_launch_app": "打开应用",
        "phone_observe": "观察手机界面",
        "phone_act": "操作手机",
        "phone_run_goal": "执行手机目标",
        "phone_run_flow": "执行手机流程",
        "phone_scroll_until": "滚动查找目标",
        "phone_collect_list": "采集手机列表",
        "phone_stop": "停止手机控制",
        "spawn_agent": "创建子代理",
        "followup_task": "追加子代理任务",
        "send_message": "发送会话消息",
        "list_agents": "查看子代理列表",
        "interrupt_agent": "停止子代理",
        "wait_agent": "等待会话消息",
        "file_read_selected": "读取选中文件",
        "skills_list": "列出技能",
        "use_skill": "加载技能",
        "skill_validate": "校验技能",
        "skill_import": "导入技能",
        "soul_import": "更新核心指令",
        "agent_soul_get": "查看角色设定",
        "agent_soul_update": "更新角色设定",
        BotCollaborationToolCatalog.createToolName: "创建专职 Bot",
        BotCollaborationToolCatalog.listToolName: "查看专职 Bot",
        BotCollaborationToolCatalog.sendMessageToolName: "Bot 协作传话",
        IOSMessageReactionToolCatalog.toolName: "贴表情回应",
        IOSQuoteReply.name: "引用回复",
        VoiceMessageTool.name: "录一段话给你…",
        VoiceCallTool.name: "语音通话",
        VoiceCompanionRequest.name: "调整语音陪伴",
        VoiceCompanionRequest.statusToolName: "查看陪伴状态",
        PageReading.name: "读网页", IOSWatchVideo.name: "看视频",
        CurrentLocationTool.name: "获取当前位置",
        IOSCurrentTimeToolCatalog.toolName: "获取当前时间",
        IOSCurrentTimeToolCatalog.aliasToolName: "获取当前时间",
        PersonalTodoToolCatalog.addToolName: "记录待办",
        PersonalTodoToolCatalog.completeToolName: "更新待办状态",
        PersonalTodoToolCatalog.listToolName: "查看待办列表",
        CloudStorylineTool.name: "云端跟进",
        LeaveNoteToolCatalog.toolName: "留一条便签",
        IOSShortcutRunnerToolCatalog.toolName: "运行快捷指令",
        IOSRelayToolCatalog.deviceListToolName: "查看已配对设备",
        IOSRelayToolCatalog.sendToDeviceToolName: "发消息给其他设备",
        IOSRelayToolCatalog.deviceCallToolName: "调用其他设备能力",
        IOSRelayToolCatalog.deviceScreenSnapshotToolName: "查看其他设备屏幕",
        IOSRelayToolCatalog.deviceScreenRecordToolName: "录制其他设备屏幕",
        IOSRelayToolCatalog.deviceSendFileToolName: "发送文件到其他设备",
        IOSRelayToolCatalog.handoffToDeviceToolName: "接力对话到其他设备",
        IOSRelayToolCatalog.delegateToToolName: "委派其他终端执行",
        IOSRelayToolCatalog.sendToolName: "发送到其他设备",
        IOSRelayToolCatalog.listToolName: "查看跨端接力收件箱",
        IOSRelayToolCatalog.receiveToolName: "接收跨端接力内容",
        "skill_enable": "启用技能",
        "skill_disable": "禁用技能",
        "mcp_list": "列出 MCP",
        "mcp_test": "测试 MCP",
        "mcp_import_from_skill": "从技能导入 MCP",
        "recipes_list": "列出 Recipes",
        "recipe_validate": "校验 Recipe",
        "recipe_import": "导入 Recipe",
        "recipe_enable": "启用 Recipe",
        "recipe_disable": "停用 Recipe",
        "recipe_delete": "删除 Recipe",
        "plugins_list": "列出插件",
        "plugin_read": "读取插件源码",
        "plugin_trigger_control": "管理插件触发器",
        "plugin_sdk": "查看工具开发说明",
        "plugin_test": "试运行插件",
        "plugin_validate": "校验插件",
        "plugin_import": "导入插件",
        "plugin_enable": "启用插件",
        "plugin_disable": "停用插件",
        "plugin_delete": "删除插件",
        "permissions_status": "查看权限状态",
        "runtime_status": "查看运行时状态",
        "tool_search": "查找工具",
        "tools_list": "列出可用工具",
        "history_search": "检索历史原文",
        "history_fetch": "读取历史原文",
        "episode_recall": "调阅归档话题",
        "subagent_report": "子智能体汇报",
        "terminal_execute": "Remote SSH 执行",
        "ios_shell_execute": "AmberShell 执行",
        "ish_handoff": "iSH 交接",
        "health_summary_read": "读取健康摘要",
        "weather_read": "读取天气",
        "calendar_events_list": "查看日历事件",
        "calendar_event_create": "新建日历事件",
        "calendar_event_update": "更新日历事件",
        "calendar_event_delete": "删除日历事件",
        "reminders_list": "查看提醒事项",
        "reminder_create": "新建提醒事项",
        "reminder_update": "更新提醒事项",
        "reminder_delete": "删除提醒事项",
        "reminder_complete": "完成提醒事项",
        "notification_schedule": "安排本地通知",
        "notification_cancel": "取消本地通知",
        "workout_plan_preview": "预览健身计划",
        "workout_schedule": "安排健身计划",
        "workouts_scheduled_list": "查看已安排训练",
        "workout_scheduled_remove": "移除健身计划",
        "mcp_manage": "管理 MCP 配置",
        "app_config": "调整应用设置",
        "composer_draft": "填写输入框",
        "provider_config_status": "查看模型配置",
        "provider_config_apply": "应用提供商配置",
        "provider_refresh_models": "刷新模型列表",
        "settings_set_model_slot": "设置默认模型",
        "theme_pack_status": "查看主题",
        "theme_pack_import": "试穿主题",
        IOSSSHProfileToolCatalog.listToolName: "查看 SSH Profile",
        IOSSSHProfileToolCatalog.createToolName: "新建 SSH Profile",
        IOSSSHProfileToolCatalog.updateToolName: "修改 SSH Profile",
        IOSSSHProfileToolCatalog.deleteToolName: "删除 SSH Profile",
        IOSSSHKeyToolCatalog.listToolName: "查看 SSH 密钥",
        IOSSSHKeyToolCatalog.generateToolName: "生成 SSH 密钥",
        IOSSSHKeyToolCatalog.importToolName: "导入 SSH 密钥",
        IOSSSHKeyToolCatalog.deleteToolName: "删除 SSH 密钥",
    ]

    /// 未单独映射的工具:给一个友好中文标签,不显示裸工具名。状态由胶囊上的对勾/转圈表示,不再加文字。
    static func friendlyToolTitle(_ name: String, executed: Bool) -> String {
        if name == VoiceSendToChatRequest.name {
            return Self.localized("发送内容到对话")
        }
        if let title = IOSNearbyTools.titles[name] { return title }
        if let key = knownToolTitleKeys[name] {
            return Self.localized(key)
        }
        // 动态工具名同样受列宽预算约束，完整名在详情 sheet。
        if name.hasPrefix("mcp__") {
            return "MCP " + widthCappedPrefix(name.replacingOccurrences(of: "mcp__", with: ""), units: 32)
        }
        return name.isEmpty
            ? Self.localized("工具调用")
            : IOSAppLocalization.formatted(
                "调用 %@",
                defaultValue: "调用 %@",
                arguments: [widthCappedPrefix(name, units: 32)]
            )
    }

    /// Built once when the real tool starts, never inferred from a planned stage.
    static func activeProgressTitle(toolName: String, input: String) -> String? {
        let raw: String?
        let verb: String
        switch toolName {
        case PageReading.name: return "在读这篇内容…"
        case IOSWatchVideo.name: return IOSWatchVideo.Stage(rawValue: input)?.rawValue ?? IOSWatchVideo.Stage.subtitles.rawValue
        case "lan_discover": return "正在找局域网里的设备"
        case "lan_request": return "正在访问局域网设备"
        case "lan_socket": return "正在给设备发指令"
        case "ble_scan": return "正在找附近的蓝牙设备"
        case "ble_inspect": return "正在看蓝牙设备的信息"
        case "ble_write": return "正在给蓝牙设备发指令"
        case "mcp_manage": return "正在更新 MCP 配置"
        case "app_config": return "正在调整应用设置"
        case "composer_draft": return "正在填写输入框"
        case "agent_soul_get":
            return Self.localized("正在查看角色设定")
        case "agent_soul_update":
            return Self.localized("正在更新角色设定")
        case BotCollaborationToolCatalog.createToolName:
            return Self.localized("正在创建专职 Bot")
        case BotCollaborationToolCatalog.listToolName:
            return Self.localized("正在查看专职 Bot")
        case BotCollaborationToolCatalog.sendMessageToolName:
            return Self.localized("正在向专职 Bot 传话")
        case IOSQuoteReply.name:
            return Self.localized("正在引用回复")
        case IOSMessageReactionToolCatalog.toolName:
            return Self.localized("正在贴表情回应")
        case VoiceMessageTool.name: return "录一段话给你…"
        case VoiceCallTool.name:
            return Self.localized("正在" + VoiceCallTool.title(for: input))
        case VoiceSendToChatRequest.name:
            return Self.localized("正在发送内容到对话")
        case VoiceCompanionRequest.name:
            return Self.localized("正在调整语音陪伴")
        case VoiceCompanionRequest.statusToolName:
            return Self.localized("正在查看陪伴状态")
        case IOSCurrentTimeToolCatalog.toolName, IOSCurrentTimeToolCatalog.aliasToolName:
            return Self.localized("正在获取当前时间")
        case PersonalTodoToolCatalog.addToolName:
            return Self.localized("正在记录待办")
        case PersonalTodoToolCatalog.completeToolName:
            return Self.localized("正在更新待办状态")
        case PersonalTodoToolCatalog.listToolName:
            return Self.localized("正在查看待办列表")
        case CloudStorylineTool.name:
            switch subAgentArgs(from: input)?["action"] as? String {
            case "watch": return "在交给云端持续盯着"
            case "stop": return "在帮你停掉这条跟进"
            case "mute": return "在帮你静音这条跟进"
            default: return "在看云端跟进列表"
            }
        case LeaveNoteToolCatalog.toolName:
            return Self.localized("正在写便签")
        case IOSShortcutRunnerToolCatalog.toolName:
            return Self.localized("正在运行快捷指令")
        case IOSRelayToolCatalog.deviceListToolName,
             IOSRelayToolCatalog.sendToDeviceToolName,
             IOSRelayToolCatalog.deviceCallToolName,
             IOSRelayToolCatalog.deviceScreenSnapshotToolName,
             IOSRelayToolCatalog.deviceScreenRecordToolName,
             IOSRelayToolCatalog.deviceSendFileToolName,
             IOSRelayToolCatalog.handoffToDeviceToolName,
             IOSRelayToolCatalog.delegateToToolName,
             IOSRelayToolCatalog.sendToolName,
             IOSRelayToolCatalog.listToolName,
             IOSRelayToolCatalog.receiveToolName:
            return crossDeviceActiveProgressTitle(toolName: toolName, input: input)
        case "search_web":
            raw = searchQuery(from: input)
            verb = "正在查找"
        case "scrape_web":
            raw = scrapeURL(from: input)
            verb = "正在读取"
        case "spawn_agent", "subagent_dispatch":
            raw = subAgentDetail(from: input)
            verb = "正在安排"
        default:
            return nil
        }
        guard let raw else { return nil }
        let redacted = IOSContextCompactionFidelity.redactCredentials(String(raw.prefix(512)))
        let compact = redacted.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        guard !compact.isEmpty else { return nil }
        return "\(verb)「\(String(compact.prefix(22)))」"
    }

    /// Spec §5.1 unified single-line natural progress phrases for cross-device tools.
    static func crossDeviceActiveProgressTitle(
        toolName: String,
        input: String,
        solePeerName: String? = nil,
        resolveDeviceName: (String) -> String? = { _ in nil }
    ) -> String? {
        let args = subAgentArgs(from: input) ?? [:]
        func optString(_ keys: String...) -> String? {
            for key in keys {
                if let raw = args[key] as? String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            return nil
        }
        func platformLabel(_ raw: String?) -> String? {
            switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "mac", "macos", "osx", "darwin": return "Mac"
            case "ios", "iphone": return "iPhone"
            case "ipad": return "iPad"
            case "android": return "Android 设备"
            case "harmony", "harmonyos", "ohos": return "鸿蒙设备"
            case "cloud": return "云端"
            default: return nil
            }
        }
        let explicitDeviceId = optString("deviceId", "targetDeviceId", "target_device_id")
        let resolvedDevice: String = {
            if let explicitDeviceId, let name = resolveDeviceName(explicitDeviceId)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                return name
            }
            if let explicitName = optString("deviceName", "targetDeviceName") {
                return explicitName
            }
            if let plat = platformLabel(optString("targetPlatform", "target_platform", "platform")) {
                return plat
            }
            return "另一台设备"
        }()

        switch toolName {
        case IOSRelayToolCatalog.deviceListToolName:
            return Self.localized("正在查看在线设备…")
        case IOSRelayToolCatalog.sendToDeviceToolName:
            let target = explicitDeviceId == nil ? (solePeerName ?? resolvedDevice) : resolvedDevice
            return "正在发给 \(target)…"
        case IOSRelayToolCatalog.deviceCallToolName:
            let subTool = (optString("tool") ?? "").lowercased()
            switch subTool {
            case "screen.snapshot", "android_virtual_screen_screenshot", "virtual_screen.screenshot", "screen_screenshot":
                return "正在看 \(resolvedDevice) 的屏幕…"
            case "screen.record":
                return "正在录制 \(resolvedDevice) 的屏幕…"
            case "mac_run_task":
                let dev = explicitDeviceId == nil ? "Mac" : resolvedDevice
                return "在 \(dev) 上处理任务…"
            case "mac_open_url", "open_url":
                return "在 \(resolvedDevice) 上打开链接…"
            case "android_virtual_screen_run":
                return "在 \(resolvedDevice) 上操控应用…"
            case let s where s.contains("file") || s.contains("open_path") || s.contains("workspace"):
                return "在 \(resolvedDevice) 上处理文件…"
            default:
                return "正在 \(resolvedDevice) 上执行操作…"
            }
        case IOSRelayToolCatalog.delegateToToolName:
            switch (optString("target") ?? "").lowercased() {
            case "mac": return Self.localized("交给 Mac 处理中…")
            case "cloud": return Self.localized("交给云端处理中…")
            default: return Self.localized("交给另一台设备处理中…")
            }
        case IOSRelayToolCatalog.deviceScreenSnapshotToolName:
            if explicitDeviceId != nil {
                return "正在看 \(resolvedDevice) 的屏幕…"
            }
            return Self.localized("正在查看虚拟屏…")
        case IOSRelayToolCatalog.deviceScreenRecordToolName:
            return "正在录制 \(resolvedDevice) 的屏幕…"
        case IOSRelayToolCatalog.deviceSendFileToolName:
            return "正在把文件发给 \(resolvedDevice)…"
        case IOSRelayToolCatalog.handoffToDeviceToolName:
            if (optString("kind") ?? "").lowercased() == "return_result" {
                return "正在把结果带回 \(resolvedDevice)…"
            }
            return "正在接力到 \(resolvedDevice)…"
        case IOSRelayToolCatalog.sendToolName:
            return "正在把内容发给 \(resolvedDevice)…"
        case IOSRelayToolCatalog.listToolName:
            return Self.localized("正在查看跨端收件箱…")
        case IOSRelayToolCatalog.receiveToolName:
            return Self.localized("正在接收跨端内容…")
        default:
            return nil
        }
    }

    static func runningActivityTitle(_ baseTitle: String) -> String {
        let trimmed = baseTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Self.localized("正在执行工具") }
        if trimmed.hasPrefix("正在") || trimmed.hasPrefix("等待") {
            return trimmed
        }
        if trimmed.hasPrefix("调用 ") && trimmed.contains("_") {
            return Self.localized("正在执行工具")
        }
        let nonVerbPrefixes = ["MCP ", "iSH ", "Remote ", "AmberShell ", "内置 "]
        if nonVerbPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
            return trimmed
        }
        return "正在\(trimmed)"
    }

    private static func scrapeURL(from input: String) -> String? {
        guard let args = subAgentArgs(from: input) else {
            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(48))
        }
        for key in ["url", "link", "target"] {
            if let value = args[key] as? String, !value.trimmingCharacters(in: .whitespaces).isEmpty {
                return Self.shortURL(value)
            }
        }
        if let urls = args["urls"] as? [Any], let first = urls.first as? String {
            return Self.shortURL(first)
        }
        return nil
    }

    /// 取域名 + 路径首段,去掉协议与 query,胶囊里更易读。
    private static func shortURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let comps = URLComponents(string: trimmed), let host = comps.host {
            let firstPath = comps.path.split(separator: "/").first.map { "/\($0)" } ?? ""
            return host + firstPath
        }
        return String(trimmed.prefix(48))
    }

    private static func mcpName(from input: String) -> String? {
        guard let args = subAgentArgs(from: input) else { return nil }
        for key in ["tool", "tool_name", "name", "server"] {
            if let value = args[key] as? String, !value.trimmingCharacters(in: .whitespaces).isEmpty {
                return value
            }
        }
        return nil
    }

    private static func subAgentArgs(from input: String) -> [String: Any]? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func subAgentRole(from input: String) -> String? {
        let args = subAgentArgs(from: input)
        let role = (args?["role_id"] as? String)
            ?? (args?["subagent_id"] as? String)
            ?? (args?["role"] as? String)
        guard let role, !role.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return role
    }

    static func subAgentTask(from input: String) -> String? {
        guard let args = subAgentArgs(from: input) else {
            // 解析失败(含流式未完成的截断 JSON):是 JSON 形态就不回退原始串,避免把 `{"objective"...`
            // 塞进胶囊标题;纯文本任务才原样用。
            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed.isEmpty || trimmed.hasPrefix("{") || trimmed.hasPrefix("[")) ? nil : trimmed
        }
        // 顶层字符串键
        for key in ["task", "prompt", "instruction", "objective", "input", "query", "message"] {
            if let value = args[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        // 嵌套 task.objective 结构
        if let task = args["task"] as? [String: Any] {
            for key in ["objective", "prompt", "instruction"] {
                if let value = task[key] as? String,
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    static func subAgentPresentation(
        input: String,
        output: [UIMessagePart],
        toolCallId: String,
        toolName: String = "subagent_dispatch",
        state: ChatToolStepState
    ) -> ChatSubAgentCapsulePresentation {
        subAgentPresentation(
            input: input,
            outputAnalysis: ChatToolOutputFormatter.analysis(for: output),
            toolCallId: toolCallId,
            toolName: toolName,
            state: state
        )
    }

    private static func subAgentPresentation(
        input: String,
        outputAnalysis: ChatToolOutputAnalysis,
        toolCallId: String,
        toolName: String = "subagent_dispatch",
        state: ChatToolStepState
    ) -> ChatSubAgentCapsulePresentation {
        let args = subAgentArgs(from: input) ?? [:]
        let result = outputAnalysis.firstJSONObject ?? [:]
        let value: ([String: Any], [String]) -> String? = { object, keys in
            keys.lazy.compactMap { object[$0] as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
        }
        let inputRoleID = value(args, ["role_id", "subagent_id", "id", "role"])
        let resultRoleID = value(result, ["role_id", "subagent_id", "id", "role"])
        let taskName = value(result, ["task_name"]) ?? value(args, ["task_name"])
        let inputPath = value(args, ["agent_path"])
        let resultPath = value(result, ["agent_path"])
        let targetPath = value(args, ["target"])
        let pathName = (inputPath ?? resultPath ?? targetPath).flatMap(Self.subAgentPathName)
        let explicitName = value(args, ["custom_role_name", "role_name", "name", "agent_name"])
            ?? value(result, ["custom_role_name", "role_name", "name", "agent_name"])
            ?? (toolName == "spawn_agent" ? taskName : nil)
            ?? (toolName == "followup_task" ? pathName : nil)
        let roleID = inputRoleID ?? resultRoleID
            ?? (toolName.contains("subagent_dispatch") && explicitName == nil && args["custom_role_prompt"] == nil
                ? "explorer"
                : nil)
        let displayName = subAgentDisplayName(explicitName: explicitName, roleID: roleID)
        let threadID = value(result, ["child_thread_id", "recipient_thread_id"])
            ?? value(args, ["child_thread_id", "recipient_thread_id"])
        let reference = value(args, ["agent_path", "child_thread_id", "recipient_thread_id", "target", "task_name"])
            ?? value(result, ["agent_path", "child_thread_id", "recipient_thread_id", "target", "task_name"])
        let task = subAgentTask(from: input)
        let identity = subAgentAvatarIdentity(
            roleID: roleID,
            explicitName: explicitName,
            displayName: displayName,
            toolCallId: toolCallId,
            reference: reference,
            task: task
        )
        let work = value(args, ["work", "activity", "stage", "phase", "status_text", "summary", "custom_role_lens", "message"])
            ?? value(result, ["work", "activity", "stage", "phase", "status_text"])
            ?? task
            ?? value(result, ["summary", "message"])
        let status = subAgentStatus(toolName: toolName, result: result, fallback: state.accessibilityTitle)
        let rawResultStatus = value(result, ["status"])?.lowercased()
        let acceptedStatuses: Set<String> = [
            "started", "queued", "waiting", "pending", "completed", "complete", "done"
        ]
        let hasAcceptedReceipt = (toolName == "spawn_agent" || toolName == "followup_task")
            && (result["ok"] as? Bool) == true
            && (rawResultStatus.map { acceptedStatuses.contains($0) } ?? false)

        return ChatSubAgentCapsulePresentation(
            identity: identity,
            displayName: displayName,
            status: status,
            workSummary: compactSubAgentWork(work, status: status),
            threadID: threadID,
            hasAcceptedReceipt: hasAcceptedReceipt,
            nickname: value(result, ["nickname", "pixel_nickname"])
        )
    }

    private static func subAgentStatus(toolName: String, result: [String: Any], fallback: String) -> String {
        guard toolName == "spawn_agent" || toolName == "followup_task",
              let raw = (result["status"] as? String)?.lowercased() else {
            return fallback
        }
        switch raw {
        case "started": return Self.localized("已启动")
        case "queued": return Self.localized("已排队")
        case "waiting", "pending": return Self.localized("等待中")
        case "interrupted": return Self.localized("已中断")
        case "cancelled", "canceled": return Self.localized("已取消")
        case "completed", "complete", "done": return Self.localized("已完成")
        case "failed", "failure", "error": return Self.localized("执行失败")
        default: return fallback
        }
    }

    private static func subAgentPathName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("/") || trimmed.hasPrefix("@") else { return nil }
        let component = trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
        let name = component?.trimmingCharacters(in: CharacterSet(charactersIn: "@")) ?? ""
        return name.isEmpty ? nil : name
    }

    private static func subAgentDisplayName(explicitName: String?, roleID: String?) -> String {
        if let explicitName {
            let cleaned = explicitName
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            if !cleaned.isEmpty { return widthCappedPrefix(cleaned, units: 12) }
        }

        let normalizedRole = roleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let builtInNames: [String: String] = [
            "explorer": "探索者",
            "historian": "历史学家",
            "oracle": "预言家",
            "designer": "设计师",
            "writer": "写作者",
            "fixer": "执行者",
            "browser": "浏览器"
        ]
        if let normalizedRole, let key = builtInNames[normalizedRole] {
            return Self.localized(key)
        }
        if let roleID, !roleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let readable = roleID.replacingOccurrences(of: "_", with: " ")
            return widthCappedPrefix(readable, units: 12)
        }
        return Self.localized("子代理")
    }

    private static func subAgentAvatarIdentity(
        roleID: String?,
        explicitName: String?,
        displayName: String,
        toolCallId: String,
        reference: String?,
        task: String?
    ) -> String {
        if let roleID = roleID?.trimmingCharacters(in: .whitespacesAndNewlines), !roleID.isEmpty {
            // Built-in role identities are shared across calls. Dynamic role
            // ids stay distinct from the built-in namespace.
            return "role:\(roleID.lowercased())"
        }
        if let explicitName = explicitName?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitName.isEmpty {
            return "dynamic:\(explicitName.lowercased())"
        }
        if let reference = reference?.trimmingCharacters(in: .whitespacesAndNewlines), !reference.isEmpty {
            return "reference:\(reference.lowercased())"
        }
        if !toolCallId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "call:\(toolCallId)"
        }
        return "dynamic:\(displayName)|\(task ?? "")"
    }

    private static func compactSubAgentWork(_ raw: String?, status: String) -> String? {
        guard let raw else { return nil }
        let singleLine = raw
            .replacingOccurrences(of: "\\n", with: " ")
            .replacingOccurrences(of: "\\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return nil }
        let firstClause = singleLine.split(
            whereSeparator: { "。！？!?；;，,\n".contains($0) }
        ).first.map(String.init) ?? singleLine
        let compact = shortSubAgentTask(firstClause)
        guard !compact.isEmpty, compact != status else { return nil }
        return compact
    }

    private static func shortSubAgentTask(_ raw: String) -> String {
        if raw.count <= 4, !raw.contains(where: { $0.isWhitespace }) { return raw }
        let lowercased = raw.lowercased()
        let rules: [([String], String)] = [
            (["搜索", "检索", "查找", "search"], "搜索资料"),
            (["修复", "bug", "fix"], "修复问题"),
            (["润色", "表达", "校对", "edit", "proofread"], "润色表达"),
            (["来源", "source"], "核对来源"),
            (["登录", "login"], "核对登录"),
            (["页面", "网页", "浏览", "web", "browser"], "检查网页"),
            (["整理", "总结", "归纳", "organize", "summary"], "整理内容"),
            (["代码", "编程", "code", "compile"], "检查代码")
        ]
        if let (_, label) = rules.first(where: { needles, _ in
            needles.contains(where: { lowercased.contains($0) })
        }) {
            return Self.localized(label)
        }
        if firstClauseHasAtMostSixCharacters(raw) {
            return raw
        }
        return Self.localized("处理任务")
    }

    private static func firstClauseHasAtMostSixCharacters(_ text: String) -> Bool {
        text.count <= 6 && !text.contains(where: { $0.isWhitespace })
    }

    private static func subAgentDetail(from input: String) -> String? {
        guard let task = subAgentTask(from: input) else { return nil }
        return String(task.replacingOccurrences(of: "\n", with: " ").prefix(80))
    }

    /// 按显示宽度预算截断（CJK 计 2、ASCII 计 1）：纯按 Character 数会让
    /// ASCII subject 过短（14 个英文字母 ≈ 98pt，远低于列宽预算，信息白白损失），
    /// CJK 与混合文本仍守在 361pt 列宽内。
    private static func widthCappedPrefix(_ text: String, units: Int) -> String {
        var used = 0
        var count = 0
        for character in text {
            used += character.isASCII ? 1 : 2
            if used > units { break }
            count += 1
        }
        return String(text.prefix(count))
    }

    private static func searchQuery(from input: String) -> String? {
        let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return nil }
        if let data = trimmedInput.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            guard let query = object["query"] as? String else { return nil }
            let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmedQuery.isEmpty ? nil : trimmedQuery
        }
        // 解析失败（含流式未完成的截断 JSON）：不要把 `{"query"...` 回退进标题，
        // 否则胶囊先被 JSON 撑宽、参数闭合后再缩回真实 query。
        if trimmedInput.hasPrefix("{") || trimmedInput.hasPrefix("[") {
            return nil
        }
        return trimmedInput
    }

    private static func imagePrompt(from input: String) -> String? {
        let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return nil }
        if let data = trimmedInput.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let prompt = object["prompt"] as? String {
            let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmedPrompt.isEmpty ? nil : String(trimmedPrompt.prefix(120))
        }
        return String(trimmedInput.prefix(120))
    }

    private static func searchResultSummary(from outputAnalysis: ChatToolOutputAnalysis) -> String? {
        let text = outputAnalysis.joinedText
        guard !text.isEmpty else { return Self.localized("已返回搜索结果") }
        let firstLine = text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init)
        return firstLine ?? Self.localized("已返回搜索结果")
    }

    /// 状态无关的浏览器动作名。进行中/完成/失败由尾部状态槽表达；保持标题本身
    /// 恒定后，胶囊可以按真实内容收缩，不需要任何隐藏宽度占位。
    private static func webMountActionTitle(for toolName: String) -> String {
        switch toolName {
        case "wm_open": Self.localized("打开网页")
        case "wm_tab_list": Self.localized("读取网页标签页")
        case "wm_tab_new": Self.localized("新建网页标签页")
        case "wm_tab_close": Self.localized("关闭网页标签页")
        case "wm_observe": Self.localized("观察网页")
        case "wm_extract": Self.localized("提取网页内容")
        case "wm_get": Self.localized("读取网页节点")
        case "wm_visual_snapshot": Self.localized("读取视觉快照")
        case "wm_screenshot": Self.localized("截取网页视口")
        case "wm_state": Self.localized("读取网页状态")
        case "wm_back": Self.localized("网页后退")
        case "wm_forward": Self.localized("网页前进")
        case "wm_clear_session": Self.localized("清理 WebMount Session")
        case "wm_site_add": Self.localized("添加 WebMount 站点")
        case "wm_site_remove": Self.localized("移除 WebMount 站点")
        case "wm_stations": Self.localized("读取 WebMount 站点")
        case "wm_click": Self.localized("点击网页元素")
        case "wm_tap": Self.localized("点击网页")
        case "wm_type": Self.localized("输入网页字段")
        case "wm_keys": Self.localized("发送网页按键")
        case "wm_scroll": Self.localized("滚动网页")
        case "wm_select": Self.localized("选择网页选项")
        case "wm_find": Self.localized("查找网页内容")
        case "wm_wait": Self.localized("等待网页条件")
        case "wm_act": Self.localized("执行网页动作批")
        case "wm_run_goal": Self.localized("执行网页目标")
        default: toolName
        }
    }

    private static func webMountInputSummary(for toolName: String, from input: String) -> String? {
        let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return nil }
        guard let data = trimmedInput.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let redacted = IOSWebMountRedactor.redactedJSONObject(object) as? [String: Any] else {
            return nil
        }

        let keys: [String]
        switch toolName {
        case "wm_site_add":
            keys = ["display_name", "name", "site_id", "homepage_url", "url"]
        case "wm_site_remove":
            keys = ["site_id", "display_name", "name"]
        case "wm_open", "wm_tab_new":
            keys = ["url", "homepage_url", "site_id"]
        case "wm_tab_close", "wm_clear_session":
            keys = ["session_id", "site_id"]
        case "wm_click", "wm_tap", "wm_type", "wm_keys", "wm_scroll", "wm_select", "wm_find", "wm_wait", "wm_get":
            // Never surface typed text, key sequences or select values in a chat capsule.
            keys = ["target", "selector", "ref", "condition", "kind", "attr_name"]
        default:
            keys = ["session_id", "site_id"]
        }

        for key in keys {
            guard let value = redacted[key] as? String else { continue }
            let safeValue: String
            if key == "url" || key == "homepage_url" {
                safeValue = IOSWebMountRedactor.redactedURL(value) ?? "[redacted-url]"
            } else {
                safeValue = IOSWebMountRedactor.redactedText(value)
            }
            let trimmed = safeValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return String(trimmed.prefix(80)) }
        }
        return nil
    }

    private static func ishHandoffInputSummary(from input: String) -> String? {
        guard let args = subAgentArgs(from: input) else {
            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(80))
        }
        if let filename = args["filename"] as? String, !filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return filename
        }
        if let purpose = args["purpose"] as? String, !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return purpose
        }
        if let command = args["command"] as? String, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(command.prefix(80))
        }
        if let script = args["script"] as? String, !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(script.prefix(80))
        }
        return nil
    }

    /// S5 (`IOSToolLoopGuard.proceedAndRemind`) appends a *separate* plain-text
    /// reminder Text part after the tool's real JSON output (see
    /// `appendingToolLoopReminder`), so joining every Text part with "\n" and
    /// parsing the combined string as one JSON object breaks the moment a
    /// reminder is present — the tool's own JSON is still valid on its own,
    /// but "json\nreminder sentence" as a whole is not, so every summary/
    /// failure-detection helper built on that join-then-parse pattern silently
    /// stopped recognizing a valid result (or a failure) once a reminder was
    /// attached. Parse each Text part independently instead and take the
    /// first one that decodes as a JSON object — behavior is unchanged for
    /// the common single-JSON-part case, and robust to "JSON + appended text".
    static func firstJSONObject(in parts: [UIMessagePart]) -> [String: Any]? {
        ChatToolOutputFormatter.analysis(for: parts).firstJSONObject
    }

    private static func ishHandoffResultSummary(from outputAnalysis: ChatToolOutputAnalysis) -> String? {
        guard let object = outputAnalysis.firstJSONObject else { return nil }
        if let ok = object["ok"] as? Bool, !ok {
            return (object["error"] as? String) ?? (object["reason"] as? String) ?? Self.localized("交接失败")
        }
        let copied = (object["copied_to_clipboard"] as? Bool) == true
            ? Self.localized("已复制")
            : Self.localized("未复制")
        let file = object["script_file_name"] as? String ?? "script.sh"
        return IOSAppLocalization.formatted(
            "%@ · %@ · 无输出回传",
            defaultValue: "%@ · %@ · 无输出回传",
            arguments: [copied, file]
        )
    }

    private static func ishExecuteResultSummary(from outputAnalysis: ChatToolOutputAnalysis) -> String? {
        guard let object = outputAnalysis.firstJSONObject else { return nil }
        let status = (object["status"] as? String)?.lowercased()
        switch status {
        case IOSTerminalJobStatus.cancelled.rawValue:
            return Self.localized("已取消")
        case IOSTerminalJobStatus.timedOut.rawValue:
            return Self.localized("已超时")
        case IOSTerminalJobStatus.interrupted.rawValue:
            return Self.localized("已中断")
        default:
            break
        }
        if let ok = object["ok"] as? Bool, !ok {
            return (object["error"] as? String)?.nilIfBlank
                ?? (object["stderr"] as? String)?.nilIfBlank
                ?? Self.localized("执行失败")
        }
        let stdout = (object["stdout"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let stderr = (object["stderr"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if status == "queued" || status == IOSTerminalJobStatus.running.rawValue {
            if let stdout, !stdout.isEmpty {
                return IOSAppLocalization.formatted(
                    "运行中 · %@",
                    defaultValue: "运行中 · %@",
                    arguments: [String(stdout.prefix(80))]
                )
            }
            if let stderr, !stderr.isEmpty {
                return IOSAppLocalization.formatted(
                    "运行中 · stderr: %@",
                    defaultValue: "运行中 · stderr: %@",
                    arguments: [String(stderr.prefix(80))]
                )
            }
            return Self.localized("运行中")
        }
        let exitCode = object["exit_code"] as? Int
        if let stdout, !stdout.isEmpty {
            return exitCode.map {
                IOSAppLocalization.formatted(
                    "exit %ld · %@",
                    defaultValue: "exit %ld · %@",
                    arguments: [$0, String(stdout.prefix(80))]
                )
            }
                ?? String(stdout.prefix(80))
        }
        if let stderr, !stderr.isEmpty {
            return exitCode.map {
                IOSAppLocalization.formatted(
                    "exit %ld · stderr: %@",
                    defaultValue: "exit %ld · stderr: %@",
                    arguments: [$0, String(stderr.prefix(80))]
                )
            }
                ?? IOSAppLocalization.formatted(
                    "stderr: %@",
                    defaultValue: "stderr: %@",
                    arguments: [String(stderr.prefix(80))]
                )
        }
        return exitCode.map {
            IOSAppLocalization.formatted(
                "exit %ld · 无输出",
                defaultValue: "exit %ld · 无输出",
                arguments: [$0]
            )
        }
            ?? (status == IOSTerminalJobStatus.completed.rawValue
                ? Self.localized("已完成 · 无输出")
                : Self.localized("无输出"))
    }

    private static func terminalState(status: String?, executed: Bool, failed: Bool) -> ChatToolStepState {
        switch status?.lowercased() {
        case "queued", IOSTerminalJobStatus.running.rawValue:
            return .active
        case IOSTerminalJobStatus.completed.rawValue:
            return .done
        case IOSTerminalJobStatus.cancelled.rawValue:
            return .cancelled
        case IOSTerminalJobStatus.failed.rawValue,
             IOSTerminalJobStatus.timedOut.rawValue,
             IOSTerminalJobStatus.interrupted.rawValue:
            return .failed
        default:
            return failed ? .failed : (executed ? .done : .active)
        }
    }

    private static func workspaceActionTitle(for toolName: String) -> String {
        switch toolName {
        case "workspace_file_read": Self.localized("读取 Workspace 文件")
        case "workspace_file_write": Self.localized("写入 Workspace 文件")
        case "workspace_artifact_read": Self.localized("读取 Artifact")
        case "workspace_artifact_delete": Self.localized("删除 Artifact")
        default: toolName
        }
    }

    private static func workspaceInputSummary(from input: String) -> String? {
        let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return nil }
        if let data = trimmedInput.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return String(text.prefix(160))
        }
        return String(trimmedInput.prefix(160))
    }

    private static func workspaceResultSummary(from outputAnalysis: ChatToolOutputAnalysis) -> String? {
        let text = outputAnalysis.joinedText
        guard !text.isEmpty else { return Self.localized("已返回 Workspace 结果") }
        guard let object = outputAnalysis.firstJSONObject else {
            return String(text.prefix(160))
        }
        if object["denied"] as? Bool == true {
            let reason = (object["reason"] as? String) ?? Self.localized("Workspace 权限限制")
            return IOSAppLocalization.formatted(
                "已拒绝：%@",
                defaultValue: "已拒绝：%@",
                arguments: [reason]
            )
        }
        if let path = object["path"] as? String {
            return path
        }
        if let title = object["title"] as? String {
            return title
        }
        if let error = object["error"] as? String {
            return IOSAppLocalization.formatted(
                "失败：%@",
                defaultValue: "失败：%@",
                arguments: [error]
            )
        }
        return Self.localized("已返回 Workspace 结果")
    }

    private static func webMountResultSummary(from outputAnalysis: ChatToolOutputAnalysis) -> String? {
        let text = outputAnalysis.joinedText
        guard !text.isEmpty else { return Self.localized("已返回 WebMount 结果") }
        guard let object = outputAnalysis.firstJSONObject else {
            return Self.localized("已返回 WebMount 结果")
        }
        if object["denied"] as? Bool == true {
            let reason = IOSWebMountRedactor.redactedText(
                (object["reason"] as? String) ?? Self.localized("WebMount 权限限制")
            )
            return IOSAppLocalization.formatted(
                "已拒绝：%@",
                defaultValue: "已拒绝：%@",
                arguments: [reason]
            )
        }
        if object["unsupported"] as? Bool == true {
            let tool = (object["tool"] as? String) ?? Self.localized("WebMount 工具")
            return IOSAppLocalization.formatted(
                "iOS 暂不支持：%@",
                defaultValue: "iOS 暂不支持：%@",
                arguments: [tool]
            )
        }
        if let status = object["status"] as? String {
            let safeStatus = IOSWebMountRedactor.redactedText(status)
            let safeURL = IOSWebMountRedactor.redactedURL(object["url"] as? String)
            return [safeStatus.nilIfBlank, safeURL?.nilIfBlank].compactMap { $0 }.joined(separator: " · ")
        }
        if let artifact = object["artifact"] as? [String: Any],
           let artifactId = artifact["artifact_id"] as? String {
            let size = artifact["size_bytes"].map {
                IOSAppLocalization.formatted(
                    "%@ bytes",
                    defaultValue: "%@ bytes",
                    arguments: [String(describing: $0)]
                )
            }
            return [artifactId, size].compactMap { $0?.nilIfBlank }.joined(separator: " · ")
        }
        if let closed = object["closed_session_id"] as? String {
            return IOSAppLocalization.formatted(
                "已关闭 %@",
                defaultValue: "已关闭 %@",
                arguments: [closed]
            )
        }
        if let count = object["count"] as? Int {
            if object["sessions"] != nil {
                return IOSAppLocalization.formatted(
                    "%ld 个网页会话",
                    defaultValue: "%ld 个网页会话",
                    arguments: [count]
                )
            }
            return IOSAppLocalization.formatted(
                "%ld 个站点",
                defaultValue: "%ld 个站点",
                arguments: [count]
            )
        }
        if let sessionId = object["session_id"] as? String {
            return IOSAppLocalization.formatted(
                "会话：%@",
                defaultValue: "会话：%@",
                arguments: [sessionId]
            )
        }
        if let siteId = object["site_id"] as? String {
            return IOSAppLocalization.formatted(
                "站点：%@",
                defaultValue: "站点：%@",
                arguments: [siteId]
            )
        }
        return Self.localized("已返回 WebMount 结果")
    }

    private static func webMountUncertainReason(from outputAnalysis: ChatToolOutputAnalysis) -> String? {
        guard let object = outputAnalysis.firstJSONObject,
              object["may_have_applied"] as? Bool == true,
              let status = (object["status"] as? String)?.lowercased(),
              ["dispatched_unverified", "ambiguous", "unknown_after_action"].contains(status) else {
            return nil
        }
        return Self.localized("操作已发送，但结果尚未验证；请先重新观察页面。")
    }

}
