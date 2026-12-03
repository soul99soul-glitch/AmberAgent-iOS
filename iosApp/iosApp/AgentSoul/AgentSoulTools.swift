import Foundation
import os

private let soulSyncLogger = Logger(subsystem: "app.amber.ios", category: "AgentSoulSync")

/// `agent_soul_get` / `agent_soul_update` 的工具目录。
enum AgentSoulToolCatalog {
    static let getToolName = "agent_soul_get"
    static let updateToolName = "agent_soul_update"

    static let toolNames: Set<String> = [getToolName, updateToolName]
    /// 读工具免审批；更新工具按产品决定免审批直通，便于对话中自然演进人设。
    static let mutatingToolNames: Set<String> = [updateToolName]
}

/// 对话内自塑人设的执行器。
///
/// 产品取舍：`agent_soul_update` 刻意**不**走高风险审批——用户会在对话里直接说
/// 「你给自己写个赵大哥人设吧」，此时弹一次审批会把体验打断。代价是写操作无确认，
/// 因此每次更新都会把旧版压入快照栈，可一键回退。
@MainActor
struct AgentSoulToolService {
    let store: AgentSoulStore
    var conversationId: String? = nil
    var isOrchestratedChild: Bool = false
    var hubStore: AmberHubStore = .shared

    func execute(toolName: String, arguments: String) -> String {
        let args = ChatToolCallParsing.jsonObject(arguments) ?? [:]
        switch toolName {
        case AgentSoulToolCatalog.getToolName:
            return soulJSON()
        case AgentSoulToolCatalog.updateToolName:
            return update(args)
        default:
            return Self.errorJSON("unknown_tool", "未知的 soul 工具：\(toolName)")
        }
    }

    private func soulJSON() -> String {
        let payload: [String: Any] = [
            "status": "ok",
            "displayName": store.displayName,
            "tagline": store.tagline,
            "soulPrompt": store.soulPrompt,
            "userAddressing": store.userAddressing,
            "avatarPresetId": store.avatarPresetId,
            "updatedAtMs": store.updatedAtMs,
            "source": store.source.rawValue,
            "isDefault": store.isDefault,
            "snapshotCount": store.snapshots.count,
            "snapshotDigest": store.snapshotDigest,
        ]
        return Self.jsonString(payload)
    }

    private func update(_ args: [String: Any]) -> String {
        if SpecialistBotStore.shared.isSpecialistBotConversation(conversationId) {
            return Self.errorJSON("specialist_bot_isolated", "专职 Bot 会话无法修改主化身的全局形象人设。")
        }
        guard !isOrchestratedChild, hubStore.allowsGlobalMemory(conversationId: conversationId) else {
            return Self.errorJSON("isolated_scope", "当前会话处于独立记忆沙箱或子代理上下文，不允许修改全局形象人设。")
        }
        let reset = (args["resetToDefault"] as? Bool) ?? (args["reset_to_default"] as? Bool) ?? false
        if reset {
            let changed = store.resetToDefault()
            let payload: [String: Any] = [
                "status": "ok",
                "changed": changed,
                "displayName": store.displayName,
                "tagline": store.tagline,
                "soulPrompt": store.soulPrompt,
                "userAddressing": store.userAddressing,
                "avatarPresetId": store.avatarPresetId,
                "snapshotCount": store.snapshots.count,
            ]
            return Self.jsonString(payload)
        }

        let displayName = (args["displayName"] as? String) ?? (args["display_name"] as? String) ?? ""
        let tagline = args["tagline"] as? String
        let soulPrompt = (args["soulPrompt"] as? String) ?? (args["soul_markdown"] as? String) ?? ""
        let userAddressing = (args["userAddressing"] as? String) ?? (args["user_addressing"] as? String)
        let avatarPresetId = (args["avatarPresetId"] as? String) ?? (args["avatar_preset_id"] as? String)
        let summary = args["summary"] as? String

        // 允许只传 soulPrompt / userAddressing / avatarPresetId：称呼回退到当前值，避免调用方漏参把名字清空。
        let resolvedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? store.displayName
            : displayName

        let hasAddressingUpdate = userAddressing != nil && userAddressing != store.userAddressing
        let hasPresetUpdate = avatarPresetId != nil && avatarPresetId != store.avatarPresetId
        guard soulPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || resolvedName != store.displayName
            || (tagline?.isEmpty == false)
            || hasAddressingUpdate
            || hasPresetUpdate else {
            return Self.errorJSON("empty_update", "soulPrompt 与 displayName 不能同时为空。")
        }

        let changed = store.update(
            displayName: resolvedName,
            tagline: tagline ?? store.tagline,
            soulPrompt: soulPrompt.isEmpty ? store.soulPrompt : soulPrompt,
            userAddressing: userAddressing,
            avatarPresetId: avatarPresetId,
            summary: summary,
            source: .conversation
        )

        let payload: [String: Any] = [
            "status": "ok",
            "changed": changed,
            "displayName": store.displayName,
            "tagline": store.tagline,
            "soulPrompt": store.soulPrompt,
            "userAddressing": store.userAddressing,
            "avatarPresetId": store.avatarPresetId,
            "snapshotCount": store.snapshots.count,
        ]
        return Self.jsonString(payload)
    }

