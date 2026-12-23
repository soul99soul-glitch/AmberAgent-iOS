import Foundation
import Shared

struct ChatMessageRowModel: Identifiable {
    let rowId: String
    let messageId: String
    let message: UIMessage
    let role: MessageRole
    let parts: [UIMessagePart]
    let index: Int
    let isLast: Bool
    let isStreaming: Bool
    let hasEverStreamed: Bool
    let canAnimateInsertion: Bool

    var isAssistantContinuation: Bool = false
    var displayTexts: [Int: String] = [:]
    var mailboxSender: String? = nil
    var mailboxPixelNickname: String? = nil
    var voiceCallCard: VoiceCallSummaryCardModel?
    var crossDeviceCard: CrossDeviceCard? = nil

    var id: String { rowId }
}

enum ChatTimelineRendererKind: Equatable {
    case user
    case staticAssistantMarkdown
    case streamingAssistantMarkdown
}

enum ChatTimelineEntry: Equatable {
    case message(ChatTimelineMessageEntry)
    case pendingAssistant(id: String)
    case bottomAnchor(id: String)

    var id: String {
        switch self {
        case let .message(entry):
            return entry.id
        case let .pendingAssistant(id), let .bottomAnchor(id):
            return id
        }
    }
}

struct ChatTimelineMessageEntry: Equatable {
    let id: String
    let messageId: String
    let message: UIMessage
    let role: MessageRole
    let index: Int
    let isLast: Bool
    let isStreaming: Bool
    let hasEverStreamed: Bool
    let canAnimateInsertion: Bool
    let renderer: ChatTimelineRendererKind
    let renderToken: String

    var isAssistantContinuation: Bool = false
    var displayTexts: [Int: String] = [:]
    var mailboxSender: String? = nil
    var mailboxPixelNickname: String? = nil
    var voiceCallCard: VoiceCallSummaryCardModel?
    var crossDeviceCard: CrossDeviceCard? = nil

    var rowModel: ChatMessageRowModel {
        ChatMessageRowModel(
            rowId: messageId,
            messageId: messageId,
            message: message,
            role: role,
            parts: message.parts,
            index: index,
            isLast: isLast,
            isStreaming: isStreaming,
            hasEverStreamed: hasEverStreamed,
            canAnimateInsertion: canAnimateInsertion,
            isAssistantContinuation: isAssistantContinuation,
            displayTexts: displayTexts,
            voiceCallCard: voiceCallCard,
            crossDeviceCard: crossDeviceCard
        )
    }
}

struct ChatTimelinePlan: Equatable {
    let entries: [ChatTimelineEntry]
    let latestRenderToken: String

    func messageEntry(for messageId: String) -> ChatTimelineMessageEntry? {
        entries.lazy.compactMap { entry -> ChatTimelineMessageEntry? in
            guard case let .message(message) = entry else { return nil }
            return message.messageId == messageId ? message : nil
        }.first
    }
}

enum ChatTimelinePlanner {
    static let bottomAnchorID = ChatLayout.bottomAnchorID
    static let pendingAssistantID = "timeline-pending-assistant"
    static let messageEntryIDPrefix = "message-"

    /// `includeRenderTokens` 控制是否计算逐行 renderToken。Native timeline
    /// projection 消费 token；旧 SwiftUI/collection 路径只取 row model，传 false
    /// 跳过尾行每个 chunk 都要 O(文本长度) 扫一遍的 token 计算。
    static func build(
        messages: [UIMessage],
        event: ChatEvent,
        streamedMessageIDs: Set<String> = [],
        includePendingAssistant: Bool = false,
        includeRenderTokens: Bool = true,
        startIndex: Int = 0
    ) -> ChatTimelinePlan {
        let rows = ChatMessageProjector.rows(
            messages: messages,
            event: event,
            streamedMessageIDs: streamedMessageIDs,
            startIndex: startIndex
        )
        var entries = rows.map { row in
            ChatTimelineEntry.message(messageEntry(for: row, includeRenderToken: includeRenderTokens))
        }

        if includePendingAssistant {
            entries.append(.pendingAssistant(id: pendingAssistantID))
        }
        entries.append(.bottomAnchor(id: bottomAnchorID))

        return ChatTimelinePlan(
            entries: entries,
            latestRenderToken: includeRenderTokens
                ? latestRenderToken(rows: rows, includePendingAssistant: includePendingAssistant)
                : ""
        )
    }

