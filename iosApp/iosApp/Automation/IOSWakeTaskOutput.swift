import Foundation
import CryptoKit
@preconcurrency import Shared

enum IOSWakeTaskOutput {
    static let conclusionCharacterLimit = 600

    static func messageID(taskID: String, attemptNumber: Int = 0) -> KotlinUuid {
        let seed = attemptNumber == 0 ? "amber-wake-message:\(taskID)"
            : "amber-wake-message:\(taskID):attempt:\(attemptNumber)"
        return deterministicUUID(seed: seed)
    }

    static func conclusionCardMessageID(taskID: String, runID: String) -> KotlinUuid {
        deterministicUUID(seed: "amber-wake-card:\(taskID):\(runID)")
    }

    static func truncatedConclusion(_ raw: String?, limit: Int = conclusionCharacterLimit) -> String? {
        guard let raw else { return nil }
        let stripped = IOSWakeWatchMarkers.evaluate(
            result: raw,
            message: nil,
            explicitTriggered: nil
        ).summary ?? raw
        let cleaned = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        guard cleaned.count > limit else { return cleaned }
        let prefixLength = max(1, limit - 1)
        return String(cleaned.prefix(prefixLength)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    static func card(in messages: [UIMessage], taskID: String, runID: String) -> ScheduledCardReceipt? {
        for message in messages.reversed() where message.role == .assistant {
            for case let tool as UIMessagePart.Tool in message.parts
                where tool.toolName == GenUINativeSurface.renderNativeToolName {
                for case let output as UIMessagePart.Text in tool.output {
                    if IosToolOutputJsonBridge.shared.metadataString(part: output, key: ScheduledCardReceipt.terminalKey) == runID,
                       let raw = IosToolOutputJsonBridge.shared.metadataRawJson(part: output, key: ScheduledCardReceipt.key),
                       let receipt = ScheduledCardReceipt.read(raw, taskID: taskID, runID: runID, callID: tool.toolCallId) {
                        return receipt
                    }
                }
            }
        }
        return nil
    }

    /// Only newly produced assistant text belongs to this execution.
    static func text(in finalMessages: [UIMessage], baseline: [UIMessage]) -> String? {
        let existingIDs = Set(baseline.map(\.id))
        return assistantText(in: finalMessages.filter { !existingIDs.contains($0.id) })
    }

    /// A cold read is bounded by this task's durable marker and the next user turn.
    static func text(for task: IOSWakeTask, in conversationMessages: [UIMessage]) -> String? {
        let markerID = messageID(taskID: task.id, attemptNumber: task.attemptNumber ?? 0)
        guard let marker = conversationMessages.firstIndex(where: { $0.id == markerID && $0.role == .user }) else {
            return nil
        }
        let taskMessages = conversationMessages.dropFirst(marker + 1).prefix { $0.role != .user }
        return assistantText(in: Array(taskMessages))
    }

    /// Cold read via SQLite `nodesAfterMessage(markerId)`: reads from the task's
    /// execution line when `executionConversationID` is present, falling back to
    /// the original conversation for legacy tasks without an execution line.
    @MainActor
    static func text(
        for task: IOSWakeTask,
        in store: IOSConversationStore,
        attemptNumberOverride: Int? = nil,
        limit: Int32 = 128
    ) async -> String? {
        let targetIDString = task.executionConversationID ?? task.conversationID
        guard let targetID = IOSOrchestrationLaunchPolicy.parseKotlinUuid(targetIDString) else {
            return nil
        }
        let markerID = messageID(taskID: task.id, attemptNumber: attemptNumberOverride ?? task.attemptNumber ?? 0)
        do {
            let pairs = try await store.storage.nodesAfterMessage(
                id: targetID,
                messageId: markerID.toHexDashString(),
                limit: limit
            )
            let afterMessages: [UIMessage] = pairs.compactMap { pair in
                guard let node = pair.second, !node.messages.isEmpty else { return nil }
                return node.currentMessage
            }
            let taskMessages = afterMessages.prefix { $0.role != .user }
            return assistantText(in: Array(taskMessages))
        } catch {
            guard let fallbackMessages = await store.messages(for: targetID) else { return nil }
            return text(for: task, in: fallbackMessages)
        }
    }

    private static func deterministicUUID(seed: String) -> KotlinUuid {
        let hex = SHA256.hash(data: Data(seed.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let raw = Array(hex.prefix(32))
        let uuid = "\(String(raw[0..<8]))-\(String(raw[8..<12]))-\(String(raw[12..<16]))-\(String(raw[16..<20]))-\(String(raw[20..<32]))"
        return KotlinUuid.companion.parse(uuidString: uuid)
    }

    private static func assistantText(in messages: [UIMessage]) -> String? {
        let parts = messages.filter { $0.role == .assistant }.flatMap(\.parts)
            .compactMap { ($0 as? UIMessagePart.Text)?.text }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }
}
