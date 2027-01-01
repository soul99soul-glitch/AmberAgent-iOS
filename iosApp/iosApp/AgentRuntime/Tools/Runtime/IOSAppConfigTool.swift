import Foundation
@preconcurrency import Shared

extension ChatToolRuntime {
    private var preferences: [String: (String, Any)] {
        typealias D = IOSDisplayPreferenceKeys
        return [
            "pasteLongTextAsFile": (D.pasteLongTextAsFile, false),
            "pasteLongTextThreshold": (D.pasteLongTextThreshold, IOSChatRenderPreferences.defaultTextThreshold),
            "fontScale": (D.fontScale, 1.0), "chatFont": (D.chatFont, IOSChatFont.default.rawValue),
            "agentName": (D.agentName, true), "autoExpandThinking": (D.autoExpandThinking, true),
            "followGeneration": (D.followGeneration, true), "activityIslandEdgeGlow": (D.activityIslandEdgeGlow, false),
            "completionHaptic": (D.completionHaptic, true), "injectCurrentTimePerTurn": (D.injectCurrentTimePerTurn, true),
            "replyDeliveryMode": (D.replyDeliveryMode, IOSChatReplyDeliveryMode.default.rawValue),
            "appearance": (IOSAppearancePreferenceKeys.mode, IOSAppearanceMode.system.rawValue),
            "language": (IOSAppLanguagePreference.defaultsKey, IOSAppLanguage.system.rawValue),
            "miniAppSystemCapabilities": (IOSMiniAppBridgePolicy.systemCapabilitiesPreferenceKey, true),
            "completionNotifications": (IOSAppleIntegrationPreferenceKeys.completionNotificationsEnabled, false)
        ]
    }

    private static let phoneModes: [String: IOSJevUseCase] = [
        "jevPhoneActionsMode": .phoneActions,
        "jevPhoneVerificationMode": .phoneVerification,
    ]

    // Each use case owns its scopes, including permission to transmit screenshots.
    private static let phoneScopes: [String: (IOSJevUseCase, IOSJevDataScope)] = [
        "jevPhoneTaskTextEnabled": (.phoneActions, .selectedTaskText),
        "jevPhoneContentEnabled": (.phoneActions, .phoneContent),
        "jevPhoneScreenshotsEnabled": (.phoneActions, .phoneScreenshots),
        "jevPhoneVerificationTaskTextEnabled": (.phoneVerification, .selectedTaskText),
        "jevPhoneVerificationContentEnabled": (.phoneVerification, .phoneContent),
        "jevPhoneVerificationScreenshotsEnabled": (.phoneVerification, .phoneScreenshots),
    ]

    private static let phoneDriverFields = ["phoneControlDriver"] + phoneModes.keys.sorted() + phoneScopes.keys.sorted()

    private var editableDomains: [String: [String]] {
        [
            "providers": ["name","base_url","enabled","api_key","chat_completions_path","use_response_api","slot","model_id"],
            "ssh_hosts": ["name","host","port","username","auth_method","password","private_key","passphrase","key_id","jump_profile_id","kind","type","require_user_presence","defaultProfileId"],
            "cloud": ["provider","model_id","base_url","api_key","backgroundLookup","searchSources","credentials"],
            "display": ["pasteLongTextAsFile", "pasteLongTextThreshold"],
            "settings": preferences.keys.sorted() + Self.phoneDriverFields +
                ["execJavaScriptEnabled","chatMaxToolResumeCount","terminalDefaultRuntime","terminalExperimentalRuntimesEnabled","phoneControl","phoneApplications","phoneConnectionMode","councilSeats",
                 "watchReplyLength","watchQuickAction","watchSelectedIDs","miniAppHostContext","miniAppHostWrite",
                 "enableWebSearch","searchResultSize","dynamicSubAgents"],
            "models": ["slot","model_id","reasoning"],
            "memory": ["core","shortTerm","longTerm","extraction","runOnlyOnCharging","runOnlyOnIdle","dreamMaintenance","dreamModel",
                       "maxItems","maxPromptChars","residentBudget","maxDailyRuns","dreamMaxDailyRuns"],
            "execution": ["chatMaxToolResumeCount","liveActivity","execJavaScriptEnabled","subAgentTimeoutMinutes","subAgentMaxConcurrentRuns"],
            "extensions": IOSEditableTool.extensionFields,
            "search": ["enableWebSearch","searchResultSize","duckDuckGo","bing","jina","googleWebViewFallback"],
            "sync": ["chat","memory","fullMemory","clipboard","deviceStatus","miniApps","blocks","screenSnapshot","workspaceArtifacts"],
            "proactive": ["heartbeatIntervalMinutes","heartbeatMaxDigsPerDay","heartbeatMaxTokensPerDay",
                          "heartbeatMaxDeliveriesPerDay","pulseEnabled","pulseTime","quietHoursEnabled","quietHoursStart","quietHoursEnd","dailyMaxPushes",
                          "dailyMaxNotifications","commitmentExtractionEnabled","autoReactionsEnabled"],
            "voice_tts": ["dashScopeVoice","personaKey","autoReadout","speakerPrivacy","activeTtsProfileId","systemSpeechSpeed","callEngineMode","codexRealtimeVoice","geminiLiveVoice","geminiLiveModel","companionNearFieldMode","callInterruptMode","asrMode","mediaAsrMode","cloudAsrBaseUrl","cloudAsrModel","cloudAsrLinkedProviderId","showLiveTranscriptInCall","customVocabulary","cloudAsrApiKey","geminiLive","profile","api_key"],
            "jev": ["apiStyle","endpoint","providerModel","pinnedModelVersion","modes","api_key"],
            "persona_bots": ["name","instructions","tagline","avatarEmoji","avatarPath","userAddressing","avatarPresetId"],
            "permissions": ["mode","autoApprovalGate","policies"],
            "rules_automation": ["kind","title","instruction","scope","prompt","fire_at","event","requires_foreground","interval_minutes","watch_condition","stop_when_triggered"]
        ]
    }