    static func messageEntry(
        for row: ChatMessageRowModel,
        partTokensBody: String? = nil,
        includeRenderToken: Bool = true
    ) -> ChatTimelineMessageEntry {
        ChatTimelineMessageEntry(
            id: messageEntryIDPrefix + row.messageId, messageId: row.messageId,
            message: row.message, role: row.role, index: row.index,
            isLast: row.isLast, isStreaming: row.isStreaming, hasEverStreamed: row.hasEverStreamed,
            canAnimateInsertion: row.canAnimateInsertion, renderer: rendererKind(for: row),
            renderToken: includeRenderToken ? renderToken(for: row, partTokensBody: partTokensBody) : "",
            isAssistantContinuation: row.isAssistantContinuation,
            displayTexts: row.displayTexts,
            voiceCallCard: row.voiceCallCard,
            crossDeviceCard: row.crossDeviceCard
        )
    }

    static func partTokensBody(for parts: [UIMessagePart]) -> String {
        parts.map { compactRenderToken(for: $0) }.joined(separator: "|")
    }

    private static func rendererKind(for row: ChatMessageRowModel) -> ChatTimelineRendererKind {
        switch row.role {
        case MessageRole.user:
            return .user
        case MessageRole.assistant:
            return row.isStreaming || row.hasEverStreamed ? .streamingAssistantMarkdown : .staticAssistantMarkdown
        default:
            return .staticAssistantMarkdown
        }
    }

    private static func latestRenderToken(rows: [ChatMessageRowModel], includePendingAssistant: Bool) -> String {
        guard let row = rows.last else {
            return includePendingAssistant ? "empty:pending" : "empty"
        }
        return "\(rows.count):\(row.messageId):\(renderToken(for: row)):\(includePendingAssistant)"
    }

    private static func renderToken(for row: ChatMessageRowModel, partTokensBody: String? = nil) -> String {
        let partTokens = partTokensBody ?? Self.partTokensBody(for: row.parts)
        return "\(row.messageId):\(row.role.name):\(row.isStreaming):\(row.hasEverStreamed):\(row.isAssistantContinuation):\(partTokens)"
    }

    static func compactRenderToken(for part: UIMessagePart) -> String {
        switch part {
        case let text as UIMessagePart.Text:
            // utf16.count 而非 count:Character 计数是 O(n) 字素簇遍历,流式尾行
            // 每个 chunk 都要为 32KB 级文本付一次;token 只需要"长度变了就变"。
            return "text:\(text.text.utf16.count):\(String(text.text.suffix(16)))"
        case let reasoning as UIMessagePart.Reasoning:
            return "reasoning:\(reasoning.reasoning.utf16.count):\(reasoning.finishedAt != nil)"
        case let image as UIMessagePart.Image:
            // Bounded: never walk graphemes of a base64 data URL or stringify metadata.
            return "image:\(ChatPartSignature.hash(image, exactText: false))"
        case let document as UIMessagePart.Document:
            return "document:\(document.fileName):\(ChatPartSignature.hash(document, exactText: false))"
        case let miniApp as UIMessagePart.MiniApp:
            return "mini_app:\(miniApp.appId):\(miniApp.version):\(miniApp.htmlHash ?? ""):\(miniApp.title)"
        case let tool as UIMessagePart.Tool:
            let outputs = NativeTimelineToolFactsCache.outputs(for: tool)
            return toolRenderToken(
                toolCallId: tool.toolCallId,
                toolName: tool.toolName,
                isExecuted: tool.isExecuted,
                outputs: outputs
            )
        default:
            return "\(type(of: part)):\(ChatPartSignature.hash(part, exactText: false))"
        }
    }

    static func toolRenderToken(
        toolCallId: String,
        toolName: String,
        isExecuted: Bool,
        outputs: [UIMessagePart]
    ) -> String {
        let outputToken = outputs.last.map { compactRenderToken(for: $0) } ?? "empty"
        return "tool:\(toolCallId):\(toolName):\(isExecuted):\(outputs.count):\(outputToken)"
    }
}

enum ChatVoiceDelegationMetadata {
    static let itemIdKey = "amber.voice_delegation_item_id"

