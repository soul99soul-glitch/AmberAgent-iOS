import Foundation
@preconcurrency import Shared

extension ChatToolRuntime {
    private var preferences: [String: (String, Any)] {
        typealias D = IOSDisplayPreferenceKeys
        return [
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

    private var editableDomains: [String: [String]] {
        [
            "providers": ["name","base_url","enabled","api_key","chat_completions_path","use_response_api","slot","model_id"],
            "ssh_hosts": ["name","host","port","username","auth_method","password","private_key","passphrase","key_id","jump_profile_id","kind","type","require_user_presence","defaultProfileId"],
            "cloud": ["provider","model_id","base_url","api_key","backgroundLookup","searchSources","credentials"],
            "settings": preferences.keys.sorted() + IOSCapabilityGate.allCases.map(\.rawValue) +
                ["execJavaScriptEnabled","chatMaxToolResumeCount","terminalDefaultRuntime","terminalExperimentalRuntimesEnabled","phoneControl","phoneApplications","phoneConnectionMode","councilSeats",
                 "watchReplyLength","watchQuickAction","watchSelectedIDs","miniAppHostContext","miniAppHostWrite",
                 "enableWebSearch","searchResultSize","dynamicSubAgents"],
            "voice_tts": ["activeTtsProfileId","systemSpeechSpeed","callEngineMode","codexRealtimeVoice","geminiLiveVoice","geminiLiveModel","callInterruptMode","asrMode","cloudAsrBaseUrl","cloudAsrModel","cloudAsrLinkedProviderId","showLiveTranscriptInCall","customVocabulary","cloudAsrApiKey","geminiLive","profile","api_key"],
            "jev": ["apiStyle","providerModel","pinnedModelVersion","modes","api_key"],
            "persona_bots": ["name","instructions","tagline","avatarEmoji","userAddressing","avatarPresetId"],
            "permissions": ["mode","autoApprovalGate","policies"],
            "rules_automation": ["kind","title","instruction","scope","prompt","fire_at","event","requires_foreground","interval_minutes","watch_condition","stop_when_triggered"]
        ]
    }

    func appConfig(_ action: String, _ args: Fields, _ pending: ChatPendingToolApproval) async throws -> Fields {
        if action == "list_domains" { return ["ok": true, "domains": editableDomains] }
        guard let domain = args["domain"] as? String, let fields = editableDomains[domain],
              ["get","set","upsert","delete"].contains(action) else { throw InvalidEdit("未知设置域或操作") }
        let id = args["id"] as? String
        let values = args["values"] as? Fields ?? [:]
        let deleting = action == "delete"
        if domain == "cloud" { await MacGatewayStore.shared.slot(for: .cloud).refreshCloudConfig() }
        let before = try readConfig(domain, id: id, raw: action == "get" && args["include_secrets"] as? Bool == true)
        if action == "get" {
            let tips = [
                "ssh_hosts": "id 选主机或密钥，kind=key 新建或导入密钥。指定 id 和 include_secrets 读取可导出的凭据。",
                "providers": "指定 id 读取密钥或修改服务商。用 slot 和 model_id 切换模型。",
                "cloud": "云端仅报告密钥状态。credentials 按键名写入，空串清除。delete 清除主模型密钥。",
                "settings": "watchQuickAction 使用 id、title、prompt 或 id、delete=true。replyDeliveryMode 选 live 或 segmented。",
                "voice_tts": "profile 用 name、provider、model、baseUrl、voiceId。指定 id 修改，api_key 放在 profile 外。",
                "persona_bots": "id=main 指主化身，无 id 新建专职助手。",
                "rules_automation": "规则用 instruction；新计划用 kind=task、prompt 和 ISO8601 fire_at 或 event。delete 归档规则或取消计划。",
                "jev": "modes 按场景填写 off、shadow 或 active。"
            ]
            return ["ok": true, "fields": fields, "values": before, "hint": tips[domain] ?? ""]
        }
        guard (action != "set" || id != nil || !["providers","ssh_hosts","persona_bots"].contains(domain) || values["slot"] != nil || values["defaultProfileId"] != nil) else { throw InvalidEdit("修改已有项需要 id，新建请用 upsert") }
        guard deleting || !values.isEmpty, Set(values.keys).isSubset(of: fields) else { throw InvalidEdit("请按 fields 提供 values") }
        guard !deleting || ["providers","ssh_hosts","voice_tts","persona_bots","rules_automation","cloud"].contains(domain),
              !deleting || domain == "cloud" || id?.isEmpty == false else { throw InvalidEdit("请指定可删除项的 id") }
        var result: Fields = [:]
        switch domain {
        case "settings": try await writeSettings(values)
        case "permissions": try writePermissions(values)
        case "jev": try writeJev(values)
        case "voice_tts": try writeVoice(values, id: id, deleting: deleting)
        case "providers":
            if deleting, let id {
                guard sharedSettings.removeProvider(providerId: id) else { throw InvalidEdit("无法删除服务商") }
            } else {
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
        case "persona_bots": try writePersona(values, id: id, deleting: deleting)
        case "cloud": try await writeCloud(values, deleting: deleting)
        default: try await writeRule(values, id: id, deleting: deleting, pending: pending)
        }
        let after = try readConfig(domain, id: id, raw: false)
        let changed = Set(before.keys).union(after.keys).filter { key in
            guard let old = before[key] as? NSObject else { return true }
            return !old.isEqual(after[key])
        }
        func summary(_ snapshot: Fields) -> Fields {
            var out: Fields = [:]
            for key in changed {
                let value = snapshot[key] ?? NSNull()
                if let rows = value as? [Fields] {
                    out[key] = rows.count == 1 && id != nil ? rows[0] as Any : rows.map { $0["id"] ?? $0["name"] ?? "" }
                } else { out[key] = value }
            }
            return out
        }
        return ["ok": true, "domain": domain, "changed": values.keys.sorted(), "before": summary(before), "after": summary(after), "result": result]
    }

    private func configResult(_ response: String) throws -> Fields {
        guard let body = ChatToolCallParsing.jsonObject(response), body["ok"] as? Bool != false,
              body["status"] as? String != "failed" else { throw InvalidEdit(response) }
        return body
    }

    private func object<T: Encodable>(_ value: T) throws -> Fields {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? Fields ?? [:]
    }

    private func readConfig(_ domain: String, id: String?, raw: Bool) throws -> Fields {
        let defaults = sharedSettings.defaults
        switch domain {
        case "settings":
            var result = preferences.mapValues { defaults.object(forKey: $0.0) ?? $0.1 }
            for gate in IOSCapabilityGate.allCases { result[gate.rawValue] = sharedSettings.isCapabilityGateEnabled(gate) }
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
            result["phoneApplications"] = phoneControl.selectedBundleIDs.sorted()
            result["phoneConnectionMode"] = phoneControl.connectionMode.rawValue
            result["execJavaScriptEnabled"] = settingsStore.execJavaScriptEnabled
            result["terminalDefaultRuntime"] = settingsStore.terminalDefaultRuntime.rawValue
            result["terminalExperimentalRuntimesEnabled"] = settingsStore.terminalExperimentalRuntimesEnabled
            result["chatMaxToolResumeCount"] = settingsStore.chatMaxToolResumeCount
            result["councilSeats"] = sharedSettings.savedCouncilSeats
            return result
        case "permissions":
            let mode = IOSExecutionApprovalMode.resolved(globalAutoApprove: defaults.bool(forKey: "app.amber.ios.globalAutoApprove"),
                                                        highRiskAutoApprove: defaults.bool(forKey: "app.amber.ios.highRiskAutoApprove"))
            var policies: Fields = [:]
            if let store = localToolExecutor?.permissionStore {
                for cap in IOSCapabilityRegistry.capabilities { policies[cap.id] = store.policy(for: cap).rawValue }
            }
            return ["mode": mode.rawValue, "options": IOSExecutionApprovalMode.allCases.map(\.rawValue),
                    "policies": policies, "autoApprovalGate": sharedSettings.jevSettings.mode(for: .autoApprovalGate).rawValue]
        case "jev":
            let jev = sharedSettings.jevSettings
            var result: Fields = ["apiStyle": jev.apiStyle.rawValue, "providerModel": jev.providerModel,
                "pinnedModelVersion": jev.pinnedModelVersion ?? "", "keyConfigured": sharedSettings.hasJevApiKey(),
                "modes": Dictionary(uniqueKeysWithValues: IOSJevUseCase.allCases.map { ($0.rawValue, jev.mode(for: $0).rawValue) })]
            if raw { result["api_key"] = sharedSettings.loadJevApiKey() }
            return result
        case "providers":
            let rows: [Fields] = sharedSettings.snapshot.providers.compactMap { provider in
                let key = ProviderRegistryStore.id(of: provider)
                guard id == nil || id == key else { return nil }
                var row: Fields = ["id": key,"name": provider.name,"enabled": provider.enabled,
                    "base_url": IOSEditableTool.address(ProviderRegistryStore.baseURL(of: provider), raw: raw),
                    "keyConfigured": ChatProviderConfiguration.hasUsableCredential(provider)]
                if id != nil {
                    row["models"] = provider.models.map { ["id":$0.id.toHexDashString(), "model":$0.modelId, "name":$0.displayName] }
                    if let openAI = provider as? ProviderSetting.OpenAI {
                        row["chat_completions_path"] = IOSEditableTool.address(openAI.chatCompletionsPath, raw: raw)
                        row["use_response_api"] = openAI.useResponseApi
                    }
                    if raw { row["api_key"] = IOSProviderConfigToolService.apiKey(of: provider) }
                }
                return row
            }
            return ["providers": rows, "slots": IOSProviderConfigToolService.slotMap(snapshot: sharedSettings.snapshot)]
        case "ssh_hosts":
            var result: Fields = ["defaultProfileId":settingsStore.sshDefaultProfileId ?? "", "hosts": try settingsStore.sshProfiles.filter { id == nil || id == $0.id }.map(object),
                                  "keys": try settingsStore.sshKeys.filter { id == nil || id == $0.id }.map(object)]
            if raw, let id {
                if let profile = settingsStore.sshProfiles.first(where: { $0.id == id }) {
                    switch try settingsStore.credentialForSSHProfile(profile) {
                    case .password(let text): result["password"] = text
                    case .privateKey(let text): result["private_key"] = text
                    case .secureEnclaveKey: result["extractable"] = false
                    case nil: break
                    }
                } else if let key = settingsStore.sshKeys.first(where: { $0.id == id }) {
                    result["private_key"] = try settingsStore.keyStore.loadSigningKey(metadata: key).extractablePrivateKey
                    result["extractable"] = result["private_key"] != nil
                }
            }
            return result
        case "voice_tts":
            let voice = sharedSettings.voiceSettings
            var result = try object(voice)
            result["cloudAsrApiKeyRef"] = nil
            result["cloudAsrBaseUrl"] = IOSEditableTool.address(voice.cloudAsrBaseUrl, raw: raw)
            result["profiles"] = try voice.profiles.filter { id == nil || id == $0.id }.map { profile in
                var row = try object(profile)
                row["apiKeyRef"] = nil
                row["baseUrl"] = IOSEditableTool.address(profile.baseUrl, raw: raw)
                if raw, id != nil { row["api_key"] = sharedSettings.resolvedTtsApiKey(for: profile) }
                return row
            }
            if let gemini = sharedSettings.resolvedGeminiLiveConfiguration() {
                var live = ["base_url": IOSEditableTool.address(gemini.baseUrl, raw: raw)]
                if raw, id == nil { live["api_key"] = gemini.apiKey }
                result["geminiLive"] = live
            }
            if raw, id == nil { result["cloudAsrApiKey"] = sharedSettings.resolvedCloudAsrConfiguration().apiKey }
            return result
        case "cloud":
            guard let config = MacGatewayStore.shared.slot(for: .cloud).cloudConfig else { throw InvalidEdit("云端配置不可用") }
            var result: Fields = ["revision": config.revision, "searchSources":config.searchSources,
                    "credentials": ["modelApiKey","exaApiKey","braveApiKey","proactiveL2ApiKey"].filter { config.keyConfigured(forCredentialKey: $0) }, "provider": config.model?.provider ?? "", "model_id": config.model?.modelId ?? "",
                    "base_url": IOSEditableTool.address(config.model?.baseUrl ?? "", raw: raw), "keyConfigured": config.model?.keyConfigured ?? false]
            if let lookup = config.backgroundLookup {
                result["backgroundLookup"] = ["mode":lookup.effectiveStatus.rawValue,"provider":lookup.provider,
                    "model_id":lookup.modelId,"base_url":IOSEditableTool.address(lookup.baseUrl, raw:raw),"keyConfigured":lookup.apiKeyConfigured] as Fields
            }
            return result
        case "persona_bots":
            let soul = agentSoulStore ?? AgentSoulStore.shared
            var rows: [Fields] = [["id":"main","name":soul.displayName,"tagline":soul.tagline,"instructions":soul.soulPrompt,
                                    "userAddressing":soul.userAddressing,"avatarPresetId":soul.avatarPresetId]]
            rows += SpecialistBotStore.shared.list().map { ["id":$0.id,"name":$0.name,"instructions":$0.instructions,"avatarEmoji":$0.avatarEmoji,"tagline":$0.tagline] }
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

    private func writeSettings(_ values: Fields) async throws {
        var changes: [() -> Void] = []
        let options = ["appearance": IOSAppearanceMode.allCases.map(\.rawValue), "language": IOSAppLanguage.allCases.map(\.rawValue),
                       "chatFont": IOSChatFont.allCases.map(\.rawValue), "replyDeliveryMode": IOSChatReplyDeliveryMode.allCases.map(\.rawValue)]
        for (key, value) in values {
            let invalid = InvalidEdit("设置值无效 \(key)")
            if let (storageKey, fallback) = preferences[key] {
                if let list = options[key] {
                    guard let choice = value as? String, list.contains(choice) else { throw invalid }
                } else if fallback is Double {
                    guard let scale = value as? Double, scale > 0 else { throw invalid }
                } else if !(value is Bool) { throw invalid }
                changes.append { self.sharedSettings.defaults.set(value, forKey: storageKey) }
            } else if let gate = IOSCapabilityGate(rawValue: key), let enabled = value as? Bool {
                changes.append { self.sharedSettings.setCapabilityGate(gate, enabled: enabled) }
            } else {
                switch key {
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
                    guard let count = value as? Int, count > 0 else { throw invalid }
                    changes.append { self.settingsStore.chatMaxToolResumeCount = count }
                case "terminalDefaultRuntime":
                    guard let runtime = IOSTerminalRuntimeKind(rawValue: value as? String ?? "") else { throw invalid }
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
        if values["mcp"] != nil {
            changedMcpServers.formUnion(mcpManager.servers.map(\.name))
            await mcpManager.syncAll()
            changedMcpServers.formUnion(mcpManager.servers.map(\.name))
        }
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
        if let name = values["apiStyle"] as? String {
            guard let style = IOSJevAPIStyle(rawValue: name) else { throw InvalidEdit("未知接口类型") }
            jev.setAPIStyle(style)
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
        if let live = values["geminiLive"] as? Fields {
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
            guard sharedSettings.upsertTtsProfile(profile, apiKey: values["api_key"] as? String) != nil else { throw InvalidEdit("语音配置保存失败") }
        } else {
            guard values["api_key"] == nil else { throw InvalidEdit("请指定 profile") }
            var row = try object(voice)
            row.merge(values) { _, new in new }
            sharedSettings.voiceSettings = try JSONDecoder().decode(IOSVoiceSettings.self, from: JSONSerialization.data(withJSONObject: row))
            if let key = values["cloudAsrApiKey"] as? String { sharedSettings.setCloudAsrApiKey(key) }
        }
    }

    private func writePersona(_ v: Fields, id: String?, deleting: Bool) throws {
        let bots = SpecialistBotStore.shared
        let name = v["name"] as? String
        let instructions = v["instructions"] as? String
        let tagline = v["tagline"] as? String
        let emoji = v["avatarEmoji"] as? String
        if id == "main" {
            let soul = agentSoulStore ?? AgentSoulStore.shared
            let ok = deleting ? soul.resetToDefault() : soul.update(displayName: name ?? soul.displayName, tagline: tagline ?? soul.tagline,
                soulPrompt: instructions ?? soul.soulPrompt, userAddressing: v["userAddressing"] as? String ?? soul.userAddressing,
                avatarPresetId: v["avatarPresetId"] as? String ?? soul.avatarPresetId)
            guard ok else { throw InvalidEdit("主化身保存失败") }
        } else if let id {
            let bot = try deleting ? bots.delete(id: id) : bots.update(id: id, name: name, avatarEmoji: emoji, tagline: tagline, instructions: instructions)
            guard bot != nil else { throw InvalidEdit("找不到专职助手") }
        } else {
            _ = try bots.create(name: name ?? "", instructions: instructions ?? "", avatarEmoji: emoji ?? SpecialistBotStore.defaultAvatarEmoji, tagline: tagline ?? "")
        }
    }

    private func writeCloud(_ v: Fields, deleting: Bool) async throws {
        let cloud = MacGatewayStore.shared.slot(for: .cloud)
        guard !cloud.cloudImporting, let config = cloud.cloudConfig else { throw InvalidEdit("云端配置不可用") }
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
