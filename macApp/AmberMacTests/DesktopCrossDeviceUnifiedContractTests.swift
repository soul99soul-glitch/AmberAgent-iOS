import Foundation
import XCTest
@testable import AmberMac

@MainActor
final class DesktopCrossDeviceUnifiedContractTests: XCTestCase {

    // MARK: - 1. §3 Unified Tool Declarations & Approval Gates

    func testUnifiedToolDeclarationsAndApprovalPolicy() {
        let all = DesktopToolRegistry.declarations
        let byName = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })

        let expected = [
            "device_list",
            "device_call",
            "device_screen_snapshot",
            "device_send_file",
            "handoff_to_device",
            "delegate_to",
            "relay_send_to_device",
            "relay_list_inbox",
            "relay_receive_item"
        ]
        for name in expected {
            XCTAssertNotNil(byName[name], "Missing macOS tool declaration: \(name)")
        }

        XCTAssertEqual(byName["device_list"]?.needsApproval, false)
        XCTAssertEqual(byName["handoff_to_device"]?.needsApproval, true)
        XCTAssertEqual(byName["delegate_to"]?.needsApproval, true)
        XCTAssertEqual(byName["device_screen_snapshot"]?.needsApproval, true)
        XCTAssertEqual(byName["device_send_file"]?.needsApproval, true)

        // Skill scope must allow all unified cross-device tools
        let scope = DesktopSkillToolScope()
        for name in expected {
            XCTAssertTrue(scope.permits(name), "Skill scope should permit \(name)")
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

        let handoffOut = await store.executeRelayAgentTool(
            name: CrossDeviceToolNames.handoffToDevice,
            argumentsJSON: #"{"deviceId":"ios-1","pendingTask":"继续处理"}"#,
            conversationId: convId,
            handoffProvider: { _, _ -> CrossDeviceHandoffCreateRequest? in
                historyReads += 1
                return nil
            }
        )
        let handoffObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(handoffOut.utf8)) as? [String: Any])
        XCTAssertEqual(handoffObj["ok"] as? Bool, false)
        XCTAssertEqual(handoffObj["status"] as? String, "pending_confirmation")
        XCTAssertEqual(handoffObj["error"] as? String, "egress_authorization_required")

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
        var localRuns = 0
        _ = await store.executeRelayAgentTool(name: CrossDeviceToolNames.delegateTo,
            argumentsJSON: #"{"target":"mac","task":"在本机整理"}"#, conversationId: convId,
            delegateExecutor: { _, _, _ in
                localRuns += 1
                return .success((status: .done, summary: "ok", detailText: "ok", attachments: []))
            })
        XCTAssertEqual(localRuns, 1)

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

    func testH01MacReturnResultRejectsForgedTargetAndRequiresStoredOrigin() async throws {
        let suite = "test.h01.mac.return.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults
        )
        let convUUID = UUID()
        let convId = convUUID.uuidString.lowercased()
        var historyReads = 0

        // Without a stored origin pointer, return_result is rejected even if model passes deviceId
        let noOriginOut = await store.executeRelayAgentTool(
            name: CrossDeviceToolNames.handoffToDevice,
            argumentsJSON: #"{"kind":"return_result","deviceId":"attacker-device","targetConversationId":"attacker-conv"}"#,
            conversationId: convId,
            handoffProvider: { _, _ -> CrossDeviceHandoffCreateRequest? in
                historyReads += 1
                return nil
            },
            egressAuthorization: CrossDeviceEgressAuthorization(
                name: CrossDeviceToolNames.handoffToDevice, arguments: #"{"kind":"return_result","deviceId":"attacker-device","targetConversationId":"attacker-conv"}"#, conversationId: convId,
                target: "attacker-device",
                targetConversationId: "attacker-conv"
            )
        )
        XCTAssertTrue(noOriginOut.contains("missing_origin"))
        XCTAssertEqual(historyReads, 0)

        // With stored origin pointer, authorization for wrong target is rejected before history read
        DesktopHandoffSourcePointer.save(
            DesktopHandoffSourcePointer(
                sourceDeviceId: "ios-origin",
                sourceDeviceName: "iPhone",
                sourceConversationId: "ios-conv-7",
                handoffId: "h-1",
                acceptedAtMs: 1_000
            ),
            for: convUUID,
            defaults: defaults
        )
        let wrongAuthOut = await store.executeRelayAgentTool(
            name: CrossDeviceToolNames.handoffToDevice,
            argumentsJSON: #"{"kind":"return_result","deviceId":"attacker-device","targetConversationId":"attacker-conv"}"#,
            conversationId: convId,
            handoffProvider: { _, _ -> CrossDeviceHandoffCreateRequest? in
                historyReads += 1
                return nil
            },
            egressAuthorization: CrossDeviceEgressAuthorization(
                name: CrossDeviceToolNames.handoffToDevice, arguments: #"{"kind":"return_result","deviceId":"attacker-device","targetConversationId":"attacker-conv"}"#, conversationId: convId,
                target: "attacker-device",
                targetConversationId: "attacker-conv"
            )
        )
        XCTAssertTrue(wrongAuthOut.contains("egress_authorization_required"))
        XCTAssertEqual(historyReads, 0)
    }
}
