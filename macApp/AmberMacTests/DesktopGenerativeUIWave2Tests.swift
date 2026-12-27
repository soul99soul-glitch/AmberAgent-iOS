import Observation
import XCTest
@preconcurrency import Shared
@testable import AmberMac

@MainActor
final class DesktopGenerativeUIWave2Tests: XCTestCase {
    private let blueprintFence = """
    先给预算结论。

    ```genui
    {"v":2,"seq":0,"op":"open","mode":"native","fallback":"住两晚，每晚 420 元，另计交通餐饮 980 元。","initialHeight":260}
    {"seq":1,"op":"patch","ops":[{"op":"add","path":"/nodes/root","value":{"type":"Card","children":["room","sum","send"]}},{"op":"add","path":"/data/room","value":420}]}
    {"seq":2,"op":"patch","ops":[{"op":"add","path":"/nodes/room","value":{"type":"Slider","label":"每晚住宿","bind":"/data/room","min":240,"max":760,"step":20}},{"op":"add","path":"/computed/total","value":{"fn":"add","args":[980,{"fn":"mul","args":[2,{"ref":"/data/room"}]}]}}]}
    {"seq":3,"op":"patch","ops":[{"op":"add","path":"/nodes/sum","value":{"type":"Metric","label":"合计","bind":"/computed/total","format":"CNY"}},{"op":"add","path":"/nodes/send","value":{"type":"ActionBar","label":"按这个预算安排","action":"submit","fields":["room"]}}]}
    {"seq":4,"op":"seal"}
    ```

    滑动后点击确认即可继续。
    """

    func testCatalogHasAll16PrimitivesAndRenderToolIsPure() {
        let keys = Set(GenUiNativeBridge.shared.supportedPrimitives())
        XCTAssertEqual(keys.count, 16)
        for expected in [
            "Card", "Stack", "Grid", "Text", "Metric", "ChartBasic",
            "CompareTable", "Timeline", "Picker", "Checklist", "Toggle",
            "Slider", "Input", "Date", "Tabs", "ActionBar"
        ] {
            XCTAssertTrue(keys.contains(expected), "Missing primitive: \(expected)")
        }
        XCTAssertTrue(DesktopToolRegistry.declarations.contains(where: { $0.name == "render_native_ui" && !$0.needsApproval }))
        XCTAssertEqual(DesktopToolRegistry.effect(for: "render_native_ui", arguments: "{}"), .pure)
    }