    func appConfig(_ action: String, _ args: Fields, _ pending: ChatPendingToolApproval,
                   gateway: MacGatewayStore = .shared, reviewedCloud: IOSCloudConfigSnapshot? = nil,
                   voiceLockFiles: VoiceLockFiles = .local) async throws -> Fields {
        if action == "list_domains" { return ["ok": true, "domains": editableDomains] }
        if args["domain"] as? String == "extensions" { return try await extensionConfig(action, args, pending) }
        guard let domain = args["domain"] as? String, let fields = editableDomains[domain],
              ["get","set","upsert","delete"].contains(action) else { return ["ok": false, "status": "unsupported"] }
        let id = args["id"] as? String
        var values = args["values"] as? Fields ?? [:]
        let deleting = action == "delete"
        let unsupported = Set(values.keys).subtracting(fields)
        guard unsupported.isEmpty else { return ["ok": false, "status": "unsupported", "fields": unsupported.sorted()] }
        guard action == "get" || deleting || !values.isEmpty else { throw InvalidEdit("请按 fields 提供 values") }
        if ["memory", "sync", "execution"].contains(domain) {
            // JSON booleans and 0/1 both bridge through NSNumber. Never treat numeric inputs as consent.
            let counts: Set<String> = ["maxItems","maxPromptChars","maxDailyRuns","dreamMaxDailyRuns",
                                       "chatMaxToolResumeCount","subAgentTimeoutMinutes","subAgentMaxConcurrentRuns"]
            for (key, value) in values where key != ResidentMemoryBudget.field {
                guard let number = value as? NSNumber,
                      counts.contains(key) != (CFGetTypeID(number) == CFBooleanGetTypeID())
                else { throw InvalidEdit("设置值类型无效 \(key)") }
            }
        }
        guard !deleting || ["providers","ssh_hosts","voice_tts","persona_bots","rules_automation","cloud"].contains(domain),
              !deleting || domain == "cloud" || id?.isEmpty == false else { throw InvalidEdit("请指定可删除项的 id") }
        let cloud = gateway.slot(for: .cloud)
        if domain == "proactive", cloud.client == nil {
            return ["ok": false, "status": "requires_user_action", "error": "请先连接云端"]
        }
        if domain == "cloud" {
            let current = try await cloud.refreshForTool()
            if let reviewedCloud, !current.hasSameVersion(as: reviewedCloud) {
                throw InvalidEdit("云端或配置版本已变更，请重新确认")
            }
        }
        let before = try await readConfig(domain, id: id, cloud: cloud)
        if action == "get" {
            let tips = [
                "ssh_hosts": "id 选主机或密钥，kind=key 新建或导入密钥。凭据仅显示配置状态。",
                "models": "slot 和 model_id 使用 slots 中的角色和模型 UUID，voice、automation 传空字符串跟随对话。reasoning 为 chat、voice、automation、compression、vision 到思考等级的映射。",
                "providers": "指定 id 修改服务商。用 slot 和 model_id 切换模型。",
                "cloud": "云端仅报告密钥状态。credentials 按键名写入，空串清除。delete 清除主模型密钥。",
                "display": "长文本转为附件默认关闭。阈值 100–10000 字，步长 100，默认 1000。超过才转为 .txt。",
                "settings": "watchQuickAction 使用 id、title、prompt 或 id、delete=true。replyDeliveryMode 选 live 或 segmented。phoneControlDriver 选 main_llm 或 decision_first，手机判断模式选 off、shadow 或 active。操作与效果检查的任务文字、界面文字和截图权限分别设置。",
                "memory": "residentBudget 为常驻注入字数，传 default 恢复默认，锁定后仅用户可改。动态召回 maxItems 为 1–40，maxPromptChars 为 256–12000。maxDailyRuns 和 dreamMaxDailyRuns 分别为每日自动提炼和整理次数上限。",
                "sync": "clipboard 允许已配对设备在前台按需读写剪贴板。局域网加速由系统自动选择。",
                "execution": "chatMaxToolResumeCount 是每轮工具循环上限，可选 \(SettingsStore.chatMaxToolResumeCountOptions)。子代理支持 1–60 分钟、1–10 路并发。",
                "voice_tts": "音视频转写 mediaAsrMode 可选 online_first（默认）、local_first、local_only。全能模式 asrMode 可选 on_device_preferred、gemini_transcribe_live、qwen_audio_4_asr。dashScopeVoice 可按需提供 model、voice、workspaceID、region（cn-beijing 或 ap-southeast-1）、vad（semantic_vad 或 server_vad），下次通话生效。personaKey 可选仅耳机带人设、始终带人设、始终中性。陪伴拾音 companionNearFieldMode 可选 off、agcOff、nearFieldGate（默认）、voiceLock（需本机下载模型和录制样音），标准语音、Gemini Live 和百炼陪伴中即时生效。callInterruptMode 可用 auto、headphones_only、push_to_talk。customVocabulary 为 Gemini 转写词表。profile 用 name、provider、model、baseUrl、voiceId，api_key 放在 profile 外。",
                "persona_bots": "id=main 指主化身，无 id 新建专职助手。专职助手 avatarPath 填 /workspace 图片路径，更换时填写新路径，空字符串恢复默认。",
                "rules_automation": "规则用 instruction；新计划用 kind=task、prompt 和 ISO8601 fire_at 或 event。delete 归档规则或取消计划。",
                "jev": "apiStyle 可选 \(IOSJevAPIStyle.allCases.map(\.rawValue).joined(separator: "、"))。endpoint 填域名或完整接口地址，空串恢复默认。modes 按场景填写 off、shadow 或 active。"
            ]
            return ["ok": true, "fields": fields, "values": before, "hint": tips[domain] ?? ""]
        }
        guard (action != "set" || id != nil || !["providers","ssh_hosts","persona_bots"].contains(domain) || values["slot"] != nil || values["defaultProfileId"] != nil) else { throw InvalidEdit("修改已有项需要 id，新建请用 upsert") }
        var result: Fields = [:]
        switch domain {
        case "proactive":
            guard let client = cloud.client else { throw InvalidEdit("请先连接云端") }
            let patch = try JSONDecoder().decode(CloudProactiveRestraintPatch.self, from: JSONSerialization.data(withJSONObject: values))
            guard !values.values.contains(where: { $0 is NSNull }) else { throw InvalidEdit("巡检设置不能为空") }
            if let minutes = patch.heartbeatIntervalMinutes, minutes != 0 && !(15...1440).contains(minutes) {
                throw InvalidEdit("心跳间隔为 0 或 15–1440 分钟")
            }
            for time in [patch.quietHoursStart, patch.quietHoursEnd, patch.pulseTime].compactMap({ $0 }) {
                guard time.wholeMatch(of: /([01][0-9]|2[0-3]):[0-5][0-9]/) != nil else { throw InvalidEdit("时间格式为 HH:mm") }
            }
            _ = try await client.updateProactiveRestraint(patch)
            guard cloud.client === client else { throw InvalidEdit("云端已切换，请重新核对设置") }
        case "settings", "search", "display": try await writeSettings(values)
        case "models":
            if let levels = values["reasoning"] as? [String: String] {
                guard values.count == 1, !levels.isEmpty else { throw InvalidEdit("请单独设置 reasoning") }
                for (key, raw) in levels {
                    if key == "chat" {
                        guard let level = ComposerReasoningOption(rawValue: raw),
                              sharedSettings.currentAssistantReasoningLevels().contains(level.reasoningLevel)
                        else { throw InvalidEdit("当前对话模型不支持该等级") }
                    } else {
                        guard let slot = TaskModelSlot(rawValue: key),
                              raw == TaskModelSlot.follow || slot.options(in: sharedSettings.snapshot, defaults: sharedSettings.defaults)
                                .contains(where: { $0.rawValue == raw })
                        else { throw InvalidEdit("辅助模型不支持该思考等级") }
                    }
                }
                for (key, raw) in levels {
                    if let slot = TaskModelSlot(rawValue: key) { sharedSettings.defaults.set(raw, forKey: slot.key) }
                    else if let level = ComposerReasoningOption(rawValue: raw) {
                        sharedSettings.updateCurrentAssistantReasoningLevel(level.reasoningLevel)
                    }
                }
            } else {
                guard values.count == 2, values["slot"] is String, values["model_id"] is String else {
                    throw InvalidEdit("需要 slot 和 model_id")
                }
                result = try configResult(await providerConfigToolService.execute(
                    toolName: "settings_set_model_slot", argumentsJSON: IOSWorkspaceStore.json(values)))
            }
        case "memory":
            if let error = sharedSettings.residentBudget.validateAgentPatch(&values) { return error }
            let rest = values.filter { $0.key != ResidentMemoryBudget.field }
            if !rest.isEmpty { try writeMemory(rest) }
            if let chars = values[ResidentMemoryBudget.field] as? Int { sharedSettings.residentBudget.set(chars) }
        case "execution": try writeExecution(values)
        case "sync":
            guard let flags = values as? [String: Bool] else { throw InvalidEdit("需要布尔值") }
            if cloud.connection == nil, !Set(flags.keys).isDisjoint(with: ["chat","memory","fullMemory"]) {
                return ["ok": false, "status": "requires_user_action", "error": "请先配对云端"]
            }
            for (key, enabled) in flags {
                switch key {
                case "chat": cloud.setChatSync(enabled)
                case "memory": cloud.setCloudMemorySyncEnabled(enabled)
                case "fullMemory": cloud.setFullMemorySync(enabled)
                case "clipboard": cloud.deviceToolConsent.clipboard = enabled
                case "deviceStatus":
                    cloud.deviceToolConsent.deviceStatus = enabled
                    cloud.setShareLiveDevicePresence(enabled)
                case "miniApps": cloud.deviceToolConsent.miniApps = enabled
                case "blocks": cloud.deviceToolConsent.blocks = enabled
                case "screenSnapshot": cloud.deviceToolConsent.screenSnapshot = enabled
                case "workspaceArtifacts": cloud.setShareWorkspaceArtifacts(enabled)
                default: throw InvalidEdit("未知同步字段")
                }
            }
        case "permissions": try writePermissions(values)
        case "jev": try writeJev(values)
        case "voice_tts":
            if !deleting, values["companionNearFieldMode"] as? String == CompanionNearFieldMode.voiceLock.rawValue {
                let state = await voiceLockFiles.status()
                guard state.ready else {
                    return ["ok": false, "status": "requires_user_action", "reason": "voice_lock_not_ready",
                            "modelReady": state.model, "sampleReady": state.sample,
                            "error": "请在「语音与朗读 → 陪伴拾音」" + state.action]
                }
            }
            try writeVoice(values, id: id, deleting: deleting)
        case "providers":
            if deleting, let id {
                guard sharedSettings.removeProvider(providerId: id) else { throw InvalidEdit("无法删除服务商") }
            } else {
                if values["slot"] != nil || values["model_id"] != nil {
                    guard values.count == 2, values["slot"] is String, values["model_id"] is String else {
                        throw InvalidEdit("请单独指定 slot 和 model_id")
                    }
                } else if id == nil, values["enabled"] != nil || values["use_response_api"] != nil {
                    throw InvalidEdit("请创建后按 id 更新 enabled 或 use_response_api")
                }
                var input = values
                input["provider_id"] = id
                let tool = values["slot"] != nil ? "settings_set_model_slot" : id == nil ? "provider_config_create" : "provider_config_apply"
                let response = await providerConfigToolService.execute(toolName: tool, argumentsJSON: IOSWorkspaceStore.json(input))
                result = try configResult(response)
            }
        case "ssh_hosts":
            if let target = values["defaultProfileId"] as? String {
                guard !deleting, values.count == 1, settingsStore.sshProfiles.contains(where: { $0.id == target }) else { throw InvalidEdit("默认 SSH 主机无效") }
                settingsStore.sshDefaultProfileId = target
                break
            }
            var input = values
            let key = input.removeValue(forKey: "kind") as? String == "key" || settingsStore.sshKeys.contains { $0.id == id }
            input[key ? "key_id" : "profile_id"] = id
            let json = IOSWorkspaceStore.json(input)
            let response = key
                ? IOSSSHKeyToolExecutor.execute(toolName: deleting ? "ssh_key_delete" : values["private_key"] == nil ? "ssh_key_generate" : "ssh_key_import", argumentsJSON: json, settingsStore: settingsStore)
                : IOSSSHProfileToolExecutor.execute(toolName: deleting ? "ssh_profile_delete" : id == nil ? "ssh_profile_create" : "ssh_profile_update", argumentsJSON: json, settingsStore: settingsStore)
            result = try configResult(response)
        case "persona_bots":
            try await Self.writePersona(values, id: id, deleting: deleting, bots: .shared,
                                        workspace: workspaceStore, soul: agentSoulStore ?? .shared,
                                        canReadWorkspace: isToolCapabilityEnabledNow("workspace_file_read", policy: pending.executionPolicy))
        case "cloud": try await writeCloud(values, deleting: deleting, cloud: cloud, before: before)
        default: try await writeRule(values, id: id, deleting: deleting, pending: pending)
        }
        let after = try await readConfig(domain, id: id, cloud: cloud)
        let changed = Set(before.keys).union(after.keys).filter { key in
            guard let old = before[key] as? NSObject else { return true }
            return !old.isEqual(after[key])
        }
        func summary(_ snapshot: Fields) -> Fields {
            if let slot = values["slot"] as? String, let slots = snapshot["slots"] as? Fields {
                return ["slot": slot, "model": slots[slot.lowercased()] ?? NSNull()]
            }
            var out: Fields = [:]
            for key in changed.union(values.keys.filter { snapshot[$0] != nil }) {
                let value = snapshot[key] ?? NSNull()
                if let rows = value as? [Fields] {
                    out[key] = rows.count == 1 && id != nil ? rows[0] as Any : rows.map { $0["id"] ?? $0["name"] ?? "" }
                } else { out[key] = value }
            }
            return out
        }
        if let slot = values["slot"] as? String, let requested = values["model_id"] as? String {
            let slots = after["slots"] as? [String: Fields]
            let actual = slots?[slot.lowercased()]?["model_id"] as? String
            guard actual?.caseInsensitiveCompare(requested) == .orderedSame else {
                return ["ok": false, "error": "模型槽回读不一致", "before": summary(before), "after": summary(after)]
            }
        }
        if ["memory", "search", "sync", "proactive", "execution", "display"].contains(domain) ||
            domain == "voice_tts" && Set(values.keys).isSubset(of: ["mediaAsrMode","autoReadout","speakerPrivacy","personaKey","companionNearFieldMode","callInterruptMode","showLiveTranscriptInCall","customVocabulary"]) ||
            domain == "settings" && Set(values.keys).isSubset(of: preferences.keys) {
            let mismatch = values.keys.filter { !(values[$0] as? NSObject ?? NSNull()).isEqual(after[$0]) }
            if !mismatch.isEmpty { return ["ok": false, "error": "设置回读不一致", "fields": mismatch.sorted(), "after": summary(after)] }
        }
        if domain == "settings" {
            for key in ["terminalDefaultRuntime", "terminalExperimentalRuntimesEnabled", "chatMaxToolResumeCount"] + Self.phoneDriverFields {
                if let requested = values[key] as? NSObject, !requested.isEqual(after[key]) {
                    throw InvalidEdit("设置回读不一致 \(key)")
                }
            }
        }
        let effective: String
        if domain == "voice_tts" && !Set(values.keys).isSubset(of: ["mediaAsrMode","autoReadout","speakerPrivacy","personaKey","companionNearFieldMode"]) ||
            values["slot"] as? String == "voice" { effective = "next_call" }
        else if domain == "settings", !Set(values.keys).isDisjoint(with: Self.phoneDriverFields) { effective = "next_plan" }
        else if ["models", "providers", "memory", "search", "persona_bots", "jev", "cloud", "execution"].contains(domain) { effective = "next_turn" }
        else { effective = "immediate" }
        return ["ok": true, "domain": domain, "changed": changed.sorted(), "effective": effective,
                "before": summary(before), "after": summary(after), "result": result]
    }

