import Foundation
@preconcurrency import Shared

/// iOS Wave 2 GenUI runtime coordinator:
/// - Executes `render_native_ui` against KMP `GenUiNativeBridge` + `GenUiTurnArbiter`
/// - Performs deterministic direct-binding (`calendar_events_list`, `todo_list`, `search_web`, `weather_read`)
///   merging `metadata["amber.genui.surface"]` into `Tool.output` without losing text/thumbnails/images
/// - Finalizes top-level `genui` fences into ordered `[beforeText, Text(fallback, surface), afterText]`
///   using immutable copies (never mutating parts in place so `ChatRowContentHashCache` always invalidates)
/// - Extracts per-branch `GenUINativeEventReceipt` projections for `GenUINativeHost`
enum IOSGenUIWave2Runtime {
    static let platformName = "ios"

    static func toolSurfaceJSON(in tool: UIMessagePart.Tool) -> String? {
        for output in tool.output {
            guard let text = output as? UIMessagePart.Text,
                  let raw = IosToolOutputJsonBridge.shared.metadataRawJson(
                      part: text,
                      key: GenUINativeSurface.metadataKey
                  ),
                  !raw.isEmpty else { continue }
            return raw
        }
        return nil
    }

    static func textSurfaceJSON(in part: UIMessagePart.Text) -> String? {
        guard let raw = IosToolOutputJsonBridge.shared.metadataRawJson(
            part: part,
            key: GenUINativeSurface.metadataKey
        ), !raw.isEmpty else { return nil }
        return raw
    }

    static func toolSurface(in tool: UIMessagePart.Tool, messageID: String, preview: Bool) -> GenUINativeSurface? {
        if let json = toolSurfaceJSON(in: tool) { return GenUINativeSurface.decodeValidated(from: json) }
        guard preview, tool.toolName == GenUINativeSurface.renderNativeToolName, tool.output.isEmpty,
              let input = GenUIWire.snapshotPrefix(tool.input),
              let nodes = input["nodes"]?.arrayValue, !nodes.isEmpty, nodes.count <= 160 else { return nil }
        var lines = [GenUIFields]()
        lines.append(["op": .string("open"), "v": .int(2), "mode": .string("native"),
                      "fallback": input["fallback"] ?? .string("生成中")])
        var ops = [GenUIJSONValue]()
        func append(_ path: String, _ value: GenUIJSONValue) {
            ops.append(.object(["op": .string("add"), "path": .string(path), "value": value]))
            if ops.count == 32 {
                lines.append(["op": .string("patch"), "ops": .array(ops)])
                ops.removeAll(keepingCapacity: true)
            }
        }
        for value in nodes {
            guard var node = value.objectValue, let id = node.removeValue(forKey: "id")?.stringValue,
                  GenUICompiler.validID(id) else { continue }
            append("/nodes/" + id, .object(node))
        }
        for section in ["data","computed"] {
            for (key,value) in input[section]?.objectValue ?? [:] where GenUICompiler.validID(key) {
                append("/" + section + "/" + key, value)
            }
        }
        if !ops.isEmpty { lines.append(["op": .string("patch"), "ops": .array(ops)]) }
        let body = lines.compactMap(GenUIWire.encode).joined(separator: "\n") + "\n"
        guard let snapshot = GenUINativeBridgeClient.parseFenceBody(
            body, surfaceId: "native_" + tool.toolCallId, sourceMessageId: messageID, isStreaming: true
        )?.snapshot, snapshot.nodes[snapshot.root] != nil else { return nil }
        return snapshot
    }

    static func eventReceipts(in message: UIMessage) -> [GenUINativeEventReceipt] {
        guard message.role == .user else { return [] }
        return message.parts.compactMap { part in
            guard let text = part as? UIMessagePart.Text,
                  let raw = IosToolOutputJsonBridge.shared.metadataRawJson(
                      part: text,
                      key: GenUINativeSurface.eventMetadataKey
                  ),
                  let receipt = GenUINativeEventReceipt.decode(from: raw) else {
                return nil
            }
            return receipt
        }
    }