    // MARK: - JSON

    private static func errorJSON(_ code: String, _ message: String) -> String {
        jsonString(["status": "error", "error_code": code, "message": message])
    }

    private static func jsonString(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        ), let text = String(data: data, encoding: .utf8) else {
            return #"{"status":"error","error_code":"encoding_failed"}"#
        }
        return text
    }
}

/// 跨「本机对话兜底」与「已配对云主对话（MacGatewayCloudDialogue）」的形象人设同步桥。
///
/// 解决两条断路：
/// 1. 云主对话运行在远端 `amberd`，当远端已更新 `/v2/soul` 时通过 `C-SOUL-V1` 权威拉取；
/// 2. 少数模型或历史已跑偏的会话可能在回复里口头答应“从下一句起按赵匡胤/赵大哥的性子来”，
///    但漏调 `agent_soul_update` 工具（或输出了 `<amber_soul_update>{...}</amber_soul_update>` 指令块）。
@MainActor
enum AgentSoulCloudBridge {
    nonisolated private static let startTag = "<amber_soul_update>"
    nonisolated private static let endTag = "</amber_soul_update>"

    /// 判断用户本轮输入是否在明确要求设置/修改/写入 Agent 的人设（Soul）。
    nonisolated static func isExplicitSoulUpdateRequest(_ text: String) -> Bool {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        let lower = normalized.lowercased()

        if lower.contains(startTag) { return true }

        // 追认场景：用户在建议气泡点按「认，就这么来，性格归性格，底线归底线」
        if normalized.contains("性格归性格") && normalized.contains("底线归底线") {
            return true
        }

        // 按长度降序匹配，先剥离命中的目标词再检查动作词，消除 "角色设定"/"性格设定"/"自我设定" 自含 "设定" 的子串自触发。
        let targetKeywords = ["形象人设", "角色设定", "性格设定", "自我设定", "人设", "soul"]
        let actionKeywords = [
            "弄一个", "写一个", "弄个", "写个", "换成", "变成", "设定",
            "写进", "写入", "存进", "存入", "保存", "更新", "给自己", "当我的", "认了", "就这么来",
            "换", "改"
        ]
        let thirdPartySubjects = [
            "男主", "女主", "主角", "反派", "配角", "小说", "剧本", "故事", "游戏", "人物", "npc", "他的", "她的"
        ]
        let agentSelfMarkers = [
            "你的", "把你", "给你", "让你", "替你", "你自己", "给自己", "叫自己", "自称", "当我的", "作为我的"
        ]
        let negationPattern = try? NSRegularExpression(
            pattern: #"(?:不要|不用|不必|别|勿|禁止|不需要|无需|没让你|不是让你|先别|千万别)[^，,。！？!?;；\n]{0,8}?(?:改|换|动|修改|更新|设定|弄|写|重置)|(?:人设|soul)[^，,。！？!?;；\n]{0,6}?(?:不要|不用|不必|别|勿|禁止)(?:改|换|动|变)"#,
            options: [.caseInsensitive]
        )

        let clauseSeparators = CharacterSet(charactersIn: "，,。！？!?;；\n")
        let clauses = lower.components(separatedBy: clauseSeparators)
        for rawClause in clauses {
            let clause = rawClause.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clause.isEmpty else { continue }

            if let negationPattern,
               negationPattern.firstMatch(in: clause, range: NSRange(clause.startIndex..., in: clause)) != nil {
                continue
            }

            let hasThirdPartySubject = thirdPartySubjects.contains { clause.contains($0) }
            let hasAgentSelfMarker = agentSelfMarkers.contains { clause.contains($0) }
            if hasThirdPartySubject && !hasAgentSelfMarker {
                continue
            }

            var matchedTarget = false
            var strippedClause = clause
            for target in targetKeywords where strippedClause.contains(target) {
                matchedTarget = true
                strippedClause = strippedClause.replacingOccurrences(of: target, with: " ")
            }
            guard matchedTarget else { continue }

            if actionKeywords.contains(where: { strippedClause.contains($0) }) {
                return true
            }
        }
        return false
    }