    private func configResult(_ response: String) throws -> Fields {
        guard let body = ChatToolCallParsing.jsonObject(response), body["ok"] as? Bool != false,
              body["status"] as? String != "failed" else { throw InvalidEdit(response) }
        return body
    }

    private func object<T: Encodable>(_ value: T) throws -> Fields {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? Fields ?? [:]
    }

    private func credential(_ ref: String, _ configured: Bool, writable: Bool = true) -> Fields {
        ["configured": configured, "writable": writable, "credentialRef": ref, "lastUpdatedAt": NSNull()]
    }

    private func readConfig(_ domain: String, id: String?, cloud: MacGatewayStore) async throws -> Fields {
        let defaults = sharedSettings.defaults
        switch domain {
        case "models":
            var levels = ["chat": ComposerReasoningOption(reasoningLevel: sharedSettings.currentAssistantReasoningLevel()).rawValue]
            for slot in TaskModelSlot.allCases { levels[slot.rawValue] = defaults.string(forKey: slot.key) ?? slot.initial }
            return ["slots": IOSProviderConfigToolService.slotMap(snapshot: sharedSettings.snapshot, defaults: defaults),
                    "reasoning": levels]
        case "memory":
            let runtime = sharedSettings.agentRuntime
            let worker = runtime.memoryWorker
            var memory: Fields = ["core": runtime.enableCoreMemory, "shortTerm": runtime.enableShortTermMemory,
                    "longTerm": runtime.enableLongTermMemory, "extraction": worker.enabled && worker.extractionEnabled,
                    "runOnlyOnCharging": worker.runOnlyOnCharging, "dreamMaintenance": worker.dreamMaintenanceEnabled,
                    "dreamModel": worker.dreamModelEnabled, "runOnlyOnIdle": worker.runOnlyOnIdle,
                    "maxItems": Int(runtime.memoryRecall.maxItems), "maxPromptChars": Int(runtime.memoryRecall.maxPromptChars),
                    "maxDailyRuns": Int(worker.maxDailyRuns), "dreamMaxDailyRuns": Int(worker.dreamMaxDailyRuns)]
            memory.merge(sharedSettings.residentBudget.config) { _, new in new }
            return memory
        case "execution":
            return ["chatMaxToolResumeCount": settingsStore.chatMaxToolResumeCount,
                    "liveActivity": defaults.object(forKey: IOSExecutionPreferenceKeys.liveActivity) as? Bool ?? true,
                    "execJavaScriptEnabled": settingsStore.execJavaScriptEnabled,
                    "subAgentTimeoutMinutes": sharedSettings.subAgentTimeoutMinutes,
                    "subAgentMaxConcurrentRuns": sharedSettings.subAgentMaxConcurrentRuns]
        case "sync":
            let consent = cloud.deviceToolConsent
            return ["paired": cloud.connection != nil, "chat": cloud.cloudChatSyncEnabled,
                    "memory": cloud.isCloudMemorySyncEnabled, "fullMemory": cloud.cloudFullMemorySyncEnabled,
                    "clipboard": consent.clipboard, "deviceStatus": consent.deviceStatus || cloud.shareLiveDevicePresenceEnabled,
                    "miniApps": consent.miniApps, "blocks": consent.blocks, "screenSnapshot": consent.screenSnapshot,
                    "workspaceArtifacts": cloud.shareWorkspaceArtifactsEnabled]
        case "proactive":
            guard let client = cloud.client else { throw InvalidEdit("请先连接云端") }
            let snapshot = try await client.fetchProactiveSummary().restraint
            guard cloud.client === client else { throw InvalidEdit("云端已切换") }
            return try object(snapshot).filter { editableDomains[domain]?.contains($0.key) == true }
        case "search":
            return ["enableWebSearch": sharedSettings.enableWebSearch, "searchResultSize": sharedSettings.searchResultSize,
                    "duckDuckGo": sharedSettings.searchBuiltinDuckDuckGoEnabled, "bing": sharedSettings.searchBuiltinBingEnabled,
                    "jina": sharedSettings.searchBuiltinJinaEnabled, "googleWebViewFallback": sharedSettings.searchGoogleWebViewFallbackEnabled]
        case "display":
            return ["pasteLongTextAsFile": defaults.bool(forKey: IOSDisplayPreferenceKeys.pasteLongTextAsFile),
                    "pasteLongTextThreshold": IOSChatRenderPreferences.textThreshold(in: defaults)]
        case "settings":
            var result = preferences.mapValues { defaults.object(forKey: $0.0) ?? $0.1 }
            result["autoExpandThinking"] = IOSChatRenderPreferences.effectiveAutoExpandThinking(defaults: defaults)
            let watch = IOSWatchCompanionService.shared
            let actions = sharedSettings.savedQuickActions()
            result["watchReplyLength"] = watch.replyLength.rawValue
            result["watchQuickAction"] = try actions.map(object)
            result["watchSelectedIDs"] = watch.hasConfiguredQuickActionSelection ? watch.selectedQuickActionIDs :
                actions.prefix(IOSWatchCompanionService.maxQuickActions).map(\.id)
            result["miniAppHostContext"] = sharedSettings.agentRuntime.miniApp.hostContextEnabled
            result["miniAppHostWrite"] = sharedSettings.agentRuntime.miniApp.hostWriteEnabled
            result["enableWebSearch"] = sharedSettings.enableWebSearch
            result["searchResultSize"] = sharedSettings.searchResultSize
            result["dynamicSubAgents"] = sharedSettings.allowsDynamicSubAgents
            result["phoneControl"] = phoneControl.enabled
            result["phoneControlDriver"] = phoneControl.driver.rawValue
            for (key, use) in Self.phoneModes { result[key] = sharedSettings.jevSettings.mode(for: use).rawValue }
            for (key, (use, scope)) in Self.phoneScopes {
                result[key] = sharedSettings.jevSettings.allowedScopes(for: use).contains(scope)
            }
            result["phoneApplications"] = phoneControl.selectedBundleIDs.sorted()
            result["phoneConnectionMode"] = phoneControl.connectionMode.rawValue
            result["execJavaScriptEnabled"] = settingsStore.execJavaScriptEnabled
            result["terminalDefaultRuntime"] = settingsStore.terminalDefaultRuntime.rawValue
            result["terminalExperimentalRuntimesEnabled"] = settingsStore.terminalExperimentalRuntimesEnabled
            result["chatMaxToolResumeCount"] = settingsStore.chatMaxToolResumeCount
            result["councilSeats"] = sharedSettings.savedCouncilSeats
            return result
        case "permissions":
            return permissionConfig()
        case "jev":
            let jev = sharedSettings.jevSettings
            var result: Fields = ["apiStyle": jev.apiStyle.rawValue, "providerModel": jev.providerModel,
                "pinnedModelVersion": jev.pinnedModelVersion ?? "", "keyConfigured": sharedSettings.hasJevApiKey(),
                "modes": Dictionary(uniqueKeysWithValues: IOSJevUseCase.allCases.map { ($0.rawValue, jev.mode(for: $0).rawValue) })]
            result.merge(IOSEditableTool.jevEndpoints(jev)) { _, endpoint in endpoint }
            result["credential"] = credential("jev", sharedSettings.hasJevApiKey())
            return result
        case "providers":
            let rows: [Fields] = sharedSettings.snapshot.providers.compactMap { provider in
                let key = ProviderRegistryStore.id(of: provider)
                guard id == nil || id == key else { return nil }
                var row: Fields = ["id": key,"name": provider.name,"enabled": provider.enabled,
                    "base_url": IOSEditableTool.address(ProviderRegistryStore.baseURL(of: provider)),
                    "keyConfigured": ChatProviderConfiguration.hasUsableCredential(provider)]
                row["credential"] = credential("provider:" + key, ChatProviderConfiguration.hasUsableCredential(provider))
                if id != nil {
                    row["models"] = provider.models.map { ["id":$0.id.toHexDashString(), "model":$0.modelId, "name":$0.displayName] }
                    if let openAI = provider as? ProviderSetting.OpenAI {
                        row["chat_completions_path"] = IOSEditableTool.address(openAI.chatCompletionsPath)
                        row["use_response_api"] = openAI.useResponseApi
                    }
                }
                return row
            }
            return ["providers": rows, "slots": IOSProviderConfigToolService.slotMap(snapshot: sharedSettings.snapshot, defaults: defaults)]
        case "ssh_hosts":
            let hosts = try settingsStore.sshProfiles.filter { id == nil || id == $0.id }.map { profile in
                var row = try object(profile)
                row["credential"] = credential("ssh:" + profile.id, settingsStore.hasCredentialForSSHProfile(profile))
                return row
            }
            let keys = try settingsStore.sshKeys.filter { id == nil || id == $0.id }.map { key in
                var row = try object(key)
                row["credential"] = credential("ssh-key:" + key.id, true, writable: false)
                return row
            }
            return ["defaultProfileId": settingsStore.sshDefaultProfileId ?? "", "hosts": hosts, "keys": keys]
        case "voice_tts":
            let voice = sharedSettings.voiceSettings
            var result = try object(voice)
            let mode = RingSpeechPolicy.Mode(rawValue: defaults.string(forKey: RingSpeechPolicy.modeKey) ?? "") ?? .full
            result["personaKey"] = (RingSpeechPolicy.Persona(rawValue: defaults.string(forKey: RingSpeechPolicy.personaKey) ?? "") ?? .headphones).rawValue
            result["autoReadout"] = mode != .off
            result["speakerPrivacy"] = mode == .off ? defaults.bool(forKey: "ideaRing.readout.previousPrivacy") : mode == .privacy
            result["cloudAsrApiKeyRef"] = nil
            result["cloudAsrCredential"] = credential("asr", sharedSettings.resolvedCloudAsrConfiguration().apiKey?.isEmpty == false)
            result["cloudAsrBaseUrl"] = IOSEditableTool.address(voice.cloudAsrBaseUrl)
            result["profiles"] = try voice.profiles.filter { id == nil || id == $0.id }.map { profile in
                var row = try object(profile)
                row["apiKeyRef"] = nil
                row["credential"] = credential("tts:" + profile.id, sharedSettings.hasStoredTtsApiKey(for: profile))
                row["baseUrl"] = IOSEditableTool.address(profile.baseUrl)
                return row
            }
            if let gemini = sharedSettings.resolvedGeminiLiveConfiguration() {
                let live: Fields = ["base_url": IOSEditableTool.address(gemini.baseUrl), "credential": credential("geminiLive", !gemini.apiKey.isEmpty)]
                result["geminiLive"] = live
            }
            return result
        case "cloud":
            let config = try cloud.configurationForTool()
            let refs = ["modelApiKey","exaApiKey","braveApiKey","proactiveL2ApiKey"]
            var result: Fields = ["gatewayId": config.gatewayId, "revision": config.revision, "searchSources":config.searchSources,
                    "credentialStatus": refs.map { credential("cloud:" + $0, config.keyConfigured(forCredentialKey: $0)) },
                    "credentials": refs.filter { config.keyConfigured(forCredentialKey: $0) }, "provider": config.model?.provider ?? "", "model_id": config.model?.modelId ?? "",
                    "base_url": IOSEditableTool.address(config.model?.baseUrl ?? ""), "keyConfigured": config.model?.keyConfigured ?? false]
            if let lookup = config.backgroundLookup {
                result["backgroundLookup"] = ["mode":lookup.effectiveStatus.rawValue,"provider":lookup.provider,
                    "model_id":lookup.modelId,"base_url":IOSEditableTool.address(lookup.baseUrl),"keyConfigured":lookup.apiKeyConfigured] as Fields
            }
            return result
        case "persona_bots":
            let soul = agentSoulStore ?? AgentSoulStore.shared
            var rows: [Fields] = [["id":"main","name":soul.displayName,"tagline":soul.tagline,"instructions":soul.soulPrompt,
                                    "userAddressing":soul.userAddressing,"avatarPresetId":soul.avatarPresetId]]
            rows += SpecialistBotStore.shared.list().map { ["id":$0.id,"name":$0.name,"instructions":$0.instructions,"avatarEmoji":$0.avatarEmoji,"tagline":$0.tagline,"hasCustomAvatar":$0.avatarFileName != nil] }
            return ["bots": rows.filter { id == nil || $0["id"] as? String == id }]
        default:
            return ["rules": try IOSProceduralRuleStore.shared.rules.filter { id == nil || id == $0.id }.map(object),
                    "tasks": try wakeScheduler.store.tasks.filter { id == nil || id == $0.id }.map { task in
                        var row = try object(task)
                        row["origin"] = nil
                        return row
                    }]
        }
    }

