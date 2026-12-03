import Foundation
import XCTest
@testable import iosApp

@MainActor
final class Wave1CrossDeviceTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "test.wave1.crossdevice.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testDeviceToolConsentDefaultsOffAndDeniesUnauthorizedCalls() async {
        let consent = IOSDeviceToolConsentStore(defaults: defaults)
        XCTAssertFalse(consent.anyEnabled)
        XCTAssertEqual(consent.consentMap["deviceStatus"], false)
        XCTAssertEqual(consent.consentMap["clipboard"], false)
        XCTAssertEqual(consent.consentMap["mediaBridge"], false)

        var clipboardValue: String? = "secret-clipboard"
        let executor = IOSDeviceToolExecutor(
            consentStore: consent,
            clipboardReader: { clipboardValue },
            clipboardWriter: { clipboardValue = $0 },
            statusProvider: { ["batteryPercent": 92, "lowPowerMode": false, "deviceName": "iPhone Test"] },
            mediaLatestProvider: { _, _ in .failure(.init(reason: "photos_denied")) },
            calendarProvider: { _, _ in .failure(.init(reason: "calendar_denied")) },
            remindersProvider: { _, _ in .failure(.init(reason: "reminders_denied")) }
        )

        let caps = executor.buildCapabilitiesPayload(appVersion: "2.7.0")
        XCTAssertEqual(caps.platform, "ios")
        XCTAssertEqual(caps.protocolVersion, "device-tool/1")
        XCTAssertTrue(caps.tools.contains("device_status"))
        XCTAssertTrue(caps.tools.contains("device_clipboard_read"))
        XCTAssertTrue(caps.tools.contains("device_media_latest"))

        // Denied when switch is off
        let deniedStatus = await executor.execute(IOSDeviceCallItem(callId: "c1", tool: "device_status", args: [:], deadlineAt: Int64.max))
        XCTAssertEqual(deniedStatus.status, "denied")

        // Enable deviceStatus and clipboard
        consent.deviceStatus = true
        consent.clipboard = true
        let okStatus = await executor.execute(IOSDeviceCallItem(callId: "c2", tool: "device_status", args: [:], deadlineAt: Int64.max))
        XCTAssertEqual(okStatus.status, "ok")

        let readClip = await executor.execute(IOSDeviceCallItem(callId: "c3", tool: "device_clipboard_read", args: [:], deadlineAt: Int64.max))
        XCTAssertEqual(readClip.status, "ok")
        if case .object(let obj) = readClip.result {
            XCTAssertEqual(obj["text"]?.stringValue, "secret-clipboard")
        } else {
            XCTFail("expected object result")
        }

        let writeClip = await executor.execute(
            IOSDeviceCallItem(callId: "c4", tool: "device_clipboard_write", args: ["text": .string("updated-clip")], deadlineAt: Int64.max)
        )
        XCTAssertEqual(writeClip.status, "ok")
        XCTAssertEqual(clipboardValue, "updated-clip")
        let expired = await executor.execute(IOSDeviceCallItem(callId: "old", tool: "device_clipboard_write",
            args: ["text": .string("must not write")], deadlineAt: 1))
        XCTAssertEqual(expired.status, "error")
        XCTAssertEqual(clipboardValue, "updated-clip")

        clipboardValue = String(repeating: "😀\u{0001}", count: 8_000)
        let bounded = await executor.execute(IOSDeviceCallItem(callId: "large", tool: "device_clipboard_read",
            args: ["maxChars": .int(16_000)], deadlineAt: Int64.max))
        XCTAssertEqual(bounded.status, "ok")
        guard let encoded = try? bounded.encodeJSONData() else { return XCTFail("Expected JSON result") }
        XCTAssertLessThanOrEqual(encoded.count, 65_536)
        let object = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any]
        XCTAssertEqual((object?["result"] as? [String: Any])?["truncated"] as? Bool, true)

        // Media / calendar / reminders without system permission return "denied" even when toggle is on
        consent.mediaBridge = true
        consent.calendar = true
        consent.reminders = true
        let deniedMedia = await executor.execute(IOSDeviceCallItem(callId: "c5", tool: "device_media_latest", args: [:], deadlineAt: Int64.max))
        XCTAssertEqual(deniedMedia.status, "denied")
        let deniedCal = await executor.execute(
            IOSDeviceCallItem(callId: "c6", tool: "local_calendar_list", args: ["fromMs": .int(1000), "toMs": .int(2000)], deadlineAt: Int64.max)
        )
        XCTAssertEqual(deniedCal.status, "denied")
        let deniedRem = await executor.execute(IOSDeviceCallItem(callId: "c7", tool: "local_reminders_list", args: [:], deadlineAt: Int64.max))
        XCTAssertEqual(deniedRem.status, "denied")
    }

    func testDeviceToolLoopRespectsConsentAndForegroundLifecycle() async {
        final class FakeTransport: IOSDeviceToolTransport, @unchecked Sendable {
            let lock = NSLock()
            var announcements: [IOSDeviceCapabilitiesPayload] = []
            var submitted: [(String, IOSDeviceCallResultPayload)] = []
            var pendingCalls: [IOSDeviceCallItem] = []
            var activePolls = 0
            var maxActivePolls = 0

            func putDeviceCapabilities(_ payload: IOSDeviceCapabilitiesPayload) async throws {
                lock.withLock { announcements.append(payload) }
            }
            func pollDeviceCalls(waitSeconds: Int) async throws -> [IOSDeviceCallItem] {
                let next: [IOSDeviceCallItem] = lock.withLock {
                    activePolls += 1
                    maxActivePolls = max(maxActivePolls, activePolls)
                    let out = pendingCalls
                    pendingCalls = []
                    return out
                }
                defer { lock.withLock { activePolls -= 1 } }
                if !next.isEmpty { return next }
                do { try await Task.sleep(for: .milliseconds(100)) } catch {
                    await withCheckedContinuation { continuation in
                        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { continuation.resume() }
                    }
                }
                return []
            }
            func submitDeviceCallResult(callId: String, payload: IOSDeviceCallResultPayload) async throws -> Int {
                lock.withLock { submitted.append((callId, payload)) }
                return 200
            }
            func createRelayItem(_ request: IOSRelayItemCreateRequest) async throws -> IOSRelayItemMetadata {
                IOSRelayItemMetadata(
                    id: "rly_mock",
                    kind: request.kind,
                    sourceDeviceId: "ios-1",
                    sourceDeviceName: "iPhone",
                    sourcePlatform: "ios",
                    mimeType: request.mimeType,
                    byteSize: 4,
                    createdAtMs: 1,
                    expiresAtMs: 901_000
                )
            }
        }

        let consent = IOSDeviceToolConsentStore(defaults: defaults)
        let executor = IOSDeviceToolExecutor(
            consentStore: consent,
            statusProvider: { ["batteryPercent": 77, "lowPowerMode": false] }
        )
        let transport = FakeTransport()
        let call = IOSDeviceCallItem(callId: "call-1", tool: "device_status", args: [:], deadlineAt: Int64.max)
        transport.pendingCalls = [call, call]

        let loop = IOSDeviceToolLoop(executor: executor, appVersion: "2.7.0", pollWaitSeconds: 0, backoffSeconds: 0.05)
        loop.attach(transport: transport)
        // All switches off -> loop stays stopped
        XCTAssertFalse(loop.isRunning)

        // Enable deviceStatus -> loop starts, announces, executes call-1
        consent.deviceStatus = true
        for _ in 0..<40 where loop.handledCallsCount == 0 {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(loop.isRunning)
        XCTAssertEqual(loop.handledCallsCount, 1)
        XCTAssertEqual(transport.submitted.first?.0, "call-1")
        XCTAssertEqual(transport.submitted.first?.1.status, "ok")

        // Backgrounding immediately stops loop
        loop.setAppActive(false)
        XCTAssertFalse(loop.isRunning)
        XCTAssertEqual(loop.state, .stopped)
        loop.setAppActive(true)
        for _ in 0..<30 where loop.state != .live {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(loop.state, .live)
        XCTAssertEqual(transport.lock.withLock { transport.maxActivePolls }, 1)
        XCTAssertEqual(transport.lock.withLock { transport.submitted.count }, 1)
        loop.detach()
    }

    func testMailbox401ClearsOnlyCloudSlot() async throws {
        let store = MacGatewayStore(defaults: defaults, isApplicationForeground: { true },
            loadToken: { _ in nil }, saveToken: { _, _ in true }, deleteToken: { _ in })
        let cloud = MacGatewayClient(addrs: ["cloud.example"], port: 443, fingerprint: "cloud", token: "cloud-token", transport: { request, _ in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        })
        let mac = MacGatewayClient(addrs: ["mac.example"], port: 443, fingerprint: "mac", token: "mac-token")
        store.configureForTesting(role: .mac, connection: .init(gatewayId: "mac-1", name: "Mac", addrs: [],
            port: 443, fingerprint: "mac", deviceId: "ios-mac"), client: mac)
        store.configureForTesting(connection: .init(gatewayId: "cloud-1", name: "Cloud", addrs: [],
            port: 443, fingerprint: "cloud", deviceId: "ios-cloud"), client: cloud)
        store.deviceToolConsent.deviceStatus = true
        for _ in 0..<40 where store.connection != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNil(store.connection)
        XCTAssertEqual(store.deviceToolLoop.state, .revoked)
        XCTAssertTrue(store.mac.client === mac)
        XCTAssertEqual(store.mac.connection?.gatewayId, "mac-1")
    }

    func testAmberDropClientAgentToolsAndAttachmentsV1Uploader() async throws {
        final class RecordedPathBox: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [(String, String, Data?)] = []
            func append(_ entry: (String, String, Data?)) {
                lock.withLock { storage.append(entry) }
            }
            var entries: [(String, String, Data?)] {
                lock.withLock { storage }
            }
        }
        let recordedPaths = RecordedPathBox()
        let mockClient = MacGatewayClient(
            addrs: ["127.0.0.1"],
            port: 47821,
            fingerprint: "fp",
            token: "tok",
            transport: { request, _ in
                let method = request.httpMethod ?? "GET"
                let path = request.url?.path ?? ""
                let query = request.url?.query.map { "?\($0)" } ?? ""
                recordedPaths.append((method, path + query, request.httpBody))
                let url = request.url!
                if method == "GET" && path == "/v2/dialogue/events" {
                    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                        headerFields: ["X-Amber-Dialogue-Features": "attachments-v1"])!
                    return (Data(), response)
                }
                if method == "POST" && path == "/v2/relay/items" {
                    let meta = IOSRelayItemMetadata(
                        id: "rly_test_1",
                        kind: "image",
                        sourceDeviceId: "ios-1",
                        sourceDeviceName: "iPhone",
                        sourcePlatform: "ios",
                        mimeType: "image/png",
                        filename: "image-1.png",
                        byteSize: 140_000,
                        createdAtMs: 1000,
                        expiresAtMs: 901_000
                    )
                    let data = try JSONEncoder().encode(meta)
                    return (data, HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)!)
                }
                if method == "GET" && path == "/v2/relay/items" {
                    let list = IOSRelayItemListResponse(
                        items: [
                            IOSRelayItemMetadata(
                                id: "rly_test_1",
                                kind: "clipboard",
                                sourceDeviceId: "mac-1",
                                sourceDeviceName: "Mac",
                                sourcePlatform: "macos",
                                mimeType: "text/plain",
                                byteSize: 5,
                                textPreview: "hello",
                                createdAtMs: 1000,
                                expiresAtMs: 901_000
                            )
                        ],
                        serverTimeMs: 2000
                    )
                    let data = try JSONEncoder().encode(list)
                    return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                if method == "GET" && path == "/v2/relay/items/rly_test_1" {
                    let full = IOSRelayItemFull(
                        id: "rly_test_1",
                        kind: "clipboard",
                        sourceDeviceId: "mac-1",
                        sourceDeviceName: "Mac",
                        sourcePlatform: "macos",
                        mimeType: "text/plain",
                        byteSize: 5,
                        textPreview: "hello",
                        createdAtMs: 1000,
                        expiresAtMs: 901_000,
                        text: "hello"
                    )
                    let data = try JSONEncoder().encode(full)
                    return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )

        // 1. Feature negotiation parses attachments-v1
        let features = MacGatewayDialogueFeatureSupport.parse("reply-ref-v1,reaction-v1,attachments-v1")
        XCTAssertTrue(features.attachments)
        XCTAssertTrue(features.replyRef)
        XCTAssertTrue(features.reaction)

        // 2. Attachment-only dialogue request passes validation
        let attOnlyReq = MacGatewayCloudDialogueInputRequest(
            text: "",
            conversationId: "conv-1",
            attachments: [MacGatewayDialogueAttachmentInput(relayId: "rly_test_1", mimeType: "image/png")]
        )
        XCTAssertNil(attOnlyReq.validationError)

        // 3. Large image (> 128 KB) uploads via /v2/relay/items to obtain relayId; small image inlines dataBase64
        let smallB64 = Data([1, 2, 3, 4]).base64EncodedString()
        let largeB64 = Data(repeating: 0xAB, count: 140_000).base64EncodedString()
        let prepared = try await IOSDialogueAttachmentUploader.prepareAttachments(
            imageDataURLs: ["data:image/png;base64,\(smallB64)", "data:image/png;base64,\(largeB64)"],
            selectedFile: nil,
            client: mockClient
        )
        XCTAssertEqual(prepared.count, 2)
        XCTAssertNil(prepared[0].relayId)
        XCTAssertEqual(prepared[0].dataBase64, smallB64)
        XCTAssertEqual(prepared[1].relayId, "rly_test_1")
        XCTAssertNil(prepared[1].dataBase64)

        // 4. Local Agent tools: relay_send_to_device, relay_list_inbox, relay_receive_item
        var copiedText: String?
        let sendOut = await IOSRelayToolService.execute(
            name: IOSRelayToolCatalog.sendToolName,
            arguments: #"{"kind":"clipboard","text":"ping mac","targetPlatform":"macos"}"#,
            clientProvider: { mockClient }
        )
        XCTAssertTrue(sendOut.contains(#""ok":true"#))

        let listOut = await IOSRelayToolService.execute(
            name: IOSRelayToolCatalog.listToolName,
            arguments: #"{"targetSelf":true}"#,
            clientProvider: { mockClient }
        )
        XCTAssertTrue(listOut.contains("rly_test_1"))

        let recvOut = await IOSRelayToolService.execute(
            name: IOSRelayToolCatalog.receiveToolName,
            arguments: #"{"id":"rly_test_1","copyToClipboard":true}"#,
            clientProvider: { mockClient },
            clipboardWriter: { copiedText = $0 }
        )
        XCTAssertTrue(recvOut.contains(#""ok":true"#))
        XCTAssertEqual(copiedText, "hello")
        XCTAssertTrue(recordedPaths.entries.contains(where: { $0.0 == "POST" && $0.1 == "/v2/relay/items" }))
    }

    func testOldGatewayDoesNotReceiveUploadOrAttachmentDialoguePost() async throws {
        let client = MacGatewayClient(addrs: ["127.0.0.1"], port: 443, fingerprint: "fp", token: "tok", transport: { request, _ in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v2/dialogue/events")
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let attachment = MacGatewayDialogueAttachmentInput(mimeType: "image/png", dataBase64: "AQIDBA==")
        let request = MacGatewayCloudDialogueInputRequest(text: "看图", attachments: [attachment])
        do {
            _ = try await IOSDialogueAttachmentUploader.prepareAttachments(
                imageDataURLs: ["data:image/png;base64," + Data(repeating: 1, count: 140_000).base64EncodedString()],
                selectedFile: nil, client: client
            )
            XCTFail("Old gateway must stop the upload")
        } catch MacGatewayError.dialogueAttachmentsUnsupported {}
        do {
            _ = try await client.postWorkItemInput(workItemId: "work:1", request)
            XCTFail("Old gateway must stop follow-up submission")
        } catch MacGatewayError.dialogueAttachmentsUnsupported {}
    }
}
