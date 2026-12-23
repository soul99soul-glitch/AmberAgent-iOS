import Foundation
import XCTest
@testable import AmberMac

@MainActor
final class DesktopBlockDeviceTests: XCTestCase {
    func testBlockRunValidatesArgumentsConsentAndReturnsStructuredResult() async throws {
        let suite = "amber.block.device.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let consent = DesktopDeviceToolConsentStore(defaults: defaults)
        let executor = DesktopDeviceToolExecutor(consentStore: consent)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let call = DesktopDeviceCallItem(callId: "call1", tool: "block_run", args: [
            "name": .string("recipe__check"),
            "inputs": .object(["items": .array([.int(2), .bool(false)])])
        ], deadlineAt: now + 30_000, requesterDeviceId: "peer")
        XCTAssertFalse(executor.announcedTools().contains("block_run"))
        consent.macRunTask = true
        XCTAssertFalse(executor.announcedTools().contains("block_run"))
        var invoked = 0
        executor.runBlock = { envelope, name, inputs in
            invoked += 1
            XCTAssertEqual(envelope, call)
            XCTAssertEqual(name, "recipe__check")
            XCTAssertEqual(inputs, #"{"items":[2,false]}"#)
            return #"{"ok":true,"status":"partial","outputs":{"remaining":1}}"#
        }
        let announced = executor.buildCapabilitiesPayload(appVersion: "test")
        XCTAssertEqual(announced.consent["block_run"], true)
        XCTAssertTrue(announced.tools.contains("block_run"))
        XCTAssertTrue(announced.toolSpecs?.contains { $0.name == "block_run" } == true)
        let result = await executor.execute(call)
        XCTAssertEqual(result.status, "ok")
        XCTAssertEqual(result.result.objectValue?["outputs"], .object(["remaining": .int(1)]))
        XCTAssertEqual(result.result.objectValue?["status"], .string("partial"))
        for (key, value) in [
            ("code", AnySendableValue.string("untrusted")), ("requesterDeviceId", .string("fake")),
            ("inputs", .array([])), ("name", .string("../bad"))
        ] {
            var args = call.args
            args[key] = value
            let rejected = await executor.execute(.init(callId: "call2", tool: call.tool, args: args, deadlineAt: call.deadlineAt))
            XCTAssertEqual(rejected.result.objectValue?["code"], .string("invalid_args"))
        }
        let expired = await executor.execute(.init(callId: "expired", tool: call.tool, args: call.args, deadlineAt: now - 1))
        XCTAssertEqual(expired.status, "error")
        consent.macRunTask = false
        let denied = await executor.execute(call)
        XCTAssertEqual(denied.status, "denied")
        XCTAssertEqual(invoked, 1)
        XCTAssertFalse(executor.announcedTools().contains("block_run"))
        consent.macRunTask = true
        executor.runBlock = { _, _, _ in nil }
        let notShared = await executor.execute(call)
        XCTAssertEqual(notShared.status, "denied")
        executor.runBlock = { _, _, _ in #"{"status":"denied","error":{"code":"permission_denied"}}"# }
        let refused = await executor.execute(call)
        XCTAssertEqual(refused.status, "denied")
        XCTAssertEqual(refused.result.objectValue?["code"], .string("permission_denied"))
        executor.runBlock = { _, _, _ in #"{"status":"failed","error":{"code":"cycle_detected"}}"# }
        let failed = await executor.execute(call)
        XCTAssertEqual(failed.status, "error")
        XCTAssertEqual(failed.result.objectValue?["code"], .string("cycle_detected"))
        executor.runBlock = { _, _, _ in throw DesktopBlockFailure("local diagnostic", kind: .unknown) }
        let unknown = await executor.execute(call)
        XCTAssertEqual(unknown.result, .object(["code": .string("outcome_unknown")]))
    }

    func testCloudBlockDepthCountsRemoteAncestorsAndRejectsInvalidValues() async throws {
        let suite = "amber.block.depth.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let consent = DesktopDeviceToolConsentStore(defaults: defaults)
        consent.macRunTask = true
        let executor = DesktopDeviceToolExecutor(consentStore: consent)
        let args = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(
            #"{"name":"recipe__Daily-Check","inputs":{"n":1},"depth":3}"#.utf8)) as? [String: Any])
        XCTAssertEqual(DesktopRemoteBlockRequest(["name": "Inspect"])?.depth, 1)
        for depth: Any in [0, 5, true, 2.5, "3", NSNull()] {
            XCTAssertNil(DesktopRemoteBlockRequest(["name": "Inspect", "depth": depth]))
        }
        executor.runBlock = { _, name, _ in
            XCTAssertEqual(name, "recipe__Daily-Check")
            XCTAssertEqual(DesktopBlockStack.frames.count, 2)
            try await DesktopBlockStack.withBlock(name) {
                try await DesktopBlockStack.withBlock("script__fourth") {
                    XCTAssertThrowsError(try DesktopBlockStack.adding("recipe__fifth", hash: nil)) {
                        XCTAssertTrue($0.localizedDescription.contains("depth_exceeded"))
                    }
                }
            }
            return #"{"ok":true}"#
        }
        let result = await executor.execute(.init(callId: "depth", tool: "block_run",
            args: args.mapValues(AnySendableValue.from(jsonObject:)), deadlineAt: Int64(Date().timeIntervalSince1970 * 1000) + 30_000))
        XCTAssertEqual(result.status, "ok")
        XCTAssertTrue(DesktopBlockStack.frames.isEmpty)
    }

    func testRevokingConsentCancelsActiveBlock() async throws {
        let suite = "amber.block.cancel.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let consent = DesktopDeviceToolConsentStore(defaults: defaults)
        consent.macRunTask = true
        let executor = DesktopDeviceToolExecutor(consentStore: consent)
        let loop = DesktopCloudDeviceToolLoop(executor: executor)
        defer { loop.stop() }
        var cancelled = false
        executor.runBlock = { _, _, _ in
            consent.macRunTask = false
            cancelled = Task.isCancelled
            try Task.checkCancellation()
            return #"{"ok":true}"#
        }
        let payload = await executor.execute(.init(callId: "cancel", tool: "block_run",
            args: ["name": .string("script__run")], deadlineAt: Int64(Date().timeIntervalSince1970 * 1000) + 30_000))
        XCTAssertTrue(cancelled)
        XCTAssertEqual(payload.status, "error")
        XCTAssertEqual(payload.result.objectValue?["code"], .string("call_cancelled"))
    }

    func testBlockRunRequiresSingleUseGrantAndPairedTarget() async throws {
        let suite = "amber.block.relay.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tokens = DesktopCloudSelfTests.MemoryTokens()
        tokens.store(key: "cloudSelf.deviceToken", value: "test-token")
        let connection = DesktopCloudConnection(gatewayId: "test", name: "Test", addrs: [], port: 1,
            fingerprint: "test", deviceId: "mac")
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        let store = DesktopCloudSelfStore(
            settings: DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials()),
            searchSettings: DesktopSearchSettings(defaults: defaults), defaults: defaults, tokens: tokens)
        store.client = DesktopCloudClient(addrs: ["cloud.invalid"], port: 443, fingerprint: "test", token: "test",
            protocolClasses: [BlockDeviceProtocol.self])
        store.deviceToolConsent.macRunTask = true
        let name = CrossDeviceToolNames.deviceCall
        _ = await store.executeRelayAgentTool(name: CrossDeviceToolNames.deviceList, argumentsJSON: "{}")
        var incoming = DesktopDeviceCallItem(callId: "a", tool: "block_run", args: [:], deadlineAt: 1, requesterDeviceId: "peer")
        let recognized = await store.authorizesBlockRequester(incoming)
        XCTAssertTrue(recognized)
        incoming.requesterDeviceId = "revoked"
        let revoked = await store.authorizesBlockRequester(incoming)
        XCTAssertFalse(revoked)
        let args = #"{"deviceId":"peer","tool":"block_run","arguments":{"name":"script__inspect","inputs":{"n":1}}}"#
        XCTAssertTrue(DesktopCrossDevicePhase2ToolNames.isEgressTool(name, arguments: args))
        let owner = UUID().uuidString
        let grant = try XCTUnwrap(CrossDeviceEgressAuthorization(name: name, arguments: args, conversationId: owner,
            target: "peer", pairingDeviceId: "mac"))
        let ancestors = Array(repeating: DesktopBlockStack.Frame(name: "<remote>", hash: nil), count: 2)
        let success = await DesktopBlockStack.$frames.withValue(ancestors) {
            await store.executeRelayAgentTool(name: name, argumentsJSON: args, conversationId: owner, egressAuthorization: grant)
        }
        let overflow = await DesktopBlockStack.$frames.withValue(ancestors + ancestors) {
            await store.executeRelayAgentTool(name: name, argumentsJSON: args, conversationId: owner,
                egressAuthorization: .init(name: name, arguments: args, conversationId: owner, target: "peer", pairingDeviceId: "mac"))
        }
        XCTAssertTrue(overflow.contains("depth_exceeded"), overflow)
        let receipt = try JSONDecoder().decode(CrossDeviceCallResponse.self, from: Data(success.utf8))
        XCTAssertEqual(receipt.status, "completed")
        XCTAssertEqual(receipt.result?.objectValue?["result"], .int(7))
        let duplicate = await store.executeRelayAgentTool(name: name, argumentsJSON: args, conversationId: owner, egressAuthorization: grant)
        XCTAssertTrue(duplicate.contains("egress_authorization_required"))
        let stranger = args.replacingOccurrences(of: "peer", with: "revoked")
        let unpaired = await store.executeRelayAgentTool(name: name, argumentsJSON: stranger, conversationId: owner,
            egressAuthorization: .init(name: name, arguments: stranger, conversationId: owner, target: "revoked", pairingDeviceId: "mac"))
        XCTAssertTrue(unpaired.contains("block_unavailable"))

        // A second host would answer "completed". Never re-POST after an ambiguous transport failure.
        store.client = DesktopCloudClient(addrs: ["lost.invalid", "cloud.invalid"], port: 443, fingerprint: "test",
            token: "test", protocolClasses: [BlockDeviceProtocol.self])
        let lost = await store.executeRelayAgentTool(name: name, argumentsJSON: args, conversationId: owner,
            egressAuthorization: .init(name: name, arguments: args, conversationId: owner, target: "peer", pairingDeviceId: "mac"))
        XCTAssertTrue(lost.contains("outcome_unknown"))
    }
}

private final class BlockDeviceProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        if url.host == "lost.invalid" {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response: String
        switch url.path {
        case "/v2/devices/capabilities":
            response = #"[{"deviceId":"peer","deviceName":"Test","platform":"ios","protocol":"device-tool/1","appVersion":"test","tools":["block_run"],"consent":{"block_run":true},"live":true,"updatedAtMs":1}]"#
        case "/v2/devices/peer/calls":
            let stream = request.httpBodyStream ?? InputStream(data: request.httpBody ?? Data())
            stream.open()
            defer { stream.close() }
            let body = try? JSONSerialization.jsonObject(with: stream) as? [String: Any]
            XCTAssertEqual((body?["arguments"] as? [String: Any])?["depth"] as? Int, 3)
            response = #"{"callId":"block1","status":"completed","result":{"ok":true,"result":7}}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
