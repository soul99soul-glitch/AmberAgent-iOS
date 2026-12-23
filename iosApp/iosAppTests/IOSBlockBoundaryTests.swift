import XCTest
import SwiftUI
import Network
@testable import iosApp

@MainActor
final class IOSBlockBoundaryTests: IOSRecipeIntegrationTestCase {
    func testDevicePermissionRowsWithIsolatedSettings() async throws {
        let suite = "blocks." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacGatewayStore(defaults: defaults, loadToken: { _ in nil })
        store.deviceToolConsent.miniApps = true
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; previous?.makeKey() }
        let host = UIHostingController(rootView: IOSLocalDevicePermissionsTabView(store: store)
            .background(AmberTheme.background).defaultAppStorage(defaults))
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(250))
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "block-permissions"
        attachment.lifetime = .keepAlways
        add(attachment)
        let restored = IOSDeviceToolConsentStore(defaults: defaults)
        XCTAssertTrue(restored.miniApps)
        XCTAssertFalse(restored.blocks)
    }

    func testDeviceConsentAndLocalMiniAppWritePolicy() async throws {
        let suite = "blocks." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let permissions = IOSDeviceToolConsentStore(defaults: defaults)
        let executor = IOSDeviceToolExecutor(consentStore: permissions)
        let capabilities = executor.buildCapabilitiesPayload(appVersion: "test")
        let added = Set(["miniapp_list", "miniapp_read", "miniapp_data_write", "block_run"])
        XCTAssertTrue(added.isSubset(of: PeerDirectExecutionArbiter.iosCallableTools))
        XCTAssertTrue(added.isSubset(of: Set(capabilities.toolSpecs?.map(\.name) ?? [])))
        XCTAssertFalse(capabilities.tools.contains("miniapp_update"))
        XCTAssertFalse(capabilities.tools.contains("miniapp_bind"))
        for tool in added {
            let refused = await executor.execute(.init(callId: "a", tool: tool, args: [:], deadlineAt: .max, requesterDeviceId: "peer"))
            XCTAssertEqual(refused.status, "denied")
        }
        permissions.blocks = true
        permissions.miniApps = true
        XCTAssertTrue(IOSDeviceToolConsentStore(defaults: defaults).blocks)
        permissions.blocks = false
        XCTAssertTrue(IOSDeviceToolConsentStore(defaults: defaults).miniApps)
        XCTAssertFalse(permissions.blocks)
        let anonymous = await executor.execute(.init(callId: "a", tool: "miniapp_list", args: [:], deadlineAt: .max))
        XCTAssertEqual(anonymous.status, "denied")
        let repo = IOSMiniAppRepository(baseDirectory: tempRoot(), seedOnMissingStore: false)
        let app = try repo.saveGenerated(IOSMiniAppGeneratedOutput(title: "Ledger", description: "test",
            permissions: ["storage"], html: "<!doctype html><html><body>ledger</body></html>"))
        func perform(_ name: String, _ args: [String: IOSDeviceToolJSONValue], auto: Bool = false) throws -> [String: Any] {
            let item = IOSDeviceCallItem(callId: "a", tool: name, args: args, deadlineAt: .max, requesterDeviceId: "peer")
            return try XCTUnwrap(parse(executor.executeMiniApp(item, repository: repo, requester: "peer",
                policy: .init(), global: auto, highRisk: false)))
        }
        XCTAssertEqual(try perform("miniapp_list", [:])["ok"] as? Bool, true)
        let args: [String: IOSDeviceToolJSONValue] = ["appId": .string(app.id), "store": .string("storage"),
            "key": .string("lunch"), "value": .int(38), "op": .string("upsert"), "ifMatch": .string("absent")]
        XCTAssertEqual(try perform("miniapp_data_write", args)["ok"] as? Bool, false)
        let written = try perform("miniapp_data_write", args, auto: true)
        XCTAssertEqual(written["ok"] as? Bool, true, "\(written)")
        XCTAssertEqual(try perform("miniapp_data_write", args, auto: true)["ok"] as? Bool, false)
        XCTAssertEqual(try perform("miniapp_read", ["appId": .string(app.id), "view": .string("source")])["ok"] as? Bool, false)
        let data = try perform("miniapp_read", ["appId": .string(app.id), "view": .string("data"),
            "key": .string("lunch"), "store": .string("storage")])
        XCTAssertTrue(String(describing: data).contains("38"))
    }

    func testBlockRunResolvesOnlyExportedLocalNamesAndRechecksLeafConsent() async throws {
        let root = tempRoot()
        let store = makeStore(root: root)
        let registry = makeRegistry(store: store)
        let suite = "blocks." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let permissions = IOSDeviceToolConsentStore(defaults: defaults)
        permissions.blocks = true
        let executor = IOSDeviceToolExecutor(consentStore: permissions, statusProvider: { ["battery": 77] })
        func install(_ exported: Bool) throws {
            try apply(store: store, json: jsonData(["schema": "amber.recipe.v2", "name": "status", "version": "1",
                "description": "phone", "inputs": [:], "allow_remote": exported,
                "steps": [["id": "read", "tool": "device_status", "arguments": [:]]],
                "outputs": ["battery": "${step.read.output.battery}"]]))
        }
        func invoke(extra: Bool = false) async throws -> [String: Any] {
            var args: [String: IOSDeviceToolJSONValue] = ["name": .string("recipe__status"), "inputs": .object([:])]
            if extra { args["source"] = .string("return 777") }
            let item = IOSDeviceCallItem(callId: "req", tool: "block_run", args: args, deadlineAt: .max, requesterDeviceId: "peer")
            let result = await executor.runDeviceBlock(item, registry: registry)
            return try XCTUnwrap(parse(result))
        }
        try install(false)
        let hidden = try await invoke()
        XCTAssertEqual(hidden["ok"] as? Bool, false)
        try install(true)
        let denied = try await invoke()
        XCTAssertEqual(denied["ok"] as? Bool, false)
        permissions.deviceStatus = true
        let status = try await invoke()
        XCTAssertEqual((status["outputs"] as? [String: Int])?["battery"], 77, "\(status)")
        let injected = try await invoke(extra: true)
        XCTAssertEqual(injected["ok"] as? Bool, false)
    }

    func testJSBridgeAndCancellation() async throws {
        let tools = IOSJsSandboxTools(availableToolNames: ["echo"], hostCall: { _, args in args })
        let engine = IOSJsSandboxEngine()
        let result = await engine.evaluate(code: #"amber.call("echo",{n:1}).n + tools.echo({n:2}).n"#, tools: tools)
        XCTAssertEqual(result, .success(result: "3", logs: []))
        let started = expectation(description: "nested call")
        let cancelled = expectation(description: "cancelled host")
        let delayed = IOSJsSandboxTools(availableToolNames: ["pause"], hostCall: { _, _ in
            started.fulfill()
            do { try await Task.sleep(for: .seconds(5)) }
            catch { cancelled.fulfill() }
            return "{}"
        })
        let task = Task { await engine.evaluate(code: #"amber.call("pause",{})"#, tools: delayed) }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        _ = await task.value
        await fulfillment(of: [cancelled], timeout: 2)
    }

    func testIshProtocolRejectsWrongOrRevokedToken() async throws {
        let tools = IOSJsSandboxTools(availableToolNames: ["echo"], hostCall: { _, args in args })
        let bridge = try IOSIshToolBridge(tools: tools)
        defer { bridge.close() }
        let env = try await bridge.start()
        let token = try XCTUnwrap(env["AMBER_TOOL_TOKEN"])
        let port = try XCTUnwrap(UInt16(env["AMBER_TOOL_PORT"] ?? ""))
        XCTAssertGreaterThan(port, 0)
        let call = "\techo\t" + Data(#"{"n":7}"#.utf8).base64EncodedString()
        let wrong = await bridge.reply("wrong" + call)
        XCTAssertTrue(wrong.hasPrefix("1 "))
        let connection = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(.init(rawValue: port)), using: .tcp)
        connection.start(queue: .global())
        defer { connection.cancel() }
        let reply = expectation(description: "loopback")
        connection.send(content: Data((token + call + "\n").utf8), completion: .contentProcessed { error in
            XCTAssertNil(error)
        })
        connection.receive(minimumIncompleteLength: 10, maximumLength: 512) { data, _, _, _ in
            XCTAssertEqual(String(decoding: data ?? Data(), as: UTF8.self), "0 {\"n\":7}\n")
            reply.fulfill()
        }
        await fulfillment(of: [reply], timeout: 3)
        bridge.close()
        let expired = await bridge.reply(token + call)
        XCTAssertTrue(expired.hasPrefix("1 "))
        #if !ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
        XCTAssertFalse(IOSScriptManifest.runtimes.contains("ish"))
        #endif
    }

    func testContinueOnlyForOrdinaryFailures() async throws {
        for status in ["denied", "cancelled", "outcome_unknown", "cycle_detected", "depth_exceeded", "ledger_write_failed"] {
            XCTAssertThrowsError(try IOSBlockCall.checkResult("{\"ok\":false,\"status\":\"\(status)\"}")) {
                XCTAssertFalse($0 is IOSRecipeOrdinaryFailure)
            }
        }
        XCTAssertThrowsError(try IOSBlockCall.checkResult(#"{"ok":false,"status":"failed","reason":"bad file"}"#)) {
            XCTAssertTrue($0 is IOSRecipeOrdinaryFailure)
        }
        XCTAssertEqual(IOSRecipeLimits.maxSteps, 24)
    }
}
