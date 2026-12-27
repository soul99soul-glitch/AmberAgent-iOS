import Foundation
@preconcurrency import Shared

@MainActor
extension ChatToolRuntime {
    func pendingSessionReadToolCall(
        in messages: [UIMessage],
        availableToolNames: Set<String>
    ) -> UIMessagePart.Tool? {
        let sessionToolNames: Set<String> = [
            "session_search", "session_read", "history_search", "history_fetch", ChatEpisodeRecallTool.name
        ]
        for message in messages.reversed() where message.role == MessageRole.assistant {
            if let toolCall = message.parts.compactMap({ $0 as? UIMessagePart.Tool })
                .first(where: {
                    sessionToolNames.contains($0.toolName)
                        && availableToolNames.contains($0.toolName)
                        && $0.output.isEmpty
                }) {
                return toolCall
            }
        }
        return nil
    }

    /// runtime_status 的待执行检测。只识别可见且 output 为空的调用
    /// （照 pendingSessionReadToolCall 模式）。
    func pendingRuntimeStatusToolCall(
        in messages: [UIMessage],
        availableToolNames: Set<String>
    ) -> UIMessagePart.Tool? {
        for message in messages.reversed() where message.role == MessageRole.assistant {
            if let toolCall = message.parts.compactMap({ $0 as? UIMessagePart.Tool })
                .first(where: {
                    $0.toolName == "runtime_status"
                        && availableToolNames.contains($0.toolName)
                        && $0.output.isEmpty
                }) {
                return toolCall
            }
        }
        return nil
    }

    /// session_search / session_read 执行入口：本地只读，无审批、无网络。
    func executeSessionReadToolCall(_ pending: ChatPendingToolApproval) async -> ChatToolRuntimeResult {
        let resultText = await dispatchSessionReadToolCall(
            pending.toolCall,
            conversationId: pending.conversationId
        )
        return .completed(messagesByFinishingToolCall(
            pending.toolCall,
            outputText: resultText,
            in: pending.baseMessages
        ))
    }

    func dispatchSessionReadToolCall(
        _ toolCall: UIMessagePart.Tool,
        conversationId: KotlinUuid? = nil
    ) async -> String {
        if toolCall.toolName == "runtime_status" {
            return dispatchRuntimeStatusToolCall(toolCall, toolExposureBridge: nil)
        }
        return await sessionReadTool.dispatch(toolCall, conversationId: conversationId)
    }
}

@MainActor
final class ChatSessionReadTool {
    private let conversationStoreProvider: (() -> IOSConversationStore?)?

    init(conversationStoreProvider: (() -> IOSConversationStore?)?) {
        self.conversationStoreProvider = conversationStoreProvider
    }

    // MARK: - 跨会话读取（session_search / session_read）执行体

    // 契约常量与 KMP 声明默认值/上限同源（session_search limit [1,20] 默认 8；
    // session_read max_messages [1,50] 默认 20）。
    static let sessionSearchDefaultLimit = 8
    static let sessionSearchMaxLimit = 20
    static let sessionReadDefaultMaxMessages = 20
    static let sessionReadMaxMessages = 50
    /// 单条消息投影文本截断上限（字符）。
    static let sessionReadMessageTextLimit = 2_000
    /// 总输出截断上限（消息投影合计，JSON 编码前）。
    static let sessionReadTotalOutputLimit = 12_000
    /// 单条全文分页的默认字符数与请求上限。分页结果还会按实际 JSON
    /// 序列化长度再收窄，避免下面的工具输出收口改写 text 而跳过游标。
    static let sessionReadPageDefaultMaxChars = 2_000
    static let sessionReadPageMaxChars = 8_000