    static func makeMetadata(delegationItemId: String) -> [String: Kotlinx_serialization_jsonJsonElement] {
        let value = delegationItemId.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = value.isEmpty ? "delegation" : value
        let encoded = String(decoding: (try? JSONEncoder().encode(normalized)) ?? Data("\"\(normalized)\"".utf8), as: UTF8.self)
        return [
            itemIdKey: Kotlinx_serialization_jsonJson.companion.parseToJsonElement(string: encoded)
        ]
    }
}

struct VoiceCallSummaryPreviewLine: Codable, Equatable, Sendable {
    enum Speaker: String, Codable, Equatable, Sendable {
        case user
        case assistant
    }

    let speaker: Speaker
    let text: String
}

// Earlier Mac call cards used "role" for the speaker.
extension VoiceCallSummaryPreviewLine {
    init(from decoder: Decoder) throws {
        enum LegacyKey: String, CodingKey { case role }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        speaker = try values.decodeIfPresent(Speaker.self, forKey: .speaker)
            ?? decoder.container(keyedBy: LegacyKey.self).decode(Speaker.self, forKey: .role)
        text = try values.decode(String.self, forKey: .text)
    }
}

struct VoiceCallSummaryCardModel: Equatable, Identifiable, Sendable {
    let callId: String
    let durationSeconds: Int
    let turnCount: Int
    let previewLines: [VoiceCallSummaryPreviewLine]
    let minutes: VoiceCallMinutes
    var summaryPoints: [String] { minutes.keyPoints }
    var canGenerateMinutes: Bool { !previewLines.isEmpty || turnCount > 0 }
    var displayMinutes: VoiceCallMinutes {
        var value = minutes
        if value.actionItems.isEmpty { value.actionItems = extractedTodos }
        return value
    }
    let extractedTodos: [String]
    let extractedMemories: [String]

    init(
        callId: String,
        durationSeconds: Int,
        turnCount: Int,
        previewLines: [VoiceCallSummaryPreviewLine],
        minutes: VoiceCallMinutes? = nil,
        summaryPoints: [String] = [],
        extractedTodos: [String] = [],
        extractedMemories: [String] = []
    ) {
        self.callId = callId
        self.durationSeconds = durationSeconds
        self.turnCount = turnCount
        self.previewLines = previewLines
        self.minutes = minutes ?? .read(nil, legacy: summaryPoints, todos: extractedTodos)
        self.extractedTodos = extractedTodos
        self.extractedMemories = extractedMemories
    }

    var id: String { callId }

    var formattedDuration: String {
        VoiceCallSummaryFormatter.formatDuration(seconds: durationSeconds)
    }
}

enum ChatVoiceCallMetadata {
    static let callIdKey = "amber.voice_call_id"
    static let kindKey = "amber.voice_call_kind"
    static let durationSecondsKey = "amber.voice_call_duration_seconds"
    static let turnCountKey = "amber.voice_call_turn_count"
    static let previewLinesKey = "amber.voice_call_preview_lines"
    static let summaryPointsKey = "amber.voice_call_summary_points"
    static let extractedTodosKey = "amber.voice_call_extracted_todos"
    static let extractedMemoriesKey = "amber.voice_call_extracted_memories"

    static let transcriptKind = "transcript"
    static let visibleResultKind = "visible_result"
    static let summaryCardKind = "summary_card"

    private static func jsonStringElement(_ value: String) -> Kotlinx_serialization_jsonJsonElement {
        let encoded = String(decoding: (try? JSONEncoder().encode(value)) ?? Data("\"\(value)\"".utf8), as: UTF8.self)
        return Kotlinx_serialization_jsonJson.companion.parseToJsonElement(string: encoded)
    }

    static func makeTranscriptMetadata(callId: String) -> [String: Kotlinx_serialization_jsonJsonElement] {
        let normalized = callId.trimmingCharacters(in: .whitespacesAndNewlines)
        return [
            callIdKey: jsonStringElement(normalized),
            kindKey: jsonStringElement(transcriptKind)
        ]
    }

    static func sentMessageID(for tool: UIMessagePart.Tool) -> String? {
        guard tool.toolName == VoiceSendToChatRequest.name,
              let receipt = ChatToolOutputFormatter.analysis(for: tool).firstJSONObject,
              receipt["ok"] as? Bool == true, receipt["visible"] as? Bool == true,
              receipt["status"] as? String == "sent_to_chat" else { return nil }
        return receipt["message_id"] as? String
    }

