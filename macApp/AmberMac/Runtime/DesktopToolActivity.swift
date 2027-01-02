import Foundation

/// What a tool call is doing, in words: "正在读取记忆", "已搜索网页 · swift concurrency".
/// Never exposes raw English tool identifiers in user-facing titles or default details.
struct DesktopToolActivity: Equatable {
    let title: String
    let englishTitle: String
    let detail: String?

    private static let detailLimit = 48
    private static let deviceNameLock = NSLock()
    private nonisolated(unsafe) static var knownDeviceNames: [String: String] = [:]
    private nonisolated(unsafe) static var solePeerName: String?

    static func updateKnownDeviceNames(_ map: [String: String], localDeviceID: String? = nil) {
        deviceNameLock.lock()
        knownDeviceNames = map
        let peers = map.filter { $0.key != localDeviceID }
        solePeerName = peers.count == 1 ? peers.values.first : nil
        deviceNameLock.unlock()
    }

    static func resolvedDeviceName(for deviceId: String?, fallbackName: String? = nil, allowSolePeer: Bool = false) -> String {
        if let fallback = fallbackName?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
            return fallback
        }
        if let id = deviceId?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            deviceNameLock.lock()
            let hit = knownDeviceNames[id]
            deviceNameLock.unlock()
            if let hit = hit?.trimmingCharacters(in: .whitespacesAndNewlines), !hit.isEmpty {
                return hit
            }
        } else if allowSolePeer, let name = deviceNameLock.withLock({ solePeerName }) {
            return name
        }
        return "另一台设备"
    }

    static func humanSubToolAction(for subTool: String?) -> String? {
        guard let raw = subTool?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        switch raw {
        case "mac_open_url": return "打开链接"
        case "mac_run_task": return "处理任务"
        case "android_virtual_screen_run": return "操控屏幕"
        case "screen.snapshot", "android_virtual_screen_screenshot": return "查看屏幕"
        case "screen.record": return "录制屏幕"
        case "mac_schedule_control": return "调整定时任务"
        case "device_clipboard_read": return "读取剪贴板"
        case "device_clipboard_write": return "写入剪贴板"
        case "device_status": return "查看设备状态"
        case "local_calendar_list": return "查看日历"
        case "local_reminders_list": return "查看提醒事项"
        case "local_mail_search", "local_mail_read", "local_mail_delta": return "查看邮件"
        case "local_history_search": return "搜索对话"
        case "local_memory_search": return "搜索记忆"
        case "device_media_latest", "device_media_search", "device_media_read": return "查看相册"
        default:
            let lowered = raw.lowercased()
            if lowered.contains("open_file") || lowered.contains("file_open") { return "打开文件" }
            if lowered.contains("file") { return "操作文件" }
            if lowered.contains("url") || lowered.contains("browser") { return "打开网页" }
            return nil
        }
    }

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
        case "app_config":
            action = ("正在核对设置", "已核对设置")
        case "data_manage":
            action = ("正在整理记录", "已核对处理结果")
        case "memory_tool":
            action = arguments["dry_run"] as? Bool == true ? ("正在预览记忆变更", "已预览记忆变更") : Self.memoryAction(string("action"))
            detail = string("query")
        case "search_web", "exa_search":
            action = ("正在搜索网页", "已搜索网页"); detail = string("query")
        case DesktopMacUITools.snapshot:
            action = ("正在查看 Mac 窗口", "窗口观察已结束")
        case DesktopMacUITools.act, DesktopMacUITools.run:
            action = ("正在操作 Mac", tool.output == MacUIError.user_yielded.message ? tool.output : "Mac 操作已结束")
        case "watch_video":
            action = ("正在看视频", "已核对视频内容")
        case "read_page", "scrape_web":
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
            action = ("正在查找可用方法", "已查找可用方法")
        case "skills_list":
            action = ("正在查看技能", "已查看技能")
        case "use_skill":
            action = ("正在读取技能", "已读取技能"); detail = string("name")
        case "skill_enable":
            action = ("正在启用技能", "已启用技能"); detail = string("name")
        case "skill_disable":
            action = ("正在停用技能", "已停用技能"); detail = string("name")
        case "plugin_list", "plugins_list":
            action = ("正在查看已安装插件", "已查看已安装插件")
            englishAction = ("Listing installed plugins", "Listed installed plugins")
        case "plugin_sdk":
            action = ("正在读取插件 SDK 文档", "已读取插件 SDK 文档")
            englishAction = ("Reading plugin SDK", "Read plugin SDK")
        case "plugin_read":
            action = ("正在查看插件", "已查看插件")
            englishAction = ("Reading plugin", "Read plugin")
        case "plugin_trigger_control":
            action = ("正在管理插件触发器", "已管理插件触发器")
            englishAction = ("Managing plugin triggers", "Managed plugin triggers")
        case "plugin_validate":
            action = ("正在校验候选插件", "已校验候选插件"); detail = (string("workspace_directory") ?? string("path")).map(Self.fileName)
            englishAction = ("Validating plugin", "Validated plugin")
        case "plugin_test":
            action = ("正在试运行候选插件", "已试运行候选插件"); detail = string("tool")
            englishAction = ("Testing plugin", "Tested plugin")
        case "plugin_install", "plugin_import":
            action = ("正在安装插件", "已安装插件"); detail = (string("workspace_directory") ?? string("path")).map(Self.fileName)
            englishAction = ("Installing plugin", "Installed plugin")
        case "plugin_enable":
            action = ("正在启用插件", "已启用插件"); detail = string("id")
            englishAction = ("Enabling plugin", "Enabled plugin")
        case "plugin_disable":
            action = ("正在停用插件", "已停用插件"); detail = string("id")
            englishAction = ("Disabling plugin", "Disabled plugin")
        case "plugin_delete":
            action = ("正在删除插件", "已删除插件"); detail = string("id")
            englishAction = ("Deleting plugin", "Deleted plugin")
        case "mcp_list":
            action = ("正在查看 MCP 服务", "已查看 MCP 服务")
        case "mcp_describe_tool":
            action = ("正在读取 MCP 工具说明", "已读取 MCP 工具说明"); detail = string("name")
        case "mcp_call_tool":
            action = ("正在调用 MCP 工具", "已调用 MCP 工具"); detail = string("name")
        case "subagent_dispatch":
            let returned = DesktopPixelAgent.returnedNames(tool)
            action = ("小队出发了", returned.isEmpty ? "小队任务结束" : "\(returned.joined(separator: "、"))带回了结果")
            detail = string("task")
        case "list_agents":
            action = ("正在查看协作任务", "已查看协作任务")
        case "interrupt_agent":
            action = ("正在取消协作任务", "已取消协作任务")
        case "model_council_run":
            action = ("正在召开议会", "已召开议会"); detail = string("objective")
        case DesktopTaskWatchTool.name:
            action = ("正在核对后台任务", "已核对后台任务")
        case "task_watch_action":
            action = ("正在跟进委托", "已跟进委托"); detail = string("action")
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
        case DesktopStorylineTool.name:
            switch string("action") {
            case "watch": action = ("在交给云端持续盯着", "已交给云端跟进")
            case "stop": action = ("在帮云端停掉这条跟进", "已停止跟进")
            case "mute": action = ("在给这条跟进静音", "已静音")
            default: action = ("在看云端跟进列表", "已查看云端跟进列表")
            }
            englishAction = ("Managing cloud follow-ups", "Updated cloud follow-ups")
        case DesktopCloudHealthTools.summaryToolName:
            action = ("正在读取健康概览", "已读取健康概览")
            englishAction = ("Reading health summary", "Read health summary")
        case DesktopCloudHealthTools.detailToolName:
            action = ("正在读取健康明细", "已读取健康明细")
            englishAction = ("Reading health details", "Read health details")
            detail = DesktopCloudHealthTools.domainDisplayName(string("domain"))
        case "agent_soul_update":
            action = ("正在更新形象人设", "已更新形象人设"); detail = string("display_name", "displayName")
        case "media_playback":
            action = ("正在重播语音", "已请求重播语音")
            englishAction = ("Replaying voice message", "Requested voice replay")
        case "quote_reply":
            action = ("正在引用消息", "已引用消息")
            englishAction = ("Quoting message", "Quoted message")
        case VoiceMessageTool.name:
            action = ("正在发送语音", "已发送语音")
            englishAction = ("Sending voice message", "Sent voice message")
        case "react_to_message":
            action = ("正在回应消息表情", "已回应消息表情"); detail = string("emoji")
        case VoiceCallTool.name:
            let title = VoiceCallTool.title(for: tool.input)
            action = ("正在" + title, title)
            englishAction = action
        case "bot_create":
            action = ("正在创建专职 Bot", "已创建专职 Bot"); detail = string("name")
        case "bot_set_avatar":
            action = ("正在更新专职 Bot 头像", "已更新专职 Bot 头像"); detail = string("target")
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
        case CrossDeviceToolNames.deviceList:
            action = ("正在查看在线设备…", "已查看在线设备")
            englishAction = ("Checking online devices…", "Checked online devices")
        case DesktopCrossDevicePhase2ToolNames.sendToDevice:
            let deviceName = Self.resolvedDeviceName(
                for: string("deviceId", "targetDeviceId"),
                fallbackName: string("deviceName", "targetDeviceName"),
                allowSolePeer: true
            )
            action = ("正在发给 \(deviceName)…", "已发给 \(deviceName)")
            englishAction = ("Sending to \(deviceName)…", "Sent to \(deviceName)")
        case CrossDeviceToolNames.deviceCall:
            let deviceName = Self.resolvedDeviceName(
                for: string("deviceId", "targetDeviceId"),
                fallbackName: string("deviceName", "targetDeviceName")
            )
            if let subAction = Self.humanSubToolAction(for: string("tool")) {
                action = ("在 \(deviceName) 上\(subAction)…", "已在 \(deviceName) 上\(subAction)")
            } else {
                action = ("正在 \(deviceName) 上执行操作…", "已在 \(deviceName) 上执行操作")
            }
            englishAction = ("Running action on \(deviceName)…", "Completed action on \(deviceName)")
        case CrossDeviceToolNames.delegateTo:
            switch string("target")?.lowercased() {
            case "mac":
                action = ("交给 Mac 处理中…", "已交给 Mac 处理")
                englishAction = ("Delegating to Mac…", "Delegated to Mac")
            case "cloud":
                action = ("交给云端处理中…", "已交给云端处理")
                englishAction = ("Delegating to Cloud…", "Delegated to Cloud")
            default:
                action = ("正在交由远端处理…", "已交由远端处理")
                englishAction = ("Delegating task…", "Delegated task")
            }
        case CrossDeviceToolNames.deviceScreenSnapshot:
            if let deviceId = string("deviceId", "targetDeviceId") {
                let deviceName = Self.resolvedDeviceName(for: deviceId, fallbackName: string("deviceName", "targetDeviceName"))
                action = ("正在看 \(deviceName) 的屏幕…", "已查看 \(deviceName) 的屏幕")
                englishAction = ("Viewing \(deviceName)'s screen…", "Viewed \(deviceName)'s screen")
            } else {
                action = ("正在查看虚拟屏…", "已查看虚拟屏")
                englishAction = ("Viewing virtual screen…", "Viewed virtual screen")
            }
        case DesktopCrossDevicePhase2ToolNames.deviceScreenRecord:
            let deviceName = Self.resolvedDeviceName(
                for: string("deviceId", "targetDeviceId"),
                fallbackName: string("deviceName", "targetDeviceName")
            )
            action = ("正在录制 \(deviceName) 的屏幕…", "已录制 \(deviceName) 的屏幕")
            englishAction = ("Recording \(deviceName)'s screen…", "Recorded \(deviceName)'s screen")
        case CrossDeviceToolNames.deviceSendFile:
            let deviceName = Self.resolvedDeviceName(
                for: string("deviceId", "targetDeviceId"),
                fallbackName: string("deviceName", "targetDeviceName")
            )
            action = ("正在把文件发给 \(deviceName)…", "已把文件发给 \(deviceName)")
            englishAction = ("Sending file to \(deviceName)…", "Sent file to \(deviceName)")
        case CrossDeviceToolNames.handoffToDevice:
            let deviceName = Self.resolvedDeviceName(
                for: string("deviceId", "targetDeviceId"),
                fallbackName: string("deviceName", "targetDeviceName")
            )
            if string("kind")?.lowercased() == DesktopHandoffKind.returnResult.rawValue {
                action = ("正在把结果带回 \(deviceName)…", "已把结果带回 \(deviceName)")
                englishAction = ("Returning result to \(deviceName)…", "Returned result to \(deviceName)")
            } else {
                action = ("正在接力到 \(deviceName)…", "已接力到 \(deviceName)")
                englishAction = ("Handing off to \(deviceName)…", "Handed off to \(deviceName)")
            }
        case CrossDeviceToolNames.relaySendToDevice:
            let platformName = string("targetPlatform", "target_platform").map(CrossDeviceCapabilityDisplay.platformName)
            let deviceName = Self.resolvedDeviceName(
                for: string("deviceId", "targetDeviceId", "target_device_id"),
                fallbackName: string("deviceName", "targetDeviceName") ?? platformName
            )
            action = ("正在把内容发给 \(deviceName)…", "已把内容发给 \(deviceName)")
            englishAction = ("Sending content to \(deviceName)…", "Sent content to \(deviceName)")
        case CrossDeviceToolNames.relayListInbox:
            action = ("正在查看跨设备收件箱…", "已查看跨设备收件箱")
            englishAction = ("Checking cross-device inbox…", "Checked cross-device inbox")
        case CrossDeviceToolNames.relayReceiveItem:
            action = ("正在接收跨设备内容…", "已接收跨设备内容")
            englishAction = ("Receiving cross-device content…", "Received cross-device content")
        default:
            if DesktopPluginStore.parseQualifiedToolName(tool.name) != nil {
                action = ("正在使用扩展能力…", "已使用扩展能力")
                detail = string("summary", "query", "date", "name", "title")
            } else {
                action = ("正在执行操作…", "已执行操作")
            }
        }
        let resolvedEnglish = englishAction ?? ("Running action…", "Completed action")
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
        case "archive": ("正在归档记忆", "已核对归档结果")
        case "unarchive": ("正在恢复记忆", "已核对恢复结果")
        case "merge": ("正在合并记忆", "已核对合并结果")
        case "delete": ("正在删除记忆", "已删除记忆")
        default: ("正在使用记忆", "已使用记忆")
        }
    }

    private static func stripRunning(_ value: String) -> String {
        value.hasPrefix("正在") ? String(value.dropFirst(2)) : value
    }

    static func argumentsForStatus(_ input: String) -> [String: Any] {
        arguments(input)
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
        let collapsed = IOSCredentialRedactor.redactCredentials(raw).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count > detailLimit ? String(collapsed.prefix(detailLimit - 1)) + "…" : collapsed
    }
}