    static func branchReceiptMessages(
        from messages: [UIMessage],
        branchNodeID: String
    ) -> [GenUINativeHost.BranchReceiptMessage] {
        messages.map { message in
            GenUINativeHost.BranchReceiptMessage(
                messageID: message.id.toHexDashString(),
                roleIsUser: message.role == .user,
                branchNodeID: branchNodeID,
                eventReceipts: eventReceipts(in: message)
            )
        }
    }

    /// Serializes structured `IOSSearchResult` items BEFORE Markdown formatting so
    /// `search_web` direct-binding never reverse-parses Markdown or touches image metadata (§4.2).
    static func searchStructuredJSON(query: String, results: [IOSSearchResult]) -> String? {
        let items: [[String: Any]] = results.map { item in
            let host = URL(string: item.url)?.host ?? ""
            return [
                "title": item.title,
                "url": item.url,
                "source": host,
                "snippet": item.snippet
            ]
        }
        let payload: [String: Any] = [
            "ok": true,
            "query": query,
            "results": items
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Executes `render_native_ui` tool call under single-turn lock discipline (§2.1, §2.4, §4.1).
    static func executeRenderNativeUITool(
        arguments: String,
        toolCallID: String,
        sourceMessageID: String,
        setting: GenerativeUiSetting,
        arbiter: GenUiTurnArbiter?, scheduled: ScheduledCardRun? = nil
    ) -> IOSAgentToolOutcome {
        if let scheduled { return scheduled.render(arguments, callID: toolCallID, allowSnapshot: setting.enabled && setting.enableSemanticGeneration) }
        guard setting.enabled, setting.enableSemanticGeneration else {
            return .failed("disabled: Native UI generation is disabled in settings.")
        }
        let surfaceID = "native_\(toolCallID)"
        if let arbiter {
            let decision = arbiter.reserve(
                kind: .nativeUi,
                sourceId: toolCallID,
                candidateSurfaceId: surfaceID
            )
            if decision.alreadyHandled {
                return .failed(GenUINativeBridgeClient.alreadyHandledReason)
            }
            if !decision.granted {
                return .failed("deferred: Another interactive card is being prepared for this turn.")
            }
        }
        let normalized = GenUINativeBridgeClient.normalizeRenderNativeTool(
            toolInputJson: arguments,
            surfaceId: surfaceID,
            sourceMessageId: sourceMessageID,
            sourceToolCallId: toolCallID
        )
        guard let surface = normalized.surface, let surfaceJSON = surface.toJSONString() else {
            arbiter?.releaseOrDegrade(sourceId: toolCallID)
            return .failed(normalized.failureReason ?? "surface_serialization_failed: The card could not be saved.")
        }
        arbiter?.markShown(
            kind: .nativeUi,
            sourceId: toolCallID,
            shownSurfaceId: surface.surfaceId,
            shownRevision: Int32(surface.revision)
        )
        let summaryPart = UIMessagePart.Text(text: surface.fallback, metadata: nil)
        let merged = IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: summaryPart,
            updates: [GenUINativeSurface.metadataKey: surfaceJSON]
        )
        return .filledParts([merged])
    }

    /// Executes `render_live_widget` tool call under single-turn lock & independent `enableLiveWidgets` gate (§2.1, §4.1).
    static func executeRenderLiveWidgetTool(
        arguments: String,
        toolCallID: String,
        sourceMessageID: String,
        setting: GenerativeUiSetting,
        arbiter: GenUiTurnArbiter?
    ) -> IOSAgentToolOutcome {
        guard setting.enabled, setting.enableSemanticGeneration, setting.enableLiveWidgets else {
            return .failed("disabled: Inline live widgets are disabled in settings.")
        }
        let surfaceID = "live_\(toolCallID)"
        if let arbiter {
            let decision = arbiter.reserve(
                kind: .liveWidget,
                sourceId: toolCallID,
                candidateSurfaceId: surfaceID
            )
            if decision.alreadyHandled {
                return .failed(GenUINativeBridgeClient.alreadyHandledReason)
            }
            if !decision.granted {
                return .failed("deferred: Another interactive card is being prepared for this turn.")
            }
        }
        let normalized = GenUINativeBridgeClient.normalizeRenderLiveTool(
            toolInputJson: arguments,
            surfaceId: surfaceID,
            sourceMessageId: sourceMessageID,
            sourceToolCallId: toolCallID,
            maxLiveChars: GenUILiveSandbox.budget(setting.maxWidgetCodeChars)
        )
        guard let surface = normalized.surface, let surfaceJSON = surface.toJSONString() else {
            arbiter?.releaseOrDegrade(sourceId: toolCallID)
            return .failed(normalized.failureReason ?? "surface_serialization_failed: The card could not be saved.")
        }
        arbiter?.markShown(
            kind: .liveWidget,
            sourceId: toolCallID,
            shownSurfaceId: surface.surfaceId,
            shownRevision: Int32(surface.revision)
        )
        let summaryPart = UIMessagePart.Text(text: surface.fallback, metadata: nil)
        let merged = IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: summaryPart,
            updates: [GenUINativeSurface.metadataKey: surfaceJSON]
        )
        return .filledParts([merged])
    }

