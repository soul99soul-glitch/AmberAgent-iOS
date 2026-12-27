import Foundation
import GatewayCore
import XCTest
@testable import AmberMac

@MainActor
final class Wave2CrossDeviceTests: XCTestCase {
    func testDesktopPersonalTodoLwwSyncAndSoftDelete() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-w2-todo-\(UUID().uuidString)", isDirectory: true)
        let fileURL = tmpDir.appendingPathComponent("todos.json")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        var nowMs: Int64 = 1_000
        let store = DesktopPersonalTodoStore(storageFile: fileURL, clockMs: { nowMs }, idGenerator: { "mac-todo-1" })
        _ = try store.add(title: "整理发布清单", note: "Wave 2")

        let exported = store.exportSyncItems(deviceId: "mac-1")
        XCTAssertEqual(exported.count, 1)
        XCTAssertEqual(exported.first?.status, "open")

        try store.mergeSyncedItems([
            DesktopSyncTodoItem(id: "mac-todo-1", title: "整理发布清单（完成）", notes: "OK", status: "done", updatedAtMs: 2_000),
            DesktopSyncTodoItem(id: "ios-todo-2", title: "手机新建待办", notes: nil, status: "open", updatedAtMs: 1_800),
        ])
        XCTAssertEqual(store.list().count, 2)
        XCTAssertEqual(store.findById("mac-todo-1")?.completed, true)

        let reopened = try XCTUnwrap(store.setCompleted(id: "mac-todo-1", completed: false))
        XCTAssertFalse(reopened.isDoneBucket)
        XCTAssertGreaterThan(reopened.updatedAtMs, 2_000)

        nowMs = 3_000
        _ = try store.delete(id: "ios-todo-2")
        XCTAssertNil(store.findById("ios-todo-2"))
        XCTAssertTrue(store.exportSyncItems(deviceId: "mac-1").contains { $0.id == "ios-todo-2" && $0.deletedAtMs != nil })

