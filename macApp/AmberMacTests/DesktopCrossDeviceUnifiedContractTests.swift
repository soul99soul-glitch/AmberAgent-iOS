import Foundation
import XCTest
@testable import AmberMac

@MainActor
final class DesktopCrossDeviceUnifiedContractTests: XCTestCase {

    // MARK: - 1. §3 Unified Tool Declarations & Approval Gates

    func testUnifiedToolDeclarationsAndApprovalPolicy() throws {
        let all = DesktopToolRegistry.declarations
        let byName = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })

        let expected = [
            "device_list",
            "send_to_device",
            "device_send_file",
            "device_screen_snapshot",
            "device_screen_record",
            "device_call",
            "delegate_to",
        ]
        for name in expected {
            XCTAssertNotNil(byName[name], "Missing macOS tool declaration: \(name)")
        }

        let removed = [
            "relay_send_to_device",
            "relay_list_inbox",
            "relay_receive_item",
            "handoff_to_device",
        ]
        for name in removed {
            XCTAssertNil(byName[name], "Removed legacy tool must NOT be declared to LLM: \(name)")
        }

        XCTAssertEqual(byName["device_list"]?.needsApproval, false)
        XCTAssertEqual(byName["send_to_device"]?.needsApproval, true)
        XCTAssertEqual(byName["delegate_to"]?.needsApproval, true)
        XCTAssertEqual(byName["device_screen_snapshot"]?.needsApproval, true)
        XCTAssertEqual(byName["device_send_file"]?.needsApproval, true)

        // delegate_to narrowed strictly to cloud only
        let delegateSchema = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(XCTUnwrap(byName["delegate_to"]?.parametersJSON).utf8)) as? [String: Any]
        )
        let delegateProps = try XCTUnwrap(delegateSchema["properties"] as? [String: Any])
        let targetSpec = try XCTUnwrap(delegateProps["target"] as? [String: Any])
        XCTAssertEqual(targetSpec["enum"] as? [String], ["cloud"])

        // device_call & device_send_file explicitly draw boundary against send_to_device
        XCTAssertTrue(byName["device_call"]?.description.contains("send_to_device") == true)
        XCTAssertTrue(byName["device_send_file"]?.description.contains("send_to_device") == true)

        // Skill scope permits all converged cross-device tools and drops removed ones when constrained
        var constrainedScope = DesktopSkillToolScope()
        constrainedScope.apply(["workspace_file_read"])
        for name in expected {
            XCTAssertTrue(constrainedScope.permits(name), "Skill scope should permit \(name)")
        }
        for name in removed {
            XCTAssertFalse(constrainedScope.permits(name), "Skill scope should not unconditionally permit removed \(name)")
        }
    }

    // MARK: - 2. §4 Card Persistence & Restart Survival + Local Agent Readability

    func testAllFiveCrossDeviceCardsPersistAcrossRestartAndRemainAgentReadable() async throws {
        let cards: [CrossDeviceCard] = [
            CrossDeviceCard(
                kind: .screen, cardId: "m-screen", sourceDeviceId: "and-1", sourceDeviceName: "小米手机",
                title: "小米手机 屏幕画面", status: .done, createdAt: 2001,
                payload: CrossDeviceCardPayload(imageRef: "/tmp/and-screen.jpg")
            ),
            CrossDeviceCard(
                kind: .result, cardId: "m-result", sourceDeviceId: "cloud", sourceDeviceName: "云端",
                title: "检索今日日程", status: .done, createdAt: 2002,
                payload: CrossDeviceCardPayload(
                    targetLabel: "云端",
                    summary: "今日共 2 个会议",
                    detailText: "10:00 产品同步会；15:30 架构评审。",
                    attachments: [CrossDeviceCardAttachment(name: "agenda.pdf", mimeType: "application/pdf", sizeBytes: 8192, relayId: "r-agenda")]
                )
            ),
            CrossDeviceCard(
                kind: .file, cardId: "m-file", sourceDeviceId: "ios-1", sourceDeviceName: "iPhone",
                title: "发票.pdf", status: .done, createdAt: 2003,
                payload: CrossDeviceCardPayload(name: "发票.pdf", mimeType: "application/pdf", sizeBytes: 4096, relayId: "r-inv", localPath: "/tmp/invoice.pdf")
            ),
            CrossDeviceCard(
                kind: .approval, cardId: "m-approval", sourceDeviceId: "cloud", sourceDeviceName: "云端",
                title: "待你确认 · send_email", status: .pending, createdAt: 2004,
                payload: CrossDeviceCardPayload(requestId: "apr-9", actionSummary: "向客户发送邮件", riskLevel: "L2", expiresAt: 9999999999)
            ),
            CrossDeviceCard(
                kind: .handoff, cardId: "m-handoff", sourceDeviceId: "ios-1", sourceDeviceName: "iPhone",
                title: "从 iPhone 接力", status: .pending, createdAt: 2005,
                payload: CrossDeviceCardPayload(summary: "正在排查登录接口超时", handoffId: "h-9", direction: "in", messageCount: 8)
            )
        ]

        let conversation = DesktopConversation(
            title: "跨设备卡片持久化测试",
            messages: cards.map { DesktopMessage.crossDeviceCardMessage(card: $0) }
        )

        // Persist through JSON round-trip (same wire encoding used by DesktopKMPConversationStorage / export)
        let encoded = try DesktopJSON.encode(conversation)
        let reloaded = try DesktopJSON.decode(DesktopConversation.self, from: encoded)
        XCTAssertEqual(reloaded.messages.count, 5)
        XCTAssertEqual(reloaded.messages.compactMap(\.crossDeviceCard), cards)

        // Agent-readable text survives restart
        XCTAssertTrue(reloaded.messages[1].text.contains("10:00 产品同步会"))
        XCTAssertTrue(reloaded.messages[1].text.contains("agenda.pdf"))
        XCTAssertEqual(cards[1].attributedAuthorName(baseName: "赵匡胤"), "赵匡胤·云端")
    }

    // MARK: - 3. §0.4 / §0.5 Workspace Result Write-Back & Full-Context Handoff New Conversation

    func testWorkspaceResultWriteBackAndHandoffNewConversation() async throws {
        let suite = "amber.xdev.contract.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let initialConv = DesktopConversation(title: "主对话", messages: [DesktopMessage(role: .user, text: "帮我查一下云端状态")])
        let storage = DesktopMemoryConversationStorage([initialConv])
        final class NoopProvider: DesktopTextProvider {
            func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
                DesktopGeneration()
            }
        }
        let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: NoopProvider(), initialConversations: [initialConv])
        let mainID = try XCTUnwrap(workspace.selectedID)

        // 1) Write back a delegated result card into local conversation
        let resultCard = CrossDeviceCard(
            kind: .result,
            cardId: "result:cloud:1",
            sourceDeviceId: "cloud",
            sourceDeviceName: "云端",
            title: "查云端状态",
            status: .done,
            createdAt: 3000,
            payload: CrossDeviceCardPayload(targetLabel: "云端", summary: "服务正常", detailText: "全部巡检节点在线，延迟 28ms。")
        )
        XCTAssertTrue(workspace.appendOrUpdateCrossDeviceCard(resultCard, conversationIdHex: mainID.uuidString.lowercased()))
        let updatedConv = try XCTUnwrap(workspace.conversations.first(where: { $0.id == mainID }))
        XCTAssertEqual(updatedConv.messages.last?.crossDeviceCard, resultCard)
        let cardSlot = DesktopBubbleArrivals.Slot.local(mainID, try XCTUnwrap(updatedConv.messages.last?.rowIdentity))
        XCTAssertTrue(try XCTUnwrap(workspace.bubbleArrivals[cardSlot]).claim(.row))
        XCTAssertTrue(workspace.appendOrUpdateCrossDeviceCard(resultCard, conversationIdHex: mainID.uuidString))
        XCTAssertFalse(try XCTUnwrap(workspace.bubbleArrivals[cardSlot]).claim(.row))
        XCTAssertTrue(updatedConv.messages.last?.text.contains("延迟 28ms") == true)

        // 2) Accept incoming handoff -> continues in CURRENT local conversation with one-line marker + persistent continuity (not new conversation or draft!)
        let handoff = DesktopUnifiedHandoffItem(
            id: "hoff-ios-1",
            sourceConversationId: "ios-conv-1",
            title: "重构跨设备协议",
            summary: "已在手机上确定统一字段名，准备在 Mac 上写测试",
            messages: [
                CrossDeviceHandoffMessage(role: "user", text: "先把四个端对齐"),
                CrossDeviceHandoffMessage(role: "assistant", text: "好的，已按合同拆出 P0 清单")
            ],
            pendingTask: "跑完单测并提交",
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone 18 Pro",
            sourcePlatform: "ios",
            createdAtMs: 4000,
            expiresAtMs: 9_999_999_999_000
        )
        var expired = handoff
        expired.expiresAtMs = 1
        let expiredID = await workspace.continueFromHandoffInCurrentConversation(expired, autoGreet: false)
        XCTAssertNil(expiredID)
        XCTAssertEqual(workspace.selectedID, mainID)

        let acceptedID = await workspace.continueFromHandoffInCurrentConversation(handoff, autoGreet: false)
        let targetConvID = try XCTUnwrap(acceptedID)
        XCTAssertEqual(targetConvID, mainID)
        XCTAssertEqual(workspace.selectedID, mainID)
        XCTAssertTrue(workspace.draft.isEmpty)

        let handedOff = try XCTUnwrap(workspace.conversations.first(where: { $0.id == mainID }))
        let marker = try XCTUnwrap(handedOff.messages.last?.crossDeviceCard)
        XCTAssertEqual(marker.kind, .handoff)
        XCTAssertEqual(marker.cardId, "handoff:continued:hoff-ios-1")
        XCTAssertEqual(marker.status, .done)
        XCTAssertEqual(marker.payload.direction, "in")
        XCTAssertFalse(handedOff.messages.contains(where: { $0.role == .user && $0.text == "先把四个端对齐" }))
        let record = try XCTUnwrap(workspace.activeContinuityContext(for: mainID))
        XCTAssertEqual(record.continuityId, "handoff:hoff-ios-1")
        XCTAssertEqual(record.pendingTask, "跑完单测并提交")
        XCTAssertEqual(record.recentMessages.count, 2)
    }

    func testCrossDevicePrivacyGatesCoverAliasesAndRemoteScreenArguments() {
        XCTAssertTrue(CrossDeviceToolNames.requiresSingleApproval("device_screen_snapshot", arguments: "{}"))
        XCTAssertTrue(CrossDeviceToolNames.requiresSingleApproval("device_send_file", arguments: "{}"))
        XCTAssertTrue(CrossDeviceToolNames.requiresSingleApproval("relay_send_to_device", arguments: #"{"kind":" IMAGE "}"#))
        XCTAssertTrue(CrossDeviceToolNames.requiresSingleApproval("device_call", arguments: #"{"tool":" screen.snapshot "}"#))
        XCTAssertFalse(CrossDeviceToolNames.requiresSingleApproval("device_call", arguments: #"{"tool":"device_status"}"#))
        XCTAssertFalse(CrossDeviceToolNames.requiresSingleApproval("relay_send_to_device", arguments: #"{"kind":"clipboard","text":"hello"}"#))
    }

    // MARK: - 4. §2.3 Handoff Context Limits (≤800 summary, ≤30 messages newest-to-oldest, ≤256 KiB)

    func testHandoffBuilderEnforcesContractLimits() throws {
        let manyMessages = (1...45).map { idx in
            CrossDeviceHandoffMessage(role: idx % 2 == 0 ? "assistant" : "user", text: "消息-\(idx)")
        }
        let longSummary = String(repeating: "摘", count: 1_200)
        let req = CrossDeviceHandoffBuilder.buildRequest(
            targetDeviceId: "mac-1",
            sourceDeviceName: "iPhone",
            sourceConversationId: "conv-x",
            title: "长对话",
            summary: longSummary,
            messages: manyMessages,
            pendingTask: "继续"
        )
        XCTAssertEqual(req.summary.count, 800)
        XCTAssertEqual(req.messages.count, 30)
        XCTAssertEqual(req.messages.first?.text, "消息-16")
        XCTAssertEqual(req.messages.last?.text, "消息-45")
        let encoded = try JSONEncoder().encode(req)
        XCTAssertLessThanOrEqual(encoded.count, 256 * 1024)
    }

    // MARK: - 5. Original File Preservation on macOS (Scanned PDF & Arbitrary Binary File)

    func testDocumentImportPreservesOriginalPDFAndBinaryFile() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-orig-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Scanned/empty PDF must NOT fail and must keep application/pdf + preservedFileURL
        let pdfURL = tmpDir.appendingPathComponent("scanned.pdf")
        let pdfData = Data("%PDF-1.4\n%%EOF".utf8)
        try pdfData.write(to: pdfURL)
        let pdfDoc = try await DesktopDocumentImport.read(pdfURL)
        XCTAssertEqual(pdfDoc.kind, .pdf)
        XCTAssertEqual(pdfDoc.mimeType, "application/pdf")
        XCTAssertNotNil(pdfDoc.preservedFileURL)
        let pdfAttachment = DesktopMessageAttachment(pdfDoc)
        XCTAssertEqual(pdfAttachment.mimeType, "application/pdf")
        XCTAssertNotNil(pdfAttachment.localPath)

        // Arbitrary binary file (e.g. .xlsx) must NOT be rejected
        let xlsxURL = tmpDir.appendingPathComponent("budget.xlsx")
        let xlsxData = Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00])
        try xlsxData.write(to: xlsxURL)
        let xlsxDoc = try await DesktopDocumentImport.read(xlsxURL)
        XCTAssertEqual(xlsxDoc.kind, .file)
        XCTAssertEqual(xlsxDoc.mimeType, "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
        XCTAssertNotNil(xlsxDoc.preservedFileURL)
    }

    // MARK: - 6. HTTP 404 Error Mapping & Degradation Flags

    func testHTTP404MapsToNotFoundAndDegradesGracefully() {
        let error = DesktopCloudClient.responseError(status: 404, data: Data(#"{"error":"not_found"}"#.utf8))
        XCTAssertEqual(error, .notFound)

        var availability = CrossDeviceCloudFeatureAvailability()
        XCTAssertTrue(availability.deviceCallsSupported)
        XCTAssertTrue(availability.crossDeviceInboxSupported)
        XCTAssertTrue(availability.screenPeekSupported)
        availability.deviceCallsSupported = false
        availability.crossDeviceInboxSupported = false
        availability.screenPeekSupported = false
        availability.reset()
        XCTAssertTrue(availability.deviceCallsSupported)
        XCTAssertTrue(availability.crossDeviceInboxSupported)
        XCTAssertTrue(availability.screenPeekSupported)
    }

    // MARK: - 7. Addendum: Mac Explicit capabilities.consent, Inbox Deduplication & Handoff Roles

    func testMacCapabilitiesConsentReportsAndRevokesScreenRunTaskAndOpenUrl() {
        let suite = "amber.xdev.mac.consent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let consent = DesktopDeviceToolConsentStore(defaults: defaults)
        let executor = DesktopDeviceToolExecutor(consentStore: consent)

        // Default OFF
        let initial = executor.buildCapabilitiesPayload(appVersion: "2.8.0")
        XCTAssertEqual(initial.consent["screen.snapshot"], false)
        XCTAssertEqual(initial.consent["mac_run_task"], false)
        XCTAssertEqual(initial.consent["mac_open_url"], false)
        XCTAssertFalse(initial.tools.contains("screen.snapshot"))
        XCTAssertFalse(initial.tools.contains("mac_run_task"))
        XCTAssertFalse(initial.tools.contains("mac_open_url"))

        // Toggle ON -> reported in both consent & tools
        consent.screenSnapshot = true
        consent.macRunTask = true
        consent.macOpenUrl = true
        let enabled = executor.buildCapabilitiesPayload(appVersion: "2.8.0")
        XCTAssertEqual(enabled.consent["screen.snapshot"], true)
        XCTAssertEqual(enabled.consent["mac_run_task"], true)
        XCTAssertEqual(enabled.consent["mac_open_url"], true)
        XCTAssertTrue(enabled.tools.contains("screen.snapshot"))
        XCTAssertTrue(enabled.tools.contains("mac_run_task"))
        XCTAssertTrue(enabled.tools.contains("mac_open_url"))

        // Toggle OFF -> revoked in both consent & tools
        consent.screenSnapshot = false
        consent.macRunTask = false
        consent.macOpenUrl = false
        let revoked = executor.buildCapabilitiesPayload(appVersion: "2.8.0")
        XCTAssertEqual(revoked.consent["screen.snapshot"], false)
        XCTAssertEqual(revoked.consent["mac_run_task"], false)
        XCTAssertEqual(revoked.consent["mac_open_url"], false)
        XCTAssertFalse(revoked.tools.contains("screen.snapshot"))
        XCTAssertFalse(revoked.tools.contains("mac_run_task"))
        XCTAssertFalse(revoked.tools.contains("mac_open_url"))
    }

    func testInboxDeduplicatorPreventsDuplicatesOnBoundaryMillisecondReplay() {
        let first = CrossDeviceInboxCallReceipt(callId: "call-1", status: "pending", createdAtMs: 1000)
        let replayUpdated = CrossDeviceInboxCallReceipt(callId: "call-1", status: "completed", createdAtMs: 1000)
        let second = CrossDeviceInboxCallReceipt(callId: "call-2", status: "completed", createdAtMs: 1001)

        let merged = CrossDeviceInboxDeduplicator.mergeByID(
            incoming: [replayUpdated, second],
            existing: [first],
            orderBy: { ($0.createdAtMs ?? 0) > ($1.createdAtMs ?? 0) }
        )
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged.first?.callId, "call-2")
        XCTAssertEqual(merged.last?.callId, "call-1")
        XCTAssertEqual(merged.last?.status, "completed")
    }

    func testHandoffBuilderOnlyAllowsUserAndAssistantRoles() {
        let req = CrossDeviceHandoffBuilder.buildRequest(
            sourceDeviceName: "Mac",
            sourceConversationId: "c-mac",
            title: "角色过滤测试",
            summary: "摘要",
            messages: [
                CrossDeviceHandoffMessage(role: "system", text: "sys"),
                CrossDeviceHandoffMessage(role: "tool", text: "tool-out"),
                CrossDeviceHandoffMessage(role: "user", text: "你好"),
                CrossDeviceHandoffMessage(role: "assistant", text: "在的")
            ]
        )
        XCTAssertEqual(req.messages.map(\.role), ["user", "assistant"])
    }

    // MARK: - H-01 Host Egress Authorization Gate

    func testH01MacUnauthorizedHandoffAndDelegateProduceZeroUploadsAndHistoryReads() async throws {
        let suite = "test.h01.mac.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let tokens = DesktopCloudSelfTests.MemoryTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test-token")
        let paired = DesktopCloudConnection(gatewayId: "cloud-test", name: "Test", addrs: ["127.0.0.1"], port: 1,
            fingerprint: "test", deviceId: "mac-test")
        defaults.set(try JSONEncoder().encode(paired), forKey: "desktop.cloudSelf.connection.v1")
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults, tokens: tokens
        )
        var historyReads = 0
        var delegateCalls = 0
        let convId = UUID().uuidString.lowercased()

        store.pairedDevicesCapabilities = [
            .init(deviceId: "ios-1", deviceName: "iPhone 18 Pro", platform: "ios", protocol: "v2", appVersion: "2.9.0", tools: [], consent: [:], live: true, updatedAtMs: 1_000)
        ]
        store.activeConversationRecentContextProvider = { _, _ in
            historyReads += 1
            return []
        }

        let sendOut = await store.executeRelayAgentTool(
            name: DesktopCrossDevicePhase2ToolNames.sendToDevice,
            argumentsJSON: #"{"deviceId":"ios-1","message":"帮我查一下日程","includeContext":true}"#,
            conversationId: convId
        )
        let sendObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(sendOut.utf8)) as? [String: Any])
        XCTAssertEqual(sendObj["ok"] as? Bool, false)
        XCTAssertEqual(sendObj["status"] as? String, "pending_confirmation")
        XCTAssertEqual(sendObj["error"] as? String, "egress_authorization_required")

        let delegateOut = await store.executeRelayAgentTool(
            name: CrossDeviceToolNames.delegateTo,
            argumentsJSON: #"{"target":"cloud","task":"把本机聊天摘要发去云端"}"#,
            conversationId: convId,
            delegateExecutor: { _, _, _ in
                delegateCalls += 1
                return .success((status: .done, summary: "done", detailText: "done", attachments: []))
            }
        )
        let delegateObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(delegateOut.utf8)) as? [String: Any])
        XCTAssertEqual(delegateObj["ok"] as? Bool, false)
        XCTAssertEqual(delegateObj["status"] as? String, "pending_confirmation")
        XCTAssertEqual(delegateObj["error"] as? String, "egress_authorization_required")

        XCTAssertEqual(historyReads, 0)
        XCTAssertEqual(delegateCalls, 0)

        let directTask = await store.executeRelayAgentTool(name: CrossDeviceToolNames.deviceCall,
            argumentsJSON: #"{"deviceId":"other-mac","tool":"mac_run_task","arguments":{"task":"整理笔记"}}"#,
            conversationId: convId)
        XCTAssertTrue(directTask.contains("egress_authorization_required"))

        // delegate_to now strictly rejects target="mac"
        let macDelegateOut = await store.executeRelayAgentTool(name: CrossDeviceToolNames.delegateTo,
            argumentsJSON: #"{"target":"mac","task":"在本机整理"}"#, conversationId: convId,
            delegateExecutor: { _, _, _ in
                XCTFail("delegate_to must reject target=mac")
                return .success((status: .done, summary: "ok", detailText: "ok", attachments: []))
            })
        XCTAssertTrue(macDelegateOut.contains("invalid_args"))

        // Authorized delegate_to succeeds once for matching conversation and target
        let approvedOut = await store.executeRelayAgentTool(
            name: CrossDeviceToolNames.delegateTo,
            argumentsJSON: #"{"target":"cloud","task":"整理笔记"}"#,
            conversationId: convId,
            cardInserter: { _, _ in true },
            delegateExecutor: { target, _, _ in
                delegateCalls += 1
                XCTAssertEqual(target, "cloud")
                return .success((status: .done, summary: "ok", detailText: "ok", attachments: []))
            },
            egressAuthorization: CrossDeviceEgressAuthorization(
                name: CrossDeviceToolNames.delegateTo, arguments: #"{"target":"cloud","task":"整理笔记"}"#, conversationId: convId,
                target: "cloud-test", pairingDeviceId: "mac-test"
            )
        )
        let approvedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(approvedOut.utf8)) as? [String: Any])
        XCTAssertEqual(approvedObj["ok"] as? Bool, true)
        XCTAssertEqual(delegateCalls, 1)
    }

    func testRemovedLegacyCrossDeviceToolsRejectedByExecutor() async throws {
        let suite = "test.h01.mac.removed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults
        )
        let convId = UUID().uuidString.lowercased()
        for legacy in [
            CrossDeviceToolNames.handoffToDevice,
            CrossDeviceToolNames.relaySendToDevice,
            CrossDeviceToolNames.relayListInbox,
            CrossDeviceToolNames.relayReceiveItem,
        ] {
            let out = await store.executeRelayAgentTool(name: legacy, argumentsJSON: "{}", conversationId: convId)
            XCTAssertTrue(out.contains("unsupported_tool"), "Legacy tool \(legacy) must return unsupported_tool")
        }
    }

    // MARK: - Note archive feedback

    func testNoteArchiveFeedbackRetriesAfterServerFailure() async throws {
        let suite = "test.note.archive.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            DeviceRenameStubURLProtocol.setHandler(nil)
        }
        let tokens = DesktopCloudSelfTests.MemoryTokens()
        let paired = DesktopCloudConnection(gatewayId: suite, name: "Cloud", addrs: ["127.0.0.1"],
            port: 47821, fingerprint: "test", deviceId: "test")
        defaults.set(try JSONEncoder().encode(paired), forKey: "desktop.cloudSelf.connection.v1")
        tokens.store(key: "cloudSelf.deviceToken", value: "test")
        let cloud = DesktopCloudSelfStore(settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            searchSettings: DesktopSearchSettings(defaults: defaults), defaults: defaults, tokens: tokens, autoStartDeviceToolLoop: false)
        cloud.client = DesktopCloudClient(addrs: paired.addrs, port: paired.port, fingerprint: "test", token: "test",
            protocolClasses: [DeviceRenameStubURLProtocol.self])
        DeviceRenameStubURLProtocol.setHandler { request, _ in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v2/proactive/notes/snapshot")
            return (200, Data(#"{"throughSeq":50,"signalIds":["old","abc_1"]}"#.utf8))
        }
        let client = try XCTUnwrap(cloud.client)
        let snapshot = try await client.noteArchiveSnapshot()
        XCTAssertEqual(snapshot, ["old", "abc_1"])
        let notes = DesktopAgentNotesStore()
        cloud.boundAgentNotes = notes
        let card = DesktopProactiveCard(signalId: "abc_1", eventId: "event", seq: 1, title: "提醒", text: "正文")
        let entries = DesktopNotesWallBuilder.build(notesState: notes.state, cloudCards: [card]).entries
        try notes.archiveEntries(entries, gateway: suite)
        DeviceRenameStubURLProtocol.setHandler { _, _ in (500, Data()) }
        await cloud.syncNoteArchives()
        XCTAssertTrue(cloud.archiveSyncFailed)
        XCTAssertEqual(notes.state.pendingDismissals?[suite], ["abc_1"])
        DeviceRenameStubURLProtocol.setHandler { request, body in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/v2/proactive/signals/abc_1/feedback")
            XCTAssertEqual(request.url?.query, "conversationId=" + DesktopCloudDialogueProjection.primaryConversationID)
            XCTAssertEqual(try? JSONDecoder().decode([String: String].self, from: body ?? Data()), ["action": "archive"])
            return (200, Data(#"{"ok":true,"action":"archive","applied":false}"#.utf8))
        }
        await cloud.syncNoteArchives()
        XCTAssertFalse(cloud.archiveSyncFailed)
        XCTAssertTrue(notes.state.pendingDismissals?[suite]?.isEmpty == true)
        XCTAssertTrue(notes.state.archivedCloudSignalIds.contains("abc_1"))
        try notes.archiveEntries([], gateway: suite, snapshot: ["old"])
        DeviceRenameStubURLProtocol.setHandler { _, _ in (404, Data(#"{"error":"signal_not_found"}"#.utf8)) }
        await cloud.syncNoteArchives()
        XCTAssertFalse(cloud.archiveSyncFailed)
        XCTAssertTrue(notes.state.pendingDismissals?[suite]?.isEmpty == true)
        let page = try JSONDecoder().decode(DesktopCloudDialoguePage.self, from:
            Data(#"{"items":[],"nextCursor":1,"noteViews":{"abc_1":{"title":"新标题","body":"新正文","read":true,"pinned":true}}}"#.utf8))
        var projection = DesktopCloudDialogueProjection()
        projection.apply(page, conversationID: DesktopCloudDialogueProjection.primaryConversationID)
        let edited = card.applying(projection.noteViews?[card.signalId])
        let wall = DesktopNotesWallBuilder.build(notesState: .init(), cloudCards: [edited])
        XCTAssertEqual(wall.entries.first?.title, "新标题")
        XCTAssertEqual(wall.entries.first?.body, "新正文")
        XCTAssertEqual(wall.entries.first?.pinned, true)
        XCTAssertEqual(wall.unreadCount, 0)
        let local = DesktopAgentNotesStore()
        XCTAssertFalse(try local.toggleCloudCardPinned(signalId: edited.signalId, cloudPinned: true))
        XCTAssertEqual(DesktopNotesWallBuilder.build(notesState: local.state, cloudCards: [edited]).entries.first?.pinned, false)
        XCTAssertTrue(try local.toggleCloudCardPinned(signalId: edited.signalId, cloudPinned: true))
    }

    func testRemoveDeviceValidatesReceiptAndHandlesOldCloud() async throws {
        let client = DesktopCloudClient(addrs: ["cloud.invalid"], port: 443, fingerprint: "test", token: "token",
                                        protocolClasses: [DeviceRenameStubURLProtocol.self])
        defer { DeviceRenameStubURLProtocol.setHandler(nil) }
        let cases: [(Int, String, DesktopCloudError?)] = [
            (200, #"{"ok":true,"deviceId":"peer/a","removed":true}"#, nil),
            (404, #"{"error":"device_not_found"}"#, nil),
            (400, #"{"error":"cannot_remove_self"}"#, .server("移除本机请使用「断开连接」。")),
            (404, #"{"error":"not_found"}"#, .server("当前云端暂不支持移除设备。")),
            (405, "", .server("当前云端暂不支持移除设备。")),
            (200, #"{"ok":true,"deviceId":"other","removed":true}"#, .invalidResponse),
            (200, #"{"ok":true,"deviceId":"peer/a","removed":false}"#, .invalidResponse),
            (401, "", .unauthorized)
        ]
        for (status, json, expected) in cases {
            DeviceRenameStubURLProtocol.setHandler { request, body in
                XCTAssertEqual(request.httpMethod, "DELETE")
                XCTAssertEqual(request.url?.path(percentEncoded: true), "/v2/devices/peer%2Fa")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
                XCTAssertNil(body)
                return (status, Data(json.utf8))
            }
            do {
                try await client.removeDevice(deviceId: "peer/a")
                XCTAssertNil(expected)
            } catch {
                XCTAssertNotNil(expected)
                XCTAssertEqual(error as? DesktopCloudError, expected)
            }
        }
    }

    func testRemovePeerKeepsSelfAndRefreshesOnlyAfterSuccess() async throws {
        let suite = "test.mac.remove.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            DeviceRenameStubURLProtocol.setHandler(nil)
        }
        let tokens = DesktopCloudSelfTests.MemoryTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "token")
        let connection = DesktopCloudConnection(gatewayId: "fixture", name: "Cloud", addrs: [], port: 443,
                                                fingerprint: "test", deviceId: "local")
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let store = DesktopCloudSelfStore(settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            searchSettings: DesktopSearchSettings(defaults: defaults), defaults: defaults, tokens: tokens, autoStartDeviceToolLoop: false)
        store.client = DesktopCloudClient(addrs: ["cloud.invalid"], port: 443, fingerprint: "test", token: "token",
                                          protocolClasses: [DeviceRenameStubURLProtocol.self])
        let devices: [DesktopCloudClient.PairedDeviceCapabilitiesSnapshot] = ["local","old"].map {
            .init(deviceId: $0, deviceName: $0, platform: "macos", protocol: "v2", appVersion: "1",
                  tools: [], consent: [:], live: false, updatedAtMs: 1)
        }
        store.pairedDevicesCapabilities = devices
        DeviceRenameStubURLProtocol.setHandler { _, _ in XCTFail("本机不可调用 DELETE"); return (500, Data()) }
        await store.removeDevice(deviceId: "local")
        XCTAssertTrue(store.notice?.text.contains("断开连接") == true)
        let started = expectation(description: "同一请求只发一次")
        let release = DispatchSemaphore(value: 0)
        DeviceRenameStubURLProtocol.setHandler { request, _ in
            XCTAssertEqual(request.httpMethod, "DELETE")
            started.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return (405, Data())
        }
        let first = Task { await store.removeDevice(deviceId: "old") }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(store.removingDeviceID, "old")
        await store.removeDevice(deviceId: "old")
        release.signal()
        await first.value
        XCTAssertEqual(store.pairedDevicesCapabilities, devices)
        XCTAssertTrue(store.notice?.text.contains("暂不支持") == true)
        for status in [200,404] {
            store.pairedDevicesCapabilities = devices
            let refresh = expectation(description: "移除后刷新")
            let selfOnly = try JSONEncoder().encode([devices[0]])
            DeviceRenameStubURLProtocol.setHandler { request, _ in
                if request.httpMethod == "DELETE" {
                    XCTAssertEqual(request.url?.path, "/v2/devices/old")
                    return (status, Data((status == 200 ? #"{"ok":true,"deviceId":"old","removed":true}"# :
                            #"{"error":"device_not_found"}"#).utf8))
                }
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.path, "/v2/devices/capabilities")
                XCTAssertEqual(request.url?.query, "peerDirect=1")
                refresh.fulfill()
                return (200, selfOnly)
            }
            await store.removeDevice(deviceId: "old")
            await fulfillment(of: [refresh], timeout: 1)
            XCTAssertEqual(store.pairedDeviceListEntries.map(\.deviceId), ["local"])
            XCTAssertNil(store.removingDeviceID)
            XCTAssertEqual(store.connection, connection)
        }
    }

    // MARK: - Device Manual Rename (`PATCH /v2/devices/{deviceId}`)

    func testRenameDeviceSendsPatchUpdatesLocalStateAndTriggersRefresh() async throws {
        final class Recorder: @unchecked Sendable {
            var requests: [(method: String, path: String, auth: String?, body: [String: Any]?)] = []
            var failCapabilitiesRefresh = false
            var latestDeviceName = "M261DB"
        }
        let recorder = Recorder()

        let suite = "test.xdev.rename.mac.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DesktopCloudSelfStore(
            settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            autoStartDeviceToolLoop: false
        )
        store.pairedDevicesCapabilities = [
            DesktopCloudClient.PairedDeviceCapabilitiesSnapshot(
                deviceId: "android-xiaomi-1",
                deviceName: "M261DB",
                platform: "android",
                protocol: "device-tool/1",
                appVersion: "2.9.0",
                tools: ["screen.snapshot"],
                consent: [:],
                live: true,
                updatedAtMs: 1_765_000_000_000
            )
        ]

        DeviceRenameStubURLProtocol.setHandler { request, bodyData in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            let auth = request.value(forHTTPHeaderField: "Authorization")
            let bodyObj = bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            recorder.requests.append((method, path, auth, bodyObj))

            if method == "PATCH", path == "/v2/devices/android-xiaomi-1" {
                let requestedName = (bodyObj?["name"] as? String) ?? ""
                recorder.latestDeviceName = requestedName
                let resp = #"{"ok":true,"deviceId":"android-xiaomi-1","name":"\#(requestedName)"}"#
                return (200, Data(resp.utf8))
            }
            if method == "GET", path == "/v2/devices/capabilities" {
                XCTAssertEqual(request.url?.query, "peerDirect=1")
                if recorder.failCapabilitiesRefresh {
                    return (500, Data(#"{"error":"transient"}"#.utf8))
                }
                let list = """
                [
                  {
                    "deviceId": "android-xiaomi-1",
                    "deviceName": "\(recorder.latestDeviceName)",
                    "platform": "android",
                    "protocol": "device-tool/1",
                    "appVersion": "2.9.0",
                    "tools": ["screen.snapshot"],
                    "consent": {},
                    "live": true,
                    "updatedAtMs": 1765000002000
                  }
                ]
                """
                return (200, Data(list.utf8))
            }
            return (404, Data())
        }
        defer { DeviceRenameStubURLProtocol.setHandler(nil) }

        store.client = DesktopCloudClient(
            addrs: ["127.0.0.1"],
            port: 47_821,
            fingerprint: "test-fp",
            token: "test-token",
            protocolClasses: [DeviceRenameStubURLProtocol.self]
        )

        let result = await store.renameDevice(deviceId: "android-xiaomi-1", name: "  Xiaomi 18 \n")
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.name, "Xiaomi 18")
        XCTAssertNil(result.errorMessage)
        XCTAssertEqual(store.pairedDevicesCapabilities.first?.deviceName, "Xiaomi 18")
        XCTAssertEqual(store.pairedDeviceListEntries.first?.name, "Xiaomi 18")
        XCTAssertEqual(store.deviceListState, .loaded)

        XCTAssertEqual(recorder.requests.count, 2)
        XCTAssertEqual(recorder.requests[0].method, "PATCH")
        XCTAssertEqual(recorder.requests[0].path, "/v2/devices/android-xiaomi-1")
        XCTAssertEqual(recorder.requests[0].auth, "Bearer test-token")
        XCTAssertEqual(recorder.requests[0].body?["name"] as? String, "Xiaomi 18")
        XCTAssertEqual(recorder.requests[1].method, "GET")
        XCTAssertEqual(recorder.requests[1].path, "/v2/devices/capabilities")

        let workspace = DesktopWorkspace(settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            storage: DesktopMemoryConversationStorage(), provider: DesktopKMPProvider(), initialConversations: [])
        workspace.cloudSelf = store
        let rename = try await workspace.manageCoreData(domain: "device", action: "rename",
            arguments: ["id": "android-xiaomi-1", "values": ["name": "工作机"]])
        XCTAssertEqual(rename["name"] as? String, "工作机")
        XCTAssertEqual(recorder.requests[2].method, "PATCH")
        XCTAssertEqual(store.pairedDeviceListEntries.first?.name, "工作机")

        // Even if the follow-up capabilities refresh fails transiently, the optimistic local rename remains intact.
        recorder.failCapabilitiesRefresh = true
        let second = await store.renameDevice(deviceId: "android-xiaomi-1", name: "小米 18 备用机")
        XCTAssertTrue(second.ok)
        XCTAssertEqual(store.pairedDevicesCapabilities.first?.deviceName, "小米 18 备用机")
        XCTAssertEqual(store.deviceListState, .failed)
        recorder.failCapabilitiesRefresh = false
        await store.refreshPairedDevicesCapabilities()
        XCTAssertEqual(store.deviceListState, .loaded)
    }

    func testRenameDeviceValidationAndFriendlyChineseErrors() async {
        final class Counter: @unchecked Sendable {
            var requestCount = 0
            var nextStatus = 500
            var nextBody = #"{"error":"internal_raw_code","detail":"stack"}"#
        }
        let counter = Counter()

        let suite = "test.xdev.rename.err.mac.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DesktopCloudSelfStore(
            settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            autoStartDeviceToolLoop: false
        )

        // 1) Unpaired client
        let unpaired = await store.renameDevice(deviceId: "dev-1", name: "OPPO Find X9 Ultra")
        XCTAssertFalse(unpaired.ok)
        XCTAssertEqual(unpaired.errorMessage, "请先连接 Amber 云端后再重命名设备")

        DeviceRenameStubURLProtocol.setHandler { _, _ in
            counter.requestCount += 1
            return (counter.nextStatus, Data(counter.nextBody.utf8))
        }
        defer { DeviceRenameStubURLProtocol.setHandler(nil) }

        store.client = DesktopCloudClient(
            addrs: ["127.0.0.1"],
            port: 47_821,
            fingerprint: "test-fp",
            token: "test-token",
            protocolClasses: [DeviceRenameStubURLProtocol.self]
        )

        // 2) Blank / over-64 rejected locally without network round-trip
        let blank = await store.renameDevice(deviceId: "dev-1", name: "   \t ")
        XCTAssertFalse(blank.ok)
        XCTAssertEqual(blank.errorMessage, "设备名称需为 1 到 64 个字符")
        let tooLong = await store.renameDevice(deviceId: "dev-1", name: String(repeating: "B", count: 65))
        XCTAssertFalse(tooLong.ok)
        XCTAssertEqual(tooLong.errorMessage, "设备名称需为 1 到 64 个字符")
        XCTAssertEqual(counter.requestCount, 0)

        // 3) 500 raw JSON error -> concise Chinese message without HTTP status or JSON
        let serverErr = await store.renameDevice(deviceId: "dev-1", name: "OPPO Find X9 Ultra")
        XCTAssertFalse(serverErr.ok)
        let serverMsg = serverErr.errorMessage ?? ""
        XCTAssertFalse(serverMsg.isEmpty)
        XCTAssertFalse(serverMsg.contains("500"))
        XCTAssertFalse(serverMsg.contains("HTTP"))
        XCTAssertFalse(serverMsg.contains("{"))
        XCTAssertFalse(serverMsg.contains("internal_raw_code"))

        // 4) 404 -> concise Chinese message without HTTP status or JSON
        counter.nextStatus = 404
        counter.nextBody = #"{"error":"not_found"}"#
        let notFoundErr = await store.renameDevice(deviceId: "dev-1", name: "OPPO Find X9 Ultra")
        XCTAssertFalse(notFoundErr.ok)
        let notFoundMsg = notFoundErr.errorMessage ?? ""
        XCTAssertFalse(notFoundMsg.isEmpty)
        XCTAssertFalse(notFoundMsg.contains("404"))
        XCTAssertFalse(notFoundMsg.contains("not_found"))
    }

    // MARK: - §1 Online Device Three-State Presence (`在线` / `待机 · 推送可达` / `离线`)

    func testThreeStateDevicePresenceDecodingSortingAndDisplay() throws {
        let json = """
        [
          {
            "deviceId": "offline-new",
            "deviceName": "旧安卓",
            "platform": "android",
            "protocol": "device-tool/1",
            "appVersion": "2.9.0",
            "tools": [],
            "consent": {},
            "live": false,
            "updatedAtMs": 5000
          },
          {
            "deviceId": "standby-old",
            "deviceName": "iPhone 17",
            "platform": "ios",
            "protocol": "device-tool/1",
            "appVersion": "2.9.0",
            "tools": ["device_status"],
            "consent": {"deviceStatus": true},
            "live": false,
            "pushReachable": true,
            "updatedAtMs": 2000
          },
          {
            "deviceId": "online-old",
            "deviceName": "MacBook Air",
            "platform": "macos",
            "protocol": "device-tool/1",
            "appVersion": "2.9.0",
            "tools": ["screen.snapshot"],
            "consent": {},
            "live": true,
            "pushReachable": false,
            "updatedAtMs": 1000
          },
          {
            "deviceId": "standby-new",
            "deviceName": "iPhone 18 Pro",
            "platform": "ios",
            "protocol": "device-tool/1",
            "appVersion": "2.9.0",
            "tools": ["device_status"],
            "consent": {"deviceStatus": true},
            "live": false,
            "pushReachable": true,
            "updatedAtMs": 4000
          },
          {
            "deviceId": "online-new",
            "deviceName": "Mac Studio",
            "platform": "macos",
            "protocol": "device-tool/1",
            "appVersion": "2.9.0",
            "tools": ["screen.snapshot"],
            "consent": {},
            "live": true,
            "pushReachable": true,
            "updatedAtMs": 3000
          },
          {
            "deviceId": "offline-old",
            "deviceName": "离线平板",
            "platform": "harmony",
            "protocol": "device-tool/1",
            "appVersion": "2.9.0",
            "tools": [],
            "consent": {},
            "live": false,
            "pushReachable": false,
            "updatedAtMs": 1500
          }
        ]
        """
        let snapshots = try JSONDecoder().decode([DesktopCloudClient.PairedDeviceCapabilitiesSnapshot].self, from: Data(json.utf8))
        XCTAssertEqual(snapshots.first(where: { $0.deviceId == "offline-new" })?.pushReachable, false)
        XCTAssertEqual(snapshots.first(where: { $0.deviceId == "standby-new" })?.pushReachable, true)

        let suite = "test.xdev.standby.mac.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = DesktopCloudSelfStore(
            settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            autoStartDeviceToolLoop: false
        )
        store.pairedDevicesCapabilities = snapshots

        let entries = store.pairedDeviceListEntries
        XCTAssertEqual(
            entries.map(\.deviceId),
            ["online-new", "online-old", "standby-new", "standby-old", "offline-new", "offline-old"]
        )
        XCTAssertEqual(entries[0].presenceState, .online)
        XCTAssertEqual(entries[0].statusDisplayText, "在线")
        XCTAssertEqual(entries[2].presenceState, .standby)
        XCTAssertEqual(entries[2].statusDisplayText, "待机 · 推送可达")
        XCTAssertEqual(entries[4].presenceState, .offline)
        XCTAssertEqual(entries[4].statusDisplayText, "离线")

        let tokens = DesktopCloudSelfTests.MemoryTokens()
        let paired = DesktopCloudConnection(gatewayId: "fixture", name: "Cloud", addrs: ["127.0.0.1"],
            port: 47821, fingerprint: "test", deviceId: "offline-old")
        defaults.set(try JSONEncoder().encode(paired), forKey: "desktop.cloudSelf.connection.v1")
        tokens.store(key: "cloudSelf.deviceToken", value: "test")
        let local = DesktopCloudSelfStore(settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            searchSettings: DesktopSearchSettings(defaults: defaults), defaults: defaults, tokens: tokens)
        local.pairedDevicesCapabilities = snapshots
        XCTAssertEqual(local.pairedDeviceListEntries.map(\.deviceId),
            ["offline-old", "online-new", "online-old", "standby-new", "standby-old", "offline-new"])
    }
}

private final class DeviceRenameStubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: (@Sendable (URLRequest, Data?) -> (Int, Data))?

    static func setHandler(_ next: (@Sendable (URLRequest, Data?) -> (Int, Data))?) {
        lock.lock()
        handler = next
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let currentHandler: ((URLRequest, Data?) -> (Int, Data))?
        Self.lock.lock()
        currentHandler = Self.handler
        Self.lock.unlock()

        let bodyData = request.httpBody ?? Self.readBodyStream(request.httpBodyStream)
        let (status, data) = currentHandler?(request, bodyData) ?? (404, Data())
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://127.0.0.1:47821")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBodyStream(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data.isEmpty ? nil : data
    }
}
