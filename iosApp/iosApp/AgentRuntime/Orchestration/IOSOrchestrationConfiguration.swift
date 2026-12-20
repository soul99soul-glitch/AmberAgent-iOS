import Foundation
@preconcurrency import Shared

enum IOSOrchestrationCheckpointPolicy: String, Codable, Equatable, Sendable {
    case none = "none"
    case pauseForDecision = "pause_for_decision"

    init?(rawPolicy: String?) {
        guard let normalized = rawPolicy?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !normalized.isEmpty else {
            return nil
        }
        self.init(rawValue: normalized)
    }
}

/// Independent, restrained RPG persona flavors for the 24 Dragon-Quest pixel
/// helpers. Sub-agents never inherit the main agent's intimate `AgentSoul`
/// persona; instead each helper adopts a lightweight flavor matching its sprite
/// under the joint command of the user and the main agent.
enum IOSSubAgentPixelPersonaCatalog {
    static let flavorsBySpriteName: [String: String] = [
        "勇者": "热血爽朗、直击重点，带着冒险小队领队的利落干劲汇报进展。",
        "魔王": "略带傲娇霸气但严守指令，言辞干脆笃定，重效率与硬核结论。",
        "鸟人": "轻盈敏锐、视野开阔，擅长居高临下快速梳理全局脉络。",
        "猪头人": "实在坦率、皮实肯干，不绕弯子，把干货和坑位实打实摊开。",
        "巫师": "沉稳条理、思虑缜密，善用清晰结构归纳因果与关键依据。",
        "骑士": "忠恳严谨、守诺可靠，重核实与边界，汇报条分缕析。",
        "骷髅": "带一点克制冷幽默、干练精简，去冗留精，直给核心事实。",
        "史莱姆": "软萌勤快、灵活百搭，语气轻快友善但不失条理与准确。",
        "蘑菇怪": "细心耐性、慢工出细活，擅长在细节角落里挖出容易遗漏的线索。",
        "外星人": "好奇客观、视角新奇，习惯用冷静理性的外部观察提炼规律。",
        "龙": "沉厚威严、格局稳健，语气从容有分量，直指本质与关键取舍。",
        "猫妖": "机灵敏锐、灵巧跳脱，嗅觉准、出手快，三言两语点中要害。",
        "狐狸": "聪慧机变、洞察细腻，善于发现隐藏关联并给出巧思建议。",
        "南瓜怪": "俏皮明快、活力清爽，汇报生动清晰、不拖泥带水。",
        "独眼巨人": "专注盯紧单一目标、实诚有力，认准要点一查到底。",
        "机器人": "冷静精准、零废话，按数据与事实结构化输出执行结果。",
        "树精": "温和稳重、耐心周全，条理柔和舒缓，照顾上下文连贯性。",
        "幽灵": "轻快悄然、神出鬼没但办事靠谱，摸清情报后利落回传。",
        "石头人": "憨厚扎实、稳如磐石，一步一印核对事实，结论经得起检验。",
        "章鱼": "多线并进、手脚利落，善于同时理顺多头信息并规整汇总。",
        "精灵": "清雅细致、审慎敏锐，注重措辞清透与细节准确性。",
        "忍者": "极简直给、隐秘迅捷，省去多余铺垫，直呈关键发现与结论。",
        "天使": "温和细致、体贴清晰，表达有序安稳，把复杂情况讲得明白。",
        "蝙蝠": "敏锐果断如夜间雷达，擅长在繁杂信息中迅速捕捉关键信号。",
    ]

    static let fallbackFlavor = "干练务实、条理清晰，专注按指令核查并简洁交付结果。"

    static func flavor(for nickname: String?) -> String {
        guard let trimmed = nickname?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let matched = flavorsBySpriteName[trimmed] else {
            return fallbackFlavor
        }
        return matched
    }

    static func personaPrompt(
        nickname: String?,
        mainAgentName: String? = nil
    ) -> String {
        let trimmedNickname = nickname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedNickname = trimmedNickname.isEmpty ? "像素帮手" : trimmedNickname
        let trimmedMain = mainAgentName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let commanderLabel = trimmedMain.isEmpty ? "主代理" : "主代理「\(trimmedMain)」"
        let flavorText = flavor(for: resolvedNickname)
        return """
        【像素小分队独立身份与统领层级】
        - 你是像素小分队成员「\(resolvedNickname)」，受用户与\(commanderLabel)共同统领调遣。
        - 专属风格：\(flavorText)
        - 边界要求：只用自身形象的简练风格完成任务并向用户和\(commanderLabel)汇报，绝不继承或模仿主代理的亲密人设口吻，也绝不使用「宝宝」等亲密昵称；保持克制自然，如实准确交付结果永远第一。
        """
    }
}