    private func writeExecution(_ values: Fields) throws {
        for (key, value) in values {
            let valid: Bool
            switch key {
            case "chatMaxToolResumeCount": valid = SettingsStore.chatMaxToolResumeCountOptions.contains(value as? Int ?? 0)
            case "subAgentTimeoutMinutes": valid = (1...60).contains(value as? Int ?? 0)
            case "subAgentMaxConcurrentRuns": valid = (1...10).contains(value as? Int ?? 0)
            default: valid = value is Bool
            }
            guard valid else { throw InvalidEdit("执行设置值无效 \(key)") }
        }
        if values["subAgentTimeoutMinutes"] != nil || values["subAgentMaxConcurrentRuns"] != nil {
            guard sharedSettings.setSubAgentExecutionLimits(
                maxConcurrentRuns: values["subAgentMaxConcurrentRuns"] as? Int,
                timeoutMinutes: values["subAgentTimeoutMinutes"] as? Int ?? sharedSettings.subAgentTimeoutMinutes
            ) else { throw InvalidEdit("子代理执行设置未保存") }
        }
        if let enabled = values["liveActivity"] as? Bool { sharedSettings.defaults.set(enabled, forKey: IOSExecutionPreferenceKeys.liveActivity) }
        if let count = values["chatMaxToolResumeCount"] as? Int { settingsStore.chatMaxToolResumeCount = count }
        if let enabled = values["execJavaScriptEnabled"] as? Bool { settingsStore.execJavaScriptEnabled = enabled }
    }