    /// 执行体：无 store 注入时结构化「不可用」；会话不存在给
    /// `{status:error, reason:"conversation not found"}`；非法 conversation_id
    /// 走 Foundation 预校验（M4 先例：K/N `Uuid.parse` 对非法串终止进程，
    /// 必须先用 `UUID(uuidString:)` 拦截）。
    func dispatch(
        _ toolCall: UIMessagePart.Tool,
        conversationId: KotlinUuid? = nil
    ) async -> String {
        guard let store = conversationStoreProvider?() else {
            return ChatToolOutputFormatter.toolFailureJSON(
                toolName: toolCall.toolName,
                reason: "会话读取工具当前不可用。",
                status: "failed"
            )
        }
        switch toolCall.toolName {
        case "session_search":
            return await Self.executeSessionSearch(toolCall: toolCall, store: store)
        case "session_read":
            return await Self.executeSessionRead(toolCall: toolCall, store: store)
        case "history_search":
            return await Self.executeHistorySearch(
                toolCall: toolCall, store: store, conversationId: conversationId
            )
        case "history_fetch":
            return await Self.executeHistoryFetch(
                toolCall: toolCall, store: store, conversationId: conversationId
            )
        case ChatEpisodeRecallTool.name:
            return await ChatEpisodeRecallTool.execute(
                arguments: toolCall.input,
                currentConversationId: conversationId,
                conversationStore: store
            )
        default:
            return ChatToolOutputFormatter.toolFailureJSON(
                toolName: toolCall.toolName,
                reason: "未知的会话工具。",
                status: "failed"
            )
        }
    }