/// Human-like single-line status copy and unique-placement arbitration for desktop transcript rows.
enum DesktopHumanStatusPhrase {
    enum Placement: Equatable, Sendable {
        case none
        case header(String)
        case writing
        case toolBar
    }

    private static let roboticExactPhrases: Set<String> = [
        "正在使用工具", "正在使用工具…", "正在使用工具...",
        "正在处理", "正在处理…", "正在处理...",
        "正在生成", "正在生成…", "正在生成...",
        "正在等待回复", "正在等待回复…", "正在等待回复...",
        "正在执行操作", "正在执行操作…", "正在执行操作...",
        "正在整理回复", "正在整理回复…", "正在整理回复..."
    ]

    private static let zeroInfoWaitingClauses: Set<String> = [
        "收到", "好的", "好", "明白", "我来处理", "我正在处理",
        "正在处理", "仍在处理", "还在处理", "正在处理中", "仍在处理中", "还在处理中",
        "继续处理", "继续处理中", "正在继续", "正在继续处理", "仍在继续处理", "还在继续处理",
        "正在操作", "正在操作中", "仍在操作中", "还在操作中", "继续操作", "继续操作中",
        "继续下一步", "继续下一步操作", "正在继续下一步", "正在进行下一步",
        "正在执行", "正在执行中", "仍在执行中", "还在执行中",
        "请稍候", "请稍等", "稍候", "稍等", "稍等一下", "稍候片刻", "请稍等一下", "请稍候片刻",
        "马上就好", "马上好", "一会就好", "让我继续", "我继续处理", "仍在继续", "还在继续",
        "still working", "processing", "please wait", "working on it", "hold on", "one moment",
        "continuing", "continuing next step"
    ]