    static func makeVisibleResultMetadata(callId: String) -> [String: Kotlinx_serialization_jsonJsonElement] {
        let normalized = callId.trimmingCharacters(in: .whitespacesAndNewlines)
        return [
            callIdKey: jsonStringElement(normalized),
            kindKey: jsonStringElement(visibleResultKind)
        ]
    }

    static func makeSummaryCardMetadata(
        callId: String,
        durationSeconds: Int,
        turnCount: Int,
        previewLines: [VoiceCallSummaryPreviewLine],
        minutes: VoiceCallMinutes? = nil,
        summaryPoints: [String] = [],
        extractedTodos: [String] = [],
        extractedMemories: [String] = []
    ) -> [String: Kotlinx_serialization_jsonJsonElement] {
        let normalized = callId.trimmingCharacters(in: .whitespacesAndNewlines)
        var result: [String: Kotlinx_serialization_jsonJsonElement] = [
            callIdKey: jsonStringElement(normalized),
            kindKey: jsonStringElement(summaryCardKind),
            durationSecondsKey: jsonStringElement(String(max(0, durationSeconds))),
            turnCountKey: jsonStringElement(String(max(0, turnCount)))
        ]
        if let encodedPreview = try? JSONEncoder().encode(previewLines),
           let previewJSON = String(data: encodedPreview, encoding: .utf8) {
            result[previewLinesKey] = jsonStringElement(previewJSON)
        }
        if let encoded = minutes?.encoded { result[VoiceCallMinutes.metadataKey] = jsonStringElement(encoded) }
        if !summaryPoints.isEmpty,
           let encodedPoints = try? JSONEncoder().encode(summaryPoints),
           let pointsJSON = String(data: encodedPoints, encoding: .utf8) {
            result[summaryPointsKey] = jsonStringElement(pointsJSON)
        }
        if !extractedTodos.isEmpty,
           let encodedTodos = try? JSONEncoder().encode(extractedTodos),
           let todosJSON = String(data: encodedTodos, encoding: .utf8) {
            result[extractedTodosKey] = jsonStringElement(todosJSON)
        }
        if !extractedMemories.isEmpty,
           let encodedMemories = try? JSONEncoder().encode(extractedMemories),
           let memoriesJSON = String(data: encodedMemories, encoding: .utf8) {
            result[extractedMemoriesKey] = jsonStringElement(memoriesJSON)
        }
        return result
    }