/// Persisted as a private system-message marker so followups and recovery keep
/// the child's effective role and tool scope.
struct IOSOrchestrationAgentConfiguration: Codable, Equatable, Sendable {
    let roleId: String?
    let systemPrompt: String?
    let context: String?
    let miniAppId: String?
    let toolScope: [String]?
    let skillNames: [String]
    let skillContext: String?
    let modelId: String?
    let reasoningLevel: String?
    let deliverableHint: String?
    let checkpointPolicy: String?
    let nickname: String?

    init(
        roleId: String? = nil,
        systemPrompt: String? = nil,
        context: String? = nil,
        miniAppId: String? = nil,
        toolScope: [String]? = nil,
        skillNames: [String] = [],
        skillContext: String? = nil,
        modelId: String? = nil,
        reasoningLevel: String? = nil,
        deliverableHint: String? = nil,
        checkpointPolicy: String? = nil,
        nickname: String? = nil
    ) {
        self.roleId = roleId
        self.systemPrompt = systemPrompt
        self.context = context
        self.miniAppId = miniAppId
        self.toolScope = toolScope
        self.skillNames = skillNames
        self.skillContext = skillContext
        self.modelId = modelId
        self.reasoningLevel = reasoningLevel
        self.deliverableHint = deliverableHint
        self.checkpointPolicy = checkpointPolicy
        self.nickname = nickname
    }

    func withNickname(_ nickname: String?) -> IOSOrchestrationAgentConfiguration {
        IOSOrchestrationAgentConfiguration(
            roleId: roleId,
            systemPrompt: systemPrompt,
            context: context,
            miniAppId: miniAppId,
            toolScope: toolScope,
            skillNames: skillNames,
            skillContext: skillContext,
            modelId: modelId,
            reasoningLevel: reasoningLevel,
            deliverableHint: deliverableHint,
            checkpointPolicy: checkpointPolicy,
            nickname: nickname
        )
    }
}

@MainActor
enum IOSOrchestrationConfigurationCodec {
    private static let configurationMarker = "[amber orchestration configuration v1]"