        // Stale remote update cannot resurrect deleted item
        try store.mergeSyncedItems([
            DesktopSyncTodoItem(id: "ios-todo-2", title: "旧标题", status: "open", updatedAtMs: 2_500),
        ])
        XCTAssertNil(store.findById("ios-todo-2"))
    }

    @MainActor func testClearCompletedOnlyDeletesExplicitCompletedIDs() async throws {
        let workspace = DesktopWorkspace.uiFixture()
        let store = workspace.personalTodos
        try store.mergeSyncedItems([
            .init(id: "a", title: "完成", status: "done", updatedAtMs: 10),
            .init(id: "b", title: "归档", status: "archived", updatedAtMs: 11),
            .init(id: "c", title: "未指定", status: "done", updatedAtMs: 12),
            .init(id: "d", title: "重开", status: "open", updatedAtMs: 13)
        ])
        func clear(_ ids: [String]) async throws -> String? {
            try await workspace.manageCoreData(domain: "todo", action: "clear_completed", arguments: ["ids": ids])["status"] as? String
        }
        let invalid = try await clear([])
        XCTAssertEqual(invalid, "invalid_request")
        XCTAssertTrue(store.state.deletedTimestamps.isEmpty)
        let result = try await clear(["a", "b", "d"])
        XCTAssertEqual(result, "deleted")
        XCTAssertEqual(Set(store.state.deletedTimestamps.keys), ["a"])
        XCTAssertTrue(store.findById("b")?.archived == true)
        XCTAssertTrue(store.findById("c")?.completed == true)
        XCTAssertNotNil(store.findById("d"))
        let retry = try await clear(["a"])
        XCTAssertEqual(retry, "unchanged")
    }

    func testArchivedTodoRoundTripAndReopen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = dir.appendingPathComponent("todo.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DesktopPersonalTodoStore(storageFile: file, clockMs: { 1 })
        try store.mergeSyncedItems([
            .init(id: "a", title: "待归档", status: "archived", updatedAtMs: 10),
            .init(id: "b", title: "已完成", status: "done", updatedAtMs: 20)
        ])
        let hidden = try XCTUnwrap(store.findById("a"))
        XCTAssertTrue(hidden.archived)
        XCTAssertFalse(hidden.completed)
        XCTAssertEqual(store.list().map(\.id), ["b"])
        XCTAssertTrue(store.state.deletedTimestamps.isEmpty)
        XCTAssertEqual(store.exportSyncItems(deviceId: "mac").first { $0.id == "a" }?.status, "archived")
        XCTAssertEqual(try store.update(id: "a", archived: true)?.updatedAtMs, 10)
        _ = try store.update(id: "b", archived: true)
        XCTAssertEqual(try store.clearCompleted(), 0)
        XCTAssertEqual(DesktopTaskInboxBuilder.badgeCount(todoState: store.state, agentTasks: [], collaborations: []), 0)
        XCTAssertTrue(DesktopTaskInboxBuilder.build(todoState: store.state).isEmpty)
        let restored = DesktopPersonalTodoStore(storageFile: file, clockMs: { 2 })
        XCTAssertEqual(try restored.update(id: "b", archived: false)?.completed, true)
        XCTAssertEqual(try restored.update(id: "a", reopen: true)?.updatedAtMs, 11)
        XCTAssertEqual(restored.exportSyncItems(deviceId: "mac").first { $0.id == "a" }?.status, "open")
        _ = try restored.delete(id: "a")
        try restored.mergeSyncedItems([.init(id: "a", title: "旧数据", status: "archived", updatedAtMs: 11)])
        XCTAssertNil(restored.findById("a"))
        XCTAssertNotNil(restored.state.deletedTimestamps["a"])
    }

    func testDesktopGatewayControlPendingApprovalsAndResolveRoundTrip() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-w2-ctrl-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let paths = GatewayPaths(stateDir: tmpDir)
        let tasks = DesktopAgentTasks()
        let reporter = DesktopGatewayReporter(paths: paths, isEnabled: { false })
        let control = DesktopGatewayControl(paths: paths, tasks: tasks, reporter: reporter, scheduler: nil)

        // Empty pending approvals returns valid Wave 2 JSON
        let emptyResp = await control.handle(AmberControl.Request(action: .pendingApprovals, deviceName: "iPhone", deviceId: "ios-1"))
        XCTAssertEqual(emptyResp.status, 200)
        let emptyJSON: String = try XCTUnwrap(emptyResp.rawJSON)
        let decoded = try JSONDecoder().decode(DesktopPendingApprovalsResponse.self, from: Data(emptyJSON.utf8))
        XCTAssertTrue(decoded.items.isEmpty)

        // Unknown approval returns 404
        let missing = await control.handle(
            AmberControl.Request(
                action: .resolveApproval,
                deviceName: "iPhone",
                deviceId: "ios-1",
                rawBody: #"{"decision":"approve"}"#,
                approvalId: "nonexistent"
            )
        )
        XCTAssertEqual(missing.status, 404)
    }

    func testDesktopWave2WireDtosDecodeLockedContract() throws {
        let payload = DesktopDeviceContextSnapshotPayload(
            deviceId: "mac-1",
            capturedAtEpochMs: 1_765_000_000_000,
            ttlSeconds: 3_600,
            platform: "macos",
            foregroundState: "active",
            batteryPercent: nil,
            charging: true,
            networkType: "ethernet",
            lastActiveAtMs: 1_765_000_000_000,
            activeSummary: "编辑代码"
        )
        let encoded = try JSONEncoder().encode(payload)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(obj["platform"] as? String, "macos")
        XCTAssertEqual(obj["foregroundState"] as? String, "active")
        XCTAssertEqual(obj["networkType"] as? String, "ethernet")

        let peek = try JSONDecoder().decode(
            DesktopRemoteScreenPeekResponse.self,
            from: Data(#"{"status":"ok","deviceId":"and-1","deviceName":"Xiaomi","relayId":"rly_1","mimeType":"image/jpeg"}"#.utf8)
        )
        XCTAssertEqual(peek.status, "ok")
        XCTAssertEqual(peek.relayId, "rly_1")
    }

    func testRemoteAnswerWaitsForPersistenceAndCanRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let records = root.appendingPathComponent("records", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = GatewayPaths(stateDir: root)
        let tasks = DesktopAgentTasks(directory: records)
        let control = DesktopGatewayControl(paths: paths, tasks: tasks,
            reporter: DesktopGatewayReporter(paths: paths, isEnabled: { false }), scheduler: nil)
        let runID = try await tasks.begin(conversationID: UUID(), title: "选择发布环境", cancel: {})
        try await tasks.requestApproval(runID: runID, approval: .init(id: "ask-call", name: "ask_user",
            arguments: #"{"question":"哪个环境？","options":["测试","生产"]}"#, reason: "哪个环境？"))
        let pending = await control.handle(.init(action: .pendingApprovals))
        let payload = try JSONDecoder().decode(DesktopPendingApprovalsResponse.self, from: Data(try XCTUnwrap(pending.rawJSON).utf8))
        let question = try XCTUnwrap(payload.items.first)
        XCTAssertEqual(question.kind, "ask_user")
        XCTAssertEqual(question.options, ["测试", "生产"])

        let request = AmberControl.Request(action: .resolveApproval, rawBody: #"{"decision":"answer","answer":"测试"}"#, approvalId: question.id)
        let backup = root.appendingPathComponent("backup")
        try FileManager.default.moveItem(at: records, to: backup)
        try Data().write(to: records)
        let failure = await control.handle(request)
        XCTAssertEqual(failure.status, 500)
        XCTAssertNil(tasks.answer(runID: runID, toolID: "ask-call"))
        XCTAssertEqual(tasks.records.first?.status, .waiting)

        try FileManager.default.removeItem(at: records)
        try FileManager.default.moveItem(at: backup, to: records)
        let success = await control.handle(request)
        let response = try JSONDecoder().decode(DesktopApprovalResolveResponse.self, from: Data(try XCTUnwrap(success.rawJSON).utf8))
        XCTAssertEqual(response.status, "answered")
        XCTAssertEqual(tasks.answer(runID: runID, toolID: "ask-call"), "测试")
        let replay = await control.handle(request)
        XCTAssertEqual(try JSONDecoder().decode(DesktopApprovalResolveResponse.self,
            from: Data(try XCTUnwrap(replay.rawJSON).utf8)).status, "already_resolved")
    }

    func testPlanAContinuityPacketBuildingAndPassiveCheckpointRequest() throws {
        let suite = "amber.planA.packet.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-planA-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let knowledge = DesktopKnowledgeStore(directory: tmpDir.appendingPathComponent("knowledge", isDirectory: true))
        let todos = DesktopPersonalTodoStore(storageFile: tmpDir.appendingPathComponent("todos.json"))
        _ = try todos.add(title: "补充 Plan A 文档", note: "")

        let toolMsg = DesktopMessage(
            role: .assistant,
            text: "已跑完 gateway 测试，全部通过。",
            tools: [DesktopToolCall(id: "t1", name: "swift_test", input: "gateway", output: "5 tests passed Bearer secretToken1234567890", status: .complete)]
        )
        let messages = (0..<8).map { i in
            DesktopMessage(role: i % 2 == 0 ? .user : .assistant, text: "对话轮次 \(i)")
        } + [toolMsg]
        let conv = DesktopConversation(title: "Plan A 连续性", messages: messages)
        let storage = DesktopMemoryConversationStorage([conv])
        final class NoopProvider: DesktopTextProvider {
            func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
                DesktopGeneration()
            }
        }
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: storage,
            provider: NoopProvider(),
            initialConversations: [conv],
            knowledge: knowledge,
            personalTodos: todos
        )
        workspace.artifactShelf.pin(messageID: toolMsg.id, kind: .code, text: "struct HandoffContinuityPacket {}", codeLanguage: "swift", in: conv.id)

        let packet = workspace.buildContinuityPacket(for: conv, mode: "explicit_handoff", pendingTask: "验证 macApp 构建")
        XCTAssertEqual(packet.mode, "explicit_handoff")
        XCTAssertEqual(packet.topicTitle, "Plan A 连续性")
        XCTAssertEqual(packet.toolSummaries.count, 1)
        XCTAssertEqual(packet.toolSummaries[0].toolName, "swift_test")
        XCTAssertFalse(packet.toolSummaries[0].summary.contains("secretToken1234567890"))
        XCTAssertEqual(packet.artifactRefs.count, 1)
        XCTAssertTrue(packet.openLoops.contains("验证 macApp 构建"))
        XCTAssertTrue(packet.openLoops.contains("补充 Plan A 文档"))
        XCTAssertEqual(packet.activeTaskStatus, "idle")

        let checkpointReq = try XCTUnwrap(workspace.buildPassiveCheckpointRequest(for: conv))
        XCTAssertEqual(checkpointReq.conversationId, conv.id.uuidString.lowercased())
        XCTAssertEqual(checkpointReq.recentMessages?.count, 6)
        XCTAssertEqual(checkpointReq.continuity?.mode, "passive_checkpoint")
        XCTAssertEqual(checkpointReq.continuity?.activeTaskStatus, "idle")
    }

    func testPlanAContinuityContextPromptInjectionAndOneShotConsumption() async throws {
        let suite = "amber.planA.inject.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let storage = DesktopMemoryConversationStorage([])
        final class NoopProvider: DesktopTextProvider {
            func start(configuration: DesktopProviderConfiguration, apiKey: String, messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration {
                DesktopGeneration()
            }
        }
        let workspace = DesktopWorkspace(settings: settings, storage: storage, provider: NoopProvider(), initialConversations: [])
        let cloudStore = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: PlanAMemoryCloudTokens()
        )
        workspace.cloudSelf = cloudStore

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let checkpoint = DeviceSessionCheckpoint(
            deviceId: "ios-1",
            deviceName: "iPhone 18",
            platform: "ios",
            conversationId: "ios-conv-1",
            title: "梳理发布说明",
            summary: "在手机上写完了第一版提纲",
            recentMessages: [
                HandoffRecentMessage(role: "user", text: "先列一下发布重点"),
                HandoffRecentMessage(role: "assistant", text: "已整理 3 个模块"),
            ],
            continuity: HandoffContinuityPacket(
                mode: "passive_checkpoint",
                topicTitle: "梳理发布说明",
                whatJustHappened: "刚完成 3 个模块的提纲梳理",
                toolSummaries: [HandoffToolSummary(toolName: "notes_search", status: "completed", summary: "命中 2 条笔记", timestampMs: nowMs)],
                artifactRefs: [HandoffArtifactRef(id: "art-1", kind: "file", title: "release-notes.md", relayId: "rly_9")],
                workingMemories: ["偏好简洁条目风格"],
                openLoops: ["补充回滚步骤"],
                memoryRev: 18,
                soulRev: 4,
                activeTaskStatus: "idle"
            ),
            updatedAtMs: nowMs,
            expiresAtMs: nowMs + 1_800_000
        )

        let startedID = await workspace.continueFromCheckpointInCurrentConversation(checkpoint, autoGreet: false)
        let convID = try XCTUnwrap(startedID)
        let record = try XCTUnwrap(workspace.continuityContext(for: convID))
        XCTAssertEqual(record.sourceDeviceName, "iPhone 18")
        XCTAssertEqual(record.continuityId, "checkpoint:ios-1:ios-conv-1:\(nowMs)")
        XCTAssertFalse(record.autoGreeted)

        let config = try XCTUnwrap(settings.selectedProvider)
        let nextTurnHistory = [
            DesktopMessage(role: .user, text: "先列一下发布重点"),
            DesktopMessage(role: .assistant, text: "已整理 3 个模块"),
            DesktopMessage(role: .user, text: "继续帮我补全回滚步骤"),
        ]
        let block = DesktopContinuityPromptBuilder.renderContextBlock(record: record)
        let prepared = try workspace.requestMessages(nextTurnHistory, conversationID: convID, configuration: config, continuityContext: block)
        let injected = try XCTUnwrap(prepared.last(where: { $0.role == .user }))
        let continuityPart = try XCTUnwrap(injected.parts.first(where: { ($0.text ?? "").contains("<cross-device-continuity>") })?.text)
        XCTAssertTrue(continuityPart.contains("iPhone 18"))
        XCTAssertTrue(continuityPart.contains("刚完成 3 个模块的提纲梳理"))
        XCTAssertTrue(continuityPart.contains("release-notes.md"))
        XCTAssertTrue(continuityPart.contains("memoryRev=18, soulRev=4"))
        XCTAssertLessThanOrEqual(continuityPart.count, DesktopContinuityPromptBuilder.maxBlockChars)
        XCTAssertEqual(injected.parts.last?.text, "继续帮我补全回滚步骤")

        // Continuity stays active across every subsequent turn; compact mode caps at 800 chars.
        XCTAssertNotNil(workspace.activeContinuityContext(for: convID))
        let compactBlock = DesktopContinuityPromptBuilder.renderContextBlock(record: record, compact: true)
        XCTAssertLessThanOrEqual(compactBlock.count, DesktopContinuityPromptBuilder.compactBlockChars)
        XCTAssertTrue(compactBlock.contains("iPhone 18"))
        XCTAssertTrue(compactBlock.contains("</cross-device-continuity>"))
    }

    func testPlanADeviceEventsCursorAndPeerCheckpointVisibility() async throws {
        let suite = "amber.planA.events.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let store = DesktopCloudSelfStore(
            settings: settings,
            searchSettings: DesktopSearchSettings(defaults: defaults),
            defaults: defaults,
            tokens: PlanAMemoryCloudTokens()
        )

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        await store.handleDeviceEventsResponse(
            DeviceEventsResponse(
                events: [
                    DeviceEvent(
                        seq: 11,
                        type: DeviceEventType.handoffCheckpoint,
                        sourceDeviceId: "ios-1",
                        sourceDeviceName: "iPhone",
                        sourcePlatform: "ios",
                        entityId: "ios-1",
                        createdAtMs: nowMs
                    )
                ],
                latestSeq: 12,
                serverTimeMs: nowMs
            )
        )
        XCTAssertEqual(store.deviceEventSeq, 12)
        await store.handleDeviceEventsResponse(DeviceEventsResponse(events: [], latestSeq: 1, serverTimeMs: nowMs))
        XCTAssertEqual(store.deviceEventSeq, 1)

        let cp1 = DeviceSessionCheckpoint(
            deviceId: "ios-1",
            deviceName: "iPhone",
            platform: "ios",
            summary: "旧快照",
            updatedAtMs: nowMs,
            expiresAtMs: nowMs + 600_000
        )
        store.peerSessionCheckpoints = [cp1]
        XCTAssertEqual(store.activeVisiblePeerCheckpoint?.summary, "旧快照")
        store.dismissPeerSessionCheckpoint(cp1)
        XCTAssertNil(store.activeVisiblePeerCheckpoint)

        // Newer checkpoint from same peer becomes visible again
        let cp2 = DeviceSessionCheckpoint(
            deviceId: "ios-1",
            deviceName: "iPhone",
            platform: "ios",
            summary: "新快照",
            updatedAtMs: nowMs + 5_000,
            expiresAtMs: nowMs + 605_000
        )
        store.peerSessionCheckpoints = [cp2]
        XCTAssertEqual(store.activeVisiblePeerCheckpoint?.summary, "新快照")
    }
}

private final class PlanAMemoryCloudTokens: DesktopCloudTokenStore, @unchecked Sendable {
    private var values: [String: String] = [:]
    func load(key: String) -> String? { values[key] }
    @discardableResult func store(key: String, value: String) -> Bool { values[key] = value; return true }
    @discardableResult func delete(key: String) -> Bool { values.removeValue(forKey: key); return true }
}