    func testLocalFormulaReactivityDraftProtectionAndFormulaErrorBlocking() async throws {
        let segments = GenUIFenceSegmentParser.parse(
            blueprintFence,
            isStreaming: false,
            surfaceIdPrefix: "mac_s",
            sourceMessageId: "m8"
        )
        let surface: GenUINativeSurface = try XCTUnwrap(segments.compactMap { seg -> GenUINativeSurface? in
            if case .surface(let s, _) = seg { return s }
            return nil
        }.first)

        // Blueprint vector: room=420 -> 1820, room=500 -> 1980 with 0 provider calls
        let eval420 = GenUINativeBridgeClient.evaluateFormulas(data: surface.data, computed: surface.computed)
        XCTAssertFalse(eval420.hasError)
        XCTAssertEqual(eval420.values["total"]?.intValue, 1820)

        let store = IOSIntelligentUIStateStore(fileURL: nil)
        let source = GenUINativeSource(
            conversationID: UUID().uuidString.lowercased(),
            branchNodeID: "main",
            messageID: "m8",
            surfaceID: surface.surfaceId,
            revision: surface.revision
        )
        var capturedReceipts: [(GenUINativeEventReceipt, String)] = []
        var failFirstAttempt = true
        let host = GenUINativeHost(stateStore: store) { _, _, receipt, text in
            capturedReceipts.append((receipt, text))
            if failFirstAttempt {
                failFirstAttempt = false
                return .failure("模拟写入失败")
            }
            return .started
        }

        // User drags slider to 500 -> late model default 420 must not overwrite draft 500
        host.updateField(source: source, key: "room", value: .int(500))
        let effective = host.effectiveData(for: source, surface: surface)
        XCTAssertEqual(effective["room"]?.intValue, 500)

        let eval500 = GenUINativeBridgeClient.evaluateFormulas(
            data: effective,
            computed: surface.computed,
            previous: eval420,
            changedDataKeys: ["room"]
        )
        XCTAssertFalse(eval500.hasError)
        XCTAssertEqual(eval500.values["total"]?.intValue, 1980)

        // First submit fails write -> card stays unlocked, draft preserved, retry reuses exact eventId
        let firstResult = await host.submit(
            source: source,
            surface: surface,
            action: "submit",
            actionLabel: "按这个预算安排",
            fields: ["room"]
        )
        XCTAssertEqual(firstResult, .failure("模拟写入失败"))
        XCTAssertFalse(host.isSubmitted(source: source))
        XCTAssertEqual(host.effectiveData(for: source, surface: surface)["room"]?.intValue, 500)

        let retryResult = await host.submit(
            source: source,
            surface: surface,
            action: "submit",
            actionLabel: "按这个预算安排",
            fields: ["room"]
        )
        XCTAssertEqual(retryResult, .started)
        XCTAssertTrue(host.isSubmitted(source: source))
        XCTAssertEqual(capturedReceipts.count, 2)
        XCTAssertEqual(capturedReceipts[0].0.eventId, capturedReceipts[1].0.eventId)
        XCTAssertEqual(capturedReceipts[1].0.values["room"]?.intValue, 500)
        XCTAssertEqual(capturedReceipts[1].0.derived["total"]?.intValue, 1980)
        XCTAssertTrue(capturedReceipts[1].1.contains("500"))
        XCTAssertTrue(capturedReceipts[1].1.contains("1,980") || capturedReceipts[1].1.contains("1980"))

        // Duplicate submit after lock must be rejected
        let duplicate = await host.submit(
            source: source,
            surface: surface,
            action: "submit",
            actionLabel: "按这个预算安排",
            fields: ["room"]
        )
        if case .failure = duplicate {
            // expected
        } else {
            XCTFail("Expected duplicate submit to fail")
        }

        // Formula error (divide by zero) blocks submission
        let badSurface = GenUINativeSurface(
            surfaceId: "s_div0",
            fallback: "测试除零",
            nodes: [
                "root": ["type": .string("Card"), "children": .array([.string("m"), .string("act")])],
                "m": ["type": .string("Metric"), "label": .string("比值"), "bind": .string("/computed/ratio")],
                "act": ["type": .string("ActionBar"), "label": .string("提交"), "action": .string("submit"), "fields": .array([.string("d")])]
            ],
            data: ["n": .int(10), "d": .int(0)],
            computed: ["ratio": .object(["fn": .string("div"), "args": .array([.object(["ref": .string("/data/n")]), .object(["ref": .string("/data/d")])])])]
        )
        let badSource = GenUINativeSource(
            conversationID: source.conversationID,
            branchNodeID: "main",
            messageID: "m9",
            surfaceID: "s_div0",
            revision: 1
        )
        let badSubmit = await host.submit(source: badSource, surface: badSurface, action: "submit", actionLabel: "提交", fields: ["d"])
        if case .failure(let msg) = badSubmit {
            XCTAssertTrue(msg.contains("暂无法计算"))
        } else {
            XCTFail("Expected formula error to block submission")
        }
    }