    static func transcriptCallId(for message: UIMessage, includesVisibleResults: Bool = false) -> String? {
        for part in message.parts {
            guard let textPart = part as? UIMessagePart.Text,
                  let kind = IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: kindKey),
                  kind == transcriptKind || (includesVisibleResults && kind == visibleResultKind),
                  let callId = IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: callIdKey)?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !callId.isEmpty else {
                continue
            }
            return callId
        }
        return nil
    }

    static func isTranscript(_ message: UIMessage) -> Bool {
        transcriptCallId(for: message) != nil
    }

    static func isSummaryCard(_ message: UIMessage) -> Bool {
        guard message.role == MessageRole.assistant else { return false }
        return message.parts.contains { part in
            guard let textPart = part as? UIMessagePart.Text else { return false }
            return isSummaryPart(textPart)
        }
    }

    private static func isSummaryPart(_ part: UIMessagePart.Text) -> Bool {
        let kind = IosToolOutputJsonBridge.shared.metadataString(part: part, key: kindKey)
        return kind == summaryCardKind || kind == "summary"
    }

    static func summaryCard(for message: UIMessage) -> VoiceCallSummaryCardModel? {
        guard message.role == MessageRole.assistant else { return nil }
        for part in message.parts {
            guard let textPart = part as? UIMessagePart.Text,
                  isSummaryPart(textPart),
                  let callId = IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: callIdKey)?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !callId.isEmpty else {
                continue
            }
            let duration = IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: durationSecondsKey)
                .flatMap(Int.init) ?? 0
            let turns = IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: turnCountKey)
                .flatMap(Int.init) ?? 0
            let previewLines: [VoiceCallSummaryPreviewLine]
            if let rawPreview = IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: previewLinesKey)
                ?? IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: "amber.voice_call_preview"),
               let data = rawPreview.data(using: .utf8),
               let decoded = try? JSONDecoder().decode([VoiceCallSummaryPreviewLine].self, from: data) {
                previewLines = decoded
            } else {
                previewLines = []
            }
            let summaryPoints = decodeStringArrayMetadata(part: textPart, key: summaryPointsKey)
            let extractedTodos = decodeStringArrayMetadata(part: textPart, key: extractedTodosKey)
            let extractedMemories = decodeStringArrayMetadata(part: textPart, key: extractedMemoriesKey)
            return VoiceCallSummaryCardModel(
                callId: callId,
                durationSeconds: max(0, duration),
                turnCount: max(0, turns),
                previewLines: previewLines,
                minutes: .read(IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: VoiceCallMinutes.metadataKey),
                               legacy: summaryPoints, todos: extractedTodos),
                extractedTodos: extractedTodos,
                extractedMemories: extractedMemories
            )
        }
        return nil
    }

    private static func decodeStringArrayMetadata(part: UIMessagePart.Text, key: String) -> [String] {
        guard let raw = IosToolOutputJsonBridge.shared.metadataString(part: part, key: key),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return decoded
    }

    static func transcriptEntries(forCallId callId: String, in messages: [UIMessage]) -> [VoiceCallTranscriptEntry] {
        let targetId = callId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetId.isEmpty else { return [] }
        return messages.compactMap { message in
            guard transcriptCallId(for: message, includesVisibleResults: true) == targetId else { return nil }
            let rawText = message.parts
                .compactMap { ($0 as? UIMessagePart.Text)?.text }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { return nil }
            let created = message.createdAt
            let timestamp = String(format: "%02d:%02d", created.hour, created.minute)
            return VoiceCallTranscriptEntry(
                id: ChatMessageProjector.messageId(for: message),
                isUser: message.role == MessageRole.user,
                text: rawText,
                timestampLabel: timestamp
            )
        }
    }

    static func buildPreviewLines(
        from entries: [VoiceCallTranscriptEntry],
        maxLines: Int = 2,
        maxCharsPerLine: Int = 48
    ) -> [VoiceCallSummaryPreviewLine] {
        guard maxLines > 0, maxCharsPerLine > 1 else { return [] }
        var lines: [VoiceCallSummaryPreviewLine] = []
        lines.reserveCapacity(min(maxLines, entries.count))
        for entry in entries {
            guard lines.count < maxLines else { break }
            let collapsed = entry.text
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !collapsed.isEmpty else { continue }
            let truncated: String
            if collapsed.count > maxCharsPerLine {
                truncated = String(collapsed.prefix(maxCharsPerLine - 1)) + "…"
            } else {
                truncated = collapsed
            }
            lines.append(VoiceCallSummaryPreviewLine(
                speaker: entry.isUser ? .user : .assistant,
                text: truncated
            ))
        }
        return lines
    }
}

/// Thread-safe monotonic epoch bumped whenever any part metadata is mutated in place
/// on an existing `UIMessage`. Readable from background warming tasks and MainActor alike.
enum ChatPartMetadataEpoch {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value: UInt64 = 0

    static func current() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    @discardableResult
    static func bump() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        value &+= 1
        return value
    }
}

enum ChatMessageProjector {
    private struct MessageIDCacheEntry {
        weak var message: UIMessage?
        let id: String
    }

    private static let messageIDLock = NSLock()
    nonisolated(unsafe) private static var messageIDCache: [ObjectIdentifier: MessageIDCacheEntry] = [:]
    nonisolated(unsafe) private static var messageIDOrder: [ObjectIdentifier] = []
    nonisolated(unsafe) private static var messageIDOrderHead = 0
    private static let messageIDCapacity = 512