    private static func executeSessionSearch(
        toolCall: UIMessagePart.Tool,
        store: IOSConversationStore
    ) async -> String {
        guard let args = ChatToolCallParsing.jsonObject(toolCall.input),
              let query = args["query"] as? String,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ChatToolOutputFormatter.toolFailureJSON(
                toolName: toolCall.toolName,
                reason: "session_search 参数无效：需要非空 query。",
                status: "failed"
            )
        }
        let requestedLimit = (args["limit"] as? Int) ?? sessionSearchDefaultLimit
        let limit = min(max(requestedLimit, 1), sessionSearchMaxLimit)
        let hits = await store.sessionSearchHits(query: query, limit: limit)
        var payload: [String: Any] = [
            "ok": true,
            "tool": toolCall.toolName,
            "status": "ok",
            "query": query,
            "results": hits.map { hit -> [String: Any] in
                [
                    "conversation_id": hit.conversationId.toHexDashString(),
                    "title": hit.title,
                    "snippet": IOSContextCompactionFidelity.redactCredentials(hit.snippet),
                    "updated_at": hit.updatedAt,
                    "message_count": hit.messageCount,
                ]
            },
        ]
        if hits.isEmpty {
            payload["hint"] = "没有找到匹配的会话，试试换一个关键词。"
        }
        return IOSWorkspaceStore.json(payload)
    }

    private static func executeSessionRead(
        toolCall: UIMessagePart.Tool,
        store: IOSConversationStore,
        conversationIdOverride: KotlinUuid? = nil,
        pageToolName: String = "session_read",
        pageExtra: [String: Any] = [:],
        includeToolDetails: Bool = false
    ) async -> String {
        guard let args = ChatToolCallParsing.jsonObject(toolCall.input),
              let rawId = conversationIdOverride?.toHexDashString() ?? (args["conversation_id"] as? String) else {
            return ChatToolOutputFormatter.toolFailureJSON(
                toolName: toolCall.toolName,
                reason: "\(toolCall.toolName) 参数无效：需要 conversation_id。",
                status: "failed"
            )
        }
        // M4 先例：K/N 的 KotlinUuid.parse 对非法串在导出下终止进程（NSException）——
        // 先用 Foundation UUID(uuidString:) 正则级预校验拦截（并归一化小写）。
        let normalizedId = rawId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard UUID(uuidString: normalizedId) != nil else {
            return ChatToolOutputFormatter.toolFailureJSON(
                toolName: toolCall.toolName,
                reason: "conversation_id 不是合法的会话 id：\(rawId)。请用 session_search 获取 conversation_id。",
                status: "failed"
            )
        }
        let conversationId = KotlinUuid.companion.parse(uuidString: normalizedId)
        let requestedMax = (args["max_messages"] as? Int) ?? sessionReadDefaultMaxMessages
        let maxMessages = min(max(requestedMax, 1), sessionReadMaxMessages)

        guard let resolved = await resolveConversationWindow(
            conversationId,
            store: store,
            minTail: Int32(max(maxMessages, 80))
        ) else {
            return IOSWorkspaceStore.json([
                "status": "error",
                "reason": "conversation not found",
            ])
        }
        let conversation = resolved.conversation

        // `message_id` selects a single persisted message for lossless paging.
        // Direct SQLite lookup (`fetchNodesByMessageId`) works even when the message
        // lies outside the in-memory hot window; falls back to hot window for
        // unsaved in-memory messages.
        if let rawMessageId = args["message_id"] {
            guard let requestedMessageId = (rawMessageId as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !requestedMessageId.isEmpty else {
                return ChatToolOutputFormatter.toolFailureJSON(
                    toolName: toolCall.toolName,
                    reason: "\(toolCall.toolName) 参数无效：message_id 必须是非空字符串。",
                    status: "failed"
                )
            }

            let normalizedMessageId = requestedMessageId.lowercased()
            let fetchedNodes = (try? await store.storage.fetchNodesByMessageId(
                id: conversationId,
                messageIds: [requestedMessageId]
            )) ?? []
            let message = fetchedNodes
                .compactMap { $0.second }
                .flatMap { $0.messages }
                .first(where: { Self.sessionMessageId($0).lowercased() == normalizedMessageId })
                ?? Self.searchableMessages(of: conversation).first(where: {
                    Self.sessionMessageId($0).lowercased() == normalizedMessageId
                })
            guard let message else {
                return IOSWorkspaceStore.json([
                    "ok": false,
                    "tool": toolCall.toolName,
                    "status": "error",
                    "error": "message_not_found",
                    "reason": "message not found",
                    "message_id": requestedMessageId,
                ])
            }

            let fullText = Self.projectMessageText(message, includeToolDetails: includeToolDetails)
            let totalChars = fullText.count
            let offset: Int
            if let rawOffset = args["offset"] {
                guard let value = rawOffset as? Int else {
                    return ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolCall.toolName,
                        reason: "\(toolCall.toolName) 参数无效：offset 必须是非负整数。",
                        status: "failed"
                    )
                }
                offset = value
            } else {
                offset = 0
            }
            guard offset >= 0, offset <= totalChars else {
                return ChatToolOutputFormatter.toolFailureJSON(
                    toolName: toolCall.toolName,
                    reason: "\(toolCall.toolName) 参数无效：offset 必须在 0 到 \(totalChars) 之间。",
                    status: "failed"
                )
            }

            let maxChars: Int
            if let rawMaxChars = args["max_chars"] {
                guard let value = rawMaxChars as? Int, value > 0 else {
                    return ChatToolOutputFormatter.toolFailureJSON(
                        toolName: toolCall.toolName,
                        reason: "\(toolCall.toolName) 参数无效：max_chars 必须是正整数。",
                        status: "failed"
                    )
                }
                maxChars = min(value, sessionReadPageMaxChars)
            } else {
                maxChars = sessionReadPageDefaultMaxChars
            }

            return Self.projectSessionMessagePage(
                message: message,
                conversationId: conversation.id.toHexDashString(),
                fullText: fullText,
                offset: offset,
                maxChars: maxChars,
                toolName: pageToolName,
                extra: pageExtra
            )
        }

        guard args["offset"] == nil, args["max_chars"] == nil else {
            return ChatToolOutputFormatter.toolFailureJSON(
                toolName: toolCall.toolName,
                reason: "session_read 分页需要 message_id；请使用结果中的消息引用和 next_offset。",
                status: "failed"
            )
        }
        let messages = Self.searchableMessages(of: conversation)
        let rows = Self.projectLatestMessages(messages, maxMessages: maxMessages)
        return Self.boundedSessionReadJSON(
            conversationId: conversation.id.toHexDashString(),
            title: conversation.title,
            messageCount: max(messages.count, resolved.totalMessageCount),
            rows: rows
        )
    }

    // MARK: - 当前会话原始历史（history_search / history_fetch）

    /// 只读检索当前会话的**原始** transcript（包括已被压缩投影覆盖的消息）。
    /// 结果按新→旧、每条消息去重；stale=true 表示它不在当前上下文里。
    private static func executeHistorySearch(
        toolCall: UIMessagePart.Tool,
        store: IOSConversationStore,
        conversationId: KotlinUuid? = nil
    ) async -> String {
        guard let args = ChatToolCallParsing.jsonObject(toolCall.input),
              let query = args["query"] as? String,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ChatToolOutputFormatter.toolFailureJSON(
                toolName: toolCall.toolName,
                reason: "history_search 参数无效：需要非空 query。",
                status: "failed"
            )
        }
        guard let resolved = await resolveConversationWindow(conversationId, store: store) else {
            return ChatToolOutputFormatter.toolFailureJSON(
                toolName: toolCall.toolName,
                reason: "当前会话不可用。",
                status: "failed"
            )
        }
        let conversation = resolved.conversation
        let requestedLimit = (args["limit"] as? Int) ?? 5
        let limit = min(max(requestedLimit, 1), 8)
        let hotMessages = searchableMessages(of: conversation)
        let hotWindowMessageIDs = Set(hotMessages.map(sessionMessageId))
        let resolvedConversationId = conversation.id.toHexDashString()
        let covered = compactedMessageIds(conversation: conversation, messages: hotMessages)
        var seen = Set<String>()
        var results: [[String: Any]] = []
        var remainingBudget = 4_000

        func consider(_ message: UIMessage) -> Bool {
            let messageId = sessionMessageId(message)
            guard seen.insert(messageId).inserted else { return false }
            let text = projectMessageText(message, includeToolDetails: true)
            guard let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else {
                return false
            }
            let snippet = snippet(around: range, in: text, radius: 120)
            guard remainingBudget >= snippet.count else { return true }
            remainingBudget -= snippet.count
            let isStale = covered.contains(messageId) || !hotWindowMessageIDs.contains(messageId)
            results.append([
                "message_id": messageId,
                "role": roleName(message.role),
                "snippet": snippet,
                "stale": isStale,
                "anchor": ["conversation_id": resolvedConversationId, "message_id": messageId],
            ])
            return results.count >= limit
        }

        if store.storage.isReadOnlyLegacyFallback {
            let fallbackConv = (try? await store.loadConversationForOrchestration(conversation.id)) ?? conversation
            for message in searchableMessages(of: fallbackConv).reversed() {
                if consider(message) { break }
            }
        } else {
            let hotNodesByID: [String: MessageNode] = Dictionary(
                uniqueKeysWithValues: conversation.messageNodes.map {
                    ($0.id.toHexDashString().lowercased(), $0)
                }
            )
            let candidateLimit = Int32(min(max(limit * 6, 32), 200))
            let hits = (try? await store.storage.searchMessages(
                query: query,
                conversationId: conversation.id,
                limit: candidateLimit
            )) ?? []

            // Batch-fetch all out-of-window candidate nodes in a single SQLite query (eliminates N+1).
            var missingNodeIDs: [String] = []
            var seenMissing = Set<String>()
            for hit in hits {
                let nodeKey = hit.nodeId.toHexDashString().lowercased()
                if hotNodesByID[nodeKey] == nil, seenMissing.insert(nodeKey).inserted {
                    missingNodeIDs.append(nodeKey)
                }
            }
            let fetchedNodesByID: [String: MessageNode]
            if missingNodeIDs.isEmpty {
                fetchedNodesByID = [:]
            } else {
                fetchedNodesByID = (try? await store.storage.fetchNodesByNodeIds(
                    id: conversation.id,
                    nodeIds: missingNodeIDs
                )) ?? [:]
            }

            var budgetOrLimitReached = false
            for hit in hits {
                let nodeKey = hit.nodeId.toHexDashString().lowercased()
                guard let node = hotNodesByID[nodeKey] ?? fetchedNodesByID[nodeKey] else { continue }
                for message in node.messages.reversed() {
                    if consider(message) {
                        budgetOrLimitReached = true
                        break
                    }
                }
                if budgetOrLimitReached { break }
            }

            // Cover any unsaved in-memory hot-window messages or synthetic tool status labels.
            if !budgetOrLimitReached, results.count < limit {
                for message in hotMessages.reversed() {
                    if consider(message) { break }
                }
            }
        }

        let staleCount = results.filter { $0["stale"] as? Bool == true }.count
        return IOSWorkspaceStore.json([
            "ok": true,
            "tool": toolCall.toolName,
            "status": "ok",
            "scope": "current_conversation",
            "conversation_id": resolvedConversationId,
            "query": query,
            "total_messages": max(hotMessages.count, resolved.totalMessageCount),
            "results": results,
            "stale_count": staleCount,
            "hint": results.isEmpty
                ? "没有命中当前会话的原始记录；换一个关键词，或直接用 history_fetch 读取已知 message_id。"
                : "stale=true 表示该消息已被压缩摘要覆盖、不在当前上下文；用 history_fetch 读取全文。",
        ])
    }

    /// 按 message_id 读取当前会话的单条原始消息（分页），并附 stale/source/anchor。
    private static func executeHistoryFetch(
        toolCall: UIMessagePart.Tool,
        store: IOSConversationStore,
        conversationId: KotlinUuid? = nil
    ) async -> String {
        guard let args = ChatToolCallParsing.jsonObject(toolCall.input),
              let rawMessageId = (args["message_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawMessageId.isEmpty else {
            return ChatToolOutputFormatter.toolFailureJSON(
                toolName: toolCall.toolName,
                reason: "history_fetch 参数无效：需要 message_id。",
                status: "failed"
            )
        }
        guard let resolved = await resolveConversationWindow(conversationId, store: store) else {
            return ChatToolOutputFormatter.toolFailureJSON(
                toolName: toolCall.toolName,
                reason: "当前会话不可用。",
                status: "failed"
            )
        }
        let conversation = resolved.conversation
        let hotMessages = searchableMessages(of: conversation)
        let hotWindowMessageIDs = Set(hotMessages.map { sessionMessageId($0).lowercased() })
        let covered = Set(compactedMessageIds(conversation: conversation, messages: hotMessages).map { $0.lowercased() })
        let normalizedMessageId = rawMessageId.lowercased()
        let isStale = covered.contains(normalizedMessageId) || !hotWindowMessageIDs.contains(normalizedMessageId)
        let resolvedConversationId = conversation.id.toHexDashString()
        return await executeSessionRead(
            toolCall: toolCall,
            store: store,
            conversationIdOverride: conversation.id,
            pageToolName: toolCall.toolName,
            pageExtra: [
                "stale": isStale,
                "source": "original_transcript",
                "anchor": ["conversation_id": resolvedConversationId, "message_id": rawMessageId],
            ],
            includeToolDetails: true
        )
    }

    /// 历史工具必须读 run 所属会话的热窗口；避免因跨会话/后台读取整份加载全量节点。
    private static func resolveConversationWindow(
        _ conversationId: KotlinUuid?,
        store: IOSConversationStore,
        minTail: Int32 = 80
    ) async -> (conversation: Conversation, totalMessageCount: Int)? {
        guard let resolvedId = conversationId ?? store.currentConversation?.id else { return nil }
        guard !store.isDeletedConversation(resolvedId) else { return nil }
        if let current = store.currentConversation, current.id == resolvedId {
            let summaryCount = store.allSummaries
                .first(where: { $0.id == resolvedId })
                .map { Int($0.messageCount) } ?? 0
            return (current, max(current.messageNodes.count, summaryCount))
        }
        if let window = try? await store.storage.loadHotWindow(
            id: resolvedId,
            minTail: minTail,
            hardCap: 400
        ) {
            return (window.conversation, max(window.conversation.messageNodes.count, Int(window.totalNodeCount)))
        }
        return nil
    }

    private static func compactedMessageIds(
        conversation: Conversation,
        messages: [UIMessage]
    ) -> Set<String> {
        let boundaries = IOSContextCompactionCoordinator.shared.timelineBoundaries(
            conversationId: conversation.id,
            messages: messages
        )
        return Set(boundaries.flatMap(\.coveredMessageIds))
    }

    private static func snippet(around range: Range<String.Index>, in text: String, radius: Int) -> String {
        let start = text.index(range.lowerBound, offsetBy: -radius, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: radius, limitedBy: text.endIndex) ?? text.endIndex
        var value = String(text[start..<end]).replacingOccurrences(of: "\n", with: " ")
        if start > text.startIndex { value = "..." + value }
        if end < text.endIndex { value += "..." }
        return value
    }

    /// 与 IOSConversationStore.searchableMessages 同源：分支节点优先，兜底 currentMessages。
    private static func searchableMessages(of conversation: Conversation) -> [UIMessage] {
        let nodeMessages = conversation.messageNodes.flatMap { node in
            node.messages
        }
        if !nodeMessages.isEmpty { return nodeMessages }
        return conversation.currentMessages
    }

    /// 最新 N 条消息的投影；总预算 [sessionReadTotalOutputLimit] 耗尽即停（截断
    /// 发生在 JSON 编码前，逐条前缀截断不截半条以上内容）。
    private static func projectLatestMessages(
        _ messages: [UIMessage],
        maxMessages: Int
    ) -> [[String: Any]] {
        let latest = messages.suffix(max(maxMessages, 1))
        var remainingBudget = sessionReadTotalOutputLimit
        var rows: [[String: Any]] = []
        for message in latest {
            let fullText = projectMessageText(message)
            let projected = String(fullText.prefix(min(sessionReadMessageTextLimit, remainingBudget)))
            guard !projected.isEmpty else { break }
            let truncated = projected.count < fullText.count
            rows.append([
                "message_id": sessionMessageId(message),
                "role": roleName(message.role),
                "text": projected,
                "total_chars": fullText.count,
                "truncated": truncated,
                "next_offset": truncated ? projected.count as Any : NSNull(),
            ])
            remainingBudget -= projected.count
        }
        return rows
    }

    /// 单条消息完整投影：Text parts 拼接、Tool parts 摘要为 `[tool: 名称 状态]` 一行。
    /// 默认读取和分页必须共用这份全文，保证分页 offset 与默认结果一致。
    private static func projectMessageText(
        _ message: UIMessage,
        includeToolDetails: Bool = false
    ) -> String {
        message.parts.map { part -> String in
            if let textPart = part as? UIMessagePart.Text {
                return IOSContextCompactionFidelity.redactCredentials(textPart.text)
            }
            if let tool = part as? UIMessagePart.Tool {
                guard includeToolDetails else { return toolPartSummary(tool) }
                var lines = [toolPartSummary(tool)]
                let rawInput = tool.input.trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawInput.isEmpty {
                    let catalogRedacted = ChatToolCallParsing.jsonObject(rawInput) != nil
                        ? IOSProviderConfigToolCatalog.redactedArgumentsJSON(rawInput)
                        : rawInput
                    let redactedInput = IOSContextCompactionFidelity.redactCredentials(catalogRedacted)
                    lines.append("input: \(String(redactedInput.prefix(1_000)))")
                }
                let rawOutput = tool.output.compactMap { ($0 as? UIMessagePart.Text)?.text }
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawOutput.isEmpty {
                    let redactedOutput = IOSContextCompactionFidelity.redactCredentials(rawOutput)
                    lines.append("output: \(String(redactedOutput.prefix(2_000)))")
                }
                return lines.joined(separator: "\n")
            }
            return ""
        }.joined(separator: "\n")
    }

    private static func sessionMessageId(_ message: UIMessage) -> String {
        message.id.toHexDashString()
    }

    /// 分页结果的 JSON 也受统一工具输出 12k 收口约束。按实际序列化长度
    /// 二分可返回字符数，next_offset 始终对应真正返回的 text 尾部。
    private static func projectSessionMessagePage(
        message: UIMessage,
        conversationId: String,
        fullText: String,
        offset: Int,
        maxChars: Int,
        toolName: String = "session_read",
        extra: [String: Any] = [:]
    ) -> String {
        let totalChars = fullText.count
        let requestedLength = min(maxChars, totalChars - offset)
        let messageId = sessionMessageId(message)
        let remainingText = fullText.dropFirst(offset)

        func serializedPage(length: Int) -> String {
            let text = String(remainingText.prefix(length))
            let reachedEnd = offset + length >= totalChars
            var payload: [String: Any] = [
                "ok": true,
                "tool": toolName,
                "status": "ok",
                "conversation_id": conversationId,
                "message_id": messageId,
                "role": roleName(message.role),
                "text": text,
                "offset": offset,
                "next_offset": reachedEnd ? NSNull() : (offset + length) as Any,
                "total_chars": totalChars,
                "truncated": !reachedEnd,
            ]
            for (key, value) in extra { payload[key] = value }
            return IOSWorkspaceStore.json(payload)
        }

        let hardLimit = IOSToolOutputLimits.maxOutputChars
        let requestedOutput = serializedPage(length: requestedLength)
        if requestedOutput.count <= hardLimit { return requestedOutput }
        // A page's fixed UUID/offset metadata plus one character fits the
        // budget. Search only when JSON escaping makes the requested page larger.
        var lower = 1
        var upper = requestedLength - 1
        var bestOutput = serializedPage(length: 1)
        while lower <= upper {
            let candidate = (lower + upper) / 2
            let output = serializedPage(length: candidate)
            if output.count <= hardLimit {
                bestOutput = output
                lower = candidate + 1
            } else {
                upper = candidate - 1
            }
        }

        return bestOutput
    }

    /// Default recent-message mode keeps its existing text and total budgets,
    /// then shrinks only text fields if metadata would push serialized JSON over
    /// the same 12k output cap. Metadata remains truthful after each shrink.
    private static func boundedSessionReadJSON(
        conversationId: String,
        title: String,
        messageCount: Int,
        rows: [[String: Any]]
    ) -> String {
        var workingRows = rows

        func serialized() -> String {
            IOSWorkspaceStore.json([
                "ok": true,
                "tool": "session_read",
                "status": "ok",
                "conversation_id": conversationId,
                "title": title,
                "message_count": messageCount,
                "messages": workingRows,
            ])
        }

        var output = serialized()
        while output.count > IOSToolOutputLimits.maxOutputChars {
            guard let index = workingRows.indices.max(by: {
                ((workingRows[$0]["text"] as? String)?.count ?? 0)
                    < ((workingRows[$1]["text"] as? String)?.count ?? 0)
            }),
            let text = workingRows[index]["text"] as? String,
            !text.isEmpty else {
                break
            }

            let keepCount = text.count == 1 ? 0 : text.count / 2
            workingRows[index]["text"] = String(text.prefix(keepCount))
            let totalChars = workingRows[index]["total_chars"] as? Int ?? text.count
            let truncated = keepCount < totalChars
            workingRows[index]["truncated"] = truncated
            workingRows[index]["next_offset"] = truncated ? keepCount as Any : NSNull()
            output = serialized()
        }
        return output
    }

    private static func toolPartSummary(_ tool: UIMessagePart.Tool) -> String {
        let status: String
        if tool.isExecuted {
            status = "completed"
        } else if tool.isPending {
            status = "pending"
        } else {
            status = "waiting"
        }
        return "[tool: \(tool.toolName) \(status)]"
    }

    private static func roleName(_ role: MessageRole) -> String {
        if role == MessageRole.user { return "user" }
        if role == MessageRole.assistant { return "assistant" }
        if role == MessageRole.system { return "system" }
        if role == MessageRole.tool { return "tool" }
        return String(describing: role).lowercased()
    }

    // MARK: - 运行时自省（runtime_status）执行体

    /// runtime_status 执行入口：本地只读自省，无审批、无网络、无副作用。
    /// 回答"我有什么能力/现在什么状态"——Jev 模式、凭据存在性（绝不回传
    /// Key 本体）、门控与目录计数；不触发任何 Jev 判断，不改设置/缓存/指标。
}

