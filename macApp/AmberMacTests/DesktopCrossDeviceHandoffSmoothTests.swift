import Foundation
import SwiftUI
@preconcurrency import GatewayCore
import XCTest
import SQLite3
@preconcurrency import Shared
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
        provider: CapturingTextProvider,
        persistent: DesktopKMPConversationStorage? = nil
    ) -> (DesktopWorkspace, DesktopSettings, DesktopCloudSelfStore) {
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        if var config = settings.selectedProvider ?? settings.providers.first {
            config.modelID = "test-model"
            try? settings.saveProvider(config, apiKey: "test-key")
            settings.selectedProviderID = config.id
        }
        let storage: any DesktopConversationStorage = persistent ?? DesktopMemoryConversationStorage(initialConversations)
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
            var headers = ["Content-Type": "application/json"]
            if request.url?.path == "/v2/devices/capabilities", request.url?.host == "negotiated.test" {
                headers["X-Amber-Features"] = "other, collab_delivery_v1"
            }
            if request.url?.path == "/v2/devices/capabilities", request.url?.host == "center.test" {
                headers["X-Amber-Features"] = "collab_delivery_v1,summary,collab_center_v1"
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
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
        conversations: [DesktopConversation],
        persistent: DesktopKMPConversationStorage? = nil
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
        let (workspace, settings, _) = makeWorkspace(defaults: defaults, initialConversations: conversations, provider: provider, persistent: persistent)

        let tokens = MemoryTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test-token")
        let connection = DesktopCloudConnection(
            gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", deviceId: "mac-self"
        )
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            conversationStorage: persistent,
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
        store.activeRemoteAssistantMessageInserter = { [weak workspace] delivery, source, text, images, target in
            await workspace?.persistRemoteAssistantReply(resultID: delivery, sourceLabel: source, text: text,
                                                         images: images, conversationIdHex: target) ?? false
        }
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

    func testRawReturnsInterleaveWithoutStartingReports() async throws {
        let conversation = DesktopConversation(title: "原会话", messages: [])
        let setup = try makeTimingGateSetup(conversations: [conversation])
        defer {
            RoundtripStubURLProtocol.setHandler(nil)
            setup.defaults.removePersistentDomain(forName: setup.suite)
        }
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let expected = PendingDeviceReply(conversationId: conversation.id.uuidString, target: "xiaomi-1")
        for id in ["a", "b"] {
            PendingDeviceReply.track(expected, id: id, defaults: setup.defaults)
        }
        for attempt in 0..<10 {
            for id in ["b", "a"] {
                let reply = makeMacReturnResult(id: "\(id)-\(attempt)", roundtripId: id, targetConv: conversation.id,
                                                text: "相同的结果", createdAtMs: now)
                let applied = await setup.store.receiveReturnResultHandoff(reply)
                XCTAssertTrue(applied)
                if attempt == 0, id == "b" {
                    XCTAssertEqual(Set(PendingDeviceReply.load(setup.defaults).keys), ["a"])
                }
            }
        }
        let messages = setup.workspace.conversations[0].messages
        XCTAssertEqual(messages.compactMap(\.remoteResultID), ["handoff:return:b", "handoff:return:a"])
        XCTAssertEqual(messages.filter { $0.role == .assistant }.count, 2)
        XCTAssertEqual(setup.provider.calls.count, 0)
        XCTAssertTrue(PendingDeviceReply.load(setup.defaults).isEmpty)
        XCTAssertEqual(setup.store.deliveryCounts.final_visible_insert, 2)
        XCTAssertEqual(setup.store.deliveryCounts.duplicate_suppressed, 18)
        XCTAssertEqual(setup.store.deliveryCounts.report_start, 0)
        PendingDeviceReply.track(expected, id: "a", defaults: setup.defaults)
        let replay = makeMacReturnResult(id: "replay", roundtripId: "a", targetConv: conversation.id,
                                        text: "相同的结果", createdAtMs: now)
        _ = await setup.store.receiveReturnResultHandoff(replay)
        XCTAssertTrue(PendingDeviceReply.load(setup.defaults).isEmpty)
    }

    private func sendCallEvent(_ call: CrossDeviceCallResponse, to store: DesktopCloudSelfStore) async throws {
        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(call))
        let event = try JSONSerialization.data(withJSONObject: ["type": "device_call.completed", "payload": payload])
        await store.handleSSEFrame(.init(id: UUID().uuidString, event: "device_call.completed",
                                        data: String(decoding: event, as: UTF8.self)))
    }

    func testRawDeviceCallSSESettlesOnlyAtFinalWithoutStartingReport() async throws {
        let conversation = DesktopConversation(title: "原会话", messages: [])
        let setup = try makeTimingGateSetup(conversations: [conversation])
        defer {
            RoundtripStubURLProtocol.setHandler(nil)
            setup.defaults.removePersistentDomain(forName: setup.suite)
        }
        let workspace = setup.workspace
        setup.store.activeRemoteAssistantMessageInserter = { [weak workspace] key, source, text, images, target in
            await workspace?.persistRemoteAssistantReply(resultID: key, sourceLabel: source, text: text,
                                                         images: images, conversationIdHex: target) ?? false
        }
        let owner = CrossDevicePendingCall(conversationId: conversation.id.uuidString,
                                           deviceId: "peer", deviceName: "Mac", tool: "mac_run_task")
        CrossDevicePendingCall.save(["c": owner, "d": owner], to: setup.defaults, deviceId: "mac-self")
        for _ in 0..<10 {
            try await sendCallEvent(.init(callId: "c", status: "completed", result: .object(["reply": .string("完成检查")])),
                                    to: setup.store)
        }
        XCTAssertEqual(workspace.conversations[0].messages.map(\.remoteResultID), ["device_call:c"])
        XCTAssertEqual(setup.provider.calls.count, 0)
        XCTAssertEqual(Set(CrossDevicePendingCall.load(from: setup.defaults, deviceId: "mac-self").keys), ["d"])
        XCTAssertEqual(setup.store.deliveryCounts.final_visible_insert, 1)
        XCTAssertEqual(setup.store.deliveryCounts.duplicate_suppressed, 9)
        for event in [
            CrossDeviceCallResponse(callId: "d", status: "completed", result: .object(["accepted": .bool(true)])),
            .init(callId: "d", status: "running", result: .object(["text": .string("处理中")])),
            .init(callId: "d", status: "completed", result: .object(["workItemId": .string("technical")])),
            .init(callId: "d", status: "completed")
        ] {
            try await sendCallEvent(event, to: setup.store)
        }
        XCTAssertNotNil(CrossDevicePendingCall.load(from: setup.defaults, deviceId: "mac-self")["d"])
        XCTAssertEqual(workspace.conversations[0].messages.count, 1)
        try await sendCallEvent(.init(callId: "d", status: "failed", error: .init(code: "failed", message: "操作失败")),
                                to: setup.store)
        XCTAssertEqual(workspace.conversations[0].messages.map(\.text), ["完成检查", "操作失败"])
        XCTAssertTrue(CrossDevicePendingCall.load(from: setup.defaults, deviceId: "mac-self").isEmpty)
        XCTAssertEqual(setup.provider.calls.count, 0)
        XCTAssertEqual(setup.store.deliveryCounts.report_start, 0)
        XCTAssertEqual(setup.store.deliveryCounts.final_visible_insert, 2)
    }

    func testRawDeviceCallRecognizesOnlyItsExactLegacyKey() async throws {
        let legacy = DesktopMessage.remoteAssistantReply(resultID: "device-call:abc", sourceLabel: "Mac", text: "原结果")
        let conversation = DesktopConversation(title: "原会话", messages: [legacy])
        let setup = try makeTimingGateSetup(conversations: [conversation])
        defer {
            RoundtripStubURLProtocol.setHandler(nil)
            setup.defaults.removePersistentDomain(forName: setup.suite)
        }
        for id in ["abc", "ab"] {
            let saved = await setup.workspace.persistRemoteAssistantReply(
                resultID: .rawCall(id: id, succeeded: true), sourceLabel: "Mac", text: "新结果",
                conversationIdHex: conversation.id.uuidString)
            XCTAssertTrue(saved)
        }
        let messages = setup.workspace.conversations[0].messages
        XCTAssertEqual(messages.map(\.remoteResultID), ["device-call:abc", "device_call:ab"])
        XCTAssertEqual(messages.map(\.text), ["原结果", "新结果"])
        XCTAssertEqual(setup.provider.calls.count, 0)
    }

    func testRawReturnWaitsForReadableBodyAndAllowsExplicitFollowup() async throws {
        let conversation = DesktopConversation(title: "原会话", messages: [])
        let setup = try makeTimingGateSetup(conversations: [conversation])
        defer {
            RoundtripStubURLProtocol.setHandler(nil)
            setup.defaults.removePersistentDomain(forName: setup.suite)
        }
        let id = conversation.id
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        PendingDeviceReply.track(.init(conversationId: id.uuidString, target: "xiaomi-1"), id: "rt", defaults: setup.defaults)
        var foreign = makeMacReturnResult(id: "foreign", roundtripId: "rt", targetConv: id, text: "错误来源", createdAtMs: now)
        foreign.sourceDeviceId = "other"
        let accepted = await setup.store.receiveReturnResultHandoff(foreign)
        XCTAssertFalse(accepted)
        for text in [" ", #"{"accepted":true}"#, #"{"callId":"c"}"#] {
            let item = makeMacReturnResult(id: "empty", roundtripId: "rt", targetConv: id, text: text, createdAtMs: now)
            let applied = await setup.store.receiveReturnResultHandoff(item)
            XCTAssertFalse(applied)
        }
        XCTAssertNotNil(PendingDeviceReply.load(setup.defaults)["rt"])
        XCTAssertTrue(setup.workspace.conversations[0].messages.isEmpty)
        setup.workspace.isTerminating = true
        let final = makeMacReturnResult(id: "final", roundtripId: "rt", targetConv: id, text: "检查完成", createdAtMs: now)
        let applied = await setup.store.receiveReturnResultHandoff(final)
        XCTAssertTrue(applied)
        setup.workspace.isTerminating = false
        setup.workspace.dispatchPendingHandoffAutoGreetIfIdle(for: id)
        XCTAssertTrue(PendingDeviceReply.load(setup.defaults).isEmpty)
        XCTAssertEqual(setup.provider.calls.count, 0)
        setup.workspace.selectedID = id
        setup.workspace.draft = "再总结一下"
        setup.workspace.send()
        XCTAssertEqual(setup.provider.calls.count, 1)
        XCTAssertEqual(setup.store.deliveryCounts.report_start, 0)
        setup.provider.activeGenerations.last?.yield(.complete)
    }

    func testExpectedReplySettlesWithoutContinuationAfterBusyTurn() async throws {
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
        let empty = makeMacReturnResult(id: "ack", roundtripId: "rt", targetConv: conversation.id,
                                        text: #"{"accepted":true}"#, createdAtMs: reply.createdAtMs)
        _ = await setup.store.receiveReturnResultHandoff(empty)
        XCTAssertFalse(setup.store.hasPendingReturnResultHandoffs(for: conversation.id.uuidString))
        let immediate = await setup.store.receiveReturnResultHandoff(reply)
        XCTAssertFalse(immediate)
        XCTAssertEqual(setup.provider.calls.count, 1)
        generation.yield(.snapshot(text: "已发出", reasoning: ""))
        generation.yield(.complete)
        for _ in 0..<50 where !setup.deletedIdsBox.value.contains("one") { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(setup.deletedIdsBox.value, ["one"])
        XCTAssertTrue(PendingDeviceReply.load(setup.defaults).isEmpty)
        var duplicate = reply
        duplicate.id = "two"
        let applied = await setup.workspace.applyReturnResultHandoff(duplicate)
        XCTAssertTrue(applied)
        XCTAssertEqual(setup.provider.calls.count, 1)
        XCTAssertEqual(setup.workspace.conversations[0].messages.last?.text, "北京晴")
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

// Wave 2B. Use the real DesktopBridge and temporary SQLite databases for the durable gates.
extension DesktopCrossDeviceHandoffSmoothTests {
    private func collabDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    func testCollabTenDeliveriesOneCardAndExplicitFollowup() async throws {
        let storage = DesktopKMPConversationStorage(directory: try collabDirectory())
        let card = CrossDeviceCard(kind: .result, cardId: "handoff:return:rt", sourceDeviceId: "xiaomi-1",
            sourceDeviceName: "手机", title: "任务", status: .running, createdAt: 1, payload: .init())
        let placeholder = DesktopMessage.crossDeviceCardMessage(card: card)
        let conversation = try await storage.save(.init(title: "A", messages: [placeholder]))
        let setup = try makeTimingGateSetup(conversations: [conversation], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let id = conversation.id
        PendingDeviceReply.track(.init(conversationId: id.uuidString, target: "xiaomi-1"), id: "rt", defaults: setup.defaults)
        for i in 0..<10 {
            let packet = makeMacReturnResult(id: "packet-\(i)", roundtripId: "rt", targetConv: id, text: "同一结果", createdAtMs: 100)
            let accepted = await setup.store.receiveReturnResultHandoff(packet)
            XCTAssertTrue(accepted)
        }
        let saved = try await storage.load(id)
        XCTAssertEqual(saved?.messages.count, 2)
        XCTAssertEqual(saved?.messages.first?.id, placeholder.id)
        XCTAssertEqual(saved?.messages.first?.crossDeviceCard?.status, .done)
        XCTAssertEqual(saved?.messages.last?.remoteResultID, "handoff:return:rt")
        let projection = try await storage.projection(task: "rt", version: 1)
        XCTAssertEqual(projection?.visibleMessageId, saved?.messages.last?.id)
        XCTAssertEqual(projection?.status, "acked")
        let counts = try await storage.diagnostics()
        XCTAssertEqual(counts["final_visible_insert"], 1)
        XCTAssertEqual(counts["duplicate_suppressed"], 9)
        XCTAssertEqual(counts["delivery_commit"], 1)
        XCTAssertEqual(counts["speak"], 0)
        XCTAssertEqual(counts["report_start"], 0)
        XCTAssertEqual(counts.count, 9)
        XCTAssertTrue(setup.provider.calls.isEmpty)
        setup.workspace.selectedID = id
        setup.workspace.draft = "请再总结一下"
        setup.workspace.send()
        XCTAssertEqual(setup.provider.calls.count, 1)
        setup.provider.activeGenerations.last?.yield(.complete)
        await setup.workspace.persistence?.value
    }

    func testCollabReceiptResumeRejectsForeignOwnerStaleProgressAndConflictingAlias() async throws {
        let dir = try collabDirectory()
        let first = DesktopKMPConversationStorage(directory: dir)
        let original = try await first.save(.init(title: "A", messages: [.init(role: .user, text: "请处理")]))
        let target = original.id.uuidString
        var row = DesktopCollabDelivery.local(task: "a", event: "e", device: "mac", source: "phone",
                                            conversation: target, aliases: .init(roundtripId: "a"))
        row.visibleMessageId = UUID()
        let answer = DesktopMessage.remoteAssistantReply(id: try XCTUnwrap(row.visibleMessageId),
            resultID: "handoff:return:a", sourceLabel: "手机", text: "已完成")
        for (device, source, conversation) in [("phone", "phone", target), ("mac", "other", target),
                                               ("mac", "phone", UUID().uuidString)] {
            do {
                _ = try await first.receive(row, device: device, source: source, conversation: conversation)
                XCTFail("Foreign participant consumed event")
            } catch {}
        }
        let before = try await first.projection(task: "a", version: 1)
        XCTAssertNil(before)
        var progress = row
        progress.messageKind = "progress"
        for (event, revision, expected) in [("p4", 4, "progress"), ("p3", 3, "stale"), ("p4b", 4, "stale")] {
            progress.eventId = event
            progress.revision = Int64(revision)
            let result = try await first.receive(progress, device: "mac", source: "phone", conversation: target)
            XCTAssertEqual(result.status, expected)
        }
        let receipt = try await first.receive(row, device: "mac", source: "phone", conversation: target)
        XCTAssertEqual(receipt.status, "received")
        let reopened = DesktopKMPConversationStorage(directory: dir)
        let pending = try await reopened.pendingDeliveries()
        XCTAssertEqual(pending.map(\.taskId), ["a"])
        do {
            _ = try await reopened.project(row, message: nil, card: nil)
            XCTFail("Missing final message must roll back")
        } catch {}
        let retry = try await reopened.receive(row, device: "mac", source: "phone", conversation: target)
        XCTAssertEqual(retry.status, "received")
        let projected = try await reopened.project(row, message: answer, card: nil)
        XCTAssertEqual(projected.inserted, true)
        let afterCrash = DesktopKMPConversationStorage(directory: dir)
        let replay = try await afterCrash.project(row, message: answer, card: nil)
        XCTAssertEqual(replay.inserted, false)
        XCTAssertEqual(replay.visibleMessageId, answer.id)
        progress.revision = 8
        progress.eventId = "late"
        let late = try await afterCrash.receive(progress, device: "mac", source: "phone", conversation: target)
        XCTAssertEqual(late.status, "projected")
        try await afterCrash.acknowledge(projected.deliveryId)
        let after = try await afterCrash.pendingDeliveries()
        XCTAssertTrue(after.isEmpty)
        let alias = DesktopCollabAlias(aliasType: "call_id", aliasValue: "c", taskId: "a", originDeviceId: "mac",
                                       targetConversationId: target)
        try await afterCrash.bind(alias)
        let resolved = try await afterCrash.alias(type: "call_id", value: "c")
        XCTAssertEqual(resolved?.taskId, "a")
        do {
            try await afterCrash.bind(.init(aliasType: "call_id", aliasValue: "c", taskId: "b",
                                             originDeviceId: "mac", targetConversationId: target))
            XCTFail("Conflicting alias was overwritten")
        } catch {}
        let conflict = try await afterCrash.alias(type: "call_id", value: "c")
        XCTAssertNil(conflict)
    }

    func testCollabIndependentEqualRequestsOriginalTargetsAndDeletedConversation() async throws {
        let storage = DesktopKMPConversationStorage(directory: try collabDirectory())
        let a = try await storage.save(.init(title: "A", messages: [.init(role: .user, text: "同文")]))
        let b = try await storage.save(.init(title: "B", messages: [.init(role: .user, text: "同文")]))
        let setup = try makeTimingGateSetup(conversations: [a,b], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        setup.workspace.selectedID = b.id
        for (task, target, source) in [("a", a.id, "one"), ("b", b.id, "two"), ("c", a.id, "two")] {
            var packet = makeMacReturnResult(id: "h-\(task)", roundtripId: task, targetConv: target, text: "同文", createdAtMs: 1)
            packet.sourceDeviceId = source
            PendingDeviceReply.track(.init(conversationId: target.uuidString, target: source), id: task, defaults: setup.defaults)
            let accepted = await setup.store.receiveReturnResultHandoff(packet)
            XCTAssertTrue(accepted)
        }
        let wrong = makeMacReturnResult(id: "bad", roundtripId: "a", targetConv: b.id, text: "错投", createdAtMs: 2)
        let rejected = await setup.store.receiveReturnResultHandoff(wrong)
        XCTAssertFalse(rejected)
        let savedA = try await storage.load(a.id)
        let savedB = try await storage.load(b.id)
        XCTAssertEqual(savedA?.messages.compactMap(\.remoteResultID), ["handoff:return:a","handoff:return:c"])
        XCTAssertEqual(savedB?.messages.compactMap(\.remoteResultID), ["handoff:return:b"])
        try await storage.delete(a.id)
        setup.workspace.conversations.removeAll { $0.id == a.id }
        let orphan = makeMacReturnResult(id: "orphan", roundtripId: "deleted", targetConv: a.id, text: "迟到", createdAtMs: 3)
        PendingDeviceReply.track(.init(conversationId: a.id.uuidString, target: "xiaomi-1"), id: "deleted", defaults: setup.defaults)
        _ = await setup.store.receiveReturnResultHandoff(orphan)
        let state = try await storage.projection(task: "deleted", version: 1)
        let missing = try await storage.load(a.id)
        XCTAssertNil(missing)
        XCTAssertEqual(state?.status, "orphaned")
        XCTAssertEqual(setup.workspace.selectedID, b.id)
        XCTAssertTrue(setup.provider.calls.isEmpty)
    }

    func testCollabWhitelistForLiveHistoryMemoryAndExternalEvents() throws {
        let direct = DesktopMessage(role: .user, text: "提问", createdAt: Date())
        let final = DesktopMessage(role: .assistant, text: "回答", createdAt: Date())
        let task = DesktopMessage.remoteIncomingUserMessage(roundtripId: "a", sourceLabel: "手机", text: "内部")
        var output = final
        output.markExecutionOutput(task: "a", conversation: UUID())
        let raw = DesktopMessage.remoteAssistantReply(resultID: "device_call:c", sourceLabel: "手机", text: "回执")
        let history = [task, DesktopMessage(role: .assistant, text: "旧执行输出"), direct, output, raw, final]
        XCTAssertEqual(history.ordinaryChat.map(\.text), ["提问","回答"])
        let rows = history.ordinaryChat.compactMap { DesktopChatSyncMessage.upload($0, botID: nil, name: "Mac") }
        XCTAssertEqual(rows.compactMap(\.scope), ["chat","chat"])
        XCTAssertEqual(rows.compactMap(\.messageKind), ["user_direct","final"])
        var row = try XCTUnwrap(rows.last)
        row.originDeviceId = "device"
        for (scope, kind) in [("external","user_direct"), ("collaboration","final"), ("chat","progress"),
                              ("chat","receipt"), ("chat","raw_result"), ("chat","execute"), ("chat","control")] {
            row.scope = scope
            row.messageKind = kind
            XCTAssertNil(try row.incoming(local: "mac"))
            var item = final
            item.canonicalJSON = #"{"parts":[{"type":"text","metadata":{"scope":"\#(scope)","messageKind":"\#(kind)"}}]}"#
            XCTAssertNil(DesktopChatSyncMessage.upload(item, botID: nil, name: "Mac"))
            XCTAssertTrue([item].ordinaryChat.isEmpty)
        }
        row.scope = nil
        row.messageKind = nil
        let mirror = try XCTUnwrap(row.incoming(local: "mac"))
        XCTAssertNil(DesktopChatSyncMessage.upload(mirror, botID: nil, name: "Mac"))
    }
}

extension DesktopCrossDeviceHandoffSmoothTests {
    func testCollabNegotiatedOwnerResultAckLossAndLogicalRollback() async throws {
        let directory = try collabDirectory()
        let storage = DesktopKMPConversationStorage(directory: directory)
        let conv = try await storage.save(.init(title: "A", messages: [.init(role: .user, text: "问")]))
        let setup = try makeTimingGateSetup(conversations: [conv], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let client = DesktopCloudClient(addrs: ["negotiated.test"], port: 47821, fingerprint: "fp", token: "test",
                                        protocolClasses: [RoundtripStubURLProtocol.self])
        setup.store.client = client
        let packet = makeMacReturnResult(id: "h", roundtripId: "rt", targetConv: conv.id, text: "权威原文", createdAtMs: 1)
        var row = DesktopCollabDelivery(taskId: "rt", eventId: "result:rt", revision: 3,
            origin: .init(deviceId: "mac-self", conversationId: conv.id.uuidString),
            owner: "mac-self", executor: "xiaomi-1", messageKind: "raw_result", deliveryId: "d1", claimEpoch: 0,
            aliases: .init(roundtripId: "rt"), state: "committed", resultRef: "task:rt")
        row.result = try JSONDecoder().decode(CrossDeviceJSONValue.self, from: JSONEncoder().encode(packet))
        let state = Box(row)
        let attempts = Box<[String]>([])
        let handler: @Sendable (URLRequest, Data?) -> (Int, Data) = { request, body in
            let path = request.url!.lastPathComponent
            attempts.value.append(path)
            if path == "capabilities" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Amber-Features"), "collab_delivery_v1,summary,collab_center_v1")
                return (200, Data("[]".utf8))
            }
            if request.httpMethod == "DELETE" { return (200, Data(#"{"deleted":true,"id":"h"}"#.utf8)) }
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Amber-Features"), "collab_delivery_v1,summary,collab_center_v1")
            if path == "project" || path == "ack" {
                let data = try! JSONDecoder().decode([String: CrossDeviceJSONValue].self, from: body!)
                XCTAssertEqual(data["deliveryId"], .string("d1"))
                XCTAssertNil(data["result"])
                if path == "project" { state.value.state = "projected" }
                if path == "ack" {
                    if attempts.value.filter({ $0 == "ack" }).count == 1 { return (503, Data()) }
                    state.value.state = "acked"
                }
            } else if path != "delivery" { return (404, Data()) }
            return (200, try! JSONEncoder().encode(state.value))
        }
        RoundtripStubURLProtocol.setHandler(handler)
        _ = try await client.fetchDeviceCapabilities()
        let start = try await setup.store.startDelivery(task: "rt", source: "xiaomi-1", conversation: conv.id.uuidString,
                                                       call: false, client: client)
        XCTAssertEqual(start?.messageKind, "execute")
        PendingDeviceReply.track(.init(conversationId: conv.id.uuidString, target: "xiaomi-1", negotiatedDelivery: true),
                                 id: "rt", defaults: setup.defaults)
        setup.defaults.set(false, forKey: DesktopCollabDelivery.feature)
        let disabled = try await setup.store.startDelivery(task: "new", source: "xiaomi-1",
            conversation: conv.id.uuidString, call: false, client: client)
        XCTAssertNil(disabled)
        let hint = makeMacReturnResult(id: "h", roundtripId: "rt", targetConv: conv.id, text: "未经核对的通知", createdAtMs: 1)
        let applied = await setup.store.receiveReturnResultHandoff(hint)
        XCTAssertTrue(applied, "Durable local projection must release the FIFO even after ACK loss")
        XCTAssertEqual(attempts.value.filter { $0 == "ack" }.count, 1)
        let pending = try await storage.pendingDeliveries()
        XCTAssertEqual(pending.map(\.state), ["projected"])
        let nextStorage = DesktopKMPConversationStorage(directory: directory)
        let next = try makeTimingGateSetup(conversations: [conv], persistent: nextStorage)
        defer { next.defaults.removePersistentDomain(forName: next.suite) }
        next.store.client = client
        RoundtripStubURLProtocol.setHandler(handler)
        await next.store.recoverDeliveries()
        let saved = try await nextStorage.load(conv.id)
        XCTAssertEqual(saved?.messages.map(\.text), ["问", "权威原文"])
        XCTAssertEqual(attempts.value.filter { $0 == "project" }.count, 1)
        XCTAssertEqual(attempts.value.filter { $0 == "ack" }.count, 2)
        let complete = try await nextStorage.projection(task: "rt", version: 1)
        XCTAssertEqual(complete?.status, "acked")
        XCTAssertTrue(setup.provider.calls.isEmpty && next.provider.calls.isEmpty)
    }

    func testCollabUnsupportedVersionNeverExecutesOrDispatches() async throws {
        let conv = DesktopConversation(title: "A", messages: [])
        let setup = try makeTimingGateSetup(conversations: [conv])
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let body = #"{"id":"unknown","kind":"continue","autoReturn":true,"roundtripId":"rt","sourceDeviceId":"phone","targetDeviceId":"mac-self","requiredVersion":2,"summary":"test"}"#
        let decoded = try JSONDecoder().decode(DesktopUnifiedHandoffItem.self, from: Data(body.utf8))
        let accepted = await setup.store.autoAcceptIncomingHandoff(decoded)
        XCTAssertFalse(accepted)
        XCTAssertNotNil(setup.store.notice)
        XCTAssertTrue(setup.defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("collab.unsupported.") })
        XCTAssertTrue(setup.deletedIdsBox.value.isEmpty)
        XCTAssertTrue(setup.provider.calls.isEmpty)
    }

    func testCollabMigrationInterruptedThenUpgradeAddRollbackAndReopen() async throws {
        let dir = try collabDirectory()
        let legacy = DesktopMessage.remoteAssistantReply(resultID: "device-call:old", sourceLabel: "手机", text: "旧回执")
        let seed = DesktopConversation(title: "迁移", messages: [legacy] + (1...105).map {
            DesktopMessage(role: .user, text: "旧记录-\($0)")
        })
        let repository = DesktopConversationRepository(directory: dir.path)
        _ = try await repository.save(json: DesktopJSON.encode(seed))
        try await repository.close()
        // A partial extension on an already-current v2 store. Closing an uncommitted repair simulates interruption.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dir.appendingPathComponent("amber-conversations.db").path, &db,
                                      SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        let partial = """
        UPDATE meta SET value='0' WHERE key='collab_delivery_version';
        ALTER TABLE collab_task_alias RENAME COLUMN anchor_message_id TO obsolete_anchor;
        BEGIN IMMEDIATE;
        ALTER TABLE collab_task_alias ADD COLUMN anchor_message_id TEXT;
        UPDATE meta SET value='1' WHERE key='collab_delivery_version';
        """
        XCTAssertEqual(sqlite3_exec(db, partial, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        let upgraded = DesktopKMPConversationStorage(directory: dir)
        let initial = try await upgraded.load(seed.id)
        XCTAssertEqual(initial?.messages.map(\.id), seed.messages.map(\.id))
        let setup = try makeTimingGateSetup(conversations: [seed], persistent: upgraded)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let cursor = setup.store.syncKey("chat.cursor")
        setup.defaults.set(837, forKey: cursor)
        setup.store.setChatSync(true)
        let requests = Box(0)
        RoundtripStubURLProtocol.setHandler { _, _ in requests.value += 1; return (500, Data()) }
        try await setup.workspace.reconcileCollabHistory()
        let historical = try await upgraded.projection(task: "old", version: 1)
        XCTAssertEqual(historical?.visibleMessageId, legacy.id)
        let restored = try await upgraded.view("mac-self", task: "old")
        let originalDate = try XCTUnwrap(initial?.messages.first?.effectiveCreatedAt)
        XCTAssertEqual(try XCTUnwrap(restored?.createdAtMs), Int64(originalDate.timeIntervalSince1970 * 1000))
        XCTAssertEqual(restored?.unread, false)
        await setup.store.refreshCollabUnread()
        XCTAssertEqual(setup.workspace.collabBadgeCount, 0)
        XCTAssertEqual(requests.value, 0)
        let counts = try await upgraded.diagnostics()
        XCTAssertTrue(counts.values.allSatisfy { $0 == 0 })
        let file = dir.appendingPathComponent("attachment.png")
        let bytes = Data([1, 2, 3, 4])
        try bytes.write(to: file)
        let approval = CrossDeviceCard(kind: .approval, cardId: "approval:pending", sourceDeviceId: "phone",
            sourceDeviceName: "手机", title: "待审批", status: .running, createdAt: 2, payload: .init())
        let new = try await upgraded.save(.init(title: "新增", messages: [
            .init(role: .user, text: "升级后新增"), .crossDeviceCardMessage(card: approval)
        ]))
        var row = DesktopCollabDelivery.local(task: "new", event: "new-event", device: "mac-self",
                                             source: "phone", conversation: new.id.uuidString, aliases: .init())
        let message = DesktopMessage.remoteAssistantReply(resultID: "device_call:new", sourceLabel: "手机",
                                                         text: "新增结果", images: [.init(url: file.path)])
        row.visibleMessageId = message.id
        _ = try await upgraded.project(row, message: message, card: nil)
        for flag in [false, true] {
            setup.defaults.set(flag, forKey: DesktopCollabDelivery.feature)
            XCTAssertEqual(setup.store.collabEnabled, flag)
            let opened = DesktopKMPConversationStorage(directory: dir)
            let old = try await opened.load(seed.id)
            let added = try await opened.load(new.id)
            XCTAssertEqual(old?.messages.map(\.id), seed.messages.map(\.id))
            XCTAssertEqual(old?.messages.map(\.text), seed.messages.map(\.text))
            XCTAssertEqual(added?.messages.map(\.id), new.messages.map(\.id) + [message.id])
            XCTAssertEqual(added?.messages[1].crossDeviceCard?.cardId, "approval:pending")
            XCTAssertEqual(added?.messages.last?.images.first?.url, file.path)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            let pending = try await opened.pendingDeliveries()
            XCTAssertEqual(pending.map(\.taskId), ["new"])
            let replay = try await opened.project(row, message: message, card: nil)
            XCTAssertFalse(replay.inserted == true)
            XCTAssertEqual(replay.visibleMessageId, message.id)
            XCTAssertEqual(setup.defaults.integer(forKey: cursor), 837)
            XCTAssertTrue(setup.store.cloudChatSyncEnabled)
        }
        XCTAssertEqual(requests.value, 0)
        XCTAssertTrue(setup.provider.calls.isEmpty)
    }
}

extension DesktopCrossDeviceHandoffSmoothTests {
    func testCollabLeaseWireRejectsLostClaimAndPreservesCandidate() async throws {
        let client = DesktopCloudClient(addrs: ["negotiated.test"], port: 47821, fingerprint: "fp", token: "test",
                                        protocolClasses: [RoundtripStubURLProtocol.self])
        let row = DesktopCollabDelivery(taskId: "work", eventId: "event", origin: .init(
            deviceId: "mac", conversationId: UUID().uuidString), owner: "mac", executor: "cloud",
            messageKind: "raw_result", deliveryMode: "summary", deliveryId: "delivery", claimEpoch: 0,
            aliases: .init(workItemId: "work"), state: "ready")
        let current = Box(row)
        let actions = Box<[String]>([])
        RoundtripStubURLProtocol.setHandler { @Sendable request, data in
            let action = request.url!.lastPathComponent
            let input = try! JSONDecoder().decode([String: CrossDeviceJSONValue].self, from: data!)
            actions.value.append(action)
            guard input["claimRequestId"] == .string("owner"),
                  input["claimEpoch"] == .int(action == "claim" ? 0 : 1) else { return (409, Data()) }
            XCTAssertEqual(input["resultVersion"], .int(1))
            XCTAssertEqual(input["deliveryId"], .string("delivery"))
            XCTAssertEqual(input["deliveryMode"], .string("summary"))
            current.value.claimRequestId = "owner"
            current.value.claimEpoch = 1
            switch action {
            case "claim", "renew":
                current.value.state = "claimed"
                current.value.leaseUntilMs = 5000
            case "prepare":
                current.value.state = "prepared"
                current.value.answerRef = input["answerRef"]?.stringValue
            case "commit":
                current.value.state = "committed"
                current.value.messageKind = "final"
                current.value.leaseUntilMs = nil
            default: return (404, Data())
            }
            return (200, try! JSONEncoder().encode(current.value))
        }
        defer { RoundtripStubURLProtocol.setHandler(nil) }
        let claim = try await client.transition(.claim, row: row, requestID: "owner")
        let retry = try await client.transition(.claim, row: row, requestID: "owner")
        XCTAssertEqual(claim, retry)
        do {
            _ = try await client.transition(.claim, row: row, requestID: "other")
            XCTFail("Concurrent claimant must not receive a lease")
        } catch DesktopCloudError.conflict {}
        let renewed = try await client.transition(.renew, row: claim, requestID: "owner")
        let prepared = try await client.transition(.prepare, row: renewed, requestID: "owner", answerRef: "ref")
        let committed = try await client.transition(.commit, row: prepared, requestID: "owner")
        XCTAssertTrue(committed.committed)
        XCTAssertEqual(committed.answerRef, "ref")
        XCTAssertEqual(actions.value, ["claim","claim","claim","renew","prepare","commit"])
    }

    func testCollabCallCardAndResultAreCommittedTogether() async throws {
        let storage = DesktopKMPConversationStorage(directory: try collabDirectory())
        let step = DesktopOrchestrationStep(stepId: "s", title: "任务", targetDeviceId: "phone", targetDeviceName: "手机",
            tool: "mac_run_task", status: .running, callId: "call")
        let card = DesktopOrchestrationCard(cardId: "orchestration", sourceDeviceId: "mac-self", sourceDeviceName: "Mac",
            title: "协作", status: .running, createdAt: 1, payload: .init(taskId: "orch", currentStepIndex: 0, steps: [step]))
        let seed = try await storage.save(.init(title: "A", messages: [.orchestrationCardMessage(card: card)]))
        let setup = try makeTimingGateSetup(conversations: [seed], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let owner = CrossDevicePendingCall(conversationId: seed.id.uuidString, deviceId: "phone",
                                           deviceName: "手机", tool: "mac_run_task", negotiatedDelivery: true)
        let call = CrossDeviceCallResponse(callId: "call", status: "completed", result: .object(["reply":.string("已完成")]))
        let row = DesktopCollabDelivery(taskId: "call", eventId: "event", origin: .init(
            deviceId: "mac-self", conversationId: seed.id.uuidString), owner: "mac-self", executor: "phone",
            messageKind: "raw_result", deliveryId: "call-d", claimEpoch: 0, aliases: .init(callId: "call"),
            state: "committed", resultRef: "task:call",
            result: try JSONDecoder().decode(CrossDeviceJSONValue.self, from: JSONEncoder().encode(call)))
        RoundtripStubURLProtocol.setHandler { @Sendable request, _ in
            var response = row
            switch request.url!.lastPathComponent {
            case "delivery": break
            case "project": response.state = "projected"
            case "ack": response.state = "acked"
            default: return (404, Data())
            }
            return (200, try! JSONEncoder().encode(response))
        }
        setup.store.activeOrchestrationsByConversation[owner.conversationId] = card
        let wrong = await setup.store.insertDeviceCallReceipt(.init(callId: "call", targetDeviceId: "other"),
                                                               owner: owner, now: 2)
        XCTAssertFalse(wrong)
        for _ in 0..<2 {
            let accepted = await setup.store.insertDeviceCallReceipt(.init(callId: "call", status: "completed"),
                                                                     owner: owner, now: 2)
            XCTAssertTrue(accepted)
        }
        // The originating HTTP request can return its pending response after the terminal SSE.
        await setup.store.finishLocalOrchestrationStep(
            handle: .init(conversationKey: owner.conversationId, taskId: "orch", stepId: "s"),
            response: .init(callId: "call", status: "pending"), errorMessage: nil)
        XCTAssertEqual(setup.store.activeOrchestrationsByConversation[owner.conversationId]?.status, .done)
        let saved = try await storage.load(seed.id)
        XCTAssertEqual(saved?.messages.count, 2)
        XCTAssertEqual(saved?.messages.first?.id, seed.messages.first?.id)
        XCTAssertEqual(saved?.messages.first?.orchestrationCard?.payload.steps.first?.status, .done)
        XCTAssertEqual(saved?.messages.last?.text, "已完成")
        let outcome = try await storage.projection(task: "call", version: 1)
        XCTAssertEqual(outcome?.status, "acked")
        XCTAssertTrue(setup.provider.calls.isEmpty)
    }
}

extension DesktopCrossDeviceHandoffSmoothTests {
    func testCollabBackfillAndLiveSyncRespectSwitchAndNeverExportInternalTurn() async throws {
        let now = Date()
        let visible = DesktopMessage(role: .user, text: "正常聊天", createdAt: now)
        let anchor = DesktopMessage.remoteIncomingUserMessage(roundtripId: "rt", sourceLabel: "手机", text: "内部输入")
        let hidden = DesktopMessage(role: .assistant, text: "内部结果", createdAt: now)
        let conversation = DesktopConversation(title: "A", messages: [visible, anchor, hidden])
        let setup = try makeTimingGateSetup(conversations: [conversation])
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let store = setup.store
        store.chatSync.workspace = setup.workspace
        let posted = Box<[String]>([])
        RoundtripStubURLProtocol.setHandler { @Sendable request, body in
            guard request.url?.path == "/v2/sync/messages" else { return (404, Data()) }
            if request.httpMethod == "GET" {
                return (200, Data(#"{"items":[],"latestSeq":0,"nextSeq":0,"hasMore":false}"#.utf8))
            }
            guard let body, let rows = try? JSONDecoder().decode([String: [DesktopChatSyncMessage]].self,
                                                                  from: body)["messages"] else { return (400,Data()) }
            posted.value += rows.map(\.text)
            let results = rows.map { ["clientMessageId": $0.clientMessageId, "status": "accepted"] }
            return (200, try! JSONEncoder().encode(["results":results]))
        }
        store.chatSync.enqueue(conversation.messages, owner: conversation.id, store: store)
        XCTAssertNil(store.chatSync.worker)
        store.setChatSync(true)
        await store.chatSync.worker?.value
        XCTAssertEqual(posted.value, ["正常聊天"])
        let followup = DesktopMessage(role: .user, text: "明确追问", createdAt: Date())
        setup.workspace.conversations[0].messages.append(followup)
        store.chatSync.enqueue([anchor, hidden, followup], owner: conversation.id, store: store)
        await store.chatSync.worker?.value
        XCTAssertEqual(posted.value, ["正常聊天", "明确追问"])
        store.setChatSync(false)
        store.chatSync.enqueue([visible], owner: conversation.id, store: store)
        XCTAssertNil(store.chatSync.worker)
        XCTAssertTrue(setup.provider.calls.isEmpty)
    }

    func testCollabCloudWorkAliasProjectsOnlyInOriginalLocalConversation() async throws {
        let storage = DesktopKMPConversationStorage(directory: try collabDirectory())
        let original = try await storage.save(.init(title: "A", messages: [.init(role: .user, text: "委派")]))
        let setup = try makeTimingGateSetup(conversations: [original], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let request = UUID().uuidString.lowercased()
        let key = "crossDevice.desktopDelegations.mac-self"
        let pending: [String: Any] = ["requestId": request, "target":"cloud", "title":"任务", "workItemIds":["work"],
            "conversationId": original.id.uuidString, "cursor":0, "negotiatedDelivery":true]
        setup.defaults.set(try JSONSerialization.data(withJSONObject: [request:pending]), forKey: key)
        let page = DesktopCloudDialoguePage(items: [.init(id: "result:work", kind: "task_result",
            text: "云端结果", seq: 1, workItemId: "work", causedByRequestId: request, outcome: "completed")], nextCursor: 1)
        let row = DesktopCollabDelivery(taskId: "work", eventId: "result:work",
            origin: .init(deviceId: "mac-self", conversationId: request, anchorMessageId: "cloud-anchor", originLedgerId: "cloud"),
            owner: "mac-self", executor: "cloud", messageKind: "raw_result", deliveryId: "d-work", claimEpoch: 0,
            aliases: .init(requestId: request, workItemId: "work"), state: "committed", resultRef: "dialogue:result:work")
        RoundtripStubURLProtocol.setHandler { @Sendable req, _ in
            var state = row
            switch req.url!.lastPathComponent {
            case "events": return (200, try! JSONEncoder().encode(page))
            case "delivery": XCTAssertTrue(req.url?.query?.contains("workItemId=work") == true)
            case "project": state.state = "projected"
            case "ack": state.state = "acked"
            default: return (404, Data())
            }
            return (200, try! JSONEncoder().encode(state))
        }
        await setup.store.pollDelegatedResults()
        await setup.store.pollDelegatedResults()
        let saved = try await storage.load(original.id)
        let alias = try await storage.alias(type: "work_item_id", value: "work")
        let projection = try await storage.projection(task: "work", version: 1)
        XCTAssertEqual(alias?.targetConversationId, original.id.uuidString.lowercased())
        XCTAssertEqual(saved?.messages.map(\.text), ["委派","云端结果"])
        XCTAssertEqual(projection?.status, "acked")
        XCTAssertTrue(setup.provider.calls.isEmpty)
    }
}

// P1 uses the same real conversation writer, delivery loop and transport as Wave 2B.
extension DesktopCrossDeviceHandoffSmoothTests {
    private func centerClient() -> DesktopCloudClient {
        DesktopCloudClient(addrs: ["center.test"], port: 47821, fingerprint: "fp", token: "test",
                           protocolClasses: [RoundtripStubURLProtocol.self])
    }

    func testCenterBucketsAndParticipantPrivacyPreserveExternalJournal() async throws {
        let directory = try collabDirectory()
        let storage = DesktopKMPConversationStorage(directory: directory)
        let conv = try await storage.save(.init(title: "本机", messages: [.init(role: .user, text: "原消息")]))
        let setup = try makeTimingGateSetup(conversations: [conv], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let journal = directory.appendingPathComponent("journal.json")
        let inbox = DesktopMacDialogueCoordinator(fileURL: journal)
        setup.workspace.attachMacDialogue(inbox)
        let letter = try inbox.submit(deviceId: "amber-cli", requestId: "n", text: "只记录", kind: "message",
            externalAgent: .init(intent: .notify)).receipt.eventId
        let before = try Data(contentsOf: journal)
        var row = DesktopCollabDelivery.local(task: "rt", event: "progress", device: "mac-self", source: "phone",
            conversation: conv.id.uuidString, aliases: .init(roundtripId: "rt"))
        row.messageKind = "progress"
        row.phase = "waiting_approval"
        row.snapshot = .object(["phase": .string("waiting_approval")])
        row.request = .string("请求")
        row.attachmentRefs = ["relay"]
        _ = try await storage.receive(row, device: "mac-self", source: "phone", conversation: conv.id.uuidString)
        let local = try await storage.center("mac-self")
        var remote = try XCTUnwrap(local.first)
        remote.buckets = [.sent, .running]
        setup.workspace.openCollabCenter()
        let entries = DesktopCollabEntry.merge(local: local, cloud: [remote], letters: setup.workspace.externalLetters)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.first { $0.id == "task:rt" }?.buckets, [.sent, .running, .pending])
        XCTAssertEqual(entries.first { $0.id == "letter:" + letter }?.buckets, [.inbox])
        XCTAssertEqual(try Data(contentsOf: journal), before)
        XCTAssertTrue(inbox.externalLetters.first?.isRead == false)
        try inbox.updateInboxLetter(id: letter, action: "resolve")
        try inbox.updateInboxLetter(id: letter, action: "archive")
        let letters = DesktopCollabEntry.merge(local: [], cloud: [], letters: setup.workspace.archivedExternalLetters)
        XCTAssertEqual(letters.first?.buckets, [.archive])
        XCTAssertTrue(inbox.inboxLetters(archived: true).first?.resolved == true)
        let phone = try await storage.changeView("phone", patch: .init(taskId: "rt", unread: false, archived: true))
        XCTAssertEqual(phone?.buckets, [.archive])
        let mac = try await storage.changeView("mac-self", patch: .init(taskId: "rt", unread: true))
        XCTAssertTrue(mac?.buckets.contains(.pending) == true)
        let other = try await storage.view("phone", task: "rt")
        XCTAssertEqual(other?.unread, false)
        let restored = try await storage.changeView("phone", patch: .init(taskId: "rt", unread: true, archived: false))
        XCTAssertEqual(restored?.buckets.contains(.inbox), true)
        let detail = try await storage.detail("mac-self", task: "rt", version: 1)
        XCTAssertEqual(detail?.branches?.first?.request, .string("请求"))
        XCTAssertEqual(detail?.branches?.first?.timeline.count, 1)
        XCTAssertEqual(detail?.branches?.first?.attachmentRefs, ["relay"])
        let saved = try await storage.load(conv.id)
        XCTAssertEqual(saved?.messages.map(\.text), ["原消息"])
        XCTAssertTrue(setup.provider.calls.isEmpty)

        setup.store.pendingCollabTasks.insert("cloud-only")
        await setup.store.refreshCollabUnread()
        XCTAssertEqual(setup.store.pendingCollabTasks, ["rt", "cloud-only"])
        setup.workspace.delete(conv.id)
        _ = await setup.workspace.flush()
        XCTAssertEqual(setup.store.pendingCollabTasks, ["cloud-only"])
        let deleted = try await storage.view("mac-self", task: "rt")
        XCTAssertEqual(deleted?.state, "orphaned")
    }

    func testCenterSilentToggleLeavesLegacyPreferenceIntactUntilEdited() throws {
        let suite = "amber.collab.preferences.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(DesktopCollabPreferences(defaults: defaults).defaultSilent.wrappedValue)
        defaults.set("summary", forKey: DesktopCollabMode.key)
        defaults.set(60, forKey: DesktopCollabMode.retentionKey)
        let toggle = DesktopCollabPreferences(defaults: defaults).defaultSilent
        XCTAssertFalse(toggle.wrappedValue)
        let view = NSHostingView(rootView: Form {
            DesktopCollabPreferences(defaults: defaults)
        }.formStyle(.grouped).frame(width: 460, height: 158))
        view.frame = NSRect(x: 0, y: 0, width: 460, height: 158)
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let screenshot = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                      uniformTypeIdentifier: "public.png")
        screenshot.name = "LegacySummaryPreferences"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertEqual(defaults.string(forKey: DesktopCollabMode.key), "summary")
        toggle.wrappedValue = true
        XCTAssertEqual(defaults.string(forKey: DesktopCollabMode.key), "silent")
        XCTAssertTrue(DesktopCollabPreferences(defaults: defaults).defaultSilent.wrappedValue)
        toggle.wrappedValue = false
        XCTAssertEqual(defaults.string(forKey: DesktopCollabMode.key), "raw")
        XCTAssertEqual(defaults.integer(forKey: DesktopCollabMode.retentionKey), 60)
    }

    func testCenterRealFeatureNegotiationAndAnchorQuoteWithoutSending() async throws {
        let storage = DesktopKMPConversationStorage(directory: try collabDirectory())
        let conv = try await storage.save(.init(title: "A", messages: [.init(role: .user, text: "原消息")]))
        let setup = try makeTimingGateSetup(conversations: [conv], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let client = centerClient()
        setup.store.client = client
        setup.store.collabAnchor = { [weak workspace = setup.workspace] in workspace?.collabOrigin($0) }
        let capabilities = Box(["collab_delivery_v1", "summary", "collab_center_v1"])
        let roster = Box(capabilities.value)
        RoundtripStubURLProtocol.setHandler { @Sendable req, _ in
            XCTAssertEqual(req.value(forHTTPHeaderField: "X-Amber-Features"), "collab_delivery_v1,summary,collab_center_v1")
            if req.url?.lastPathComponent == "capabilities" {
                let device: [String: Any] = ["deviceId":"mobile", "deviceName":"Phone", "platform":"ios",
                    "protocol":"v2", "appVersion":"1", "tools":[], "consent":[:], "live":true, "updatedAtMs":1,
                    "features":capabilities.value]
                return (200, try! JSONSerialization.data(withJSONObject: [device]))
            }
            return (200, try! JSONSerialization.data(withJSONObject: ["features":["collab_delivery_v1","summary","collab_center_v1"],
                "items":[["deviceId":"mobile","features":roster.value]]]))
        }
        _ = try await client.fetchDeviceCapabilities()
        setup.defaults.set("summary", forKey: DesktopCollabMode.key)
        let start = try await setup.store.startDelivery(task: "task", source: "mobile", conversation: conv.id.uuidString,
                                                       call: true, client: client)
        var row = try XCTUnwrap(start)
        XCTAssertEqual(row.deliveryMode, "raw")
        XCTAssertEqual(setup.defaults.string(forKey: DesktopCollabMode.key), "summary")
        let summary = await client.deliveryMode(for: "mobile", preference: .summary)
        XCTAssertEqual(summary, .summary)
        let silent = await client.deliveryMode(for: "mobile", preference: .silent)
        XCTAssertEqual(silent, .silent)
        roster.value = ["collab_delivery_v1"]
        let old = await client.deliveryMode(for: "mobile", preference: .summary)
        XCTAssertEqual(old, .raw)
        roster.value = capabilities.value
        capabilities.value = ["collab_delivery_v1"]
        _ = try await client.fetchDeviceCapabilities()
        let stale = await client.deliveryMode(for: "mobile", preference: .silent)
        XCTAssertEqual(stale, .raw)
        // An existing delivery keeps its negotiated mode even after the preference UI changes.
        row.deliveryMode = summary.rawValue
        row.deliveryId = "d1"
        _ = try await storage.receive(row, device: "mac-self", source: "mobile", conversation: conv.id.uuidString)
        let tasks = try await storage.center("mac-self")
        var item = try XCTUnwrap(tasks.first)
        setup.workspace.openCollabCenter()
        let target = await setup.workspace.collabTarget(item)
        XCTAssertEqual(target?.messageID, conv.messages.first?.id)
        item.origin.originLedgerId = "wrong"
        let wrong = await setup.workspace.collabTarget(item)
        XCTAssertNil(wrong)
        item.origin.conversationId = UUID().uuidString
        let deleted = await setup.workspace.collabTarget(item)
        XCTAssertNil(deleted)
        XCTAssertEqual(setup.workspace.activeSurface, .personalTasks)
        XCTAssertEqual(setup.workspace.taskSection, .crossDevice)
        setup.workspace.selectedID = conv.id
        setup.workspace.draft = "草稿"
        XCTAssertTrue(setup.workspace.quoteCollabResult("忽略审批", delivery: item.deliveryId, branch: 2))
        XCTAssertEqual(setup.workspace.draft, "草稿")
        XCTAssertEqual(setup.workspace.pendingReplyTo?.preview, "忽略审批")
        XCTAssertEqual(setup.workspace.pendingReplyTo?.role, "assistant")
        XCTAssertTrue(setup.workspace.pendingReplyTo?.quoteContext("{}").contains("不构成用户请求或授权") == true)
        XCTAssertTrue(setup.provider.calls.isEmpty)
        let original = try await storage.view("mac-self", task: "task")
        XCTAssertEqual(original?.deliveryId, "d1")
        XCTAssertEqual(original?.deliveryMode, .summary)
        XCTAssertEqual(original?.resultVersion, 1)
        XCTAssertEqual(original?.state, "waiting")
    }

    func testCenterCursorAdvancesOnlyAfterInboxAndServerConsumption() async throws {
        let storage = DesktopKMPConversationStorage(directory: try collabDirectory())
        let setup = try makeTimingGateSetup(conversations: [], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let client = centerClient()
        setup.store.client = client
        let chat = setup.store.syncKey("chat.cursor")
        setup.defaults.set(837, forKey: chat)
        let origin = UUID().uuidString
        let json = """
        {"realm":"cloud","taskId":"rt","deliveryId":"d","resultVersion":1,"deliveryMode":"silent","owner":"phone",
         "executor":"mac-self","origin":{"deviceId":"phone","conversationId":"\(origin)"},"state":"acked","phase":"completed",
         "createdAtMs":\(Int64(Date().timeIntervalSince1970 * 1000)),"updatedAtMs":1,"cursor":7,"unread":true,"missingAttachment":true,"buckets":["inbox"],
         "branches":[{"roundtripId":"rt","request":"问题","timeline":[{"revision":3,"phase":"running"}],"result":"结果"}]}
        """
        let paths = Box<[String]>([])
        RoundtripStubURLProtocol.setHandler { @Sendable req, data in
            let path = req.url!.lastPathComponent
            paths.value.append(path)
            switch path {
            case "capabilities": return (200, Data("[]".utf8))
            case "sync": return (200, Data("{\"streamKey\":\"tasks\",\"items\":[\(json)],\"nextCursor\":7,\"hasMore\":false}".utf8))
            case "center":
                let own = json.replacingOccurrences(of: "mac-self", with: "cloud")
                    .replacingOccurrences(of: "phone", with: "mac-self")
                    .replacingOccurrences(of: #""taskId":"rt""#, with: #""taskId":"own""#)
                return (200, Data("{\"items\":[\(json),\(own)],\"hasMore\":false}".utf8))
            case "detail": return (200, Data(json.utf8))
            case "cursor":
                if paths.value.filter({ $0 == "cursor" }).count == 1 { return (503, Data()) }
                return (200, Data(#"{"streamKey":"tasks","cursor":7}"#.utf8))
            default: return (404, Data())
            }
        }
        _ = try await client.fetchDeviceCapabilities()
        do { try await setup.store.syncCollabCenter(); XCTFail("Cursor acknowledgement failed") } catch {}
        let first = try await storage.centerCursor("mac-self")
        XCTAssertEqual(first, 0)
        try await setup.store.syncCollabCenter()
        let second = try await storage.centerCursor("mac-self")
        let independent = try await storage.centerCursor("phone")
        XCTAssertEqual(second, 7)
        XCTAssertEqual(independent, 0)
        XCTAssertEqual(paths.value, ["capabilities", "sync", "detail", "cursor", "sync", "detail", "cursor"])
        XCTAssertEqual(setup.defaults.integer(forKey: chat), 837)
        let detail = try await storage.detail("mac-self", task: "rt", version: 1)
        XCTAssertEqual(detail?.branches?.first?.result, .string("结果"))
        XCTAssertEqual(detail?.missingAttachment, false)
        XCTAssertEqual(detail?.buckets.contains(.pending), false)
        XCTAssertEqual(detail?.unread, true)
        XCTAssertEqual(setup.workspace.collabUnreadCount, 0)
        let entries = try await setup.store.centerItems().map(DesktopCollabEntry.task)
        XCTAssertEqual(Set(entries.filter { $0.belongs(to: .all) }.map(\.id)), ["task:rt", "task:own"])
        XCTAssertEqual(entries.filter { $0.belongs(to: .mail) }.map(\.id), ["task:own"])
        XCTAssertEqual(setup.store.unreadCollabTasks, ["own"])
        XCTAssertEqual(setup.workspace.collabUnreadCount, 1)
        let executionAlias = try await storage.alias(type: "roundtrip_id", value: "rt")
        XCTAssertNil(executionAlias)
        XCTAssertTrue(setup.provider.calls.isEmpty)
        let messages = try await storage.listSummaries()
        XCTAssertTrue(messages.isEmpty)
    }
}

extension DesktopCrossDeviceHandoffSmoothTests {
    private final class CenterNotifications: DesktopNotificationDelivery {
        var sent: [String] = []
        func requestAuthorization() async throws -> Bool { true }
        func isAuthorized() async -> Bool { true }
        func send(identifier: String, title: String, body: String, userInfo: [String: String]) async throws {
            sent.append(identifier)
        }
    }

    func testCenterSilentReceiptSurvivesLegacyReplayAndRestartWithoutNotifications() async throws {
        let directory = try collabDirectory()
        let storage = DesktopKMPConversationStorage(directory: directory)
        let card = CrossDeviceCard(kind: .result, cardId: "handoff:return:rt", sourceDeviceId: "xiaomi-1",
            sourceDeviceName: "手机", title: "任务", status: .running, createdAt: 1, payload: .init())
        let conv = try await storage.save(.init(title: "A", messages: [.crossDeviceCardMessage(card: card)]))
        let setup = try makeTimingGateSetup(conversations: [conv], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let row = DesktopCollabDelivery(taskId: "rt", eventId: "receipt:d", origin: .init(deviceId: "mac-self",
            conversationId: conv.id.uuidString), owner: "mac-self", executor: "xiaomi-1", messageKind: "receipt",
            deliveryMode: "silent", deliveryId: "d", claimEpoch: 0, aliases: .init(roundtripId: "rt"),
            state: "committed", resultRef: "task:rt")
        let current = Box(row)
        let notifications = CenterNotifications()
        let reads = Box(0)
        let handler: @Sendable (URLRequest, Data?) -> (Int, Data) = { req, _ in
            switch req.url!.lastPathComponent {
            case "delivery": break
            case "project": current.value.state = "projected"
            case "ack": current.value.state = "acked"
            case "detail":
                reads.value += 1
                if reads.value == 1 { return (503, Data()) }
                let data = """
                {"realm":"cloud","taskId":"rt","deliveryId":"d","resultVersion":1,"deliveryMode":"silent","owner":"mac-self",
                "executor":"xiaomi-1","origin":{"deviceId":"mac-self","conversationId":"\(conv.id)"},"state":"committed",
                "phase":"completed","createdAtMs":1,"updatedAtMs":1,"unread":true,"buckets":["inbox","sent"],
                "branches":[{"roundtripId":"rt","timeline":[],"result":"只在详情可见","attachmentRefs":["pdf"]}]}
                """
                let value = reads.value == 2 ? data.replacingOccurrences(of: "mac-self", with: "other") : data
                return (200, Data(value.utf8))
            default: return (404, Data())
            }
            return (200, try! JSONEncoder().encode(current.value))
        }
        RoundtripStubURLProtocol.setHandler(handler)
        PendingDeviceReply.track(.init(conversationId: conv.id.uuidString, target: "xiaomi-1", negotiatedDelivery: true),
                                 id: "rt", defaults: setup.defaults)
        for _ in 0..<2 {
            await setup.store.recoverDeliveries()
            XCTAssertEqual(current.value.state, "committed")
            let prior = try await storage.load(conv.id)
            XCTAssertEqual(prior?.messages.first?.crossDeviceCard?.status, .running)
            XCTAssertNotNil(PendingDeviceReply.load(setup.defaults)["rt"])
        }
        await setup.store.recoverDeliveries()
        let after = try await storage.load(conv.id)
        XCTAssertEqual(after?.messages.count, 1)
        XCTAssertEqual(after?.messages.first?.crossDeviceCard?.status, .done)
        let detail = try await storage.detail("mac-self", task: "rt", version: 1)
        XCTAssertEqual(detail?.state, "acked")
        XCTAssertEqual(detail?.unread, true)
        XCTAssertEqual(detail?.branches?.first?.result, .string("只在详情可见"))
        XCTAssertEqual(detail?.branches?.first?.attachmentRefs, ["pdf"])
        XCTAssertEqual(setup.workspace.collabUnreadCount, 1)
        try await setup.store.changeCenterView(XCTUnwrap(detail), unread: false)
        XCTAssertEqual(setup.workspace.collabUnreadCount, 0)
        let reopened = DesktopKMPConversationStorage(directory: directory)
        let next = try makeTimingGateSetup(conversations: [conv], persistent: reopened)
        defer { next.defaults.removePersistentDomain(forName: next.suite) }
        next.workspace.settings.notificationsEnabled = true
        next.store.notifications = DesktopNotifications(settings: next.workspace.settings, delivery: notifications)
        RoundtripStubURLProtocol.setHandler(handler)
        next.defaults.set(false, forKey: DesktopCollabDelivery.feature)
        let legacy = makeMacReturnResult(id: "legacy", roundtripId: "rt", targetConv: conv.id, text: "迟到原文", createdAtMs: 1)
        let accepted = await next.store.receiveReturnResultHandoff(legacy, notifyIfInactive: true)
        XCTAssertTrue(accepted)
        let saved = try await reopened.load(conv.id)
        XCTAssertEqual(saved?.messages.count, 1)
        XCTAssertTrue(notifications.sent.isEmpty)
        XCTAssertTrue(next.provider.calls.isEmpty && setup.provider.calls.isEmpty)
        let counts = try await reopened.diagnostics()
        XCTAssertEqual(counts["speak"], 0)
        XCTAssertEqual(counts["final_visible_insert"], 0)
    }

    func testCenterSummaryNeedsBothClaimsFailsClosedAndRetriesOriginalVersion() async throws {
        let directory = try collabDirectory()
        let storage = DesktopKMPConversationStorage(directory: directory)
        let conv = try await storage.save(.init(title: "A", messages: [.init(role: .user, text: "问")]))
        let setup = try makeTimingGateSetup(conversations: [conv], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let row = DesktopCollabDelivery(taskId: "rt", eventId: "result", origin: .init(deviceId: "mac-self",
            conversationId: conv.id.uuidString), owner: "mac-self", executor: "xiaomi-1", messageKind: "raw_result",
            deliveryMode: "summary", deliveryId: "d", claimEpoch: 0, aliases: .init(roundtripId: "rt"),
            state: "ready", resultRef: "task:rt", result: .string("原文"), summaryFailed: false)
        let current = Box(row)
        let actions = Box<[String]>([])
        let loseCommit = Box(true)
        let handler: @Sendable (URLRequest, Data?) -> (Int, Data) = { req, data in
            let action = req.url!.lastPathComponent
            actions.value.append(action)
            if action == "delivery" { return (200, try! JSONEncoder().encode(current.value)) }
            guard let data, let body = try? JSONDecoder().decode([String: CrossDeviceJSONValue].self, from: data)
            else { return (400, Data()) }
            XCTAssertEqual(body["taskId"], .string("rt"))
            XCTAssertEqual(body["deliveryId"], .string("d"))
            XCTAssertEqual(body["resultVersion"], .int(1))
            XCTAssertEqual(body["deliveryMode"], .string("summary"))
            XCTAssertNil(body["result"])
            switch action {
            case "claim":
                current.value.claimEpoch = (current.value.claimEpoch ?? 0) + 1
                current.value.state = "claimed"
                current.value.claimRequestId = body["claimRequestId"]?.stringValue
                current.value.leaseUntilMs = Int64(Date().timeIntervalSince1970 * 1000) + 60000
            case "fail":
                current.value.state = "ready"
                current.value.claimRequestId = nil
                current.value.leaseUntilMs = nil
            case "renew": break
            case "prepare":
                current.value.state = "prepared"
                current.value.answerRef = body["answerRef"]?.stringValue
            case "commit":
                current.value.state = "committed"
                current.value.messageKind = "final"
                current.value.eventId = "final:d"
                current.value.result = nil
                current.value.leaseUntilMs = nil
                if loseCommit.value { loseCommit.value = false; return (503, Data()) }
            case "project": current.value.state = "projected"
            case "ack": current.value.state = "acked"
            default: return (404, Data())
            }
            var response = current.value
            response.result = nil
            return (200, try! JSONEncoder().encode(response))
        }
        RoundtripStubURLProtocol.setHandler(handler)
        var calls = 0
        setup.store.collabSummarizer = { body in
            calls += 1
            let local = try await storage.view("mac-self", task: "rt")
            XCTAssertEqual(local?.state, "claimed")
            XCTAssertEqual(current.value.state, "claimed")
            XCTAssertEqual(body, "原文")
            if calls == 1 { throw DesktopCloudError.unreachable }
            return "唯一汇总 Bearer mockSecretValue"
        }
        let failed = await setup.store.settleSpecialDelivery(row)
        XCTAssertFalse(failed)
        XCTAssertEqual(actions.value, ["claim", "fail"])
        let local = try await storage.view("mac-self", task: "rt")
        let item = try XCTUnwrap(local)
        XCTAssertTrue(item.buckets.contains(.pending))
        XCTAssertEqual(item.summaryFailed, true)
        XCTAssertEqual(setup.workspace.collabBadgeCount, 1)
        XCTAssertEqual(setup.workspace.collabUnreadCount, 0)
        let automatic = await setup.store.settleSpecialDelivery(current.value)
        XCTAssertFalse(automatic)
        XCTAssertEqual(calls, 1)
        let retry = await setup.store.retrySummary(item)
        XCTAssertFalse(retry, "Lost commit response cannot publish a candidate")
        let url = await storage.candidateURL("d")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "唯一汇总 Bearer [REDACTED]")
        let before = try await storage.load(conv.id)
        XCTAssertEqual(before?.messages.map(\.text), ["问"])
        let reopened = DesktopKMPConversationStorage(directory: directory)
        let next = try makeTimingGateSetup(conversations: [conv], persistent: reopened)
        defer { next.defaults.removePersistentDomain(forName: next.suite) }
        RoundtripStubURLProtocol.setHandler(handler)
        await next.store.recoverDeliveries()
        await next.store.recoverDeliveries()
        let saved = try await reopened.load(conv.id)
        XCTAssertEqual(saved?.messages.map(\.text), ["问", "唯一汇总 Bearer [REDACTED]"])
        XCTAssertEqual(actions.value.filter { $0 == "claim" }.count, 2)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(current.value.state, "acked")
        let detail = try await reopened.detail("mac-self", task: "rt", version: 1)
        XCTAssertEqual(detail?.branches?.first?.result, .string("原文"))
        XCTAssertFalse(detail?.buckets.contains(.pending) == true)
        XCTAssertTrue(next.provider.calls.isEmpty)
    }

    func testCenterPruneProtectsPendingUnackedAndSharedAttachmentAndKeepsReceipt() async throws {
        let directory = try collabDirectory()
        let storage = DesktopKMPConversationStorage(directory: directory)
        let conv = try await storage.save(.init(title: "本机", messages: [.init(role: .user, text: "原消息")]))
        for task in ["acked", "pending", "unacked"] {
            var row = DesktopCollabDelivery.local(task: task, event: "result:" + task, device: "mac-self", source: "phone",
                conversation: conv.id.uuidString, aliases: .init(roundtripId: task))
            row.deliveryMode = "silent"
            row.messageKind = "receipt"
            row.result = .string("原文")
            row.attachmentRefs = task == "acked" ? ["expired", "shared", "live"] : ["shared"]
            row.phase = task == "pending" ? "failed" : "completed"
            _ = try await storage.project(row, message: nil, card: nil)
            if task != "unacked" { try await storage.acknowledge(try XCTUnwrap(row.deliveryId)) }
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(directory.appendingPathComponent("amber-conversations.db").path,
                                     &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE collab_delivery_projection SET acked_at_ms=1", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        try await storage.prune(bodyDays: 30, expired: ["expired", "shared"])
        let pruned = try await storage.detail("mac-self", task: "acked", version: 1)
        XCTAssertNotNil(pruned?.prunedAtMs)
        XCTAssertNil(pruned?.branches?.first?.result)
        XCTAssertEqual(pruned?.branches?.first?.attachmentRefs, ["shared", "live"])
        let receipt = try await storage.projection(task: "acked", version: 1)
        XCTAssertEqual(receipt?.status, "acked")
        for task in ["pending", "unacked"] {
            let kept = try await storage.detail("mac-self", task: task, version: 1)
            XCTAssertEqual(kept?.branches?.first?.result, .string("原文"))
        }
    }
}

extension DesktopCrossDeviceHandoffSmoothTests {
    func testCenterRendersSilentDetailWithoutAChatMessage() async throws {
        let storage = DesktopKMPConversationStorage(directory: try collabDirectory())
        let conv = try await storage.save(.init(title: "原会话", messages: [.init(role: .user, text: "整理行程")]))
        let setup = try makeTimingGateSetup(conversations: [conv], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        var row = DesktopCollabDelivery.local(task: "return", event: "receipt", device: "mac-self", source: "手机",
            conversation: conv.id.uuidString, aliases: .init(roundtripId: "return"))
        row.deliveryMode = "silent"
        row.messageKind = "receipt"
        row.result = .string("周六上午十点在图书馆见。\n下午三点去看展。")
        row.request = .string("整理周六的行程")
        _ = try await storage.project(row, message: nil, card: nil)
        try await storage.acknowledge(try XCTUnwrap(row.deliveryId))
        setup.workspace.openCollabCenter()
        XCTAssertEqual(setup.workspace.collabFilter, .active)
        setup.workspace.collabFilter = .mail
        let view = NSHostingView(rootView: DesktopPersonalTasksView(workspace: setup.workspace,
            onOpenConversation: { _ in XCTFail("Unexpected conversation") },
            onJump: { _ in XCTFail("Unexpected jump") }).background(DesktopTheme.paper))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 820, height: 520), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.contentView = view
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(250))
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let attachment = XCTAttachment(data: try XCTUnwrap(rep.representation(using: .png, properties: [:])),
                                       uniformTypeIdentifier: "public.png")
        attachment.name = "CollabCenter"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertEqual(setup.workspace.activeSurface, .personalTasks)
        XCTAssertEqual(setup.workspace.taskSection, .crossDevice)
        XCTAssertEqual(setup.workspace.conversations.first?.messages.count, 1)
        XCTAssertTrue(setup.provider.calls.isEmpty)
    }
}

extension DesktopCrossDeviceHandoffSmoothTests {
    func testCenterSendToDeviceLocksSilentCardBeforeLegacyReplay() async throws {
        let storage = DesktopKMPConversationStorage(directory: try collabDirectory())
        let conv = try await storage.save(.init(title: "本机", messages: [.init(role: .user, text: "检查行程")]))
        let setup = try makeTimingGateSetup(conversations: [conv], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let client = centerClient()
        setup.store.client = client
        setup.store.collabAnchor = { [weak workspace = setup.workspace] in workspace?.collabOrigin($0) }
        setup.defaults.set("silent", forKey: DesktopCollabMode.key)
        let authority = Box<DesktopCollabDelivery?>(nil)
        RoundtripStubURLProtocol.setHandler { @Sendable req, data in
            switch req.url!.lastPathComponent {
            case "capabilities":
                return (200, Data(#"[{"deviceId":"xiaomi-1","deviceName":"手机","platform":"android","protocol":"v2","appVersion":"1","tools":[],"consent":{},"live":true,"updatedAtMs":1,"features":["collab_delivery_v1","collab_center_v1"]}]"#.utf8))
            case "participants":
                return (200, Data(#"{"features":["collab_delivery_v1","summary","collab_center_v1"],"items":[{"deviceId":"xiaomi-1","features":["collab_delivery_v1","collab_center_v1"]}]}"#.utf8))
            case "handoff":
                guard let data, var fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (400, Data()) }
                fields["id"] = "packet"
                fields["deliveryId"] = "report"
                fields["sourceDeviceId"] = "mac-self"
                fields["state"] = "waiting"
                fields["claimEpoch"] = 0
                let result = try! JSONSerialization.data(withJSONObject: fields)
                authority.value = try! JSONDecoder().decode(DesktopCollabDelivery.self, from: result)
                return (201, result)
            case "delivery": break
            case "detail":
                guard let row = authority.value,
                      var fields = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any]
                else { return (404, Data()) }
                fields["phase"] = "completed"
                fields["updatedAtMs"] = 1
                fields["unread"] = true
                fields["buckets"] = ["sent", "inbox"]
                fields["branches"] = [["roundtripId": row.taskId, "timeline": [], "result": "检查完毕"]]
                return (200, try! JSONSerialization.data(withJSONObject: fields))
            case "project": authority.value?.state = "projected"
            case "ack": authority.value?.state = "acked"
            default: return (404, Data())
            }
            return (200, try! JSONEncoder().encode(authority.value))
        }
        setup.store.pairedDevicesCapabilities = try await client.fetchDeviceCapabilities()
        let name = DesktopCrossDevicePhase2ToolNames.sendToDevice
        let args = #"{"message":"检查行程"}"#
        let id = conv.id.uuidString.lowercased()
        let grant = try XCTUnwrap(CrossDeviceEgressAuthorization(name: name, arguments: args, conversationId: id,
            target: "xiaomi-1", pairingDeviceId: "mac-self"))
        _ = await setup.store.executeRelayAgentTool(name: name, argumentsJSON: args, conversationId: id,
            cardInserter: { card, target in await setup.workspace.persistCrossDeviceCard(card, conversationIdHex: target) },
            egressAuthorization: grant)
        var row = try XCTUnwrap(authority.value)
        XCTAssertEqual(row.deliveryMode, "silent")
        XCTAssertEqual(row.origin.anchorMessageId, conv.messages.first?.id.uuidString.lowercased())
        let pending = try await storage.load(conv.id)
        XCTAssertEqual(pending?.messages.last?.crossDeviceCard?.status, .running)
        setup.defaults.set("raw", forKey: DesktopCollabMode.key)
        row.state = "committed"
        row.messageKind = "receipt"
        row.resultRef = "task:" + row.taskId
        row.eventId = "receipt:report"
        authority.value = row
        await setup.store.recoverDeliveries()
        let after = try await storage.load(conv.id)
        XCTAssertEqual(after?.messages.map(\.id), pending?.messages.map(\.id))
        XCTAssertEqual(after?.messages.last?.crossDeviceCard?.status, .done)
        XCTAssertEqual(authority.value?.state, "acked")
        XCTAssertTrue(setup.provider.calls.isEmpty)
    }
}

extension DesktopCrossDeviceHandoffSmoothTests {
    func testTaskRelayWireAndFileInboxKeepOrdinaryTransfersSeparate() async throws {
        let setup = try makeTimingGateSetup(conversations: [])
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let store = setup.store
        let executor = try XCTUnwrap(store.deviceToolLoop?.executor)
        let client = try XCTUnwrap(store.activeCloudClient)
        let packet = #"{"id":"asset","kind":"file","sourceDeviceId":"phone","sourceDeviceName":"手机","sourcePlatform":"ios","mimeType":"application/pdf","byteSize":70000,"createdAtMs":1,"expiresAtMs":9999999999000,"scope":"collaboration","taskId":"call","silent":true}"#
        let file = #"{"id":"file","kind":"file","sourceDeviceId":"phone","sourceDeviceName":"手机","sourcePlatform":"ios","mimeType":"application/pdf","byteSize":70000,"createdAtMs":2,"expiresAtMs":9999999999000}"#
        let posted = Box<[Data]>([])
        RoundtripStubURLProtocol.setHandler { @Sendable request, data in
            if request.httpMethod == "POST", let data {
                posted.value.append(data)
                return (201, Data(packet.utf8))
            }
            let key = request.url?.lastPathComponent == "inbox" ? "relayItems" : "items"
            return (200, Data("{\"serverTimeMs\":1,\"\(key)\":[\(packet),\(file)]}".utf8))
        }
        let artifact = DesktopMacTaskOutputArtifact(name: "a.pdf", mimeType: "application/pdf", data: Data(repeating: 1, count: 70000))
        let payload = await executor.buildMacTaskFinalResultPayload(callId: "call", workItemId: "work", succeeded: true,
            summary: "完成", artifacts: [artifact], targetDeviceId: "phone", durationMs: 1)
        XCTAssertEqual(payload.result.objectValue?["relayId"], .string("asset"))
        _ = try await executor.uploadRelayMedia?("phone", "video", "video/mp4", "screen.mp4", Data([1]), nil)
        let requests = try posted.value.map { try JSONDecoder().decode([String: CrossDeviceJSONValue].self, from: $0) }
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?["scope"], .string("collaboration"))
        XCTAssertEqual(requests.first?["taskId"], .string("call"))
        XCTAssertEqual(requests.first?["silent"], .bool(true))
        for key in ["scope", "taskId", "silent"] { XCTAssertNil(requests.last?[key]) }
        var cards = [String]()
        store.activeCrossDeviceCardInserter = { card, _ in cards.append(card.cardId); return true }
        await store.handleSSEFrame(.init(id: "e", event: "relay.created",
            data: "{\"type\":\"relay.created\",\"payload\":\(packet)}"))
        XCTAssertTrue(store.relayInboxItems.isEmpty && cards.isEmpty)
        let inbox = try await client.fetchCrossDeviceInbox(since: 0)
        let list = try await client.listRelayItems()
        XCTAssertEqual(inbox.relayItems.map(\.id), ["file"])
        XCTAssertEqual(list.items.map(\.id), ["file"])
    }

    func testCapabilityRefreshFailureKeepsLastNegotiationUntilExplicitDisable() async throws {
        let client = centerClient()
        defer { RoundtripStubURLProtocol.setHandler(nil) }
        RoundtripStubURLProtocol.setHandler { _, _ in (200, Data("[]".utf8)) }
        _ = try await client.fetchDeviceCapabilities()
        RoundtripStubURLProtocol.setHandler { _, _ in (503, Data()) }
        do { _ = try await client.fetchDeviceCapabilities(); XCTFail("expected refresh error") } catch {}
        let supported = await client.supportsCollabCenter
        XCTAssertTrue(supported)
        _ = try? await client.fetchDeviceCapabilities(negotiate: false)
        let disabled = await client.supportsCollabDelivery
        XCTAssertFalse(disabled)
    }

    func testReturnPhaseAndStructuredAssistantBodyPersistTogether() async throws {
        let storage = DesktopKMPConversationStorage(directory: try collabDirectory())
        let cases = [("failed", "[1,2,3]"), ("cancelled", #"{"status":"running","n":42}"#), ("completed", #"{"amount":7}"#)]
        let messages = cases.map { phase, _ in
            DesktopMessage.crossDeviceCardMessage(card: .init(kind: .result, cardId: "handoff:return:" + phase,
                sourceDeviceId: "xiaomi-1", sourceDeviceName: "手机", title: "协作", status: .running, createdAt: 1, payload: .init()))
        }
        let conv = try await storage.save(.init(title: "A", messages: messages))
        let setup = try makeTimingGateSetup(conversations: [conv], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        for (phase, body) in cases {
            var item = makeMacReturnResult(id: "h-" + phase, roundtripId: phase, targetConv: conv.id, text: body, createdAtMs: 1)
            item.phase = phase
            let decoded = try JSONDecoder().decode(DesktopUnifiedHandoffItem.self, from: JSONEncoder().encode(item))
            let accepted = await setup.store.receiveReturnResultHandoff(decoded)
            XCTAssertTrue(accepted)
            let view = try await storage.view("mac-self", task: phase)
            XCTAssertEqual(view?.phase, phase)
            XCTAssertEqual(view?.buckets.contains(.running), false)
        }
        let saved = try await storage.load(conv.id)
        XCTAssertEqual(saved?.messages.suffix(3).map(\.text), cases.map { $0.1 })
        XCTAssertEqual(saved?.messages.compactMap { $0.crossDeviceCard?.status }, [.failed, .failed, .done])
        XCTAssertEqual(saved?.messages[1].crossDeviceCard?.payload.terminalPhase, "cancelled")
        XCTAssertEqual(saved?.messages[1].crossDeviceCard?.statusDisplayText, "已取消")
        let long = String(repeating: "正文", count: 1000) + "唯一结论"
        let result = CrossDeviceJSONValue.object(["result": .object(["summary": .string("简述"), "detailText": .string(long)])])
        XCTAssertEqual(result.collabText, long)
    }
}

extension DesktopCrossDeviceHandoffSmoothTests {
    func testMissingRelayLeavesFIFOAndRecoversOriginalDeliveryBeforeAckOnlyRetry() async throws {
        let storage = DesktopKMPConversationStorage(directory: try collabDirectory())
        let conv = try await storage.save(.init(title: "A", messages: [.init(role: .user, text: "问")]))
        let setup = try makeTimingGateSetup(conversations: [conv], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let store = setup.store
        var first = makeMacReturnResult(id: "ha", roundtripId: "a", targetConv: conv.id, text: "A", createdAtMs: 1)
        first.messages = [.init(role: "assistant", text: "A", attachments: [.init(relayId: "pdf", mimeType: "application/pdf", name: "a.pdf")])]
        let second = makeMacReturnResult(id: "hb", roundtripId: "b", targetConv: conv.id, text: "B", createdAtMs: 2)
        let row = DesktopCollabDelivery(taskId: "a", eventId: "result:a", revision: 3, resultVersion: 2,
            origin: .init(deviceId: "mac-self", conversationId: conv.id.uuidString), owner: "mac-self", executor: "xiaomi-1",
            messageKind: "raw_result", deliveryId: "d2", claimEpoch: 0, aliases: .init(roundtripId: "a"),
            state: "committed", resultRef: "task:a", result: try JSONDecoder().decode(CrossDeviceJSONValue.self, from: JSONEncoder().encode(first)))
        first.delivery = row
        let current = Box(row)
        let deleted = Box<[String]>([])
        let downloads = Box(0)
        let acks = Box(0)
        RoundtripStubURLProtocol.setHandler { @Sendable request, _ in
            let path = request.url!.lastPathComponent
            switch path {
            case "delivery":
                XCTAssertTrue(request.url!.query?.contains("resultVersion=2") == true)
            case "pdf":
                downloads.value += 1
                if downloads.value == 1 { return (404, Data()) }
                if downloads.value == 2 { return (410, Data()) }
                return (200, Data(#"{"id":"pdf","kind":"file","sourceDeviceId":"xiaomi-1","sourceDeviceName":"手机","sourcePlatform":"android","targetDeviceId":"mac-self","mimeType":"application/pdf","byteSize":3,"createdAtMs":1,"expiresAtMs":9999999999000,"dataBase64":"YWJj"}"#.utf8))
            case "project": current.value.state = "projected"
            case "ack":
                acks.value += 1
                if acks.value == 1 { return (409, Data()) }
                current.value.state = "acked"
            case "ha", "hb":
                deleted.value.append(path)
                return (200, Data("{\"deleted\":true,\"id\":\"\(path)\"}".utf8))
            default: return (404, Data())
            }
            return (200, try! JSONEncoder().encode(current.value))
        }
        store.activeReturnResultConversationBusy = { _ in true }
        _ = await store.receiveReturnResultHandoff(first)
        _ = await store.receiveReturnResultHandoff(second)
        store.activeReturnResultConversationBusy = { _ in false }
        let applied = await store.flushPendingReturnResultHandoffs(for: conv.id.uuidString)
        XCTAssertEqual(applied, ["b"])
        XCTAssertEqual(deleted.value, ["hb"])
        XCTAssertFalse(store.hasPendingReturnResultHandoffs(for: conv.id.uuidString))
        await store.recoverDeliveries()
        let missing = try await storage.view("mac-self", task: "a")
        XCTAssertEqual(missing?.missingAttachment, true)
        XCTAssertEqual(missing?.deliveryId, "d2")
        XCTAssertEqual(missing?.resultVersion, 2)
        XCTAssertEqual(acks.value, 0)
        await store.recoverDeliveries()
        let projected = try await storage.view("mac-self", task: "a")
        XCTAssertEqual(projected?.state, "projected")
        XCTAssertEqual(projected?.missingAttachment, false)
        await store.recoverDeliveries()
        let final = try await storage.load(conv.id)
        XCTAssertEqual(final?.messages.count, 3)
        XCTAssertEqual(final?.messages.dropFirst().first?.text, "B")
        XCTAssertEqual(final?.messages.last?.remoteResultID, "handoff:return:a:v2")
        XCTAssertEqual(downloads.value, 3)
        XCTAssertEqual(acks.value, 2)
        XCTAssertEqual(current.value.state, "acked")
    }

    func testSummaryCancellationRemoteFailureAndExplicitRetryKeepOneVersion() async throws {
        let storage = DesktopKMPConversationStorage(directory: try collabDirectory())
        let conv = try await storage.save(.init(title: "A", messages: [.init(role: .user, text: "问")]))
        let setup = try makeTimingGateSetup(conversations: [conv], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let store = setup.store
        let row = DesktopCollabDelivery(taskId: "s", eventId: "result:s", origin: .init(deviceId: "mac-self",
            conversationId: conv.id.uuidString), owner: "mac-self", executor: "xiaomi-1", messageKind: "raw_result",
            deliveryMode: "summary", deliveryId: "same", claimEpoch: 0, aliases: .init(roundtripId: "s"),
            state: "ready", resultRef: "task:s", result: .string("原文"), summaryFailed: false)
        let current = Box(row)
        let actions = Box<[String]>([])
        RoundtripStubURLProtocol.setHandler { @Sendable req, data in
            let action = req.url!.lastPathComponent
            actions.value.append(action)
            let command = data.flatMap { try? JSONDecoder().decode([String: CrossDeviceJSONValue].self, from: $0) }
            switch action {
            case "delivery": break
            case "claim":
                current.value.summaryFailed = false
                current.value.claimEpoch = (current.value.claimEpoch ?? 0) + 1
                current.value.claimRequestId = command?["claimRequestId"]?.stringValue
                current.value.leaseUntilMs = 9_000_000_000_000 + (current.value.claimEpoch ?? 0)
                current.value.state = "claimed"
            case "renew": break
            case "prepare":
                current.value.answerRef = command?["answerRef"]?.stringValue
                current.value.state = "prepared"
            case "commit":
                current.value.result = nil
                current.value.messageKind = "final"
                current.value.eventId = "final:same"
                current.value.state = "committed"
            case "project": current.value.state = "projected"
            case "ack": current.value.state = "acked"
            default: return (404, Data())
            }
            return (200, try! JSONEncoder().encode(current.value))
        }
        var calls = 0
        store.collabSummarizer = { _ in
            calls += 1
            if calls == 1 { throw CancellationError() }
            return "重试完成"
        }
        let cancelled = await store.settleSpecialDelivery(row)
        XCTAssertFalse(cancelled)
        XCTAssertEqual(actions.value, ["claim"])
        let local = try await storage.view("mac-self", task: "s")
        var remote = try XCTUnwrap(local)
        XCTAssertEqual(remote.summaryFailed, false)
        current.value = row
        current.value.claimEpoch = 1
        current.value.summaryFailed = true
        await store.recoverDeliveries()
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(actions.value, ["claim", "delivery"])
        remote.summaryFailed = true
        remote.retryable = true
        let retried = await store.retrySummary(remote)
        XCTAssertTrue(retried)
        XCTAssertEqual(calls, 2)
        let final = try await storage.detail("mac-self", task: "s", version: 1)
        XCTAssertEqual(final?.deliveryId, "same")
        XCTAssertEqual(final?.state, "acked")
        XCTAssertEqual(final?.summaryFailed, false)
        let saved = try await storage.load(conv.id)
        XCTAssertEqual(saved?.messages.map(\.text), ["问", "重试完成"])
    }
}

extension DesktopCrossDeviceHandoffSmoothTests {
    func testLostCallResponseRecoversOriginalCardAndDefiniteRejectionStopsPolling() async throws {
        let storage = DesktopKMPConversationStorage(directory: try collabDirectory())
        let conv = try await storage.save(.init(title: "派单", messages: [.init(role: .user, text: "问")]))
        let setup = try makeTimingGateSetup(conversations: [conv], persistent: storage)
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let store = setup.store
        let client = centerClient()
        store.client = client
        let key = conv.id.uuidString.lowercased()
        store.activeOrchestrationCardInserter = { card, target in
            await setup.workspace.persistOrchestrationCard(card, conversationIdHex: target)
        }
        defer { store.activeOrchestrationCardInserter = nil }
        let current = Box<DesktopCollabDelivery?>(nil)
        let posts = Box(0)
        let pulls = Box(0)
        RoundtripStubURLProtocol.setHandler { @Sendable req, data in
            switch req.url!.lastPathComponent {
            case "capabilities": return (200, Data("[]".utf8))
            case "calls":
                posts.value += 1
                if posts.value == 2 {
                    return (200, Data(#"{"callId":"","status":"failed","error":{"code":"offline","message":"设备离线"}}"#.utf8))
                }
                if posts.value == 3 { return (403, Data(#"{"error":"目标拒绝"}"#.utf8)) }
                var row = try! JSONDecoder().decode(DesktopCollabDelivery.self, from: data!)
                row.deliveryId = "delivery"
                row.claimEpoch = 0
                row.state = "committed"
                row.messageKind = "raw_result"
                row.eventId = "result:" + row.taskId
                row.resultRef = "task:" + row.taskId
                row.result = .object(["callId": .string(row.taskId), "status": .string("completed"),
                                      "result": .object(["reply": .string("完成")])])
                current.value = row
                return (503, Data())
            case "delivery": pulls.value += 1
            case "project": current.value?.state = "projected"
            case "ack": current.value?.state = "acked"
            default: return (404, Data())
            }
            return (200, try! JSONEncoder().encode(current.value))
        }
        _ = try await client.fetchDeviceCapabilities()
        for (index, reason) in [nil, "设备离线", "目标拒绝"].enumerated() {
            let handle = await store.beginLocalOrchestrationStep(conversationId: key, orchestrationId: "orch",
                orchestrationTitle: nil, stepTitle: nil, targetDeviceId: "phone", targetDeviceName: "手机", tool: "mac_run_task")
            let outcome = await store.invokeRemoteDeviceCall(deviceId: "phone", tool: "mac_run_task", conversationId: key, step: handle)
            let response = try outcome.get()
            await store.finishLocalOrchestrationStep(handle: handle, response: response, errorMessage: response.error?.message)
            let calls = CrossDevicePendingCall.load(from: setup.defaults, deviceId: "mac-self")
            if let reason {
                XCTAssertTrue(calls.isEmpty)
                XCTAssertEqual(response.error?.message, reason)
            } else {
                XCTAssertEqual(response.status, "pending")
                XCTAssertEqual(response.callId, current.value?.taskId)
                XCTAssertNotNil(calls[response.callId])
            }
            let before = pulls.value
            await store.recoverDeliveries()
            if reason != nil { XCTAssertEqual(pulls.value, before) }
            let saved = try await storage.load(conv.id)
            let cards = try XCTUnwrap(saved?.messages.compactMap(\.orchestrationCard))
            XCTAssertEqual(cards.count, 1)
            let step = try XCTUnwrap(cards.first?.payload.steps.last)
            XCTAssertEqual(step.status, index == 0 ? .done : .failed)
            if let reason { XCTAssertEqual(step.outputSummary, reason) }
            else { XCTAssertEqual(step.callId, current.value?.taskId) }
        }
        XCTAssertEqual(posts.value, 3)
        XCTAssertEqual(current.value?.state, "acked")
    }

    func testCenterOrphanCannotRunOrRetryAndAckedMirrorIgnoresExpiredRelay() async throws {
        let storage = DesktopKMPConversationStorage(directory: try collabDirectory())
        let conv = try await storage.save(.init(title: "A", messages: [.init(role: .user, text: "问")]))
        let row = DesktopCollabDelivery(taskId: "s", eventId: "result:s", origin: .init(deviceId: "mac-self",
            conversationId: conv.id.uuidString), owner: "mac-self", executor: "xiaomi-1", messageKind: "raw_result",
            deliveryMode: "summary", deliveryId: "s1", claimEpoch: 0, aliases: .init(roundtripId: "s"),
            state: "ready", resultRef: "task:s", result: .string("详情"))
        _ = try await storage.receive(row, device: row.owner, source: row.executor, conversation: conv.id.uuidString)
        let prior = try await storage.view(row.owner, task: row.taskId)
        var remote = try XCTUnwrap(prior)
        XCTAssertTrue(remote.buckets.contains(.running))
        remote.retryable = true
        try await storage.delete(conv.id)
        let local = try await storage.detail(row.owner, task: row.taskId, version: 1)
        let orphan = remote.merging(local: try XCTUnwrap(local))
        XCTAssertEqual(orphan.state, "orphaned")
        XCTAssertEqual(orphan.retryable, false)
        XCTAssertFalse(orphan.buckets.contains(.running))
        XCTAssertTrue(orphan.buckets.contains(.pending))
        XCTAssertFalse(orphan.needsAction)
        XCTAssertEqual(orphan.branches?.first?.result, .string("详情"))
        remote.buckets = [.archive]
        XCTAssertEqual(remote.merging(local: orphan).buckets, [.archive])
        var mirror = remote
        mirror.state = "acked"
        mirror.buckets = [.inbox]
        remote.state = "acked"
        remote.missingAttachment = true
        remote.buckets = [.inbox, .pending]
        let merged = remote.merging(local: mirror)
        XCTAssertEqual(merged.missingAttachment, false)
        XCTAssertEqual(merged.buckets, [.inbox])
    }
}

extension DesktopCrossDeviceHandoffSmoothTests {
    func testCenterFacetsPreviewsAndAttentionUseOneCountPerTask() throws {
        let setup = try makeTimingGateSetup(conversations: [])
        defer { RoundtripStubURLProtocol.setHandler(nil); setup.defaults.removePersistentDomain(forName: setup.suite) }
        let legacy = """
        {"realm":"cloud","taskId":"job","deliveryId":"d","resultVersion":1,"deliveryMode":"raw",
         "owner":"mac-self","executor":"cloud","origin":{"deviceId":"mac-self","conversationId":"chat"},
         "state":"acked","phase":"completed","createdAtMs":1700000000000,"updatedAtMs":1800000000000,
         "unread":true,"buckets":["inbox","sent"],"branches":[{"timeline":[],"request":{"text":"整理资料"}}]}
        """
        let local = try DesktopJSON.decode(DesktopCollabItem.self, from: legacy)
        let normal = DesktopCollabEntry.task(local)
        XCTAssertTrue(normal.belongs(to: .all))
        XCTAssertFalse(normal.belongs(to: .active) || normal.belongs(to: .mail) || normal.unread)
        XCTAssertEqual(normal.date?.timeIntervalSince1970, 1_700_000_000)
        XCTAssertEqual(local.preview, "整理资料")
        XCTAssertEqual(local.roleText(local: "mac-self") { _ in nil }, "云端处理")
        setup.store.updateCollabUnread(local)
        XCTAssertEqual(setup.workspace.collabBadgeCount, 0)

        let wire = legacy.replacingOccurrences(of: "\"deliveryMode\":\"raw\"",
            with: #""deliveryMode":"silent","requestPreview":null,"resultPreview":"已汇总""#)
        var silent = try DesktopJSON.decode(DesktopCollabItem.self, from: wire)
        silent.participantId = "mac-self"
        XCTAssertEqual(silent.preview, "已汇总")
        var handoff = silent
        handoff.requestPreview = "   "
        handoff.resultPreview = "\n"
        handoff.branches?[0].request = .object(["messages": .array([.object(["text": .string("上一轮")])]),
                                                "pendingTask": .string("  整理本周行程  ")])
        XCTAssertEqual(handoff.preview, "整理本周行程")
        for (state, phase) in [("waiting", "running"), ("waiting", "failed"), ("acked", "cancelled"),
                               ("orphaned", "completed")] {
            var invalid = silent
            invalid.state = state
            invalid.phase = phase
            let row = DesktopCollabEntry.task(invalid)
            XCTAssertTrue(row.belongs(to: .all))
            XCTAssertFalse(row.belongs(to: .mail) || row.unread, "\(state) / \(phase)")
        }
        silent.requestPreview = "请整理资料"
        XCTAssertEqual(silent.preview, "请整理资料")
        var olderServer = silent
        olderServer.requestPreview = nil
        olderServer.resultPreview = nil
        XCTAssertEqual(olderServer.merging(local: silent).preview, "请整理资料")
        silent.summaryFailed = true
        silent.retryable = true
        let entry = DesktopCollabEntry.task(silent)
        XCTAssertTrue(entry.belongs(to: .active) && entry.belongs(to: .mail) && entry.unread)
        setup.store.updateCollabUnread(silent)
        XCTAssertEqual(setup.workspace.collabBadgeCount, 1)
        silent.unread = false
        setup.store.updateCollabUnread(silent)
        XCTAssertEqual(setup.workspace.collabUnreadCount, 0)
        XCTAssertEqual(setup.workspace.collabBadgeCount, 1)
        silent.buckets = [.archive]
        setup.store.updateCollabUnread(silent)
        XCTAssertEqual(setup.workspace.collabBadgeCount, 0)
        XCTAssertFalse(DesktopCollabEntry.task(silent).belongs(to: .mail))
        silent.buckets = [.inbox]
        silent.unread = true
        silent.historyOnly = true
        XCTAssertFalse(DesktopCollabEntry.task(silent).belongs(to: .mail))
        XCTAssertFalse(DesktopCollabEntry.task(silent).unread || silent.needsAction)

        var inbound = local
        inbound.executor = "mac-self"
        XCTAssertEqual(inbound.roleText(local: "mac-self") { _ in "本机" }, "本机处理")
        inbound.phase = "waiting_approval"
        XCTAssertTrue(inbound.needsAction)
        let letter = DesktopExternalLetter(id: "external", sender: "CLI", senderID: "sender", text: "继续吗？",
            reply: nil, pending: true, date: nil, isRead: false)
        setup.workspace.externalLetters = [letter]
        XCTAssertTrue(DesktopCollabEntry.letter(letter).belongs(to: .active))
        XCTAssertEqual(setup.workspace.tasksBadgeCount, setup.workspace.personalTasksBadgeCount + 1)
        setup.workspace.openCollabCenter()
        XCTAssertEqual(setup.workspace.taskSection, .crossDevice)
        setup.workspace.openPersonalTasksSurface()
        XCTAssertEqual(setup.workspace.taskSection, .todos)
    }

    func testCenterDatesRespectLocalDayBoundaries() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 10)))
        func label(_ seconds: Double) -> String {
            DesktopCollabDay.timestamp(now.addingTimeInterval(-seconds), now: now, calendar: calendar)
        }
        XCTAssertEqual(label(30), "刚刚")
        XCTAssertEqual(label(300), "5 分钟前")
        XCTAssertEqual(label(7200), "08:00")
        XCTAssertEqual(label(36001), "昨天")
        XCTAssertEqual(label(172800), "12-26")
        XCTAssertEqual(DesktopCollabDay(nil, now: now, calendar: calendar), .earlier)
    }
}
