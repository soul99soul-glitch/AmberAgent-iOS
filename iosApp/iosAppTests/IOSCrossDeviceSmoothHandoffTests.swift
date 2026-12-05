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
        XCTAssertTrue(ChatToolRuntime.isPairedCrossDeviceTarget(
            toolName: CrossDeviceToolNames.delegateTo, arguments: #"{"target":"mac","task":"整理文档"}"#, pairedDeviceIds: paired, hasMacConnection: true, hasCloudConnection: true
        ))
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
            arguments: #"{"target":"mac","task":"检查日志"}"#,
            conversationId: "conv-h01",
            egressAuthorization: nil
        )
        XCTAssertTrue(output.contains("egress_authorization_required"), "H-01 egress gate must reject unauthorized execution")

        let grant = CrossDeviceEgressAuthorization(
            name: CrossDeviceToolNames.delegateTo,
            arguments: #"{"target":"mac","task":"检查日志"}"#,
            conversationId: "conv-h01",
            target: "mac-1"
        )
        XCTAssertNotNil(grant)
        XCTAssertTrue(grant!.consume(
            name: CrossDeviceToolNames.delegateTo,
            arguments: #"{"target":"mac","task":"检查日志"}"#,
            conversationId: "conv-h01",
            target: "mac-1"
        ))
        XCTAssertFalse(grant!.consume(
            name: CrossDeviceToolNames.delegateTo,
            arguments: #"{"target":"mac","task":"检查日志"}"#,
            conversationId: "conv-h01",
            target: "mac-1"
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
}