    /// Attempts deterministic direct-binding for a trusted local iOS business tool result (§4.2).
    /// Merges `metadata["amber.genui.surface"]` into the existing `Text` part without clobbering
    /// original output text, `app.amber.media.images`, thumbnails, or `toolCallId`.
    static func attachDirectBoundSurfaceIfEligible(
        toolName: String,
        rawStructuredJSON: String,
        userPrompt: String,
        existingParts: [UIMessagePart],
        toolCallID: String,
        sourceMessageID: String,
        setting: GenerativeUiSetting,
        arbiter: GenUiTurnArbiter?
    ) -> [UIMessagePart] {
        guard setting.enabled, setting.enableToolDirectBinding else { return existingParts }
        guard GenUiToolDirectBinder.shared.isDirectBindableTool(toolName: toolName, platform: platformName) else {
            return existingParts
        }
        // Share the turn's intent rules while keeping direct binding independent of semantic generation.
        let intentSetting = setting.enableSemanticGeneration ? setting : setting.doCopy(
            enabled: setting.enabled, maxWidgetCodeChars: setting.maxWidgetCodeChars,
            maxWidgetHeightDp: setting.maxWidgetHeightDp, enableActions: setting.enableActions,
            enableStructuredRenderers: setting.enableStructuredRenderers,
            enableInteractiveCharts: setting.enableInteractiveCharts,
            slidesMagazineFontPack: setting.slidesMagazineFontPack, slidesSwissFontPack: setting.slidesSwissFontPack,
            enableSemanticGeneration: true, enableToolDirectBinding: setting.enableToolDirectBinding,
            enableLiveWidgets: setting.enableLiveWidgets
        )
        guard GenerativeUiPlanner.shared.shouldOfferAutonomousNativeUi(
            setting: intentSetting,
            messages: [UIMessage.companion.user(prompt: userPrompt)],
            hasCompetingPrimarySurface: false
        ) else { return existingParts }
        let surfaceID = "bind_\(toolCallID)"
        guard let surface = GenUINativeBridgeClient.bindDirectToolResult(
            toolName: toolName,
            platform: platformName,
            rawJsonOutput: rawStructuredJSON,
            userPrompt: userPrompt,
            surfaceId: surfaceID,
            sourceMessageId: sourceMessageID,
            sourceToolCallId: toolCallID,
            enabled: true
        ), let surfaceJSON = surface.toJSONString() else {
            return existingParts
        }
        if let arbiter {
            // Q5 delayed fallback: stage static direct-binding without locking SHOWN so
            // model-authored `render_native_ui` / `render_live_widget` / `genui` fences
            // can win the turn; otherwise `finalizeAssistantGenUIFences` commits it at turn end.
            _ = arbiter.stageDirectBindingFallback(
                sourceId: toolCallID,
                candidateSurfaceId: surface.surfaceId,
                surfaceJson: surfaceJSON,
                revision: Int32(surface.revision)
            )
            return existingParts
        }
        return mergingDirectBoundSurface(surfaceJSON, fallback: surface.fallback, into: existingParts)
    }