    func testSubmissionClaimsSourceBeforeFlushingTheDraft() async {
        let draftURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("genui-draft-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: draftURL) }
        let store = IOSIntelligentUIStateStore(fileURL: draftURL, asyncInitialLoad: false)
        let surface = GenUINativeSurface(
            surfaceId: "race",
            fallback: "滑动后确认。",
            nodes: ["root": ["type": .string("Slider"), "bind": .string("/data/room")]],
            data: ["room": .int(420)]
        )
        let source = GenUINativeSource(
            conversationID: UUID().uuidString,
            branchNodeID: "main",
            messageID: "m8",
            surfaceID: surface.surfaceId,
            revision: surface.revision
        )
        let host = GenUINativeHost(stateStore: store) { _, _, receipt, _ in
            XCTAssertTrue(FileManager.default.fileExists(atPath: draftURL.path))
            XCTAssertEqual(receipt.values["room"], .int(500))
            return .saved
        }
        host.updateField(source: source, key: "room", value: .int(500))
        withObservationTracking { _ = host.isPending(source: source) } onChange: {
            // Publish the claim before a second tap can enter during the draft flush.
            XCTAssertFalse(FileManager.default.fileExists(atPath: draftURL.path))
        }
        let result = await host.submit(source: source, surface: surface, action: "submit", actionLabel: "确认", fields: ["room"])
        XCTAssertEqual(result, .saved)
        XCTAssertTrue(host.isSubmitted(source: source))
    }

    func testReceiptProjectsOnlyVisibleDeclaredValuesAndTheirVisibleDerivations() async {
        let surface = GenUINativeSurface(
            surfaceId: "receipt",
            fallback: "滑动后确认。",
            nodes: [
                "root": ["type": .string("Card"), "children": .array([
                    .string("room"), .string("visible"), .string("dependent"), .string("override"), .string("send")
                ])],
                "room": ["type": .string("Slider"), "bind": .string("/data/room")],
                "visible": ["type": .string("Metric"), "bind": .string("/computed/total")],
                "dependent": ["type": .string("Metric"), "bind": .string("/computed/viaHidden")],
                "override": ["type": .string("Text"), "text": .string("仅展示此句"), "bind": .string("/data/hidden")],
                "send": ["type": .string("ActionBar"), "action": .string("submit"), "fields": .array([.string("room"), .string("hidden")])]
            ],
            data: ["room": .int(420), "hidden": .int(90210)],
            computed: [
                "total": .object(["fn": .string("add"), "args": .array([.object(["ref": .string("/data/room")]), .int(980)])]),
                "local": .object(["ref": .string("/data/room")]),
                "hidden": .object(["ref": .string("/data/hidden")]),
                "viaHidden": .object(["ref": .string("/computed/hidden")])
            ]
        )
        let source = GenUINativeSource(
            conversationID: UUID().uuidString,
            branchNodeID: "main",
            messageID: "m8",
            surfaceID: surface.surfaceId,
            revision: surface.revision
        )
        let host = GenUINativeHost(stateStore: IOSIntelligentUIStateStore()) { _, _, receipt, text in
            XCTAssertEqual(receipt.values, ["room": .int(500)])
            XCTAssertEqual(receipt.derived, ["total": .int(1480)])
            XCTAssertFalse(text.contains("90210") || text.contains("90,210"))
            return .saved
        }
        host.updateField(source: source, key: "room", value: .int(500))
        let result = await host.submit(source: source, surface: surface, action: "submit", actionLabel: "确认", fields: ["room", "hidden"])
        XCTAssertEqual(result, .saved)
    }

    func testLegacyTaskUIAndCodeExamplesDoNotEnterTheGenUIRenderer() {
        let history = """
        旧版卡片提到 genui。

        ```task-ui
        {"title":"genui","choices":[]}
        ```

        ````markdown
        ```genui
        example
        ```
        ````
        """
        XCTAssertFalse(GenUIFenceSegmentParser.mayContainGenUIFence(history))
        XCTAssertEqual(
            GenUIFenceSegmentParser.parse(history, isStreaming: false, surfaceIdPrefix: "test", sourceMessageId: "m8"),
            [.text(history)]
        )
        XCTAssertTrue(GenUIFenceSegmentParser.mayContainGenUIFence("结论\r\n  ~~~~genui \t\r\n"))
    }

    func testFiniteNumberOutsideIntRangeStaysRepresentable() throws {
        let input = #"{"fallback":"调整数量。","nodes":[{"id":"root","type":"Slider","label":"数量","bind":"/data/quantity","min":0,"max":1e20}],"data":{"quantity":1e20}}"#
        let normalized = GenUINativeBridgeClient.normalizeRenderNativeTool(
            toolInputJson: input, surfaceId: "large", sourceMessageId: "m8", sourceToolCallId: "tool8"
        )
        let value = try XCTUnwrap(normalized.surface?.data["quantity"])
        XCTAssertEqual(value.doubleValue, 1e20)
        XCTAssertNil(value.intValue)
        XCTAssertEqual(GenUIJSONValue.double(2.8).intValue, 3)
    }

    func testNativeToolReturnsBindingErrorAndAllowsCorrectedCard() throws {
        let arbiter = GenUiTurnArbiter(
            owner: GenUiTurnOwnerKey(conversationId: "dinner", branchNodeId: "main", triggeringUserMessageId: "user"),
            initialCheckpoint: nil
        )
        let input = #"{"fallback":"聚餐预算","nodes":[{"id":"root","type":"Metric","bind":"/data/total"}],"data":{"people":4,"price":80},"computed":{"total":{"fn":"mul","args":[{"ref":"/data/people"},{"ref":"/data/price"}]}}}"#
        let invalid = DesktopGenUIWave2Runtime.executeRenderNativeUITool(
            arguments: input.replacingOccurrences(of: "/data/total", with: "missing"),
            toolCallID: "invalid", sourceMessageID: "assistant", enabled: true, arbiter: arbiter
        )
        guard case .failed(let reason) = invalid else { return XCTFail("Invalid binding must fail") }
        XCTAssertTrue(reason.contains("invalid_bind_path"))
        XCTAssertTrue(reason.contains("nodes.root.bind"))
        XCTAssertTrue(reason.contains("/computed/<key>"))

        let corrected = DesktopGenUIWave2Runtime.executeRenderNativeUITool(
            arguments: input, toolCallID: "corrected", sourceMessageID: "assistant", enabled: true, arbiter: arbiter
        )
        guard case .filledParts(let output) = corrected else { return XCTFail("Corrected card must succeed in the same turn") }
        let text = try XCTUnwrap(output.first as? UIMessagePart.Text)
        let raw = try XCTUnwrap(IosToolOutputJsonBridge.shared.metadataRawJson(part: text, key: GenUINativeSurface.metadataKey))
        let surface = try XCTUnwrap(GenUINativeSurface.decodeValidated(from: raw))
        XCTAssertEqual(surface.nodes["root"]?["bind"]?.stringValue, "/computed/total")
    }

    func testSpeechSelectsFinalizedGenUIAndOnlyCurrentTurn() throws {
        let raw = DesktopMessage(role: .assistant, text: blueprintFence, state: .complete, parts: [.text(blueprintFence)])
        let owned = DesktopMessage(role: .assistant, text: "好的")
        var conversation = DesktopConversation()
        conversation.messages = [DesktopMessage(role: .assistant, text: "旧回复"), owned, raw]
        conversation.messages[2] = DesktopGenUIWave2Runtime.finalizeAssistantGenUIFences(
            in: raw, succeeded: true, enabled: true)
        let replies = conversation.assistantsForSpeech(assistantID: raw.id, owned: [owned.id])
        XCTAssertEqual(replies.map(\.id), [owned.id, raw.id])
        XCTAssertTrue(raw.plainDisplayText.contains("```genui"))
        let text = try XCTUnwrap(replies.last?.plainDisplayText)
        XCTAssertTrue(text.contains("先给预算结论"))
        XCTAssertFalse(text.contains("```genui"))
    }

    func testTerminalFenceFinalizationDirectBindingAndHidesToolCallsProjection() throws {
        let assistantID = UUID()
        let rawMsg = DesktopMessage(
            id: assistantID,
            role: .assistant,
            text: blueprintFence,
            state: .complete,
            parts: [.text(blueprintFence)]
        )
        let finalized = DesktopGenUIWave2Runtime.finalizeAssistantGenUIFences(
            in: rawMsg,
            succeeded: true,
            enabled: true
        )
        XCTAssertFalse(finalized.text.contains("```genui"))
        let blocks = finalized.orderedDisplayBlocks(streaming: false)
        XCTAssertTrue(blocks.contains(where: {
            if case .genUiSurface = $0 { return true }
            return false
        }))
        XCTAssertNotNil(finalized.canonicalJSON)

        // Direct-binding on Mac: calendar + todo + search (with compare cue) bind; weather does NOT bind on Mac
        let arbiter = GenUiTurnArbiter(
            owner: GenUiTurnOwnerKey(conversationId: "c1", branchNodeId: "main", triggeringUserMessageId: "u1"),
            initialCheckpoint: nil
        )
        let calJSON = #"{"ok":true,"events":[{"event_id":"ev1","title":"评审会","start_at":"2026-12-14T10:00:00+08:00","end_at":"2026-12-14T11:00:00+08:00","all_day":false}]}"#
        let calParts = DesktopGenUIWave2Runtime.attachDirectBoundSurfaceIfEligible(
            toolName: "plugin__apple_schedule__list_events",
            rawStructuredJSON: calJSON,
            userPrompt: "看我明天日程",
            existingParts: [UIMessagePart.Text(text: calJSON, metadata: nil)],
            toolCallID: "call-cal-1",
            sourceMessageID: assistantID.uuidString,
            enabled: true,
            arbiter: arbiter
        )
        let calText = try XCTUnwrap(calParts.first as? UIMessagePart.Text)
        let calSurfaceRaw = try XCTUnwrap(IosToolOutputJsonBridge.shared.metadataRawJson(part: calText, key: GenUINativeSurface.metadataKey))
        XCTAssertNotNil(GenUINativeSurface.decodeValidated(from: calSurfaceRaw))

        // Competing render_native_ui in same turn receives already_handled
        let renderResult = DesktopGenUIWave2Runtime.executeRenderNativeUITool(
            arguments: #"{"fallback":"重复卡","nodes":[{"id":"root","type":"Card","children":["t"]},{"id":"t","type":"Text","text":"hi"}],"data":{}}"#,
            toolCallID: "call-render-1",
            sourceMessageID: assistantID.uuidString,
            enabled: true,
            arbiter: arbiter
        )
        guard case .failed(let reason) = renderResult else { return XCTFail("Duplicate card must not report success") }
        XCTAssertTrue(reason.contains("already_handled"))

        // Search structured hits preserve existing image metadata
        let searchStructured = try XCTUnwrap(DesktopGenUIWave2Runtime.searchStructuredJSON(
            query: "耳机",
            hits: [
                DesktopSearchHit(title: "Sony XM6", url: "https://example.com/1", snippet: "评测", images: []),
                DesktopSearchHit(title: "Bose Ultra", url: "https://example.org/2", snippet: "对比", images: [])
            ]
        ))
        let searchPart = IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: UIMessagePart.Text(text: "搜索摘要", metadata: nil),
            updates: ["app.amber.media.images": #"[{"url":"https://img.example/a.jpg"}]"#]
        )
        let searchBound = DesktopGenUIWave2Runtime.attachDirectBoundSurfaceIfEligible(
            toolName: "search_web",
            rawStructuredJSON: searchStructured,
            userPrompt: "帮我对比筛选降噪耳机来源",
            existingParts: [searchPart],
            toolCallID: "call-search-1",
            sourceMessageID: assistantID.uuidString,
            enabled: true,
            arbiter: nil
        )
        let boundSearchText = try XCTUnwrap(searchBound.first as? UIMessagePart.Text)
        XCTAssertNotNil(IosToolOutputJsonBridge.shared.metadataRawJson(part: boundSearchText, key: GenUINativeSurface.metadataKey))
        XCTAssertNotNil(IosToolOutputJsonBridge.shared.metadataString(part: boundSearchText, key: "app.amber.media.images"))

        // Tool-bound surface remains visible even when hidesToolCalls is true
        let toolCall = DesktopToolCall(
            id: "call-cal-1",
            name: "plugin__apple_schedule__list_events",
            output: "日程摘要",
            genUiSurfaceJSON: calSurfaceRaw
        )
        let toolOnlyMsg = DesktopMessage(
            id: assistantID,
            role: .assistant,
            text: "",
            state: .complete,
            tools: [toolCall],
            parts: [.tool(toolCall)]
        )
        let projectedRows = DesktopTranscriptTurnGrouping.projectRows(messages: [toolOnlyMsg], hidesToolCalls: true)
        XCTAssertEqual(projectedRows.count, 1)
        let hiddenModeBlocks = projectedRows[0].element.orderedDisplayBlocks(streaming: false)
        XCTAssertTrue(hiddenModeBlocks.contains(where: {
            if case .genUiSurface(_, _, let callID) = $0 { return callID == "call-cal-1" }
            return false
        }))
    }

    func testReceiptRoundTripAndBranchMismatchDoesNotLockCard() throws {
        let convID = UUID().uuidString.lowercased()
        let assistantID = UUID().uuidString.lowercased()
        let userID = UUID()
        let receipt = GenUINativeEventReceipt(
            eventId: "e7",
            surfaceId: "s2",
            revision: 1,
            sourceMessageId: assistantID,
            action: "submit",
            values: ["room": .int(500)],
            derived: ["total": .int(1980)]
        )
        let eventJSON = try XCTUnwrap(receipt.toJSONString())
        let userMsg = try DesktopGenUIWave2Runtime.userMessageWithGenUiEvent(
            id: userID,
            text: "已按每晚 500 元确认预算，合计 1980 元。",
            eventJSON: eventJSON
        )
        let extracted = DesktopGenUIWave2Runtime.extractEventReceipts(from: userMsg)
        XCTAssertEqual(extracted, [receipt])

        let store = IOSIntelligentUIStateStore(fileURL: nil)
        let host = GenUINativeHost(stateStore: store) { _, _, _, _ in .saved }
        let source = GenUINativeSource(
            conversationID: convID,
            branchNodeID: "main",
            messageID: assistantID,
            surfaceID: "s2",
            revision: 1
        )
        // Active branch containing source -> user receipt locks card
        host.refreshReceipts(
            conversationID: convID,
            activeBranchMessages: [
                .init(messageID: assistantID, roleIsUser: false, branchNodeID: "main", eventReceipts: []),
                .init(messageID: userID.uuidString, roleIsUser: true, branchNodeID: "main", eventReceipts: extracted)
            ]
        )
        XCTAssertTrue(host.isSubmitted(source: source))

        // Cloned/regenerated branch with a different assistant message ID must NOT mis-lock the card
        let regeneratedID = UUID().uuidString.lowercased()
        let regeneratedSource = GenUINativeSource(
            conversationID: convID,
            branchNodeID: "main",
            messageID: regeneratedID,
            surfaceID: "s2",
            revision: 1
        )
        host.refreshReceipts(
            conversationID: convID,
            activeBranchMessages: [
                .init(messageID: regeneratedID, roleIsUser: false, branchNodeID: "main", eventReceipts: []),
                .init(messageID: userID.uuidString, roleIsUser: true, branchNodeID: "main", eventReceipts: extracted)
            ]
        )
        XCTAssertFalse(host.isSubmitted(source: regeneratedSource))
        XCTAssertFalse(host.isSubmitted(source: source))
    }
}

extension DesktopGenerativeUIWave2Tests {
    func testNativeRunPolicyKeepsIndependentFlagsAndRespectsTurnOwner() {
        let comparison = [DesktopMessage(role: .user, text: "请比较两个住宿方案并让我选择")]
        func policy(
            _ messages: [DesktopMessage] = comparison,
            enabled: Bool = true,
            semantic: Bool = true,
            binding: Bool = true,
            competing: Bool = false
        ) -> DesktopGenUIRunPolicy {
            DesktopGenerativeUiRequestPolicy.nativeRunPolicy(
                messages: messages,
                enabled: enabled,
                enableSemanticGeneration: semantic,
                enableToolDirectBinding: binding,
                hasCompetingPrimarySurface: competing
            )
        }

        XCTAssertEqual(policy(semantic: false), .init(semanticGeneration: false, toolDirectBinding: true))
        XCTAssertEqual(policy(binding: false), .init(semanticGeneration: true, toolDirectBinding: false))
        XCTAssertEqual(policy(enabled: false), .disabled)
        XCTAssertEqual(policy(competing: true), .disabled)
        XCTAssertEqual(policy([DesktopMessage(role: .user, text: "你好")]), .disabled)
        XCTAssertEqual(policy([DesktopMessage(role: .user, text: "只用文字比较这两个住宿方案")]), .disabled)
    }

    func testUnsolicitedFenceKeepsReadableFallbackWithoutGeneratingSurface() {
        let message = DesktopMessage(role: .assistant, text: blueprintFence)
        let resolved = DesktopGenUIWave2Runtime.finalizeAssistantGenUIFences(
            in: message,
            succeeded: true,
            enabled: false
        )
        XCTAssertFalse(resolved.text.contains("```genui"))
        XCTAssertTrue(resolved.text.contains("住两晚，每晚 420 元"))
        XCTAssertTrue(resolved.parts.allSatisfy { $0.genUiSurfaceJSON == nil })
    }
}
