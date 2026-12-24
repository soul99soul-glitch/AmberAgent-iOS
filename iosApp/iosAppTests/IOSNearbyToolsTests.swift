import XCTest
import Network
import CoreBluetooth
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSNearbyToolsTests: IOSRecipeIntegrationTestCase {
    func testPermissionEvidence() {
        var state = IOSLocalNetworkProbe.State()
        XCTAssertNil(state.receive(.browserReady))
        XCTAssertNil(state.receive(.listenerReady))
        XCTAssertEqual(state.receive(IOSLocalNetworkProbe.failure(.dns(-65570))), .denied)
        XCTAssertEqual(state.receive(.timeout), .authorized)
        XCTAssertEqual(state.receive(.found), .authorized)
        var initial = IOSLocalNetworkProbe.State()
        XCTAssertEqual(initial.receive(.timeout), .unknown)
    }

    func testPassivePermissionCheckDoesNotStartProbe() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let status = await IOSLocalNetworkProbe.check(request: false, defaults: defaults)
        XCTAssertEqual(status, .notDetermined)
        XCTAssertNil(defaults.object(forKey: IOSLocalNetworkProbe.key))
    }

    func testLocalTargets() async throws {
        for ip in ["10.0.0.1","172.16.0.1","172.31.255.254","192.168.0.1","169.254.2.1","fc00::1","fd32::1","fe80::1"] {
            let resolved = try await LANAddress.resolve(ip)
            XCTAssertEqual(resolved, ip)
        }
        XCTAssertTrue(LANAddress.isLocalName("nas.local"))
        for host in ["172.15.1.1","172.32.0.1","127.0.0.1","127.1","::1","::ffff:127.0.0.1","8.8.8.8",
                     "2001:db8::1","example.com","bad.local.example.com","a@b.local","0.0.0.0"] {
            do { _ = try await LANAddress.resolve(host); XCTFail(host) } catch {}
        }
    }

    func testWakeFormatAndCodecBounds() throws {
        XCTAssertEqual((["wait_response_ms": 250] as NearbyFields).bounded("wait_response_ms", 0, 0...8000), 250)
        let mac = Data([0, 17, 34, 51, 68, 85])
        let packet = try LANAddress.magicPacket("00:11:22:33:44:55")
        XCTAssertEqual(packet.count, 102)
        XCTAssertEqual(packet.prefix(6), Data(repeating: 255, count: 6))
        for i in stride(from: 6, to: 102, by: 6) { XCTAssertEqual(packet[i..<i+6], mac) }
        XCTAssertThrowsError(try LANAddress.magicPacket("00:11:22"))
        for (encoding, text) in [("utf8","AB"),("hex","41 42"),("base64","QUI=")] {
            let bytes = try (["payload": text, "encoding": encoding] as NearbyFields).devicePayload()
            XCTAssertEqual(bytes, Data([65,66]))
            XCTAssertEqual(LANSocket.response(bytes, limit: 1)["hex"] as? String, "41")
            XCTAssertEqual(LANSocket.response(bytes, limit: 1)["truncated"] as? Bool, true)
            XCTAssertEqual(LANSocket.response(bytes, limit: 2)["truncated"] as? Bool, false)
        }
        for bad in ["", "0", "GG", "+1"] { XCTAssertThrowsError(try (["payload": bad] as NearbyFields).devicePayload()) }
    }

    func testBluetoothValuesAndWriteValidation() async {
        let ad = BLEData.advertisement([CBAdvertisementDataManufacturerDataKey: Data([0x4c,0,9])])
        XCTAssertEqual(ad["manufacturer"] as? String, "Apple")
        XCTAssertEqual(BLEData.decoded("2A19", Data([81]))["battery_percent"] as? UInt8, 81)
        XCTAssertEqual(BLEData.decoded("2A29", Data("Amber".utf8))["text"] as? String, "Amber")
        XCTAssertEqual(BLEData.decoded("2A6E", Data([0x9c,0xff]))["temperature_c"] as? Double, -1)
        XCTAssertThrowsError(try BLEData.uuid("bad"))
        XCTAssertThrowsError(try BLEData.writeType("with_response", properties: [.writeWithoutResponse]))
        XCTAssertEqual(try BLEData.writeType("auto", properties: [.write, .writeWithoutResponse]), .withResponse)
        for args: NearbyFields in [[:], ["peripheral_id": UUID().uuidString, "characteristic_uuid": "2A19"],
                                   ["peripheral_id": UUID().uuidString, "characteristic_uuid": "bad", "payload": "00"]] {
            do { _ = try await BLESession().run("ble_write", args); XCTFail() } catch { XCTAssertTrue(error is NearbyError) }
        }
    }

    func testCatalogAndRoutes() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ChatViewModel(settingsStore: SettingsStore(userDefaults: defaults),
            sharedSettings: IOSSharedSettingsStore(userDefaults: defaults),
            localToolExecutor: makeWorkspaceExecutor(root: tempRoot()).executor, autoGenerateResponses: false)
        _ = model.currentToolDeclarationNames()
        let bridge = try XCTUnwrap(model.toolExposureBridgeForTesting())
        let tools = bridge.executeToolsList()
        XCTAssertEqual(IOSNearbyTools.names.count, 6)
        for name in IOSNearbyTools.names {
            XCTAssertNotNil(IOSCapabilityRegistry.capability(forToolName: name))
            XCTAssertTrue(tools.contains(name), name)
            XCTAssertTrue(bridge.executeToolSearch(argumentsJson: "{\"query\":\"\(name)\"}").contains(name))
            let visible = Set(bridge.visibleTools().map(\.name))
            XCTAssertTrue(ChatToolRuntime.execNestedToolWhitelist(visibleToolNames: visible).contains(name), name)
            guard case .advanced = IOSRecipePrimitiveCatalog.route(for: name) else { XCTFail(name); continue }
        }
    }

    func testWriteGatesThroughForegroundRuntime() async throws {
        let runtime = makeRuntime(root: tempRoot(), ledger: IOSRunEventLogLedger(log: IOSRunEventLog()))
        for name in ["lan_request", "lan_socket", "ble_write"] {
            let input = #"{"method":"POST","url":"http://127.0.0.1","payload":"testsecret"}"#
            for mode in IOSExecutionApprovalMode.allCases {
                let flags = mode.storageFlags
                let policy = IOSExecutionPolicySnapshot(capabilityPolicies: [:], globalAutoApproveEnabled: flags.globalAutoApprove,
                    highRiskAutoApproveEnabled: flags.highRiskAutoApprove, execJavaScriptEnabled: true, webSearchEnabled: false)
                let call = makeRecipeToolCall(name: name, input: input)
                let pending = pendingContext(for: call, runId: UUID().uuidString, executionPolicy: policy)
                let result = await runtime.execute(.init(kind: .advanced, toolCall: call), context: pending)
                if mode == .fullAutonomy {
                    guard case .completed(let messages) = result else { XCTFail(name); continue }
                    let output = try XCTUnwrap(toolOutputText(in: messages, toolCallId: call.toolCallId))
                    XCTAssertTrue(output.contains("invalid_arguments"), output)
                } else {
                    guard case .waitingForApproval(.mcp(let prompt)) = result else { XCTFail(name); continue }
                    XCTAssertFalse(prompt.argumentsPreview.contains("testsecret"))
                    _ = await runtime.finishMcpApproval(pending: pending, allow: false)
                    XCTAssertEqual(runtime.dynamicToolLifecycle.sshArguments.count, 0)
                }
            }
        }
    }

    func testApprovalAndRedaction() {
        for method in ["GET","HEAD","POST","PUT","PATCH","DELETE"] {
            let input = "{\"method\":\"\(method)\",\"url\":\"https://nas.local/?token=testsecret\",\"headers\":{\"Authorization\":\"testsecret\"}}"
            let tier = IOSNearbyTools.tier("lan_request", input)
            XCTAssertEqual(tier, ["GET","HEAD"].contains(method) ? .l0ReadOnly : .l2HighRiskExternal)
            XCTAssertFalse(IOSNearbyTools.preview("lan_request", input).contains("testsecret"))
            XCTAssertFalse(IOSSecretArgumentRedaction.redactedArgumentsJSON(input).contains("testsecret"))
        }
        for name in ["ble_write", "lan_socket"] {
            XCTAssertEqual(IOSNearbyTools.tier(name, "{}"), .l2HighRiskExternal)
        }
    }
}