    private func writeMemory(_ values: Fields) throws {
        // The settings bridge has no budget mutator. Patch the current snapshot once, including
        // both legacy extraction switches, so a failed validation cannot leave a partial edit.
        let json = IosSettingsJsonBridge.shared.encode(settings: sharedSettings.snapshot)
        guard var snapshot = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? Fields else {
            throw InvalidEdit("无法读取记忆设置")
        }
        var runtime = snapshot["agentRuntime"] as? Fields ?? [:]
        var recall = runtime["memoryRecall"] as? Fields ?? [:]
        var worker = runtime["memoryWorker"] as? Fields ?? [:]
        for (key, value) in values {
            let invalid = InvalidEdit("记忆设置值无效 \(key)")
            switch key {
            case "maxItems", "maxPromptChars":
                let range = key == "maxItems" ? 1...40 : 256...12_000
                guard let n = value as? Int, range.contains(n) else { throw invalid }
                recall[key] = n
            case "maxDailyRuns", "dreamMaxDailyRuns":
                guard let n = value as? Int, n >= 0, Int32(exactly: n) != nil else { throw invalid }
                worker[key] = n
            default:
                guard let enabled = value as? Bool else { throw invalid }
                switch key {
                case "core": runtime["enableCoreMemory"] = enabled
                case "shortTerm": runtime["enableShortTermMemory"] = enabled
                case "longTerm": runtime["enableLongTermMemory"] = enabled
                case "extraction":
                    worker["enabled"] = enabled
                    worker["extractionEnabled"] = enabled
                case "runOnlyOnIdle", "runOnlyOnCharging": worker[key] = enabled
                case "dreamMaintenance": worker["dreamMaintenanceEnabled"] = enabled
                case "dreamModel": worker["dreamModelEnabled"] = enabled
                default: throw invalid
                }
            }
        }
        runtime["memoryRecall"] = recall
        runtime["memoryWorker"] = worker
        snapshot["agentRuntime"] = runtime
        let data = try JSONSerialization.data(withJSONObject: snapshot)
        let settings = try IosSettingsJsonBridge.shared.decode(json: String(decoding: data, as: UTF8.self))
        guard sharedSettings.restoreSnapshot(settings) else { throw InvalidEdit("记忆设置未保存") }
    }

