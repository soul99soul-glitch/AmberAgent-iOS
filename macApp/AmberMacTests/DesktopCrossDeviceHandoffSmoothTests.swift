import Foundation
@preconcurrency import GatewayCore
import XCTest
@testable import AmberMac

@MainActor
final class DesktopCrossDeviceHandoffSmoothTests: XCTestCase {

    private final class CapturingTextProvider: DesktopTextProvider {
        struct StartCall {
            let messages: [DesktopMessage]
            let toolsEnabled: Bool
            let subagentsEnabled: Bool
            let hasRelayTool: Bool
            let roundtripId: String?
        }

        enum Outcome {
            case complete(String)
            case failed(String)
            case cancelled
        }

        var calls: [StartCall] = []
        var replyText = "刚才我们在手机上把接口字段都对齐了，接下来我可以直接帮你核对 Mac 端的实现，现在要开始吗？"
        var nextOutcome: Outcome? = nil
        var deferCompletion = false
        var activeGenerations: [DesktopGeneration] = []

        func userMessage(id: UUID, text: String, attachments: [DesktopMessageAttachment]) throws -> DesktopMessage {
            DesktopMessage(id: id, role: .user, text: text)
        }

        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID
        ) throws -> DesktopGeneration {
            calls.append(StartCall(messages: messages, toolsEnabled: false, subagentsEnabled: false, hasRelayTool: false, roundtripId: nil))
            let gen = DesktopGeneration()
            activeGenerations.append(gen)
            if deferCompletion { return gen }
            let outcome = nextOutcome ?? .complete(replyText)
            Task { @MainActor in
                switch outcome {
                case .complete(let text):
                    gen.yield(.snapshot(text: text, reasoning: ""))
                    gen.yield(.complete)
                case .failed(let message):
                    gen.yield(.failed(message))
                case .cancelled:
                    gen.yield(.cancelled)
                }
            }
            return gen
        }

        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID,
            context: DesktopRunContext
        ) throws -> DesktopGeneration {
            calls.append(StartCall(
                messages: messages,
                toolsEnabled: context.toolsEnabled,
                subagentsEnabled: context.subagentsEnabled,
                hasRelayTool: context.executeRelayTool != nil,
                roundtripId: context.roundtripId
            ))
            let gen = DesktopGeneration()
            activeGenerations.append(gen)
            if deferCompletion { return gen }
            let outcome = nextOutcome ?? .complete(replyText)
            Task { @MainActor in
                switch outcome {
                case .complete(let text):
                    gen.yield(.snapshot(text: text, reasoning: ""))
                    gen.yield(.complete)
                case .failed(let message):
                    gen.yield(.failed(message))
                case .cancelled:
                    gen.yield(.cancelled)
                }
            }
            return gen
        }
    }

    private final class MemoryTokens: DesktopCloudTokenStore, @unchecked Sendable {
        var values: [String: String] = [:]
        func load(key: String) -> String? { values[key] }
        @discardableResult func store(key: String, value: String) -> Bool { values[key] = value; return true }
        @discardableResult func delete(key: String) -> Bool { values.removeValue(forKey: key) != nil }
    }

    private func makeWorkspace(
        defaults: UserDefaults,
        initialConversations: [DesktopConversation],
        provider: CapturingTextProvider
    ) -> (DesktopWorkspace, DesktopSettings, DesktopCloudSelfStore) {
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        if var config = settings.selectedProvider ?? settings.providers.first {
            config.modelID = "test-model"
            try? settings.saveProvider(config, apiKey: "test-key")
            settings.selectedProviderID = config.id
        }
        let storage = DesktopMemoryConversationStorage(initialConversations)
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: storage,
            provider: provider,
            initialConversations: initialConversations
        )
        let tokens = MemoryTokens()
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: tokens
        )
        workspace.cloudSelf = store
        return (workspace, settings, store)
    }

    // MARK: - 1. Request messages injects continuity even when history has no `.user` message

    func testRequestMessagesInjectsContinuityWithoutUserMessage() throws {
        let suite = "amber.smooth.no-user.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let conv = DesktopConversation(title: "空对话", messages: [])
        let provider = CapturingTextProvider()
        let (workspace, settings, _) = makeWorkspace(defaults: defaults, initialConversations: [conv], provider: provider)
        let config = try XCTUnwrap(settings.selectedProvider)

        let record = DesktopContinuityContextRecord(
            continuityId: "handoff:h-no-user",
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone 18 Pro",
            sourcePlatform: "ios",
            mode: "explicit_handoff",
            title: "跨端接力",
            summary: "手机上聊完了目录结构",
            pendingTask: "确认下一步",
            continuity: nil,
            recentMessages: [],
            localAttachments: [],
            acceptedAtMs: 1_000,
            autoGreeted: false
        )
        let block = DesktopContinuityPromptBuilder.renderContextBlock(record: record)
        let prepared = try workspace.requestMessages(
            [],
            conversationID: conv.id,
            configuration: config,
            continuityContext: block
        )
        XCTAssertTrue(
            prepared.contains(where: { $0.text.contains("<cross-device-continuity>") && $0.text.contains("iPhone 18 Pro") }),
            "continuityContext must still be injected when no .user message exists yet"
        )
    }

    // MARK: - 2. Automatic handoff ingestion -> stays in current conversation + tool-free auto-greet once + persistent continuity

    func testSSEHandoffAutoEntersCurrentConversationAndAutoGreetsOnceWithoutTools() async throws {
        let suite = "amber.smooth.autogreet.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let existingConv = DesktopConversation(
            title: "主对话",
            messages: [DesktopMessage(role: .user, text: "早安")]
        )
        let provider = CapturingTextProvider()
        let (workspace, _, store) = makeWorkspace(defaults: defaults, initialConversations: [existingConv], provider: provider)
        workspace.agentTasks.toolsEnabled = true
        workspace.agentTasks.subagentsEnabled = true

        store.activeIncomingHandoffAutoAcceptor = { [weak workspace] handoff in
            guard let workspace else { return false }
            return await workspace.continueFromHandoffInCurrentConversation(handoff, autoGreet: true, switchToChatSurface: false) != nil
        }

        let payloadJSON = """
        {
          "type": "handoff.created",
          "payload": {
            "id": "hoff-auto-1",
            "kind": "continue",
            "sourceDeviceId": "xiaomi-1",
            "sourceDeviceName": "小米 15",
            "sourcePlatform": "android",
            "sourceConversationId": "android-conv-1",
            "title": "接口联调",
            "summary": "刚在小米上确认了字段名",
            "pendingTask": "继续排查 Mac 端",
            "messages": [{"role":"user","text":"帮我核对字段"}],
            "createdAtMs": 5000,
            "expiresAtMs": 9999999999000
          }
        }
        """
        await store.handleSSEFrame(.init(id: "e1", event: "handoff.created", data: payloadJSON))
        // Allow async streaming completion to settle
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertEqual(workspace.conversations.count, 1, "Must NOT create a second conversation")
        XCTAssertEqual(workspace.selectedID, existingConv.id)
        let updated = try XCTUnwrap(workspace.conversations.first)

        // No synthetic user message persisted
        XCTAssertEqual(updated.messages.filter { $0.role == .user }.count, 1, "Must NOT insert any synthetic user bubble")
        // One-line source marker persisted
        let marker = try XCTUnwrap(updated.messages.first(where: { $0.crossDeviceCard?.cardId == "handoff:continued:hoff-auto-1" })?.crossDeviceCard)
        XCTAssertEqual(marker.kind, .handoff)
        XCTAssertEqual(marker.status, .done)
        XCTAssertEqual(marker.payload.direction, "in")
        // Auto-greet ran once, with tools disabled, and carried <cross-device-continuity> + transient trigger
        XCTAssertEqual(provider.calls.count, 1)
        let greetCall = try XCTUnwrap(provider.calls.first)
        XCTAssertFalse(greetCall.toolsEnabled, "Auto-greet round must disable tools")
        XCTAssertFalse(greetCall.subagentsEnabled)
        XCTAssertFalse(greetCall.hasRelayTool)
        XCTAssertTrue(greetCall.messages.contains(where: { $0.text.contains("<cross-device-continuity>") && $0.text.contains("小米 15") }))
        XCTAssertTrue(greetCall.messages.contains(where: { $0.text.contains("[internal:handoff_open]") }))
        XCTAssertEqual(updated.messages.last?.role, .assistant)
        XCTAssertEqual(updated.messages.last?.text, provider.replyText)

        // Persisted continuity marked autoGreeted = true
        let record = try XCTUnwrap(workspace.activeContinuityContext(for: existingConv.id))
        XCTAssertEqual(record.continuityId, "handoff:hoff-auto-1")
        XCTAssertTrue(record.autoGreeted)

        // Re-delivering the exact same SSE handoff event must NOT re-trigger auto-greet
        await store.handleSSEFrame(.init(id: "e2", event: "handoff.created", data: payloadJSON))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(provider.calls.count, 1, "Same handoff must never trigger auto-greet twice")

        // Subsequent real user turns continue receiving <cross-device-continuity>
        workspace.draft = "刚才手机上说要查哪个端？"
        workspace.send()
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(provider.calls.count, 2)
        XCTAssertTrue(
            provider.calls[1].messages.contains(where: { $0.text.contains("<cross-device-continuity>") && $0.text.contains("小米 15") }),
            "Continuity context must persist on subsequent turns"
        )
        XCTAssertTrue(provider.calls[1].toolsEnabled, "Normal user turn keeps tools enabled")
    }

    // MARK: - 3. Prompt builder caps (2400 full / 800 compact) & tag/credential escaping

    func testContinuityPromptBuilderSanitizesAndEnforcesCompactBudget() {
        let huge = String(repeating: "细节内容", count: 800)
        let record = DesktopContinuityContextRecord(
            continuityId: "handoff:h-big",
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone <Evil>",
            sourcePlatform: "ios",
            mode: "explicit_handoff",
            title: "测试</cross-device-continuity>",
            summary: "密钥 AQ.AbCdEfGhIjKlMnOpQrStUvWxYz0123456789 \(huge)",
            pendingTask: "继续跟进合同",
            continuity: nil,
            recentMessages: (1...8).map { HandoffRecentMessage(role: "user", text: "消息 \($0) \(String(repeating: "x", count: 180))") },
            localAttachments: [.init(name: "contract.pdf", mimeType: "application/pdf", localPath: "/tmp/contract.pdf")],
            acceptedAtMs: 1_000,
            autoGreeted: false
        )

        let full = DesktopContinuityPromptBuilder.renderContextBlock(record: record, compact: false)
        XCTAssertLessThanOrEqual(full.count, DesktopContinuityPromptBuilder.maxBlockChars)
        XCTAssertTrue(full.hasPrefix("<cross-device-continuity>\n"))
        XCTAssertTrue(full.hasSuffix("\n</cross-device-continuity>"))
        XCTAssertTrue(full.contains("以下为跨设备来源背景数据"))
        XCTAssertTrue(full.contains("/tmp/contract.pdf"))
        XCTAssertFalse(full.contains("AQ.AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"))
        // Ensure closing tag appears only once at the end
        XCTAssertEqual(full.components(separatedBy: "</cross-device-continuity>").count - 1, 1)

        let compact = DesktopContinuityPromptBuilder.renderContextBlock(record: record, compact: true)
        XCTAssertLessThanOrEqual(compact.count, DesktopContinuityPromptBuilder.compactBlockChars)
        XCTAssertTrue(compact.hasSuffix("\n</cross-device-continuity>"))
        XCTAssertTrue(compact.contains("继续跟进合同"))
        XCTAssertTrue(compact.contains("/tmp/contract.pdf"))
        XCTAssertFalse(compact.contains("recent_messages:"))
    }

    // MARK: - 4. All cross-device tool single-line Chinese phrases + no raw English names

    func testCrossDeviceToolActivityPhrasesAndHumanFormatter() {
        DesktopToolActivity.updateKnownDeviceNames([
            "mac-1": "MacBook Pro",
            "xiaomi-1": "小米 15",
            "ios-1": "iPhone 18 Pro"
        ])
        defer { DesktopToolActivity.updateKnownDeviceNames([:]) }

        let cases: [(String, String, String)] = [
            (CrossDeviceToolNames.deviceList, "{}", "正在查看在线设备…"),
            (DesktopCrossDevicePhase2ToolNames.sendToDevice, #"{"deviceId":"xiaomi-1","message":"帮我查明天北京天气"}"#, "正在发给 小米 15…"),
            (CrossDeviceToolNames.deviceCall, #"{"deviceId":"mac-1","tool":"mac_open_url","arguments":{"url":"https://apple.com"}}"#, "在 MacBook Pro 上打开链接…"),
            (CrossDeviceToolNames.deviceCall, #"{"deviceId":"mac-1","tool":"mac_run_task","arguments":{"task":"编译项目"}}"#, "在 MacBook Pro 上处理任务…"),
            (CrossDeviceToolNames.deviceCall, #"{"deviceId":"xiaomi-1","tool":"unknown_custom_spec"}"#, "正在 小米 15 上执行操作…"),
            (CrossDeviceToolNames.delegateTo, #"{"target":"cloud","task":"查日志"}"#, "交给云端处理中…"),
            (CrossDeviceToolNames.deviceScreenSnapshot, #"{"deviceId":"xiaomi-1"}"#, "正在看 小米 15 的屏幕…"),
            (CrossDeviceToolNames.deviceScreenSnapshot, "{}", "正在查看虚拟屏…"),
            (DesktopCrossDevicePhase2ToolNames.deviceScreenRecord, #"{"deviceId":"ios-1","seconds":8}"#, "正在录制 iPhone 18 Pro 的屏幕…"),
            (CrossDeviceToolNames.deviceSendFile, #"{"deviceId":"ios-1","path":"/tmp/report.pdf"}"#, "正在把文件发给 iPhone 18 Pro…"),
            // Legacy read-only display compatibility for historical transcript bubbles
            (CrossDeviceToolNames.handoffToDevice, #"{"deviceId":"ios-1","kind":"continue"}"#, "正在接力到 iPhone 18 Pro…"),
            (CrossDeviceToolNames.handoffToDevice, #"{"deviceId":"ios-1","kind":"return_result"}"#, "正在把结果带回 iPhone 18 Pro…"),
        ]
        for (name, input, expected) in cases {
            let act = DesktopToolActivity(DesktopToolCall(id: "t", name: name, input: input, status: .running))
            XCTAssertEqual(act.title, expected, "Mismatch for \(name)")
            XCTAssertFalse(act.summary.contains(name), "Must never expose raw English tool name \(name)")
        }

        // Human formatter hides raw tool names & JSON in approval / detail / notification for send_to_device
        let approval = DesktopToolApproval(
            id: "a1",
            name: DesktopCrossDevicePhase2ToolNames.sendToDevice,
            arguments: #"{"deviceId":"xiaomi-1","message":"帮我查明天北京天气"}"#,
            reason: DesktopCrossDevicePhase2ToolNames.egressApprovalReason(
                for: DesktopCrossDevicePhase2ToolNames.sendToDevice,
                arguments: #"{"deviceId":"xiaomi-1","message":"帮我查明天北京天气"}"#,
                targetDeviceName: "小米 15"
            )
        )
        let title = DesktopToolHumanDetailFormatter.humanTitle(for: approval.name, arguments: approval.arguments)
        XCTAssertFalse(title.contains("send_to_device"))
        let details = DesktopToolHumanDetailFormatter.humanDetailItems(for: approval.name, arguments: approval.arguments)
        XCTAssertTrue(details.contains(where: { $0.label == "目标设备" && $0.value == "小米 15" }))
        XCTAssertTrue(details.contains(where: { $0.label == "消息内容" && $0.value == "帮我查明天北京天气" }))
        XCTAssertFalse(details.contains(where: { $0.value.contains("{") }))

        let notifBody = DesktopNotificationAction.approvalBody(approval)
        XCTAssertFalse(notifBody.contains("send_to_device"))
        XCTAssertFalse(notifBody.contains("{"))
        XCTAssertTrue(notifBody.contains("小米 15"))
    }

    // MARK: - 5. Full autonomous auto-approval for 6 converged paired cross-device tools

    func testFullAutonomousAutoApproves7PairedCrossDeviceToolsOnly() {
        let paired: Set<String> = ["ios-1", "mac-1", "xiaomi-1"]
        let validSamples: [(String, String, String?, String?)] = [
            (DesktopCrossDevicePhase2ToolNames.sendToDevice, #"{"deviceId":"xiaomi-1","message":"查一下明天天气"}"#, "xiaomi-1", nil),
            (CrossDeviceToolNames.deviceCall, #"{"deviceId":"mac-1","tool":"mac_run_task"}"#, "mac-1", nil),
            (CrossDeviceToolNames.deviceScreenSnapshot, #"{"deviceId":"xiaomi-1"}"#, nil, nil),
            (DesktopCrossDevicePhase2ToolNames.deviceScreenRecord, #"{"deviceId":"ios-1","seconds":5}"#, nil, nil),
            (CrossDeviceToolNames.deviceSendFile, #"{"deviceId":"ios-1","path":"/tmp/a.pdf"}"#, nil, nil),
            (CrossDeviceToolNames.delegateTo, #"{"target":"cloud","task":"总结"}"#, "cloud-gw", nil),
        ]

        // Full autonomous interactive -> ALL 6 converged tools auto-approved for paired targets
        for (name, args, targetId, targetConv) in validSamples {
            XCTAssertTrue(
                DesktopToolRegistry.shouldAutoApproveCrossDeviceTool(
                    name: name,
                    arguments: args,
                    isFullAutonomousInteractive: true,
                    pairedDeviceIDs: paired,
                    resolvedTargetDeviceId: targetId,
                    resolvedTargetConversationId: targetConv
                ),
                "\(name) must auto-approve in full autonomous mode for paired target"
            )
            // Cautious / Standard / Unattended (`isFullAutonomousInteractive == false`) -> NONE auto-approved
            XCTAssertFalse(
                DesktopToolRegistry.shouldAutoApproveCrossDeviceTool(
                    name: name,
                    arguments: args,
                    isFullAutonomousInteractive: false,
                    pairedDeviceIDs: paired,
                    resolvedTargetDeviceId: targetId,
                    resolvedTargetConversationId: targetConv
                ),
                "\(name) must stay approval-gated outside full autonomous mode"
            )
        }

        // Single-paired device omitted deviceId resolved via resolvedTargetDeviceId -> auto-approved
        XCTAssertTrue(DesktopToolRegistry.shouldAutoApproveCrossDeviceTool(
            name: DesktopCrossDevicePhase2ToolNames.sendToDevice,
            arguments: #"{"message":"你好"}"#,
            isFullAutonomousInteractive: true,
            pairedDeviceIDs: paired,
            resolvedTargetDeviceId: "xiaomi-1"
        ))
        // Unresolved or unpaired target device -> NOT auto-approved
        XCTAssertFalse(DesktopToolRegistry.shouldAutoApproveCrossDeviceTool(
            name: DesktopCrossDevicePhase2ToolNames.sendToDevice,
            arguments: #"{"deviceId":"stranger-999","message":"你好"}"#,
            isFullAutonomousInteractive: true,
            pairedDeviceIDs: paired,
            resolvedTargetDeviceId: "stranger-999"
        ))
        XCTAssertFalse(DesktopToolRegistry.shouldAutoApproveCrossDeviceTool(
            name: CrossDeviceToolNames.delegateTo,
            arguments: #"{"target":"mac","task":"总结"}"#,
            isFullAutonomousInteractive: true,
            pairedDeviceIDs: paired
        ))
        XCTAssertFalse(
            DesktopToolRegistry.shouldAutoApproveCrossDeviceTool(
                name: CrossDeviceToolNames.deviceCall,
                arguments: #"{"deviceId":"stranger-999","tool":"mac_run_task"}"#,
                isFullAutonomousInteractive: true,
                pairedDeviceIDs: paired,
                resolvedTargetDeviceId: "stranger-999"
            )
        )
    }

    // MARK: - 6. Remote human-readable device_call result writes back as attributed normal assistant message

    func testAsyncDeviceCallReceiptWritesAttributedAssistantMessageToOriginalConversation() async throws {
        let suite = "amber.smooth.devicecall.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let convA = DesktopConversation(title: "对话 A", messages: [DesktopMessage(role: .user, text: "帮我在小米上跑个任务")])
        let convB = DesktopConversation(title: "对话 B", messages: [DesktopMessage(role: .user, text: "别的聊天")])
        let provider = CapturingTextProvider()
        let (workspace, _, store) = makeWorkspace(defaults: defaults, initialConversations: [convA, convB], provider: provider)
        workspace.select(convB.id) // User switched away to conv B

        store.activeRemoteAssistantMessageInserter = { [weak workspace] resultID, sourceLabel, text, images, conversationId in
            await workspace?.persistRemoteAssistantReply(
                resultID: resultID,
                sourceLabel: sourceLabel,
                text: text,
                images: images,
                conversationIdHex: conversationId
            ) ?? false
        }

        let owner = CrossDevicePendingCall(
            conversationId: convA.id.uuidString.lowercased(),
            deviceId: "xiaomi-1",
            deviceName: "小米 15",
            tool: "mac_run_task"
        )
        let receipt = CrossDeviceInboxCallReceipt(
            callId: "call-async-1",
            status: "completed",
            result: .object(["detailText": .string("已经在小米上完成了检查，共发现 2 处异常。")]),
            createdAtMs: 2_000
        )

        let inserted = await store.insertDeviceCallReceipt(receipt, owner: owner, now: 2_000)
        XCTAssertTrue(inserted)

        let updatedA = try XCTUnwrap(workspace.conversations.first(where: { $0.id == convA.id }))
        let updatedB = try XCTUnwrap(workspace.conversations.first(where: { $0.id == convB.id }))
        XCTAssertEqual(updatedB.messages.count, 1, "Must NOT pollute currently viewed conversation B")
        let reply = try XCTUnwrap(updatedA.messages.last)
        XCTAssertNil(reply.crossDeviceCard, "Must write a normal assistant message instead of a result card")
        XCTAssertEqual(reply.role, .assistant)
        XCTAssertEqual(reply.remoteSourceLabel, "小米 15")
        XCTAssertEqual(reply.text, "已经在小米上完成了检查，共发现 2 处异常。")
    }

    // MARK: - 7. Polling fallback auto-accepts handoffs without manual refresh & new handoff replaces old continuity

    func testRefreshIncomingHandoffsPollingFallbackAutoAcceptsAndNewHandoffReplacesContinuity() async throws {
        let suite = "amber.smooth.replace.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let conv = DesktopConversation(title: "主对话", messages: [DesktopMessage(role: .user, text: "先聊着")])
        let provider = CapturingTextProvider()
        let (workspace, _, _) = makeWorkspace(defaults: defaults, initialConversations: [conv], provider: provider)

        let first = DesktopUnifiedHandoffItem(
            id: "hoff-1",
            kind: "continue",
            sourceConversationId: "ios-conv-1",
            title: "话题 A",
            summary: "来自 iPhone 的话题 A",
            messages: [CrossDeviceHandoffMessage(role: "user", text: "手机聊 A")],
            pendingTask: "继续 A",
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone 18 Pro",
            sourcePlatform: "ios",
            createdAtMs: 1_000,
            expiresAtMs: 9_999_999_999_000
        )
        let second = DesktopUnifiedHandoffItem(
            id: "hoff-2",
            kind: "continue",
            sourceConversationId: "android-conv-2",
            title: "话题 B",
            summary: "来自小米的话题 B",
            messages: [CrossDeviceHandoffMessage(role: "user", text: "小米聊 B")],
            pendingTask: "继续 B",
            sourceDeviceId: "xiaomi-1",
            sourceDeviceName: "小米 15",
            sourcePlatform: "android",
            createdAtMs: 2_000,
            expiresAtMs: 9_999_999_999_000
        )

        let id1 = await workspace.continueFromHandoffInCurrentConversation(first, autoGreet: true)
        XCTAssertEqual(id1, conv.id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(provider.calls.count, 1)

        // Second handoff replaces activeContinuity in the same conversation and triggers its own opener once
        let id2 = await workspace.continueFromHandoffInCurrentConversation(second, autoGreet: true)
        XCTAssertEqual(id2, conv.id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(provider.calls.count, 2)

        let active = try XCTUnwrap(workspace.activeContinuityContext(for: conv.id))
        XCTAssertEqual(active.continuityId, "handoff:hoff-2")
        XCTAssertEqual(active.sourceDeviceName, "小米 15")
        XCTAssertTrue(active.autoGreeted)
        // Second call carries only the new handoff block, never stacking two <cross-device-continuity> blocks
        let secondCall = try XCTUnwrap(provider.calls.dropFirst().first)
        let secondCallBlocks = secondCall.messages.flatMap { message in
            message.parts.isEmpty ? [message.text] : message.parts.compactMap(\.text)
        }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter {
            $0.hasPrefix("<cross-device-continuity>\n") && $0.hasSuffix("\n</cross-device-continuity>")
        }
        XCTAssertEqual(secondCallBlocks.count, 1)
        let block = try XCTUnwrap(secondCallBlocks.first)
        XCTAssertTrue(block.contains("小米 15"))
        XCTAssertFalse(block.contains("iPhone 18 Pro"))
    }

    // MARK: - 8. Unified Roundtrip: Tool Convergence & Roundtrip Tool Isolation (§2 & §4.1)

    func testRoundtripToolIsolationStripsSendToDeviceWhileKeepingLocalTools() {
        let all = DesktopToolRegistry.declarations
        XCTAssertTrue(all.contains(where: { $0.name == DesktopCrossDevicePhase2ToolNames.sendToDevice }))
        XCTAssertFalse(all.contains(where: { $0.name == CrossDeviceToolNames.relaySendToDevice }))
        XCTAssertFalse(all.contains(where: { $0.name == CrossDeviceToolNames.relayListInbox }))
        XCTAssertFalse(all.contains(where: { $0.name == CrossDeviceToolNames.relayReceiveItem }))
        XCTAssertFalse(all.contains(where: { $0.name == CrossDeviceToolNames.handoffToDevice }))

        // Normal turn keeps send_to_device
        let normalTurn = DesktopToolRegistry.filteredDeclarationsForRoundtrip(all, roundtripId: nil)
        XCTAssertTrue(normalTurn.contains(where: { $0.name == DesktopCrossDevicePhase2ToolNames.sendToDevice }))

        // Incoming roundtrip turn hard-strips send_to_device while preserving local tools
        let roundtripTurn = DesktopToolRegistry.filteredDeclarationsForRoundtrip(all, roundtripId: "rt_abc123")
        XCTAssertFalse(roundtripTurn.contains(where: { $0.name == DesktopCrossDevicePhase2ToolNames.sendToDevice }))
        XCTAssertTrue(roundtripTurn.contains(where: { $0.name == "workspace_file_read" }))
        XCTAssertTrue(roundtripTurn.contains(where: { $0.name == "search_web" }))
        XCTAssertTrue(roundtripTurn.contains(where: { $0.name == "terminal_exec" }))
        XCTAssertTrue(roundtripTurn.contains(where: { $0.name == CrossDeviceToolNames.deviceList }))
    }

    // MARK: - 9. `send_to_device`: Single-device auto-resolve, multi-device disambiguation, default no-history & includeContext=true

    private final class RoundtripStubURLProtocol: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        private nonisolated(unsafe) static var handler: ((URLRequest, Data?) -> (Int, Data))?

        static func setHandler(_ newHandler: ((URLRequest, Data?) -> (Int, Data))?) {
            lock.lock()
            handler = newHandler
            lock.unlock()
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            var bodyData = request.httpBody
            if bodyData == nil, let stream = request.httpBodyStream {
                stream.open()
                var collected = Data()
                let bufferSize = 4096
                let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
                defer { buffer.deallocate(); stream.close() }
                while stream.hasBytesAvailable {
                    let read = stream.read(buffer, maxLength: bufferSize)
                    if read > 0 { collected.append(buffer, count: read) } else { break }
                }
                bodyData = collected
            }
            Self.lock.lock()
            let current = Self.handler
            Self.lock.unlock()
            let (status, data) = current?(request, bodyData) ?? (404, Data())
            let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    func testSendToDeviceDefaultExcludesHistoryAndIncludeContextIncludesHistory() async throws {
        let suite = "amber.roundtrip.send.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let conv = DesktopConversation(
            title: "历史讨论",
            messages: [
                DesktopMessage(role: .user, text: "先聊一下架构方案"),
                DesktopMessage(role: .assistant, text: "好的，核心是端云往返闭环。"),
            ]
        )
        let provider = CapturingTextProvider()
        let (workspace, settings, _) = makeWorkspace(defaults: defaults, initialConversations: [conv], provider: provider)
        let tokens = MemoryTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test-token")
        let connection = DesktopCloudConnection(
            gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", deviceId: "mac-self"
        )
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: tokens,
            autoStartDeviceToolLoop: false
        )
        store.client = DesktopCloudClient(
            addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", token: "test-token",
            protocolClasses: [RoundtripStubURLProtocol.self]
        )
        workspace.cloudSelf = store

        var contextReads = 0
        var continuityReads = 0
        store.activeConversationRecentContextProvider = { [weak workspace] convHex, limit in
            contextReads += 1
            return await workspace?.recentCrossDeviceContextMessages(for: convHex, limit: limit) ?? []
        }
        store.activeConversationContinuityProvider = { [weak workspace] convHex, pending in
            continuityReads += 1
            guard let workspace, let id = convHex.flatMap(UUID.init(uuidString:)),
                  let c = workspace.conversations.first(where: { $0.id == id }) else { return nil }
            return workspace.buildContinuityPacket(for: c, mode: "explicit_handoff", pendingTask: pending)
        }

        var postedBodies: [[String: Any]] = []
        RoundtripStubURLProtocol.setHandler { req, body in
            if req.httpMethod == "POST", req.url?.path == "/v2/handoff",
               let body, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                postedBodies.append(obj)
                let reply: [String: Any] = [
                    "id": "hnd_\(postedBodies.count)",
                    "kind": obj["kind"] as? String ?? "continue",
                    "roundtripId": postedBodies.count == 2 ? "server-rt" : (obj["roundtripId"] as? String ?? ""),
                    "autoReturn": obj["autoReturn"] as? Bool ?? false,
                    "sourceDeviceId": "mac-self",
                    "sourceDeviceName": "Mac",
                    "sourcePlatform": "macos",
                    "targetDeviceId": obj["targetDeviceId"] as? String ?? "",
                    "summary": obj["summary"] as? String ?? "",
                    "createdAtMs": 1_000,
                    "expiresAtMs": 9_999_999_999_000
                ]
                return (201, try! JSONSerialization.data(withJSONObject: reply))
            }
            return (404, Data())
        }
        defer { RoundtripStubURLProtocol.setHandler(nil) }

        let convHex = conv.id.uuidString.lowercased()

        // 1) Multiple paired devices with omitted deviceId -> returns friendly device list with zero cloud POSTs
        store.pairedDevicesCapabilities = [
            .init(deviceId: "mac-self", deviceName: "My Mac", platform: "macos", protocol: "v2", appVersion: "2.9.0", tools: [], consent: [:], live: true, updatedAtMs: 1_000),
            .init(deviceId: "xiaomi-1", deviceName: "小米 15", platform: "android", protocol: "v2", appVersion: "2.9.0", tools: [], consent: [:], live: true, updatedAtMs: 2_000),
            .init(deviceId: "ios-1", deviceName: "iPhone 18 Pro", platform: "ios", protocol: "v2", appVersion: "2.9.0", tools: [], consent: [:], live: false, updatedAtMs: 1_500),
        ]
        let multiOut = await store.executeRelayAgentTool(
            name: DesktopCrossDevicePhase2ToolNames.sendToDevice,
            argumentsJSON: #"{"message":"帮我查明天天气"}"#,
            conversationId: convHex
        )
        let multiObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(multiOut.utf8)) as? [String: Any])
        XCTAssertEqual(multiObj["ok"] as? Bool, false)
        XCTAssertEqual(multiObj["error"] as? String, "target_required")
        let devices = try XCTUnwrap(multiObj["devices"] as? [[String: Any]])
        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(postedBodies.count, 0)

        // 2) Single paired device (even if offline/background `live == false`) auto-resolves & sends ONLY message by default
        store.pairedDevicesCapabilities = [
            .init(deviceId: "mac-self", deviceName: "My Mac", platform: "macos", protocol: "v2", appVersion: "2.9.0", tools: [], consent: [:], live: true, updatedAtMs: 1_000),
            .init(deviceId: "xiaomi-1", deviceName: "小米 15", platform: "android", protocol: "v2", appVersion: "2.9.0", tools: [], consent: [:], live: false, updatedAtMs: 2_000),
        ]
        let defaultArgs = #"{"message":"帮我查一下明天北京天气"}"#
        let grant1 = try XCTUnwrap(CrossDeviceEgressAuthorization(
            name: DesktopCrossDevicePhase2ToolNames.sendToDevice,
            arguments: defaultArgs,
            conversationId: convHex,
            target: "xiaomi-1",
            pairingDeviceId: "mac-self"
        ))
        let out1 = await store.executeRelayAgentTool(
            name: DesktopCrossDevicePhase2ToolNames.sendToDevice,
            argumentsJSON: defaultArgs,
            conversationId: convHex,
            egressAuthorization: grant1
        )
        let obj1 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out1.utf8)) as? [String: Any])
        XCTAssertEqual(obj1["ok"] as? Bool, true)
        XCTAssertEqual(obj1["targetDeviceId"] as? String, "xiaomi-1")
        XCTAssertEqual(obj1["targetDeviceName"] as? String, "小米 15")
        XCTAssertEqual(obj1["awaitingReply"] as? Bool, true)
        let rt1 = try XCTUnwrap(obj1["roundtripId"] as? String)
        XCTAssertTrue(rt1.hasPrefix("rt_"))
        XCTAssertEqual(contextReads, 0, "Default send_to_device must NOT read conversation history")
        XCTAssertEqual(continuityReads, 0, "Default send_to_device must NOT build continuity packet")
        XCTAssertEqual(postedBodies.count, 1)
        let body1 = postedBodies[0]
        XCTAssertEqual(body1["kind"] as? String, "continue")
        XCTAssertEqual(body1["autoReturn"] as? Bool, true)
        XCTAssertEqual(body1["roundtripId"] as? String, rt1)
        XCTAssertEqual(body1["targetDeviceId"] as? String, "xiaomi-1")
        XCTAssertEqual(body1["sourceConversationId"] as? String, convHex)
        XCTAssertNil(body1["continuity"])
        let msgs1 = try XCTUnwrap(body1["messages"] as? [[String: Any]])
        XCTAssertEqual(msgs1.count, 1)
        XCTAssertEqual(msgs1[0]["role"] as? String, "user")
        XCTAssertEqual(msgs1[0]["text"] as? String, "帮我查一下明天北京天气")

        // 3) includeContext=true attaches concise recent history + continuity while keeping explicit message last
        let ctxArgs = #"{"deviceId":"xiaomi-1","message":"把刚才这段讨论接着梳理","includeContext":true}"#
        let grant2 = try XCTUnwrap(CrossDeviceEgressAuthorization(
            name: DesktopCrossDevicePhase2ToolNames.sendToDevice,
            arguments: ctxArgs,
            conversationId: convHex,
            target: "xiaomi-1",
            pairingDeviceId: "mac-self"
        ))
        let out2 = await store.executeRelayAgentTool(
            name: DesktopCrossDevicePhase2ToolNames.sendToDevice,
            argumentsJSON: ctxArgs,
            conversationId: convHex,
            egressAuthorization: grant2
        )
        let obj2 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out2.utf8)) as? [String: Any])
        XCTAssertEqual(obj2["ok"] as? Bool, true)
        XCTAssertEqual(contextReads, 1)
        XCTAssertEqual(continuityReads, 1)
        XCTAssertEqual(postedBodies.count, 2)
        let body2 = postedBodies[1]
        let originalID = try XCTUnwrap(body2["roundtripId"] as? String)
        XCTAssertEqual(obj2["roundtripId"] as? String, "server-rt")
        XCTAssertFalse(PendingDeviceReply.claim(id: originalID, conversationId: convHex, source: "xiaomi-1", defaults: defaults))
        XCTAssertTrue(PendingDeviceReply.claim(id: "server-rt", conversationId: convHex, source: "xiaomi-1", defaults: defaults))
        XCTAssertFalse(PendingDeviceReply.claim(id: "server-rt", conversationId: convHex, source: "xiaomi-1", defaults: defaults))
        XCTAssertEqual(body2["autoReturn"] as? Bool, true)
        XCTAssertNotNil(body2["continuity"])
        let msgs2 = try XCTUnwrap(body2["messages"] as? [[String: Any]])
        XCTAssertEqual(msgs2.count, 3)
        XCTAssertEqual(msgs2.last?["role"] as? String, "user")
        XCTAssertEqual(msgs2.last?["text"] as? String, "把刚才这段讨论接着梳理")

        let prior = try XCTUnwrap(defaults.data(forKey: "crossDevice.expectedReplies"))
        RoundtripStubURLProtocol.setHandler { _, _ in (500, Data()) }
        let grant = try XCTUnwrap(CrossDeviceEgressAuthorization(
            name: DesktopCrossDevicePhase2ToolNames.sendToDevice, arguments: defaultArgs,
            conversationId: convHex, target: "xiaomi-1", pairingDeviceId: "mac-self"))
        let failed = await store.executeRelayAgentTool(
            name: DesktopCrossDevicePhase2ToolNames.sendToDevice, argumentsJSON: defaultArgs,
            conversationId: convHex, egressAuthorization: grant)
        XCTAssertTrue(failed.contains("send_failed"))
        let after = try XCTUnwrap(defaults.data(forKey: "crossDevice.expectedReplies"))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: after) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: prior) as? NSDictionary)
    }

    // MARK: - 10. B-Side Roundtrip Ingestion, Tool Preservation + Isolation, Persist-Before-Ack, Auto-Return & Idempotency

    func testIncomingRoundtripIngestsKeepsLocalToolsAutoReturnsAndDeduplicates() async throws {
        let suite = "amber.roundtrip.receive.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let rtId = "rt_0123456789abcdef0123456789abcdef"
        let incomingUser = DesktopMessage.remoteIncomingUserMessage(
            roundtripId: rtId, sourceLabel: "小米 15", text: "帮我查一下明天北京天气", images: []
        )
        let conv = DesktopConversation(title: "主对话", messages: [
            DesktopMessage(role: .user, text: "你好"),
            incomingUser,
            DesktopMessage(role: .user, text: "这条是之后发送的新消息")
        ])
        let provider = CapturingTextProvider()
        provider.replyText = "北京明天晴，最高 12°C，微风。"
        let (workspace, settings, _) = makeWorkspace(defaults: defaults, initialConversations: [conv], provider: provider)
        workspace.agentTasks.toolsEnabled = true
        workspace.agentTasks.subagentsEnabled = true
        workspace.roundtripReturnRetryDelaysSeconds = [0.01, 0.01]

        let tokens = MemoryTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test-token")
        let connection = DesktopCloudConnection(
            gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", deviceId: "mac-self"
        )
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: tokens,
            autoStartDeviceToolLoop: false
        )
        store.client = DesktopCloudClient(
            addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", token: "test-token",
            protocolClasses: [RoundtripStubURLProtocol.self]
        )
        workspace.cloudSelf = store
        store.activeIncomingHandoffAutoAcceptor = { [weak workspace] handoff in
            guard let workspace else { return false }
            if handoff.isUnifiedRoundtrip {
                return await workspace.ingestCrossDeviceRoundtripMessage(handoff, switchToChatSurface: false) != nil
            }
            return await workspace.continueFromHandoffInCurrentConversation(handoff, autoGreet: true, switchToChatSurface: false) != nil
        }

        var deletedIds: [String] = []
        var postedReturns: [[String: Any]] = []
        RoundtripStubURLProtocol.setHandler { req, body in
            if req.httpMethod == "DELETE", let id = req.url?.lastPathComponent {
                deletedIds.append(id)
                let resp = try! JSONSerialization.data(withJSONObject: ["deleted": true, "id": id])
                return (200, resp)
            }
            if req.httpMethod == "POST", req.url?.path == "/v2/handoff",
               let body, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                postedReturns.append(obj)
                let reply: [String: Any] = [
                    "id": "hnd_ret_\(postedReturns.count)",
                    "kind": "return_result",
                    "roundtripId": obj["roundtripId"] as? String ?? "",
                    "autoReturn": false,
                    "sourceDeviceId": "mac-self",
                    "sourceDeviceName": "Mac",
                    "sourcePlatform": "macos",
                    "targetDeviceId": obj["targetDeviceId"] as? String ?? "",
                    "targetConversationId": obj["targetConversationId"] as? String ?? "",
                    "summary": obj["summary"] as? String ?? "",
                    "createdAtMs": 2_000,
                    "expiresAtMs": 9_999_999_999_000
                ]
                return (201, try! JSONSerialization.data(withJSONObject: reply))
            }
            return (404, Data())
        }
        defer { RoundtripStubURLProtocol.setHandler(nil) }

        // Reopen with the transcript on disk but the intake transition unfinished.
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        DesktopPendingRoundtripReply.save(.init(
            roundtripId: rtId, handoffId: "hnd-in-1",
            conversationId: conv.id.uuidString.lowercased(),
            anchorMessageId: incomingUser.id.uuidString.lowercased(),
            sourceDeviceId: "xiaomi-1", sourceDeviceName: "小米 15",
            sourceConversationId: "android-conv-42", pairingDeviceId: "mac-self",
            state: .persisting, createdAtMs: nowMs, expiresAtMs: nowMs + 900_000
        ), defaults: defaults)
        let sseJSON = """
        {
          "type": "handoff.created",
          "payload": {
            "id": "hnd-in-1",
            "kind": "continue",
            "roundtripId": "\(rtId)",
            "autoReturn": true,
            "sourceDeviceId": "xiaomi-1",
            "sourceDeviceName": "小米 15",
            "sourcePlatform": "android",
            "sourceConversationId": "android-conv-42",
            "targetDeviceId": "mac-self",
            "summary": "帮我查一下明天北京天气",
            "pendingTask": "帮我查一下明天北京天气",
            "messages": [{"role":"user","text":"帮我查一下明天北京天气"}],
            "createdAtMs": 5000,
            "expiresAtMs": 9999999999000
          }
        }
        """
        await store.handleSSEFrame(.init(id: "ev-1", event: "handoff.created", data: sseJSON))
        try await Task.sleep(for: .milliseconds(250))

        // 1) Persisted incoming user message with subtle source label, no heavy handoff card, ACK sent
        let updated = try XCTUnwrap(workspace.conversations.first)
        XCTAssertEqual(workspace.conversations.count, 1)
        let incomingMsg = try XCTUnwrap(updated.messages.first(where: { $0.remoteResultID == "roundtrip:in:\(rtId)" }))
        XCTAssertEqual(incomingMsg.role, .user)
        XCTAssertEqual(incomingMsg.remoteSourceLabel, "小米 15")
        XCTAssertEqual(incomingMsg.text, "帮我查一下明天北京天气")
        XCTAssertFalse(updated.messages.contains(where: { $0.crossDeviceCard?.kind == .handoff }),
                       "Default roundtrip message must NOT insert a heavy handoff card")
        XCTAssertEqual(deletedIds, ["hnd-in-1"], "Persist-Before-Ack must DELETE cloud handoff after persisting")

        // 2) Generation kept local tools enabled, carried roundtripId & [internal:cross_device_roundtrip] system prompt
        XCTAssertEqual(provider.calls.count, 1)
        let call = try XCTUnwrap(provider.calls.first)
        XCTAssertTrue(call.toolsEnabled, "Roundtrip reply turn MUST preserve local tools")
        XCTAssertTrue(call.subagentsEnabled)
        XCTAssertEqual(call.roundtripId, rtId)
        XCTAssertEqual(call.messages.last(where: { $0.role == .user })?.id, incomingUser.id)
        XCTAssertTrue(call.messages.last(where: { $0.role == .user })?.text.hasSuffix(incomingUser.text) == true)
        XCTAssertFalse(call.messages.contains(where: { $0.text == "这条是之后发送的新消息" }))
        // V2 moves dynamic roundtrip state out of the turn-invariant `.system` prefix into Layer 5 on the triggering `.user` turn.
        XCTAssertFalse(call.messages.contains(where: {
            $0.role == .system && $0.text.contains("[internal:cross_device_roundtrip]")
        }))
        XCTAssertTrue(call.messages.last(where: { $0.role == .user }).map {
            $0.text.contains("[internal:cross_device_roundtrip]") && $0.text.contains("小米 15")
        } ?? false)

        // 3) Terminal auto-return posted `return_result` with autoReturn=false and matching roundtripId
        XCTAssertEqual(postedReturns.count, 1)
        let ret = postedReturns[0]
        XCTAssertEqual(ret["kind"] as? String, "return_result")
        XCTAssertEqual(ret["roundtripId"] as? String, rtId)
        XCTAssertEqual(ret["autoReturn"] as? Bool, false)
        XCTAssertEqual(ret["targetDeviceId"] as? String, "xiaomi-1")
        XCTAssertEqual(ret["targetConversationId"] as? String, "android-conv-42")
        let retMsgs = try XCTUnwrap(ret["messages"] as? [[String: Any]])
        XCTAssertEqual(retMsgs.first?["role"] as? String, "assistant")
        XCTAssertEqual(retMsgs.first?["text"] as? String, "北京明天晴，最高 12°C，微风。")

        let persistedRecord = try XCTUnwrap(DesktopPendingRoundtripReply.record(for: rtId, defaults: defaults))
        XCTAssertEqual(persistedRecord.state, .returned)

        // 4) Duplicate redelivery (even with a brand new handoff ID) is idempotent: zero new bubbles, zero new LLM calls, ACKed
        let dupJSON = sseJSON.replacingOccurrences(of: "hnd-in-1", with: "hnd-in-1-retry")
        await store.handleSSEFrame(.init(id: "ev-2", event: "handoff.created", data: dupJSON))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(provider.calls.count, 1)
        XCTAssertEqual(postedReturns.count, 1)
        XCTAssertEqual(deletedIds, ["hnd-in-1", "hnd-in-1-retry"])
        XCTAssertEqual(workspace.conversations[0].messages.filter { $0.remoteResultID == "roundtrip:in:\(rtId)" }.count, 1)
    }

    // MARK: - 11. Failure / Cancel Human Return Notice & Transient Return Retry Backoff (§4.2)

    func testRoundtripFailureReturnsHumanNoticeAndTransientReturnRetries() async throws {
        let suite = "amber.roundtrip.failretry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let conv = DesktopConversation(title: "主对话", messages: [])
        let provider = CapturingTextProvider()
        provider.nextOutcome = .failed("模型连接超时")
        let (workspace, settings, _) = makeWorkspace(defaults: defaults, initialConversations: [conv], provider: provider)
        workspace.roundtripReturnRetryDelaysSeconds = [0.01, 0.01]

        let tokens = MemoryTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test-token")
        let connection = DesktopCloudConnection(
            gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", deviceId: "mac-self"
        )
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: tokens,
            autoStartDeviceToolLoop: false
        )
        store.client = DesktopCloudClient(
            addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", token: "test-token",
            protocolClasses: [RoundtripStubURLProtocol.self]
        )
        workspace.cloudSelf = store

        var postAttempts = 0
        var lastReturnBody: [String: Any]?
        RoundtripStubURLProtocol.setHandler { req, body in
            if req.httpMethod == "DELETE", let id = req.url?.lastPathComponent {
                return (200, try! JSONSerialization.data(withJSONObject: ["deleted": true, "id": id]))
            }
            if req.httpMethod == "POST", req.url?.path == "/v2/handoff" {
                postAttempts += 1
                if postAttempts == 1 {
                    return (503, Data(#"{"error":"transient"}"#.utf8))
                }
                if let body { lastReturnBody = try? JSONSerialization.jsonObject(with: body) as? [String: Any] }
                let reply: [String: Any] = [
                    "id": "hnd_ret_fail", "kind": "return_result", "autoReturn": false,
                    "sourceDeviceId": "mac-self", "sourceDeviceName": "Mac", "sourcePlatform": "macos",
                    "summary": "", "createdAtMs": 2_000, "expiresAtMs": 9_999_999_999_000
                ]
                return (201, try! JSONSerialization.data(withJSONObject: reply))
            }
            return (404, Data())
        }
        defer { RoundtripStubURLProtocol.setHandler(nil) }

        let rtId = "rt_fail_retry_1"
        let incoming = DesktopUnifiedHandoffItem(
            id: "hnd-fail-1",
            kind: "continue",
            roundtripId: rtId,
            autoReturn: true,
            sourceConversationId: "ios-conv-9",
            summary: "帮我跑个命令",
            messages: [.init(role: "user", text: "帮我跑个命令")],
            pendingTask: "帮我跑个命令",
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone 18 Pro",
            sourcePlatform: "ios",
            targetDeviceId: "mac-self",
            createdAtMs: 5_000,
            expiresAtMs: 9_999_999_999_000
        )
        _ = await workspace.ingestCrossDeviceRoundtripMessage(incoming)
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(postAttempts, 2, "Transient 503 on return_result must retry with backoff")
        let body = try XCTUnwrap(lastReturnBody)
        XCTAssertEqual(body["kind"] as? String, "return_result")
        XCTAssertEqual(body["autoReturn"] as? Bool, false)
        XCTAssertEqual(body["roundtripId"] as? String, rtId)
        let msgs = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let replyText = try XCTUnwrap(msgs.first?["text"] as? String)
        XCTAssertTrue(replyText.contains("暂时没能完成回复"))
        XCTAssertTrue(replyText.contains("模型连接超时"))
        let stored = try XCTUnwrap(DesktopPendingRoundtripReply.record(for: rtId, defaults: defaults))
        XCTAssertEqual(body["phase"] as? String, "failed")
        XCTAssertEqual(stored.terminalPhase, "failed")
        XCTAssertEqual(stored.state, .failed)
        XCTAssertEqual(stored.returnAttempts, 2)
    }

    // MARK: - 12. A-Side `return_result` Deduplication by `roundtripId` & Zero Ping-Pong (§4.1 & §4.2)

    func testASideReturnResultDeduplicatesByRoundtripIdAndNeverTriggersGeneration() async throws {
        let suite = "amber.roundtrip.aside.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let convA = DesktopConversation(title: "原对话 A", messages: [DesktopMessage(role: .user, text: "给小米发：问问明天天气")])
        let provider = CapturingTextProvider()
        let (workspace, settings, _) = makeWorkspace(defaults: defaults, initialConversations: [convA], provider: provider)

        let tokens = MemoryTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test-token")
        let connection = DesktopCloudConnection(
            gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", deviceId: "mac-self"
        )
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: tokens,
            autoStartDeviceToolLoop: false
        )
        var deletedIds: [String] = []
        RoundtripStubURLProtocol.setHandler { req, _ in
            if req.httpMethod == "DELETE", let id = req.url?.lastPathComponent {
                deletedIds.append(id)
                return (200, try! JSONSerialization.data(withJSONObject: ["deleted": true, "id": id]))
            }
            return (404, Data())
        }
        defer { RoundtripStubURLProtocol.setHandler(nil) }
        store.client = DesktopCloudClient(
            addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", token: "test-token",
            protocolClasses: [RoundtripStubURLProtocol.self]
        )
        workspace.cloudSelf = store
        store.activeReturnResultHandoffHandler = { [weak workspace] item in
            await workspace?.applyReturnResultHandoff(item) ?? false
        }
        var relayCards: [String] = []
        store.activeCrossDeviceCardInserter = { card, _ in
            relayCards.append(card.cardId)
            return true
        }
        var relay = RelayItemMetadata(
            id: "relay-roundtrip", kind: "file", sourceDeviceId: "xiaomi-1", sourceDeviceName: "小米 15",
            sourcePlatform: "android", targetDeviceId: "mac-self", mimeType: "text/plain",
            filename: "result.txt", byteSize: 8, textPreview: CrossDeviceRoundtripAttachment.relayText,
            createdAtMs: 5_000, expiresAtMs: 9_999_999_999_000
        )
        for isAttachment in [true, false] {
            if !isAttachment {
                relay.id = "relay-manual"
                relay.textPreview = nil
            }
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(relay)) as? [String: Any])
            let event = try JSONSerialization.data(withJSONObject: ["type": "relay.created", "payload": payload])
            await store.handleSSEFrame(.init(id: relay.id, event: "relay.created", data: String(decoding: event, as: UTF8.self)))
        }
        XCTAssertEqual(relayCards, ["file:in:relay-manual"])
        XCTAssertEqual(store.relayInboxItems.map(\.id), ["relay-manual"])

        let rtId = "rt_same_return_id"
        let ret1 = DesktopUnifiedHandoffItem(
            id: "hnd-ret-attempt-1",
            kind: "return_result",
            roundtripId: rtId,
            autoReturn: false,
            sourceConversationId: "xiaomi-conv-1",
            targetConversationId: convA.id.uuidString.lowercased(),
            summary: "明天北京晴天",
            messages: [.init(role: "assistant", text: "明天北京晴天，最高 12°C。")],
            sourceDeviceId: "xiaomi-1",
            sourceDeviceName: "小米 15",
            sourcePlatform: "android",
            targetDeviceId: "mac-self",
            createdAtMs: 5_000,
            expiresAtMs: 9_999_999_999_000
        )
        var ret2 = ret1
        ret2.id = "hnd-ret-attempt-2" // Different server handoff ID from B retry, same roundtripId!

        let applied1 = await workspace.applyReturnResultHandoff(ret1)
        let applied2 = await workspace.applyReturnResultHandoff(ret2)
        XCTAssertTrue(applied1)
        XCTAssertTrue(applied2)
        try await Task.sleep(for: .milliseconds(80))

        let updatedA = try XCTUnwrap(workspace.conversations.first(where: { $0.id == convA.id }))
        let returnedMessages = updatedA.messages.filter { $0.remoteResultID == "handoff:return:\(rtId)" }
        XCTAssertEqual(returnedMessages.count, 1, "Same roundtripId across retries must persist at most 1 reply")
        XCTAssertEqual(returnedMessages[0].role, .assistant)
        XCTAssertEqual(returnedMessages[0].remoteSourceLabel, "小米 15")
        XCTAssertEqual(returnedMessages[0].text, "明天北京晴天，最高 12°C。")
        XCTAssertEqual(provider.calls.count, 0, "A-side return_result must NEVER trigger LLM generation (zero ping-pong)")

        // Deleted origin conversation: safely ignored & ACKed without crashing or polluting convA
        var deletedOrigin = ret1
        deletedOrigin.id = "hnd-ret-deleted-conv"
        deletedOrigin.roundtripId = "rt_deleted_origin"
        deletedOrigin.targetConversationId = UUID().uuidString.lowercased()
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(deletedOrigin)) as? [String: Any])
        let envelope = try JSONSerialization.data(withJSONObject: ["type": "handoff.created", "payload": payload])
        await store.handleSSEFrame(.init(id: "ev-deleted-origin", event: "handoff.created", data: String(decoding: envelope, as: UTF8.self)))
        XCTAssertEqual(deletedIds, ["hnd-ret-deleted-conv"])
        XCTAssertEqual(workspace.conversations[0].messages.count, 2)
    }

    // MARK: - 13. Timing Gate (`return_result` Queuing While Target Conversation Is Busy)

    private func makeTimingGateSetup(
        conversations: [DesktopConversation]
    ) throws -> (
        suite: String,
        defaults: UserDefaults,
        provider: CapturingTextProvider,
        workspace: DesktopWorkspace,
        store: DesktopCloudSelfStore,
        deletedIdsBox: Box<[String]>
    ) {
        let suite = "amber.roundtrip.timinggate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let provider = CapturingTextProvider()
        provider.deferCompletion = true
        let (workspace, settings, _) = makeWorkspace(defaults: defaults, initialConversations: conversations, provider: provider)

        let tokens = MemoryTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test-token")
        let connection = DesktopCloudConnection(
            gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", deviceId: "mac-self"
        )
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: tokens,
            autoStartDeviceToolLoop: false
        )
        let deletedIdsBox = Box<[String]>([])
        RoundtripStubURLProtocol.setHandler { req, _ in
            if req.httpMethod == "DELETE", let id = req.url?.lastPathComponent {
                deletedIdsBox.value.append(id)
                return (200, try! JSONSerialization.data(withJSONObject: ["deleted": true, "id": id]))
            }
            return (404, Data())
        }
        store.client = DesktopCloudClient(
            addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", token: "test-token",
            protocolClasses: [RoundtripStubURLProtocol.self]
        )
        workspace.cloudSelf = store
        store.activeReturnResultHandoffHandler = { [weak workspace] item in
            await workspace?.applyReturnResultHandoff(item) ?? false
        }
        store.activeReturnResultConversationBusy = { [weak workspace] conversationId in
            workspace?.isConversationBusyForReturnResult(conversationIdHex: conversationId) ?? false
        }
        return (suite, defaults, provider, workspace, store, deletedIdsBox)
    }

    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private func makeMacReturnResult(
        id: String,
        roundtripId: String?,
        targetConv: UUID,
        text: String,
        createdAtMs: Int64
    ) -> DesktopUnifiedHandoffItem {
        DesktopUnifiedHandoffItem(
            id: id,
            kind: "return_result",
            roundtripId: roundtripId,
            autoReturn: false,
            sourceConversationId: "xiaomi-conv-1",
            targetConversationId: targetConv.uuidString.lowercased(),
            summary: text,
            messages: [.init(role: "assistant", text: text)],
            sourceDeviceId: "xiaomi-1",
            sourceDeviceName: "小米 15",
            sourcePlatform: "android",
            targetDeviceId: "mac-self",
            createdAtMs: createdAtMs,
            expiresAtMs: createdAtMs + 900_000
        )
    }

    func testDeviceReplyRemainsQueuedWhenStartIsRefused() async throws {
        let conversation = DesktopConversation(title: "原会话", messages: [])
        let setup = try makeTimingGateSetup(conversations: [conversation])
        defer {
            RoundtripStubURLProtocol.setHandler(nil)
            setup.defaults.removePersistentDomain(forName: setup.suite)
        }
        let id = conversation.id
        setup.workspace.isTerminating = true
        setup.workspace.receiveDeviceReply(.init(key: "test", conversationId: id.uuidString, source: "手机", body: "结果"), expected: true)
        XCTAssertEqual(setup.workspace.pendingDeviceReplies[id]?.first?.key, "test")
        setup.workspace.isTerminating = false
        setup.workspace.dispatchPendingHandoffAutoGreetIfIdle(for: id)
        XCTAssertEqual(setup.workspace.pendingDeviceReplies[id]?.count, 0)
        XCTAssertEqual(setup.provider.calls.count, 1)
        setup.provider.activeGenerations.last?.yield(.complete)
    }

    func testExpectedReplyContinuesOnceWithoutRelayAfterBusyTurn() async throws {
        let conversation = DesktopConversation(title: "原会话", messages: [])
        let setup = try makeTimingGateSetup(conversations: [conversation])
        defer {
            RoundtripStubURLProtocol.setHandler(nil)
            setup.defaults.removePersistentDomain(forName: setup.suite)
        }
        setup.workspace.selectedID = conversation.id
        setup.workspace.draft = "查询天气"
        setup.workspace.send()
        let generation = try XCTUnwrap(setup.provider.activeGenerations.first)
        let reply = makeMacReturnResult(id: "one", roundtripId: "rt", targetConv: conversation.id,
                                        text: "北京晴", createdAtMs: Int64(Date().timeIntervalSince1970 * 1_000))
        PendingDeviceReply.track(.init(conversationId: conversation.id.uuidString, target: reply.sourceDeviceId),
                                 id: "rt", defaults: setup.defaults)
        let immediate = await setup.store.receiveReturnResultHandoff(reply)
        XCTAssertFalse(immediate)
        XCTAssertEqual(setup.provider.calls.count, 1)
        generation.yield(.snapshot(text: "已发出", reasoning: ""))
        generation.yield(.complete)
        for _ in 0..<50 where setup.provider.calls.count < 2 { try await Task.sleep(for: .milliseconds(25)) }
        var duplicate = reply
        duplicate.id = "two"
        let applied = await setup.workspace.applyReturnResultHandoff(duplicate)
        XCTAssertTrue(applied)
        XCTAssertEqual(setup.provider.calls.count, 2)
        let turn = try XCTUnwrap(setup.provider.calls.last)
        XCTAssertFalse(turn.toolsEnabled)
        XCTAssertFalse(turn.hasRelayTool)
        XCTAssertFalse(turn.subagentsEnabled)
        XCTAssertNil(turn.roundtripId)
        XCTAssertTrue(turn.messages.contains { $0.text.contains("北京晴") })
        setup.provider.activeGenerations.last?.yield(.complete)
    }

    func testReturnResultTimingGateDefersWhileGeneratingDeduplicatesAndFlushesFIFOAndAcks() async throws {
        let convC = DesktopConversation(title: "主对话 C", messages: [])
        let setup = try makeTimingGateSetup(conversations: [convC])
        defer {
            RoundtripStubURLProtocol.setHandler(nil)
            setup.defaults.removePersistentDomain(forName: setup.suite)
        }
        let workspace = setup.workspace
        let store = setup.store

        // Start a real streaming generation in C.
        workspace.selectedID = convC.id
        workspace.draft = "给小米发消息问问天气"
        workspace.send()
        let gen = try XCTUnwrap(setup.provider.activeGenerations.first)
        gen.yield(.snapshot(text: "我已经发给小米啦，正在等它回复…", reasoning: ""))
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(workspace.isConversationBusyForReturnResult(convC.id))

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let ret1 = makeMacReturnResult(id: "hnd-mac-tg-1", roundtripId: "rt-mac-1", targetConv: convC.id, text: "小米第一条回复", createdAtMs: nowMs)
        var ret1Dup = ret1
        ret1Dup.id = "hnd-mac-tg-1-dup"
        let ret2 = makeMacReturnResult(id: "hnd-mac-tg-2", roundtripId: "rt-mac-2", targetConv: convC.id, text: "小米第二条回复", createdAtMs: nowMs + 10)

        // Deliver via SSE & direct receive while C is busy.
        let payload1 = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ret1)) as? [String: Any])
        let env1 = try JSONSerialization.data(withJSONObject: ["type": "handoff.created", "payload": payload1])
        await store.handleSSEFrame(.init(id: "ev-1", event: "handoff.created", data: String(decoding: env1, as: UTF8.self)))
        let appliedDup = await store.receiveReturnResultHandoff(ret1Dup)
        let applied2 = await store.receiveReturnResultHandoff(ret2)
        XCTAssertFalse(appliedDup)
        XCTAssertFalse(applied2)

        XCTAssertTrue(setup.deletedIdsBox.value.isEmpty, "Deferred return_result must not send DELETE ACK while busy")
        XCTAssertEqual(
            store.pendingReturnResultHandoffsByConversation[convC.id.uuidString.lowercased()]?.map(\.roundtripKey),
            ["rt-mac-1", "rt-mac-2"],
            "Queue must deduplicate by roundtripId ?? handoffId and preserve FIFO order"
        )
        let midMessages = try XCTUnwrap(workspace.conversations.first(where: { $0.id == convC.id })?.messages)
        XCTAssertFalse(midMessages.contains(where: { $0.remoteResultID != nil }), "Must not persist return_result while C is streaming")

        // Finish C's generation -> automatic FIFO flush after C's own assistant bubble + ACK.
        gen.yield(.snapshot(text: "我已经发给小米啦，它回完我就告诉你。", reasoning: ""))
        gen.yield(.complete)
        for _ in 0..<50 where setup.deletedIdsBox.value.count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertFalse(store.hasPendingReturnResultHandoffs(for: convC.id.uuidString))
        XCTAssertEqual(setup.deletedIdsBox.value, ["hnd-mac-tg-1", "hnd-mac-tg-2"])
        let finalMessages = try XCTUnwrap(workspace.conversations.first(where: { $0.id == convC.id })?.messages)
        let assistantTexts = finalMessages.filter { $0.role == .assistant }.map(\.text)
        XCTAssertEqual(
            assistantTexts,
            ["我已经发给小米啦，它回完我就告诉你。", "小米第一条回复", "小米第二条回复"],
            "Local summary bubble must precede flushed return_result bubbles in FIFO order"
        )
    }

    func testReturnResultTimingGateDoesNotBlockIdleConversationWhileAnotherIsBusy() async throws {
        let convC = DesktopConversation(title: "空闲会话 C", messages: [DesktopMessage(role: .user, text: "问小米")])
        let convD = DesktopConversation(title: "忙碌会话 D", messages: [])
        let setup = try makeTimingGateSetup(conversations: [convC, convD])
        defer {
            RoundtripStubURLProtocol.setHandler(nil)
            setup.defaults.removePersistentDomain(forName: setup.suite)
        }
        let workspace = setup.workspace
        let store = setup.store

        // Start generation in D; C stays idle.
        workspace.selectedID = convD.id
        workspace.draft = "在 D 里生成一段长文"
        workspace.send()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(workspace.isConversationBusyForReturnResult(convD.id))
        XCTAssertFalse(workspace.isConversationBusyForReturnResult(convC.id))

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let retC = makeMacReturnResult(id: "hnd-mac-idle-c", roundtripId: "rt-mac-idle-c", targetConv: convC.id, text: "立刻写入空闲会话 C", createdAtMs: nowMs)
        let applied = await store.receiveReturnResultHandoff(retC)

        XCTAssertTrue(applied, "Idle target conversation C must apply immediately even while D is generating")
        XCTAssertEqual(setup.deletedIdsBox.value, ["hnd-mac-idle-c"])
        let updatedC = try XCTUnwrap(workspace.conversations.first(where: { $0.id == convC.id }))
        XCTAssertEqual(updatedC.messages.last?.text, "立刻写入空闲会话 C")
        setup.provider.activeGenerations.first?.yield(.cancelled)
    }

    func testReturnResultTimingGateFlushesOnCancelFailAndAfterSwitchingConversation() async throws {
        let convC = DesktopConversation(title: "会话 C", messages: [])
        let convD = DesktopConversation(title: "会话 D", messages: [])
        let setup = try makeTimingGateSetup(conversations: [convC, convD])
        defer {
            RoundtripStubURLProtocol.setHandler(nil)
            setup.defaults.removePersistentDomain(forName: setup.suite)
        }
        let workspace = setup.workspace
        let store = setup.store
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)

        // Case A: Cancelled turn in C while user has switched to D -> flushes into C and ACKs.
        workspace.selectedID = convC.id
        workspace.draft = "第一轮（会被取消）"
        workspace.send()
        let gen1 = try XCTUnwrap(setup.provider.activeGenerations.last)
        try await Task.sleep(for: .milliseconds(30))
        workspace.selectedID = convD.id

        let retCancel = makeMacReturnResult(id: "hnd-mac-cancel", roundtripId: "rt-mac-cancel", targetConv: convC.id, text: "取消后依然落盘 C", createdAtMs: nowMs)
        let cancelDeferred = await store.receiveReturnResultHandoff(retCancel)
        XCTAssertFalse(cancelDeferred)
        XCTAssertTrue(setup.deletedIdsBox.value.isEmpty)

        gen1.yield(.cancelled)
        for _ in 0..<50 where setup.deletedIdsBox.value.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(setup.deletedIdsBox.value, ["hnd-mac-cancel"])
        XCTAssertEqual(workspace.conversations.first(where: { $0.id == convC.id })?.messages.last?.text, "取消后依然落盘 C")

        // Case B: Failed turn in C -> flushes into C and ACKs.
        workspace.selectedID = convC.id
        workspace.draft = "第二轮（会失败）"
        workspace.send()
        let gen2 = try XCTUnwrap(setup.provider.activeGenerations.last)
        try await Task.sleep(for: .milliseconds(30))

        let retFail = makeMacReturnResult(id: "hnd-mac-fail", roundtripId: "rt-mac-fail", targetConv: convC.id, text: "失败后依然落盘 C", createdAtMs: nowMs + 50)
        let failDeferred = await store.receiveReturnResultHandoff(retFail)
        XCTAssertFalse(failDeferred)
        XCTAssertEqual(setup.deletedIdsBox.value, ["hnd-mac-cancel"])

        gen2.yield(.failed("模拟上游超时"))
        for _ in 0..<50 where setup.deletedIdsBox.value.count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(store.hasPendingReturnResultHandoffs(for: convC.id.uuidString))
        XCTAssertEqual(setup.deletedIdsBox.value, ["hnd-mac-cancel", "hnd-mac-fail"])
        XCTAssertEqual(workspace.conversations.first(where: { $0.id == convC.id })?.messages.last?.text, "失败后依然落盘 C")
    }
}
