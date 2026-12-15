import Foundation
@preconcurrency import Shared

/// I-5(可解释终态)打转守护:检测模型以完全相同的参数重复调用同一工具,先提醒
/// 后停止。docs/IOS_AGENT_HARDENING_PLAN_2026-07-29.md §W5。
///
/// 一个检测器、一种停法——刻意不做 Todo 完成度检查、"懒惰"检测、目标续跑。
/// Grok 的 Action Stationarity 本身设计不错,但同时养了 Goal/TodoGate/StopGate/
/// Laziness Detector 好几套自治继续机制,以至于"谁有权让 agent 继续、谁有权让它
/// 停"说不清楚。这里只留一个类型、一条决策路径,别的机制不加。
struct IOSToolLoopGuard {
    enum Verdict: Equatable {
        case proceed
        /// 第 2 次相同签名:仍执行,但结果之后要附带提醒(由调用方把 reminder
        /// 追加进工具输出)。
        case proceedAndRemind(reminder: String)
        /// 动态只读观察连续无进展第 3–4 次:仅拒执本次调用并返回合成纠错，
        /// 不杀死同批其他独立调用，也不终止整轮运行。
        case rejectSingle(reason: String)
        /// 写操作第 3 次相同签名，或只读观察连续第 5 次无进展:不执行并终止本轮。
        case stop(reason: String)
    }

    private static let remindAtCount = 2
    private static let writeHardStopAtCount = 3
    private static let readOnlySingleRejectAtCount = 3
    private static let readOnlyHardStopAtCount = 5

    static let reminderText =
        "你刚以完全相同的参数调用过此工具且有效结果未变化。请改变参数或调整策略，不要重复相同调用。"

    static func singleRejectReason(toolName: String) -> String {
        "工具 \(toolName) 连续以相同参数调用且有效输出未发生变化，本次调用已跳过。请调整查询参数、切换观察方式或根据已有结果继续推进。"
    }

    static func stopReason(toolName: String) -> String {
        "模型连续以相同参数重复调用工具 \(toolName) 且无新进展，已停止本轮以避免空耗。"
    }

    private static let explicitDynamicReadOnlyToolNames: Set<String> = [
        "search", "search_web", "scrape_web",
        "phone_observe", "phone_status", "phone_apps",
        "wm_observe", "wm_snapshot", "wm_read", "wm_get_text", "wm_screenshot",
        "workspace_read", "workspace_list", "workspace_search", "workspace_stat",
        "terminal_job_status", "terminal_job_output", "terminal_read",
        "read_file", "list_agents", "runtime_status",
        "session_search", "session_read", "history_search", "history_fetch",
        "tool_search", "tools_list",
    ]

    private static let volatileOutputKeys: Set<String> = [
        "timestamp", "captured_at", "elapsed_ms", "duration_ms", "request_id", "now", "ts", "server_time",
    ]

    static func isReadOnlyObservation(toolName: String, input: String) -> Bool {
        if explicitDynamicReadOnlyToolNames.contains(toolName) {
            return true
        }
        #if os(iOS)
        return IOSToolEffectClassMapping.forToolName(toolName, input: input) != .sideEffect
        #else
        return false
        #endif
    }

    /// 只统计紧邻的相同签名。动态只读观察结合有效输出哈希判断是否真的空转。
    private var lastSignature: String?
    private var lastIsReadOnly = false
    private var lastOutputHash: String?
    private var hasRecordedOutput = false
    private var consecutiveCount = 0

    /// 签名 = toolName + 规范化参数摘要。严格解析闸门会先拒绝非 object JSON；
    /// 这里再用 sortedKeys 消除空格和键顺序差异，避免同一调用仅换一种序列化
    /// 形式就绕过重复检测。单元测试直接传入的非 JSON 夹具保留原文摘要语义。
    mutating func check(toolName: String, input: String, isReadOnly: Bool? = nil) -> Verdict {
        switch toolName {
        case "wait", "terminal_job_wait", "wait_agent", "wm_wait":
            // 等待同一个句柄或条件时参数无需变化，观察超时也不表示空转。
            reset()
            return .proceed
        default:
            break
        }
        let signature = Self.signature(toolName: toolName, input: input)
        let readOnly = isReadOnly ?? Self.isReadOnlyObservation(toolName: toolName, input: input)
        if signature != lastSignature {
            lastSignature = signature
            lastIsReadOnly = readOnly
            lastOutputHash = nil
            hasRecordedOutput = false
            consecutiveCount = 1
            return .proceed
        }

        if !readOnly {
            consecutiveCount += 1
            switch consecutiveCount {
            case ..<Self.remindAtCount:
                return .proceed
            case Self.remindAtCount:
                return .proceedAndRemind(reminder: Self.reminderText)
            default:
                return .stop(reason: Self.stopReason(toolName: toolName))
            }
        }

        // Dynamic read-only observation:
        // When previous call recorded an output hash and only 1 stagnant result has been seen,
        // let this call execute so `recordResult` can verify whether the effective output actually changed.
        if hasRecordedOutput && consecutiveCount == 1 {
            return .proceed
        }

        consecutiveCount += 1
        switch consecutiveCount {
        case ..<Self.remindAtCount:
            return .proceed
        case Self.remindAtCount:
            return .proceedAndRemind(reminder: Self.reminderText)
        case Self.readOnlySingleRejectAtCount..<Self.readOnlyHardStopAtCount:
            return .rejectSingle(reason: Self.singleRejectReason(toolName: toolName))
        default:
            return .stop(reason: Self.stopReason(toolName: toolName))
        }
    }