    private static let substantiveSignalKeywords: [String] = [
        "?", "？", "失败", "错误", "异常", "阻断", "超时", "无法", "发现", "检测到",
        "已完成", "完成", "找到", "结果", "确认", "授权", "允许", "注意",
        "failed", "error", "blocked", "found", "completed", "warning"
    ]

    /// Filters out robotic boilerplate phrases while preserving natural persona-generated status lines.
    static func sanitizedPersonaPhrase(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if roboticExactPhrases.contains(trimmed) {
            return nil
        }
        if trimmed.hasPrefix("已完成"), trimmed.contains("步操作") {
            return nil
        }
        if trimmed.hasPrefix("正在整理回复") {
            return nil
        }
        return trimmed
    }

    /// True only when `raw` is a short zero-information waiting phrase (aligned with iOS `ChatTaskCommentaryCoalescer`).
    static func isZeroInformationWaitingText(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 48 else { return false }
        if trimmed.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) }) {
            return false
        }
        let lower = trimmed.lowercased()
        if substantiveSignalKeywords.contains(where: { lower.contains($0) }) {
            return false
        }
        let separators = CharacterSet(charactersIn: "，,；;。.！!…~\n\r\t")
        let clauses = lower
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !clauses.isEmpty else { return false }
        return clauses.allSatisfy { zeroInfoWaitingClauses.contains($0) }
    }

    /// Generates a warm, natural single-line status phrase for a tool call.
    /// When `hidesDetails` is true (user enabled "隐藏工具调用"), keeps the copy conversational without exposing raw arguments.
    static func livePhrase(for tool: DesktopToolCall, hidesDetails: Bool = false) -> String {
        let activity = DesktopToolActivity(tool)
        let detail = hidesDetails ? nil : activity.detail

        switch tool.status {
        case .pending:
            if hidesDetails { return "等你确认一下…" }
            let stripped = activity.title.replacingOccurrences(of: "等待确认：", with: "")
            return "等你确认一下 · \(stripped)"
        case .denied:
            return hidesDetails ? "这步没有继续…" : activity.summary
        case .running:
            return runningPhrase(for: tool, activity: activity, detail: detail, hidesDetails: hidesDetails)
        case .complete:
            return completedPhrase(for: tool, activity: activity, detail: detail, hidesDetails: hidesDetails)
        }
    }

    /// Colloquial Chinese status line shown while waiting for a model response (zero engineering jargon).
    static func modelWaitingPhrase(for state: DesktopModelWaitState) -> String? {
        switch state {
        case .waiting:
            return "在等对面回话呢…"
        case .retrying(_, exhausted: false):
            return "等久了没回音，我重新问一下…"
        case .retrying(_, exhausted: true):
            return "对面回得有点慢，还在等回话呢…"
        case .idle, .responded:
            return nil
        }
    }

    /// Single source of truth for where a streaming assistant row renders its live single-line status.
    /// Guarantees at most ONE live status line per assistant message row.
    static func resolvePlacement(
        isStreaming: Bool,
        isTaskStopping: Bool,
        hidesToolCalls: Bool,
        hasVisibleTools: Bool,
        hasAnyToolActivity: Bool,
        activeTools: [DesktopToolCall],
        personaPhrase: String?,
        hasReasoning: Bool,
        hasVisibleReplyText: Bool,
        isBufferingFirstSegment: Bool,
        isSegmented: Bool,
        fallbackPhrase: String? = nil,
        hasTrailingHiddenTool: Bool = false,
        modelWaitingPhrase: String? = nil,
        isModelWaitingRetry: Bool = false
    ) -> Placement {
        guard isStreaming else { return .none }
        if isTaskStopping {
            return .header("正在停止…")
        }
        let runningOrPendingTool = activeTools.last(where: { $0.status == .running || $0.status == .pending })
        if runningOrPendingTool == nil, let waitPhrase = sanitizedPersonaPhrase(modelWaitingPhrase) {
            if isModelWaitingRetry {
                return .header(waitPhrase)
            }
            if hasAnyToolActivity || hasVisibleReplyText || sanitizedPersonaPhrase(personaPhrase) == nil {
                return .header(waitPhrase)
            }
        }
        // A committed bubble can push the tool bar off screen. Keep the live line
        // at the tail and leave the bar available for inspecting tool history.
        if isSegmented && hasVisibleReplyText {
            if let tool = runningOrPendingTool {
                return .header(livePhrase(for: tool, hidesDetails: true))
            }
            if let phrase = sanitizedPersonaPhrase(personaPhrase) { return .header(phrase) }
            if let fallback = sanitizedPersonaPhrase(fallbackPhrase) { return .header(fallback) }
            return .writing
        }
        if !hidesToolCalls && hasVisibleTools {
            // In streaming mode after a tool completes with upfront reply text already visible,
            // keep a live status line at the tail while waiting for the next model turn.
            if !isSegmented && hasVisibleReplyText && activeTools.allSatisfy({ $0.status == .complete }) {
                if let naturalPersona = sanitizedPersonaPhrase(personaPhrase) {
                    return .header(naturalPersona)
                }
                return .header(sanitizedPersonaPhrase(fallbackPhrase) ?? "理一下头绪，马上说…")
            }
            return .toolBar
        }
        if let activeTool = runningOrPendingTool {
            return .header(livePhrase(for: activeTool, hidesDetails: hidesToolCalls))
        }
        if hasVisibleReplyText {
            if hasTrailingHiddenTool || hasAnyToolActivity {
                if let naturalPersona = sanitizedPersonaPhrase(personaPhrase) {
                    return .header(naturalPersona)
                }
                return .header(sanitizedPersonaPhrase(fallbackPhrase) ?? "理一下头绪，马上说…")
            }
            return .none
        }
        if hasAnyToolActivity {
            if let naturalPersona = sanitizedPersonaPhrase(personaPhrase) {
                return .header(naturalPersona)
            }
            return .header(sanitizedPersonaPhrase(fallbackPhrase) ?? "理一下头绪，马上说…")
        }
        if let naturalPersona = sanitizedPersonaPhrase(personaPhrase) {
            return .header(naturalPersona)
        }
        if let fallback = sanitizedPersonaPhrase(fallbackPhrase) {
            return .header(fallback)
        }
        if isBufferingFirstSegment {
            return .header("理一下头绪，马上说…")
        }
        if hasReasoning {
            return .header("琢磨一下…")
        }
        return .header("想一下怎么说…")
    }

    private static func runningPhrase(
        for tool: DesktopToolCall,
        activity: DesktopToolActivity,
        detail: String?,
        hidesDetails: Bool
    ) -> String {
        switch tool.name {
        case DesktopStorylineTool.name:
            return activity.title
        case "search_web", "exa_search":
            if hidesDetails { return "正帮你去网上查着呢…" }
            if let detail { return "去网上翻翻「\(detail)」…" }
            return "去网上翻翻最新消息…"
        case "watch_video": return DesktopVideoWatchService.subtitleStatus
        case "read_page", "scrape_web", "exa_contents":
            if hidesDetails { return "正点开网页细看呢…" }
            if let detail { return "点开 \(detail) 细看一眼…" }
            return "点开网页细看一眼…"
        case "exa_answer", "exa_find_similar":
            if hidesDetails { return "正顺藤摸瓜查着呢…" }
            if let detail { return "查一下「\(detail)」…" }
            return "顺藤摸瓜查一下…"
        case "app_config": return "我看一下现在的设置…"
        case "data_manage": return "正帮你理着呢…"
        case "memory_tool":
            let args = DesktopToolActivity.argumentsForStatus(tool.input)
            if args["dry_run"] as? Bool == true { return "先看看会改到哪些记忆…" }
            switch (args["action"] as? String)?.lowercased() {
            case "archive": return "正把旧记忆收起来…"
            case "unarchive": return "正把记忆找回来…"
            case "merge": return "我把重复的记忆理一理…"
            case "create", "edit":
                return "顺手记进咱们的备忘里…"
            case "delete":
                return "顺手整理一下旧记录…"
            default:
                return "翻翻咱们的记录…"
            }
        case "history_search", "history_fetch":
            return "翻翻之前的聊天记录…"
        case "workspace_file_list", "workspace_file_read":
            if hidesDetails { return "手头翻一下资料…" }
            if let detail { return "手头看看 \(detail)…" }
            return "手头查一下文件…"
        case "workspace_file_write", "workspace_artifact_delete":
            if hidesDetails { return "手头改一下文件…" }
            if let detail { return "动手处理一下 \(detail)…" }
            return "手头改一下文件…"
        case "terminal_exec":
            return hidesDetails ? "手头查一下…" : "手头跑条命令核对一下…"
        case "subagent_dispatch":
            return "小队已经出发去查了…"
        case "model_council_run":
            return "叫上大伙一起商量一下…"
        case "todo_add", "todo_complete", "todo_list":
            return "翻一下待办清单…"
        case "leave_note":
            return "顺手记张小便签…"
        case "plugin__apple_schedule__calendar_events", "plugin__apple_schedule__reminders",
             "plugin__feishu_calendar__list_events", "plugin__feishu_calendar__freebusy",
             "plugin__feishu_calendar__create_event":
            return "翻一下日程安排…"
        case "get_time_info":
            return "看一眼现在几点…"
        case "agent_soul_get", "agent_soul_update":
            return "调整一下我的设定…"
        case CrossDeviceToolNames.deviceList, DesktopCrossDevicePhase2ToolNames.sendToDevice,
             CrossDeviceToolNames.deviceCall, CrossDeviceToolNames.delegateTo,
             CrossDeviceToolNames.deviceScreenSnapshot, DesktopCrossDevicePhase2ToolNames.deviceScreenRecord,
             CrossDeviceToolNames.deviceSendFile, CrossDeviceToolNames.handoffToDevice,
             CrossDeviceToolNames.relaySendToDevice, CrossDeviceToolNames.relayListInbox,
             CrossDeviceToolNames.relayReceiveItem:
            let base = activity.title
            return base.hasSuffix("…") ? base : "\(base)…"
        default:
            return hidesDetails ? "正帮你查着呢…" : "顺手核对一下…"
        }
    }

    private static func completedPhrase(
        for tool: DesktopToolCall,
        activity: DesktopToolActivity,
        detail: String?,
        hidesDetails: Bool
    ) -> String {
        switch tool.name {
        case DesktopStorylineTool.name:
            return activity.title
        case "search_web", "exa_search":
            if let detail { return "网上查好了 · \(detail)" }
            return "网上查好了"
        case "watch_video": return "视频检查完了"
        case "read_page", "scrape_web", "exa_contents":
            if let detail { return "网页看完了 · \(detail)" }
            return "网页看完了"
        case "exa_answer", "exa_find_similar":
            if let detail { return "查到眉目了 · \(detail)" }
            return "查到眉目了"
        case "app_config": return "设置核对过了"
        case "data_manage": return "处理结果看过了"
        case "memory_tool":
            let args = DesktopToolActivity.argumentsForStatus(tool.input)
            if args["dry_run"] as? Bool == true { return "预览好了，还没改动" }
            switch (args["action"] as? String)?.lowercased() {
            case "archive", "unarchive", "merge": return "记忆变动核对过了"
            case "create", "edit": return "已经记下来了"
            case "delete": return "旧记录理好了"
            default: return "翻过咱们的记录了"
            }
        case "history_search", "history_fetch":
            return "翻过之前的聊天了"
        case "workspace_file_list", "workspace_file_read":
            if let detail { return "文件看完了 · \(detail)" }
            return "文件看完了"
        case "workspace_file_write", "workspace_artifact_delete":
            if let detail { return "文件改好了 · \(detail)" }
            return "文件改好了"
        case "terminal_exec":
            return "命令核对完了"
        default:
            return hidesDetails ? "查好了" : activity.summary
        }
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
    var compactHeadline: String {
        guard let tool = tools.last(where: { $0.status == .running || $0.status == .pending }) ?? tools.last else { return "" }
        if isStreaming && !hasReplyText && tool.status == .complete { return "理一下头绪，马上说…" }
        return DesktopHumanStatusPhrase.livePhrase(for: tool, hidesDetails: true)
    }
    let englishHeadline: String
    let stepBadge: String?
    let stepCount: Int
    let completedCount: Int

    func showsHistoryOnly(placement: DesktopHumanStatusPhrase.Placement) -> Bool {
        isStreaming && placement != .toolBar && (status == .running || status == .pending)
    }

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
            self.headline = DesktopHumanStatusPhrase.livePhrase(for: activeTool, hidesDetails: false)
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
            self.headline = "理一下头绪，马上说…"
            self.englishHeadline = "Organizing reply · \(latestActivity.englishSummary)"
            self.stepBadge = stepCount > 1 ? "查完 \(stepCount) 步" : nil
        } else {
            self.status = .complete
            self.headline = DesktopHumanStatusPhrase.livePhrase(for: latestTool, hidesDetails: false)
            self.englishHeadline = stepCount == 1
                ? latestActivity.englishSummary
                : "Completed \(stepCount) steps · \(latestActivity.englishSummary)"
            self.stepBadge = stepCount > 1 ? "\(stepCount) 步" : nil
        }
    }
}

