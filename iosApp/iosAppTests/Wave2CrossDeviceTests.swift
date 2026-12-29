import Foundation
import XCTest
@testable import iosApp

@MainActor
final class Wave2CrossDeviceTests: XCTestCase {
    func testWave2WireModelsDecodeAndEncodeLockedSchema() throws {
        let approvalJSON = #"""
        {
          "items": [
            {
              "id": "apr_001",
              "kind": "tool_approval",
              "sessionId": "amber:run-1",
              "workItemId": "wi-1",
              "toolCallId": "tc-1",
              "toolName": "send_email",
              "detail": "发送邮件给测试",
              "highRisk": false,
              "riskLevel": "L2",
              "requiresLocalApproval": false,
              "sourceDeviceId": "mac-1",
              "sourcePlatform": "macos",
              "createdAtMs": 1765000000000
            },
            {
              "id": "ask_002",
              "kind": "ask_user",
              "toolCallId": "tc-2",
              "toolName": "ask_user",
              "detail": "选择环境",
              "highRisk": false,
              "riskLevel": "L1",
              "requiresLocalApproval": false,
              "question": "发测试还是生产？",
              "options": ["测试", "生产"],
              "createdAtMs": 1765000001000
            }
          ],
          "serverTimeMs": 1765000002000
        }
        """#
        let decoded = try JSONDecoder().decode(IOSPendingApprovalsResponse.self, from: Data(approvalJSON.utf8))
        XCTAssertEqual(decoded.items.count, 2)
        XCTAssertFalse(decoded.items[0].isAskUser)
        XCTAssertTrue(decoded.items[1].isAskUser)
        XCTAssertEqual(decoded.items[1].options, ["测试", "生产"])

        // Voice pending interaction maps cross-device approvals with strict safety boundaries
        let voiceTool = VoicePendingInteraction.fromCrossDevice(decoded.items[0])
        if case .approval(let a) = voiceTool {
            XCTAssertTrue(a.allowsVerbalApprove)
            XCTAssertEqual(a.crossDeviceApprovalId, decoded.items[0].sourceKey)
        } else {
            XCTFail("Expected approval interaction")
        }

        var localOnlyItem = decoded.items[0]
        localOnlyItem.endpointRole = .mac
        localOnlyItem.requiresLocalApproval = true
        XCTAssertNotEqual(localOnlyItem.sourceKey, decoded.items[0].sourceKey)
        let voiceLocalOnly = VoicePendingInteraction.fromCrossDevice(localOnlyItem)
        if case .approval(let a) = voiceLocalOnly {
            XCTAssertFalse(a.allowsVerbalApprove)
        } else {
            XCTFail("Expected local-only approval interaction")
        }
    }

    func testPersonalTodoStoreLwwSyncAndTombstoneDeletion() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("w2-todo-\(UUID().uuidString)", isDirectory: true)
        let fileURL = tmpDir.appendingPathComponent("todos.json")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        var nowMs: Int64 = 1_000
        let store = PersonalTodoStore(storageFileURL: fileURL, clock: { nowMs }, idGenerator: { "todo-local-1" })
        let added = try store.add(title: "整理周报", note: "初稿")
        XCTAssertEqual(added.id, "todo-local-1")

        // Export active item
        let exported = store.exportSyncItems(deviceId: "ios-1")
        XCTAssertEqual(exported.count, 1)
        XCTAssertEqual(exported.first?.status, "open")

        // Merge newer remote update and a new remote item
        try store.mergeSyncedItems([
            IOSSyncTodoItem(id: "todo-local-1", title: "整理周报（已更新）", notes: "补充数据", status: "done", updatedAtMs: 2_000),
            IOSSyncTodoItem(id: "todo-remote-2", title: "预约牙医", notes: nil, status: "open", updatedAtMs: 1_500),
        ])
        XCTAssertEqual(store.list().count, 2)
        XCTAssertEqual(store.findById("todo-local-1")?.title, "整理周报（已更新）")
        XCTAssertEqual(store.findById("todo-local-1")?.completed, true)

        let reopened = try XCTUnwrap(store.setCompleted(id: "todo-local-1", completed: false))
        XCTAssertFalse(reopened.isDoneBucket)
        XCTAssertGreaterThan(reopened.updatedAtMs, 2_000)

        // Delete locally records tombstone, and stale remote cannot resurrect it
        nowMs = 3_000
        _ = store.delete(id: "todo-remote-2")
        XCTAssertNil(store.findById("todo-remote-2"))
        XCTAssertTrue(store.exportSyncItems(deviceId: "ios-1").contains { $0.id == "todo-remote-2" && $0.deletedAtMs != nil })

        try store.mergeSyncedItems([
            IOSSyncTodoItem(id: "todo-remote-2", title: "旧版本复活尝试", status: "open", updatedAtMs: 2_500),
        ])
        XCTAssertNil(store.findById("todo-remote-2"))
    }

    func testDeviceContextSnapshotIncludesLivePresenceFieldsWhenEnabled() throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let payload = MacGatewayStore.assembleDeviceContextSnapshot(
            deviceId: "ios-dev-1",
            calendarItems: nil,
            reminderItems: nil,
            artifactRecords: nil,
            includeLivePresence: true,
            foregroundState: "active",
            batteryPercent: 88,
            charging: true,
            networkType: "wifi",
            activeSummary: "查看会议记录",
            now: now
        )
        XCTAssertEqual(payload.platform, "ios")
        XCTAssertEqual(payload.foregroundState, "active")
        XCTAssertEqual(payload.batteryPercent, 88)
        XCTAssertEqual(payload.charging, true)
        XCTAssertEqual(payload.networkType, "wifi")
        XCTAssertEqual(payload.activeSummary, "查看会议记录")

        let data = try JSONEncoder().encode(payload)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["platform"] as? String, "ios")
        XCTAssertEqual(obj["foregroundState"] as? String, "active")
        XCTAssertEqual(obj["batteryPercent"] as? Int, 88)
    }

    func testHandoffDtoAndScreenPeekDecode() throws {
        let handoffJSON = #"""
        {
          "items": [
            {
              "id": "hnd_abc123",
              "conversationId": "conv-1",
              "host": "cloud",
              "title": "写发布说明",
              "summary": "在 Mac 上继续整理最后一段",
              "recentMessages": [{"role": "user", "text": "帮我润色发布说明"}],
              "sourceDeviceId": "mac-1",
              "sourceDeviceName": "Studio Mac",
              "sourcePlatform": "macos",
              "createdAtMs": 1765000000000,
              "expiresAtMs": 1765000900000
            }
          ],
          "serverTimeMs": 1765000005000
        }
        """#
        let decoded = try JSONDecoder().decode(IOSHandoffListResponse.self, from: Data(handoffJSON.utf8))
        XCTAssertEqual(decoded.items.count, 1)
        XCTAssertEqual(decoded.items.first?.sourceDeviceName, "Studio Mac")
        XCTAssertEqual(decoded.items.first?.recentMessages.count, 1)

        let peekJSON = #"{"status":"offline","message":"当前没有在线 Android 设备"}"#
        let peek = try JSONDecoder().decode(IOSRemoteScreenPeekResponse.self, from: Data(peekJSON.utf8))
        XCTAssertEqual(peek.status, "offline")
        XCTAssertEqual(peek.message, "当前没有在线 Android 设备")
    }

    func testSameApprovalIDStaysOnItsPairedSlotAfterRevocation() async throws {
        let suiteName = "wave2-approvals-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MacGatewayStore(defaults: defaults, loadToken: { _ in nil }, saveToken: { _, _ in true }, deleteToken: { _ in })
        let list = #"{"items":[{"id":"same-id","kind":"tool_approval","toolCallId":"a","toolName":"todo_add","detail":"check","highRisk":false,"riskLevel":"L2","requiresLocalApproval":false,"createdAtMs":1}],"serverTimeMs":1}"#
        let success = #"{"resolved":true,"id":"same-id","status":"denied"}"#
        for role in [MacGatewayEndpointRole.cloud, .mac] {
            let client = MacGatewayClient(addrs: ["test.invalid"], port: 443, fingerprint: "", token: role.rawValue,
                transport: { request, _ in
                    let isDecision = request.url?.path.hasSuffix("/resolve") == true
                    let status = isDecision && role == .cloud ? 401 : 200
                    let body = isDecision ? success : list
                    return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                })
            store.configureForTesting(role: role, connection: .init(gatewayId: role.rawValue, name: "Test",
                addrs: ["test.invalid"], port: 443, fingerprint: "", deviceId: "device-\(role.rawValue)"), client: client)
            await store.slot(for: role).refreshPendingCrossDeviceApprovals()
        }
        XCTAssertEqual(store.allPendingCrossDeviceApprovals.count, 2)
        let cloudItem = try XCTUnwrap(store.pendingCrossDeviceApprovals.first)
        let macItem = try XCTUnwrap(store.mac.pendingCrossDeviceApprovals.first)
        let denied = await store.resolveCrossDeviceApproval(item: cloudItem, decision: "deny")
        XCTAssertFalse(denied)
        XCTAssertNil(store.connection)
        XCTAssertEqual(store.mac.pendingCrossDeviceApprovals.first, macItem)
        let applied = await store.resolveCrossDeviceApproval(item: macItem, decision: "deny")
        XCTAssertTrue(applied)
        XCTAssertTrue(store.allPendingCrossDeviceApprovals.isEmpty)
    }
}

extension IOSCollabDeliveryTests {
    private func runningRoundtrip() async throws -> IOSCollabDelivery {
        let row = try await centerRow("rt", mode: "silent", snapshot: .object([
            "phase": .string("running"), "revision": .int(4), "startedAtMs": .int(1000),
            "statusLine": .string("正在使用外部服务")
        ]))
        gateway.registerOutgoingTask(roundtripId: row.taskId, conversationId: conversation, target: "mac", name: nil)
        return row
    }

    func testSameRevisionProgressCatchesUpAfterCenterReceipt() async throws {
        let row = try await runningRoundtrip()
        let detail = try await XCTUnwrap(gateway.client).collabDetail(task: row.taskId, actor: "ios")
        try await store.consumeCollab(detail, actor: "ios")
        let snapshot = IOSCrossDeviceTaskSnapshot(roundtripId: row.taskId, conversationId: conversation,
            originDeviceId: "ios", targetDeviceId: "mac", phase: .running, revision: 4,
            eventId: "progress:rt:4", deliveryId: row.deliveryId, resultVersion: 1,
            deliveryMode: "silent", owner: "ios", executor: "mac", scope: "collaboration", messageKind: "progress")
        await gateway.receiveTaskProgress(snapshot)
        let task = try XCTUnwrap(gateway.tasksForDock(conversationId: conversation).first)
        XCTAssertEqual(task.snapshot.revision, 4)
        XCTAssertEqual(task.elapsedLabel(at: Date()), "处理中")
        var older = snapshot
        older.eventId = "progress:rt:3"
        older.revision = 3
        older.phase = .queued
        await gateway.receiveTaskProgress(older)
        XCTAssertEqual(gateway.crossDeviceTasks[row.taskId], task)
    }

    func testCenterSyncAdvancesDockWithoutEventStream() async throws {
        _ = try await runningRoundtrip()
        try await gateway.syncCollabCenter()
        let task = try XCTUnwrap(gateway.tasksForDock(conversationId: conversation).first)
        XCTAssertEqual(task.snapshot.revision, 4)
        XCTAssertEqual(task.statusLine, "正在使用外部服务")
        XCTAssertEqual(task.snapshot.startedAtMs, 1000)
    }

    func testTerminalDetailClosesDockWithoutWaitingForAnotherPush() async throws {
        _ = try await centerRow("failed", mode: "silent", snapshot: .object([
            "phase": .string("failed"), "revision": .int(6), "status": .string("failed")
        ]))
        gateway.registerOutgoingTask(roundtripId: "failed", conversationId: conversation, target: "mac", name: nil)
        try await gateway.syncCollabCenter()
        XCTAssertTrue(gateway.tasksForDock(conversationId: conversation).isEmpty)
        XCTAssertEqual(gateway.crossDeviceTasks["failed"]?.snapshot.phase, .failed)
    }

    func testDetailRejectsWrongExecutorAndKeepsSettledTaskClosed() async throws {
        let row = try await runningRoundtrip()
        let client = try XCTUnwrap(gateway.client)
        let detail = try await client.collabDetail(task: row.taskId, actor: "ios")
        var other = detail
        other.executor = "another-mac"
        try await gateway.consumeCollabDetail(other, actor: "ios", store: store)
        XCTAssertEqual(gateway.crossDeviceTasks[row.taskId]?.snapshot.phase, .queued)

        try await gateway.consumeCollabDetail(detail, actor: "ios", store: store)
        XCTAssertEqual(gateway.crossDeviceTasks[row.taskId]?.snapshot.phase, .running)
        var settled = detail
        settled.state = "acked"
        try await gateway.consumeCollabDetail(settled, actor: "ios", store: store)
        try await gateway.consumeCollabDetail(detail, actor: "ios", store: store)
        XCTAssertTrue(gateway.tasksForDock(conversationId: conversation).isEmpty)
        XCTAssertEqual(gateway.crossDeviceTasks[row.taskId]?.snapshot.phase, .completed)
    }
}
