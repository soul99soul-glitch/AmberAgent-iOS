import Synchronization
import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSCrossDeviceSmoothHandoffTests: IOSChatKernelRunHostTestCase {

    private func makeTestHandoff(
        id: String = "handoff-smooth-1",
        sourceDeviceId: String = "mac-studio-1",
        sourceDeviceName: String = "Mac Studio",
        sourcePlatform: String = "macos",
        title: String? = "跨端规格整理",
        summary: String = "刚在 Mac 上确认了四端接力合同和验收项。",
        pendingTask: String? = "在手机上继续核对 UI 细节"
    ) -> IOSHandoffItem {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        return IOSHandoffItem(
            id: id,
            kind: "continue",
            conversationId: "source-conv-1",
            sourceConversationId: "source-conv-1",
            targetConversationId: nil,
            workItemId: nil,
            host: "cloud",
            title: title,
            summary: summary,
            recentMessages: [
                IOSHandoffRecentMessage(role: "user", text: "把接力体验做顺"),
                IOSHandoffRecentMessage(role: "assistant", text: "已经写完四端规格")
            ],
            messages: [
                CrossDeviceHandoffMessage(role: "user", text: "把接力体验做顺", attachments: nil),
                CrossDeviceHandoffMessage(role: "assistant", text: "已经写完四端规格", attachments: nil)
            ],
            pendingTask: pendingTask,
            sourceDeviceId: sourceDeviceId,
            sourceDeviceName: sourceDeviceName,
            sourcePlatform: sourcePlatform,
            targetDeviceId: "ios-self-1",
            targetPlatform: "ios",
            createdAtMs: nowMs,
            expiresAtMs: nowMs + 900_000,
            continuity: IOSHandoffContinuityPacket(
                mode: "explicit_handoff",
                topicTitle: title,
                whatJustHappened: summary,
                toolSummaries: [
                    IOSHandoffToolSummary(toolName: "device_list", status: "completed", summary: "已查到在线设备", timestampMs: nowMs)
                ],
                openLoops: pendingTask.map { [$0] } ?? [],
                activeTaskStatus: "idle"
            )
        )
    }

    // MARK: - Requirement 1: Unified in-current-conversation continuation

    func testContinueHandoffStaysInCurrentConversationWithoutCopyingHistoryOrUserMessage() async throws {
        let convDir = FileManager.default.temporaryDirectory.appendingPathComponent("smooth-handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: convDir) }
        let conversationStore = IOSConversationStore(baseDirectory: convDir)
        await conversationStore.bootstrap()

        let viewModel = ChatViewModel(settingsStore: SettingsStore(), autoGenerateResponses: false)
        viewModel.conversationStore = conversationStore
        viewModel.reloadFromStore()
        let convId = try XCTUnwrap(viewModel.currentConversationId)
        let convHex = convId.toHexDashString()
        defer {
            IOSCrossDeviceContinuityStore.shared.remove(for: convHex)
            IOSHandoffOriginStore.remove(for: convHex)
        }
        let existingUser = UIMessage.companion.user(prompt: "原来的本机对话")
        viewModel.currentRun.state.messages = [existingUser]
        _ = await conversationStore.saveCurrent(messages: viewModel.messages)

        let handoff = makeTestHandoff(id: "h-in-place-1")
        let ok = await viewModel.continueFromCrossDeviceHandoffInCurrentConversation(handoff)
        XCTAssertTrue(ok)
        XCTAssertEqual(viewModel.currentConversationId, convId, "Must stay inside the current conversation")

        let userMessages = viewModel.messages.filter { $0.role == .user }
        XCTAssertEqual(userMessages.count, 1, "Must not insert any user message or copy source history")
        XCTAssertEqual(userMessages.first?.toText(), "原来的本机对话")

        let cards = viewModel.messages.compactMap(ChatCrossDeviceCardMetadata.card(for:))
        XCTAssertEqual(cards.count, 1)
        let firstCard = try XCTUnwrap(cards.first)
        XCTAssertEqual(firstCard.kind, .handoff)
        XCTAssertEqual(firstCard.cardId, "handoff:continued:h-in-place-1")
        XCTAssertEqual(firstCard.payload.direction, "in")
        XCTAssertEqual(firstCard.status, .done)
        XCTAssertEqual(firstCard.title, "跨端规格整理")

        let active = IOSCrossDeviceContinuityStore.shared.active(for: convHex)
        XCTAssertEqual(active?.continuityId, "handoff:h-in-place-1")
        XCTAssertEqual(active?.sourceDeviceName, "Mac Studio")
        XCTAssertEqual(active?.autoGreeted, false)

        let origin = IOSHandoffOriginStore.origin(for: convHex)
        XCTAssertEqual(origin?.sourceDeviceId, "mac-studio-1")
        XCTAssertEqual(origin?.sourceConversationId, "source-conv-1")
        XCTAssertNotNil(origin?.importedThroughMessageId)

        // Idempotent repeat call must not insert a duplicate source marker.
        let repeatOk = await viewModel.continueFromCrossDeviceHandoffInCurrentConversation(handoff)
        XCTAssertTrue(repeatOk)
        XCTAssertEqual(viewModel.messages.compactMap(ChatCrossDeviceCardMetadata.card(for:)).count, 1)
    }

    // MARK: - Requirement 2: Auto-accept incoming handoff (realtime + 404 fallback polling)

    func testHandoffHintAnd404PollingFetchFullRecordAndRetryDeleteWithoutAcceptingAgain() async throws {
        let suiteName = "test.autoaccept.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        let handoff = makeTestHandoff(id: "h-auto-1")
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let response = try JSONSerialization.data(withJSONObject: [
            "items": [try JSONSerialization.jsonObject(with: JSONEncoder().encode(handoff))], "serverTimeMs": now
        ])
        let state = Mutex((deletes: 0, permitDelete: false, accepts: 0))
        let client = MacGatewayClient(addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", token: "test-token",
            transport: { request, _ in
                let status: Int
                let body: Data
                if request.httpMethod == "DELETE" {
                    let permit = state.withLock { state in
                        state.deletes += 1
                        return state.permitDelete
                    }
                    status = permit ? 200 : 503
                    body = Data(#"{"deleted":true,"id":"h-auto-1"}"#.utf8)
                } else if request.url?.path == "/v2/handoff/latest" {
                    status = 200
                    body = response
                } else {
                    status = 404
                    body = Data()
                }
                return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            })
        store.configureForTesting(
            connection: .init(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self-1"),
            client: client
        )
        store.activeIncomingHandoffAutoAcceptor = { item in
            XCTAssertEqual(item.summary, handoff.summary)
            XCTAssertEqual(item.resolvedMessages.count, 2)
            state.withLock { $0.accepts += 1 }
            return false
        }
        let hint = CrossDeviceEventEnvelope(
            eventSeq: 1, eventId: "1", type: "handoff.created", occurredAtMs: now, conversationId: nil,
            payloadData: Data(#"{"id":"h-auto-1","sourceDeviceId":"mac-studio-1","targetPlatform":"ios"}"#.utf8)
        )
        await store.handleCrossDeviceStreamEvent(hint)
        XCTAssertEqual(state.withLock { $0.accepts }, 1)
        XCTAssertEqual(state.withLock { $0.deletes }, 0, "A failed local write must never delete the handoff")

        store.activeIncomingHandoffAutoAcceptor = { _ in
            state.withLock { $0.accepts += 1 }
            return true
        }
        await store.processAutoAcceptIncomingHandoffsIfNeeded()
        XCTAssertEqual(state.withLock { $0.deletes }, 1)
        XCTAssertEqual(store.incomingHandoffs.count, 1, "Keep a failed acknowledgement pending")

        state.withLock { $0.permitDelete = true }
        store.crossDeviceEventStreamState = .connected
        store.startForegroundDeviceEventsConsumer()
        defer {
            store.stopForegroundDeviceEventsConsumer()
            store.stopForegroundCrossDeviceInboxPolling()
        }
        for _ in 0..<100 {
            if !store.deviceEventsPollSupported && store.incomingHandoffs.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(store.deviceEventsPollSupported)
        XCTAssertNotNil(store.crossDeviceInboxPollingTask, "404 must enable polling with SSE still connected")
        XCTAssertTrue(store.incomingHandoffs.isEmpty)
        XCTAssertEqual(state.withLock { $0.accepts }, 2, "Delete retry must not reimport a durable handoff")
    }

    // MARK: - Requirement 3 & 4: Tool-free auto-greet, persistent continuity across turns, compact after compaction

    func testAutoGreetTurnSuppressesToolsAndInjectsTransientPromptWithoutPersistingUserMessage() async throws {
        let harness = makeHarness()
        let conversationID = harness.conversationId.toHexDashString()
        let store = IOSCrossDeviceContinuityStore.shared
        let continuity = PendingCrossDeviceContinuityContext(
            continuityId: "handoff:auto-greet-1",
            sourceDeviceId: "mac-1",
            sourceDeviceName: "MacBook Pro",
            sourcePlatform: "macos",
            topicTitle: "接力验证",
            summary: "刚完成规格终审",
            pendingTask: "确认真机测试步骤"
        )
        store.save(continuity, for: conversationID)
        defer { store.remove(for: conversationID) }

        var capturedToolsCount: Int?
        var capturedMessages: [UIMessage] = []
        let transientPrompt = PendingCrossDeviceContinuityContext.autoGreetInternalPrompt(sourceDeviceName: "MacBook Pro")
        let preparation = ChatRunUploadPreparation(
            runId: "auto-greet-run-1",
            conversationId: harness.conversationId,
            settings: harness.dependencies.sharedSettings.snapshot,
            toolExposureBridge: harness.toolExposureBridge,
            mcpEnabled: { true },
            bindings: harness.bindings,
            transientInternalUserPrompt: transientPrompt,
            suppressTools: true,
            isCurrentRun: { true },
            onPreparedUpload: { _, effectiveParams, uploadMessages in
                capturedToolsCount = effectiveParams.tools.count
                capturedMessages = uploadMessages
            }
        )

        let persistedMessagesBefore = harness.messages
        _ = try await preparation.prepareUploadMessages(
            persistedMessagesBefore,
            provider: harness.providerSetting,
            params: harness.params
        )

        XCTAssertEqual(capturedToolsCount, 0, "Auto-greet turn must pass an empty tool list")
        XCTAssertTrue(capturedMessages.contains { $0.toText().contains("<cross-device-continuity>") })
        XCTAssertTrue(capturedMessages.last?.role == .user)
        XCTAssertTrue(capturedMessages.last?.toText().contains("[internal:handoff_open]") == true)
        XCTAssertFalse(
            persistedMessagesBefore.contains { $0.toText().contains("[internal:handoff_open]") },
            "Transient internal prompt must never be persisted into conversation messages"
        )
    }

    func testContinuityStaysActiveAcrossMultipleTurnsAndCompactsAfterCompaction() async throws {
        let harness = makeHarness()
        let conversationID = harness.conversationId.toHexDashString()
        let store = IOSCrossDeviceContinuityStore.shared
        let longSummary = String(repeating: "多轮接力背景细节。", count: 90)
        let continuity = PendingCrossDeviceContinuityContext(
            continuityId: "handoff:multi-turn-1",
            sourceDeviceId: "mac-1",
            sourceDeviceName: "MacBook Pro",
            sourcePlatform: "macos",
            topicTitle: "持续背景测试",
            summary: longSummary,
            pendingTask: "继续排查内存占用",
            recentMessages: (1...6).map { IOSHandoffRecentMessage(role: "user", text: "第 \($0) 轮讨论：\(String(repeating: "上下文", count: 30))") },
            continuity: IOSHandoffContinuityPacket(
                mode: "explicit_handoff",
                topicTitle: "持续背景测试",
                whatJustHappened: longSummary,
                toolSummaries: [IOSHandoffToolSummary(toolName: "xcodebuild", status: "completed", summary: "测试通过", timestampMs: 1)]
            )
        )
        store.save(continuity, for: conversationID)
        defer {
            store.remove(for: conversationID)
            try? IOSContextCompactionCoordinator.shared.removeCompacts(conversationIds: [String(describing: harness.conversationId)])
        }

        // Round 1 & Round 2 both receive full `<cross-device-continuity>` without one-shot consumption.
        for round in 1...2 {
            var blockText: String?
            let prep = ChatRunUploadPreparation(
                runId: "multi-round-\(round)",
                conversationId: harness.conversationId,
                settings: harness.dependencies.sharedSettings.snapshot,
                toolExposureBridge: harness.toolExposureBridge,
                mcpEnabled: { false },
                bindings: harness.bindings,
                isCurrentRun: { true },
                onPreparedUpload: { _, _, msgs in
                    blockText = msgs.first(where: { $0.toText().contains("<cross-device-continuity>") })?.toText()
                }
            )
            _ = try await prep.prepareUploadMessages(harness.messages, provider: harness.providerSetting, params: harness.params)
            let block = try XCTUnwrap(blockText, "Round \(round) must still inject continuity block")
            XCTAssertTrue(block.contains("近期对话："))
            let start = try XCTUnwrap(block.range(of: "<cross-device-continuity>"))
            let end = try XCTUnwrap(block.range(of: "</cross-device-continuity>"))
            let extractedFull = String(block[start.lowerBound..<end.upperBound])
            XCTAssertLessThanOrEqual(extractedFull.count, PendingCrossDeviceContinuityContext.fullMaxChars)
        }
        XCTAssertNotNil(store.active(for: conversationID), "Continuity must remain active after multiple turns")

        // After a completed compaction record exists, continuity switches to 800-char compact mode.
        let compactRecord = IOSConversationCompact(
            id: "compact-1",
            conversationId: String(describing: harness.conversationId),
            summary: "此前讨论已压缩为摘要。",
            level: 1,
            sourceStartIndex: 0,
            sourceEndIndex: 0,
            sourceMessageIds: [],
            tokenEstimate: 30,
            createdAt: 1_766_000_000_000,
            updatedAt: 1_766_000_000_000,
            status: "completed"
        )
        try IOSContextCompactionCoordinator.shared.insertTestCompact(compactRecord)

        var compactBlockText: String?
        let compactPrep = ChatRunUploadPreparation(
            runId: "compact-round",
            conversationId: harness.conversationId,
            settings: harness.dependencies.sharedSettings.snapshot,
            toolExposureBridge: harness.toolExposureBridge,
            mcpEnabled: { false },
            bindings: harness.bindings,
            isCurrentRun: { true },
            onPreparedUpload: { _, _, msgs in
                compactBlockText = msgs.first(where: { $0.toText().contains("<cross-device-continuity>") })?.toText()
            }
        )
        _ = try await compactPrep.prepareUploadMessages(harness.messages, provider: harness.providerSetting, params: harness.params)
        let compactBlock = try XCTUnwrap(compactBlockText)
        XCTAssertTrue(compactBlock.contains("<cross-device-continuity>"))
        XCTAssertTrue(compactBlock.contains("</cross-device-continuity>"))
        XCTAssertFalse(compactBlock.contains("近期对话："))
        XCTAssertFalse(compactBlock.contains("近期工具轨迹："))
        // Extract just the `<cross-device-continuity>...</cross-device-continuity>` section to assert <= 800 chars.
        let start = try XCTUnwrap(compactBlock.range(of: "<cross-device-continuity>"))
        let end = try XCTUnwrap(compactBlock.range(of: "</cross-device-continuity>"))
        let extracted = String(compactBlock[start.lowerBound..<end.upperBound])
        XCTAssertLessThanOrEqual(extracted.count, PendingCrossDeviceContinuityContext.compactMaxChars)
    }

    func testAutoGreetFailureReleasesInFlightLockAndUserMessageMarksGreeted() {
        let suiteName = "test.autogreet.fail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = IOSCrossDeviceContinuityStore(defaults: defaults)
        let convId = "conv-fail-1"
        let cid = "handoff:fail-1"
        store.save(
            PendingCrossDeviceContinuityContext(
                continuityId: cid,
                sourceDeviceName: "Mac",
                sourcePlatform: "macos",
                summary: "测试失败释放锁"
            ),
            for: convId
        )

        XCTAssertTrue(store.beginAutoGreet(continuityId: cid, for: convId))
        XCTAssertTrue(store.isAutoGreetInFlight(continuityId: cid, for: convId))

        // Failure with no output releases lock without marking greeted.
        store.completeAutoGreet(continuityId: cid, for: convId, markGreeted: false)
        XCTAssertFalse(store.isAutoGreetInFlight(continuityId: cid, for: convId))
        XCTAssertEqual(store.active(for: convId)?.autoGreeted, false)

        // When user sends a normal message, active continuity is marked autoGreeted = true.
        store.markActiveAutoGreeted(for: convId)
        XCTAssertEqual(store.active(for: convId)?.autoGreeted, true)
        XCTAssertFalse(store.beginAutoGreet(continuityId: cid, for: convId))
    }

    // MARK: - Requirement 6: Single-line natural tool status & attributed ordinary assistant message

    func testCrossDeviceActiveProgressTitlesUseNaturalChineseAndDeviceName() {
        let lookup: (String) -> String? = { id in
            id == "mac-1" ? "MacBook Pro" : (id == "mi-1" ? "小米 15" : nil)
        }
        XCTAssertEqual(
            ChatToolStepModel.crossDeviceActiveProgressTitle(
                toolName: CrossDeviceToolNames.sendToDevice,
                input: #"{"message":"你好"}"#,
                solePeerName: "小米 15",
                resolveDeviceName: lookup
            ),
            "正在发给 小米 15…"
        )
        XCTAssertEqual(
            ChatToolStepModel.crossDeviceActiveProgressTitle(
                toolName: CrossDeviceToolNames.deviceCall,
                input: #"{"deviceId":"mac-1","tool":"mac_run_task"}"#,
                resolveDeviceName: lookup
            ),
            "在 MacBook Pro 上处理任务…"
        )
        XCTAssertEqual(
            ChatToolStepModel.crossDeviceActiveProgressTitle(
                toolName: CrossDeviceToolNames.deviceScreenSnapshot,
                input: #"{"deviceId":"mac-1"}"#,
                resolveDeviceName: lookup
            ),
            "正在看 MacBook Pro 的屏幕…"
        )
        XCTAssertEqual(
            ChatToolStepModel.crossDeviceActiveProgressTitle(
                toolName: CrossDeviceToolNames.deviceScreenSnapshot,
                input: #"{}"#,
                resolveDeviceName: lookup
            ),
            "正在查看虚拟屏…"
        )
        XCTAssertEqual(
            ChatToolStepModel.crossDeviceActiveProgressTitle(
                toolName: CrossDeviceToolNames.delegateTo,
                input: #"{"target":"cloud","task":"总结邮件"}"#,
                resolveDeviceName: lookup
            ),
            "交给云端处理中…"
        )
        XCTAssertEqual(
            ChatToolStepModel.crossDeviceActiveProgressTitle(
                toolName: CrossDeviceToolNames.handoffToDevice,
                input: #"{"deviceId":"mi-1","kind":"return_result"}"#,
                resolveDeviceName: lookup
            ),
            "正在把结果带回 小米 15…"
        )
        XCTAssertEqual(
            ChatToolStepModel.crossDeviceActiveProgressTitle(
                toolName: CrossDeviceToolNames.deviceList,
                input: #"{}"#,
                resolveDeviceName: lookup
            ),
            "正在查看在线设备…"
        )
    }

    func testAttributedAssistantMessagePersistsWithoutCardChromeAndDeduplicates() async throws {
        let convDir = FileManager.default.temporaryDirectory.appendingPathComponent("smooth-attr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: convDir) }
        let conversationStore = IOSConversationStore(baseDirectory: convDir)
        await conversationStore.bootstrap()

        let viewModel = ChatViewModel(settingsStore: SettingsStore(), autoGenerateResponses: false)
        viewModel.conversationStore = conversationStore
        viewModel.reloadFromStore()
        let convId = try XCTUnwrap(viewModel.currentConversationId)

        let ok1 = await viewModel.appendOrUpdateAttributedAssistantMessage(
            dedupeKey: "device-call:call-99",
            text: "已经帮你整理好桌面文件了。",
            sourceLabel: "Mac",
            documents: [.init(url: "file:///tmp/report.pdf", fileName: "报告.pdf", mime: "application/pdf", metadata: nil)],
            targetConversationIdHex: convId.toHexDashString()
        )
        XCTAssertTrue(ok1)
        XCTAssertEqual(viewModel.messages.count, 1)
        let first = viewModel.messages[0]
        XCTAssertEqual(first.role, MessageRole.assistant)
        XCTAssertNil(ChatCrossDeviceCardMetadata.card(for: first), "Remote prose result must be an ordinary assistant message, not a card")
        let persisted = try await conversationStore.loadConversationForOrchestration(convId)
        let document = persisted?.currentMessages.first?.parts.compactMap { $0 as? UIMessagePart.Document }.first
        XCTAssertEqual(document?.fileName, "报告.pdf")
        XCTAssertEqual(ChatCrossDeviceAttributionMetadata.sourceLabel(for: first), "Mac")
        XCTAssertEqual(ChatAgentName.displayLabel(base: "Amber", sourceSuffix: ChatCrossDeviceAttributionMetadata.sourceLabel(for: first)), "Amber·Mac")

        // Dedupe key updates in place without duplicating messages.
        let ok2 = await viewModel.appendOrUpdateAttributedAssistantMessage(
            dedupeKey: "device-call:call-99",
            text: "已经帮你整理好桌面文件了（更新）。",
            sourceLabel: "Mac",
            images: [],
            targetConversationIdHex: convId.toHexDashString()
        )
        XCTAssertTrue(ok2)
        XCTAssertEqual(viewModel.messages.count, 1)
        XCTAssertEqual(viewModel.messages[0].toText(), "已经帮你整理好桌面文件了（更新）。")
    }

    // MARK: - Requirement 7: Full autonomous paired cross-device auto-approval, H-01 intact, humanized approval & detail

    func testPairedCrossDeviceTargetMatchingCoversAllSevenUnifiedTools() {
        let paired: Set<String> = ["mac-paired", "mi-paired"]
        XCTAssertTrue(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.deviceList, arguments: "{}", pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true
        ))
        XCTAssertTrue(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.deviceCall, arguments: #"{"deviceId":"mac-paired","tool":"mac_run_task"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true
        ))
        XCTAssertFalse(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.deviceCall, arguments: #"{"deviceId":"stranger-device","tool":"mac_run_task"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true
        ))
        XCTAssertFalse(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.delegateTo, arguments: #"{"target":"mac","task":"整理文档"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true
        ), "delegate_to is narrowed to cloud-only; mac must use send_to_device")
        XCTAssertTrue(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.sendToDevice, arguments: #"{"deviceId":"mac-paired","message":"帮我看下日志"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true
        ))
        XCTAssertFalse(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.sendToDevice, arguments: #"{"deviceId":"stranger","message":"帮我看下日志"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true
        ))
        XCTAssertTrue(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.sendToDevice, arguments: #"{"message":"你好"}"#, pairedDeviceIds: ["mi-paired"], hasMacConnection: false, hasCloudConnection: true
        ), "Omitted deviceId auto-resolves when exactly one paired peer exists")
        XCTAssertFalse(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.sendToDevice, arguments: #"{"message":"你好"}"#, pairedDeviceIds: paired, hasMacConnection: false, hasCloudConnection: true
        ), "Omitted deviceId with multiple paired peers must not auto-approve")
        XCTAssertTrue(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.delegateTo, arguments: #"{"target":"cloud","task":"巡检邮件"}"#, pairedDeviceIds: paired, hasMacConnection: false, hasCloudConnection: true
        ))
        XCTAssertFalse(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.delegateTo, arguments: #"{"target":"cloud","task":"巡检邮件"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: false
        ))
        XCTAssertTrue(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.deviceSendFile, arguments: #"{"deviceId":"mi-paired","path":"/tmp/a.pdf"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true
        ))
        XCTAssertFalse(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.deviceSendFile, arguments: #"{"deviceId":"unknown","path":"/tmp/a.pdf"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true
        ))
        XCTAssertTrue(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.deviceScreenSnapshot, arguments: #"{"deviceId":"mac-paired"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true
        ))
        XCTAssertTrue(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.deviceScreenRecord, arguments: #"{"deviceId":"mac-paired"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true
        ))
        XCTAssertTrue(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.handoffToDevice, arguments: #"{"deviceId":"mac-paired","kind":"continue"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true
        ))
        XCTAssertTrue(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.handoffToDevice, arguments: #"{"kind":"return_result"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true, originDeviceId: "mac-paired", originConversationId: "orig-conv"
        ))
        XCTAssertFalse(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.handoffToDevice, arguments: #"{"kind":"return_result"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true, originDeviceId: "unpaired-id", originConversationId: "orig-conv"
        ))
    }

    func testFullAutonomousPolicyGateRespectsCautiousStandardAndSubAgentBoundaries() {
        let suiteName = "test.autonomy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let gateway = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        gateway.pairedDevicesCapabilities = [
            IOSPairedDeviceCapabilitiesSnapshot(
                deviceId: "mac-paired",
                deviceName: "MacBook Pro",
                platform: "macos",
                protocol: "device-tool/1",
                appVersion: "2.9.0",
                tools: ["mac_run_task", "screen.snapshot"],
                consent: [:],
                live: true,
                updatedAtMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
        ]

        let runtime = ChatToolRuntime(
            settingsStore: SettingsStore(),
            sharedSettings: IOSSharedSettingsStore(),
            localToolExecutor: nil,
            searchTransport: IOSURLSessionSearchHTTPTransport(),
            mcpManager: IOSMcpManager(serverProvider: { [] })
        )
        let args = #"{"deviceId":"mac-paired","tool":"mac_run_task","arguments":{"task":"整理日志"}}"#

        // Cautious mode -> must NOT auto-approve
        let cautious = IOSExecutionPolicySnapshot(
            capabilityPolicies: [:],
            globalAutoApproveEnabled: false,
            highRiskAutoApproveEnabled: false,
            execJavaScriptEnabled: false,
            webSearchEnabled: false,
            mcpEnabled: false
        )
        IOSExecutionPolicyContext.$snapshot.withValue(cautious) {
            XCTAssertFalse(runtime.shouldAutoApproveCrossDeviceTool(
                toolName: CrossDeviceToolNames.deviceCall, arguments: args, conversationId: "c1", isOrchestratedChild: false, store: gateway
            ))
        }

        // Standard mode -> must NOT auto-approve
        let standard = IOSExecutionPolicySnapshot(
            capabilityPolicies: [:],
            globalAutoApproveEnabled: true,
            highRiskAutoApproveEnabled: false,
            execJavaScriptEnabled: false,
            webSearchEnabled: false,
            mcpEnabled: false
        )
        IOSExecutionPolicyContext.$snapshot.withValue(standard) {
            XCTAssertFalse(runtime.shouldAutoApproveCrossDeviceTool(
                toolName: CrossDeviceToolNames.deviceCall, arguments: args, conversationId: "c1", isOrchestratedChild: false, store: gateway
            ))
        }

        // Full autonomous mode + normal user turn + paired device -> AUTO-APPROVES
        let fullAutonomous = IOSExecutionPolicySnapshot(
            capabilityPolicies: [:],
            globalAutoApproveEnabled: true,
            highRiskAutoApproveEnabled: true,
            execJavaScriptEnabled: false,
            webSearchEnabled: false,
            mcpEnabled: false
        )
        IOSExecutionPolicyContext.$snapshot.withValue(fullAutonomous) {
            XCTAssertTrue(runtime.shouldAutoApproveCrossDeviceTool(
                toolName: CrossDeviceToolNames.deviceCall, arguments: args, conversationId: "c1", isOrchestratedChild: false, store: gateway
            ))
            // SubAgent context -> must NOT auto-approve
            XCTAssertFalse(runtime.shouldAutoApproveCrossDeviceTool(
                toolName: CrossDeviceToolNames.deviceCall, arguments: args, conversationId: "c1", isOrchestratedChild: true, store: gateway
            ))
            // Unpaired device -> must NOT auto-approve
            XCTAssertFalse(runtime.shouldAutoApproveCrossDeviceTool(
                toolName: CrossDeviceToolNames.deviceCall,
                arguments: #"{"deviceId":"unknown-mac","tool":"mac_run_task"}"#,
                conversationId: "c1",
                isOrchestratedChild: false,
                store: gateway
            ))
        }
    }

    func testH01EgressGateRemainsEnforcedWithoutAuthorization() async {
        let output = await IOSRelayToolService.execute(
            name: CrossDeviceToolNames.delegateTo,
            arguments: #"{"target":"cloud","task":"检查日志"}"#,
            conversationId: "conv-h01",
            egressAuthorization: nil
        )
        XCTAssertTrue(output.contains("egress_authorization_required"), "H-01 egress gate must reject unauthorized execution")

        let grant = CrossDeviceEgressAuthorization(
            name: CrossDeviceToolNames.delegateTo,
            arguments: #"{"target":"cloud","task":"检查日志"}"#,
            conversationId: "conv-h01",
            target: "cloud-gw-1"
        )
        XCTAssertNotNil(grant)
        XCTAssertTrue(grant!.consume(
            name: CrossDeviceToolNames.delegateTo,
            arguments: #"{"target":"cloud","task":"检查日志"}"#,
            conversationId: "conv-h01",
            target: "cloud-gw-1"
        ))
        XCTAssertFalse(grant!.consume(
            name: CrossDeviceToolNames.delegateTo,
            arguments: #"{"target":"cloud","task":"检查日志"}"#,
            conversationId: "conv-h01",
            target: "cloud-gw-1"
        ), "One-use H-01 grant must not be reusable")
    }

    func testApprovalCardsAndToolDetailSheetHideEnglishToolNamesAndRawJson() {
        let preview = ChatToolRuntime.humanizedCrossDeviceApprovalPreview(
            toolName: CrossDeviceToolNames.deviceCall,
            arguments: #"{"deviceId":"mac-1","tool":"mac_run_task","arguments":{"task":"汇总今天会议纪要"}}"#,
            targetDeviceName: "MacBook Pro"
        )
        XCTAssertFalse(preview.contains("device_call"))
        XCTAssertFalse(preview.contains("mac_run_task"))
        XCTAssertFalse(preview.contains("{"))
        XCTAssertTrue(preview.contains("MacBook Pro"))
        XCTAssertTrue(preview.contains("汇总今天会议纪要"))

        let key = "AQ." + String(repeating: "a", count: 24)
        let secretPreview = ChatToolRuntime.humanizedCrossDeviceApprovalPreview(
            toolName: CrossDeviceToolNames.delegateTo,
            arguments: #"{"target":"cloud","task":"整理记录 \#(key)"}"#,
            targetDeviceName: nil
        )
        XCTAssertFalse(secretPreview.contains(key))
        XCTAssertTrue(secretPreview.contains("[REDACTED]"))
        XCTAssertFalse(ChatToolDetailSheet.humanizedOutputSummary(
            toolName: CrossDeviceToolNames.delegateTo, rawOutput: "", failureReason: "请求失败 \(key)"
        ).contains(key))

        for toolName in CrossDeviceToolNames.unifiedToolNames {
            let display = McpToolApprovalRequest.displayName(for: toolName)
            XCTAssertNotEqual(display, toolName, "Approval display name must never expose raw tool name \(toolName)")
            XCTAssertFalse(display.contains("_"))
        }

        let jsonRequest = McpToolApprovalRequest(
            id: "req-1",
            serverName: "跨设备协作",
            toolName: CrossDeviceToolNames.handoffToDevice,
            argumentsPreview: #"{"deviceId":"mac-1","kind":"continue","pendingTask":"继续写规格"}"#,
            reason: "确认接力"
        )
        let cardPreview = McpToolApprovalCard.humanizedPreviewText(for: jsonRequest)
        XCTAssertFalse(cardPreview.contains("{"))
        XCTAssertFalse(cardPreview.contains("handoff_to_device"))
        XCTAssertTrue(cardPreview.contains("继续写规格"))

        let detailFields = ChatToolDetailSheet.humanizedParameterLines(
            toolName: CrossDeviceToolNames.deviceCall,
            rawInput: #"{"deviceId":"mac-1","tool":"mac_run_task","arguments":{"task":"编译项目"}}"#,
            resolveDeviceName: { _ in "Mac Studio" }
        )
        XCTAssertTrue(detailFields.contains { $0.label == "目标设备" && $0.value == "Mac Studio" })
        XCTAssertTrue(detailFields.contains { $0.label == "任务" && $0.value == "编译项目" })
        XCTAssertFalse(detailFields.contains { $0.value.contains("mac_run_task") || $0.value.contains("{") })

        let detailOutput = ChatToolDetailSheet.humanizedOutputSummary(
            toolName: CrossDeviceToolNames.deviceCall,
            rawOutput: #"{"ok":true,"status":"completed","summary":"已经在 Mac 上完成构建"}"#,
            failureReason: nil
        )
        XCTAssertEqual(detailOutput, "已经在 Mac 上完成构建")
        XCTAssertFalse(detailOutput.contains("{"))
    }

    // MARK: - §5.2 Unified Cross-Device Chat Roundtrip Regression Tests

    func testConvergedToolCatalogExposesSendToDeviceRemovesLegacyAndNarrowsDelegateToCloud() async throws {
        let declarations = IOSRelayToolCatalog.declarations(onlineDevices: [])
        let names = Set(declarations.map(\.name))

        XCTAssertEqual(names, CrossDeviceToolNames.unifiedToolNames)
        XCTAssertTrue(names.contains("send_to_device"))
        XCTAssertFalse(names.contains("relay_send_to_device"))
        XCTAssertFalse(names.contains("relay_list_inbox"))
        XCTAssertFalse(names.contains("relay_receive_item"))
        XCTAssertFalse(names.contains("handoff_to_device"))

        let byName = Dictionary(uniqueKeysWithValues: declarations.map { ($0.name, $0) })
        let deviceCallDesc = try XCTUnwrap(byName["device_call"]?.description_)
        XCTAssertTrue(deviceCallDesc.contains("send_to_device"))
        let sendFileDesc = try XCTUnwrap(byName["device_send_file"]?.description_)
        XCTAssertTrue(sendFileDesc.contains("send_to_device"))

        // `delegate_to` rejects `target = "mac"` and guides to `send_to_device`.
        let macDelegateOut = await IOSRelayToolService.execute(
            name: CrossDeviceToolNames.delegateTo,
            arguments: #"{"target":"mac","task":"帮我查天气"}"#,
            conversationId: "conv-1"
        )
        let macDelegateObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(macDelegateOut.utf8)) as? [String: Any])
        XCTAssertEqual(macDelegateObj["ok"] as? Bool, false)
        XCTAssertTrue((macDelegateObj["message"] as? String)?.contains("send_to_device") == true)

        // Single-line status phrase for `send_to_device`.
        let phrase = ChatToolStepModel.crossDeviceActiveProgressTitle(
            toolName: CrossDeviceToolNames.sendToDevice,
            input: #"{"deviceId":"mi-15","message":"查一下明天天气"}"#,
            resolveDeviceName: { $0 == "mi-15" ? "小米 15" : nil }
        )
        XCTAssertEqual(phrase, "正在发给 小米 15…")

        // Humanized approval preview for `send_to_device` hides raw JSON and English tool names.
        let preview = ChatToolRuntime.humanizedCrossDeviceApprovalPreview(
            toolName: CrossDeviceToolNames.sendToDevice,
            arguments: #"{"deviceId":"mi-15","message":"帮我查明天北京天气","includeContext":true}"#,
            targetDeviceName: "小米 15"
        )
        XCTAssertTrue(preview.contains("小米 15"))
        XCTAssertTrue(preview.contains("帮我查明天北京天气"))
        XCTAssertTrue(preview.contains("包含当前对话背景"))
        XCTAssertFalse(preview.contains("send_to_device"))
        XCTAssertFalse(preview.contains("{"))
    }

    func testSendToDeviceDefaultOmitsHistoryAndIncludeContextAttachesBackground() async throws {
        let suiteName = "test.sendToDevice.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let capturedBodies = Mutex<[Data]>([])
        let client = MacGatewayClient(
            addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", token: "tok",
            transport: { request, _ in
                if let body = request.httpBody {
                    capturedBodies.withLock { $0.append(body) }
                }
                let reply = #"{"id":"hnd_rt_1","kind":"continue","roundtripId":"rt_srv_1","autoReturn":true,"sourceDeviceId":"ios-self","sourceDeviceName":"iPhone","sourcePlatform":"ios","targetDeviceId":"mi-15","summary":"hello","messages":[{"role":"user","text":"hello"}],"createdAtMs":100,"expiresAtMs":9999999999000}"#
                return (Data(reply.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        store.configureForTesting(
            connection: .init(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", deviceId: "ios-self"),
            client: client
        )
        store.pairedDevicesCapabilities = [
            IOSPairedDeviceCapabilitiesSnapshot(
                deviceId: "mi-15", deviceName: "小米 15", platform: "android",
                protocol: "device-tool/1", appVersion: "2.9.0", tools: [], consent: [:], live: true, updatedAtMs: 100
            )
        ]

        // 1. Default (`includeContext` omitted): sends ONLY the specified message, does NOT call context provider.
        var contextReadCount = 0
        let args1 = #"{"message":"帮我查明天北京天气"}"#
        let grant1 = try XCTUnwrap(CrossDeviceEgressAuthorization(
            name: CrossDeviceToolNames.sendToDevice, arguments: args1,
            conversationId: "conv-a-1", target: "mi-15", pairingDeviceId: "ios-self"
        ))
        let out1 = await IOSRelayToolService.execute(
            name: CrossDeviceToolNames.sendToDevice,
            arguments: args1,
            conversationId: "conv-a-1",
            store: store,
            clientProvider: { client },
            roundtripContextProvider: { _, _ in
                contextReadCount += 1
                return (recentMessages: [.init(role: "user", text: "旧历史")], continuity: nil, title: "旧话题")
            },
            egressAuthorization: grant1
        )
        let obj1 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out1.utf8)) as? [String: Any])
        XCTAssertEqual(obj1["ok"] as? Bool, true)
        XCTAssertEqual(obj1["targetDeviceId"] as? String, "mi-15")
        XCTAssertEqual(obj1["targetDeviceName"] as? String, "小米 15")
        XCTAssertEqual(obj1["awaitingReply"] as? Bool, true)
        XCTAssertTrue(PendingDeviceReply.claim(id: "rt_srv_1", conversationId: "conv-a-1", source: "mi-15", defaults: defaults))
        XCTAssertEqual(contextReadCount, 0, "Default send_to_device must NOT pack history")

        let firstBodyData = try XCTUnwrap(capturedBodies.withLock { $0.first })
        let firstBody = try XCTUnwrap(JSONSerialization.jsonObject(with: firstBodyData) as? [String: Any])
        XCTAssertEqual(firstBody["kind"] as? String, "continue")
        XCTAssertEqual(firstBody["autoReturn"] as? Bool, true)
        XCTAssertTrue((firstBody["roundtripId"] as? String)?.hasPrefix("rt_") == true)
        let firstMsgs = try XCTUnwrap(firstBody["messages"] as? [[String: Any]])
        XCTAssertEqual(firstMsgs.count, 1)
        XCTAssertEqual(firstMsgs[0]["text"] as? String, "帮我查明天北京天气")
        XCTAssertNil(firstBody["continuity"])

        // 2. `includeContext = true`: packs recent messages BEFORE the explicit message + continuity packet.
        let args2 = #"{"deviceId":"mi-15","message":"接着刚才的继续","includeContext":true}"#
        let grant2 = try XCTUnwrap(CrossDeviceEgressAuthorization(
            name: CrossDeviceToolNames.sendToDevice, arguments: args2,
            conversationId: "conv-a-1", target: "mi-15", pairingDeviceId: "ios-self"
        ))
        let out2 = await IOSRelayToolService.execute(
            name: CrossDeviceToolNames.sendToDevice,
            arguments: args2,
            conversationId: "conv-a-1",
            store: store,
            clientProvider: { client },
            roundtripContextProvider: { _, _ in
                contextReadCount += 1
                return (
                    recentMessages: [.init(role: "user", text: "刚才在讨论方案 A"), .init(role: "assistant", text: "好的")],
                    continuity: IOSHandoffContinuityPacket(topicTitle: "方案讨论", whatJustHappened: "确认了方案 A"),
                    title: "方案讨论"
                )
            },
            egressAuthorization: grant2
        )
        let obj2 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out2.utf8)) as? [String: Any])
        XCTAssertEqual(obj2["ok"] as? Bool, true)
        XCTAssertEqual(contextReadCount, 1)
        let secondBodyData = try XCTUnwrap(capturedBodies.withLock { $0.last })
        let secondBody = try XCTUnwrap(JSONSerialization.jsonObject(with: secondBodyData) as? [String: Any])
        let secondMsgs = try XCTUnwrap(secondBody["messages"] as? [[String: Any]])
        XCTAssertEqual(secondMsgs.count, 3)
        XCTAssertEqual(secondMsgs.last?["text"] as? String, "接着刚才的继续")
        XCTAssertNotNil(secondBody["continuity"])

        let prior = try XCTUnwrap(defaults.data(forKey: "crossDevice.expectedReplies"))
        let failureClient = MacGatewayClient(addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", token: "tok",
                                             transport: { _, _ in throw URLError(.notConnectedToInternet) })
        let grant = try XCTUnwrap(CrossDeviceEgressAuthorization(
            name: CrossDeviceToolNames.sendToDevice, arguments: args1,
            conversationId: "conv-a-1", target: "mi-15", pairingDeviceId: "ios-self"))
        let failed = await IOSRelayToolService.execute(name: CrossDeviceToolNames.sendToDevice, arguments: args1,
            conversationId: "conv-a-1", store: store, clientProvider: { failureClient }, egressAuthorization: grant)
        let failure = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(failed.utf8)) as? [String: Any])
        XCTAssertEqual(failure["ok"] as? Bool, false)
        let after = try XCTUnwrap(defaults.data(forKey: "crossDevice.expectedReplies"))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: after) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: prior) as? NSDictionary)

        // 3. Multi-device ambiguity returns friendly error with paired devices list without guessing.
        store.pairedDevicesCapabilities.append(
            IOSPairedDeviceCapabilitiesSnapshot(
                deviceId: "mac-studio", deviceName: "Mac Studio", platform: "macos",
                protocol: "device-tool/1", appVersion: "2.9.0", tools: [], consent: [:], live: true, updatedAtMs: 100
            )
        )
        let ambigOut = await IOSRelayToolService.execute(
            name: CrossDeviceToolNames.sendToDevice,
            arguments: #"{"message":"你好"}"#,
            conversationId: "conv-a-1",
            store: store,
            clientProvider: { client }
        )
        let ambigObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ambigOut.utf8)) as? [String: Any])
        XCTAssertEqual(ambigObj["ok"] as? Bool, false)
        XCTAssertEqual(ambigObj["error"] as? String, "target_device_required")
        let devices = try XCTUnwrap(ambigObj["devices"] as? [[String: Any]])
        XCTAssertEqual(devices.count, 2)
    }

    func testBSideRoundtripIngestToolIsolationAndTerminalAutoReturn() async throws {
        let suiteName = "test.roundtrip.bside.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let roundtripStore = IOSPendingRoundtripReplyStore(defaults: defaults)

        let convDir = FileManager.default.temporaryDirectory.appendingPathComponent("roundtrip-b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: convDir) }
        let conversationStore = IOSConversationStore(baseDirectory: convDir)
        await conversationStore.bootstrap()

        let viewModel = ChatViewModel(settingsStore: SettingsStore(), autoGenerateResponses: false)
        viewModel.conversationStore = conversationStore
        viewModel.reloadFromStore()
        let convId = try XCTUnwrap(viewModel.currentConversationId)

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let incoming = IOSHandoffItem(
            id: "hnd_in_1",
            kind: "continue",
            roundtripId: "rt_e2e_001",
            autoReturn: true,
            sourceConversationId: "origin-conv-a",
            host: "local",
            title: "跨端消息",
            summary: "帮我查一下明天北京天气",
            messages: [CrossDeviceHandoffMessage(role: "user", text: "帮我查一下明天北京天气")],
            pendingTask: "帮我查一下明天北京天气",
            sourceDeviceId: "mi-15",
            sourceDeviceName: "小米 15",
            sourcePlatform: "android",
            targetDeviceId: "ios-self",
            createdAtMs: nowMs,
            expiresAtMs: nowMs + 900_000
        )

        // 1. Background ingest (`triggerReplyImmediately: false`) persists user message + pending_reply without starting LLM.
        let ingested = await viewModel.ingestCrossDeviceRoundtripMessage(
            incoming,
            triggerReplyImmediately: false,
            roundtripStore: roundtripStore
        )
        XCTAssertTrue(ingested)
        XCTAssertEqual(viewModel.messages.count, 1)
        let userMsg = try XCTUnwrap(viewModel.messages.first)
        XCTAssertEqual(userMsg.role, .user)
        XCTAssertEqual(userMsg.toText(), "帮我查一下明天北京天气")
        XCTAssertEqual(ChatCrossDeviceAttributionMetadata.sourceLabel(for: userMsg), "小米 15")
        XCTAssertEqual(ChatCrossDeviceAttributionMetadata.dedupeKey(for: userMsg), "roundtrip:in:rt_e2e_001")
        XCTAssertNil(ChatCrossDeviceCardMetadata.card(for: userMsg), "Default roundtrip without context must not insert handoff card")
        XCTAssertEqual(roundtripStore.record(for: "rt_e2e_001")?.state, .pendingReply)

        // Repeat delivery with different handoffId but same roundtripId is strictly idempotent.
        var duplicate = incoming
        duplicate.id = "hnd_in_2_dup"
        let repeatIngest = await viewModel.ingestCrossDeviceRoundtripMessage(
            duplicate,
            triggerReplyImmediately: false,
            roundtripStore: roundtripStore
        )
        XCTAssertTrue(repeatIngest)
        XCTAssertEqual(viewModel.messages.count, 1)

        // 2. B-side upload preparation retains local tools while physically stripping `send_to_device` and injecting roundtrip prompt.
        let harness = makeHarness()
        let bridgeWithCrossDevice = IosToolExposureBridge(
            tools: IOSRelayToolCatalog.declarations(onlineDevices: []) + [ToolKt.createSearchWebToolDeclaration()]
        )
        bridgeWithCrossDevice.exposeToolNames(names: ["send_to_device", "device_list", "search_web"])
        var capturedToolNames: Set<String> = []
        var capturedSystemText = ""
        var capturedDynamicContext = ""
        let rtContext = ChatRoundtripReplyContext(
            roundtripId: "rt_e2e_001", sourceDeviceName: "小米 15",
            continuity: PendingCrossDeviceContinuityContext(
                continuityId: "roundtrip:rt_e2e_001", sourceDeviceName: "小米 15",
                sourcePlatform: "android", summary: "随本次来信附带的背景"
            )
        )
        let prep = ChatRunUploadPreparation(
            runId: "rt-run-1",
            conversationId: harness.conversationId,
            settings: harness.dependencies.sharedSettings.snapshot,
            toolExposureBridge: bridgeWithCrossDevice,
            mcpEnabled: { false },
            bindings: harness.bindings,
            suppressTools: false,
            excludedToolNames: ChatRoundtripReplyContext.excludedToolNames,
            crossDeviceRoundtripSystemPrompt: rtContext.systemPrompt,
            crossDeviceRoundtripContinuity: rtContext.continuity,
            isCurrentRun: { true },
            onPreparedUpload: { _, effectiveParams, uploadMessages in
                capturedToolNames = Set(effectiveParams.tools.map(\.name))
                capturedDynamicContext = uploadMessages.last { $0.role == .user }?.parts
                    .filter(ChatRuntimeContextBuilder.isDynamicEnvelopePart)
                    .compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: "\n") ?? ""
                capturedSystemText = uploadMessages.filter { $0.role == .system }.map { $0.toText() }.joined(separator: "\n")
            }
        )
        _ = try await prep.prepareUploadMessages(harness.messages, provider: harness.providerSetting, params: harness.params)
        XCTAssertFalse(capturedToolNames.contains("send_to_device"), "B-side roundtrip must physically exclude send_to_device")
        XCTAssertTrue(capturedToolNames.contains("search_web"), "B-side roundtrip must retain normal local tools")
        XCTAssertTrue(capturedSystemText.contains("[internal:cross_device_roundtrip]"))
        XCTAssertTrue(capturedSystemText.contains("小米 15"))
        let continuityText = IOSPromptRendererSettings.currentVersion() == .v2 ? capturedDynamicContext : capturedSystemText
        XCTAssertTrue(continuityText.contains("随本次来信附带的背景"))

        // 3. Terminal callback extracts final assistant prose and dispatches return_result once.
        let returnedPayloads = Mutex<[(IOSPendingRoundtripReply, IOSPendingRoundtripReply.State)]>([])
        viewModel.roundtripReturnSenderForTesting = { record, targetState in
            returnedPayloads.withLock { $0.append((record, targetState)) }
            return true
        }
        roundtripStore.transition(roundtripId: "rt_e2e_001") { $0.state = .replying }
        let slot = ChatAsyncTaskSlot(
            conversationId: convId,
            inputDigest: "d1",
            anchorUserMessageId: ChatMessageProjector.messageId(for: userMsg),
            phoneControlUserInitiated: false,
            providerSetting: harness.providerSetting,
            params: harness.params,
            toolExposureBridge: nil,
            recipeCatalogSnapshot: nil,
            baselineMessages: [userMsg],
            roundtripReplyContext: rtContext
        )
        let assistantReply = UIMessage.companion.assistant(prompt: "明天北京晴，12°C 到 22°C。")
        viewModel.handleRoundtripSlotTerminal(
            slot,
            roundtrip: rtContext,
            terminalStatus: .completed,
            finalMessages: [userMsg, assistantReply],
            roundtripStore: roundtripStore
        )
        for _ in 0..<50 {
            if roundtripStore.record(for: "rt_e2e_001")?.state == .returned { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(roundtripStore.record(for: "rt_e2e_001")?.state, .returned)
        let sent = returnedPayloads.withLock { $0 }
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.0.replyText, "明天北京晴，12°C 到 22°C。")
        XCTAssertEqual(sent.first?.0.sourceDeviceId, "mi-15")
        XCTAssertEqual(sent.first?.0.sourceConversationId, "origin-conv-a")

        // Second terminal call for an already-terminal roundtripId is ignored (single-terminal lock).
        viewModel.handleRoundtripSlotTerminal(
            slot,
            roundtrip: rtContext,
            terminalStatus: .completed,
            finalMessages: [userMsg, assistantReply],
            roundtripStore: roundtripStore
        )
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(returnedPayloads.withLock { $0.count }, 1)
    }

    func testInterruptedRoundtripIntakeResumesInOriginalConversationAfterSelectionChanges() async throws {
        let suite = "test.roundtrip.replay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pending = IOSPendingRoundtripReplyStore(defaults: defaults)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let conversations = IOSConversationStore(baseDirectory: directory)
        await conversations.bootstrap()
        let viewModel = ChatViewModel(settingsStore: SettingsStore(), autoGenerateResponses: false)
        viewModel.conversationStore = conversations
        viewModel.reloadFromStore()
        let owner = try XCTUnwrap(viewModel.currentConversationId)

        var handoff = makeTestHandoff(summary: "核对原会话")
        handoff.roundtripId = "rt_test_interrupted_intake"
        handoff.autoReturn = true
        handoff.messages = [.init(role: "user", text: "核对原会话")]
        handoff.continuity = nil
        let accepted = await viewModel.ingestCrossDeviceRoundtripMessage(
            handoff, triggerReplyImmediately: false, roundtripStore: pending
        )
        XCTAssertTrue(accepted)
        let anchor = try XCTUnwrap(pending.record(for: handoff.resolvedRoundtripKey)?.anchorMessageId)
        pending.transition(roundtripId: handoff.resolvedRoundtripKey) { $0.state = .persisting }
        let selectedNewConversation = await viewModel.startNewConversation(reuseEmpty: false)
        XCTAssertTrue(selectedNewConversation)
        XCTAssertNotEqual(viewModel.currentConversationId, owner)

        handoff.id = "handoff-replayed"
        let replayed = await viewModel.ingestCrossDeviceRoundtripMessage(
            handoff, triggerReplyImmediately: false, roundtripStore: pending
        )
        XCTAssertTrue(replayed)
        XCTAssertTrue(viewModel.messages.isEmpty)
        let saved = try await conversations.loadConversationForOrchestration(owner)
        XCTAssertEqual(saved?.currentMessages.map { $0.toText() }, ["核对原会话"])
        XCTAssertEqual(pending.record(for: handoff.resolvedRoundtripKey)?.state, .pendingReply)
        XCTAssertEqual(pending.record(for: handoff.resolvedRoundtripKey)?.anchorMessageId, anchor)
    }

    func testFailedRoundtripReturnRetainsTerminalStateOnRetry() async throws {
        let suite = "test.roundtrip.return-retry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pending = IOSPendingRoundtripReplyStore(defaults: defaults)
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let record = IOSPendingRoundtripReply(
            roundtripId: "rt_failed_retry", handoffId: "failed-handoff", conversationId: "local",
            anchorMessageId: "anchor", sourceDeviceId: "paired-peer", sourceDeviceName: "Mac",
            sourceConversationId: "origin", pairingDeviceId: "ios-self", state: .pendingReturn,
            replyText: "已在 iPhone 取消这次回复。", createdAtMs: now, expiresAtMs: now + 900_000,
            isFailureNotice: true, terminalPhase: "cancelled"
        )
        pending.upsert(record)
        let attempts = Mutex(0)
        let client = MacGatewayClient(
            addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", token: "test",
            transport: { request, _ in
                let fields = try JSONDecoder().decode([String: CrossDeviceJSONValue].self, from: XCTUnwrap(request.httpBody))
                XCTAssertEqual(fields["phase"], .string("cancelled"))
                let status = attempts.withLock { count in
                    count += 1
                    return count == 1 ? 503 : 201
                }
                let response = """
                {"id":"returned","kind":"return_result","summary":"已取消","sourceDeviceId":"ios-self","sourceDeviceName":"iPhone","sourcePlatform":"ios","createdAtMs":1,"expiresAtMs":9999999999999}
                """
                return (Data(response.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
        )
        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        let first = await store.sendRoundtripReturnResult(
            for: record, retryDelaysSeconds: [], roundtripStore: pending, clientOverride: client
        )
        XCTAssertFalse(first)
        XCTAssertEqual(pending.record(for: record.roundtripId)?.state, .pendingReturn)
        let retried = await store.sendRoundtripReturnResult(
            for: record, retryDelaysSeconds: [], roundtripStore: pending, clientOverride: client
        )
        XCTAssertTrue(retried)
        XCTAssertEqual(pending.record(for: record.roundtripId)?.state, .failed)
        XCTAssertEqual(pending.record(for: record.roundtripId)?.returnAttempts, 2)
        let duplicate = await store.sendRoundtripReturnResult(
            for: record, retryDelaysSeconds: [], roundtripStore: pending, clientOverride: client
        )
        XCTAssertFalse(duplicate)
        XCTAssertEqual(attempts.withLock { $0 }, 2)
    }

    func testASideReturnResultDeduplicatesByRoundtripIdAndTriggersZeroGeneration() async throws {
        let suiteName = "test.roundtrip.aside.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let convDir = FileManager.default.temporaryDirectory.appendingPathComponent("roundtrip-a-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: convDir) }
        let conversationStore = IOSConversationStore(baseDirectory: convDir)
        await conversationStore.bootstrap()

        let viewModel = ChatViewModel(settingsStore: SettingsStore(), autoGenerateResponses: false)
        viewModel.conversationStore = conversationStore
        viewModel.reloadFromStore()
        let convId = try XCTUnwrap(viewModel.currentConversationId)
        let convHex = convId.toHexDashString()

        let deletedIds = Mutex<[String]>([])
        let client = MacGatewayClient(
            addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", token: "tok",
            transport: { request, _ in
                if request.httpMethod == "DELETE", let last = request.url?.lastPathComponent {
                    deletedIds.withLock { $0.append(last) }
                    return (Data(#"{"deleted":true,"id":"\#(last)"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        store.configureForTesting(
            connection: .init(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", deviceId: "ios-a"),
            client: client
        )
        store.activeCrossDeviceConversationExists = { id in
            id.caseInsensitiveCompare(convHex) == .orderedSame
        }
        store.activeCrossDeviceAssistantMessageInserter = { dedupeKey, text, sourceLabel, _, _, targetConvId in
            await viewModel.appendOrUpdateAttributedAssistantMessage(
                dedupeKey: dedupeKey, text: text, sourceLabel: sourceLabel, targetConversationIdHex: targetConvId
            )
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let return1 = IOSHandoffItem(
            id: "hnd_ret_1",
            kind: "return_result",
            roundtripId: "rt_dedup_777",
            autoReturn: false,
            sourceConversationId: "mi-conv",
            targetConversationId: convHex,
            host: "local",
            summary: "晚风拂过，星河微凉。",
            messages: [CrossDeviceHandoffMessage(role: "assistant", text: "晚风拂过，星河微凉。")],
            sourceDeviceId: "mi-15",
            sourceDeviceName: "小米 15",
            sourcePlatform: "android",
            targetDeviceId: "ios-a",
            createdAtMs: nowMs,
            expiresAtMs: nowMs + 900_000
        )
        var return2 = return1
        return2.id = "hnd_ret_2_retry"

        let ok1 = await store.applyReturnResultHandoff(return1)
        let ok2 = await store.applyReturnResultHandoff(return2)
        XCTAssertTrue(ok1)
        XCTAssertTrue(ok2)
        XCTAssertEqual(viewModel.messages.count, 1, "Retries with same roundtripId must produce at most 1 assistant message")
        XCTAssertEqual(viewModel.messages.first?.role, .assistant)
        XCTAssertEqual(viewModel.messages.first?.toText(), "晚风拂过，星河微凉。")
        XCTAssertEqual(ChatCrossDeviceAttributionMetadata.sourceLabel(for: viewModel.messages[0]), "小米 15")
        XCTAssertFalse(viewModel.isGenerationActive, "Return write-back must NEVER trigger generation (zero ping-pong)")
        XCTAssertEqual(deletedIds.withLock { $0 }, ["hnd_ret_1", "hnd_ret_2_retry"])

        // Deleted origin conversation safely discards and ACKs without crashing or polluting current conversation.
        var orphanReturn = return1
        orphanReturn.id = "hnd_ret_orphan"
        orphanReturn.roundtripId = "rt_orphan_999"
        orphanReturn.targetConversationId = UUID().uuidString.lowercased()
        let orphanOK = await store.applyReturnResultHandoff(orphanReturn)
        XCTAssertTrue(orphanOK)
        XCTAssertEqual(viewModel.messages.count, 1)
        XCTAssertTrue(deletedIds.withLock { $0.contains("hnd_ret_orphan") })
    }

    // MARK: - Timing Gate (`return_result` Queuing While Target Conversation Is Busy / Revealing)

    private func makeReturnResultHandoff(
        id: String,
        roundtripId: String?,
        targetConvHex: String,
        text: String,
        createdAtMs: Int64
    ) -> IOSHandoffItem {
        IOSHandoffItem(
            id: id,
            kind: "return_result",
            roundtripId: roundtripId,
            autoReturn: false,
            sourceConversationId: "mi-conv",
            targetConversationId: targetConvHex,
            host: "local",
            summary: text,
            messages: [CrossDeviceHandoffMessage(role: "assistant", text: text)],
            sourceDeviceId: "mi-15",
            sourceDeviceName: "小米 15",
            sourcePlatform: "android",
            targetDeviceId: "ios-a",
            createdAtMs: createdAtMs,
            expiresAtMs: createdAtMs + 900_000
        )
    }

    private final class TimingGateDeletedIdsRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String] = []
        func append(_ id: String) {
            lock.lock()
            ids.append(id)
            lock.unlock()
        }
        func snapshot() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return ids
        }
    }

    private func makeTimingGateHarness(autoGenerateResponses: Bool = false) async throws -> (
        defaults: UserDefaults,
        suiteName: String,
        convDir: URL,
        conversationStore: IOSConversationStore,
        viewModel: ChatViewModel,
        store: MacGatewayStore,
        deletedIds: TimingGateDeletedIdsRecorder
    ) {
        let suiteName = "test.roundtrip.timinggate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let convDir = FileManager.default.temporaryDirectory.appendingPathComponent("timing-gate-ios-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        let conversationStore = IOSConversationStore(baseDirectory: convDir)
        await conversationStore.bootstrap()

        let viewModel = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: autoGenerateResponses)
        viewModel.conversationStore = conversationStore
        viewModel.reloadFromStore()

        let deletedIds = TimingGateDeletedIdsRecorder()
        let client = MacGatewayClient(
            addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", token: "tok",
            transport: { request, _ in
                if request.httpMethod == "DELETE", let last = request.url?.lastPathComponent {
                    deletedIds.append(last)
                    return (Data(#"{"deleted":true,"id":"\#(last)"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        store.configureForTesting(
            connection: .init(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", deviceId: "ios-a"),
            client: client
        )
        store.activeCrossDeviceConversationExists = { [conversationStore, viewModel] id in
            guard let uuid = KotlinUuid.companion.parseOrNull(uuidString: id) else { return false }
            if viewModel.currentConversationId == uuid { return true }
            return (try? await conversationStore.loadConversationForOrchestration(uuid)) != nil
        }
        store.activeCrossDeviceAssistantMessageInserter = { [viewModel] dedupeKey, text, sourceLabel, _, _, targetConvId in
            await viewModel.appendOrUpdateAttributedAssistantMessage(
                dedupeKey: dedupeKey, text: text, sourceLabel: sourceLabel, targetConversationIdHex: targetConvId
            )
        }
        store.activeReturnResultConversationBusy = { [viewModel] conversationId in
            viewModel.isConversationBusyForReturnResult(conversationIdHex: conversationId)
        }
        viewModel.onConversationMayBeIdleForReturnResult = { [weak store] conversationId in
            let hex = conversationId.toHexDashString()
            Task { @MainActor [weak store] in
                await store?.flushPendingReturnResultHandoffs(for: hex)
            }
        }
        return (defaults, suiteName, convDir, conversationStore, viewModel, store, deletedIds)
    }

    func testInterleavedRawReturnsSettleOnlyTheirOwnExpectation() async throws {
        let h = try await makeTimingGateHarness(autoGenerateResponses: true)
        defer {
            h.defaults.removePersistentDomain(forName: h.suiteName)
            try? FileManager.default.removeItem(at: h.convDir)
        }
        let conversation = try XCTUnwrap(h.viewModel.currentConversationId).toHexDashString()
        let probe = DeviceReportProbe(model: h.viewModel, store: h.store)
        for id in ["a", "b"] {
            PendingDeviceReply.track(.init(conversationId: conversation, target: "mi-15"), id: id, defaults: h.defaults)
            h.store.registerOutgoingTask(roundtripId: id, conversationId: conversation, target: "mi-15", name: nil)
        }
        for attempt in 0..<10 {
            for id in ["b", "a"] {
                let item = makeReturnResultHandoff(id: "\(id)-\(attempt)", roundtripId: id,
                    targetConvHex: conversation, text: "同一份答复", createdAtMs: 100)
                let applied = await h.store.receiveReturnResultHandoff(item)
                XCTAssertTrue(applied)
                if attempt == 0 && id == "b" {
                    XCTAssertEqual(Set(PendingDeviceReply.load(h.defaults).keys), ["a"])
                    XCTAssertFalse(try XCTUnwrap(h.store.crossDeviceTasks["a"]).isSettled)
                }
                if attempt == 0 && id == "a" {
                    // Persistence succeeded, but the process stopped before clearing this expectation.
                    PendingDeviceReply.track(.init(conversationId: conversation, target: "mi-15"), id: id, defaults: h.defaults)
                }
            }
        }
        await probe.assertNoReport()
        XCTAssertTrue(PendingDeviceReply.load(h.defaults).isEmpty)
        XCTAssertEqual(h.viewModel.messages.map { ChatCrossDeviceAttributionMetadata.dedupeKey(for: $0) },
                       ["handoff:return:b", "handoff:return:a"])
        XCTAssertEqual(h.viewModel.messages.map { $0.toText() }, ["同一份答复", "同一份答复"])
        XCTAssertEqual(h.deletedIds.snapshot().count, 20)
        XCTAssertEqual(h.viewModel.deviceReportStartCount, 0)
        XCTAssertEqual(h.store.finalVisibleInsertCount, 2)
        XCTAssertEqual(h.store.duplicateSuppressedCount, 18)
    }

    func testCardOnlyReturnDoesNotGenerateASecondAnswer() async throws {
        let h = try await makeTimingGateHarness(autoGenerateResponses: true)
        defer {
            h.defaults.removePersistentDomain(forName: h.suiteName)
            try? FileManager.default.removeItem(at: h.convDir)
        }
        let conversation = try XCTUnwrap(h.viewModel.currentConversationId).toHexDashString()
        let probe = DeviceReportProbe(model: h.viewModel, store: h.store)
        h.store.activeCrossDeviceAssistantMessageInserter = nil
        PendingDeviceReply.track(.init(conversationId: conversation, target: "mi-15"), id: "card", defaults: h.defaults)
        let item = makeReturnResultHandoff(id: "first", roundtripId: "card", targetConvHex: conversation,
                                           text: "已经整理完成", createdAtMs: 100)
        let applied = await h.store.receiveReturnResultHandoff(item)
        XCTAssertTrue(applied)
        XCTAssertEqual(h.viewModel.messages.count, 1)
        XCTAssertEqual(h.viewModel.messages.last.flatMap { ChatCrossDeviceCardMetadata.card(for: $0) }?.payload.detailText, "已经整理完成")
        await probe.assertNoReport()
        XCTAssertTrue(PendingDeviceReply.load(h.defaults).isEmpty)
    }

    func testEmptyAndTechnicalReturnCannotConsumeLaterAnswer() async throws {
        let h = try await makeTimingGateHarness(autoGenerateResponses: true)
        defer {
            h.defaults.removePersistentDomain(forName: h.suiteName)
            try? FileManager.default.removeItem(at: h.convDir)
        }
        let conversation = try XCTUnwrap(h.viewModel.currentConversationId).toHexDashString()
        let probe = DeviceReportProbe(model: h.viewModel, store: h.store)
        PendingDeviceReply.track(.init(conversationId: conversation, target: "mi-15"), id: "rt", defaults: h.defaults)
        h.store.registerOutgoingTask(roundtripId: "rt", conversationId: conversation, target: "mi-15", name: nil)
        for (index, body) in [" ", #"{"accepted":true,"summary":"已接手"}"#, #"{"phase":"running","revision":2}"#].enumerated() {
            let item = makeReturnResultHandoff(id: "interim-\(index)", roundtripId: "rt",
                                               targetConvHex: conversation, text: body, createdAtMs: 100)
            _ = await h.store.receiveReturnResultHandoff(item)
        }
        XCTAssertNotNil(PendingDeviceReply.load(h.defaults)["rt"])
        XCTAssertFalse(try XCTUnwrap(h.store.crossDeviceTasks["rt"]).isSettled)
        XCTAssertTrue(h.viewModel.messages.allSatisfy { ChatCrossDeviceCardMetadata.card(for: $0)?.status == .running })
        let final = makeReturnResultHandoff(id: "final", roundtripId: "rt", targetConvHex: conversation,
                                           text: "结果已核对", createdAtMs: 110)
        let applied = await h.store.receiveReturnResultHandoff(final)
        XCTAssertTrue(applied)
        XCTAssertEqual(h.viewModel.messages.map { $0.toText() }, ["结果已核对"])
        XCTAssertTrue(PendingDeviceReply.load(h.defaults).isEmpty)
        await probe.assertNoReport()
    }

    func testReturnResultTimingGateDefersDuringGenerationAndSegmentedRevealThenFlushesFIFOAndAcks() async throws {
        let harness = try await makeTimingGateHarness()
        defer {
            harness.defaults.removePersistentDomain(forName: harness.suiteName)
            try? FileManager.default.removeItem(at: harness.convDir)
        }
        let viewModel = harness.viewModel
        let store = harness.store
        let convId = try XCTUnwrap(viewModel.currentConversationId)
        let convHex = convId.toHexDashString()

        // 1. Conversation C is actively generating + foreground segmented reveal feedback active.
        var isGenerating = true
        viewModel.generationActiveOverrideForTesting = { id in
            isGenerating && id == convId
        }
        let feedback = viewModel.completionFeedback
        feedback.setForegroundVisible(true)
        feedback.begin(runID: "run-seg-1")

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let ret1 = makeReturnResultHandoff(id: "hnd_tg_1", roundtripId: "rt_tg_1", targetConvHex: convHex, text: "小米第一条回复", createdAtMs: nowMs)
        var ret1Dup = ret1
        ret1Dup.id = "hnd_tg_1_retry"
        let ret2 = makeReturnResultHandoff(id: "hnd_tg_2", roundtripId: "rt_tg_2", targetConvHex: convHex, text: "小米第二条回复", createdAtMs: nowMs + 10)

        let applied1 = await store.receiveReturnResultHandoff(ret1)
        let applied1Dup = await store.receiveReturnResultHandoff(ret1Dup)
        let applied2 = await store.receiveReturnResultHandoff(ret2)

        XCTAssertFalse(applied1, "Busy target conversation must defer return_result")
        XCTAssertFalse(applied1Dup, "Duplicate delivery while busy must remain deferred")
        XCTAssertFalse(applied2, "Second return_result while busy must also queue")
        XCTAssertTrue(viewModel.messages.isEmpty, "Deferred return_result must not persist while generating")
        XCTAssertTrue(harness.deletedIds.snapshot().isEmpty, "Deferred return_result must not send DELETE ACK")
        XCTAssertEqual(
            store.pendingReturnResultHandoffsByConversation[convHex.lowercased()]?.map(\.resolvedRoundtripKey),
            ["rt_tg_1", "rt_tg_2"],
            "Queue must deduplicate by roundtripId ?? handoffId and preserve FIFO order"
        )

        // 2. LLM stream ends, but segmented reveal still has unrevealed tail pending drain.
        feedback.complete(runID: "run-seg-1", messageID: "local-msg-1", textParts: [0: "我已经发给小米了，等它回复。"])
        isGenerating = false
        viewModel.notifyConversationMayBeIdleForReturnResult(convId)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(viewModel.isConversationBusyForReturnResult(conversationIdHex: convHex), "Pending segmented reveal must keep timing gate closed")
        XCTAssertTrue(viewModel.messages.isEmpty, "Must not flush before segmented reveal drains")
        XCTAssertTrue(harness.deletedIds.snapshot().isEmpty, "Must not ACK before segmented reveal drains")

        // 3. Segmented reveal drains completely -> automatic FIFO flush + persist + ACK.
        feedback.didDrain(runID: "run-seg-1", messageID: "local-msg-1", partIndex: 0, text: "我已经发给小米了，等它回复。")
        for _ in 0..<40 where harness.deletedIds.snapshot().count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertFalse(store.hasPendingReturnResultHandoffs(for: convHex))
        XCTAssertEqual(viewModel.messages.map { $0.toText() }, ["小米第一条回复", "小米第二条回复"])
        XCTAssertEqual(harness.deletedIds.snapshot(), ["hnd_tg_1", "hnd_tg_2"])
    }

    func testReturnResultTimingGateDoesNotBlockIdleConversationWhileAnotherIsBusy() async throws {
        let harness = try await makeTimingGateHarness()
        defer {
            harness.defaults.removePersistentDomain(forName: harness.suiteName)
            try? FileManager.default.removeItem(at: harness.convDir)
        }
        let convStore = harness.conversationStore
        let viewModel = harness.viewModel
        let store = harness.store

        let convC = try XCTUnwrap(viewModel.currentConversationId)
        let convCHex = convC.toHexDashString()
        await convStore.newConversation()
        viewModel.reloadFromStore()
        let convD = try XCTUnwrap(viewModel.currentConversationId)
        XCTAssertNotEqual(convC, convD)

        // Conversation D is actively generating while C is idle.
        viewModel.generationActiveOverrideForTesting = { id in id == convD }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let retC = makeReturnResultHandoff(id: "hnd_idle_c", roundtripId: "rt_idle_c", targetConvHex: convCHex, text: "直接写入空闲会话 C", createdAtMs: nowMs)
        let applied = await store.receiveReturnResultHandoff(retC)

        XCTAssertTrue(applied, "Idle target conversation C must not be blocked by busy conversation D")
        XCTAssertFalse(store.hasPendingReturnResultHandoffs(for: convCHex))
        XCTAssertEqual(harness.deletedIds.snapshot(), ["hnd_idle_c"])
        let loadedC = try await convStore.loadConversationForOrchestration(convC)
        XCTAssertEqual(loadedC?.currentMessages.last?.toText(), "直接写入空闲会话 C")
        XCTAssertTrue(viewModel.messages.isEmpty, "Current busy conversation D must not be polluted")
    }

    func testReturnResultTimingGateFlushesOnCancelFailAndAfterSwitchingAway() async throws {
        let harness = try await makeTimingGateHarness()
        defer {
            harness.defaults.removePersistentDomain(forName: harness.suiteName)
            try? FileManager.default.removeItem(at: harness.convDir)
        }
        let convStore = harness.conversationStore
        let viewModel = harness.viewModel
        let store = harness.store

        let convC = try XCTUnwrap(viewModel.currentConversationId)
        let convCHex = convC.toHexDashString()

        // Case A: Cancel/fail terminal state flushes immediately.
        var isGeneratingC = true
        viewModel.generationActiveOverrideForTesting = { id in isGeneratingC && id == convC }
        let feedbackC = viewModel.completionFeedback
        feedbackC.setForegroundVisible(true)
        feedbackC.begin(runID: "run-cancel-1")

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let retCancel = makeReturnResultHandoff(id: "hnd_cancel_1", roundtripId: "rt_cancel_1", targetConvHex: convCHex, text: "取消后冲刷结果", createdAtMs: nowMs)
        let cancelDeferred = await store.receiveReturnResultHandoff(retCancel)
        XCTAssertFalse(cancelDeferred)
        XCTAssertTrue(harness.deletedIds.snapshot().isEmpty)

        isGeneratingC = false
        feedbackC.finishWithoutFeedback(runID: "run-cancel-1")
        for _ in 0..<40 where harness.deletedIds.snapshot().isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(viewModel.messages.map { $0.toText() }, ["取消后冲刷结果"])
        XCTAssertEqual(harness.deletedIds.snapshot(), ["hnd_cancel_1"])

        // Case B: While C is draining segmented reveal, user switches away to conversation D -> C still flushes & ACKs.
        isGeneratingC = true
        feedbackC.begin(runID: "run-switch-2")
        let retSwitch = makeReturnResultHandoff(id: "hnd_switch_2", roundtripId: "rt_switch_2", targetConvHex: convCHex, text: "切会话后照常落盘 C", createdAtMs: nowMs + 20)
        let switchDeferred = await store.receiveReturnResultHandoff(retSwitch)
        XCTAssertFalse(switchDeferred)
        feedbackC.complete(runID: "run-switch-2", messageID: "local-msg-2", textParts: [0: "本端尾段"])
        isGeneratingC = false

        // Switch UI away to D (ChatCompletionFeedbackVisibility calls setForegroundVisible(false) on C).
        await convStore.newConversation()
        viewModel.reloadFromStore()
        feedbackC.setForegroundVisible(false)

        for _ in 0..<40 where harness.deletedIds.snapshot().count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(store.hasPendingReturnResultHandoffs(for: convCHex))
        XCTAssertEqual(harness.deletedIds.snapshot(), ["hnd_cancel_1", "hnd_switch_2"])
        let loadedC = try await convStore.loadConversationForOrchestration(convC)
        XCTAssertEqual(loadedC?.currentMessages.last?.toText(), "切会话后照常落盘 C")
    }

    func testVoiceCallAndWaitingCommentaryTurnsDoNotDeadlockReturnResultTimingGate() async throws {
        let harness = try await makeTimingGateHarness()
        defer {
            harness.defaults.removePersistentDomain(forName: harness.suiteName)
            try? FileManager.default.removeItem(at: harness.convDir)
        }
        let viewModel = harness.viewModel
        let store = harness.store
        let convId = try XCTUnwrap(viewModel.currentConversationId)
        let convHex = convId.toHexDashString()
        let feedback = viewModel.runRegistry.current(for: convId).state.completionFeedback
        feedback.setForegroundVisible(true)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)

        // 1. Voice-call transcript assistant message is hidden from timeline: must NEVER pin hasActiveOrDrainingRun.
        let baseVoiceAssistant = UIMessage.companion.assistant(prompt: "好嘞，我让 Mac mini 去查。")
        let voiceTextPart = IosToolOutputJsonBridge.shared.mergeTextMetadata(
            part: UIMessagePart.Text(text: "好嘞，我让 Mac mini 去查。", metadata: nil),
            updates: [
                ChatVoiceCallMetadata.kindKey: ChatVoiceCallMetadata.transcriptKind,
                ChatVoiceCallMetadata.callIdKey: "voice-call-1"
            ]
        )
        let voiceAssistant = UIMessage(
            id: baseVoiceAssistant.id,
            role: .assistant,
            parts: [voiceTextPart],
            annotations: [],
            createdAt: baseVoiceAssistant.createdAt,
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        feedback.begin(runID: "voice-run-1")
        viewModel.finishCompletionFeedback(
            state: viewModel.currentRun.state,
            runID: "voice-run-1",
            succeeded: true,
            messages: [voiceAssistant],
            isVoiceCall: true
        )
        XCTAssertFalse(feedback.hasActiveOrDrainingRun, "语音通话隐藏转写不得挂起前台排空门控")
        XCTAssertFalse(viewModel.isConversationBusyForReturnResult(conversationIdHex: convHex))

        // 2. Ordinary chat tool turn with a leading waiting-commentary text part (projected to "" by displayTexts)
        //    + final visible text part must only wait on the visible part, then flush Mac mini's return_result.
        let baseCommentary = UIMessage.companion.assistant(prompt: "已经交给 Mac mini 去查了。")
        let commentaryMsgId = baseCommentary.id
        let commentaryAssistant = UIMessage(
            id: commentaryMsgId,
            role: .assistant,
            parts: [
                UIMessagePart.Text(text: ChatAsyncTaskSlot.keepaliveDefaultText, metadata: nil),
                UIMessagePart.Text(text: "已经交给 Mac mini 去查了。", metadata: nil)
            ],
            annotations: [],
            createdAt: baseCommentary.createdAt,
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        feedback.begin(runID: "tool-turn-1")
        viewModel.finishCompletionFeedback(
            state: viewModel.currentRun.state,
            runID: "tool-turn-1",
            succeeded: true,
            messages: [commentaryAssistant]
        )
        XCTAssertTrue(feedback.hasActiveOrDrainingRun, "最终可见尾段尚未排空前仍应保持门控")

        let macReturn = makeReturnResultHandoff(
            id: "hnd_mac_yysls",
            roundtripId: "rt_mac_yysls",
            targetConvHex: convHex,
            text: "《燕云十六声》二周年「破界」版 12 月 25 日上线。",
            createdAtMs: nowMs + 20
        )
        let appliedWhileDraining = await store.receiveReturnResultHandoff(macReturn)
        XCTAssertFalse(appliedWhileDraining)

        // Only the visible part (index 1) ever mounts in MessageBubbleView and calls didDrain; part 0 was projected to "".
        feedback.didDrain(
            runID: "tool-turn-1",
            messageID: commentaryMsgId.toHexDashString(),
            partIndex: 1,
            text: "已经交给 Mac mini 去查了。"
        )
        for _ in 0..<40 where !harness.deletedIds.snapshot().contains("hnd_mac_yysls") {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(feedback.hasActiveOrDrainingRun, "隐藏等待旁白不得阻塞排空完成")
        XCTAssertFalse(store.hasPendingReturnResultHandoffs(for: convHex))
        XCTAssertEqual(harness.deletedIds.snapshot(), ["hnd_mac_yysls"])
        XCTAssertEqual(viewModel.messages.last?.toText(), "《燕云十六声》二周年「破界」版 12 月 25 日上线。")
    }

    func testAndroidHighRiskApprovalUsesGlobalBannerOrExplicitOrigin() async throws {
        let suiteName = "test.android.approval.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let convDir = FileManager.default.temporaryDirectory.appendingPathComponent("android-approval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: convDir) }
        let convStore = IOSConversationStore(baseDirectory: convDir)
        await convStore.bootstrap()

        let viewModel = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: false)
        viewModel.conversationStore = convStore
        viewModel.reloadFromStore()
        let original = try XCTUnwrap(viewModel.currentConversationId)

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let androidDeviceId = "b8131813-8d6e-4cb5-b9ae-0922df2dacd0"
        let foreignAndroidConvId = UUID().uuidString.lowercased()
        let inboxResponse = """
        {
          "now": \(nowMs + 100),
          "approvals": [{
            "id": "android_apr_inbox_2",
            "originConversationId": "\(original.toHexDashString())",
            "kind": "tool_approval",
            "conversationId": "\(foreignAndroidConvId)",
            "toolCallId": "tc-inbox-2",
            "toolName": "android_virtual_screen_run",
            "detail": "在 OPPO Find X8 上执行高风险转账确认",
            "highRisk": true,
            "riskLevel": "L3",
            "requiresLocalApproval": false,
            "sourceDeviceId": "\(androidDeviceId)",
            "sourcePlatform": "android",
            "createdAtMs": \(nowMs + 50)
          }],
          "handoffs": [],
          "relayItems": [],
          "callReceipts": []
        }
        """
        let client = MacGatewayClient(addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", token: "test-token",
            transport: { request, _ in
                if request.url?.path == "/v2/cross-device/inbox" {
                    return (Data(inboxResponse.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
            })
        let store = MacGatewayStore(defaults: defaults, endpointRole: .cloud)
        store.configureForTesting(
            connection: .init(gatewayId: "gw", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "test-fp", deviceId: "ios-self-1"),
            client: client
        )
        store.pairedDevicesCapabilities = [
            IOSPairedDeviceCapabilitiesSnapshot(
                deviceId: androidDeviceId,
                deviceName: "OPPO Find X8 Ultra",
                platform: "android",
                protocol: "device-tool/1",
                appVersion: "1.0.0",
                tools: [],
                consent: [:],
                live: true,
                updatedAtMs: nowMs
            )
        ]
        store.activeCrossDeviceConversationExists = { id in
            guard let uuid = KotlinUuid.companion.parseOrNull(uuidString: id) else { return false }
            return try? await convStore.conversationExistsOrThrow(id: uuid)
        }
        store.activeCrossDeviceCardInserter = { card, targetConv in
            await viewModel.appendOrUpdateCrossDeviceCard(card, targetConversationIdHex: targetConv)
        }
        store.activeCrossDeviceCardStatusUpdater = { cardId, status, targetConv in
            await viewModel.updateCrossDeviceCardStatus(cardId: cardId, status: status, targetConversationIdHex: targetConv)
        }

        // 1. An executor-local conversation ID alone cannot identify an iPhone chat.
        let sseApprovalJSON = """
        {
          "id": "android_apr_sse_1",
          "kind": "tool_approval",
          "conversationId": "\(foreignAndroidConvId)",
          "toolCallId": "tc-sse-1",
          "toolName": "terminal_exec",
          "detail": "rm -rf /tmp/test",
          "highRisk": true,
          "riskLevel": "L3",
          "requiresLocalApproval": false,
          "sourceDeviceId": "\(androidDeviceId)",
          "sourcePlatform": "android",
          "createdAtMs": \(nowMs)
        }
        """
        await store.handleCrossDeviceStreamEvent(CrossDeviceEventEnvelope(
            eventSeq: 10, eventId: "apr-10", type: "approval.created", occurredAtMs: nowMs,
            conversationId: foreignAndroidConvId, payloadData: Data(sseApprovalJSON.utf8)
        ))
        XCTAssertEqual(store.pendingCrossDeviceApprovals.map(\.id), ["android_apr_sse_1"])
        let visible = IOSCrossDeviceApprovalsBanner.visibleItems(
            allPending: store.pendingCrossDeviceApprovals, suppressedRequestIds: [])
        XCTAssertEqual(visible.map(\.id), ["android_apr_sse_1"])
        let item = try XCTUnwrap(visible.first)
        XCTAssertEqual(item.sourceDeviceId, androidDeviceId)
        XCTAssertTrue(item.highRisk)
        XCTAssertNil(store.approvalOwner(item))
        XCTAssertTrue(viewModel.messages.compactMap(ChatCrossDeviceCardMetadata.card(for:)).isEmpty)

        let revised = sseApprovalJSON.replacingOccurrences(of: "rm -rf /tmp/test", with: "更新后的操作")
        await store.handleCrossDeviceStreamEvent(CrossDeviceEventEnvelope(
            eventSeq: 11, eventId: "apr-11", type: "approval.created", occurredAtMs: nowMs + 5,
            conversationId: foreignAndroidConvId, payloadData: Data(revised.utf8)
        ))
        XCTAssertEqual(store.pendingCrossDeviceApprovals.map(\.detail), ["更新后的操作"])
        XCTAssertTrue(viewModel.messages.compactMap(ChatCrossDeviceCardMetadata.card(for:)).isEmpty)

        // 2. A status sync clears the global entry without creating a chat card.
        let syncedJSON = """
        {"id":"android_apr_sse_1","status":"approved","actorDeviceId":"\(androidDeviceId)","conversationId":"\(foreignAndroidConvId)"}
        """
        await store.handleCrossDeviceStreamEvent(CrossDeviceEventEnvelope(
            eventSeq: 12, eventId: "apr-12", type: "approval.status_synced", occurredAtMs: nowMs + 10,
            conversationId: foreignAndroidConvId, payloadData: Data(syncedJSON.utf8)
        ))
        XCTAssertTrue(store.pendingCrossDeviceApprovals.isEmpty, "approval.status_synced 必须清除顶部横幅中的待审批项")
        XCTAssertTrue(viewModel.messages.compactMap(ChatCrossDeviceCardMetadata.card(for:)).isEmpty)

        // 3. Deliver a linked inbox approval after switching away from its origin.
        let switched = await viewModel.startNewConversation(reuseEmpty: false)
        XCTAssertTrue(switched)
        viewModel.reloadFromStore()
        XCTAssertNotEqual(original, viewModel.currentConversationId)
        let polled = await store.pollCrossDeviceInboxOnce()
        XCTAssertTrue(polled)
        XCTAssertEqual(store.lastCrossDeviceInboxCursorMs, nowMs + 100)
        XCTAssertEqual(store.pendingCrossDeviceApprovals.map(\.id), ["android_apr_inbox_2"])
        let pending = try await convStore.loadConversationForOrchestration(original)
        let inboxCard = pending?.currentMessages.compactMap(ChatCrossDeviceCardMetadata.card(for:))
            .first { $0.cardId == "approval:android_apr_inbox_2" }
        XCTAssertEqual(inboxCard?.sourceDeviceName, "OPPO Find X8 Ultra")
        XCTAssertEqual(inboxCard?.status, .pending)
        XCTAssertTrue(viewModel.messages.compactMap(ChatCrossDeviceCardMetadata.card(for:)).isEmpty)

        let resolved = syncedJSON.replacingOccurrences(of: "android_apr_sse_1", with: "android_apr_inbox_2")
        await store.handleCrossDeviceStreamEvent(CrossDeviceEventEnvelope(
            eventSeq: 13, eventId: "apr-13", type: "approval.status_synced", occurredAtMs: nowMs + 110,
            conversationId: foreignAndroidConvId, payloadData: Data(resolved.utf8)
        ))
        XCTAssertTrue(store.pendingCrossDeviceApprovals.isEmpty)
        let saved = try await convStore.loadConversationForOrchestration(original)
        let cards = saved?.currentMessages.compactMap(ChatCrossDeviceCardMetadata.card(for:))
        XCTAssertEqual(cards?.filter { $0.cardId == "approval:android_apr_inbox_2" }.map(\.status), [.done])
        XCTAssertTrue(viewModel.messages.compactMap(ChatCrossDeviceCardMetadata.card(for:)).isEmpty)

        let opaqueID = "android-session-42"
        var opaqueCard = try XCTUnwrap(inboxCard)
        opaqueCard.cardId = "approval:android_apr_opaque"
        let inserted = await viewModel.appendOrUpdateCrossDeviceCard(opaqueCard, targetConversationIdHex: opaqueID)
        XCTAssertFalse(inserted)
        XCTAssertTrue(viewModel.messages.compactMap(ChatCrossDeviceCardMetadata.card(for:)).isEmpty)
        let current = try XCTUnwrap(viewModel.currentConversationId)
        let linked = await viewModel.appendOrUpdateCrossDeviceCard(opaqueCard, targetConversationIdHex: current.toHexDashString())
        XCTAssertTrue(linked)
        await viewModel.updateCrossDeviceCardStatus(cardId: opaqueCard.cardId, status: .failed,
                                                   targetConversationIdHex: opaqueID)
        XCTAssertEqual(viewModel.messages.compactMap(ChatCrossDeviceCardMetadata.card(for:)).last?.status, .failed)

        // 4. Cold-start recovery: after recreating ChatViewModel on another conversation,
        // a foreign approval.status_synced still resolves the persisted owner conversation on disk.
        let coldStartCardOwner = try XCTUnwrap(viewModel.currentConversationId)
        var coldStartCard = try XCTUnwrap(inboxCard)
        coldStartCard.cardId = "approval:android_apr_cold_start"
        coldStartCard.status = .pending
        let coldInserted = await viewModel.appendOrUpdateCrossDeviceCard(coldStartCard, targetConversationIdHex: coldStartCardOwner.toHexDashString())
        XCTAssertTrue(coldInserted)
        let restartedViewModel = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults), autoGenerateResponses: false)
        restartedViewModel.conversationStore = convStore
        restartedViewModel.reloadFromStore()
        let restartedSwitched = await restartedViewModel.startNewConversation(reuseEmpty: false)
        XCTAssertTrue(restartedSwitched)
        restartedViewModel.reloadFromStore()
        XCTAssertNotEqual(coldStartCardOwner, restartedViewModel.currentConversationId)
        XCTAssertTrue(restartedViewModel.pendingApprovalCardOwners.isEmpty)
        await restartedViewModel.updateCrossDeviceCardStatus(
            cardId: coldStartCard.cardId,
            status: .done,
            targetConversationIdHex: foreignAndroidConvId
        )
        let savedColdStart = try await convStore.loadConversationForOrchestration(coldStartCardOwner)
        let coldStartCards = savedColdStart?.currentMessages.compactMap(ChatCrossDeviceCardMetadata.card(for:))
        XCTAssertEqual(coldStartCards?.filter { $0.cardId == coldStartCard.cardId }.map(\.status), [.done])
        XCTAssertNil(CrossDeviceInboxCardHistory.approvalCardOwner(coldStartCard.cardId, defaults: defaults))
    }
}