enum DesktopTranscriptTurnGrouping {
    /// Coalesces multi-round assistant messages within the same turn into a single display row
    /// anchored at the turn's first assistant message ID so tool progress updates in-place.
    static func projectRows(
        messages: [DesktopMessage],
        hidesToolCalls: Bool,
        hidesThinking: Bool = false,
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
                let previous = turnMessages.last!
                let previousEmpty = previous.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && previous.images.isEmpty && previous.videos.isEmpty && previous.audios.isEmpty
                if startGroup != nil || !previous.tools.isEmpty || !candidate.tools.isEmpty || previousEmpty {
                    turnMessages.append(candidate)
                    lookahead += 1
                } else {
                    break
                }
            }

            if let projected = mergeAssistantTurn(turnMessages, hidesToolCalls: hidesToolCalls, hidesThinking: hidesThinking) {
                result.append((offset: startOffset, element: projected))
            }
            index = lookahead
        }
        return result
    }

    static func hidingTools(in message: DesktopMessage) -> DesktopMessage {
        var copy = message
        if message.state == .streaming, !message.tools.isEmpty || message.parts.last?.kind == .tool {
            copy.hasTrailingHiddenTool = message.orderedContentParts.last?.kind == .tool
        }
        copy.tools.removeAll { $0.genUiSurfaceJSON == nil }
        copy.parts.removeAll { $0.kind == .tool && $0.tool?.genUiSurfaceJSON == nil }
        return copy
    }

    private static func isStandaloneMediaCard(_ message: DesktopMessage) -> Bool {
        message.isCrossDeviceCard || message.remoteSourceLabel != nil
    }

    private static func hasRenderableContentParts(
        _ parts: [DesktopMessageContentPart],
        hidesToolCalls: Bool,
        hidesThinking: Bool
    ) -> Bool {
        for part in parts {
            switch part.kind {
            case .text:
                if let s = part.text, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
            case .reasoning:
                if !hidesThinking, let r = part.text, !r.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
            case .image, .video, .audio:
                return true
            case .tool:
                if part.genUiSurfaceJSON != nil || part.tool?.genUiSurfaceJSON != nil { return true }
                if !hidesToolCalls { return true }
            }
        }
        return false
    }

    private static func hasRenderableCompletedAssistantBody(
        text: String,
        reasoning: String,
        images: [DesktopMessageImage],
        videos: [DesktopVideoMedia],
        audios: [DesktopAudioMedia],
        tools: [DesktopToolCall],
        parts: [DesktopMessageContentPart],
        canonicalJSON: String? = nil,
        hasScheduledSurface: Bool = false,
        unsupportedPartCount: Int,
        replyTo: DesktopReplyTo?,
        reactions: [String: DesktopMessageReactionState],
        variantCount: Int,
        hidesToolCalls: Bool,
        hidesThinking: Bool
    ) -> Bool {
        if hasScheduledSurface { return true }
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if !images.isEmpty || !videos.isEmpty || !audios.isEmpty || unsupportedPartCount > 0 { return true }
        if replyTo != nil || !reactions.isEmpty || variantCount > 1 { return true }
        if !hidesThinking && !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if hasRenderableContentParts(parts, hidesToolCalls: hidesToolCalls, hidesThinking: hidesThinking) { return true }
        if let canonicalJSON,
           let parsed = DesktopMessage.parseCanonicalParts(from: canonicalJSON, fallbackTools: tools),
           hasRenderableContentParts(parsed, hidesToolCalls: hidesToolCalls, hidesThinking: hidesThinking) {
            return true
        }
        let hasToolGenUISurface = tools.contains { $0.genUiSurfaceJSON != nil }
        if hasToolGenUISurface { return true }
        if !hidesToolCalls && !tools.isEmpty { return true }
        return false
    }

    private static func mergeAssistantTurn(
        _ messages: [DesktopMessage],
        hidesToolCalls: Bool,
        hidesThinking: Bool = false
    ) -> DesktopMessage? {
        guard let first = messages.first, let last = messages.last else { return nil }
        if messages.count == 1 {
            if first.state == .complete,
               !isStandaloneMediaCard(first),
               !hasRenderableCompletedAssistantBody(
                text: first.text,
                reasoning: first.reasoning,
                images: first.images,
                videos: first.videos,
                audios: first.audios,
                tools: first.tools,
                parts: first.parts,
                canonicalJSON: first.canonicalJSON,
                hasScheduledSurface: first.scheduledSurface != nil,
                unsupportedPartCount: first.unsupportedPartCount,
                replyTo: first.replyTo,
                reactions: first.reactions,
                variantCount: first.variantCount,
                hidesToolCalls: hidesToolCalls,
                hidesThinking: hidesThinking
               ) {
                return nil
            }
            guard hidesToolCalls else { return first }
            return hidingTools(in: first)
        }

        var mergedTools: [DesktopToolCall] = []
        var mergedReasonings: [String] = []
        var mergedTexts: [String] = []
        var mergedImages: [DesktopMessageImage] = []
        var mergedVideos: [DesktopVideoMedia] = []
        var mergedAudios: [DesktopAudioMedia] = []
        var mergedParts: [DesktopMessageContentPart] = []

        var hasTrailingHiddenTool = false
        var seenUpfrontAck = false
        for (messageIndex, message) in messages.enumerated() {
            let isLastMessage = messageIndex == messages.count - 1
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
            let isIntermediateToolRound = !message.tools.isEmpty && !isLastMessage
            let suppressZeroInfoIntermediateText = isIntermediateToolRound
                && seenUpfrontAck
                && DesktopHumanStatusPhrase.isZeroInformationWaitingText(trimmedText)
            if !trimmedText.isEmpty && !suppressZeroInfoIntermediateText {
                if !message.tools.isEmpty {
                    seenUpfrontAck = true
                }
                mergedTexts.append(message.text)
            }
            mergedImages.append(contentsOf: message.images)
            mergedVideos.append(contentsOf: message.videos)
            mergedAudios.append(contentsOf: message.audios)
            let sourceParts = message.orderedContentParts
            for part in sourceParts {
                if part.kind == .reasoning { continue }
                if part.kind == .tool && hidesToolCalls && part.tool?.genUiSurfaceJSON == nil {
                    hasTrailingHiddenTool = true
                    continue
                }
                if part.kind == .text, suppressZeroInfoIntermediateText { continue }
                if part.kind == .text, part.text?.isEmpty == false { hasTrailingHiddenTool = false }
                mergedParts.append(part)
            }
        }

        let combinedText = mergedTexts.joined(separator: "\n\n")
        let combinedReasoning = mergedReasonings.joined(separator: "\n\n")
        let isStreaming = messages.contains { $0.state == .streaming }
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

        let mergedUnsupported = messages.reduce(0) { $0 + $1.unsupportedPartCount }
        let mergedVariantCount = max(first.variantCount, last.variantCount)
        let hasCanonicalBody = messages.contains { msg in
            guard let json = msg.canonicalJSON,
                  let parsed = DesktopMessage.parseCanonicalParts(from: json, fallbackTools: msg.tools) else { return false }
            return hasRenderableContentParts(parsed, hidesToolCalls: hidesToolCalls, hidesThinking: hidesThinking)
        }
        if resolvedState == .complete,
           !hasCanonicalBody,
           !hasRenderableCompletedAssistantBody(
            text: combinedText,
            reasoning: combinedReasoning,
            images: mergedImages,
            videos: mergedVideos,
            audios: mergedAudios,
            tools: mergedTools,
            parts: mergedParts,
            hasScheduledSurface: messages.contains { $0.scheduledSurface != nil },
            unsupportedPartCount: mergedUnsupported,
            replyTo: first.replyTo ?? last.replyTo,
            reactions: mergedReactions,
            variantCount: mergedVariantCount,
            hidesToolCalls: hidesToolCalls,
            hidesThinking: hidesThinking
           ) {
            return nil
        }

        var row = DesktopMessage(
            id: first.id,
            role: .assistant,
            text: combinedText,
            reasoning: combinedReasoning,
            state: resolvedState,
            // A merged row is display-only. A trailing tool's canonical JSON
            // must not mask audio parts from an earlier round with empty text.
            canonicalJSON: mergedParts.contains(where: { $0.audio?.voice != nil }) ? nil : last.canonicalJSON ?? first.canonicalJSON,
            unsupportedPartCount: messages.reduce(0) { $0 + $1.unsupportedPartCount },
            variantIDs: first.variantIDs.isEmpty ? last.variantIDs : first.variantIDs,
            editableTextPartIndex: last.editableTextPartIndex,
            editableText: last.editableText,
            estimatedTokens: last.estimatedTokens ?? messages.compactMap(\.estimatedTokens).last,
            images: mergedImages,
            videos: mergedVideos,
            audios: mergedAudios,
            tools: hidesToolCalls ? mergedTools.filter { $0.genUiSurfaceJSON != nil } : mergedTools,
            parts: mergedParts,
            originRef: first.originRef ?? last.originRef,
            replyTo: first.replyTo ?? last.replyTo,
            reactions: mergedReactions,
            botRelay: first.botRelay ?? last.botRelay,
            createdAt: first.effectiveCreatedAt ?? last.effectiveCreatedAt
        )
        row.hasTrailingHiddenTool = isStreaming && hasTrailingHiddenTool
        return row
    }
}

