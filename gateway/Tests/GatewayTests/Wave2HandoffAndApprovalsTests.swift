import XCTest
@testable import GatewayCore

final class Wave2HandoffAndApprovalsTests: XCTestCase {
    func testHandoffStoreIsolationTtlAndDeleteAuthorization() throws {
        var nowMs: Int64 = 1_765_000_000_000
        let store = HandoffStore(clockMs: { nowMs }, maxItems: 32, ttlSeconds: 900)

        let createRes = store.create(
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone 18",
            sourcePlatform: "ios",
            request: HandoffCreateRequest(
                conversationId: "conv-42",
                host: "mac",
                title: "继续写文档",
                summary: "在手机上列好了提纲，切到 Mac 继续写正文",
                recentMessages: [
                    HandoffRecentMessage(role: "user", text: "帮我整理发布说明"),
                    HandoffRecentMessage(role: "assistant", text: "已列出 3 个章节"),
                ],
                targetDeviceId: "mac-1"
            )
        )

        guard case .created(let item) = createRes else {
            return XCTFail("Expected created handoff item, got \(createRes)")
        }
        XCTAssertEqual(item.sourceDeviceId, "ios-1")
        XCTAssertEqual(item.expiresAtMs, nowMs + 900_000)
        XCTAssertEqual(item.recentMessages.count, 2)

        // Target Mac sees it
        let macList = store.listLatestForTarget(deviceId: "mac-1", platform: "macos", sinceMs: 0)
        XCTAssertEqual(macList.items.map(\.id), [item.id])

        // Unrelated Android device cannot see or delete it
        let androidList = store.listLatestForTarget(deviceId: "android-1", platform: "android", sinceMs: 0)
        XCTAssertTrue(androidList.items.isEmpty)
        XCTAssertFalse(store.delete(id: item.id, deviceId: "android-1", platform: "android"))

        // Target Mac can delete it
        XCTAssertTrue(store.delete(id: item.id, deviceId: "mac-1", platform: "macos"))
        XCTAssertTrue(store.listLatestForTarget(deviceId: "mac-1", platform: "macos", sinceMs: 0).items.isEmpty)

        // Broadcast handoff expires after 900s TTL
        guard case .created(let broadcast) = store.create(
            sourceDeviceId: "ios-1",
            sourceDeviceName: "iPhone 18",
            sourcePlatform: "ios",
            request: HandoffCreateRequest(host: "cloud", summary: "广播接力")
        ) else {
            return XCTFail("Expected broadcast handoff")
        }
        XCTAssertEqual(store.listLatestForTarget(deviceId: "mac-1", platform: "macos").items.map(\.id), [broadcast.id])
        XCTAssertTrue(store.listLatestForTarget(deviceId: "ios-1", platform: "ios").items.isEmpty)

        nowMs += 900_000
        XCTAssertTrue(store.listLatestForTarget(deviceId: "mac-1", platform: "macos").items.isEmpty)
    }

    func testAmberControlApprovalsActionRoundTrip() throws {
        let req = AmberControl.Request(
            action: .resolveApproval,
            deviceName: "iPhone 18",
            deviceId: "ios-1",
            rawBody: #"{"decision":"approve"}"#,
            approvalId: "apr_test_123"
        )
        let data = try GatewayJSON.encoder().encode(req)
        let decoded = try GatewayJSON.decoder().decode(AmberControl.Request.self, from: data)
        XCTAssertEqual(decoded.action, .resolveApproval)
        XCTAssertEqual(decoded.approvalId, "apr_test_123")
        XCTAssertEqual(decoded.rawBody, #"{"decision":"approve"}"#)
    }
}
