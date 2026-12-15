import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class GenUIWave2NativeTests: XCTestCase {
    private let blueprintFence = """
    先给你两晚预算方案。

    ```genui
    {"v":2,"seq":0,"op":"open","mode":"native","fallback":"住两晚，每晚 420 元，另计交通餐饮 980 元。","initialHeight":260}
    {"seq":1,"op":"patch","ops":[{"op":"add","path":"/nodes/root","value":{"type":"Card","children":["room","sum","send"]}},{"op":"add","path":"/data/room","value":420}]}
    {"seq":2,"op":"patch","ops":[{"op":"add","path":"/nodes/room","value":{"type":"Slider","label":"每晚住宿","bind":"/data/room","min":240,"max":760,"step":20}},{"op":"add","path":"/computed/total","value":{"fn":"add","args":[980,{"fn":"mul","args":[2,{"ref":"/data/room"}]}]}}]}
    {"seq":3,"op":"patch","ops":[{"op":"add","path":"/nodes/sum","value":{"type":"Metric","label":"合计","bind":"/computed/total","format":"CNY"}},{"op":"add","path":"/nodes/send","value":{"type":"ActionBar","label":"按这个预算安排","action":"submit","fields":["room"]}}]}
    {"seq":4,"op":"seal"}
    ```

    调整滑块后确认即可。
    """

    private func makeSetting(enableToolDirectBinding: Bool = true, enableSemanticGeneration: Bool = true) -> GenerativeUiSetting {
        GenerativeUiSetting(
            enabled: true,
            maxWidgetCodeChars: 12_000,
            maxWidgetHeightDp: 720,
            enableActions: true,
            enableStructuredRenderers: true,
            enableInteractiveCharts: true,
            slidesMagazineFontPack: "source-han-serif-sc-regular",
            slidesSwissFontPack: "source-han-sans-sc-regular",
            enableSemanticGeneration: enableSemanticGeneration,
            enableToolDirectBinding: enableToolDirectBinding,
            enableLiveWidgets: true
        )
    }

    private func makeRow(_ message: UIMessage) -> ChatMessageRowModel {
        let messageId = message.id.toHexDashString()
        return ChatMessageRowModel(
            rowId: messageId,
            messageId: messageId,
            message: message,
            role: message.role,
            parts: message.parts,
            index: 0,
            isLast: true,
            isStreaming: false,
            hasEverStreamed: false,
            canAnimateInsertion: false
        )
    }

    func testFinalizeAssistantFenceReplacesPartImmutablyAndInvalidatesRowHashCache() throws {
        let now = chatNowLocalDateTime()
        let assistantMsg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: .assistant,
            parts: [UIMessagePart.Text(text: blueprintFence, metadata: nil)],
            annotations: [],
            createdAt: now,
            finishedAt: now,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let hashCache = ChatRowContentHashCache()
        let beforeRow = makeRow(assistantMsg)
        let hashBefore = hashCache.contentHash(for: beforeRow)

        let finalized = IOSGenUIWave2Runtime.finalizeAssistantGenUIFences(
            [assistantMsg],
            baseline: [],
            succeeded: true,
            setting: makeSetting(), allowsNativeFence: true
        )
        let updated = try XCTUnwrap(finalized.first)
        XCTAssertEqual(updated.parts.count, 3)
        let middle = try XCTUnwrap(updated.parts[1] as? UIMessagePart.Text)
        XCTAssertEqual(middle.text, "住两晚，每晚 420 元，另计交通餐饮 980 元。")
        let rawSurface = try XCTUnwrap(IOSGenUIWave2Runtime.textSurfaceJSON(in: middle))
        let metadataJSON = try XCTUnwrap(IosToolOutputJsonBridge.shared.metadataJson(part: middle))
        let canonicalObject = try JSONSerialization.jsonObject(with: Data(metadataJSON.utf8)) as? [String: Any]
        XCTAssertEqual(canonicalObject?[GenUINativeSurface.metadataKey] as? String, rawSurface)
        let surface = try XCTUnwrap(GenUINativeSurface.decodeValidated(from: rawSurface))
        XCTAssertEqual(surface.data["room"]?.intValue, 420)

        let afterRow = makeRow(updated)
        let hashAfter = hashCache.contentHash(for: afterRow)
        XCTAssertNotEqual(hashBefore, hashAfter, "Row hash cache must invalidate after GenUI fence finalization")

        // Cancelled / errored stream must withdraw interactive controls and degrade to fallback text
        let cancelled = IOSGenUIWave2Runtime.finalizeAssistantGenUIFences(
            [assistantMsg],
            baseline: [],
            succeeded: false,
            setting: makeSetting(), allowsNativeFence: true
        )
        let cancelledMsg = try XCTUnwrap(cancelled.first)
        XCTAssertFalse(cancelledMsg.parts.contains(where: { part in
            guard let t = part as? UIMessagePart.Text else { return false }
            return IOSGenUIWave2Runtime.textSurfaceJSON(in: t) != nil
        }))
    }

    func testTerminalFenceRequiresRequestPermissionAndOnlyPublishesOneSurface() {
        let message = IOSChatForegroundFixtures.makeMessage(role: .assistant, parts: [
            UIMessagePart.Text(text: blueprintFence + "\n" + blueprintFence, metadata: nil)
        ])
        for allowsFence in [false, true] {
            let finalized = IOSGenUIWave2Runtime.finalizeAssistantGenUIFences(
                [message], baseline: [], succeeded: true, setting: makeSetting(), allowsNativeFence: allowsFence
            )
            let parts = finalized.flatMap(\.parts).compactMap { $0 as? UIMessagePart.Text }
            XCTAssertEqual(parts.compactMap(IOSGenUIWave2Runtime.textSurfaceJSON).count, allowsFence ? 1 : 0)
            XCTAssertFalse(parts.contains { $0.text.contains("```genui") })
        }
    }

    func testIOSDirectBindingAllFourExecutorsAndSingleTurnLock() throws {
        let setting = makeSetting()
        let arbiter = GenUiTurnArbiter(
            owner: GenUiTurnOwnerKey(conversationId: "c-ios", branchNodeId: "main", triggeringUserMessageId: "u-ios"),
            initialCheckpoint: nil
        )

        // 1. Calendar direct-binding stages as delayed fallback so model-authored NATIVE_UI can still win
        let calJSON = #"{"ok":true,"events":[{"event_id":"e1","title":"架构评审","start_at":"2026-12-14T10:00:00+08:00","end_at":"2026-12-14T11:00:00+08:00","all_day":false}]}"#
        let calParts = IOSGenUIWave2Runtime.attachDirectBoundSurfaceIfEligible(
            toolName: "calendar_events_list",
            rawStructuredJSON: calJSON,
            userPrompt: "看我明天日程",
            existingParts: [UIMessagePart.Text(text: calJSON, metadata: nil)],
            toolCallID: "call-cal",
            sourceMessageID: "m1",
            setting: setting,
            arbiter: arbiter
        )
        let calTool = UIMessagePart.Tool(
            toolCallId: "call-cal",
            toolName: "calendar_events_list",
            input: "{}",
            output: calParts,
            approvalState: ToolApprovalState.Auto.shared,
            streamIndex: nil,
            metadata: nil
        )
        // Not attached prematurely while turn is still open — staged in arbiter as delayed fallback!
        XCTAssertNil(IOSGenUIWave2Runtime.toolSurfaceJSON(in: calTool))
        XCTAssertTrue(arbiter.hasStagedFallback())

        // 1a. If the turn finishes without any model-authored surface, delayed fallback commits onto the tool part!
        let plainTurnMsg = IOSChatForegroundFixtures.makeMessage(role: .assistant, parts: [
            calTool, UIMessagePart.Text(text: "明天上午 10 点有架构评审。", metadata: nil)
        ])
        let fallbackArbiter = GenUiTurnArbiter(
            owner: GenUiTurnOwnerKey(conversationId: "c-ios-fb", branchNodeId: "main", triggeringUserMessageId: "u-ios-fb"),
            initialCheckpoint: nil
        )
        _ = IOSGenUIWave2Runtime.attachDirectBoundSurfaceIfEligible(
            toolName: "calendar_events_list",
            rawStructuredJSON: calJSON,
            userPrompt: "看我明天日程",
            existingParts: [UIMessagePart.Text(text: calJSON, metadata: nil)],
            toolCallID: "call-cal",
            sourceMessageID: "m1",
            setting: setting,
            arbiter: fallbackArbiter
        )
        let committedFallback = IOSGenUIWave2Runtime.finalizeAssistantGenUIFences(
            [plainTurnMsg], baseline: [], succeeded: true, setting: setting, allowsNativeFence: true, arbiter: fallbackArbiter
        )
        let committedTool = try XCTUnwrap(committedFallback.first?.parts.first as? UIMessagePart.Tool)
        XCTAssertNotNil(IOSGenUIWave2Runtime.toolSurfaceJSON(in: committedTool))
        XCTAssertTrue(ChatTaskStreamGrouping.isMediaBearing(committedTool))

        // Failed turn discards staged fallback cleanly
        let failedArbiter = GenUiTurnArbiter(
            owner: GenUiTurnOwnerKey(conversationId: "c-ios-fail", branchNodeId: "main", triggeringUserMessageId: "u-ios-fail"),
            initialCheckpoint: nil
        )
        _ = IOSGenUIWave2Runtime.attachDirectBoundSurfaceIfEligible(
            toolName: "calendar_events_list",
            rawStructuredJSON: calJSON,
            userPrompt: "看我明天日程",
            existingParts: [UIMessagePart.Text(text: calJSON, metadata: nil)],
            toolCallID: "call-cal",
            sourceMessageID: "m1",
            setting: setting,
            arbiter: failedArbiter
        )
        let failedFinalized = IOSGenUIWave2Runtime.finalizeAssistantGenUIFences(
            [plainTurnMsg], baseline: [], succeeded: false, setting: setting, allowsNativeFence: true, arbiter: failedArbiter
        )
        let failedTool = try XCTUnwrap(failedFinalized.first?.parts.first as? UIMessagePart.Tool)
        XCTAssertNil(IOSGenUIWave2Runtime.toolSurfaceJSON(in: failedTool))

        // 2. Model-authored render_native_ui in the same turn outranks staged direct-binding fallback and wins!
        let renderResult = IOSGenUIWave2Runtime.executeRenderNativeUITool(
            arguments: #"{"fallback":"自定义日程卡片","nodes":[{"id":"root","type":"Card","children":["t"]},{"id":"t","type":"Text","text":"hi"}],"data":{}}"#,
            toolCallID: "call-render",
            sourceMessageID: "m1",
            setting: setting,
            arbiter: arbiter
        )
        guard case .filledParts(let renderParts) = renderResult else {
            return XCTFail("Model-authored NATIVE_UI must supersede staged TOOL_DIRECT_BINDING fallback")
        }
        XCTAssertFalse(renderParts.isEmpty)
        XCTAssertFalse(arbiter.hasStagedFallback())

        // A second render_native_ui after SHOWN is still rejected with already_handled
        let duplicateRender = IOSGenUIWave2Runtime.executeRenderNativeUITool(
            arguments: #"{"fallback":"重复卡片","nodes":[{"id":"root","type":"Card","children":["t"]},{"id":"t","type":"Text","text":"hi"}],"data":{}}"#,
            toolCallID: "call-render-2",
            sourceMessageID: "m1",
            setting: setting,
            arbiter: arbiter
        )
        guard case .failed(let dupReason) = duplicateRender else { return XCTFail("Duplicate card must not report success") }
        XCTAssertTrue(dupReason.contains("already_handled"))

        // 3. Weather binds on iOS and keeps attribution
        let weatherJSON = #"{"ok":true,"location":"杭州","temperature_celsius":16,"condition":"小雨","observed_at":"2026-12-13T10:00:00+08:00","forecast":[{"date":"2026-12-13","condition":"小雨","high_celsius":17,"low_celsius":11,"precipitation_chance_percent":80},{"date":"2026-12-14","condition":"多云","high_celsius":18,"low_celsius":10,"precipitation_chance_percent":20}],"attribution":{"service":"Apple Weather","legal_text":"WeatherKit"}}"#
        let weatherParts = IOSGenUIWave2Runtime.attachDirectBoundSurfaceIfEligible(
            toolName: "weather_read",
            rawStructuredJSON: weatherJSON,
            userPrompt: "杭州未来天气",
            existingParts: [UIMessagePart.Text(text: weatherJSON, metadata: nil)],
            toolCallID: "call-weather",
            sourceMessageID: "m2",
            setting: makeSetting(enableSemanticGeneration: false),
            arbiter: nil
        )
        let weatherText = try XCTUnwrap(weatherParts.first as? UIMessagePart.Text)
        let weatherSurface = try XCTUnwrap(IOSGenUIWave2Runtime.textSurfaceJSON(in: weatherText).flatMap(GenUINativeSurface.decodeValidated(from:)))
        XCTAssertTrue(weatherSurface.fallback.contains("Apple Weather"))
        let plainWeather = IOSGenUIWave2Runtime.attachDirectBoundSurfaceIfEligible(
            toolName: "weather_read", rawStructuredJSON: weatherJSON, userPrompt: "杭州未来天气，只用文字",
            existingParts: [UIMessagePart.Text(text: weatherJSON, metadata: nil)], toolCallID: "call-weather-plain",
            sourceMessageID: "m2", setting: setting, arbiter: nil
        )
        XCTAssertNil(plainWeather.compactMap { $0 as? UIMessagePart.Text }
            .compactMap(IOSGenUIWave2Runtime.textSurfaceJSON).first)

        // 4. Search binds from structured IOSSearchResult WITHOUT touching app.amber.media.images
        let searchOutput = IOSSearchToolOutput(
            text: "格式化搜索文本",
            results: [
                IOSSearchResult(title: "方案 A", url: "https://example.com/a", snippet: "详情 A", images: ["https://img.example/a.jpg"]),
                IOSSearchResult(title: "方案 B", url: "https://example.org/b", snippet: "详情 B", images: [])
            ],
            query: "方案对比"
        )
        let structuredSearch = try XCTUnwrap(IOSGenUIWave2Runtime.searchStructuredJSON(
            query: searchOutput.query ?? "",
            results: searchOutput.results
        ))
        let searchBound = IOSGenUIWave2Runtime.attachDirectBoundSurfaceIfEligible(
            toolName: "search_web",
            rawStructuredJSON: structuredSearch,
            userPrompt: "帮我对比筛选两个方案来源",
            existingParts: searchOutput.parts,
            toolCallID: "call-search",
            sourceMessageID: "m3",
            setting: setting,
            arbiter: nil
        )
        let boundSearchText = try XCTUnwrap(searchBound.first as? UIMessagePart.Text)
        XCTAssertNotNil(IOSGenUIWave2Runtime.textSurfaceJSON(in: boundSearchText))
        XCTAssertNotNil(IosToolOutputJsonBridge.shared.metadataString(part: boundSearchText, key: "app.amber.media.images"))

        // 5. Disabling tool direct-binding switch falls back to plain tool output
        let disabledSetting = GenerativeUiSetting(
            enabled: true,
            maxWidgetCodeChars: 12_000,
            maxWidgetHeightDp: 720,
            enableActions: true,
            enableStructuredRenderers: true,
            enableInteractiveCharts: true,
            slidesMagazineFontPack: "source-han-serif-sc-regular",
            slidesSwissFontPack: "source-han-sans-sc-regular",
            enableSemanticGeneration: true,
            enableToolDirectBinding: false,
            enableLiveWidgets: true
        )
        let skipped = IOSGenUIWave2Runtime.attachDirectBoundSurfaceIfEligible(
            toolName: "calendar_events_list",
            rawStructuredJSON: calJSON,
            userPrompt: "看日程",
            existingParts: [UIMessagePart.Text(text: calJSON, metadata: nil)],
            toolCallID: "call-cal-off",
            sourceMessageID: "m4",
            setting: disabledSetting,
            arbiter: nil
        )
        let skippedText = try XCTUnwrap(skipped.first as? UIMessagePart.Text)
        XCTAssertNil(IOSGenUIWave2Runtime.textSurfaceJSON(in: skippedText))
    }

    func testRenderToolReportsInvalidBindingAndCarriesCorrectedCardThroughGroupedTimeline() throws {
        let setting = makeSetting()
        let arbiter = GenUiTurnArbiter(
            owner: GenUiTurnOwnerKey(conversationId: "dinner", branchNodeId: "main", triggeringUserMessageId: "user"),
            initialCheckpoint: nil
        )
        let input = #"{"fallback":"周末聚餐预算","nodes":[{"id":"root","type":"Card","children":["people","sum"]},{"id":"people","type":"Slider","bind":"people","min":1,"max":20},{"id":"sum","type":"Metric","bind":"/data/total"}],"data":{"people":4,"price":80},"computed":{"total":{"fn":"mul","args":[{"ref":"/data/people"},{"ref":"/data/price"}]}}}"#
        let invalid = IOSGenUIWave2Runtime.executeRenderNativeUITool(
            arguments: input.replacingOccurrences(of: "/data/total", with: "/data/missing"),
            toolCallID: "invalid", sourceMessageID: "assistant", setting: setting, arbiter: arbiter
        )
        guard case .failed(let reason) = invalid else { return XCTFail("Missing key must fail") }
        XCTAssertTrue(reason.contains("missing_bound_reference"))
        XCTAssertTrue(reason.contains("/data/missing"))
        XCTAssertTrue(reason.contains("/computed/<key>"))

        let corrected = IOSGenUIWave2Runtime.executeRenderNativeUITool(
            arguments: input, toolCallID: "corrected", sourceMessageID: "assistant", setting: setting, arbiter: arbiter
        )
        guard case .filledParts(let output) = corrected else { return XCTFail("Corrected card must render in the same turn") }
        let tool = UIMessagePart.Tool(
            toolCallId: "corrected", toolName: "render_native_ui", input: input, output: output,
            approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil
        )
        let message = IOSChatForegroundFixtures.makeMessage(role: .assistant, parts: [
            UIMessagePart.Text(text: "聚餐预算", metadata: nil), tool
        ])
        let rows = ChatTaskStreamGrouping.segments(
            for: message, messageID: "assistant", isGeneratingTail: false, usesTurnProgress: true
        )
        let mediaTools = rows.flatMap { row -> [UIMessagePart.Tool] in
            if case .groupedTools(_, let tools) = row { return tools }
            return []
        }
        let displayedTool = try XCTUnwrap(mediaTools.first)
        let surfaceJSON = try XCTUnwrap(IOSGenUIWave2Runtime.toolSurfaceJSON(in: displayedTool))
        let surface = try XCTUnwrap(GenUINativeSurface.decodeValidated(from: surfaceJSON))
        XCTAssertEqual(surface.nodes["people"]?["bind"]?.stringValue, "/data/people")
        XCTAssertEqual(surface.nodes["sum"]?["bind"]?.stringValue, "/computed/total")
    }

    func testBranchReceiptIsolationAndHistoricalRowInvalidationScopedToOwner() async throws {
        let convID = UUID().uuidString.lowercased()
        let msgA = UUID().uuidString.lowercased()
        let msgB = UUID().uuidString.lowercased()
        let store = IOSIntelligentUIStateStore(fileURL: nil)
        let host = GenUINativeHost(stateStore: store) { _, _, _, _ in .saved }

        let receiptA = GenUINativeEventReceipt(
            eventId: "e-branch-a",
            surfaceId: "s2",
            revision: 1,
            sourceMessageId: msgA,
            action: "submit",
            values: ["room": .int(500)],
            derived: ["total": .int(1980)]
        )
        let sourceA = GenUINativeSource(conversationID: convID, branchNodeID: "main", messageID: msgA, surfaceID: "s2", revision: 1)
        let sourceB = GenUINativeSource(conversationID: convID, branchNodeID: "main", messageID: msgB, surfaceID: "s2", revision: 1)

        // Branch A contains assistant msgA followed by user receiptA -> locks sourceA
        host.refreshReceipts(
            conversationID: convID,
            activeBranchMessages: [
                .init(messageID: msgA, roleIsUser: false, branchNodeID: "main", eventReceipts: []),
                .init(messageID: UUID().uuidString, roleIsUser: true, branchNodeID: "main", eventReceipts: [receiptA])
            ]
        )
        XCTAssertTrue(host.isSubmitted(source: sourceA))
        XCTAssertFalse(host.isSubmitted(source: sourceB))

        // Switch to cloned branch B (contains msgB + stale receiptA referencing msgA) -> must NOT lock sourceB
        host.refreshReceipts(
            conversationID: convID,
            activeBranchMessages: [
                .init(messageID: msgB, roleIsUser: false, branchNodeID: "main", eventReceipts: []),
                .init(messageID: UUID().uuidString, roleIsUser: true, branchNodeID: "main", eventReceipts: [receiptA])
            ]
        )
        XCTAssertFalse(host.isSubmitted(source: sourceB))
        XCTAssertFalse(host.isSubmitted(source: sourceA))

        // Historical row height change invalidates ONLY target row, leaving neighbor & global counters intact
        let targetRow = "genui-wave2-target-\(UUID().uuidString)"
        let neighborRow = "genui-wave2-neighbor-\(UUID().uuidString)"
        let targetBefore = ChatTimelineRowLayoutInvalidation.currentToken(for: targetRow, layoutSignature: 42)
        let neighborBefore = ChatTimelineRowLayoutInvalidation.currentToken(for: neighborRow, layoutSignature: 99)

        ChatTimelineRowLayoutInvalidation.markRowDirty(targetRow, remeasureOnChildUpdate: true)

        XCTAssertNotEqual(ChatTimelineRowLayoutInvalidation.currentToken(for: targetRow, layoutSignature: 42), targetBefore)
        XCTAssertEqual(ChatTimelineRowLayoutInvalidation.currentToken(for: neighborRow, layoutSignature: 99), neighborBefore)
        XCTAssertTrue(ChatTimelineRowLayoutInvalidation.remeasuresOnChildUpdate(targetRow))
        XCTAssertFalse(ChatTimelineRowLayoutInvalidation.remeasuresOnChildUpdate(neighborRow))
    }
}