    static func clearMessageIDCache() {
        messageIDLock.lock()
        defer { messageIDLock.unlock() }
        messageIDCache.removeAll(keepingCapacity: true)
        messageIDOrder.removeAll(keepingCapacity: true)
        messageIDOrderHead = 0
    }
    static func isVoiceDelegationTrigger(_ message: UIMessage) -> Bool {
        guard message.role == MessageRole.user else { return false }
        return message.parts.contains { part in
            guard let textPart = part as? UIMessagePart.Text,
                  let value = IosToolOutputJsonBridge.shared.metadataString(
                      part: textPart,
                      key: ChatVoiceDelegationMetadata.itemIdKey
                  ) else {
                return false
            }
            return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    static func isVoiceCallTranscript(_ message: UIMessage) -> Bool {
        ChatVoiceCallMetadata.isTranscript(message)
    }

    static func isVoiceCallSummaryCard(_ message: UIMessage) -> Bool {
        ChatVoiceCallMetadata.isSummaryCard(message)
    }

    /// Internal progress stays in context; completed results have a dedicated
    /// agent-side card while retaining their provider transport role.
    static func isVisibleInTimeline(_ message: UIMessage) -> Bool {
        if isVoiceCallTranscript(message) {
            return false
        }
        if message.role == .assistant {
            let parts = message.parts
            return !IOSSubAgentOutputProjection.isDSMLOnly(parts) || !message.annotations.isEmpty ||
                ChatVoiceCallMetadata.summaryCard(for: message) != nil ||
                ChatCrossDeviceCardMetadata.card(for: message) != nil ||
                ChatExecutionCardMetadata.decode(from: message, parts: parts) != nil
        }
        guard message.role == MessageRole.user else { return true }
        if isVoiceDelegationTrigger(message) {
            return false
        }
        switch IosMailboxMessageBridge.shared.kind(message: message) {
        case "MESSAGE": return false
        default: return true
        }
    }

    static func isSubAgentResult(_ message: UIMessage) -> Bool {
        message.role == MessageRole.user &&
            IosMailboxMessageBridge.shared.kind(message: message) == "FINAL_ANSWER"
    }

    static func isConversationMessage(_ message: UIMessage) -> Bool {
        isVisibleInTimeline(message) && !isSubAgentResult(message)
    }

    static func messageId(for message: UIMessage) -> String {
        // String(describing:) 走桥接 description 路径(单次 ~25µs,逐行×每 delta);
        // toHexDashString() 是直接访问器,产出同样的 8-4-4-4-12 字符串
        // (格式等价由 ChatMessageProjectionTests 的 canary 锁定)。
        // UIMessage.id 在 KMP 侧为不可变 val，按对象身份弱验证缓存，彻底消除重复跨边界桥接。
        let key = ObjectIdentifier(message)
        messageIDLock.lock()
        if let entry = messageIDCache[key], entry.message === message {
            let cached = entry.id
            messageIDLock.unlock()
            return cached
        }
        messageIDLock.unlock()

        let resolved = message.id.toHexDashString()
        messageIDLock.lock()
        if messageIDCache[key] == nil {
            messageIDOrder.append(key)
            if messageIDCache.count >= messageIDCapacity {
                while messageIDCache.count >= messageIDCapacity, messageIDOrderHead < messageIDOrder.count {
                    let evicted = messageIDOrder[messageIDOrderHead]
                    messageIDOrderHead += 1
                    if evicted != key {
                        messageIDCache.removeValue(forKey: evicted)
                    }
                }
                if messageIDOrderHead >= messageIDCapacity {
                    messageIDOrder.removeFirst(messageIDOrderHead)
                    messageIDOrderHead = 0
                }
            }
        }
        messageIDCache[key] = MessageIDCacheEntry(message: message, id: resolved)
        messageIDLock.unlock()
        return resolved
    }

    static func isAssistantContinuation(at index: Int, in messages: [UIMessage]) -> Bool {
        guard index > 0,
              messages[index].role == MessageRole.assistant,
              !isVoiceCallSummaryCard(messages[index]) else { return false }
        for previous in messages[..<index].reversed() where isVisibleInTimeline(previous) {
            return previous.role == MessageRole.assistant && !isVoiceCallSummaryCard(previous)
                && ChatCrossDeviceAttributionMetadata.sourceLabel(for: previous) == ChatCrossDeviceAttributionMetadata.sourceLabel(for: messages[index])
        }
        return false
    }

    static func rows(
        messages: [UIMessage],
        event: ChatEvent,
        streamedMessageIDs: Set<String> = [],
        startIndex: Int = 0
    ) -> [ChatMessageRowModel] {
        let lastVisibleIndex = messages.lastIndex(where: isVisibleInTimeline)
        return messages.indices.dropFirst(max(0, startIndex)).compactMap { index in
            row(at: index, in: messages, event: event, streamedMessageIDs: streamedMessageIDs,
                lastVisibleIndex: lastVisibleIndex)
        }
    }

    static func row(
        at index: Int, in messages: [UIMessage], event: ChatEvent,
        streamedMessageIDs: Set<String>, lastVisibleIndex: Int?
    ) -> ChatMessageRowModel? {
        let message = messages[index]
        guard isVisibleInTimeline(message) else { return nil }
        let messageId = messageId(for: message)
        let isResult = isSubAgentResult(message)
        let isLast = index == lastVisibleIndex
        let isStreaming = event == .assistantStreamDelta && index == messages.count - 1 && message.role == MessageRole.assistant
        let hasEverStreamed = !isResult && (isStreaming || streamedMessageIDs.contains(messageId))
        let canAnimateInsertion = (event == .toolResultAppended && isResult) ||
            (event == .userMessageAppended && isLast && message.role == MessageRole.user && !isResult)
        return ChatMessageRowModel(
            rowId: messageId, messageId: messageId, message: message,
            role: isResult ? MessageRole.assistant : message.role, parts: message.parts, index: index,
            isLast: isLast, isStreaming: isStreaming, hasEverStreamed: hasEverStreamed,
            canAnimateInsertion: canAnimateInsertion,
            isAssistantContinuation: isAssistantContinuation(at: index, in: messages),
            displayTexts: IOSSubAgentOutputProjection.unpreparedDisplayTexts(in: message),
            voiceCallCard: ChatVoiceCallMetadata.summaryCard(for: message),
            crossDeviceCard: ChatCrossDeviceCardMetadata.card(for: message)
        )
    }

}

/// L1 content signatures for message parts.
///
/// Tool outputs in phone automation carry 100–200 KB base64 screenshots per step
/// (16–20 MB per conversation). Signatures must never stringify (`String(describing:)`
/// runs Kotlin `toString()` over the whole payload), walk graphemes (`.count`) or
/// hash those payloads in full.
/// - Text (tool output text, reasoning, tool input, approval text) is hashed exactly
///   up to `textExactLimit`; the per-part identity cache bounds how often that runs.
/// - Media URLs, `data:` payloads and texts above the limit are sampled: UTF-16
///   length (O(1) via the bridged `NSString`) plus fixed head/tail/interior windows.
/// - Top-level message text/reasoning (`exactText: true`) is always exact: user edits
///   can change one character in the middle of a long message without changing its length.
enum ChatPartSignature {
    typealias Metadata = [String: Kotlinx_serialization_jsonJsonElement]

    /// Text-like strings up to this many UTF-16 units are hashed exactly.
    static let textExactLimit = 65_536
    /// URL/base64-like payload strings up to this many UTF-16 units are hashed exactly.
    static let payloadExactLimit = 2_048
    private static let edgeWindow = 256
    private static let interiorWindowCount = 16
    private static let interiorWindowLength = 32

    static func hash(_ part: UIMessagePart, exactText: Bool) -> Int {
        var hasher = Hasher()
        combine(part, exactText: exactText, into: &hasher)
        return hasher.finalize()
    }

    /// Text-like content: exact up to `textExactLimit`, sampled above; `data:`
    /// payloads embedded as text are treated as media.
    static func combineText(_ string: String, into hasher: inout Hasher) {
        let bridged = string as NSString
        let isPayload = bridged.length > payloadExactLimit && bridged.hasPrefix("data:")
        combineBounded(bridged, exactLimit: isPayload ? payloadExactLimit : textExactLimit, into: &hasher)
    }

    /// Media URLs / base64 payloads: exact only when short.
    static func combinePayload(_ string: String, into hasher: inout Hasher) {
        combineBounded(string as NSString, exactLimit: payloadExactLimit, into: &hasher)
    }

    /// Bounded work regardless of string size above `exactLimit`: at most
    /// `2 * edgeWindow + interiorWindowCount * interiorWindowLength` UTF-16 units.
    static func combineBounded(_ bridged: NSString, exactLimit: Int, into hasher: inout Hasher) {
        let length = bridged.length
        hasher.combine(length)
        guard length > 0 else { return }
        guard length > exactLimit else {
            hasher.combine(bridged as String)
            return
        }
        hasher.combine(bridged.substring(with: NSRange(location: 0, length: edgeWindow)))
        hasher.combine(bridged.substring(with: NSRange(location: length - edgeWindow, length: edgeWindow)))
        let span = length - 2 * edgeWindow - interiorWindowLength
        for index in 1...interiorWindowCount {
            let location = edgeWindow + span * index / (interiorWindowCount + 1)
            hasher.combine(bridged.substring(with: NSRange(location: location, length: interiorWindowLength)))
        }
    }

    static func combine(_ part: UIMessagePart, exactText: Bool, into hasher: inout Hasher) {
        switch part {
        case let text as UIMessagePart.Text:
            hasher.combine(0)
            if exactText { hasher.combine(text.text) } else { combineText(text.text, into: &hasher) }
        case let reasoning as UIMessagePart.Reasoning:
            hasher.combine(1)
            if exactText {
                hasher.combine(reasoning.reasoning)
            } else {
                combineText(reasoning.reasoning, into: &hasher)
            }
            hasher.combine(reasoning.createdAt.hash)
            hasher.combine(reasoning.finishedAt?.hash ?? 0)
            hasher.combine(reasoning.finishedAt != nil)
        case let image as UIMessagePart.Image:
            hasher.combine(2)
            combinePayload(image.url, into: &hasher)
        case let video as UIMessagePart.Video:
            hasher.combine(3)
            combinePayload(video.url, into: &hasher)
        case let audio as UIMessagePart.Audio:
            hasher.combine(4)
            combinePayload(audio.url, into: &hasher)
            hasher.combine(audio.fileName)
        case let document as UIMessagePart.Document:
            hasher.combine(5)
            combinePayload(document.url, into: &hasher)
            hasher.combine(document.fileName)
            hasher.combine(document.mime)
        case let tool as UIMessagePart.Tool:
            let outputs = NativeTimelineToolFactsCache.outputs(for: tool)
            combineTool(
                tool,
                toolCallId: tool.toolCallId,
                toolName: tool.toolName,
                approvalState: tool.approvalState,
                outputs: outputs,
                toolMetadata: tool.metadata,
                into: &hasher
            )
            return
        default:
            // MiniApp and future part kinds carry no bulk payload (MiniApp stores
            // only an html hash), so their description is small.
            hasher.combine(7)
            hasher.combine(String(describing: part))
        }
        combineMetadata(part.metadata, into: &hasher)
    }

    static func combineTool(
        _ tool: UIMessagePart.Tool,
        toolCallId: String,
        toolName: String,
        approvalState: ToolApprovalState,
        outputs: [UIMessagePart],
        toolMetadata: Metadata?,
        into hasher: inout Hasher
    ) {
        hasher.combine(6)
        hasher.combine(toolCallId)
        hasher.combine(toolName)
        combineText(tool.input, into: &hasher)
        combineApproval(approvalState, into: &hasher)
        hasher.combine(tool.streamIndex?.intValue ?? -1)
        hasher.combine(outputs.count)
        for outputPart in outputs {
            // Tool output text is exact up to textExactLimit; media/base64 is sampled.
            combine(outputPart, exactText: false, into: &hasher)
        }
        combineMetadata(toolMetadata, into: &hasher)
    }

    static func combineApproval(_ state: ToolApprovalState, into hasher: inout Hasher) {
        switch state {
        case is ToolApprovalState.Pending:
            hasher.combine("pending")
        case is ToolApprovalState.Approved:
            hasher.combine("approved")
        case let denied as ToolApprovalState.Denied:
            hasher.combine("denied")
            combineText(denied.reason, into: &hasher)
        case let answered as ToolApprovalState.Answered:
            hasher.combine("answered")
            combineText(answered.answer, into: &hasher)
        default:
            hasher.combine("auto")
        }
    }

    /// Metadata is small and mutable in place; Kotlin `hashCode()` is content based.
    static func combineMetadata(_ metadata: Metadata?, into hasher: inout Hasher) {
        guard let metadata else {
            hasher.combine(-1)
            return
        }
        hasher.combine(metadata.count)
        for key in metadata.keys.sorted() {
            hasher.combine(key)
            hasher.combine(metadata[key]?.hash ?? 0)
        }
    }
}