    private func writeSettings(_ values: Fields) async throws {
        let mode = values["replyDeliveryMode"] as? String ??
            sharedSettings.defaults.string(forKey: IOSDisplayPreferenceKeys.replyDeliveryMode)
        if mode == IOSChatReplyDeliveryMode.segmentedBlocks.rawValue, values["autoExpandThinking"] as? Bool == true {
            throw InvalidEdit("分段呈现不支持自动展开思考")
        }
        var changes: [() -> Void] = []
        if let value = values["phoneControlDriver"] {
            guard let driver = IOSPhoneControlDriver(rawValue: value as? String ?? "") else {
                throw InvalidEdit("phoneControlDriver 仅支持 main_llm 或 decision_first")
            }
            changes.append { self.phoneControl.driver = driver }
        }
        // Apply modes first because setMode establishes default scopes for a new use case.
        var jev = sharedSettings.jevSettings
        for (key, use) in Self.phoneModes {
            guard let value = values[key] else { continue }
            guard let mode = IOSJevMode(rawValue: value as? String ?? "") else { throw InvalidEdit("设置值无效 \(key)") }
            jev.setMode(mode, for: use)
        }
        for (key, (use, scope)) in Self.phoneScopes {
            guard let value = values[key] else { continue }
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw InvalidEdit("请提供布尔值 \(key)")
            }
            var scopes = jev.allowedScopes(for: use)
            if number.boolValue { scopes.insert(scope) } else { scopes.remove(scope) }
            jev.setScopes(scopes, for: use)
        }
        if jev.revision != sharedSettings.jevSettings.revision {
            changes.append { self.sharedSettings.updateJevSettings(jev) }
        }
        let options = ["appearance": IOSAppearanceMode.allCases.map(\.rawValue), "language": IOSAppLanguage.allCases.map(\.rawValue),
                       "chatFont": IOSChatFont.allCases.map(\.rawValue), "replyDeliveryMode": IOSChatReplyDeliveryMode.allCases.map(\.rawValue)]
        for (key, value) in values where !Self.phoneDriverFields.contains(key) {
            let invalid = InvalidEdit("设置值无效 \(key)")
            if let (storageKey, fallback) = preferences[key] {
                if key == "pasteLongTextThreshold" {
                    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                          let count = value as? Int, IOSChatRenderPreferences.validTextThreshold(count) else { throw invalid }
                } else if key == "pasteLongTextAsFile" {
                    guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw invalid }
                } else if let list = options[key] {
                    guard let choice = value as? String, list.contains(choice) else { throw invalid }
                } else if fallback is Double {
                    guard let scale = value as? Double, (0.88...1.25).contains(scale) else { throw invalid }
                } else if !(value is Bool) { throw invalid }
                changes.append { self.sharedSettings.defaults.set(value, forKey: storageKey) }
                if key == "replyDeliveryMode", mode == IOSChatReplyDeliveryMode.segmentedBlocks.rawValue {
                    changes.append { self.sharedSettings.defaults.set(false, forKey: IOSDisplayPreferenceKeys.autoExpandThinking) }
                }
            } else {
                switch key {
                case "duckDuckGo", "bing", "jina", "googleWebViewFallback":
                    guard let enabled = value as? Bool else { throw invalid }
                    changes.append {
                        switch key {
                        case "duckDuckGo": self.sharedSettings.setSearchBuiltinDuckDuckGoEnabled(enabled)
                        case "bing": self.sharedSettings.setSearchBuiltinBingEnabled(enabled)
                        case "jina": self.sharedSettings.setSearchBuiltinJinaEnabled(enabled)
                        default: self.sharedSettings.setSearchGoogleWebViewFallbackEnabled(enabled)
                        }
                    }
                case "phoneApplications":
                    guard let ids = value as? [String] else { throw invalid }
                    changes.append { self.phoneControl.selectedBundleIDs = Set(ids) }
                case "phoneConnectionMode":
                    guard let mode = IOSPhoneControlConnectionMode(rawValue: value as? String ?? ""), values.count == 1 else { throw invalid }
                    try phoneControl.setConnectionMode(mode)
                case "watchReplyLength":
                    guard let length = IOSWatchReplyLength(rawValue: value as? String ?? "") else { throw invalid }
                    changes.append { IOSWatchCompanionService.shared.setReplyLength(length) }
                case "watchSelectedIDs":
                    guard let ids = value as? [String] else { throw invalid }
                    changes.append { IOSWatchCompanionService.shared.setSelectedQuickActionIDs(ids) }
                case "watchQuickAction":
                    guard let action = value as? Fields, values.count == 1 else { throw invalid }
                    let watch = IOSWatchCompanionService.shared
                    let id = action["id"] as? String
                    if action["delete"] as? Bool == true, let id {
                        guard watch.deleteQuickAction(id: id, sharedSettings: sharedSettings) else { throw invalid }
                    } else {
                        guard let title = action["title"] as? String, let prompt = action["prompt"] as? String,
                              watch.saveQuickAction(id: id, title: title, prompt: prompt, sharedSettings: sharedSettings) != nil else { throw invalid }
                    }
                case "searchResultSize":
                    guard let size = value as? Int, (1...10).contains(size) else { throw invalid }
                    changes.append { self.sharedSettings.setSearchResultSize(size) }
                case "miniAppHostContext", "miniAppHostWrite", "enableWebSearch", "dynamicSubAgents",
                     "phoneControl", "execJavaScriptEnabled", "terminalExperimentalRuntimesEnabled":
                    guard let enabled = value as? Bool else { throw invalid }
                    if key == "terminalExperimentalRuntimesEnabled", enabled, !IOSTerminalBuildPolicy.experimentalRuntimesLinked {
                        throw InvalidEdit("此版本未包含实验终端")
                    }
                    changes.append {
                        if key == "miniAppHostContext" { self.sharedSettings.setMiniAppHostContextEnabled(enabled) }
                        else if key == "miniAppHostWrite" { self.sharedSettings.setMiniAppHostWriteEnabled(enabled) }
                        else if key == "enableWebSearch" { self.sharedSettings.setEnableWebSearch(enabled) }
                        else if key == "dynamicSubAgents" { self.sharedSettings.setDynamicSubAgentsAllowed(enabled) }
                        else if key == "phoneControl" { self.phoneControl.enabled = enabled }
                        else if key == "execJavaScriptEnabled" { self.settingsStore.execJavaScriptEnabled = enabled }
                        else { self.settingsStore.terminalExperimentalRuntimesEnabled = enabled }
                    }
                case "chatMaxToolResumeCount":
                    guard let count = value as? Int, SettingsStore.chatMaxToolResumeCountOptions.contains(count) else { throw invalid }
                    changes.append { self.settingsStore.chatMaxToolResumeCount = count }
                case "terminalDefaultRuntime":
                    guard let runtime = IOSTerminalRuntimeKind(rawValue: value as? String ?? ""), IOSTerminalBuildPolicy.selectableRuntimes.contains(runtime) else { throw invalid }
                    changes.append { self.settingsStore.terminalDefaultRuntime = runtime }
                case "councilSeats":
                    guard let seats = value as? [[String:String]], seats.allSatisfy({ UUID(uuidString: $0["modelId"] ?? "") != nil }) else { throw invalid }
                    changes.append {
                        for i in self.sharedSettings.savedCouncilSeats.indices.reversed() { self.sharedSettings.removeCouncilSeat(at: i) }
                        for seat in seats {
                            self.sharedSettings.addCouncilSeat(name: seat["name"] ?? "", role: seat["role"] ?? "", modelId: seat["modelId"] ?? "", runnerType: seat["runnerType"] ?? "provider")
                        }
                    }
                default: throw invalid
                }
            }
        }
        for change in changes { change() }
    }

    func permissionConfig() -> Fields {
        let defaults = sharedSettings.defaults
        let mode = IOSExecutionApprovalMode.resolved(globalAutoApprove: defaults.bool(forKey: "app.amber.ios.globalAutoApprove"),
                                                    highRiskAutoApprove: defaults.bool(forKey: "app.amber.ios.highRiskAutoApprove"))
        var policies: Fields = [:]
        if let store = localToolExecutor?.permissionStore {
            for cap in IOSCapabilityRegistry.capabilities { policies[cap.id] = store.policy(for: cap).rawValue }
        }
        return ["mode": mode.rawValue, "options": IOSExecutionApprovalMode.allCases.map(\.rawValue),
                "policies": policies, "autoApprovalGate": sharedSettings.jevSettings.mode(for: .autoApprovalGate).rawValue]
    }

    private func writePermissions(_ values: Fields) throws {
        let mode = IOSExecutionApprovalMode(rawValue: values["mode"] as? String ?? "")
        let review = IOSJevMode(rawValue: values["autoApprovalGate"] as? String ?? "")
        guard (values["mode"] == nil || mode != nil), (values["autoApprovalGate"] == nil || review != nil) else {
            throw InvalidEdit("mode 可选 cautious、dailyAuto、fullAutonomy，autoApprovalGate 可选 off、shadow、active")
        }
        if let policies = values["policies"] {
            guard let map = policies as? [String:String], let store = localToolExecutor?.permissionStore else { throw InvalidEdit("权限设置不可用") }
            let changes = try map.map { id, name in
                guard let cap = IOSCapabilityRegistry.capabilities.first(where: { $0.id == id }),
                      let policy = IOSAgentPermissionPolicy(rawValue: name), store.availablePolicies(for: cap).contains(policy)
                else { throw InvalidEdit("无效权限 \(id)") }
                return (cap, policy)
            }
            for (cap, policy) in changes { store.setPolicy(policy, for: cap) }
        }
        if let flags = mode?.storageFlags {
            sharedSettings.defaults.set(flags.globalAutoApprove, forKey: "app.amber.ios.globalAutoApprove")
            sharedSettings.defaults.set(flags.highRiskAutoApprove, forKey: "app.amber.ios.highRiskAutoApprove")
        }
        if let review {
            var jev = sharedSettings.jevSettings
            jev.setMode(review, for: .autoApprovalGate)
            sharedSettings.updateJevSettings(jev)
        }
    }

    private func writeJev(_ values: Fields) throws {
        var jev = sharedSettings.jevSettings
        if let raw = values["apiStyle"] {
            guard let name = raw as? String, let style = IOSJevAPIStyle(rawValue: name) else { throw InvalidEdit("未知接口类型") }
            jev.setAPIStyle(style)
        }
        if let value = values["endpoint"] {
            guard let address = value as? String, jev.setEndpoint(address) else {
                throw InvalidEdit(jev.apiStyle == .bailianSystemone ? IOSJevSettings.missingWorkspace : IOSJevSettings.invalidEndpoint)
            }
        }
        if let model = values["providerModel"] as? String {
            jev.setProviderModel(model)
        }
        if let version = values["pinnedModelVersion"] as? String { jev.setPinnedModelVersion(version) }
        for (name, value) in values["modes"] as? [String:String] ?? [:] {
            guard let use = IOSJevUseCase(rawValue: name), let mode = IOSJevMode(rawValue: value) else { throw InvalidEdit("未知场景或模式") }
            jev.setMode(mode, for: use)
        }
        if let key = values["api_key"] as? String {
            if key.isEmpty { sharedSettings.clearJevApiKey(for: jev.apiStyle) }
            else if !sharedSettings.storeJevApiKey(key, for: jev.apiStyle) { throw InvalidEdit("密钥保存失败") }
        }
        sharedSettings.updateJevSettings(jev)
    }

    private func writeVoice(_ values: Fields, id: String?, deleting: Bool) throws {
        if deleting, let id {
            guard sharedSettings.deleteTtsProfile(id: id) else { throw InvalidEdit("无法删除语音配置") }
            return
        }
        let voice = sharedSettings.voiceSettings
        var values = values
        let persona: RingSpeechPolicy.Persona?
        if let raw = values.removeValue(forKey: "personaKey") {
            guard let name = raw as? String, let choice = RingSpeechPolicy.Persona(rawValue: name) else {
                throw InvalidEdit("未知播报人设")
            }
            persona = choice
        } else { persona = nil }
        if let raw = values["companionNearFieldMode"] {
            guard let name = raw as? String, CompanionNearFieldMode(rawValue: name) != nil else {
                throw InvalidEdit("陪伴拾音可选 off、agcOff、nearFieldGate、voiceLock")
            }
        }
        if let raw = values["dashScopeVoice"] {
            guard let options = DashScopeRealtimeWire.applying(raw, to: voice.dashScopeVoice) else {
                throw InvalidEdit("百炼实时语音参数无效，请核对模型、音色、区域、工作空间与 VAD")
            }
            values["dashScopeVoice"] = try object(options)
        }
        if values.isEmpty, let persona {
            sharedSettings.defaults.set(persona.rawValue, forKey: RingSpeechPolicy.personaKey)
            return
        }
        if values["autoReadout"] != nil || values["speakerPrivacy"] != nil {
            guard Set(values.keys).isSubset(of: ["autoReadout","speakerPrivacy"]), let flags = values as? [String: Bool] else {
                throw InvalidEdit("请单独提供播报和隐私开关")
            }
            let defaults = sharedSettings.defaults
            let previous = RingSpeechPolicy.Mode(rawValue: defaults.string(forKey: RingSpeechPolicy.modeKey) ?? "") ?? .full
            let key = "ideaRing.readout.previousPrivacy"
            let privacy = flags["speakerPrivacy"] ?? (previous == .off ? defaults.bool(forKey: key) : previous == .privacy)
            let mode = RingSpeechPolicy.Mode(enabled: flags["autoReadout"] ?? (previous != .off), privacy: privacy)
            defaults.set(privacy, forKey: key)
            defaults.set(mode.rawValue, forKey: RingSpeechPolicy.modeKey)
            if mode != previous { RingReadout.shared.newPress() }
        } else if let live = values["geminiLive"] as? Fields {
            guard values.count == 1 else { throw InvalidEdit("请单独设置 geminiLive") }
            try sharedSettings.saveGeminiLiveConfiguration(apiKey: live["api_key"] as? String ?? "",
                baseUrl: live["base_url"] as? String ?? sharedSettings.resolvedGeminiLiveConfiguration()?.baseUrl ?? "")
        } else if let patch = values["profile"] as? Fields {
            guard Set(values.keys).isSubset(of: ["profile","api_key"]) else { throw InvalidEdit("请单独设置 profile") }
            let old = voice.profiles.first { $0.id == id }
            var row = try old.map(object) ?? [:]
            row.merge(patch) { _, new in new }
            row["id"] = id ?? UUID().uuidString
            row["apiKeyRef"] = old?.apiKeyRef
            row["instructions"] = row["instructions"] ?? ""
            row["speed"] = row["speed"] ?? 1.0
            row["streaming"] = row["streaming"] ?? true
            let profile = try JSONDecoder().decode(TtsEngineProfile.self, from: JSONSerialization.data(withJSONObject: row))
            let key = (values["api_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            // The credential lookup also falls back to the profile ID, even with a nil ref.
            if let old, old.provider != profile.provider || old.baseUrl != profile.baseUrl ||
                (old.linkedChatProviderId != nil && profile.linkedChatProviderId == nil) {
                let ref = old.apiKeyRef ?? IOSCredentialSideTable.ttsApiKey(profileId: old.id)
                if old.apiKeyRef != nil || sharedSettings.loadVoiceCredential(key: ref) != nil {
                    guard profile.linkedChatProviderId == nil, key?.isEmpty == false else {
                        throw InvalidEdit("更换语音服务商或地址时请提供新密钥，或新建关联配置")
                    }
                }
            }
            guard let saved = sharedSettings.upsertTtsProfile(profile, apiKey: key),
                  sharedSettings.voiceSettings.profiles.contains(saved) else { throw InvalidEdit("语音配置保存失败") }
        } else {
            guard values["api_key"] == nil else { throw InvalidEdit("请指定 profile") }
            if let vocabulary = values["customVocabulary"] {
                guard let words = vocabulary as? [String], GeminiTranscribeCustomVocabularyBuilder.sanitize(words) == words
                else { throw InvalidEdit("词表需使用有效且不重复的 Gemini 转写词条") }
            }
            if let raw = values["activeTtsProfileId"] {
                guard let id = raw as? String, id == TtsEngineProfile.systemProfileId || voice.profiles.contains(where: { $0.id == id })
                else { throw InvalidEdit("找不到语音配置") }
            }
            if let raw = values["systemSpeechSpeed"] {
                guard let speed = raw as? NSNumber, CFGetTypeID(speed) != CFBooleanGetTypeID(),
                      (0.5...2.0).contains(speed.doubleValue) else { throw InvalidEdit("系统语速需在 0.5 到 2.0 之间") }
            }
            if let id = values["cloudAsrLinkedProviderId"] as? String, !id.isEmpty {
                guard sharedSettings.availableOpenAICompatibleChatProviders().contains(where: {
                    $0.id.caseInsensitiveCompare(id) == .orderedSame && $0.hasApiKey &&
                    CloudTTSClient.httpEndpoint(baseUrl: $0.baseUrl, appending: "/audio/transcriptions") != nil
                }) else { throw InvalidEdit("请选择有效的 OpenAI 兼容服务商") }
            }
            var row = try object(voice)
            row.merge(values) { _, new in new }
            var updated = try JSONDecoder().decode(IOSVoiceSettings.self, from: JSONSerialization.data(withJSONObject: row))
            if let raw = values["cloudAsrApiKey"] {
                guard let key = raw as? String, sharedSettings.setCloudAsrApiKey(key) else { throw InvalidEdit("语音识别密钥保存失败") }
                updated.cloudAsrApiKeyRef = sharedSettings.voiceSettings.cloudAsrApiKeyRef
            }
            let target = updated.activeTtsProfileId
            updated.activeTtsProfileId = voice.activeTtsProfileId
            if updated != sharedSettings.voiceSettings { sharedSettings.voiceSettings = updated }
            if target != voice.activeTtsProfileId { sharedSettings.selectActiveTtsProfile(id: target) }
            updated.activeTtsProfileId = target
            guard sharedSettings.voiceSettings == updated else { throw InvalidEdit("语音设置回读不一致") }
        }
        if let persona { sharedSettings.defaults.set(persona.rawValue, forKey: RingSpeechPolicy.personaKey) }
    }

    static func writePersona(_ v: Fields, id: String?, deleting: Bool, bots: SpecialistBotStore,
                             workspace: IOSWorkspaceStore, soul: AgentSoulStore, canReadWorkspace: Bool = true) async throws {
        let name = v["name"] as? String
        let instructions = v["instructions"] as? String
        let tagline = v["tagline"] as? String
        let emoji = v["avatarEmoji"] as? String
        if id == "main" {
            guard v["avatarPath"] == nil else { throw InvalidEdit("avatarPath 仅用于专职助手") }
            let ok = deleting ? soul.resetToDefault() : soul.update(displayName: name ?? soul.displayName, tagline: tagline ?? soul.tagline,
                soulPrompt: instructions ?? soul.soulPrompt, userAddressing: v["userAddressing"] as? String ?? soul.userAddressing,
                avatarPresetId: v["avatarPresetId"] as? String ?? soul.avatarPresetId)
            guard ok else { throw InvalidEdit("主化身保存失败") }
            return
        }
        if !deleting, let path = v["avatarPath"] as? String,
           !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !canReadWorkspace {
            throw InvalidEdit("工作区读取能力已停用")
        }
        let avatar = try await SpecialistBotAvatarChange.workspaceImage(deleting ? nil : v["avatarPath"], workspace: workspace)
        if let id {
            let bot = deleting ? try bots.delete(id: id) : try await bots.update(id: id, name: name, avatarEmoji: emoji, tagline: tagline, instructions: instructions, avatar: avatar)
            guard bot != nil else { throw InvalidEdit("找不到专职助手") }
        } else {
            _ = try await bots.create(name: name ?? "", instructions: instructions ?? "", avatarEmoji: emoji ?? SpecialistBotStore.defaultAvatarEmoji, tagline: tagline ?? "", avatar: avatar)
        }
    }

    private func writeCloud(_ v: Fields, deleting: Bool, cloud: MacGatewayStore, before: Fields) async throws {
        let config = try cloud.configurationForTool()
        guard !cloud.cloudImporting, let client = cloud.client, config.gatewayId == before["gatewayId"] as? String,
              config.revision == before["revision"] as? Int else { throw InvalidEdit("云端配置已变更或正在更新") }
        var bundle = IOSCloudConfigBundle(model: nil, search: [], freeSources: [])
        if deleting { bundle.extraCredentials["modelApiKey"] = .delete }
        else if !Set(v.keys).isDisjoint(with: ["provider","model_id","base_url","api_key"]) {
            let provider = v["provider"] as? String ?? config.model?.provider ?? ""
            let model = v["model_id"] as? String ?? config.model?.modelId ?? ""
            guard !model.isEmpty, !provider.isEmpty else { throw InvalidEdit("缺少服务商或模型") }
            bundle.model = .init(providerKind: provider, modelId: model, baseUrl: v["base_url"] as? String ?? config.model?.baseUrl ?? "",
                                 credential: (v["api_key"] as? String).map { .replace($0) } ?? .keep)
        }
        if deleting && !v.isEmpty { throw InvalidEdit("删除主模型密钥无需附带其他值") }
        if let lookup = v["backgroundLookup"] as? Fields {
            let old = config.backgroundLookup
            guard let mode = IOSCloudConfigBundle.BackgroundLookupSection.Mode(rawValue: lookup["mode"] as? String ?? "dedicated") else { throw InvalidEdit("后台补查模式无效") }
            bundle.backgroundLookup = .init(mode: mode, provider: lookup["provider"] as? String ?? old?.provider ?? "",
                modelId: lookup["model_id"] as? String ?? old?.modelId ?? "", baseUrl: lookup["base_url"] as? String ?? old?.baseUrl ?? "",
                credential: (lookup["api_key"] as? String).map { .replace($0) } ?? .keep)
        }
        if let sources = v["searchSources"] as? [String] {
            bundle.search = try sources.map { source in
                guard let row = config.search.first(where: { $0.type == source }) else { throw InvalidEdit("不支持的云端搜索源") }
                return .init(type: source, name: row.name, enabled: true, credential: .keep)
            }
        }
        for (key, secret) in v["credentials"] as? [String:String] ?? [:] {
            guard ["modelApiKey","exaApiKey","braveApiKey","proactiveL2ApiKey"].contains(key) else { throw InvalidEdit("未知云端凭证") }
            bundle.extraCredentials[key] = secret.isEmpty ? .delete : .replace(secret)
        }
        if let error = await cloud.applyCloudBundle(bundle, expectedRevision: config.revision) { throw InvalidEdit(error) }
        guard cloud.client === client else { throw InvalidEdit("云端已切换，请核对原设备上的保存结果") }
    }

    private func writeRule(_ v: Fields, id: String?, deleting: Bool, pending: ChatPendingToolApproval) async throws {
        let rules = IOSProceduralRuleStore.shared
        if deleting, let id {
            if wakeScheduler.store.tasks.contains(where: { $0.id == id }) { _ = try await wakeScheduler.cancel(id: id) }
            else { _ = try rules.archiveLocal(id: id) }
        } else if v["kind"] as? String == "task" || v["prompt"] != nil {
            guard id == nil, let conversation = pending.conversationId, let message = pending.baseMessages.last(where: { $0.role == .user }),
                  let prompt = v["prompt"] as? String else { throw InvalidEdit("请在当前对话新建计划并提供 prompt") }
            let fireAt: Date?
            if let raw = v["fire_at"] {
                guard let text = raw as? String, let date = IOSWakeToolExecutor.date(text) else {
                    throw InvalidEdit("fire_at 必须是带时区的 ISO8601 时间")
                }
                fireAt = date
            } else {
                fireAt = nil
            }
            _ = try await wakeScheduler.schedule(conversationID: conversation.toHexDashString(), sourceRunID: pending.runId,
                origin: .init(userMessageID: message.id.toHexDashString(), userText: message.toText()),
                title: v["title"] as? String ?? prompt, prompt: prompt,
                fireAt: fireAt,
                event: v["event"] as? String, requiresForeground: v["requires_foreground"] as? Bool ?? false,
                requestID: "\(pending.runId):\(pending.toolCall.toolCallId)", intervalMinutes: v["interval_minutes"] as? Int,
                watchCondition: v["watch_condition"] as? String, stopWhenTriggered: v["stop_when_triggered"] as? Bool ?? true)
        } else {
            guard let instruction = v["instruction"] as? String else { throw InvalidEdit("请提供规则 instruction") }
            if let id, !rules.rules.contains(where: { $0.id == id }) { throw InvalidEdit("找不到规则") }
            switch rules.proposeLocal(title: v["title"] as? String, instruction: instruction, scope: v["scope"] as? String) {
            case .proposed(let rule, _):
                _ = try rules.confirmLocal(id: rule.id)
                if let id, id != rule.id { _ = try rules.archiveLocal(id: id) }
            case .rejected(_,let reason), .redirectToSoul(_,let reason): throw InvalidEdit(reason)
            }
        }
    }
}