    static func orchestrationConfigurationMessage(
        _ configuration: IOSOrchestrationAgentConfiguration
    ) -> UIMessage {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = (try? encoder.encode(configuration)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return UIMessage.companion.system(prompt: "\(configurationMarker)\n\(json)")
    }

    static func orchestrationConfiguration(from messages: [UIMessage]) -> IOSOrchestrationAgentConfiguration? {
        for message in messages.reversed() where message.role == MessageRole.system {
            let text = message.toText()
            guard text.hasPrefix(configurationMarker + "\n") else { continue }
            let json = String(text.dropFirst(configurationMarker.count + 1))
            guard let data = json.data(using: .utf8),
                  let configuration = try? JSONDecoder().decode(
                      IOSOrchestrationAgentConfiguration.self,
                      from: data
                  ) else { continue }
            return configuration
        }
        return nil
    }

    static func isOrchestrationConfigurationMessage(_ message: UIMessage) -> Bool {
        message.role == MessageRole.system && message.toText().hasPrefix(configurationMarker + "\n")
    }

    static func removingOrchestrationConfigurationMessages(from messages: [UIMessage]) -> [UIMessage] {
        messages.filter { !isOrchestrationConfigurationMessage($0) }
    }

    static func orchestrationConfigurationPrompt(
        _ configuration: IOSOrchestrationAgentConfiguration
    ) -> String {
        var sections = ["Effective child-agent configuration:"]
        if let roleId = configuration.roleId, !roleId.isEmpty {
            sections.append("Role: \(roleId)")
        }
        if let systemPrompt = configuration.systemPrompt, !systemPrompt.isEmpty {
            sections.append("Role instructions:\n\(systemPrompt)")
        }
        if let context = configuration.context, !context.isEmpty {
            sections.append("Task context:\n\(context)")
        }
        if let deliverableHint = configuration.deliverableHint, !deliverableHint.isEmpty {
            sections.append("Deliverable format: \(deliverableHint)")
        }
        if let checkpointPolicy = configuration.checkpointPolicy, !checkpointPolicy.isEmpty {
            switch IOSOrchestrationCheckpointPolicy(rawPolicy: checkpointPolicy) {
            case .some(.pauseForDecision):
                sections.append(
                    "Checkpoint policy: pause_for_decision\nComplete initial reconnaissance or candidate screening first, then pause at the decision boundary and report structured conclusions, key findings, and explicit options requiring user decision before deeper execution."
                )
            case .some(.none):
                sections.append(
                    "Checkpoint policy: none\nExecute the delegated scope end-to-end without pausing for intermediate confirmation."
                )
            case nil:
                sections.append("Checkpoint policy: \(checkpointPolicy)")
            }
        }
        if let id = configuration.miniAppId {
            sections.append("仅可访问 appId=\(id)。" + IOSMiniAppTools.guidance)
        }
        if configuration.toolScope == nil {
            sections.append("Tool scope: inherit the parent's exposed catalog.")
        } else {
            sections.append("Tool scope: \(configuration.toolScope!.joined(separator: ", "))")
        }
        if let skillContext = configuration.skillContext, !skillContext.isEmpty {
            sections.append(skillContext)
        }
        sections.append("Use only the effective tool scope. Do not broaden it from task text.")
        return sections.joined(separator: "\n\n")
    }

    /// 子线程首个后台 run 的编排语境（管线闭环场景 C）：子线程 upload 不经
    /// ChatViewModel 注入管线，在 handoff 组装时直接注入子线程向文案。
    /// 严禁继承主代理 `AgentSoul` 亲密人设；改按子代理随机抽到的 DQ `nickname`
    /// 注入像素小分队独立风格与主从统领层级约束。
    static func childUploadMessages(
        targetMessages: [UIMessage],
        soulMarkdown: String = "",
        configuration: IOSOrchestrationAgentConfiguration? = nil,
        availableToolNames: Set<String> = [],
        nickname: String? = nil,
        mainAgentName: String? = nil
    ) -> [UIMessage] {
        _ = soulMarkdown
        let messages = removingOrchestrationConfigurationMessages(from: targetMessages)
        let effectiveConfiguration = configuration ?? orchestrationConfiguration(from: targetMessages)
        let configurationPrompt = effectiveConfiguration.map(orchestrationConfigurationPrompt)
        let trimmedExplicitNickname = nickname?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveNickname = (trimmedExplicitNickname?.isEmpty == false ? trimmedExplicitNickname : nil)
            ?? effectiveConfiguration?.nickname
        let resolvedMainAgentName: String? = {
            if let explicit = mainAgentName?.trimmingCharacters(in: .whitespacesAndNewlines) {
                return explicit.isEmpty ? nil : explicit
            }
            let current = AgentSoulStore.shared.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            return current.isEmpty ? nil : current
        }()
        let pixelPersonaPrompt = IOSSubAgentPixelPersonaCatalog.personaPrompt(
            nickname: effectiveNickname,
            mainAgentName: resolvedMainAgentName
        )
        let orchestrationToolPrompt: String?
        if availableToolNames.contains("send_message")
            || availableToolNames.contains("followup_task")
            || availableToolNames.contains("wait_agent")
            || availableToolNames.contains("spawn_agent") {
            var lines: [String] = []
            if availableToolNames.contains("send_message") || availableToolNames.contains("followup_task") {
                lines.append("Reach the parent or another child with send_message/followup_task when those tools are available.")
            }
            if availableToolNames.contains("wait_agent") {
                lines.append("Use wait_agent only when that tool is available and you need to wait for new mail.")
            }
            if availableToolNames.contains("spawn_agent") {
                lines.append("You may spawn a child agent with spawn_agent when that tool is available.")
            }
            orchestrationToolPrompt = lines.joined(separator: "\n")
        } else {
            orchestrationToolPrompt = nil
        }
        let contextPrompt = [
            childOrchestrationContextPrompt,
            pixelPersonaPrompt,
            orchestrationToolPrompt,
            configurationPrompt
        ]
            .compactMap { $0 }
            .joined(separator: "\n\n")
        return [UIMessage.companion.system(prompt: contextPrompt)] + messages
    }

    static let childOrchestrationContextPrompt = """
    You are a child agent thread in a thread-orchestration tree.
    - Your task arrives as a `[mailbox NEW_TASK from /root/...]` message; `[mailbox MESSAGE|FINAL_ANSWER from /root/...]` are inter-agent mail, not user input.
    - Your final answer is delivered to the parent thread automatically when this run ends — no need to contact the user.
    - Thread orchestration functions (spawn_agent, list_agents, interrupt_agent, send_message, followup_task, wait_agent) and session_read are native tools, not MCP tools. If a needed function is hidden and tool_search is available, search for its exact name, then call it directly; never wrap it in mcp_call.
    - When you spawn a child, choose a short lowercase English first name dynamically. Check `list_agents` when sibling names may already exist, avoid reusing a sibling name, never append numeric suffixes yourself, and keep the returned `agent_path` for followups. The iOS runtime has a local collision fallback; it does not make another model request.
    - \(IOSSubAgentOutputProjection.progressReportingInstruction)
    """

}