    private static func mergingDirectBoundSurface(
        _ surfaceJSON: String,
        fallback: String,
        into existingParts: [UIMessagePart]
    ) -> [UIMessagePart] {
        if let textIdx = existingParts.firstIndex(where: { $0 is UIMessagePart.Text }),
           let textPart = existingParts[textIdx] as? UIMessagePart.Text {
            var next = existingParts
            next[textIdx] = IosToolOutputJsonBridge.shared.mergeTextMetadata(
                part: textPart,
                updates: [GenUINativeSurface.metadataKey: surfaceJSON]
            )
            return next
        }
        let fallbackPart = IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: UIMessagePart.Text(text: fallback, metadata: nil),
            updates: [GenUINativeSurface.metadataKey: surfaceJSON]
        )
        return existingParts + [fallbackPart]
    }

    /// Finalizes top-level `genui` fences in new assistant messages into ordered
    /// `[beforeText, Text(fallback, metadata["amber.genui.surface"]), afterText]` (§2.4),
    /// and commits any staged `TOOL_DIRECT_BINDING` delayed fallback if the turn succeeded
    /// without a model-authored surface.
    /// Always creates new `UIMessagePart.Text` and `UIMessage` instances (never mutates in place)
    /// so `ChatRowContentHashCache` detects the update cleanly.
    static func finalizeAssistantGenUIFences(
        _ messages: [UIMessage],
        baseline: [UIMessage],
        succeeded: Bool,
        setting: GenerativeUiSetting,
        allowsNativeFence: Bool,
        arbiter: GenUiTurnArbiter? = nil
    ) -> [UIMessage] {
        let baselineIDs = Set(baseline.map { $0.id.toHexDashString() })
        var hasExistingSurface = messages.contains { message in
            message.role == .assistant && !baselineIDs.contains(message.id.toHexDashString())
                && message.parts.contains { part in
                    if let tool = part as? UIMessagePart.Tool { return toolSurfaceJSON(in: tool) != nil }
                    if let text = part as? UIMessagePart.Text { return textSurfaceJSON(in: text) != nil }
                    return false
                }
        }
        var allowSurface = succeeded && allowsNativeFence && setting.enabled && setting.enableSemanticGeneration && !hasExistingSurface
        var finalized = messages.map { message -> UIMessage in
            guard message.role == .assistant else { return message }
            let msgID = message.id.toHexDashString()
            guard !baselineIDs.contains(msgID) else { return message }

            var changed = false
            var nextParts: [UIMessagePart] = []
            nextParts.reserveCapacity(message.parts.count)

            for (partCounter, part) in message.parts.enumerated() {
                if !succeeded, let tool = part as? UIMessagePart.Tool, toolSurfaceJSON(in: tool) != nil {
                    nextParts.append(PromptTranscript.shared.doCopyTool(
                        tool: tool, input: tool.input, output: tool.output.map { output in
                            guard let text = output as? UIMessagePart.Text, textSurfaceJSON(in: text) != nil else { return output }
                            return textWithoutSurface(text)
                        }
                    ))
                    changed = true
                    continue
                }
                if !succeeded, let text = part as? UIMessagePart.Text, textSurfaceJSON(in: text) != nil {
                    nextParts.append(textWithoutSurface(text))
                    changed = true
                    continue
                }
                guard let textPart = part as? UIMessagePart.Text,
                      GenUIFenceSegmentParser.mayContainGenUIFence(textPart.text),
                      textSurfaceJSON(in: textPart) == nil else {
                    nextParts.append(part)
                    continue
                }
                let surfacePrefix = "fence_\(msgID.prefix(8))_p\(partCounter)"
                let segments = GenUIFenceSegmentParser.parse(
                    textPart.text, isStreaming: false, surfaceIdPrefix: surfacePrefix,
                    sourceMessageId: msgID, succeeded: allowSurface,
                    maxLiveChars: GenUILiveSandbox.budget(setting.maxWidgetCodeChars),
                    allowLiveMode: setting.enableLiveWidgets
                ).map { segment -> (text: String, surfaceJson: String?) in
                    switch segment {
                    case .text(let text), .fallbackText(let text): return (text, nil)
                    case .loading(let text): return (text ?? "界面暂不可用。", nil)
                    case .surface(let value, _): return (value.fallback, value.toJSONString())
                    }
                }
                let didSplit = segments.count > 1
                    || segments.contains(where: { $0.surfaceJson != nil })
                    || (segments.count == 1 && segments[0].text != textPart.text)
                guard didSplit else {
                    nextParts.append(part)
                    continue
                }
                changed = true
                for (segIdx, seg) in segments.enumerated() {
                    let basePart: UIMessagePart.Text
                    if segIdx == 0 {
                        basePart = IosToolOutputJsonBridge.shared.doCopyText(part: textPart, text: seg.text, removingMetadataKey: nil)
                    } else {
                        basePart = UIMessagePart.Text(text: seg.text, metadata: nil)
                    }
                    if allowSurface, let rawSurface = seg.surfaceJson {
                        let merged = IosToolOutputJsonBridge.shared.mergeTextMetadata(
                            part: basePart,
                            updates: [GenUINativeSurface.metadataKey: rawSurface]
                        )
                        nextParts.append(merged)
                        _ = arbiter?.markShown(
                            kind: .nativeUi,
                            sourceId: surfacePrefix,
                            shownSurfaceId: surfacePrefix,
                            shownRevision: 1
                        )
                        hasExistingSurface = true
                        allowSurface = false
                    } else {
                        nextParts.append(basePart)
                    }
                }
            }
            guard changed else { return message }
            return UIMessage(
                id: message.id,
                role: message.role,
                parts: nextParts,
                annotations: message.annotations,
                createdAt: message.createdAt,
                finishedAt: message.finishedAt,
                modelId: message.modelId,
                usage: message.usage,
                translation: message.translation
            )
        }

        if !succeeded {
            arbiter?.discardStagedFallback()
            return finalized
        }
        if !hasExistingSurface,
           setting.enabled,
           setting.enableToolDirectBinding,
           let staged = arbiter?.commitStagedFallbackIfIdle() {
            let fallbackText = GenUINativeSurface.decodeValidated(from: staged.surfaceJson)?.fallback ?? ""
            var committed = false
            finalized = finalized.map { message in
                guard !committed,
                      message.role == .assistant,
                      !baselineIDs.contains(message.id.toHexDashString()) else { return message }
                var changed = false
                let nextParts = message.parts.map { part -> UIMessagePart in
                    guard !committed,
                          let tool = part as? UIMessagePart.Tool,
                          tool.toolCallId == staged.sourceId else { return part }
                    committed = true
                    changed = true
                    let mergedOutput = mergingDirectBoundSurface(
                        staged.surfaceJson,
                        fallback: fallbackText,
                        into: tool.output
                    )
                    return PromptTranscript.shared.doCopyTool(tool: tool, input: tool.input, output: mergedOutput)
                }
                guard changed else { return message }
                return UIMessage(
                    id: message.id,
                    role: message.role,
                    parts: nextParts,
                    annotations: message.annotations,
                    createdAt: message.createdAt,
                    finishedAt: message.finishedAt,
                    modelId: message.modelId,
                    usage: message.usage,
                    translation: message.translation
                )
            }
        } else {
            arbiter?.discardStagedFallback()
        }
        return finalized
    }

    private static func textWithoutSurface(_ part: UIMessagePart.Text) -> UIMessagePart.Text {
        IosToolOutputJsonBridge.shared.doCopyText(
            part: part, text: part.text, removingMetadataKey: GenUINativeSurface.metadataKey
        )
    }
}
