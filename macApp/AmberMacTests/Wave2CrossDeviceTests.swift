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
}