@MainActor
extension ChatToolRuntime {
    func manageConversation(_ action: String, _ args: Fields, _ pending: ChatPendingToolApproval) async throws -> Fields {
        let unsupported: Fields = ["ok": false, "status": "unsupported"]
        // iOS conversation summaries have a pin, but no archive state. Never substitute a delete.
        guard ["list", "rename", "pin", "unpin", "export", "delete"].contains(action),
              let store = conversationStoreProvider?() else { return unsupported }
        let values = args["values"] as? Fields ?? [:]
        let fields: Set<String> = action == "rename" ? ["title"] : action == "export" ? ["format"] : []
        guard Set(values.keys).isSubset(of: fields), args["values"] == nil || args["values"] is Fields,
              args["state"] as? String != "archived" else { return unsupported }
        await store.awaitFullSummariesLoadedIfNeeded()
        guard store.didLoadSummaries, !store.isImportingConversationDocuments else {
            throw InvalidEdit("会话列表暂不可用")
        }
        func summaryRow(_ summary: ConversationSummary) -> Fields {
            ["id": summary.id.toHexDashString(), "title": IOSContextCompactionFidelity.redactCredentials(summary.title),
             "pinned": summary.isPinned, "messageCount": Int(summary.messageCount)]
        }
        @MainActor func accessible(_ summary: ConversationSummary) -> Bool {
            IOSMemoryToolExecutor.allowedAgentId(for: summary.id.toHexDashString()) == "global"
        }
        if action == "list" {
            let items = store.summaries.filter { accessible($0) }.map(summaryRow)
            return ["ok": true, "items": items, "count": items.count]
        }
        guard let raw = args["id"] as? String, let id = IOSOrchestrationLaunchPolicy.parseKotlinUuid(raw),
              let summary = store.summaries.first(where: { $0.id == id }), accessible(summary) else {
            return ["ok": false, "status": "not_found"]
        }
        switch action {
        case "rename":
            guard let title = (values["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { throw InvalidEdit("需要非空 values.title") }
            if title != summary.title {
                guard await store.renameConversation(id: id, title: title, ifCurrentTitleMatches: summary.title) else {
                    throw InvalidEdit("会话标题已变更或保存失败，请重新读取")
                }
            }
        case "pin", "unpin":
            let requested = action == "pin"
            if summary.isPinned != requested { await store.togglePin(id: id) }
            guard store.summaries.first(where: { $0.id == id })?.isPinned == requested else {
                throw InvalidEdit("会话置顶状态未保存")
            }
        case "export":
            guard isToolCapabilityEnabledNow("workspace_file_write", policy: pending.executionPolicy) else {
                return ["ok": false, "status": "denied", "error": "工作区写入能力已停用"]
            }
            guard let format = IOSConversationExportFormat(rawValue: values["format"] as? String ?? "markdown") else {
                return unsupported
            }
            guard let messages = try await store.messagesForExport(for: id) else { return ["ok": false, "status": "not_found"] }
            let url = try await IOSConversationExporter.export(format: format, title: summary.title, messages: messages, redactCredentials: true)
            defer { try? FileManager.default.removeItem(at: url) }
            await workspaceStore.hydrateAsyncIfNeeded()
            let file = try await workspaceStore.importFile(url: url, source: "conversation_export")
            return ["ok": true, "id": raw, "format": format.rawValue, "file_id": file.id,
                    "path": "/workspace/" + file.workspacePath, "sizeBytes": file.sizeBytes]
        case "delete":
            let model = store.chatSyncGateway?.chatSync.model
            guard id != pending.conversationId, id != store.currentConversationID,
                  model?.isBusyForChatSync(id) != true, !IOSChatBackgroundGenerationCoordinator.shared.hasActiveJob(conversationId: id)
            else { return ["ok": false, "status": "busy", "error": "当前会话或运行中的会话不可删除"] }
            let deleted = await store.deleteConversation(id: id, onlyIfInactiveLeaf: true) { ids in
                for deletedID in ids { model?.prepareForConversationDeletion(deletedID) }
            }
            guard deleted else { throw InvalidEdit("会话删除失败，请检查关联子任务和会话状态") }
            return ["ok": true, "deleted": raw]
        default: return unsupported
        }
        guard let updated = store.summaries.first(where: { $0.id == id }) else { return ["ok": false, "status": "not_found"] }
        return ["ok": true, "item": summaryRow(updated)]
    }

    func manageInbox(_ action: String, _ args: Fields, _ pending: ChatPendingToolApproval,
                     inbox: AmberIntentInboxStore = .shared) async throws -> Fields {
        // Intent candidates are suggestions. Reading or dismissing one must never call accept(),
        // dispatch a task, submit a user turn or resolve a pending approval.
        let unsupported: Fields = ["ok": false, "status": "unsupported", "source": "intent"]
        guard ["list", "read", "archive"].contains(action),
              args["source"] == nil || args["source"] as? String == "intent",
              args["values"] == nil || (args["values"] as? Fields)?.isEmpty == true,
              let owner = pending.conversationId?.toHexDashString() else { return unsupported }
        let candidates = inbox.candidates.filter { $0.conversationId?.caseInsensitiveCompare(owner) == .orderedSame }
        func candidateRow(_ item: AmberIntentCandidate) -> Fields {
            ["id": item.id, "source": "intent", "title": IOSContextCompactionFidelity.redactCredentials(item.title),
             "status": item.status.rawValue, "kind": item.suggestedKind.rawValue, "risk": item.riskLevel.rawValue]
        }
        if action == "list" {
            let state = args["state"] as? String ?? "active"
            guard ["active", "archived", "all"].contains(state) else { return unsupported }
            let items = candidates.filter {
                state == "all" || $0.status == (state == "archived" ? .dismissed : .pending)
            }.map(candidateRow)
            return ["ok": true, "source": "intent", "items": items, "count": items.count]
        }
        guard let id = args["id"] as? String, let candidate = candidates.first(where: { $0.id == id }) else {
            return ["ok": false, "status": "not_found"]
        }
        if action == "read" {
            var row = candidateRow(candidate)
            row["quote"] = IOSContextCompactionFidelity.redactCredentials(candidate.sourceQuote)
            return ["ok": true, "item": row]
        }
        guard candidate.status != .accepted else { return unsupported }
        if candidate.status == .pending, !inbox.dismiss(id: id) { throw InvalidEdit("候选意图未能保存") }
        return ["ok": true, "source": "intent", "id": id, "effect": "dismiss", "suppressionDays": 30,
                "status": candidate.status == .dismissed ? "unchanged" : "dismissed"]
    }
}