/// Human-readable formatting for approval cards, tool detail popovers, and notifications.
/// Guarantees no raw English tool names and no raw JSON by default.
enum DesktopToolHumanDetailFormatter {
    struct DetailItem: Equatable, Sendable {
        let label: String
        let value: String
    }

    private static let ignoredKeys: Set<String> = [
        "deviceId", "targetDeviceId", "target_device_id", "callId", "call_id",
        "orchestrationId", "requestId", "request_id", "conversationId", "conversation_id",
        "relayId", "relay_id", "attachmentId", "dataBase64", "data_base64", "data_base_64",
        "ttlSeconds", "ttl_seconds"
    ]

    private static let knownEnglishToolNames: [String] = [
        "device_list", "send_to_device", "device_call", "device_screen_snapshot", "device_screen_record",
        "device_send_file", "handoff_to_device", "delegate_to",
        "relay_send_to_device", "relay_list_inbox", "relay_receive_item",
        "terminal_exec", "workspace_file_write", "workspace_file_read", "workspace_file_list",
        "workspace_artifact_delete", "mcp_call_tool", "mcp_describe_tool", "mcp_list",
        "plugin_install", "plugin_import", "plugin_list", "plugins_list", "plugin_sdk", "plugin_read", "plugin_trigger_control", "plugin_validate", "plugin_test", "plugin_enable", "plugin_disable", "plugin_delete", "subagent_dispatch", "interrupt_agent",
        "search_web", "scrape_web", "exa_search", "exa_contents", "exa_answer", "exa_find_similar",
        "memory_tool", "app_config", "data_manage", "ask_user", "mac_run_task", "mac_open_url", "android_virtual_screen_run"
    ]