    /// Records the executed tool's effective output hash for dynamic read-only progress detection.
    /// Returns an optional reminder to append when a repeated read-only call produced an unchanged output hash.
    @discardableResult
    mutating func recordResult(toolName: String, input: String, outputParts: [UIMessagePart]) -> String? {
        recordResult(toolName: toolName, input: input, outputHash: Self.effectiveOutputHash(for: outputParts))
    }

    @discardableResult
    mutating func recordResult(toolName: String, input: String, outputHash: String) -> String? {
        let signature = Self.signature(toolName: toolName, input: input)
        guard signature == lastSignature, lastIsReadOnly else { return nil }
        if !hasRecordedOutput {
            hasRecordedOutput = true
            lastOutputHash = outputHash
            return nil
        }
        if lastOutputHash != outputHash {
            // Effective output changed -> real progress, reset stagnation count.
            lastOutputHash = outputHash
            consecutiveCount = 1
            return nil
        }
        // Same signature + unchanged effective output hash -> stagnation.
        consecutiveCount += 1
        return consecutiveCount == Self.remindAtCount ? Self.reminderText : nil
    }

    private mutating func reset() {
        lastSignature = nil
        lastIsReadOnly = false
        lastOutputHash = nil
        hasRecordedOutput = false
        consecutiveCount = 0
    }

    private static func signature(toolName: String, input: String) -> String {
        toolName + "\u{0}" + chatInputDigest(for: Self.canonicalInput(input))
    }

    static func effectiveOutputHash(for parts: [UIMessagePart]) -> String {
        let normalizedParts: [String] = parts.map { part in
            if let textPart = part as? UIMessagePart.Text {
                return "t:" + canonicalOutputText(textPart.text)
            }
            if let imagePart = part as? UIMessagePart.Image {
                return "i:" + chatInputDigest(for: imagePart.url)
            }
            return "o:" + String(describing: part)
        }
        return chatInputDigest(for: normalizedParts.joined(separator: "\u{1}"))
    }

    private static func canonicalOutputText(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return trimmed
        }
        let stripped = strippingVolatileKeys(from: object)
        guard JSONSerialization.isValidJSONObject(stripped),
              let canonicalData = try? JSONSerialization.data(withJSONObject: stripped, options: [.sortedKeys]),
              let canonical = String(data: canonicalData, encoding: .utf8) else {
            return trimmed
        }
        return canonical
    }

    private static func strippingVolatileKeys(from value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var filtered: [String: Any] = [:]
            filtered.reserveCapacity(dict.count)
            for (key, nested) in dict where !volatileOutputKeys.contains(key.lowercased()) {
                filtered[key] = strippingVolatileKeys(from: nested)
            }
            return filtered
        }
        if let array = value as? [Any] {
            return array.map(strippingVolatileKeys(from:))
        }
        return value
    }

    private static func canonicalInput(_ input: String) -> String {
        guard let data = input.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              object is [String: Any],
              let canonicalData = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys]
              ),
              let canonical = String(data: canonicalData, encoding: .utf8) else {
            return input
        }
        return canonical
    }
}

/// 把 `reminder` 作为追加的 Text part 写进匹配 `toolCallId` 的工具输出——是
/// append,不是替换(原结果仍需可见,提醒只是补充上下文)。纯函数、无 I/O,
/// 形状照抄 `IOSAgentRunLedger.replacingToolOutput` 的消息重建方式,但语义不同。
func appendingToolLoopReminder(
    _ reminder: String,
    toToolCallId toolCallId: String,
    in messages: [UIMessage]
) -> [UIMessage] {
    var didAppend = false
    return messages.map { message in
        guard message.role == MessageRole.assistant, !didAppend else { return message }
        var didChangeMessage = false
        let parts = message.parts.map { part -> UIMessagePart in
            guard !didAppend,
                  let toolPart = part as? UIMessagePart.Tool,
                  toolPart.toolCallId == toolCallId else { return part }
            didAppend = true
            didChangeMessage = true
            return UIMessagePart.Tool(
                toolCallId: toolPart.toolCallId,
                toolName: toolPart.toolName,
                input: toolPart.input,
                output: toolPart.output + [UIMessagePart.Text(text: reminder, metadata: nil)],
                approvalState: toolPart.approvalState,
                streamIndex: toolPart.streamIndex,
                metadata: nil
            )
        }
        guard didChangeMessage else { return message }
        return UIMessage(
            id: message.id,
            role: message.role,
            parts: parts,
            annotations: message.annotations,
            createdAt: message.createdAt,
            finishedAt: message.finishedAt,
            modelId: message.modelId,
            usage: message.usage,
            translation: message.translation
        )
    }
}
