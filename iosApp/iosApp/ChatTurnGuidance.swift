import Foundation

/// Shared by the iOS and Mac chat request builders. Never persisted as a model preference.
enum ChatTurnGuidance {
    // Ambiguous short requests (e.g. "继续") keep the model's normal effort.
    // Inspect only the triggering user text, before adding device and memory context.
    static func automaticLevel<Level>(
        for input: String, supported: [Level], name: (Level) -> String
    ) -> Level? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let preferences: [String]
        if text.prefix(241).count > 240 || text.range(
            of: #"分析|排查|排错|调试|修复|重构|代码|编程|脚本|根因|故障|崩溃|规划|分步|多步|调研|推导|论证|设计方案|制定.{0,8}计划|\x60{3}|\b(?:analy[sz]e|analysis|debug|bug|script|diagnose|troubleshoot|refactor|code|implement|research|plan|prove)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            preferences = ["high", "xhigh", "medium"]
        } else if text.count <= 24, text.range(
            of: #"^(?:你们?好|您好|嗨|哈[哈啰喽]+|早安?|(?:早上|上午|下午|晚上)好|晚安|在吗|在干嘛|你呢|最近怎么样|想你了|谢谢你?|辛苦了|好[的哒啊呀]?|行|可以|是的|嗯+|对的?|收到|明白了?|知道了|没问题|确认|不用了|hi|hey|hello|good (?:morning|night)|thanks|thank you|ok(?:ay)?|yes|no|got it)[呀啊哦啦呢吗~～!！?？。.，,\s]*$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            preferences = ["low", "off"]
        } else {
            return nil
        }
        for effort in preferences {
            if let level = supported.first(where: { name($0) == effort }) { return level }
        }
        return nil
    }

    static let desktop = "Mac 适合本地文件、代码、脚本和重型桌面任务。"
    static let phone = "手机适合贴身交互、随手记和手机操控。"
    static let routing = """
    尊重用户指定的设备。本机发起的任务没点名设备时，若其他在线端明显更合适，可自主调度，结果带回当前对话。只传获准的必要信息，私密本机数据不上云，遵守原有审批。
    """

    // Keep changing presence out of the stable system prefix. Never interpolate
    // remote device names or untrusted tool descriptions into the instructions.
    static func destinations(cloud: Bool, relay: Bool, peerPlatforms: [String]) -> String? {
        let platforms = Set(peerPlatforms.map { $0.lowercased() })
        var lines: [String] = []
        if cloud { lines.append("云端适合耗时联网调研、多步汇总和持续跟进，用 delegate_to(target=\"cloud\")。") }
        if !platforms.isDisjoint(with: ["mac", "macos"]) { lines.append(desktop) }
        if !platforms.isDisjoint(with: ["ios", "iphone", "android", "harmony", "harmonyos", "ohos"]) {
            lines.append(phone)
        }
        if !peerPlatforms.isEmpty {
            lines.append("先用 device_list 核对可达设备和权限，device_call 只调用已声明的能力。")
            lines.append(relay ? "对方已连上云端时，用 send_to_device 交给对方 Agent 办事。" : "当前仅可直连调用，不能转交对方 Agent。")
        }
        return lines.isEmpty ? nil : "当前在线可选 " + lines.joined()
    }

    static let maintenance = """
    遇到重复操作或反复记录饮食、开支、习惯、项目进度时，可主动提议用小应用或轻量插件。先查已有工具，授权内可直接按原 ID 和原数据键原地更新，保留旧数据，不重复新建同主题应用。
    """
}

#if os(iOS)
@preconcurrency import Shared

@MainActor
extension Settings {
    // Inspect the stored choice before resolveSessionDefaults turns AUTO into a concrete family default.
    func chatReasoningChoice(model: Model) -> ReasoningLevel {
        let assistant = getCurrentAssistant()
        if assistant.reasoningLevel != .auto_ { return assistant.reasoningLevel }
        if let remembered = assistant.rememberedReasoningLevelsByModelId[model.id.toHexDashString()],
           remembered != .auto_ { return remembered }
        return getModelGroupSessionDefault(model: model)?.reasoningLevel ?? .auto_
    }

    func chatReasoningLevel(model: Model, fallback: ReasoningLevel, messages: [UIMessage],
                            anchor: String?, adapt: Bool) -> ReasoningLevel {
        guard model.abilities.contains(.reasoning) else { return .off }
        guard adapt else { return fallback }
        let choice = chatReasoningChoice(model: model)
        guard choice == .auto_ else { return choice }
        guard let user = messages.last(where: {
            $0.role == .user && (anchor == nil || ChatMessageProjector.messageId(for: $0) == anchor)
        }), user.parts.allSatisfy({ $0 is UIMessagePart.Text }),
              !ChatRuntimeContextBuilder.isScheduledWakeConversation([user]) else { return fallback }
        var options = IosSettingsMutations.shared.currentAssistantReasoningLevels(settings: self)
        if let declared = getCurrentChatModel()?.supportedReasoningLevels {
            let allowed = Set(declared.map { $0.lowercased() })
            options.removeAll { !allowed.contains($0.name.lowercased()) }
        }
        return ChatTurnGuidance.automaticLevel(for: ChatRuntimeContextBuilder.realUserText(of: user),
                                               supported: options, name: { $0.name.lowercased() }) ?? fallback
    }
}

extension MacGatewayStore {
    var chatDestinations: String? {
        guard let connection, client != nil else { return nil }
        let peers = effectivePairedDevicesCapabilities.filter {
            $0.deviceId != connection.deviceId &&
                ((isReachable == true && $0.live) || peerDirectReadyDeviceIds.contains($0.deviceId))
        }
        return ChatTurnGuidance.destinations(
            cloud: cloudSessionHealth == .healthy, relay: isReachable == true && peers.contains(where: \.live),
            peerPlatforms: peers.map(\.platform)
        )
    }
}
#endif