    static func humanTitle(for toolName: String, arguments: String) -> String {
        let sample = DesktopToolCall(id: "preview", name: toolName, input: arguments, output: "", status: .running)
        let activity = DesktopToolActivity(sample)
        var base = activity.title
        if base.hasPrefix("正在") { base = String(base.dropFirst(2)) }
        while base.hasSuffix("…") || base.hasSuffix("...") {
            if base.hasSuffix("…") { base.removeLast() }
            else { base.removeLast(3) }
        }
        let cleaned = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "执行操作" : cleaned
    }

    static func humanDetailItems(for toolName: String, arguments: String) -> [DetailItem] {
        let redactedInput = DesktopHistoryRedaction.redact(arguments)
        guard let data = redactedInput.data(using: .utf8),
              let args = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            if toolName == "subagent_dispatch" { return [] }
            let plain = sanitizeRawText(redactedInput)
            return plain.isEmpty ? [] : [DetailItem(label: "说明", value: clipped(plain, limit: 160))]
        }
        func str(_ keys: String...) -> String? {
            keys.lazy.compactMap { (args[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
        }
        var items: [DetailItem] = []

        switch toolName {
        case "subagent_dispatch":
            if let task = str("task") { items.append(DetailItem(label: "任务", value: clipped(task, limit: 160))) }
        case DesktopCrossDevicePhase2ToolNames.sendToDevice:
            let deviceName = DesktopToolActivity.resolvedDeviceName(
                for: str("deviceId", "targetDeviceId"),
                fallbackName: str("deviceName", "targetDeviceName")
            )
            items.append(DetailItem(label: "目标设备", value: deviceName))
            if let message = str("message") {
                items.append(DetailItem(label: "消息内容", value: clipped(message, limit: 200)))
            }
            if args["includeContext"] as? Bool == true {
                items.append(DetailItem(label: "附带背景", value: "附带当前对话近期背景"))
            }
            if let attachments = args["attachmentIds"] as? [String], !attachments.isEmpty {
                items.append(DetailItem(label: "附带文件", value: "\(min(attachments.count, 4)) 个附件"))
            }

        case CrossDeviceToolNames.deviceCall:
            let deviceName = DesktopToolActivity.resolvedDeviceName(
                for: str("deviceId", "targetDeviceId"),
                fallbackName: str("deviceName", "targetDeviceName")
            )
            items.append(DetailItem(label: "目标设备", value: deviceName))
            let subAction = DesktopToolActivity.humanSubToolAction(for: str("tool")) ?? "执行操作"
            items.append(DetailItem(label: "操作内容", value: subAction))
            if let nested = args["arguments"] as? [String: Any] {
                appendNestedHumanFields(nested, into: &items, limit: 4)
            }
            if let stepTitle = str("stepTitle", "orchestrationTitle") {
                items.append(DetailItem(label: "任务", value: clipped(stepTitle, limit: 120)))
            }

        case CrossDeviceToolNames.delegateTo:
            let target = str("target")?.lowercased()
            items.append(DetailItem(label: "执行位置", value: target == "mac" ? "Mac" : (target == "cloud" ? "Amber 云端" : "远端设备")))
            if let task = str("task") {
                items.append(DetailItem(label: "任务内容", value: clipped(task, limit: 200)))
            }

        case CrossDeviceToolNames.handoffToDevice:
            let deviceName = DesktopToolActivity.resolvedDeviceName(
                for: str("deviceId", "targetDeviceId"),
                fallbackName: str("deviceName", "targetDeviceName")
            )
            let isReturn = str("kind")?.lowercased() == DesktopHandoffKind.returnResult.rawValue
            items.append(DetailItem(label: "目标设备", value: deviceName))
            items.append(DetailItem(label: "方式", value: isReturn ? "把处理结果带回原对话" : "接力当前对话继续处理"))
            if let pending = str("pendingTask") {
                items.append(DetailItem(label: "待继续事项", value: clipped(pending, limit: 160)))
            }

        case CrossDeviceToolNames.deviceSendFile:
            let deviceName = DesktopToolActivity.resolvedDeviceName(
                for: str("deviceId", "targetDeviceId"),
                fallbackName: str("deviceName", "targetDeviceName")
            )
            items.append(DetailItem(label: "接收设备", value: deviceName))
            if let path = str("path") {
                items.append(DetailItem(label: "文件", value: (path as NSString).lastPathComponent))
            } else if str("attachmentId") != nil {
                items.append(DetailItem(label: "文件", value: "已选附件"))
            }

        case CrossDeviceToolNames.deviceScreenSnapshot:
            if let deviceId = str("deviceId", "targetDeviceId") {
                items.append(DetailItem(label: "目标设备", value: DesktopToolActivity.resolvedDeviceName(for: deviceId)))
            } else {
                items.append(DetailItem(label: "目标设备", value: "本机虚拟屏"))
            }

        case DesktopCrossDevicePhase2ToolNames.deviceScreenRecord:
            let deviceName = DesktopToolActivity.resolvedDeviceName(for: str("deviceId", "targetDeviceId"))
            items.append(DetailItem(label: "目标设备", value: deviceName))
            if let sec = (args["seconds"] as? NSNumber)?.intValue, sec > 0 {
                items.append(DetailItem(label: "录制时长", value: "\(sec) 秒"))
            }

        case CrossDeviceToolNames.relaySendToDevice:
            let platformName = str("targetPlatform", "target_platform").map(CrossDeviceCapabilityDisplay.platformName)
            let deviceName = DesktopToolActivity.resolvedDeviceName(
                for: str("deviceId", "targetDeviceId", "target_device_id"),
                fallbackName: str("deviceName", "targetDeviceName") ?? platformName
            )
            items.append(DetailItem(label: "目标设备", value: deviceName))
            if let filename = str("filename") {
                items.append(DetailItem(label: "文件", value: filename))
            } else if let path = str("path") {
                items.append(DetailItem(label: "文件", value: (path as NSString).lastPathComponent))
            } else if let text = str("text") {
                items.append(DetailItem(label: "内容", value: clipped(text, limit: 140)))
            }

        case "terminal_exec", "terminal_job_start":
            if let cmd = args["command"] as? String, !cmd.isEmpty {
                items.append(DetailItem(label: "命令", value: IOSCredentialRedactor.redactCredentials(cmd)))
            }

        case "workspace_file_write":
            if let path = str("path") {
                items.append(DetailItem(label: "文件", value: path))
            }
            if let content = args["content"] as? String {
                items.append(DetailItem(label: "写入大小", value: "\(content.count) 字"))
            }
            if args["overwrite"] as? Bool == true {
                items.append(DetailItem(label: "覆盖方式", value: "覆盖已有文件"))
            }

        case "workspace_artifact_delete":
            if let path = str("path") {
                items.append(DetailItem(label: "删除文件", value: path))
            }

        default:
            appendNestedHumanFields(args, into: &items, limit: 5)
        }

        return items.map { DetailItem(label: $0.label, value: IOSCredentialRedactor.redactCredentials($0.value)) }
    }

    static func humanOutputSummary(for toolName: String, output: String) -> String? {
        guard toolName != "subagent_dispatch" else { return nil }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let redacted = DesktopHistoryRedaction.redact(trimmed)
        if let data = redacted.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let extracted = extractHumanText(from: obj) {
                return clipped(extracted, limit: 220)
            }
            if let err = obj["error"] as? [String: Any], let msg = (err["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
                return "未完成：\(clipped(msg, limit: 180))"
            }
            if let ok = obj["ok"] as? Bool {
                if !ok { return "操作未能完成" }
                if obj["awaitingReply"] as? Bool == true || obj["roundtripId"] != nil {
                    let targetName = (obj["targetDeviceName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return targetName.isEmpty ? "已发出，等待对方回复" : "已发给 \(targetName)，等待对方回复"
                }
                if obj["handoffId"] != nil { return "已送出对话接力" }
                if obj["relayId"] != nil || obj["lanTicketId"] != nil { return "文件已发送" }
                if obj["imageRef"] != nil { return "已获取屏幕画面" }
                return "已完成"
            }
            if let status = (obj["status"] as? String)?.lowercased() {
                switch status {
                case "completed", "ok", "done": return "已完成"
                case "pending", "running": return "已送出，等待对方设备完成"
                case "failed", "error": return "操作未能完成"
                default: break
                }
            }
            return "已完成"
        }
        if redacted.first == "[" {
            if let data = redacted.data(using: .utf8),
               let arr = (try? JSONSerialization.jsonObject(with: data)) as? [Any] {
                if toolName == CrossDeviceToolNames.deviceList {
                    return "共发现 \(arr.count) 台设备"
                }
                return "已返回 \(arr.count) 项结果"
            }
        }
        let cleaned = sanitizeRawText(redacted)
        return cleaned.isEmpty ? nil : clipped(cleaned, limit: 220)
    }

    @MainActor
    static func rawReturnBody(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // A return_result is assistant prose, including structured data. Only a bare
        // acceptance packet can stand in for an answer on the legacy wire.
        if text.first == "{", let fields = try? JSONDecoder().decode([String: CrossDeviceJSONValue].self, from: Data(text.utf8)),
           fields.count == 1, fields["accepted"] == .bool(true) || fields["callId"]?.stringValue != nil {
            return ""
        }
        return IOSCredentialRedactor.redactCredentials(text)
    }

    static func remoteAssistantBody(_ raw: String, toolName: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if (text.first == "{" && text.last == "}") || (text.first == "[" && text.last == "]") {
            return humanOutputSummary(for: toolName, output: text) ?? ""
        }
        return IOSCredentialRedactor.redactCredentials(text)
    }

    static func sanitizeApprovalText(_ raw: String, fallbackTitle: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallbackTitle }
        if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) {
            return fallbackTitle
        }
        var cleaned = IOSCredentialRedactor.redactCredentials(trimmed)
        for toolName in knownEnglishToolNames {
            if cleaned.contains(toolName) {
                let replacement = humanTitle(for: toolName, arguments: "{}")
                cleaned = cleaned.replacingOccurrences(of: toolName, with: replacement)
            }
        }
        return cleaned
    }

    fileprivate static func extractHumanText(from obj: [String: Any]) -> String? {
        for key in ["detailText", "answer", "reply", "text", "output", "summary", "message"] {
            if let s = (obj[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty,
               !(s.hasPrefix("{") && s.hasSuffix("}")),
               !(s.hasPrefix("[") && s.hasSuffix("]")) {
                return IOSCredentialRedactor.redactCredentials(s)
            }
        }
        if let nested = obj["result"] as? [String: Any] {
            return extractHumanText(from: nested)
        }
        return nil
    }

    private static func appendNestedHumanFields(_ dict: [String: Any], into items: inout [DetailItem], limit: Int) {
        let labelMap: [String: String] = [
            "task": "任务内容", "query": "搜索词", "url": "网址", "path": "文件路径",
            "command": "命令", "title": "标题", "summary": "摘要", "name": "名称",
            "text": "内容", "content": "内容", "message": "消息", "date": "日期",
            "prompt": "指令", "instruction": "说明", "target": "目标", "seconds": "时长（秒）"
        ]
        for key in dict.keys.sorted() {
            if items.count >= limit { break }
            if ignoredKeys.contains(key) { continue }
            guard let label = labelMap[key] else { continue }
            let val = dict[key]
            if let str = (val as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
                items.append(DetailItem(label: label, value: clipped(str, limit: 160)))
            } else if let num = val as? NSNumber {
                items.append(DetailItem(label: label, value: num.stringValue))
            }
        }
    }

    private static func sanitizeRawText(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") { return "" }
        return trimmed
    }

    private static func clipped(_ raw: String, limit: Int) -> String {
        let collapsed = IOSCredentialRedactor.redactCredentials(raw).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.count > limit ? String(collapsed.prefix(limit - 1)) + "…" : collapsed
    }
}

extension MacGatewayStore {
    /// Shared Apple receipt classification needs the actual answer, without a synthetic success fallback.
    static func readableCrossDeviceAnswer(_ value: CrossDeviceJSONValue?) -> String? {
        if let fields = value?.objectValue {
            return DesktopToolHumanDetailFormatter.extractHumanText(from: fields.mapValues(\.foundationObject))
        }
        guard let text = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        if text.first == "{" || text.first == "[", (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil {
            return nil
        }
        return IOSCredentialRedactor.redactCredentials(text)
    }
}