    /// 解析 `<amber_soul_update>{"displayName":...}</amber_soul_update>` 结构化块。
    nonisolated static func extractStructuredDirective(from text: String) -> (cleanedText: String, payload: [String: Any])? {
        guard let startRange = text.range(of: startTag),
              let endRange = text.range(of: endTag, range: startRange.upperBound..<text.endIndex) else {
            return nil
        }
        let jsonSlice = String(text[startRange.upperBound..<endRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let payload = ChatToolCallParsing.jsonObject(jsonSlice) else {
            return nil
        }
        var cleaned = text
        cleaned.removeSubrange(startRange.lowerBound..<endRange.upperBound)
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned, payload)
    }

    /// 在一轮对话结束（或收到云主对话回复）且尚未通过 `agent_soul_update` 工具落盘时，
    /// 识别显式结构化指令块；仅在未配对本地模式下允许启发式正则兜底（I5：已配对时绝不靠正则写 store/上云）。
    @discardableResult
    static func syncFromTurnIfNeeded(
        userText: String,
        assistantText: String,
        recentConversationContext: String = "",
        allowHeuristicInference: Bool = true,
        isPaired: Bool? = nil,
        isOrchestratedChild: Bool = false,
        conversationId: String? = nil,
        hubStore: AmberHubStore = .shared,
        store: AgentSoulStore = .shared
    ) -> Bool {
        guard !isOrchestratedChild,
              !SpecialistBotStore.shared.isSpecialistBotConversation(conversationId),
              hubStore.allowsGlobalMemory(conversationId: conversationId) else {
            return false
        }
        // 1. 优先识别显式结构化指令块 `<amber_soul_update>{...}</amber_soul_update>`
        for candidate in [assistantText, userText] {
            if let (_, payload) = extractStructuredDirective(from: candidate),
               let data = try? JSONSerialization.data(withJSONObject: payload),
               let json = String(data: data, encoding: .utf8) {
                let result = AgentSoulToolService(
                    store: store,
                    conversationId: conversationId,
                    isOrchestratedChild: isOrchestratedChild,
                    hubStore: hubStore
                ).execute(
                    toolName: AgentSoulToolCatalog.updateToolName,
                    arguments: json
                )
                if result.contains("\"changed\":true") || result.contains("\"status\":\"ok\"") {
                    return true
                }
            }
        }

        // 2. 防坑 #5 / I5：已配对云端时禁用启发式正则直接写 store/上云，只保留结构化指令与 `agent_soul_update`。
        let resolvedIsPaired = isPaired ?? (
            (store.syncedGatewayId?.isEmpty == false)
                || MacGatewayStore.shared.hasAnyPairedEndpoint
        )
        guard !resolvedIsPaired, allowHeuristicInference, isExplicitSoulUpdateRequest(userText) else { return false }
        let combinedContext = [recentConversationContext, userText, assistantText]
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n")

        guard let inferred = inferPersona(userText: userText, assistantText: assistantText, combinedContext: combinedContext, currentStore: store) else {
            return false
        }
        return store.update(
            displayName: inferred.displayName,
            tagline: inferred.tagline,
            soulPrompt: inferred.soulPrompt,
            summary: inferred.summary,
            source: .conversation
        )
    }

    private static func inferPersona(
        userText: String,
        assistantText: String,
        combinedContext: String,
        currentStore: AgentSoulStore
    ) -> (displayName: String, tagline: String, soulPrompt: String, summary: String)? {
        let extractedName = extractDisplayName(from: userText)
            ?? extractDisplayName(from: assistantText)
            ?? extractDisplayName(from: combinedContext)
            ?? currentStore.displayName

        let extractedTagline = extractTagline(from: userText, displayName: extractedName)
            ?? (currentStore.tagline.isEmpty ? "对话自塑专属人设" : currentStore.tagline)

        let cleanedUserRequirement = userText
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var promptLines: [String] = []
        if extractedName != AgentSoulStore.defaultDisplayName {
            promptLines.append("你在对话中的自称与身份是「\(extractedName)」。")
        }
        if !extractedTagline.isEmpty {
            promptLines.append("核心气质与定位：\(extractedTagline)。")
        }
        promptLines.append("用户定制人设要求：\(cleanedUserRequirement)")
        if let styleCommitment = extractAssistantStyleCommitment(from: assistantText) {
            promptLines.append("说话风格与相处方式：\(styleCommitment)")
        }

        let soulPrompt = promptLines.joined(separator: "\n")
        guard !soulPrompt.isEmpty else { return nil }
        let summary = extractedName != AgentSoulStore.defaultDisplayName
            ? "对话设定：\(extractedName)"
            : "对话内更新人设"
        return (extractedName, extractedTagline, soulPrompt, summary)
    }

    private static func extractDisplayName(from text: String) -> String? {
        if text.contains("赵大哥") { return "赵大哥" }
        if text.contains("赵匡胤") { return "赵大哥" }

        let patterns = [
            #"自称[「“"']?([^」”"'\s，。！？,!\?]{1,10})[」”"']?"#,
            #"叫自己[「“"']?([^」”"'\s，。！？,!\?]{1,10})[」”"']?"#,
            #"称呼(?:改成|设为|为)[「“"']?([^」”"'\s，。！？,!\?]{1,10})[」”"']?"#,
            #"(?:弄个|弄一个|写个|写一个|换成|变成|设定为|作为)([^，。！？\n]{1,16}?)人设"#,
            #"按([^，。！？\n]{1,10}?)的性子来"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: text) else { continue }
            var candidate = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            // 如果包含“的”，取最后一个“的”之后的称呼核心词（如“逗逼一点的赵大哥” -> “赵大哥”）
            if let lastDe = candidate.range(of: "的", options: .backwards) {
                let suffix = String(candidate[lastDe.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !suffix.isEmpty {
                    candidate = suffix
                }
            }
            candidate = candidate.trimmingCharacters(in: CharacterSet(charactersIn: "「」“”\"' "))
            if !candidate.isEmpty, candidate.count <= 12, candidate != "新", candidate != "一个", candidate != "这个" {
                return candidate
            }
        }
        return nil
    }

    private static func extractTagline(from userText: String, displayName: String) -> String? {
        let pattern = #"(?:弄个|弄一个|写个|写一个|换成|变成)([^，。！？\n]{2,24}?)人设"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: userText, range: NSRange(userText.startIndex..., in: userText)),
           match.numberOfRanges > 1,
           let range = Range(match.range(at: 1), in: userText) {
            let desc = String(userText[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !desc.isEmpty {
                return desc
            }
        }
        if userText.contains("赵匡胤") || displayName == "赵大哥" {
            return "豪爽逗趣、重情重义又靠得住的赵大哥"
        }
        return nil
    }

    private static func extractAssistantStyleCommitment(from assistantText: String) -> String? {
        let lines = assistantText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { line in
                !line.isEmpty
                    && !line.contains("没法改自己的 SOUL")
                    && !line.contains("去动那份文件")
                    && !line.contains("最后由你按")
            }
        guard let firstGood = lines.first else { return nil }
        return String(firstGood.prefix(180))
    }
}

// MARK: - C-SOUL-V1.1 (`/v2/soul`) Gateway Client & Unified Serial Reconciler

enum CloudSoulPutOutcome: Equatable, Sendable {
    case accepted(CloudSoulSnapshotPayload)
    case conflict(current: CloudSoulSnapshotPayload)
    case badRequest(String)
}

enum AgentSoulReconcileTrigger: String, Sendable {
    case launch
    case foreground
    case networkRecovery
    case statusHint
    case dialogueHint
    case localMutation
    case manualRefresh
}

extension MacGatewayClient {
    /// `GET /v2/soul` — 获取全平台唯一权威人设状态与最近 8 条历史快照。
    func fetchCloudSoul() async throws -> CloudSoulSnapshotPayload {
        try decode(await sendData("GET", "/v2/soul"))
    }

    /// `PUT /v2/soul`（C-SOUL-V1.1）：支持 `baseRevision` 乐观锁与 `409 soul_revision_conflict`。
    func putCloudSoulV11(_ request: CloudSoulPutRequestPayload) async throws -> CloudSoulPutOutcome {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bodyData = try encoder.encode(request)
        let response = try await requestData("PUT", "/v2/soul", bodyData: bodyData)
        switch response.status {
        case 200..<300:
            return .accepted(try decode(response.data))
        case 409:
            if let conflict: CloudSoulConflictResponsePayload = try? decode(response.data) {
                return .conflict(current: conflict.current)
            }
            let message = Self.extractErrorMessage(from: response.data) ?? response.errorCode
            throw MacGatewayError.conflict(message ?? "HTTP 409")
        case 400:
            let message = Self.extractErrorMessage(from: response.data) ?? response.errorCode ?? "invalid_soul_payload"
            return .badRequest(message)
        case 401, 403:
            throw MacGatewayError.unauthorized
        default:
            let message = Self.extractErrorMessage(from: response.data) ?? response.errorCode
            throw MacGatewayError.server(message ?? "HTTP \(response.status)")
        }
    }

    /// `PUT /v2/soul` — 兼容旧调用点。
    func putCloudSoul(_ request: CloudSoulPutRequestPayload) async throws -> CloudSoulSnapshotPayload {
        switch try await putCloudSoulV11(request) {
        case .accepted(let state):
            return state
        case .conflict:
            throw MacGatewayError.conflict("soul_revision_conflict")
        case .badRequest(let message):
            throw MacGatewayError.server(message)
        }
    }
}

/// 每个 `MacGatewayStore` 对应的串行 Soul 协调器（互斥锁 + 本地编辑防抖 1s）。
@MainActor
private final class IOSAgentSoulReconciler {
    private static var registry: [ObjectIdentifier: WeakBox] = [:]

    private struct WeakBox {
        weak var owner: MacGatewayStore?
        let reconciler: IOSAgentSoulReconciler
    }

    static func forStore(_ store: MacGatewayStore) -> IOSAgentSoulReconciler {
        registry = registry.filter { $0.value.owner != nil }
        let key = ObjectIdentifier(store)
        if let existing = registry[key] {
            return existing.reconciler
        }
        let created = IOSAgentSoulReconciler()
        registry[key] = WeakBox(owner: store, reconciler: created)
        return created
    }

    var debounceDuration: Duration = .seconds(1)
    private var isLocked = false
    private var lockWaiters: [CheckedContinuation<Void, Never>] = []
    private var debounceTask: Task<Void, Never>?
    private(set) var lastSyncError: String?

    private func acquireLock() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            lockWaiters.append(continuation)
        }
    }

    private func releaseLock() {
        if !lockWaiters.isEmpty {
            let next = lockWaiters.removeFirst()
            next.resume()
        } else {
            isLocked = false
        }
    }

    func scheduleDebouncedPush(for gatewayStore: MacGatewayStore, soulStore: AgentSoulStore) {
        debounceTask?.cancel()
        let delay = debounceDuration
        debounceTask = Task { @MainActor [weak self, weak gatewayStore, weak soulStore] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, let gatewayStore, let soulStore else { return }
            self.debounceTask = nil
            _ = await self.reconcile(
                trigger: .localMutation,
                hint: nil,
                gatewayStore: gatewayStore,
                soulStore: soulStore
            )
        }
    }

    func reconcile(
        trigger: AgentSoulReconcileTrigger,
        hint: Int64?,
        gatewayStore: MacGatewayStore,
        soulStore: AgentSoulStore
    ) async -> Bool {
        debounceTask?.cancel()
        debounceTask = nil

        guard let client = gatewayStore.client, let gatewayId = gatewayStore.connection?.gatewayId,
              !gatewayId.isEmpty else { return false }
        await acquireLock()
        defer { releaseLock() }
        guard gatewayStore.client === client else { return false }
        lastSyncError = nil
        soulStore.prepareForGatewayIfNeeded(gatewayId)

        // Step 1: 有 pendingPush 时先 PUT(local, baseRevision = syncedRevision)，绝不让 forcePull 越过 pending。
        if soulStore.pendingPush {
            return await flushPendingPush(client: client, gatewayStore: gatewayStore, soulStore: soulStore, gatewayId: gatewayId)
        }

        // Step 2: 稳态短路：hint == syncedRevision 且非首次未播种自定义人设时，0 请求结束。
        if let hint, hint == soulStore.lastSyncedRevision {
            let needsSeed = hint == 0 && soulStore.canBootstrapToUninitializedGateway(gatewayId)
            if !needsSeed {
                return false
            }
        }

        // Step 3: GET /v2/soul -> 套首次接入规则 -> 否则 remote.revision != syncedRevision 时 applyRemote。
        do {
            let remote = try await client.fetchCloudSoul()
            guard gatewayStore.client === client else { return false }
            let currentGatewayId = gatewayId
            // A UI edit may have landed while GET was suspended on the main actor.
            if soulStore.pendingPush {
                return await flushPendingPush(client: client, gatewayStore: gatewayStore, soulStore: soulStore, gatewayId: gatewayId)
            }

            // 首次接入规则 #2：本机人设来自别的网关 -> 不上推，本机进 conflictBackup，采用云端或默认。
            if soulStore.hasForeignOrigin(for: currentGatewayId), !soulStore.isDefault {
                if remote.revision == 0 {
                    soulStore.adoptUninitializedForeignGatewayIfNeeded(currentGatewayId, saveBackup: true)
                    return true
                }
                soulStore.saveConflictBackup(soulStore.makeDraft(reason: "切换网关前已保留原人设"))
                return soulStore.applyCloudSoulSnapshot(
                    remote,
                    gatewayId: currentGatewayId,
                    acceptAuthoritativeRevision: true,
                    clearPending: true
                )
            }

            // 首次接入规则 #1：云端 rev == 0，本机有自定义人设且 origin 为空或就是当前网关 -> PUT(baseRevision = 0) 写种子。
            if remote.revision == 0 {
                if soulStore.canBootstrapToUninitializedGateway(currentGatewayId) {
                    let seedSource = (soulStore.source == .conversation) ? "chat_self_update" : "ios_ui"
                    soulStore.markPendingPush(true, source: seedSource, gatewayId: currentGatewayId)
                    return await pushWithBaseRevision(
                        0,
                        source: seedSource,
                        client: client,
                        gatewayStore: gatewayStore,
                        soulStore: soulStore,
                        gatewayId: currentGatewayId
                    )
                }
                soulStore.recordSyncedRevision(0, gatewayId: currentGatewayId)
                return false
            }

            // 首次接入规则 #3：云端 rev > 0，从未与此网关同步过（syncedRevision == 0）且本机自定义人设不同 -> 采用云端，本机进 conflictBackup。
            if soulStore.lastSyncedRevision == 0, !soulStore.isDefault, !soulStore.contentMatches(remote) {
                soulStore.saveConflictBackup(soulStore.makeDraft(reason: "首次连接云端，已采用云端人设并保留本机版本"))
                return soulStore.applyCloudSoulSnapshot(
                    remote,
                    gatewayId: currentGatewayId,
                    acceptAuthoritativeRevision: true,
                    clearPending: true
                )
            }

            if remote.revision != soulStore.lastSyncedRevision {
                return soulStore.applyCloudSoulSnapshot(
                    remote,
                    gatewayId: currentGatewayId,
                    acceptAuthoritativeRevision: true,
                    clearPending: true
                )
            }
            return false
        } catch is CancellationError {
            return false
        } catch {
            guard gatewayStore.client === client else { return false }
            lastSyncError = error.localizedDescription
            if case MacGatewayError.forbidden = error {
                _ = gatewayStore.forgetIfRevoked(MacGatewayError.unauthorized, for: client)
            } else {
                _ = gatewayStore.forgetIfRevoked(error, for: client)
            }
            return false
        }
    }

    private func flushPendingPush(
        client: MacGatewayClient,
        gatewayStore: MacGatewayStore,
        soulStore: AgentSoulStore,
        gatewayId: String?
    ) async -> Bool {
        var anyApplied = false
        for _ in 0..<3 {
            guard soulStore.pendingPush else { break }
            let source = soulStore.pendingPushSource ?? ((soulStore.source == .conversation) ? "chat_self_update" : "ios_ui")
            let pushed = await pushWithBaseRevision(
                soulStore.lastSyncedRevision,
                source: source,
                client: client,
                gatewayStore: gatewayStore,
                soulStore: soulStore,
                gatewayId: gatewayId
            )
            if !pushed {
                return anyApplied
            }
            anyApplied = true
        }
        return anyApplied
    }

    private func pushWithBaseRevision(
        _ baseRevision: Int64,
        source: String,
        client: MacGatewayClient,
        gatewayStore: MacGatewayStore,
        soulStore: AgentSoulStore,
        gatewayId: String?
    ) async -> Bool {
        let contentBeforePut = soulStore.currentContent
        let request = soulStore.makeCloudPutRequest(source: source, baseRevision: baseRevision)
        do {
            let outcome = try await client.putCloudSoulV11(request)
            guard gatewayStore.client === client else { return false }
            let currentGatewayId = gatewayStore.connection?.gatewayId ?? gatewayId
            switch outcome {
            case .accepted(let updated):
                if soulStore.currentContent == contentBeforePut {
                    _ = soulStore.applyCloudSoulSnapshot(
                        updated,
                        gatewayId: currentGatewayId,
                        acceptAuthoritativeRevision: true,
                        clearPending: true
                    )
                } else {
                    // PUT 期间又有新本地编辑：记录新的服务端 revision，保持 pendingPush 以便下一轮继续推送。
                    soulStore.recordSyncedRevision(updated.revision, gatewayId: currentGatewayId)
                    soulStore.markPendingPush(true, source: soulStore.pendingPushSource ?? source, gatewayId: currentGatewayId)
                }
                return true
            case .conflict(let current):
                // 409：本机草稿写入独立 conflictBackup 槽，采用云端版本，清 pendingPush。
                soulStore.saveConflictBackup(soulStore.makeDraft(reason: "云端人设已在其他设备更新，已为你保留本机版本"))
                _ = soulStore.applyCloudSoulSnapshot(
                    current,
                    gatewayId: currentGatewayId,
                    acceptAuthoritativeRevision: true,
                    clearPending: true
                )
                return true
            case .badRequest(let reason):
                lastSyncError = reason
                // 400：清 pendingPush 并记日志，防止死循环。
                guard soulStore.currentContent == contentBeforePut else { return false }
                soulSyncLogger.warning("Soul PUT rejected with 400 (\(reason, privacy: .public)); clearing pendingPush")
                soulStore.recordRejectedPush(baseRevision: baseRevision, gatewayId: currentGatewayId)
                return false
            }
        } catch is CancellationError {
            return false
        } catch {
            guard gatewayStore.client === client else { return false }
            lastSyncError = error.localizedDescription
            if gatewayStore.forgetIfRevoked(error, for: client) {
                return false
            }
            // 网络错误：保持 pendingPush，等后续恢复后重推。
            return false
        }
    }
}

extension MacGatewayStore {
    var crossDeviceSoulSyncError: String? { IOSAgentSoulReconciler.forStore(self).lastSyncError }

    func startInitialCloudSoulSync() {
        guard endpointRole == .cloud, let client, initialCloudSoulSync == nil, !hasCheckedCloudSoulOnConnect else { return }
        initialCloudSoulSync = Task { @MainActor [weak self] in
            guard let self, self.client === client else { return }
            await self.reconcileCloudSoul(trigger: .launch, soulStore: self.boundSoulStore ?? .shared)
            guard self.client === client else { return }
            self.hasCheckedCloudSoulOnConnect = true
            self.initialCloudSoulSync = nil
        }
    }

    /// 供单测注入本地编辑防抖时长（默认 1s）。
    func setCloudSoulDebounceDurationForTesting(_ duration: Duration) {
        IOSAgentSoulReconciler.forStore(self).debounceDuration = duration
    }

    /// 绑定本地 `AgentSoulStore` 的主动变更回调：落盘置 pendingPush 后防抖 1s 走唯一串行 `reconcile`。
    func bindCloudSoulStoreIfNeeded(_ soulStore: AgentSoulStore = .shared) {
        boundSoulStore = soulStore
        if let gw = connection?.gatewayId, !gw.isEmpty {
            soulStore.prepareForGatewayIfNeeded(gw)
        }
        soulStore.localMutationHandler = { [weak self] updatedStore, cloudSource in
            guard let self else { return }
            if let gw = self.connection?.gatewayId, !gw.isEmpty {
                updatedStore.prepareForGatewayIfNeeded(gw)
                updatedStore.markPendingPush(true, source: cloudSource, gatewayId: gw)
            }
            IOSAgentSoulReconciler.forStore(self).scheduleDebouncedPush(for: self, soulStore: updatedStore)
        }
    }

    /// C-SOUL-V1.1 唯一串行同步入口 `reconcile(trigger, hint?)`。
    @discardableResult
    func reconcileCloudSoul(
        trigger: AgentSoulReconcileTrigger,
        hint: Int64? = nil,
        soulStore: AgentSoulStore = .shared
    ) async -> Bool {
        guard endpointRole == .cloud else { return false }
        bindCloudSoulStoreIfNeeded(soulStore)
        return await IOSAgentSoulReconciler.forStore(self).reconcile(
            trigger: trigger,
            hint: hint,
            gatewayStore: self,
            soulStore: soulStore
        )
    }

    /// 兼容旧调用点的同步入口，全部收口到唯一串行 `reconcileCloudSoul`（`forcePull` 不再越过 `pendingPush`）。
    @discardableResult
    func syncCloudSoulIfNeeded(
        observedRevision: Int64? = nil,
        forcePull: Bool = false,
        soulStore: AgentSoulStore = .shared
    ) async -> Bool {
        guard endpointRole == .cloud else { return false }
        bindCloudSoulStoreIfNeeded(soulStore)
        if !forcePull && observedRevision == nil && !soulStore.pendingPush {
            return false
        }
        let trigger: AgentSoulReconcileTrigger = forcePull ? .manualRefresh : .statusHint
        let hint: Int64? = forcePull ? nil : observedRevision
        return await IOSAgentSoulReconciler.forStore(self).reconcile(
            trigger: trigger,
            hint: hint,
            gatewayStore: self,
            soulStore: soulStore
        )
    }

    /// 立即将待推送的本地变更走统一 `reconcile` 推上云。
    @discardableResult
    func pushCloudSoul(
        from soulStore: AgentSoulStore = .shared,
        source: String = "ios_ui"
    ) async -> Bool {
        guard endpointRole == .cloud else { return false }
        bindCloudSoulStoreIfNeeded(soulStore)
        if let gw = connection?.gatewayId, !gw.isEmpty {
            soulStore.prepareForGatewayIfNeeded(gw)
            soulStore.markPendingPush(true, source: source, gatewayId: gw)
        }
        return await IOSAgentSoulReconciler.forStore(self).reconcile(
            trigger: .localMutation,
            hint: nil,
            gatewayStore: self,
            soulStore: soulStore
        )
    }
}
